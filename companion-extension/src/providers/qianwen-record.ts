import type { QianwenRecordUiStatus } from "../bridge/runtime-messages";
import { BridgeError, toBridgeError } from "../protocol/errors";
import {
  QIANWEN_RECORD_LABEL,
  QIANWEN_RECORD_PROVIDER_ID,
  type BridgeProviderStatus,
  type QianwenRpcAction,
  type QianwenRpcRequestMessage,
} from "../protocol/types";
import { abortableDelay, throwIfAborted, withAbort } from "./abort";
import type { BridgeStorage } from "./storage";

export const QIANWEN_ORIGIN = "https://www.qianwen.com";
export const QIANWEN_HOME_URL = "https://www.qianwen.com/";
export const QIANWEN_SPACE_URL = "https://www.qianwen.com/chat/my-space";
export const QIANWEN_AUTH_COOKIE_NAME = "tongyi_sso_ticket_hash";
export const QIANWEN_FETCH_TIMEOUT_MS = 40_000;
export const QIANWEN_CHAT_BIND_TIMEOUT_MS = 10_000;
export const QIANWEN_MANAGED_TAB_STORAGE_KEY = "mc_qianwen_managed_tab_id";
export const QIANWEN_MANAGED_TAB_LAST_USED_KEY = "mc_qianwen_managed_tab_last_used_at";
export const QIANWEN_HELPER_TAB_IDLE_MS = 5 * 60 * 1000;
export const QIANWEN_HELPER_TAB_IDLE_ALARM = "mc-qianwen-helper-tab-idle";
export const QIANWEN_HOST_PERMISSIONS = [
  "https://www.qianwen.com/*",
  "https://ai-note.qianwen.com/*",
  "https://workspace-res.qianwen.com/*",
  "https://sec.qianwen.com/*",
  "https://aide.qianwen.com/*",
  "https://chat2.qianwen.com/*",
] as const;

export interface QianwenNoteApiOptions {
  method?: "GET" | "POST";
  params?: Record<string, string | number | boolean>;
  data?: unknown;
}

export interface QianwenNoteApiResponse {
  httpStatus: number;
  ok: boolean;
  contentType?: string;
  json: Record<string, unknown> | null;
  text: string | null;
}

export interface QianwenWorkspaceApiOptions {
  body: unknown;
  extraParams?: Record<string, string>;
}

export interface QianwenWorkspaceApiResponse {
  httpStatus: number;
  ok: boolean;
  json: Record<string, unknown> | null;
  rawSnippet?: string | null;
}

export interface QianwenSpaceApiResponse {
  httpStatus: number;
  ok: boolean;
  json: Record<string, unknown> | null;
  rawSnippet?: string | null;
}

export interface QianwenPageBaxiaState {
  hasBaxia: boolean;
  hasCookie: boolean;
  saltPoolSize: number;
  noteSaltPoolSize: number;
  workspaceSaltPoolSize: number;
}

export interface QianwenPageEvaluator {
  noteApi(apiPath: string, options?: QianwenNoteApiOptions, signal?: AbortSignal): Promise<QianwenNoteApiResponse>;
  workspaceApi(
    apiPath: string,
    options: QianwenWorkspaceApiOptions,
    signal?: AbortSignal,
  ): Promise<QianwenWorkspaceApiResponse>;
  spaceApi(apiPath: string, body?: unknown, signal?: AbortSignal): Promise<QianwenSpaceApiResponse>;
  bindMinutesToChatSession?(
    params: { minutesId: string; noteId: string; title?: string; durationSec?: number },
    signal?: AbortSignal,
  ): Promise<{ ok: boolean; sessionId?: string; reqId?: string; httpStatus?: number; error?: string }>;
}

export interface NormalizedQianwenParagraph {
  paragraphId: string;
  speakerId: string;
  startMs: number;
  endMs: number;
  text: string;
}

export interface NormalizedQianwenChapter {
  id: string;
  startMs: number;
  endMs: number;
  headline: string;
  summary: string;
}

export interface QianwenTicketInfo {
  minutesId: string;
  noteId: string;
  taskId: string;
  materialId: string;
  meetingJoinUrl: string;
}

export interface QianwenRecordRuntime {
  getUiStatus(): Promise<QianwenRecordUiStatus>;
  getBridgeProviderStatus(): Promise<BridgeProviderStatus>;
  checkStatus(): Promise<{ status: QianwenRecordUiStatus; message: string }>;
  openSpaceTab(): Promise<void>;
  handleRpcRequest(request: QianwenRpcRequestMessage, signal?: AbortSignal): Promise<Record<string, unknown>>;
  closeIdleHelperTabIfExpired?(): Promise<boolean>;
}

export type QianwenMainWorldCall =
  | { kind: "check_baxia" }
  | { kind: "note_api"; apiPath: string; options?: QianwenNoteApiOptions }
  | { kind: "workspace_api"; apiPath: string; options: QianwenWorkspaceApiOptions }
  | { kind: "space_api"; apiPath: string; body?: unknown }
  | {
      kind: "bind_minutes_chat";
      params: { minutesId: string; noteId: string; title?: string; durationSec?: number };
    };

export interface QianwenMainWorldRuntimeArgs {
  cancelEventName?: string;
  lockName?: string;
  timeoutMs?: number;
  serverTimeOffset?: number | null;
}

export type QianwenMainWorldResult =
  | { ok: true; data: unknown; serverTimeOffset?: number | null }
  | { ok: false; error: string; aborted?: boolean; timedOut?: boolean };

function createRandomToken(): string {
  if (typeof globalThis.crypto?.randomUUID === "function") {
    return globalThis.crypto.randomUUID().replace(/-/g, "");
  }
  return `${Date.now().toString(36)}${Math.random().toString(36).slice(2)}${Math.random().toString(36).slice(2)}`;
}

const QIANWEN_BAXIA_LOCK_NAME = `mc_qw_lock_${createRandomToken()}`;

const AUTH_ERROR_MARKERS = [
  "BAXIA_STORAGE_MISSING",
  "BAXIA_DVIDN_MISSING",
  "BAXIA_SALT_POOL_EMPTY",
  "QIANWEN_AUTH_REQUIRED",
];

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function asNonEmptyString(value: unknown, fieldName: string): string {
  if (typeof value !== "string" || !value.trim()) {
    throw new BridgeError("api-contract", `缺少必填参数：${fieldName}`, { retryable: false });
  }
  return value.trim();
}

function asOptionalTrimmedString(value: unknown): string {
  return typeof value === "string" ? value.trim() : "";
}

function asFiniteNumber(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "string" && value.trim() !== "") {
    const parsed = Number(value);
    if (Number.isFinite(parsed)) return parsed;
  }
  return undefined;
}

function firstFiniteNumber(...values: unknown[]): number | undefined {
  for (const value of values) {
    const num = asFiniteNumber(value);
    if (num !== undefined) return num;
  }
  return undefined;
}

function normalizeStringRecord(value: unknown): Record<string, string> {
  if (!isRecord(value)) return {};
  const result: Record<string, string> = {};
  for (const [k, v] of Object.entries(value)) {
    if (!k) continue;
    if (typeof v === "string") {
      result[k] = v;
    } else if (typeof v === "number" || typeof v === "boolean") {
      result[k] = String(v);
    }
  }
  return result;
}

export function mapQianwenError(error: unknown, fallbackMessage = "千问录音控制面请求失败"): BridgeError {
  if (error instanceof BridgeError) return error;
  const rawMessage = error instanceof Error ? error.message : typeof error === "string" ? error : "";
  if (AUTH_ERROR_MARKERS.some((marker) => rawMessage.includes(marker))) {
    return new BridgeError(
      "auth-required",
      "未检测到有效的千问登录态或 Baxia 签名盐池，请在插件面板点击「打开千问空间登录」并完成登录后重试。",
      { retryable: true, cause: error },
    );
  }
  return toBridgeError(error, fallbackMessage);
}

export function assertNoteApiOk(
  res: QianwenNoteApiResponse | null | undefined,
  actionName: string,
): Record<string, unknown> {
  if (!res) {
    throw new BridgeError("api-unavailable", `${actionName}: empty response`, { retryable: true });
  }
  const code = res.json?.code;
  const status = res.json?.status;
  const msg = typeof res.json?.msg === "string" ? res.json.msg : "";
  if (res.httpStatus === 401 || res.httpStatus === 403 || code === "A0220") {
    throw new BridgeError(
      "auth-required",
      `${actionName}: 千问登录态已失效 (${msg || res.httpStatus})`,
      { retryable: true },
    );
  }
  if (res.httpStatus === 429) {
    throw new BridgeError("rate-limit", `${actionName}: 请求过于频繁 (HTTP 429)`, { retryable: true });
  }
  if (!res.ok || status !== 0 || code !== "00000") {
    throw new BridgeError(
      "api-contract",
      `${actionName} failed (http=${res.httpStatus}, status=${String(status)}, code=${String(code)}, msg=${msg})`,
      { retryable: res.httpStatus >= 500 },
    );
  }
  return isRecord(res.json?.data) ? (res.json.data as Record<string, unknown>) : {};
}

export function assertWorkspaceApiOk(
  res: QianwenWorkspaceApiResponse | null | undefined,
  actionName: string,
): Record<string, unknown> {
  if (!res) {
    throw new BridgeError("api-unavailable", `${actionName}: empty response`, { retryable: true });
  }
  const code = res.json?.code;
  const status = res.json?.status;
  if (res.httpStatus === 401 || res.httpStatus === 403 || code === "A0220") {
    throw new BridgeError(
      "auth-required",
      `${actionName}: 千问登录态已失效 (${res.httpStatus})`,
      { retryable: true },
    );
  }
  if (res.httpStatus === 429) {
    throw new BridgeError("rate-limit", `${actionName}: 请求过于频繁 (HTTP 429)`, { retryable: true });
  }
  const okCode = code === 0 || status === 0;
  if (!res.ok || !okCode) {
    const detail =
      (typeof res.json?.msg === "string" && res.json.msg)
      || (typeof res.json?.message === "string" && res.json.message)
      || (typeof res.rawSnippet === "string" && res.rawSnippet)
      || "";
    throw new BridgeError(
      "api-contract",
      `${actionName} failed (http=${res.httpStatus}, code=${String(code)}, status=${String(status)}, msg=${detail})`,
      { retryable: res.httpStatus >= 500 },
    );
  }
  return isRecord(res.json?.data) ? (res.json.data as Record<string, unknown>) : {};
}

function assertSpaceApiOk(
  res: QianwenSpaceApiResponse | null | undefined,
  actionName: string,
): Record<string, unknown> {
  if (!res) {
    throw new BridgeError("api-unavailable", `${actionName}: empty response`, { retryable: true });
  }
  if (
    res.httpStatus === 401
    || res.httpStatus === 403
    || res.json?.code === "A0220"
    || res.json?.errorCode === "A0220"
  ) {
    throw new BridgeError(
      "auth-required",
      `${actionName}: 千问登录态已失效 (${res.httpStatus})`,
      { retryable: true },
    );
  }
  if (res.httpStatus === 429) {
    throw new BridgeError("rate-limit", `${actionName}: 请求过于频繁 (HTTP 429)`, { retryable: true });
  }
  if (!res.ok) {
    const detail =
      (typeof res.json?.errorMsg === "string" && res.json.errorMsg)
      || (typeof res.json?.msg === "string" && res.json.msg)
      || (typeof res.rawSnippet === "string" && res.rawSnippet)
      || "";
    throw new BridgeError(
      "api-contract",
      `${actionName} failed (http=${res.httpStatus}, msg=${detail})`,
      { retryable: res.httpStatus >= 500 },
    );
  }
  return isRecord(res.json) ? res.json : {};
}

