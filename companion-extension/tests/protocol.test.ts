import { afterEach, describe, expect, it, vi } from "vitest";
import { CopilotRequestDispatcher } from "../src/bridge/dispatcher";
import {
  BRIDGE_HANDSHAKE_FAILED_HINT,
  LocalWsBridgeClient,
  type WebSocketLike,
} from "../src/bridge/ws-bridge";
import {
  BRIDGE_PROTOCOL_VERSION,
  EXTENSION_VERSION,
  parseBridgeInboundMessage,
  serializeBridgeOutboundMessage,
  type BridgeOutboundMessage,
  type QianwenRpcRequestMessage,
} from "../src/protocol/types";
import { createMemoryBridgeStorage } from "../src/providers/storage";

class FakeWebSocket implements WebSocketLike {
  readyState = 0; // CONNECTING
  readonly sent: string[] = [];
  closed = false;
  private readonly listeners = new Map<string, Set<(...args: unknown[]) => void>>();

  constructor(readonly url: string) {}

  send(data: string): void {
    this.sent.push(data);
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.readyState = 3; // CLOSED
    this.emit("close");
  }

  addEventListener(type: "open" | "close" | "error", listener: () => void): void;
  addEventListener(type: "message", listener: (event: { data: unknown }) => void): void;
  addEventListener(type: string, listener: ((event: { data: unknown }) => void) | (() => void)): void {
    let set = this.listeners.get(type);
    if (!set) {
      set = new Set();
      this.listeners.set(type, set);
    }
    set.add(listener as (...args: unknown[]) => void);
  }

  removeEventListener(type: "open" | "close" | "error", listener: () => void): void;
  removeEventListener(type: "message", listener: (event: { data: unknown }) => void): void;
  removeEventListener(type: string, listener: ((event: { data: unknown }) => void) | (() => void)): void {
    this.listeners.get(type)?.delete(listener as (...args: unknown[]) => void);
  }

  simulateOpen(): void {
    this.readyState = 1; // OPEN
    this.emit("open");
  }

  simulateMessage(payload: unknown): void {
    this.emit("message", { data: typeof payload === "string" ? payload : JSON.stringify(payload) });
  }

  simulateError(): void {
    this.emit("error");
  }

  simulateClose(): void {
    this.readyState = 3;
    this.emit("close");
  }

  listenerCount(type: string): number {
    return this.listeners.get(type)?.size ?? 0;
  }

  private emit(type: string, ...args: unknown[]): void {
    for (const listener of this.listeners.get(type) ?? []) {
      listener(...args);
    }
  }
}

