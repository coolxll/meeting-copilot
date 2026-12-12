import { describe, expect, it } from "vitest";
import {
  CopilotRequestDispatcher,
  decodeBase64ToBytes,
  type ProviderExecutionParams,
} from "../src/bridge/dispatcher";
import { BridgeError } from "../src/protocol/errors";
import type { BridgeOutboundMessage } from "../src/protocol/types";

function encodeUtf8Base64(text: string): string {
  const bytes = new TextEncoder().encode(text);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
}

describe("CopilotRequestDispatcher", () => {
  it("fans out across multiple providers in parallel with independent stream events and decoded attachment", async () => {
    const outbound: BridgeOutboundMessage[] = [];
    const seenAttachments = new Map<string, string>();
    const startedOrder: string[] = [];
    const resolvers = new Map<string, () => void>();

    const dispatcher = new CopilotRequestDispatcher({
      send: (msg) => outbound.push(msg),
      snapshotThrottleMs: 0,
      executeProvider: async ({ provider, cursor, file, onSnapshot }: ProviderExecutionParams) => {
        startedOrder.push(provider);
        if (file) {
          seenAttachments.set(provider, `${file.name}:${file.size}:${new TextDecoder().decode(file.data)}`);
        }
        onSnapshot(`${provider}: partial`);
        await new Promise<void>((resolve) => resolvers.set(provider, resolve));
        onSnapshot(`${provider}: final`);
        return {
          fullText: `${provider}: final`,
          externalUrl: `https://example.com/${provider}`,
          cursor: {
            provider,
            conversationId: cursor?.conversationId || `new-${provider}`,
            externalUrl: `https://example.com/${provider}`,
          },
        };
      },
    });

    const markdown = "# 会议逐字稿\n- 讨论 P1 架构";
    const pending = dispatcher.handleRequest({
      type: "copilot_request",
      requestId: "req_parallel_1",
      providers: ["chatgpt-web", "gemini-web"],
      prompt: "请总结",
      cursors: {
        "chatgpt-web": { provider: "chatgpt-web", conversationId: "conv-1", parentMessageId: "m-1" },
      },
      attachment: {
        name: "transcript.md",
        mimeType: "text/markdown",
        contentBase64: encodeUtf8Base64(markdown),
      },
    });

    // Both providers must have started concurrently before either resolves.
    await Promise.resolve();
    expect(startedOrder).toEqual(["chatgpt-web", "gemini-web"]);
    expect(dispatcher.activeCount).toBe(1);

    // Resolve gemini first to verify out-of-order independent completion.
    resolvers.get("gemini-web")?.();
    resolvers.get("chatgpt-web")?.();
    await pending;

    expect(dispatcher.activeCount).toBe(0);
    const expectedDecoded = `transcript.md:${new TextEncoder().encode(markdown).byteLength}:${markdown}`;
    expect(seenAttachments.get("chatgpt-web")).toBe(expectedDecoded);
    expect(seenAttachments.get("gemini-web")).toBe(expectedDecoded);

    const doneEvents = outbound.filter((m) => m.type === "stream_done");
    expect(doneEvents).toHaveLength(2);
    expect(doneEvents.map((m) => m.provider).sort()).toEqual(["chatgpt-web", "gemini-web"]);
    expect(outbound.filter((m) => m.type === "stream_started")).toHaveLength(2);
    expect(outbound.filter((m) => m.type === "stream_snapshot").length).toBeGreaterThanOrEqual(2);
  });

  it("isolates single provider failure so sibling provider still succeeds", async () => {
    const outbound: BridgeOutboundMessage[] = [];
    const dispatcher = new CopilotRequestDispatcher({
      send: (msg) => outbound.push(msg),
      snapshotThrottleMs: 0,
      executeProvider: async ({ provider }) => {
        if (provider === "chatgpt-web") {
          throw new BridgeError("auth-required", "ChatGPT 登录已过期");
        }
        return {
          fullText: "Gemini OK",
          externalUrl: "https://gemini.google.com/app/ok",
          cursor: { provider: "gemini-web", conversationId: "c_ok", externalUrl: "https://gemini.google.com/app/ok" },
        };
      },
    });

    await dispatcher.handleRequest({
      type: "copilot_request",
      requestId: "req_partial_fail",
      providers: ["chatgpt-web", "gemini-web"],
      prompt: "分析风险",
    });

    expect(outbound).toContainEqual({
      type: "stream_error",
      requestId: "req_partial_fail",
      provider: "chatgpt-web",
      code: "auth-required",
      message: "ChatGPT 登录已过期",
    });
    expect(outbound).toContainEqual({
      type: "stream_done",
      requestId: "req_partial_fail",
      provider: "gemini-web",
      fullText: "Gemini OK",
      externalUrl: "https://gemini.google.com/app/ok",
      cursor: { provider: "gemini-web", conversationId: "c_ok", externalUrl: "https://gemini.google.com/app/ok" },
    });
  });

  it("propagates copilot_cancel immediately to all providers and emits aborted stream_error", async () => {
    const outbound: BridgeOutboundMessage[] = [];
    const abortedProviders: string[] = [];

    const dispatcher = new CopilotRequestDispatcher({
      send: (msg) => outbound.push(msg),
      snapshotThrottleMs: 0,
      executeProvider: ({ provider, signal }) =>
        new Promise((_resolve, reject) => {
          signal.addEventListener("abort", () => {
            abortedProviders.push(provider);
            reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
          });
        }),
    });

    const running = dispatcher.handleRequest({
      type: "copilot_request",
      requestId: "req_cancel_1",
      providers: ["chatgpt-web", "gemini-web"],
      prompt: "长文本",
    });

    await Promise.resolve();
    expect(dispatcher.cancelRequest("req_cancel_1")).toBe(true);
    await running;

    expect(abortedProviders.sort()).toEqual(["chatgpt-web", "gemini-web"]);
    const errorEvents = outbound.filter((m) => m.type === "stream_error");
    expect(errorEvents).toHaveLength(2);
    for (const evt of errorEvents) {
      expect(evt.code).toBe("aborted");
    }
  });

  it("decodes base64 attachments cleanly and reports upload-failed on malformed base64", async () => {
    const decoded = decodeBase64ToBytes(encodeUtf8Base64("Hello 中文 123"));
    expect(new TextDecoder().decode(decoded)).toBe("Hello 中文 123");

    const outbound: BridgeOutboundMessage[] = [];
    const dispatcher = new CopilotRequestDispatcher({
      send: (msg) => outbound.push(msg),
      executeProvider: async () => {
        throw new Error("should not execute");
      },
    });

    await dispatcher.handleRequest({
      type: "copilot_request",
      requestId: "req_bad_b64",
      providers: ["chatgpt-web"],
      prompt: "总结",
      attachment: {
        name: "bad.md",
        mimeType: "text/markdown",
        contentBase64: "%%%not-valid-base64%%%",
      },
    });

    expect(outbound).toEqual([
      {
        type: "stream_error",
        requestId: "req_bad_b64",
        provider: "chatgpt-web",
        code: "upload-failed",
        message: "附件 Base64 编码无效",
      },
    ]);
  });

  it("suppresses late frames from a superseded same-requestId run and deduplicates providers", async () => {
    const outbound: BridgeOutboundMessage[] = [];
    let attempt = 0;
    const hooks: {
      firstOnSnapshot?: (text: string) => void;
      rejectFirst?: (reason?: unknown) => void;
    } = {};

    const dispatcher = new CopilotRequestDispatcher({
      send: (msg) => outbound.push(msg),
      snapshotThrottleMs: 0,
      executeProvider: ({ provider, signal, onSnapshot }) => {
        attempt += 1;
        const currentAttempt = attempt;
        if (currentAttempt === 1) {
          hooks.firstOnSnapshot = onSnapshot;
          return new Promise((_resolve, reject) => {
            hooks.rejectFirst = reject;
            signal.addEventListener("abort", () => {
              // Reject asynchronously on next microtask, after replacement request has started.
              queueMicrotask(() => reject(signal.reason ?? new DOMException("Aborted", "AbortError")));
            });
          });
        }
        onSnapshot("second-partial");
        return Promise.resolve({
          fullText: "second-final",
          cursor: { provider, conversationId: "conv-2" },
        });
      },
    });

    const firstRun = dispatcher.handleRequest({
      type: "copilot_request",
      requestId: "req_dup_id",
      providers: ["chatgpt-web", "chatgpt-web"],
      prompt: "first",
    });
    await Promise.resolve();
    // Duplicate provider IDs in a single request must be deduplicated.
    expect(attempt).toBe(1);

    const secondRun = dispatcher.handleRequest({
      type: "copilot_request",
      requestId: "req_dup_id",
      providers: ["chatgpt-web"],
      prompt: "second",
    });

    await Promise.all([firstRun, secondRun]);
    // Late snapshot from superseded/completed run must be ignored.
    hooks.firstOnSnapshot?.("stale-late-snapshot");
    hooks.rejectFirst?.(new Error("late"));

    expect(outbound.filter((m) => m.type === "stream_error")).toHaveLength(0);
    expect(outbound.filter((m) => m.type === "stream_snapshot")).toEqual([
      {
        type: "stream_snapshot",
        requestId: "req_dup_id",
        provider: "chatgpt-web",
        text: "second-partial",
      },
    ]);
    expect(outbound.filter((m) => m.type === "stream_done")).toEqual([
      {
        type: "stream_done",
        requestId: "req_dup_id",
        provider: "chatgpt-web",
        fullText: "second-final",
        cursor: { provider: "chatgpt-web", conversationId: "conv-2" },
      },
    ]);
  });
});
