import { BridgeError, toBridgeError } from "../protocol/errors";
import {
  BRIDGE_PROTOCOL_VERSION,
  DEFAULT_BRIDGE_PORT,
  EXTENSION_VERSION,
  QIANWEN_RECORD_LABEL,
  QIANWEN_RECORD_PROVIDER_ID,
  parseBridgeInboundMessage,
  serializeBridgeOutboundMessage,
  type BridgeOutboundMessage,
  type BridgeProviderStatus,
  type CopilotRequestMessage,
  type QianwenRpcRequestMessage,
} from "../protocol/types";
import type { BridgeConfig, BridgeStorage } from "../providers/storage";
import type { CopilotRequestDispatcher } from "./dispatcher";

export type BridgeConnectionState =
  | "disconnected"
  | "connecting"
  | "authenticating"
  | "connected"
  | "auth_failed";

export interface BridgeStatusSnapshot {
  state: BridgeConnectionState;
  port: number;
  hasToken: boolean;
  appVersion?: string;
  lastError?: string;
  lastConnectedAt?: number;
  activeRequestCount: number;
}

export interface WebSocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener(type: "open" | "close" | "error", listener: () => void): void;
  addEventListener(type: "message", listener: (event: { data: unknown }) => void): void;
  removeEventListener(type: "open" | "close" | "error", listener: () => void): void;
  removeEventListener(type: "message", listener: (event: { data: unknown }) => void): void;
}

export interface LocalWsBridgeOptions {
  storage: BridgeStorage;
  dispatcher: CopilotRequestDispatcher;
  getExtraProviderStatuses?: () => Promise<BridgeProviderStatus[]>;
  handleQianwenRpc?: (
    request: QianwenRpcRequestMessage,
    signal?: AbortSignal,
  ) => Promise<Record<string, unknown>>;
  createWebSocket?: (url: string) => WebSocketLike;
  onStatusChange?: (status: BridgeStatusSnapshot) => void;
  pingIntervalMs?: number;
  authTimeoutMs?: number;
  maxMissedPongs?: number;
  backoffDelaysMs?: readonly number[];
}

export const DEFAULT_PING_INTERVAL_MS = 20_000;
export const DEFAULT_AUTH_TIMEOUT_MS = 10_000;
export const DEFAULT_MAX_MISSED_PONGS = 2;
export const DEFAULT_BACKOFF_DELAYS_MS: readonly number[] = [1_000, 2_000, 5_000, 10_000];
export const BRIDGE_HANDSHAKE_FAILED_HINT =
  "本地连接失败或被拒绝：请确认 MeetingCopilot.app 已启动，并已在设置页填写本扩展 ID（与配对 Token）。";
const WS_OPEN = 1;

export class LocalWsBridgeClient {
  private readonly storage: BridgeStorage;
  private readonly dispatcher: CopilotRequestDispatcher;
  private readonly getExtraProviderStatuses?: () => Promise<BridgeProviderStatus[]>;
  private readonly handleQianwenRpc?: (
    request: QianwenRpcRequestMessage,
    signal?: AbortSignal,
  ) => Promise<Record<string, unknown>>;
  private readonly createWebSocket: (url: string) => WebSocketLike;
  private readonly onStatusChange?: (status: BridgeStatusSnapshot) => void;
  private readonly pingIntervalMs: number;
  private readonly authTimeoutMs: number;
  private readonly maxMissedPongs: number;
  private readonly backoffDelaysMs: readonly number[];

  private config: BridgeConfig = { port: DEFAULT_BRIDGE_PORT, pairingToken: "" };
  private state: BridgeConnectionState = "disconnected";
  private appVersion?: string;
  private lastError?: string;
  private lastConnectedAt?: number;
  private socket: WebSocketLike | null = null;
  private detachSocketListeners: (() => void) | null = null;
  private pingTimer: ReturnType<typeof setInterval> | null = null;
  private authTimeoutTimer: ReturnType<typeof setTimeout> | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private missedPongs = 0;
  private backoffIndex = 0;
  private opSeq = 0;
  private configLoadInFlight = 0;
  private readonly activeQianwenRpcs = new Map<string, AbortController>();
  private stopped = false;