export function normalizeOfflineParagraphs(rawParagraphs: unknown): NormalizedQianwenParagraph[] {
  if (!Array.isArray(rawParagraphs)) return [];
  const normalized: NormalizedQianwenParagraph[] = [];

  for (let idx = 0; idx < rawParagraphs.length; idx += 1) {
    const item = rawParagraphs[idx];
    if (!isRecord(item)) continue;

    const words = Array.isArray(item.words) ? item.words.filter(isRecord) : [];
    const joinedWords = words
      .map((w) => (typeof w.text === "string" ? w.text : ""))
      .join("")
      .trim();
    const fallbackText = typeof item.text === "string" ? item.text.trim() : "";
    const text = joinedWords || fallbackText;
    if (!text) continue;

    let firstWordStart: number | undefined;
    let lastWordEnd: number | undefined;
    for (const w of words) {
      const wStart = firstFiniteNumber(w.start, w.startMs, w.start_ms);
      const wEnd = firstFiniteNumber(w.end, w.endMs, w.end_ms, wStart);
      if (firstWordStart === undefined && wStart !== undefined) firstWordStart = wStart;
      if (wEnd !== undefined) lastWordEnd = wEnd;
    }

    const startMs = Math.max(
      0,
      Math.round(
        firstFiniteNumber(item.word_first_start, item.startMs, item.start_ms, item.start, firstWordStart) ?? 0,
      ),
    );
    const endMs = Math.max(
      startMs,
      Math.round(
        firstFiniteNumber(item.word_last_end, item.endMs, item.end_ms, item.end, lastWordEnd, startMs) ?? startMs,
      ),
    );

    const rawParagraphId = item.paragraph_id ?? item.paragraphId ?? item.id;
    const paragraphId =
      rawParagraphId !== undefined && rawParagraphId !== null && String(rawParagraphId).trim() !== ""
        ? String(rawParagraphId).trim()
        : `p_${idx + 1}`;
    const rawSpeakerId = item.speaker_id ?? item.speakerId;
    const speakerId =
      rawSpeakerId !== undefined && rawSpeakerId !== null ? String(rawSpeakerId).trim() : "";

    normalized.push({
      paragraphId,
      speakerId,
      startMs,
      endMs,
      text,
    });
  }

  return normalized;
}

export function normalizeOfflineChapters(rawChapters: unknown): NormalizedQianwenChapter[] {
  if (!Array.isArray(rawChapters)) return [];
  const normalized: NormalizedQianwenChapter[] = [];

  for (let idx = 0; idx < rawChapters.length; idx += 1) {
    const item = rawChapters[idx];
    if (!isRecord(item)) continue;

    const rawId = item.id ?? item.chapter_id ?? item.chapterId;
    const id =
      rawId !== undefined && rawId !== null && String(rawId).trim() !== ""
        ? String(rawId).trim()
        : `ch_${idx + 1}`;
    const startMs = Math.max(
      0,
      Math.round(firstFiniteNumber(item.startMs, item.start_ms, item.start) ?? 0),
    );
    const endMs = Math.max(
      startMs,
      Math.round(firstFiniteNumber(item.endMs, item.end_ms, item.end, startMs) ?? startMs),
    );
    const headline = String(item.headline ?? item.title ?? "").trim();
    const summary = String(item.summary ?? "").trim();

    normalized.push({
      id,
      startMs,
      endMs,
      headline,
      summary,
    });
  }

  return normalized;
}

function extractSpaceListItems(listJson: Record<string, unknown>): Record<string, unknown>[] {
  const dataField = listJson.data;
  const rawItems = Array.isArray(dataField)
    ? dataField
    : isRecord(dataField) && Array.isArray(dataField.list)
      ? dataField.list
      : isRecord(dataField) && Array.isArray(dataField.records)
        ? dataField.records
        : [];
  return rawItems.filter(isRecord);
}

function parseOptionalRecord(value: unknown): Record<string, unknown> | null {
  if (isRecord(value)) return value;
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (trimmed.startsWith("{") && trimmed.endsWith("}")) {
      try {
        const parsed = JSON.parse(trimmed);
        return isRecord(parsed) ? parsed : null;
      } catch {
        return null;
      }
    }
  }
  return null;
}

function extractNoteIdFromUrl(url: unknown): string | undefined {
  if (typeof url !== "string" || !url.trim()) return undefined;
  try {
    const parsed = new URL(url, QIANWEN_ORIGIN);
    const param = parsed.searchParams.get("note_id") ?? parsed.searchParams.get("noteId");
    return param && param.trim() ? param.trim() : undefined;
  } catch {
    return undefined;
  }
}

function matchesSpaceRecordMinutesId(item: Record<string, unknown>, minutesId: string): boolean {
  const directCandidates = [item.workId, item.work_id, item.minutesId, item.minutes_id];
  for (const candidate of directCandidates) {
    if (candidate !== undefined && candidate !== null && String(candidate).trim() === minutesId) {
      return true;
    }
  }
  for (const nestedKey of ["extInfo", "ext_info", "extra", "detail", "workDetail", "work_detail", "bizExt", "biz_ext", "meta", "metadata"]) {
    const nested = parseOptionalRecord(item[nestedKey]);
    if (!nested) continue;
    for (const key of ["minutesId", "minutes_id", "workId", "work_id"]) {
      const val = nested[key];
      if (val !== undefined && val !== null && String(val).trim() === minutesId) {
        return true;
      }
    }
  }
  return false;
}

function extractNoteIdFromSpaceRecord(item: Record<string, unknown>): string | undefined {
  for (const key of ["noteId", "note_id", "docId", "doc_id", "subWorkId", "sub_work_id"]) {
    const val = asOptionalTrimmedString(item[key]);
    if (val) return val;
  }
  for (const nestedKey of ["extInfo", "ext_info", "extra", "detail", "workDetail", "work_detail", "bizExt", "biz_ext", "meta", "metadata"]) {
    const nested = parseOptionalRecord(item[nestedKey]);
    if (!nested) continue;
    for (const key of ["noteId", "note_id", "docId", "doc_id", "subWorkId", "sub_work_id"]) {
      const val = asOptionalTrimmedString(nested[key]);
      if (val) return val;
    }
  }
  for (const urlKey of ["url", "jumpUrl", "jump_url", "detailUrl", "detail_url", "link"]) {
    const fromUrl = extractNoteIdFromUrl(item[urlKey]);
    if (fromUrl) return fromUrl;
  }
  return undefined;
}

async function resolveNoteIdViaListRecords(
  minutesId: string,
  rpc: QianwenPageEvaluator,
): Promise<string | undefined> {
  try {
    const listRes = await rpc.spaceApi("/assistant/digital/history/works/pagingList", {
      workCodes: ["ai_note_minute"],
      pageNum: 1,
      pageSize: 50,
    });
    const listJson = assertSpaceApiOk(listRes, "space/pagingList");
    const items = extractSpaceListItems(listJson);
    const matched = items.find((item) => matchesSpaceRecordMinutesId(item, minutesId));
    return matched ? extractNoteIdFromSpaceRecord(matched) : undefined;
  } catch (error) {
    const mapped = mapQianwenError(error);
    if (mapped.code === "auth-required" || mapped.code === "aborted") {
      throw mapped;
    }
    return undefined;
  }
}

async function tryBindMinutesToChatSession(
  action: "ticket_finish" | "offline_start",
  rpc: QianwenPageEvaluator,
  params: { minutesId: string; noteId: string; title?: string; durationSec?: number },
  signal?: AbortSignal,
): Promise<void> {
  if (!rpc.bindMinutesToChatSession) {
    return;
  }
  try {
    const bindResult = await rpc.bindMinutesToChatSession(params);
    if (bindResult && !bindResult.ok) {
      console.warn("[qianwen-record] bindMinutesToChatSession failed", {
        action,
        minutesId: params.minutesId,
        httpStatus: bindResult.httpStatus,
        error: bindResult.error,
      });
    }
  } catch (error) {
    if (signal?.aborted) {
      throw error;
    }
    console.warn("[qianwen-record] bindMinutesToChatSession threw", {
      action,
      minutesId: params.minutesId,
      error: error instanceof Error ? error.message : String(error),
    });
  }
}

