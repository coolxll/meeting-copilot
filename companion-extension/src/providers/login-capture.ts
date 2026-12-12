import { BridgeError } from "../protocol/errors";
import { PROVIDER_LABELS, type CopilotProviderId } from "../protocol/types";
import { abortableDelay, throwIfAborted, withAbort } from "./abort";
import { prepareChatGptWebConversation, streamChatGptWebRpc } from "./chatgpt-rpc";
import { streamDeepSeekWebRpc, testDeepSeekWebConnection } from "./deepseek-rpc";
import { getOrFetchGeminiContext, streamGeminiWebRpc } from "./gemini-rpc";
import { streamKimiWebRpc, testKimiWebConnection } from "./kimi-rpc";
import type { BridgeStorage } from "./storage";
import type {
  ProviderRunOptions,
  ProviderSpec,
  ProviderStreamResult,
  StoredProviderCredential,
} from "./types";

export const PROVIDER_SPECS: Record<CopilotProviderId, ProviderSpec> = {
  "chatgpt-web": {
    id: "chatgpt-web",
    label: PROVIDER_LABELS["chatgpt-web"],
    origin: "https://chatgpt.com",
    allowedOrigins: ["https://chatgpt.com"],
    loginUrl: "https://chatgpt.com/",
    permissionOrigins: ["https://chatgpt.com/*"],
  },
  "gemini-web": {
    id: "gemini-web",
    label: PROVIDER_LABELS["gemini-web"],
    origin: "https://gemini.google.com",
    allowedOrigins: ["https://gemini.google.com"],
    loginUrl: "https://gemini.google.com/",
    permissionOrigins: ["https://gemini.google.com/*", "https://content-push.googleapis.com/*"],
  },
  "deepseek-web": {
    id: "deepseek-web",
    label: PROVIDER_LABELS["deepseek-web"],
    origin: "https://chat.deepseek.com",
    allowedOrigins: ["https://chat.deepseek.com"],
    loginUrl: "https://chat.deepseek.com/",
    permissionOrigins: ["https://chat.deepseek.com/*"],
  },
  "kimi-web": {
    id: "kimi-web",
    label: PROVIDER_LABELS["kimi-web"],
    origin: "https://www.kimi.com",
    allowedOrigins: ["https://www.kimi.com", "https://kimi.moonshot.cn"],
    loginUrl: "https://www.kimi.com/",
    permissionOrigins: ["https://www.kimi.com/*", "https://kimi.moonshot.cn/*"],
  },
};

export function getProviderSpec(providerId: CopilotProviderId): ProviderSpec {
  return PROVIDER_SPECS[providerId];
}

export function isMissingTabError(error: unknown): boolean {
  const message = error instanceof Error ? error.message : String(error);
  return /(?:no tab with id|could not find tab with id)/i.test(message);
}

export async function hasProviderPermissions(providerId: CopilotProviderId): Promise<boolean> {
  if (typeof chrome === "undefined" || !chrome.permissions?.contains) return false;
  const spec = getProviderSpec(providerId);
  return chrome.permissions.contains({ origins: [...spec.permissionOrigins] });
}

/** Must be invoked inside a user gesture handler (popup / options click). */
export async function requestProviderPermissions(providerId: CopilotProviderId): Promise<boolean> {
  if (typeof chrome === "undefined" || !chrome.permissions?.request) return false;
  const spec = getProviderSpec(providerId);
  const alreadyGranted = await chrome.permissions.contains({ origins: [...spec.permissionOrigins] });
  if (alreadyGranted) return true;
  return chrome.permissions.request({ origins: [...spec.permissionOrigins] });
}

type CaptureResult =
  | { status: "ok"; credential: StoredProviderCredential }
  | { status: "logged-out" }
  | { status: "failed"; message: string };

/**
 * Opens or focuses a provider tab, waits for the user to be signed in, and
 * captures minimal session credentials into chrome.storage.local.
 * Raw cookies and secrets are never logged.
 */
