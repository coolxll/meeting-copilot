# Meeting Copilot P1 & v1.5 详细架构设计（工作台 / 三通道 AI 引擎 / 双端桥接）

- **版本**：v1.5（对齐 [docs/PRD.md](./PRD.md) v1.5 与 [docs/ARCHITECTURE.md](./ARCHITECTURE.md) v1.5；P1A / P1B / v1.4 / v1.5 均已交付落地）
- **日期**：2026-12-12
- **范围**：
  - **P1A（✅ 已落地）**：纯 Swift 主端左右分栏工作台、OpenAI-Compatible API 实时侧边栏、选句上下文打包、`agy` / Herdr / 终端 / 剪贴板直抛、MCP P1 扩展。**不依赖任何浏览器插件。**
  - **P1B（✅ 已落地）**：独立 Chrome 伴侣插件（`companion-extension/`）+ 本地 WebSocket Bridge（`protocolVersion: 2`），接管「丢给 ChatGPT」同线程续聊；会后一键终稿纪要；音频 30 天提醒清理与独立云归档；`qianwen-record` 云上实时 / 离线精转 ASR Provider（详细协议见 [ARCHITECTURE.md §5.1](./ARCHITECTURE.md)，PRD 决策 20）。
  - **v1.5 增量（✅ 已落地）**：**原生本地 CLI 引擎（`LocalCLICopilotBackend`：`codex` / `claude` / `gemini` / `agy`）**、领域词汇表与慢通道 `P0/P1` 优先级（默认单轮上限 `1` 张卡）、3 态工作台与 `📌 置顶浮窗 ↔ 🪟 普通窗口 (⌘⇧P)`、5 标签设置（`SettingsDraftState`）、增量 `NSTextStorage` 与 `MeetingClockState` 隔离、Batch 1 本地安全纵深加固与 Batch 2 长会稳定性。
- **使用前提**：当前为个人自用。API 费用不设上限，本地隐私与安全纵深防线（`aiEgressDisabled`、MCP Bearer Token、WS 桥严格 Origin、URL Scheme 默认关闭与确认框、Prompt 数据围栏）已全量启用。

---

## 0. 模块总览

| 模块 | 类型 | 阶段 | 位置 | 职责 |
| :--- | :--- | :---: | :--- | :--- |
| `FloatingHUDPanel` + `WorkbenchView` + `SelectableTranscriptTextView` + `CardStreamView` | UI | P1A/v1.5✅ | `MeetingCopilotApp/Views/` | 3 态布局 + 置顶/普通窗口、增量 `NSTextStorage` 跨句选中 + 动作条、卡片流与回跳、5 标签设置（`SettingsDraftState`）与 `MeetingClockState` |
| `OpenAICompatibleCopilotBackend` | 实现 `CopilotBackend` | P1A✅ | `Core/ContextHub/` | `/v1/chat/completions` SSE 流式（快/慢双模型）、Keychain 凭据、用量记录 |
| `LocalCLICopilotBackend` | 实现 `SidebarInsightBackend` & `CopilotBackend` | v1.5✅ | `Core/ContextHub/` | 原生调用本机 `codex` / `claude` / `gemini` / `agy` CLI 驱动侧边栏、问答、终稿纪要与回放 CLI |
| `SidebarInsightEngine`（Actor） | 调度 | P1A/v1.5✅ | `Core/ContextHub/` | 快慢双节奏扫描、领域词汇表与同音字容错、`P0/P1` 优先级与默认单轮上限 `1` 张卡、`NO_INSIGHT` 门控、在途取消 |
| `CardStore`（Actor） | 存储 | P1A✅ | `Core/Storage/` | `cards.jsonl` 追加写、反馈更新、按锚点查询 |
| `KnownTermsStore` | 存储 | P1A✅ | `Core/Storage/` | 全局 `known_terms.json`（跨会议「不再解释」） |
| `AskSessionHistory` | 状态 | P1A✅ | `Core/ContextHub/` | `问 AI` 的单场多轮消息历史（滚动截断） |
| `SelectionContextPacker` | 纯函数 | P1A/v1.5✅ | `Core/ContextHub/` | 面向 LLM / Agent 两套打包策略 + `<<<UNTRUSTED_TRANSCRIPT_DATA>>>` 抗注入数据围栏 |
| `AgentHandoffDispatcher`（Actor） | 执行 | P1A✅ | `Core/Handoff/` | 写 `handoffs/*.md`、Herdr / `.command` / 剪贴板三级投递 |
| `WorkspaceBinding` + `ContextPackLoader` | 配置 | P1A/v1.5✅ | `Core/ContextHub/` | 多目录绑定、领域词汇表归一化、会前资料加载（含 `isRegularFile` FIFO 防护） |
| MCP P1 扩展 & Bearer 鉴权 | 接口 | P1A/v1.5✅ | `Core/MCP/` | `get_cards`、`get_handoff`、`get_session_status` 增强；HTTP Bearer Token + `aiEgressDisabled` 拦截 |
| `LocalCopilotBridgeServer` | 网络 | P1B/v1.5✅ | `Core/ContextHub/` | `ws://127.0.0.1:47822/ws`（`protocolVersion: 2`，严格 `chrome-extension://<pairedId>` Origin） |
| `CopilotSessionManager`（Actor） | 编排 | P1B/v1.5✅ | `Core/ContextHub/` | 网页模型同线程游标、增量水位线、三通道路由与 `aiEgressDisabled` 防护 |
| `PostMeetingSummarizer` | 编排 | P1B/v1.5✅ | `Core/ContextHub/` | 会后终稿纪要（支持 Web Bridge / API / Local CLI）+ Obsidian 导出 + `aiEgressDisabled` 防护 |
| `TingwuStreamingSession` + `OfflineRefinementService` | ASR | v1.4/v1.5✅ | `Core/ASR/` | 600ms 零 Cookie 听悟流式 + `chunks_manifest.jsonl` 断流回落补传 + `AVMutableComposition` 离线精转（动态超时与续询） |
| `AudioRetentionManager` | 存储 | P1B✅ | `Core/Storage/` | 30 天提醒清理、独立云归档 |
| `companion-extension/` | Chrome MV3 | P1B/v1.5✅ | `companion-extension/` | 网页模型 Web-Session RPC（`protocolVersion: 2`）+ 千问开票/离线精转控制面 |

