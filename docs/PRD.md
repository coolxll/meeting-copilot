# Meeting Copilot 产品需求文档（PRD）

- **版本**：v1.5（P0 / P1A / P1B / v1.4 / v1.5 全部已落地：三通道 AI 引擎、原生本地 CLI 引擎、3 态工作台、本地安全纵深加固与长会稳定性基线，变更见 §10）
- **日期**：2026-12-12
- **目标平台**：macOS 14.2+（Apple Silicon，纯 Swift 原生主端 + 按需独立 Chrome 伴侣插件，面向 16 GB 统一内存优化）
- **关联文档**：竞品与交互方案深度调研 [docs/DEEP_RESEARCH.md](./DEEP_RESEARCH.md) ｜ 核心与底座架构设计 [docs/ARCHITECTURE.md](./ARCHITECTURE.md) ｜ P1/v1.5 详细架构设计 [docs/P1_ARCHITECTURE.md](./P1_ARCHITECTURE.md)
- **使用范围**：当前为**个人自用**，未对外开放；本地安全与隐私纵深防线（Batch 1）已就绪，面向对外产品化的合规项记录在案（见 §6、§9）

> **当前工程基线（2026-12-12，v1.5）**：阶段一（P0）、阶段二（P1A 左右分栏工作台 + P1B Chrome 伴侣插件与会后纪要）、v1.4（千问/听悟 600ms 实时流式 + 离线精转 + 回放 CLI）以及 **v1.5**（**原生本地 CLI 引擎 `codex`/`claude`/`gemini`/`agy`**、领域词汇表与 `P0/P1` 优先级、3 态窗口与 `置顶/普通窗口` 切换、5 标签分类设置、Batch 1 本地安全加固、Batch 2 长会稳定性与 O(1) 缓存存储）均已开发完成并合入主线。

---

## 1. 背景与产品定位

### 1.1 问题背景
1. **日常语音输入与长会议录制形态冲突**：F5 Relay 作为高频常驻语音输入工具，核心诉求是极轻、秒响、零打扰；将 1–2 小时双轨录音、音频权限、会话管理和 AI 浮窗塞进去，会破坏 F5 Relay 的轻量与稳定。
2. **第三方录音笔的黑盒、弱模型与常驻代价**：如微信输入法内置 AI 录音笔常驻 ~200 MB 且数据封闭；北森等垂直面试/会议助手受限于弱模型与套话模板，实战价值极低；若会中高频分析全部依赖旗舰模型 API，成本也偏高——因此本产品高频侧边栏选用 DeepSeek 等 Flash 级低价模型，深度对话复用网页订阅。
3. **会后才想到好方案已经错过窗口**：1–2 小时的技术评审、跨团队讨论中，最大痛点往往不是“会后补纪要”，而是**在会议进行当下**没人帮你盯住上下文、提前挖出**更优解、隐藏风险与插话切入点**——散会后再想拉起讨论往往已失去时机。

### 1.2 产品定位：双轨融合「左右分栏伴随工作台 + 实时 Context Hub」
**Meeting Copilot** 是一款按需启动、纯原生、私有化的 **会议实时上下文供给中枢（Context Hub）+ 左右分栏 AI 伴随工作台**：
- **按需启动、平时 0 MB 常驻**：不开会彻底 `Cmd+Q` 退出，0 后台守护进程、0 音频权限占用，冷启 < 300ms、支持 1 秒冷启即录；
- **一边进、一边出**：双轨采集系统音频与麦克风，流式切分送远端 `asr-hub`，实时落盘带时间戳、说话人标签与人工微书签的活逐字稿；
- **类通义千问/听悟的左右分栏伴随体验（v1.1 形态对齐）**：
  - **收起态**：平时可收起为顶部刘海下方极简 Pill，零分心；
  - **展开工作台态**：**左侧**呈现实时对话逐字稿与说话人；**右侧侧边栏**随对话推进实时浮现三类高价值提示——**相关概念解释**（秒懂陌生术语/业务词）、**需要注意的点**（风险/漏洞/边界条件/插话机会）、**相关延伸扩展**（对比方案/关联背景）；
- **划词 / 选句 → 带上下文直抛 ChatGPT 或 Agent（v1.1 核心交互）**：
  - 会议中看到任意没听懂或值得深挖的几句话，可直接从左栏**选取文字/勾选片段**，系统自动打包「选中原话 + 前后对话上下文 + 会议背景」，一键丢给 **ChatGPT** 或 **本地 Agent（如 `agy`）** 直接结合上下文理解、答疑或查证本地代码库；
- **开放的外部连接与三大一等 AI 引擎（v1.2 拍板，v1.5 升级三通道）**：
  - **轻量 OpenAI-Compatible API（P1A✅）**：支持快/慢通道分别配置模型，驱动右侧栏实时「概念 / 注意 / 扩展」卡片流与即时问答，低延迟、不依赖浏览器状态；
  - **Chrome 伴侣插件网页桥（P1B✅）**：通过 `protocolVersion: 2` + 严格 `chrome-extension://<pairedId>` Origin 校验复用真实网页订阅（ChatGPT / Gemini / DeepSeek / Kimi，$0 额外 API 费），单场维护连续线程并流式回显进右侧栏，附带一键跳网页续聊链接；
  - **原生本地 CLI 引擎（v1.5✅）**：直接调用本机 `codex` / `claude` / `gemini` / `agy` CLI 驱动侧边栏、即时问答、会后终稿纪要与回放 CLI，复用本机 Coding Agent 订阅且零浏览器插件依赖；
  - **本地 Agent 直抛 + 只读 MCP（P1A✅）**：支持一键直抛 `agy`（新开 Herdr/终端窗格运行 `agy -i` 立即交互接管）、终端 Coding Agent（默认新开独立 Herdr 窗格，支持下拉选择活跃 Herdr Agent 窗格）及通用剪贴板兜底，并结合带 Bearer 鉴权的本地只读 MCP 查证绑定代码库。

---

## 2. 核心设计原则

| 原则 | 具体要求 |
| :--- | :--- |
| **严格 0 MB 平时常驻** | 不注册开机自启 LaunchAgent/Daemon；`Cmd+Q` 彻底退出并释放全部音频句柄与内存；通过 URL Scheme / Raycast 实现 1 秒冷启即录，运行期靠静音/麦克风释放提醒防僵尸录音 |
| **前端拆分、后端复用** | 客户端与 F5 Relay 完全独立；底层复用远端常驻 `asr-hub` 转写网关与个人热词表；网页会话引擎从 `kimi-copilot-remake` 抽离独立维护，互不耦合 |
| **音文分离、三层存储解耦** | **本机 `Application Support`** 存运行态与最近音频切片（默认 30 天，清理前弹窗提醒确认）；**Obsidian Vault（`md_document`）** 仅存纯 Markdown（单场单文件，绝不含音频）；**独立云盘归档目录**（可选，如 iCloud Drive 专属文件夹）承接全量长期音频归档，严格隔离于 Obsidian Vault |
| **权限极简、双轨可靠** | P0/P1 专注纯双轨音频与文本资料挂载，**不碰截屏/录屏权限**；默认采用 macOS 14.2+ `Core Audio Process Tap`（仅需系统音频权限），保留 `ScreenCaptureKit` 作蓝牙 HFP/SCO 兜底，外放自动启用跨轨去回声（Echo Guard） |
| **克制打扰、聚焦高信噪比** | 默认收起为刘海下方极简 Pill；主动参谋内置「无事静默」门控，只推高价值洞察；支持 `⌥B` 一键微书签让人工锚点引导 AI 聚焦 |
| **防崩溃可恢复** | 分段写盘 + 持久化异步转写队列；即使远端断网或休眠，已录音频完整留存并在恢复后自动补传回填 |

