import { BridgeError } from "../protocol/errors";
import { abortableDelay, throwIfAborted, withAbort } from "./abort";
import { readSseStream } from "./sse";
import type { ProviderFilePayload, ProviderRunOptions, ProviderStreamResult } from "./types";

export interface KimiTokens {
  accessToken?: string;
  refreshToken?: string;
}

export interface KimiClientOptions {
  tokens: KimiTokens;
  onTokensRefreshed: (tokens: KimiTokens) => Promise<void>;
}

const KIMI_BASE_URL = "https://www.kimi.com";
const refreshFlights = new Map<string, Promise<KimiTokens>>();

export function kimiConversationUrl(chatId: string): string {
  return `${KIMI_BASE_URL}/chat/${encodeURIComponent(chatId)}`;
}

export class KimiClient {
  private accessToken?: string;
  private refreshToken?: string;
  private refreshPromise?: Promise<void>;
  private readonly onTokensRefreshed: (tokens: KimiTokens) => Promise<void>;

  constructor(options: KimiClientOptions) {
    this.accessToken = options.tokens.accessToken;
    this.refreshToken = options.tokens.refreshToken;
    this.onTokensRefreshed = options.onTokensRefreshed;
  }

  async testConnection(signal?: AbortSignal): Promise<void> {
    if (this.refreshToken) {
      await withAbort(this.refreshAccessToken(), signal);
    } else if (this.accessToken) {
      await this.createChat(signal);
    } else {
      throw new BridgeError("auth-required", "未提供 Kimi 登录凭证，请在扩展设置页登录");
    }
  }

  async createChat(signal?: AbortSignal): Promise<{ id: string }> {
    const body = await this.requestJson<{ id?: string }>("/api/chat", {
      method: "POST",
      body: JSON.stringify({ is_example: false, name: "Meeting Copilot" }),
      signal,
    });
    if (!body.id) throw new BridgeError("api-contract", "Kimi 没有返回会话 ID");
    return { id: body.id };
  }

