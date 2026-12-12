import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("SessionStore")
struct SessionStoreTests {
    @Test("Creates sessions, updates latest symlink atomically, persists JSONL/MD, and searches")
    func fullSessionLifecycleAndSearch() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)

        var cfg = AppConfig()
        cfg.asrBaseURL = "http://100.64.0.10:8787"
        cfg.asrProvider = "doubao"
        try await store.saveConfig(cfg)
        let loadedCfg = try await store.loadConfig()
        #expect(loadedCfg.asrBaseURL == "http://100.64.0.10:8787")
        #expect(loadedCfg.asrProvider == "doubao")

        let t0 = Date(timeIntervalSince1970: 1_765_464_600)
        let s1 = try await store.createSession(
            title: "Architecture Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: t0
        )
        #expect(await store.resolveLatestSessionId() == s1.sessionId)

        // Append out-of-order segments and an update for chunk 00001_remote
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me",
            sequence: 2,
            speaker: .me,
            startOffsetSec: 20.0,
            endOffsetSec: 26.0,
            audioFile: "chunks/00002_me.m4a",
            status: .done,
            text: "可以用分段位图降低重建内存占用。"
        ), sessionId: s1.sessionId)

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 5.0,
            endOffsetSec: 12.0,
            audioFile: "chunks/00001_remote.m4a",
            status: .pending,
            text: ""
        ), sessionId: s1.sessionId)

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 5.0,
            endOffsetSec: 12.0,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "布隆过滤器重建成本太高怎么办？",
            provider: "doubao",
            attempts: 1
        ), sessionId: s1.sessionId)

        // Suppressed echo segment should not appear in transcript.md or search hits
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00003_me",
            sequence: 3,
            speaker: .me,
            startOffsetSec: 5.5,
            endOffsetSec: 12.2,
            audioFile: "chunks/00003_me.m4a",
            status: .done,
            text: "布隆过滤器重建成本太高怎么办",
            echoSuppressed: true
        ), sessionId: s1.sessionId)

        try await store.appendBookmark(Bookmark(
            id: "bm_01",
            offsetSec: 15.0,
            note: "Redis 热点 key 与布隆过滤器"
        ), sessionId: s1.sessionId)

        let loaded = try await store.loadSession(sessionId: s1.sessionId)
        #expect(loaded.segments.count == 3)
        #expect(loaded.segments.first?.chunkId == "00001_remote")
        #expect(loaded.bookmarks.count == 1)

        let mdURL = loaded.directoryURL.appendingPathComponent("transcript.md")
        let mdText = try String(contentsOf: mdURL, encoding: .utf8)
        let idx1 = mdText.range(of: "布隆过滤器重建成本太高怎么办")?.lowerBound
        let idxBm = mdText.range(of: "微书签")?.lowerBound
        let idx2 = mdText.range(of: "分段位图")?.lowerBound
        #expect(idx1 != nil && idxBm != nil && idx2 != nil)
        if let idx1, let idxBm, let idx2 {
            #expect(idx1 < idxBm && idxBm < idx2)
        }

        // Search excludes echoSuppressed segment (should return 1 bookmark + 1 remote segment = 2 hits)
        let hits = try await store.searchTranscripts(query: "布隆过滤器")
        #expect(hits.count == 2)

        // Creating a second session atomically redirects latest symlink
        let s2 = try await store.createSession(
            title: "Interview Candidate A",
            scenario: .interview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: t0.addingTimeInterval(3600)
        )
        #expect(await store.resolveLatestSessionId() == s2.sessionId)

        let sessions = try await store.listSessions(limit: 10)
        #expect(sessions.count == 2)
        #expect(sessions[0].sessionId == s2.sessionId)
        #expect(sessions[1].sessionId == s1.sessionId)
    }

    @Test("Rejects path traversal and invalid session IDs")
    func rejectsPathTraversalSessionIds() async {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-traversal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let maliciousIds = ["../etc", "../../passwd", "foo/bar", "a\\b", "..", ".", ""]
        for badId in maliciousIds {
            #expect(!SessionStore.isValidSessionId(badId))
            do {
                _ = try await store.loadSession(sessionId: badId)
                Issue.record("Expected sessionNotFound for \(badId)")
            } catch {
                // Expected
            }
        }
    }

    @Test("AppConfig decodes partial JSON with defaults and appendJSONLine recovers from crash-truncated lines")
    func resilientConfigAndTruncatedJSONLRecovery() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-jsonl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // 1. Partial config JSON decodes cleanly with default fallbacks
        let partialJSON = Data(#"{"asrProvider":"qwen","mcpPort":49999}"#.utf8)
        let decoded = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: partialJSON)
        #expect(decoded.asrProvider == "qwen")
        #expect(decoded.mcpPort == 49999)
        #expect(decoded.asrBaseURL == AppConfig().asrBaseURL)
        #expect(decoded.obsidianSubdirectory == "Meetings")
        #expect(decoded.workbenchAlwaysOnTop == true)

        // 2. Crash-truncated transcript.jsonl without trailing newline does not corrupt subsequent appends
        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Crash Recovery",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let jsonlURL = await store.sessionDirectory(for: session.sessionId).appendingPathComponent("transcript.jsonl")
        try Data(#"{"chunkId":"corrupt_partial"#.utf8).write(to: jsonlURL)

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 2,
            endOffsetSec: 6,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "崩溃后新增记录完好无损"
        ), sessionId: session.sessionId)

        let loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.count == 1)
        #expect(loaded.segments.first?.text == "崩溃后新增记录完好无损")
    }

    @Test("deleteSession removes session safely, repoints latest symlink, and blocks traversal or symlink escape")
    func deleteSessionUpdatesLatestAndBlocksUnsafeIds() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-delete-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let older = try await store.createSession(
            title: "Older Meeting",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: Date(timeIntervalSince1970: 1_765_400_000)
        )
        let newer = try await store.createSession(
            title: "Newer Meeting",
            scenario: .interview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: Date(timeIntervalSince1970: 1_765_500_000)
        )
        #expect(await store.resolveLatestSessionId() == newer.sessionId)

        // Path traversal / invalid IDs rejected
        await #expect(throws: SessionStoreError.self) {
            try await store.deleteSession(sessionId: "../escape", moveToTrash: false)
        }
        await #expect(throws: SessionStoreError.self) {
            try await store.deleteSession(sessionId: "latest", moveToTrash: false)
        }

        // Deleting newest session repoints latest symlink to older session
        try await store.deleteSession(sessionId: newer.sessionId, moveToTrash: false)
        let afterFirst = try await store.listSessions(limit: 10)
        #expect(afterFirst.map(\.sessionId) == [older.sessionId])
        #expect(await store.resolveLatestSessionId() == older.sessionId)

        // Deleting last remaining session removes latest symlink cleanly
        try await store.deleteSession(sessionId: older.sessionId, moveToTrash: false)
        #expect((try await store.listSessions(limit: 10)).isEmpty)
        #expect(await store.resolveLatestSessionId() == nil)
    }

    @Test("Batch 1: AppConfig defaults launchToRecordURLSchemeEnabled to false while preserving explicit legacy true")
    func launchToRecordURLSchemeDefaultsFalseAndPreservesLegacyTrue() throws {
        let defaultCfg = AppConfig()
        #expect(defaultCfg.launchToRecordURLSchemeEnabled == false)

        // Missing field in JSON falls back to new default (false)
        let missingFieldJSON = Data(#"{"mcpPort":47821}"#.utf8)
        let decodedMissing = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: missingFieldJSON)
        #expect(decodedMissing.launchToRecordURLSchemeEnabled == false)

        // Explicit legacy true is preserved via decodeIfPresent
        let legacyTrueJSON = Data(#"{"launchToRecordURLSchemeEnabled":true}"#.utf8)
        let decodedLegacyTrue = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: legacyTrueJSON)
        #expect(decodedLegacyTrue.launchToRecordURLSchemeEnabled == true)
    }

    @Test("Batch 1: SessionStore enforces 0o700 baseDirectory and atomic 0o600 mcp_token file")
    func sessionStorePermissionsAndMCPTokenFile() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-token-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let rawToken = "  0123456789abcdef0123456789abcdef  \n"
        try await store.writeMCPTokenFile(rawToken)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: baseDir.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirMode == 0o700)

        let tokenURL = await store.mcpTokenFileURL()
        #expect(tokenURL.lastPathComponent == "mcp_token")
        #expect(FileManager.default.fileExists(atPath: tokenURL.path))

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: tokenURL.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(fileMode == 0o600)

        let storedContent = try String(contentsOf: tokenURL, encoding: .utf8)
        #expect(storedContent == "0123456789abcdef0123456789abcdef")

        // Rotating token overwrites atomically while preserving strict 0o600 permissions
        try await store.writeMCPTokenFile("fedcba9876543210fedcba9876543210")
        let rotatedAttrs = try FileManager.default.attributesOfItem(atPath: tokenURL.path)
        #expect((rotatedAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((try String(contentsOf: tokenURL, encoding: .utf8)) == "fedcba9876543210fedcba9876543210")
    }

    @Test("Batch 1 F3: SessionStore preserves existing baseDirectory permissions (0o755) while creating new dirs at 0o700")
    func preservesExistingBaseDirectoryPermissions() async throws {
        let existingBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-existing-perms-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: existingBaseDir) }

        try FileManager.default.createDirectory(at: existingBaseDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: existingBaseDir.path)

        let store = SessionStore(baseDirectory: existingBaseDir)
        let sessions = try await store.listSessions()
        #expect(sessions.isEmpty)

        let baseAttrs = try FileManager.default.attributesOfItem(atPath: existingBaseDir.path)
        let baseMode = (baseAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(baseMode == 0o755)

        let sessionsAttrs = try FileManager.default.attributesOfItem(atPath: store.sessionsDirectory.path)
        let sessionsMode = (sessionsAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(sessionsMode == 0o700)
    }

    @Test("Batch 1 F1: KeychainStore enables Data Protection Keychain preference only for MCP auth token by default")
    func keychainStoreDataProtectionPreference() {
        #expect(KeychainStore.forMCPAuthToken().preferDataProtectionKeychain == true)
        #expect(KeychainStore.forASRToken().preferDataProtectionKeychain == false)
        #expect(KeychainStore.forBridgePairingToken().preferDataProtectionKeychain == false)
        #expect(KeychainStore.forOpenAICompatAPIKey().preferDataProtectionKeychain == false)
        #expect(KeychainStore.forTingwuOfficialJoinURL().preferDataProtectionKeychain == false)
        #expect(KeychainStore().preferDataProtectionKeychain == false)
        #expect(KeychainStore(preferDataProtectionKeychain: true).preferDataProtectionKeychain == true)
    }

    @Test("Batch 1 P2: searchTranscriptsFiltered atomically filters egress-disabled sessions in a single snapshot pass")
    func searchTranscriptsFilteredAtomicallyExcludesEgressDisabled() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-search-egress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let t0 = Date(timeIntervalSince1970: 1_765_600_000)

        let blocked = try await store.createSession(
            title: "Confidential Sync",
            scenario: .interview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: true,
            startedAt: t0
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 3.0,
            endOffsetSec: 8.0,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "机密议题 TOKEN_P2_CHECK 不允许外发"
        ), sessionId: blocked.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_blocked",
            offsetSec: 5.0,
            note: "机密书签 TOKEN_P2_CHECK"
        ), sessionId: blocked.sessionId)

        let allowed = try await store.createSession(
            title: "Public Tech Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: false,
            startedAt: t0.addingTimeInterval(600)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 4.0,
            endOffsetSec: 9.0,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "公开讨论 TOKEN_P2_CHECK 架构评审"
        ), sessionId: allowed.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_allowed",
            offsetSec: 6.0,
            note: "公开书签 TOKEN_P2_CHECK"
        ), sessionId: allowed.sessionId)

        // Filtered cross-session search excludes blocked session and reports count == 1
        let filtered = try await store.searchTranscriptsFiltered(
            query: "TOKEN_P2_CHECK",
            excludeEgressDisabled: true
        )
        #expect(filtered.filteredEgressDisabledSessions == 1)
        #expect(filtered.hits.count == 2)
        #expect(filtered.hits.allSatisfy { $0.sessionId == allowed.sessionId })

        // Even with limit == 1 satisfied by the newer allowed session, filtered count remains accurate
        let limitedFiltered = try await store.searchTranscriptsFiltered(
            query: "TOKEN_P2_CHECK",
            limit: 1,
            excludeEgressDisabled: true
        )
        #expect(limitedFiltered.hits.count == 1)
        #expect(limitedFiltered.hits.first?.sessionId == allowed.sessionId)
        #expect(limitedFiltered.filteredEgressDisabledSessions == 1)

        // Scoped filtered search on egress-disabled session returns 0 hits and filtered == 1
        let scopedBlocked = try await store.searchTranscriptsFiltered(
            query: "TOKEN_P2_CHECK",
            sessionId: blocked.sessionId,
            excludeEgressDisabled: true
        )
        #expect(scopedBlocked.hits.isEmpty)
        #expect(scopedBlocked.filteredEgressDisabledSessions == 1)

        // Unfiltered search (default / backwards compatible) returns hits from both sessions
        let unfiltered = try await store.searchTranscriptsFiltered(
            query: "TOKEN_P2_CHECK",
            excludeEgressDisabled: false
        )
        #expect(unfiltered.filteredEgressDisabledSessions == 0)
        #expect(unfiltered.hits.count == 4)
        let compatHits = try await store.searchTranscripts(query: "TOKEN_P2_CHECK")
        #expect(compatHits == unfiltered.hits)
    }

    @Test("Batch 2.2: Debounced transcript.md, explicit/auto/endSession flush, LRU eviction flush, and rapid 200-segment appends")
    func debouncedMarkdownAndRapidLinearAppends() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-debounce-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // 1. Long debounce: 200 rapid appends stay O(n) without rendering transcript.md 200 times
        let store = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 5.0)
        let session = try await store.createSession(
            title: "Rapid Append Benchmark",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let sessionDir = await store.sessionDirectory(for: session.sessionId)
        let mdURL = sessionDir.appendingPathComponent("transcript.md")

        let startTime = ContinuousClock.now
        for idx in 1...200 {
            let chunkId = String(format: "%05d_remote", idx)
            let offset = Double(idx) * 2.0
            try await store.appendSegment(TranscriptSegment(
                chunkId: chunkId,
                sequence: idx,
                speaker: idx % 2 == 0 ? .me : .remote,
                startOffsetSec: offset,
                endOffsetSec: offset + 1.5,
                audioFile: "chunks/\(chunkId).m4a",
                status: .pending,
                text: ""
            ), sessionId: session.sessionId)
            try await store.appendSegment(TranscriptSegment(
                chunkId: chunkId,
                sequence: idx,
                speaker: idx % 2 == 0 ? .me : .remote,
                startOffsetSec: offset,
                endOffsetSec: offset + 1.5,
                audioFile: "chunks/\(chunkId).m4a",
                status: .done,
                text: "Rapid segment payload #\(idx)"
            ), sessionId: session.sessionId)
        }
        // Out-of-order insert near the beginning + bookmark
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00000_early",
            sequence: 0,
            speaker: .remote,
            startOffsetSec: 0.5,
            endOffsetSec: 1.5,
            audioFile: "chunks/00000_early.m4a",
            status: .done,
            text: "Earliest out-of-order segment"
        ), sessionId: session.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_mid",
            offsetSec: 100.5,
            note: "Mid-meeting milestone"
        ), sessionId: session.sessionId)
        let elapsed = ContinuousClock.now - startTime
        #expect(elapsed < .seconds(5))

        // Before flush, transcript.md has NOT been synchronously rewritten with segment #200
        let preFlushMD = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(!preFlushMD.contains("Rapid segment payload #200"))

        // Explicit flush cancels pending timer and writes complete ordered Markdown immediately
        try await store.flushTranscriptMarkdown(sessionId: session.sessionId)
        let flushedMD = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(flushedMD.contains("Earliest out-of-order segment"))
        #expect(flushedMD.contains("Rapid segment payload #1"))
        #expect(flushedMD.contains("Rapid segment payload #200"))
        #expect(flushedMD.contains("Mid-meeting milestone"))
        if let earlyPos = flushedMD.range(of: "Earliest out-of-order segment")?.lowerBound,
           let seg1Pos = flushedMD.range(of: "Rapid segment payload #1")?.lowerBound,
           let bmPos = flushedMD.range(of: "Mid-meeting milestone")?.lowerBound,
           let seg200Pos = flushedMD.range(of: "Rapid segment payload #200")?.lowerBound {
            #expect(earlyPos < seg1Pos && seg1Pos < bmPos && bmPos < seg200Pos)
        } else {
            Issue.record("Expected all ordered markers in flushed transcript.md")
        }

        let loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.count == 201)
        #expect(loaded.segments.first?.chunkId == "00000_early")
        #expect(loaded.segments.last?.chunkId == "00200_remote")
        #expect(loaded.bookmarks.count == 1)

        // 2. endSession flushes dirty segment immediately even under long debounce
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00201_me",
            sequence: 201,
            speaker: .me,
            startOffsetSec: 500.0,
            endOffsetSec: 503.0,
            audioFile: "chunks/00201_me.m4a",
            status: .done,
            text: "Final closing remark before endSession"
        ), sessionId: session.sessionId)
        _ = try await store.endSession(sessionId: session.sessionId)
        let endedMD = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(endedMD.contains("Final closing remark before endSession"))
        #expect(endedMD.contains("- **状态**: ended"))

        // 3. Auto-debounce timer writes transcript.md after markdownDebounceSeconds without manual flush
        let shortDebounceStore = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0.08)
        let autoSession = try await shortDebounceStore.createSession(
            title: "Auto Debounce Flush",
            scenario: .oneOnOne,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let autoMDURL = await shortDebounceStore.sessionDirectory(for: autoSession.sessionId)
            .appendingPathComponent("transcript.md")
        try await shortDebounceStore.appendSegment(TranscriptSegment(
            chunkId: "00001_me",
            sequence: 1,
            speaker: .me,
            startOffsetSec: 1.0,
            endOffsetSec: 3.0,
            audioFile: "chunks/00001_me.m4a",
            status: .done,
            text: "Auto-flushed after debounce window"
        ), sessionId: autoSession.sessionId)

        var sawAutoFlush = false
        for _ in 0..<25 {
            try await Task.sleep(nanoseconds: 25_000_000)
            let text = try String(contentsOf: autoMDURL, encoding: .utf8)
            if text.contains("Auto-flushed after debounce window") {
                sawAutoFlush = true
                break
            }
        }
        #expect(sawAutoFlush)

        // 4. Zero debounce flushes synchronously; LRU eviction (>4 cached sessions) & flushAllPending preserve dirty markdown
        let immediateStore = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0)
        let immediateSession = try await immediateStore.createSession(
            title: "Immediate Flush",
            scenario: .oneOnOne,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await immediateStore.appendSegment(TranscriptSegment(
            chunkId: "00001_me",
            sequence: 1,
            speaker: .me,
            startOffsetSec: 1.0,
            endOffsetSec: 2.0,
            audioFile: "chunks/00001_me.m4a",
            status: .done,
            text: "Zero-debounce synchronous line"
        ), sessionId: immediateSession.sessionId)
        let immediateMD = try String(
            contentsOf: await immediateStore.sessionDirectory(for: immediateSession.sessionId)
                .appendingPathComponent("transcript.md"),
            encoding: .utf8
        )
        #expect(immediateMD.contains("Zero-debounce synchronous line"))

        // Create 5 sessions in a long-debounce store to trigger cache eviction (> maxCachedSessions == 4)
        let lruStore = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 10.0)
        var lruSessionIds: [String] = []
        for idx in 1...5 {
            let meta = try await lruStore.createSession(
                title: "LRU Session \(idx)",
                scenario: .techReview,
                audioMode: .micOnly,
                captureEngine: .processTap,
                asrProvider: "auto",
                startedAt: Date(timeIntervalSince1970: 1_766_000_000 + Double(idx) * 60)
            )
            try await lruStore.appendSegment(TranscriptSegment(
                chunkId: "00001_me",
                sequence: 1,
                speaker: .me,
                startOffsetSec: 1.0,
                endOffsetSec: 2.0,
                audioFile: "chunks/00001_me.m4a",
                status: .done,
                text: "LRU payload \(idx)"
            ), sessionId: meta.sessionId)
            lruSessionIds.append(meta.sessionId)
        }
        // Evicted first session must have been flushed cleanly before eviction
        let evictedMD = try String(
            contentsOf: await lruStore.sessionDirectory(for: lruSessionIds[0])
                .appendingPathComponent("transcript.md"),
            encoding: .utf8
        )
        #expect(evictedMD.contains("LRU payload 1"))

        // flushAllPendingTranscriptMarkdown flushes all remaining cached dirty sessions
        try await lruStore.flushAllPendingTranscriptMarkdown()
        for (idx, sid) in lruSessionIds.enumerated() {
            let md = try String(
                contentsOf: await lruStore.sessionDirectory(for: sid).appendingPathComponent("transcript.md"),
                encoding: .utf8
            )
            #expect(md.contains("LRU payload \(idx + 1)"))
        }
    }

    @Test("Batch 2.2: mutateSessionMetadata atomically preserves concurrent non-overlapping field updates")
    func mutateSessionMetadataPreservesConcurrentUpdates() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-mutate-meta-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Initial Title",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let cleanedAt = Date(timeIntervalSince1970: 1_769_000_000)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.title = "Renamed Concurrently"
                }
            }
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.sidebarPaused = true
                }
            }
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.aiEgressDisabled = true
                }
            }
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.boundDirs = ["/tmp/workspace/alpha", "/tmp/workspace/beta"]
                }
            }
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.audioArchivedPath = "/tmp/cloud_archive/\(session.sessionId)"
                }
            }
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.audioCleanedAt = cleanedAt
                }
            }
            group.addTask {
                _ = try await store.mutateSessionMetadata(sessionId: session.sessionId) { meta in
                    meta.preMeetingContext = "Prepared agenda notes"
                }
            }
            try await group.waitForAll()
        }

        let reloaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(reloaded.metadata.title == "Renamed Concurrently")
        #expect(reloaded.metadata.sidebarPaused == true)
        #expect(reloaded.metadata.aiEgressDisabled == true)
        #expect(reloaded.metadata.boundDirs == ["/tmp/workspace/alpha", "/tmp/workspace/beta"])
        #expect(reloaded.metadata.audioArchivedPath == "/tmp/cloud_archive/\(session.sessionId)")
        #expect(reloaded.metadata.audioCleanedAt == cleanedAt)
        #expect(reloaded.metadata.preMeetingContext == "Prepared agenda notes")

        await #expect(throws: SessionStoreError.self) {
            _ = try await store.mutateSessionMetadata(sessionId: "../invalid") { $0.title = "bad" }
        }
    }

    @Test("Batch 2.2: nonisolated searchTranscriptsFiltered runs concurrently alongside appendSegment without deadlock or blocking")
    func nonisolatedSearchConcurrentWithAppendSegment() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-concurrent-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // Searching an uninitialized store directory returns empty without creating directories
        let emptyStore = SessionStore(baseDirectory: baseDir.appendingPathComponent("uninitialized"))
        let emptyResult = try await emptyStore.searchTranscriptsFiltered(query: "anything", excludeEgressDisabled: true)
        #expect(emptyResult.hits.isEmpty)
        #expect(emptyResult.filteredEgressDisabledSessions == 0)

        let store = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 1.0)
        let t0 = Date(timeIntervalSince1970: 1_766_500_000)

        let blocked = try await store.createSession(
            title: "Blocked Concurrent Session",
            scenario: .interview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: true,
            startedAt: t0
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 1.0,
            endOffsetSec: 3.0,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "Secret CONCURRENT_KEY should never leak"
        ), sessionId: blocked.sessionId)

        let active = try await store.createSession(
            title: "Active Concurrent Session",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: false,
            startedAt: t0.addingTimeInterval(60)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00000_remote",
            sequence: 0,
            speaker: .remote,
            startOffsetSec: 0.5,
            endOffsetSec: 1.5,
            audioFile: "chunks/00000_remote.m4a",
            status: .done,
            text: "Seed CONCURRENT_KEY line"
        ), sessionId: active.sessionId)

        let activeId = active.sessionId
        let blockedId = blocked.sessionId

        try await withThrowingTaskGroup(of: Void.self) { group in
            // Concurrent writer hammering appendSegment
            group.addTask {
                for idx in 1...80 {
                    let chunkId = String(format: "%05d_remote", idx)
                    let text = idx % 4 == 0
                        ? "Live chunk \(idx) with CONCURRENT_KEY"
                        : "Regular chunk \(idx) without token"
                    try await store.appendSegment(TranscriptSegment(
                        chunkId: chunkId,
                        sequence: idx,
                        speaker: .remote,
                        startOffsetSec: Double(idx) * 2.0,
                        endOffsetSec: Double(idx) * 2.0 + 1.5,
                        audioFile: "chunks/\(chunkId).m4a",
                        status: .done,
                        text: text
                    ), sessionId: activeId)
                }
            }

            // 4 concurrent nonisolated search readers
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<25 {
                        let result = try await store.searchTranscriptsFiltered(
                            query: "CONCURRENT_KEY",
                            limit: 50,
                            excludeEgressDisabled: true
                        )
                        #expect(result.filteredEgressDisabledSessions == 1)
                        #expect(!result.hits.isEmpty)
                        #expect(result.hits.allSatisfy { $0.sessionId != blockedId })
                    }
                }
            }

            try await group.waitForAll()
        }

        // Post-write search finds seed + 20 matching chunks (80 / 4) = 21 hits
        let finalResult = try await store.searchTranscriptsFiltered(
            query: "CONCURRENT_KEY",
            limit: 50,
            excludeEgressDisabled: true
        )
        #expect(finalResult.filteredEgressDisabledSessions == 1)
        #expect(finalResult.hits.count == 21)
    }

    @Test("Phase 2.2: searchTranscripts indexes summary.md alongside transcripts with source tags and sequence")
    func searchTranscriptsIncludesSummaryMarkdownAndSequence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-summary-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = SessionStore(baseDirectory: tmpDir)
        let session = try await store.createSession(
            title: "季度容量复盘",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .screenCaptureKit,
            asrProvider: "whisper"
        )

        try await store.appendSegment(
            TranscriptSegment(
                chunkId: "seg-1",
                sequence: 7,
                speaker: .remote,
                startOffsetSec: 42,
                endOffsetSec: 50,
                audioFile: "audio/seg-1.wav",
                status: .done,
                text: "我们需要评估 RedisCluster 的热点分片问题"
            ),
            sessionId: session.sessionId
        )

        let summary = """
        # 季度容量复盘纪要

        ## 核心结论
        - 确认采用 RedisCluster 热点 Key 隔离方案 [14:35]
        - [ ] 周五前完成 SentinelFailover 演练报告
        """
        _ = try await store.saveSummary(summary, sessionId: session.sessionId)

        // Query matching both transcript and summary.md
        let bothHits = try await store.searchTranscripts(query: "RedisCluster", limit: 10)
        #expect(bothHits.count == 2)

        let transcriptHit = bothHits.first(where: { $0.source == .transcript })
        #expect(transcriptHit?.chunkId == "seg-1")
        #expect(transcriptHit?.sequence == 7)
        #expect(transcriptHit?.offsetSec == 42)

        let summaryHit = bothHits.first(where: { $0.source == .summary })
        #expect(summaryHit?.sessionId == session.sessionId)
        #expect(summaryHit?.sequence == nil)
        #expect(summaryHit?.text.contains("RedisCluster") == true)

        // Query matching only summary.md
        let summaryOnlyHits = try await store.searchTranscripts(query: "SentinelFailover", limit: 10)
        #expect(summaryOnlyHits.count == 1)
        #expect(summaryOnlyHits.first?.source == .summary)
        #expect(summaryOnlyHits.first?.text.contains("SentinelFailover") == true)
    }
}
