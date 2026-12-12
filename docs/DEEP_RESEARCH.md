# Meeting Copilot 竞品与交互方案 Deep Research 报告

- **日期**：2026-12-11
- **调研范围**：GitHub 开源面试助手与隐身浮窗、开源/标杆 AI 会议副驾驶、零额外 API 成本复用网页/桌面订阅制 Chatbot 桥接方案、以及 macOS 14.2–26 原生音频/隐身/自动检测实测边界。
- **调研目的**：聚焦**产品设计、交互形态与真实踩坑边界**，为下一阶段 `/grill-me` 的核心产品决策提供实证依据。

---

## 一、执行摘要：最改写产品判断的 6 个硬核发现

1. **「上下文供给中枢（Context Hub）」比内置弱模型更具护城河，且能做到 $0 额外 API 成本复用强模型**
   - 千万**不要**在悬浮窗内嵌 `WKWebView` 跑 ChatGPT / Claude / Gemini Web：Google OAuth 直接拦截 `WKWebView`（`403 disallowed_useragent`），`ASWebAuthenticationSession` 与 `WKWebView` Cookie 隔离无法回传，Cloudflare Turnstile 死循环，Passkey 也频繁失败。
   - 也**绝对不要**抓包/伪造 OAuth Token 代理（Anthropic 在 2025–2026 对第三方 OAuth Proxy 大规模返回 `403` 甚至封号）。
   - **真正跑通的 3 层零成本桥接架构**（参考已验证的 `kimi-copilot-remake` Web-Session RPC 架构设计）：
     - **Tier 1（兜底通用）**：智能**增量剪贴板**（维护 `since_last_send` 游标，首条发背景、后续只发增量逐字稿 + 预设指令）；
     - **Tier 2（官方零成本 Agent 拉取）**：本地 `stdio` + `127.0.0.1` HTTP **MCP Server**，原生无缝接入 **Claude Desktop（`.mcpb`）**、**Claude Code**、**Codex CLI（直接复用 ChatGPT Plus/Pro 订阅！）**、**Gemini CLI（免费/AI Pro 额度）** 与 **`agy`**；
     - **Tier 3（复用现有 `kimi-copilot-remake` Web-Session RPC 桥接，最强王牌！）**：你已经在 `kimi-copilot-remake` 中跑通了 **ChatGPT Web（SSE/WS + 文件上传）、Gemini Web（StreamGenerate + 文件上传）、DeepSeek Web（PoW+SSE）、Kimi Web（文件上传+SSE）** 的扩展后台 Web RPC 引擎（**完全不抓 DOM、无 `WKWebView` 登录/Turnstile 坑、返回原生继续对话链接 `externalUrl`**）。只需在扩展后台加一条本地桥接通道（`ws://127.0.0.1` 或 Chrome Native Messaging），SwiftUI 隐身悬浮窗即可**零 API 成本、零切窗、零 DOM 脆弱性**地并发请求多家网页大模型并直接把流式结果回显进悬浮窗！
2. **`NSWindow.sharingType = .none` 在 macOS 15.4+ 全屏共享下并非 100% 隐身**
   - Apple 已于 2025 年 7 月官方确认（Forums #792152）：`ScreenCaptureKit` 走硬件合成帧缓冲，**会穿透 `.none`**。
   - 实测结论：**Zoom（v6.16+）、腾讯会议（默认高清高帧率）、Teams** 在**共享整个屏幕**时都可能露出悬浮窗；**飞书**实测仍隐藏；而**共享单个应用窗口**在所有客户端下均 100% 隐藏。
   - **子窗口泄漏陷阱**（Natively / Pluely 实踩）：macOS 原生 `NSMenu` 下拉框、系统 Tooltip、右键菜单、`NSOpenPanel` 文件选择器会新建独立窗口，**不会继承 `.none`**！悬浮窗内一切交互组件必须全部在 SwiftUI 画布内自绘。
3. **系统音频采集应优先 macOS 14.2+ `Core Audio Process Tap`，保留 `ScreenCaptureKit` 作蓝牙兜底**
   - `AudioHardwareCreateProcessTap` 仅需 **“仅录制系统音频”** 权限，彻底免去录屏权限弹窗、Sequoia 每月二次打扰和 DRM 黑屏，还支持按 App 排除（如过滤网易云/Spotify）。
   - **唯一硬伤**：蓝牙耳机切换双向 HFP/SCO 通话模式时，Process Tap 偶发静默掉帧（`noErr` 全零数据）；因此最佳实践是 **Process Tap 默认 + 5–8 秒零电平看门狗 + 蓝牙场景自动/手动回退 `ScreenCaptureKit`**。
