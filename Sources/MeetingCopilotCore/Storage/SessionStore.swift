import Foundation
import Darwin
import os

public enum SessionStoreError: Error, LocalizedError, Sendable {
    case sessionNotFound(String)
    case invalidSymlinkTarget
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound(let id):
            return "未找到会话: \(id)"
        case .invalidSymlinkTarget:
            return "无法解析 latest 会话链接"
        case .ioFailure(let msg):
            return "本地存储读写失败: \(msg)"
        }
    }
}

/// Process-lifetime OS advisory lock (`flock`) held by `MeetingCopilotApp` on `<baseDirectory>/.app.lock`.
/// Automatically released by the kernel on clean exit or crash, letting standalone CLI tools detect
/// when an app instance owns the data directory even if local HTTP MCP / Agent control is disabled.
public final class AppDataDirectoryLock: @unchecked Sendable {
    public static let lockFilename = ".app.lock"

    private let lock = OSAllocatedUnfairLock<Int32>(initialState: -1)
    public let lockFileURL: URL

    public init(baseDirectory: URL) {
        self.lockFileURL = baseDirectory.appendingPathComponent(Self.lockFilename)
    }

    @discardableResult
    public func acquire() -> Bool {
        lock.withLock { fd in
            if fd >= 0 { return true }
            let dir = lockFileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let opened = Darwin.open(
                lockFileURL.path,
                O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK,
                mode_t(0o600)
            )
            guard opened >= 0 else { return false }
            _ = Darwin.fchmod(opened, mode_t(0o600))
            fd = opened
            return true
        }
    }

