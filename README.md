# Meeting Copilot

面向 Apple Silicon MacBook 的轻量、私有化、按需运行的 **会议 / 面试实时 AI 副驾驶（Meeting & Interview Copilot）**。

## 定位与边界

- **与 F5 Relay 解耦**：F5 Relay 保持极简常驻，专注日常短语音输入；Meeting Copilot 作为独立软件按需启动，专注 1–2 小时双轨长录制、实时逐字稿与会中 AI 辅助，开完会即 `Cmd+Q` 退出，平时保持 **0 MB 常驻内存**。
- **复用底层 ASR 能力**：不重复造轮子，直接对接现有 `asr-hub`（`/v1/audio/transcriptions` / `/api/transcribe`）及远端推理节点。
- **面向 Agent 开放**：实时落盘 append-only 逐字稿，并支持通过轻量只读本地 HTTP/MCP 供 `agy` 等 Agent 结合本地代码库/文档进行会中实时分析。

## 快速开始（纯 SwiftPM，无需 Xcode.app）

```bash
# 1. 运行全套核心单元测试（Swift Testing）
swift test

# 2. （推荐首次执行一次）创建本机稳定开发证书，防止重编译重置 macOS 系统音频/麦克风权限
#    支持通过 SIGN_IDENTITY 自定义证书名（默认 "MeetingCopilot Dev"，与 bundle-app.sh 一致）
./scripts/setup-signing.sh

# 3. 组装并签名 macOS 原生应用（dist/MeetingCopilot.app，自动生成原生 AppIcon.icns）
./scripts/bundle-app.sh --debug   # 或 --release

# 4. 启动应用（URL Scheme 默认关闭；在「设置 → 存储与隐私」启用后可触发，开录前弹原生确认框）
open dist/MeetingCopilot.app
# open "meetingcopilot://start?mode=dual&title=TechReview"
```

### 会中实时 AI 参谋、硬件刘海双模式与局域网第二屏（v1.5–v1.7）

- **VoiceInk 风格硬件刘海灵动岛 ↔ 标准原生窗口双模式**：
  - **浮窗模式**：空闲收起时完全贴顶隐身入 MacBook 硬件刘海（`y = 0, statusBar + 3`，零下方遮挡），点击刘海或按 `⌥Space` 弹出；录制/演练/收到 P0 预警或提问时，纯黑 `NotchShape` 沿物理刘海左右两侧无缝延展并闪现单行战术预警；
  - **标准普通窗口模式（`⌘⇧P`）**：原生 `NSWindow`（红/黄/绿三键：红键藏窗不中断录音、黄键最小化到 Dock、绿键原生最大化/全屏/分屏）；
  - **隐身提词增强**：支持 `45%–100%` 实时透明度滑块、`⌥M` 鼠标穿透提词模式（`ignoresMouseEvents`，按 `⌥M` 或从菜单栏随时恢复）与防录屏隐藏（`sharingType = .none`）。
- **会中实时 AI 参谋（v1.6 Live Chief-of-Staff）**：
  - **常驻两行参谋指令坞（Tactical Dock）**：一键触发 `💬 怎么回`（`⌥↩`）/ `❓ 犀利追问` / `⏪ 近2分速览` / `💡 找更优解`；底部输入框支持敲 **5 字粗想法回车瞬间扩写 3 条口播论点**，或输入 `/` 调出内建与自定义参谋快令（`/架构挑刺`、`/砍需求`、`/压价防守`、`/反问面试官`）；所有回复严格遵循 0.5 秒扫懂提词格式；
  - **对方提问探测 + 立场/介入度实时切换**：会中可随时切换 5 种参谋立场（`架构评审` / `犀利追问` / `谈判防守` / `面试作答` / `向上汇报`）与 3 档介入强度（`静默手动` / `仅 P0 阻断` / `积极参谋`）；
  - **按需本机 Apple Vision OCR 抓屏（`⌥⇧S`）**：手动按需抓取屏幕文字（自动排除自身浮窗、默认仅传本地 OCR 文字零图片外发，网页桥模式下可选附带同帧压缩原图）。
