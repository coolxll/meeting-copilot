import Foundation

public struct ExpiredAudioCandidate: Sendable, Equatable, Identifiable {
    public var id: String { sessionId }
    public let sessionId: String
    public let title: String
    public let endedAt: Date
    public let chunkCount: Int
    public let totalBytes: Int64

    public init(
        sessionId: String,
        title: String,
        endedAt: Date,
        chunkCount: Int,
        totalBytes: Int64
    ) {
        self.sessionId = sessionId
        self.title = title
        self.endedAt = endedAt
        self.chunkCount = chunkCount
        self.totalBytes = totalBytes
    }
}

public struct AudioArchiveResult: Sendable, Equatable {
    public let sessionId: String
    public let archiveDirectoryURL: URL
    public let copiedFileCount: Int
    public let copiedBytes: Int64

    public init(
        sessionId: String,
        archiveDirectoryURL: URL,
        copiedFileCount: Int,
        copiedBytes: Int64
    ) {
        self.sessionId = sessionId
        self.archiveDirectoryURL = archiveDirectoryURL
        self.copiedFileCount = copiedFileCount
        self.copiedBytes = copiedBytes
    }
}

public enum AudioRetentionError: Error, LocalizedError, Sendable, Equatable {
    case sessionNotEnded(String)
    case sessionNotExpired(sessionId: String, requiredDays: Int)
    case noAudioChunks(String)
    case invalidCloudArchivePath(String)
    case cannotArchiveInsideObsidianVault(archivePath: String, obsidianPath: String)
    case cannotArchiveInsideSessionStore(archivePath: String, storePath: String)
    case verificationFailed(file: String, expectedBytes: Int64, actualBytes: Int64)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotEnded(let id):
            return "会话 \(id) 尚未结束，禁止清理或迁移其音频切片"
        case .sessionNotExpired(let sessionId, let requiredDays):
            return "会话 \(sessionId) 未达到当前保留期（\(requiredDays) 天），已中止清理/归档"
        case .noAudioChunks(let id):
            return "会话 \(id) 本机已无音频切片可处理"
        case .invalidCloudArchivePath(let path):
            return "无效的独立云归档目录：\(path)"
        case .cannotArchiveInsideObsidianVault:
            return "安全拦截：独立音频云归档目录严禁与 Obsidian Vault 相同、位于其内部或作为其父目录（避免污染 Markdown 知识库同步）"
        case .cannotArchiveInsideSessionStore:
            return "安全拦截：独立音频云归档目录严禁与本机会话数据目录相同、位于其内部或作为其父目录（避免覆盖或误删源切片）"
        case .verificationFailed(let file, let expected, let actual):
            return "云归档校验失败（\(file)：预期 \(expected) 字节，实际 \(actual) 字节），已中止删除本机音频"
        case .ioFailure(let msg):
            return "音频保留期管理读写失败：\(msg)"
        }
    }
}

/// Manages 30-day local audio expiration scanning, user-initiated text-preserving cleanup,
/// and byte-verified independent cloud audio archiving (strictly isolated from Obsidian Vault and SessionStore).
public struct AudioRetentionManager: Sendable {
    private let store: SessionStore
    private let fileRemover: @Sendable (URL) throws -> Void

    public init(store: SessionStore) {
        self.store = store
        self.fileRemover = { url in
            try FileManager.default.removeItem(at: url)
        }
    }

    internal init(
        store: SessionStore,
        fileRemover: @escaping @Sendable (URL) throws -> Void
    ) {
        self.store = store
        self.fileRemover = fileRemover
    }

    /// Scans ended sessions with non-empty `chunks/` older than `retentionDays`.
    /// NEVER deletes any files automatically.
    public func scanExpiredAudio(
        retentionDays: Int? = nil,
        now: Date = Date()
    ) async throws -> [ExpiredAudioCandidate] {
        let sessions = try await store.listSessions(limit: 0)
        var candidates: [ExpiredAudioCandidate] = []

        for meta in sessions {
            guard meta.status == .ended else { continue }
            let referenceDate = meta.endedAt ?? meta.startedAt
            let effectiveDays = max(1, retentionDays ?? meta.audioRetentionDays)
            let cutoffInterval = TimeInterval(effectiveDays) * 86_400.0
            guard now.timeIntervalSince(referenceDate) >= cutoffInterval else { continue }

            let chunksDir = await store.chunksDirectory(for: meta.sessionId)
            let stats = inspectChunkFiles(in: chunksDir)
            guard stats.count > 0 && stats.totalBytes > 0 else { continue }

            candidates.append(ExpiredAudioCandidate(
                sessionId: meta.sessionId,
                title: meta.title,
                endedAt: referenceDate,
                chunkCount: stats.count,
                totalBytes: stats.totalBytes
            ))
        }

        return candidates.sorted { $0.endedAt < $1.endedAt }
    }

