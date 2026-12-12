# Meeting Copilot 核心架构设计（P0 底座 → v1.5 完整架构）

- **版本**：v1.5（基于 v1.0 P0 冻结基线演进，对齐 [docs/PRD.md](./PRD.md) v1.5 与 [docs/P1_ARCHITECTURE.md](./P1_ARCHITECTURE.md) v1.5）
- **日期**：2026-12-12
- **目标工具链**：Apple Silicon macOS 14.2+ / Swift 6（`Package.swift` `platforms: [.macOS("14.2")]` 对齐 `LSMinimumSystemVersion = 14.2`；纯 SwiftPM，无需 Xcode.app）

---

## 1. 工程布局与模块边界（Zero-Xcode SwiftPM Monorepo）

采用纯 **Swift Package Manager (`Package.swift`) + 原生 `.app` 组装脚本**，无 `.xcodeproj` 膨胀、无 Electron/Python 运行时，冷启动目标 `< 300ms`、录制期物理内存 `30–70 MB`、退出即 `0 MB`。

```text
meeting-copilot/
├── Package.swift                       # Swift 6 多目标定义（macOS 14.2+：Core 库 / App / stdio MCP CLI / Replay CLI / Tests）
├── README.md
├── docs/
│   ├── PRD.md                          # 产品需求基线（v1.5）
│   ├── DEEP_RESEARCH.md                # 竞品与交互方案调研
│   ├── ARCHITECTURE.md                 # 本文档（核心底座、安全与稳定性架构 v1.5）
│   └── P1_ARCHITECTURE.md              # 工作台、三通道 AI 引擎与双端桥接架构（v1.5）
├── Sources/
│   ├── MeetingCopilotCore/             # 纯 Swift 领域与基础设施库（无 SwiftUI 依赖，100% CLI 可测）
│   │   ├── Models/                     # SessionMetadata, TranscriptSegment, Bookmark, AppConfig, ScenarioProfile, InsightCard
│   │   ├── Storage/                    # SessionStore (O(1) 缓存+防抖 Actor), KeychainStore, ObsidianExporter,
│   │   │                               # CardStore, KnownTermsStore, AudioRetentionManager
│   │   ├── Audio/                      # CoreAudioProcessTapCapture, ScreenCaptureKitCapture, MicrophoneCapture,
│   │   │                               # AudioPipeline (解耦队列+丢帧遥测), EnergyVADChunker, AudioChunkEncoder, EchoGuard, SilenceMonitor
│   │   ├── ASR/                        # ASRHubClient, TranscriptionQueue, TingwuRealtimeClient, TingwuStreamingSession,
│   │   │                               # QianwenRecordControlPlane, OfflineRefinementService (AVMutableComposition)
│   │   ├── ContextHub/                 # SmartDeltaClipboard, CopilotBackendProtocol, OpenAICompatibleCopilotBackend,
│   │   │                               # LocalCLICopilotBackend, LocalCopilotBridgeServer (WS v2), CopilotSessionManager,
│   │   │                               # SidebarInsightEngine, SelectionContextPacker, ContextPackLoader, AskSessionHistory, PostMeetingSummarizer
│   │   ├── Handoff/                    # AgentHandoffDispatcher (Herdr / .command / 剪贴板)
│   │   └── MCP/                        # MCPProtocolHandler (共享 JSON-RPC 2.0), LocalHTTPMCPServer (Bearer 鉴权)
│   ├── MeetingCopilotApp/              # 纯 SwiftUI + AppKit 主端应用
│   │   ├── App/                        # MeetingCopilotAppDelegate, StatusBarController, URLSchemeRouter, HotKeyManager
│   │   ├── ViewModels/                 # MeetingCoordinator + 隔离的 MeetingClockState / SettingsDraftState
│   │   └── Views/                      # FloatingHUDPanel (3 态 + 置顶/普通窗口), CollapsedPillView, ExpandedHUDView,
│   │                                   # SettingsView (5 标签), Workbench/{WorkbenchView, TranscriptColumnView, SelectableTranscriptTextView, CardStreamView}
│   ├── MeetingCopilotMCP/              # 极轻无常驻 stdio MCP CLI（供 agy / Claude Desktop / Codex / Gemini CLI）
│   │   └── main.swift
│   └── MeetingCopilotReplay/           # 真音频回放、侧边栏/纪要回测与 2h 长会基准压测 CLI
│       └── main.swift
├── companion-extension/                # 独立 Chrome MV3 伴侣插件（protocolVersion: 2，网页大模型 + 千问开票）
├── Tests/
│   └── MeetingCopilotCoreTests/        # 音频/VAD、存储、安全加固、三通道 AI、WS 桥、MCP、听悟与长会稳定性单测
├── Resources/
│   ├── AppIcon.icns                    # 原生 macOS 应用图标
│   └── Info.plist.template             # 权限声明（仅系统音频与麦克风）、LSMinimumSystemVersion=14.2、ATS NSAllowsLocalNetworking
├── scripts/
│   ├── bundle-app.sh                   # swift build → 组装 dist/MeetingCopilot.app + 签名（尊重 SIGN_IDENTITY）
│   ├── setup-signing.sh                # 生成稳定本机开发证书（尊重 SIGN_IDENTITY，防重编译 TCC 权限重置）
│   └── generate-app-icon.swift         # 程序化生成 AppIcon.icns
└── skills/
    └── meeting-copilot/
        └── SKILL.md                    # 面向 agy 的开箱即用会议核查与知识整理 Skill
```

