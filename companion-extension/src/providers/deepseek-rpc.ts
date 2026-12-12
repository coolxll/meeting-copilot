import { BridgeError } from "../protocol/errors";
import { buildDeepSeekPowResponse, type DeepSeekPowChallenge } from "./deepseek-pow";
import { readSseStream } from "./sse";
import type { ProviderFilePayload, ProviderRunOptions, ProviderStreamResult } from "./types";

const BASE_URL = "https://chat.deepseek.com";
const COMPLETION_PATH = "/api/v0/chat/completion";
const FILE_UPLOAD_PATH = "/api/v0/file/upload_file";
const FILE_STATUS_PATH = "/api/v0/file/fetch_files";

export interface DeepSeekWebCredential {
  userToken: string;
  /** Short-lived token returned by /users/current; never persisted. */
  accessToken?: string;
}

export interface DeepSeekStreamUpdate {
  text: string;
  messageId?: number;
}

const deepSeekAccessTokenCache = new Map<string, { value: string; expiresAt: number }>();

export function clearDeepSeekAccessTokenCache(): void {
  deepSeekAccessTokenCache.clear();
}

export function deepSeekConversationUrl(sessionId: string): string {
  return `${BASE_URL}/a/chat/s/${encodeURIComponent(sessionId)}`;
}

export function buildDeepSeekCompletionRequest(
  prompt: string,
  sessionId: string,
  parentMessageId: number | null,
  credential: DeepSeekWebCredential,
  powResponse: string,
  refFileIds: readonly string[] = [],
): { url: string; init: RequestInit } {
  const headers = createHeaders(credential.accessToken || credential.userToken);
  headers["x-ds-pow-response"] = powResponse;
  return {
    url: `${BASE_URL}${COMPLETION_PATH}`,
    init: {
      method: "POST",
      credentials: "include",
      headers,
      body: JSON.stringify({
        chat_session_id: sessionId,
        parent_message_id: parentMessageId,
        prompt,
        ref_file_ids: [...refFileIds],
        thinking_enabled: false,
        search_enabled: false,
        action: null,
        preempt: false,
        model_type: "default",
      }),
    },
  };
}

export async function testDeepSeekWebConnection(credential: DeepSeekWebCredential, signal: AbortSignal): Promise<void> {
  await acquireDeepSeekAccessToken(credential, signal, true);
}

export async function streamDeepSeekWebRpc(
  prompt: string,
  credential: DeepSeekWebCredential,
  signal: AbortSignal,
  onUpdate: (update: DeepSeekStreamUpdate) => void,
  options: ProviderRunOptions = {},
): Promise<ProviderStreamResult> {
  let accessToken = credential.accessToken || (await acquireDeepSeekAccessToken(credential, signal));
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const accessCredential = { ...credential, accessToken };
    try {
      return await executeDeepSeekStream(prompt, accessCredential, signal, onUpdate, options);
    } catch (error) {
      if (error instanceof BridgeError && error.code === "auth-required") {
        deepSeekAccessTokenCache.delete(credential.userToken);
        if (attempt === 0) {
          accessToken = await acquireDeepSeekAccessToken(credential, signal, true);
          continue;
        }
      }
      throw error;
    }
  }
  throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
}

