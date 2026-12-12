import { BridgeError } from "../protocol/errors";
import type { ThreadCursor } from "../protocol/types";
import type { ProviderFilePayload, ProviderRunOptions, ProviderStreamResult } from "./types";

/** Short-lived request parameters exposed by the signed-in Gemini Web page. */
export interface GeminiWebContext {
  atValue: string;
  blValue: string;
  fSid: string;
  locale: string;
  authUser: string;
  /** File-push namespace exposed by the current Gemini page. */
  pushId?: string;
  /** The account path resolved by the /app redirect, when present. */
  accountPrefix?: string;
}

export interface GeminiParsedLine {
  text: string;
  thoughts: string | null;
  conversationId?: string;
  responseId?: string;
  choiceId?: string;
}

export interface GeminiWebFileReference {
  uploadUrl: string;
  name: string;
}

export type GeminiContextSource = "auto" | "page" | "background";

export interface GeminiBuildRequestOptions {
  fileReference?: GeminiWebFileReference;
  cursor?: ThreadCursor;
  modelHash?: string;
}

export interface GeminiStreamOptions extends ProviderRunOptions {
  contextSource?: GeminiContextSource;
}

// Current Gemini Web catalog default, verified against the live reverse contract.
export const GEMINI_WEB_MODEL_HASH = "fbb127bbb056c959";
export const GEMINI_WEB_PAYLOAD_VARIANT = "minimal-v1";
const GEMINI_WEB_CAPABILITIES = [4, 5, 6, 8];
const GEMINI_WEB_MODEL_MODE = 1;

function hasValidAuthUser(value: unknown): value is string {
  return typeof value === "string" && value.trim() !== "";
}

function normalizeRequestedAuthUser(requestedUser: string | number | null | undefined): string {
  if (requestedUser === undefined || requestedUser === null) return "0";
  const normalized = String(requestedUser).trim();
  return normalized !== "" ? normalized : "0";
}

export function extractGeminiWebContext(html: string, requestedUser = "0", pageUrl?: string): GeminiWebContext {
  const atValue = extractFromHtml("SNlM0e", html) || extractFromHtml("thykhd", html);
  const blValue = extractFromHtml("cfb2h", html);
  const fSid = extractFromHtml("FdrFJe", html);
  const pushId = extractFromHtml("qKIAYe", html);
  if (!atValue || !blValue || !fSid) {
    throw new BridgeError("api-contract", "Gemini Web 请求参数缺失，页面协议可能已变化", { retryable: true });
  }
  const locale = html.match(/<html[^>]*\slang="([^"]+)"/)?.[1] || "en-US";
  const accountPrefix = extractGeminiAccountPrefix(pageUrl);
  const prefixUser = accountPrefix?.match(/^\/u\/(\d+)$/)?.[1];
  let queryUser: string | undefined;
  if (pageUrl) {
    try {
      const raw = new URL(pageUrl).searchParams.get("authuser");
      if (raw !== null && raw !== "" && /^\d+$/.test(raw)) queryUser = raw;
    } catch {
      // Ignore malformed pageUrl.
    }
  }
  const htmlUser = html.match(/data-index="(\d+)"/)?.[1];
  const authUser =
    (hasValidAuthUser(prefixUser) ? prefixUser : undefined)
    ?? queryUser
    ?? (hasValidAuthUser(htmlUser) ? htmlUser : undefined)
    ?? normalizeRequestedAuthUser(requestedUser);
  return {
    atValue,
    blValue,
    fSid,
    locale,
    authUser,
    ...(pushId ? { pushId } : {}),
    ...(accountPrefix ? { accountPrefix } : {}),
  };
}

/** Build the compact Gemini StreamGenerate payload with optional multi-turn cursor [cid, rid, rcid]. */
export function buildGeminiRequestPayload(
  prompt: string,
  fileReference?: GeminiWebFileReference,
  cursor?: ThreadCursor,
): unknown[] {
  const messageContent = fileReference
    ? [prompt, 0, null, [[[fileReference.uploadUrl], fileReference.name]]]
    : [prompt];
  const contextTuple = [
    cursor?.conversationId ?? "",
    cursor?.responseId ?? "",
    cursor?.choiceId ?? "",
  ];
  return [messageContent, null, contextTuple];
}