> **独立伴侣插件**：同仓 `companion-extension/` 已作为独立 Chrome MV3 扩展落地（不耦合 `kimi-copilot-remake`），通过 `ws://127.0.0.1:47822/ws`（`protocolVersion: 2` + 配对 Token + 严格 `chrome-extension://<pairedId>` Origin 校验）对接 `LocalCopilotBridgeServer`。

---

## 2. 核心数据流与并发架构（Swift 6 Actors）

```mermaid
flowchart TB
    subgraph RT["实时音频回调线程（零阻塞 / 无磁盘 I/O）"]
        TAP["CoreAudioProcessTapCapture\n(默认) / ScreenCaptureKitCapture"]
        MIC["MicrophoneCapture\n(AVAudioEngine InputNode)"]
    end

    subgraph Core["MeetingCopilotCore (Swift Concurrency Actors)"]
        PIPE["AudioPipelineActor\n16kHz Mono 重采样 + RMS 电平\n+ EnergyVADChunker (5-25s, 0.8s overlap)\n+ SilenceMonitor (3-5min 静音提醒)"]
        ENC["AudioChunkEncoder\n原生 CoreAudio AAC .m4a (32kbps) / WAV"]
        STORE["SessionStoreActor\nApplication Support/MeetingCopilot/sessions/<id>/\nchunks + transcript.jsonl + bookmarks.jsonl + transcript.md + latest"]
        QUEUE["TranscriptionQueueActor\n有界并发(2) + 指数退避重试 + 断网续传\n+ EchoGuard 跨轨时间/文本去重"]
        ASR["ASRHubClient\nPOST /v1/audio/transcriptions + GET /health\nKeychain Bearer Token"]
        MCP_CORE["MCPProtocolHandler (只读 JSON-RPC 2.0)"]
        HTTP["LocalHTTPMCPServer\nNetwork.framework 127.0.0.1:47821"]
        CLIP["SmartDeltaClipboard\nsince_last_send 游标 + Preset Recipes"]
    end

    subgraph UI["MeetingCopilotApp (@MainActor)"]
        COORD["MeetingCoordinator\nObservable 状态树"]
        PILL["刘海下方 Pill ↔ 固定尺寸 NSPanel\n(非抢焦点 / 上区快捷喂料 & P1卡片 / ⌥B 微书签 / 下区折叠逐字稿)"]
        MENU["NSStatusItem 菜单栏 + URLSchemeRouter"]
    end

    TAP -->|Float PCM 缓冲| PIPE
    MIC -->|Float PCM 缓冲| PIPE
    PIPE -->|分段 PCM| ENC
    ENC -->|chunk 文件 + 元数据| STORE
    ENC -->|待转写任务| QUEUE
    QUEUE <--> ASR
    QUEUE -->|保序回填 + EchoGuard 去重| STORE
    STORE --> COORD
    PIPE -->|20Hz 电平 + 静音事件| COORD
    COORD --> PILL
    COORD --> MENU
    COORD --> CLIP
    STORE --> MCP_CORE
    MCP_CORE --> HTTP
```

