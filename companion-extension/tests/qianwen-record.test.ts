import { afterEach, describe, expect, it, vi } from "vitest";
import { CopilotRequestDispatcher } from "../src/bridge/dispatcher";
import { LocalWsBridgeClient, type WebSocketLike } from "../src/bridge/ws-bridge";
import { BridgeError } from "../src/protocol/errors";
import {
  ALL_QIANWEN_RPC_ACTIONS,
  QIANWEN_RECORD_LABEL,
  QIANWEN_RECORD_PROVIDER_ID,
  parseBridgeInboundMessage,
  serializeBridgeOutboundMessage,
  type BridgeOutboundMessage,
  type QianwenRpcAction,
  type QianwenRpcRequestMessage,
} from "../src/protocol/types";
import {
  QIANWEN_MANAGED_TAB_STORAGE_KEY,
  assertNoteApiOk,
  assertWorkspaceApiOk,
  createChromeQianwenRecordRuntime,
  handleQianwenRpcAction,
  mapQianwenError,
  normalizeOfflineChapters,
  normalizeOfflineParagraphs,
  runInQianwenMainWorld,
  type QianwenNoteApiOptions,
  type QianwenNoteApiResponse,
  type QianwenPageEvaluator,
  type QianwenSpaceApiResponse,
  type QianwenWorkspaceApiOptions,
  type QianwenWorkspaceApiResponse,
} from "../src/providers/qianwen-record";
import { createMemoryBridgeStorage } from "../src/providers/storage";

class FakeWebSocket implements WebSocketLike {
  readyState = 0;
  readonly sent: string[] = [];
  private readonly listeners = new Map<string, Set<(...args: unknown[]) => void>>();

  constructor(readonly url: string) {}

  send(data: string): void {
    this.sent.push(data);
  }

  close(): void {
    this.readyState = 3;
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
    this.readyState = 1;
    this.emit("open");
  }

  simulateMessage(payload: unknown): void {
    this.emit("message", { data: typeof payload === "string" ? payload : JSON.stringify(payload) });
  }

  private emit(type: string, ...args: unknown[]): void {
    for (const listener of this.listeners.get(type) ?? []) {
      listener(...args);
    }
  }
}

function okNote(data: Record<string, unknown>): QianwenNoteApiResponse {
  return {
    httpStatus: 200,
    ok: true,
    contentType: "application/json",
    json: { status: 0, code: "00000", data },
    text: null,
  };
}

function okWorkspace(data: Record<string, unknown>): QianwenWorkspaceApiResponse {
  return {
    httpStatus: 200,
    ok: true,
    json: { status: 0, code: 0, data },
    rawSnippet: null,
  };
}

function okSpace(json: Record<string, unknown>): QianwenSpaceApiResponse {
  return {
    httpStatus: 200,
    ok: true,
    json,
    rawSnippet: null,
  };
}

function createMockEvaluator(overrides: Partial<QianwenPageEvaluator> = {}): QianwenPageEvaluator {
  return {
    noteApi: vi.fn(async () => okNote({})),
    workspaceApi: vi.fn(async () => okWorkspace({})),
    spaceApi: vi.fn(async () => okSpace({ success: true, data: { list: [] } })),
    ...overrides,
  };
}