---

## 3. 系统边界与架构总览

```mermaid
flowchart LR
    subgraph Local["MacBook 本地（纯 Swift 原生 App，按需运行，退出即 0 MB）"]
        TAP["Core Audio Process Tap\n系统音频（对方）\n[蓝牙兜底: ScreenCaptureKit]"] --> REC["双轨采集 & VAD 切片\n（CoreAudio AAC .m4a + Echo Guard）"]
        MIC["AVAudioEngine\n麦克风（我）"] --> REC
        REC --> LOCAL_STORE["本机 Application Support\nchunks(30天提醒清理) + jsonl + transcript.md + latest"]
        REC --> QUEUE["持久化异步转写队列\n（断网重试 / 保序回填）"]
        QUEUE --> LOCAL_STORE
        LOCAL_STORE --> UI["刘海 Pill ↔ 左右分栏工作台\n（左:实时对话+划词选句 ｜ 右:概念/注意/扩展/问答）"]
        LOCAL_STORE --> RADAR["右侧实时知识流引擎\n（高频概念扩展 + 低频风险参谋 + 去重门控）"]
        LOCAL_STORE --> MCP["轻量只读本地 MCP / HTTP\n(127.0.0.1 + stdio CLI)"]
        LOCAL_STORE --> CLIP["上下文打包与直抛器\n（划词选句上下文 / 增量游标 / 滑窗）"]
    end

    subgraph Bridge["混合推理与直抛通道（v1.2 已拍板）"]
        API["P1A 轻量 OpenAI-Compatible API\n(高频概念/注意/扩展 + 离线降级)"]
        EXT["P1B 独立 Chrome 伴侣插件\n(web-session 同线程 ChatGPT 回显 + 跳网页)"]
        AGENT_BUS["P1A Agent 直抛调度器\n(handoffs/*.md + Herdr/终端 agy -i / claude / codex)"]
    end

    subgraph Remote["远端与外部消费端"]
        ASR["远端常驻 asr-hub\n/v1/audio/transcriptions"]
        LLM_API["轻量 LLM API"]
        WEB["ChatGPT / Gemini / DeepSeek / Kimi\n（复用网页订阅，$0 API 费）"]
        AGY["agy / Claude Code / Codex CLI / Herdr\n（绑定项目目录 + 官方本地 MCP）"]
        OBS["Obsidian Vault (md_document)\n单场单文件 Markdown（绝无音频）"]
        CLOUD["独立云归档目录（可选）\niCloud Drive 音频长期备份"]
    end

    QUEUE <--> ASR
    RADAR <--> API
    UI <--> API
    UI <--> EXT
    CLIP --> EXT
    CLIP --> AGENT_BUS
    API <--> LLM_API
    EXT <--> WEB
    AGENT_BUS --> AGY
    MCP <--> AGY
    LOCAL_STORE -. "原子写入纯 Markdown" .-> OBS
    LOCAL_STORE -. "按需手动全量备份" .-> CLOUD
```

### 与周边项目的职责划分
- **F5 Relay**：高频常驻、单轨麦克风、短语音（3–60s）、识别即粘贴上屏。
- **远端 `asr-hub`**：部署于远端 homelab 常驻节点，负责免登录多引擎容灾转写（`auto` / `doubao` / `wetype` / `qwen` / `local_whisper`），Mac 本机 0 额外 ASR 服务占用，并作为无 Chrome / 强机密会议的默认兜底。
- **`qianwen-record`（云上听悟同源 Provider，P1B 扩展）**：复用用户现有 Chrome 登录态（前期由本地私有适配器 `~/.opencli/clis/qianwen-record/` 驱动，P1B 集成进独立 Chrome 伴侣插件），提供**双轨并发实时流式转写**（`wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1`，600–1300ms 首字 + 系统音轨多人 `speaker_id`）、**会后全量离线精转/章节/纪要**，以及拉取历史会议原音与离线基准稿用于真实会议回测；音频推流层与**官方通义听悟 OpenAPI**同源，可随时零重写切商用 SLA。
- **`kimi-copilot-remake` vs Meeting Copilot 伴侣插件**：Meeting Copilot 从 `kimi-copilot-remake` 抽离成熟的 `web-session` 协议核心作为**独立轻量伴侣插件**单独演进（支持多轮同线程游标、本地 WS 桥接、并发多模型与 `qianwen-record` 控制面开票/精转），避免影响日常网页总结插件的稳定性。

---

## 4. 核心使用场景

### 场景 A：1–2 小时线上技术评审 / 跨团队会议（核心高频场景）
> 可用阶段：录字 / 微书签 / MCP 查证 **P0✅**；右侧栏卡片与 `💡` 提示 **P1A**；会后 AI 终稿纪要 **P1B**
- 通过 Spotlight / Raycast / URL Scheme 一键冷启即录，顶部刘海下方仅显示极简 Pill（零分心）；
- 双轨实时落字并区分「对方 / 我」，听到重点争议时随手 `⌥B` 打时间戳微书签（或敲 3 个词如 `Redis 热点 key`）；
- **主动参谋雷达**每 2–3 分钟静默扫一次新增上下文，仅当发现**更优技术方案、遗漏边界条件、数据矛盾或值得此刻插话切入的问题**时在 Pill 亮微提示（`💡`），点击展开即可看到精炼要点，趁热当场插话；
- 需要核对仓库历史逻辑时，直接让 `agy` 通过本地 MCP 读取最近逐字稿并检索本地代码库给出文件与行号实锤；
- 会后 1 键通过伴侣插件把整份 `transcript.md` + 微书签零成本上传给首选网页大模型，30 秒内生成结构化终稿纪要并原子写入 Obsidian `md_document` 单文件。

### 场景 B：技术面试（面试官评估为主，兼顾候选人视角）
> 可用阶段：会前挂载资料与划词追问 **P1A**；双模型并发对比与评估纪要 **P1B**。录制前需按当地法规与公司要求告知对方。
- 会前挂载简历、JD 或岗位题库文档；
- 面试中随时一键基于对方刚说完的回答生成深度追问（挖原理/边界/反例），或通过双模型并发对比（如 ChatGPT + Gemini）评估候选人方案；
- 会后按面试评估模板自动生成带原话时间戳证据的能力评语与录用建议，归档至 Obsidian。

### 场景 C：线下纯麦克风长录音（分享会 / 访谈 / 1v1）
> 可用阶段：单轨录字与 Markdown 导出 **P0✅**；会后 AI 纪要 **P1B**
- 一键切至纯麦克风单轨模式，同样享受流式切片落盘、远端转写、微书签、会后零成本终稿纪要与 Obsidian 归档，彻底替代微信输入法 AI 录音笔。

---

## 5. 功能需求拆解（两步快跑 + P2 进阶路线）

### 阶段一：P0（✅ 已完成 — 纯 Swift 原生录字底座 + 微书签 + 增量剪贴板 + 本地 MCP）
> 状态：**核心能力已在当前仓库落地并通过测试**。已跑通双轨采音、远端 `asr-hub` 队列、刘海 Pill + `480×460` 上下浮窗、微书签、智能增量剪贴板、Obsidian 纯 Markdown 原子导出与 `agy`/Claude Desktop 本地只读 MCP 闭环。
> 已知边界：目前说话人仅区分双轨「对方 / 我」（无多人声纹分离），出字为 3–25s VAD 切片粒度，且尚未接入大模型推理与左右分栏工作台。