export async function captureProviderLogin(
  providerId: CopilotProviderId,
  storage: BridgeStorage,
  timeoutMs = 120_000,
  signal?: AbortSignal,
): Promise<StoredProviderCredential> {
  throwIfAborted(signal);
  const spec = getProviderSpec(providerId);
  const permitted = await hasProviderPermissions(providerId);
  if (!permitted) {
    throw new BridgeError("auth-required", `未授权访问 ${spec.label} 域名，请在插件界面重新点击登录采集`, {
      retryable: true,
    });
  }

  const existingTab = await findProviderTab(spec);
  let created = false;
  let tab: chrome.tabs.Tab | undefined;
  if (typeof existingTab?.id === "number") {
    try {
      tab = await chrome.tabs.update(existingTab.id, { active: true });
    } catch (error) {
      if (!isMissingTabError(error)) throw error;
    }
  }
  if (!tab) {
    created = true;
    tab = await chrome.tabs.create({ url: spec.loginUrl, active: true });
  }
  if (typeof tab.id !== "number") {
    throw new BridgeError("auth-required", `无法打开 ${spec.label} 登录页`);
  }

  const tabId = tab.id;
  try {
    await waitForTabReady(tabId, spec.label, signal);
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      throwIfAborted(signal);
      let result: CaptureResult;
      try {
        result = await withAbort(captureInTab(tabId, providerId), signal);
      } catch (error) {
        if (signal?.aborted) throw error;
        if (isMissingTabError(error)) {
          throw new BridgeError("auth-required", `${spec.label} 登录页已关闭，请重新点击登录并保持页面打开`, {
            cause: error,
            retryable: true,
          });
        }
        result = { status: "logged-out" };
      }

      if (result.status === "ok") {
        throwIfAborted(signal);
        await storage.saveCredential(result.credential);
        return result.credential;
      }
      if (result.status === "failed") {
        throw new BridgeError("api-contract", result.message, { retryable: true });
      }
      await abortableDelay(1_000, signal);
    }
    throw new BridgeError("auth-required", `等待 ${spec.label} 登录超时`, { retryable: true });
  } finally {
    if (created) {
      await chrome.tabs.remove(tabId).catch(() => undefined);
    }
  }
}

/**
 * Reads current ChatGPT `oai-did` cookie on-demand to populate `Oai-Device-Id`.
 * Browser `fetch(..., { credentials: "include" })` attaches cookies automatically;
 * manual forbidden Cookie headers are never constructed.
 */
export async function readChatGptRequestContext(): Promise<{ deviceId?: string }> {
  try {
    if (typeof chrome === "undefined" || !chrome.cookies) return {};
    if (typeof chrome.cookies.get === "function") {
      const exact = await chrome.cookies.get({ url: "https://chatgpt.com/", name: "oai-did" });
      if (exact?.value) {
        return { deviceId: exact.value };
      }
    }
    if (typeof chrome.cookies.getAll === "function") {
      const cookies = await chrome.cookies.getAll({ url: "https://chatgpt.com/" });
      const deviceId = cookies.find((cookie) => cookie.name === "oai-did")?.value;
      return {
        ...(deviceId ? { deviceId } : {}),
      };
    }
    return {};
  } catch {
    return {};
  }
}

