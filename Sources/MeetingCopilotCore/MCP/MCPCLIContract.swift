import Foundation

/// Semantic exit codes for `meeting-copilot-mcp` / `meeting-copilot` CLI commands.
///
/// - `0` (`ok`): Command succeeded.
/// - `1` (`runtime_error`): General runtime, I/O, or unexpected failure.
/// - `2` (`invalid_usage`): Unknown subcommand/flag, missing required argument, or invalid input/JSON.
/// - `3` (`policy_blocked`): Blocked by privacy/security gate (`ai_egress_disabled`, `agentControlEnabled=false`, missing/invalid bearer token, or active app lock).
/// - `4` (`not_found`): Target session, handoff, or `MeetingCopilot.app` bundle not found.
/// - `5` (`conflict`): State precondition conflict (e.g. no active session for `push-card`, or non-dry-run `relabel-speakers` on recording/paused session).
public enum MCPCLIExitCode: Int32, Codable, Sendable, Equatable {
    case ok = 0
    case runtimeError = 1
    case invalidUsage = 2
    case policyBlocked = 3
    case notFound = 4
    case stateConflict = 5

    public var machineCode: String {
        switch self {
        case .ok: return "ok"
        case .runtimeError: return "runtime_error"
        case .invalidUsage: return "invalid_usage"
        case .policyBlocked: return "policy_blocked"
        case .notFound: return "not_found"
        case .stateConflict: return "conflict"
        }
    }
}

public struct MCPCLIVersionPayload: Codable, Sendable, Equatable {
    public let name: String
    public let version: String
    public let protocolVersions: [String]

    public init(
        name: String = MCPProtocolHandler.serverName,
        version: String = MCPProtocolHandler.serverVersion,
        protocolVersions: [String] = MCPProtocolHandler.supportedProtocolVersions.sorted()
    ) {
        self.name = name
        self.version = version
        self.protocolVersions = protocolVersions
    }
}

public struct MCPCLIErrorPayload: Codable, Sendable, Equatable {
    public let ok: Bool
    public let code: String
    public let exitCode: Int32
    public let error: String
    public let hint: String?

    public init(exitCode: MCPCLIExitCode, error: String, hint: String? = nil) {
        self.ok = false
        self.code = exitCode.machineCode
        self.exitCode = exitCode.rawValue
        self.error = error
        self.hint = hint
    }
}

public struct MCPCLIToolCallResult: Sendable, Equatable {
    public let text: String
    public let isError: Bool
    public let auditStatus: String
    public let exitCode: MCPCLIExitCode
    public let hint: String?

    public init(
        text: String,
        isError: Bool,
        auditStatus: String,
        exitCode: MCPCLIExitCode,
        hint: String? = nil
    ) {
        self.text = text
        self.isError = isError
        self.auditStatus = auditStatus
        self.exitCode = exitCode
        self.hint = hint
    }
}

