import Foundation
import Darwin
import MeetingCopilotCore

/// Zero-daemon standalone stdio MCP CLI for agy, Claude Desktop, Codex CLI, and Gemini CLI.
/// Reads line-delimited JSON-RPC 2.0 requests from stdin and writes single-line JSON responses to stdout.
let cliArgs = Array(CommandLine.arguments.dropFirst())
var customDataDir: URL?

var argIndex = 0
while argIndex < cliArgs.count {
    let arg = cliArgs[argIndex]
    switch arg {
    case "--data-dir":
        if argIndex + 1 < cliArgs.count {
            customDataDir = URL(fileURLWithPath: cliArgs[argIndex + 1], isDirectory: true)
            argIndex += 2
        } else {
            fputs("Error: --data-dir requires a directory path\n", stderr)
            Darwin.exit(2)
        }
    case "--version", "-v":
        print("\(MCPProtocolHandler.serverName) \(MCPProtocolHandler.serverVersion)")
        Darwin.exit(0)
    case "--help", "-h":
        print("""
        Usage: meeting-copilot-mcp [--data-dir <path>] [--version]
        Standalone read-only stdio MCP server for Meeting Copilot local sessions (0 background daemon).
        """)
        Darwin.exit(0)
    default:
        argIndex += 1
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

let baseDir = customDataDir ?? SessionStore.defaultBaseDirectory()
let store = SessionStore(baseDirectory: baseDir)
let auditStore = MCPAccessAuditStore(baseDirectory: store.baseDirectory)
let handler = MCPProtocolHandler(
    store: store,
    auditStore: auditStore,
    transportName: "stdio",
    defaultClientName: resolveParentProcessName()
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