1. **双轨音频采集与可靠性底座**
   - **默认采集**：macOS 14.2+ `Core Audio Process Tap`（系统音频 = `对方`，仅申请“仅录制系统音频”权限，无录屏权限打扰）+ `AVAudioEngine`（麦克风 = `我`）；支持一键切换纯麦克风单轨模式；
   - **健壮性防线**：内置 5–8 秒零电平看门狗（捕获静默掉帧或权限未在 Sequoia 底部列表勾选）、macOS 15.7.x 建 Tap 重试、蓝牙耳机切换/热插拔重建，以及设置页提供 **`ScreenCaptureKit` 蓝牙 HFP/SCO 兜底开关**；
   - **外放回声防护（Echo Guard）**：自动检测耳机 vs MacBook 扬声器外放；耳机直通保证人声清澈，外放时自动启用跨轨时间+文本相似度去重（绝不使用易破坏蓝牙的 `setVoiceProcessingEnabled`）。
2. **VAD 流式切片、远端 `asr-hub` 队列与本地落盘**
   - 统一 16 kHz Mono，原生 CoreAudio 编码低码率 AAC（`.m4a`，当前固定 32 kbps，可选 WAV）；基于静音停顿与 25–30s 强切上限（含 0.5–1s overlap）实时切片落盘；
   - 设置页配置远端 `asr-hub` 的 `Base URL`、`Provider`（`auto` / `doubao` / `wetype` / `qwen` / `local_whisper`）与可选 `Bearer Token / API Key`（存 macOS Keychain）；
   - 有界持久化异步队列 + 指数退避重试 + 按时间保序回填，支持断网继续录、联网自动补传与 UI 手动重试失败片段；
   - 本机落盘结构（绝不进入 iCloud/Obsidian）：
     ```text
     ~/Library/Application Support/MeetingCopilot/
       └── sessions/
           ├── latest -> YYYYMMDD-HHMMSS_<slug>/
           └── YYYYMMDD-HHMMSS_<slug>/
               ├── meta.json           # 会话元数据、场景模式、音频模式、ASR 配置
               ├── chunks/             # 本机独占分段音频（默认 30 天，清理前提醒）
               ├── bookmarks.jsonl     # ⌥B 人工微书签（时间戳 + 可选关键词）
               ├── transcript.jsonl    # 结构化实时逐字稿与队列状态（断点可恢复）
               ├── transcript.md       # 实时追加活文件（供浮窗与 agy 零延迟读取）
               ├── summary.md          # 会后纪要本地副本
               ├── cards.jsonl         # [P1A] 右侧栏卡片（概念/注意/扩展/问答 + 锚点 + 反馈），供回看与 P1B 纪要
               ├── handoffs/           # [P1A] 每次直抛 Agent 的完整 Prompt（<ts>_<target>.md）
               ├── llm_usage.jsonl     # [P1A] 每次 API 调用的模型与 token 用量（仅观测，不设限）
               └── copilot_threads.json # [P1B] 各网页模型同线程游标与增量水位线
     ```
3. **原生刘海下方 Pill → 固定尺寸双区悬浮窗 + 菜单栏**
   - 菜单栏状态控制（仅运行期间存在，`Cmd+Q` 彻底退出）+ `meetingcopilot://start` URL Scheme（支持 Raycast/Spotlight 1 秒冷启即录）；
   - **默认收起态 Pill**：锚定屏幕顶部正中（刘海/摄像头下方），显示录制时长、双轨电平微条、队列状态点、微书签按钮与快捷触发入口；
   - **展开态固定尺寸 `NSPanel`**（`.nonactivatingPanel` 不抢焦点、支持跨桌面/全屏悬浮、预留基础 `sharingType = .none` 开关）：上方预留 Copilot 结果区（P0 放快捷喂料/剪贴板模板触发区），下方为可折叠实时双轨逐字稿（清晰区分「对方 / 我」配色、时间戳与微书签高亮，向上滚动自动暂停跟随）；
   - **会中智能停录提醒**：双轨持续静音或检测通话释放超过 3–5 分钟，温和横幅提醒「会议已结束？[结束并整理] [继续录制]」，彻底杜绝僵尸录音。
4. **一键微书签（`⌥B`）与智能增量剪贴板**
   - `⌥B` 随时弹出极简无干扰微输入条：直接回车打时间戳红旗，或随手敲 3 个词记录重点，立即写入时间线；
   - 内置**智能增量剪贴板**：维护 `since_last_send` 游标，支持 1 键复制「开场背景」或「上次复制后的新增逐字稿 + 微书签 + 预设指令（找更优解/找坑追问/3分钟速览/待办）」，或「最近 3 分钟滑窗」，零依赖适配任意网页/桌面聊天工具。
5. **本地只读 MCP & `SKILL.md`（直连 `agy` / Claude Desktop / Codex CLI / Gemini CLI）**
   - `Network.framework` 轻量 `127.0.0.1` Streamable HTTP MCP（随应用启停）+ 极轻无常驻 `stdio` CLI 包装（便于 Claude Desktop `.mcpb`、Codex CLI、Gemini CLI 与 `agy` 零成本读取当前与历史会话）；
   - 暴露核心只读工具：`get_live_transcript(since_cursor | last_minutes, speaker)`、`get_bookmarks()`、`get_session_status()`、`search_transcripts(query)`、`list_sessions()`；
   - 随仓库附带面向 `agy` 的 `SKILL.md`，规范化“读实时逐字稿 → 查本地代码库实锤 → 输出简短核查结论”工作流。

---

### 阶段二：P1（✅ 已完成 — P1A 纯 Swift 工作台 + API 侧边栏 + Agent 直抛 → P1B Chrome 伴侣插件 + 会后纪要 + 听悟流式）
> 目标：把 P0 底层录字器升级为真正可投入日常会议的「千问式左右分栏伴随工作台」；先通过 **P1A** 零插件依赖跑通全套本地体验，再通过 **P1B** 补齐 $0 网页版 ChatGPT 同线程回显与会后知识归档闭环。

#### 阶段二 A：P1A（纯 Swift 工作台 + 轻量 API 实时侧边栏 + 划词直抛 `agy` / Herdr / 剪贴板）

1. **窗口形态升级：刘海 Pill ↔ 可缩放左右分栏工作台**
   - **无缝切换与记忆尺寸**：保留默认收起态顶部刘海 Pill（零干扰）；展开态从 P0 写死的 `480×460` 上下浮窗，升级为支持自由拖拽缩放的**左右分栏工作台**（如默认 `900×580`，持久化记忆上次宽高，支持一键折叠/展开右侧栏）；
   - **顶部项目目录绑定器**：会议顶栏提供可选本地仓库/项目目录绑定（支持绑定 **1 个或多个目录**，默认记住上次绑定目录；不绑定也能照常做通用问答），供直抛 Agent 时自动带入工作区上下文；
   - **左栏（实时对话流 & 跨句选中交互）**：按时间轴呈现说话人、时间戳、`⌥B` 微书签与实时文本；支持**跨句框选文字或点击/Shift 多选连续对话块**，选中后即浮出**快慢两档动作条**：
     - **快档一键直发**：`解释` ｜ `找坑` ｜ `问 AI`（P1A 走 API，按钮旁标注实际模型名；P1B 插件在线时自动变为 `丢给 ChatGPT`）｜ `丢给 agy` ｜ `丢给终端 Agent ▾` ｜ `复制带上下文`；
     - **慢档单行追问框**：动作条附带一行可选输入框，默认留空（直接点按钮零输入发送）；想补充具体问题时（如“这和现有 Redis 缓存策略冲突吗？”）输入后回车或点目标即可一并发出；
   - **右栏（实时 AI 辅助侧边栏）**：顶部提供分类过滤标签（`全部` / `概念` / `注意` / `扩展` / `问答`）与一键静音/暂停开关；下方以卡片流展示实时洞察与问答结果，每张卡片绑定源时间点/句子锚点，**点击卡片可高亮回跳左栏对应原话**。