4. **纯 Swift 原生技术栈已被开源界用惨痛教训验证**
   - **Anarlog 2.0（原 Hyprnote，10.1k★）** 从 Tauri/WebView 重写为原生 GPU UI 后，冷启动从 **4,405 ms 骤降至 249 ms**，静息内存从 **985 MiB 骤降至 52.2 MiB**。
   - 纯 Swift 竞品（OpenOats / Ghostbar / Stealth）安装包仅 **~5 MB**、录制期内存低至 **~20–60 MB**；而 Electron 系（Natively / Cheating Daddy / Cluely）动辄 150–300 MB 且风扇起飞。
5. **会中交互的黄金法则：被动拉取（Pull-Only）+ 防文字墙 + 眼神不漂移**
   - 几乎所有高留存产品都放弃了默认自动弹出长文回答（会造成“死盯提词器眼神”与打断节奏）。
   - 实证最有效的组合：**刘海/摄像头正下方收起态 Pill**（眼神零偏离）→ **固定尺寸展开态**（流式输出不抖动）→ **`Latest` 单卡优先 / `All` 切换**（Pluely）→ **口语开场 1 句 + 3 条极短抓手**（Meetingly AI，禁止“你可以这样说…”等废话）+ **被动建议芯片**（静默提取刚被问的问题与陌生术语，点一下才出答案）。
6. **对抗“纪要坟场”：会中微书签（Granola-lite）+ Obsidian 折叠单文件 + 智能停录提醒**
   - 会议助手 1 周后被弃用的头号原因：录了一堆没人再看的万字总结、或忘开/忘关录出 4 小时静音僵尸文件。
   - **高留存解法**：会中 1 键打时间戳微书签（`⌥B` 记 3 个词，大幅提升 AI 总结信噪比）、Obsidian 顶部放带时间戳引用的结论/待办 + 底部用折叠 Callout 收纳逐字稿（`> [!quote]- 完整逐字稿`）、以及麦克风释放/静音 3–5 分钟后的温和停录提醒。

---

## 二、GitHub 开源竞品与标杆产品全景矩阵（2024–2026）

### A. 面试助手与隐身浮窗阵营