async function executeDeepSeekStream(
  prompt: string,
  accessCredential: DeepSeekWebCredential,
  signal: AbortSignal,
  onUpdate: (update: DeepSeekStreamUpdate) => void,
  options: ProviderRunOptions = {},
): Promise<ProviderStreamResult> {
  const cursorSessionId = options.cursor?.conversationId?.trim();
  const rawParentId = options.cursor?.parentMessageId?.trim();
  let parsedParentMessageId: number | null = null;
  if (cursorSessionId && rawParentId) {
    const numeric = Number(rawParentId);
    if (!Number.isFinite(numeric)) {
      throw new BridgeError("api-contract", `DeepSeek 续聊 parentMessageId 非法：${rawParentId}`, { retryable: false });
    }
    parsedParentMessageId = numeric;
  }

  const sessionId = cursorSessionId || (await createChatSession(accessCredential, signal));
  const parentMessageId = cursorSessionId ? parsedParentMessageId : null;
  const refFileIds = options.file ? [await uploadDeepSeekWebFile(options.file, accessCredential, signal)] : [];
  const challenge = await createPowChallenge(accessCredential, signal);
  const powResponse = await buildDeepSeekPowResponse(challenge, COMPLETION_PATH, signal);
  const request = buildDeepSeekCompletionRequest(
    prompt,
    sessionId,
    parentMessageId,
    accessCredential,
    powResponse,
    refFileIds,
  );
  const response = await fetch(request.url, { ...request.init, signal });
  if (response.status === 401 || response.status === 403) {
    throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
  }
  if (response.status === 429) {
    throw new BridgeError("rate-limit", "DeepSeek Web 请求过于频繁，请稍后重试", { retryable: true });
  }
  if (!response.ok) {
    throw new BridgeError("api-unavailable", `DeepSeek Web 请求失败（HTTP ${response.status}）`, { retryable: true });
  }
  if (!response.body) {
    throw new BridgeError("api-contract", "DeepSeek Web 没有返回消息流", { retryable: true });
  }

  let latestText = "";
  let messageId: number | undefined;
  let activePath: string | undefined;
  let receivedResponse = false;

  for await (const event of readSseStream(response.body, signal)) {
    if (!event.data || event.data === "[DONE]") continue;
    let payload: Record<string, unknown>;
    try {
      payload = JSON.parse(event.data) as Record<string, unknown>;
    } catch {
      continue;
    }
    if (typeof payload.response_message_id === "number") {
      messageId = payload.response_message_id;
    }
    const value = payload.v;
    if (value && typeof value === "object" && !Array.isArray(value)) {
      const snapshot = value as Record<string, unknown>;
      const responseValue = snapshot.response;
      if (responseValue && typeof responseValue === "object") {
        const responseRecord = responseValue as Record<string, unknown>;
        const candidateMessageId = responseRecord.message_id ?? responseRecord.id;
        if (typeof candidateMessageId === "number") messageId = candidateMessageId;
        const fragments = responseRecord.fragments;
        if (Array.isArray(fragments)) {
          const text = extractDeepSeekResponseText(fragments);
          if (text) {
            latestText = text;
            receivedResponse = true;
            activePath = "response/fragments/-1/content";
            onUpdate({ text: latestText, messageId });
          }
        }
      }
      continue;
    }
    if (typeof payload.p === "string") {
      activePath = payload.p;
      if (activePath.endsWith("message_id") && typeof value === "number") messageId = value;
      if (payload.p === "response/fragments" && Array.isArray(value)) {
        const hasResponseFragment = value.some(
          (fragment) =>
            Boolean(fragment && typeof fragment === "object" && (fragment as Record<string, unknown>).type === "RESPONSE"),
        );
        if (hasResponseFragment) {
          activePath = "response/fragments/-1/content";
          const text = extractDeepSeekResponseText(value);
          if (text) {
            latestText = payload.o === "SET" ? text : `${latestText}${text}`;
            receivedResponse = true;
            onUpdate({ text: latestText, messageId });
          }
        }
        continue;
      }
      if (typeof value === "string" && activePath.endsWith("content")) {
        if (payload.o === "SET") {
          latestText = value;
        } else if (payload.o === "APPEND" || payload.o === undefined) {
          latestText += value;
        } else {
          continue;
        }
        receivedResponse = true;
        onUpdate({ text: latestText, messageId });
      }
      continue;
    }
    if (typeof value === "string" && activePath?.endsWith("content")) {
      latestText += value;
      receivedResponse = true;
      onUpdate({ text: latestText, messageId });
    }
  }

  if (!receivedResponse || !latestText.trim()) {
    throw new BridgeError("api-contract", "DeepSeek Web 响应为空或格式暂不支持", { retryable: true });
  }

  const externalUrl = deepSeekConversationUrl(sessionId);
  return {
    fullText: latestText,
    externalUrl,
    cursor: {
      provider: "deepseek-web",
      conversationId: sessionId,
      ...(messageId !== undefined ? { parentMessageId: String(messageId) } : {}),
      externalUrl,
    },
  };
}