export async function testProviderConnection(
  providerId: CopilotProviderId,
  storage: BridgeStorage,
  signal: AbortSignal,
): Promise<{ ok: true; message: string }> {
  const spec = getProviderSpec(providerId);
  const permitted = await hasProviderPermissions(providerId);
  if (!permitted) {
    throw new BridgeError("auth-required", `请先点击「登录采集」授予 ${spec.label} 域名访问权限`);
  }

  switch (providerId) {
    case "chatgpt-web": {
      const cred = await storage.getCredential("chatgpt-web");
      if (!cred?.accessToken) {
        throw new BridgeError("auth-required", "ChatGPT Web 尚未登录，请先点击登录采集");
      }
      const reqCtx = await readChatGptRequestContext();
      await prepareChatGptWebConversation({ accessToken: cred.accessToken, ...reqCtx }, signal);
      return { ok: true, message: "ChatGPT Web 登录态有效" };
    }
    case "gemini-web": {
      const cred = await storage.getCredential("gemini-web");
      if (!cred) {
        throw new BridgeError("auth-required", "Gemini Web 尚未登录，请先点击登录采集");
      }
      const authUser = cred.authUser !== undefined && cred.authUser !== null && cred.authUser !== "" ? cred.authUser : "0";
      await getOrFetchGeminiContext(signal, authUser, "auto");
      return { ok: true, message: `Gemini Web 登录态有效（账号 u/${authUser}）` };
    }
    case "deepseek-web": {
      const cred = await storage.getCredential("deepseek-web");
      if (!cred?.userToken) {
        throw new BridgeError("auth-required", "DeepSeek Web 尚未登录，请先点击登录采集");
      }
      await testDeepSeekWebConnection({ userToken: cred.userToken }, signal);
      return { ok: true, message: "DeepSeek Web 登录态有效" };
    }
    case "kimi-web": {
      const cred = await storage.getCredential("kimi-web");
      if (!cred || (!cred.accessToken && !cred.refreshToken)) {
        throw new BridgeError("auth-required", "Kimi Web 尚未登录，请先点击登录采集");
      }
      await testKimiWebConnection(
        { accessToken: cred.accessToken, refreshToken: cred.refreshToken },
        async (refreshed) => {
          await storage.saveCredential({
            providerId: "kimi-web",
            accessToken: refreshed.accessToken,
            refreshToken: refreshed.refreshToken,
            capturedAt: Date.now(),
          });
        },
        signal,
      );
      return { ok: true, message: "Kimi Web 登录态有效" };
    }
  }
}

export async function runProviderStream(
  providerId: CopilotProviderId,
  storage: BridgeStorage,
  prompt: string,
  signal: AbortSignal,
  onSnapshot: (cumulativeText: string) => void,
  options: ProviderRunOptions = {},
): Promise<ProviderStreamResult> {
  const spec = getProviderSpec(providerId);
  if (!(await hasProviderPermissions(providerId))) {
    throw new BridgeError("auth-required", `${spec.label} 尚未授权访问，请在扩展设置页点击登录采集`);
  }

  switch (providerId) {
    case "chatgpt-web": {
      const cred = await storage.getCredential("chatgpt-web");
      if (!cred?.accessToken) {
        throw new BridgeError("auth-required", "ChatGPT Web 未登录，请在扩展设置页点击登录采集");
      }
      const reqCtx = await readChatGptRequestContext();
      return streamChatGptWebRpc(
        prompt,
        { accessToken: cred.accessToken, ...reqCtx },
        signal,
        ({ text }) => onSnapshot(text),
        options,
      );
    }
    case "gemini-web": {
      const cred = await storage.getCredential("gemini-web");
      if (!cred) {
        throw new BridgeError("auth-required", "Gemini Web 未登录，请在扩展设置页点击登录采集");
      }
      const authUser = cred.authUser !== undefined && cred.authUser !== null && cred.authUser !== "" ? cred.authUser : "0";
      return streamGeminiWebRpc(
        prompt,
        signal,
        ({ text }) => onSnapshot(text),
        authUser,
        options,
      );
    }
    case "deepseek-web": {
      const cred = await storage.getCredential("deepseek-web");
      if (!cred?.userToken) {
        throw new BridgeError("auth-required", "DeepSeek Web 未登录，请在扩展设置页点击登录采集");
      }
      return streamDeepSeekWebRpc(
        prompt,
        { userToken: cred.userToken },
        signal,
        ({ text }) => onSnapshot(text),
        options,
      );
    }
    case "kimi-web": {
      const cred = await storage.getCredential("kimi-web");
      if (!cred || (!cred.accessToken && !cred.refreshToken)) {
        throw new BridgeError("auth-required", "Kimi Web 未登录，请在扩展设置页点击登录采集");
      }
      return streamKimiWebRpc(
        prompt,
        { accessToken: cred.accessToken, refreshToken: cred.refreshToken },
        async (refreshed) => {
          await storage.saveCredential({
            providerId: "kimi-web",
            accessToken: refreshed.accessToken,
            refreshToken: refreshed.refreshToken,
            capturedAt: Date.now(),
          });
        },
        signal,
        onSnapshot,
        options,
      );
    }
  }
}