export function buildGeminiWebRequest(
  prompt: string,
  context: GeminiWebContext,
  options: GeminiBuildRequestOptions = {},
): { url: string; init: RequestInit } {
  const requestId = generateRequestId();
  const modelHash = options.modelHash ?? GEMINI_WEB_MODEL_HASH;
  const requestPayload = buildGeminiRequestPayload(prompt, options.fileReference, options.cursor);
  const fReq = JSON.stringify([null, JSON.stringify(requestPayload)]);

  const modelHeader: unknown[] = [];
  modelHeader[0] = 1;
  modelHeader[4] = modelHash;
  modelHeader[7] = 0;
  modelHeader[8] = GEMINI_WEB_CAPABILITIES;
  modelHeader[11] = GEMINI_WEB_MODEL_MODE;
  modelHeader[14] = GEMINI_WEB_MODEL_MODE;
  modelHeader[15] = 1;
  modelHeader[16] = requestId;

  const query = new URLSearchParams({
    bl: context.blValue,
    "f.sid": context.fSid,
    hl: context.locale || "en-US",
    _reqid: String(Math.floor(Math.random() * 900_000) + 100_000),
    rt: "c",
  });
  const resolvedAuthUser = hasValidAuthUser(context.authUser) ? context.authUser.trim() : "0";
  const accountPrefix = resolvedAuthUser !== "0" ? `/u/${resolvedAuthUser}` : "";
  const headers: Record<string, string> = {
    "Content-Type": "application/x-www-form-urlencoded;charset=UTF-8",
    "X-Same-Domain": "1",
    "x-goog-ext-525001261-jspb": JSON.stringify(modelHeader),
    "x-goog-ext-525005358-jspb": JSON.stringify([requestId, 1]),
    "x-goog-ext-73010989-jspb": "[0]",
    "x-goog-ext-73010990-jspb": "[0,0,0]",
    Origin: "https://gemini.google.com",
    Referer: `https://gemini.google.com${accountPrefix}/app`,
  };
  if (resolvedAuthUser !== "0") headers["X-Goog-AuthUser"] = resolvedAuthUser;

  return {
    url: `https://gemini.google.com${accountPrefix}/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate?${query.toString()}`,
    init: {
      method: "POST",
      headers,
      credentials: "include",
      body: new URLSearchParams({ at: context.atValue, "f.req": fReq }),
    },
  };
}