```mermaid
flowchart LR
    TS["transcript.jsonl / bookmarks.jsonl"] --> SIE["SidebarInsightEngine\n快: 概念/扩展 · 慢: 注意"]
    SIE --> OAB["OpenAICompatibleCopilotBackend"]
    SIE --> CS["CardStore (cards.jsonl)"]
    CS --> UI["Workbench 右栏卡片流"]
    UI -->|"选句 + 动作"| SCP["SelectionContextPacker"]
    SCP -->|"问 AI / 解释 / 找坑"| ROUTER{"通道路由"}
    ROUTER -->|"P1A 或插件离线"| OAB
    ROUTER -->|"P1B 插件在线"| CSM["CopilotSessionManager"] --> WS["Bridge ws://127.0.0.1"] --> EXT["Chrome 伴侣插件"]
    SCP -->|"丢给 agy / 终端 Agent / 复制"| AHD["AgentHandoffDispatcher"]
    AHD --> HERDR["herdr pane / agent"]
    AHD --> TERM["open *.command → Terminal"]
    AHD --> CLIP["剪贴板"]
```

---

## 1. P1A：纯 Swift 工作台 + API 侧边栏 + Agent 直抛

### 1.1 工作台窗口（`FloatingHUDPanel` / `WorkbenchView`）
- **三态布局与窗口模式（v1.4.2–v1.5）**：在 `FloatingHUDPanel` 上统一承载 **刘海 Pill（`368×40`）↔ 悬浮可缩放左右分栏工作台（默认 `900×580`，最小 `640×420`，持久化记忆尺寸）↔ 沉浸最大化（`⌘⇧F`）**；新增 **`📌 置顶浮窗 ↔ 🪟 普通窗口`（`⌘⇧P`）** 切换，普通窗口模式下切为常规窗口层级并支持 **`⌘Tab` / Dock / Mission Control**；内置原生 `AppIcon.icns`。
- 收起态 Pill 与工作台共用 `MeetingCoordinator` 状态，1Hz 录制计时独立抽离至 `MeetingClockState` 避免高频重绘整棵视图树；设置页按 5 个标签分类并使用独立 `SettingsDraftState`。
- **顶栏与效率组件**：会议标题 ｜ 绑定目录胶囊（多选 + 「记住上次」）｜ 会前资料与领域词汇表 ｜ 历史抽屉（支持 Finder 定位与安全移入废纸篓）｜ 应用内 `1x–20x` 加速实时回放 ｜ 首次启动就绪引导条 ｜ 侧边栏暂停 ｜ 本场关闭 AI 外发。
- **左栏（增量 `NSTextStorage` 渲染）**：
  - 选块模式（`LazyVStack` 支持点击 / Shift / Cmd 多选）与划词模式（`SelectableTranscriptTextView` 基于 `NSTextStorage` 实现尾部增量追加 `incrementalAppend` 与单段原位替换 `incrementalReplace`，2 小时会议持续滚动零卡顿）；
  - 选中后在选区附近浮出动作条：`解释` ｜ `找坑` ｜ `问 AI`（P1B 插件在线时显示为 `丢给 ChatGPT`）｜ `丢给 agy` ｜ `丢给终端 Agent ▾` ｜ `复制带上下文` + 单行可选追问框。
