import { defineConfig } from "wxt";

export default defineConfig({
  outDir: "dist",
  modules: ["@wxt-dev/module-react"],
  manifest: {
    name: "Meeting Copilot Bridge",
    description: "Standalone Chrome Companion Bridge for Meeting Copilot (ChatGPT Web / Gemini Web / DeepSeek Web / Kimi Web)",
    version: "0.1.0",
    permissions: ["storage", "scripting", "cookies", "alarms"],
    content_security_policy: {
      extension_pages: "script-src 'self' 'wasm-unsafe-eval'; object-src 'self'",
    },
    host_permissions: [
      "https://www.qianwen.com/*",
      "https://ai-note.qianwen.com/*",
      "https://workspace-res.qianwen.com/*",
      "https://sec.qianwen.com/*",
      "https://aide.qianwen.com/*",
      "https://chat2.qianwen.com/*",
    ],
    optional_host_permissions: [
      "https://chatgpt.com/*",
      "https://gemini.google.com/*",
      "https://content-push.googleapis.com/*",
      "https://chat.deepseek.com/*",
      "https://www.kimi.com/*",
      "https://kimi.moonshot.cn/*",
    ],
    action: {
      default_title: "Meeting Copilot Bridge",
    },
  },
});