describe("qianwen-record wire protocol", () => {
  it("parses all 11 qianwen_rpc_request actions and rejects malformed frames", () => {
    for (const action of ALL_QIANWEN_RPC_ACTIONS) {
      const parsed = parseBridgeInboundMessage(
        JSON.stringify({
          type: "qianwen_rpc_request",
          requestId: `req_${action}`,
          action,
          payload: { sample: 1 },
        }),
      );
      expect(parsed).toEqual({
        type: "qianwen_rpc_request",
        requestId: `req_${action}`,
        action,
        payload: { sample: 1 },
      });
    }

    // Omitted payload defaults to empty object.
    expect(
      parseBridgeInboundMessage(
        JSON.stringify({
          type: "qianwen_rpc_request",
          requestId: "req_empty",
          action: "ticket_create",
        }),
      ),
    ).toEqual({
      type: "qianwen_rpc_request",
      requestId: "req_empty",
      action: "ticket_create",
      payload: {},
    });

    // Reject missing requestId, unknown action, or non-object payload.
    expect(
      parseBridgeInboundMessage(JSON.stringify({ type: "qianwen_rpc_request", action: "ticket_create", payload: {} })),
    ).toBeNull();
    expect(
      parseBridgeInboundMessage(
        JSON.stringify({ type: "qianwen_rpc_request", requestId: "r1", action: "unknown_action", payload: {} }),
      ),
    ).toBeNull();
    expect(
      parseBridgeInboundMessage(
        JSON.stringify({ type: "qianwen_rpc_request", requestId: "r2", action: "ticket_create", payload: [] }),
      ),
    ).toBeNull();
  });

  it("serializes qianwen_rpc_response ok & error frames and qianwen-record provider status verbatim", () => {
    const okFrame: BridgeOutboundMessage = {
      type: "qianwen_rpc_response",
      requestId: "req_ok_1",
      ok: true,
      result: { status: "finished" },
    };
    expect(JSON.parse(serializeBridgeOutboundMessage(okFrame))).toEqual(okFrame);

    const errFrame: BridgeOutboundMessage = {
      type: "qianwen_rpc_response",
      requestId: "req_err_1",
      ok: false,
      code: "auth-required",
      message: "请先登录千问",
    };
    expect(JSON.parse(serializeBridgeOutboundMessage(errFrame))).toEqual(errFrame);

    const statusFrame: BridgeOutboundMessage = {
      type: "provider_status",
      providers: [
        { id: "chatgpt-web", loggedIn: false, label: "ChatGPT Web" },
        { id: QIANWEN_RECORD_PROVIDER_ID, loggedIn: true, label: QIANWEN_RECORD_LABEL },
      ],
    };
    expect(JSON.parse(serializeBridgeOutboundMessage(statusFrame))).toEqual(statusFrame);
  });

  it("wires qianwen_rpc_request through LocalWsBridgeClient without crashing on errors", async () => {
    const sockets: FakeWebSocket[] = [];
    const storage = createMemoryBridgeStorage({ port: 47822, pairingToken: "tok" }, undefined, true);
    const dispatcher = new CopilotRequestDispatcher({
      send: () => undefined,
      executeProvider: vi.fn(),
    });
    const handleQianwenRpc = vi.fn(async (req: QianwenRpcRequestMessage) => {
      if (req.action === "ticket_delete") {
        throw new BridgeError("auth-required", "千问登录已失效");
      }
      if (req.action === "offline_summary") {
        throw new Error("boom");
      }
      return { status: "finished" };
    });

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

    // Auth frame includes qianwen-record with loggedIn: true.
    expect(sockets[0].sent).toHaveLength(1);
    const authFrame = JSON.parse(sockets[0].sent[0]);
    expect(authFrame.providers).toContainEqual({
      id: "qianwen-record",
      loggedIn: true,
      label: "千问录音(听悟)",
    });

    sockets[0].simulateMessage({ type: "auth_ok", appVersion: "0.1.0" });

    // Provider status push reflects updated qianwen-record readiness.
    await storage.setQianwenRecordReady(false);
    await bridge.pushProviderStatus();
    const statusFrame = JSON.parse(sockets[0].sent[1]);
    expect(statusFrame.type).toBe("provider_status");
    expect(statusFrame.providers).toContainEqual({
      id: "qianwen-record",
      loggedIn: false,
      label: "千问录音(听悟)",
    });

    // 1. Success response
    sockets[0].simulateMessage({
      type: "qianwen_rpc_request",
      requestId: "rpc_1",
      action: "ticket_finish",
      payload: { minutesId: "m1", noteId: "n1", taskId: "t1", materialId: "mat1", durationSec: 12 },
    });
    // 2. auth-required error response
    sockets[0].simulateMessage({
      type: "qianwen_rpc_request",
      requestId: "rpc_2",
      action: "ticket_delete",
      payload: { minutesId: "m1" },
    });
    // 3. Unexpected Error response (must never crash)
    sockets[0].simulateMessage({
      type: "qianwen_rpc_request",
      requestId: "rpc_3",
      action: "offline_summary",
      payload: { minutesId: "m1", noteId: "n1" },
    });

    await new Promise((resolve) => setTimeout(resolve, 10));

    const rpcResponses = sockets[0].sent
      .slice(1)
      .map((raw) => JSON.parse(raw))
      .filter((msg) => msg.type === "qianwen_rpc_response");

    expect(rpcResponses).toEqual([
      {
        type: "qianwen_rpc_response",
        requestId: "rpc_1",
        ok: true,
        result: { status: "finished" },
      },
      {
        type: "qianwen_rpc_response",
        requestId: "rpc_2",
        ok: false,
        code: "auth-required",
        message: "千问登录已失效",
      },
      {
        type: "qianwen_rpc_response",
        requestId: "rpc_3",
        ok: false,
        code: "api-unavailable",
        message: "boom",
      },
    ]);

    expect(bridge.getStatus().activeRequestCount).toBe(0);
    bridge.stop();
  });
});

