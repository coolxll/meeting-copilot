import type { BridgeErrorCode } from "./errors";

export const EXTENSION_VERSION = "0.1.0";
export const BRIDGE_PROTOCOL_VERSION = 2;
export const DEFAULT_BRIDGE_PORT = 47822;

export type CopilotProviderId = "chatgpt-web" | "gemini-web" | "deepseek-web" | "kimi-web";
export type ThinkingEffort = "low" | "medium" | "high";

export const ALL_PROVIDER_IDS: readonly CopilotProviderId[] = [
  "chatgpt-web",
  "gemini-web",
  "deepseek-web",
  "kimi-web",
];

export const PROVIDER_LABELS: Record<CopilotProviderId, string> = {
  "chatgpt-web": "ChatGPT Web",
  "gemini-web": "Gemini Web",
  "deepseek-web": "DeepSeek Web",
  "kimi-web": "Kimi Web",
};

export const QIANWEN_RECORD_PROVIDER_ID = "qianwen-record" as const;
export const QIANWEN_RECORD_LABEL = "千问录音(听悟)";

export type QianwenRecordProviderId = typeof QIANWEN_RECORD_PROVIDER_ID;
export type BridgeProviderId = CopilotProviderId | QianwenRecordProviderId;

export type QianwenRpcAction =
  | "ticket_create"
  | "ticket_finish"
  | "ticket_delete"
  | "oss_token"
  | "oss_callback"
  | "partupload_init"
  | "partupload_urls"
  | "partupload_complete"
  | "offline_start"
  | "offline_poll"
  | "offline_summary";

export const ALL_QIANWEN_RPC_ACTIONS: readonly QianwenRpcAction[] = [
  "ticket_create",
  "ticket_finish",
  "ticket_delete",
  "oss_token",
  "oss_callback",
  "partupload_init",
  "partupload_urls",
  "partupload_complete",
  "offline_start",
  "offline_poll",
  "offline_summary",
];

export interface ThreadCursor {
  provider: CopilotProviderId;
  conversationId?: string;
  parentMessageId?: string;
  responseId?: string;
  choiceId?: string;
  externalUrl?: string;
}

export interface ProviderStatusInfo {
  id: CopilotProviderId;
  loggedIn: boolean;
  label: string;
}

export interface BridgeProviderStatus {
  id: BridgeProviderId;
  loggedIn: boolean;
  label: string;
}

export interface FileAttachmentPayload {
  name: string;
  mimeType: string;
  contentBase64: string;
}

// Inbound frames: MeetingCopilot.app -> Extension

export interface AuthOkMessage {
  type: "auth_ok";
  appVersion: string;
  protocolVersion?: number;
}

export interface AuthErrorMessage {
  type: "auth_error";
  message: string;
}

export interface PongMessage {
  type: "pong";
  ts: number;
}

export interface CopilotRequestMessage {
  type: "copilot_request";
  requestId: string;
  providers: CopilotProviderId[];
  unsupportedProviders?: string[];
  prompt: string;
  cursors?: Partial<Record<CopilotProviderId, ThreadCursor>>;
  attachment?: FileAttachmentPayload;
  invalidAttachment?: boolean;
  thinkingEffort?: ThinkingEffort;
}

export interface CopilotCancelMessage {
  type: "copilot_cancel";
  requestId: string;
}

export interface QianwenRpcRequestMessage {
  type: "qianwen_rpc_request";
  requestId: string;
  action: QianwenRpcAction;
  payload: Record<string, unknown>;
}

export interface QianwenRPCCancelMessage {
  type: "qianwen_rpc_cancel";
  requestId: string;
}

export type QianwenRpcCancelMessage = QianwenRPCCancelMessage;

export type BridgeInboundMessage =
  | AuthOkMessage
  | AuthErrorMessage
  | PongMessage
  | CopilotRequestMessage
  | CopilotCancelMessage
  | QianwenRpcRequestMessage
  | QianwenRPCCancelMessage;

// Outbound frames: Extension -> MeetingCopilot.app

export interface AuthMessage {
  type: "auth";
  token: string;
  extensionVersion: string;
  protocolVersion?: number;
  providers: BridgeProviderStatus[];
}

export interface ProviderStatusMessage {
  type: "provider_status";
  providers: BridgeProviderStatus[];
}

export interface PingMessage {
  type: "ping";
  ts: number;
}

export interface StreamStartedMessage {
  type: "stream_started";
  requestId: string;
  provider: CopilotProviderId;
}

export interface StreamSnapshotMessage {
  type: "stream_snapshot";
  requestId: string;
  provider: CopilotProviderId;
  text: string;
}

export interface StreamDoneMessage {
  type: "stream_done";
  requestId: string;
  provider: CopilotProviderId;
  fullText: string;
  externalUrl?: string;
  cursor: ThreadCursor;
}

export interface StreamErrorMessage {
  type: "stream_error";
  requestId: string;
  provider: CopilotProviderId | (string & {});
  code: BridgeErrorCode;
  message: string;
}

export type QianwenRpcResponseMessage =
  | {
      type: "qianwen_rpc_response";
      requestId: string;
      ok: true;
      result: Record<string, unknown>;
    }
  | {
      type: "qianwen_rpc_response";
      requestId: string;
      ok: false;
      code: string;
      message: string;
    };

export type BridgeOutboundMessage =
  | AuthMessage
  | ProviderStatusMessage
  | PingMessage
  | StreamStartedMessage
  | StreamSnapshotMessage
  | StreamDoneMessage
  | StreamErrorMessage
  | QianwenRpcResponseMessage;

const PROVIDER_ID_SET = new Set<string>(ALL_PROVIDER_IDS);
const QIANWEN_RPC_ACTION_SET = new Set<string>(ALL_QIANWEN_RPC_ACTIONS);