  constructor(options: LocalWsBridgeOptions) {
    this.storage = options.storage;
    this.dispatcher = options.dispatcher;
    this.getExtraProviderStatuses = options.getExtraProviderStatuses;
    this.handleQianwenRpc = options.handleQianwenRpc;
    this.createWebSocket = options.createWebSocket ?? ((url) => new WebSocket(url) as unknown as WebSocketLike);
    this.onStatusChange = options.onStatusChange;
    this.pingIntervalMs = options.pingIntervalMs ?? DEFAULT_PING_INTERVAL_MS;
    this.authTimeoutMs = options.authTimeoutMs ?? DEFAULT_AUTH_TIMEOUT_MS;
    this.maxMissedPongs = options.maxMissedPongs ?? DEFAULT_MAX_MISSED_PONGS;
    this.backoffDelaysMs = options.backoffDelaysMs ?? DEFAULT_BACKOFF_DELAYS_MS;
  }

  getStatus(): BridgeStatusSnapshot {
    return {
      state: this.state,
      port: this.config.port,
      hasToken: Boolean(this.config.pairingToken),
      ...(this.appVersion ? { appVersion: this.appVersion } : {}),
      ...(this.lastError ? { lastError: this.lastError } : {}),
      ...(this.lastConnectedAt ? { lastConnectedAt: this.lastConnectedAt } : {}),
      activeRequestCount: this.dispatcher.activeCount + this.activeQianwenRpcs.size,
    };
  }

  async start(): Promise<void> {
    const seq = ++this.opSeq;
    this.stopped = false;
    this.configLoadInFlight += 1;
    let loaded: BridgeConfig;
    try {
      loaded = await this.storage.getBridgeConfig();
    } finally {
      this.configLoadInFlight -= 1;
    }
    if (this.stopped || seq !== this.opSeq) return;
    this.config = loaded;
    if (!this.config.pairingToken) {
      this.state = "disconnected";
      this.lastError = "请先填写配对 Token";
      this.emitStatus();
      return;
    }
    this.connect();
  }

  /** Called by MV3 chrome.alarms watchdog to cheaply wake & reconnect when MeetingCopilot.app launches. */
  async ensureConnected(): Promise<void> {
    if (this.stopped || this.configLoadInFlight > 0) return;
    if (this.state === "connected" || this.state === "connecting" || this.state === "authenticating") return;
    if (this.state === "auth_failed") return;
    const seq = this.opSeq;
    this.configLoadInFlight += 1;
    let loaded: BridgeConfig;
    try {
      loaded = await this.storage.getBridgeConfig();
    } finally {
      this.configLoadInFlight -= 1;
    }
    if (this.stopped || seq !== this.opSeq) return;
    if (this.state !== "disconnected") return;
    this.config = loaded;
    if (!this.config.pairingToken) return;
    this.connect();
  }

  async updateConfigAndReconnect(nextConfig: BridgeConfig): Promise<BridgeStatusSnapshot> {
    const seq = ++this.opSeq;
    this.stopped = false;
    this.configLoadInFlight += 1;
    let saved: BridgeConfig;
    try {
      saved = await this.storage.saveBridgeConfig(nextConfig);
    } finally {
      this.configLoadInFlight -= 1;
    }
    if (this.stopped || seq !== this.opSeq) {
      return this.getStatus();
    }
    this.config = saved;
    this.backoffIndex = 0;
    this.lastError = undefined;
    this.appVersion = undefined;
    this.teardownSocket("Reconnecting with updated config");
    this.dispatcher.cancelAll("桥接配置已更新，正在重新连接");
    this.cancelAllQianwenRpcs("桥接配置已更新，正在重新连接");
    this.clearReconnectTimer();
    if (!this.config.pairingToken) {
      this.state = "disconnected";
      this.lastError = "请先填写配对 Token";
      this.emitStatus();
      return this.getStatus();
    }
    this.connect();
    return this.getStatus();
  }