### 关键并发不变量
1. **音频回调零锁零 I/O 与解耦管线遥测（Batch 2）**：Core Audio `IOProc` 和 `AVAudioEngine` Tap 回调仅拷贝 PCM 帧入轻量有界队列，**解耦**为独立的采音摄取（ingest）、实时 PCM 推流（live PCM）与 VAD 切片交付（chunk delivery）通道，绝不在实时音频线程写盘、申请网络或触碰 `MainActor`；背压发生时有序丢弃并累计逐轨丢帧遥测（`droppedIngestBatches`、`droppedDurationSec`、`droppedLivePCMBatches`、`droppedChunkPayloads`），避免无界内存增长。
2. **有界内存水位与增量 UI 刷新**：音频切片落盘后立即释放原始 PCM 缓冲；`SessionStore` 维持有界 O(1) LRU 缓存（最多 4 场）；左栏 `SelectableTranscriptTextView` 采用 `NSTextStorage` 增量追加与原位替换，1Hz 录制计时独立于 `MeetingClockState`，2 小时会议持续滚动不卡顿。
3. **无后台守护进程**：`NSApplication.applicationWillTerminate` 时按序执行：`停止采音并 flush 尾块 → 释放 Process Tap 句柄 → 关闭 NWListener → 同步刷盘防抖中的 transcript.md 与 meta.json`，确保退出即 **0 MB 常驻** 且不遗留系统紫点。

---

## 3. 双轨音频采集、去回声与容错细节

### 3.1 系统音频采集策略（macOS 14.2+）
定义统一协议 `SystemAudioCaptureProvider`：
- **默认引擎：`CoreAudioProcessTapCapture`**
  - 使用 `CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcessObjectID])` + `AudioHardwareCreateProcessTap` + 私有聚合设备（`AudioHardwareCreateAggregateDevice`），仅触发 macOS **“仅录制系统音频”**（`NSAudioCaptureUsageDescription`），完全不碰录屏权限与 DRM 黑屏。
  - **Sequoia 15.7.x 竞态重试**：创建 Tap 后读取 `kAudioTapPropertyFormat` 若报 `kAudioHardwareBadObjectError`，执行最多 10 次 × 50ms 指数退避重试。
  - **5–8 秒零电平看门狗**：当麦克风或会话活跃但系统轨持续全零样本超过 8 秒时，向 UI 抛出可操作的轻量提示（引导检查 *系统设置 → 隐私与安全性 → 录屏与系统录音* 底部 **“仅录制系统音频”** 列表，或蓝牙通话场景下 1 键切换至 `ScreenCaptureKit` 兜底）。
  - **输出设备热切换恢复**：监听 `kAudioHardwarePropertyDefaultOutputDevice`，在扬声器 ↔ AirPods 切换时自动重建 Tap 与私有聚合设备；暂停/停止时**立即销毁 Tap**，保护 AirPods 在 Mac/iPhone 间的自动切换（Continuity）。
- **蓝牙兜底引擎：`ScreenCaptureKitCapture`**
  - 当蓝牙耳机进入双向 HFP/SCO 通话模式导致 Process Tap 静默掉帧时，可在设置页或看门狗提示栏 1 键切至 `ScreenCaptureKit`（仅采集音频流，最小视频配置 `2×2 @ 1fps` 兼容旧路径）。

### 3.2 麦克风采集与外放 Echo Guard
- **麦克风与设备管理**：`AVAudioEngine` `inputNode` 安装 tap，监听 `AVAudioEngineConfigurationChange` 自动重启；设置页提供**麦克风输入设备选择器**与**实时试麦器**（实时音量电平回显与直连授权引导）；**严禁开启 `setVoiceProcessingEnabled(true)`**（拿不到第三方会议 App 参考信号，且易将 AirPods 降质为 HFP 或引发多声道崩溃）。
- **硬件感知 Echo Guard（Auto / On / Off）**：
  - 自动探测默认输出设备的 `kAudioDevicePropertyTransportType`（内置扬声器 vs 耳机/蓝牙/USB 音频）。
  - 耳机直通默认关闭，保留最高人声清晰度；
  - 检测到内置扬声器外放时自动启用 **跨轨时间 + 规范化文本相似度去重（OpenOats ADR 0002）**：当 `Me`（麦克风）轨刚回填的文本与时间窗重叠（±2.5s）的 `Remote`（系统音）轨文本相似度 ≥ 0.72（归一化去标点 bigram Dice 系数）或被包含时，自动标记为 `echoSuppressed` 并隐藏出活逐字稿，零音质失真、免疫时钟漂移。