2. **右侧实时侧边栏引擎（轻量 OpenAI-Compatible API + 快慢双节奏）**
   - **通道可选**：快、慢通道各自可选 `API`（默认）或网页模型（ChatGPT / Gemini / DeepSeek / Kimi，P1B 插件就绪后可用）。选网页时**每场会议只开 1 个侧边栏专用会话**持续增量喂料，与 `问 AI / 丢给 ChatGPT` 的问答会话分开；网页失败时本轮回落 API；
   - 在设置页新增 OpenAI-Compatible API 配置（`Base URL`、`Model`、`API Key` 存 macOS Keychain、连通性测试；默认推荐 DeepSeek 等 Flash 级低价模型，**先跑通、暂不设费用上限**，仅把每次调用的 token 用量记入 `llm_usage.jsonl` 并在设置页显示本场累计），并落地 [CopilotBackendProtocol.swift](../Sources/MeetingCopilotCore/ContextHub/CopilotBackendProtocol.swift) 的 API 实现与双节奏调度器：
     - **高频轻量通道（概念解释 & 延伸扩展）**：每 **20–40 秒**（或新增约 80–150 字且在句末边界）增量扫描新逐字稿，自动抽取陌生缩写、专业术语、业务黑话、架构组件或延伸背景，输出精简卡片（`概念`：1 句白话定义 + 与当前讨论语境的关系；`扩展`：方案对比/关联知识延伸）；内置**整场去重表**（同一概念只解释一次，防刷屏）及「无新词静默」门控；
     - **低频深度通道（注意事项 & 主动参谋）**：每 **2–3 分钟**（或受 `⌥B` 微书签加权触发）扫描近期对话，专注发现**需要注意的风险、前提假设冲突、遗漏边界、更优解与值得当场插话的追问**，产出 `注意` 卡片；收起态 Pill 仅在出现高价值 `注意` 信号时亮柔和微提示（`💡`），闲聊完全静默；
     - **右侧栏即时问答（P1A 兜底）**：在 P1B Chrome 插件就绪前（或 Chrome 离线时），点 `解释` / `找坑` / `问 AI` 直接通过轻量 API 在右侧栏流式输出问答卡，保证 P1A 开箱即用；API 模式下单场维护一份轻量多轮消息历史（超预算时滚动截断最早轮次），使追问能接上前文；
     - **卡片降噪与反馈**：卡片支持 `👎 没用` 与 `不再解释此词`；后者写入跨会议的个人「已掌握术语表」（`known_terms.json`），后续会议直接跳过，避免每场都解释 Redis / MQ 之类的熟词；
     - **卡片持久化与延迟预期**：所有卡片带锚点追加写入 `cards.jsonl`（重开会话可回看，P1B 纪要可引用）；受 ASR 切片（5–15s）与扫描节奏叠加影响，`概念` 卡片预期在原话出现后 **30–60 秒**内浮现，`注意` 卡片在 **2–4 分钟**内浮现；
   - **场景 Profile 适配** + **会前文本资料挂载**：支持会前挂载设计文档 / PRD / 简历 / JD / 术语表，自动注入给右侧栏与划词上下文；不同场景自动调节三类卡片的关注权重。
3. **精准上下文打包与「丢给 Agent」三路直抛协议（按次独立新任务）**
   - **精准上下文打包器（Selection Context Packer）**：扩展现有 `SmartDeltaClipboard`，区分两套打包策略：
     - **面向 ChatGPT（同场单线程策略）**：复用会议连续线程，每次仅发送「距上次同步后的增量逐字稿 + 显式高亮标注的 `【焦点选句】`（若选中较早历史句则自动补摘其前后 1 分钟）+ 预设/自定义指令」；
     - **面向 Agent（按次独立自包含任务）**：每次独立打包干净上下文包——① 会议元数据 + 会前资料摘要 + 绑定本地目录列表；② 选句前 1–2 分钟铺垫 + **`【用户选中的焦点原话】`**（含时间戳、说话人、精确 `sequence`）+ 选句后补充 + 区间微书签；③ **本地 MCP 精准锚点**（`session_id`、`focus_sequence_range`、`transcript.md` 路径），提示 Agent 按需调用 `meeting-copilot` MCP 拉取更多上下文并直接查证代码库。
   - **安全落盘交接文件**：每次直抛 Agent 时，先把完整多行 Prompt 原子落盘至 `sessions/<session_id>/handoffs/<timestamp>_<target>.md`，彻底规避 shell 参数转义与超长命令行截断问题，并天然保留投递记录。
   - **投递指令约定（短指令引用文件）**：无论新开窗格还是发往已有 Agent，CLI 只接收一句固定格式的单行短指令（如 `请先完整阅读 <handoff 绝对路径>，按其中【任务】执行`），**绝不把多行上下文直接拼进命令行或 send-keys**；路径统一做单引号转义。
   - **三路目标直抛实现**：
     1. **`丢给 agy`（主入口 — 直接交互接管）**：点击后优先通过 `herdr` 在绑定主项目目录新开独立窗格执行 `agy -i`（多目录时自动附加 `--add-dir <dir>`），并立即切焦点过去查看完整工具调用过程与继续对话；若本机未运行 Herdr，自动回落到系统终端执行同样命令（实现上生成 `handoffs/<ts>_launch.command` 后用 `open` 交给 Terminal 执行，**不走 AppleScript，不触发 macOS「自动化」权限弹窗**）；
     2. **`丢给终端 Agent ▾`（Herdr / Codex / Claude Code / Gemini CLI）**：
        - **默认一键**：在绑定主项目目录新开独立 Herdr 窗格启动预设 CLI（可配置默认 `claude` / `codex` / `agy` / `gemini`）并自动送入上下文包，绝不污染正在干活的既有 Agent；
        - **下拉菜单**：动态调用 `herdr agent list` 列出当前运行中的活跃 Herdr Agent 窗格，支持直接把上下文包发送给某个已在对应仓库工作的现成 Agent；
        - **无 Herdr 自动降级**：若 Herdr 未运行，自动回落为复制结构化上下文包到剪贴板 + 唤起系统终端或目标窗口；
     3. **`复制带上下文`（通用兜底）**：一键复制自包含聚焦上下文包（含 MCP 锚点），兼容任何外部桌面或网页工具。
4. **本地只读 MCP 的 P1 扩展**
   - 新增 `get_cards(kind?, since_cursor?)`（读右侧栏卡片）与 `get_handoff(handoff_id)`（读交接文件全文）；
   - `get_session_status()` 增加 `bound_dirs`（多目录数组，首个为主目录）与 `context_files` 列表，便于 Agent 自行定位仓库与会前资料。

