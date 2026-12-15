# Meeting Copilot — Agent Guide (`AGENTS.md`)

macOS 14.2+ privacy-first, on-demand (0 MB idle) Meeting & Interview Copilot built with **SwiftPM (Swift 6.0)** and a decoupled **WXT/React Chrome MV3** companion extension.

## 1. Repository Layout

- `Package.swift`: SwiftPM manifest (`MeetingCopilotCore`, `MeetingCopilotApp`, `meeting-copilot-mcp`, `meeting-copilot-replay`, `MeetingCopilotCoreTests`).
- `Sources/MeetingCopilotCore/`: Core models (`Models/`), dual-track audio & VAD (`Audio/`), ASR clients (`ASR/`), atomic storage & Keychain vault (`Storage/`), AI engines & second screen (`ContextHub/`), and shared MCP/CLI engine (`MCP/`: `MCPProtocolHandler`, `LocalHTTPMCPServer`, `LocalAppControlClient`, `LocalSessionControl`, `MCPAccessAuditStore`, `MCPCLIContract`).
- `Sources/MeetingCopilotApp/`: macOS SwiftUI/AppKit floating notch HUD & Workbench window.
- `Sources/MeetingCopilotMCP/main.swift`: Standalone zero-daemon `stdio` MCP server + Agent-First CLI (`meeting-copilot-mcp` / symlinked `meeting-copilot`).
- `Sources/MeetingCopilotReplay/`: Offline audio/transcript replay & 2-hour stress benchmark CLI.
- `Tests/MeetingCopilotCoreTests/` & `Tests/Fixtures/`: Swift Testing unit/integration suites and bridge protocol v2 fixtures.
- `companion-extension/`: Independent Chrome MV3 extension (`entrypoints/`, `src/bridge/`, `src/providers/`, `src/protocol/`, `tests/`).
- `scripts/`: `setup-signing.sh` (stable dev cert), `bundle-app.sh` (assemble & codesign `dist/MeetingCopilot.app`), `generate-app-icon.swift`.
- `skills/meeting-copilot/SKILL.md`: Agent operational skill (must stay 100% synced with CLI & MCP contracts).

## 2. Deterministic Build & Verification Commands

Run both suites before finishing any change:

```bash
swift test
cd companion-extension && npm run check   # typecheck (wxt prepare && tsc --noEmit) + vitest + wxt build
```

Useful targeted builds:

```bash
swift build --product meeting-copilot-mcp          # Standalone CLI + stdio MCP binary
./scripts/bundle-app.sh --debug                    # Codesigned dist/MeetingCopilot.app (or --release)
```

## 3. Security & Privacy Red Lines (Non-Negotiable)

1. **`ai_egress_disabled` fail-closed**:
   - Runtime artifacts live under `~/Library/Application Support/MeetingCopilot/`.
   - Always check `get_session_status` (`ai_egress_disabled`) or `sessions/<id>/meta.json` (`aiEgressDisabled`) before reading session content.
   - If `true` or unverifiable (missing/unreadable), **refuse immediately** — never read, bypass, or upload transcripts, bookmarks, cards, or handoffs.
   - `MCPProtocolHandler` MUST default `allowEgressDisabledReads = false`; `get_session_status` strips `preMeetingContext` and `chapters` when disabled; `search_transcripts` skips disabled sessions and increments `filtered_egress_disabled_sessions`.
2. **`0600` token & metadata-only audit**:
   - `mcp_token` and `mcp_access_audit.jsonl` MUST be written atomically (`O_CREAT|O_EXCL|O_NOFOLLOW`) with POSIX `0o600` permissions before writing sensitive bytes.
   - `MCPAccessAuditEntry` is strictly metadata-only — **never** log transcript text, session titles, search queries, card bodies, file paths, or bearer tokens.
3. **Loopback, Origin & Opt-In Control**:
   - `LocalHTTPMCPServer` binds strictly to `127.0.0.1`, validates loopback `Host`/`Origin` (DNS rebinding/CSRF defense), checks `Authorization: Bearer` in constant time, and keeps `/health` metadata-only.
   - `agentControlEnabled` defaults to `false` (fail-closed); control endpoints (`/v1/sessions/*`, `/v1/cards`) ALWAYS require a configured bearer token (`401` if nil).
   - Chrome bridge uses `protocolVersion: 2` and enforces `Origin == chrome-extension://<pairedId>`.
4. **Vault & Local Files**:
   - Never copy or link raw `chunks/` audio into Obsidian Vaults; keep `skills/meeting-copilot/references/glossary.local.md` gitignored.

## 4. CLI & MCP Contract Invariants

- **Single protocol source of truth**: `MCPProtocolHandler` serves both `stdio` (`meeting-copilot-mcp`) and Streamable HTTP (`POST /mcp`). Keep tool schemas, `annotations`, `initialize.instructions`, pagination/length caps, and self-healing errors identical across both transports and synced with `skills/meeting-copilot/SKILL.md`.
- **MCP tools & annotations**:
  - 7 read-only tools (`readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false`): `get_session_status`, `get_live_transcript` (`limit` 1–500, `max_chars` 500–200000), `get_bookmarks` (`offset`/`limit` 1–200), `get_cards` (`since_cursor`/`limit` 1–200 + `has_more`), `get_handoff` (`max_chars` 500–200000 + path-traversal/symlink block), `search_transcripts` (`from_date`/`to_date`/`scenario`/`offset`/`limit` 1–100), `list_sessions` (`from_date`/`to_date`/`scenario`/`offset`/`limit` 1–100).
  - 3 opt-in control tools (exposed only when `agentControlEnabled == true`): `start_meeting` (`idempotentHint: true`), `stop_meeting` (`idempotentHint: true`), `push_card` (`idempotentHint: false`). All set `readOnlyHint: false, destructiveHint: false, openWorldHint: false`.
  - `initialize` MUST return `instructions` with fail-closed privacy & bounded-query guidance.
- **CLI contract (`meeting-copilot-mcp` / `meeting-copilot`)**:
  - Zero-arg / `--data-dir <path>` runs stdio MCP JSON-RPC 2.0 (backwards-compatible).
  - `--version` and all subcommands (`start`, `stop`, `status`, `push-card`, `tail`, `search`, `sessions`, `cards`, `bookmarks`, `relabel-speakers`) support `--json`: pure JSON on `stdout` on success, empty `stdout` + structured JSON error on `stderr` on failure. Default non-`--json` output remains backwards-compatible.
  - **Semantic exit codes**: `0` ok · `1` runtime/I/O error · `2` invalid usage/args · `3` policy/privacy/auth blocked · `4` not found · `5` state conflict.
