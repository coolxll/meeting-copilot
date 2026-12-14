import { BridgeError, isAbortError, toBridgeError } from "../protocol/errors";
import type {
  BridgeOutboundMessage,
  CopilotProviderId,
  CopilotRequestMessage,
  ThinkingEffort,
  ThreadCursor,
} from "../protocol/types";
import type { ProviderFilePayload, ProviderStreamResult } from "../providers/types";

export interface ProviderExecutionParams {
  provider: CopilotProviderId;
  prompt: string;
  cursor?: ThreadCursor;
  file?: ProviderFilePayload;
  thinkingEffort?: ThinkingEffort;
  signal: AbortSignal;
  onSnapshot: (cumulativeText: string) => void;
}

export interface DispatcherOptions {
  send: (message: BridgeOutboundMessage) => void;
  executeProvider: (params: ProviderExecutionParams) => Promise<ProviderStreamResult>;
  snapshotThrottleMs?: number;
}

export function decodeBase64ToBytes(base64: string): Uint8Array {
  const cleaned = base64.replace(/\s+/g, "").replace(/-/g, "+").replace(/_/g, "/");
  if (!cleaned) return new Uint8Array(0);
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(cleaned) || cleaned.length % 4 === 1) {
    throw new BridgeError("upload-failed", "附件 Base64 编码无效", { retryable: false });
  }
  const padded = cleaned.padEnd(Math.ceil(cleaned.length / 4) * 4, "=");
  let binary: string;
  try {
    binary = atob(padded);
  } catch (error) {
    throw new BridgeError("upload-failed", "附件 Base64 解码失败", { cause: error, retryable: false });
  }
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export class CopilotRequestDispatcher {
  private readonly send: (message: BridgeOutboundMessage) => void;
  private readonly executeProvider: (params: ProviderExecutionParams) => Promise<ProviderStreamResult>;
  private readonly snapshotThrottleMs: number;
  private readonly activeRequests = new Map<string, AbortController>();
  private readonly supersededControllers = new WeakSet<AbortController>();

  constructor(options: DispatcherOptions) {
    this.send = options.send;
    this.executeProvider = options.executeProvider;
    this.snapshotThrottleMs = options.snapshotThrottleMs ?? 80;
  }

  get activeCount(): number {
    return this.activeRequests.size;
  }

  async handleRequest(request: CopilotRequestMessage): Promise<void> {
    const unsupportedProviders = [...new Set(request.unsupportedProviders ?? [])];
    for (const unknownProvider of unsupportedProviders) {
      this.send({
        type: "stream_error",
        requestId: request.requestId,
        provider: unknownProvider,
        code: "unsupported-provider",
        message: `不支持的 AI 引擎: ${unknownProvider}`,
      });
    }

    const providers = [...new Set(request.providers)];
    if (request.invalidAttachment) {
      const targets = providers.length > 0 ? providers : unsupportedProviders.length === 0 ? ["unknown"] : [];
      for (const provider of targets) {
        this.send({
          type: "stream_error",
          requestId: request.requestId,
          provider,
          code: "invalid-attachment",
          message: "附件格式无效：缺少 name、mimeType 或 contentBase64 字段",
        });
      }
      return;
    }

    if (!providers.length) return;

    const existing = this.activeRequests.get(request.requestId);
    if (existing) {
      this.supersededControllers.add(existing);
      this.activeRequests.delete(request.requestId);
      existing.abort(new BridgeError("aborted", "同 ID 请求被新请求替换", { retryable: false }));
    }

    let file: ProviderFilePayload | undefined;
    if (request.attachment) {
      try {
        const bytes = decodeBase64ToBytes(request.attachment.contentBase64);
        file = {
          name: request.attachment.name,
          mimeType: request.attachment.mimeType || "application/octet-stream",
          size: bytes.byteLength,
          data: bytes,
        };
      } catch (error) {
        const bridgeError = toBridgeError(error, "附件解码失败");
        for (const provider of providers) {
          this.send({
            type: "stream_error",
            requestId: request.requestId,
            provider,
            code: bridgeError.code,
            message: bridgeError.message,
          });
        }
        return;
      }
    }

    const controller = new AbortController();
    this.activeRequests.set(request.requestId, controller);

    try {
      await Promise.allSettled(
        providers.map((provider) =>
          this.runSingleProvider(
            request.requestId,
            provider,
            request.prompt,
            request.cursors?.[provider],
            file,
            request.thinkingEffort,
            controller,
          ),
        ),
      );
    } finally {
      if (this.activeRequests.get(request.requestId) === controller) {
        this.activeRequests.delete(request.requestId);
      }
    }
  }

  cancelRequest(requestId: string, reason = "请求已取消"): boolean {
    const controller = this.activeRequests.get(requestId);
    if (!controller) return false;
    this.activeRequests.delete(requestId);
    controller.abort(new BridgeError("aborted", reason, { retryable: false }));
    return true;
  }

  cancelAll(reason = "本地连接已断开"): void {
    const controllers = [...this.activeRequests.values()];
    this.activeRequests.clear();
    const error = new BridgeError("aborted", reason, { retryable: false });
    for (const controller of controllers) {
      controller.abort(error);
    }
  }

  private async runSingleProvider(
    requestId: string,
    provider: CopilotProviderId,
    prompt: string,
    cursor: ThreadCursor | undefined,
    file: ProviderFilePayload | undefined,
    thinkingEffort: ThinkingEffort | undefined,
    controller: AbortController,
  ): Promise<void> {
    const signal = controller.signal;
    const isSuperseded = () => this.supersededControllers.has(controller);

    this.send({ type: "stream_started", requestId, provider });

    let finished = false;
    let lastSentAt = 0;
    let lastSentText = "";
    let pendingText: string | null = null;
    let throttleTimer: ReturnType<typeof setTimeout> | null = null;

    const clearTimer = () => {
      if (throttleTimer !== null) {
        clearTimeout(throttleTimer);
        throttleTimer = null;
      }
    };

    const onAbort = () => {
      clearTimer();
      pendingText = null;
    };
    signal.addEventListener("abort", onAbort, { once: true });

    const emitSnapshot = (text: string) => {
      if (finished || signal.aborted || isSuperseded() || !text || text === lastSentText) return;
      lastSentText = text;
      lastSentAt = Date.now();
      this.send({
        type: "stream_snapshot",
        requestId,
        provider,
        text,
      });
    };

    const onSnapshot = (cumulativeText: string) => {
      if (finished || signal.aborted || isSuperseded() || !cumulativeText || cumulativeText === lastSentText) return;
      if (this.snapshotThrottleMs <= 0) {
        emitSnapshot(cumulativeText);
        return;
      }
      const now = Date.now();
      const elapsed = now - lastSentAt;
      if (lastSentAt === 0 || elapsed >= this.snapshotThrottleMs) {
        clearTimer();
        pendingText = null;
        emitSnapshot(cumulativeText);
      } else {
        pendingText = cumulativeText;
        if (throttleTimer === null) {
          throttleTimer = setTimeout(() => {
            throttleTimer = null;
            if (pendingText !== null) {
              const next = pendingText;
              pendingText = null;
              emitSnapshot(next);
            }
          }, this.snapshotThrottleMs - elapsed);
        }
      }
    };

    try {
      const result = await this.executeProvider({
        provider,
        prompt,
        cursor,
        file,
        ...(thinkingEffort ? { thinkingEffort } : {}),
        signal,
        onSnapshot,
      });
      finished = true;
      clearTimer();
      pendingText = null;
      if (isSuperseded()) return;
      if (signal.aborted) {
        const abortMessage =
          signal.reason instanceof Error && signal.reason.message ? signal.reason.message : "请求已取消";
        this.send({
          type: "stream_error",
          requestId,
          provider,
          code: "aborted",
          message: abortMessage,
        });
        return;
      }
      this.send({
        type: "stream_done",
        requestId,
        provider,
        fullText: result.fullText,
        ...(result.externalUrl ? { externalUrl: result.externalUrl } : {}),
        cursor: result.cursor,
      });
    } catch (error) {
      finished = true;
      clearTimer();
      pendingText = null;
      if (isSuperseded()) return;
      const bridgeError =
        signal.aborted || isAbortError(error)
          ? new BridgeError(
              "aborted",
              error instanceof Error && error.message
                ? error.message
                : signal.reason instanceof Error && signal.reason.message
                  ? signal.reason.message
                  : "请求已取消",
              { retryable: false },
            )
          : toBridgeError(error, `${provider} 请求失败`);
      this.send({
        type: "stream_error",
        requestId,
        provider,
        code: bridgeError.code,
        message: bridgeError.message,
      });
    } finally {
      finished = true;
      clearTimer();
      signal.removeEventListener("abort", onAbort);
    }
  }
}