describe("handleQianwenRpcAction (all 11 actions)", () => {
  it("1. ticket_create mints 1 or 2 tickets with optional title updates", async () => {
    const calls: Array<{ apiPath: string; options?: QianwenNoteApiOptions }> = [];
    let launchSeq = 0;
    const evaluator = createMockEvaluator({
      noteApi: vi.fn(async (apiPath, options) => {
        calls.push({ apiPath, options });
        if (apiPath === "/api/qianwen_note/minutes/launch") {
          launchSeq += 1;
          return okNote({ minutes_id: `min_${launchSeq}`, note_id: `note_${launchSeq}` });
        }
        if (apiPath === "/api/qianwen_note/audio/task/create") {
          const data = options?.data as { minutes_id: string };
          const idx = data.minutes_id.split("_")[1];
          return okNote({
            task_id: `task_${idx}`,
            material_id: `mat_${idx}`,
            meeting_join_url: `wss://tingwu.example/ws?id=${idx}`,
          });
        }
        return okNote({});
      }),
    });

    const result = await handleQianwenRpcAction(
      "ticket_create",
      { count: 2, title: "架构评审" },
      evaluator,
    );

    expect(result).toEqual({
      tickets: [
        {
          minutesId: "min_1",
          noteId: "note_1",
          taskId: "task_1",
          materialId: "mat_1",
          meetingJoinUrl: "wss://tingwu.example/ws?id=1",
        },
        {
          minutesId: "min_2",
          noteId: "note_2",
          taskId: "task_2",
          materialId: "mat_2",
          meetingJoinUrl: "wss://tingwu.example/ws?id=2",
        },
      ],
    });
    expect(calls.map((c) => c.apiPath)).toEqual([
      "/api/qianwen_note/minutes/launch",
      "/api/qianwen_note/audio/task/create",
      "/api/qianwen_note/note/update",
      "/api/qianwen_note/minutes/launch",
      "/api/qianwen_note/audio/task/create",
      "/api/qianwen_note/note/update",
    ]);
    expect(calls[2].options?.data).toEqual({ minutes_id: "min_1", note_id: "note_1", title: "架构评审-1" });
    expect(calls[5].options?.data).toEqual({ minutes_id: "min_2", note_id: "note_2", title: "架构评审-2" });
  });

  it("2. ticket_finish finishes task and updates title when provided", async () => {
    const noteApi = vi.fn(async () => okNote({}));
    const evaluator = createMockEvaluator({ noteApi });

    const result = await handleQianwenRpcAction(
      "ticket_finish",
      {
        minutesId: "min_1",
        noteId: "note_1",
        taskId: "task_1",
        materialId: "mat_1",
        durationSec: 185,
        title: "终稿会议",
      },
      evaluator,
    );

    expect(result).toEqual({ status: "finished" });
    expect(noteApi).toHaveBeenNthCalledWith(1, "/api/qianwen_note/audio/task/finish", {
      method: "POST",
      data: {
        task_id: "task_1",
        material_id: "mat_1",
        note_id: "note_1",
        minutes_id: "min_1",
        target_language: "",
        audio_duration: 185000,
        realtime_paragraphs: [],
      },
    });
    expect(noteApi).toHaveBeenNthCalledWith(2, "/api/qianwen_note/note/update", {
      method: "POST",
      data: { minutes_id: "min_1", note_id: "note_1", title: "终稿会议" },
    });
  });

  it("2b. ticket_finish prefers duration_ms over duration and sanitizes realtime_paragraphs", async () => {
    const noteApi = vi.fn(async () => okNote({}));
    const evaluator = createMockEvaluator({ noteApi });

    const result = await handleQianwenRpcAction(
      "ticket_finish",
      {
        minutes_id: "min_2",
        note_id: "note_2",
        task_id: "task_2",
        material_id: "mat_2",
        duration_ms: 6004.1,
        duration: 6,
        realtime_paragraphs: [
          { speaker: "  ", content: "第一句", word_first_start: -50 },
          { speaker: "发言人2", content: "   ", word_first_start: 100 },
          { speaker: "对方·发言人2", content: "第二句", word_first_start: 1234.6 },
        ],
      },
      evaluator,
    );

    expect(result).toEqual({ status: "finished" });
    expect(noteApi).toHaveBeenCalledTimes(1);
    expect(noteApi).toHaveBeenCalledWith("/api/qianwen_note/audio/task/finish", {
      method: "POST",
      data: {
        task_id: "task_2",
        material_id: "mat_2",
        note_id: "note_2",
        minutes_id: "min_2",
        target_language: "",
        audio_duration: 6004.1,
        realtime_paragraphs: [
          { speaker: "发言人1", content: "第一句", word_first_start: 0 },
          { speaker: "对方·发言人2", content: "第二句", word_first_start: 1235 },
        ],
      },
    });
  });

  it("3. ticket_delete deletes matched item or returns not_in_space", async () => {
    const spaceApi = vi.fn(async (apiPath: string) => {
      if (apiPath === "/assistant/digital/history/works/pagingList") {
        return okSpace({
          success: true,
          data: {
            list: [
              { workId: "min_found", workCode: "ai_note_minute", workDivision: "div_1" },
            ],
          },
        });
      }
      return okSpace({ success: true });
    });
    const evaluator = createMockEvaluator({ spaceApi });

    const deleted = await handleQianwenRpcAction("ticket_delete", { minutesId: "min_found" }, evaluator);
    expect(deleted).toEqual({ status: "deleted" });
    expect(spaceApi).toHaveBeenCalledWith("/assistant/digital/history/works/batch/delete", {
      items: [{ workCode: "ai_note_minute", workDivision: "div_1", workId: "min_found" }],
    });

    const missing = await handleQianwenRpcAction("ticket_delete", { minutesId: "min_missing" }, evaluator);
    expect(missing).toEqual({ status: "not_in_space" });
  });

  it("4. oss_token requests single-part OSS credentials and normalizes headers", async () => {
    const workspaceApi = vi.fn(async () =>
      okWorkspace({
        host: "https://bucket.oss-cn-beijing.aliyuncs.com",
        object: "audio/2026/meeting.m4a",
        bucket: "qwen-bucket",
        endpoint: "oss-cn-beijing.aliyuncs.com",
        content_type: "application/octet-stream",
        authorization: "OSS ak:sig",
        oss_headers: [
          { key: "x-oss-date", value: "Fri, 12 Dec 2026 00:00:00 GMT" },
          { key: "x-oss-security-token", value: "sts-token" },
        ],
      }),
    );
    const evaluator = createMockEvaluator({ workspaceApi });

    const result = await handleQianwenRpcAction(
      "oss_token",
      { fileName: "meeting.m4a", contentMd5Base64: "abc123==", size: 102400 },
      evaluator,
    );

    expect(workspaceApi).toHaveBeenCalledWith("/1/oss_token", {
      body: {
        file_name: "meeting.m4a",
        content_type: "application/octet-stream",
        content_md5: "abc123==",
        size: 102400,
      },
    });
    expect(result).toEqual({
      host: "https://bucket.oss-cn-beijing.aliyuncs.com",
      object: "audio/2026/meeting.m4a",
      bucket: "qwen-bucket",
      endpoint: "oss-cn-beijing.aliyuncs.com",
      contentType: "application/octet-stream",
      authorization: "OSS ak:sig",
      ossHeaders: [
        { key: "x-oss-date", value: "Fri, 12 Dec 2026 00:00:00 GMT" },
        { key: "x-oss-security-token", value: "sts-token" },
      ],
    });
  });

  it("5. oss_callback invokes meeting_summary callback and returns audioUrl", async () => {
    const workspaceApi = vi.fn(async () =>
      okWorkspace({ material_cdn_url: "https://cdn.qianwen.com/audio/meeting.m4a" }),
    );
    const evaluator = createMockEvaluator({ workspaceApi });

    const result = await handleQianwenRpcAction(
      "oss_callback",
      {
        fileName: "meeting.m4a",
        fileMd5Base64: "abc123==",
        fileType: "M4A",
        endpoint: "oss-cn-beijing.aliyuncs.com",
        bucket: "qwen-bucket",
        object: "audio/2026/meeting.m4a",
      },
      evaluator,
    );

    expect(workspaceApi).toHaveBeenCalledWith("/1/oss/callback", {
      extraParams: { entry: "meeting_summary" },
      body: {
        file_name: "meeting.m4a",
        file_md5: "abc123==",
        file_type: "M4A",
        endpoint: "oss-cn-beijing.aliyuncs.com",
        bucket: "qwen-bucket",
        object: "audio/2026/meeting.m4a",
      },
    });
    expect(result).toEqual({
      audioUrl: "https://cdn.qianwen.com/audio/meeting.m4a",
      materialUrl: "https://cdn.qianwen.com/audio/meeting.m4a",
    });
  });

  it("6. partupload_init initializes multipart upload", async () => {
    const workspaceApi = vi.fn(async () =>
      okWorkspace({ upload_id: "up_999", object: "audio/2026/large.m4a" }),
    );
    const evaluator = createMockEvaluator({ workspaceApi });

    const result = await handleQianwenRpcAction(
      "partupload_init",
      { fileName: "large.m4a", fileSize: 25_000_000, partCount: 3 },
      evaluator,
    );

    expect(workspaceApi).toHaveBeenCalledWith("/1/material/partupload/init", {
      body: {
        file_name: "large.m4a",
        file_size: 25_000_000,
        content_type: "application/octet-stream",
        part_count: 3,
      },
    });
    expect(result).toEqual({ uploadId: "up_999", object: "audio/2026/large.m4a" });
  });

  it("7. partupload_urls requests presigned part URLs and normalizes uploadUrls", async () => {
    const workspaceApi = vi.fn(async (_path: string, _opts: QianwenWorkspaceApiOptions) =>
      okWorkspace({
        upload_urls: [
          {
            part_number: 1,
            upload_url: "https://oss.example/part1",
            headers: { "x-oss-meta": "p1" },
          },
          {
            part_number: 2,
            url: "https://oss.example/part2",
            headers: { "x-oss-meta": "p2" },
          },
        ],
      }),
    );
    const evaluator = createMockEvaluator({ workspaceApi });

    const result = await handleQianwenRpcAction(
      "partupload_urls",
      {
        uploadId: "up_999",
        object: "audio/2026/large.m4a",
        parts: [
          { partNumber: 1, contentMd5Base64: "md5_1==", size: 10_485_760 },
          { partNumber: 2, contentMd5Base64: "md5_2==", size: 5_000_000 },
        ],
      },
      evaluator,
    );

    expect(workspaceApi).toHaveBeenCalledWith("/1/material/partupload/get_upload_urls", {
      body: {
        upload_id: "up_999",
        object: "audio/2026/large.m4a",
        part_list: [
          { part_number: 1, content_md5: "md5_1==", size: 10_485_760 },
          { part_number: 2, content_md5: "md5_2==", size: 5_000_000 },
        ],
      },
    });
    expect(result).toEqual({
      uploadUrls: [
        { partNumber: 1, url: "https://oss.example/part1", headers: { "x-oss-meta": "p1" } },
        { partNumber: 2, url: "https://oss.example/part2", headers: { "x-oss-meta": "p2" } },
      ],
    });
  });

  it("8. partupload_complete finalizes multipart upload and strips ETag quotes", async () => {
    const workspaceApi = vi.fn(async () =>
      okWorkspace({ material_url: "https://cdn.qianwen.com/audio/large.m4a" }),
    );
    const evaluator = createMockEvaluator({ workspaceApi });

    const result = await handleQianwenRpcAction(
      "partupload_complete",
      {
        uploadId: "up_999",
        object: "audio/2026/large.m4a",
        fileName: "large.m4a",
        fileType: "M4A",
        fullFileMd5Base64: "fullMd5==",
        etags: [
          { partNumber: 1, etag: '"ETAG1"' },
          { partNumber: 2, etag: "ETAG2" },
        ],
      },
      evaluator,
    );

    expect(workspaceApi).toHaveBeenCalledWith("/1/material/partupload/complete", {
      extraParams: { entry: "meeting_summary" },
      body: {
        upload_id: "up_999",
        object: "audio/2026/large.m4a",
        file_name: "large.m4a",
        file_type: "M4A",
        full_file_md5: "fullMd5==",
        part_etag_list: [
          { part_number: 1, etag: "ETAG1" },
          { part_number: 2, etag: "ETAG2" },
        ],
      },
    });
    expect(result).toEqual({
      audioUrl: "https://cdn.qianwen.com/audio/large.m4a",
      materialUrl: "https://cdn.qianwen.com/audio/large.m4a",
    });
  });

  it("9. offline_start runs exact 4-step prelude + optional title update", async () => {
    const sequence: Array<{ apiPath: string; data: unknown }> = [];
    const evaluator = createMockEvaluator({
      noteApi: vi.fn(async (apiPath, options) => {
        sequence.push({ apiPath, data: options?.data });
        if (apiPath === "/api/qianwen_note/minutes/launch") {
          return okNote({ minutes_id: "min_off_1", note_id: "note_off_1" });
        }
        if (apiPath === "/api/qianwen_note/audio/task/create") {
          return okNote({ task_id: "task_off_1", material_id: "mat_off_1" });
        }
        return okNote({});
      }),
    });

    const result = await handleQianwenRpcAction(
      "offline_start",
      {
        backupAudioUrl: "https://cdn.qianwen.com/audio/meeting.m4a",
        title: "会后精转测试",
      },
      evaluator,
    );

    expect(result).toEqual({
      minutesId: "min_off_1",
      noteId: "note_off_1",
      taskId: "task_off_1",
      materialId: "mat_off_1",
    });
    expect(sequence).toEqual([
      { apiPath: "/api/qianwen_note/minutes/launch", data: { template_id: "" } },
      { apiPath: "/api/qianwen_note/audio/task/create", data: { minutes_id: "min_off_1", note_id: "note_off_1" } },
      {
        apiPath: "/api/qianwen_note/audio/task/mark_as_finished",
        data: {
          task_id: "task_off_1",
          material_id: "mat_off_1",
          note_id: "note_off_1",
          minutes_id: "min_off_1",
          target_language: "",
          audio_duration: 1,
          drop_audio: false,
        },
      },
      {
        apiPath: "/api/qianwen_note/audio/task/transcription",
        data: {
          minutes_id: "min_off_1",
          note_id: "note_off_1",
          backup_audio_url: "https://cdn.qianwen.com/audio/meeting.m4a",
        },
      },
      {
        apiPath: "/api/qianwen_note/note/update",
        data: { minutes_id: "min_off_1", note_id: "note_off_1", title: "会后精转测试" },
      },
    ]);
  });

  it("10. offline_poll fetches audio/get and normalizes paragraphs and chapters", async () => {
    const noteApi = vi.fn(async () =>
      okNote({
        transfer_task: {
          status: 0,
          transfer_info: {
            paragraphs: [
              {
                paragraph_id: "para_1",
                speaker_id: "1",
                word_first_start: 1200,
                words: [
                  { start: 1200, end: 2100, text: "大家好，" },
                  { start: 2150, end: 3600, text: "开始今天的评审。" },
                ],
              },
              {
                id: "para_empty",
                speaker_id: "2",
                words: [{ start: 4000, end: 4200, text: "   " }],
              },
              {
                speaker_id: "2",
                start: 5000,
                end: 8200,
                text: "好的，我们先看数据库分片。",
              },
            ],
          },
        },
        chapter_task: {
          status: 0,
          chapter_info: [
            {
              id: "chap_1",
              start: 1000,
              end: 9000,
              headline: "开场与评审议题",
              summary: "明确本次数据库分片评审目标。",
            },
          ],
        },
      }),
    );
    const evaluator = createMockEvaluator({ noteApi });

    const result = await handleQianwenRpcAction(
      "offline_poll",
      { minutesId: "min_off_1", noteId: "note_off_1" },
      evaluator,
    );

    expect(noteApi).toHaveBeenCalledWith("/api/qianwen_note/audio/get", {
      method: "GET",
      params: { minutes_id: "min_off_1", note_id: "note_off_1" },
    });
    expect(result).toEqual({
      transferStatus: 0,
      chapterStatus: 0,
      paragraphs: [
        {
          paragraphId: "para_1",
          speakerId: "1",
          startMs: 1200,
          endMs: 3600,
          text: "大家好，开始今天的评审。",
        },
        {
          paragraphId: "p_3",
          speakerId: "2",
          startMs: 5000,
          endMs: 8200,
          text: "好的，我们先看数据库分片。",
        },
      ],
      chapters: [
        {
          id: "chap_1",
          startMs: 1000,
          endMs: 9000,
          headline: "开场与评审议题",
          summary: "明确本次数据库分片评审目标。",
        },
      ],
      transfer_task: { status: 0 },
      chapter_task: { status: 0 },
    });
  });

  it("11. offline_summary fetches raw SSE AI summary text", async () => {
    const ssePayload = 'event: message\ndata: {"content":"## 会议纪要\\n- 决定采用双轨方案"}\n\n';
    const noteApi = vi.fn(async () => ({
      httpStatus: 200,
      ok: true,
      contentType: "text/event-stream",
      json: null,
      text: ssePayload,
    }));
    const evaluator = createMockEvaluator({ noteApi });

    const result = await handleQianwenRpcAction(
      "offline_summary",
      { minutesId: "min_off_1", noteId: "note_off_1" },
      evaluator,
    );

    expect(noteApi).toHaveBeenCalledWith("/api/qianwen_note/note/ai_summary", {
      method: "GET",
      params: { minutes_id: "min_off_1", note_id: "note_off_1" },
    });
    expect(result).toEqual({ summaryRaw: ssePayload });
  });

  it("accepts snake_case Swift BridgeQianwenRecordProvider payloads seamlessly across actions", async () => {
    const noteApi = vi.fn(async (apiPath: string) => {
      if (apiPath === "/api/qianwen_note/minutes/launch") return okNote({ minutes_id: "m_s", note_id: "n_s" });
      if (apiPath === "/api/qianwen_note/audio/task/create") return okNote({ task_id: "t_s", material_id: "mat_s" });
      if (apiPath === "/api/qianwen_note/audio/get") {
        return okNote({
          transfer_task: { status: 0, transfer_info: { paragraphs: [{ paragraph_id: "p1", speaker_id: "1", start: 0, end: 500, text: "测试" }] } },
          chapter_task: { status: 0, chapter_info: [] },
        });
      }
      if (apiPath === "/api/qianwen_note/note/ai_summary") {
        return { httpStatus: 200, ok: true, contentType: "text/event-stream", json: null, text: "data: ok\n" };
      }
      return okNote({});
    });
    const workspaceApi = vi.fn(async (apiPath: string) => {
      if (apiPath === "/1/oss_token") {
        return okWorkspace({
          host: "https://h.oss",
          object: "o",
          bucket: "b",
          endpoint: "ep",
          content_type: "application/octet-stream",
          authorization: "auth",
          oss_headers: [],
        });
      }
      if (apiPath === "/1/oss/callback" || apiPath === "/1/material/partupload/complete") {
        return okWorkspace({ material_cdn_url: "https://cdn/audio.m4a" });
      }
      if (apiPath === "/1/material/partupload/init") return okWorkspace({ upload_id: "u1", object: "o" });
      return okWorkspace({ upload_urls: [{ part_number: 1, upload_url: "https://oss/p1", headers: {} }] });
    });
    const spaceApi = vi.fn(async () => okSpace({ success: true, data: { list: [] } }));
    const evaluator = createMockEvaluator({ noteApi, workspaceApi, spaceApi });

    expect(
      await handleQianwenRpcAction(
        "ticket_finish",
        { minutes_id: "m1", note_id: "n1", task_id: "t1", material_id: "mat1", duration: 42 },
        evaluator,
      ),
    ).toEqual({ status: "finished" });
    expect(await handleQianwenRpcAction("ticket_delete", { minutes_id: "m1" }, evaluator)).toEqual({
      status: "not_in_space",
    });
    expect(
      await handleQianwenRpcAction(
        "oss_token",
        { file_name: "a.m4a", content_type: "application/octet-stream", content_md5: "md5==", size: 12 },
        evaluator,
      ),
    ).toMatchObject({ host: "https://h.oss", object: "o" });
    expect(
      await handleQianwenRpcAction(
        "oss_callback",
        { file_name: "a.m4a", file_md5: "md5==", file_type: "M4A", endpoint: "ep", bucket: "b", object: "o" },
        evaluator,
      ),
    ).toEqual({ audioUrl: "https://cdn/audio.m4a", materialUrl: "https://cdn/audio.m4a" });
    expect(
      await handleQianwenRpcAction(
        "partupload_init",
        { file_name: "a.m4a", file_size: 20_000_000, part_count: 2 },
        evaluator,
      ),
    ).toEqual({ uploadId: "u1", object: "o" });
    expect(
      await handleQianwenRpcAction(
        "partupload_urls",
        { upload_id: "u1", object: "o", part_list: [{ part_number: 1, content_md5: "md5==", size: 10_000_000 }] },
        evaluator,
      ),
    ).toEqual({ uploadUrls: [{ partNumber: 1, url: "https://oss/p1", headers: {} }] });
    expect(
      await handleQianwenRpcAction(
        "partupload_complete",
        {
          upload_id: "u1",
          object: "o",
          file_name: "a.m4a",
          file_type: "M4A",
          full_file_md5: "full==",
          part_etag_list: [{ part_number: 1, etag: "E1" }],
        },
        evaluator,
      ),
    ).toEqual({ audioUrl: "https://cdn/audio.m4a", materialUrl: "https://cdn/audio.m4a" });
    expect(
      await handleQianwenRpcAction("offline_start", { backup_audio_url: "https://cdn/audio.m4a" }, evaluator),
    ).toEqual({ minutesId: "m_s", noteId: "n_s", taskId: "t_s", materialId: "mat_s" });
    expect(await handleQianwenRpcAction("offline_poll", { minutes_id: "m_s", note_id: "n_s" }, evaluator)).toMatchObject({
      transferStatus: 0,
      chapterStatus: 0,
      transfer_task: { status: 0 },
      chapter_task: { status: 0 },
    });
    expect(
      await handleQianwenRpcAction("offline_summary", { minutes_id: "m_s", note_id: "n_s" }, evaluator),
    ).toEqual({ summaryRaw: "data: ok\n" });
  });
});