public enum MCPCLIContract {
    /// Formats `--version` output: pure JSON when `jsonMode == true`, backwards-compatible plain text otherwise.
    public static func formatVersionOutput(
        payload: MCPCLIVersionPayload = MCPCLIVersionPayload(),
        jsonMode: Bool
    ) -> String {
        guard jsonMode else {
            return "\(payload.name) \(payload.version)"
        }
        if let data = try? MeetingCoding.makeEncoder(prettyPrinted: false).encode(payload),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{\"name\":\"\(payload.name)\",\"version\":\"\(payload.version)\"}"
    }

    /// Formats stderr error output: single-line structured JSON when `jsonMode == true`,
    /// backwards-compatible `Error: <message>` plain text otherwise.
    public static func formatErrorOutput(
        message: String,
        exitCode: MCPCLIExitCode,
        hint: String? = nil,
        jsonMode: Bool
    ) -> String {
        if jsonMode {
            let payload = MCPCLIErrorPayload(exitCode: exitCode, error: message, hint: hint)
            if let data = try? MeetingCoding.makeEncoder(prettyPrinted: false).encode(payload),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return "{\"code\":\"\(exitCode.machineCode)\",\"error\":\"Failed to encode error\",\"exitCode\":\(exitCode.rawValue),\"ok\":false}"
        }
        if let hint, !hint.isEmpty, !message.contains(hint) {
            return "Error: \(message)\nHint: \(hint)"
        }
        return "Error: \(message)"
    }

    /// Maps Swift errors raised by `SessionStore`, `LocalAppControlClient`, or `MCPProtocolHandler`
    /// into semantic CLI exit codes and self-healing recovery hints.
    public static func classifyError(_ error: Error) -> (exitCode: MCPCLIExitCode, message: String, hint: String?) {
        if let mcpErr = error as? MCPProtocolError {
            switch mcpErr {
            case .egressDisabled:
                return (
                    .policyBlocked,
                    mcpErr.localizedDescription,
                    "Stop reading this session's content; run 'meeting-copilot sessions --json' to inspect ai_egress_disabled on other sessions."
                )
            }
        }

        if let ctrlErr = error as? LocalSessionControlError {
            switch ctrlErr {
            case .controlDisabled:
                return (
                    .policyBlocked,
                    ctrlErr.localizedDescription,
                    "Enable Settings -> 工作区与 Agent -> 允许本机已鉴权 CLI / MCP 启动新会议与推卡."
                )
            case .unauthorized:
                return (
                    .policyBlocked,
                    ctrlErr.localizedDescription,
                    "Ensure MeetingCopilot.app has generated the 0600 mcp_token file and that local agent control is enabled."
                )
            case .invalidInput:
                return (
                    .invalidUsage,
                    ctrlErr.localizedDescription,
                    "Run 'meeting-copilot --help' to inspect valid flags, enums, and length limits."
                )
            case .conflict, .noActiveSession:
                return (
                    .stateConflict,
                    ctrlErr.localizedDescription,
                    "Run 'meeting-copilot status --json' to check recording state, or start a meeting first with 'meeting-copilot start --json'."
                )
            case .operationFailed(let msg):
                if msg.contains("未找到 MeetingCopilot.app") {
                    return (
                        .notFound,
                        msg,
                        "Install MeetingCopilot.app into /Applications or pass --app /path/to/MeetingCopilot.app (or set MEETING_COPILOT_APP)."
                    )
                }
                return (.runtimeError, msg, nil)
            }
        }

        if let storeErr = error as? SessionStoreError {
            switch storeErr {
            case .sessionNotFound(let sid):
                return (
                    .notFound,
                    "Session '\(sid)' not found.",
                    "Run 'meeting-copilot sessions --json' to list valid session IDs, or omit --session-id to use the latest session."
                )
            default:
                return (.runtimeError, storeErr.localizedDescription, nil)
            }
        }

        let desc = error.localizedDescription
        let lower = desc.lowercased()
        if lower.contains("not found") || desc.contains("未找到") || desc.contains("不存在") {
            return (.notFound, desc, nil)
        }
        return (.runtimeError, desc, nil)
    }

    /// Maps an MCP tool error response + audit status into a semantic CLI exit code and hint.
    public static func classifyMCPToolError(
        message: String,
        auditStatus: String?
    ) -> (exitCode: MCPCLIExitCode, hint: String?) {
        if auditStatus == "blocked"
            || message.contains("ai_egress_disabled")
            || message.contains("Agent 控制未开启")
            || message.contains("unauthorized") {
            return (
                .policyBlocked,
                "Check privacy/opt-in state with 'meeting-copilot status --json' or 'meeting-copilot sessions --json'."
            )
        }
        let lower = message.lowercased()
        if lower.contains("missing required")
            || lower.contains("invalid ")
            || lower.contains("unknown tool")
            || lower.contains("path traversal")
            || lower.contains("escapes handoffs") {
            return (
                .invalidUsage,
                "Run 'meeting-copilot --help' or inspect the tool schema via MCP tools/list."
            )
        }
        if lower.contains("not found") || lower.contains("no meeting session found") || message.contains("未找到") {
            return (
                .notFound,
                "Run 'meeting-copilot sessions --json' to list available sessions."
            )
        }
        if lower.contains("no active session") || message.contains("没有活动会议") || lower.contains("conflict") {
            return (
                .stateConflict,
                "Run 'meeting-copilot status --json' to inspect the current recording state."
            )
        }
        return (.runtimeError, nil)
    }
}
