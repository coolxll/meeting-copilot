import Foundation

/// Supported local AI client targets for zero-port `stdio` MCP configuration snippets.
public enum MCPClientTarget: String, CaseIterable, Sendable, Identifiable, Hashable {
    case codex = "Codex (~/.codex/config.toml)"
    case claudeCode = "Claude Code (CLI / .claude.json)"
    case cursor = "Cursor (~/.cursor/mcp.json)"
    case genericJSON = "通用 MCP JSON (Antigravity / Claude Desktop)"

    public var id: String { rawValue }

    public var displayName: String { rawValue }

    public var configFileHint: String {
        switch self {
        case .codex:
            return "~/.codex/config.toml"
        case .claudeCode:
            return "~/.claude.json"
        case .cursor:
            return "~/.cursor/mcp.json"
        case .genericJSON:
            return "mcp_config.json / claude_desktop_config.json"
        }
    }

    public var format: String {
        switch self {
        case .codex:
            return "toml"
        case .claudeCode, .cursor, .genericJSON:
            return "json"
        }
    }
}

/// Pure, Sendable generator for one-click zero-port `stdio` MCP client configurations
/// pointing directly to the bundled `meeting-copilot-mcp` native Swift helper binary.
public enum MCPConfigSnippetGenerator: Sendable {
    public static let helperBinaryName = "meeting-copilot-mcp"
    public static let bundledHelperRelativePath = "Contents/Resources/bin/meeting-copilot-mcp"
    public static let defaultApplicationsBinaryPath = "/Applications/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp"

    private struct StdioServerJSON: Encodable {
        let command: String
        let args: [String]
    }

    private struct MCPServersJSON: Encodable {
        let mcpServers: [String: StdioServerJSON]
    }

    /// Resolves the path to the bundled `meeting-copilot-mcp` stdio helper binary.
    ///
    /// Resolution order:
    /// 1. When `bundlePath` is a `.app` bundle, resolves `<bundle>/Contents/Resources/bin/meeting-copilot-mcp`
    ///    (falling back to an executable `fallbackRepoDistPath` only if the `.app` binary isn't present yet).
    /// 2. When `bundlePath` is a non-`.app` directory (e.g. `swift build` output), checks for a bundled or sibling executable.
    /// 3. If `fallbackRepoDistPath` is provided, normalizes and returns it.
    /// 4. Falls back to `/Applications/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp`.
    public static func resolveHelperBinaryPath(
        bundlePath: String? = Bundle.main.bundlePath,
        fallbackRepoDistPath: String? = nil
    ) -> String {
        let fm = FileManager()
        let normalizedFallback = normalizeFallbackPath(fallbackRepoDistPath)

        if let rawBundlePath = bundlePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawBundlePath.isEmpty {
            let bundleURL = URL(fileURLWithPath: rawBundlePath)
            let bundledCandidate = bundleURL.appendingPathComponent(bundledHelperRelativePath).path

            if bundleURL.pathExtension.lowercased() == "app" {
                if fm.isExecutableFile(atPath: bundledCandidate) {
                    return bundledCandidate
                }
                if let fallback = normalizedFallback, fm.isExecutableFile(atPath: fallback) {
                    return fallback
                }
                return bundledCandidate
            }

            if fm.isExecutableFile(atPath: bundledCandidate) {
                return bundledCandidate
            }

            let siblingCandidate = bundleURL.appendingPathComponent(helperBinaryName).path
            if fm.isExecutableFile(atPath: siblingCandidate) {
                return siblingCandidate
            }
        }

        if let fallback = normalizedFallback {
            return fallback
        }

        return defaultApplicationsBinaryPath
    }

    /// Generates a ready-to-paste zero-port `stdio` configuration snippet for the given MCP client target.
    public static func snippet(
        for target: MCPClientTarget,
        binaryPath: String = MCPConfigSnippetGenerator.resolveHelperBinaryPath(),
        args: [String] = []
    ) -> String {
        switch target {
        case .codex:
            return codexTOMLSnippet(binaryPath: binaryPath, args: args)
        case .claudeCode, .cursor, .genericJSON:
            return mcpServersJSONSnippet(binaryPath: binaryPath, args: args)
        }
    }

    /// Generates the one-line Claude Code CLI registration command using `--transport stdio`.
    public static func claudeCodeCLICommand(
        binaryPath: String = MCPConfigSnippetGenerator.resolveHelperBinaryPath(),
        serverName: String = MCPProtocolHandler.serverName,
        args: [String] = []
    ) -> String {
        let escapedBinary = escapeShellDoubleQuoted(binaryPath)
        var command = "claude mcp add --transport stdio \(serverName) -- \"\(escapedBinary)\""
        for arg in args {
            command += " \"\(escapeShellDoubleQuoted(arg))\""
        }
        return command
    }

    /// Escapes a Swift string for inclusion inside a TOML v1.0 basic string (`"..."`).
    public static func escapeTOMLBasicString(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: // '\'
                out.append("\\\\")
            case 0x22: // '"'
                out.append("\\\"")
            case 0x08: // backspace
                out.append("\\b")
            case 0x09: // tab
                out.append("\\t")
            case 0x0A: // LF
                out.append("\\n")
            case 0x0C: // form feed
                out.append("\\f")
            case 0x0D: // CR
                out.append("\\r")
            case 0x00...0x1F, 0x7F:
                out.append(String(format: "\\u%04X", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Escapes characters with special meaning inside POSIX shell double quotes (`"..."`).
    public static func escapeShellDoubleQuoted(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            switch ch {
            case "\\", "\"", "$", "`":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    // MARK: - Private Builders

    private static func codexTOMLSnippet(binaryPath: String, args: [String]) -> String {
        let escapedCommand = escapeTOMLBasicString(binaryPath)
        let formattedArgs: String
        if args.isEmpty {
            formattedArgs = "[]"
        } else {
            let escapedItems = args.map { "\"\(escapeTOMLBasicString($0))\"" }
            formattedArgs = "[\(escapedItems.joined(separator: ", "))]"
        }
        return """
        [mcp_servers.meeting_copilot]
        command = "\(escapedCommand)"
        args = \(formattedArgs)
        """
    }

    private static func mcpServersJSONSnippet(binaryPath: String, args: [String]) -> String {
        let payload = MCPServersJSON(
            mcpServers: [
                MCPProtocolHandler.serverName: StdioServerJSON(
                    command: binaryPath,
                    args: args
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private static func normalizeFallbackPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: trimmed)
        if url.pathExtension.lowercased() == "app" {
            return url.appendingPathComponent(bundledHelperRelativePath).path
        }
        return trimmed
    }
}