    public func release() {
        lock.withLock { fd in
            guard fd >= 0 else { return }
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit {
        release()
    }

    /// Returns `true` iff another live process (or open lock handle) currently holds the exclusive
    /// advisory lock for `baseDirectory`.
    public static func isHeldByAnotherProcess(baseDirectory: URL) -> Bool {
        let url = baseDirectory.appendingPathComponent(lockFilename)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        let fd = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
        if fd >= 0 {
            Darwin.close(fd)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }
}

public struct TranscriptSearchResult: Sendable, Equatable {
    public let hits: [TranscriptSearchHit]
    public let filteredEgressDisabledSessions: Int

    public init(hits: [TranscriptSearchHit], filteredEgressDisabledSessions: Int) {
        self.hits = hits
        self.filteredEgressDisabledSessions = filteredEgressDisabledSessions
    }
}

public actor SessionStore {
    private struct CachedSessionData {
        var metadata: SessionMetadata
        var segmentsByChunkId: [String: TranscriptSegment]
        var segments: [TranscriptSegment]
        var bookmarksById: [String: Bookmark]
        var bookmarks: [Bookmark]
        var markdownDirty: Bool
        var lastAccessAt: Date
    }

    private struct ScheduledMarkdownFlush: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    nonisolated public let baseDirectory: URL
    nonisolated public let sessionsDirectory: URL
    nonisolated public let configFileURL: URL
    nonisolated public let latestSymlinkURL: URL
    nonisolated public let markdownDebounceSeconds: TimeInterval

    private let fm = FileManager.default
    private let maxCachedSessions = 4
    private var sessionCache: [String: CachedSessionData] = [:]
    private let markdownFlushTasks = OSAllocatedUnfairLock<[String: ScheduledMarkdownFlush]>(initialState: [:])

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("MeetingCopilot", isDirectory: true)
    }

    public init(
        baseDirectory: URL = SessionStore.defaultBaseDirectory(),
        markdownDebounceSeconds: TimeInterval = 2.0
    ) {
        self.baseDirectory = baseDirectory
        self.sessionsDirectory = baseDirectory.appendingPathComponent("sessions", isDirectory: true)
        self.configFileURL = baseDirectory.appendingPathComponent("config.json")
        self.latestSymlinkURL = sessionsDirectory.appendingPathComponent("latest")
        self.markdownDebounceSeconds = max(0, markdownDebounceSeconds)
    }

    deinit {
        let tasks = markdownFlushTasks.withLock { map -> [Task<Void, Never>] in
            let all = map.values.map(\.task)
            map.removeAll()
            return all
        }
        for task in tasks {
            task.cancel()
        }
    }

    // MARK: - Directories

    public func ensureDirectoriesExist() throws {
        if !fm.fileExists(atPath: baseDirectory.path) {
            try fm.createDirectory(
                at: baseDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        if !fm.fileExists(atPath: sessionsDirectory.path) {
            try fm.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    public static func isValidSessionId(_ sessionId: String) -> Bool {
        guard !sessionId.isEmpty,
              sessionId != ".",
              sessionId != "..",
              !sessionId.contains("/"),
              !sessionId.contains("\\"),
              !sessionId.contains("..") else {
            return false
        }
        return !sessionId.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    public func sessionDirectory(for sessionId: String) -> URL {
        sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
    }

    public func chunksDirectory(for sessionId: String) -> URL {
        sessionDirectory(for: sessionId).appendingPathComponent("chunks", isDirectory: true)
    }

    public func chunkFileURL(sessionId: String, filename: String) -> URL {
        chunksDirectory(for: sessionId).appendingPathComponent(filename)
    }

    public func chunksManifestFileURL(for sessionId: String) -> URL {
        sessionDirectory(for: sessionId).appendingPathComponent("chunks_manifest.jsonl")
    }

    public func cardsFileURL(for sessionId: String) -> URL {
        sessionDirectory(for: sessionId).appendingPathComponent("cards.jsonl")
    }

    public func llmUsageFileURL(for sessionId: String) -> URL {
        sessionDirectory(for: sessionId).appendingPathComponent("llm_usage.jsonl")
    }

    public func handoffsDirectory(for sessionId: String) -> URL {
        sessionDirectory(for: sessionId).appendingPathComponent("handoffs", isDirectory: true)
    }

    public func knownTermsFileURL() -> URL {
        baseDirectory.appendingPathComponent("known_terms.json")
    }

    public func mcpTokenFileURL() -> URL {
        baseDirectory.appendingPathComponent("mcp_token")
    }

    /// Atomically writes the local MCP bearer token to `mcp_token` with strict `0o600` permissions.
    /// Creates the temporary file with `0o600` BEFORE writing token bytes so the file is never world-readable even briefly.
    public func writeMCPTokenFile(_ token: String) throws {
        try ensureDirectoriesExist()
        let targetURL = mcpTokenFileURL()
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            return
        }

        let tmpURL = baseDirectory.appendingPathComponent(".mcp_token.\(UUID().uuidString).tmp")
        var fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            let err = String(cString: strerror(errno))
            throw SessionStoreError.ioFailure("无法创建临时 MCP 令牌文件: \(err)")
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

        let payload = Data(trimmed.utf8)
        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < payload.count {
                let n = Darwin.write(fd, base.advanced(by: written), payload.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    let err = String(cString: strerror(errno))
                    throw SessionStoreError.ioFailure("写入 MCP 令牌文件失败: \(err)")
                }
                written += n
            }
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        fd = -1

        guard Darwin.rename(tmpURL.path, targetURL.path) == 0 else {
            let err = String(cString: strerror(errno))
            throw SessionStoreError.ioFailure("无法原子替换 MCP 令牌文件: \(err)")
        }
        promoted = true
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
    }

    // MARK: - Config

    public func loadConfig() throws -> AppConfig {
        try ensureDirectoriesExist()
        guard fm.fileExists(atPath: configFileURL.path) else {
            return AppConfig()
        }
        let data = try Data(contentsOf: configFileURL)
        return try MeetingCoding.makeDecoder().decode(AppConfig.self, from: data)
    }

    public func saveConfig(_ config: AppConfig) throws {
        try ensureDirectoriesExist()
        let data = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(config)
        try atomicWrite(data: data, to: configFileURL)
    }

    /// Atomically reloads the latest on-disk `config.json` (or default `AppConfig()`),
    /// applies a field-level mutation inside the `SessionStore` actor, saves atomically,
    /// and returns the updated configuration so concurrent field saves never clobber each other.
    @discardableResult
    public func updateConfig(
        _ mutate: @Sendable (inout AppConfig) -> Void
    ) async throws -> AppConfig {
        var cfg = (try? loadConfig()) ?? AppConfig()
        mutate(&cfg)
        try saveConfig(cfg)
        return cfg
    }

    // MARK: - Session Lifecycle

    public func createSession(
        title: String,
        scenario: ScenarioProfile,
        audioMode: RecordingMode,
        captureEngine: CaptureEngineKind,
        asrProvider: String,
        audioRetentionDays: Int = 30,
        preMeetingContext: String? = nil,
        boundDirs: [String] = [],
        contextFiles: [String] = [],
        sidebarPaused: Bool = false,
        aiEgressDisabled: Bool = false,
        startedAt: Date = Date()
    ) throws -> SessionMetadata {
        try ensureDirectoriesExist()

        let prefix = MeetingCoding.formatSessionPrefix(startedAt)
        let slug = MeetingCoding.slugify(title)
        var candidateId = "\(prefix)_\(slug)"
        var suffix = 2
        while fm.fileExists(atPath: sessionDirectory(for: candidateId).path) {
            candidateId = "\(prefix)_\(slug)-\(suffix)"
            suffix += 1
        }

        let dir = sessionDirectory(for: candidateId)
        let chunksDir = chunksDirectory(for: candidateId)
        try fm.createDirectory(at: chunksDir, withIntermediateDirectories: true)

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContext = preMeetingContext?.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = SessionMetadata(
            sessionId: candidateId,
            title: cleanTitle.isEmpty ? "Untitled Meeting" : cleanTitle,
            scenario: scenario,
            audioMode: audioMode,
            captureEngine: captureEngine,
            asrProvider: asrProvider,
            startedAt: startedAt,
            endedAt: nil,
            status: .recording,
            audioRetentionDays: audioRetentionDays,
            audioArchivedPath: nil,
            preMeetingContext: cleanContext?.isEmpty == true ? nil : cleanContext,
            boundDirs: boundDirs,
            contextFiles: contextFiles,
            sidebarPaused: sidebarPaused,
            aiEgressDisabled: aiEgressDisabled
        )

        try writeMetadata(metadata, in: dir)

        let transcriptJSONL = dir.appendingPathComponent("transcript.jsonl")
        let bookmarksJSONL = dir.appendingPathComponent("bookmarks.jsonl")
        if !fm.fileExists(atPath: transcriptJSONL.path) {
            fm.createFile(atPath: transcriptJSONL.path, contents: Data())
        }
        if !fm.fileExists(atPath: bookmarksJSONL.path) {
            fm.createFile(atPath: bookmarksJSONL.path, contents: Data())
        }

        try renderAndWriteTranscriptMarkdown(metadata: metadata, segments: [], bookmarks: [], in: dir)
        try updateLatestSymlink(to: candidateId)

        sessionCache[candidateId] = CachedSessionData(
            metadata: metadata,
            segmentsByChunkId: [:],
            segments: [],
            bookmarksById: [:],
            bookmarks: [],
            markdownDirty: false,
            lastAccessAt: Date()
        )
        evictCacheIfNeeded(keeping: candidateId)

        return metadata
    }

    public func updateSessionMetadata(_ metadata: SessionMetadata) throws {
        guard Self.isValidSessionId(metadata.sessionId) else {
            throw SessionStoreError.sessionNotFound(metadata.sessionId)
        }
        let dir = sessionDirectory(for: metadata.sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(metadata.sessionId)
        }
        try writeMetadata(metadata, in: dir)
        if var cached = sessionCache[metadata.sessionId] {
            cached.metadata = metadata
            cached.lastAccessAt = Date()
            sessionCache[metadata.sessionId] = cached
        }
    }

    /// Atomically reloads the latest `meta.json` inside the `SessionStore` actor, applies `transform`,
    /// persists via atomic write, updates any cached session entry, and returns the updated `SessionMetadata`.
    @discardableResult
    public func mutateSessionMetadata(
        sessionId: String,
        _ transform: @Sendable (inout SessionMetadata) -> Void
    ) throws -> SessionMetadata {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        let metaURL = dir.appendingPathComponent("meta.json")
        guard fm.fileExists(atPath: metaURL.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let decoder = MeetingCoding.makeDecoder()
        let metaData = try Data(contentsOf: metaURL)
        var metadata = try decoder.decode(SessionMetadata.self, from: metaData)
        transform(&metadata)
        try writeMetadata(metadata, in: dir)
        if var cached = sessionCache[sessionId] {
            cached.metadata = metadata
            cached.lastAccessAt = Date()
            sessionCache[sessionId] = cached
        }
        return metadata
    }

    /// Atomically persists per-session Steering Anchors in `meta.json` and updates active cache.
    @discardableResult
    public func updateSteeringAnchors(
        sessionId: String,
        anchors: [SteeringAnchor]
    ) async throws -> SessionMetadata {
        try mutateSessionMetadata(sessionId: sessionId) { meta in
            meta.steeringAnchors = anchors
        }
    }

    /// Losslessly renames speaker display labels without destroying `rawSpeakerLabel` or cascading
    /// across unrelated voiceprints.
    ///
    /// - `scope == .singleSegment`: updates only `anchorChunkId`; never modifies `meta.speakerAliases`.
    /// - `scope == .fromSegmentForward`: updates segments at or after `anchorChunkId` sharing the same
    ///   `effectiveRawSpeakerLabel`, preserving earlier segments, and updates `meta.speakerAliases[rawKey]`
    ///   so future live incoming segments follow.
    /// - `scope == .allMatchingRawSpeaker`: updates all segments in the session matching `effectiveRawSpeakerLabel`
    ///   and updates `meta.speakerAliases[rawKey]` (or removes it when restoring `toName == rawKey`).
    public func renameSpeaker(
        sessionId: String,
        fromLabel: String,
        toName: String,
        scope: SpeakerRenameScope = .allMatchingRawSpeaker,
        anchorChunkId: String? = nil,
        rawSpeakerLabel: String? = nil
    ) async throws -> (metadata: SessionMetadata, updatedSegments: [TranscriptSegment]) {
        let trimmedFrom = fromLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTo = toName.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitRaw = rawSpeakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAnchor = anchorChunkId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTo.isEmpty else {
            throw SessionStoreError.ioFailure("说话人目标名称不能为空")
        }
        guard !(explicitRaw?.isEmpty ?? true) || !(trimmedAnchor?.isEmpty ?? true) || !trimmedFrom.isEmpty else {
            throw SessionStoreError.ioFailure("说话人原始标签与目标名称均不能为空")
        }
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        cancelMarkdownFlushTask(for: sessionId)

        var loaded = try Self.loadSessionFromDisk(
            sessionsDirectory: sessionsDirectory,
            sessionId: sessionId,
            fileManager: fm
        )

        var sortedSegments = loaded.segments.sorted(by: Self.segmentComesBefore)
        let anchorIndex: Int?
        if let anchor = trimmedAnchor, !anchor.isEmpty {
            anchorIndex = sortedSegments.firstIndex(where: { $0.chunkId == anchor })
        } else {
            anchorIndex = nil
        }

        let targetRawKey: String
        if let raw = explicitRaw, !raw.isEmpty {
            targetRawKey = raw
        } else if let idx = anchorIndex {
            targetRawKey = sortedSegments[idx].effectiveRawSpeakerLabel
        } else {
            targetRawKey = trimmedFrom
        }
        guard !targetRawKey.isEmpty else {
            throw SessionStoreError.ioFailure("无法确定要重命名的原始声纹标签")
        }

        switch scope {
        case .singleSegment:
            guard let idx = anchorIndex else {
                throw SessionStoreError.ioFailure("未找到目标发言段落，无法仅改当前段")
            }
            sortedSegments[idx].applySpeakerDisplayOverride(trimmedTo)

        case .fromSegmentForward:
            guard let idx = anchorIndex else {
                throw SessionStoreError.ioFailure("未找到目标发言段落，无法从此段起往后改")
            }
            let anchorSeg = sortedSegments[idx]
            for i in idx..<sortedSegments.count {
                if sortedSegments[i].effectiveRawSpeakerLabel == targetRawKey {
                    sortedSegments[i].applySpeakerDisplayOverride(trimmedTo)
                }
            }
            // Persist a boundary-anchored rule instead of mutating session-wide `speakerAliases`,
            // so late-finishing or retried pre-anchor segments retain their earlier alias.
            loaded.metadata.speakerForwardAliasRules.removeAll { rule in
                rule.rawSpeakerLabel == targetRawKey && rule.anchorIsAtOrAfter(segment: anchorSeg)
            }
            loaded.metadata.speakerForwardAliasRules.append(
                SpeakerForwardAliasRule(
                    rawSpeakerLabel: targetRawKey,
                    anchorStartOffsetSec: anchorSeg.startOffsetSec,
                    anchorSequence: anchorSeg.sequence,
                    anchorChunkId: anchorSeg.chunkId,
                    targetName: trimmedTo
                )
            )

        case .allMatchingRawSpeaker:
            for i in sortedSegments.indices {
                if sortedSegments[i].effectiveRawSpeakerLabel == targetRawKey {
                    sortedSegments[i].applySpeakerDisplayOverride(trimmedTo)
                }
            }
            loaded.metadata.speakerForwardAliasRules.removeAll { $0.rawSpeakerLabel == targetRawKey }
            if trimmedTo == targetRawKey {
                loaded.metadata.speakerAliases.removeValue(forKey: targetRawKey)
            } else {
                loaded.metadata.speakerAliases[targetRawKey] = trimmedTo
            }
        }

        try persistRewrittenTranscript(
            sessionId: sessionId,
            dir: dir,
            metadata: loaded.metadata,
            sortedSegments: sortedSegments,
            bookmarks: loaded.bookmarks
        )

        return (metadata: loaded.metadata, updatedSegments: sortedSegments)
    }

    /// Applies a batch of lossless speaker relabeling operations (e.g. post-meeting semantic diarization
    /// driven by an agenda document) atomically on `transcript.jsonl`, `meta.json`, and `transcript.md`.
    public func relabelSpeakers(
        sessionId: String,
        operations: [SpeakerRelabelOperation],
        dryRun: Bool = false
    ) async throws -> SpeakerRelabelResult {
        guard !operations.isEmpty else {
            throw SessionStoreError.ioFailure("批量重标操作列表不能为空")
        }
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        if !dryRun {
            cancelMarkdownFlushTask(for: sessionId)
        }

        var loaded = try Self.loadSessionFromDisk(
            sessionsDirectory: sessionsDirectory,
            sessionId: sessionId,
            fileManager: fm
        )
        let originalSegments = loaded.segments.sorted(by: Self.segmentComesBefore)
        var workingSegments = originalSegments

        for (opIdx, op) in operations.enumerated() {
            let resetToRaw = op.resetToRaw ?? false
            let trimmedTo = op.toName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !resetToRaw && trimmedTo.isEmpty {
                throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则缺少目标名称 `toName`（或需指定 `resetToRaw: true`）")
            }

            let trimmedRaw = op.rawSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanRaw = (trimmedRaw?.isEmpty == false) ? trimmedRaw : nil
            let chunkIdSet: Set<String>? = {
                guard let ids = op.chunkIds, !ids.isEmpty else { return nil }
                let cleaned = ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                return cleaned.isEmpty ? nil : Set(cleaned)
            }()
            let cleanFromChunk = op.fromChunkId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanToChunk = op.toChunkId?.trimmingCharacters(in: .whitespacesAndNewlines)

            let hasSelector = cleanRaw != nil
                || chunkIdSet != nil
                || (cleanFromChunk?.isEmpty == false)
                || (cleanToChunk?.isEmpty == false)
                || op.fromSequence != nil
                || op.toSequence != nil
                || op.fromOffsetSec != nil
                || op.toOffsetSec != nil
            guard hasSelector else {
                throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则缺少匹配条件（rawSpeaker / chunkIds / fromChunkId / fromSequence / fromOffsetSec）")
            }

            let fromIdx: Int?
            if let fromId = cleanFromChunk, !fromId.isEmpty {
                guard let found = workingSegments.firstIndex(where: { $0.chunkId == fromId }) else {
                    throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则未找到起始段落 fromChunkId=\(fromId)")
                }
                fromIdx = found
            } else {
                fromIdx = nil
            }

            let toIdx: Int?
            if let toId = cleanToChunk, !toId.isEmpty {
                guard let found = workingSegments.firstIndex(where: { $0.chunkId == toId }) else {
                    throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则未找到结束段落 toChunkId=\(toId)")
                }
                toIdx = found
            } else {
                toIdx = nil
            }

            if let f = fromIdx, let t = toIdx, f > t {
                throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则的 fromChunkId 晚于 toChunkId")
            }
            if let fs = op.fromSequence, let ts = op.toSequence, fs > ts {
                throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则的 fromSequence(\(fs)) 大于 toSequence(\(ts))")
            }
            if let fo = op.fromOffsetSec, let to = op.toOffsetSec, fo > to {
                throw SessionStoreError.ioFailure("第 \(opIdx + 1) 条重标规则的 fromOffsetSec(\(fo)) 大于 toOffsetSec(\(to))")
            }

            for i in workingSegments.indices {
                let seg = workingSegments[i]
                if let raw = cleanRaw, seg.effectiveRawSpeakerLabel != raw {
                    continue
                }
                if let ids = chunkIdSet, !ids.contains(seg.chunkId) {
                    continue
                }
                if let f = fromIdx, i < f {
                    continue
                }
                if let t = toIdx, i > t {
                    continue
                }
                if let fs = op.fromSequence, seg.sequence < fs {
                    continue
                }
                if let ts = op.toSequence, seg.sequence > ts {
                    continue
                }
                if let fo = op.fromOffsetSec, seg.startOffsetSec + 0.001 < fo {
                    continue
                }
                if let to = op.toOffsetSec, seg.startOffsetSec - 0.001 > to {
                    continue
                }

                if resetToRaw {
                    workingSegments[i].restoreOriginalSpeakerLabel()
                } else {
                    workingSegments[i].applySpeakerDisplayOverride(trimmedTo)
                }
            }

            let shouldUpdateAlias = op.updateAlias ?? op.isSessionWideRawSpeakerRule
            if shouldUpdateAlias, let raw = cleanRaw {
                loaded.metadata.speakerForwardAliasRules.removeAll { $0.rawSpeakerLabel == raw }
                if resetToRaw || trimmedTo == raw {
                    loaded.metadata.speakerAliases.removeValue(forKey: raw)
                } else {
                    loaded.metadata.speakerAliases[raw] = trimmedTo
                }
            }
        }

        let changedCount = zip(originalSegments, workingSegments).reduce(into: 0) { count, pair in
            if pair.0.speakerLabel != pair.1.speakerLabel || pair.0.rawSpeakerLabel != pair.1.rawSpeakerLabel {
                count += 1
            }
        }

        if !dryRun {
            try persistRewrittenTranscript(
                sessionId: sessionId,
                dir: dir,
                metadata: loaded.metadata,
                sortedSegments: workingSegments,
                bookmarks: loaded.bookmarks
            )
        }

        // Compute resulting speaker distribution over visible segments (or all segments if none visible yet).
        let visibleOrAll = workingSegments.filter(\.isVisibleInTranscript)
        let statsSource = visibleOrAll.isEmpty ? workingSegments : visibleOrAll
        var countsByDisplay: [String: Int] = [:]
        var rawsByDisplay: [String: Set<String>] = [:]
        var displayOrder: [String] = []
        for seg in statsSource {
            let display = seg.effectiveSpeakerDisplayName
            if countsByDisplay[display] == nil {
                displayOrder.append(display)
            }
            countsByDisplay[display, default: 0] += 1
            rawsByDisplay[display, default: []].insert(seg.effectiveRawSpeakerLabel)
        }
        let distribution = displayOrder.map { display in
            SpeakerDistributionItem(
                displayName: display,
                rawSpeakerLabels: (rawsByDisplay[display] ?? []).sorted(),
                segmentCount: countsByDisplay[display] ?? 0
            )
        }

        return SpeakerRelabelResult(
            ok: true,
            sessionId: sessionId,
            dryRun: dryRun,
            appliedOperationCount: operations.count,
            changedSegmentCount: changedCount,
            totalSegmentCount: workingSegments.count,
            speakerAliases: loaded.metadata.speakerAliases,
            speakerDistribution: distribution
        )
    }

    private func persistRewrittenTranscript(
        sessionId: String,
        dir: URL,
        metadata: SessionMetadata,
        sortedSegments: [TranscriptSegment],
        bookmarks: [Bookmark]
    ) throws {
        var dedupedByChunkId: [String: TranscriptSegment] = [:]
        dedupedByChunkId.reserveCapacity(sortedSegments.count)
        for seg in sortedSegments {
            dedupedByChunkId[seg.chunkId] = seg
        }

        let encoder = MeetingCoding.makeEncoder(prettyPrinted: false)
        var jsonlData = Data()
        for seg in sortedSegments {
            let line = try encoder.encode(seg)
            jsonlData.append(line)
            jsonlData.append(0x0A)
        }

        try atomicWrite(data: jsonlData, to: dir.appendingPathComponent("transcript.jsonl"))
        try writeMetadata(metadata, in: dir)
        try renderAndWriteTranscriptMarkdown(
            metadata: metadata,
            segments: sortedSegments,
            bookmarks: bookmarks,
            in: dir
        )

        var bookmarksById: [String: Bookmark] = [:]
        bookmarksById.reserveCapacity(bookmarks.count)
        for bm in bookmarks {
            bookmarksById[bm.id] = bm
        }

        sessionCache[sessionId] = CachedSessionData(
            metadata: metadata,
            segmentsByChunkId: dedupedByChunkId,
            segments: sortedSegments,
            bookmarksById: bookmarksById,
            bookmarks: bookmarks,
            markdownDirty: false,
            lastAccessAt: Date()
        )
        evictCacheIfNeeded(keeping: sessionId)
    }

    public func endSession(sessionId: String, endedAt: Date = Date()) throws -> SessionMetadata {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        cancelMarkdownFlushTask(for: sessionId)
        var loaded = try Self.loadSessionFromDisk(
            sessionsDirectory: sessionsDirectory,
            sessionId: sessionId,
            fileManager: fm
        )
        loaded.metadata.status = .ended
        loaded.metadata.endedAt = endedAt
        try writeMetadata(loaded.metadata, in: loaded.directoryURL)
        try renderAndWriteTranscriptMarkdown(
            metadata: loaded.metadata,
            segments: loaded.segments,
            bookmarks: loaded.bookmarks,
            in: loaded.directoryURL
        )
        if sessionCache[sessionId] != nil {
            cacheLoadedSession(loaded, markdownDirty: false)
        }
        return loaded.metadata
    }

    @discardableResult
    public func saveSummary(_ summaryMarkdown: String, sessionId: String) throws -> URL {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let summaryURL = dir.appendingPathComponent("summary.md")
        try atomicWrite(data: Data(summaryMarkdown.utf8), to: summaryURL)
        return summaryURL
    }

    public func loadSummary(sessionId: String) throws -> String? {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let summaryURL = sessionDirectory(for: sessionId).appendingPathComponent("summary.md")
        guard fm.fileExists(atPath: summaryURL.path) else { return nil }
        return try String(contentsOf: summaryURL, encoding: .utf8)
    }

    public func writeSessionArtifact(_ data: Data, filename: String, sessionId: String) throws -> URL {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let targetURL = dir.appendingPathComponent(filename)
        guard targetURL.standardizedFileURL.deletingLastPathComponent() == dir.standardizedFileURL else {
            throw SessionStoreError.ioFailure("无效的文件名: \(filename)")
        }
        try atomicWrite(data: data, to: targetURL)
        return targetURL
    }

    // MARK: - Append-Only Transcript & Bookmarks

    private static func applySpeakerAliasIfPresent(
        to segment: TranscriptSegment,
        metadata: SessionMetadata
    ) -> TranscriptSegment {
        guard !segment.hasCustomSpeakerOverride,
              (!metadata.speakerAliases.isEmpty || !metadata.speakerForwardAliasRules.isEmpty) else {
            return segment
        }
        let rawKey = segment.effectiveRawSpeakerLabel
        guard let alias = metadata.resolvedSpeakerAlias(for: segment),
              !alias.isEmpty,
              alias != rawKey else {
            return segment
        }
        var updated = segment
        updated.applySpeakerDisplayOverride(alias)
        return updated
    }

    @discardableResult
    public func appendSegment(_ segment: TranscriptSegment, sessionId: String) throws -> TranscriptSegment {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        try warmCacheIfNeeded(sessionId: sessionId)
        var preparedSegment = segment
        // Preserve any existing segment-level manual speaker override when background ASR or echo-guard updates arrive.
        if let existing = sessionCache[sessionId]?.segmentsByChunkId[segment.chunkId],
           existing.hasCustomSpeakerOverride,
           !preparedSegment.hasCustomSpeakerOverride,
           preparedSegment.effectiveRawSpeakerLabel == existing.effectiveRawSpeakerLabel {
            preparedSegment.rawSpeakerLabel = existing.effectiveRawSpeakerLabel
            preparedSegment.speakerLabel = existing.speakerLabel
        }
        let resolvedSegment: TranscriptSegment
        if let meta = sessionCache[sessionId]?.metadata {
            resolvedSegment = Self.applySpeakerAliasIfPresent(to: preparedSegment, metadata: meta)
        } else {
            resolvedSegment = preparedSegment
        }

        let jsonlURL = dir.appendingPathComponent("transcript.jsonl")
        let lineData = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(resolvedSegment)
        try appendJSONLine(lineData, to: jsonlURL)

        var shouldRefreshMarkdown = resolvedSegment.status == .done || resolvedSegment.echoSuppressed
        if var cached = sessionCache[sessionId] {
            let previous = cached.segmentsByChunkId[resolvedSegment.chunkId]
            let wasVisible = previous?.isVisibleInTranscript ?? false
            let isNowVisible = resolvedSegment.isVisibleInTranscript
            if wasVisible != isNowVisible {
                shouldRefreshMarkdown = true
            }
            Self.upsertSegment(resolvedSegment, previous: previous, into: &cached.segments)
            cached.segmentsByChunkId[resolvedSegment.chunkId] = resolvedSegment
            if shouldRefreshMarkdown {
                cached.markdownDirty = true
            }
            cached.lastAccessAt = Date()
            sessionCache[sessionId] = cached
        }

        // Avoid unnecessary transcript.md re-renders on transient pending/transcribing updates.
        if shouldRefreshMarkdown {
            try scheduleOrFlushTranscriptMarkdown(sessionId: sessionId)
        }

        return resolvedSegment
    }

    @discardableResult
    public func updateSegment(_ segment: TranscriptSegment, sessionId: String) throws -> TranscriptSegment {
        try appendSegment(segment, sessionId: sessionId)
    }

    public func appendBookmark(_ bookmark: Bookmark, sessionId: String) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        try warmCacheIfNeeded(sessionId: sessionId)

        let jsonlURL = dir.appendingPathComponent("bookmarks.jsonl")
        let lineData = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(bookmark)
        try appendJSONLine(lineData, to: jsonlURL)

        if var cached = sessionCache[sessionId] {
            let previous = cached.bookmarksById[bookmark.id]
            Self.upsertBookmark(bookmark, previous: previous, into: &cached.bookmarks)
            cached.bookmarksById[bookmark.id] = bookmark
            cached.markdownDirty = true
            cached.lastAccessAt = Date()
            sessionCache[sessionId] = cached
        }

        try scheduleOrFlushTranscriptMarkdown(sessionId: sessionId)
    }

    /// Cancels any pending debounced render task for `sessionId` and immediately writes `transcript.md` if dirty.
    public func flushTranscriptMarkdown(sessionId: String) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        cancelMarkdownFlushTask(for: sessionId)
        try flushCachedMarkdownIfDirty(sessionId: sessionId)
    }

    /// Cancels all pending debounced render tasks and immediately flushes every dirty session's `transcript.md`.
    public func flushAllPendingTranscriptMarkdown() throws {
        let scheduledIds = markdownFlushTasks.withLock { Array($0.keys) }
        var targetIds = Set(scheduledIds)
        for (sessionId, cached) in sessionCache where cached.markdownDirty {
            targetIds.insert(sessionId)
        }
        var firstError: Error?
        for sessionId in targetIds {
            do {
                try flushTranscriptMarkdown(sessionId: sessionId)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    /// Atomically replaces `transcript.jsonl`, updates `meta.json`, and re-renders `transcript.md`
    /// while preserving `bookmarks.jsonl` (used by post-meeting offline diarization & chapters refinement).
    public func replaceSessionTranscript(
        sessionId: String,
        segments: [TranscriptSegment],
        metadata: SessionMetadata
    ) throws -> LoadedSession {
        guard Self.isValidSessionId(sessionId), metadata.sessionId == sessionId else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        cancelMarkdownFlushTask(for: sessionId)

        var dedupedByChunkId: [String: TranscriptSegment] = [:]
        dedupedByChunkId.reserveCapacity(segments.count)
        for seg in segments {
            dedupedByChunkId[seg.chunkId] = seg
        }
        let sortedSegments = segments.sorted(by: Self.segmentComesBefore)

        let encoder = MeetingCoding.makeEncoder(prettyPrinted: false)
        var jsonlData = Data()
        for seg in sortedSegments {
            let line = try encoder.encode(seg)
            jsonlData.append(line)
            jsonlData.append(0x0A)
        }

        try atomicWrite(data: jsonlData, to: dir.appendingPathComponent("transcript.jsonl"))
        try writeMetadata(metadata, in: dir)

        let decoder = MeetingCoding.makeDecoder()
        let (bookmarksById, bookmarks) = try Self.readBookmarksMapAndSorted(
            from: dir.appendingPathComponent("bookmarks.jsonl"),
            decoder: decoder,
            fileManager: fm
        )
        try renderAndWriteTranscriptMarkdown(
            metadata: metadata,
            segments: sortedSegments,
            bookmarks: bookmarks,
            in: dir
        )

        sessionCache[sessionId] = CachedSessionData(
            metadata: metadata,
            segmentsByChunkId: dedupedByChunkId,
            segments: sortedSegments,
            bookmarksById: bookmarksById,
            bookmarks: bookmarks,
            markdownDirty: false,
            lastAccessAt: Date()
        )
        evictCacheIfNeeded(keeping: sessionId)

        return LoadedSession(metadata: metadata, segments: sortedSegments, bookmarks: bookmarks, directoryURL: dir)
    }

    /// Atomically reloads the latest `meta.json` inside the `SessionStore` actor, enforces the
    /// `aiEgressDisabled` privacy gate, preserves all latest metadata fields (updating ONLY
    /// `chapters` and `offlineRefinedAt`), atomically replaces `transcript.jsonl`, updates `meta.json`,
    /// re-renders `transcript.md`, and returns the fresh `LoadedSession`.
    public func commitOfflineRefinementIfEgressAllowed(
        sessionId: String,
        segments: [TranscriptSegment],
        chapters: [MeetingChapter],
        refinedAt: Date = Date(),
        allowWhenEgressDisabled: Bool = false
    ) async throws -> LoadedSession {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        let metaURL = dir.appendingPathComponent("meta.json")
        guard fm.fileExists(atPath: metaURL.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        let decoder = MeetingCoding.makeDecoder()
        let metaData = try Data(contentsOf: metaURL)
        var latestMeta = try decoder.decode(SessionMetadata.self, from: metaData)

        if !allowWhenEgressDisabled {
            guard !latestMeta.aiEgressDisabled else {
                try? flushTranscriptMarkdown(sessionId: sessionId)
                throw QianwenRecordError.egressDisabled
            }
        }

        latestMeta.chapters = chapters
        latestMeta.offlineRefinedAt = refinedAt

        return try replaceSessionTranscript(
            sessionId: sessionId,
            segments: segments,
            metadata: latestMeta
        )
    }

    /// Applies 1:1 LLM-polished text updates keyed by `chunkId`, atomically rewrites `transcript.jsonl`,
    /// refreshes the in-memory session cache, and re-renders `transcript.md` using `effectiveText`.
    @discardableResult
    public func applyPolishedSegments(
        _ updates: [String: String],
        polishedAt: Date = Date(),
        sessionId: String
    ) throws -> [TranscriptSegment] {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        // Always reload fresh on-disk state so polishing never overwrites external CLI relabeling
        // or other persisted speaker updates with a stale in-memory cache snapshot.
        let loaded = try Self.loadSessionFromDisk(
            sessionsDirectory: sessionsDirectory,
            sessionId: sessionId,
            fileManager: fm
        )
        cacheLoadedSession(loaded, markdownDirty: sessionCache[sessionId]?.markdownDirty ?? false)
        guard var cached = sessionCache[sessionId] else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        guard !updates.isEmpty else {
            return cached.segments
        }

        var didMutate = false
        for (chunkId, rawPolished) in updates {
            let trimmed = rawPolished.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, var existing = cached.segmentsByChunkId[chunkId] else {
                continue
            }
            if existing.polishedText != trimmed || existing.polishedAt == nil {
                existing.polishedText = trimmed
                existing.polishedAt = polishedAt
                cached.segmentsByChunkId[chunkId] = existing
                didMutate = true
            }
        }

        guard didMutate else {
            return cached.segments
        }

        let sortedSegments = cached.segmentsByChunkId.values.sorted(by: Self.segmentComesBefore)
        let dir = sessionDirectory(for: sessionId)
        cancelMarkdownFlushTask(for: sessionId)

        let encoder = MeetingCoding.makeEncoder(prettyPrinted: false)
        var jsonlData = Data()
        for seg in sortedSegments {
            let line = try encoder.encode(seg)
            jsonlData.append(line)
            jsonlData.append(0x0A)
        }
        try atomicWrite(data: jsonlData, to: dir.appendingPathComponent("transcript.jsonl"))
        cached.segments = sortedSegments
        cached.markdownDirty = true
        cached.lastAccessAt = Date()
        sessionCache[sessionId] = cached

        try renderAndWriteTranscriptMarkdown(
            metadata: cached.metadata,
            segments: sortedSegments,
            bookmarks: cached.bookmarks,
            in: dir
        )

        cached.markdownDirty = false
        cached.lastAccessAt = Date()
        sessionCache[sessionId] = cached
        return sortedSegments
    }

    /// Clears `polishedText` and `polishedAt` for all segments in the session, atomically rewrites
    /// `transcript.jsonl`, and re-renders `transcript.md` with original ASR text.
    @discardableResult
    public func clearPolishedSegments(sessionId: String) throws -> [TranscriptSegment] {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let loaded = try Self.loadSessionFromDisk(
            sessionsDirectory: sessionsDirectory,
            sessionId: sessionId,
            fileManager: fm
        )
        cacheLoadedSession(loaded, markdownDirty: sessionCache[sessionId]?.markdownDirty ?? false)
        guard var cached = sessionCache[sessionId] else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        var didMutate = false
        for (chunkId, var seg) in cached.segmentsByChunkId {
            if seg.polishedText != nil || seg.polishedAt != nil {
                seg.polishedText = nil
                seg.polishedAt = nil
                cached.segmentsByChunkId[chunkId] = seg
                didMutate = true
            }
        }

        guard didMutate else {
            return cached.segments
        }

        let sortedSegments = cached.segmentsByChunkId.values.sorted(by: Self.segmentComesBefore)
        let dir = sessionDirectory(for: sessionId)
        cancelMarkdownFlushTask(for: sessionId)

        let encoder = MeetingCoding.makeEncoder(prettyPrinted: false)
        var jsonlData = Data()
        for seg in sortedSegments {
            let line = try encoder.encode(seg)
            jsonlData.append(line)
            jsonlData.append(0x0A)
        }
        try atomicWrite(data: jsonlData, to: dir.appendingPathComponent("transcript.jsonl"))
        cached.segments = sortedSegments
        cached.markdownDirty = true
        cached.lastAccessAt = Date()
        sessionCache[sessionId] = cached

        try renderAndWriteTranscriptMarkdown(
            metadata: cached.metadata,
            segments: sortedSegments,
            bookmarks: cached.bookmarks,
            in: dir
        )

        cached.markdownDirty = false
        cached.lastAccessAt = Date()
        sessionCache[sessionId] = cached
        return sortedSegments
    }

    // MARK: - Append-Only Audio Chunk Timeline Manifest (chunks_manifest.jsonl)

    public func appendAudioChunkManifest(_ entry: AudioChunkManifestEntry, sessionId: String) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let manifestURL = chunksManifestFileURL(for: sessionId)
        let lineData = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(entry)
        try appendJSONLine(lineData, to: manifestURL)
    }

    public func loadAudioChunkManifest(sessionId: String) throws -> [AudioChunkManifestEntry] {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let manifestURL = chunksManifestFileURL(for: sessionId)
        guard fm.fileExists(atPath: manifestURL.path) else { return [] }
        let content = try String(contentsOf: manifestURL, encoding: .utf8)
        let decoder = MeetingCoding.makeDecoder()
        var byChunkId: [String: AudioChunkManifestEntry] = [:]
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(AudioChunkManifestEntry.self, from: data) {
                byChunkId[entry.chunkId] = entry
            }
        }
        return byChunkId.values.sorted { lhs, rhs in
            if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
                return lhs.startOffsetSec < rhs.startOffsetSec
            }
            if lhs.sequence != rhs.sequence {
                return lhs.sequence < rhs.sequence
            }
            return lhs.chunkId < rhs.chunkId
        }
    }

    // MARK: - Append-Only LLM Usage Telemetry (llm_usage.jsonl)

    public func appendLLMUsage(_ record: LLMUsageRecord, sessionId: String) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let usageURL = llmUsageFileURL(for: sessionId)
        let lineData = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(record)
        try appendJSONLine(lineData, to: usageURL)
    }

    public func loadLLMUsage(sessionId: String) throws -> [LLMUsageRecord] {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let usageURL = llmUsageFileURL(for: sessionId)
        guard fm.fileExists(atPath: usageURL.path) else { return [] }
        let content = try String(contentsOf: usageURL, encoding: .utf8)
        let decoder = MeetingCoding.makeDecoder()
        var records: [LLMUsageRecord] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let rec = try? decoder.decode(LLMUsageRecord.self, from: data) {
                records.append(rec)
            }
        }
        return records
    }

    public func loadLLMUsageSummary(sessionId: String) throws -> LLMUsageSummary {
        let records = try loadLLMUsage(sessionId: sessionId)
        return LLMUsageSummary.aggregate(records)
    }

    internal func appendJSONLineToSessionFile(_ jsonData: Data, filename: String, sessionId: String) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let targetURL = dir.appendingPathComponent(filename)
        guard targetURL.standardizedFileURL.deletingLastPathComponent() == dir.standardizedFileURL else {
            throw SessionStoreError.ioFailure("无效的文件名: \(filename)")
        }
        try appendJSONLine(jsonData, to: targetURL)
    }

    // MARK: - Queries

    public func resolveLatestSessionId() -> String? {
        guard let dest = try? fm.destinationOfSymbolicLink(atPath: latestSymlinkURL.path) else {
            return nil
        }
        let name = URL(fileURLWithPath: dest).lastPathComponent
        guard !name.isEmpty, fm.fileExists(atPath: sessionDirectory(for: name).path) else {
            return nil
        }
        return name
    }

    public func loadLatestSession() throws -> LoadedSession? {
        if let latestId = resolveLatestSessionId() {
            return try loadSession(sessionId: latestId)
        }
        let sessions = try listSessions(limit: 1)
        guard let first = sessions.first else { return nil }
        return try loadSession(sessionId: first.sessionId)
    }

    public func loadSession(sessionId: String) throws -> LoadedSession {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        if sessionCache[sessionId]?.markdownDirty == true {
            try flushTranscriptMarkdown(sessionId: sessionId)
        }
        let loaded = try Self.loadSessionFromDisk(
            sessionsDirectory: sessionsDirectory,
            sessionId: sessionId,
            fileManager: fm
        )
        if sessionCache[sessionId] != nil {
            cacheLoadedSession(loaded, markdownDirty: false)
        }
        return loaded
    }

    public func deleteSession(sessionId: String, moveToTrash: Bool = true) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        try ensureDirectoriesExist()
        let rootPath = sessionsDirectory.standardizedFileURL.path
        let targetURL = sessionDirectory(for: sessionId).standardizedFileURL
        guard targetURL.path.hasPrefix(rootPath + "/"), targetURL.lastPathComponent == sessionId else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        guard fm.fileExists(atPath: targetURL.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        // Refuse to follow an external symlink disguised as a session directory.
        let resourceValues = try targetURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard resourceValues.isSymbolicLink != true, resourceValues.isDirectory == true else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        cancelMarkdownFlushTask(for: sessionId)
        sessionCache.removeValue(forKey: sessionId)

        let wasLatest = (resolveLatestSessionId() == sessionId)
        if moveToTrash {
            do {
                try fm.trashItem(at: targetURL, resultingItemURL: nil)
            } catch {
                // Never silently permanently delete user recordings when Trash fails.
                throw SessionStoreError.ioFailure("无法移至废纸篓，已保留原会议数据：\(error.localizedDescription)")
            }
        } else {
            try fm.removeItem(at: targetURL)
        }

        if wasLatest {
            let remaining = (try? listSessions(limit: 1)) ?? []
            if let newest = remaining.first {
                try? updateLatestSymlink(to: newest.sessionId)
            } else {
                try? fm.removeItem(at: latestSymlinkURL)
            }
        }
    }

    public func listSessions(limit: Int = 20) throws -> [SessionMetadata] {
        try ensureDirectoriesExist()
        return try Self.listSessionsFromDisk(
            sessionsDirectory: sessionsDirectory,
            limit: limit,
            fileManager: fm
        )
    }

    nonisolated public func searchTranscripts(
        query: String,
        sessionId: String? = nil,
        limit: Int = 20
    ) async throws -> [TranscriptSearchHit] {
        try await searchTranscriptsFiltered(
            query: query,
            sessionId: sessionId,
            limit: limit,
            excludeEgressDisabled: false
        ).hits
    }

    /// Non-blocking read-only search directly against on-disk session files using a local `FileManager`,
    /// never hopping onto the `SessionStore` actor executor so real-time `appendSegment` writes stay unblocked.
    nonisolated public func searchTranscriptsFiltered(
        query: String,
        sessionId: String? = nil,
        limit: Int = 20,
        excludeEgressDisabled: Bool = false
    ) async throws -> TranscriptSearchResult {
        try Self.performSearchTranscriptsFiltered(
            sessionsDirectory: sessionsDirectory,
            query: query,
            sessionId: sessionId,
            limit: limit,
            excludeEgressDisabled: excludeEgressDisabled
        )
    }

    private static func performSearchTranscriptsFiltered(
        sessionsDirectory: URL,
        query: String,
        sessionId: String? = nil,
        limit: Int = 20,
        excludeEgressDisabled: Bool = false
    ) throws -> TranscriptSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TranscriptSearchResult(hits: [], filteredEgressDisabledSessions: 0)
        }
        let loweredQuery = trimmed.lowercased()
        let maxHits = max(1, limit)
        let localFM = FileManager()

        var hits: [TranscriptSearchHit] = []
        if let sessionId {
            let loaded = try loadSessionFromDisk(
                sessionsDirectory: sessionsDirectory,
                sessionId: sessionId,
                fileManager: localFM
            )
            if excludeEgressDisabled && loaded.metadata.aiEgressDisabled {
                return TranscriptSearchResult(hits: [], filteredEgressDisabledSessions: 1)
            }
            let summaryMarkdown = loadSummaryFromDisk(
                directoryURL: loaded.directoryURL,
                fileManager: localFM
            )
            appendSearchHits(
                from: loaded,
                summaryMarkdown: summaryMarkdown,
                loweredQuery: loweredQuery,
                maxHits: maxHits,
                into: &hits
            )
            return TranscriptSearchResult(hits: hits, filteredEgressDisabledSessions: 0)
        }

        let metas = try listSessionsFromDisk(
            sessionsDirectory: sessionsDirectory,
            limit: 100,
            fileManager: localFM
        )
        var filteredCount = 0
        for meta in metas {
            if excludeEgressDisabled && meta.aiEgressDisabled {
                filteredCount += 1
                continue
            }
            if hits.count >= maxHits {
                if !excludeEgressDisabled {
                    break
                }
                continue
            }
            guard let loaded = try? loadSessionFromDisk(
                sessionsDirectory: sessionsDirectory,
                sessionId: meta.sessionId,
                fileManager: localFM
            ) else {
                continue
            }
            if excludeEgressDisabled && loaded.metadata.aiEgressDisabled {
                filteredCount += 1
                continue
            }
            let summaryMarkdown = loadSummaryFromDisk(
                directoryURL: loaded.directoryURL,
                fileManager: localFM
            )
            appendSearchHits(
                from: loaded,
                summaryMarkdown: summaryMarkdown,
                loweredQuery: loweredQuery,
                maxHits: maxHits,
                into: &hits
            )
        }
        return TranscriptSearchResult(hits: hits, filteredEgressDisabledSessions: filteredCount)
    }

    private static func loadSummaryFromDisk(directoryURL: URL, fileManager: FileManager) -> String? {
        let summaryURL = directoryURL.appendingPathComponent("summary.md")
        guard fileManager.fileExists(atPath: summaryURL.path) else { return nil }
        return try? String(contentsOf: summaryURL, encoding: .utf8)
    }

    private static func appendSearchHits(
        from session: LoadedSession,
        summaryMarkdown: String?,
        loweredQuery: String,
        maxHits: Int,
        into hits: inout [TranscriptSearchHit]
    ) {
        for bm in session.bookmarks {
            if hits.count >= maxHits { return }
            if bm.note.lowercased().contains(loweredQuery) {
                hits.append(TranscriptSearchHit(
                    sessionId: session.metadata.sessionId,
                    sessionTitle: session.metadata.title,
                    bookmarkId: bm.id,
                    offsetSec: bm.offsetSec,
                    text: bm.note,
                    isBookmark: true,
                    source: .bookmark,
                    sequence: nil
                ))
            }
        }
        for seg in session.segments where seg.isVisibleInTranscript {
            if hits.count >= maxHits { return }
            let matchesRaw = seg.text.lowercased().contains(loweredQuery)
            let matchesPolished = seg.polishedText?.lowercased().contains(loweredQuery) ?? false
            if matchesRaw || matchesPolished {
                hits.append(TranscriptSearchHit(
                    sessionId: session.metadata.sessionId,
                    sessionTitle: session.metadata.title,
                    chunkId: seg.chunkId,
                    speaker: seg.speaker,
                    offsetSec: seg.startOffsetSec,
                    text: seg.effectiveText,
                    isBookmark: false,
                    source: .transcript,
                    sequence: seg.sequence
                ))
            }
        }
        if let summaryMarkdown, !summaryMarkdown.isEmpty {
            let lines = summaryMarkdown
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: true)
            var summaryHitsForSession = 0
            for rawLine in lines {
                if hits.count >= maxHits || summaryHitsForSession >= 3 { return }
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.lowercased().contains(loweredQuery) else { continue }
                let snippet = formatSummarySearchSnippet(trimmed, loweredQuery: loweredQuery)
                hits.append(TranscriptSearchHit(
                    sessionId: session.metadata.sessionId,
                    sessionTitle: session.metadata.title,
                    offsetSec: 0,
                    text: snippet,
                    isBookmark: false,
                    source: .summary,
                    sequence: nil
                ))
                summaryHitsForSession += 1
            }
        }
    }