export async function handleQianwenRpcAction(
  action: QianwenRpcAction,
  payload: Record<string, unknown>,
  evaluator: QianwenPageEvaluator,
  signal?: AbortSignal,
): Promise<Record<string, unknown>> {
  const rpc: QianwenPageEvaluator = signal
    ? {
        noteApi(apiPath, options) {
          throwIfAborted(signal);
          return withAbort(evaluator.noteApi(apiPath, options, signal), signal);
        },
        workspaceApi(apiPath, options) {
          throwIfAborted(signal);
          return withAbort(evaluator.workspaceApi(apiPath, options, signal), signal);
        },
        spaceApi(apiPath, body) {
          throwIfAborted(signal);
          return withAbort(evaluator.spaceApi(apiPath, body, signal), signal);
        },
        ...(evaluator.bindMinutesToChatSession
          ? {
              bindMinutesToChatSession(params) {
                throwIfAborted(signal);
                return withAbort(evaluator.bindMinutesToChatSession!(params, signal), signal);
              },
            }
          : {}),
      }
    : evaluator;

  try {
    throwIfAborted(signal);
    switch (action) {
      case "ticket_create": {
        const rawCount = payload.count === undefined ? 1 : Number(payload.count);
        if (!Number.isInteger(rawCount) || (rawCount !== 1 && rawCount !== 2)) {
          throw new BridgeError("api-contract", "count must be 1 or 2", { retryable: false });
        }
        const title = asOptionalTrimmedString(payload.title);
        const tickets: QianwenTicketInfo[] = [];

        for (let i = 0; i < rawCount; i += 1) {
          const launchRes = await rpc.noteApi("/api/qianwen_note/minutes/launch", {
            method: "POST",
            data: { template_id: "" },
          });
          const launch = assertNoteApiOk(launchRes, "minutes/launch");
          const minutesId = asNonEmptyString(launch.minutes_id, "minutes_id");
          const noteId = asNonEmptyString(launch.note_id, "note_id");

          const createRes = await rpc.noteApi("/api/qianwen_note/audio/task/create", {
            method: "POST",
            data: { minutes_id: minutesId, note_id: noteId },
          });
          const task = assertNoteApiOk(createRes, "audio/task/create");
          const taskId = asNonEmptyString(task.task_id, "task_id");
          const materialId = asNonEmptyString(task.material_id, "material_id");
          const meetingJoinUrl = asNonEmptyString(task.meeting_join_url, "meeting_join_url");

          if (title) {
            const label = rawCount > 1 ? `${title}-${i + 1}` : title;
            await rpc
              .noteApi("/api/qianwen_note/note/update", {
                method: "POST",
                data: { minutes_id: minutesId, note_id: noteId, title: label },
              })
              .catch(() => undefined);
          }

          tickets.push({
            minutesId,
            noteId,
            taskId,
            materialId,
            meetingJoinUrl,
          });
        }

        return { tickets };
      }

      case "ticket_finish": {
        const minutesId = asNonEmptyString(payload.minutesId ?? payload.minutes_id, "minutesId");
        const noteId = asNonEmptyString(payload.noteId ?? payload.note_id, "noteId");
        const taskId = asNonEmptyString(payload.taskId ?? payload.task_id, "taskId");
        const materialId = asNonEmptyString(payload.materialId ?? payload.material_id, "materialId");
        const rawDurationMs = firstFiniteNumber(
          payload.durationMs,
          payload.duration_ms,
          payload.audio_duration_ms,
        );
        const rawDurationSec = firstFiniteNumber(
          payload.durationSec,
          payload.duration,
          payload.duration_sec,
        );
        const audioDurationMs =
          rawDurationMs !== undefined
            ? Math.max(0, rawDurationMs)
            : rawDurationSec !== undefined
              ? Math.max(0, rawDurationSec) * 1000
              : 0;
        const rawParagraphs = payload.realtimeParagraphs ?? payload.realtime_paragraphs;
        const sanitizedParagraphs: Array<{ speaker: string; content: string; word_first_start: number }> = [];
        if (Array.isArray(rawParagraphs)) {
          for (const item of rawParagraphs) {
            if (!isRecord(item)) {
              continue;
            }
            const content = typeof item.content === "string" ? item.content.trim() : "";
            if (!content) {
              continue;
            }
            const rawSpeaker = typeof item.speaker === "string" ? item.speaker.trim() : "";
            const speaker = rawSpeaker || "发言人1";
            const rawStart = firstFiniteNumber(
              item.word_first_start,
              item.wordFirstStartMs,
              item.wordFirstStart,
            );
            const word_first_start = rawStart !== undefined ? Math.max(0, Math.round(rawStart)) : 0;
            sanitizedParagraphs.push({ speaker, content, word_first_start });
          }
        }
        const title = asOptionalTrimmedString(payload.title);

        const finRes = await rpc.noteApi("/api/qianwen_note/audio/task/finish", {
          method: "POST",
          data: {
            task_id: taskId,
            material_id: materialId,
            note_id: noteId,
            minutes_id: minutesId,
            target_language: "",
            audio_duration: audioDurationMs,
            realtime_paragraphs: sanitizedParagraphs,
          },
        });
        assertNoteApiOk(finRes, "audio/task/finish");

        if (title) {
          await rpc
            .noteApi("/api/qianwen_note/note/update", {
              method: "POST",
              data: { minutes_id: minutesId, note_id: noteId, title },
            })
            .catch(() => undefined);
        }

        // Bind the finished recording to a Qianwen Chat session so it opens directly from Qianwen Space.
        const skipChatBind = payload.skipChatBind === true || payload.skip_chat_bind === true;
        if (!skipChatBind && rpc.bindMinutesToChatSession) {
          await tryBindMinutesToChatSession(
            "ticket_finish",
            rpc,
            {
              minutesId,
              noteId,
              title,
              durationSec: Math.round(audioDurationMs / 1000),
            },
            signal,
          );
        }

        return { status: "finished" };
      }

      case "ticket_delete": {
        const minutesId = asNonEmptyString(payload.minutesId ?? payload.minutes_id, "minutesId");
        const listRes = await rpc.spaceApi("/assistant/digital/history/works/pagingList", {
          workCodes: ["ai_note_minute"],
          pageNum: 1,
          pageSize: 50,
        });
        const listJson = assertSpaceApiOk(listRes, "space/pagingList");
        const rawItems = extractSpaceListItems(listJson);

        const target = rawItems.find((item) => String(item.workId ?? "") === minutesId);
        if (!target) {
          return { status: "not_in_space" };
        }

        const delRes = await rpc.spaceApi("/assistant/digital/history/works/batch/delete", {
          items: [
            {
              workCode: target.workCode,
              workDivision: target.workDivision,
              workId: target.workId,
            },
          ],
        });
        const delJson = assertSpaceApiOk(delRes, "space/batch/delete");
        if (delJson.success !== true) {
          const msg = typeof delJson.errorMsg === "string" ? delJson.errorMsg : "";
          throw new BridgeError(
            "api-contract",
            `batch/delete failed (http=${delRes.httpStatus}, msg=${msg})`,
            { retryable: false },
          );
        }

        return { status: "deleted" };
      }

      case "oss_token": {
        const fileName = asNonEmptyString(payload.fileName ?? payload.file_name, "fileName");
        const contentMd5Base64 = asNonEmptyString(
          payload.contentMd5Base64 ?? payload.content_md5 ?? payload.contentMd5,
          "contentMd5Base64",
        );
        const contentType =
          asOptionalTrimmedString(payload.contentType ?? payload.content_type) || "application/octet-stream";
        const size = asFiniteNumber(payload.size);
        if (size === undefined || size < 0) {
          throw new BridgeError("api-contract", "size must be a non-negative number", { retryable: false });
        }

        const tokRes = await rpc.workspaceApi("/1/oss_token", {
          body: {
            file_name: fileName,
            content_type: contentType,
            content_md5: contentMd5Base64,
            size,
          },
        });
        const cfg = assertWorkspaceApiOk(tokRes, "workspace/oss_token");
        const ossHeaders = Array.isArray(cfg.oss_headers)
          ? cfg.oss_headers
              .filter(isRecord)
              .map((h) => ({
                key: String(h.key ?? "").trim(),
                value: String(h.value ?? ""),
              }))
              .filter((h) => h.key.length > 0)
          : [];

        return {
          host: asNonEmptyString(cfg.host, "host"),
          object: asNonEmptyString(cfg.object, "object"),
          bucket: asNonEmptyString(cfg.bucket, "bucket"),
          endpoint: asNonEmptyString(cfg.endpoint, "endpoint"),
          contentType:
            typeof cfg.content_type === "string" && cfg.content_type
              ? cfg.content_type
              : "application/octet-stream",
          authorization: asNonEmptyString(cfg.authorization, "authorization"),
          ossHeaders,
        };
      }

      case "oss_callback": {
        const fileName = asNonEmptyString(payload.fileName ?? payload.file_name, "fileName");
        const fileMd5Base64 = asNonEmptyString(
          payload.fileMd5Base64 ?? payload.file_md5 ?? payload.fileMd5,
          "fileMd5Base64",
        );
        const fileType = asNonEmptyString(payload.fileType ?? payload.file_type, "fileType");
        const endpoint = asNonEmptyString(payload.endpoint, "endpoint");
        const bucket = asNonEmptyString(payload.bucket, "bucket");
        const object = asNonEmptyString(payload.object, "object");

        const cbRes = await rpc.workspaceApi("/1/oss/callback", {
          extraParams: { entry: "meeting_summary" },
          body: {
            file_name: fileName,
            file_md5: fileMd5Base64,
            file_type: fileType,
            endpoint,
            bucket,
            object,
          },
        });
        const cb = assertWorkspaceApiOk(cbRes, "workspace/oss/callback");
        const audioUrl =
          (typeof cb.material_cdn_url === "string" && cb.material_cdn_url.trim())
          || (typeof cb.material_url === "string" && cb.material_url.trim())
          || "";
        if (!audioUrl) {
          throw new BridgeError("api-contract", "OSS callback returned empty material URL", { retryable: false });
        }
        return { audioUrl, materialUrl: audioUrl };
      }

      case "partupload_init": {
        const fileName = asNonEmptyString(payload.fileName ?? payload.file_name, "fileName");
        const fileSize = firstFiniteNumber(payload.fileSize, payload.file_size);
        const partCount = firstFiniteNumber(payload.partCount, payload.part_count);
        const contentType =
          asOptionalTrimmedString(payload.contentType ?? payload.content_type) || "application/octet-stream";
        if (fileSize === undefined || fileSize <= 0) {
          throw new BridgeError("api-contract", "fileSize must be a positive number", { retryable: false });
        }
        if (partCount === undefined || !Number.isInteger(partCount) || partCount < 1) {
          throw new BridgeError("api-contract", "partCount must be a positive integer", { retryable: false });
        }

        const initRes = await rpc.workspaceApi("/1/material/partupload/init", {
          body: {
            file_name: fileName,
            file_size: fileSize,
            content_type: contentType,
            part_count: partCount,
          },
        });
        const initData = assertWorkspaceApiOk(initRes, "workspace/partupload/init");
        return {
          uploadId: asNonEmptyString(initData.upload_id, "upload_id"),
          object: asNonEmptyString(initData.object, "object"),
        };
      }

      case "partupload_urls": {
        const uploadId = asNonEmptyString(payload.uploadId ?? payload.upload_id, "uploadId");
        const object = asNonEmptyString(payload.object, "object");
        const rawParts = Array.isArray(payload.parts)
          ? payload.parts
          : Array.isArray(payload.part_list)
            ? payload.part_list
            : null;
        if (!rawParts || rawParts.length === 0) {
          throw new BridgeError("api-contract", "parts must be a non-empty array", { retryable: false });
        }

        const partList = rawParts.map((rawPart, index) => {
          if (!isRecord(rawPart)) {
            throw new BridgeError("api-contract", `parts[${index}] must be an object`, { retryable: false });
          }
          const partNumber = firstFiniteNumber(rawPart.partNumber, rawPart.part_number);
          const size = asFiniteNumber(rawPart.size);
          if (partNumber === undefined || !Number.isInteger(partNumber) || partNumber < 1) {
            throw new BridgeError("api-contract", `parts[${index}].partNumber must be a positive integer`, {
              retryable: false,
            });
          }
          if (size === undefined || size <= 0) {
            throw new BridgeError("api-contract", `parts[${index}].size must be a positive number`, {
              retryable: false,
            });
          }
          return {
            part_number: partNumber,
            content_md5: asNonEmptyString(
              rawPart.contentMd5Base64 ?? rawPart.content_md5 ?? rawPart.contentMd5,
              `parts[${index}].contentMd5Base64`,
            ),
            size,
          };
        });

        const urlsRes = await rpc.workspaceApi("/1/material/partupload/get_upload_urls", {
          body: {
            upload_id: uploadId,
            object,
            part_list: partList,
          },
        });
        const urlsData = assertWorkspaceApiOk(urlsRes, "workspace/partupload/get_upload_urls");
        const rawItems = Array.isArray(urlsData.upload_urls)
          ? urlsData.upload_urls
          : Array.isArray(urlsData.part_upload_urls)
            ? urlsData.part_upload_urls
            : [];
        if (rawItems.length !== partList.length) {
          throw new BridgeError(
            "api-contract",
            `Unexpected part upload URL count: ${rawItems.length} != ${partList.length}`,
            { retryable: false },
          );
        }

        const uploadUrls = rawItems.map((rawItem, idx) => {
          const item = isRecord(rawItem) ? rawItem : {};
          const url =
            (typeof item.upload_url === "string" && item.upload_url.trim())
            || (typeof item.url === "string" && item.url.trim())
            || "";
          if (!url) {
            throw new BridgeError("api-contract", `Missing upload URL for part ${idx + 1}`, { retryable: false });
          }
          const partNumber =
            firstFiniteNumber(item.part_number, item.partNumber) ?? partList[idx].part_number;
          return {
            partNumber,
            url,
            headers: normalizeStringRecord(item.headers),
          };
        });

        return { uploadUrls };
      }

      case "partupload_complete": {
        const uploadId = asNonEmptyString(payload.uploadId ?? payload.upload_id, "uploadId");
        const object = asNonEmptyString(payload.object, "object");
        const fileName = asNonEmptyString(payload.fileName ?? payload.file_name, "fileName");
        const fileType = asNonEmptyString(payload.fileType ?? payload.file_type, "fileType");
        const fullFileMd5Base64 = asNonEmptyString(
          payload.fullFileMd5Base64 ?? payload.full_file_md5 ?? payload.fullFileMd5,
          "fullFileMd5Base64",
        );
        const rawEtags = Array.isArray(payload.etags)
          ? payload.etags
          : Array.isArray(payload.part_etag_list)
            ? payload.part_etag_list
            : null;
        if (!rawEtags || rawEtags.length === 0) {
          throw new BridgeError("api-contract", "etags must be a non-empty array", { retryable: false });
        }

        const partEtagList = rawEtags.map((rawEtag, index) => {
          if (!isRecord(rawEtag)) {
            throw new BridgeError("api-contract", `etags[${index}] must be an object`, { retryable: false });
          }
          const partNumber = firstFiniteNumber(rawEtag.partNumber, rawEtag.part_number);
          if (partNumber === undefined || !Number.isInteger(partNumber) || partNumber < 1) {
            throw new BridgeError("api-contract", `etags[${index}].partNumber must be a positive integer`, {
              retryable: false,
            });
          }
          const etag = asNonEmptyString(rawEtag.etag, `etags[${index}].etag`).replaceAll('"', "");
          return {
            part_number: partNumber,
            etag,
          };
        });

        const compRes = await rpc.workspaceApi("/1/material/partupload/complete", {
          extraParams: { entry: "meeting_summary" },
          body: {
            upload_id: uploadId,
            object,
            file_name: fileName,
            file_type: fileType,
            full_file_md5: fullFileMd5Base64,
            part_etag_list: partEtagList,
          },
        });
        const compData = assertWorkspaceApiOk(compRes, "workspace/partupload/complete");
        const audioUrl =
          (typeof compData.material_cdn_url === "string" && compData.material_cdn_url.trim())
          || (typeof compData.material_url === "string" && compData.material_url.trim())
          || "";
        if (!audioUrl) {
          throw new BridgeError("api-contract", "Multipart complete returned empty material URL", { retryable: false });
        }

        return { audioUrl, materialUrl: audioUrl };
      }

      case "offline_start": {
        const backupAudioUrl = asNonEmptyString(
          payload.backupAudioUrl ?? payload.backup_audio_url,
          "backupAudioUrl",
        );
        const title = asOptionalTrimmedString(payload.title);

        const launch = assertNoteApiOk(
          await rpc.noteApi("/api/qianwen_note/minutes/launch", {
            method: "POST",
            data: { template_id: "" },
          }),
          "minutes/launch",
        );
        const minutesId = asNonEmptyString(launch.minutes_id, "minutes_id");
        const noteId = asNonEmptyString(launch.note_id, "note_id");

        const task = assertNoteApiOk(
          await rpc.noteApi("/api/qianwen_note/audio/task/create", {
            method: "POST",
            data: { minutes_id: minutesId, note_id: noteId },
          }),
          "audio/task/create",
        );
        const taskId = asNonEmptyString(task.task_id, "task_id");
        const materialId = asNonEmptyString(task.material_id, "material_id");

        assertNoteApiOk(
          await rpc.noteApi("/api/qianwen_note/audio/task/mark_as_finished", {
            method: "POST",
            data: {
              task_id: taskId,
              material_id: materialId,
              note_id: noteId,
              minutes_id: minutesId,
              target_language: "",
              audio_duration: 1,
              drop_audio: false,
            },
          }),
          "audio/task/mark_as_finished",
        );

        assertNoteApiOk(
          await rpc.noteApi("/api/qianwen_note/audio/task/transcription", {
            method: "POST",
            data: {
              minutes_id: minutesId,
              note_id: noteId,
              backup_audio_url: backupAudioUrl,
            },
          }),
          "audio/task/transcription",
        );

        if (title) {
          await rpc
            .noteApi("/api/qianwen_note/note/update", {
              method: "POST",
              data: { minutes_id: minutesId, note_id: noteId, title },
            })
            .catch(() => undefined);
        }

        const skipChatBind = payload.skipChatBind === true || payload.skip_chat_bind === true;
        if (!skipChatBind && rpc.bindMinutesToChatSession) {
          const rawDurationMs = firstFiniteNumber(
            payload.durationMs,
            payload.duration_ms,
            payload.audio_duration_ms,
          );
          const rawDurationSec = firstFiniteNumber(
            payload.durationSec,
            payload.duration,
            payload.duration_sec,
          );
          const durationSec =
            rawDurationMs !== undefined
              ? Math.max(0, Math.round(rawDurationMs / 1000))
              : rawDurationSec !== undefined
                ? Math.max(0, Math.round(rawDurationSec))
                : 0;
          await tryBindMinutesToChatSession(
            "offline_start",
            rpc,
            {
              minutesId,
              noteId,
              title,
              durationSec,
            },
            signal,
          );
        }

        return {
          minutesId,
          noteId,
          taskId,
          materialId,
        };
      }

      case "offline_poll": {
        const minutesId = asNonEmptyString(payload.minutesId ?? payload.minutes_id, "minutesId");
        const providedNoteId = asOptionalTrimmedString(payload.noteId ?? payload.note_id);
        let effectiveNoteId = providedNoteId;
        if (!effectiveNoteId) {
          effectiveNoteId = (await resolveNoteIdViaListRecords(minutesId, rpc)) ?? "";
        }

        const params: Record<string, string> = effectiveNoteId
          ? { minutes_id: minutesId, note_id: effectiveNoteId }
          : { minutes_id: minutesId };

        let agData: Record<string, unknown>;
        try {
          agData = assertNoteApiOk(
            await rpc.noteApi("/api/qianwen_note/audio/get", {
              method: "GET",
              params,
            }),
            "audio/get",
          );
        } catch (error) {
          if (!effectiveNoteId && error instanceof BridgeError && error.code === "api-contract") {
            throw new BridgeError(
              "api-contract",
              `offline_poll: 无法解析 noteId（未提供 noteId 且未能从千问空间记录列表中匹配 minutesId=${minutesId}；${error.message}）`,
              { retryable: error.retryable, cause: error },
            );
          }
          throw error;
        }

        const discoveredNoteId = asOptionalTrimmedString(agData.note_id ?? agData.noteId);
        const resolvedNoteId = effectiveNoteId || discoveredNoteId;

        if (!resolvedNoteId && !isRecord(agData.transfer_task) && !isRecord(agData.chapter_task)) {
          throw new BridgeError(
            "api-contract",
            `offline_poll: 无法解析 noteId 且 audio/get 未返回有效任务状态（minutesId=${minutesId}）`,
            { retryable: false },
          );
        }

        const transferTask = isRecord(agData.transfer_task) ? agData.transfer_task : {};
        const transferInfo = isRecord(transferTask.transfer_info) ? transferTask.transfer_info : {};
        const chapterTask = isRecord(agData.chapter_task) ? agData.chapter_task : {};

        const transferStatus = asFiniteNumber(transferTask.status) ?? -1;
        const chapterStatus = asFiniteNumber(chapterTask.status) ?? -1;
        const paragraphs = normalizeOfflineParagraphs(transferInfo.paragraphs);
        const chapters = normalizeOfflineChapters(chapterTask.chapter_info);

        return {
          ...(!providedNoteId && resolvedNoteId ? { noteId: resolvedNoteId } : {}),
          transferStatus,
          chapterStatus,
          paragraphs,
          chapters,
          transfer_task: { status: transferStatus },
          chapter_task: { status: chapterStatus },
        };
      }

      case "offline_summary": {
        const minutesId = asNonEmptyString(payload.minutesId ?? payload.minutes_id, "minutesId");
        const providedNoteId = asOptionalTrimmedString(payload.noteId ?? payload.note_id);
        let effectiveNoteId = providedNoteId;
        if (!effectiveNoteId) {
          effectiveNoteId = (await resolveNoteIdViaListRecords(minutesId, rpc)) ?? "";
        }

        const params: Record<string, string> = effectiveNoteId
          ? { minutes_id: minutesId, note_id: effectiveNoteId }
          : { minutes_id: minutesId };

        const sumRes = await rpc.noteApi("/api/qianwen_note/note/ai_summary", {
          method: "GET",
          params,
        });
        if (!sumRes) {
          throw new BridgeError("api-unavailable", "note/ai_summary: empty response", { retryable: true });
        }
        if (sumRes.httpStatus === 401 || sumRes.httpStatus === 403 || sumRes.json?.code === "A0220") {
          const msg = typeof sumRes.json?.msg === "string" ? sumRes.json.msg : String(sumRes.httpStatus);
          throw new BridgeError("auth-required", `note/ai_summary: 千问登录态已失效 (${msg})`, {
            retryable: true,
          });
        }
        if (sumRes.httpStatus === 429) {
          throw new BridgeError("rate-limit", "note/ai_summary: 请求过于频繁 (HTTP 429)", { retryable: true });
        }
        if (!sumRes.ok) {
          const msg = typeof sumRes.json?.msg === "string" ? sumRes.json.msg : "";
          const prefix = !effectiveNoteId ? `offline_summary: 无法解析 noteId (minutesId=${minutesId}) 且 ` : "";
          throw new BridgeError(
            "api-contract",
            `${prefix}note/ai_summary failed (http=${sumRes.httpStatus}, msg=${msg})`,
            { retryable: sumRes.httpStatus >= 500 },
          );
        }
        if (
          sumRes.json
          && sumRes.json.status !== undefined
          && sumRes.json.status !== 0
          && sumRes.json.code !== "00000"
        ) {
          const prefix = !effectiveNoteId ? `offline_summary: 无法解析 noteId (minutesId=${minutesId}) 且 ` : "";
          throw new BridgeError(
            "api-contract",
            `${prefix}note/ai_summary failed (status=${String(sumRes.json.status)}, code=${String(sumRes.json.code)}, msg=${String(sumRes.json.msg || "")})`,
            { retryable: false },
          );
        }

        const summaryRaw =
          typeof sumRes.text === "string"
            ? sumRes.text
            : sumRes.json
              ? JSON.stringify(sumRes.json)
              : "";
        if (!effectiveNoteId && !summaryRaw.trim()) {
          throw new BridgeError(
            "api-contract",
            `offline_summary: 无法解析 noteId 且 note/ai_summary 返回空内容（minutesId=${minutesId}）`,
            { retryable: false },
          );
        }
        return { summaryRaw };
      }
    }
  } catch (error) {
    throw mapQianwenError(error);
  }
}

