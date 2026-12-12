import { afterEach, describe, expect, it, vi } from "vitest";
import {
  buildGeminiRequestPayload,
  buildGeminiWebRequest,
  fetchGeminiPageContext,
  fetchGeminiWebContext,
  parseGeminiLine,
  streamGeminiWebRpc,
  type GeminiWebContext,
} from "../src/providers/gemini-rpc";

function buildGeminiLine(text: string, cid = "c_123", rid = "r_456", rcid = "rc_789"): string {
  const candidate: unknown[] = [];
  candidate[0] = rcid;
  candidate[1] = [text];
  const payload: unknown[] = [];
  payload[1] = [cid, rid];
  payload[4] = [candidate];
  return `)]}'${JSON.stringify([["wrb.fr", null, JSON.stringify(payload)]])}\n`;
}

function streamFrom(text: string): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(text));
      controller.close();
    },
  });
}

describe("gemini-rpc multi-turn support", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  const sampleContext: GeminiWebContext = {
    atValue: "at-token",
    blValue: "boq_assistant_2026",
    fSid: "123456789",
    locale: "zh-CN",
    authUser: "0",
  };

  it("builds Turn 0 payload with ['', '', ''] and Turn N payload with [cid, rid, rcid]", () => {
    expect(buildGeminiRequestPayload("首次提问")).toEqual([["首次提问"], null, ["", "", ""]]);

    expect(
      buildGeminiRequestPayload(
        "续聊提问",
        { uploadUrl: "/contrib_service/ttl_1d/file-1", name: "transcript.md" },
        {
          provider: "gemini-web",
          conversationId: "c_123",
          responseId: "r_456",
          choiceId: "rc_789",
        },
      ),
    ).toEqual([
      ["续聊提问", 0, null, [[["/contrib_service/ttl_1d/file-1"], "transcript.md"]]],
      null,
      ["c_123", "r_456", "rc_789"],
    ]);

    const req = buildGeminiWebRequest("续聊提问", sampleContext, {
      cursor: {
        provider: "gemini-web",
        conversationId: "c_123",
        responseId: "r_456",
        choiceId: "rc_789",
      },
    });
    const params = req.init.body as URLSearchParams;
    const outer = JSON.parse(params.get("f.req")!) as [null, string];
    const inner = JSON.parse(outer[1]) as unknown[];
    expect(inner[2]).toEqual(["c_123", "r_456", "rc_789"]);
  });

  it("parses StreamGenerate line and returns updated full ThreadCursor with stripped externalUrl", async () => {
    const parsed = parseGeminiLine(buildGeminiLine("Gemini 建议", "c_abc99", "r_resp2", "rc_choice2"));
    expect(parsed).toEqual({
      text: "Gemini 建议",
      thoughts: null,
      conversationId: "c_abc99",
      responseId: "r_resp2",
      choiceId: "rc_choice2",
    });

    let capturedFReq = "";
    vi.stubGlobal(
      "fetch",
      vi.fn(async (input: string | URL, init?: RequestInit) => {
        const url = String(input);
        if (url === "https://gemini.google.com/app") {
          return new Response(
            `<html lang="zh-CN"><script>{"SNlM0e":"at-1","cfb2h":"bl-1","FdrFJe":"sid-1"}</script></html>`,
            { status: 200, headers: { "content-type": "text/html" } },
          );
        }
        if (url.includes("StreamGenerate")) {
          capturedFReq = (init?.body as URLSearchParams).get("f.req") || "";
          const streamText =
            buildGeminiLine("第一句", "c_abc99", "r_resp2", "rc_choice2")
            + buildGeminiLine("第一句 + 第二句", "c_abc99", "r_resp2", "rc_choice2");
          return new Response(streamFrom(streamText), {
            status: 200,
            headers: { "content-type": "text/plain" },
          });
        }
        throw new Error(`Unexpected URL: ${url}`);
      }),
    );

    const snapshots: string[] = [];
    const result = await streamGeminiWebRpc(
      "请补充结论",
      new AbortController().signal,
      ({ text }) => snapshots.push(text),
      "0",
      {
        contextSource: "background",
        cursor: {
          provider: "gemini-web",
          conversationId: "c_abc99",
          responseId: "r_resp1",
          choiceId: "rc_choice1",
        },
      },
    );

    const parsedInner = JSON.parse((JSON.parse(capturedFReq) as [null, string])[1]) as unknown[];
    expect(parsedInner[2]).toEqual(["c_abc99", "r_resp1", "rc_choice1"]);
    expect(snapshots).toEqual(["第一句", "第一句 + 第二句"]);
    expect(result).toEqual({
      fullText: "第一句 + 第二句",
      externalUrl: "https://gemini.google.com/app/abc99",
      cursor: {
        provider: "gemini-web",
        conversationId: "c_abc99",
        responseId: "r_resp2",
        choiceId: "rc_choice2",
        externalUrl: "https://gemini.google.com/app/abc99",
      },
    });
  });
});