  async reconnectNow(): Promise<BridgeStatusSnapshot> {
    const seq = ++this.opSeq;
    this.stopped = false;
    this.configLoadInFlight += 1;
    let loaded: BridgeConfig;
    try {
      loaded = await this.storage.getBridgeConfig();
    } finally {
      this.configLoadInFlight -= 1;
    }
    if (this.stopped || seq !== this.opSeq) {
      return this.getStatus();
    }
    this.config = loaded;
    this.backoffIndex = 0;
    this.lastError = undefined;
    this.appVersion = undefined;
    this.teardownSocket("Manual reconnect");
    this.dispatcher.cancelAll("正在重新连接 MeetingCopilot.app");
    this.cancelAllQianwenRpcs("正在重新连接 MeetingCopilot.app");
    this.clearReconnectTimer();
    if (!this.config.pairingToken) {
      this.state = "disconnected";
      this.lastError = "请先填写配对 Token";
      this.emitStatus();
      return this.getStatus();
    }
    this.connect();
    return this.getStatus();
  }

  async pushProviderStatus(): Promise<void> {
    if (this.state !== "connected") return;
    const activeSocket = this.socket;
    const providers = await this.collectProviderStatuses();
    if (this.state !== "connected" || this.socket !== activeSocket) return;
    this.send({ type: "provider_status", providers });
  }

  send(message: BridgeOutboundMessage): boolean {
    if (!this.socket || this.socket.readyState !== WS_OPEN) return false;
    try {
      this.socket.send(serializeBridgeOutboundMessage(message));
      return true;
    } catch {
      return false;
    }
  }

  stop(): void {
    this.opSeq += 1;
    this.stopped = true;
    this.clearReconnectTimer();
    this.teardownSocket("Bridge stopped");
    this.dispatcher.cancelAll("扩展桥接已停止");
    this.cancelAllQianwenRpcs("扩展桥接已停止");
    this.state = "disconnected";
    this.emitStatus();
  }

  private connect(): void {
    if (this.stopped) return;
    this.clearReconnectTimer();
    this.teardownSocket("Opening new connection");
    this.state = "connecting";
    this.emitStatus();

    const url = `ws://127.0.0.1:${this.config.port}/ws`;
    let ws: WebSocketLike;
    try {
      ws = this.createWebSocket(url);
    } catch (error) {
      this.state = "disconnected";
      this.lastError = error instanceof Error && error.message
        ? `${BRIDGE_HANDSHAKE_FAILED_HINT}（${error.message}）`
        : BRIDGE_HANDSHAKE_FAILED_HINT;
      this.emitStatus();
      this.scheduleReconnect();
      return;
    }

    this.socket = ws;
    let detach: () => void = () => undefined;

    const onOpen = () => {
      if (this.socket !== ws) return;
      this.state = "authenticating";
      this.emitStatus();
      void this.sendAuthFrame(ws);
    };

    const onMessage = (event: { data: unknown }) => {
      if (this.socket !== ws) return;
      if (typeof event.data !== "string") return;
      const message = parseBridgeInboundMessage(event.data);
      if (!message) return;
      this.missedPongs = 0;
      this.handleInboundMessage(ws, message);
    };

    const onError = () => {
      if (this.socket !== ws) return;
      // Close handler will always run next and manage diagnostics, backoff, and cleanup.
    };

    const onClose = () => {
      if (this.socket !== ws) return;
      const previousState = this.state;
      this.socket = null;
      if (this.detachSocketListeners === detach) {
        this.detachSocketListeners = null;
      }
      detach();
      this.clearAuthTimeoutTimer();
      this.stopPingTimer();
      this.missedPongs = 0;
      this.dispatcher.cancelAll("与 MeetingCopilot.app 的本地连接已断开");
      this.cancelAllQianwenRpcs("与 MeetingCopilot.app 的本地连接已断开");
      if (previousState === "auth_failed") {
        this.emitStatus();
        return;
      }
      if (previousState === "connecting") {
        this.lastError = BRIDGE_HANDSHAKE_FAILED_HINT;
      } else if (previousState === "authenticating") {
        this.lastError = "本地鉴权握手未完成即断开：请确认 MeetingCopilot.app 正常运行并核对配对 Token。";
      }
      this.state = "disconnected";
      this.emitStatus();
      if (!this.stopped && this.config.pairingToken) {
        this.scheduleReconnect();
      }
    };

    detach = () => {
      ws.removeEventListener("open", onOpen);
      ws.removeEventListener("message", onMessage);
      ws.removeEventListener("error", onError);
      ws.removeEventListener("close", onClose);
    };
    this.detachSocketListeners = detach;

    ws.addEventListener("open", onOpen);
    ws.addEventListener("message", onMessage);
    ws.addEventListener("error", onError);
    ws.addEventListener("close", onClose);
  }