export function isCopilotProviderId(value: unknown): value is CopilotProviderId {
  return typeof value === "string" && PROVIDER_ID_SET.has(value);
}

export function isQianwenRpcAction(value: unknown): value is QianwenRpcAction {
  return typeof value === "string" && QIANWEN_RPC_ACTION_SET.has(value);
}

function parseThreadCursor(value: unknown, expectedProvider: CopilotProviderId): ThreadCursor | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const record = value as Record<string, unknown>;
  const provider = isCopilotProviderId(record.provider) ? record.provider : expectedProvider;
  const cursor: ThreadCursor = { provider };
  if (typeof record.conversationId === "string" && record.conversationId) {
    cursor.conversationId = record.conversationId;
  }
  if (typeof record.parentMessageId === "string" && record.parentMessageId) {
    cursor.parentMessageId = record.parentMessageId;
  }
  if (typeof record.responseId === "string" && record.responseId) {
    cursor.responseId = record.responseId;
  }
  if (typeof record.choiceId === "string" && record.choiceId) {
    cursor.choiceId = record.choiceId;
  }
  if (typeof record.externalUrl === "string" && record.externalUrl) {
    cursor.externalUrl = record.externalUrl;
  }
  return cursor;
}

function parseAttachment(value: unknown): FileAttachmentPayload | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const record = value as Record<string, unknown>;
  if (
    typeof record.name !== "string"
    || !record.name.trim()
    || typeof record.mimeType !== "string"
    || typeof record.contentBase64 !== "string"
  ) {
    return undefined;
  }
  return {
    name: record.name,
    mimeType: record.mimeType || "application/octet-stream",
    contentBase64: record.contentBase64,
  };
}

export function parseBridgeInboundMessage(raw: string): BridgeInboundMessage | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
  const record = parsed as Record<string, unknown>;
  switch (record.type) {
    case "auth_ok": {
      const protocolVersion =
        typeof record.protocolVersion === "number" && Number.isFinite(record.protocolVersion)
          ? record.protocolVersion
          : undefined;
      return {
        type: "auth_ok",
        appVersion: typeof record.appVersion === "string" ? record.appVersion : "unknown",
        ...(protocolVersion !== undefined ? { protocolVersion } : {}),
      };
    }
    case "auth_error":
      return {
        type: "auth_error",
        message: typeof record.message === "string" ? record.message : "Authentication failed",
      };
    case "pong":
      return {
        type: "pong",
        ts: typeof record.ts === "number" && Number.isFinite(record.ts) ? record.ts : Date.now(),
      };
    case "copilot_cancel":
      if (typeof record.requestId !== "string" || !record.requestId) return null;
      return {
        type: "copilot_cancel",
        requestId: record.requestId,
      };
    case "qianwen_rpc_cancel":
      if (typeof record.requestId !== "string" || !record.requestId) return null;
      return {
        type: "qianwen_rpc_cancel",
        requestId: record.requestId,
      };
    case "copilot_request": {
      if (typeof record.requestId !== "string" || !record.requestId) return null;
      if (typeof record.prompt !== "string") return null;
      if (!Array.isArray(record.providers)) return null;
      const providers: CopilotProviderId[] = [];
      const unsupportedProviders: string[] = [];
      for (const entry of record.providers) {
        if (isCopilotProviderId(entry)) {
          providers.push(entry);
        } else if (typeof entry === "string" && entry.trim()) {
          unsupportedProviders.push(entry.trim());
        } else {
          unsupportedProviders.push(String(entry));
        }
      }
      const cursors: Partial<Record<CopilotProviderId, ThreadCursor>> = {};
      if (record.cursors && typeof record.cursors === "object" && !Array.isArray(record.cursors)) {
        for (const [key, val] of Object.entries(record.cursors as Record<string, unknown>)) {
          if (!isCopilotProviderId(key)) continue;
          const parsedCursor = parseThreadCursor(val, key);
          if (parsedCursor) cursors[key] = parsedCursor;
        }
      }
      const hasRawAttachment = record.attachment !== undefined && record.attachment !== null;
      const attachment = hasRawAttachment ? parseAttachment(record.attachment) : undefined;
      const invalidAttachment = hasRawAttachment && !attachment;
      const rawEffort = typeof record.thinkingEffort === "string" ? record.thinkingEffort.trim().toLowerCase() : "";
      const thinkingEffort: ThinkingEffort | undefined =
        rawEffort === "low" || rawEffort === "medium" || rawEffort === "high" ? rawEffort : undefined;
      return {
        type: "copilot_request",
        requestId: record.requestId,
        providers,
        ...(unsupportedProviders.length > 0 ? { unsupportedProviders } : {}),
        prompt: record.prompt,
        ...(Object.keys(cursors).length > 0 ? { cursors } : {}),
        ...(attachment ? { attachment } : {}),
        ...(invalidAttachment ? { invalidAttachment: true } : {}),
        ...(thinkingEffort ? { thinkingEffort } : {}),
      };
    }
    case "qianwen_rpc_request": {
      if (typeof record.requestId !== "string" || !record.requestId) return null;
      if (!isQianwenRpcAction(record.action)) return null;
      let payload: Record<string, unknown> = {};
      if (record.payload !== undefined) {
        if (!record.payload || typeof record.payload !== "object" || Array.isArray(record.payload)) {
          return null;
        }
        payload = record.payload as Record<string, unknown>;
      }
      return {
        type: "qianwen_rpc_request",
        requestId: record.requestId,
        action: record.action,
        payload,
      };
    }
    default:
      return null;
  }
}

export function serializeBridgeOutboundMessage(message: BridgeOutboundMessage): string {
  return JSON.stringify(message);
}