export async function hasQianwenAuthCookie(): Promise<boolean | undefined> {
  if (typeof chrome === "undefined" || !chrome.cookies) return undefined;
  try {
    if (typeof chrome.cookies.get === "function") {
      const exact = await chrome.cookies.get({
        url: QIANWEN_HOME_URL,
        name: QIANWEN_AUTH_COOKIE_NAME,
      });
      if (exact && typeof exact.value === "string" && exact.value.trim().length > 0) {
        return true;
      }
    }
    if (typeof chrome.cookies.getAll === "function") {
      const cookies = await chrome.cookies.getAll({ domain: "qianwen.com" });
      return cookies.some(
        (cookie) =>
          cookie.name === QIANWEN_AUTH_COOKIE_NAME
          && typeof cookie.value === "string"
          && cookie.value.trim().length > 0,
      );
    }
    return false;
  } catch {
    return undefined;
  }
}

function isQianwenOriginUrl(url: string | undefined): boolean {
  if (!url) return false;
  try {
    return new URL(url).origin === QIANWEN_ORIGIN;
  } catch {
    return false;
  }
}

function isRecordPageUrl(url: string | undefined): boolean {
  if (!url) return false;
  try {
    const parsed = new URL(url);
    return parsed.origin === QIANWEN_ORIGIN && /^\/record(?:\/|$)/.test(parsed.pathname);
  } catch {
    return false;
  }
}

function isSpacePageUrl(url: string | undefined): boolean {
  if (!url) return false;
  try {
    const parsed = new URL(url);
    return parsed.origin === QIANWEN_ORIGIN && parsed.pathname.startsWith("/chat/my-space");
  } catch {
    return false;
  }
}

async function waitForTabComplete(tabId: number, maxWaitMs = 20_000, signal?: AbortSignal): Promise<void> {
  const deadline = Date.now() + maxWaitMs;
  while (Date.now() < deadline) {
    throwIfAborted(signal);
    let tab: chrome.tabs.Tab;
    try {
      tab = await withAbort(chrome.tabs.get(tabId), signal);
    } catch (error) {
      if (signal?.aborted) throw error;
      throw new BridgeError("api-unavailable", "千问页面已关闭，无法执行控制面请求", {
        cause: error,
        retryable: true,
      });
    }
    if (tab.status === "complete" && isQianwenOriginUrl(tab.url)) {
      return;
    }
    await abortableDelay(250, signal);
  }
  throw new BridgeError("api-unavailable", "等待千问页面加载超时，请稍后重试", { retryable: true });
}

export async function openQianwenSpaceTab(): Promise<void> {
  if (typeof chrome === "undefined" || !chrome.tabs) {
    throw new BridgeError("api-unavailable", "当前环境不支持打开标签页", { retryable: false });
  }
  const tabs = await chrome.tabs.query({});
  const existingSpace = tabs
    .filter((tab) => typeof tab.id === "number" && isSpacePageUrl(tab.url))
    .sort((a, b) => (b.lastAccessed ?? 0) - (a.lastAccessed ?? 0))[0];
  if (typeof existingSpace?.id === "number") {
    await chrome.tabs.update(existingSpace.id, { active: true });
    if (typeof existingSpace.windowId === "number" && chrome.windows?.update) {
      await chrome.windows.update(existingSpace.windowId, { focused: true }).catch(() => undefined);
    }
    return;
  }
  await chrome.tabs.create({ url: QIANWEN_SPACE_URL, active: true });
}

async function executeCallInTab<T>(
  tabId: number,
  call: QianwenMainWorldCall,
  signal?: AbortSignal,
  serverTimeOffsetRef?: { value: number | null },
): Promise<T> {
  throwIfAborted(signal);
  if (typeof chrome === "undefined" || !chrome.scripting?.executeScript) {
    throw new BridgeError("api-unavailable", "当前环境不支持脚本注入", { retryable: false });
  }
  const cancelEventName = `mc:qw:cancel:${createRandomToken()}`;
  const runtimeArgs: QianwenMainWorldRuntimeArgs = {
    cancelEventName,
    lockName: QIANWEN_BAXIA_LOCK_NAME,
    timeoutMs: call.kind === "bind_minutes_chat" ? QIANWEN_CHAT_BIND_TIMEOUT_MS : QIANWEN_FETCH_TIMEOUT_MS,
    serverTimeOffset: serverTimeOffsetRef?.value ?? null,
  };
  const onAbort = () => {
    void chrome.scripting
      .executeScript({
        target: { tabId },
        world: "MAIN",
        func: (evtName: string) => {
          window.dispatchEvent(new Event(evtName));
        },
        args: [cancelEventName],
      })
      .catch(() => undefined);
  };
  signal?.addEventListener("abort", onAbort, { once: true });
  try {
    const results = await withAbort(
      chrome.scripting.executeScript({
        target: { tabId },
        world: "MAIN",
        func: runInQianwenMainWorld,
        args: [call, runtimeArgs],
      }),
      signal,
    );
    const outcome = results[0]?.result as QianwenMainWorldResult | undefined;
    if (!outcome) {
      throw new BridgeError("api-unavailable", "千问页面脚本未返回结果", { retryable: true });
    }
    if (!outcome.ok) {
      if (outcome.aborted || outcome.error === "QIANWEN_RPC_ABORTED") {
        throw new BridgeError("aborted", "千问控制面请求已取消", { retryable: false });
      }
      if (outcome.timedOut || outcome.error === "QIANWEN_RPC_TIMEOUT") {
        throw new BridgeError("api-unavailable", "千问接口请求超时（40s）", { retryable: true });
      }
      throw mapQianwenError(new Error(outcome.error || "千问页面调用失败"));
    }
    if (
      serverTimeOffsetRef
      && typeof outcome.serverTimeOffset === "number"
      && Number.isFinite(outcome.serverTimeOffset)
    ) {
      serverTimeOffsetRef.value = outcome.serverTimeOffset;
    }
    return outcome.data as T;
  } finally {
    signal?.removeEventListener("abort", onAbort);
  }
}