| 项目 | 仓库 / 链接 | Stars / 许可 | 技术栈 | 核心亮点与值得借鉴的 UX | 典型痛点 / 避坑点 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Natively** | [Natively-AI-assistant/natively-cluely-ai-assistant](https://github.com/Natively-AI-assistant/natively-cluely-ai-assistant) | ~3.5k · 个人使用许可 | Electron + Rust ABI + 本地 ONNX/CoreML | Liquid Glass HUD、**Visual Answers（实时画架构图/流程图）**、Chrome 伴侣插件（`⌘Y` 抓当前页 DOM）、手机镜像 2.0、拦截子窗口防泄漏、自定义 5 个快捷按钮、输出长度控制 | Electron 体积与内存重；30+ 功能堆砌过重；非 OSI 开源 |
| **Pluely** | [iamsrikanthnani/pluely](https://github.com/iamsrikanthnani/pluely) · [docs](https://docs.pluely.com) | ~2.8k · 历史 GPL-3 / v1 闭源 | Tauri v2 + Rust + `tauri-nspanel` | **行业最佳浮窗 UX 范本**：`Latest` vs `All` 视图、5 档预设尺寸、PiP 紧凑模式、所有菜单/Tooltip 在画布内自绘、4 档自动触发 + 3 档停顿节奏、**原生支持调用本地 CLI（Claude Code / Codex / Gemini CLI）** | 持续双轨 Listen 模式耗电偏高；部分基础体验被付费墙锁死 |
| **Cheating Daddy** | [sohzm/cheating-daddy](https://github.com/sohzm/cheating-daddy) | ~5.7k · GPL-3.0 | Electron + `SystemAudioDump` | 开源实时面试副驾驶鼻祖；`⌘M` **点击穿透**、`⌘[`/`⌘]` 翻页切换历史回答（免滚屏）、`⌘⇧E` 一键紧急擦除 | 默认连续推送视频音频流耗电大、闲聊误触发多 |
| **OpenCluely V2** | [TechyCSR/OpenCluely](https://github.com/TechyCSR/OpenCluely) | ~1.3k · MIT | Tauri v2 + Rust + Svelte 5（V1 支持 Mac） | **解释与无注释代码左右分栏**、**本地 OS OCR 优先（毫秒级零成本）+ Vision 兜底**、区域截屏、首次启动“隐身自检向导”、Panic Clear 一键清空隐藏 | V2 仅限 Windows（设计模式可直接迁入 SwiftUI） |
| **Meetingly AI** | [iskandaryv/meetingly-ai](https://github.com/iskandaryv/meetingly-ai) | ~701 · Apache-2.0 | Tauri v2 + Rust + `transcribe.cpp`（macOS 14.6+ Core Audio Tap） | **反“文字墙”格式巅峰**（1 句加粗口语开场 + 3 条抓手，严禁元教练废话）、侧栏**1 键被动建议问题芯片**（刚问的问题/刚出现的缩写/下一步追问）、坦诚披露隐身边界 | 本地双阶段模型吃 1.1–1.2 GB 内存 |
| **Free-Cluely / Interview Coder** | [Prat011/free-cluely](https://github.com/Prat011/free-cluely) / [ibttf/interview-coder](https://github.com/ibttf/interview-coder) | ~1.7k / ~4.4k | Electron | 纯手动拉取、`⌘H` 连续队列截多张题图 → `⌘↵` 统一求解、`⌘方向键` 微调位置贴近摄像头 | 仅面向做题，缺实时音频与会议流；Cluely 商业版 2025 年泄露 8.3 万用户云端数据引发信任危机 |
| **Ghostbar & Stealth** | [rbc33/Ghostbar](https://github.com/rbc33/Ghostbar) · [vortechron/stealth](https://github.com/vortechron/stealth) | ~113 / ~6 · MIT | **纯 Swift / SwiftUI / AppKit**（~5 MB） | 证明纯 Swift 极轻体积与零 Electron 开销；Stealth 总结了 TCC 证书固定、`⌥Space` 三模式（Reply/Recap/Follow-up）与 `⌥H` 瞬隐等一手 Swift 避坑经验 | 功能偏个人极简原型 |
| **Pickle Glass** | `pickle-com/glass`（现已 404 下架） | 历史 ~7.4k · GPL-3.0 | Electron + Rust AEC | 奠定“**刘海下方毛玻璃横条 Pill** + 向下展开 Listen/Ask”美学范式 | Issue #138 经典反面教材：`Listen` 与 `Ask` 上下文割裂（Split-Brain）；毛玻璃对比度低易视觉疲劳 |

### B. AI 会议副驾驶与本地优先笔记阵营

| 项目 | 仓库 / 链接 | Stars / 许可 | 技术栈 | 核心亮点与值得借鉴的 UX | 典型痛点 / 避坑点 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Granola** | [granola.ai](https://www.granola.ai) | 商业标杆 | 原生 macOS 壳 + 云端 | **公认最佳会议 UX**：无 Bot 接入、默认隐藏逐字稿只留边缘微动效音频条、**黑字（人记重点）+ 灰字（AI 扩写）混合笔记**、“What did I miss?” 一键速览、可切换 Recipes 模板 | 2026 年加密本地缓存 + 导出收费引发极客用户大迁徙（反向证明开放本地 Markdown 的护城河） |
| **Anarlog** *(原 Hyprnote)* | [fastrepl/anarlog](https://github.com/fastrepl/anarlog) | **10.1k** · MIT (Open-Core) | **Rust + GPUI**（v2 弃用 Tauri）+ SQLite + DTLN-aec | 冷启动 249ms / 内存 52 MiB；**AI 自由度滑块（严格按我笔记扩写 vs 自由总结）**；内置“离线演示录音”便于首次演练权限；原生 `stdio` MCP + 自带 `SKILL.md` | 仍偏重会后笔记整理，非隐身实时浮窗形态 |
| **Meetily** *(原 meeting-minutes)* | [Zackriya-Solutions/meetily](https://github.com/Zackriya-Solutions/meetily) | **33.4k** · MIT + Pro | Rust + Tauri + Next.js | 开源星标最高；**点击改名全局替换说话人**、会后支持换更强模型重新转写/重总结、`summary.completed` Webhook 与 MCP | Tauri WebView 体积与内存仍高于纯原生 |
| **Yogurt** *(2026 新星)* | [FrigadeHQ/yogurt](https://github.com/FrigadeHQ/yogurt) | **4.6k** · MIT | Electron + Whisper/Parakeet/Apple SpeechAnalyzer | **快慢双层转写**（极速草稿 → 精修定稿）、区分自动开始与手动笔记的**智能停录提醒**、只读默认 + 写入显式授权的 MCP 安全模型 | Electron 内存基线偏高 |
| **OpenOats** | [yazinsai/OpenOats](https://github.com/yazinsai/OpenOats) | 活跃 Swift 标杆 · MIT | **纯 Swift 原生**（~19 MB RSS） | **macOS 原生工程天花板**：Core Audio 进程级双向检测（ADR 0005，彻底杜绝语音输入法误触发）、**跨轨时间+文本相似度去回声**（ADR 0002）、macOS 15.7.x Process Tap 重试修复 | 偏会议记录器，无多端网页 Chatbot 群发桥接 |
| **Screenpipe** | [screenpipe/screenpipe](https://github.com/screenpipe/screenpipe) | **22.7k** · Source-Available | Rust + ScreenCaptureKit + Accessibility/OCR | 24/7 全量记忆管道 + Agent Pipes / MCP 生态 | 官方自认常驻占用 5–20% CPU 与 0.5–3 GB 内存，违背轻量原则 |
| **Vexa** | [Vexa-ai/vexa](https://github.com/Vexa-ai/vexa) | 3.1k · Apache-2.0 | Docker Bot + Git Markdown | **复利式“LLM Wiki”**：不只存按时间线排列的死文档，会后向人提议更新 `People/`、`Projects/`、`Decisions/` 实体 Wiki | 依赖入房 Bot，社交摩擦大 |
| **Scriberr / MeetingBar** | [Scriberr](https://github.com/rishikanthc/Scriberr) (3.2k★) / [MeetingBar](https://github.com/leits/MeetingBar) (5.4k★, Swift 6) | MIT / GPL | Go+React / Swift 6 | Scriberr 的**点击句子即定位播放音频**校验体验极佳；MeetingBar 的 EventKit 菜单栏倒计时 + 入会触发 AppleScript 值得对接 | 各自为单点工具 |

---

## 三、专题一：零额外 API 成本的「Context Hub」与网页 Chatbot 交互桥接

> 对应你的核心洞察：*模型质量决定上限（北森等内置弱模型体验差）；理想形态是把实时逐字稿作为上下文同时供给多个强模型/Agent，且优先复用已有订阅制网页产品控成本，但跨窗交互是最大难点。*

### 1. 五种零额外 API 成本桥接方案横向对比

| 桥接方案 | 零 API 成本 | 多 Chatbot 同时群发 | 同线程增量喂料（不重开对话） | 不抢焦点 / 隐身浮窗内直出 | 稳定性与维护成本 | 账号/风控风险 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **方案 1A（自有王牌）：复用 `kimi-copilot-remake` Web-Session RPC 后台桥接** | ✅ 复用 ChatGPT/Gemini/DeepSeek/Kimi 网页订阅 | **✅ 极佳**（后台并发多路流式 RPC） | **✅ 极易扩展**（现状单轮 `conversation_id: null`，补传会话游标即可多轮同线程；且自带大文件上传适合会后长全文！） | **✅ 满分**（直接流式回显进 SwiftUI `NSPanel`，零切窗、零 DOM 解析，并附 `externalUrl` 一键跳原网页续聊） | 中–高（协议偶有漂移，但你已有完整诊断体系与 `AppError` 分类；不含 Claude） | 低–中（借用用户真实 Chrome 会话，切忌用此方式碰 Claude 官方严格反代理） |
| **方案 1B：轻量 Chrome/Arc DOM 注入伴侣插件（`ws://127.0.0.1`）** | ✅ 复用任意网页订阅（含 Claude Web） | **✅ 极佳**（1 键广播至 N 个已打开标签页） | **✅ 完美**（绑定已有会议 Tab，只发增量） | 🟡 写入不抢焦点；但看回复需看浏览器或额外抓 DOM | 中（仅写注入每站只需 2 个语义选择器；抓回复回显较脆弱） | 低–中（人手触发填框风险低） |
| **方案 2：官方桌面端/CLI + 本地 MCP（`stdio`/HTTP）** | ✅ 复用 Claude Pro/Max、ChatGPT Plus（Codex CLI）、Gemini CLI、`agy` | 🟡 良好（CLI 可并行编排；GUI 需分别点） | **✅ 完美**（MCP 内置会话游标 `cursor`） | **✅ 极佳**（本地 IPC；调用本地 CLI 亦可直出隐身浮窗） | **✅ 极高**（官方协议，Claude 支持 `.mcpb` 一键装） | **✅ 零风险**（官方支持） |
| **方案 3：智能增量剪贴板 + 热键 recipes（+ 可选 `CGEvent` 自动粘贴）** | ✅ 任意网页/桌面端 | ❌ 弱（串行切换粘贴会闪窗） | **✅ 支持**（维护 `since_last_copy` 水位线） | 🟡 仅复制零切窗；自动粘贴会短暂抢焦点 | **✅ 极高**（零 DOM/协议依赖，永不失效） | **✅ 零风险** |
| **方案 4：URL 参数预填（`?q=...`）** | ✅ | ❌ | **❌ 致命伤**（每次必开新对话 + URL 长度上限 + Gemini/DeepSeek/Kimi 不支持） | ❌ 会拉起浏览器抢焦点 | 低 | ✅ 零风险 |
| **方案 5：悬浮窗内嵌 `WKWebView`** | ✅ | ✅ | ✅ | 表面隐身，**但登录与风控全线崩坏** | **❌ 极低**（Google 403、Cookie 隔离、Turnstile 死循环、Passkey 失败） | 低–中 |

### 1.5 与本地现有 `kimi-copilot-remake` 的精准对比与复用路径
审阅 `kimi-copilot-remake/docs/ARCHITECTURE.md` 与 `src/integrations/web-session/background.ts` 的设计后，发现它与 Meeting Copilot 的需求高度互补，且比纯 DOM 注入高出一个维度：
- **已现成可用的能力**：
  1. 完整跑通 `chatgpt-web`（SSE + WebSocket）、`gemini-web`（StreamGenerate）、`deepseek-web`（PoW + SSE）、`kimi-web` 四家网页会话协议 + `openai-compatible` 兜底；
  2. 已内置 **大文件上传**（`uploadChatGptWebFile` / `uploadGeminiWebFile` / Kimi 上传），天然契合**会后将 2–3 万字完整逐字稿零成本喂给网页大模型生成 Obsidian 终稿纪要**；
  3. 每次完成自动返回原生站点续聊链接（`chatgpt.com/c/...`、`gemini.google.com/app/...`、`chat.deepseek.com/a/chat/s/...`），方便会中快看、会后一键跳转网页深挖。
- **接入 Meeting Copilot 仅需补齐的 2 个增量点**：
  1. **跨进程本地通道**：在 `kimi-copilot-remake` 扩展后台增加一个轻量本地桥（`ws://127.0.0.1` + 配对 Token，或 Chrome Native Messaging），或抽出公共包供极轻伴侣扩展共用；
  2. **同线程多轮续聊（可选）**：参考 `chatgpt-rpc.ts` 的原型实现（每次固定新建对话 `conversation_id: null`），会中快问快答（滑动 3 分钟窗口）甚至**零改动即可用**；若希望 1–2 小时整场会议在同一个网页对话线程里持续增量喂料，只需把 `conversation_id` / `parent_message_id`（ChatGPT）、`conversationId/responseId/choiceId`（Gemini）、`session_id/parent_message_id`（DeepSeek）作为会话游标传回即可。
- **最佳互补组合**：`kimi-copilot-remake` Web-Session RPC 负责 **ChatGPT / Gemini / DeepSeek / Kimi** 并发流式直出隐身浮窗 + 会后长文上传总结；**本地 MCP** 负责 **Claude Desktop / Claude Code / Codex CLI / Gemini CLI / `agy`**（完美补齐 Claude 生态且零风控）；**智能增量剪贴板**作为任意网页的 100% 兜底。

### 2. 各大主流订阅产品的 2025–2026 接入真相（避坑清单）

- **Claude Desktop（macOS）**：**目前最丝滑的官方零 API 通道**。Pro/Max 订阅原生支持本地 `stdio` MCP 及 `.mcpb` 一键安装包，完全不需要 API Key；但属于 **Pull（拉取）模式**（你问它，它调 `get_live_transcript`）。
- **ChatGPT Desktop / Web（macOS）**：**存在两道硬限制**——(1) 官方 *Work with Apps*（`⌥Space`）采用**硬编码 Bundle ID 白名单**（仅限 Xcode/VS Code/Cursor/Terminal/Notes/Notion 等），自定义 SwiftUI App 无法通过辅助功能接入；(2) ChatGPT 网页/桌面端的 Custom MCP Connector **强制要求公网 HTTPS**，不直连本地 `stdio`。
- **OpenAI 订阅的隐藏王牌 —— `Codex CLI`**：使用 `codex login` 直接复用 **ChatGPT Plus / Pro 订阅额度（$0 API 费）**，且原生支持本地 `stdio` MCP！加上 `Claude Code`（Claude Pro/Max）、`Gemini CLI`（Google 免费 1000 次/天或 AI Pro）与 `agy`，**四大阵营的 CLI / Agent 均可零 API 成本直连本地 MCP**（甚至可借鉴 Pluely，让 Meeting Copilot 悬浮窗直接以子进程调用本地订阅 CLI，把最强模型结果流式回显进隐身悬浮窗！）。
- **网页端（ChatGPT Web / Claude Web / Gemini Web / DeepSeek / Kimi）**：当你需要用网页版完整功能（联网搜索、Canvas、Deep Research、模型切换、并排对比多模型）时，**Chrome/Arc 伴侣插件（`ws://127.0.0.1` + MV3 20 秒心跳保活）** 是唯一能做到“**同线程增量注入 + 多标签页并发群发 + 不抢焦点**”的解法。
  - *关键技术细节*：ChatGPT/Claude 使用 ProseMirror 富文本编辑器，直接改 `.innerHTML` 无效，必须用 `execCommand('insertText')` / 合成 `InputEvent`；只要坚持 **“写注入（Push）为主”**，每个站点只需维护「输入框 + 发送按钮」2 个语义锚点（JSON 热更新），维护成本非常低。

### 3. 推荐的「增量喂料（Delta Sync）」交互心智模型
在 1–2 小时会议中复用同一个 ChatGPT / Claude 对话线程，绝不能每次都把 1 万字全文重粘一遍：
- **第 0 轮（开场初始化 Bootstrap）**：1 键发送 `[会议角色/背景 + 简历/JD/议程 + 输出格式约束（如：1句口语开场+3条要点）]`；
- **第 N 轮（会中增量 Delta + 预设指令）**：按快捷键只推送 **`[上次发送后的新增逐字稿 14:12–14:16] + [指令：针对对方刚提的问题给 3 点回答思路]`**，并推进水位线游标（同时也支持“发送最近 3 分钟滑动窗口”用于临时切去新聊天窗）。

---

## 四、专题二：悬浮窗交互、隐身实测边界与会中防分心

### 1. 悬浮窗防认知过载的 4 个实证原则
1. **默认形态 —— 顶部中心极简 Pill（而非大块滚动字墙）**：贴紧 MacBook 刘海/摄像头正下方，仅展示录音时长、双轨电平微条、队列状态与快捷触发钮；展开时固定面板尺寸（防流式输出导致窗口上下跳动）。
2. **`Latest` 优先 vs `All` 切换（Pluely）**：会中默认只置顶当前问题 + 最新 1 条精炼回答，配 `⌘[`/`⌘]` 翻查上一条，避免在长对话流里迷失。
3. **口语优先的反文字墙模板（Meetingly AI）**：面试/实时插话模式下强制 **1 句加粗自然开场白 + 3 条极短关键词抓手**（严禁“你可以从以下几个方面回答…”的废话）；遇到代码/架构图支持单独分栏或折叠。
4. **统一上下文总线（避开 Pickle Glass #138 分裂坑）**：无论双轨语音、会中微书签（`⌥B`）还是按需截屏 OCR，必须写入**同一条滚动会话时间线**，发往任意 Chatbot / Agent 都不丢上下文。

### 2. 屏幕共享隐身（`NSWindow.sharingType = .none`）实测矩阵（macOS 15.4+ / 26）

| 会议客户端 | 共享整个屏幕（Full Display） | 共享单个应用窗口（Single Window） | 实测说明与建议 |
| :--- | :---: | :---: | :--- |
| **Zoom（macOS 原生 v6.16+）** | ❌ **默认会露出** | ✅ 隐藏 | 需用户手动开 *高级 → 带窗口过滤的高级捕获*，且 macOS 15.4+ 仍非 100% 可靠 |
| **腾讯会议** | ❌ **默认高清/高帧率会露出** | ✅ 隐藏 | 仅降级 720p/15fps 走旧路径时消失（Electron #48258 实测复现） |
| **Microsoft Teams（原生）** | ❌ **不稳定 / 易露出** | ✅ 隐藏 | Sequoia+ 迁移至 ScreenCaptureKit 后经常绕过 `.none` |
| **Chrome 内 Google Meet / Zoom** | 🟡 视版本退化中 | ✅ 隐藏（标签页/单窗） | Chromium 迁移 SCK 中，勿依赖全屏绝对隐身 |
| **飞书 / Lark** | ✅ **隐藏**（2026-07 实测） | ✅ 隐藏 | 仍受限于未来客户端升级 SCK |
| **钉钉** | 🟡 视为尽力隐藏 | ✅ 隐藏 | 建议统一以单窗共享为准 |

**产品级应对策略**：
- 设置页诚实标注 **“防共享捕获（尽力隐藏 / Best-Effort）”** + 首次启动提供 **10 秒隐身自检向导** + 浮窗内给出一行提示（*“共享单个应用窗口而非整个屏幕，可在全部会议软件中 100% 隐藏”*）。
- 窗口必须使用 **`NSPanel`（`.nonactivatingPanel` + `.canJoinAllSpaces` + `.fullScreenAuxiliary` + `.stationary` + `.ignoresCycle`）**，确保点击不切走顶部菜单栏、不触发网页 `blur`、不被 Mission Control / 台前调度打散；且**所有下拉菜单与 Tooltip 在 SwiftUI 内部自绘**，配全局瞬隐老板键（`⌥H` / `⌘\`）。

---

## 五、专题三：直接决定体验的 macOS 原生硬约束

1. **双轨系统音频：`Core Audio Process Tap` 主力 + `ScreenCaptureKit` 蓝牙兜底**
   - Process Tap 规避录屏权限恐惧与 DRM 黑屏，但须内建：Sequoia 两段式权限页精确引导（底部 **“仅录制系统音频”** 列表）、macOS 15.7.x 建 Tap 竞态重试、设备热插拔（AirPods 进出）重建、以及 **5–8 秒零电平静默看门狗**（自动提示权限未开或蓝牙 HFP 一键切 `ScreenCaptureKit`）。
   - **铁律**：非录制期严禁持有 Process Tap（否则会导致菜单栏紫点常亮，且破坏 AirPods 在 Mac/iPhone 间的自动切换）。
2. **外放回声串轨（不使用耳机时）**
   - **避坑**：不要用 `AVAudioEngine.setVoiceProcessingEnabled(true)`（拿不到第三方会议 App 的参考信号，还会强行把 AirPods 降质到 HFP 并引发多声道崩溃）。
   - **优雅方案**：自动检测输出设备——耳机直通关闭回声处理保证人声清澈；检测到 MacBook 外放时自动开启 **Echo Guard**（优先采用 OpenOats ADR 0002 的**跨轨时间+文本相似度去重**，零音频失真、免疫时钟漂移；按需叠加轻量远端参考 AEC）。
3. **自动检测会议 vs “平时 0 MB 常驻”的取舍**
   - 若严格 0 MB 退出，无法监听系统音频事件；可通过 **1 键冷启开录**（URL Scheme `meetingcopilot://start` + Raycast / Spotlight / MeetingBar AppleScript 联动，纯 Swift 冷启 <300ms）把启动阻力降到 1 秒，并在**录制运行期间**开启 **麦克风释放/双轨静音智能停录提醒**（彻底杜绝 4 小时僵尸录音）。
   - 如未来需要真正的“入会弹窗提醒”，可做成**可选开关的极轻菜单栏哨兵（~15–20 MB，0% 闲时 CPU）**，采用 OpenOats ADR 0005 的 **进程级双向音频检测（`IsRunningInput && IsRunningOutput` 持续 ≥5 秒）**，彻底免疫 F5 Relay 等单向语音输入法的误触发。

---

## 六、进入 `/grill-me` 的「核心产品决策清单」（10 道关键拍板题）

> 以下全部为**产品与交互层面决策**，不涉及底层代码琐事。你可以在下一轮用 `/grill-me` 逐一拍板，每一项的结论都会直接锁定最终架构与 MVP 边界。

| # | 决策主题 | 核心选项（待你拍板） | 关键权衡与调研参考 |
| :-: | :--- | :--- | :--- |
| **1** | **产品核心定位主轴** | **A.** 优先打造「**实时 Context Hub**」（专注极简录字 + 极滑喂料给外部 ChatGPT/Claude/Gemini/Agent）<br>**B.** 「Context Hub + 内置轻量 LLM 快捷卡片」双轨并行（内置负责 2 秒救急，外部负责深度分析） | 选 A 零 API 成本且极克制；选 B 在不方便切浏览器/全屏面试时也能在隐身浮窗内秒出要点（甚至可后台复用本地 `Codex/Claude/Gemini CLI` 实现 $0 API 费！） |
| **2** | **网页 Chatbot 桥接方案（重中之重）** | **A.** v1 先做「**智能增量剪贴板 + 本地 MCP**（Claude Desktop / Codex CLI / Gemini CLI / `agy`）」<br>**B.** 复用你已有的 **`kimi-copilot-remake` Web-Session RPC 引擎**（通过 `ws://127.0.0.1` 桥接，零 API 成本并发调 ChatGPT/Gemini/DeepSeek/Kimi 且直出隐身浮窗 + 大文件上传总结）<br>**C.** 做轻量 **DOM 注入伴侣插件**，把增量逐字稿填入浏览器里已打开的网页 Tab（含 Claude Web） | 方案 B 直接复用你已跑通的现成资产，**不抓 DOM 又能流式回显进 SwiftUI 隐身浮窗**，且会后自带文件上传总结；与方案 A（本地 MCP 覆盖 Claude/`agy`）组合几乎无短板！需拍板：是否直接复用/扩展 `kimi-copilot-remake`，以及是否需要把单轮 RPC 升级为**同线程多轮续聊**？ |
| **3** | **AI 回复的阅读位置** | **A.** 直接在 **SwiftUI 隐身悬浮窗内流式阅读**（由 `kimi-copilot-remake` Web-Session 桥接 / 本地订阅 CLI / 可选 API 供流，并附 `externalUrl` 1 键跳原网页续聊）<br>**B.** 只把上下文喂给浏览器 / Claude Desktop，在**外部窗口**阅读回复 | 有了 `kimi-copilot-remake` 的后台 RPC 能力，方案 A 不再需要脆弱的 DOM 抓取就能实现“单屏隐身直看 + 多模型切换/并排对比”，体验大幅领先！ |
| **4** | **悬浮窗默认展开形态** | **A.** 录制中默认收为**刘海下方极简 Pill**，点击或快捷键展开逐字稿/控制卡（防分心）<br>**B.** 默认展开**紧凑浮窗**，实时滚动最新几行双轨逐字稿 + 快捷喂料按钮 | Granola/Pickle Glass 实证 A 眼神最自然；若你习惯边开会边扫一眼刚说漏的词，B 的“3–5 行紧凑实时流 + 一键折叠”更顺手 |
| **5** | **触发辅助的交互机制** | **A.** **纯手动拉取**（热键/快捷按钮，零打扰）<br>**B.** **手动 + 被动建议芯片**（静默列出刚被问的问题/陌生缩写，点一下才喂给模型）<br>**C.** 增加可选的 **自动触发回答** | 调研一致表明 A/B 体验远胜 C；B 在技术和业务生词多的跨团队会议中特别好用 |
| **6** | **是否纳入「屏幕/视觉上下文」** | **A.** P0/P1 专注**纯双轨音频**（会议+口头面试）<br>**B.** 加入**按需区域截屏 + macOS 本地免费 OCR（Apple Vision <100ms）**，一键把屏幕代码/PPT/白板文字随逐字稿一起喂给 Chatbot | 对编码面试、系统设计图、PPT 评审价值极大，且 Apple Vision 本地 OCR 零额外成本零延迟 |
| **7** | **场景 Profile 与输出模板** | **A.** 轻量预设按钮（通用问答/找坑/速览/待办）<br>**B.** 显式切换 **场景模式**（技术评审 / 候选人面试 / 面试官评估 / 1v1），自动切换前置上下文（简历/JD/代码库）与话术风格（如面试“1句口语+3抓手”） | 北森等产品难用的一大原因就是“不分场景套通用大段官话”；明确场景 Profile 收益很高 |
| **8** | **会中微书签（Granola-lite）** | **A.** 保持绝对零打字，不做输入<br>**B.** 加一个 **1 键微书签（`⌥B`）**：无字即打时间戳红旗，或随手敲 3 个词锚定重点 | 几乎零 UI 负担，却能极大提升会中喂料聚焦度和会后纪要准确度 |
| **9** | **启停防遗忘 vs 0 MB 常驻** | **A.** 严格 **0 MB 平时零常驻**（靠 Raycast/Spotlight/MeetingBar URL Scheme 一键冷启开录 + 会中静音停录提醒）<br>**B.** 额外提供可开关的 **极轻菜单栏自动检测哨兵（~15–20 MB）**，识别到会议双向语音时弹窗问是否开录 | A 最纯粹且与你现有习惯一致；B 解决“忘了点开始”的痛点（用进程级双向检测防 F5 Relay 误报） |
| **10** | **Obsidian 知识沉淀深度** | **A.** 止步于**单场归档**（单文件：顶部结构化纪要 + 底部折叠逐字稿 + Frontmatter）<br>**B.** 增加会后 **Agent/MCP 知识沉淀流**（由 `agy` 提议更新 Obsidian 的项目/人物/决策页，你确认后写入） | A 干净省心；B 结合你已有 `md_document` 与 `agy`，能让会议记录真正产生长期复利 |