- **右栏**：过滤标签 `全部 / 概念 / 注意 / 扩展 / 问答`；卡片显示类型、优先级（`P0 阻断` / `P1 关注`）、标题、正文、来源模型、`👎`、`不再解释`（仅概念卡）；点击卡片 → 左栏滚动并高亮 `anchor.sequenceRange`。

### 1.2 `OpenAICompatibleCopilotBackend` 与 `LocalCLICopilotBackend`（三大一等引擎）
- **通道 1 — `OpenAICompatibleCopilotBackend`**（轻量 API）：
  - 配置：`baseURL`、快/慢双 `model`、`apiKey`（Keychain，`llm.openai_compatible.api_key`）、`timeout`；设置页「连通性测试」发极短请求。
  - 实现 `CopilotBackend` / `SidebarInsightBackend`，SSE 解析成 `CopilotStreamEvent.delta/completed/failed`，每次调用追加写入 `sessions/<id>/llm_usage.jsonl`。
- **通道 2 — Chrome 伴侣插件网页桥**（见 §2.1–§2.3）：复用网页订阅，支持同线程续聊与大文件附件纪要。
- **通道 3 — `LocalCLICopilotBackend`（v1.5 原生本地 CLI 引擎）**：
  - 同时实现 `SidebarInsightBackend` 与 `CopilotBackend`，通过子进程（`Process` + 参数数组，带超时与取消清理）直接调用本机已登录的 **`codex` / `claude` / `gemini` / `agy`** CLI；
  - 统一驱动快/慢双通道侧边栏、右侧栏即时问答、会后终稿纪要（`PostMeetingSummarizer`）与 `meeting-copilot-replay --local-cli` 离线回测，无需额外部署中转服务或购买单独 API Key。
- **隐私硬门控**：「本场关闭 AI 外发」（`aiEgressDisabled`）打开时，后端与调度层直接拒绝调用并立即取消在途推理任务。

### 1.3 `SidebarInsightEngine`（Actor，替代 v1.0 的单节奏 `ProactiveRadarScheduler`）

| 通道 | 产出 | 触发 | 输入窗口 | 静默条件 |
| :--- | :--- | :--- | :--- | :--- |
| **快通道** | `概念`、`扩展` | 每 20–40s 检查一次；新增 ≥ 80–150 字且最后一段以句末标点结束才发 | 上次快扫后新增文本 + 前 30s 铺垫 | 无新术语 → 模型返回空数组 |
| **慢通道** | `注意` | 每 120–180s；或新 `⌥B` 书签立即提前触发；新增 ≥ 180 字 | 最近 3–5 分钟 + 区间书签 + 会前资料摘要 | 模型返回 `NO_INSIGHT` |

- **现有配置迁移**：`ProactiveRadarConfig`（`intervalSeconds = 150`、`minNewCharacters = 180`）保留为慢通道配置；新增 `FastLaneConfig { enabled, minIntervalSeconds = 20, maxIntervalSeconds = 40, minNewCharacters = 80 }`。
- **场景默认**：`techReview` 快 + 慢都开；`interview` 快开、慢关（可一键打开）；`offline` 只开快通道。
- **领域词汇表与同音字容错 Prompt（v1.4.1）**：快/慢通道自动注入归一化后的领域词汇表（`ContextPackLoader.normalizedGlossary`），并在 Prompt 中显式开启 ASR 同音字/近音词容错，显著降低术语误识别导致的噪音解释。
- **慢通道 `P0 阻断` / `P1 关注` 优先级与单轮限流（v1.4.1）**：
  - `caution` 卡片新增 `priority: "p0" | "p1"`（`P0 阻断` = 资损/越权/数据污染/架构阻断；`P1 关注` = 边界遗漏/口径分歧/待对齐项）；
  - 按 `P0` 优先于 `P1` 排序，并默认限制每轮最多产出 **`maxCautionsPerRound = 1`** 张注意卡，避免长会轰炸。