    /// Deletes ONLY `chunks/` audio files for ended sessions while preserving all text artifacts
    /// (`meta.json`, `transcript.jsonl`, `bookmarks.jsonl`, `transcript.md`, `summary.md`, `copilot_threads.json`),
    /// and records `meta.audioCleanedAt`.
    @discardableResult
    public func cleanLocalAudioKeepText(
        sessionIds: [String],
        minRetentionDays: Int? = nil,
        now: Date = Date()
    ) async throws -> Int64 {
        var validatedSessionIds: [String] = []
        validatedSessionIds.reserveCapacity(sessionIds.count)

        for sessionId in sessionIds {
            let loaded = try await store.loadSession(sessionId: sessionId)
            guard loaded.metadata.status == .ended else {
                throw AudioRetentionError.sessionNotEnded(sessionId)
            }
            if let minRetentionDays {
                let requiredDays = max(1, minRetentionDays)
                let referenceDate = loaded.metadata.endedAt ?? loaded.metadata.startedAt
                let cutoffInterval = TimeInterval(requiredDays) * 86_400.0
                guard now.timeIntervalSince(referenceDate) >= cutoffInterval else {
                    throw AudioRetentionError.sessionNotExpired(sessionId: sessionId, requiredDays: requiredDays)
                }
            }
            validatedSessionIds.append(sessionId)
        }

        var totalFreed: Int64 = 0
        for sessionId in validatedSessionIds {
            let chunksDir = await store.chunksDirectory(for: sessionId)
            let files = listChunkFiles(in: chunksDir)
            for file in files {
                totalFreed += fileSize(of: file)
                try fileRemover(file)
            }

            _ = try await store.mutateSessionMetadata(sessionId: sessionId) { meta in
                meta.audioCleanedAt = now
            }
        }
        return totalFreed
    }

    /// Copies all local `chunks/` of an ended session into `<cloudArchiveDirectory>/<sessionId>/chunks/`,
    /// verifies file count & exact byte size match for EVERY file, records `meta.audioArchivedPath` & `audioCleanedAt`,
    /// and ONLY THEN deletes local audio chunks.
    public func archiveAudioToCloudAndReleaseLocal(
        sessionId: String,
        cloudArchiveDirectory: URL,
        obsidianVaultPath: String?,
        minRetentionDays: Int? = nil,
        now: Date = Date()
    ) async throws -> AudioArchiveResult {
        let rawArchivePath = cloudArchiveDirectory.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawArchivePath.isEmpty else {
            throw AudioRetentionError.invalidCloudArchivePath(rawArchivePath)
        }

        let resolvedArchiveURL = Self.canonicalFileURL(for: cloudArchiveDirectory)

        // HARD SAFETY GUARD 1: cloudArchiveDirectory must never equal, reside inside, or contain obsidianVaultPath.
        if let rawVault = obsidianVaultPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawVault.isEmpty {
            let expandedVault = (rawVault as NSString).expandingTildeInPath
            let resolvedVaultURL = Self.canonicalFileURL(for: URL(fileURLWithPath: expandedVault, isDirectory: true))
            if Self.pathsOverlap(resolvedArchiveURL, resolvedVaultURL) {
                throw AudioRetentionError.cannotArchiveInsideObsidianVault(
                    archivePath: resolvedArchiveURL.path,
                    obsidianPath: resolvedVaultURL.path
                )
            }
        }

        // HARD SAFETY GUARD 2: cloudArchiveDirectory must never equal, reside inside, or contain SessionStore baseDirectory.
        let resolvedStoreURL = Self.canonicalFileURL(for: store.baseDirectory)
        if Self.pathsOverlap(resolvedArchiveURL, resolvedStoreURL) {
            throw AudioRetentionError.cannotArchiveInsideSessionStore(
                archivePath: resolvedArchiveURL.path,
                storePath: resolvedStoreURL.path
            )
        }

        let loaded = try await store.loadSession(sessionId: sessionId)
        guard loaded.metadata.status == .ended else {
            throw AudioRetentionError.sessionNotEnded(sessionId)
        }
        if let minRetentionDays {
            let requiredDays = max(1, minRetentionDays)
            let referenceDate = loaded.metadata.endedAt ?? loaded.metadata.startedAt
            let cutoffInterval = TimeInterval(requiredDays) * 86_400.0
            guard now.timeIntervalSince(referenceDate) >= cutoffInterval else {
                throw AudioRetentionError.sessionNotExpired(sessionId: sessionId, requiredDays: requiredDays)
            }
        }

        let sourceChunksDir = await store.chunksDirectory(for: sessionId)
        let resolvedSourceChunksDir = Self.canonicalFileURL(for: sourceChunksDir)
        if Self.pathsOverlap(resolvedArchiveURL, resolvedSourceChunksDir) {
            throw AudioRetentionError.cannotArchiveInsideSessionStore(
                archivePath: resolvedArchiveURL.path,
                storePath: resolvedSourceChunksDir.path
            )
        }

        let sourceFiles = listChunkFiles(in: sourceChunksDir)
        guard !sourceFiles.isEmpty else {
            throw AudioRetentionError.noAudioChunks(sessionId)
        }

        let fm = FileManager.default
        let targetSessionDir = resolvedArchiveURL.appendingPathComponent(sessionId, isDirectory: true)
        let targetChunksDir = targetSessionDir.appendingPathComponent("chunks", isDirectory: true)
        try fm.createDirectory(at: targetChunksDir, withIntermediateDirectories: true)

        var expectedSizes: [(name: String, sourceURL: URL, destURL: URL, bytes: Int64)] = []
        var totalBytes: Int64 = 0

        for srcURL in sourceFiles {
            let name = srcURL.lastPathComponent
            let destURL = targetChunksDir.appendingPathComponent(name)
            let canonicalSrc = Self.canonicalFileURL(for: srcURL)
            let canonicalDest = Self.canonicalFileURL(for: destURL)
            if canonicalDest == canonicalSrc {
                throw AudioRetentionError.cannotArchiveInsideSessionStore(
                    archivePath: canonicalDest.path,
                    storePath: canonicalSrc.path
                )
            }

            let srcBytes = fileSize(of: srcURL)
            let tmpURL = targetChunksDir.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
            do {
                try fm.copyItem(at: srcURL, to: tmpURL)
                if fm.fileExists(atPath: destURL.path) {
                    _ = try fm.replaceItemAt(destURL, withItemAt: tmpURL)
                } else {
                    try fm.moveItem(at: tmpURL, to: destURL)
                }
            } catch {
                try? fm.removeItem(at: tmpURL)
                throw error
            }
            expectedSizes.append((name: name, sourceURL: srcURL, destURL: destURL, bytes: srcBytes))
            totalBytes += srcBytes
        }

        // Strict verification pass BEFORE mutating metadata or deleting local audio.
        let archivedFiles = listChunkFiles(in: targetChunksDir)
        guard archivedFiles.count >= expectedSizes.count else {
            throw AudioRetentionError.verificationFailed(
                file: "chunks/",
                expectedBytes: Int64(expectedSizes.count),
                actualBytes: Int64(archivedFiles.count)
            )
        }
        for entry in expectedSizes {
            guard fm.fileExists(atPath: entry.destURL.path) else {
                throw AudioRetentionError.verificationFailed(
                    file: entry.name,
                    expectedBytes: entry.bytes,
                    actualBytes: -1
                )
            }
            let actualBytes = fileSize(of: entry.destURL)
            guard actualBytes == entry.bytes else {
                throw AudioRetentionError.verificationFailed(
                    file: entry.name,
                    expectedBytes: entry.bytes,
                    actualBytes: actualBytes
                )
            }
        }

        // Step 1: Persist `audioArchivedPath` BEFORE deleting local audio chunks (do NOT mark `audioCleanedAt` yet).
        let archivePath = targetSessionDir.path
        _ = try await store.mutateSessionMetadata(sessionId: sessionId) { meta in
            meta.audioArchivedPath = archivePath
        }

        // Step 2: Delete all local audio chunks.
        for entry in expectedSizes {
            try fileRemover(entry.sourceURL)
        }

        // Step 3: ONLY AFTER every local chunk deletion succeeds, record `audioCleanedAt` and persist again.
        _ = try await store.mutateSessionMetadata(sessionId: sessionId) { meta in
            meta.audioCleanedAt = now
        }

        return AudioArchiveResult(
            sessionId: sessionId,
            archiveDirectoryURL: targetSessionDir,
            copiedFileCount: expectedSizes.count,
            copiedBytes: totalBytes
        )
    }

