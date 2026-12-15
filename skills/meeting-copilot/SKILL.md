---
name: meeting-copilot
description: Start/stop Meeting Copilot recordings on demand via local CLI or MCP, read live or past transcripts/bookmarks/cards, push live insight cards to the macOS notch/sidebar HUD, cross-check technical claims against local codebases, and synthesize structured meeting notes or Obsidian knowledge updates.
---

# Meeting Copilot Skill

Use this skill when the user wants to start/control a meeting or is in a live/recent meeting recorded by **Meeting Copilot** on macOS and asks you to:
- Cold-start Meeting Copilot and begin a new recording session bound to the current workspace (`--dir "$PWD"`)
- Check what was just discussed, push a high-signal card to the notch/sidebar HUD, or verify a claim against a local repository
- Spot architectural risks, edge cases, or better solutions during a tech review
- Inspect `⌥B` micro-bookmarks and find supporting code evidence (files + line numbers)
- Synthesize structured meeting minutes or cross-meeting updates for Obsidian (`md_document`)

## 1. Data Sources (Strictly Read-Only)

Meeting Copilot stores all runtime session artifacts locally under:
`~/Library/Application Support/MeetingCopilot/`

### Privacy Gate (`ai_egress_disabled`) — Mandatory Rule
Before reading or processing any session's content with a remote/cloud LLM, inspect `get_session_status(session_id?)` (MCP/HTTP response key: `ai_egress_disabled`) or the on-disk metadata file `sessions/<id>/meta.json` / `sessions/latest/meta.json` (disk JSON key: `aiEgressDisabled`).
- **MUST**: When `ai_egress_disabled: true` (MCP/HTTP responses) or `"aiEgressDisabled": true` (`meta.json` on disk) is observed on a session, agents **MUST NOT** read, bypass, or upload that session's transcript, bookmarks, sidebar cards, handoffs, or notes to any remote LLM (neither via MCP tools, HTTP endpoints, nor direct local file reads). Stop immediately and inform the user that AI egress is disabled for that session.
- **Fail-Closed Verification**: If the target session's privacy flag **cannot be verified** (e.g., `sessions/<id>/meta.json` or `sessions/latest/meta.json` is missing/unreadable, or `get_session_status` is unavailable), agents **MUST stop and refuse to read** any transcript, bookmark, card, or handoff content rather than proceeding blindly.

### Preferred (Zero-MCP): Direct `meeting-copilot` CLI
When `meeting-copilot` is available on `PATH` (symlinked to `/Applications/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp`), prefer calling it directly via Bash — **no global MCP server needed**, works offline at 0 MB, and enforces the exact same `ai_egress_disabled` gate and metadata-only audit log:
- **Status & privacy check**: `meeting-copilot status [--session-id <id>]`
- **Live / recent transcript**: `meeting-copilot tail [--last-minutes 5] [--since-sequence N] [--speaker remote|me] [--session-id <id>]`
- **Search transcripts across meetings**: `meeting-copilot search "<query>" [--from-date YYYY-MM-DD] [--to-date YYYY-MM-DD] [--scenario <profile>] [--limit 20]`
- **List recent sessions**: `meeting-copilot sessions [--limit 10] [--from-date YYYY-MM-DD] [--scenario <profile>]`
- **Cards & bookmarks**: `meeting-copilot cards [--session-id <id>] [--kind caution]` / `meeting-copilot bookmarks [--session-id <id>]`
- **Lossless batch speaker relabeling**: `meeting-copilot relabel-speakers [--session-id <id>] (--plan <file|-> | --raw-speaker <raw>|--from-seq <n> [--to-seq <n>]|--chunk-id <id> --to <name>|--reset-raw) [--dry-run]`

### Alternative: Local Read-Only MCP Tools
When the `meeting-copilot` MCP server is connected (either via standalone `meeting-copilot-mcp` stdio CLI — works even when the GUI app is quit at 0 MB — or via `http://127.0.0.1:47821/mcp` with `Authorization: Bearer` while recording), prefer these 7 read-only tools:

1. `get_session_status(session_id?)` — Check active/latest session title, status, segment counts, `transcriptMarkdownPath`, `bound_dirs` (first entry is primary directory), `context_files`, `sidebar_paused`, and `ai_egress_disabled`.
2. `get_live_transcript(last_minutes?, since_sequence?, speaker?, session_id?)` — Pull recent dual-track utterances (`remote` = 对方, `me` = 我) plus matching bookmarks.
3. `get_bookmarks(session_id?)` — Pull human-anchored `⌥B` micro-bookmarks (treat these as highest-priority focus points).
4. `get_cards(session_id?, kind?, since_cursor?, include_downvoted?, limit?)` — Pull real-time sidebar cards (`concept` / `caution` / `extension` / `qa`) from `cards.jsonl` with feedback patches merged (downvoted cards excluded by default).
5. `get_handoff(handoff_id, session_id?)` — Read the full self-contained Markdown handoff packet stored under `sessions/<id>/handoffs/<handoff_id>`.
6. `search_transcripts(query, session_id?, limit?)` — Search across current or past meetings for keywords, APIs, or decisions.
7. `list_sessions(limit?)` — Discover recent meetings sorted newest-first.