describe("wire protocol serialization & parsing", () => {
  it("parses auth_ok, auth_error, pong, copilot_cancel, and copilot_request with cursors & attachment", () => {
    expect(parseBridgeInboundMessage(JSON.stringify({ type: "auth_ok", appVersion: "0.1.0" }))).toEqual({
      type: "auth_ok",
      appVersion: "0.1.0",
    });

    expect(
      parseBridgeInboundMessage(
        JSON.stringify({ type: "auth_ok", appVersion: "0.2.0", protocolVersion: BRIDGE_PROTOCOL_VERSION }),
      ),
    ).toEqual({
      type: "auth_ok",
      appVersion: "0.2.0",
      protocolVersion: 2,
    });

    expect(parseBridgeInboundMessage(JSON.stringify({ type: "auth_error", message: "Invalid pairing token" }))).toEqual({
      type: "auth_error",
      message: "Invalid pairing token",
    });

    expect(parseBridgeInboundMessage(JSON.stringify({ type: "pong", ts: 1765468000 }))).toEqual({
      type: "pong",
      ts: 1765468000,
    });

    expect(parseBridgeInboundMessage(JSON.stringify({ type: "copilot_cancel", requestId: "req_01" }))).toEqual({
      type: "copilot_cancel",
      requestId: "req_01",
    });

    expect(parseBridgeInboundMessage(JSON.stringify({ type: "qianwen_rpc_cancel", requestId: "rpc_01" }))).toEqual({
      type: "qianwen_rpc_cancel",
      requestId: "rpc_01",
    });

    const parsedRequest = parseBridgeInboundMessage(
      JSON.stringify({
        type: "copilot_request",
        requestId: "req_01",
        providers: ["chatgpt-web", "gemini-web", "unknown-provider"],
        prompt: "【会议增量上下文】...",
        cursors: {
          "chatgpt-web": {
            provider: "chatgpt-web",
            conversationId: "conv-abc",
            parentMessageId: "msg-xyz",
          },
          "gemini-web": {
            provider: "gemini-web",
            conversationId: "c_123",
            responseId: "r_456",
            choiceId: "rc_789",
          },
        },
        attachment: {
          name: "transcript.md",
          mimeType: "text/markdown",
          contentBase64: "SGVsbG8=",
        },
      }),
    );

    expect(parsedRequest).toEqual({
      type: "copilot_request",
      requestId: "req_01",
      providers: ["chatgpt-web", "gemini-web"],
      unsupportedProviders: ["unknown-provider"],
      prompt: "【会议增量上下文】...",
      cursors: {
        "chatgpt-web": {
          provider: "chatgpt-web",
          conversationId: "conv-abc",
          parentMessageId: "msg-xyz",
        },
        "gemini-web": {
          provider: "gemini-web",
          conversationId: "c_123",
          responseId: "r_456",
          choiceId: "rc_789",
        },
      },
      attachment: {
        name: "transcript.md",
        mimeType: "text/markdown",
        contentBase64: "SGVsbG8=",
      },
    });

    // Malformed attachment is flagged explicitly instead of silently dropped.
    expect(
      parseBridgeInboundMessage(
        JSON.stringify({
          type: "copilot_request",
          requestId: "req_bad_att",
          providers: ["chatgpt-web"],
          prompt: "hello",
          attachment: { name: "broken.md" },
        }),
      ),
    ).toEqual({
      type: "copilot_request",
      requestId: "req_bad_att",
      providers: ["chatgpt-web"],
      prompt: "hello",
      invalidAttachment: true,
    });
  });

  it("rejects malformed inbound frames cleanly", () => {
    expect(parseBridgeInboundMessage("not-json")).toBeNull();
    expect(parseBridgeInboundMessage(JSON.stringify({ type: "unknown" }))).toBeNull();
    expect(parseBridgeInboundMessage(JSON.stringify({ type: "copilot_cancel" }))).toBeNull();
    expect(parseBridgeInboundMessage(JSON.stringify({ type: "qianwen_rpc_cancel" }))).toBeNull();
  });

  it("serializes outbound frames verbatim to P1_ARCHITECTURE.md schema", () => {
    const doneFrame: BridgeOutboundMessage = {
      type: "stream_done",
      requestId: "req_01",
      provider: "chatgpt-web",
      fullText: "最终完整 Markdown",
      externalUrl: "https://chatgpt.com/c/conv-abc",
      cursor: {
        provider: "chatgpt-web",
        conversationId: "conv-abc",
        parentMessageId: "msg-assistant-2",
        externalUrl: "https://chatgpt.com/c/conv-abc",
      },
    };
    expect(JSON.parse(serializeBridgeOutboundMessage(doneFrame))).toEqual(doneFrame);
  });
});