  async uploadFile(file: ProviderFilePayload, signal?: AbortSignal): Promise<{ id: string }> {
    const safeName = file.name.replace(/[\\/:*?"<>|\u0000-\u001f]/g, "_").trim().slice(0, 80) || "document.txt";
    const blob = new Blob([new Uint8Array(file.data)], { type: file.mimeType || "application/octet-stream" });
    const formData = new FormData();
    formData.append("file", blob, safeName);

    try {
      const body = await this.requestJson<{ file?: { id?: string } }>("/apiv2-files/file/upload", {
        method: "POST",
        body: formData,
        signal,
      });
      if (body.file?.id) return { id: body.file.id };
    } catch (error) {
      if (signal?.aborted) throw error;
      if (error instanceof BridgeError && (error.code === "auth-required" || error.code === "rate-limit")) {
        throw error;
      }
      return this.uploadFileLegacy(file, safeName, signal);
    }
    throw new BridgeError("upload-failed", "Kimi 没有返回上传文件 ID");
  }

  private async uploadFileLegacy(
    file: ProviderFilePayload,
    safeName: string,
    signal?: AbortSignal,
  ): Promise<{ id: string }> {
    const presign = await this.requestJson<{ url?: string; object_name?: string }>("/api/pre-sign-url", {
      method: "POST",
      body: JSON.stringify({ action: "file", name: safeName }),
      signal,
    });
    if (!presign.url || !presign.object_name) {
      throw new BridgeError("upload-failed", "Kimi 预签名响应不完整");
    }
    const uploadResponse = await fetch(presign.url, {
      method: "PUT",
      body: new Blob([new Uint8Array(file.data)], { type: file.mimeType || "application/octet-stream" }),
      signal,
    });
    if (!uploadResponse.ok) {
      throw new BridgeError("upload-failed", `Kimi 文件上传失败（HTTP ${uploadResponse.status}）`, { retryable: true });
    }
    const registered = await this.requestJson<{ id?: string }>("/api/file", {
      method: "POST",
      body: JSON.stringify({ type: "file", name: safeName, object_name: presign.object_name }),
      signal,
    });
    if (!registered.id) throw new BridgeError("upload-failed", "Kimi 没有返回文件 ID");
    return { id: registered.id };
  }

  async waitForParse(fileId: string, signal: AbortSignal, maxWaitMs = 60_000): Promise<string> {
    const startTime = Date.now();
    let rpcAvailable = true;

    while (Date.now() - startTime < maxWaitMs) {
      throwIfAborted(signal);
      if (rpcAvailable) {
        try {
          const body = await this.requestJson<{
            progresses?: Array<{
              file_id?: string;
              fileId?: string;
              status?: string;
              error?: { message?: string; detail?: string };
            }>;
          }>("/apiv2-files/kimi.gateway.file.v1.FileService/GetFileParseProgress", {
            method: "POST",
            body: JSON.stringify({ file_ids: [fileId] }),
            signal,
          });

          const progress = body.progresses?.find((p) => (p.file_id || p.fileId) === fileId) ?? body.progresses?.[0];
          if (progress?.status) {
            const status = progress.status.toUpperCase();
            if (status.includes("SUCCESS") || status.includes("PARSED") || status === "DONE") {
              return "parsed";
            }
            if (status.includes("FAIL") || status.includes("ERROR")) {
              const detail = progress.error?.message || progress.error?.detail;
              throw new BridgeError("upload-failed", `Kimi 文件解析失败${detail ? `（${detail}）` : ""}`);
            }
          }
        } catch (error) {
          if (error instanceof BridgeError && (error.code === "upload-failed" || error.code === "auth-required")) {
            throw error;
          }
          if (error instanceof BridgeError && error.message.includes("404")) {
            rpcAvailable = false;
          } else {
            const isTransient = error instanceof BridgeError && error.retryable;
            if (!isTransient) throw error;
          }
        }
      }

      if (!rpcAvailable) {
        return this.waitForParseSse(fileId, signal);
      }

      await abortableDelay(1_000, signal);
    }
    throw new BridgeError("upload-failed", "Kimi 文件解析超时");
  }

  private async waitForParseSse(fileId: string, signal: AbortSignal, timeoutMs = 30_000): Promise<string> {
    throwIfAborted(signal);
    const sseController = new AbortController();
    const timeoutId = setTimeout(() => {
      sseController.abort(new BridgeError("upload-failed", "Kimi 文件解析流等待超时"));
    }, timeoutMs);
    const onAbort = () => sseController.abort(signal.reason ?? new DOMException("Aborted", "AbortError"));
    signal.addEventListener("abort", onAbort, { once: true });

    try {
      const response = await this.requestStream("/api/file/parse_process", {
        method: "POST",
        body: JSON.stringify({ ids: [fileId] }),
        signal: sseController.signal,
      });
      if (!response.body) throw new BridgeError("upload-failed", "Kimi 没有返回文件解析流");
      for await (const event of readSseStream(response.body, sseController.signal)) {
        if (!event.data || !event.data.trim()) continue;
        let payload: Record<string, unknown>;
        try {
          payload = JSON.parse(event.data) as Record<string, unknown>;
        } catch {
          continue;
        }
        const fileScoped = payload[fileId] && typeof payload[fileId] === "object"
          ? (payload[fileId] as Record<string, unknown>)
          : undefined;
        const dataRecord = payload.data && typeof payload.data === "object"
          ? (payload.data as Record<string, unknown>)
          : undefined;
        const status =
          payload.status && payload.status !== "parsing"
            ? payload.status
            : (fileScoped?.status ?? dataRecord?.status ?? payload.file_status);
        if (status && status !== "parsing") {
          const upper = String(status).toUpperCase();
          if (upper.includes("SUCCESS") || upper.includes("PARSED") || upper === "DONE") {
            return "parsed";
          }
          const detail = payload.detail || payload.message || payload.error || payload.reason || fileScoped?.error;
          throw new BridgeError("upload-failed", `Kimi 文件解析状态：${String(status)}${detail ? `（${String(detail)}）` : ""}`);
        }
      }
      throw new BridgeError("upload-failed", "Kimi 文件解析流提前结束");
    } finally {
      clearTimeout(timeoutId);
      signal.removeEventListener("abort", onAbort);
    }
  }

  async *sendMessage(
    chatId: string,
    prompt: string,
    fileId: string | undefined,
    signal: AbortSignal,
  ): AsyncGenerator<{ type: "message"; data: string } | { type: "urls"; data: unknown[] }> {
    const response = await this.requestStream(`/api/chat/${encodeURIComponent(chatId)}/completion/stream`, {
      method: "POST",
      body: JSON.stringify({
        messages: [{ role: "user", content: prompt }],
        refs: fileId ? [fileId] : [],
        use_search: false,
      }),
      signal,
    });
    if (!response.body) throw new BridgeError("api-contract", "Kimi 没有返回消息流");
    for await (const event of readSseStream(response.body, signal)) {
      if (!event.data || event.data === "[DONE]") continue;
      const payload = parseJson(event.data) as Record<string, unknown>;
      if (payload?.event === "cmpl" && typeof payload.text === "string") {
        yield { type: "message", data: payload.text };
      } else if (
        payload?.event === "content"
        && payload.msg
        && typeof payload.msg === "object"
        && Array.isArray((payload.msg as Record<string, unknown>).url_refs)
      ) {
        yield { type: "urls", data: (payload.msg as Record<string, unknown>).url_refs as unknown[] };
      } else if (payload?.event === "all_done") {
        break;
      }
    }
  }

  private async requestJson<T>(path: string, init: RequestInit): Promise<T> {
    const response = await this.request(path, init);
    const body = await response.text();
    if (!response.ok) throw this.errorFromResponse(response.status, body);
    return parseJson(body) as T;
  }

  private async requestStream(path: string, init: RequestInit): Promise<Response> {
    const response = await this.request(path, init);
    if (!response.ok) {
      const body = await response.text().catch(() => "");
      throw this.errorFromResponse(response.status, body);
    }
    return response;
  }

  private async request(path: string, init: RequestInit): Promise<Response> {
    const signal = init.signal ?? undefined;
    await withAbort(this.ensureAccessToken(), signal);
    const execute = () => {
      const defaultHeaders: Record<string, string> = {
        Referer: `${KIMI_BASE_URL}/`,
        Authorization: `Bearer ${this.accessToken}`,
      };
      if (!(init.body instanceof FormData)) {
        defaultHeaders["Content-Type"] = "application/json";
      }
      return fetch(`${KIMI_BASE_URL}${path}`, {
        ...init,
        headers: {
          ...defaultHeaders,
          ...init.headers,
        },
      });
    };
    const response = await execute();
    if (response.status !== 401) return response;
    await response.body?.cancel().catch(() => undefined);
    if (!this.refreshToken) {
      throw new BridgeError("auth-required", "Kimi 登录凭证已失效，请在扩展设置页重新登录");
    }
    await withAbort(this.refreshAccessToken(), signal);
    return execute();
  }

  private async ensureAccessToken(): Promise<void> {
    if (!this.accessToken) {
      if (this.refreshToken) {
        await this.refreshAccessToken();
      } else {
        throw new BridgeError("auth-required", "未提供 Kimi 登录凭据，请先登录");
      }
    }
  }

  private async refreshAccessToken(): Promise<void> {
    if (this.refreshPromise) return this.refreshPromise;
    const refreshToken = this.refreshToken;
    if (!refreshToken) {
      throw new BridgeError("auth-required", "缺少 Kimi refresh_token，请重新登录");
    }
    let flight = refreshFlights.get(refreshToken);
    if (!flight) {
      flight = (async () => {
        const response = await fetch(`${KIMI_BASE_URL}/api/auth/token/refresh`, {
          headers: { Authorization: `Bearer ${refreshToken}` },
        });
        const body = await response.text().catch(() => "");
        if (!response.ok) throw this.errorFromResponse(response.status, body);
        const parsed = parseJson(body) as Record<string, unknown>;
        if (typeof parsed.access_token !== "string" || typeof parsed.refresh_token !== "string") {
          throw new BridgeError("auth-required", "Kimi 刷新 Token 响应不完整，请重新登录");
        }
        const tokens = { accessToken: parsed.access_token, refreshToken: parsed.refresh_token };
        await this.onTokensRefreshed(tokens);
        return tokens;
      })();
      refreshFlights.set(refreshToken, flight);
      flight.then(
        () => {
          if (refreshFlights.get(refreshToken) === flight) refreshFlights.delete(refreshToken);
        },
        () => {
          if (refreshFlights.get(refreshToken) === flight) refreshFlights.delete(refreshToken);
        },
      );
    }
    this.refreshPromise = flight
      .then((tokens) => {
        this.accessToken = tokens.accessToken;
        this.refreshToken = tokens.refreshToken;
      })
      .finally(() => {
        this.refreshPromise = undefined;
      });
    return this.refreshPromise;
  }

  private errorFromResponse(status: number, body: string): BridgeError {
    if (status === 401 || status === 403) {
      return new BridgeError("auth-required", "Kimi 登录态已失效，请在扩展设置页重新登录");
    }
    if (status === 429) {
      return new BridgeError("rate-limit", "Kimi 请求过于频繁，请稍后重试", { retryable: true });
    }
    if (status >= 500) {
      return new BridgeError("api-unavailable", `Kimi 服务暂不可用（HTTP ${status}）`, { retryable: true });
    }
    let detail = "";
    try {
      const parsed = JSON.parse(body) as { message?: string; detail?: string; error?: { message?: string } };
      detail = parsed.message || parsed.detail || parsed.error?.message || "";
    } catch {
      // Not JSON.
    }
    return new BridgeError("api-contract", `Kimi 请求失败（HTTP ${status}${detail ? `：${detail}` : ""}）`);
  }
}

export async function testKimiWebConnection(
  tokens: KimiTokens,
  onTokensRefreshed: (tokens: KimiTokens) => Promise<void>,
  signal: AbortSignal,
): Promise<void> {
  const client = new KimiClient({ tokens, onTokensRefreshed });
  await client.testConnection(signal);
}

/** Stream a Kimi Web completion supporting Turn 0 (createChat) and Turn N (reuse cursor.conversationId). */
export async function streamKimiWebRpc(
  prompt: string,
  tokens: KimiTokens,
  onTokensRefreshed: (tokens: KimiTokens) => Promise<void>,
  signal: AbortSignal,
  onUpdate: (cumulativeText: string) => void,
  options: ProviderRunOptions = {},
): Promise<ProviderStreamResult> {
  const client = new KimiClient({ tokens, onTokensRefreshed });
  const existingChatId = options.cursor?.conversationId?.trim();
  const chatId = existingChatId || (await client.createChat(signal)).id;

  let fileId: string | undefined;
  if (options.file) {
    const uploaded = await client.uploadFile(options.file, signal);
    await client.waitForParse(uploaded.id, signal);
    fileId = uploaded.id;
  }

  let fullText = "";
  for await (const event of client.sendMessage(chatId, prompt, fileId, signal)) {
    if (event.type === "message" && event.data) {
      fullText += event.data;
      onUpdate(fullText);
    }
  }

  if (!fullText.trim()) {
    throw new BridgeError("api-contract", "Kimi Web 返回内容为空或格式暂不支持", { retryable: true });
  }

  const externalUrl = kimiConversationUrl(chatId);
  return {
    fullText,
    externalUrl,
    cursor: {
      provider: "kimi-web",
      conversationId: chatId,
      externalUrl,
    },
  };
}

function parseJson(value: string): unknown {
  try {
    return JSON.parse(value);
  } catch (error) {
    throw new BridgeError("api-contract", "Kimi 返回了无效 JSON", { cause: error });
  }
}