- **输出 schema**（快、慢共用）：
  ```json
  { "cards": [ { "kind": "concept|extension|caution", "priority": "p0|p1 (仅 caution)", "term": "可选，仅 concept", "title": "...", "body": "1–3 句", "anchorSequences": [41, 42] } ] }
  ```
- **去重**：
  1. 单场 `seenTerms`：`term` 归一化（小写、去空格和标点、全半角统一）后去重；
  2. 全局 `known_terms.json`：用户点「不再解释」写入，Prompt 中作为排除列表传入，并在本地二次过滤；
  3. `caution` 卡与本场已有同类卡标题做相似度比较（简单 n-gram Jaccard ≥ 0.6 视为重复）。
- **并发与隐私即时取消**：同一通道同一时间只允许一个在途请求；上一个未返回时跳过本轮，不排队；一旦用户开启「本场关闭 AI 外发」（`aiEgressDisabled`），立即取消在途快/慢通道任务并丢弃迟到结果。
- **通道可选（三通道自由组合）**：设置页为快、慢通道各提供 `API`（默认）/ **本地 CLI（`codex` / `claude` / `gemini` / `agy`）** / 网页模型（`chatgpt-web` / `gemini-web` / `deepseek-web` / `kimi-web`）选项。
  - 选了网页模型时，**每场会议、每个 provider 只用 1 个侧边栏专用线程**（Turn 0 发送角色设定、输出 schema 和会前资料，之后每轮只发增量），与 `问 AI / 丢给 ChatGPT` 的问答线程**分开**，避免「去网页续聊」时看到大量自动扫描消息；
  - 快慢两条通道都选了同一个网页模型时，共用这一个侧边栏线程，每条消息带 `【lane: fast|slow】` 标记；
  - 网页线程失败（未登录 / 限流 / 协议错误）时，本轮回落 API，连续 3 次失败本场改用 API 并提示；
  - 快通道选网页会产生约 180–360 条消息/场，设置页需提示可能触发网页限流。

### 1.4 `CardStore` 与卡片模型
```swift
struct InsightCard: Codable, Identifiable {
    let id: String              // ulid
    let kind: Kind              // concept | caution | extension | qa
    var title: String
    var body: String            // Markdown
    let term: String?           // concept 卡归一化前原词
    let anchor: Anchor          // sequenceRange + startOffsetSec
    let source: String          // "openai-compatible:<model>" / "chatgpt-web"
    let createdAt: Date
    var feedback: Feedback?     // .down / .neverExplain
    var externalUrl: String?    // P1B 网页续聊链接
}
```
- `cards.jsonl` 只追加；反馈更新写一条 `{"op":"feedback","id":...}` 补丁行，读取时合并，避免重写整个文件。
- 问答卡（`qa`）在流式结束后才落盘，流式过程中只存在内存里。

### 1.5 `SelectionContextPacker`
在 `SmartDeltaClipboard` 现有 `buildBootstrap / buildDelta / buildRollingWindow` 基础上新增：

- **`packForLLM(selection, action, userQuestion)`**（`解释` / `找坑` / `问 AI`）
  - P1A（API）：`system` = 场景角色 + 会前资料摘要；`AskSessionHistory` 中已有轮次；本轮 `user` = 距上次问答后的增量逐字稿（上限约 3 分钟）+ `【焦点选句】`（若选句早于增量窗口，补其前后 1 分钟）+ 动作指令 + 可选追问。
  - P1B（网页同线程）：同样结构，只是不带历史（网页端线程自带），由 `CopilotSessionManager` 负责水位线。
- **`packForAgent(selection, target, userQuestion)`** → 自包含 Markdown：
  ```markdown
  # 会议上下文交接
  ## 会议信息
  标题 / 场景 / 开始时间 / session_id / 绑定目录（首个为主目录） / 会前资料文件列表
  ## 背景（选句前 1–2 分钟）
  [HH:mm:ss] 对方：...
  ## 【用户选中的焦点原话】
  [HH:mm:ss] 对方（sequence 41–42）：...
  ## 补充（选句后 30s）及区间书签
  ## 任务
  <动作对应的预设指令> + <用户追问（可空）>
  ## 获取更多上下文
  可调用 meeting-copilot MCP：get_live_transcript(since_cursor=…) / get_cards / search_transcripts；
  逐字稿文件：<transcript.md 绝对路径>
  ```
