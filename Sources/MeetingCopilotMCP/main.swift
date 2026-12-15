import Foundation
import Darwin
import MeetingCopilotCore

/// Standalone stdio MCP server & Agent-First CLI for Meeting Copilot.
///
/// - Zero-arg / `--data-dir <path>`: line-delimited JSON-RPC 2.0 MCP server on stdio (0 background daemon).
/// - Subcommands (`start`, `stop`, `status`, `push-card`): direct Agent-First CLI control & inspection.

func printUsage() {
    print("""
    Usage:
      meeting-copilot-mcp [--data-dir <path>] [--version]
        Run standalone stdio MCP server for Meeting Copilot (7 read-only tools by default;
        adds start_meeting / stop_meeting / push_card when Settings -> 工作区与 Agent opt-in is enabled).

      meeting-copilot-mcp start [options]
        Cold-start Meeting Copilot if needed and start a new recording session (requires opt-in).
        Options:
          --title <text>              Session title (<= 120 chars)
          --mode dual|mic|mic_only    Recording mode
          --scenario <profile>        auto | tech_review | product_review | interview | one_on_one | offline
          --dir <path>                Bind workspace directory (repeatable, session-scoped)
          --anchor <text>             Add steering anchor (repeatable, session-scoped)
          --pause-sidebar             Pause built-in auto sidebar LLM calls for this session
          --ai-egress-disabled        Disable AI egress for this session
          --background                Keep main workbench window backgrounded
          --app <path>                Explicit MeetingCopilot.app bundle path
          --timeout <sec>             Cold-start readiness timeout in seconds (default: 12)
          --client <name>             Audit client label (default: parent process or cli)
          --data-dir <path>           Custom MeetingCopilot data directory

      meeting-copilot-mcp stop [--client <name>] [--data-dir <path>]
        Stop the active recording session cleanly.

      meeting-copilot-mcp status [--session-id <id>] [--data-dir <path>]
        Print current/latest session status JSON (works offline via local SessionStore).

      meeting-copilot-mcp tail [--last-minutes <n>] [--since-sequence <n>] [--speaker me|remote] [--session-id <id>] [--data-dir <path>]
        Read live or recent transcript segments and matching bookmarks (enforces ai_egress_disabled).

      meeting-copilot-mcp search <query> [--session-id <id>] [--from-date <YYYY-MM-DD>] [--to-date <YYYY-MM-DD>] [--scenario <profile>] [--offset <n>] [--limit <n>] [--data-dir <path>]
        Search transcripts and bookmarks across current or past meetings (enforces ai_egress_disabled).

      meeting-copilot-mcp sessions [--from-date <YYYY-MM-DD>] [--to-date <YYYY-MM-DD>] [--scenario <profile>] [--offset <n>] [--limit <n>] [--data-dir <path>]
        List recent meetings sorted newest-first (metadata only).

      meeting-copilot-mcp cards [--session-id <id>] [--kind concept|caution|extension|qa] [--since-cursor <id>] [--include-downvoted] [--limit <n>] [--data-dir <path>]
        Read sidebar insight and Q&A cards (enforces ai_egress_disabled).

      meeting-copilot-mcp bookmarks [--session-id <id>] [--data-dir <path>]
        Read micro-bookmarks (⌥B anchors) for the latest or specified session (enforces ai_egress_disabled).

      meeting-copilot-mcp relabel-speakers [options]
        Losslessly relabel speakers in a session (preserves immutable rawSpeakerLabel; atomically updates
        transcript.jsonl, meta.json, and transcript.md). Enforces ai_egress_disabled by default.
        Options:
          --session-id <id>          Target session ID (default: latest)
          --plan <file|->            Batch JSON plan file (or '-' for stdin): {"operations":[...]} or [...]
          --raw-speaker <label>      Match original immutable rawSpeakerLabel (e.g. 发言人2 / 对方·发言人1)
          --chunk-id <id>            Match specific segment chunkId (repeatable)
          --from-chunk <id>          Start from segment chunkId (inclusive)
          --to-chunk <id>            End at segment chunkId (inclusive)
          --from-seq <n>             Start from sequence number (inclusive)
          --to-seq <n>               End at sequence number (inclusive)
          --from-sec <sec>           Start from offset seconds (inclusive)
          --to-sec <sec>             End at offset seconds (inclusive)
          --to <name>                Target display speaker name
          --reset-raw                Restore matched segments to their original rawSpeakerLabel
          --update-alias             Also persist meta.speakerAliases[rawSpeaker]
          --no-update-alias          Do not modify meta.speakerAliases
          --dry-run                  Preview affected segment count & speaker distribution without writing
          --allow-egress-disabled    Allow local CLI relabeling on sessions with aiEgressDisabled=true
          --client <name>            Audit client label (default: parent process or cli)
          --data-dir <path>          Custom MeetingCopilot data directory

      meeting-copilot-mcp push-card --kind <kind> --title <text> --body <text> [options]
        Push a card into the active session sidebar / notch HUD (requires opt-in).
        Options:
          --kind concept|caution|extension|qa   Required card kind
          --title <text>                        Required card title (<= 120 chars)
          --body <text>                         Required card Markdown body (<= 4000 chars)
          --priority p0|p1                      Optional priority (p0 flashes notch ticker)
          --url <url>                           Optional link (file://, https://, http://, obsidian://)
          --source <label>                      Optional source label (e.g. agy, claude, codex)
          --flash-notch                         Flash the collapsed notch ticker
          --data-dir <path>                     Custom MeetingCopilot data directory
    """)
}