    // MARK: - Path Safety & File Inspection Helpers

    /// Resolves symlinks even when trailing path components do not exist yet.
    internal static func canonicalFileURL(for url: URL) -> URL {
        let fm = FileManager.default
        let standardized = url.standardizedFileURL
        var existing = standardized
        var missingComponents: [String] = []

        while !fm.fileExists(atPath: existing.path) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path {
                break
            }
            missingComponents.append(existing.lastPathComponent)
            existing = parent
        }

        var resolved = existing.resolvingSymlinksInPath().standardizedFileURL
        for component in missingComponents.reversed() {
            resolved = resolved.appendingPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    /// Returns `true` if `a` and `b` are equal, or either is a strict ancestor of the other.
    internal static func pathsOverlap(_ a: URL, _ b: URL) -> Bool {
        let compsA = a.standardizedFileURL.pathComponents
        let compsB = b.standardizedFileURL.pathComponents
        guard !compsA.isEmpty && !compsB.isEmpty else { return false }
        if compsA == compsB { return true }
        if compsA.count < compsB.count {
            return Array(compsB.prefix(compsA.count)) == compsA
        } else {
            return Array(compsA.prefix(compsB.count)) == compsB
        }
    }

    private func inspectChunkFiles(in chunksDir: URL) -> (count: Int, totalBytes: Int64) {
        let files = listChunkFiles(in: chunksDir)
        var bytes: Int64 = 0
        for file in files {
            bytes += fileSize(of: file)
        }
        return (files.count, bytes)
    }

    private func listChunkFiles(in chunksDir: URL) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: chunksDir.path),
              let items = try? fm.contentsOfDirectory(
                at: chunksDir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return items.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private func fileSize(of url: URL) -> Int64 {
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            return Int64(size)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