### Zero-Setup Direct File / HTTP Fallbacks
If MCP is not wired in the current client, **first** verify `~/Library/Application Support/MeetingCopilot/sessions/<id>/meta.json` (or `sessions/latest/meta.json`) is readable and does not set `"aiEgressDisabled": true` (or `get_session_status` reports `ai_egress_disabled: false`). If the flag is `true` or cannot be verified, **stop and refuse to read** any transcript, bookmark, card, or handoff content:
- **Session metadata / privacy gate**: read `~/Library/Application Support/MeetingCopilot/sessions/<id>/meta.json` or `~/Library/Application Support/MeetingCopilot/sessions/latest/meta.json` (disk JSON key: `aiEgressDisabled`; MCP/HTTP response key: `ai_egress_disabled`)
- **Latest live transcript**: read `~/Library/Application Support/MeetingCopilot/sessions/latest/transcript.md`
- **Bookmarks**: read `~/Library/Application Support/MeetingCopilot/sessions/latest/bookmarks.jsonl`
- **Sidebar cards**: read `~/Library/Application Support/MeetingCopilot/sessions/latest/cards.jsonl`
- **Agent handoff packets**: read `~/Library/Application Support/MeetingCopilot/sessions/latest/handoffs/*.md`
- **HTTP MCP JSON-RPC** (requires `0600` bearer token from `mcp_token`):
  `curl -s -X POST "http://127.0.0.1:47821/mcp" -H "Content-Type: application/json" -H "Authorization: Bearer $(cat ~/Library/Application\ Support/MeetingCopilot/mcp_token)" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'`
- **Live HTTP snapshot** (while app is running; requires bearer token):
  `curl -s -H "Authorization: Bearer $(cat ~/Library/Application\ Support/MeetingCopilot/mcp_token)" "http://127.0.0.1:47821/v1/transcript/live?last_minutes=5"`
- **Liveness health check** (unauthenticated):
  `curl -s "http://127.0.0.1:47821/health"`

## 1.5 Agent-First Start / Stop / Push Card (Opt-In Control)

When the user explicitly opts in via **Meeting Copilot 设置 → 「工作区与 Agent」 → 开启「允许本机已鉴权 CLI / MCP 启动新会议与推卡」** (`agentControlEnabled: true`, default `false`), local authenticated Agents holding the `0600` `mcp_token` can cold-start Meeting Copilot and control recording or push live cards to the sidebar / notch HUD — without interrupting App-First usage:
- **Privacy & Safety**: Still strictly bound by the session `ai_egress_disabled` gate for any transcript/card/bookmark reads; every control action (`start_meeting`, `stop_meeting`, `push_card`) is audited in `mcp_access_audit.jsonl` (metadata only, zero body text), and recording always shows the live red-dot indicator & toast.

### Via MCP Tools (dynamically exposed when opt-in is enabled)
1. `start_meeting(title?, mode?, scenario?, bound_dirs?, steering_anchors?, pause_builtin_sidebar?, ai_egress_disabled?, background?)` — Cold-starts `MeetingCopilot.app` if not running and begins a session (returns `alreadyRecording: true` without interrupting if a meeting is already active). Pass `pause_builtin_sidebar: true` when the external Agent is driving live analysis to avoid double LLM spend.
2. `stop_meeting()` — Cleanly stops the active recording session.
3. `push_card(kind, title, body, priority?, external_url?, source?, flash_notch?)` — Appends a card (`concept` / `caution` / `extension` / `qa`) into the active session's sidebar; `priority: "p0"` or `flash_notch: true` flashes the collapsed notch ticker (`external_url` allows `file://`, `https://`, `http://`, `obsidian://` only).

### Via Direct CLI Subcommands (`meeting-copilot` / `meeting-copilot-mcp`)
- **Start (cold-start + bind current repo + mute built-in sidebar for Agent-First)**:
  `meeting-copilot start --title "架构评审" --mode dual --scenario tech_review --dir "$PWD" --anchor "确认灰度回滚方案" --pause-sidebar --background`
- **Status (works offline too)**:
  `meeting-copilot status`
- **Push card to sidebar / notch**:
  `meeting-copilot push-card --kind caution --priority p0 --title "并发写锁风险" --body "OrderService.swift:142 缺少事务隔离" --url "file:///path/to/OrderService.swift#L142" --source agy --flash-notch`