- 预算：Agent 包上限约 12k 字符；超出时先裁剪背景，最后才动焦点原话。
- **Prompt 注入数据围栏（Batch 1）**：所有拼接给大模型的会议逐字稿、微书签与外部资料统一包裹 `<<<UNTRUSTED_TRANSCRIPT_DATA>>>` … `<<<END_UNTRUSTED_TRANSCRIPT_DATA>>>` 数据围栏，并对文本内已有围栏标记进行转义，防止参会人口述恶意指令劫持模型输出。

### 1.6 `AgentHandoffDispatcher`
1. **落盘**：原子写 `sessions/<id>/handoffs/<yyyyMMdd-HHmmss>_<target>.md`（先写临时文件再 rename）。
2. **短指令**：`请先完整阅读 '<handoff 绝对路径>'，按其中【任务】执行。` —— 这是唯一传给 CLI 或窗格的字符串；路径用单引号包裹，路径中的 `'` 转义为 `'\''`。
3. **投递目标**

| 目标 | Herdr 可用 | Herdr 不可用 |
| :--- | :--- | :--- |
| `丢给 agy` | 在当前焦点 workspace 中 `herdr pane split --cwd <主目录>` 新开窗格 → `herdr pane run <pane> "agy -i '<短指令>' [--add-dir <dir> ...]"` → 切焦点到该窗格 | 生成 `handoffs/<ts>_launch.command`（`#!/bin/zsh` + `cd` + 同一命令），`chmod +x` 后 `NSWorkspace.open` 交给 Terminal |
| `丢给终端 Agent`（默认） | 同上，命令换成配置的预设 CLI（`claude` / `codex` / `gemini` / `agy`），通过 `herdr agent start --kind <kind> --pane <pane> -- <args>` 启动后 `herdr agent prompt <name> '<短指令>'` | 同上 `.command` 方案 |
| `丢给终端 Agent ▾`（已有窗格） | `herdr agent list` 列出活跃 Agent → 用户选择 → `herdr agent prompt <name> '<短指令>'` | 菜单置灰，提示「Herdr 未运行」 |
| `复制带上下文` | 把 handoff 全文写入剪贴板 | 同左 |

- **Herdr 探测**：`herdr` 在 PATH 且 `herdr workspace list` 2s 内成功返回才视为可用（禁止裸跑 `herdr`，那会启动 TUI）；结果缓存 30s。
- **CLI 参数（已核对 `agy --help`）**：`-i` 即 `--prompt-interactive`，接收初始 prompt 并保持交互；`--add-dir <dir>` 可重复。其他 CLI（`claude` / `codex` / `gemini`）的初始 prompt 写法在预设里逐个配置。
- **进程执行**：统一用 `Process` + 参数数组（不经 shell 拼接），超时 10s；失败时自动降一级（Herdr → `.command` → 剪贴板），并在 UI toast 说明实际走了哪条路。
- `.command` 方案无需 AppleScript，**不触发「自动化」TCC 权限**。

### 1.7 `WorkspaceBinding` + `ContextPackLoader`
- `meta.json` 新增 `boundDirs: [String]`（首个为主目录）与 `contextFiles: [String]`；全局配置记住上次绑定的目录。
- 兼容：旧字段 `boundRepoPath`（v1.0 设计，未落地）不再使用。
- 会前资料只支持纯文本类（`.md .txt .json .yaml .yml .swift .ts .py .go` 等），读取前强制校验 `.isRegularFileKey`（防命名管道 FIFO 挂死主线程或后台读取任务），总预算默认 24,000 字符，超出截断并在顶栏提示；同时提供 `normalizedGlossary` 供侧边栏与回放 CLI 复用。

### 1.8 MCP P1 扩展
- `get_cards(kind?, since_cursor?, limit?)`：返回卡片（已合并反馈），默认过滤 `👎`。
- `get_handoff(handoff_id)`：返回交接文件全文（只读，限定在 `handoffs/` 目录内，防路径穿越）。
- `get_session_status()`：增加 `bound_dirs`、`context_files`、`sidebar_paused`、`ai_egress_disabled`。

### 1.9 降级矩阵（P1A）

| 情况 | 侧边栏 | `解释` / `找坑` / `问 AI` | Agent 直抛 |
| :--- | :--- | :--- | :--- |
| 未配置 API | 显示「未配置 API」引导 | 降级为 `复制带上下文` + 提示 | 正常 |
| API 报错 / 超时 | 本轮跳过，右栏底部小字提示，连续 3 次失败自动暂停 60s | 问答卡显示错误 + 重试 | 正常 |
| 本场关闭 AI 外发 | 暂停 | 只允许复制 | 正常（本地进程，不算外发） |
| Herdr 不可用 | — | — | `.command` → 剪贴板 |