  private async collectProviderStatuses(): Promise<BridgeProviderStatus[]> {
    const baseProviders: BridgeProviderStatus[] = await this.storage.getProviderStatuses();
    const extraProviders: BridgeProviderStatus[] = this.getExtraProviderStatuses
      ? await this.getExtraProviderStatuses()
      : [
          {
            id: QIANWEN_RECORD_PROVIDER_ID,
            loggedIn: await this.storage.getQianwenRecordReady(),
            label: QIANWEN_RECORD_LABEL,
          },
        ];
    const seen = new Set<string>(baseProviders.map((item) => item.id));
    const merged: BridgeProviderStatus[] = [...baseProviders];
    for (const item of extraProviders) {
      if (!seen.has(item.id)) {
        seen.add(item.id);
        merged.push(item);
      }
    }
    return merged;
  }

  private async sendAuthFrame(ws: WebSocketLike): Promise<void> {
    try {
      const providers = await this.collectProviderStatuses();
      if (this.socket !== ws || this.state !== "authenticating" || ws.readyState !== WS_OPEN) return;
      const sent = this.send({
        type: "auth",
        token: this.config.pairingToken,
        extensionVersion: EXTENSION_VERSION,
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        providers,
      });
      if (!sent && this.socket === ws) {
        try {
          ws.close(1011, "Failed to send auth frame");
        } catch {
          // Socket may already be closing or closed.
        }
        return;
      }
      this.startAuthTimeoutTimer(ws);
    } catch {
      if (this.socket === ws) {
        try {
          ws.close(1011, "Failed to read provider statuses");
        } catch {
          // Socket may already be closing or closed.
        }
      }
    }
  }

  private handleInboundMessage(ws: WebSocketLike, message: ReturnType<typeof parseBridgeInboundMessage>): void {
    if (!message || this.socket !== ws) return;
    switch (message.type) {
      case "auth_ok":
        if (this.state !== "authenticating") return;
        this.clearAuthTimeoutTimer();
        if (message.protocolVersion !== undefined) {
          if (
            !Number.isInteger(message.protocolVersion)
            || message.protocolVersion < 1
            || message.protocolVersion > BRIDGE_PROTOCOL_VERSION
          ) {
            this.state = "auth_failed";
            this.lastError = `协议版本不兼容：宿主版本 v${message.protocolVersion} 高于扩展支持版本 v${BRIDGE_PROTOCOL_VERSION}，请更新伴侣扩展。`;
            this.clearReconnectTimer();
            this.dispatcher.cancelAll("本地桥接协议版本不兼容");
            this.cancelAllQianwenRpcs("本地桥接协议版本不兼容");
            this.teardownSocket("Unsupported protocol version", 4002);
            this.emitStatus();
            return;
          }
        }
        this.state = "connected";
        this.appVersion = message.appVersion;
        this.lastError = undefined;
        this.lastConnectedAt = Date.now();
        this.backoffIndex = 0;
        this.missedPongs = 0;
        this.startPingTimer(ws);
        this.emitStatus();
        break;

      case "auth_error":
        if (this.state !== "authenticating" && this.state !== "connected") return;
        this.clearAuthTimeoutTimer();
        this.state = "auth_failed";
        this.lastError = message.message || "Invalid pairing token";
        this.clearReconnectTimer();
        this.dispatcher.cancelAll("本地桥接鉴权失败");
        this.cancelAllQianwenRpcs("本地桥接鉴权失败");
        this.teardownSocket("Auth failed", 4001);
        this.emitStatus();
        break;

      case "pong":
        // Heartbeat acknowledged; keeps MV3 Service Worker active.
        this.missedPongs = 0;
        break;

      case "copilot_request":
        if (this.state !== "connected") return;
        this.dispatchCopilotRequest(message);
        break;

      case "copilot_cancel":
        if (this.state !== "connected") return;
        this.dispatcher.cancelRequest(message.requestId);
        this.emitStatus();
        break;

      case "qianwen_rpc_request":
        if (this.state !== "connected") return;
        void this.dispatchQianwenRpc(ws, message);
        break;

      case "qianwen_rpc_cancel":
        if (this.state !== "connected") return;
        this.cancelQianwenRpc(message.requestId);
        this.emitStatus();
        break;
    }
  }