- **Stop**:
  `meeting-copilot stop`

### Pre-Meeting DingTalk `dws` Calendar Auto-Prefill Rule (Agent-First)
When the user asks to start a meeting (e.g. 「开始开会」「帮我录个会」) **without explicitly providing a meeting title**:
1. **Query upcoming / ongoing DingTalk calendar events** (skip gracefully without blocking recording if `dws` is unavailable or times out):
   ```bash
   dws calendar event list \
     --start "<now - 30m in ISO-8601, e.g. 2026-12-15T13:30:00+08:00>" \
     --end "<now + 60m in ISO-8601, e.g. 2026-12-15T15:00:00+08:00>" \
     --format json
   ```
2. **Filter strictly**: keep only events with `status == "confirmed"` (exclude `cancelled` and `isAllDay == true`) that are currently ongoing (`start <= now <= end`) or starting within the next 30 minutes.
   - If multiple confirmed events overlap, prefer the currently ongoing meeting (or the nearest upcoming start time; ask briefly only if genuinely ambiguous).
3. **Auto-prefill into `meeting-copilot start`**:
   - Pass the event's `summary` (or `title`) as `--title "<summary>"`.
   - Extract concise agenda items / discussion topics from `description` (if present, up to 3–5 concise bullets) and pass each as `--anchor "<agenda item>"`.
   - Proceed directly to launch: `meeting-copilot start --title "<summary>" --anchor "<topic1>" --anchor "<topic2>" --dir "$PWD" --pause-sidebar --background`.
   - If no confirmed meeting matches (or `dws` fails), do **not** stall — start cleanly with a sensible fallback title or ask only if needed.

## 2. Live Meeting Codebase Fact-Check Workflow

When asked to verify a technical statement during an ongoing meeting:
1. **Fetch minimal recent context**: Call `get_live_transcript(last_minutes: 5)` and `get_bookmarks()`. Prioritize items anchored by `⌥B` micro-bookmarks.
2. **Extract verifiable claims**: Identify concrete services, endpoints, config keys, tables, race conditions, or constraints mentioned by `对方` or `我`.
3. **Verify in local workspace**: Use fast scoped search (`rg` / `batch_search`) and targeted range reads to confirm or refute each claim.
4. **Respond for live speaking (high signal, low word count)**:
   - **1-line verdict** (是否属实 / 关键风险 / 更优解)
   - **2–3 concise bullets** with exact clickable file paths + line numbers (`file://...#L...`)
   - **1 suggested follow-up question** the user can ask immediately in the meeting.

## 3. Post-Meeting Obsidian Knowledge Synthesis

When asked to organize a completed meeting:
- **Local Glossary & Name Alignment**: First check if `references/glossary.local.md` exists alongside this `SKILL.md` (gitignored, machine-local dictionary). If present, read it and apply its verified executive/leader names, titles, domain jargon, and ASR homophone corrections (respecting its context-only anti-false-positive notes). For unfamiliar leaders not yet in the glossary, optionally cross-check via `dws contact` / `dws aisearch`.
- Read the full session `transcript.md` and `bookmarks.jsonl` (and `summary.md` if generated by P1 Post-Meeting Summarizer; do **not** touch or copy audio files under `chunks/`).
- Structure output into: **核心结论**、**风险与分歧**、**Action Items (Owner / 事项 / 依赖)**、**原话时间戳证据** (`[HH:mm]`)。
- Keep Obsidian Vault strictly Markdown-only; never copy or link raw `.m4a`/`.wav` audio chunks into the Vault.

## 4. P1 Cross-Meeting Knowledge Compounding Workflow (Obsidian `md_document`)

After a meeting ends and its single-session note is archived in Obsidian (`Meetings/`), use this **propose-only** workflow to compound durable knowledge across meetings inside the user's Obsidian Vault (`md_document`):

1. **Gather Ground Truth (Read-Only)**:
   - Call `get_session_status()` to obtain `transcriptMarkdownPath`, `bound_dirs` (local workspace/code directories bound to the meeting, first entry is primary), and `context_files`.
   - Call `get_cards()` to inspect high-signal sidebar insights (`concept` / `caution` / `extension` / `qa`) that were not downvoted during the meeting.
   - Read the session's `summary.md` (if present), `transcript.md`, and `bookmarks.jsonl`, and use `search_transcripts(query)` to cross-reference related decisions or commitments from prior meetings.
   - If `bound_dirs` is non-empty, cross-check technical claims or action items against actual files in those directories before drafting knowledge updates.
