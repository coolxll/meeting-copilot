import { afterEach, describe, expect, it, vi } from "vitest";
import { streamKimiWebRpc } from "../src/providers/kimi-rpc";

function streamFrom(text: string): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(text));
      controller.close();
    },
  });
}

describe("kimi-rpc multi-turn support", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("creates chat on Turn 0, reuses chatId on Turn N, and emits cumulative snapshots", async () => {
    let createChatCalls = 0;
    const streamUrls: string[] = [];

    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: string | URL) => {
        const url = String(input);
        if (url === "https://www.kimi.com/api/chat") {
          createChatCalls += 1;
          return new Response(JSON.stringify({ id: "kimi-chat-77" }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.includes("/completion/stream")) {
          streamUrls.push(url);
          const sse = [
            `data: ${JSON.stringify({ event: "cmpl", text: "你好，" })}\n\n`,
            `data: ${JSON.stringify({ event: "cmpl", text: "这是 Kimi 纪要" })}\n\n`,
            `data: ${JSON.stringify({ event: "all_done" })}\n\n`,
          ].join("");
          return new Response(streamFrom(sse), {
            status: 200,
            headers: { "content-type": "text/event-stream" },
          });
        }
        throw new Error(`Unexpected URL: ${url}`);
      }),
    );

    const turn0Snapshots: string[] = [];
    const turn0 = await streamKimiWebRpc(
      "第一轮",
      { accessToken: "kimi-acc", refreshToken: "kimi-ref" },
      async () => undefined,
      new AbortController().signal,
      (text) => turn0Snapshots.push(text),
    );

    expect(createChatCalls).toBe(1);
    expect(turn0Snapshots).toEqual(["你好，", "你好，这是 Kimi 纪要"]);
    expect(turn0).toEqual({
      fullText: "你好，这是 Kimi 纪要",
      externalUrl: "https://www.kimi.com/chat/kimi-chat-77",
      cursor: {
        provider: "kimi-web",
        conversationId: "kimi-chat-77",
        externalUrl: "https://www.kimi.com/chat/kimi-chat-77",
      },
    });

    // Turn 1 reuses existing chatId
    const turn1 = await streamKimiWebRpc(
      "第二轮",
      { accessToken: "kimi-acc", refreshToken: "kimi-ref" },
      async () => undefined,
      new AbortController().signal,
      () => undefined,
      { cursor: turn0.cursor },
    );

    expect(createChatCalls).toBe(1);
    expect(streamUrls).toEqual([
      "https://www.kimi.com/api/chat/kimi-chat-77/completion/stream",
      "https://www.kimi.com/api/chat/kimi-chat-77/completion/stream",
    ]);
    expect(turn1.cursor.conversationId).toBe("kimi-chat-77");
  });
});