### 1.10 P1A 建议实现顺序
1. `OpenAICompatibleCopilotBackend` + 设置页 + 用量日志（可单测 SSE 解析）；
2. `CardStore` + `SidebarInsightEngine` 快通道 → 慢通道（用录好的逐字稿回放调 Prompt）；
3. `WorkbenchPanel` 分栏 + 卡片流 + 回跳；
4. 左栏选中 + 动作条 + `SelectionContextPacker` + `问 AI` 多轮；
5. `AgentHandoffDispatcher` + 多目录绑定；
6. MCP P1 扩展 + `SKILL.md` 更新。

---

## 2. P1B：Chrome 伴侣插件 + 会后纪要 + 音频生命周期

### 2.1 本地 WebSocket Bridge（`ws://127.0.0.1:47822/ws`）

#### 安全与鉴权（`protocolVersion: 2`）
1. **只绑定回环**：`LocalCopilotBridgeServer` 用 `NWListener` 只绑定 `127.0.0.1:<bridgePort>`（默认 `47822`）。
2. **握手校验与协议版本**：
   - `Host` 必须为 `127.0.0.1` / `localhost` / `[::1]`（可带端口）；
   - **严格配对扩展 Origin**：`Origin` 必须严格匹配 `chrome-extension://<pairedId>`（拒绝普通网页与未配对扩展，返回 `403 Forbidden`，并在设置页提供一键「信任并填入该扩展 ID」引导）；
   - 首帧必须是带配对 Token 与 **`protocolVersion: 2`** 的 `auth`（Swift 端存 Keychain，扩展端存 `chrome.storage.local`），校验前拒绝一切业务帧，失败返回 `auth_error` 并断开。
3. **MV3 保活**：扩展每 20s 发 `ping`，Swift 回 `pong`；断线指数退避重连 `1s → 2s → 5s → 10s`。

#### JSON 帧协议
所有文本帧为单行 UTF-8 JSON，带 `type` 字段。

- **`auth`**（Extension → App）
  ```json
  {
    "type": "auth",
    "token": "<pairing-token>",
    "extensionVersion": "0.1.0",
    "providers": [
      { "id": "chatgpt-web", "loggedIn": true, "label": "ChatGPT Web" },
      { "id": "gemini-web", "loggedIn": true, "label": "Gemini Web" },
      { "id": "deepseek-web", "loggedIn": false, "label": "DeepSeek Web" },
      { "id": "kimi-web", "loggedIn": true, "label": "Kimi Web" }
    ]
  }
  ```
- **`auth_ok` / `auth_error`**（App → Extension）：`{ "type": "auth_ok", "appVersion": "0.1.0" }` ／ `{ "type": "auth_error", "message": "Invalid pairing token" }`
- **`provider_status`**（Extension → App，登录状态变化时推送）：`{ "type": "provider_status", "providers": [ ... ] }`
- **心跳**：`{ "type": "ping", "ts": 1765468000 }` ↔ `{ "type": "pong", "ts": 1765468000 }`
- **`copilot_request`**（App → Extension；支持单 / 多模型并发、同线程 `cursors` 或无状态 `cursors: {}`、会后附件 `attachment`）
  ```json
  {
    "type": "copilot_request",
    "requestId": "req_01",
    "providers": ["chatgpt-web", "gemini-web"],
    "prompt": "【会议增量上下文】...",
    "cursors": {
      "chatgpt-web": { "provider": "chatgpt-web", "conversationId": "conv-abc", "parentMessageId": "msg-xyz" },
      "gemini-web": { "provider": "gemini-web", "conversationId": "c_123", "responseId": "r_456", "choiceId": "rc_789" }
    },
    "attachment": { "name": "20261211-225000_tech-review.md", "mimeType": "text/markdown", "contentBase64": "..." }
  }
  ```
- **`copilot_cancel`**：`{ "type": "copilot_cancel", "requestId": "req_01" }`
- **流式事件**（Extension → App，每个 provider 独立推送）：
  - `stream_started`：`{ "type": "stream_started", "requestId": "req_01", "provider": "chatgpt-web" }`
  - `stream_snapshot`：`{ ..., "text": "累计完整 Markdown" }`（累计快照语义，与 `kimi-copilot-remake` 一致，避免重复拼接）
  - `stream_done`：
    ```json
    {
      "type": "stream_done", "requestId": "req_01", "provider": "chatgpt-web",
      "fullText": "最终完整 Markdown",
      "externalUrl": "https://chatgpt.com/c/conv-abc",
      "cursor": { "provider": "chatgpt-web", "conversationId": "conv-abc", "parentMessageId": "msg-assistant-2", "externalUrl": "https://chatgpt.com/c/conv-abc" }
    }
    ```
  - `stream_error`：`{ "type": "stream_error", "requestId": "req_01", "provider": "chatgpt-web", "code": "auth-required", "message": "ChatGPT Web 登录态已失效，请在扩展设置页重新登录" }`