#### 阶段二 B：P1B（独立 Chrome 伴侣插件接网页 ChatGPT + 会后一键终稿纪要 + 音频生命周期）

5. **独立 Chrome 伴侣插件（从 `kimi-copilot-remake` 抽离升级 `web-session` 引擎）**
   - 独立仓库/子模块维护，通过 `ws://127.0.0.1` + 配对 Token（MV3 20 秒心跳保活）与 SwiftUI 主端通信；
   - 复用真实 Chrome 登录态支持 **`chatgpt-web`（主力）、`gemini-web`、`deepseek-web`、`kimi-web`**，实现 **$0 额外 API 费**；
   - **升级单场同线程增量续聊 + 流式回显右侧栏**：接管「丢给 ChatGPT」主通道，单场会议维护同一会话游标（如 ChatGPT `conversation_id` + `parent_message_id`），增量喂料 + 聚焦选句，回答**流式回显在右侧栏问答卡片**中，并附带 **`↗ 去网页续聊`**（`externalUrl`）一键跳浏览器原会话深聊；支持勾选多模型并发对比；伴侣插件离线时自动提示并可一键回落 P1A API 通道。
6. **会后一键零成本终稿纪要、离线精转与 Obsidian 单文件归档**
   - **可选 `qianwen-record` 离线精转补强（按线上/线下区分策略）**：
     - **线上双轨（`dual`）**：针对系统音（`Remote`）混有多位参会人的痛点，支持会后将 `Remote` 轨合并 `.m4a` 直传 OSS 触发千问听悟离线精转，拿回**毫秒级词级时间戳 + 对方多人声纹分离 + 自动章节**，再按时间轴与本机 `Me` 轨（100% 硬标「我」）及 `⌥B` 微书签融合；若希望直接用千问生成整场云端纪要，也支持上传双轨混音版；
     - **线下纯麦（`mic_only`）**：线下会议所有人都在同一路麦克风中，会后直接上传完整单麦 `.m4a` 做全量声纹聚类精转（相比实时流式声纹更稳、不漂移），拿回 `发言人1 / 发言人2 / ...` 与自动章节；强机密会议默认关闭外发，仅走本地/`asr-hub`；
   - 结束录制后 1 键触发：通过伴侣插件文件上传能力（或千问 `note/ai_summary` SSE / API 兜底）将完整 `transcript.md` + `bookmarks.jsonl` + `cards.jsonl` 中未被 `👎` 的高价值卡片喂给长上下文大模型，30 秒产出结构化终稿纪要（会议结论、风险与分歧、Action Items、带 `[HH:mm]` 原话证据引用）；
   - **原子写入 Obsidian Vault 单文件**（含 Frontmatter + 顶部纪要 + 底部折叠完整逐字稿，绝不拷贝音频），并保留跨会议知识复利 `SKILL.md` 工作流。
7. **可选云上真流式 ASR（`qianwen-record` / 官方听悟 OpenAPI 同源接缝，按双轨/纯麦自动适配）与历史音频回测**
   - **线上视频会议（`dual` 双轨）**：P1B 伴侣插件（前期 `opencli qianwen-record ticket --count 2`）换取 **2 张**自包含 `meeting_join_url`，Swift 原生零 Cookie 双路并发直连听悟实时 WS——`Remote` 轨获 600ms 实时字幕 + 对方多人 `speaker_id`（`对方·发言人1/2`），`Me` 轨保持 100% 硬标「我」且完整保留外放 `EchoGuard`；
   - **线下开会（`mic_only` 纯麦）**：仅换取 **1 张**票据（`ticket --count 1`），单路麦克风直推听悟实时 WS，**开箱即得实时多人 `speaker_id`**（直接呈现 `发言人1 / 发言人2 / ...`，彻底解决纯麦模式下所有人全被标成「我」的痛点），且无需 `EchoGuard`；
   - 单场满 2h50m 后台静默换票无缝衔接，避开 3h 硬上限；同时借助 `~/.opencli/clis/qianwen-record/`（`list` / `download` / `ticket` / `transcribe`）拉取千问历史会议 `.mp3` 与离线精转基准稿，建立真实会议离线回测集，定量调优 `EnergyVADChunker`、各 ASR 引擎与右侧栏卡片 Prompt。
8. **本机音频 30 天提醒清理与独立云归档**
   - 本机 `Application Support` 音频切片默认保留 **30 天**，到期清理前应用内**主动提醒确认**（绝不静默删档）；
   - **提醒时机**：仅在会议结束整理完成后或打开设置页时提示，**不在冷启即录路径上弹窗**，避免打断「1 秒开录」；
   - 支持单场/批量将音频打包归档至**独立云盘目录**（如 iCloud Drive 专属音频文件夹，严格隔离于 Obsidian Vault），归档后可释放本机切片空间。

#### P1 验收标准（Definition of Done）

| 阶段 | 功能 | 验收标准 |
| :---: | :--- | :--- |
| P1A | 左右分栏工作台 | Pill ↔ 工作台切换 < 200ms；宽高重启后保持；右栏可折叠；2 小时会议持续滚动不卡顿，录制内存水位仍 < 120 MB |
| P1A | 跨句选中与动作条 | 支持拖选文字与 Shift 多选块；动作条在选中后出现且不抢焦点；追问框留空可直接发送 |
| P1A | 右侧栏卡片 | 用真实技术评审录音回放：`概念` 卡 P50 < 60s、`注意` 卡 P50 < 4min（自原话出现起）；同一概念整场只出现一次；纯寒暄 10 分钟内 0 张 `注意` 卡；点击卡片 100% 回跳到对应原话 |
| P1A | 问 AI / 解释 / 找坑 | 首 token < 3s（Flash 级模型）；流式回显；同场追问能接上前文；API 未配置时按钮降级为 `复制带上下文` 并给出提示 |
| P1A | 丢给 agy / 终端 Agent | Herdr 在线：1 次点击内新窗格启动并自动读取 handoff 文件；Herdr 离线：经 `.command` 在 Terminal 启动；含引号、换行、emoji 的选句 0 转义错误；每次投递在 `handoffs/` 留档 |
| P1A | MCP 扩展 | `get_cards` / `get_handoff` / 多目录 `get_session_status` 有单元测试覆盖 |
| P1B | 侧边栏走网页 | 侧边栏选网页模型时，整场会议所有扫描都落在同一个侧边栏专用会话中，且与问答会话不同；网页失败时本轮自动回落 API |
| P1B | 伴侣插件同线程 | 同一场会议连续 10 次 `丢给 ChatGPT` 落在同一网页会话；`↗ 去网页续聊` 可打开原会话；插件断开 30s 内 UI 提示并可一键回落 API |
| P1B | 会后纪要 | 2 小时逐字稿 60s 内产出纪要；结论 / 风险 / Action Items 均带 `[HH:mm]` 引用；原子写入 Obsidian 且无音频 |
| P1B | 音频清理与归档 | 仅在会后 / 设置页提醒；归档逐文件校验大小后才删本机；归档目录在 Vault 内时拒绝执行 |

#### v1.4.1–v1.5 增量落地（✅ 已完成 — 本地 CLI 引擎、UX 完善、安全加固与长会稳定性）