  private dispatchCopilotRequest(message: CopilotRequestMessage): void {
    const unsupportedProviders = [...new Set(message.unsupportedProviders ?? [])];
    for (const unknownProvider of unsupportedProviders) {
      this.send({
        type: "stream_error",
        requestId: message.requestId,
        provider: unknownProvider,
        code: "unsupported-provider",
        message: `不支持的 AI 引擎: ${unknownProvider}`,
      });
    }

    const validProviders = [...new Set(message.providers)];
    if (message.invalidAttachment) {
      const targets =
        validProviders.length > 0 ? validProviders : unsupportedProviders.length === 0 ? ["unknown"] : [];
      for (const provider of targets) {
        this.send({
          type: "stream_error",
          requestId: message.requestId,
          provider,
          code: "invalid-attachment",
          message: "附件格式无效：缺少 name、mimeType 或 contentBase64 字段",
        });
      }
      this.emitStatus();
      return;
    }

    if (validProviders.length === 0) {
      if (unsupportedProviders.length === 0) {
        this.send({
          type: "stream_error",
          requestId: message.requestId,
          provider: "unknown",
          code: "unsupported-provider",
          message: "未指定受支持的 AI 引擎",
        });
      }
      this.emitStatus();
      return;
    }

    const normalizedRequest: CopilotRequestMessage = {
      ...message,
      providers: validProviders,
    };
    delete normalizedRequest.unsupportedProviders;

    void this.dispatcher
      .handleRequest(normalizedRequest)
      .catch(() => undefined)
      .finally(() => this.emitStatus());
    this.emitStatus();
  }

  private async dispatchQianwenRpc(ws: WebSocketLike, message: QianwenRpcRequestMessage): Promise<void> {
    if (!this.handleQianwenRpc) {
      if (this.socket === ws && this.state === "connected") {
        this.send({
          type: "qianwen_rpc_response",
          requestId: message.requestId,
          ok: false,
          code: "api-unavailable",
          message: "当前扩展未启用千问录音控制面处理器",
        });
      }
      return;
    }

    const existing = this.activeQianwenRpcs.get(message.requestId);
    if (existing) {
      this.activeQianwenRpcs.delete(message.requestId);
      existing.abort(new BridgeError("aborted", "同 ID 千问请求被新请求替换", { retryable: false }));
    }

    const controller = new AbortController();
    this.activeQianwenRpcs.set(message.requestId, controller);
    this.emitStatus();
    try {
      const result = await this.handleQianwenRpc(message, controller.signal);
      if (this.socket !== ws || this.state !== "connected") return;
      if (controller.signal.aborted) {
        const abortReason = controller.signal.reason;
        const abortMessage =
          abortReason instanceof Error && abortReason.message ? abortReason.message : "千问控制面请求已取消";
        this.send({
          type: "qianwen_rpc_response",
          requestId: message.requestId,
          ok: false,
          code: "aborted",
          message: abortMessage,
        });
        return;
      }
      this.send({
        type: "qianwen_rpc_response",
        requestId: message.requestId,
        ok: true,
        result,
      });
    } catch (error) {
      if (this.socket !== ws || this.state !== "connected") return;
      const bridgeError = controller.signal.aborted
        ? new BridgeError(
            "aborted",
            error instanceof Error && error.message
              ? error.message
              : controller.signal.reason instanceof Error && controller.signal.reason.message
                ? controller.signal.reason.message
                : "千问控制面请求已取消",
            { retryable: false },
          )
        : error instanceof BridgeError
          ? error
          : toBridgeError(error, "千问录音控制面请求失败");
      this.send({
        type: "qianwen_rpc_response",
        requestId: message.requestId,
        ok: false,
        code: bridgeError.code,
        message: bridgeError.message,
      });
    } finally {
      if (this.activeQianwenRpcs.get(message.requestId) === controller) {
        this.activeQianwenRpcs.delete(message.requestId);
      }
      this.emitStatus();
    }
  }

