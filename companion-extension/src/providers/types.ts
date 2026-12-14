import type { CopilotProviderId, ThinkingEffort, ThreadCursor } from "../protocol/types";

export interface ProviderFilePayload {
  name: string;
  mimeType: string;
  size: number;
  data: Uint8Array;
}

export interface ProviderStreamResult {
  fullText: string;
  externalUrl?: string;
  cursor: ThreadCursor;
}

export interface ProviderRunOptions {
  cursor?: ThreadCursor;
  file?: ProviderFilePayload;
  thinkingEffort?: ThinkingEffort;
}

export interface ChatGptStoredCredential {
  providerId: "chatgpt-web";
  accessToken: string;
  capturedAt: number;
  expiresAt?: number;
}

export interface GeminiStoredCredential {
  providerId: "gemini-web";
  authUser: string;
  capturedAt: number;
}

export interface DeepSeekStoredCredential {
  providerId: "deepseek-web";
  userToken: string;
  capturedAt: number;
}

export interface KimiStoredCredential {
  providerId: "kimi-web";
  accessToken?: string;
  refreshToken?: string;
  capturedAt: number;
}

export type StoredProviderCredential =
  | ChatGptStoredCredential
  | GeminiStoredCredential
  | DeepSeekStoredCredential
  | KimiStoredCredential;

export type StoredCredentialsByProvider = {
  "chatgpt-web"?: ChatGptStoredCredential;
  "gemini-web"?: GeminiStoredCredential;
  "deepseek-web"?: DeepSeekStoredCredential;
  "kimi-web"?: KimiStoredCredential;
};

export interface ProviderSpec {
  id: CopilotProviderId;
  label: string;
  origin: string;
  allowedOrigins: readonly string[];
  loginUrl: string;
  permissionOrigins: readonly string[];
}