describe("normalizers and auth-required error mapping", () => {
  it("normalizes mixed paragraph and chapter schemas defensively", () => {
    const paragraphs = normalizeOfflineParagraphs([
      {
        paragraphId: "p_camel",
        speakerId: "speaker_A",
        startMs: 100,
        endMs: 50, // clamped to >= startMs
        text: "  你好世界  ",
      },
      {
        words: [{ start: 1000, end: 1500, text: "逐词" }, { start: 1500, end: 2200, text: "拼接" }],
      },
      null,
      "invalid",
    ]);
    expect(paragraphs).toEqual([
      { paragraphId: "p_camel", speakerId: "speaker_A", startMs: 100, endMs: 100, text: "你好世界" },
      { paragraphId: "p_2", speakerId: "", startMs: 1000, endMs: 2200, text: "逐词拼接" },
    ]);

    const chapters = normalizeOfflineChapters([
      { chapter_id: "c1", start_ms: 0, end_ms: 30000, title: "议题一", summary: "背景介绍" },
      { start: 30000, headline: "议题二" },
    ]);
    expect(chapters).toEqual([
      { id: "c1", startMs: 0, endMs: 30000, headline: "议题一", summary: "背景介绍" },
      { id: "ch_2", startMs: 30000, endMs: 30000, headline: "议题二", summary: "" },
    ]);
  });

  it("maps Baxia missing/empty errors and 401/403/A0220 responses to auth-required", async () => {
    for (const marker of ["BAXIA_STORAGE_MISSING", "BAXIA_DVIDN_MISSING", "BAXIA_SALT_POOL_EMPTY:qwen_note_api"]) {
      const mapped = mapQianwenError(new Error(marker));
      expect(mapped).toBeInstanceOf(BridgeError);
      expect(mapped.code).toBe("auth-required");
    }

    // noteApi A0220 / 401 / 403
    expect(() =>
      assertNoteApiOk(
        { httpStatus: 200, ok: true, json: { status: 1, code: "A0220", msg: "login expired" }, text: null },
        "minutes/launch",
      ),
    ).toThrowError(BridgeError);
    try {
      assertNoteApiOk(
        { httpStatus: 200, ok: true, json: { status: 1, code: "A0220", msg: "login expired" }, text: null },
        "minutes/launch",
      );
    } catch (err) {
      expect((err as BridgeError).code).toBe("auth-required");
    }

    try {
      assertWorkspaceApiOk({ httpStatus: 401, ok: false, json: null, rawSnippet: "Unauthorized" }, "oss_token");
    } catch (err) {
      expect((err as BridgeError).code).toBe("auth-required");
    }

    // Through handleQianwenRpcAction when evaluator throws BAXIA_STORAGE_MISSING
    const baxiaMissingEvaluator = createMockEvaluator({
      noteApi: vi.fn(async () => {
        throw new Error("BAXIA_STORAGE_MISSING");
      }),
    });
    await expect(
      handleQianwenRpcAction("ticket_create", { count: 1 }, baxiaMissingEvaluator),
    ).rejects.toMatchObject({
      code: "auth-required",
    });

    // Through handleQianwenRpcAction on spaceApi 403
    const space403Evaluator = createMockEvaluator({
      spaceApi: vi.fn(async () => ({ httpStatus: 403, ok: false, json: null, rawSnippet: "Forbidden" })),
    });
    await expect(
      handleQianwenRpcAction("ticket_delete", { minutesId: "m1" }, space403Evaluator),
    ).rejects.toMatchObject({
      code: "auth-required",
    });

    // Through handleQianwenRpcAction on offline_summary A0220
    const summaryAuthEvaluator = createMockEvaluator({
      noteApi: vi.fn(async () => ({
        httpStatus: 200,
        ok: true,
        json: { status: 1, code: "A0220", msg: "not logged in" },
        text: null,
      })),
    });
    await expect(
      handleQianwenRpcAction("offline_summary", { minutesId: "m1", noteId: "n1" }, summaryAuthEvaluator),
    ).rejects.toMatchObject({
      code: "auth-required",
    });
  });

  it("ensures every QianwenRpcAction validates required inputs cleanly with api-contract", async () => {
    const evaluator = createMockEvaluator();
    const invalidCases: Array<[QianwenRpcAction, Record<string, unknown>]> = [
      ["ticket_create", { count: 3 }],
      ["ticket_finish", { minutesId: "m1" }],
      ["ticket_delete", {}],
      ["oss_token", { fileName: "a.m4a", contentMd5Base64: "x", size: -1 }],
      ["oss_callback", { fileName: "a.m4a" }],
      ["partupload_init", { fileName: "a.m4a", fileSize: 100, partCount: 0 }],
      ["partupload_urls", { uploadId: "u", object: "o", parts: [] }],
      ["partupload_complete", { uploadId: "u", object: "o", fileName: "a.m4a", fileType: "M4A", fullFileMd5Base64: "m", etags: [] }],
      ["offline_start", {}],
      ["offline_poll", { minutesId: "m1" }],
      ["offline_summary", { noteId: "n1" }],
    ];

    for (const [action, payload] of invalidCases) {
      await expect(handleQianwenRpcAction(action, payload, evaluator)).rejects.toMatchObject({
        code: "api-contract",
      });
    }
  });
});