2. **Draft Propose-Only Cross-Meeting Updates**:
   Inspect existing pages in the user's Obsidian Vault (`md_document`) under:
   - `People/<Name>.md` — explicit commitments, ownership changes, interview signals, or recurring stakeholder concerns (with `[HH:mm]` + meeting note wikilink `[[<session_note>]]`).
   - `Projects/<Project>.md` — updated architecture state, newly discovered risks, milestone shifts, and open action items.
   - `Decisions/<Topic>.md` — ADR-style decision entries recording chosen option, rejected alternatives, trade-offs, and verbatim timestamp evidence.
3. **Human Confirmation Gate (Mandatory)**:
   - Present a concise diff / bulleted proposal listing exact target files (`People/`, `Projects/`, `Decisions/`) and the exact additions/changes to be applied.
   - **WAIT for explicit user confirmation** before writing or modifying any existing Obsidian knowledge page.
   - Never silently overwrite user-curated prose, and never move or reference local `chunks/` audio inside `md_document` (audio cloud archival is strictly isolated in a separate directory outside the Obsidian Vault).

## 5. Post-Meeting Semantic Diarization Workflow (基于议程文档的语义发言人归位)

In offline single-microphone meetings, acoustic voiceprint diarization (`发言人1` / `发言人2`) frequently drifts or merges sequential speakers. When a meeting has a known agenda / reporting-order document (e.g. biweekly review doc, DingTalk doc, or Obsidian agenda), use this lossless workflow to attribute real speaker names:

1. **Privacy Gate, Session Pinning & Transcript Inspection**:
   - Run `meeting-copilot status [--session-id <id>]` and confirm `ai_egress_disabled: false` and `session.status == "ended"` (non-dry-run batch relabeling refuses active `recording`/`paused` sessions to protect live ASR segments).
   - **Pin the returned `session.sessionId`** and pass `--session-id <id>` explicitly on every subsequent `tail`, `--dry-run`, apply, and `--reset-raw` command so `latest` cannot shift while awaiting confirmation.
   - Pull segments via `meeting-copilot tail --session-id <id> --last-minutes 240` (or read `transcript.jsonl` / `transcript.md`). Note each segment's `sequence`, `chunkId`, `startOffsetSec`, `rawSpeakerLabel`, `speakerLabel`, and `text`.
2. **Align Against Agenda Document & Local Glossary**:
   - Load `references/glossary.local.md` (if present alongside this `SKILL.md`) so real speaker names, titles, and common ASR homophones are resolved consistently (optionally verify new leaders via `dws contact`).
   - Combine the agenda's **reporting order**, **topic / domain keywords**, **explicit absence / skip notes** (e.g. 请假/跳过), and **host transitions / self-introductions** in the transcript to map contiguous `sequence` ranges (or specific `chunkId`s / `rawSpeaker` slices) to real speakers.
   - Do **not** blindly overwrite an entire `rawSpeakerLabel` across the whole meeting when acoustic drift merged two different people into the same `发言人N`; prefer `fromSequence`..`toSequence` (optionally combined with `rawSpeaker`) or `chunkIds`.
3. **Dry-Run Preview & Confirmation**:
   - Write a batch JSON plan (accepts `{"operations": [...]}` or a bare array `[...]`), for example:
     ```json
     {
       "operations": [
         { "fromSequence": 1, "toSequence": 14, "toName": "主持人" },
         { "fromSequence": 15, "toSequence": 42, "rawSpeaker": "发言人2", "toName": "阿皮" },
         { "fromSequence": 43, "toSequence": 78, "rawSpeaker": "发言人2", "toName": "王鑫" },
         { "chunkIds": ["seg-0045"], "toName": "李四" }
       ]
     }
     ```
   - Run preview first:
     `meeting-copilot relabel-speakers --session-id <id> --plan /tmp/relabel-plan.json --dry-run`
   - Present a concise mapping table (`时间/序号区间` · `原声纹` → `归位发言人` · `语义依据`) and verify affected segment counts before applying (wait for user confirmation if any segment attribution is ambiguous).
4. **Lossless Apply & Rollback**:
   - Apply cleanly (when `MeetingCopilot.app` is running, the CLI routes the write through the app's local control endpoint — requires Settings → 「工作区与 Agent」 → `agentControlEnabled: true` — so trailing ASR, open UI, and post-meeting polish stay strictly consistent; if the app is running with control disabled, the CLI refuses offline writes and asks to enable control or quit the app first; when the app is quit, it updates `transcript.jsonl`, `meta.json`, and `transcript.md` offline via atomic per-file replacement while preserving immutable `rawSpeakerLabel`):
     `meeting-copilot relabel-speakers --session-id <id> --plan /tmp/relabel-plan.json`
   - Rollback any raw speaker or range at any time without data loss using `--reset-raw` (e.g. `meeting-copilot relabel-speakers --session-id <id> --raw-speaker "发言人2" --reset-raw`).