1. **实时音频与转写稳定性增强**：
   - 麦克风输入设备选择器 + 实时试麦器 + 8 秒零电平看门狗；解耦音频管线与逐轨丢帧遥测（drop telemetry）；
   - 千问/听悟零 Cookie 实时流式 WS（`600ms`）在断流、降级或开启「本场关闭 AI 外发」时，自动读取 `chunks_manifest.jsonl` 回落 `asr-hub` 补传缺失片段；
   - 原生 `AVMutableComposition` 会后离线精转支持按合并音频时长动态计算轮询超时，并支持 `resumeMinutesId` 断点续询云端精转任务。
2. **三大一等 AI 引擎与高信噪比卡片**：
   - 新增 **原生本地 CLI 引擎（`codex` / `claude` / `gemini` / `agy`）**（`LocalCLICopilotBackend`），与轻量 OpenAI-Compatible API、Chrome 伴侣插件网页桥（`protocolVersion: 2` + 严格 `chrome-extension://<pairedId>` Origin 校验）并列，完整覆盖实时侧边栏、划词问答、会后终稿纪要与回放 CLI；
   - 支持「领域词汇表（Domain Glossary）」及 ASR 同音字容错 Prompt；慢通道输出 **`P0 阻断` / `P1 关注`** 优先级并默认上限 **`1`** 张注意卡/轮（按优先级排序择优）。
3. **工作台与 macOS 原生体验**：
   - 原生 `AppIcon.icns`；**3 态布局**（刘海 Pill ↔ 悬浮工作台 ↔ 沉浸最大化 `⌘⇧F`）与 **`📌 置顶浮窗 ↔ 🪟 普通窗口`（`⌘⇧P`）**（普通窗口支持 `⌘Tab` / Dock / Mission Control）；
   - 5 标签分类设置（`音频与转写` / `AI 引擎与卡片` / `词表与上下文` / `工作区与 Agent` / `存储与隐私`）+ 隔离的 `SettingsDraftState`；历史抽屉支持 Finder 定位与安全移入废纸篓；应用内 `1x–20x` 加速实时回放；首次启动就绪引导条；左栏增量 `NSTextStorage` 渲染与独立 `MeetingClockState` 计时状态隔离。
4. **本地隐私与安全纵深加固（Batch 1）**：
   - URL Scheme 默认关闭（需手动开启）+ 入参清洗 + 开录前原生 `NSAlert` 确认弹窗；
   - 本地 HTTP MCP 启用 Bearer Token（Keychain + `0600` `mcp_token`），`/health` 仅返回元数据；
   - `aiEgressDisabled` 纵深防御贯通 MCP / Summarizer / SessionManager 并立即取消在途侧边栏任务；
   - ATS 仅配置 `NSAllowsLocalNetworking`（禁用 `NSAllowsArbitraryLoads`）；`tingwuOfficialJoinURL` 迁移至 macOS Keychain；Prompt 注入数据围栏（`<<<UNTRUSTED_TRANSCRIPT_DATA>>>`）与 `ContextPackLoader` `isRegularFile` FIFO 防护。
5. **长会存储性能与回放压测 CLI（Batch 2）**：
   - O(1) LRU 缓存 `SessionStore` + 2s 防抖 `transcript.md` 落盘 + 原子 `mutateSessionMetadata` + 非阻塞 `nonisolated` 检索；
   - `meeting-copilot-replay` CLI 支持 `--vad-backtest`、`--tingwu-live`、`--sidebar-replay`、`--summary-replay`、`--local-cli`、`--start-seconds`、`--glossary`、`--max-cautions-per-round`、`--cards-out`、`--scripted-sidebar-json`、`--stress-test-2h`、`--long-meeting-bench`。

---

### 阶段三：P2（按需进阶增强）
1. **多说话人分离（Speaker Diarization）与低延迟流式出字**（启用 P1B `qianwen-record` 时已可获得实时 `speaker_id` 与 600ms 级出字；本项指自控 `asr-hub` 链路上的同等能力）：在远端 `asr-hub` 侧补齐多人声纹聚类（区分「说话人 1 / 2 / 3」而非仅「对方 / 我」），前端支持点击说话人标签一键重命名为真实姓名；视需求接入流式 WebSocket ASR 将出字延迟从切片级压缩至近实时逐词；
2. **进阶隐身套件（面向未来被面试/强隐私场景）**：悬浮窗内所有菜单/Tooltip 全 SwiftUI 自绘防子窗泄漏、全局老板键瞬隐（`⌥H`）、一键紧急清屏、点击穿透模式（`⌘M`）与首次隐身自检向导；
3. **按需屏幕视觉上下文**：快捷键区域截屏 + macOS 本地 Apple Vision 免费 OCR（<100ms）与可选架构图/PPT 识图；
4. **快慢双层转写修正**：Fast Path（3–8s 秒出草稿）+ Final Path（30–60s 上下文精修定稿）；
5. **历史会议检索与音频回听**：应用内按关键词定位历史时间戳并点击句子直接回听本机 `.m4a` 切片（当本机仍保留音频时）。

---

## 6. 非功能性需求与资源红线

| 维度 | 目标指标 |
| :--- | :--- |
| **静态常驻内存** | **0 MB**（未开会时不运行，无后台保活守护进程） |
| **2 小时录制内存水位** | 纯 Swift 原生目标 **30–70 MB**，红线 **< 120 MB**（冷启动目标 **< 300 ms**） |
| **实时出字端到端延迟** | 目标 **5–15 秒**（P0 分段模式）；P2 快慢双层优化至 **3–8 秒** |
| **右侧栏卡片延迟（P1A）** | `概念` / `扩展`：原话出现后 **30–60 秒**；`注意`：**2–4 分钟**；问答首 token **< 3 秒** |
| **LLM 调用成本（P1A）** | 个人自用阶段**不设上限**，默认 Flash 级模型；按场记录 token 用量（`llm_usage.jsonl`）供后续评估，产品化前再加单场预算与自动降频 |
| **磁盘与同步占用（2 小时会议）** | 本机 AAC 切片：32 kbps 单轨约 29 MB/2h，双轨上限约 **58 MB**，VAD 跳过静音后通常明显更低（30 天提醒清理 / 可选独立云归档，绝不进 Obsidian）+ 纯文本 Markdown **< 1 MB**（同步至 `md_document`） |
| **稳定性与容错** | 连续录制 **≥ 3 小时**不泄露内存、不丢片；蓝牙切换与远端断网可自动恢复不丢音频 |
| **隐私与安全** | **数据外发范围**：音频默认只发往用户自建的 `asr-hub`，启用 `qianwen-record` 时音频与纪要会留存在用户个人千问空间（私密会议可单场切回 `asr-hub`）；开启 AI 引擎时逐字稿片段发往用户配置的 API / 网页大模型 / 本机 CLI。**v1.5 本地安全基线（已落地）**：`aiEgressDisabled` 纵深防御（同步拦截 MCP / Summarizer / SessionManager 并取消在途侧边栏任务）；所有凭据（含 `tingwuOfficialJoinURL`、MCP Token、WS 桥 Token）存 macOS Keychain；本地 HTTP MCP 启用 Bearer Token（同步 `0600` `mcp_token`，`/health` 仅返回元数据），WS 桥严格校 `chrome-extension://<pairedId>` Origin（`protocolVersion: 2`）；URL Scheme 默认关闭且开录前经清洗与原生确认框；ATS 仅启用 `NSAllowsLocalNetworking`；内置 Prompt 注入数据围栏（`<<<UNTRUSTED_TRANSCRIPT_DATA>>>`）与 `isRegularFile` FIFO 防护。**产品化前补齐**：隐私政策、首次使用外发告知、录音告知/合规提示、敏感词脱敏选项 |

