import {
  ALL_PROVIDER_IDS,
  DEFAULT_BRIDGE_PORT,
  PROVIDER_LABELS,
  type CopilotProviderId,
  type ProviderStatusInfo,
} from "../protocol/types";
import type {
  StoredCredentialsByProvider,
  StoredProviderCredential,
} from "./types";

const CONFIG_STORAGE_KEY = "mc_bridge_config";
const CREDENTIALS_STORAGE_KEY = "mc_provider_credentials";
const QIANWEN_RECORD_READY_STORAGE_KEY = "mc_qianwen_record_ready";

export interface BridgeConfig {
  port: number;
  pairingToken: string;
}

export interface StorageBackend {
  get(keys: string[]): Promise<Record<string, unknown>>;
  set(items: Record<string, unknown>): Promise<void>;
}

export interface BridgeStorage {
  getBridgeConfig(): Promise<BridgeConfig>;
  saveBridgeConfig(config: BridgeConfig): Promise<BridgeConfig>;
  getCredential<K extends CopilotProviderId>(providerId: K): Promise<StoredCredentialsByProvider[K] | undefined>;
  getAllCredentials(): Promise<StoredCredentialsByProvider>;
  saveCredential(credential: StoredProviderCredential): Promise<void>;
  clearCredential(providerId: CopilotProviderId): Promise<void>;
  getProviderStatuses(): Promise<ProviderStatusInfo[]>;
  getQianwenRecordReady(): Promise<boolean>;
  setQianwenRecordReady(ready: boolean): Promise<void>;
}

export function normalizeBridgePort(port: unknown): number {
  const numeric = typeof port === "number" ? port : Number(port);
  if (!Number.isInteger(numeric) || numeric < 1 || numeric > 65535) {
    return DEFAULT_BRIDGE_PORT;
  }
  return numeric;
}

export function normalizeBridgeConfig(value: unknown): BridgeConfig {
  if (!value || typeof value !== "object") {
    return { port: DEFAULT_BRIDGE_PORT, pairingToken: "" };
  }
  const record = value as Record<string, unknown>;
  return {
    port: normalizeBridgePort(record.port),
    pairingToken: typeof record.pairingToken === "string" ? record.pairingToken.trim() : "",
  };
}

function isCredentialLoggedIn(credential: StoredProviderCredential | undefined): boolean {
  if (!credential) return false;
  switch (credential.providerId) {
    case "chatgpt-web":
      return typeof credential.accessToken === "string" && credential.accessToken.trim().length > 0;
    case "gemini-web":
      return typeof credential.authUser === "string";
    case "deepseek-web":
      return typeof credential.userToken === "string" && credential.userToken.trim().length > 0;
    case "kimi-web":
      return Boolean(
        (typeof credential.accessToken === "string" && credential.accessToken.trim().length > 0)
        || (typeof credential.refreshToken === "string" && credential.refreshToken.trim().length > 0),
      );
  }
}

export function createBridgeStorage(backend: StorageBackend): BridgeStorage {
  return {
    async getBridgeConfig(): Promise<BridgeConfig> {
      const result = await backend.get([CONFIG_STORAGE_KEY]);
      return normalizeBridgeConfig(result[CONFIG_STORAGE_KEY]);
    },

    async saveBridgeConfig(config: BridgeConfig): Promise<BridgeConfig> {
      const normalized = normalizeBridgeConfig(config);
      await backend.set({ [CONFIG_STORAGE_KEY]: normalized });
      return normalized;
    },

    async getAllCredentials(): Promise<StoredCredentialsByProvider> {
      const result = await backend.get([CREDENTIALS_STORAGE_KEY]);
      const raw = result[CREDENTIALS_STORAGE_KEY];
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
      return { ...(raw as StoredCredentialsByProvider) };
    },

    async getCredential<K extends CopilotProviderId>(
      providerId: K,
    ): Promise<StoredCredentialsByProvider[K] | undefined> {
      const all = await this.getAllCredentials();
      return all[providerId];
    },

    async saveCredential(credential: StoredProviderCredential): Promise<void> {
      const all = await this.getAllCredentials();
      const updated: StoredCredentialsByProvider = {
        ...all,
        [credential.providerId]: credential,
      };
      await backend.set({ [CREDENTIALS_STORAGE_KEY]: updated });
    },

    async clearCredential(providerId: CopilotProviderId): Promise<void> {
      const all = await this.getAllCredentials();
      if (!(providerId in all)) return;
      const updated: StoredCredentialsByProvider = { ...all };
      delete updated[providerId];
      await backend.set({ [CREDENTIALS_STORAGE_KEY]: updated });
    },

    async getProviderStatuses(): Promise<ProviderStatusInfo[]> {
      const all = await this.getAllCredentials();
      return ALL_PROVIDER_IDS.map((id) => ({
        id,
        loggedIn: isCredentialLoggedIn(all[id]),
        label: PROVIDER_LABELS[id],
      }));
    },

    async getQianwenRecordReady(): Promise<boolean> {
      const result = await backend.get([QIANWEN_RECORD_READY_STORAGE_KEY]);
      return result[QIANWEN_RECORD_READY_STORAGE_KEY] === true;
    },

    async setQianwenRecordReady(ready: boolean): Promise<void> {
      await backend.set({ [QIANWEN_RECORD_READY_STORAGE_KEY]: Boolean(ready) });
    },
  };
}

export function createChromeBridgeStorage(): BridgeStorage {
  const backend: StorageBackend = {
    async get(keys: string[]): Promise<Record<string, unknown>> {
      if (typeof chrome === "undefined" || !chrome.storage?.local) return {};
      return (await chrome.storage.local.get(keys)) as Record<string, unknown>;
    },
    async set(items: Record<string, unknown>): Promise<void> {
      if (typeof chrome === "undefined" || !chrome.storage?.local) return;
      await chrome.storage.local.set(items);
    },
  };
  return createBridgeStorage(backend);
}

export function createMemoryBridgeStorage(
  initialConfig?: Partial<BridgeConfig>,
  initialCredentials?: StoredCredentialsByProvider,
  initialQianwenRecordReady = false,
): BridgeStorage {
  const store = new Map<string, unknown>();
  if (initialConfig) {
    store.set(CONFIG_STORAGE_KEY, normalizeBridgeConfig(initialConfig));
  }
  if (initialCredentials) {
    store.set(CREDENTIALS_STORAGE_KEY, { ...initialCredentials });
  }
  if (initialQianwenRecordReady) {
    store.set(QIANWEN_RECORD_READY_STORAGE_KEY, true);
  }
  return createBridgeStorage({
    async get(keys: string[]): Promise<Record<string, unknown>> {
      const result: Record<string, unknown> = {};
      for (const key of keys) {
        if (store.has(key)) result[key] = store.get(key);
      }
      return result;
    },
    async set(items: Record<string, unknown>): Promise<void> {
      for (const [key, value] of Object.entries(items)) {
        store.set(key, value);
      }
    },
  });
}