export async function streamGeminiWebRpc(
  prompt: string,
  signal: AbortSignal,
  onUpdate: (update: GeminiParsedLine) => void,
  authUser = "0",
  options: GeminiStreamOptions = {},
): Promise<ProviderStreamResult> {
  const contextSource = options.contextSource || "auto";
  const context = contextSource === "background"
    ? await fetchGeminiWebContext(signal, authUser)
    : await getOrFetchGeminiContext(signal, authUser, contextSource);
  const fileReference = options.file ? await uploadGeminiWebFile(options.file, context, signal) : undefined;
  const request = buildGeminiWebRequest(prompt, context, {
    fileReference,
    cursor: options.cursor,
    modelHash: GEMINI_WEB_MODEL_HASH,
  });

  let response: Response;
  try {
    response = await fetch(request.url, { ...request.init, signal });
  } catch (error) {
    if (signal.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
    throw new BridgeError("api-unavailable", "Gemini StreamGenerate 网络请求失败", { cause: error, retryable: true });
  }
  if (response.status === 401 || response.status === 403) {
    throw new BridgeError("auth-required", "Gemini Web 登录态已失效，请在扩展设置页重新登录", { retryable: true });
  }
  if (response.status === 429) {
    throw new BridgeError("rate-limit", "Gemini Web 请求过于频繁，请稍后重试", { retryable: true });
  }
  if (!response.ok) {
    throw new BridgeError("api-unavailable", `Gemini Web 请求失败（HTTP ${response.status}）`, { retryable: true });
  }

  const result = await readGeminiWebResponseWithUpdates(response, signal, onUpdate);
  const conversationId = result.conversationId || options.cursor?.conversationId;
  const responseId = result.responseId;
  const choiceId = result.choiceId;
  const externalUrl = conversationId ? geminiConversationUrl(conversationId) : undefined;

  return {
    fullText: result.fullText,
    ...(externalUrl ? { externalUrl } : {}),
    cursor: {
      provider: "gemini-web",
      ...(conversationId ? { conversationId } : {}),
      ...(responseId ? { responseId } : {}),
      ...(choiceId ? { choiceId } : {}),
      ...(externalUrl ? { externalUrl } : {}),
    },
  };
}

export async function uploadGeminiWebFile(
  file: ProviderFilePayload,
  context: GeminiWebContext,
  signal: AbortSignal,
): Promise<GeminiWebFileReference> {
  try {
    const form = new FormData();
    form.append("file", new Blob([new Uint8Array(file.data)], { type: file.mimeType || "application/octet-stream" }), file.name);
    const response = await fetch("https://content-push.googleapis.com/upload", {
      method: "POST",
      credentials: "include",
      headers: {
        Origin: "https://gemini.google.com",
        Referer: "https://gemini.google.com/",
        "X-Tenant-Id": "bard-storage",
        "Push-ID": context.pushId || "feeds/mcudyrk2a4khkz",
      },
      body: form,
      signal,
    });
    if (response.status === 401 || response.status === 403) {
      throw new BridgeError("auth-required", "Gemini Web 文件上传需要有效登录态，请在扩展设置页重新登录", { retryable: true });
    }
    if (!response.ok) {
      throw new BridgeError("upload-failed", `Gemini 文件上传失败（HTTP ${response.status}）`, { retryable: true });
    }
    const raw = (await response.text()).trim();
    const uploadUrl = parseGeminiUploadResponse(raw);
    if (!uploadUrl) throw new BridgeError("upload-failed", "Gemini 没有返回文件引用", { retryable: true });
    return { uploadUrl, name: file.name };
  } catch (error) {
    if (signal.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
    if (
      error instanceof BridgeError
      && (error.code === "auth-required" || error.code === "rate-limit" || error.code === "aborted" || error.code === "upload-failed")
    ) {
      throw error;
    }
    throw new BridgeError("upload-failed", `Gemini 文件上传失败：${error instanceof Error ? error.message : "未知错误"}`, {
      cause: error,
      retryable: true,
    });
  }
}

function parseGeminiUploadResponse(raw: string): string {
  if (!raw) return "";
  try {
    const value = JSON.parse(raw) as unknown;
    if (typeof value === "string") return value.trim();
    if (value && typeof value === "object") {
      const record = value as Record<string, unknown>;
      for (const key of ["url", "upload_url", "path", "file_url"]) {
        if (typeof record[key] === "string" && record[key]) return record[key];
      }
    }
  } catch {
    // Plain text file reference.
  }
  return raw;
}

export async function fetchGeminiPageContext(requestedUser: string | null | undefined = "0"): Promise<GeminiWebContext> {
  if (typeof chrome === "undefined" || !chrome.tabs?.query || !chrome.scripting?.executeScript) {
    throw new BridgeError("api-unavailable", "当前环境不支持读取浏览器页面上下文", { retryable: true });
  }
  const expectedAuthUser = normalizeRequestedAuthUser(requestedUser);
  const tabs = await chrome.tabs.query({ url: "https://gemini.google.com/*" });
  if (!Array.isArray(tabs) || tabs.length === 0) {
    throw new BridgeError("api-unavailable", "未找到已打开的 Gemini 页面", { retryable: true });
  }

  const getTabAuthUser = (url: string | undefined): string | undefined => {
    if (!url) return undefined;
    const prefix = extractGeminiAccountPrefix(url);
    if (prefix) return prefix.match(/^\/u\/(\d+)$/)?.[1];
    try {
      const queryUser = new URL(url).searchParams.get("authuser");
      if (queryUser !== null && queryUser !== "" && /^\d+$/.test(queryUser)) return queryUser;
    } catch {
      return undefined;
    }
    return "0";
  };

  // Strict Google account isolation: NEVER fall back to a tab belonging to a different authUser.
  const matchingTabs = tabs.filter((tab) => getTabAuthUser(tab.url) === expectedAuthUser);
  const activeTab = matchingTabs.find((tab) => tab.active) ?? matchingTabs[0];

  if (typeof activeTab?.id !== "number") {
    throw new BridgeError(
      "api-unavailable",
      `未找到账号 u/${expectedAuthUser} 对应的已打开 Gemini 页面`,
      { retryable: true },
    );
  }

  const result = await chrome.scripting.executeScript({
    target: { tabId: activeTab.id },
    world: "MAIN",
    func: extractGeminiPageContextInTab,
    args: [expectedAuthUser],
  });
  const tabContext = result[0]?.result as GeminiWebContext | null;
  if (tabContext && tabContext.atValue && tabContext.blValue && tabContext.fSid) {
    const tabAuthUser = hasValidAuthUser(tabContext.authUser) ? tabContext.authUser.trim() : undefined;
    if (tabAuthUser === undefined || tabAuthUser !== expectedAuthUser) {
      throw new BridgeError(
        "auth-required",
        `Gemini 页面账号是 ${tabAuthUser ?? "unknown"}，与请求的账号 ${expectedAuthUser} 不一致`,
        { retryable: true },
      );
    }
    return {
      ...tabContext,
      authUser: tabAuthUser,
    };
  }
  throw new BridgeError("api-contract", "Gemini 页面未提供完整请求参数", { retryable: true });
}

export async function getOrFetchGeminiContext(
  signal: AbortSignal,
  requestedUser = "0",
  source: GeminiContextSource = "auto",
): Promise<GeminiWebContext> {
  if (source !== "background") {
    try {
      return await fetchGeminiPageContext(requestedUser);
    } catch (error) {
      if (source === "page") throw error;
    }
  }
  return fetchGeminiWebContext(signal, requestedUser);
}

function extractGeminiPageContextInTab(requestedUser: string): GeminiWebContext | null {
  try {
    if (location.origin !== "https://gemini.google.com" || location.pathname.includes("ServiceLogin")) {
      return null;
    }
    const wizData = (window as unknown as { WIZ_global_data?: Record<string, string> }).WIZ_global_data;
    const outerHtml = document.documentElement?.outerHTML || "";
    const extractToken = (key: string): string | undefined => {
      if (wizData && typeof wizData[key] === "string" && wizData[key].trim()) {
        return wizData[key].trim();
      }
      return (
        new RegExp(`"${key}"\\s*:\\s*"([^"]+)"`).exec(outerHtml)?.[1]
        || new RegExp(`'${key}'\\s*:\\s*'([^']+)'`).exec(outerHtml)?.[1]
        || new RegExp(`["']?${key}["']?\\s*:\\s*["']([^"']+)["']`).exec(outerHtml)?.[1]
        || new RegExp(`\\[\\s*["']${key}["']\\s*,\\s*["']([^"']+)["']\\s*\\]`).exec(outerHtml)?.[1]
      );
    };
    const atValue = extractToken("SNlM0e") || extractToken("thykhd");
    const blValue = extractToken("cfb2h");
    const fSid = extractToken("FdrFJe");
    const pushId = extractToken("qKIAYe");
    if (!atValue || !blValue || !fSid) return null;

    const locale = document.documentElement?.lang || "en-US";
    const queryAuthUser = new URL(location.href).searchParams.get("authuser");
    const validQueryAuthUser =
      queryAuthUser !== null && queryAuthUser !== "" && /^\d+$/.test(queryAuthUser) ? queryAuthUser : undefined;
    const pathAuthUser = /\/u\/(\d+)(?:\/|$)/.exec(location.pathname)?.[1];
    const htmlAuthUser = /data-index="(\d+)"/.exec(outerHtml)?.[1];
    const requestedAuthUser =
      requestedUser !== undefined && requestedUser !== null && requestedUser !== "" && /^\d+$/.test(requestedUser)
        ? requestedUser
        : undefined;
    const currentAccount =
      (pathAuthUser !== undefined && pathAuthUser !== "" ? pathAuthUser : undefined)
      ?? validQueryAuthUser
      ?? (htmlAuthUser !== undefined && htmlAuthUser !== "" ? htmlAuthUser : undefined)
      ?? requestedAuthUser
      ?? "0";
    const accountPrefix = currentAccount !== "0" ? `/u/${currentAccount}` : "";

    return {
      atValue,
      blValue,
      fSid,
      locale,
      authUser: currentAccount,
      ...(pushId ? { pushId } : {}),
      ...(accountPrefix ? { accountPrefix } : {}),
    };
  } catch {
    return null;
  }
}

export async function fetchGeminiWebContext(
  signal: AbortSignal,
  requestedUser: string | null | undefined = "0",
): Promise<GeminiWebContext> {
  const expectedAuthUser = normalizeRequestedAuthUser(requestedUser);
  const accountPrefix = expectedAuthUser !== "0" ? `/u/${expectedAuthUser}` : "";
  let response: Response;
  try {
    response = await fetch(`https://gemini.google.com${accountPrefix}/app`, {
      method: "GET",
      credentials: "include",
      headers: { Accept: "text/html" },
      signal,
    });
  } catch (error) {
    if (signal.aborted) throw error;
    throw new BridgeError(
      "api-unavailable",
      "无法建立 Gemini 后端连接。请先在浏览器中打开 https://gemini.google.com 页面",
      { cause: error, retryable: true },
    );
  }
  if (response.status === 401 || response.status === 403) {
    throw new BridgeError("auth-required", "Gemini Web 当前未登录，请在扩展设置页重新登录", { retryable: true });
  }
  if (!response.ok) {
    throw new BridgeError("api-unavailable", `无法读取 Gemini Web 页面（HTTP ${response.status}）`, { retryable: true });
  }
  const html = await response.text();
  if (response.url?.includes("google.com/sorry")) {
    throw new BridgeError(
      "auth-required",
      "Google 触发了人机验证，请在浏览器中打开 https://gemini.google.com 完成验证",
      { retryable: true },
    );
  }
  if (new URL(response.url || `https://gemini.google.com${accountPrefix}/app`).origin !== "https://gemini.google.com") {
    throw new BridgeError("auth-required", "Gemini Web 当前未登录，请在扩展设置页重新登录", { retryable: true });
  }
  if (looksLikeGeminiLoginPage(html) && !hasGeminiWebContext(html)) {
    throw new BridgeError("auth-required", "Gemini Web 当前未登录，请在扩展设置页重新登录", { retryable: true });
  }
  const context = extractGeminiWebContext(html, expectedAuthUser, response.url);
  if (context.authUser !== expectedAuthUser) {
    throw new BridgeError(
      "auth-required",
      `Gemini Web 当前页面是账号 ${context.authUser}，已保存账号 ${expectedAuthUser}，请重新登录绑定`,
      { retryable: true },
    );
  }
  return context;
}

export async function readGeminiWebResponse(response: Response): Promise<string> {
  const result = await readGeminiWebResponseWithUpdates(response, undefined, () => undefined);
  return result.fullText.trim();
}

async function readGeminiWebResponseWithUpdates(
  response: Response,
  signal: AbortSignal | undefined,
  onUpdate: (update: GeminiParsedLine) => void,
): Promise<{
  fullText: string;
  conversationId?: string;
  responseId?: string;
  choiceId?: string;
  protocolCodes: number[];
}> {
  if (!response.body) {
    throw new BridgeError("api-contract", "Gemini Web 返回了空响应流", { retryable: true });
  }
  const MAX_LOGIN_SAMPLE_LENGTH = 16_384;
  const reader = response.body.getReader();
  const decoder = new TextDecoder("utf-8");
  let buffer = "";
  let prefixSample = "";
  let latestText = "";
  let conversationId: string | undefined;
  let responseId: string | undefined;
  let choiceId: string | undefined;
  let firstChunk = true;
  const protocolCodes: number[] = [];

  const processLine = (line: string): void => {
    const protocolError = parseGeminiProtocolErrorCode(line);
    if (protocolError !== undefined) protocolCodes.push(protocolError);
    const parsed = parseGeminiLine(line);
    if (parsed) {
      if (parsed.conversationId) conversationId = parsed.conversationId;
      if (parsed.responseId) responseId = parsed.responseId;
      if (parsed.choiceId) choiceId = parsed.choiceId;
      if (parsed.text) {
        latestText = parsed.text;
        onUpdate({
          ...parsed,
          text: latestText,
          ...(conversationId ? { conversationId } : {}),
          ...(responseId ? { responseId } : {}),
          ...(choiceId ? { choiceId } : {}),
        });
      }
    }
  };

  try {
    while (true) {
      if (signal?.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = decoder.decode(value, { stream: true });
      if (prefixSample.length < MAX_LOGIN_SAMPLE_LENGTH) {
        prefixSample += chunk.slice(0, MAX_LOGIN_SAMPLE_LENGTH - prefixSample.length);
      }
      if (firstChunk) {
        firstChunk = false;
        if (looksLikeGeminiLoginPage(prefixSample)) {
          throw new BridgeError("auth-required", "Gemini Web 当前未登录，请在扩展设置页重新登录", { retryable: true });
        }
      }
      buffer += chunk;
      let newlineIndex = buffer.indexOf("\n");
      while (newlineIndex !== -1) {
        const line = buffer.slice(0, newlineIndex);
        buffer = buffer.slice(newlineIndex + 1);
        processLine(line);
        newlineIndex = buffer.indexOf("\n");
      }
    }
    const tail = decoder.decode();
    if (tail && prefixSample.length < MAX_LOGIN_SAMPLE_LENGTH) {
      prefixSample += tail.slice(0, MAX_LOGIN_SAMPLE_LENGTH - prefixSample.length);
    }
    buffer += tail;
    if (buffer.trim()) processLine(buffer);
  } finally {
    reader.releaseLock();
  }

  if (!latestText.trim()) {
    if (looksLikeGeminiLoginPage(prefixSample)) {
      throw new BridgeError("auth-required", "Gemini Web 当前未登录，请在扩展设置页重新登录", { retryable: true });
    }
    const protocolSuffix = protocolCodes.length > 0 ? `（协议码 ${protocolCodes[0]}）` : "";
    throw new BridgeError("api-contract", `Gemini Web 响应为空或格式暂不支持${protocolSuffix}`, {
      retryable: true,
      ...(conversationId ? { externalUrl: geminiConversationUrl(conversationId) } : {}),
    });
  }

  return { fullText: latestText, conversationId, responseId, choiceId, protocolCodes };
}

export function parseGeminiLine(line: string): GeminiParsedLine | null {
  try {
    const cleanLine = line.replace(/^\)\]\}'/, "").trim();
    if (!cleanLine) return null;
    const root = JSON.parse(cleanLine) as unknown;
    if (!Array.isArray(root)) return null;

    let text = "";
    let thoughts: string | null = null;
    let conversationId: string | undefined;
    let responseId: string | undefined;
    let choiceId: string | undefined;

    for (const envelopeEntry of root) {
      if (!Array.isArray(envelopeEntry) || typeof envelopeEntry[2] !== "string") continue;
      let payload: unknown;
      try {
        payload = JSON.parse(envelopeEntry[2]) as unknown;
      } catch {
        continue;
      }
      if (!Array.isArray(payload)) continue;
      const ids = Array.isArray(payload[1]) ? payload[1] : [];
      if (typeof ids[0] === "string" && ids[0]) conversationId = ids[0];
      if (typeof ids[1] === "string" && ids[1]) responseId = ids[1];
      if (!Array.isArray(payload[4])) continue;
      const candidate = (payload[4] as unknown[]).find(
        (entry): entry is unknown[] => Array.isArray(entry) && typeof entry[1] !== "undefined",
      );
      if (!candidate) continue;
      const textNode = candidate[1];
      const entryText = Array.isArray(textNode)
        ? textNode.filter((part): part is string => typeof part === "string").join("")
        : typeof textNode === "string"
          ? textNode
          : "";
      if (entryText) text = entryText;
      const thoughtNode = candidate[37];
      const entryThoughts =
        Array.isArray(thoughtNode) && Array.isArray(thoughtNode[0]) && typeof thoughtNode[0][0] === "string"
          ? thoughtNode[0][0]
          : null;
      if (entryThoughts !== null) thoughts = entryThoughts;
      if (typeof candidate[0] === "string" && candidate[0]) choiceId = candidate[0];
    }

    if (text || thoughts || conversationId || responseId || choiceId) {
      return {
        text,
        thoughts,
        ...(conversationId ? { conversationId } : {}),
        ...(responseId ? { responseId } : {}),
        ...(choiceId ? { choiceId } : {}),
      };
    }
  } catch {
    // Ignore metadata lines that are not chat payloads.
  }
  return null;
}

export function parseGeminiProtocolErrorCode(line: string): number | undefined {
  try {
    const cleanLine = line.replace(/^\)\]\}'/, "").trim();
    if (!cleanLine) return undefined;
    const root = JSON.parse(cleanLine) as unknown;
    if (!Array.isArray(root)) return undefined;
    for (const entry of root) {
      if (!Array.isArray(entry) || entry[0] !== "e") continue;
      const code = entry[4] ?? entry.at(-1);
      if (typeof code === "number") return code;
    }
  } catch {
    // Metadata and partial chunks are ignored.
  }
  return undefined;
}

