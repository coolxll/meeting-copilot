import { CopilotRequestDispatcher } from "../src/bridge/dispatcher";
import {
  isRuntimeRequestMessage,
  type ProviderTestResult,
  type QianwenRecordCheckResult,
  type RuntimeRequestMessage,
  type RuntimeResponse,
  type UiStatePayload,
} from "../src/bridge/runtime-messages";
import { LocalWsBridgeClient, type BridgeStatusSnapshot } from "../src/bridge/ws-bridge";
import { BridgeError, serializeBridgeError } from "../src/protocol/errors";
import type { CopilotProviderId } from "../src/protocol/types";
import {
  captureProviderLogin,
  runProviderStream,
  testProviderConnection,
} from "../src/providers/login-capture";
import {
  QIANWEN_AUTH_COOKIE_NAME,
  QIANWEN_HELPER_TAB_IDLE_ALARM,
  createChromeQianwenRecordRuntime,
} from "../src/providers/qianwen-record";
import { createChromeBridgeStorage } from "../src/providers/storage";

const WATCHDOG_ALARM_NAME = "mc-bridge-watchdog";

export default defineBackground(() => {
  const storage = createChromeBridgeStorage();
  const qianwenRuntime = createChromeQianwenRecordRuntime({ storage });
  const activeLogins = new Map<CopilotProviderId, AbortController>();

  let bridge!: LocalWsBridgeClient;

  const dispatcher = new CopilotRequestDispatcher({
    send: (message) => {
      bridge.send(message);
    },
    executeProvider: ({ provider, prompt, cursor, file, thinkingEffort, signal, onSnapshot }) =>
      runProviderStream(provider, storage, prompt, signal, onSnapshot, { cursor, file, thinkingEffort }),
  });

  bridge = new LocalWsBridgeClient({
    storage,
    dispatcher,
    onStatusChange: updateBadge,
    getExtraProviderStatuses: async () => [await qianwenRuntime.getBridgeProviderStatus()],
    handleQianwenRpc: async (request, signal) => {
      try {
        const result = await qianwenRuntime.handleRpcRequest(request, signal);
        if (!(await storage.getQianwenRecordReady())) {
          await storage.setQianwenRecordReady(true);
          void bridge.pushProviderStatus();
        }
        return result;
      } catch (error) {
        if (error instanceof BridgeError && error.code === "auth-required") {
          if (await storage.getQianwenRecordReady()) {
            await storage.setQianwenRecordReady(false);
            void bridge.pushProviderStatus();
          }
        }
        throw error;
      }
    },
  });

  const ensureWatchdogAlarm = () => {
    if (!chrome.alarms?.create) return;
    try {
      chrome.alarms.create(WATCHDOG_ALARM_NAME, { periodInMinutes: 0.5 });
    } catch {
      // Fallback for older Chrome builds requiring >= 1 minute alarm periods.
      try {
        chrome.alarms.create(WATCHDOG_ALARM_NAME, { periodInMinutes: 1 });
      } catch {
        // Ignore if alarms API is unavailable.
      }
    }
  };

  ensureWatchdogAlarm();
  void bridge.start();

  chrome.alarms?.onAlarm.addListener((alarm) => {
    if (alarm.name === WATCHDOG_ALARM_NAME) {
      void bridge.ensureConnected();
    } else if (alarm.name === QIANWEN_HELPER_TAB_IDLE_ALARM) {
      void qianwenRuntime.closeIdleHelperTabIfExpired?.();
    }
  });

  chrome.runtime?.onInstalled.addListener(() => {
    ensureWatchdogAlarm();
    void bridge.ensureConnected();
  });

  chrome.runtime?.onStartup.addListener(() => {
    ensureWatchdogAlarm();
    void bridge.ensureConnected();
  });

  chrome.cookies?.onChanged?.addListener((changeInfo) => {
    const cookie = changeInfo.cookie;
    if (cookie.name === QIANWEN_AUTH_COOKIE_NAME && cookie.domain.includes("qianwen.com")) {
      const loggedIn = !changeInfo.removed && Boolean(cookie.value?.trim());
      void storage
        .setQianwenRecordReady(loggedIn)
        .then(() => bridge.pushProviderStatus())
        .catch(() => undefined);
    }
  });

  chrome.runtime?.onMessage.addListener((message, _sender, sendResponse) => {
    if (!isRuntimeRequestMessage(message)) return undefined;
    void handleRuntimeMessage(message)
      .then((response) => safeSendResponse(sendResponse, response))
      .catch((error) =>
        safeSendResponse(sendResponse, {
          ok: false,
          error: serializeBridgeError(error, "操作失败"),
        }),
      );
    return true;
  });

  async function buildUiState(): Promise<UiStatePayload> {
    const [config, providers, qianwenRecord] = await Promise.all([
      storage.getBridgeConfig(),
      storage.getProviderStatuses(),
      qianwenRuntime.getUiStatus(),
    ]);
    const extensionId =
      typeof chrome !== "undefined" && typeof chrome.runtime?.id === "string" && chrome.runtime.id
        ? chrome.runtime.id
        : undefined;
    return {
      bridge: bridge.getStatus(),
      config,
      providers,
      qianwenRecord,
      ...(extensionId ? { extensionId } : {}),
    };
  }

  async function handleRuntimeMessage(
    message: RuntimeRequestMessage,
  ): Promise<RuntimeResponse<UiStatePayload | ProviderTestResult | QianwenRecordCheckResult>> {
    switch (message.type) {
      case "mc:get_state":
        return { ok: true, data: await buildUiState() };

      case "mc:save_config":
        await bridge.updateConfigAndReconnect({
          port: message.port,
          pairingToken: message.pairingToken,
        });
        return { ok: true, data: await buildUiState() };

      case "mc:reconnect":
        await bridge.reconnectNow();
        return { ok: true, data: await buildUiState() };

      case "mc:login_provider": {
        activeLogins.get(message.provider)?.abort();
        const controller = new AbortController();
        activeLogins.set(message.provider, controller);
        try {
          await captureProviderLogin(message.provider, storage, 120_000, controller.signal);
          await bridge.pushProviderStatus();
          return { ok: true, data: await buildUiState() };
        } finally {
          if (activeLogins.get(message.provider) === controller) {
            activeLogins.delete(message.provider);
          }
        }
      }

      case "mc:test_provider": {
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(new DOMException("Timeout", "AbortError")), 20_000);
        try {
          const result = await testProviderConnection(message.provider, storage, controller.signal);
          return { ok: true, data: { provider: message.provider, message: result.message } };
        } finally {
          clearTimeout(timeout);
        }
      }

      case "mc:clear_provider":
        await storage.clearCredential(message.provider);
        await bridge.pushProviderStatus();
        return { ok: true, data: await buildUiState() };

      case "mc:open_qianwen_space":
        await qianwenRuntime.openSpaceTab();
        return { ok: true, data: await buildUiState() };

      case "mc:check_qianwen_record": {
        const checked = await qianwenRuntime.checkStatus();
        await bridge.pushProviderStatus();
        const state = await buildUiState();
        return {
          ok: true,
          data: {
            state: {
              ...state,
              qianwenRecord: checked.status,
            },
            message: checked.message,
          },
        };
      }
    }
  }
});

function updateBadge(status: BridgeStatusSnapshot): void {
  if (typeof chrome === "undefined" || !chrome.action?.setBadgeText) return;
  try {
    if (status.state === "connected") {
      void Promise.resolve(chrome.action.setBadgeText({ text: "ON" })).catch(() => undefined);
      void Promise.resolve(chrome.action.setBadgeBackgroundColor({ color: "#16a34a" })).catch(() => undefined);
    } else if (status.state === "auth_failed") {
      void Promise.resolve(chrome.action.setBadgeText({ text: "!" })).catch(() => undefined);
      void Promise.resolve(chrome.action.setBadgeBackgroundColor({ color: "#dc2626" })).catch(() => undefined);
    } else {
      void Promise.resolve(chrome.action.setBadgeText({ text: "" })).catch(() => undefined);
    }
  } catch {
    // Ignore badge updates if action API is unavailable.
  }
}

function safeSendResponse(sendResponse: (response?: unknown) => void, payload: unknown): void {
  try {
    sendResponse(payload);
  } catch {
    // Popup or options tab may have closed while an async login flow ran.
  }
}