### 3.3 VAD 流式切片与编码
- 每条音轨（`remote` / `me`）独立运行一个 `EnergyVADChunker` 实例：
  - 目标格式：16 kHz / Mono Float32；
  - 帧长 20ms（320 samples），自适应底噪估计 + 语音活动门限；
  - **切分参数**：
    - 最短有效语音：`1.2s`（短于此的纯噪声/单字气口丢弃，减少无意义远端请求）；
    - 静音切分停顿：`0.85s`（且已累计语音 ≥ `3.0s` 时切分，保证 5–15s 实时出字）；
    - 最大硬切上限：`25.0s`（连续长发言强制切分，避免转写延迟飙升）；
    - 首尾重叠（Overlap）：保留前段尾部 `0.6s` PCM 供衔接，防切词；
    - 停止/暂停时自动 **Trailing-Speech Drain**，完整 flush 最后一段语音。
- **原生编码器 `AudioChunkEncoder`**：
  - 默认 `AVAudioFile` / `ExtAudioFile` 输出 **AAC `.m4a`（16 kHz Mono，32 kbps）**，15s 仅 ~60 KB，2 小时约 20–30 MB；
  - 可配置切回 **16 kHz 16-bit PCM `.wav`**（远端 `asr-hub` 无需调用 ffmpeg 直接解码，延迟极低）。

---

## 4. 本地三层存储与文件契约

### 4.1 目录布局
- **运行态与默认本机存储（绝不进 iCloud/Obsidian，目录权限 `0700`）**：
  `~/Library/Application Support/MeetingCopilot/`
  - `config.json`（非敏感偏好设置；所有 Token 与 `tingwuOfficialJoinURL` 均存 macOS Keychain）
  - `mcp_token`（`0600` 原子写入，供本机 MCP 客户端读取 Bearer Token）
  - `known_terms.json`（跨会议「不再解释」熟词表）
  - `sessions/latest`（原子更新软链，始终指向当前或最近一场会话目录）
  - `sessions/YYYYMMDD-HHMMSS_<slug>/`
    - `meta.json`（经原子 `mutateSessionMetadata` 更新）
    - `chunks/<seq>_<track>.m4a`（或 `.wav`）
    - `chunks_manifest.jsonl`（Append-only 切片时间轴清单，供听悟断流自动回落 `asr-hub` 补传与 `AVMutableComposition` 离线合并）
    - `transcript.jsonl`（Append-only 结构化事件日志，含状态更新便于崩溃恢复）
    - `bookmarks.jsonl`（`⌥B` 微书签记录）
    - `transcript.md`（按时间戳有序的活文件，2s 防抖合并后原子替换写入）
    - `cards.jsonl` / `llm_usage.jsonl` / `handoffs/` / `copilot_threads.json` / `summary.md`

- **长会存储性能优化（Batch 2，`SessionStore`）**：
  - **O(1) 内存缓存**：LRU 缓存最多 4 场活跃会话的 metadata / segments / bookmarks，消除高频追加时的全量 JSONL 重读；
  - **2 秒防抖写盘**：`transcript.md` 渲染写入按 `markdownDebounceSeconds = 2.0` 合并防抖，并在停录、导出或退出前显式 flush；
  - **原子元数据变更**：`mutateSessionMetadata` 在 Actor 内串行完成「读 → 改 → 原子落盘 → 更新缓存」，避免并发覆盖；
  - **非阻塞检索**：`searchTranscripts` 标为 `nonisolated` 在后台扫描磁盘，不阻塞 `SessionStore` Actor 的实时写入热路径。

### 4.2 核心 Schema

**`meta.json`**
```json
{
  "sessionId": "20261211-225000_architecture-review",
  "title": "Architecture Review",
  "scenario": "tech_review",
  "audioMode": "dual",
  "captureEngine": "process_tap",
  "asrProvider": "auto",
  "startedAt": "2026-12-11T14:50:00Z",
  "endedAt": null,
  "status": "recording",
  "audioRetentionDays": 30,
  "audioArchivedPath": null
}
```

**`transcript.jsonl`（每行一条 JSON，按 `chunkId` 幂等合并最新状态）**
```json
{"chunkId":"00012_remote","sequence":12,"speaker":"remote","startOffsetSec":142.4,"endOffsetSec":153.8,"audioFile":"chunks/00012_remote.m4a","status":"done","text":"这里缓存穿透如果走布隆过滤器，重建成本怎么控制？","provider":"doubao","attempts":1,"echoSuppressed":false,"updatedAt":"2026-12-11T14:52:35Z"}
```

**`bookmarks.jsonl`**
```json
{"id":"bm_01","offsetSec":155.0,"note":"布隆过滤器重建成本","createdAt":"2026-12-11T14:52:37Z"}
```