function extractDeepSeekResponseText(fragments: readonly unknown[]): string {
  return fragments
    .filter(
      (fragment): fragment is Record<string, unknown> =>
        Boolean(fragment && typeof fragment === "object" && (fragment as Record<string, unknown>).type === "RESPONSE"),
    )
    .map((fragment) => (typeof fragment.content === "string" ? fragment.content : ""))
    .join("");
}

export async function uploadDeepSeekWebFile(
  file: ProviderFilePayload,
  credential: DeepSeekWebCredential,
  signal: AbortSignal,
): Promise<string> {
  try {
    const challenge = await createPowChallenge(credential, signal, FILE_UPLOAD_PATH);
    const powResponse = await buildDeepSeekPowResponse(challenge, FILE_UPLOAD_PATH, signal);
    const form = new FormData();
    form.append("file", new Blob([new Uint8Array(file.data)], { type: file.mimeType || "application/octet-stream" }), file.name);
    const headers = createHeaders(credential.accessToken || credential.userToken);
    delete headers["Content-Type"];
    headers["x-ds-pow-response"] = powResponse;
    const response = await fetch(`${BASE_URL}${FILE_UPLOAD_PATH}`, {
      method: "POST",
      credentials: "include",
      headers,
      body: form,
      signal,
    });
    if (response.status === 401 || response.status === 403) {
      throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
    }
    if (!response.ok) {
      throw new BridgeError("upload-failed", `DeepSeek 文件上传失败（HTTP ${response.status}）`, { retryable: true });
    }
    const body = await readJsonResponse(response, "DeepSeek 文件上传", "upload-failed");
    const fileId = unwrapBiz(body).id;
    if (typeof fileId !== "string" || !fileId) {
      throw new BridgeError("upload-failed", "DeepSeek 没有返回文件 ID", { retryable: true });
    }
    await waitForDeepSeekFile(fileId, credential, signal);
    return fileId;
  } catch (error) {
    if (signal.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
    if (
      error instanceof BridgeError
      && (error.code === "auth-required" || error.code === "rate-limit" || error.code === "aborted" || error.code === "upload-failed")
    ) {
      throw error;
    }
    throw new BridgeError("upload-failed", `DeepSeek 文件上传失败：${error instanceof Error ? error.message : "未知错误"}`, {
      cause: error,
      retryable: true,
    });
  }
}

async function waitForDeepSeekFile(fileId: string, credential: DeepSeekWebCredential, signal: AbortSignal): Promise<void> {
  const deadline = Date.now() + 30_000;
  while (Date.now() < deadline) {
    if (signal.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
    const response = await fetch(`${BASE_URL}${FILE_STATUS_PATH}?file_ids=${encodeURIComponent(fileId)}`, {
      method: "GET",
      credentials: "include",
      headers: createHeaders(credential.accessToken || credential.userToken),
      signal,
    });
    if (response.status === 401 || response.status === 403) {
      throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
    }
    if (!response.ok) {
      throw new BridgeError("upload-failed", `DeepSeek 文件解析状态查询失败（HTTP ${response.status}）`, { retryable: true });
    }
    const files = unwrapBiz(await readJsonResponse(response, "DeepSeek 文件状态", "upload-failed")).files;
    const fileRecord = Array.isArray(files)
      ? files.find((item) => item && typeof item === "object" && String((item as Record<string, unknown>).id || "") === fileId)
        || files[0]
      : undefined;
    const status =
      fileRecord && typeof fileRecord === "object"
        ? String((fileRecord as Record<string, unknown>).status || "").toUpperCase()
        : "";
    if (status === "SUCCESS" || status === "COMPLETED" || status === "PARSED") return;
    if (status === "FAILED" || status === "ERROR") {
      throw new BridgeError("upload-failed", "DeepSeek 文件解析失败", { retryable: true });
    }
    await delayWithSignal(500, signal);
  }
  throw new BridgeError("upload-failed", "DeepSeek 文件解析超时，请稍后重试", { retryable: true });
}

async function acquireDeepSeekAccessToken(
  credential: DeepSeekWebCredential,
  signal: AbortSignal,
  forceRefresh = false,
): Promise<string> {
  const cached = forceRefresh ? undefined : deepSeekAccessTokenCache.get(credential.userToken);
  if (cached && cached.expiresAt > Date.now()) return cached.value;

  const response = await fetch(`${BASE_URL}/api/v0/users/current`, {
    method: "GET",
    credentials: "include",
    headers: createHeaders(credential.userToken),
    signal,
  });
  if (response.status === 401 || response.status === 403) {
    deepSeekAccessTokenCache.delete(credential.userToken);
    throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
  }
  if (response.status === 404 || response.status === 405) return credential.userToken;
  if (!response.ok) {
    throw new BridgeError("api-unavailable", `DeepSeek 登录态刷新失败（HTTP ${response.status}）`, { retryable: true });
  }
  const body = await readJsonResponse(response, "DeepSeek 登录态刷新");
  let biz: Record<string, unknown>;
  try {
    biz = unwrapBiz(body);
  } catch (error) {
    if (error instanceof BridgeError && error.code === "auth-required") {
      deepSeekAccessTokenCache.delete(credential.userToken);
    }
    throw error;
  }
  const accessToken = biz.token;
  if (typeof accessToken !== "string" || !accessToken) {
    throw new BridgeError("api-contract", "DeepSeek 没有返回可用的短时 access token", { retryable: true });
  }
  deepSeekAccessTokenCache.set(credential.userToken, { value: accessToken, expiresAt: Date.now() + 50 * 60 * 1_000 });
  return accessToken;
}

async function createChatSession(credential: DeepSeekWebCredential, signal: AbortSignal): Promise<string> {
  const response = await fetch(`${BASE_URL}/api/v0/chat_session/create`, {
    method: "POST",
    credentials: "include",
    headers: createHeaders(credential.accessToken || credential.userToken),
    body: JSON.stringify({}),
    signal,
  });
  if (response.status === 401 || response.status === 403) {
    throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
  }
  if (!response.ok) {
    throw new BridgeError("api-unavailable", `DeepSeek 会话创建失败（HTTP ${response.status}）`, { retryable: true });
  }
  const body = await readJsonResponse(response, "DeepSeek 会话创建");
  const biz = unwrapBiz(body);
  const chatSession = biz.chat_session;
  const id = chatSession && typeof chatSession === "object" ? (chatSession as Record<string, unknown>).id : undefined;
  if (typeof id !== "string" || !id) {
    throw new BridgeError("api-contract", "DeepSeek 没有返回会话 ID", { retryable: true });
  }
  return id;
}

async function createPowChallenge(
  credential: DeepSeekWebCredential,
  signal: AbortSignal,
  targetPath = COMPLETION_PATH,
): Promise<DeepSeekPowChallenge> {
  const response = await fetch(`${BASE_URL}/api/v0/chat/create_pow_challenge`, {
    method: "POST",
    credentials: "include",
    headers: createHeaders(credential.accessToken || credential.userToken),
    body: JSON.stringify({ target_path: targetPath }),
    signal,
  });
  if (response.status === 401 || response.status === 403) {
    throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
  }
  if (!response.ok) {
    throw new BridgeError("api-unavailable", `DeepSeek PoW challenge 请求失败（HTTP ${response.status}）`, { retryable: true });
  }
  const body = await readJsonResponse(response, "DeepSeek PoW challenge");
  const challenge = unwrapBiz(body).challenge;
  if (!challenge || typeof challenge !== "object") {
    throw new BridgeError("api-contract", "DeepSeek 没有返回 PoW challenge", { retryable: true });
  }
  const value = challenge as Record<string, unknown>;
  if (
    typeof value.algorithm !== "string"
    || typeof value.challenge !== "string"
    || typeof value.difficulty !== "number"
    || !Number.isFinite(value.difficulty)
    || value.difficulty < 0
    || typeof value.salt !== "string"
    || typeof value.signature !== "string"
  ) {
    throw new BridgeError("api-contract", "DeepSeek PoW challenge 字段不完整", { retryable: true });
  }
  if (
    value.algorithm === "DeepSeekHashV1"
    && (!/^[0-9a-f]{64}$/i.test(value.challenge) || typeof value.expire_at !== "number" || !Number.isFinite(value.expire_at))
  ) {
    throw new BridgeError("api-contract", "DeepSeek PoW challenge 格式不受支持", { retryable: true });
  }
  return value as unknown as DeepSeekPowChallenge;
}

async function readJsonResponse(
  response: Response,
  label: string,
  errorCode: "api-contract" | "upload-failed" = "api-contract",
): Promise<Record<string, unknown>> {
  try {
    const value = (await response.json()) as unknown;
    if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("响应不是 JSON 对象");
    return value as Record<string, unknown>;
  } catch (error) {
    throw new BridgeError(errorCode, `${label}响应不是有效 JSON`, { cause: error, retryable: true });
  }
}

function delayWithSignal(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal.aborted) {
      reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
      return;
    }
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      signal.removeEventListener("abort", onAbort);
      reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
    };
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

function createHeaders(bearerToken: string): Record<string, string> {
  return {
    Accept: "*/*",
    "Content-Type": "application/json",
    Authorization: `Bearer ${bearerToken}`,
    Origin: BASE_URL,
    Referer: `${BASE_URL}/`,
    "x-client-version": "2.0.0",
    "x-client-platform": "web",
    "x-client-locale": typeof navigator !== "undefined" && navigator.language ? navigator.language : "en-US",
    "x-client-bundle-id": "com.deepseek.chat",
    "x-client-timezone-offset": String(-new Date().getTimezoneOffset() * 60),
  };
}

function unwrapBiz(data: Record<string, unknown>): Record<string, unknown> {
  const topLevelCode = data.code === undefined ? 0 : Number(data.code);
  if (topLevelCode !== 0) {
    if (topLevelCode === 401 || topLevelCode === 403 || topLevelCode === 40002 || topLevelCode === 40003) {
      throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
    }
    throw new BridgeError("api-contract", typeof data.msg === "string" ? data.msg : "DeepSeek Web 请求被拒绝", {
      retryable: true,
    });
  }
  const dataValue = data.data;
  const biz = dataValue && typeof dataValue === "object" ? (dataValue as Record<string, unknown>).biz_data : undefined;
  if (!biz || typeof biz !== "object") {
    throw new BridgeError("api-contract", "DeepSeek 返回结构不完整", { retryable: true });
  }
  const dataRecord = dataValue as Record<string, unknown>;
  if (dataRecord.biz_code !== undefined && Number(dataRecord.biz_code) !== 0) {
    const code = Number(dataRecord.biz_code);
    if (code === 40002 || code === 40003) {
      throw new BridgeError("auth-required", "DeepSeek Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
    }
    throw new BridgeError("api-unavailable", `DeepSeek Web 请求被拒绝（业务码 ${String(code)}）`, { retryable: true });
  }
  return biz as Record<string, unknown>;
}
