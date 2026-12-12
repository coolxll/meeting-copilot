import { afterEach, describe, expect, it, vi } from "vitest";
import {
  buildDeepSeekCompletionRequest,
  clearDeepSeekAccessTokenCache,
  streamDeepSeekWebRpc,
} from "../src/providers/deepseek-rpc";

function streamFrom(text: string): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(text));
      controller.close();
    },
  });
}

describe("deepseek-rpc multi-turn support", () => {
  afterEach(() => {
    clearDeepSeekAccessTokenCache();
    vi.restoreAllMocks();
  });

  it("builds Turn 0 completion request with parent_message_id: null and Turn N with numeric parent_message_id", () => {
    const turn0 = buildDeepSeekCompletionRequest(
      "第一轮",
      "sess-1",
      null,
      { userToken: "u-tok" },
      "pow-b64",
    );
    expect(JSON.parse(String(turn0.init.body))).toMatchObject({
      chat_session_id: "sess-1",
      parent_message_id: null,
      prompt: "第一轮",
    });

    const turnN = buildDeepSeekCompletionRequest(
      "第二轮",
      "sess-1",
      42,
      { userToken: "u-tok" },
      "pow-b64",
      ["file-1"],
    );
    expect(JSON.parse(String(turnN.init.body))).toMatchObject({
      chat_session_id: "sess-1",
      parent_message_id: 42,
      prompt: "第二轮",
      ref_file_ids: ["file-1"],
    });
  });

  it("creates a new session on Turn 0 and reuses sessionId + numeric parentMessageId on Turn N", async () => {
    let createSessionCalls = 0;
    const completionBodies: Record<string, unknown>[] = [];

    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: string | URL, init?: RequestInit) => {
        const url = String(input);
        if (url.endsWith("/api/v0/users/current")) {
          return new Response(JSON.stringify({ code: 0, data: { biz_data: { token: "short-access-tok" } } }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.endsWith("/api/v0/chat_session/create")) {
          createSessionCalls += 1;
          return new Response(
            JSON.stringify({ code: 0, data: { biz_data: { chat_session: { id: "sess-new-100" } } } }),
            { status: 200, headers: { "content-type": "application/json" } },
          );
        }
        if (url.endsWith("/api/v0/chat/create_pow_challenge")) {
          return new Response(
            JSON.stringify({
              code: 0,
              data: {
                biz_data: {
                  challenge: {
                    algorithm: "sha256",
                    challenge: "test-challenge",
                    difficulty: 0,
                    salt: "salt",
                    signature: "sig",
                  },
                },
              },
            }),
            { status: 200, headers: { "content-type": "application/json" } },
          );
        }
        if (url.endsWith("/api/v0/chat/completion")) {
          const parsedBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
          completionBodies.push(parsedBody);
          const nextMsgId = parsedBody.parent_message_id === null ? 10 : Number(parsedBody.parent_message_id) + 2;
          const sse = [
            `data: ${JSON.stringify({ v: { response: { message_id: nextMsgId, fragments: [{ type: "RESPONSE", content: "深度思考" }] } } })}\n\n`,
            `data: ${JSON.stringify({ p: "response/fragments/-1/content", o: "APPEND", v: "结论" })}\n\n`,
            "data: [DONE]\n\n",
          ].join("");
          return new Response(streamFrom(sse), {
            status: 200,
            headers: { "content-type": "text/event-stream" },
          });
        }
        throw new Error(`Unexpected URL: ${url}`);
      }),
    );

    // Turn 0
    const turn0Result = await streamDeepSeekWebRpc(
      "开场问题",
      { userToken: "user-tok-1" },
      new AbortController().signal,
      () => undefined,
    );

    expect(createSessionCalls).toBe(1);
    expect(completionBodies[0]).toMatchObject({
      chat_session_id: "sess-new-100",
      parent_message_id: null,
    });
    expect(turn0Result).toEqual({
      fullText: "深度思考结论",
      externalUrl: "https://chat.deepseek.com/a/chat/s/sess-new-100",
      cursor: {
        provider: "deepseek-web",
        conversationId: "sess-new-100",
        parentMessageId: "10",
        externalUrl: "https://chat.deepseek.com/a/chat/s/sess-new-100",
      },
    });

    // Turn 1: reuses sessionId without calling chat_session/create!
    const turn1Result = await streamDeepSeekWebRpc(
      "追问细节",
      { userToken: "user-tok-1" },
      new AbortController().signal,
      () => undefined,
      { cursor: turn0Result.cursor },
    );

    expect(createSessionCalls).toBe(1);
    expect(completionBodies[1]).toMatchObject({
      chat_session_id: "sess-new-100",
      parent_message_id: 10,
    });
    expect(turn1Result.cursor).toEqual({
      provider: "deepseek-web",
      conversationId: "sess-new-100",
      parentMessageId: "12",
      externalUrl: "https://chat.deepseek.com/a/chat/s/sess-new-100",
    });
  });
});