### 4.3 Obsidian 单文件渲染与原子落盘（P0 备好核心生成器，P1 自动触发）
- 写入 `md_document`（或用户自选 Obsidian Vault 子目录）时，统一先写同目录 `.tmp` 再 `replaceItemAt` 原子替换，绝不高频追加，规避 iCloud Drive 冲突副本；
- 单场单文件格式：YAML Frontmatter（含 `type: meeting`、`session_id`、`scenario`、`date`、`duration_min`、`tags`）+ 顶部纪要/微书签 + 底部折叠 Callout（`> [!quote]- 完整逐字稿（点击展开）`），**绝不拷贝音频文件进 Vault**。

---

## 5. 远端 `asr-hub` 集成与持久化队列

- **主转写接口**：`POST {baseURL}/v1/audio/transcriptions`（`multipart/form-data`：`file`、`model=<provider>`、`response_format=json`；配置了 Token 时附带 `Authorization: Bearer <token>`）。
- **连通性检查**：`GET {baseURL}/health`（校验 `status == "ok"` 且 `asr_enabled == true`，回显远端可用 `enabled_providers`）。
- **关键容错细节（已对照 `asr-hub/src/asr_hub/server.py` 核实）**：
  - 当远端返回 HTTP `502` 且错误体包含 `"Empty transcription result"` 时，判定为静音/无有效语音片段，直接标为 `skippedEmpty` 不再重试；
  - 网络超时 / 5xx / 429 触发指数退避重试（`2s → 5s → 15s → 30s → 60s`），超限标为 `failed` 并持久化至 `transcript.jsonl`；
  - 联网恢复或用户在浮窗点击「重试失败片段」时，自动从 `chunks/` 重新入队并按 `startOffsetSec` 顺序回填重渲染 `transcript.md`。

### 5.1 P1B 云上流式与离线精转扩展：`qianwen-record`（听悟同源协议，已真机实测）

通过「**控制面与数据面彻底分离**」架构，复用用户现有 Chrome 登录态零成本接入千问录音纪要（`ai-note.qianwen.com` + `workspace-res.qianwen.com` + 阿里云听悟实时 WS），同时保留与**官方通义听悟 OpenAPI**（¥0.60/h）的零重写切换接缝：

- **控制面（Chrome 页面上下文 / 独立纯 WebCrypto HMAC，零 webpack 耦合）**：
  - 在 `https://www.qianwen.com/` 页面上下文（P1B 伴侣插件 `MAIN`-world RPC，前期已落地为本地私有适配器 `~/.opencli/clis/qianwen-record/`）读取 `localStorage["_qk_busc_info_v1qwen_web"]` 中的 `qwen_note_api` / `workspace_api` 一次性盐池（每个 `eo-clt-sacsft` 严格单次有效，剩余 ≤ 20 时调 `https://sec.qianwen.com/security/external/access/refresh` 自动补盐），配合 `sec.qianwen.com/api/calibration/getMillisTimeStamp` 校时完成 HMAC-SHA256 签名；
  - 不直接打开 `/record`，避免前端挂载时自动新建空白草稿。
- **实时流式数据面（`TingwuRealtimeClient`，原生零 Cookie 直连，按 `RecordingMode` 自动分流）**：
  - **线上视频会议（`RecordingMode.dual`）**：控制面换取 **2 张**票据（`minutes/launch` + `audio/task/create` ×2，已实测双路并发同时建连推流均返回 `20000000` 且未触发 `43040001`），分别服务 `Remote`（系统音频 → 输出 `对方·发言人N`）与 `Me`（麦克风 → 100% 硬标「我」并保留外放 `EchoGuard`）；
  - **线下会议（`RecordingMode.micOnly`）**：仅换取 **1 张**票据，单路麦克风直推听悟实时 WS，直接以声纹 `speaker_id` 呈现 `发言人1 / 发言人2 / ...`（不再全部标为「我」），零 `EchoGuard` 开销；
  - 原生 Swift 客户端**零 Cookie、零自定义 Header**直连 `wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?...`，发送标准 NLS `SpeechTranscriber` `StartTranscription`，按 16kHz Mono Int16 PCM（160ms = 5120B 切为 5×1024B 二进制帧）实时推流（实测 213–250ms 完成握手、622–1337ms 首字中间态），接收 `SentenceEnd`（定稿 + 实时 `speaker_id`）；`TranscriptSegment` 后续新增可选 `speakerLabel: String?` 字段以兼容双轨硬标与多人声纹标；
  - 单场 3 小时上限规避：录制满 2h50m 时后台静默换票无缝衔接，结束时调 `audio/task/finish`；
  - **断流/隐私切换自动回落补传（Batch 2）**：本地切片持续写入 `chunks/` 与 `chunks_manifest.jsonl`；当听悟实时流断连、降级或开启「本场关闭 AI 外发」时，自动从 `chunks_manifest.jsonl` 定位漏转时间窗并回落 `asr-hub` 补传回填，保证长会逐字稿连续完整。