export function extractFromHtml(variableName: string, html: string): string | undefined {
  if (!html) return undefined;
  const decodeJsString = (value: string): string => {
    let decoded = "";
    for (let index = 0; index < value.length; index += 1) {
      if (value[index] !== "\\" || index === value.length - 1) {
        decoded += value[index];
        continue;
      }
      const escaped = value[++index];
      if (escaped === "u") {
        const unicode = value.slice(index + 1, index + 5);
        if (/^[0-9a-f]{4}$/i.test(unicode)) {
          decoded += String.fromCharCode(Number.parseInt(unicode, 16));
          index += 4;
          continue;
        }
      }
      if (escaped === "x") {
        const hex = value.slice(index + 1, index + 3);
        if (/^[0-9a-f]{2}$/i.test(hex)) {
          decoded += String.fromCharCode(Number.parseInt(hex, 16));
          index += 2;
          continue;
        }
      }
      const escapedCharacters: Record<string, string> = { b: "\b", f: "\f", n: "\n", r: "\r", t: "\t", v: "\v" };
      decoded += escapedCharacters[escaped] ?? escaped;
    }
    return decoded;
  };
  const keyPattern = "(?:[\"']" + variableName + "[\"']|\\b" + variableName + "\\b)";
  const sourceVariants = [html, html.replace(/\\(["'])/g, "$1")];
  const patterns = [
    new RegExp(keyPattern + "\\s*(?::|=)\\s*\"((?:\\\\.|[^\"\\\\])*)\""),
    new RegExp(keyPattern + "\\s*(?::|=)\\s*'((?:\\\\.|[^'\\\\])*)'"),
    new RegExp("\\[\\s*[\"']" + variableName + "[\"']\\s*,\\s*\"((?:\\\\.|[^\"\\\\])*)\""),
    new RegExp("\\[\\s*[\"']" + variableName + "[\"']\\s*,\\s*'((?:\\\\.|[^'\\\\])*)'"),
  ];
  for (const variant of sourceVariants) {
    for (const pattern of patterns) {
      const raw = pattern.exec(variant)?.[1];
      const value = raw ? decodeJsString(raw).trim() : "";
      if (value) return value;
    }
  }
  return undefined;
}

function hasGeminiWebContext(html: string): boolean {
  return Boolean(
    (extractFromHtml("SNlM0e", html) || extractFromHtml("thykhd", html))
    && extractFromHtml("cfb2h", html)
    && extractFromHtml("FdrFJe", html),
  );
}

function extractGeminiAccountPrefix(pageUrl: string | undefined): string | undefined {
  if (!pageUrl) return undefined;
  try {
    const match = new URL(pageUrl).pathname.match(/(\/u\/\d+)(?:\/|$)/);
    return match?.[1];
  } catch {
    return undefined;
  }
}

export function stripGeminiConversationPrefix(value: string): string {
  return value.replace(/^c_/, "");
}

export function geminiConversationUrl(value: string): string {
  return `https://gemini.google.com/app/${encodeURIComponent(stripGeminiConversationPrefix(value))}`;
}

function generateRequestId(): string {
  if (globalThis.crypto?.randomUUID) return globalThis.crypto.randomUUID().toUpperCase();
  return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
    .replace(/[xy]/g, (placeholder) => {
      const randomNibble = Math.floor(Math.random() * 16);
      const value = placeholder === "x" ? randomNibble : (randomNibble & 0x3) | 0x8;
      return value.toString(16);
    })
    .toUpperCase();
}

function looksLikeGeminiLoginPage(value: string): boolean {
  const lower = value.toLowerCase();
  return (
    (lower.includes("servicelogin") || lower.includes("identifier"))
    && (lower.includes("sign in") || lower.includes("signin") || lower.includes("登录"))
  );
}