---

## 7. 技术选型（已拍板）

| 模块 | 选定技术方案 | 说明 |
| :--- | :--- | :--- |
| **主端应用与 UI** | 纯 Swift（Swift 6 + SwiftUI + AppKit `NSPanel` / `NSTextStorage` / `NSStatusItem`） | macOS 14.2+ 原生，原生 `AppIcon.icns`，3 态布局（Pill ↔ 悬浮工作台 ↔ 沉浸最大化）+ 置顶/普通窗口切换，增量文本渲染与隔离计时状态，零 Electron/Python 税 |
| **系统音频采集（对方）** | `Core Audio Process Tap` 主力 + `ScreenCaptureKit` 蓝牙 HFP 兜底 | 默认仅需“仅录制系统音频”权限，无录屏弹窗与 DRM 黑屏；配 8s 零电平看门狗与解耦丢帧遥测 |
| **麦克风与去回声** | `AVAudioEngine` + 输入设备选择器/实时试麦器 + 硬件感知外放 Echo Guard | 规避 `setVoiceProcessingEnabled` 蓝牙降质/崩溃坑 |
| **音频切片与编码** | CoreAudio / `AVAudioFile`（16 kHz Mono，AAC `.m4a` 32 kbps，可选 WAV）+ `chunks_manifest.jsonl` | 100% 系统原生零 FFmpeg 依赖；原生 `AVMutableComposition` 合并供会后离线精转 |
| **远端 ASR 对接** | `URLSession` multipart 直连远端 `asr-hub` + 持久化 `Actor` 队列；`TingwuRealtimeClient`（`qianwen-record` / 官方听悟 OpenAPI 600ms 直连 WS + 断流按 `chunks_manifest.jsonl` 自动回落 `asr-hub` 补传 + 离线精转动态超时与续询） | 本机 0 额外 ASR 服务占用，断网落盘补传，私密/无 Chrome 场景自动回落 `asr-hub` |
| **三大 AI 推理通道** | **API**：OpenAI-Compatible 轻量 API（快/慢双模型）<br>**Web Bridge**：独立 Chrome 伴侣插件（`protocolVersion: 2` + 严格配对扩展 Origin）<br>**Local CLI**：原生 `LocalCLICopilotBackend`（`codex`/`claude`/`gemini`/`agy`） | 高频侧边栏秒出、网页订阅 $0 额外 API 费、本机 Coding CLI 零配置复用 |
| **本地 Agent 直抛与 MCP** | `handoffs/*.md` 落盘 + `herdr` / 终端调起 `agy -i` / `claude` / `codex` + `Network.framework` 只读 HTTP（Bearer 鉴权）/ stdio MCP | 会议顶栏可绑定多仓库目录（`cwd` / `--add-dir`），无 Herdr 自动回落剪贴板+终端 |
| **三层存储与压测工具** | `Application Support`（O(1) 缓存 `SessionStore` + 2s 防抖 `transcript.md` + 30 天切片）+ Obsidian `md_document` + 可选独立云盘 + `meeting-copilot-replay` 回放/2h 压测 CLI | 音文彻底解耦，原子替换写 Vault 防 iCloud 冲突副本 |

---

## 8. 产品决策归档表（v1.0 冻结记录 + v1.2 P1A/P1B 全量拍板）

| # | 决策议题 | 最终拍板结论 | 落地阶段 |
| :-: | :--- | :--- | :---: |
| 1 | **产品主轴定位** | 双轨融合：实时 Context Hub + 千问式左右分栏伴随工作台 + 划词直抛 ChatGPT / Agent | P0✅ + P1A/B |
| 2 | **AI 推理通道策略（v1.2 更新）** | **混合双通道**：右侧栏高频「概念/注意/扩展」走轻量 OpenAI-Compatible API 秒出；手动「丢给 ChatGPT」与会后长纪要走独立 Chrome 伴侣插件（复用网页订阅 $0 API 费，插件离线可降级 API） | P1A(API) → P1B(插件) |
| 3 | **线程与上下文策略（v1.2 更新）** | **区分策略**：**ChatGPT** 整场会议复用同一连续线程（增量跟进 + 高亮选句）；**Agent** 按次独立新开任务（自包含背景 + 前后 1–2 分钟铺垫 + 高亮焦点句 + MCP 锚点），不污染主会话 | P1A / P1B |
| 4 | **悬浮窗默认形态（v1.2 更新）** | 保留刘海 Pill 收起态；展开态由 `480×460` 上下浮窗升级为**可缩放左右分栏工作台**（左：对话流与跨句选中；右：卡片流侧边栏，支持点击回跳左栏原话） | P0✅ → P1A |
| 5 | **右侧栏主动分析节奏（v1.2 更新）** | **快慢双通道**：高频（20–40s）抽 `概念` / `扩展`（整场去重、无新词静默）；低频（2–3min + 微书签加权）扫 `注意`（风险/漏坑/插话点，收起态高价值亮 `💡`） | P1A |
| 6 | **屏幕视觉与会前资料** | P0/P1 专注**纯双轨音频 + 会前文本资料挂载 + 多项目目录绑定**，暂不做截屏/OCR（不碰录屏权限） | P0/P1A（视觉放 P2） |
| 7 | **会中人工锚点** | 加入极简**一键微书签 / 3 词速记（`⌥B`）**，加权引导主动参谋与会后纪要 | P0✅ |
| 8 | **隐身与操控力度** | 当前非被面试场景，老板键/点击穿透/全自绘防子窗放 P2；P0/P1 用标准非抢焦点 `NSPanel`（留基础 `.none` 开关） | P0✅（进阶放 P2） |
| 9 | **启停防遗忘 vs 常驻** | 严格 **0 MB 平时零常驻** + 1 秒冷启即录（URL Scheme/Raycast）+ 会中静音/结束智能停录提醒 | P0✅ |
| 10 | **会后纪要与 Obsidian** | App 内一键终稿纪要 + 原子写入 Obsidian 单文件（顶部纪要+底部折叠逐字稿）；跨会议知识沉淀交由 `SKILL.md` + `agy` 按需整理 | P0✅(导出) + P1B(AI纪要) |
| 11 | **选句悬浮条交互（v1.3 更新）** | **快慢两档兼备**：跨句选中后浮出预设直发按钮（`解释` / `找坑` / `问 AI`→P1B 变 `丢给 ChatGPT` / `agy` / `终端 Agent ▾` / `复制`）+ 旁置单行可选追问框 | P1A |
| 12 | **`丢给 agy` 投递方式（v1.2 新增）** | 落盘 `handoffs/*.md` 后，直接新开 Herdr 窗格（无 Herdr 回落系统终端）执行 `agy -i`（自动带入 `cwd` 与 `--add-dir`），立刻切过去看工具调用并交互 | P1A |
| 13 | **`丢给终端 Agent` 投递方式（v1.2 新增）** | 默认一键在绑定目录新开独立 Herdr 窗格跑预设 CLI（`claude`/`codex`/`agy`），下拉菜单支持选择 `herdr agent list` 中的现成活跃窗格；无 Herdr 自动回落剪贴板+唤起终端 | P1A |
| 14 | **本地项目仓库绑定（v1.2 新增）** | 会议顶部支持可选绑定 1 个或多个本地项目目录（记住上次绑定，不绑也可直问），直抛 Agent 时自动带入 `cwd` / `--add-dir` | P1A |
| 15 | **研发里程碑节奏（v1.2 更新）** | **P0✅ → P1A（纯 Swift 工作台 + 轻量 API 侧边栏 + `agy`/Herdr/剪贴板直抛）→ P1B（Chrome 伴侣插件接网页 ChatGPT + 会后纪要与音频归档）→ P2（多人声纹分离/隐身/OCR）** | P1A → P1B → P2 |
| 16 | **API 成本策略（v1.3 新增）** | 个人自用阶段**先跑通不设限**：默认 Flash 级低价模型，仅记录 token 用量；单场预算 / 自动降频留到产品化 | P1A（护栏 P2+） |
| 17 | **隐私合规力度（v1.3 新增）** | 当前个人自用，只做「本场关闭 AI 外发」开关 + 凭据 Keychain；隐私政策、外发告知、录音合规提示留到产品化 | P1A（完整版产品化前） |
| 18 | **Agent 投递指令（v1.3 新增）** | 只向 CLI 传「阅读 handoff 文件」单行短指令；无 Herdr 时用 `open xxx.command` 启动 Terminal，不用 AppleScript | P1A |
| 19 | **侧边栏通道与网页会话（v1.3 新增）** | 快 / 慢通道各自可选 API（默认）或网页模型；走网页时**每场会议 1 个侧边栏专用会话**（不每轮新开），与问答会话分开；同一会话请求串行 | P1A(API) → P1B(网页可选) |
| 20 | **千问录音纪要云上 Provider 与回测闭环（v1.4 新增）** | 经真机实测确认：复用 Chrome 登录态在 `www.qianwen.com` 页面上下文独立 WebCrypto HMAC 开票/传 OSS，支持**双轨并发零 Cookie 直连听悟实时 WS** + **会后离线精转/多人分离/章节/SSE 纪要**；断流/隐私切换时按 `chunks_manifest.jsonl` 自动回落 `asr-hub` 补传，离线精转支持 `AVMutableComposition` 合并、动态超时与 `resumeMinutesId` 续询 | P1B / v1.4✅ |
| 21 | **原生本地 CLI 引擎与三通道并列（v1.5 新增）** | 将 `LocalCLICopilotBackend`（`codex` / `claude` / `gemini` / `agy`）升级为与 API、Chrome 伴侣插件并列的第三一等 AI 通道，统一支撑侧边栏、问答、会后终稿纪要与回放 CLI；搭配领域词汇表、同音字容错 Prompt 及慢通道 `P0/P1` 优先级 + 默认单轮上限 `1` 卡 | v1.5✅ |
| 22 | **本地安全纵深防御默认启用（v1.5 新增）** | URL Scheme 默认关闭并加清洗与原生确认框；HTTP MCP 强制 Bearer Token（Keychain + `0600` `mcp_token`，`/health` 仅元数据）；WS 桥 `protocolVersion: 2` 严格校配对扩展 Origin；`aiEgressDisabled` 纵深覆盖 MCP / Summarizer / SessionManager 及在途侧边栏取消；ATS 仅 `NSAllowsLocalNetworking`；`tingwuOfficialJoinURL` 迁入 Keychain；Prompt 数据围栏与 FIFO 防护 | v1.5✅ |
| 23 | **三态窗口、普通窗口切换与长会性能基线（v1.5 新增）** | 升级 3 态布局（Pill ↔ 悬浮工作台 ↔ 沉浸最大化 `⌘⇧F`）+ `📌 置顶浮窗 ↔ 🪟 普通窗口`（`⌘⇧P`）；采用增量 `NSTextStorage`、隔离 `MeetingClockState`、`SettingsDraftState`、O(1) 缓存与 2s 防抖 `SessionStore`、解耦音频管线丢帧遥测与 2 小时实音压测基线 | v1.5✅ |