- **会后离线精转、章节与历史音频回测数据面（`OfflineRefinementService`）**：
  - **原生音频合并**：优先按 `chunks_manifest.jsonl` 发现并排序切片，使用原生 `AVMutableComposition` + `AVAssetExportSession`（`AVAssetExportPresetAppleM4A`）合并单轨/双轨 `.m4a`，零 FFmpeg 依赖；
  - 音频上传：控制面调 `workspace-res.qianwen.com` `/1/oss_token`（`< 10 MB`）或 `/1/material/partupload/*`（`≥ 10 MB`），由本地原生进程直接 `PUT` 阿里云 OSS（不经浏览器桥搬运大文件），再经控制面 `/1/oss/callback` 拿到 `material_cdn_url`；
    - `dual` 模式默认上传合并后的 `Remote` 轨精转多人声纹再与本地 `Me` 轨按时间轴归并（保留 100% 精准「我」；若需千问直接生成整场云端纪要则上传双轨混音）；
    - `mic_only` 模式直接上传完整单麦音频做全局离线声纹聚类，彻底修正实时流式开头可能出现的说话人漂移；
  - **动态超时与任务续询（Batch 2）**：轮询超时根据合并音频时长动态计算（长会不误超时），并支持传入 `resumeMinutesId` 跳过本地合并与重复上传，直接续询已有云端离线精转任务；
  - 最短离线精转序列（已实测）：`minutes/launch` → `audio/task/create` → `audio/task/mark_as_finished`（`drop_audio: false`）→ `audio/task/transcription`（传 `backup_audio_url`）→ 轮询 `GET /api/qianwen_note/audio/get`（内联返回 `transfer_task.transfer_info.paragraphs[]` 词级毫秒时间戳/说话人标签与 `chapter_task.chapter_info[]`）→ 按需拉取 `GET /api/qianwen_note/note/ai_summary` SSE；
  - 历史音频回测：`aide.qianwen.com/assistant/digital/history/works/pagingList`（`workCodes: ["ai_note_minute"]`）列表 + `audio/download`（去掉 `uc_param_str` 补公共参数并携浏览器 Cookie 分块下载 `.mp3`）+ `audio/get` 基准稿，通过 `opencli qianwen-record list|download|ticket|transcribe` 与 `meeting-copilot-replay` 驱动离线回测；
  - 隐私与兜底：千问链路会将音频与纪要留存在个人千问空间；强机密会议或未开启 Chrome 时自动切回纯自控 `asr-hub` / 本地引擎；官方听悟直连 `tingwuOfficialJoinURL` 凭据迁移至 Keychain 存储。

---

## 6. UI 交互架构：三态工作台（Pill ↔ 悬浮工作台 ↔ 沉浸最大化）与普通窗口模式

- **应用模式与图标**：默认 `LSUIElement = true`（附带原生 `AppIcon.icns`），仅运行期驻留菜单栏与工作台窗口，`Cmd+Q` 彻底退出；切换到 **🪟 普通窗口** 时自动切为常规激活态以支持 **`⌘Tab` / Dock / Mission Control**。
- **窗口配置（`FloatingHUDPanel: NSPanel`）**：
  - **置顶浮窗模式（`📌 置顶浮窗`，默认）**：`.nonactivatingPanel`、`level = .floating`、跨桌面与全屏悬浮；
  - **普通窗口模式（`🪟 普通窗口`，`⌘⇧P` 一键切换）**：`level = .normal`，支持 `⌘Tab` 切换、Dock 唤起与 Mission Control 平铺管理，适合长时间沉浸复盘或大屏并排办公；
  - `sharingType`：设置页提供基础开关（默认 `.readOnly` / 可选 `.none` 尽力隐藏）。
