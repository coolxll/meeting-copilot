import { useCallback, useEffect, useRef, useState } from "react";
import type {
  ProviderTestResult,
  QianwenRecordCheckResult,
  RuntimeRequestMessage,
  RuntimeResponse,
  UiStatePayload,
} from "../bridge/runtime-messages";
import type { BridgeConnectionState } from "../bridge/ws-bridge";
import {
  DEFAULT_BRIDGE_PORT,
  QIANWEN_RECORD_LABEL,
  type CopilotProviderId,
} from "../protocol/types";
import { requestProviderPermissions } from "../providers/login-capture";
import "./styles.css";

interface ProviderFeedback {
  kind: "success" | "error" | "info";
  text: string;
}

export function getRuntimeExtensionId(): string {
  try {
    if (typeof chrome !== "undefined" && typeof chrome.runtime?.id === "string") {
      return chrome.runtime.id.trim();
    }
  } catch {
    // Safely degrade when chrome.runtime is unavailable (e.g. unit tests).
  }
  return "";
}

async function copyTextToClipboard(text: string): Promise<boolean> {
  if (!text) return false;
  try {
    if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {
    // Fall through to execCommand fallback below.
  }
  try {
    if (typeof document !== "undefined" && document.body) {
      const textarea = document.createElement("textarea");
      textarea.value = text;
      textarea.setAttribute("readonly", "");
      textarea.style.position = "fixed";
      textarea.style.opacity = "0";
      document.body.appendChild(textarea);
      textarea.select();
      const copied = document.execCommand("copy");
      document.body.removeChild(textarea);
      return copied;
    }
  } catch {
    // Ignore fallback copy failure.
  }
  return false;
}

async function sendRuntimeMessage<T = UiStatePayload>(
  message: RuntimeRequestMessage,
): Promise<RuntimeResponse<T>> {
  if (typeof chrome === "undefined" || !chrome.runtime?.sendMessage) {
    throw new Error("当前运行环境不支持扩展通信");
  }
  return (await chrome.runtime.sendMessage(message)) as RuntimeResponse<T>;
}

function statusMeta(state: BridgeConnectionState, hasToken: boolean, appVersion?: string): {
  label: string;
  tone: "connected" | "waiting" | "error";
} {
  switch (state) {
    case "connected":
      return {
        label: appVersion ? `已连接 v${appVersion}` : "已连接",
        tone: "connected",
      };
    case "connecting":
    case "authenticating":
      return { label: "连接中...", tone: "waiting" };
    case "auth_failed":
      return { label: "鉴权失败", tone: "error" };
    case "disconnected":
      return {
        label: hasToken ? "等待 MeetingCopilot.app" : "未配置 Token",
        tone: "waiting",
      };
  }
}

export function BridgePanel({ mode }: { mode: "popup" | "options" }) {
  const [state, setState] = useState<UiStatePayload | null>(null);
  const [portInput, setPortInput] = useState<string>(String(DEFAULT_BRIDGE_PORT));
  const [tokenInput, setTokenInput] = useState<string>("");
  const [showToken, setShowToken] = useState<boolean>(false);
  const [configDirty, setConfigDirty] = useState<boolean>(false);
  const [saving, setSaving] = useState<boolean>(false);
  const [copiedExtId, setCopiedExtId] = useState<boolean>(false);
  const [banner, setBanner] = useState<ProviderFeedback | null>(null);
  const [busyProvider, setBusyProvider] = useState<Record<string, "login" | "test" | "clear" | undefined>>({});
  const [providerFeedback, setProviderFeedback] = useState<Record<string, ProviderFeedback | undefined>>({});
  const [qianwenBusy, setQianwenBusy] = useState<"open" | "check" | null>(null);
  const [qianwenFeedback, setQianwenFeedback] = useState<ProviderFeedback | null>(null);
  const copyResetTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  const extensionId = getRuntimeExtensionId() || state?.extensionId || "";

  useEffect(() => {
    return () => {
      if (copyResetTimerRef.current !== null) {
        clearTimeout(copyResetTimerRef.current);
      }
    };
  }, []);

  const refreshState = useCallback(async (syncInputs: boolean) => {
    try {
      const response = await sendRuntimeMessage<UiStatePayload>({ type: "mc:get_state" });
      if (response?.ok) {
        setState(response.data);
        if (syncInputs) {
          setPortInput(String(response.data.config.port));
          setTokenInput(response.data.config.pairingToken);
          setConfigDirty(false);
        }
      }
    } catch {
      // Service worker may still be waking up.
    }
  }, []);

  useEffect(() => {
    void refreshState(true);
    const interval = setInterval(() => {
      void refreshState(false);
    }, 2_000);
    return () => clearInterval(interval);
  }, [refreshState]);

  const handleSaveConfig = async () => {
    const parsedPort = Number(portInput);
    if (!Number.isInteger(parsedPort) || parsedPort < 1 || parsedPort > 65535) {
      setBanner({ kind: "error", text: "端口必须是 1-65535 之间的整数" });
      return;
    }
    setSaving(true);
    setBanner(null);
    try {
      const response = await sendRuntimeMessage<UiStatePayload>({
        type: "mc:save_config",
        port: parsedPort,
        pairingToken: tokenInput.trim(),
      });
      if (response.ok) {
        setState(response.data);
        setPortInput(String(response.data.config.port));
        setTokenInput(response.data.config.pairingToken);
        setConfigDirty(false);
        setBanner({ kind: "success", text: "已保存配置并触发重连" });
      } else {
        setBanner({ kind: "error", text: response.error.message });
      }
    } catch (error) {
      setBanner({ kind: "error", text: error instanceof Error ? error.message : "保存失败" });
    } finally {
      setSaving(false);
    }
  };

  const handleCopyExtensionId = async () => {
    if (!extensionId) return;
    const copied = await copyTextToClipboard(extensionId);
    if (copied) {
      setCopiedExtId(true);
      if (copyResetTimerRef.current !== null) {
        clearTimeout(copyResetTimerRef.current);
      }
      copyResetTimerRef.current = setTimeout(() => {
        copyResetTimerRef.current = null;
        setCopiedExtId(false);
      }, 1_800);
      setBanner({
        kind: "success",
        text: "已复制扩展 ID，请粘贴到 MeetingCopilot.app 设置 → 已配对扩展 ID",
      });
    } else {
      setBanner({ kind: "error", text: "复制扩展 ID 失败，请手动选中复制" });
    }
  };

  const handleReconnect = async () => {
    setSaving(true);
    setBanner(null);
    try {
      const response = await sendRuntimeMessage<UiStatePayload>({ type: "mc:reconnect" });
      if (response.ok) {
        setState(response.data);
        setBanner({ kind: "info", text: "正在尝试连接本地 MeetingCopilot.app..." });
      } else {
        setBanner({ kind: "error", text: response.error.message });
      }
    } catch (error) {
      setBanner({ kind: "error", text: error instanceof Error ? error.message : "重连失败" });
    } finally {
      setSaving(false);
    }
  };

  const handleLoginCapture = async (providerId: CopilotProviderId) => {
    setBusyProvider((prev) => ({ ...prev, [providerId]: "login" }));
    setProviderFeedback((prev) => ({
      ...prev,
      [providerId]: { kind: "info", text: "正在请求域名权限并打开登录页..." },
    }));
    try {
      // Request optional host permission inside user gesture before delegating to background.
      const granted = await requestProviderPermissions(providerId);
      if (!granted) {
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "error", text: "未授予域名权限，无法采集登录态" },
        }));
        return;
      }
      const response = await sendRuntimeMessage<UiStatePayload>({
        type: "mc:login_provider",
        provider: providerId,
      });
      if (response.ok) {
        setState(response.data);
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "success", text: "登录态采集成功" },
        }));
      } else {
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "error", text: response.error.message },
        }));
      }
    } catch (error) {
      setProviderFeedback((prev) => ({
        ...prev,
        [providerId]: { kind: "error", text: error instanceof Error ? error.message : "登录采集失败" },
      }));
    } finally {
      setBusyProvider((prev) => ({ ...prev, [providerId]: undefined }));
    }
  };

  const handleTestProvider = async (providerId: CopilotProviderId) => {
    setBusyProvider((prev) => ({ ...prev, [providerId]: "test" }));
    setProviderFeedback((prev) => ({
      ...prev,
      [providerId]: { kind: "info", text: "正在检测登录态..." },
    }));
    try {
      const response = await sendRuntimeMessage<ProviderTestResult>({
        type: "mc:test_provider",
        provider: providerId,
      });
      if (response.ok) {
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "success", text: response.data.message },
        }));
      } else {
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "error", text: response.error.message },
        }));
      }
    } catch (error) {
      setProviderFeedback((prev) => ({
        ...prev,
        [providerId]: { kind: "error", text: error instanceof Error ? error.message : "检测失败" },
      }));
    } finally {
      setBusyProvider((prev) => ({ ...prev, [providerId]: undefined }));
    }
  };

  const handleClearProvider = async (providerId: CopilotProviderId) => {
    setBusyProvider((prev) => ({ ...prev, [providerId]: "clear" }));
    try {
      const response = await sendRuntimeMessage<UiStatePayload>({
        type: "mc:clear_provider",
        provider: providerId,
      });
      if (response.ok) {
        setState(response.data);
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "info", text: "已清除本地会话凭据" },
        }));
      } else {
        setProviderFeedback((prev) => ({
          ...prev,
          [providerId]: { kind: "error", text: response.error.message },
        }));
      }
    } catch (error) {
      setProviderFeedback((prev) => ({
        ...prev,
        [providerId]: { kind: "error", text: error instanceof Error ? error.message : "清除失败" },
      }));
    } finally {
      setBusyProvider((prev) => ({ ...prev, [providerId]: undefined }));
    }
  };

  const handleOpenQianwenSpace = async () => {
    setQianwenBusy("open");
    setQianwenFeedback({ kind: "info", text: "正在打开千问空间页以初始化登录态与 Baxia 盐池..." });
    try {
      const response = await sendRuntimeMessage<UiStatePayload>({ type: "mc:open_qianwen_space" });
      if (response.ok) {
        setState(response.data);
        setQianwenFeedback({
          kind: "info",
          text: "已打开千问空间页，完成登录后请点击「检测状态」。",
        });
      } else {
        setQianwenFeedback({ kind: "error", text: response.error.message });
      }
    } catch (error) {
      setQianwenFeedback({
        kind: "error",
        text: error instanceof Error ? error.message : "打开千问空间页失败",
      });
    } finally {
      setQianwenBusy(null);
    }
  };

  const handleCheckQianwenRecord = async () => {
    setQianwenBusy("check");
    setQianwenFeedback({ kind: "info", text: "正在检测千问登录态与 Baxia 签名盐池..." });
    try {
      const response = await sendRuntimeMessage<QianwenRecordCheckResult>({ type: "mc:check_qianwen_record" });
      if (response.ok) {
        setState(response.data.state);
        setQianwenFeedback({
          kind: response.data.state.qianwenRecord.loggedIn ? "success" : "error",
          text: response.data.message,
        });
      } else {
        setQianwenFeedback({ kind: "error", text: response.error.message });
      }
    } catch (error) {
      setQianwenFeedback({
        kind: "error",
        text: error instanceof Error ? error.message : "检测千问录音状态失败",
      });
    } finally {
      setQianwenBusy(null);
    }
  };

  const pill = state
    ? statusMeta(state.bridge.state, state.bridge.hasToken, state.bridge.appVersion)
    : { label: "初始化中...", tone: "waiting" as const };

  return (
    <div className={`mc-shell mc-shell--${mode}`}>
      <header className="mc-header">
        <div>
          <h1 className="mc-title">Meeting Copilot Bridge</h1>
          <p className="mc-subtitle">本地回环桥接 · ws://127.0.0.1:{state?.config.port ?? DEFAULT_BRIDGE_PORT}/ws</p>
        </div>
        <span className={`mc-pill mc-pill--${pill.tone}`}>
          <span className="mc-pill-dot" />
          {pill.label}
        </span>
      </header>

      {state?.bridge.lastError && state.bridge.state === "auth_failed" && (
        <div className="mc-alert mc-alert--error">
          鉴权失败：{state.bridge.lastError}（请核对 MeetingCopilot.app 设置中的配对 Token）
        </div>
      )}

      {state?.bridge.lastError && state.bridge.state !== "auth_failed" && state.bridge.state !== "connected" && (
        <div className={`mc-alert ${state.bridge.hasToken ? "mc-alert--warn" : "mc-alert--info"}`}>
          {state.bridge.lastError}
        </div>
      )}

      {banner && <div className={`mc-alert mc-alert--${banner.kind}`}>{banner.text}</div>}

      <section className="mc-card">
        <div className="mc-card-head">
          <h2>本地桥接配对</h2>
          {mode === "popup" && (
            <button
              type="button"
              className="mc-link-btn"
              onClick={() => {
                if (typeof chrome !== "undefined") {
                  chrome.runtime?.openOptionsPage?.();
                }
              }}
            >
              独立设置页 ↗
            </button>
          )}
        </div>

        <div className="mc-form-grid">
          <label className="mc-field mc-field--port">
            <span>端口</span>
            <input
              type="number"
              min={1}
              max={65535}
              value={portInput}
              onChange={(e) => {
                setPortInput(e.target.value);
                setConfigDirty(true);
              }}
            />
          </label>

          <label className="mc-field mc-field--token">
            <span>配对 Token</span>
            <div className="mc-token-wrap">
              <input
                type={showToken ? "text" : "password"}
                placeholder="粘贴 MeetingCopilot.app 配对 Token"
                value={tokenInput}
                onChange={(e) => {
                  setTokenInput(e.target.value);
                  setConfigDirty(true);
                }}
              />
              <button
                type="button"
                className="mc-btn mc-btn--ghost mc-btn--xs"
                onClick={() => setShowToken((prev) => !prev)}
              >
                {showToken ? "隐藏" : "显示"}
              </button>
            </div>
          </label>
        </div>

        <div className="mc-field mc-field--ext-id">
          <span>当前扩展 ID</span>
          <div className="mc-token-wrap">
            <input
              type="text"
              className="mc-input--mono"
              readOnly
              value={extensionId}
              placeholder="当前环境未检测到扩展 ID"
              aria-label="当前扩展 ID"
              onFocus={(e) => e.currentTarget.select()}
            />
            <button
              type="button"
              className="mc-btn mc-btn--secondary mc-btn--xs"
              disabled={!extensionId}
              onClick={() => void handleCopyExtensionId()}
            >
              {copiedExtId ? "已复制" : "复制扩展 ID"}
            </button>
          </div>
          <p className="mc-field-hint">
            请将此扩展 ID 粘贴到 MeetingCopilot.app 设置 → 已配对扩展 ID（需与配对 Token 一并配置）。
          </p>
        </div>

        <div className="mc-actions">
          <button
            type="button"
            className="mc-btn mc-btn--primary"
            disabled={saving}
            onClick={() => void handleSaveConfig()}
          >
            {saving ? "保存中..." : configDirty ? "保存并重连*" : "保存并重连"}
          </button>
          <button
            type="button"
            className="mc-btn mc-btn--secondary"
            disabled={saving}
            onClick={() => void handleReconnect()}
          >
            立即重连
          </button>
        </div>
      </section>

      <section className="mc-card">
        <div className="mc-card-head">
          <h2>网页模型登录态</h2>
          <span className="mc-hint">仅复用于后台 RPC · 不抓取答案 DOM</span>
        </div>

        <div className="mc-provider-list">
          {(state?.providers ?? []).map((provider) => {
            const busy = busyProvider[provider.id];
            const feedback = providerFeedback[provider.id];
            return (
              <div key={provider.id} className="mc-provider-row">
                <div className="mc-provider-top">
                  <div className="mc-provider-info">
                    <span className="mc-provider-name">{provider.label}</span>
                    <span className={`mc-badge ${provider.loggedIn ? "mc-badge--ok" : "mc-badge--idle"}`}>
                      {provider.loggedIn ? "已采集" : "未登录"}
                    </span>
                  </div>
                  <div className="mc-provider-btns">
                    <button
                      type="button"
                      className="mc-btn mc-btn--primary mc-btn--sm"
                      disabled={Boolean(busy)}
                      onClick={() => void handleLoginCapture(provider.id)}
                    >
                      {busy === "login" ? "采集中..." : "登录采集"}
                    </button>
                    <button
                      type="button"
                      className="mc-btn mc-btn--secondary mc-btn--sm"
                      disabled={Boolean(busy) || !provider.loggedIn}
                      onClick={() => void handleTestProvider(provider.id)}
                    >
                      {busy === "test" ? "检测中..." : "测试"}
                    </button>
                    <button
                      type="button"
                      className="mc-btn mc-btn--ghost mc-btn--sm"
                      disabled={Boolean(busy) || !provider.loggedIn}
                      onClick={() => void handleClearProvider(provider.id)}
                    >
                      清除
                    </button>
                  </div>
                </div>
                {feedback && (
                  <p className={`mc-feedback mc-feedback--${feedback.kind}`}>{feedback.text}</p>
                )}
              </div>
            );
          })}
        </div>
      </section>

      <section className="mc-card">
        <div className="mc-card-head">
          <h2>云上实时转写（千问听悟）</h2>
          <span className="mc-hint">仅控制面开票/精转 · 不打开 /record</span>
        </div>

        <div className="mc-provider-row">
          <div className="mc-provider-top">
            <div className="mc-provider-info">
              <span className="mc-provider-name">
                {state?.qianwenRecord?.label ?? QIANWEN_RECORD_LABEL}
              </span>
              <span
                className={`mc-badge ${state?.qianwenRecord?.loggedIn ? "mc-badge--ok" : "mc-badge--idle"}`}
              >
                {state?.qianwenRecord?.loggedIn ? "已登录" : "未登录"}
              </span>
            </div>
            <div className="mc-provider-btns">
              <button
                type="button"
                className="mc-btn mc-btn--primary mc-btn--sm"
                disabled={qianwenBusy !== null}
                onClick={() => void handleOpenQianwenSpace()}
              >
                {qianwenBusy === "open" ? "打开中..." : "打开千问空间登录"}
              </button>
              <button
                type="button"
                className="mc-btn mc-btn--secondary mc-btn--sm"
                disabled={qianwenBusy !== null}
                onClick={() => void handleCheckQianwenRecord()}
              >
                {qianwenBusy === "check" ? "检测中..." : "检测状态"}
              </button>
            </div>
          </div>
          {qianwenFeedback && (
            <p className={`mc-feedback mc-feedback--${qianwenFeedback.kind}`}>{qianwenFeedback.text}</p>
          )}
        </div>
      </section>
    </div>
  );
}
