import { describe, expect, it } from "vitest";
import { SseParser, readSseStream, type SseEvent } from "../src/providers/sse";

function chunkedByteStream(chunks: string[]): ReadableStream<Uint8Array> {
  const encoder = new TextEncoder();
  return new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) {
        controller.enqueue(encoder.encode(chunk));
      }
      controller.close();
    },
  });
}

describe("SseParser", () => {
  it("parses standard events with event name, id, multi-line data, and ignores comments", () => {
    const parser = new SseParser();
    const events = parser.feed(
      [
        ": keepalive comment",
        "event: delta",
        "id: evt-1",
        "data: line one",
        "data: line two",
        "",
        "data: plain payload",
        "",
        "",
      ].join("\n"),
    );

    expect(events).toEqual([
      { event: "delta", id: "evt-1", data: "line one\nline two" },
      { data: "plain payload" },
    ]);
  });

  it("handles CRLF, bare CR, and split \\r + \\n boundaries across chunks without empty phantom events", () => {
    const parser = new SseParser();
    const collected: SseEvent[] = [];

    collected.push(...parser.feed("event: msg\r"));
    collected.push(...parser.feed("\ndata: hello\r"));
    collected.push(...parser.feed("\n\r"));
    collected.push(...parser.feed("\ndata: world\r\r"));
    collected.push(...parser.end());

    expect(collected).toEqual([
      { event: "msg", data: "hello" },
      { data: "world" },
    ]);
  });

  it("flushes trailing unterminated event on end() and clears state on reset()", () => {
    const parser = new SseParser();
    expect(parser.feed("event: partial\ndata: unfinished")).toEqual([]);
    parser.reset();
    expect(parser.end()).toEqual([]);

    expect(parser.feed("data: final-no-trailing-newline")).toEqual([]);
    expect(parser.end()).toEqual([{ data: "final-no-trailing-newline" }]);
  });
});

describe("readSseStream", () => {
  it("streams chunked multi-byte UTF-8 SSE frames to completion", async () => {
    const encoder = new TextEncoder();
    const raw = encoder.encode('event: summary\ndata: {"text":"会议纪要：完成"}\n\ndata: [DONE]\n\n');
    // Split directly inside multi-byte UTF-8 sequence to verify streaming TextDecoder.
    const splitPoint = 28;
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(raw.slice(0, splitPoint));
        controller.enqueue(raw.slice(splitPoint));
        controller.close();
      },
    });

    const received: SseEvent[] = [];
    for await (const event of readSseStream(stream)) {
      received.push(event);
    }

    expect(received).toEqual([
      { event: "summary", data: '{"text":"会议纪要：完成"}' },
      { data: "[DONE]" },
    ]);
  });

  it("aborts immediately when signal is pre-aborted or aborted mid-stream", async () => {
    const preAborted = new AbortController();
    preAborted.abort(new DOMException("Pre-aborted", "AbortError"));
    await expect(async () => {
      for await (const _evt of readSseStream(chunkedByteStream(["data: hi\n\n"]), preAborted.signal)) {
        // should not yield
      }
    }).rejects.toThrow();

    const midAbort = new AbortController();
    let releaseSecondChunk!: () => void;
    const slowStream = new ReadableStream<Uint8Array>({
      async start(controller) {
        controller.enqueue(new TextEncoder().encode("data: first\n\n"));
        await new Promise<void>((resolve) => {
          releaseSecondChunk = resolve;
        });
        controller.enqueue(new TextEncoder().encode("data: second\n\n"));
        controller.close();
      },
    });

    const seen: string[] = [];
    await expect(async () => {
      for await (const evt of readSseStream(slowStream, midAbort.signal)) {
        seen.push(evt.data);
        midAbort.abort(new DOMException("Cancelled mid-stream", "AbortError"));
        releaseSecondChunk();
      }
    }).rejects.toThrow();

    expect(seen).toEqual(["first"]);
  });
});
