import type { SerializedBridgeError } from "../protocol/errors";
import type {
  CopilotProviderId,
  ProviderStatusInfo,
  QianwenRecordProviderId,
} from "../protocol/types";
import type { BridgeConfig } from "../providers/storage";
import type { BridgeStatusSnapshot } from "./ws-bridge";

export interface QianwenRecordUiStatus {
  id: QianwenRecordProviderId;
  label: string;
  loggedIn: boolean;
  hasCookie?: boolean;
  hasBaxia?: boolean;
  saltPoolSize?: number;
}

export interface UiStatePayload {
  bridge: BridgeStatusSnapshot;
  config: BridgeConfig;
  providers: ProviderStatusInfo[];
  qianwenRecord: QianwenRecordUiStatus;
  extensionId?: string;
}

export type RuntimeRequestMessage =
  | { type: "mc:get_state" }
  | { type: "mc:save_config"; port: number; pairingToken: string }
  | { type: "mc:reconnect" }
  | { type: "mc:login_provider"; provider: CopilotProviderId }
  | { type: "mc:test_provider"; provider: CopilotProviderId }
  | { type: "mc:clear_provider"; provider: CopilotProviderId }
  | { type: "mc:open_qianwen_space" }
  | { type: "mc:check_qianwen_record" };

export type RuntimeResponse<T = UiStatePayload> =
  | { ok: true; data: T }
  | { ok: false; error: SerializedBridgeError };

export interface ProviderTestResult {
  provider: CopilotProviderId;
  message: string;
}

export interface QianwenRecordCheckResult {
  state: UiStatePayload;
  message: string;
}

export function isRuntimeRequestMessage(value: unknown): value is RuntimeRequestMessage {
  if (!value || typeof value !== "object") return false;
  const type = (value as Record<string, unknown>).type;
  return (
    type === "mc:get_state"
    || type === "mc:save_config"
    || type === "mc:reconnect"
    || type === "mc:login_provider"
    || type === "mc:test_provider"
    || type === "mc:clear_provider"
    || type === "mc:open_qianwen_space"
    || type === "mc:check_qianwen_record"
  );
}