---

## 9. 风险与兜底

| 风险 | 影响 | 兜底 / 应对 |
| :--- | :--- | :--- |
| 网页大模型与千问录音私有接口变更或风控（ChatGPT / Gemini / DeepSeek / Kimi / Qianwen Web） | P1B 丢给 ChatGPT、千问开票/离线精转或会后纪要失效 | 结构化报错 + 「重置线程」；对话一键回落 P1A API，ASR 一键回落 `asr-hub` 或零重写切换**官方通义听悟 OpenAPI**（¥0.60/h）；需留意消费端服务条款，产品化时仅走官方商业 API |
| Herdr CLI 接口变动 / 未运行 | 丢给 agy / 终端 Agent 失败 | 调用前探测 `herdr` 可用性；失败回落 `.command` + Terminal；再失败回落剪贴板 |
| Core Audio Process Tap 在新 macOS 版本行为变化 | 对方轨静音或掉帧 | 零电平看门狗 + 重试建 Tap + ScreenCaptureKit 兜底开关 |
| 卡片噪声过高（熟词解释、空洞「注意」） | 分心，最终被关掉 | `NO_INSIGHT` 门控 + 整场去重 + 个人已掌握术语表 + `👎` 反馈；用真实录音回放调 Prompt |
| 侧边栏走网页时消息量大（快通道约 180–360 条/场） | 网页限流、风控或单会话上下文被截断 | 默认 API；设置页提示风险；网页失败本轮回落 API，连续 3 次失败本场改用 API |
| 卡片延迟偏大（30–60s） | 「当场插话」窗口变窄 | 句末边界触发 + 微书签加权；P2 流式 ASR / 快慢双层转写进一步压缩 |
| 仅区分「对方 / 我」 | 多人会议中归因不准，影响「注意」质量 | Prompt 明确说话人粒度限制；P2 多说话人分离 |

---

## 10. 版本记录

| 版本 | 日期 | 主要变更 |
| :-: | :-: | :--- |
| v1.0 | 2026-12-11 | 产品定位、P0/P1/P2 路线与决策 1–10 冻结 |
| v1.1 | 2026-12-11 | 对齐千问/听悟左右分栏形态；划词直抛 ChatGPT / Agent |
| v1.2 | 2026-12-11 | P0 落地；P1 拆为 P1A / P1B；混合双通道；Agent 三路直抛；多目录绑定（决策 11–15） |
| v1.3 | 2026-12-11 | 补 P1 验收标准、风险清单、卡片降噪与持久化、MCP P1 扩展、投递短指令约定、音频提醒时机；P1A 按钮改 `问 AI`；成本与隐私按个人自用定调；侧边栏通道可选 API / 网页，网页模式每场 1 个专用会话（决策 16–19）；修正磁盘估算与码率描述 |
| v1.4 | 2026-12-11 | 纳入实测验证的 `qianwen-record` 云上双层 Provider（Chrome 页面上下文纯 WebCrypto 开票 + 双轨直连听悟实时 WS + 离线 OSS 精转/章节/纪要）与 `opencli` 历史音频回测工具链（决策 20；风控风险已由用户确认接受） |
| v1.5 | 2026-12-12 | 对齐主线已交付能力：P1A/P1B 标记完成；新增原生本地 CLI 引擎（`codex`/`claude`/`gemini`/`agy`）、领域词汇表与 `P0/P1` 单轮上限 `1` 卡；补齐 3 态窗口与 `⌘⇧P` 普通窗口、5 标签设置、`1x–20x` 应用内回放、首次启动引导与历史管理；同步 Batch 1 本地安全纵深加固与 Batch 2 长会稳定性 / 回放压测 CLI（决策 21–23） |