export function createChromeQianwenRecordRuntime(options: {
  storage: BridgeStorage;
  idleCloseMs?: number;
}): QianwenRecordRuntime {
  const { storage } = options;
  const idleCloseMs = options.idleCloseMs ?? QIANWEN_HELPER_TAB_IDLE_MS;
  let managedTabId: number | null = null;
  let managedTabLastUsedAt: number | null = null;
  let activeManagedCalls = 0;
  let idleCloseTimer: ReturnType<typeof setTimeout> | null = null;
  let ensuringTabPromise: Promise<number> | null = null;
  const serverTimeOffsetRef: { value: number | null } = { value: null };

  async function readPersistedManagedTab(): Promise<{ tabId: number | null; lastUsedAt: number | null }> {
    if (managedTabId !== null) {
      return { tabId: managedTabId, lastUsedAt: managedTabLastUsedAt };
    }
    try {
      if (typeof chrome !== "undefined" && typeof chrome.storage?.session?.get === "function") {
        const stored = await chrome.storage.session.get([
          QIANWEN_MANAGED_TAB_STORAGE_KEY,
          QIANWEN_MANAGED_TAB_LAST_USED_KEY,
        ]);
        const rawId = stored?.[QIANWEN_MANAGED_TAB_STORAGE_KEY];
        const rawLastUsed = stored?.[QIANWEN_MANAGED_TAB_LAST_USED_KEY];
        if (typeof rawId === "number" && Number.isInteger(rawId) && rawId >= 0) {
          managedTabId = rawId;
          managedTabLastUsedAt =
            typeof rawLastUsed === "number" && Number.isFinite(rawLastUsed) ? rawLastUsed : Date.now();
          return { tabId: managedTabId, lastUsedAt: managedTabLastUsedAt };
        }
      }
    } catch {
      // Fall back to in-memory tracking when chrome.storage.session is unavailable.
    }
    return { tabId: managedTabId, lastUsedAt: managedTabLastUsedAt };
  }

  async function persistManagedTab(tabId: number | null, lastUsedAt = Date.now()): Promise<void> {
    managedTabId = tabId;
    managedTabLastUsedAt = tabId !== null ? lastUsedAt : null;
    try {
      if (typeof chrome !== "undefined" && chrome.storage?.session) {
        if (tabId === null) {
          await chrome.storage.session.remove?.([
            QIANWEN_MANAGED_TAB_STORAGE_KEY,
            QIANWEN_MANAGED_TAB_LAST_USED_KEY,
          ]);
        } else {
          await chrome.storage.session.set?.({
            [QIANWEN_MANAGED_TAB_STORAGE_KEY]: tabId,
            [QIANWEN_MANAGED_TAB_LAST_USED_KEY]: lastUsedAt,
          });
        }
      }
    } catch {
      // Ignore session storage failures in restricted or unit-test environments.
    }
  }

  function clearIdleCloseTimer(): void {
    if (idleCloseTimer !== null) {
      clearTimeout(idleCloseTimer);
      idleCloseTimer = null;
    }
    try {
      if (typeof chrome !== "undefined" && typeof chrome.alarms?.clear === "function") {
        void Promise.resolve(chrome.alarms.clear(QIANWEN_HELPER_TAB_IDLE_ALARM)).catch(() => undefined);
      }
    } catch {
      // Ignore if alarms API is unavailable.
    }
  }

  function scheduleIdleCloseTimer(): void {
    clearIdleCloseTimer();
    if (managedTabId === null || activeManagedCalls > 0 || idleCloseMs <= 0) return;
    idleCloseTimer = setTimeout(() => {
      idleCloseTimer = null;
      void closeManagedTabIfIdle(false);
    }, idleCloseMs);
    try {
      if (typeof chrome !== "undefined" && typeof chrome.alarms?.create === "function") {
        const delayInMinutes = Math.max(idleCloseMs / 60_000, 0.5);
        chrome.alarms.create(QIANWEN_HELPER_TAB_IDLE_ALARM, { delayInMinutes });
      }
    } catch {
      // Ignore if alarms API rejects sub-minute periods or is unavailable.
    }
  }

  async function touchManagedTab(tabId: number): Promise<void> {
    const { tabId: currentManagedId } = await readPersistedManagedTab();
    if (currentManagedId !== tabId) return;
    await persistManagedTab(tabId, Date.now());
    scheduleIdleCloseTimer();
  }

  async function closeManagedTabIfIdle(requireElapsedCheck: boolean): Promise<boolean> {
    if (activeManagedCalls > 0) return false;
    const { tabId, lastUsedAt } = await readPersistedManagedTab();
    if (tabId === null) {
      clearIdleCloseTimer();
      return false;
    }
    if (requireElapsedCheck && lastUsedAt !== null && Date.now() - lastUsedAt < idleCloseMs) {
      return false;
    }
    clearIdleCloseTimer();
    try {
      if (typeof chrome !== "undefined" && chrome.tabs?.get && chrome.tabs?.remove) {
        const tab = await chrome.tabs.get(tabId).catch(() => null);
        if (!tab) {
          await persistManagedTab(null);
          return false;
        }
        // Never close if the user focused the tab or navigated it away from Qianwen.
        if (tab.active || !isQianwenOriginUrl(tab.url)) {
          await persistManagedTab(null);
          return false;
        }
        await chrome.tabs.remove(tabId).catch(() => undefined);
        await persistManagedTab(null);
        return true;
      }
    } catch {
      await persistManagedTab(null);
      return false;
    }
    await persistManagedTab(null);
    return false;
  }

  async function findReusableQianwenTab(): Promise<number | null> {
    if (typeof chrome === "undefined" || !chrome.tabs) return null;

    const { tabId: currentManagedId } = await readPersistedManagedTab();
    if (currentManagedId !== null) {
      try {
        const managed = await chrome.tabs.get(currentManagedId);
        if (typeof managed.id === "number" && isQianwenOriginUrl(managed.url) && !isRecordPageUrl(managed.url)) {
          return managed.id;
        }
        await persistManagedTab(null);
      } catch {
        await persistManagedTab(null);
      }
    }

    const tabs = await chrome.tabs.query({});
    const candidates = tabs
      .filter((tab) => typeof tab.id === "number" && isQianwenOriginUrl(tab.url) && !isRecordPageUrl(tab.url))
      .sort((a, b) => {
        const aSpace = isSpacePageUrl(a.url) ? 1 : 0;
        const bSpace = isSpacePageUrl(b.url) ? 1 : 0;
        if (aSpace !== bSpace) return bSpace - aSpace;
        return (b.lastAccessed ?? 0) - (a.lastAccessed ?? 0);
      });
    return typeof candidates[0]?.id === "number" ? candidates[0].id : null;
  }

  async function waitForBaxiaInTab(
    tabId: number,
    maxWaitMs = 4_000,
    signal?: AbortSignal,
  ): Promise<QianwenPageBaxiaState> {
    const deadline = Date.now() + maxWaitMs;
    let lastState: QianwenPageBaxiaState = {
      hasBaxia: false,
      hasCookie: false,
      saltPoolSize: 0,
      noteSaltPoolSize: 0,
      workspaceSaltPoolSize: 0,
    };
    while (Date.now() <= deadline) {
      throwIfAborted(signal);
      try {
        lastState = await executeCallInTab<QianwenPageBaxiaState>(
          tabId,
          { kind: "check_baxia" },
          signal,
          serverTimeOffsetRef,
        );
        if (lastState.hasBaxia) return lastState;
      } catch (error) {
        if (signal?.aborted) throw error;
        // Page script context may still be settling immediately after load.
      }
      if (Date.now() + 300 > deadline) break;
      await abortableDelay(300, signal);
    }
    return lastState;
  }

  async function ensureQianwenTabReadyInternal(
    signal?: AbortSignal,
  ): Promise<{ tabId: number; baxiaState: QianwenPageBaxiaState }> {
    throwIfAborted(signal);
    if (typeof chrome === "undefined" || !chrome.tabs) {
      throw new BridgeError("api-unavailable", "当前环境不支持 Chrome 标签页 API", { retryable: false });
    }

    let tabId = await findReusableQianwenTab();
    const { tabId: currentManagedId } = await readPersistedManagedTab();
    let ownedTab = tabId !== null && tabId === currentManagedId;

    if (tabId === null) {
      // Never open /record (which auto-creates an empty draft); open homepage in background.
      const created = await chrome.tabs.create({ url: QIANWEN_HOME_URL, active: false });
      if (typeof created.id !== "number") {
        throw new BridgeError("api-unavailable", "无法创建千问后台上下文标签页", { retryable: true });
      }
      tabId = created.id;
      ownedTab = true;
      await persistManagedTab(tabId, Date.now());
      scheduleIdleCloseTimer();
      await waitForTabComplete(tabId, 20_000, signal);
    }

    let baxiaState = await waitForBaxiaInTab(tabId, ownedTab ? 3_500 : 1_000, signal);
    if (!baxiaState.hasBaxia) {
      if (ownedTab) {
        await chrome.tabs.update(tabId, { url: QIANWEN_SPACE_URL });
        await waitForTabComplete(tabId, 20_000, signal);
        baxiaState = await waitForBaxiaInTab(tabId, 4_500, signal);
      } else {
        // Never hijack a user's existing tab URL; seed Baxia in a dedicated background tab.
        const seedTab = await chrome.tabs.create({ url: QIANWEN_SPACE_URL, active: false });
        if (typeof seedTab.id === "number") {
          tabId = seedTab.id;
          ownedTab = true;
          await persistManagedTab(tabId, Date.now());
          scheduleIdleCloseTimer();
          await waitForTabComplete(tabId, 20_000, signal);
          baxiaState = await waitForBaxiaInTab(tabId, 4_500, signal);
        }
      }
    }

    if (!baxiaState.hasBaxia) {
      throw new BridgeError(
        "auth-required",
        "未检测到千问登录或 Baxia 令牌缓存，请先在插件面板点击「打开千问空间登录」并完成登录。",
        { retryable: true },
      );
    }

    if (ownedTab) {
      await touchManagedTab(tabId);
    }

    return { tabId, baxiaState };
  }

  async function ensureReadyTabId(signal?: AbortSignal): Promise<number> {
    throwIfAborted(signal);
    if (!ensuringTabPromise) {
      ensuringTabPromise = ensureQianwenTabReadyInternal()
        .then((res) => res.tabId)
        .finally(() => {
          ensuringTabPromise = null;
        });
    }
    return withAbort(ensuringTabPromise, signal);
  }

  function createTabEvaluator(tabId: number): QianwenPageEvaluator {
    return {
      noteApi(apiPath, apiOptions, callSignal) {
        return executeCallInTab<QianwenNoteApiResponse>(
          tabId,
          {
            kind: "note_api",
            apiPath,
            options: apiOptions,
          },
          callSignal,
          serverTimeOffsetRef,
        );
      },
      workspaceApi(apiPath, apiOptions, callSignal) {
        return executeCallInTab<QianwenWorkspaceApiResponse>(
          tabId,
          {
            kind: "workspace_api",
            apiPath,
            options: apiOptions,
          },
          callSignal,
          serverTimeOffsetRef,
        );
      },
      spaceApi(apiPath, body, callSignal) {
        return executeCallInTab<QianwenSpaceApiResponse>(
          tabId,
          {
            kind: "space_api",
            apiPath,
            body,
          },
          callSignal,
          serverTimeOffsetRef,
        );
      },
      bindMinutesToChatSession(params, callSignal) {
        return executeCallInTab<{ ok: boolean; sessionId?: string; reqId?: string; httpStatus?: number; error?: string }>(
          tabId,
          {
            kind: "bind_minutes_chat",
            params,
          },
          callSignal,
          serverTimeOffsetRef,
        );
      },
    };
  }

  return {
    async getUiStatus(): Promise<QianwenRecordUiStatus> {
      const [cookieLoggedIn, storedReady] = await Promise.all([
        hasQianwenAuthCookie(),
        storage.getQianwenRecordReady(),
      ]);
      const loggedIn = cookieLoggedIn !== undefined ? cookieLoggedIn : storedReady;
      if (cookieLoggedIn !== undefined && cookieLoggedIn !== storedReady) {
        await storage.setQianwenRecordReady(cookieLoggedIn).catch(() => undefined);
      }
      return {
        id: QIANWEN_RECORD_PROVIDER_ID,
        label: QIANWEN_RECORD_LABEL,
        loggedIn,
        ...(cookieLoggedIn !== undefined ? { hasCookie: cookieLoggedIn } : {}),
      };
    },

    async getBridgeProviderStatus(): Promise<BridgeProviderStatus> {
      const ui = await this.getUiStatus();
      return {
        id: QIANWEN_RECORD_PROVIDER_ID,
        loggedIn: ui.loggedIn,
        label: QIANWEN_RECORD_LABEL,
      };
    },

    async checkStatus(): Promise<{ status: QianwenRecordUiStatus; message: string }> {
      const cookieLoggedIn = await hasQianwenAuthCookie();
      if (cookieLoggedIn === false) {
        await storage.setQianwenRecordReady(false);
        return {
          status: {
            id: QIANWEN_RECORD_PROVIDER_ID,
            label: QIANWEN_RECORD_LABEL,
            loggedIn: false,
            hasCookie: false,
            hasBaxia: false,
          },
          message: "未检测到千问登录 Cookie，请先点击「打开千问空间登录」完成登录。",
        };
      }

      try {
        const { baxiaState } = await ensureQianwenTabReadyInternal();
        const ready = baxiaState.hasBaxia && (cookieLoggedIn === true || baxiaState.hasCookie);
        await storage.setQianwenRecordReady(ready);
        const status: QianwenRecordUiStatus = {
          id: QIANWEN_RECORD_PROVIDER_ID,
          label: QIANWEN_RECORD_LABEL,
          loggedIn: ready,
          hasCookie: cookieLoggedIn ?? baxiaState.hasCookie,
          hasBaxia: baxiaState.hasBaxia,
          saltPoolSize: baxiaState.saltPoolSize,
        };
        if (ready) {
          return {
            status,
            message: `千问录音登录态有效，Baxia 盐池就绪（剩余 ${baxiaState.saltPoolSize}）`,
          };
        }
        return {
          status,
          message: "千问页面未检测到有效登录态，请先点击「打开千问空间登录」并登录。",
        };
      } catch (error) {
        await storage.setQianwenRecordReady(false);
        const mapped = mapQianwenError(error, "检测千问录音状态失败");
        return {
          status: {
            id: QIANWEN_RECORD_PROVIDER_ID,
            label: QIANWEN_RECORD_LABEL,
            loggedIn: false,
            ...(cookieLoggedIn !== undefined ? { hasCookie: cookieLoggedIn } : {}),
            hasBaxia: false,
          },
          message: mapped.message,
        };
      }
    },

    openSpaceTab: openQianwenSpaceTab,

    closeIdleHelperTabIfExpired(): Promise<boolean> {
      return closeManagedTabIfIdle(true);
    },

    async handleRpcRequest(request: QianwenRpcRequestMessage, signal?: AbortSignal): Promise<Record<string, unknown>> {
      throwIfAborted(signal);
      const cookieLoggedIn = await hasQianwenAuthCookie();
      if (cookieLoggedIn === false) {
        throw new BridgeError(
          "auth-required",
          "未检测到千问登录态，请在插件面板点击「打开千问空间登录」并登录后重试。",
          { retryable: true },
        );
      }
      const tabId = await ensureReadyTabId(signal);
      const { tabId: currentManagedId } = await readPersistedManagedTab();
      const isManaged = currentManagedId === tabId;
      if (isManaged) {
        activeManagedCalls += 1;
        clearIdleCloseTimer();
      }
      try {
        const evaluator = createTabEvaluator(tabId);
        return await handleQianwenRpcAction(request.action, request.payload, evaluator, signal);
      } finally {
        if (isManaged) {
          activeManagedCalls = Math.max(0, activeManagedCalls - 1);
          if (activeManagedCalls === 0) {
            await touchManagedTab(tabId);
          }
        }
      }
    },
  };
}

