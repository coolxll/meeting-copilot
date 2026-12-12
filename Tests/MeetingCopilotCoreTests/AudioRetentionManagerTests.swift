import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("AudioRetentionManager")
struct AudioRetentionManagerTests {
    private func createDummySession(
        store: SessionStore,
        title: String,
        startedAt: Date,
        endedAt: Date?,
        chunkBytes: [String: Int]
    ) async throws -> SessionMetadata {
        let meta = try await store.createSession(
            title: title,
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: startedAt
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 2, endOffsetSec: 8, audioFile: "chunks/00001_remote.m4a",
            status: .done, text: "完整保留的逐字稿内容。"
        ), sessionId: meta.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_01", offsetSec: 5, note: "关键决议"
        ), sessionId: meta.sessionId)
        _ = try await store.saveSummary("## 终稿纪要\n保留全部要点。", sessionId: meta.sessionId)

        for (filename, size) in chunkBytes {
            let chunkURL = await store.chunkFileURL(sessionId: meta.sessionId, filename: filename)
            try Data(repeating: 0xAB, count: size).write(to: chunkURL)
        }

        if let endedAt {
            return try await store.endSession(sessionId: meta.sessionId, endedAt: endedAt)
        }
        return meta
    }

    @Test("30-day scan finds only ended expired sessions with chunks and cleanLocalAudioKeepText preserves all text artifacts")
    func scanExpiredAndCleanKeepText() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let now = Date(timeIntervalSince1970: 1_768_000_000)

        // 1. Expired ended session (40 days old) -> SHOULD appear
        let expiredMeta = try await createDummySession(
            store: store,
            title: "Old Review",
            startedAt: now.addingTimeInterval(-40 * 86_400),
            endedAt: now.addingTimeInterval(-40 * 86_400 + 1800),
            chunkBytes: ["00001_remote.m4a": 4096, "00002_me.m4a": 2048]
        )

        // 2. Recent ended session (10 days old) -> MUST NOT appear
        _ = try await createDummySession(
            store: store,
            title: "Recent Review",
            startedAt: now.addingTimeInterval(-10 * 86_400),
            endedAt: now.addingTimeInterval(-10 * 86_400 + 1800),
            chunkBytes: ["00001_remote.m4a": 1024]
        )

        // 3. Old but still active (.recording) session -> MUST NOT appear
        _ = try await createDummySession(
            store: store,
            title: "Active Session",
            startedAt: now.addingTimeInterval(-45 * 86_400),
            endedAt: nil,
            chunkBytes: ["00001_remote.m4a": 1024]
        )

        let manager = AudioRetentionManager(store: store)
        let candidates = try await manager.scanExpiredAudio(retentionDays: 30, now: now)
        #expect(candidates.count == 1)
        #expect(candidates[0].sessionId == expiredMeta.sessionId)
        #expect(candidates[0].chunkCount == 2)
        #expect(candidates[0].totalBytes == 6144)

        // Clean local audio only — preserve all text artifacts
        let freed = try await manager.cleanLocalAudioKeepText(sessionIds: [expiredMeta.sessionId], now: now)
        #expect(freed == 6144)

        let sessionDir = await store.sessionDirectory(for: expiredMeta.sessionId)
        let fm = FileManager.default
        let remainingChunks = try fm.contentsOfDirectory(
            at: sessionDir.appendingPathComponent("chunks"),
            includingPropertiesForKeys: nil
        )
        #expect(remainingChunks.isEmpty)

        // All text files remain intact
        #expect(fm.fileExists(atPath: sessionDir.appendingPathComponent("meta.json").path))
        #expect(fm.fileExists(atPath: sessionDir.appendingPathComponent("transcript.jsonl").path))
        #expect(fm.fileExists(atPath: sessionDir.appendingPathComponent("bookmarks.jsonl").path))
        #expect(fm.fileExists(atPath: sessionDir.appendingPathComponent("transcript.md").path))
        #expect(fm.fileExists(atPath: sessionDir.appendingPathComponent("summary.md").path))

        let reloaded = try await store.loadSession(sessionId: expiredMeta.sessionId)
        #expect(reloaded.metadata.audioCleanedAt != nil)
        #expect(reloaded.segments.first?.text == "完整保留的逐字稿内容。")

        // Subsequent scan returns empty
        let afterScan = try await manager.scanExpiredAudio(retentionDays: 30, now: now)
        #expect(afterScan.isEmpty)
    }

    @Test("archiveAudioToCloudAndReleaseLocal verifies byte-exact copy and hard-blocks archiving inside Obsidian Vault")
    func archiveToCloudAndBlockObsidianOverlap() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-archive-\(UUID().uuidString)")
        let baseDir = rootDir.appendingPathComponent("data", isDirectory: true)
        let vaultDir = rootDir.appendingPathComponent("md_document", isDirectory: true)
        let cloudDir = rootDir.appendingPathComponent("cloud_audio_archive", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)

        let store = SessionStore(baseDirectory: baseDir)
        let now = Date(timeIntervalSince1970: 1_768_000_000)
        let meta = try await createDummySession(
            store: store,
            title: "Cloud Archive Session",
            startedAt: now.addingTimeInterval(-35 * 86_400),
            endedAt: now.addingTimeInterval(-35 * 86_400 + 900),
            chunkBytes: ["00001_remote.m4a": 3000, "00002_me.m4a": 1500]
        )

        let manager = AudioRetentionManager(store: store)

        // Hard Guard 1: Equal to Obsidian Vault -> rejected!
        do {
            _ = try await manager.archiveAudioToCloudAndReleaseLocal(
                sessionId: meta.sessionId,
                cloudArchiveDirectory: vaultDir,
                obsidianVaultPath: vaultDir.path
            )
            Issue.record("Expected cannotArchiveInsideObsidianVault for equal path")
        } catch let err as AudioRetentionError {
            if case .cannotArchiveInsideObsidianVault = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Hard Guard 2: Nested non-existent subdirectory inside Obsidian Vault -> rejected!
        let nestedInsideVault = vaultDir.appendingPathComponent("Meetings/AudioBackup", isDirectory: true)
        do {
            _ = try await manager.archiveAudioToCloudAndReleaseLocal(
                sessionId: meta.sessionId,
                cloudArchiveDirectory: nestedInsideVault,
                obsidianVaultPath: vaultDir.path
            )
            Issue.record("Expected cannotArchiveInsideObsidianVault for subdirectory inside Vault")
        } catch let err as AudioRetentionError {
            if case .cannotArchiveInsideObsidianVault = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Hard Guard 3: Parent directory containing Obsidian Vault -> rejected!
        do {
            _ = try await manager.archiveAudioToCloudAndReleaseLocal(
                sessionId: meta.sessionId,
                cloudArchiveDirectory: rootDir,
                obsidianVaultPath: vaultDir.path
            )
            Issue.record("Expected cannotArchiveInsideObsidianVault for parent of Vault")
        } catch let err as AudioRetentionError {
            if case .cannotArchiveInsideObsidianVault = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Hard Guard 4: Symlink pointing inside Obsidian Vault -> rejected!
        let symlinkURL = rootDir.appendingPathComponent("sneaky_link")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: vaultDir)
        do {
            _ = try await manager.archiveAudioToCloudAndReleaseLocal(
                sessionId: meta.sessionId,
                cloudArchiveDirectory: symlinkURL.appendingPathComponent("Audio", isDirectory: true),
                obsidianVaultPath: vaultDir.path
            )
            Issue.record("Expected cannotArchiveInsideObsidianVault for symlink inside Vault")
        } catch let err as AudioRetentionError {
            if case .cannotArchiveInsideObsidianVault = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Verify local chunks are STILL untouched after all 4 rejected attempts
        let localChunksDir = await store.chunksDirectory(for: meta.sessionId)
        #expect((try FileManager.default.contentsOfDirectory(at: localChunksDir, includingPropertiesForKeys: nil)).count == 2)

        // Valid independent cloud directory -> succeeds with byte-exact verification and releases local chunks!
        let result = try await manager.archiveAudioToCloudAndReleaseLocal(
            sessionId: meta.sessionId,
            cloudArchiveDirectory: cloudDir,
            obsidianVaultPath: vaultDir.path,
            now: now
        )
        #expect(result.copiedFileCount == 2)
        #expect(result.copiedBytes == 4500)

        let archivedChunk1 = result.archiveDirectoryURL.appendingPathComponent("chunks/00001_remote.m4a")
        let archivedChunk2 = result.archiveDirectoryURL.appendingPathComponent("chunks/00002_me.m4a")
        #expect((try Data(contentsOf: archivedChunk1)).count == 3000)
        #expect((try Data(contentsOf: archivedChunk2)).count == 1500)

        // Local chunks released, metadata updated, text preserved!
        let localAfter = try FileManager.default.contentsOfDirectory(at: localChunksDir, includingPropertiesForKeys: nil)
        #expect(localAfter.isEmpty)

        let reloaded = try await store.loadSession(sessionId: meta.sessionId)
        #expect(reloaded.metadata.audioArchivedPath == result.archiveDirectoryURL.path)
        #expect(reloaded.metadata.audioCleanedAt != nil)
        #expect(reloaded.segments.first?.text == "完整保留的逐字稿内容。")
    }

    @Test("Blocks archiving inside SessionStore baseDirectory, never deletes source on dest overlap, and only writes audioCleanedAt after deletion succeeds")
    func blocksSessionStoreOverlapAndOrdersAudioCleanedAt() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-archive-p0-\(UUID().uuidString)")
        let baseDir = rootDir.appendingPathComponent("data", isDirectory: true)
        let cloudDir = rootDir.appendingPathComponent("cloud_archive", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let now = Date(timeIntervalSince1970: 1_768_000_000)
        let meta = try await createDummySession(
            store: store,
            title: "Store Overlap Safety",
            startedAt: now.addingTimeInterval(-35 * 86_400),
            endedAt: now.addingTimeInterval(-35 * 86_400 + 900),
            chunkBytes: ["00001_remote.m4a": 2048, "00002_me.m4a": 1024]
        )

        let manager = AudioRetentionManager(store: store)

        // 1. Archive dir == store.baseDirectory -> rejected!
        // 2. Archive dir == sessions/ root (where targetChunksDir would equal sourceChunksDir!) -> rejected!
        // 3. Archive dir == parent of store.baseDirectory -> rejected!
        // 4. Archive dir == symlink pointing to sessions/ -> rejected!
        let symlinkToSessions = rootDir.appendingPathComponent("sessions_symlink")
        try FileManager.default.createSymbolicLink(at: symlinkToSessions, withDestinationURL: store.sessionsDirectory)

        let forbiddenArchiveDirs = [
            baseDir,
            store.sessionsDirectory,
            baseDir.appendingPathComponent("sessions/nested_archive", isDirectory: true),
            rootDir,
            symlinkToSessions
        ]

        for badDir in forbiddenArchiveDirs {
            do {
                _ = try await manager.archiveAudioToCloudAndReleaseLocal(
                    sessionId: meta.sessionId,
                    cloudArchiveDirectory: badDir,
                    obsidianVaultPath: nil,
                    now: now
                )
                Issue.record("Expected cannotArchiveInsideSessionStore for \(badDir.path)")
            } catch let err as AudioRetentionError {
                if case .cannotArchiveInsideSessionStore = err {} else {
                    Issue.record("Unexpected error for \(badDir.path): \(err)")
                }
            }
        }

        // Source chunks must still be 100% intact after all blocked attempts
        let localChunksDir = await store.chunksDirectory(for: meta.sessionId)
        let intactFiles = try FileManager.default.contentsOfDirectory(at: localChunksDir, includingPropertiesForKeys: nil)
        #expect(intactFiles.count == 2)

        // Pre-populate stale destination file to verify atomic temp-file replacement works cleanly
        let preExistingDestDir = cloudDir
            .appendingPathComponent(meta.sessionId, isDirectory: true)
            .appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: preExistingDestDir, withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 16).write(to: preExistingDestDir.appendingPathComponent("00001_remote.m4a"))

        // Inject a failing fileRemover on the 2nd chunk to verify `audioArchivedPath` is persisted BEFORE deletion,
        // while `audioCleanedAt` is NOT written if any deletion fails!
        final class DeleteCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let counter = DeleteCounter()
        let failingManager = AudioRetentionManager(store: store) { url in
            let step = counter.next()
            if step == 2 {
                throw AudioRetentionError.ioFailure("Simulated unlink failure on second chunk")
            }
            try FileManager.default.removeItem(at: url)
        }

        do {
            _ = try await failingManager.archiveAudioToCloudAndReleaseLocal(
                sessionId: meta.sessionId,
                cloudArchiveDirectory: cloudDir,
                obsidianVaultPath: nil,
                now: now
            )
            Issue.record("Expected deletion error from injected fileRemover")
        } catch {
            // Expected partial deletion failure
        }

        let afterPartialFailure = try await store.loadSession(sessionId: meta.sessionId)
        #expect(afterPartialFailure.metadata.audioArchivedPath == cloudDir.appendingPathComponent(meta.sessionId).path)
        #expect(afterPartialFailure.metadata.audioCleanedAt == nil)
        // Archived copy was safely replaced via temp file with exact full size (2048, not stale 16 bytes)
        let archivedChunk1 = preExistingDestDir.appendingPathComponent("00001_remote.m4a")
        #expect((try Data(contentsOf: archivedChunk1)).count == 2048)

        // Now complete cleanup of remaining local chunk -> audioCleanedAt is written ONLY after deletion succeeds
        let result = try await manager.archiveAudioToCloudAndReleaseLocal(
            sessionId: meta.sessionId,
            cloudArchiveDirectory: cloudDir,
            obsidianVaultPath: nil,
            now: now
        )
        #expect(result.copiedFileCount == 1)
        let afterSuccess = try await store.loadSession(sessionId: meta.sessionId)
        #expect(afterSuccess.metadata.audioArchivedPath == result.archiveDirectoryURL.path)
        #expect(afterSuccess.metadata.audioCleanedAt != nil)
    }

    @Test("F2: minRetentionDays rejects cleaning or archiving a 40-day-old session when required retention is 60 days and leaves all chunks untouched")
    func minRetentionDaysGuardsCleanAndArchive() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ret-f2-\(UUID().uuidString)")
        let baseDir = rootDir.appendingPathComponent("data", isDirectory: true)
        let cloudDir = rootDir.appendingPathComponent("cloud_archive", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let now = Date(timeIntervalSince1970: 1_768_000_000)

        let session40d = try await createDummySession(
            store: store,
            title: "40 Days Old Session",
            startedAt: now.addingTimeInterval(-40 * 86_400),
            endedAt: now.addingTimeInterval(-40 * 86_400 + 1800),
            chunkBytes: ["00001_remote.m4a": 2048, "00002_me.m4a": 1024]
        )
        let session70d = try await createDummySession(
            store: store,
            title: "70 Days Old Session",
            startedAt: now.addingTimeInterval(-70 * 86_400),
            endedAt: now.addingTimeInterval(-70 * 86_400 + 1800),
            chunkBytes: ["00001_remote.m4a": 4096]
        )

        let manager = AudioRetentionManager(store: store)

        // 1. cleanLocalAudioKeepText with minRetentionDays: 60 rejects 40-day session (and aborts batch atomically!)
        do {
            _ = try await manager.cleanLocalAudioKeepText(
                sessionIds: [session70d.sessionId, session40d.sessionId],
                minRetentionDays: 60,
                now: now
            )
            Issue.record("Expected AudioRetentionError.sessionNotExpired for 40-day session under 60-day policy")
        } catch let err as AudioRetentionError {
            #expect(err == .sessionNotExpired(sessionId: session40d.sessionId, requiredDays: 60))
        }

        // Verify neither 40-day nor 70-day chunks were deleted
        let chunks40 = await store.chunksDirectory(for: session40d.sessionId)
        let chunks70 = await store.chunksDirectory(for: session70d.sessionId)
        #expect((try FileManager.default.contentsOfDirectory(at: chunks40, includingPropertiesForKeys: nil)).count == 2)
        #expect((try FileManager.default.contentsOfDirectory(at: chunks70, includingPropertiesForKeys: nil)).count == 1)
        #expect((try await store.loadSession(sessionId: session40d.sessionId)).metadata.audioCleanedAt == nil)

        // 2. archiveAudioToCloudAndReleaseLocal with minRetentionDays: 60 rejects 40-day session before copying or deleting
        do {
            _ = try await manager.archiveAudioToCloudAndReleaseLocal(
                sessionId: session40d.sessionId,
                cloudArchiveDirectory: cloudDir,
                obsidianVaultPath: nil,
                minRetentionDays: 60,
                now: now
            )
            Issue.record("Expected AudioRetentionError.sessionNotExpired on archive for 40-day session under 60-day policy")
        } catch let err as AudioRetentionError {
            #expect(err == .sessionNotExpired(sessionId: session40d.sessionId, requiredDays: 60))
        }

        #expect((try FileManager.default.contentsOfDirectory(at: chunks40, includingPropertiesForKeys: nil)).count == 2)
        #expect(!FileManager.default.fileExists(atPath: cloudDir.path))
        let reloaded40 = try await store.loadSession(sessionId: session40d.sessionId)
        #expect(reloaded40.metadata.audioArchivedPath == nil)
        #expect(reloaded40.metadata.audioCleanedAt == nil)

        // 3. Same 40-day session succeeds when minRetentionDays is 30
        let archiveRes = try await manager.archiveAudioToCloudAndReleaseLocal(
            sessionId: session40d.sessionId,
            cloudArchiveDirectory: cloudDir,
            obsidianVaultPath: nil,
            minRetentionDays: 30,
            now: now
        )
        #expect(archiveRes.copiedFileCount == 2)
        #expect(archiveRes.copiedBytes == 3072)
    }

    @Test("Batch 2.2: AudioRetentionManager uses atomic mutateSessionMetadata and never clobbers concurrent metadata edits")
    func retentionMutationsPreserveConcurrentMetadataEdits() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ret-atomic-\(UUID().uuidString)")
        let baseDir = rootDir.appendingPathComponent("data", isDirectory: true)
        let cloudDir = rootDir.appendingPathComponent("cloud_archive", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let now = Date(timeIntervalSince1970: 1_768_500_000)

        let sessionForClean = try await createDummySession(
            store: store,
            title: "Original Clean Title",
            startedAt: now.addingTimeInterval(-40 * 86_400),
            endedAt: now.addingTimeInterval(-40 * 86_400 + 1800),
            chunkBytes: ["00001_remote.m4a": 1024]
        )
        let sessionForArchive = try await createDummySession(
            store: store,
            title: "Original Archive Title",
            startedAt: now.addingTimeInterval(-40 * 86_400),
            endedAt: now.addingTimeInterval(-40 * 86_400 + 1800),
            chunkBytes: ["00001_remote.m4a": 2048]
        )

        // Mutate meta.json directly on disk during file removal to simulate a concurrent Coordinator update
        // happening AFTER AudioRetentionManager's initial loadSession and BEFORE its metadata commit.
        let cleanSessionDir = await store.sessionDirectory(for: sessionForClean.sessionId)
        let archiveSessionDir = await store.sessionDirectory(for: sessionForArchive.sessionId)
        let patchTitleOnDisk: @Sendable (URL, String, [String]) throws -> Void = { dir, newTitle, newDirs in
            let metaURL = dir.appendingPathComponent("meta.json")
            var meta = try MeetingCoding.makeDecoder().decode(SessionMetadata.self, from: Data(contentsOf: metaURL))
            meta.title = newTitle
            meta.boundDirs = newDirs
            let encoded = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(meta)
            try encoded.write(to: metaURL, options: [.atomic])
        }

        let cleanManager = AudioRetentionManager(store: store) { url in
            try patchTitleOnDisk(cleanSessionDir, "Concurrent Clean Rename", ["/tmp/repo-clean"])
            try FileManager.default.removeItem(at: url)
        }
        _ = try await cleanManager.cleanLocalAudioKeepText(sessionIds: [sessionForClean.sessionId], now: now)

        let cleanedReloaded = try await store.loadSession(sessionId: sessionForClean.sessionId)
        #expect(cleanedReloaded.metadata.audioCleanedAt == now)
        #expect(cleanedReloaded.metadata.title == "Concurrent Clean Rename")
        #expect(cleanedReloaded.metadata.boundDirs == ["/tmp/repo-clean"])

        let archiveManager = AudioRetentionManager(store: store) { url in
            try patchTitleOnDisk(archiveSessionDir, "Concurrent Archive Rename", ["/tmp/repo-archive"])
            try FileManager.default.removeItem(at: url)
        }
        let archiveResult = try await archiveManager.archiveAudioToCloudAndReleaseLocal(
            sessionId: sessionForArchive.sessionId,
            cloudArchiveDirectory: cloudDir,
            obsidianVaultPath: nil,
            now: now
        )

        let archivedReloaded = try await store.loadSession(sessionId: sessionForArchive.sessionId)
        #expect(archivedReloaded.metadata.audioArchivedPath == archiveResult.archiveDirectoryURL.path)
        #expect(archivedReloaded.metadata.audioCleanedAt == now)
        #expect(archivedReloaded.metadata.title == "Concurrent Archive Rename")
        #expect(archivedReloaded.metadata.boundDirs == ["/tmp/repo-archive"])
    }
}