    private static func formatSummarySearchSnippet(_ line: String, loweredQuery: String) -> String {
        var cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("#") || cleaned.hasPrefix(">") {
            cleaned.removeFirst()
            cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        }
        if cleaned.count <= 140 {
            return cleaned
        }
        if let range = cleaned.lowercased().range(of: loweredQuery) {
            let startOffset = cleaned.distance(from: cleaned.startIndex, to: range.lowerBound)
            let windowStart = max(0, startOffset - 45)
            let startIdx = cleaned.index(cleaned.startIndex, offsetBy: windowStart)
            let endIdx = cleaned.index(startIdx, offsetBy: min(140, cleaned.distance(from: startIdx, to: cleaned.endIndex)))
            let prefix = windowStart > 0 ? "…" : ""
            let suffix = endIdx < cleaned.endIndex ? "…" : ""
            return "\(prefix)\(cleaned[startIdx..<endIdx])\(suffix)"
        }
        return String(cleaned.prefix(140)) + "…"
    }

    // MARK: - Markdown Rendering

    public static func renderTranscriptMarkdown(
        metadata: SessionMetadata,
        segments: [TranscriptSegment],
        bookmarks: [Bookmark]
    ) -> String {
        var lines: [String] = []
        lines.append("# \(metadata.title)")
        lines.append("")
        lines.append("- **Session ID**: `\(metadata.sessionId)`")
        lines.append("- **场景**: \(metadata.scenario.displayName)")
        lines.append("- **音频模式**: \(metadata.audioMode.displayName) (\(metadata.captureEngine.rawValue))")
        lines.append("- **开始时间**: \(ISO8601DateFormatter().string(from: metadata.startedAt))")
        if let endedAt = metadata.endedAt {
            lines.append("- **结束时间**: \(ISO8601DateFormatter().string(from: endedAt))")
        }
        lines.append("- **状态**: \(metadata.status.rawValue)")
        lines.append("")
        if !metadata.chapters.isEmpty {
            lines.append("## 章节速览")
            lines.append("")
            for chapter in metadata.chapters.sorted(by: { $0.startMs < $1.startMs }) {
                let offsetSec = Double(chapter.startMs) / 1000.0
                let clock = MeetingCoding.formatClockTime(startedAt: metadata.startedAt, offsetSec: offsetSec)
                let rel = MeetingCoding.formatOffset(offsetSec)
                let headline = chapter.headline.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = chapter.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let titleText = headline.isEmpty ? "未命名章节" : headline
                if summary.isEmpty {
                    lines.append("- **[\(clock) | \(rel)] \(titleText)**")
                } else {
                    lines.append("- **[\(clock) | \(rel)] \(titleText)**：\(summary)")
                }
            }
            lines.append("")
        }
        lines.append("## 实时逐字稿")
        lines.append("")

        enum TimelineEntry {
            case segment(TranscriptSegment)
            case bookmark(Bookmark)

            var offsetSec: Double {
                switch self {
                case .segment(let s): return s.startOffsetSec
                case .bookmark(let b): return b.offsetSec
                }
            }

            var tieBreaker: Int {
                switch self {
                case .segment(let s): return s.sequence * 2
                case .bookmark: return Int.max
                }
            }
        }

        var timeline: [TimelineEntry] = []
        for seg in segments where seg.isVisibleInTranscript {
            timeline.append(.segment(seg))
        }
        for bm in bookmarks {
            timeline.append(.bookmark(bm))
        }
        timeline.sort { lhs, rhs in
            if abs(lhs.offsetSec - rhs.offsetSec) > 0.001 {
                return lhs.offsetSec < rhs.offsetSec
            }
            return lhs.tieBreaker < rhs.tieBreaker
        }

        if timeline.isEmpty {
            lines.append("_暂无转写内容_")
        } else {
            for item in timeline {
                switch item {
                case .segment(let seg):
                    let clock = MeetingCoding.formatClockTime(startedAt: metadata.startedAt, offsetSec: seg.startOffsetSec)
                    let rel = MeetingCoding.formatOffset(seg.startOffsetSec)
                    let cleanText = seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
                    lines.append("- **[\(clock) | \(rel)] \(seg.effectiveSpeakerDisplayName)**：\(cleanText)")
                case .bookmark(let bm):
                    let clock = MeetingCoding.formatClockTime(startedAt: metadata.startedAt, offsetSec: bm.offsetSec)
                    let rel = MeetingCoding.formatOffset(bm.offsetSec)
                    let label = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayNote = label.isEmpty ? "重点标记" : label
                    lines.append("- 🔖 **[\(clock) | \(rel)] 微书签**：\(displayNote)")
                }
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Private Cache & Debounce Helpers

    private func warmCacheIfNeeded(sessionId: String) throws {
        if var existing = sessionCache[sessionId] {
            existing.lastAccessAt = Date()
            sessionCache[sessionId] = existing
            return
        }
        let dir = sessionDirectory(for: sessionId)
        let metaURL = dir.appendingPathComponent("meta.json")
        guard fm.fileExists(atPath: metaURL.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let decoder = MeetingCoding.makeDecoder()
        let metaData = try Data(contentsOf: metaURL)
        let metadata = try decoder.decode(SessionMetadata.self, from: metaData)
        let (segmentsByChunkId, segments) = try Self.readMergedSegmentsMapAndSorted(
            from: dir.appendingPathComponent("transcript.jsonl"),
            decoder: decoder,
            fileManager: fm
        )
        let (bookmarksById, bookmarks) = try Self.readBookmarksMapAndSorted(
            from: dir.appendingPathComponent("bookmarks.jsonl"),
            decoder: decoder,
            fileManager: fm
        )
        sessionCache[sessionId] = CachedSessionData(
            metadata: metadata,
            segmentsByChunkId: segmentsByChunkId,
            segments: segments,
            bookmarksById: bookmarksById,
            bookmarks: bookmarks,
            markdownDirty: false,
            lastAccessAt: Date()
        )
        evictCacheIfNeeded(keeping: sessionId)
    }

    private func cacheLoadedSession(_ loaded: LoadedSession, markdownDirty: Bool) {
        var segMap: [String: TranscriptSegment] = [:]
        segMap.reserveCapacity(loaded.segments.count)
        for seg in loaded.segments {
            segMap[seg.chunkId] = seg
        }
        var bmMap: [String: Bookmark] = [:]
        bmMap.reserveCapacity(loaded.bookmarks.count)
        for bm in loaded.bookmarks {
            bmMap[bm.id] = bm
        }
        sessionCache[loaded.metadata.sessionId] = CachedSessionData(
            metadata: loaded.metadata,
            segmentsByChunkId: segMap,
            segments: loaded.segments,
            bookmarksById: bmMap,
            bookmarks: loaded.bookmarks,
            markdownDirty: markdownDirty,
            lastAccessAt: Date()
        )
        evictCacheIfNeeded(keeping: loaded.metadata.sessionId)
    }

    private func evictCacheIfNeeded(keeping protectedSessionId: String) {
        while sessionCache.count > maxCachedSessions {
            guard let victim = sessionCache
                .filter({ $0.key != protectedSessionId })
                .min(by: { $0.value.lastAccessAt < $1.value.lastAccessAt }) else {
                break
            }
            let victimId = victim.key
            cancelMarkdownFlushTask(for: victimId)
            if victim.value.markdownDirty {
                try? flushCachedMarkdownIfDirty(sessionId: victimId)
            }
            sessionCache.removeValue(forKey: victimId)
        }
    }

    private func scheduleOrFlushTranscriptMarkdown(sessionId: String) throws {
        if markdownDebounceSeconds <= 0 {
            try flushTranscriptMarkdown(sessionId: sessionId)
            return
        }
        let alreadyScheduled = markdownFlushTasks.withLock { $0[sessionId] != nil }
        if alreadyScheduled {
            return
        }
        let taskId = UUID()
        let delayNs = UInt64(max(0, markdownDebounceSeconds) * 1_000_000_000)
        let task = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.performDebouncedMarkdownFlush(sessionId: sessionId, taskId: taskId)
        }
        let replacedTask = markdownFlushTasks.withLock { map -> Task<Void, Never>? in
            let previous = map[sessionId]?.task
            map[sessionId] = ScheduledMarkdownFlush(id: taskId, task: task)
            return previous
        }
        replacedTask?.cancel()
    }

    private func performDebouncedMarkdownFlush(sessionId: String, taskId: UUID) {
        let matched = markdownFlushTasks.withLock { map -> Bool in
            guard map[sessionId]?.id == taskId else { return false }
            map.removeValue(forKey: sessionId)
            return true
        }
        guard matched else { return }
        try? flushCachedMarkdownIfDirty(sessionId: sessionId)
    }

    private func cancelMarkdownFlushTask(for sessionId: String) {
        let existing = markdownFlushTasks.withLock { $0.removeValue(forKey: sessionId)?.task }
        existing?.cancel()
    }

    private func flushCachedMarkdownIfDirty(sessionId: String) throws {
        guard var cached = sessionCache[sessionId], cached.markdownDirty else {
            return
        }
        let dir = sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: dir.path) else {
            sessionCache.removeValue(forKey: sessionId)
            return
        }
        try renderAndWriteTranscriptMarkdown(
            metadata: cached.metadata,
            segments: cached.segments,
            bookmarks: cached.bookmarks,
            in: dir
        )
        cached.markdownDirty = false
        cached.lastAccessAt = Date()
        sessionCache[sessionId] = cached
    }

    // MARK: - Private Helpers

    private static func segmentComesBefore(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
            return lhs.startOffsetSec < rhs.startOffsetSec
        }
        if lhs.sequence != rhs.sequence {
            return lhs.sequence < rhs.sequence
        }
        return lhs.chunkId < rhs.chunkId
    }

    private static func bookmarkComesBefore(_ lhs: Bookmark, _ rhs: Bookmark) -> Bool {
        if abs(lhs.offsetSec - rhs.offsetSec) > 0.001 {
            return lhs.offsetSec < rhs.offsetSec
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id < rhs.id
    }

    private static func upsertSegment(
        _ segment: TranscriptSegment,
        previous: TranscriptSegment?,
        into segments: inout [TranscriptSegment]
    ) {
        if let previous {
            if let existingIndex = findSegmentIndex(chunkId: segment.chunkId, startOffsetSec: previous.startOffsetSec, in: segments) {
                if abs(previous.startOffsetSec - segment.startOffsetSec) <= 0.000_001
                    && previous.sequence == segment.sequence {
                    segments[existingIndex] = segment
                    return
                }
                segments.remove(at: existingIndex)
            }
        }
        if segments.isEmpty || segmentComesBefore(segments[segments.count - 1], segment) {
            segments.append(segment)
            return
        }
        let insertIndex = segmentInsertIndex(for: segment, in: segments)
        segments.insert(segment, at: insertIndex)
    }

    private static func findSegmentIndex(
        chunkId: String,
        startOffsetSec: Double,
        in segments: [TranscriptSegment]
    ) -> Int? {
        guard !segments.isEmpty else { return nil }
        // Fast path: most real-time updates target one of the tail segments.
        let tailStart = max(0, segments.count - 8)
        for idx in stride(from: segments.count - 1, through: tailStart, by: -1) {
            if segments[idx].chunkId == chunkId {
                return idx
            }
        }
        let lowerBound = segmentLowerBound(startOffsetSec: startOffsetSec - 0.001, in: segments)
        var idx = lowerBound
        while idx < segments.count && segments[idx].startOffsetSec <= startOffsetSec + 0.001 {
            if segments[idx].chunkId == chunkId {
                return idx
            }
            idx += 1
        }
        return segments.lastIndex(where: { $0.chunkId == chunkId })
    }

    private static func segmentLowerBound(startOffsetSec: Double, in segments: [TranscriptSegment]) -> Int {
        var lo = 0
        var hi = segments.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if segments[mid].startOffsetSec < startOffsetSec {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func segmentInsertIndex(for segment: TranscriptSegment, in segments: [TranscriptSegment]) -> Int {
        var idx = segmentLowerBound(startOffsetSec: segment.startOffsetSec - 0.001, in: segments)
        while idx < segments.count && segmentComesBefore(segments[idx], segment) {
            idx += 1
        }
        return idx
    }

    private static func upsertBookmark(
        _ bookmark: Bookmark,
        previous: Bookmark?,
        into bookmarks: inout [Bookmark]
    ) {
        if let previous {
            if let existingIndex = findBookmarkIndex(id: bookmark.id, offsetSec: previous.offsetSec, in: bookmarks) {
                if abs(previous.offsetSec - bookmark.offsetSec) <= 0.000_001
                    && previous.createdAt == bookmark.createdAt {
                    bookmarks[existingIndex] = bookmark
                    return
                }
                bookmarks.remove(at: existingIndex)
            }
        }
        if bookmarks.isEmpty || bookmarkComesBefore(bookmarks[bookmarks.count - 1], bookmark) {
            bookmarks.append(bookmark)
            return
        }
        var lo = 0
        var hi = bookmarks.count
        let target = bookmark.offsetSec - 0.001
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if bookmarks[mid].offsetSec < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var idx = lo
        while idx < bookmarks.count && bookmarkComesBefore(bookmarks[idx], bookmark) {
            idx += 1
        }
        bookmarks.insert(bookmark, at: idx)
    }

    private static func findBookmarkIndex(
        id: String,
        offsetSec: Double,
        in bookmarks: [Bookmark]
    ) -> Int? {
        guard !bookmarks.isEmpty else { return nil }
        let tailStart = max(0, bookmarks.count - 8)
        for idx in stride(from: bookmarks.count - 1, through: tailStart, by: -1) {
            if bookmarks[idx].id == id {
                return idx
            }
        }
        var lo = 0
        var hi = bookmarks.count
        let target = offsetSec - 0.001
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if bookmarks[mid].offsetSec < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var idx = lo
        while idx < bookmarks.count && bookmarks[idx].offsetSec <= offsetSec + 0.001 {
            if bookmarks[idx].id == id {
                return idx
            }
            idx += 1
        }
        return bookmarks.lastIndex(where: { $0.id == id })
    }

    private static func loadSessionFromDisk(
        sessionsDirectory: URL,
        sessionId: String,
        fileManager: FileManager
    ) throws -> LoadedSession {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let dir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let metaURL = dir.appendingPathComponent("meta.json")
        guard fileManager.fileExists(atPath: metaURL.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let decoder = MeetingCoding.makeDecoder()
        let metaData = try Data(contentsOf: metaURL)
        let metadata = try decoder.decode(SessionMetadata.self, from: metaData)
        let (_, segments) = try readMergedSegmentsMapAndSorted(
            from: dir.appendingPathComponent("transcript.jsonl"),
            decoder: decoder,
            fileManager: fileManager
        )
        let (_, bookmarks) = try readBookmarksMapAndSorted(
            from: dir.appendingPathComponent("bookmarks.jsonl"),
            decoder: decoder,
            fileManager: fileManager
        )
        return LoadedSession(metadata: metadata, segments: segments, bookmarks: bookmarks, directoryURL: dir)
    }

    private static func listSessionsFromDisk(
        sessionsDirectory: URL,
        limit: Int,
        fileManager: FileManager
    ) throws -> [SessionMetadata] {
        guard fileManager.fileExists(atPath: sessionsDirectory.path) else {
            return []
        }
        let items = try fileManager.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        let decoder = MeetingCoding.makeDecoder()
        var results: [SessionMetadata] = []
        for url in items {
            if url.lastPathComponent == "latest" { continue }
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true || values?.isDirectory != true { continue }
            let metaURL = url.appendingPathComponent("meta.json")
            guard fileManager.fileExists(atPath: metaURL.path),
                  let data = try? Data(contentsOf: metaURL),
                  let meta = try? decoder.decode(SessionMetadata.self, from: data) else {
                continue
            }
            results.append(meta)
        }
        results.sort { $0.startedAt > $1.startedAt }
        if limit > 0 && results.count > limit {
            return Array(results.prefix(limit))
        }
        return results
    }

    private func writeMetadata(_ metadata: SessionMetadata, in dir: URL) throws {
        let data = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(metadata)
        try atomicWrite(data: data, to: dir.appendingPathComponent("meta.json"))
    }

    private func renderAndWriteTranscriptMarkdown(
        metadata: SessionMetadata,
        segments: [TranscriptSegment],
        bookmarks: [Bookmark],
        in dir: URL
    ) throws {
        let md = Self.renderTranscriptMarkdown(metadata: metadata, segments: segments, bookmarks: bookmarks)
        try atomicWrite(data: Data(md.utf8), to: dir.appendingPathComponent("transcript.md"))
    }

    private static func readMergedSegmentsMapAndSorted(
        from url: URL,
        decoder: JSONDecoder,
        fileManager: FileManager
    ) throws -> (byChunkId: [String: TranscriptSegment], sorted: [TranscriptSegment]) {
        guard fileManager.fileExists(atPath: url.path) else { return ([:], []) }
        let content = try String(contentsOf: url, encoding: .utf8)
        var byChunkId: [String: TranscriptSegment] = [:]
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let seg = try? decoder.decode(TranscriptSegment.self, from: data) {
                byChunkId[seg.chunkId] = seg
            }
        }
        let sorted = byChunkId.values.sorted(by: Self.segmentComesBefore)
        return (byChunkId, sorted)
    }

    private static func readBookmarksMapAndSorted(
        from url: URL,
        decoder: JSONDecoder,
        fileManager: FileManager
    ) throws -> (byId: [String: Bookmark], sorted: [Bookmark]) {
        guard fileManager.fileExists(atPath: url.path) else { return ([:], []) }
        let content = try String(contentsOf: url, encoding: .utf8)
        var byId: [String: Bookmark] = [:]
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let bm = try? decoder.decode(Bookmark.self, from: data) {
                byId[bm.id] = bm
            }
        }
        let sorted = byId.values.sorted(by: Self.bookmarkComesBefore)
        return (byId, sorted)
    }

    private func appendJSONLine(_ jsonData: Data, to url: URL) throws {
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        var payload = Data()
        if endOffset > 0 {
            try handle.seek(toOffset: endOffset - 1)
            if let lastByte = try handle.read(upToCount: 1), lastByte.first != 0x0A {
                payload.append(0x0A)
            }
            try handle.seekToEnd()
        }
        payload.append(jsonData)
        payload.append(0x0A) // '\n'
        try handle.write(contentsOf: payload)
    }

    private func updateLatestSymlink(to sessionId: String) throws {
        let tmpLink = sessionsDirectory.appendingPathComponent(".latest.\(UUID().uuidString).tmp")
        try? fm.removeItem(at: tmpLink)
        try fm.createSymbolicLink(atPath: tmpLink.path, withDestinationPath: sessionId)
        if Darwin.rename(tmpLink.path, latestSymlinkURL.path) != 0 {
            let err = String(cString: strerror(errno))
            try? fm.removeItem(at: tmpLink)
            throw SessionStoreError.ioFailure("无法原子更新 latest 软链: \(err)")
        }
    }

    private func atomicWrite(data: Data, to targetURL: URL) throws {
        let dir = targetURL.deletingLastPathComponent()
        let tmpURL = dir.appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
        var promoted = false
        defer {
            if !promoted {
                try? fm.removeItem(at: tmpURL)
            }
        }
        try data.write(to: tmpURL, options: [.atomic])
        if fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: targetURL)
        }
        promoted = true
    }
}