describe("qianwen-record hardening: abort/cancel, missing noteId resolution, IIFE isolation & idle helper tab", () => {
  afterEach(() => {
    vi.useRealTimers();
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("propagates abort/cancel signal immediately in handleQianwenRpcAction", async () => {
    // 1. Pre-aborted signal rejects before invoking evaluator
    const preAborted = new AbortController();
    preAborted.abort(new DOMException("Cancelled before start", "AbortError"));
    const neverCalledNoteApi = vi.fn();
    await expect(
      handleQianwenRpcAction(
        "offline_poll",
        { minutesId: "min_1", noteId: "note_1" },
        createMockEvaluator({ noteApi: neverCalledNoteApi }),
        preAborted.signal,
      ),
    ).rejects.toMatchObject({ code: "aborted" });
    expect(neverCalledNoteApi).not.toHaveBeenCalled();

    // 2. Mid-flight abort rejects immediately and passes signal into evaluator
    const midAbort = new AbortController();
    let observedSignal: AbortSignal | undefined;
    const hangingEvaluator = createMockEvaluator({
      noteApi: vi.fn(
        (_path, _opts, signal) =>
          new Promise<QianwenNoteApiResponse>((_resolve, reject) => {
            observedSignal = signal;
            signal?.addEventListener("abort", () => {
              reject(new DOMException("Aborted mid-flight", "AbortError"));
            });
          }),
      ),
    });

    const pending = handleQianwenRpcAction(
      "offline_poll",
      { minutesId: "min_1", noteId: "note_1" },
      hangingEvaluator,
      midAbort.signal,
    );
    await Promise.resolve();
    expect(observedSignal).toBe(midAbort.signal);
    midAbort.abort(new DOMException("User cancelled", "AbortError"));
    await expect(pending).rejects.toMatchObject({ code: "aborted" });
  });

  it("resolves missing/empty noteId in offline_poll and offline_summary via listRecords or optional API", async () => {
    // Case A: offline_poll resolves noteId from space pagingList matching minutesId
    const spaceApi = vi.fn(async () =>
      okSpace({
        success: true,
        data: {
          list: [
            {
              workId: "min_resume_1",
              workCode: "ai_note_minute",
              extInfo: JSON.stringify({ note_id: "note_resolved_42" }),
            },
          ],
        },
      }),
    );
    const noteApi = vi.fn(async (apiPath: string) => {
      if (apiPath === "/api/qianwen_note/audio/get") {
        return okNote({
          transfer_task: {
            status: 0,
            transfer_info: {
              paragraphs: [{ paragraph_id: "p1", speaker_id: "1", start: 0, end: 1000, text: "恢复成功" }],
            },
          },
          chapter_task: { status: 0, chapter_info: [] },
        });
      }
      return {
        httpStatus: 200,
        ok: true,
        contentType: "text/event-stream",
        json: null,
        text: "data: resumed-summary\n",
      };
    });
    const evaluator = createMockEvaluator({ noteApi, spaceApi });

    const pollResult = await handleQianwenRpcAction("offline_poll", { minutesId: "min_resume_1" }, evaluator);
    expect(spaceApi).toHaveBeenCalledWith("/assistant/digital/history/works/pagingList", {
      workCodes: ["ai_note_minute"],
      pageNum: 1,
      pageSize: 50,
    });
    expect(noteApi).toHaveBeenCalledWith("/api/qianwen_note/audio/get", {
      method: "GET",
      params: { minutes_id: "min_resume_1", note_id: "note_resolved_42" },
    });
    expect(pollResult).toMatchObject({
      noteId: "note_resolved_42",
      transferStatus: 0,
      chapterStatus: 0,
      paragraphs: [{ paragraphId: "p1", speakerId: "1", startMs: 0, endMs: 1000, text: "恢复成功" }],
    });

    const summaryResult = await handleQianwenRpcAction(
      "offline_summary",
      { minutes_id: "min_resume_1", note_id: "" },
      evaluator,
    );
    expect(noteApi).toHaveBeenCalledWith("/api/qianwen_note/note/ai_summary", {
      method: "GET",
      params: { minutes_id: "min_resume_1", note_id: "note_resolved_42" },
    });
    expect(summaryResult).toEqual({ summaryRaw: "data: resumed-summary\n" });

    // Case B: listRecords has no match, but audio/get accepts minutes_id alone and returns task + note_id
    const optionalEvaluator = createMockEvaluator({
      spaceApi: vi.fn(async () => okSpace({ success: true, data: { list: [] } })),
      noteApi: vi.fn(async () =>
        okNote({
          note_id: "note_from_audio_get",
          transfer_task: { status: 1, transfer_info: { paragraphs: [] } },
          chapter_task: { status: 1, chapter_info: [] },
        }),
      ),
    });
    const optionalResult = await handleQianwenRpcAction(
      "offline_poll",
      { minutesId: "min_optional_1" },
      optionalEvaluator,
    );
    expect(optionalEvaluator.noteApi).toHaveBeenCalledWith("/api/qianwen_note/audio/get", {
      method: "GET",
      params: { minutes_id: "min_optional_1" },
    });
    expect(optionalResult).toMatchObject({
      noteId: "note_from_audio_get",
      transferStatus: 1,
      chapterStatus: 1,
    });
  });

  it("runs MAIN-world helper in isolated IIFE without global window.__mcQianwenRecord and aborts fetch on cancel", async () => {
    const target = new EventTarget();
    const fakeWindow = Object.assign(target, {}) as unknown as Window & Record<string, unknown>;
    vi.stubGlobal("window", fakeWindow);

    let capturedSignal: AbortSignal | undefined;
    vi.stubGlobal(
      "fetch",
      vi.fn(
        (_url: string, init?: RequestInit) =>
          new Promise<Response>((_resolve, reject) => {
            capturedSignal = init?.signal ?? undefined;
            capturedSignal?.addEventListener("abort", () => {
              reject(capturedSignal?.reason ?? new DOMException("Aborted", "AbortError"));
            });
          }),
      ),
    );

    const cancelEventName = "mc:qw:cancel:test-random-key";
    const pending = runInQianwenMainWorld(
      { kind: "space_api", apiPath: "/assistant/digital/history/works/pagingList", body: { pageNum: 1 } },
      { cancelEventName, timeoutMs: 40_000 },
    );
    await Promise.resolve();

    expect("__mcQianwenRecord" in fakeWindow).toBe(false);
    expect(capturedSignal).toBeDefined();
    expect(capturedSignal?.aborted).toBe(false);

    fakeWindow.dispatchEvent(new Event(cancelEventName));
    const outcome = await pending;
    expect(capturedSignal?.aborted).toBe(true);
    expect(outcome).toMatchObject({ ok: false, aborted: true });
  });

  it("persists extension-created helper tab ID in chrome.storage.session and closes it after inactivity", async () => {
    vi.useFakeTimers();
    const sessionStore = new Map<string, unknown>();
    const createdTabs = new Map<number, chrome.tabs.Tab>();
    let nextTabId = 500;

    const removeTab = vi.fn(async (tabId: number) => {
      createdTabs.delete(tabId);
    });

    vi.stubGlobal("chrome", {
      cookies: {
        get: vi.fn(async () => ({ name: "tongyi_sso_ticket_hash", value: "cookie-ok" })),
      },
      storage: {
        session: {
          get: vi.fn(async (keys: string | string[]) => {
            const list = Array.isArray(keys) ? keys : [keys];
            const out: Record<string, unknown> = {};
            for (const key of list) {
              if (sessionStore.has(key)) out[key] = sessionStore.get(key);
            }
            return out;
          }),
          set: vi.fn(async (items: Record<string, unknown>) => {
            for (const [k, v] of Object.entries(items)) sessionStore.set(k, v);
          }),
          remove: vi.fn(async (keys: string | string[]) => {
            const list = Array.isArray(keys) ? keys : [keys];
            for (const key of list) sessionStore.delete(key);
          }),
        },
      },
      tabs: {
        query: vi.fn(async () => [...createdTabs.values()]),
        create: vi.fn(async ({ url, active }: { url: string; active?: boolean }) => {
          const id = nextTabId++;
          const tab: chrome.tabs.Tab = {
            id,
            url,
            status: "complete",
            active: Boolean(active),
            index: 0,
            pinned: false,
            highlighted: false,
            windowId: 1,
            incognito: false,
            selected: false,
            discarded: false,
            autoDiscardable: true,
            groupId: -1,
            frozen: false,
          };
          createdTabs.set(id, tab);
          return tab;
        }),
        get: vi.fn(async (tabId: number) => {
          const tab = createdTabs.get(tabId);
          if (!tab) throw new Error(`No tab with id: ${tabId}`);
          return tab;
        }),
        remove: removeTab,
      },
      scripting: {
        executeScript: vi.fn(async ({ args }: { args: unknown[] }) => {
          const call = args[0] as { kind: string };
          if (call.kind === "check_baxia") {
            return [
              {
                result: {
                  ok: true,
                  data: {
                    hasBaxia: true,
                    hasCookie: true,
                    saltPoolSize: 50,
                    noteSaltPoolSize: 50,
                    workspaceSaltPoolSize: 50,
                  },
                },
              },
            ];
          }
          return [
            {
              result: {
                ok: true,
                data: okSpace({ success: true, data: { list: [] } }),
              },
            },
          ];
        }),
      },
    });

    const storage = createMemoryBridgeStorage();
    const runtime = createChromeQianwenRecordRuntime({ storage, idleCloseMs: 5 * 60 * 1000 });

    const res = await runtime.handleRpcRequest({
      type: "qianwen_rpc_request",
      requestId: "rpc_idle_1",
      action: "ticket_delete",
      payload: { minutesId: "min_none" },
    });
    expect(res).toEqual({ status: "not_in_space" });
    expect(sessionStore.get(QIANWEN_MANAGED_TAB_STORAGE_KEY)).toBe(500);
    expect(removeTab).not.toHaveBeenCalled();

    // Advance 5 minutes idle timer -> extension-created background tab is closed & session key cleared
    await vi.advanceTimersByTimeAsync(5 * 60 * 1000);
    expect(removeTab).toHaveBeenCalledWith(500);
    expect(sessionStore.has(QIANWEN_MANAGED_TAB_STORAGE_KEY)).toBe(false);
  });
});
