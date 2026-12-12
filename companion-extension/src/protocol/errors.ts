export type BridgeErrorCode =
  | "auth-required"
  | "rate-limit"
  | "api-unavailable"
  | "api-contract"
  | "upload-failed"
  | "unsupported-provider"
  | "invalid-attachment"
  | "aborted";

const VALID_ERROR_CODES = new Set<string>([
  "auth-required",
  "rate-limit",
  "api-unavailable",
  "api-contract",
  "upload-failed",
  "unsupported-provider",
  "invalid-attachment",
  "aborted",
]);

export interface BridgeErrorOptions {
  cause?: unknown;
  retryable?: boolean;
  externalUrl?: string;
}

export class BridgeError extends Error {
  readonly code: BridgeErrorCode;
  readonly retryable: boolean;
  readonly cause?: unknown;
  readonly externalUrl?: string;

  constructor(code: BridgeErrorCode, message: string, options: BridgeErrorOptions = {}) {
    super(message);
    this.name = "BridgeError";
    this.code = code;
    this.retryable =
      options.retryable
      ?? (code !== "aborted" && code !== "unsupported-provider" && code !== "invalid-attachment");
    this.cause = options.cause;
    this.externalUrl = options.externalUrl;
  }
}

export interface SerializedBridgeError {
  code: BridgeErrorCode;
  message: string;
  retryable: boolean;
  externalUrl?: string;
}

export function isBridgeErrorCode(value: unknown): value is BridgeErrorCode {
  return typeof value === "string" && VALID_ERROR_CODES.has(value);
}

export function isAbortError(error: unknown): boolean {
  if (error instanceof BridgeError && error.code === "aborted") return true;
  if (error instanceof DOMException && error.name === "AbortError") return true;
  if (error instanceof Error && error.name === "AbortError") return true;
  return false;
}

export function toBridgeError(error: unknown, fallbackMessage = "请求失败"): BridgeError {
  if (error instanceof BridgeError) return error;
  if (isAbortError(error)) return new BridgeError("aborted", "请求已取消", { retryable: false, cause: error });
  if (error instanceof Error) {
    return new BridgeError("api-unavailable", error.message || fallbackMessage, { retryable: true, cause: error });
  }
  return new BridgeError("api-unavailable", fallbackMessage, { retryable: true, cause: error });
}

export function serializeBridgeError(error: unknown, fallbackMessage = "请求失败"): SerializedBridgeError {
  const bridgeError = toBridgeError(error, fallbackMessage);
  return {
    code: bridgeError.code,
    message: bridgeError.message,
    retryable: bridgeError.retryable,
    ...(bridgeError.externalUrl ? { externalUrl: bridgeError.externalUrl } : {}),
  };
}

export function deserializeBridgeError(value: SerializedBridgeError): BridgeError {
  const code = isBridgeErrorCode(value.code) ? value.code : "api-unavailable";
  return new BridgeError(code, value.message || "请求失败", {
    retryable: value.retryable === true,
    ...(typeof value.externalUrl === "string" ? { externalUrl: value.externalUrl } : {}),
  });
}