  private cancelQianwenRpc(requestId: string, reason = "千问控制面请求已取消"): boolean {
    const controller = this.activeQianwenRpcs.get(requestId);
    if (!controller) return false;
    this.activeQianwenRpcs.delete(requestId);
    controller.abort(new BridgeError("aborted", reason, { retryable: false }));
    return true;
  }

  private cancelAllQianwenRpcs(reason = "本地连接已断开"): void {
    const controllers = [...this.activeQianwenRpcs.values()];
    this.activeQianwenRpcs.clear();
    const error = new BridgeError("aborted", reason, { retryable: false });
    for (const controller of controllers) {
      controller.abort(error);
    }
  }

  private startAuthTimeoutTimer(ws: WebSocketLike): void {
    this.clearAuthTimeoutTimer();
    this.authTimeoutTimer = setTimeout(() => {
      this.authTimeoutTimer = null;
      if (this.socket !== ws || this.state !== "authenticating") return;
      this.forceCloseAndReconnect(
        ws,
        4000,
        "Auth handshake timeout",
        "本地鉴权握手超时（10s 内未收到 auth_ok），正在重试连接。",
      );
    }, this.authTimeoutMs);
  }

  private clearAuthTimeoutTimer(): void {
    if (this.authTimeoutTimer !== null) {
      clearTimeout(this.authTimeoutTimer);
      this.authTimeoutTimer = null;
    }
  }

  private forceCloseAndReconnect(ws: WebSocketLike, code: number, reason: string, errorMessage: string): void {
    if (this.socket !== ws) return;
    this.teardownSocket(reason, code);
    this.dispatcher.cancelAll(errorMessage);
    this.cancelAllQianwenRpcs(errorMessage);
    this.lastError = errorMessage;
    this.state = "disconnected";
    this.emitStatus();
    if (!this.stopped && this.config.pairingToken) {
      this.scheduleReconnect();
    }
  }

  private startPingTimer(ws: WebSocketLike): void {
    this.stopPingTimer();
    this.missedPongs = 0;
    this.pingTimer = setInterval(() => {
      if (this.socket !== ws || this.state !== "connected") return;
      if (this.missedPongs >= this.maxMissedPongs) {
        this.forceCloseAndReconnect(
          ws,
          4000,
          "Missed pong heartbeat timeout",
          `本地连接心跳超时（连续 ${this.missedPongs} 次未收到 pong），正在重连。`,
        );
        return;
      }
      this.missedPongs += 1;
      this.send({ type: "ping", ts: Math.floor(Date.now() / 1000) });
    }, this.pingIntervalMs);
  }

  private stopPingTimer(): void {
    if (this.pingTimer !== null) {
      clearInterval(this.pingTimer);
      this.pingTimer = null;
    }
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer !== null) return;
    const delayMs = this.backoffDelaysMs[Math.min(this.backoffIndex, this.backoffDelaysMs.length - 1)] ?? 10_000;
    this.backoffIndex = Math.min(this.backoffIndex + 1, this.backoffDelaysMs.length - 1);
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.stopped && this.state === "disconnected" && this.config.pairingToken) {
        this.connect();
      }
    }, delayMs);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== null) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  private teardownSocket(reason: string, code = 1000): void {
    this.clearAuthTimeoutTimer();
    this.stopPingTimer();
    this.missedPongs = 0;
    const detach = this.detachSocketListeners;
    this.detachSocketListeners = null;
    detach?.();
    const current = this.socket;
    this.socket = null;
    if (current) {
      try {
        current.close(code, reason);
      } catch {
        // Socket may already be closing or closed.
      }
    }
  }

  private emitStatus(): void {
    this.onStatusChange?.(this.getStatus());
  }
}