async function findProviderTab(spec: ProviderSpec): Promise<chrome.tabs.Tab | undefined> {
  try {
    const tabs = await chrome.tabs.query({});
    return tabs
      .filter((tab) => typeof tab.id === "number" && isTabForAllowedOrigins(tab.url, spec.allowedOrigins))
      .sort((left, right) => {
        if (left.active !== right.active) return left.active ? -1 : 1;
        return (right.lastAccessed ?? 0) - (left.lastAccessed ?? 0);
      })[0];
  } catch {
    return undefined;
  }
}

function isTabForAllowedOrigins(url: string | undefined, allowedOrigins: readonly string[]): boolean {
  if (!url) return false;
  try {
    return allowedOrigins.includes(new URL(url).origin);
  } catch {
    return false;
  }
}

async function waitForTabReady(tabId: number, label: string, signal?: AbortSignal): Promise<void> {
  for (let attempt = 0; attempt < 60; attempt += 1) {
    throwIfAborted(signal);
    let tab: chrome.tabs.Tab;
    try {
      tab = await chrome.tabs.get(tabId);
    } catch (error) {
      if (isMissingTabError(error)) {
        throw new BridgeError("auth-required", `${label} 登录页已关闭，请重新点击登录并保持页面打开`, {
          cause: error,
          retryable: true,
        });
      }
      throw error;
    }
    if (tab.status === "complete") return;
    await abortableDelay(500, signal);
  }
  throw new BridgeError("api-unavailable", "登录页面加载超时，请稍后重试", { retryable: true });
}

async function captureInTab(tabId: number, providerId: CopilotProviderId): Promise<CaptureResult> {
  const result = await chrome.scripting.executeScript({
    target: { tabId },
    world: "MAIN",
    func: readProviderCredentialInTab,
    args: [providerId],
  });
  return (result[0]?.result as CaptureResult | undefined) || { status: "logged-out" };
}

/**
 * Serialized and executed directly inside the provider page's MAIN world.
 * Must remain 100% self-contained with zero references to outer module symbols.
 */