### 2.2 四家网页引擎同线程游标映射（`companion-extension/`）
从 `kimi-copilot-remake` 抽离后独立维护，均为后台 Web RPC（不抓答案 DOM、不碰 Claude 非官方代理）：

| Provider | 续聊输入参数 | 响应提取游标 | 续聊链接 `externalUrl` | 文件上传 |
| :--- | :--- | :--- | :--- | :--- |
| **`chatgpt-web`** | `conversation_id` + `parent_message_id` | SSE/WS 中 `conversation_id` 与 `author.role == "assistant"` 的 `message.id` | `https://chatgpt.com/c/<conversationId>` | `uploadChatGptWebFile` |
| **`gemini-web`** | `[messageContent, null, [cid, rid, rcid]]` | `StreamGenerate` 响应 `[cid, rid]` + candidate `rcid` | `https://gemini.google.com/app/<strippedCid>` | `uploadGeminiWebFile` |
| **`deepseek-web`** | `chat_session_id` + `parent_message_id`（数值） | SSE 中 `message_id`（复用已有 `sessionId`） | `https://chat.deepseek.com/a/chat/s/<sessionId>` | `uploadDeepSeekWebFile` |
| **`kimi-web`** | 复用 `chat_id`（首次 `createChat`） | 返回 `chat_id` | `https://www.kimi.com/chat/<chatId>` | `uploadFile` + `waitForParse` |

> 续聊因服务端过期或协议变化失败时，返回结构化错误（不静默切换到别家），主端提供「重置该模型对话线程」按钮。网页私有接口随时可能变化，且需留意各家服务条款——这是 P1B 最大风险，P1A API 通道必须始终可用作兜底。

### 2.3 `CopilotSessionManager`（Actor）
- 持久化每场会议各网页模型的线程游标与增量水位线到 `sessions/<id>/copilot_threads.json`（原子写）。线程按 `(provider, role)` 区分，`role ∈ { qa, sidebar }`：每场会议每个 provider 最多 1 个问答线程 + 1 个侧边栏线程，两者各自维护水位线。
- 同一线程的请求**串行执行**（按 session + provider + role 加锁），防止 `parent_message_id` 分叉。
- **Turn 0**：场景角色 + 会议标题 + 会前资料（`ContextPackLoader`）+ 绑定目录列表 + 首轮逐字稿。
- **Turn N**：按模型独立维护 `copiedChunkIds` / `copiedBookmarkIds`，只推新增逐字稿 + 书签 + `【焦点选句】`；可多模型并发，结果卡带 `externalUrl`。
- **滑窗快问**：`cursors: {}`，不污染长线程。
- **通道路由与 `aiEgressDisabled` 纵深防御**：
  - 若会话 `aiEgressDisabled == true`，`CopilotSessionManager` 直接拒绝外发请求（纵深防御，与 UI 开关与在途取消配合）；
  - 插件在线且目标模型已登录 → 走网页，按钮显示 `丢给 ChatGPT`；
  - 已选原生本地 CLI → 走 `LocalCLICopilotBackend`（`codex`/`claude`/`gemini`/`agy`）；
  - 插件离线 / 未登录 / 请求失败 → 回落 `OpenAICompatibleCopilotBackend`（按钮显示 `问 AI` + 模型名），并在卡片上标注来源；
  - 均不可用 → `复制带上下文`。
  - 快 / 慢侧边栏通道按设置走 API / 本地 CLI / 网页模型；走网页时使用该会议的**侧边栏专用线程**（见 §1.3），不与问答线程混用。