- **三态布局切换（零抖动，跨重启记忆尺寸）**：
  1. **收起态刘海 Pill（`368 × 40 pt`，锚定顶部刘海下方）**：录制状态点、独立 `MeetingClockState` 计时器、双轨微型电平条、待转写/告警状态点、快捷微书签（`⌥B`）、展开/收起按钮（`⌥Space`）与高价值 `💡` 提醒徽标；
  2. **展开态悬浮左右分栏工作台（默认 `900 × 580 pt`，最小 `640 × 420 pt`）**：左栏实时逐字稿（增量 `NSTextStorage` 渲染，支持选块/划词双模式与动作条），右栏实时卡片流（`全部 / 概念 / 注意 / 扩展 / 问答`）与离线精转/终稿纪要入口；顶栏集成场景切换、目录绑定、首次启动就绪引导条、历史抽屉（Finder 定位与安全移入废纸篓）、应用内 `1x–20x` 加速实时回放与「本场关闭 AI 外发」开关；
  3. **沉浸最大化态（`⌘⇧F`）**：铺满当前屏幕可用工作区，支持一键还原至展开浮窗或普通窗口。
- **5 标签分类设置（`SettingsView`）**：拆分为「音频与转写 / AI 引擎与卡片 / 词表与上下文 / 工作区与 Agent / 存储与隐私」5 个标签页，并采用隔离的 `SettingsDraftState` 管理未保存草稿，避免编辑设置触发主工作台重绘。

---

## 7. Context Hub 接口规范（智能增量剪贴板 + 只读 MCP + P1 接缝）

### 7.1 智能增量剪贴板（`SmartDeltaClipboard`）
- 维护当前会话的 `lastCopiedSequence` 游标：
  - **首次（Bootstrap）或点击「复制开场背景」**：打包场景角色设定 + 会议主题 + 会前文本上下文 + 精炼输出约束；
  - **点击任意预设（`找更优解` / `找坑追问` / `3分钟速览` / `提炼待办`）或「复制增量」**：仅提取 `sequence > lastCopiedSequence` 的新增双轨逐字稿 + 期间微书签 + 对应精炼指令，写入 `NSPasteboard` 并推进游标；
  - **点击「滑窗 3m」**：忽略游标，直接复制最近 3 分钟逐字稿 + 微书签，适合临时粘贴到新开的聊天窗。

### 7.2 本地只读 MCP（共享 `MCPProtocolHandler`，Batch 1 安全加固）
双传输共享同一套只读协议实现，默认绝不暴露写入能力，且遵守会话级 `aiEgressDisabled` 隐私护栏：
1. **实时 Streamable HTTP MCP**：随主端 App 启动，基于 `Network.framework` (`NWListener`) 仅绑定 `127.0.0.1:47821`（可配置端口）：
   - **Bearer Token 鉴权**：启动时从 Keychain 加载/生成随机 Token 并原子写入 `~/Library/Application Support/MeetingCopilot/mcp_token`（权限 `0600`）；`POST /mcp` 与 `GET /v1/transcript/live` 强制常量时间校验 `Authorization: Bearer <token>`（缺失或错误返回 `401 Unauthorized` + `WWW-Authenticate: Bearer`）；
   - **`GET /health` 仅返回元数据**：只回传 `{ok, status, service, readonly, port, auth_required}`，绝不泄露会话标题、路径或逐字稿内容；
   - **`aiEgressDisabled` 拦截**：开启「本场关闭 AI 外发」时，MCP 读取当前会话数据返回 `403` / 拦截提示。
2. **无常驻 `stdio` MCP CLI (`meeting-copilot-mcp`)**：
   - 直接读取本机 `~/Library/Application Support/MeetingCopilot/sessions/`，**即使主端 App 已彻底退出（0 MB 常驻），`agy` / Claude Desktop / Codex CLI / Gemini CLI 仍可零成本检索历史与刚结束的会议！**
3. **暴露的只读工具（P0 + P1 完整集）**：
   - `get_live_transcript(last_minutes?, since_sequence?, speaker?)`
   - `get_bookmarks(session_id?)`
   - `get_session_status()`（含 `bound_dirs`、`context_files`、`sidebar_paused`、`ai_egress_disabled`）
   - `search_transcripts(query, session_id?, limit?)`
   - `list_sessions(limit?)`
   - `get_cards(kind?, since_cursor?, limit?)`、`get_handoff(handoff_id)`（限定 `handoffs/` 防路径穿越）