async function readProviderCredentialInTab(providerId: CopilotProviderId): Promise<CaptureResult> {
  if (providerId === "chatgpt-web") {
    try {
      const response = await fetch("/api/auth/session", {
        credentials: "include",
        headers: { Accept: "application/json" },
      });
      if (response.status === 401 || response.status === 403) return { status: "logged-out" };
      if (!response.ok) return { status: "failed", message: `ChatGPT 会话检查失败（HTTP ${response.status}）` };
      const session = (await response.json()) as { accessToken?: unknown; expires?: unknown };
      if (typeof session.accessToken !== "string" || !session.accessToken) return { status: "logged-out" };
      const expiresAt = typeof session.expires === "string" ? Date.parse(session.expires) : undefined;
      return {
        status: "ok",
        credential: {
          providerId: "chatgpt-web",
          accessToken: session.accessToken,
          capturedAt: Date.now(),
          ...(Number.isFinite(expiresAt) ? { expiresAt } : {}),
        },
      };
    } catch (error) {
      const detail = error instanceof Error && error.message.trim() ? error.message.trim().slice(0, 180) : "网络请求异常";
      return { status: "failed", message: `ChatGPT 会话检查异常：${detail}` };
    }
  }

  if (providerId === "gemini-web") {
    try {
      const pageUrl = new URL(location.href);
      const pagePath = (pageUrl.pathname + pageUrl.search).toLowerCase();
      if (
        pageUrl.origin !== "https://gemini.google.com"
        || pagePath.includes("servicelogin")
        || pagePath.includes("/signin")
        || pagePath.includes("/login")
      ) {
        return { status: "logged-out" };
      }

      const currentAccount =
        /\/u\/(\d+)(?:\/|$)/.exec(pageUrl.pathname)?.[1]
        || (/^\d+$/.test(pageUrl.searchParams.get("authuser") || "") ? pageUrl.searchParams.get("authuser") : undefined)
        || "0";

      const extractToken = (key: string, sourceHtml: string): string | undefined => {
        if (!sourceHtml) return undefined;
        const keyPattern = "(?:[\"']" + key + "[\"']|\\b" + key + "\\b)";
        const sourceVariants = [sourceHtml, sourceHtml.replace(/\\(["'])/g, "$1")];
        const patterns = [
          new RegExp(keyPattern + "\\s*(?::|=)\\s*\"((?:\\\\.|[^\"\\\\])*)\""),
          new RegExp(keyPattern + "\\s*(?::|=)\\s*'((?:\\\\.|[^'\\\\])*)'"),
          new RegExp("\\[\\s*[\"']" + key + "[\"']\\s*,\\s*\"((?:\\\\.|[^\"\\\\])*)\""),
          new RegExp("\\[\\s*[\"']" + key + "[\"']\\s*,\\s*'((?:\\\\.|[^'\\\\])*)'"),
        ];
        for (const variant of sourceVariants) {
          for (const pattern of patterns) {
            const raw = pattern.exec(variant)?.[1];
            if (raw && raw.trim()) return raw.trim();
          }
        }
        return undefined;
      };

      let atValue: string | undefined;
      let blValue: string | undefined;
      let fSid: string | undefined;

      const findGlobalValue = (root: unknown, key: string): string | undefined => {
        const visited = new Set<object>();
        const visit = (value: unknown, depth: number): string | undefined => {
          if (depth > 5 || value === null || typeof value !== "object") return undefined;
          if (visited.has(value)) return undefined;
          visited.add(value);
          const record = value as Record<string, unknown>;
          const direct = record[key];
          if (typeof direct === "string" && direct.trim()) return direct.trim();
          const children = Array.isArray(value) ? value : Object.values(record).slice(0, 200);
          for (const child of children) {
            const found = visit(child, depth + 1);
            if (found) return found;
          }
          return undefined;
        };
        return visit(root, 0);
      };

      const pageWindow = window as unknown as Record<string, unknown>;
      for (const name of ["WIZ_global_data", "__INITIAL_STATE__", "__INITIAL_DATA__", "__NEXT_DATA__"]) {
        try {
          atValue = atValue || findGlobalValue(pageWindow[name], "SNlM0e") || findGlobalValue(pageWindow[name], "thykhd");
          blValue = blValue || findGlobalValue(pageWindow[name], "cfb2h");
          fSid = fSid || findGlobalValue(pageWindow[name], "FdrFJe");
        } catch {
          // Ignore hostile page getters.
        }
      }

      const outerHtml = document.documentElement?.outerHTML || document.documentElement?.innerHTML || "";
      atValue = atValue || extractToken("SNlM0e", outerHtml) || extractToken("thykhd", outerHtml);
      blValue = blValue || extractToken("cfb2h", outerHtml);
      fSid = fSid || extractToken("FdrFJe", outerHtml);

      const authUser =
        /\/u\/(\d+)(?:\/|$)/.exec(pageUrl.pathname)?.[1]
        || /data-index\s*=\s*["'](\d+)["']/.exec(outerHtml)?.[1]
        || currentAccount;

      if (atValue && blValue && fSid) {
        return { status: "ok", credential: { providerId: "gemini-web", authUser, capturedAt: Date.now() } };
      }

      const hasVisibleLoginUi = Boolean(
        document.querySelector("a[href*='ServiceLogin'], a[href*='signin'], button[aria-label*='Sign in'], button[aria-label*='登录']"),
      );
      const hasGeminiComposer = Boolean(
        document.querySelector("rich-textarea, .ql-editor, [contenteditable='true'], .send-button, textarea[aria-label*='prompt' i]"),
      );
      if (hasGeminiComposer && !hasVisibleLoginUi) {
        return { status: "ok", credential: { providerId: "gemini-web", authUser, capturedAt: Date.now() } };
      }

      const accountPrefix = currentAccount !== "0" ? `/u/${currentAccount}` : "";
      const response = await fetch(accountPrefix + "/app", {
        credentials: "include",
        headers: { Accept: "text/html" },
      });
      if (response.status === 401 || response.status === 403) return { status: "logged-out" };
      if (!response.ok) return { status: "failed", message: `Gemini 会话检查失败（HTTP ${response.status}）` };
      const html = await response.text();
      const fetchedAt = extractToken("SNlM0e", html) || extractToken("thykhd", html);
      const fetchedBl = extractToken("cfb2h", html);
      const fetchedSid = extractToken("FdrFJe", html);
      const responseUrl = new URL(response.url || pageUrl.href);
      const fetchedAuthUser =
        /\/u\/(\d+)(?:\/|$)/.exec(responseUrl.pathname)?.[1]
        || /data-index\s*=\s*["'](\d+)["']/.exec(html)?.[1]
        || currentAccount;

      if (fetchedAt && fetchedBl && fetchedSid && responseUrl.origin === "https://gemini.google.com") {
        return { status: "ok", credential: { providerId: "gemini-web", authUser: fetchedAuthUser, capturedAt: Date.now() } };
      }
      const lowerHtml = html.toLowerCase();
      const isLoginPage =
        (lowerHtml.includes("servicelogin") || lowerHtml.includes("identifier"))
        && (lowerHtml.includes("sign in") || lowerHtml.includes("signin") || lowerHtml.includes("登录"));
      if (isLoginPage || responseUrl.origin !== "https://gemini.google.com") return { status: "logged-out" };
      return { status: "failed", message: "Gemini 页面未提供可识别的登录上下文，页面协议可能已变化" };
    } catch (error) {
      const detail = error instanceof Error && error.message.trim() ? error.message.trim().slice(0, 180) : "网络请求异常";
      return { status: "failed", message: `Gemini 会话检查异常：${detail}` };
    }
  }

  if (providerId === "deepseek-web") {
    try {
      const raw = window.localStorage.getItem("userToken");
      if (!raw) return { status: "logged-out" };
      let token: string | undefined;
      try {
        const parsed = JSON.parse(raw) as unknown;
        if (typeof parsed === "string") token = parsed;
        else if (parsed && typeof parsed === "object") {
          const rec = parsed as Record<string, unknown>;
          if (typeof rec.value === "string") token = rec.value;
          else if (typeof rec.token === "string") token = rec.token;
        }
      } catch {
        token = raw;
      }
      if (typeof token === "string" && token.trim()) {
        return {
          status: "ok",
          credential: { providerId: "deepseek-web", userToken: token.trim(), capturedAt: Date.now() },
        };
      }
      return { status: "logged-out" };
    } catch {
      return { status: "logged-out" };
    }
  }

  // kimi-web
  try {
    const accessToken = window.localStorage.getItem("access_token")?.trim() || undefined;
    const refreshToken = window.localStorage.getItem("refresh_token")?.trim() || undefined;
    if (accessToken || refreshToken) {
      return {
        status: "ok",
        credential: {
          providerId: "kimi-web",
          ...(accessToken ? { accessToken } : {}),
          ...(refreshToken ? { refreshToken } : {}),
          capturedAt: Date.now(),
        },
      };
    }
    return { status: "logged-out" };
  } catch {
    return { status: "logged-out" };
  }
}