### 2.4 `PostMeetingSummarizer`
- 输入：完整 `transcript.md` + `bookmarks.jsonl` + `cards.jsonl` 中未被 `👎` 的卡片（带 `<<<UNTRUSTED_TRANSCRIPT_DATA>>>` 数据围栏）。
- **隐私硬校验**：执行前校验会话 `aiEgressDisabled`，开启时直接拒绝外发。
- 支持三通道生成：优先按设置走 Chrome 伴侣插件附件上传 / **原生本地 CLI（`LocalCLICopilotBackend`）** / 轻量 API（长逐字稿自动分段摘要再合并）。
- 按场景模板（技术评审 / 面试官评估 / 候选人面试 / 1v1）生成带 `[HH:mm]` 原话引用的终稿纪要。
- 原子保存 `sessions/<id>/summary.md`；配置了 Obsidian Vault 时调用 `ObsidianExporter` 导出单场单文件（顶部纪要 + 书签 + 底部折叠 `> [!quote]- 完整逐字稿`，绝不含音频）。

### 2.5 `AudioRetentionManager`
- **提醒时机**：会议结束并完成整理后，或打开设置页时扫描；**不在冷启即录路径上弹窗**。
- 扫描条件：`status == .ended` 且 `chunks/` 非空且距 `endedAt ?? startedAt` 超过 `audioRetentionDays`（默认 30）。向用户展示可回收空间与到期列表，**绝不静默删除**。
- **操作一（只删音频）**：仅删 `chunks/`，保留其余文件，`meta.json` 记录 `audioCleanedAt`。
- **操作二（云归档后释放）**：
  - 校验归档目录不在 `obsidianVaultPath` 内部或其父目录 / 同目录（硬隔离）；
  - 复制到 `<cloudArchiveDir>/<sessionId>/chunks/`，逐文件比对字节数一致后，先写 `meta.audioArchivedPath`，最后才删除本机 `chunks/`。

---

## 3. P1 完整会话目录

```text
~/Library/Application Support/MeetingCopilot/   # 0700 目录权限
  ├── config.json                   # 非敏感偏好配置（凭据与 tingwuOfficialJoinURL 均入 Keychain）
  ├── mcp_token                     # [v1.5] 0600 本地 HTTP MCP Bearer Token
  ├── known_terms.json              # [P1A] 全局「不再解释」术语表
  └── sessions/                     # 0700 目录权限
      └── YYYYMMDD-HHMMSS_<slug>/
          ├── meta.json             # + boundDirs / contextFiles / audioCleanedAt / audioArchivedPath / aiEgressDisabled
          ├── chunks/
          ├── chunks_manifest.jsonl # [v1.5] 切片时间轴清单（听悟断流补传 + AVMutableComposition 合并源）
          ├── bookmarks.jsonl
          ├── transcript.jsonl
          ├── transcript.md         # 2s 防抖原子落盘
          ├── summary.md
          ├── cards.jsonl           # [P1A/v1.5] 含 caution P0/P1 priority
          ├── llm_usage.jsonl       # [P1A]
          ├── handoffs/             # [P1A] <ts>_<target>.md / <ts>_launch.command
          └── copilot_threads.json  # [P1B] (provider, role=qa|sidebar) 线程游标与水位线
```

---

## 4. 版本记录

| 版本 | 主要变更 |
| :-: | :--- |
| v1.0 | 初版：WS 桥协议、四家游标映射、单节奏雷达、会后纪要、音频清理（未区分 P1A / P1B） |
| v1.3 | 对齐 PRD v1.3：按 P1A / P1B 拆分；新增 API 后端、快慢双通道侧边栏、卡片存储与降噪、选句打包、Agent 交接（短指令 + Herdr / `.command` / 剪贴板）、多目录绑定、MCP 扩展、降级矩阵、实现顺序；降级路线改为插件 → API → 剪贴板；音频提醒移出冷启路径；Origin 白名单收紧为配对扩展 ID；侧边栏快 / 慢通道可选 API（默认）或网页模型，网页模式每场会议用 1 个侧边栏专用线程，与问答线程分开 |
| v1.5 | 对齐主线已交付能力：P1A/P1B 标记落地；新增第三一等通道 `LocalCLICopilotBackend`（`codex`/`claude`/`gemini`/`agy`）；补充领域词汇表与慢通道 `P0/P1` 优先级（默认单轮上限 `1` 卡）；同步 3 态工作台 + `⌘⇧P` 置顶/普通窗口、5 标签设置（`SettingsDraftState`）、增量 `NSTextStorage`、隔离 `MeetingClockState`、历史抽屉与 `1x–20x` 应用内回放；升级 WS 桥至 `protocolVersion: 2` 与严格配对扩展 Origin；纳入 Batch 1 安全纵深防御（`aiEgressDisabled`、MCP Bearer Token、Prompt 数据围栏、`isRegularFile` FIFO 防护）与 `chunks_manifest.jsonl` |