describe("LocalWsBridgeClient auth, heartbeat, and reconnect flow", () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it("completes auth handshake, pushes provider_status, and sends 20s ping heartbeats", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage(
      { port: 47822, pairingToken: "pair-secret-123" },
      {
        "chatgpt-web": { providerId: "chatgpt-web", accessToken: "tok", capturedAt: 1 },
      },
    );
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
      pingIntervalMs: 20_000,
    });

    await bridge.start();
    expect(sockets).toHaveLength(1);
    expect(sockets[0].url).toBe("ws://127.0.0.1:47822/ws");
    expect(bridge.getStatus().state).toBe("connecting");

    sockets[0].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);

    expect(sockets[0].sent).toHaveLength(1);
    const authPayload = JSON.parse(sockets[0].sent[0]);
    expect(authPayload).toEqual({
      type: "auth",
      token: "pair-secret-123",
      extensionVersion: EXTENSION_VERSION,
      protocolVersion: BRIDGE_PROTOCOL_VERSION,
      providers: [
        { id: "chatgpt-web", loggedIn: true, label: "ChatGPT Web" },
        { id: "gemini-web", loggedIn: false, label: "Gemini Web" },
        { id: "deepseek-web", loggedIn: false, label: "DeepSeek Web" },
        { id: "kimi-web", loggedIn: false, label: "Kimi Web" },
        { id: "qianwen-record", loggedIn: false, label: "千问录音(听悟)" },
      ],
    });

    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "0.1.0" });
    expect(bridge.getStatus().state).toBe("connected");
    expect(bridge.getStatus().appVersion).toBe("0.1.0");

    await vi.advanceTimersByTimeAsync(20_000);
    expect(sockets[0].sent).toHaveLength(2);
    const pingPayload = JSON.parse(sockets[0].sent[1]);
    expect(pingPayload.type).toBe("ping");
    expect(typeof pingPayload.ts).toBe("number");

    await storage.saveCredential({ providerId: "gemini-web", authUser: "0", capturedAt: 2 });
    await bridge.pushProviderStatus();
    expect(sockets[0].sent).toHaveLength(3);
    const statusPayload = JSON.parse(sockets[0].sent[2]);
    expect(statusPayload.type).toBe("provider_status");
    expect(statusPayload.providers.find((p: { id: string }) => p.id === "gemini-web")?.loggedIn).toBe(true);

    bridge.stop();
  });

  it("halts reconnect loop on auth_error and backs off on normal disconnect", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "bad-token" });
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
      backoffDelaysMs: [1_000, 2_000, 5_000, 10_000],
    });

    await bridge.start();
    sockets[0].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    sockets[0].simulateMessage({ type: "auth_error", message: "Invalid pairing token" });

    expect(bridge.getStatus().state).toBe("auth_failed");
    expect(bridge.getStatus().lastError).toBe("Invalid pairing token");

    await vi.advanceTimersByTimeAsync(30_000);
    expect(sockets).toHaveLength(1);

    // Updating config resets auth_failed and reconnects.
    await bridge.updateConfigAndReconnect({ port: 47822, pairingToken: "good-token" });
    expect(sockets).toHaveLength(2);

    // Unexpected close triggers exponential backoff: 1s then 2s.
    sockets[1].simulateClose();
    expect(bridge.getStatus().state).toBe("disconnected");
    await vi.advanceTimersByTimeAsync(999);
    expect(sockets).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(1);
    expect(sockets).toHaveLength(3);

    sockets[2].simulateClose();
    await vi.advanceTimersByTimeAsync(1_999);
    expect(sockets).toHaveLength(3);
    await vi.advanceTimersByTimeAsync(1);
    expect(sockets).toHaveLength(4);

    bridge.stop();
  });

  it("surfaces actionable handshake diagnostic hint on immediate pre-auth close (403/app offline) without breaking backoff", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
      backoffDelaysMs: [1_000, 2_000, 5_000],
    });

    await bridge.start();
    expect(bridge.getStatus().state).toBe("connecting");

    // Simulate HTTP 403 Origin rejection or connection refused: error + close before open/authenticating.
    sockets[0].simulateError();
    sockets[0].simulateClose();

    const failedStatus = bridge.getStatus();
    expect(failedStatus.state).toBe("disconnected");
    expect(failedStatus.lastError).toBe(BRIDGE_HANDSHAKE_FAILED_HINT);
    expect(failedStatus.lastError).toContain("确认 MeetingCopilot.app 已启动");
    expect(failedStatus.lastError).toContain("已在设置页填写本扩展 ID（与配对 Token）");
    expect(sockets[0].listenerCount("close")).toBe(0);

    // Backoff schedule still runs and clears lastError once a later attempt succeeds.
    await vi.advanceTimersByTimeAsync(1_000);
    expect(sockets).toHaveLength(2);
    sockets[1].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    sockets[1].simulateMessage({ type: "auth_ok", appVersion: "0.2.0" });

    expect(bridge.getStatus().state).toBe("connected");
    expect(bridge.getStatus().lastError).toBeUndefined();

    bridge.stop();
  });

  it("prevents concurrent start/ensureConnected races, detaches stale sockets, and guards pushProviderStatus", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const baseStorage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });

    const deferred: { releaseFirstConfigRead?: () => void; releaseProviderRead?: () => void } = {};
    let configReadCount = 0;
    let blockNextProviderRead = false;

    const storage = {
      ...baseStorage,
      async getBridgeConfig() {
        configReadCount += 1;
        if (configReadCount === 1) {
          await new Promise<void>((resolve) => {
            deferred.releaseFirstConfigRead = resolve;
          });
        }
        return baseStorage.getBridgeConfig();
      },
      async getProviderStatuses() {
        const statuses = await baseStorage.getProviderStatuses();
        if (blockNextProviderRead) {
          blockNextProviderRead = false;
          await new Promise<void>((resolve) => {
            deferred.releaseProviderRead = resolve;
          });
        }
        return statuses;
      },
    };

    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
    });

    // Launch start() and ensureConnected() concurrently (mirrors onInstalled/onStartup alongside start()).
    const startPromise = bridge.start();
    const ensurePromise = bridge.ensureConnected();
    deferred.releaseFirstConfigRead?.();
    await Promise.all([startPromise, ensurePromise]);

    expect(sockets).toHaveLength(1);
    sockets[0].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "0.2.0" });
    expect(bridge.getStatus().state).toBe("connected");

    // Start pushProviderStatus() while connected, then reconnect onto a new unauthenticated socket before it resolves.
    blockNextProviderRead = true;
    const pushPromise = bridge.pushProviderStatus();
    await Promise.resolve();
    await bridge.reconnectNow();
    expect(sockets).toHaveLength(2);
    expect(sockets[0].listenerCount("message")).toBe(0);
    expect(sockets[0].listenerCount("close")).toBe(0);

    // Stray message/close on detached old socket must not affect new socket.
    sockets[0].simulateMessage({ type: "auth_error", message: "stale" });
    expect(bridge.getStatus().state).toBe("connecting");

    // Open socket #2 (authenticating, NOT yet auth_ok) and finish the delayed pushProviderStatus().
    sockets[1].simulateOpen();
    deferred.releaseProviderRead?.();
    await pushPromise;

    // Socket #2 must NOT have received a premature provider_status frame from the old socket's push.
    const sentTypesOnSocket2 = sockets[1].sent.map((frame) => (JSON.parse(frame) as { type: string }).type);
    expect(sentTypesOnSocket2).not.toContain("provider_status");

    bridge.stop();
  });

  it("validates auth_ok.protocolVersion: tolerates undefined/<=2 and rejects >2 with clear error", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
    });

    await bridge.start();
    sockets[0].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    // Reject future host protocolVersion > BRIDGE_PROTOCOL_VERSION
    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "9.0.0", protocolVersion: BRIDGE_PROTOCOL_VERSION + 1 });

    expect(sockets[0].closed).toBe(true);
    expect(bridge.getStatus().state).toBe("auth_failed");
    expect(bridge.getStatus().lastError).toContain("协议版本不兼容");
    expect(bridge.getStatus().lastError).toContain(`v${BRIDGE_PROTOCOL_VERSION + 1}`);

    // Reconnect and accept protocolVersion: 2
    await bridge.reconnectNow();
    expect(sockets).toHaveLength(2);
    sockets[1].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    sockets[1].simulateMessage({ type: "auth_ok", appVersion: "0.2.0", protocolVersion: BRIDGE_PROTOCOL_VERSION });
    expect(bridge.getStatus().state).toBe("connected");
    expect(bridge.getStatus().lastError).toBeUndefined();

    bridge.stop();
  });

  it("closes socket and triggers backoff reconnect if auth_ok is not received within 10s", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
      backoffDelaysMs: [1_000, 2_000],
    });

    await bridge.start();
    sockets[0].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    expect(bridge.getStatus().state).toBe("authenticating");
    expect(sockets[0].sent).toHaveLength(1);

    // At 9,999ms still waiting for auth_ok
    await vi.advanceTimersByTimeAsync(9_999);
    expect(sockets[0].closed).toBe(false);
    expect(bridge.getStatus().state).toBe("authenticating");

    // At 10,000ms auth handshake times out, closes socket, and schedules 1s backoff reconnect
    await vi.advanceTimersByTimeAsync(1);
    expect(sockets[0].closed).toBe(true);
    expect(bridge.getStatus().state).toBe("disconnected");
    expect(bridge.getStatus().lastError).toContain("超时");
    expect(sockets).toHaveLength(1);

    await vi.advanceTimersByTimeAsync(1_000);
    expect(sockets).toHaveLength(2);
    expect(bridge.getStatus().state).toBe("connecting");

    bridge.stop();
  });

  it("tracks missedPongs, resets on pong or inbound frame, and forces reconnect after 2 missed pongs", async () => {
    vi.useFakeTimers();
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
      pingIntervalMs: 20_000,
      backoffDelaysMs: [1_000, 2_000],
    });

    await bridge.start();
    sockets[0].simulateOpen();
    await vi.advanceTimersByTimeAsync(0);
    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "0.2.0", protocolVersion: 2 });
    expect(bridge.getStatus().state).toBe("connected");

    // Ping #1 sent at 20s -> answered with pong -> counter resets to 0
    await vi.advanceTimersByTimeAsync(20_000);
    expect(sockets[0].sent.map((s) => JSON.parse(s).type)).toEqual(["auth", "ping"]);
    sockets[0].simulateMessage({ type: "pong", ts: 1 });

    // Ping #2 sent at 40s (missedPongs -> 1), NO pong
    await vi.advanceTimersByTimeAsync(20_000);
    expect(sockets[0].closed).toBe(false);
    expect(sockets[0].sent.map((s) => JSON.parse(s).type)).toEqual(["auth", "ping", "ping"]);

    // Any inbound frame (e.g. copilot_cancel) also resets missedPongs to 0
    sockets[0].simulateMessage({ type: "copilot_cancel", requestId: "noop" });

    // Now miss 2 consecutive pongs:
    // +20s: Ping #3 sent (missedPongs = 1)
    await vi.advanceTimersByTimeAsync(20_000);
    expect(sockets[0].closed).toBe(false);
    // +40s: Ping #4 sent (missedPongs = 2)
    await vi.advanceTimersByTimeAsync(20_000);
    expect(sockets[0].closed).toBe(false);
    // +60s: missedPongs >= 2 -> force close & trigger backoff reconnect
    await vi.advanceTimersByTimeAsync(20_000);
    expect(sockets[0].closed).toBe(true);
    expect(bridge.getStatus().state).toBe("disconnected");
    expect(bridge.getStatus().lastError).toContain("pong");

    await vi.advanceTimersByTimeAsync(1_000);
    expect(sockets).toHaveLength(2);
    expect(bridge.getStatus().state).toBe("connecting");

    bridge.stop();
  });

  it("emits explicit stream_error for unsupported-provider and invalid-attachment instead of dropping", async () => {
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });
    const executeProvider = vi.fn(async ({ provider }) => ({
      fullText: `ok:${provider}`,
      cursor: { provider, conversationId: "conv-1" },
    }));
    let bridge!: LocalWsBridgeClient;
    const dispatcher = new CopilotRequestDispatcher({
      send: (msg) => {
        bridge.send(msg);
      },
      executeProvider,
      snapshotThrottleMs: 0,
    });
    bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
    });

    await bridge.start();
    sockets[0].simulateOpen();
    await new Promise((resolve) => setTimeout(resolve, 0));
    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "0.2.0", protocolVersion: 2 });

    // 1. Mixed unknown + valid provider: emits unsupported-provider for unknown AND executes valid provider
    sockets[0].simulateMessage({
      type: "copilot_request",
      requestId: "req_unknown_mix",
      providers: ["claude-web", "chatgpt-web"],
      prompt: "hello",
    });
    await new Promise((resolve) => setTimeout(resolve, 10));

    // 2. Invalid attachment: emits invalid-attachment stream_error and does NOT execute provider
    sockets[0].simulateMessage({
      type: "copilot_request",
      requestId: "req_bad_att",
      providers: ["gemini-web"],
      prompt: "hello",
      attachment: { name: "", mimeType: "text/plain" },
    });
    await new Promise((resolve) => setTimeout(resolve, 10));

    const frames = sockets[0].sent.slice(1).map((raw) => JSON.parse(raw));
    expect(frames).toContainEqual({
      type: "stream_error",
      requestId: "req_unknown_mix",
      provider: "claude-web",
      code: "unsupported-provider",
      message: "不支持的 AI 引擎: claude-web",
    });
    expect(frames).toContainEqual({
      type: "stream_done",
      requestId: "req_unknown_mix",
      provider: "chatgpt-web",
      fullText: "ok:chatgpt-web",
      cursor: { provider: "chatgpt-web", conversationId: "conv-1" },
    });
    expect(frames).toContainEqual({
      type: "stream_error",
      requestId: "req_bad_att",
      provider: "gemini-web",
      code: "invalid-attachment",
      message: "附件格式无效：缺少 name、mimeType 或 contentBase64 字段",
    });
    expect(executeProvider).toHaveBeenCalledTimes(1);

    bridge.stop();
  });

  it("aborts matching in-flight Qianwen RPC AbortController immediately on qianwen_rpc_cancel", async () => {
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "pair-token" });
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const abortedIds: string[] = [];
    const handleQianwenRpc = vi.fn(
      (req: QianwenRpcRequestMessage, signal?: AbortSignal) =>
        new Promise<Record<string, unknown>>((_resolve, reject) => {
          signal?.addEventListener("abort", () => {
            abortedIds.push(req.requestId);
            reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
          });
        }),
    );

    const bridge = new LocalWsBridgeClient({
      storage,
      dispatcher,
      handleQianwenRpc,
      createWebSocket: (url) => {
        const ws = new FakeWebSocket(url);
        sockets.push(ws);
        return ws;
      },
    });

    await bridge.start();
    sockets[0].simulateOpen();
    await new Promise((resolve) => setTimeout(resolve, 0));
    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "0.2.0", protocolVersion: 2 });

    sockets[0].simulateMessage({
      type: "qianwen_rpc_request",
      requestId: "rpc_cancel_me",
      action: "offline_poll",
      payload: { minutesId: "m1", noteId: "n1" },
    });
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(bridge.getStatus().activeRequestCount).toBe(1);

    sockets[0].simulateMessage({
      type: "qianwen_rpc_cancel",
      requestId: "rpc_cancel_me",
    });
    await new Promise((resolve) => setTimeout(resolve, 10));

    expect(abortedIds).toEqual(["rpc_cancel_me"]);
    expect(bridge.getStatus().activeRequestCount).toBe(0);
    const responses = sockets[0].sent
      .slice(1)
      .map((raw) => JSON.parse(raw))
      .filter((msg) => msg.type === "qianwen_rpc_response");
    expect(responses).toEqual([
      {
        type: "qianwen_rpc_response",
        requestId: "rpc_cancel_me",
        ok: false,
        code: "aborted",
        message: "千问控制面请求已取消",
      },
    ]);

    bridge.stop();
  });
});
