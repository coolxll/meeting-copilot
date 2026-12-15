import Darwin
import Foundation

/// Privacy-safe metadata-only audit entry for local MCP tool invocations.
///
/// HARD PRIVACY INVARIANT:
/// Never add query strings, transcript text, session titles, file paths, or bearer tokens to this type.
public struct MCPAccessAuditEntry: Codable, Sendable, Equatable, Hashable {
    public let timestamp: Date
    public let transport: String
    public let toolName: String
    public let status: String
    public let resultCount: Int?
    public let clientName: String?
    public let sessionId: String?

    public init(
        timestamp: Date = Date(),
        transport: String,
        toolName: String,
        status: String,
        resultCount: Int? = nil,
        clientName: String? = nil,
        sessionId: String? = nil
    ) {
        self.timestamp = timestamp
        self.transport = Self.sanitizeIdentifier(transport, fallback: "unknown", maxLength: 16)
        self.toolName = Self.sanitizeIdentifier(toolName, fallback: "unknown", maxLength: 64)
        self.status = Self.sanitizeStatus(status)
        self.resultCount = resultCount
        self.clientName = Self.sanitizeOptionalClientName(clientName)
        self.sessionId = Self.sanitizeOptionalIdentifier(sessionId, maxLength: 64)
    }

    private static func sanitizeOptionalIdentifier(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let str = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        guard !str.isEmpty else { return nil }
        return str.count > maxLength ? String(str.prefix(maxLength)) : str
    }

    private static func sanitizeOptionalClientName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let str = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        guard !str.isEmpty else { return nil }
        return str.count > 48 ? String(str.prefix(48)) : str
    }

    private static func sanitizeIdentifier(_ raw: String, fallback: String, maxLength: Int) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let str = String(String.UnicodeScalarView(cleaned))
        guard !str.isEmpty else { return fallback }
        if str.count > maxLength {
            return String(str.prefix(maxLength))
        }
        return str
    }

    private static func sanitizeStatus(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ok": return "ok"
        case "blocked": return "blocked"
        case "error": return "error"
        default: return "error"
        }
    }
}

/// Cross-process safe, bounded ring store (default max 100 entries) persisting metadata-only MCP access logs
/// as JSONL at `<baseDirectory>/mcp_access_audit.jsonl` with strict POSIX `0600` permissions.
public actor MCPAccessAuditStore {
    public static let maxEntries: Int = 100
    public static let filename: String = "mcp_access_audit.jsonl"

    nonisolated public let baseDirectory: URL
    nonisolated public let fileURL: URL
    nonisolated public let maxCapacity: Int

    private let fm = FileManager.default
    private let lockFileURL: URL

    public init(
        baseDirectory: URL = SessionStore.defaultBaseDirectory(),
        maxEntries: Int = MCPAccessAuditStore.maxEntries
    ) {
        self.baseDirectory = baseDirectory
        self.fileURL = baseDirectory.appendingPathComponent(Self.filename)
        self.lockFileURL = baseDirectory.appendingPathComponent(".mcp_access_audit.lock")
        self.maxCapacity = max(1, maxEntries)
    }

    /// Appends a single metadata-only audit entry, retaining only the latest `maxCapacity` entries on disk
    /// with atomic `0600` replacement.
    public func record(_ entry: MCPAccessAuditEntry) {
        do {
            try ensureBaseDirectoryExists()
            try withCrossProcessFileLock {
                var entries = readAllEntriesUnlocked()
                entries.append(entry)
                if entries.count > maxCapacity {
                    entries = Array(entries.suffix(maxCapacity))
                }
                try writeAllEntriesAtomic0600(entries)
            }
        } catch {
            // Audit persistence must never fail or crash an active MCP request.
        }
    }

    /// Returns up to `limit` most recent entries sorted newest-first, reading fresh state from disk
    /// so entries written by separate `stdio` and `http` processes are both visible.
    public func recent(limit: Int = 20) -> [MCPAccessAuditEntry] {
        guard limit > 0 else { return [] }
        let entries = readAllEntriesUnlocked()
        guard !entries.isEmpty else { return [] }
        return Array(entries.suffix(limit).reversed())
    }

    /// Removes the audit log file from disk.
    public func clear() {
        do {
            try withCrossProcessFileLock {
                if fm.fileExists(atPath: fileURL.path) {
                    try fm.removeItem(at: fileURL)
                }
            }
        } catch {
            try? fm.removeItem(at: fileURL)
        }
    }

    // MARK: - Disk I/O Helpers

    private func ensureBaseDirectoryExists() throws {
        if !fm.fileExists(atPath: baseDirectory.path) {
            try fm.createDirectory(
                at: baseDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    private func withCrossProcessFileLock<T>(_ body: () throws -> T) throws -> T {
        let lockFd = Darwin.open(
            lockFileURL.path,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_EXLOCK,
            mode_t(0o600)
        )
        guard lockFd >= 0 else {
            return try body()
        }
        defer {
            Darwin.close(lockFd)
        }
        _ = Darwin.fchmod(lockFd, mode_t(0o600))
        return try body()
    }

    private func readAllEntriesUnlocked() -> [MCPAccessAuditEntry] {
        guard fm.fileExists(atPath: fileURL.path),
              let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }
        let decoder = MeetingCoding.makeDecoder()
        var entries: [MCPAccessAuditEntry] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let decoded = try? decoder.decode(MCPAccessAuditEntry.self, from: data) {
                entries.append(decoded)
            }
        }
        return entries
    }

    private func writeAllEntriesAtomic0600(_ entries: [MCPAccessAuditEntry]) throws {
        let encoder = MeetingCoding.makeEncoder(prettyPrinted: false)
        var payload = Data()
        for entry in entries {
            let lineData = try encoder.encode(entry)
            payload.append(lineData)
            payload.append(0x0A) // '\n'
        }

        let tmpURL = baseDirectory.appendingPathComponent(".\(Self.filename).\(UUID().uuidString).tmp")
        var fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            let err = String(cString: strerror(errno))
            throw SessionStoreError.ioFailure("无法创建临时 MCP 审计日志文件: \(err)")
        }

        var promoted = false
        defer {
            if fd >= 0 {
                Darwin.close(fd)
            }
            if !promoted {
                try? fm.removeItem(at: tmpURL)
            }
        }

        _ = Darwin.fchmod(fd, mode_t(0o600))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)

        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < payload.count {
                let n = Darwin.write(fd, base.advanced(by: written), payload.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    let err = String(cString: strerror(errno))
                    throw SessionStoreError.ioFailure("写入 MCP 审计日志文件失败: \(err)")
                }
                written += n
            }
        }

        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        fd = -1

        guard Darwin.rename(tmpURL.path, fileURL.path) == 0 else {
            let err = String(cString: strerror(errno))
            throw SessionStoreError.ioFailure("无法原子替换 MCP 审计日志文件: \(err)")
        }
        promoted = true
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