- **深度上下文与零常驻实战工具（v1.7）**：
  - **会话级纯内存 BM25 知识 RAG**：开会时按需对绑定文档/仓库 Markdown 做标题切片与中英文 BM25 召回，附 `[文件名#标题]` 引用，退出即 0 MB 清零；
  - **人类钉选锚点（Steering Anchors）& 行内改发言人名**：输入栏一键 `📌` 钉住关注议题让慢通道持续盯防；左栏直接重命名发言人并应用到本场全部及后续实时转写；
  - **零成本发言占比微条 & 启动时日历预填**：基于双轨 VAD 实时显示 `我 X% · 对方 Y%`（连续独白 ≥90s 轻提醒）；仅在启动/手动刷新时读取 `EventKit` 自动带出当前会议标题与参会人快选；
  - **会话级局域网手机/iPad 第二屏参谋**：按需生成原生 QR 码与一次性 32 字节随机配对 Token（`HttpOnly; SameSite=Strict` Cookie，会话切换/结束自动吊销，退出即 0 MB 清零），支持线下会议/投屏时在手机端查看实时提词卡与一键触发参谋。
- **三大一等 AI 引擎**（实时侧边栏 / 战术参谋 / 划词问答 / 会后终稿纪要统一支持）：
  1. **轻量 OpenAI-Compatible API**：支持快/慢通道分别配置模型（如 DeepSeek），快通道（20–40s）提炼「概念 / 扩展」、慢通道（150s 或 `⌥B` 微书签）提炼「注意」；
  2. **Chrome 伴侣插件网页桥**：复用真实网页订阅（ChatGPT / Gemini / DeepSeek / Kimi），`protocolVersion: 2` + 严格 `chrome-extension://<pairedId>` Origin 校验 + 移除宽泛 `"tabs"` 权限；
  3. **原生本地 CLI 引擎（`codex` / `claude` / `gemini` / `agy`）**：基于 `LocalCLICopilotBackend` 直接调用本机已登录 Coding Agent CLI，无需额外 API Key。
- **单条 Keychain Vault & 5 标签设置草稿隔离**：全部密钥合并至单条 `secrets_vault_v1` 大幅减少钥匙串授权弹窗；设置页采用 `SettingsDraftState` 支持「放弃更改」；历史抽屉支持 Finder 定位与安全移入废纸篓；支持 `1x–20x` 应用内加速演练回放与麦克风选择器/试麦器。

### P1B 独立 Chrome 伴侣插件（零额外 API 成本复用网页订阅）

```bash
# 1. 构建并校验伴侣插件（与 kimi-copilot-remake 完全解耦）
cd companion-extension && npm install && npm run check

# 2. 在 Chrome 打开 chrome://extensions → 开启「开发者模式」→「加载已解压的扩展程序」
#    选择：companion-extension/.output/chrome-mv3/
#    记录该扩展的 32 位扩展 ID
# 3. 在 MeetingCopilot.app「设置 → AI 引擎与卡片（Chrome 伴侣插件桥接）」填入「已配对扩展 ID」
#    （或首次连接被拦截后点击「信任并填入该扩展 ID」），并复制配对 Token 填入扩展弹窗保存即可连通
#    本地 WS 桥使用 protocolVersion: 2，并严格校验 Origin == chrome-extension://<pairedId>
```

### 实时转写、会后精转、安全加固与真音频回放 CLI（v1.4–v1.5）

- **双通道实时转写与音频可靠性（macOS 14.2+）**：
  - **音频底座**：CoreAudio Process Tap（`macOS 14.2+`）+ 麦克风设备选择器 / 实时试麦器 / 8 秒零电平看门狗 / 解耦音频管线与逐轨丢帧遥测（drop telemetry）。
  - **私密默认**：自控 `asr-hub`（VAD 切片），音频不出自控网络。
  - **千问/听悟云上实时流式（600ms + 多人声纹）**：零 Cookie 直连通义听悟 WebSocket，超长会议 2h50m 静默换票续接；本地 `.m4a` 切片与 `chunks_manifest.jsonl` 同步落盘，断流或开启「本场关闭 AI 外发」时自动依据 `chunks_manifest.jsonl` 回落 `asr-hub` 补传缺失片段；官方听悟 `tingwuOfficialJoinURL` 凭据存 macOS Keychain。
