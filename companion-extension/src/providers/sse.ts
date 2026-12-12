export interface SseEvent {
  event?: string;
  data: string;
  id?: string;
}

export class SseParser {
  private buffer = "";
  private dataLines: string[] = [];
  private eventName?: string;
  private eventId?: string;
  private trailingCarriageReturn = false;

  feed(chunk: string): SseEvent[] {
    let nextChunk = chunk;
    if (this.trailingCarriageReturn && nextChunk.length > 0) {
      this.trailingCarriageReturn = false;
      if (nextChunk.startsWith("\n")) {
        nextChunk = nextChunk.slice(1);
      }
    }
    this.buffer += nextChunk;
    const events: SseEvent[] = [];
    let newlineIndex: number;

    while ((newlineIndex = this.buffer.search(/\r\n|\n|\r/)) >= 0) {
      const isTrailingCr = this.buffer[newlineIndex] === "\r" && newlineIndex === this.buffer.length - 1;
      const newlineLength = this.buffer.startsWith("\r\n", newlineIndex) ? 2 : 1;
      const line = this.buffer.slice(0, newlineIndex);
      this.buffer = this.buffer.slice(newlineIndex + newlineLength);
      if (isTrailingCr) {
        this.trailingCarriageReturn = true;
      }
      if (line === "") {
        const event = this.flushEvent();
        if (event) events.push(event);
        continue;
      }
      if (line.startsWith(":")) continue;
      const separator = line.indexOf(":");
      const field = separator === -1 ? line : line.slice(0, separator);
      const value = separator === -1 ? "" : line.slice(separator + 1).replace(/^ /, "");
      if (field === "data") this.dataLines.push(value);
      else if (field === "event") this.eventName = value;
      else if (field === "id") this.eventId = value;
    }
    return events;
  }

  end(): SseEvent[] {
    this.trailingCarriageReturn = false;
    const events: SseEvent[] = [];
    if (this.buffer.length > 0) {
      this.buffer += "\n";
      events.push(...this.feed(""));
    }
    const event = this.flushEvent();
    if (event) events.push(event);
    return events;
  }

  reset(): void {
    this.buffer = "";
    this.dataLines = [];
    this.eventName = undefined;
    this.eventId = undefined;
    this.trailingCarriageReturn = false;
  }

  private flushEvent(): SseEvent | null {
    if (this.dataLines.length === 0) {
      this.eventName = undefined;
      this.eventId = undefined;
      return null;
    }
    const event: SseEvent = {
      data: this.dataLines.join("\n"),
      ...(this.eventName ? { event: this.eventName } : {}),
      ...(this.eventId ? { id: this.eventId } : {}),
    };
    this.dataLines = [];
    this.eventName = undefined;
    this.eventId = undefined;
    return event;
  }
}

export async function* readSseStream(stream: ReadableStream<Uint8Array>, signal?: AbortSignal): AsyncGenerator<SseEvent> {
  if (signal?.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
  const reader = stream.getReader();
  const decoder = new TextDecoder();
  const parser = new SseParser();
  let streamDone = false;
  const onAbort = () => {
    void reader.cancel(signal?.reason).catch(() => undefined);
  };
  signal?.addEventListener("abort", onAbort, { once: true });
  try {
    while (true) {
      if (signal?.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
      const { done, value } = await reader.read();
      if (signal?.aborted) throw signal.reason ?? new DOMException("Aborted", "AbortError");
      if (done) {
        streamDone = true;
        break;
      }
      for (const event of parser.feed(decoder.decode(value, { stream: true }))) yield event;
    }
    for (const event of parser.feed(decoder.decode())) yield event;
    for (const event of parser.end()) yield event;
  } finally {
    signal?.removeEventListener("abort", onAbort);
    if (!streamDone) {
      await reader.cancel().catch(() => undefined);
    }
    reader.releaseLock();
  }
}