### 7.3 P1 独立伴侣插件与主动参谋预留接缝
在 `MeetingCopilotCore/ContextHub/CopilotBackendProtocol.swift` 预留清晰抽象：
- `CopilotBackend`：定义 `sendDelta(sessionId, threadCursor, prompt, providers)` 返回 `AsyncThrowingStream<CopilotStreamEvent, Error>`（支持多模型并发流式事件与 `externalUrl` 回传）；
- `ProactiveRadarSignal`：定义「无事静默（`.noOp`）」与「高价值插话建议（`.insight(title, bullets, targetTimestamp)`）」契约，供 P1 伴侣插件（`ws://127.0.0.1`）直接插入而无需改动 P0 采集与存储核心。

---

## 8. 权限、签名、URL Scheme 与安全加固（Batch 1）

- **权限最小化与 ATS（`Resources/Info.plist.template`）**：
  - `LSMinimumSystemVersion = 14.2`（与 `Package.swift` `.macOS("14.2")` 对齐）；
  - `NSMicrophoneUsageDescription`：采集「我」的麦克风音轨；
  - `NSAudioCaptureUsageDescription`：通过 macOS Core Audio Process Tap 采集「对方」的系统音频（不申请录屏权限）；
  - `NSAppTransportSecurity` 仅配置 `NSAllowsLocalNetworking = true`（严格不使用 `NSAllowsArbitraryLoads`）；
  - `LSUIElement = true` + `CFBundleIconFile = AppIcon`（原生 `AppIcon.icns`）。
- **URL Scheme 安全默认与确认流**：
  - `meetingcopilot://` 注册支持 `start` / `stop` / `bookmark`，但设置项 `launchToRecordURLSchemeEnabled` **默认关闭**；
  - 启用后由 `URLSchemeRouter` 对入参清洗（剥离控制字符、`title ≤ 120`、`note ≤ 300`），触发 `start` 开录前强制弹出原生 `NSAlert` 确认框（告知模式、标题与当前 ASR 通道），防止恶意网页静默拉起录音。
- **纵深防线与抗注入**：
  - **`aiEgressDisabled` 全链路拦截**：同时覆盖 `MCPProtocolHandler`、`PostMeetingSummarizer`、`CopilotSessionManager`，并在切换开启时立即取消在途 `SidebarInsightEngine` 推理任务（纯本地 Agent 直抛仍允许）；
  - **凭据全部入 Keychain**：API Key、asr-hub Token、MCP Token、WS 桥 Token 与官方听悟 `tingwuOfficialJoinURL` 全部迁移/存至 Keychain，落盘 `config.json` 时清空明文字段；
  - **Prompt 注入数据围栏 & 文件安全**：所有发往大模型的外部逐字稿/会前资料均包裹 `<<<UNTRUSTED_TRANSCRIPT_DATA>>>` … `<<<END_UNTRUSTED_TRANSCRIPT_DATA>>>` 数据围栏并转义内嵌边界串；`ContextPackLoader` 加载前校验 `.isRegularFileKey`，防御命名管道（FIFO）阻塞挂死。
- **稳定签名（防开发期 TCC 权限重置）**：
  - `scripts/setup-signing.sh` 与 `scripts/bundle-app.sh` 统一尊重 `SIGN_IDENTITY` 环境变量（默认 `"MeetingCopilot Dev"`），自动生成/复用登录钥匙串签名证书，打包出含原生 `AppIcon.icns` 的 `dist/MeetingCopilot.app`（无证书时降级 ad-hoc `-` 并提示运行 `setup-signing.sh`）。

---

## 9. 回放、评测与长会压测 CLI（`meeting-copilot-replay`）

独立可执行目标 `Sources/MeetingCopilotReplay/` 复用 `MeetingCopilotCore` 全部真实链路，用于定量评测 VAD、听悟流式、侧边栏 Prompt、会后纪要与 2 小时稳定性：
- **核心模式**：`--vad-backtest`（VAD 切片回测）、`--tingwu-live`（真音频实时推流听悟 WS，配合 `--cleanup` 自动清理）、`--sidebar-replay`（按基准稿回放快/慢双通道卡片）、`--summary-replay`（会后终稿纪要回测）、`--stress-test-2h`（2 小时高密度脚本压测）、`--long-meeting-bench`（2 小时真实音频端到端性能与内存基准）；
- **引擎与调优参数**：`--local-cli <codex|claude|gemini|agy>`（支持 `--local-cli-model` / `--local-cli-timeout`）、`--start-seconds <sec>`、`--glossary <path>`（领域词汇表）、`--max-cautions-per-round <n>`（默认 `1`）、`--cards-out <path>`、`--scripted-sidebar-json <path>`。