func failCLI(_ message: String, code: Int32 = 1) -> Never {
    fputs("Error: \(message)\n", stderr)
    Darwin.exit(code)
}

func printJSON<T: Encodable>(_ value: T) -> Never {
    do {
        let data = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(value)
        if let text = String(data: data, encoding: .utf8) {
            print(text)
            fflush(stdout)
        }
        Darwin.exit(0)
    } catch {
        failCLI("Failed to encode JSON output: \(error.localizedDescription)")
    }
}

func resolveParentProcessName() -> String? {
    let ppid = Darwin.getppid()
    guard ppid > 1 else { return nil }
    var buffer = [CChar](repeating: 0, count: 256)
    let len = Darwin.proc_name(ppid, &buffer, UInt32(buffer.count))
    guard len > 0 else { return nil }
    let bytes = buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }
    let name = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
}

func requireFlagValue(_ args: [String], index: Int, flag: String) -> String {
    guard index + 1 < args.count else {
        failCLI("\(flag) requires a value", code: 2)
    }
    return args[index + 1]
}

func runReadOnlyMCPTool(
    toolName: String,
    arguments: [String: JSONValue],
    dataDir: URL?,
    clientLabel: String
) async -> Never {
    let baseDir = dataDir ?? SessionStore.defaultBaseDirectory()
    let store = SessionStore(baseDirectory: baseDir)
    let auditStore = MCPAccessAuditStore(baseDirectory: store.baseDirectory)
    let handler = MCPProtocolHandler(
        store: store,
        auditStore: auditStore,
        transportName: "cli",
        defaultClientName: clientLabel
    )
    let rpcRequest = JSONRPCRequest(
        id: .int(1),
        method: "tools/call",
        params: .object([
            "name": .string(toolName),
            "arguments": .object(arguments)
        ])
    )
    guard let requestData = try? JSONEncoder().encode(rpcRequest),
          let responseData = await handler.handleMessage(requestData),
          let response = try? JSONDecoder().decode(JSONRPCResponse.self, from: responseData) else {
        failCLI("Failed to invoke local tool '\(toolName)'")
    }
    if let err = response.error {
        failCLI(err.message)
    }
    let resultObj = response.result?.objectValue ?? [:]
    let isError = resultObj["isError"]?.boolValue ?? false
    let contentText = resultObj["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? "{}"
    if isError {
        failCLI(contentText)
    }
    print(contentText)
    fflush(stdout)
    Darwin.exit(0)
}

struct OfflineStatusOutput: Encodable {
    let ok: Bool
    let appRunning: Bool
    let mcpPort: UInt16
    let agentControlEnabled: Bool
    let hasSession: Bool
    let session: SessionMetadata?
    let visibleSegmentCount: Int
    let pendingSegmentCount: Int
    let failedSegmentCount: Int
    let echoSuppressedCount: Int
    let bookmarkCount: Int
    let latestSequence: Int
    let transcriptMarkdownPath: String?
    let bound_dirs: [String]
    let context_files: [String]
    let sidebar_paused: Bool
    let ai_egress_disabled: Bool
}

let allArgs = Array(CommandLine.arguments.dropFirst())
let executablePath = CommandLine.arguments.first
let defaultClientLabel = resolveParentProcessName() ?? "cli"

// Determine optional subcommand while still supporting `--data-dir <path> <subcommand>` or `<subcommand> --data-dir <path>`.
let knownSubcommands: Set<String> = [
    "start", "stop", "status", "push-card", "tail", "search", "sessions", "cards", "bookmarks", "relabel-speakers"
]
var subcommand: String?
var subcommandArgs: [String] = []
var globalDataDir: URL?

do {
    var i = 0
    while i < allArgs.count {
        let arg = allArgs[i]
        if subcommand == nil {
            if knownSubcommands.contains(arg) {
                subcommand = arg
                subcommandArgs = Array(allArgs[(i + 1)...])
                break
            }
            switch arg {
            case "--data-dir":
                globalDataDir = URL(fileURLWithPath: requireFlagValue(allArgs, index: i, flag: "--data-dir"), isDirectory: true)
                i += 2
            case "--version", "-v":
                print("\(MCPProtocolHandler.serverName) \(MCPProtocolHandler.serverVersion)")
                Darwin.exit(0)
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            default:
                if !arg.hasPrefix("-") {
                    failCLI("Unknown subcommand '\(arg)'. Run 'meeting-copilot-mcp --help' for usage.", code: 2)
                }
                i += 1
            }
        }
    }
}

if let subcommand {
    switch subcommand {
    case "start":
        var dataDir = globalDataDir
        var title: String?
        var mode: RecordingMode?
        var scenario: ScenarioProfile?
        var boundDirs: [String] = []
        var steeringAnchors: [String] = []
        var pauseSidebar: Bool?
        var aiEgressDisabled: Bool?
        var background: Bool?
        var explicitAppPath: String?
        var timeoutSeconds: TimeInterval = 12.0
        var clientName: String = defaultClientLabel

        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--title":
                title = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--mode":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let parsed = LocalSessionControlSanitizer.parseRecordingMode(raw) else {
                    failCLI("Invalid --mode '\(raw)'. Expected dual, mic, or mic_only.", code: 2)
                }
                mode = parsed
                i += 2
            case "--scenario":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let parsed = ScenarioProfile(rawValue: raw) else {
                    let allowed = ScenarioProfile.allCases.map(\.rawValue).joined(separator: ", ")
                    failCLI("Invalid --scenario '\(raw)'. Expected one of: \(allowed).", code: 2)
                }
                scenario = parsed
                i += 2
            case "--dir":
                boundDirs.append(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--anchor":
                steeringAnchors.append(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--pause-sidebar":
                pauseSidebar = true
                i += 1
            case "--ai-egress-disabled":
                aiEgressDisabled = true
                i += 1
            case "--background":
                background = true
                i += 1
            case "--app":
                explicitAppPath = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--timeout":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let parsed = Double(raw), parsed > 0 else {
                    failCLI("Invalid --timeout '\(raw)'. Expected positive number of seconds.", code: 2)
                }
                timeoutSeconds = parsed
                i += 2
            case "--client":
                clientName = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            default:
                failCLI("Unknown option for start: '\(arg)'", code: 2)
            }
        }

        let baseDir = dataDir ?? SessionStore.defaultBaseDirectory()
        let client = LocalAppControlClient(
            baseDirectory: baseDir,
            explicitAppPath: explicitAppPath,
            executablePath: executablePath,
            defaultTimeoutSeconds: timeoutSeconds
        )
        let req = StartMeetingRequest(
            title: title,
            mode: mode,
            scenario: scenario,
            boundDirs: boundDirs.isEmpty ? nil : boundDirs,
            steeringAnchors: steeringAnchors.isEmpty ? nil : steeringAnchors,
            pauseBuiltinSidebar: pauseSidebar,
            aiEgressDisabled: aiEgressDisabled,
            background: background,
            clientName: clientName
        )
        do {
            let response = try await client.startMeeting(req)
            printJSON(response)
        } catch {
            failCLI(error.localizedDescription)
        }

    case "stop":
        var dataDir = globalDataDir
        var clientName: String = defaultClientLabel

        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--client":
                clientName = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            default:
                failCLI("Unknown option for stop: '\(arg)'", code: 2)
            }
        }

        let baseDir = dataDir ?? SessionStore.defaultBaseDirectory()
        let client = LocalAppControlClient(baseDirectory: baseDir, executablePath: executablePath)
        do {
            let response = try await client.stopMeeting(clientName: clientName)
            printJSON(response)
        } catch {
            failCLI(error.localizedDescription)
        }

    case "status":
        var dataDir = globalDataDir
        var sessionId: String?

        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--session-id":
                sessionId = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            default:
                failCLI("Unknown option for status: '\(arg)'", code: 2)
            }
        }

        let baseDir = dataDir ?? SessionStore.defaultBaseDirectory()
        let store = SessionStore(baseDirectory: baseDir)
        let client = LocalAppControlClient(baseDirectory: baseDir, executablePath: executablePath)
        let cfg = client.loadConfig()
        let probe = await client.probeHealth(port: cfg.mcpPort, timeoutSeconds: 0.5)

        do {
            let session: LoadedSession?
            if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                session = try await store.loadSession(sessionId: sid)
            } else {
                session = try await store.loadLatestSession()
            }

            if let session {
                let visible = session.segments.filter(\.isVisibleInTranscript).count
                let pending = session.segments.filter { $0.status == .pending || $0.status == .transcribing }.count
                let failed = session.segments.filter { $0.status == .failed }.count
                let suppressed = session.segments.filter(\.echoSuppressed).count
                let latestSeq = session.segments.map(\.sequence).max() ?? 0
                let mdPath = session.directoryURL.appendingPathComponent("transcript.md").path
                var exposedMeta = session.metadata
                if exposedMeta.aiEgressDisabled {
                    exposedMeta.preMeetingContext = nil
                    exposedMeta.chapters = []
                }
                printJSON(OfflineStatusOutput(
                    ok: true,
                    appRunning: probe.isRunning,
                    mcpPort: probe.port,
                    agentControlEnabled: probe.agentControlEnabled,
                    hasSession: true,
                    session: exposedMeta,
                    visibleSegmentCount: visible,
                    pendingSegmentCount: pending,
                    failedSegmentCount: failed,
                    echoSuppressedCount: suppressed,
                    bookmarkCount: session.bookmarks.count,
                    latestSequence: latestSeq,
                    transcriptMarkdownPath: mdPath,
                    bound_dirs: session.metadata.boundDirs,
                    context_files: session.metadata.contextFiles,
                    sidebar_paused: session.metadata.sidebarPaused,
                    ai_egress_disabled: session.metadata.aiEgressDisabled
                ))
            } else {
                printJSON(OfflineStatusOutput(
                    ok: true,
                    appRunning: probe.isRunning,
                    mcpPort: probe.port,
                    agentControlEnabled: probe.agentControlEnabled,
                    hasSession: false,
                    session: nil,
                    visibleSegmentCount: 0,
                    pendingSegmentCount: 0,
                    failedSegmentCount: 0,
                    echoSuppressedCount: 0,
                    bookmarkCount: 0,
                    latestSequence: 0,
                    transcriptMarkdownPath: nil,
                    bound_dirs: cfg.boundDirs,
                    context_files: cfg.attachedContextFiles,
                    sidebar_paused: false,
                    ai_egress_disabled: false
                ))
            }
        } catch {
            failCLI(error.localizedDescription)
        }

    case "push-card":
        var dataDir = globalDataDir
        var kind: InsightCard.Kind?
        var title: String?
        var body: String?
        var priority: InsightCard.Priority?
        var externalUrl: String?
        var source: String?
        var flashNotch: Bool?

        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--kind":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let parsed = InsightCard.Kind(rawValue: raw) else {
                    failCLI("Invalid --kind '\(raw)'. Expected concept, caution, extension, or qa.", code: 2)
                }
                kind = parsed
                i += 2
            case "--title":
                title = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--body":
                body = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--priority":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg).lowercased()
                guard let parsed = InsightCard.Priority(rawValue: raw) else {
                    failCLI("Invalid --priority '\(raw)'. Expected p0 or p1.", code: 2)
                }
                priority = parsed
                i += 2
            case "--url", "--external-url":
                externalUrl = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--source":
                source = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--flash-notch":
                flashNotch = true
                i += 1
            default:
                failCLI("Unknown option for push-card: '\(arg)'", code: 2)
            }
        }

        guard let kind else { failCLI("Missing required --kind (concept|caution|extension|qa)", code: 2) }
        guard let title else { failCLI("Missing required --title", code: 2) }
        guard let body else { failCLI("Missing required --body", code: 2) }

        let baseDir = dataDir ?? SessionStore.defaultBaseDirectory()
        let client = LocalAppControlClient(baseDirectory: baseDir, executablePath: executablePath)
        let req = PushCardRequest(
            kind: kind,
            title: title,
            body: body,
            priority: priority,
            externalUrl: externalUrl,
            source: source ?? defaultClientLabel,
            flashNotch: flashNotch
        )
        do {
            let response = try await client.pushCard(req, clientName: defaultClientLabel)
            printJSON(response)
        } catch {
            failCLI(error.localizedDescription)
        }

    case "tail":
        var dataDir = globalDataDir
        var toolArgs: [String: JSONValue] = [:]
        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--session-id":
                toolArgs["session_id"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--last-minutes":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Double(raw), val > 0 else {
                    failCLI("Invalid --last-minutes '\(raw)'. Expected positive number.", code: 2)
                }
                toolArgs["last_minutes"] = .double(val)
                i += 2
            case "--since-sequence":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw), val >= 0 else {
                    failCLI("Invalid --since-sequence '\(raw)'. Expected integer >= 0.", code: 2)
                }
                toolArgs["since_sequence"] = .int(val)
                i += 2
            case "--speaker":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg).lowercased()
                guard raw == "me" || raw == "remote" else {
                    failCLI("Invalid --speaker '\(raw)'. Expected me or remote.", code: 2)
                }
                toolArgs["speaker"] = .string(raw)
                i += 2
            default:
                failCLI("Unknown option for tail: '\(arg)'", code: 2)
            }
        }
        await runReadOnlyMCPTool(toolName: "get_live_transcript", arguments: toolArgs, dataDir: dataDir, clientLabel: defaultClientLabel)

    case "search":
        var dataDir = globalDataDir
        var toolArgs: [String: JSONValue] = [:]
        var queryParts: [String] = []
        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--query", "-q":
                queryParts.append(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--session-id":
                toolArgs["session_id"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--from-date":
                toolArgs["from_date"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--to-date":
                toolArgs["to_date"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--scenario":
                toolArgs["scenario"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--offset":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw), val >= 0 else {
                    failCLI("Invalid --offset '\(raw)'. Expected integer >= 0.", code: 2)
                }
                toolArgs["offset"] = .int(val)
                i += 2
            case "--limit":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw), val >= 1 else {
                    failCLI("Invalid --limit '\(raw)'. Expected integer >= 1.", code: 2)
                }
                toolArgs["limit"] = .int(val)
                i += 2
            default:
                if arg.hasPrefix("-") {
                    failCLI("Unknown option for search: '\(arg)'", code: 2)
                }
                queryParts.append(arg)
                i += 1
            }
        }
        let query = queryParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            failCLI("Missing search query. Usage: meeting-copilot-mcp search <query> [options]", code: 2)
        }
        toolArgs["query"] = .string(query)
        await runReadOnlyMCPTool(toolName: "search_transcripts", arguments: toolArgs, dataDir: dataDir, clientLabel: defaultClientLabel)

    case "sessions":
        var dataDir = globalDataDir
        var toolArgs: [String: JSONValue] = [:]
        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--from-date":
                toolArgs["from_date"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--to-date":
                toolArgs["to_date"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--scenario":
                toolArgs["scenario"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--offset":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw), val >= 0 else {
                    failCLI("Invalid --offset '\(raw)'. Expected integer >= 0.", code: 2)
                }
                toolArgs["offset"] = .int(val)
                i += 2
            case "--limit":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw), val >= 1 else {
                    failCLI("Invalid --limit '\(raw)'. Expected integer >= 1.", code: 2)
                }
                toolArgs["limit"] = .int(val)
                i += 2
            default:
                failCLI("Unknown option for sessions: '\(arg)'", code: 2)
            }
        }
        await runReadOnlyMCPTool(toolName: "list_sessions", arguments: toolArgs, dataDir: dataDir, clientLabel: defaultClientLabel)

    case "cards":
        var dataDir = globalDataDir
        var toolArgs: [String: JSONValue] = [:]
        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--session-id":
                toolArgs["session_id"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--kind":
                toolArgs["kind"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--since-cursor":
                toolArgs["since_cursor"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--include-downvoted":
                toolArgs["include_downvoted"] = .bool(true)
                i += 1
            case "--limit":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw), val >= 1 else {
                    failCLI("Invalid --limit '\(raw)'. Expected integer >= 1.", code: 2)
                }
                toolArgs["limit"] = .int(val)
                i += 2
            default:
                failCLI("Unknown option for cards: '\(arg)'", code: 2)
            }
        }
        await runReadOnlyMCPTool(toolName: "get_cards", arguments: toolArgs, dataDir: dataDir, clientLabel: defaultClientLabel)

    case "bookmarks":
        var dataDir = globalDataDir
        var toolArgs: [String: JSONValue] = [:]
        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--session-id":
                toolArgs["session_id"] = .string(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            default:
                failCLI("Unknown option for bookmarks: '\(arg)'", code: 2)
            }
        }
        await runReadOnlyMCPTool(toolName: "get_bookmarks", arguments: toolArgs, dataDir: dataDir, clientLabel: defaultClientLabel)

    case "relabel-speakers":
        var dataDir = globalDataDir
        var sessionId: String?
        var planPath: String?
        var rawSpeaker: String?
        var chunkIds: [String] = []
        var fromChunkId: String?
        var toChunkId: String?
        var fromSequence: Int?
        var toSequence: Int?
        var fromOffsetSec: Double?
        var toOffsetSec: Double?
        var toName: String?
        var resetToRaw = false
        var updateAlias: Bool?
        var dryRun = false
        var allowEgressDisabled = false
        var clientName = defaultClientLabel

        var i = 0
        while i < subcommandArgs.count {
            let arg = subcommandArgs[i]
            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--data-dir":
                dataDir = URL(fileURLWithPath: requireFlagValue(subcommandArgs, index: i, flag: arg), isDirectory: true)
                i += 2
            case "--session-id":
                sessionId = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--plan":
                planPath = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--raw-speaker":
                rawSpeaker = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--chunk-id":
                chunkIds.append(requireFlagValue(subcommandArgs, index: i, flag: arg))
                i += 2
            case "--from-chunk":
                fromChunkId = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--to-chunk":
                toChunkId = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--from-seq":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw) else {
                    failCLI("Invalid --from-seq '\(raw)'. Expected integer.", code: 2)
                }
                fromSequence = val
                i += 2
            case "--to-seq":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Int(raw) else {
                    failCLI("Invalid --to-seq '\(raw)'. Expected integer.", code: 2)
                }
                toSequence = val
                i += 2
            case "--from-sec":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Double(raw) else {
                    failCLI("Invalid --from-sec '\(raw)'. Expected number.", code: 2)
                }
                fromOffsetSec = val
                i += 2
            case "--to-sec":
                let raw = requireFlagValue(subcommandArgs, index: i, flag: arg)
                guard let val = Double(raw) else {
                    failCLI("Invalid --to-sec '\(raw)'. Expected number.", code: 2)
                }
                toOffsetSec = val
                i += 2
            case "--to":
                toName = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            case "--reset-raw":
                resetToRaw = true
                i += 1
            case "--update-alias":
                updateAlias = true
                i += 1
            case "--no-update-alias":
                updateAlias = false
                i += 1
            case "--dry-run":
                dryRun = true
                i += 1
            case "--allow-egress-disabled":
                allowEgressDisabled = true
                i += 1
            case "--client":
                clientName = requireFlagValue(subcommandArgs, index: i, flag: arg)
                i += 2
            default:
                failCLI("Unknown option for relabel-speakers: '\(arg)'", code: 2)
            }
        }

        let operations: [SpeakerRelabelOperation]
        if let planPath {
            let planData: Data
            if planPath == "-" {
                planData = FileHandle.standardInput.readDataToEndOfFile()
            } else {
                do {
                    planData = try Data(contentsOf: URL(fileURLWithPath: planPath))
                } catch {
                    failCLI("Failed to read plan file '\(planPath)': \(error.localizedDescription)", code: 2)
                }
            }
            let decoder = MeetingCoding.makeDecoder()
            if let plan = try? decoder.decode(SpeakerRelabelPlan.self, from: planData) {
                operations = plan.operations
            } else if let directOps = try? decoder.decode([SpeakerRelabelOperation].self, from: planData) {
                operations = directOps
            } else {
                failCLI("Invalid relabel plan JSON: expected {\"operations\": [...]} or an array of operations.", code: 2)
            }
        } else {
            let singleOp = SpeakerRelabelOperation(
                rawSpeaker: rawSpeaker,
                chunkIds: chunkIds.isEmpty ? nil : chunkIds,
                fromChunkId: fromChunkId,
                toChunkId: toChunkId,
                fromSequence: fromSequence,
                toSequence: toSequence,
                fromOffsetSec: fromOffsetSec,
                toOffsetSec: toOffsetSec,
                toName: toName,
                resetToRaw: resetToRaw ? true : nil,
                updateAlias: updateAlias
            )
            operations = [singleOp]
        }

        let baseDir = dataDir ?? SessionStore.defaultBaseDirectory()
        let store = SessionStore(baseDirectory: baseDir)
        let auditStore = MCPAccessAuditStore(baseDirectory: store.baseDirectory)
        let controlClient = LocalAppControlClient(baseDirectory: baseDir, executablePath: executablePath)
        let cfg = controlClient.loadConfig()

        do {
            let resolvedSession: LoadedSession?
            if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                resolvedSession = try await store.loadSession(sessionId: sid)
            } else {
                resolvedSession = try await store.loadLatestSession()
            }
            guard let targetSession = resolvedSession else {
                failCLI("No session found to relabel.")
            }
            let targetId = targetSession.metadata.sessionId
            if targetSession.metadata.aiEgressDisabled && !allowEgressDisabled {
                await auditStore.record(MCPAccessAuditEntry(
                    transport: "cli",
                    toolName: "relabel_speakers",
                    status: "blocked",
                    clientName: clientName,
                    sessionId: targetId
                ))
                failCLI("Session '\(targetId)' has ai_egress_disabled=true; refusing external relabeling without --allow-egress-disabled.")
            }

            if !dryRun && (targetSession.metadata.status == .recording || targetSession.metadata.status == .paused) {
                await auditStore.record(MCPAccessAuditEntry(
                    transport: "cli",
                    toolName: "relabel_speakers",
                    status: "blocked",
                    clientName: clientName,
                    sessionId: targetId
                ))
                failCLI("Session '\(targetId)' is currently \(targetSession.metadata.status.rawValue); refusing non-dry-run batch relabeling while recording/paused to prevent losing live ASR segments. Stop the session first or pass --dry-run.")
            }

            if !dryRun {
                let isLockHeldForDir = AppDataDirectoryLock.isHeldByAnotherProcess(baseDirectory: baseDir)
                let isDefaultDir = baseDir.standardizedFileURL == SessionStore.defaultBaseDirectory().standardizedFileURL
                let hasLocalConfig = FileManager.default.fileExists(atPath: store.configFileURL.path)
                let shouldProbeHTTP = isDefaultDir || (isLockHeldForDir && hasLocalConfig)
                let isAppHTTPReachable: Bool
                if shouldProbeHTTP {
                    isAppHTTPReachable = (await controlClient.probeHealth(port: cfg.mcpPort, timeoutSeconds: 0.5)).isRunning
                } else {
                    isAppHTTPReachable = false
                }

                if isAppHTTPReachable {
                    // Serialize through the running MeetingCopilot.app instance so its SessionStore cache,
                    // trailing ASR queue, post-meeting polisher, and open Workbench UI stay strictly consistent.
                    let req = RelabelSpeakersRequest(
                        sessionId: targetId,
                        operations: operations,
                        dryRun: false,
                        allowEgressDisabled: allowEgressDisabled
                    )
                    let appResult = try await controlClient.relabelSpeakers(req, clientName: clientName)
                    printJSON(appResult)
                } else if isLockHeldForDir {
                    await auditStore.record(MCPAccessAuditEntry(
                        transport: "cli",
                        toolName: "relabel_speakers",
                        status: "blocked",
                        clientName: clientName,
                        sessionId: targetId
                    ))
                    failCLI("MeetingCopilot.app is currently running against this data directory while local HTTP/Agent control is unavailable; refusing offline disk rewrite to prevent losing trailing ASR segments. Enable '允许本机已鉴权 CLI / MCP 控制' in Settings, or quit MeetingCopilot.app first.")
                }
            }

            let result = try await store.relabelSpeakers(
                sessionId: targetId,
                operations: operations,
                dryRun: dryRun
            )
            await auditStore.record(MCPAccessAuditEntry(
                transport: "cli",
                toolName: dryRun ? "relabel_speakers_dry_run" : "relabel_speakers",
                status: "ok",
                resultCount: result.changedSegmentCount,
                clientName: clientName,
                sessionId: targetId
            ))
            printJSON(result)
        } catch {
            await auditStore.record(MCPAccessAuditEntry(
                transport: "cli",
                toolName: "relabel_speakers",
                status: "error",
                clientName: clientName,
                sessionId: sessionId
            ))
            failCLI(error.localizedDescription)
        }

    default:
        failCLI("Unknown subcommand '\(subcommand)'", code: 2)
    }
}

// Default: Standalone stdio MCP server mode (100% backwards-compatible)
let baseDir = globalDataDir ?? SessionStore.defaultBaseDirectory()
let store = SessionStore(baseDirectory: baseDir)
let auditStore = MCPAccessAuditStore(baseDirectory: store.baseDirectory)
let controlClient = LocalAppControlClient(
    baseDirectory: store.baseDirectory,
    executablePath: executablePath
)
let handler = MCPProtocolHandler(
    store: store,
    auditStore: auditStore,
    transportName: "stdio",
    defaultClientName: resolveParentProcessName(),
    controlHandler: controlClient,
    controlEnabledProvider: {
        controlClient.isAgentControlEnabled()
    }
)

while let rawLine = readLine(strippingNewline: true) {
    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
        continue
    }
    if let responseData = await handler.handleMessage(data),
       let responseText = String(data: responseData, encoding: .utf8) {
        FileHandle.standardOutput.write(Data((responseText + "\n").utf8))
        fflush(stdout)
    }
}