- **会后一键离线精转（多人声纹 + 自动章节）**：基于原生 `AVMutableComposition` 合并本地音频切片上传精转，支持按音频时长动态计算超时与 `resumeMinutesId` 断点续询，回填多人声纹与可折叠章节速览。
- **本地安全与隐私纵深防御（Batch 1）**：
  - **URL Scheme 默认关闭**：需手动开启，入参清洗（长度与控制字符过滤）且开录前弹出原生 `NSAlert` 确认框；
  - **本地 HTTP MCP Bearer Token 鉴权**：Token 存 Keychain 并以 `0600` 写入 `~/Library/Application Support/MeetingCopilot/mcp_token`，`/health` 仅返回元数据；
  - **`aiEgressDisabled` 纵深防御**：开启「本场关闭 AI 外发」后同步拦截 MCP / Summarizer / SessionManager 并立即取消在途侧边栏任务（仅保留纯本地录字与本地 Agent 交接）；
  - **网络与输入防线**：ATS 仅启用 `NSAllowsLocalNetworking`（不使用 `NSAllowsArbitraryLoads`）；Prompt 注入数据围栏（`<<<UNTRUSTED_TRANSCRIPT_DATA>>>`）；`ContextPackLoader` 校验 `isRegularFile` 防 FIFO 阻塞攻击。
- **长会存储与真音频回放 / 压测 CLI (`meeting-copilot-replay`)**：
  - `SessionStore` 采用 O(1) LRU 缓存 + 2s 防抖 `transcript.md` 落盘 + 原子 `mutateSessionMetadata` + 非阻塞 `nonisolated` 检索。
  - 回放与压测 CLI 示例：
  ```bash
  swift run meeting-copilot-replay --audio /path/to/meeting.m4a --vad-backtest
  swift run meeting-copilot-replay --audio /path/to/meeting.m4a --tingwu-live --cleanup
  swift run meeting-copilot-replay --reference /path/to/audio_get.json --sidebar-replay --local-cli codex \
    --start-seconds 0 --glossary /path/to/glossary.txt --max-cautions-per-round 1 --cards-out /tmp/cards.json
  swift run meeting-copilot-replay --reference /path/to/audio_get.json --summary-replay --local-cli claude
  swift run meeting-copilot-replay --scripted-sidebar-json /path/to/script.json --stress-test-2h
  swift run meeting-copilot-replay --audio /path/to/meeting.m4a --long-meeting-bench
  ```

### 连接 `agy` / Claude Code / Codex CLI / Cursor（零常驻只读「回眸 MCP」）

- **首选：无常驻零端口 `stdio` MCP**（App 退出至 0 MB 后依然可跨天按时间范围回溯所有历史会议）：
  - 构建产物：`.build/debug/meeting-copilot-mcp`（打包后位于 `dist/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp`）
  - 在设置页「工作区与 Agent」支持 **一键复制 Codex TOML / Claude Code CLI & JSON / Cursor `mcp.json` / 通用 JSON 配置**，并展示 `0600` 权限的零正文访问审计记录（仅记录时间、通道与工具名，绝不记转写原文与 Token）。
  - 支持 `from_date` / `to_date` / `scenario` / `offset` / `limit` 稳定分页查询。
- **可选：实时 Streamable HTTP MCP**（随 App 运行启停，需 Bearer 鉴权，纯 `stdio` 用户可直接关闭实现零端口监听）：`http://127.0.0.1:47821/mcp`
  - 认证头：`Authorization: Bearer <token>`（Token 存单条 Keychain Vault，并同步以 `0600` 权限落盘于 `~/Library/Application Support/MeetingCopilot/mcp_token`）；`GET /health` 仅返回服务状态元数据。
  - 配套 Agent Skill：[skills/meeting-copilot/SKILL.md](./skills/meeting-copilot/SKILL.md)

## 文档导航

- 产品需求文档（PRD v1.5）：[docs/PRD.md](./docs/PRD.md)
- 竞品与交互方案深度调研（Deep Research）：[docs/DEEP_RESEARCH.md](./docs/DEEP_RESEARCH.md)
- 核心与底座架构设计（Architecture v1.5）：[docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md)
- 工作台、多引擎与双端桥接架构（P1 Architecture v1.5）：[docs/P1_ARCHITECTURE.md](./docs/P1_ARCHITECTURE.md)