/**
 * Serialized and executed directly inside a https://www.qianwen.com/ tab's MAIN world.
 * MUST remain 100% self-contained with zero references to outer module symbols.
 * Runs in an isolated IIFE closure (zero global window properties) with AbortSignal.timeout(40_000)
 * combined with per-call randomized cancel events so page scripts cannot inspect or hijack helpers.
 */
export async function runInQianwenMainWorld(
  call: QianwenMainWorldCall,
  runtimeArgs?: QianwenMainWorldRuntimeArgs,
): Promise<QianwenMainWorldResult> {
  return (async (): Promise<QianwenMainWorldResult> => {
    const cancelController = new AbortController();
    const cancelEventName =
      typeof runtimeArgs?.cancelEventName === "string" && runtimeArgs.cancelEventName
        ? runtimeArgs.cancelEventName
        : "";
    const lockName =
      typeof runtimeArgs?.lockName === "string" && runtimeArgs.lockName
        ? runtimeArgs.lockName
        : "mc_qw_baxia_salt";
    const requestTimeoutMs =
      typeof runtimeArgs?.timeoutMs === "number" && Number.isFinite(runtimeArgs.timeoutMs) && runtimeArgs.timeoutMs > 0
        ? runtimeArgs.timeoutMs
        : 40_000;
    let serverTimeOffset: number | null =
      typeof runtimeArgs?.serverTimeOffset === "number" && Number.isFinite(runtimeArgs.serverTimeOffset)
        ? runtimeArgs.serverTimeOffset
        : null;

    const onCancelEvent = () => {
      cancelController.abort(new DOMException("Aborted", "AbortError"));
    };
    if (cancelEventName && typeof window !== "undefined" && typeof window.addEventListener === "function") {
      window.addEventListener(cancelEventName, onCancelEvent, { once: true });
    }

    const createRequestSignal = (timeoutMs = requestTimeoutMs): { signal: AbortSignal; cleanup: () => void } => {
      const hasTimeoutFactory = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function";
      const hasAnyFactory = typeof AbortSignal !== "undefined" && typeof AbortSignal.any === "function";
      if (hasTimeoutFactory && hasAnyFactory) {
        return {
          signal: AbortSignal.any([cancelController.signal, AbortSignal.timeout(timeoutMs)]),
          cleanup: () => undefined,
        };
      }
      const combined = new AbortController();
      const abortFrom = (source: AbortSignal) => {
        if (!combined.signal.aborted) {
          combined.abort(source.reason ?? new DOMException("Aborted", "AbortError"));
        }
      };
      const onCallerAbort = () => abortFrom(cancelController.signal);
      if (cancelController.signal.aborted) {
        onCallerAbort();
      } else {
        cancelController.signal.addEventListener("abort", onCallerAbort, { once: true });
      }
      let timeoutSignal: AbortSignal | undefined;
      let timer: ReturnType<typeof setTimeout> | null = null;
      const onTimeoutAbort = () => {
        if (timeoutSignal) abortFrom(timeoutSignal);
      };
      if (hasTimeoutFactory) {
        timeoutSignal = AbortSignal.timeout(timeoutMs);
        if (timeoutSignal.aborted) {
          onTimeoutAbort();
        } else {
          timeoutSignal.addEventListener("abort", onTimeoutAbort, { once: true });
        }
      } else {
        timer = setTimeout(() => {
          if (!combined.signal.aborted) {
            combined.abort(new DOMException("Timeout", "TimeoutError"));
          }
        }, timeoutMs);
      }
      return {
        signal: combined.signal,
        cleanup: () => {
          cancelController.signal.removeEventListener("abort", onCallerAbort);
          if (timeoutSignal) timeoutSignal.removeEventListener("abort", onTimeoutAbort);
          if (timer !== null) clearTimeout(timer);
        },
      };
    };

    const fetchWithTimeout = async (
      input: string,
      init: RequestInit = {},
      timeoutMs = requestTimeoutMs,
    ): Promise<Response> => {
      if (cancelController.signal.aborted) {
        throw cancelController.signal.reason ?? new DOMException("Aborted", "AbortError");
      }
      const { signal, cleanup } = createRequestSignal(timeoutMs);
      try {
        return await fetch(input, { ...init, signal });
      } finally {
        cleanup();
      }
    };

    try {
      interface BaxiaSceneInfo {
        "eo-clt-dvidn"?: string;
        "eo-clt-actkn"?: string;
        "eo-clt-actkn-dl"?: number;
        "eo-clt-bacsft"?: string[];
        "eo-clt-snver"?: string;
        expireTime?: number;
      }

      interface BaxiaStoragePayload {
        scene_list?: Record<string, BaxiaSceneInfo>;
      }

      const md5Hex = (str: string): string => {
        const utf8 = new TextEncoder().encode(str);
        const n = utf8.length;
        const paddedLen = (((n + 8) >>> 6) << 4) + 16;
        const words = new Uint32Array(paddedLen);
        for (let i = 0; i < n; i++) words[i >> 2] |= utf8[i] << ((i % 4) * 8);
        words[n >> 2] |= 0x80 << ((n % 4) * 8);
        words[paddedLen - 2] = (n * 8) >>> 0;
        words[paddedLen - 1] = Math.floor((n * 8) / 0x100000000);
        let a = 0x67452301;
        let b = 0xefcdab89;
        let c = 0x98badcfe;
        let d = 0x10325476;
        const s = [
          7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
          5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
          4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
          6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
        ];
        const K = new Uint32Array(64);
        for (let i = 0; i < 64; i++) {
          K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) >>> 0;
        }
        for (let i = 0; i < paddedLen; i += 16) {
          let A = a;
          let B = b;
          let C = c;
          let D = d;
          for (let j = 0; j < 64; j++) {
            let f: number;
            let g: number;
            if (j < 16) {
              f = (B & C) | (~B & D);
              g = j;
            } else if (j < 32) {
              f = (D & B) | (~D & C);
              g = (5 * j + 1) % 16;
            } else if (j < 48) {
              f = B ^ C ^ D;
              g = (3 * j + 5) % 16;
            } else {
              f = C ^ (B | ~D);
              g = (7 * j) % 16;
            }
            const tmp = (A + f + K[j] + words[i + g]) >>> 0;
            A = D;
            D = C;
            C = B;
            B = (B + ((tmp << s[j]) | (tmp >>> (32 - s[j])))) >>> 0;
          }
          a = (a + A) >>> 0;
          b = (b + B) >>> 0;
          c = (c + C) >>> 0;
          d = (d + D) >>> 0;
        }
        const hex = (x: number): string => {
          let r = "";
          for (let i = 0; i < 4; i++) {
            r += ((x >>> (i * 8)) & 0xff).toString(16).padStart(2, "0");
          }
          return r;
        };
        return hex(a) + hex(b) + hex(c) + hex(d);
      };

      const readCookie = (name: string): string => {
        const cookieStr = typeof document !== "undefined" ? document.cookie || "" : "";
        const m = cookieStr.match(new RegExp("(?:^|;\\s*)" + name + "=([^;]+)"));
        return m ? decodeURIComponent(m[1]) : "";
      };

      const readUmidFromCookie = (): string => {
        try {
          const raw = readCookie("_qk_bx_um_v1");
          if (!raw) return "";
          const parsed = JSON.parse(atob(raw)) as { ud?: unknown; ep?: number };
          if (parsed && parsed.ud && (!parsed.ep || Date.now() < parsed.ep)) {
            return String(parsed.ud);
          }
        } catch {
          // Ignore invalid UMID cookie format.
        }
        return "";
      };

      const getUt = (): string => {
        return localStorage.getItem("uc-stat-dn") || readCookie("b-user-id") || readCookie("cna") || "mc-ut";
      };

      const getServerTimeMs = async (): Promise<number> => {
        if (serverTimeOffset === null) {
          try {
            const resp = await fetchWithTimeout(
              "https://sec.qianwen.com/api/calibration/getMillisTimeStamp?t=" + Date.now(),
              {},
              Math.min(requestTimeoutMs, 10_000),
            );
            const tsResp = (await resp.json()) as { data?: { millisTimeStamp?: number | string } };
            if (tsResp?.data?.millisTimeStamp) {
              serverTimeOffset = Number(tsResp.data.millisTimeStamp) - Date.now();
            }
          } catch (error) {
            if (cancelController.signal.aborted) throw error;
            // Fall back to local system clock if calibration endpoint is unreachable.
          }
        }
        return Date.now() + (serverTimeOffset || 0);
      };

      const refreshSaltPool = async (
        parsed: BaxiaStoragePayload,
        sceneName: string,
        fetchTimeoutMs = requestTimeoutMs,
      ): Promise<BaxiaStoragePayload> => {
        const base = parsed.scene_list?.qwen_web;
        if (!base?.["eo-clt-dvidn"] || !base?.["eo-clt-actkn"]) return parsed;
        const relate = new Set(Object.keys(parsed.scene_list || {}));
        relate.add(sceneName);
        relate.delete("qwen_web");
        const chid = String(Date.now()) + Math.random().toString(36).slice(2, 12);
        const qs = new URLSearchParams({
          businessScene: "qwen_web",
          unifyRelateGenerate: Array.from(relate).join(","),
          chid,
        });
        const umid = readUmidFromCookie();
        const headers: Record<string, string> = {
          "Content-Type": "application/json",
          "eo-clt-dvidn": base["eo-clt-dvidn"],
          "eo-clt-actkn": base["eo-clt-actkn"],
          "eo-clt-sftcnt": "100",
          "clt-acs-caer": "vrad",
          "eo-clt-acs-bx-intss": umid ? "1" : "2",
        };
        if (umid) headers["bx-umidtoken"] = umid;

        const resp = await fetchWithTimeout(
          "https://sec.qianwen.com/security/external/access/refresh?" + qs.toString(),
          {
            method: "GET",
            credentials: "include",
            headers,
          },
          fetchTimeoutMs,
        );
        const body = (await resp.json()) as {
          status?: number;
          data?: {
            unifyRelate?: Array<BaxiaSceneInfo & { businessScene?: string }>;
          } & BaxiaSceneInfo;
        };

        if (body?.status === 0 && body?.data) {
          const { unifyRelate, ...rootInfo } = body.data;
          const norm = (x: BaxiaSceneInfo): BaxiaSceneInfo => ({
            "eo-clt-dvidn": x["eo-clt-dvidn"] || base["eo-clt-dvidn"] || "",
            "eo-clt-actkn": x["eo-clt-actkn"] || "",
            "eo-clt-actkn-dl": x["eo-clt-actkn-dl"] || 0,
            "eo-clt-bacsft": Array.isArray(x["eo-clt-bacsft"]) ? x["eo-clt-bacsft"] : [],
            "eo-clt-snver": x["eo-clt-snver"] || base["eo-clt-snver"] || "",
            expireTime: x["eo-clt-actkn-dl"] ? Number(x["eo-clt-actkn-dl"]) * 1000 : 0,
          });
          if (!parsed.scene_list) parsed.scene_list = {};
          parsed.scene_list.qwen_web = { ...parsed.scene_list.qwen_web, ...norm(rootInfo) };
          if (Array.isArray(unifyRelate)) {
            for (const item of unifyRelate) {
              if (item?.businessScene) {
                parsed.scene_list[item.businessScene] = {
                  ...(parsed.scene_list[item.businessScene] || {}),
                  ...norm(item),
                };
              }
            }
          }
          localStorage.setItem("_qk_busc_info_v1qwen_web", JSON.stringify(parsed));
        }
        return parsed;
      };

      const withSaltLock = async <T>(fn: () => Promise<T>): Promise<T> => {
        const nav = typeof navigator !== "undefined" ? (navigator as Navigator & { locks?: LockManager }) : undefined;
        if (nav?.locks && typeof nav.locks.request === "function") {
          return nav.locks.request(lockName, { signal: cancelController.signal }, fn);
        }
        return fn();
      };

      const acquireSalt = async (
        sceneName: string,
        fetchTimeoutMs = requestTimeoutMs,
      ): Promise<{ dvidn: string; snver: string; actkn: string; sacsft: string }> =>
        withSaltLock(async () => {
          if (cancelController.signal.aborted) {
            throw cancelController.signal.reason ?? new DOMException("Aborted", "AbortError");
          }
          const raw = localStorage.getItem("_qk_busc_info_v1qwen_web");
          if (!raw) throw new Error("BAXIA_STORAGE_MISSING");
          let parsed = JSON.parse(raw) as BaxiaStoragePayload;
          let base = parsed.scene_list?.qwen_web;
          let scene = parsed.scene_list?.[sceneName] || base;
          if (!base?.["eo-clt-dvidn"]) throw new Error("BAXIA_DVIDN_MISSING");
          const dl = Number(scene?.["eo-clt-actkn-dl"] || 0);
          const pool = Array.isArray(scene?.["eo-clt-bacsft"]) ? scene["eo-clt-bacsft"] : [];
          const nearExpire = dl > 0 && Date.now() / 1000 >= dl - 1800;
          const missingDedicatedScene = !parsed.scene_list?.[sceneName];
          if (missingDedicatedScene || pool.length <= 20 || nearExpire) {
            try {
              parsed = await refreshSaltPool(parsed, sceneName, fetchTimeoutMs);
              base = parsed.scene_list?.qwen_web;
              scene = parsed.scene_list?.[sceneName] || base;
            } catch (error) {
              if (cancelController.signal.aborted) throw error;
              // Proceed with remaining local salt pool if refresh fails transiently.
            }
          }
          const finalPool = scene?.["eo-clt-bacsft"];
          if (!Array.isArray(finalPool) || finalPool.length === 0) {
            throw new Error("BAXIA_SALT_POOL_EMPTY:" + sceneName);
          }
          const sacsft = finalPool.pop();
          if (!sacsft) {
            throw new Error("BAXIA_SALT_POOL_EMPTY:" + sceneName);
          }
          localStorage.setItem("_qk_busc_info_v1qwen_web", JSON.stringify(parsed));
          return {
            dvidn: String(base?.["eo-clt-dvidn"] || ""),
            snver: String(base?.["eo-clt-snver"] || ""),
            actkn: String(scene?.["eo-clt-actkn"] || ""),
            sacsft,
          };
        });

      const buildBaxiaHeaders = async (
        sceneName: string,
        signedObj: Record<string, string | number | boolean>,
        bodyStr?: string,
        fetchTimeoutMs = requestTimeoutMs,
      ): Promise<Record<string, string>> => {
        const { dvidn, snver, actkn, sacsft } = await acquireSalt(sceneName, fetchTimeoutMs);
        const kp = readCookie("tongyi_sso_ticket_hash");
        const reqt = String(await getServerTimeMs());
        const reqKeys = Object.keys(signedObj).join(",");
        const reqVals = Object.keys(signedObj)
          .map((k) => String(signedObj[k]))
          .join("");
        const ve = "1.0.0";
        const key = await crypto.subtle.importKey(
          "raw",
          new TextEncoder().encode(sacsft + ":" + reqt),
          { name: "HMAC", hash: "SHA-256" },
          false,
          ["sign"],
        );
        let bodySign = "";
        if (typeof bodyStr === "string" && bodyStr.length > 0) {
          const bBuf = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(bodyStr));
          bodySign = btoa(String.fromCharCode(...new Uint8Array(bBuf)));
        }
        const signMsg = dvidn + ve + kp + reqVals + bodySign;
        const sigBuf = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(signMsg));
        const signB64 = btoa(String.fromCharCode(...new Uint8Array(sigBuf)));

        return {
          "clt-acs-sign": signB64,
          "clt-acs-reqt": reqt,
          "clt-acs-request-params": reqKeys,
          "eo-clt-dvidn": dvidn,
          "eo-clt-sacsft": sacsft,
          "eo-clt-snver": snver,
          "eo-clt-actkn": actkn,
          "eo-clt-acs-ve": ve,
          "clt-acs-caer": "vrad",
          "eo-clt-acs-kp": kp,
          ...(bodySign ? { "clt-acs-bfg": bodySign } : {}),
        };
      };

      const noteApi = async (
        apiPath: string,
        options: QianwenNoteApiOptions = {},
      ): Promise<QianwenNoteApiResponse> => {
        const method = options.method || "GET";
        const params = options.params || {};
        const data = options.data;
        const chid = Date.now().toString(36) + Math.random().toString(36).substring(2, 10);
        const nonce = Array(11)
          .fill("")
          .map(() => "0123456789abcdefghijklmnopqrstuvwxyz"[Math.floor(36 * Math.random())])
          .join("");
        const queryObj: Record<string, string | number | boolean> = {
          biz_id: "ai_qwen",
          chat_client: "h5",
          device: "pc",
          fr: "pc",
          pr: "qwen",
          ut: getUt(),
          la: (typeof navigator !== "undefined" && navigator.language) || "zh-CN",
          tz: Intl.DateTimeFormat().resolvedOptions().timeZone || "Asia/Shanghai",
          ...params,
          chid,
          client_type: "qwen_pc_web",
        };
        const upper = method.toUpperCase();
        const bodyStr = upper !== "GET" && data !== undefined ? JSON.stringify(data) : undefined;
        if (upper === "POST" && bodyStr !== undefined) {
          queryObj.postBodySign = md5Hex(bodyStr);
        }
        queryObj.nonce = nonce;
        queryObj.timestamp = Date.now();

        const secHeaders = await buildBaxiaHeaders("qwen_note_api", queryObj);
        const searchParams = new URLSearchParams(
          Object.entries(queryObj).map(([k, v]) => [k, String(v)]),
        );
        const url = "https://ai-note.qianwen.com" + apiPath + "?" + searchParams.toString();
        const resp = await fetchWithTimeout(url, {
          method: upper,
          credentials: "include",
          headers: {
            "Content-Type": "application/json",
            Accept: "application/json, text/event-stream, */*",
            "x-wpk-reqid": chid,
            ...secHeaders,
          },
          body: bodyStr,
        });
        const text = await resp.text();
        let json: Record<string, unknown> | null = null;
        try {
          const parsed = JSON.parse(text);
          if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
            json = parsed as Record<string, unknown>;
          }
        } catch {
          // Non-JSON payload (e.g. text/event-stream for ai_summary).
        }
        return {
          httpStatus: resp.status,
          ok: resp.ok,
          contentType: resp.headers.get("content-type") || "",
          json,
          text: json ? null : text,
        };
      };

      const workspaceApi = async (
        apiPath: string,
        options: QianwenWorkspaceApiOptions = { body: {} },
      ): Promise<QianwenWorkspaceApiResponse> => {
        const req_id = String(Date.now()) + Math.random().toString(36).slice(2);
        const secHeaders = await buildBaxiaHeaders("workspace_api", { req_id });
        const ua = typeof navigator !== "undefined" ? navigator.userAgent : "";
        const qs = new URLSearchParams({
          biz_id: "ai_qwen",
          req_id,
          uc_param_str: "vesvutkpfrcgprospc",
          pr: "kkpcweb",
          fr: ua.includes("Macintosh") ? "mac" : "win",
          ...(options.extraParams || {}),
        });
        const url = "https://workspace-res.qianwen.com" + apiPath + "?" + qs.toString();
        const resp = await fetchWithTimeout(url, {
          method: "POST",
          credentials: "include",
          headers: {
            "Content-Type": "application/json",
            Accept: "application/json",
            ...secHeaders,
          },
          body: JSON.stringify(options.body),
        });
        const text = await resp.text();
        let json: Record<string, unknown> | null = null;
        try {
          const parsed = JSON.parse(text);
          if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
            json = parsed as Record<string, unknown>;
          }
        } catch {
          // Ignore non-JSON body.
        }
        return {
          httpStatus: resp.status,
          ok: resp.ok,
          json,
          rawSnippet: json ? null : text.slice(0, 240),
        };
      };

      const spaceApi = async (apiPath: string, body: unknown = {}): Promise<QianwenSpaceApiResponse> => {
        const resp = await fetchWithTimeout("https://aide.qianwen.com" + apiPath, {
          method: "POST",
          credentials: "include",
          headers: {
            "Content-Type": "application/json",
            Accept: "application/json",
          },
          body: JSON.stringify(body),
        });
        const text = await resp.text();
        let json: Record<string, unknown> | null = null;
        try {
          const parsed = JSON.parse(text);
          if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
            json = parsed as Record<string, unknown>;
          }
        } catch {
          // Ignore non-JSON body.
        }
        return {
          httpStatus: resp.status,
          ok: resp.ok,
          json,
          rawSnippet: json ? null : text.slice(0, 240),
        };
      };

      const checkBaxia = (): QianwenPageBaxiaState => {
        const hasCookie = readCookie("tongyi_sso_ticket_hash").trim().length > 0;
        try {
          const raw = localStorage.getItem("_qk_busc_info_v1qwen_web");
          if (!raw) {
            return {
              hasBaxia: false,
              hasCookie,
              saltPoolSize: 0,
              noteSaltPoolSize: 0,
              workspaceSaltPoolSize: 0,
            };
          }
          const parsed = JSON.parse(raw) as BaxiaStoragePayload;
          const base = parsed?.scene_list?.qwen_web;
          const noteScene = parsed?.scene_list?.qwen_note_api || base;
          const workspaceScene = parsed?.scene_list?.workspace_api || base;
          const hasDvidn = Boolean(base?.["eo-clt-dvidn"]);
          const basePool = Array.isArray(base?.["eo-clt-bacsft"]) ? base["eo-clt-bacsft"].length : 0;
          const notePool = Array.isArray(noteScene?.["eo-clt-bacsft"]) ? noteScene["eo-clt-bacsft"].length : 0;
          const workspacePool = Array.isArray(workspaceScene?.["eo-clt-bacsft"])
            ? workspaceScene["eo-clt-bacsft"].length
            : 0;
          return {
            hasBaxia: hasDvidn,
            hasCookie,
            saltPoolSize: notePool || basePool,
            noteSaltPoolSize: notePool,
            workspaceSaltPoolSize: workspacePool,
          };
        } catch {
          return {
            hasBaxia: false,
            hasCookie,
            saltPoolSize: 0,
            noteSaltPoolSize: 0,
            workspaceSaltPoolSize: 0,
          };
        }
      };

      const bindMinutesToChatSession = async (params: {
        minutesId: string;
        noteId: string;
        title?: string;
        durationSec?: number;
      }): Promise<{ ok: boolean; sessionId?: string; reqId?: string; httpStatus?: number; error?: string }> => {
        if (!params.minutesId || !params.noteId) {
          return { ok: false, error: "MISSING_IDS" };
        }
        if (cancelController.signal.aborted) {
          throw cancelController.signal.reason ?? new DOMException("Aborted", "AbortError");
        }

        const bindTimeoutMs = Math.min(requestTimeoutMs, 10_000);
        const bindController = new AbortController();
        let timedOut = false;
        let activeReader: ReadableStreamDefaultReader<Uint8Array> | null = null;
        let readerCancelPromise: Promise<unknown> | null = null;
        let timeoutTimer: ReturnType<typeof setTimeout> | null = null;

        const cancelReaderOnce = (reader: ReadableStreamDefaultReader<Uint8Array>): Promise<unknown> => {
          if (!readerCancelPromise) {
            readerCancelPromise = Promise.resolve()
              .then(() => reader.cancel())
              .catch(() => undefined);
          }
          return readerCancelPromise;
        };

        const onBindAbort = () => {
          if (activeReader) {
            void cancelReaderOnce(activeReader);
          }
        };
        bindController.signal.addEventListener("abort", onBindAbort, { once: true });

        const onParentCancel = () => {
          if (!bindController.signal.aborted) {
            bindController.abort(cancelController.signal.reason ?? new DOMException("Aborted", "AbortError"));
          }
        };
        if (cancelController.signal.aborted) {
          onParentCancel();
        } else {
          cancelController.signal.addEventListener("abort", onParentCancel, { once: true });
        }

        timeoutTimer = setTimeout(() => {
          timedOut = true;
          if (!bindController.signal.aborted) {
            bindController.abort(new DOMException("Timeout", "TimeoutError"));
          }
        }, bindTimeoutMs);

        try {
          const randHex32 = () =>
            Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, "0")).join("");
          const nonce = Array(11)
            .fill("")
            .map(() => "0123456789abcdefghijklmnopqrstuvwxyz"[Math.floor(36 * Math.random())])
            .join("");
          const sessionId = randHex32();
          const reqId = randHex32();
          const queryObj: Record<string, string | number | boolean> = {
            biz_id: "ai_qwen",
            chat_client: "h5",
            device: "pc",
            fr: "pc",
            pr: "qwen",
            ut: getUt(),
            la: (typeof navigator !== "undefined" && navigator.language) || "zh-CN",
            tz: Intl.DateTimeFormat().resolvedOptions().timeZone || "Asia/Shanghai",
            wv: "4.18.7",
            tq: "SD",
            ve: "4.18.7",
            nonce,
            timestamp: String(Date.now()),
          };
          const trimmedTitle = String(params.title || "").trim();
          const recordLabel = trimmedTitle ? "录音纪要：" + trimmedTitle : "录音纪要";
          const safeDuration = Math.max(0, Math.round(Number(params.durationSec) || 0));
          const bodyStr = JSON.stringify({
            ai_tool_scene: "ai_minutes",
            deep_search: "0",
            chat_mode: "quick",
            req_id: reqId,
            model: "tongyi-qwen37-max-model",
            scene: "chat",
            session_id: sessionId,
            sub_scene: "chat",
            temporary: false,
            biz_data: JSON.stringify({
              minutes_id: params.minutesId,
              note_id: params.noteId,
              duration: safeDuration,
            }),
            messages: [
              { content: recordLabel, mime_type: "ref_audio/record", meta_data: {} },
              { content: "帮我总结录音内容", mime_type: "text/plain", meta_data: {} },
            ],
          });

          const secHeaders = await buildBaxiaHeaders("qwen_chat", queryObj, bodyStr, bindTimeoutMs);
          if (cancelController.signal.aborted) {
            throw cancelController.signal.reason ?? new DOMException("Aborted", "AbortError");
          }
          if (timedOut || bindController.signal.aborted) {
            return { ok: false, error: "CHAT_BIND_TIMEOUT" };
          }

          const qs = new URLSearchParams();
          for (const [k, v] of Object.entries(queryObj)) qs.set(k, String(v));
          const resp = await fetch("https://chat2.qianwen.com/api/v2/chat?" + qs.toString(), {
            method: "POST",
            credentials: "include",
            headers: {
              "Content-Type": "application/json",
              Accept: "text/event-stream",
              "x-platform": "pc_tongyi",
              ...secHeaders,
            },
            body: bodyStr,
            signal: bindController.signal,
          });
          if (!resp.ok) {
            await resp.body?.cancel?.().catch(() => undefined);
            return { ok: false, httpStatus: resp.status, error: "HTTP_" + resp.status };
          }

          const contentType = (resp.headers?.get?.("content-type") || "").toLowerCase();
          const isJsonContentType = contentType.includes("application/json");
          let buf = "";
          if (resp.body) {
            const reader = resp.body.getReader();
            activeReader = reader;
            const dec = new TextDecoder();
            const readWithAbort = (): Promise<ReadableStreamReadResult<Uint8Array>> => {
              if (bindController.signal.aborted) {
                return Promise.reject(bindController.signal.reason ?? new DOMException("Aborted", "AbortError"));
              }
              return new Promise<ReadableStreamReadResult<Uint8Array>>((resolve, reject) => {
                const onAbort = () => {
                  reject(bindController.signal.reason ?? new DOMException("Aborted", "AbortError"));
                };
                bindController.signal.addEventListener("abort", onAbort, { once: true });
                reader.read().then(
                  (res) => {
                    bindController.signal.removeEventListener("abort", onAbort);
                    resolve(res);
                  },
                  (err) => {
                    bindController.signal.removeEventListener("abort", onAbort);
                    reject(err);
                  },
                );
              });
            };
            try {
              for (let i = 0; i < 8; i += 1) {
                if (bindController.signal.aborted) {
                  break;
                }
                const { done, value } = await readWithAbort();
                if (done) break;
                if (value) {
                  buf += dec.decode(value, { stream: true });
                }
                if (isJsonContentType) {
                  if (buf.length > 65_536) break;
                } else if (
                  buf.includes("event:complete")
                  || /(?:^|\r?\n)event:\s*error\r?\n/i.test(buf)
                  || buf.length > 1500
                ) {
                  break;
                }
              }
              buf += dec.decode();
            } finally {
              activeReader = null;
              await cancelReaderOnce(reader);
            }
          } else {
            buf = await resp.text().catch(() => "");
          }

          if (cancelController.signal.aborted) {
            throw cancelController.signal.reason ?? new DOMException("Aborted", "AbortError");
          }
          if (timedOut || bindController.signal.aborted) {
            return { ok: false, error: "CHAT_BIND_TIMEOUT" };
          }

          const trimmed = buf.trim();
          if (
            isJsonContentType
            || (trimmed.startsWith("{") && trimmed.endsWith("}"))
          ) {
            try {
              const parsed = JSON.parse(trimmed) as {
                success?: unknown;
                status?: unknown;
                errorCode?: unknown;
                errorMsg?: unknown;
                msg?: unknown;
                message?: unknown;
              };
              if (
                parsed
                && typeof parsed === "object"
                && (parsed.success === false
                  || (typeof parsed.status === "number" && parsed.status !== 0)
                  || (typeof parsed.errorCode === "string" && parsed.errorCode.trim().length > 0))
              ) {
                const errDetail =
                  (typeof parsed.errorMsg === "string" && parsed.errorMsg.trim())
                  || (typeof parsed.msg === "string" && parsed.msg.trim())
                  || (typeof parsed.message === "string" && parsed.message.trim())
                  || (typeof parsed.errorCode === "string" && parsed.errorCode.trim())
                  || "CHAT_BIND_JSON_ERROR";
                return { ok: false, httpStatus: resp.status, error: errDetail };
              }
            } catch {
              // Not valid JSON (e.g. partial SSE/text); fall through to SSE checks.
            }
          }

          if (/(?:^|\r?\n)event:\s*error(?:\r?\n|$)/i.test(buf)) {
            return { ok: false, httpStatus: resp.status, error: "CHAT_BIND_SSE_ERROR" };
          }

          return { ok: true, httpStatus: resp.status, sessionId, reqId };
        } catch (err) {
          if (cancelController.signal.aborted) {
            throw err;
          }
          if (timedOut || (err instanceof Error && err.name === "TimeoutError")) {
            return { ok: false, error: "CHAT_BIND_TIMEOUT" };
          }
          return { ok: false, error: err instanceof Error ? err.message : String(err) };
        } finally {
          if (timeoutTimer !== null) {
            clearTimeout(timeoutTimer);
            timeoutTimer = null;
          }
          cancelController.signal.removeEventListener("abort", onParentCancel);
          bindController.signal.removeEventListener("abort", onBindAbort);
        }
      };

      if (call.kind === "check_baxia") {
        return { ok: true, data: checkBaxia(), serverTimeOffset };
      }
      if (call.kind === "note_api") {
        return { ok: true, data: await noteApi(call.apiPath, call.options), serverTimeOffset };
      }
      if (call.kind === "workspace_api") {
        return { ok: true, data: await workspaceApi(call.apiPath, call.options), serverTimeOffset };
      }
      if (call.kind === "space_api") {
        return { ok: true, data: await spaceApi(call.apiPath, call.body), serverTimeOffset };
      }
      if (call.kind === "bind_minutes_chat") {
        return { ok: true, data: await bindMinutesToChatSession(call.params), serverTimeOffset };
      }
      return { ok: false, error: "UNSUPPORTED_MAIN_WORLD_CALL" };
    } catch (error) {
      const errorName = error instanceof Error ? error.name : "";
      if (cancelController.signal.aborted || errorName === "AbortError") {
        return { ok: false, error: "QIANWEN_RPC_ABORTED", aborted: true };
      }
      if (errorName === "TimeoutError") {
        return { ok: false, error: "QIANWEN_RPC_TIMEOUT", timedOut: true };
      }
      return {
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      };
    } finally {
      if (cancelEventName && typeof window !== "undefined" && typeof window.removeEventListener === "function") {
        window.removeEventListener(cancelEventName, onCancelEvent);
      }
    }
  })();
}
