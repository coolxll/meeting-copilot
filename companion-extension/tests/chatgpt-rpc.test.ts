import { afterEach, describe, expect, it, vi } from "vitest";
import {
  buildChatGptWebRequest,
  parseChatGptStreamLine,
  streamChatGptWebRpc,
} from "../src/providers/chatgpt-rpc";

function sseStreamFrom(chunks: string[]): ReadableStream<Uint8Array> {
  const encoder = new TextEncoder();
  return new ReadableStream({
    start(controller) {
      for (const chunk of chunks) {
        controller.enqueue(encoder.encode(chunk));
      }
      controller.close();
    },
  });
}

describe("chatgpt-rpc multi-turn support", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("builds Turn 0 request with conversation_id: null and generated parent_message_id", () => {
    const request = buildChatGptWebRequest("总结会议背景", "access-tok-1", {
      model: "auto",
    });
    const body = JSON.parse(String(request.init.body)) as Record<string, unknown>;

    expect(request.url).toBe("https://chatgpt.com/backend-api/conversation");
    expect(body.conversation_id).toBeNull();
    expect(typeof body.parent_message_id).toBe("string");
    expect((body.parent_message_id as string).length).toBeGreaterThan(10);
  });

  it("builds Turn N request with cursor conversation_id and parent_message_id plus file attachment", () => {
    const request = buildChatGptWebRequest("基于新增讨论补充风险", "access-tok-1", {
      model: "gpt-4o",
      cursor: {
        provider: "chatgpt-web",
        conversationId: "conv-abc",
        parentMessageId: "msg-assistant-1",
      },
      fileReference: {
        id: "file-99",
        mimeType: "text/markdown",
        name: "transcript.md",
        size: 1234,
      },
    });
    const body = JSON.parse(String(request.init.body)) as {
      conversation_id: string | null;
      parent_message_id: string;
      messages: Array<{ metadata: { attachments?: Array<{ id: string; name: string }> } }>;
    };

    expect(body.conversation_id).toBe("conv-abc");
    expect(body.parent_message_id).toBe("msg-assistant-1");
    expect(body.messages[0].metadata.attachments?.[0]).toMatchObject({
      id: "file-99",
      name: "transcript.md",
    });
  });

  it("extracts both conversationId and assistantMessageId while ignoring user and reasoning messages", () => {
    const userLine = `data: ${JSON.stringify({
      conversation_id: "conv-abc",
      message: {
        id: "msg-user-1",
        author: { role: "user" },
        content: { content_type: "text", parts: ["hello"] },
      },
    })}`;
    expect(parseChatGptStreamLine(userLine)).toEqual({
      done: false,
      text: "",
      conversationId: "conv-abc",
    });

    const reasoningLine = `data: ${JSON.stringify({
      conversation_id: "conv-abc",
      message: {
        id: "msg-thought-1",
        author: { role: "assistant" },
        content: { content_type: "thoughts", parts: ["thinking..."] },
      },
    })}`;
    expect(parseChatGptStreamLine(reasoningLine)).toEqual({
      done: false,
      text: "",
      conversationId: "conv-abc",
    });

    const assistantLine = `data: ${JSON.stringify({
      conversation_id: "conv-abc",
      message: {
        id: "msg-assistant-2",
        author: { role: "assistant" },
        content: { content_type: "text", parts: ["这是最终建议"] },
      },
    })}`;
    expect(parseChatGptStreamLine(assistantLine)).toEqual({
      done: false,
      text: "这是最终建议",
      conversationId: "conv-abc",
      assistantMessageId: "msg-assistant-2",
    });
  });

  it("streams SSE and returns full ThreadCursor with externalUrl and parentMessageId", async () => {
    const conversationBodies: Record<string, unknown>[] = [];
    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: string | URL, init?: RequestInit) => {
        const url = String(input);
        if (url.endsWith("/backend-api/models")) {
          return new Response(JSON.stringify({ models: [{ slug: "auto" }] }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.endsWith("/backend-api/sentinel/chat-requirements")) {
          return new Response(JSON.stringify({ token: "req-tok", proofofwork: { required: false } }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.includes("/backend-api/accounts/check")) {
          return new Response(JSON.stringify({ accounts: {} }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.endsWith("/backend-api/conversation")) {
          conversationBodies.push(JSON.parse(String(init?.body)));
          const sse = [
            `data: ${JSON.stringify({
              conversation_id: "conv-abc",
              message: {
                id: "msg-assistant-2",
                author: { role: "assistant" },
                content: { content_type: "text", parts: ["第一段"] },
              },
            })}\n`,
            `data: ${JSON.stringify({
              conversation_id: "conv-abc",
              message: {
                id: "msg-assistant-2",
                author: { role: "assistant" },
                content: { content_type: "text", parts: ["第一段，第二段"] },
              },
            })}\n`,
            "data: [DONE]\n",
          ];
          return new Response(sseStreamFrom(sse), {
            status: 200,
            headers: { "content-type": "text/event-stream" },
          });
        }
        throw new Error(`Unexpected fetch URL: ${url}`);
      }),
    );

    const updates: string[] = [];
    const result = await streamChatGptWebRpc(
      "继续分析",
      { accessToken: "tok-1" },
      new AbortController().signal,
      ({ text }) => updates.push(text),
      {
        cursor: {
          provider: "chatgpt-web",
          conversationId: "conv-abc",
          parentMessageId: "msg-assistant-1",
        },
      },
    );

    expect(conversationBodies).toHaveLength(1);
    expect(conversationBodies[0].conversation_id).toBe("conv-abc");
    expect(conversationBodies[0].parent_message_id).toBe("msg-assistant-1");
    expect(updates).toEqual(["第一段", "第一段，第二段"]);
    expect(result).toEqual({
      fullText: "第一段，第二段",
      externalUrl: "https://chatgpt.com/c/conv-abc",
      cursor: {
        provider: "chatgpt-web",
        conversationId: "conv-abc",
        parentMessageId: "msg-assistant-2",
        externalUrl: "https://chatgpt.com/c/conv-abc",
      },
    });
  });

  it("never sets browser-forbidden Cookie, Origin, or Referer headers while keeping Oai-Device-Id", async () => {
    const req = buildChatGptWebRequest("测试请求头", "tok-1", { deviceId: "did-123" });
    const reqHeaders = new Headers(req.init.headers);
    expect(reqHeaders.get("Oai-Device-Id")).toBe("did-123");
    expect(reqHeaders.has("Cookie")).toBe(false);
    expect(reqHeaders.has("Origin")).toBe(false);
    expect(reqHeaders.has("Referer")).toBe(false);

    const seenHeaders: Headers[] = [];
    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: string | URL, init?: RequestInit) => {
        seenHeaders.push(new Headers(init?.headers));
        const url = String(input);
        if (url.endsWith("/backend-api/models")) {
          return new Response(JSON.stringify({ models: [{ slug: "auto" }] }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.endsWith("/backend-api/sentinel/chat-requirements")) {
          return new Response(JSON.stringify({ token: "req-tok", proofofwork: { required: false } }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        if (url.includes("/backend-api/accounts/check")) {
          return new Response(JSON.stringify({ accounts: {} }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        }
        return new Response(
          sseStreamFrom([
            `data: ${JSON.stringify({
              conversation_id: "conv-clean",
              message: {
                id: "msg-1",
                author: { role: "assistant" },
                content: { content_type: "text", parts: ["ok"] },
              },
            })}\n`,
            "data: [DONE]\n",
          ]),
          { status: 200, headers: { "content-type": "text/event-stream" } },
        );
      }),
    );

    await streamChatGptWebRpc(
      "hi",
      { accessToken: "tok-1", deviceId: "oai-did-cookie-val" },
      new AbortController().signal,
      () => undefined,
    );

    expect(seenHeaders.length).toBeGreaterThanOrEqual(4);
    for (const headers of seenHeaders) {
      expect(headers.has("Cookie")).toBe(false);
      expect(headers.has("Origin")).toBe(false);
      expect(headers.has("Referer")).toBe(false);
      expect(headers.get("Oai-Device-Id")).toBe("oai-did-cookie-val");
    }
  });
});