describe("gemini-rpc authUser strict isolation", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("never falls back to authUser '1' tab when requesting authUser '0', and vice versa", async () => {
    const executeScript = vi.fn();
    vi.stubGlobal("chrome", {
      tabs: {
        query: vi.fn(async () => [{ id: 101, url: "https://gemini.google.com/u/1/app", active: true }]),
      },
      scripting: { executeScript },
    });

    await expect(fetchGeminiPageContext("0")).rejects.toMatchObject({
      code: "api-unavailable",
    });
    expect(executeScript).not.toHaveBeenCalled();

    // Reverse: requesting authUser "1" when only authUser "0" tab is open must NEVER fall back to "0".
    vi.stubGlobal("chrome", {
      tabs: {
        query: vi.fn(async () => [{ id: 102, url: "https://gemini.google.com/app", active: true }]),
      },
      scripting: { executeScript },
    });

    await expect(fetchGeminiPageContext("1")).rejects.toMatchObject({
      code: "api-unavailable",
    });
    expect(executeScript).not.toHaveBeenCalled();
  });

  it("picks only the matching authUser '0' tab even when an authUser '1' tab is active", async () => {
    const executeScript = vi.fn(async ({ target }: { target: { tabId: number } }) => [
      {
        result: {
          atValue: `at-${target.tabId}`,
          blValue: "bl-1",
          fSid: "sid-1",
          locale: "zh-CN",
          authUser: target.tabId === 200 ? "0" : "1",
        } satisfies GeminiWebContext,
      },
    ]);

    vi.stubGlobal("chrome", {
      tabs: {
        query: vi.fn(async () => [
          { id: 201, url: "https://gemini.google.com/u/1/app", active: true },
          { id: 200, url: "https://gemini.google.com/app", active: false },
        ]),
      },
      scripting: { executeScript },
    });

    const ctx0 = await fetchGeminiPageContext("0");
    expect(ctx0.authUser).toBe("0");
    expect(ctx0.atValue).toBe("at-200");
    expect(executeScript).toHaveBeenCalledWith(expect.objectContaining({ target: { tabId: 200 } }));

    const ctx1 = await fetchGeminiPageContext("1");
    expect(ctx1.authUser).toBe("1");
    expect(ctx1.atValue).toBe("at-201");
    expect(executeScript).toHaveBeenCalledWith(expect.objectContaining({ target: { tabId: 201 } }));
  });

  it("rejects authUser mismatch strictly even when requested authUser is '0' (page & background)", async () => {
    // 1. Page context returns authUser "1" when "0" was requested -> must reject with auth-required
    vi.stubGlobal("chrome", {
      tabs: {
        query: vi.fn(async () => [{ id: 300, url: "https://gemini.google.com/app", active: true }]),
      },
      scripting: {
        executeScript: vi.fn(async () => [
          {
            result: {
              atValue: "at-wrong",
              blValue: "bl-1",
              fSid: "sid-1",
              locale: "en-US",
              authUser: "1",
            } satisfies GeminiWebContext,
          },
        ]),
      },
    });

    await expect(fetchGeminiPageContext("0")).rejects.toMatchObject({
      code: "auth-required",
    });

    // 2. Background fetch redirected / rendered for data-index="1" when "0" was requested -> must reject
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => {
        const resp = new Response(
          `<html lang="en-US" data-index="1"><script>{"SNlM0e":"at-1","cfb2h":"bl-1","FdrFJe":"sid-1"}</script></html>`,
          { status: 200, headers: { "content-type": "text/html" } },
        );
        Object.defineProperty(resp, "url", { value: "https://gemini.google.com/u/1/app" });
        return resp;
      }),
    );

    await expect(fetchGeminiWebContext(new AbortController().signal, "0")).rejects.toMatchObject({
      code: "auth-required",
    });
  });
});
