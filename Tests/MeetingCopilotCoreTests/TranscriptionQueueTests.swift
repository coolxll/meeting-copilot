import Foundation
import Testing
@testable import MeetingCopilotCore

private actor MockTranscriber: ASRTranscribing {
    typealias Behavior = @Sendable (URL, Int) async throws -> ASRTranscriptionResult

    private var attemptsByFilename: [String: Int] = [:]
    private let behavior: Behavior

    init(behavior: @escaping Behavior) {
        self.behavior = behavior
    }

    func transcribe(fileURL: URL, provider: String) async throws -> ASRTranscriptionResult {
        let name = fileURL.lastPathComponent
        let attempt = (attemptsByFilename[name] ?? 0) + 1
        attemptsByFilename[name] = attempt
        return try await behavior(fileURL, attempt)
    }

    func checkHealth() async throws -> ASRHealthStatus {
        ASRHealthStatus(status: "ok", asrEnabled: true, enabledProviders: ["mock"])
    }

    func attempts(for filename: String) -> Int {
        attemptsByFilename[filename] ?? 0
    }
}

@Suite("TranscriptionQueue & SilenceMonitor")
struct TranscriptionQueueTests {
    private func makeDummyChunk(
        store: SessionStore,
        sessionId: String,
        seq: Int,
        track: SpeakerTrack,
        start: Double,
        end: Double
    ) async throws -> AudioChunkPayload {
        let chunkId = String(format: "%05d_%@", seq, track.rawValue)
        let filename = "\(chunkId).m4a"
        let url = await store.chunkFileURL(sessionId: sessionId, filename: filename)
        try Data("DUMMY".utf8).write(to: url)
        return AudioChunkPayload(
            chunkId: chunkId,
            sequence: seq,
            track: track,
            startOffsetSec: start,
            endOffsetSec: end,
            fileURL: url,
            relativeAudioPath: "chunks/\(filename)",
            format: .aac,
            durationSec: end - start
        )
    }

    @Test("Retries transient failures with backoff and preserves chronological order")
    func retriesAndOrdersChronologically() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Queue Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let transcriber = MockTranscriber { url, attempt in
            if url.lastPathComponent == "00001_remote.m4a" && attempt < 3 {
                throw ASRClientError.httpError(statusCode: 503, message: "temporary busy", retryable: true)
            }
            if url.lastPathComponent == "00001_remote.m4a" {
                return .text("第一句：稍后重试成功。", provider: "mock")
            }
            return .text("第二句：立即成功。", provider: "mock")
        }

        let queue = TranscriptionQueue(
            store: store,
            transcriber: transcriber,
            maxConcurrent: 2,
            retryDelays: [0.01, 0.01, 0.01],
            echoGuardMode: .off
        )

        let c1 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 1, track: .remote, start: 5, end: 10)
        let c2 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 2, track: .me, start: 12, end: 18)

        try await queue.enqueue(chunk: c1, sessionId: session.sessionId, provider: "mock")
        try await queue.enqueue(chunk: c2, sessionId: session.sessionId, provider: "mock")
        await queue.waitUntilIdle()

        #expect(await transcriber.attempts(for: "00001_remote.m4a") == 3)
        let loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.count == 2)
        #expect(loaded.segments[0].chunkId == "00001_remote")
        #expect(loaded.segments[0].status == .done)
        #expect(loaded.segments[1].chunkId == "00002_me")
        #expect(loaded.segments[1].status == .done)

        let md = try String(contentsOf: loaded.directoryURL.appendingPathComponent("transcript.md"), encoding: .utf8)
        let pos1 = md.range(of: "第一句")?.lowerBound
        let pos2 = md.range(of: "第二句")?.lowerBound
        #expect(pos1 != nil && pos2 != nil)
        if let pos1, let pos2 {
            #expect(pos1 < pos2)
        }
    }

    @Test("Marks exhausted chunks as failed and recovers them via retryFailedChunks")
    func manualRetryRecoversFailedChunks() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Retry Test",
            scenario: .oneOnOne,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let failingTranscriber = MockTranscriber { _, _ in
            throw ASRClientError.networkError("offline")
        }

        let queue = TranscriptionQueue(
            store: store,
            transcriber: failingTranscriber,
            maxConcurrent: 1,
            retryDelays: [0.005],
            echoGuardMode: .off
        )

        let c1 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 1, track: .me, start: 1, end: 5)
        try await queue.enqueue(chunk: c1, sessionId: session.sessionId, provider: "mock")
        await queue.waitUntilIdle()

        var loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.first?.status == .failed)

        // Network returns
        let recoveredTranscriber = MockTranscriber { _, _ in
            .text("断网恢复后补传成功。", provider: "mock")
        }
        await queue.updateTranscriber(recoveredTranscriber)
        let requeued = try await queue.retryFailedChunks(sessionId: session.sessionId, provider: "mock")
        #expect(requeued == 1)
        await queue.waitUntilIdle()

        loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.first?.status == .done)
        #expect(loaded.segments.first?.text == "断网恢复后补传成功。")
    }

    @Test("Suppresses echo bleed both forward and retroactively when remote arrives after mic")
    func suppressesEchoInBothArrivalOrders() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-echoq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Echo Queue Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let transcriber = MockTranscriber { url, _ in
            if url.lastPathComponent == "00001_me.m4a" {
                return .text("分布式事务这块建议用最终一致性方案。", provider: "mock")
            }
            // Simulate remote finishing slightly later
            try await Task.sleep(nanoseconds: 25_000_000)
            return .text("分布式事务这块建议用最终一致性方案！", provider: "mock")
        }

        let queue = TranscriptionQueue(
            store: store,
            transcriber: transcriber,
            maxConcurrent: 2,
            retryDelays: [],
            echoGuardMode: .auto,
            routeDetector: { .builtInSpeaker }
        )

        let meChunk = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 1, track: .me, start: 10.2, end: 15.0)
        let remoteChunk = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 2, track: .remote, start: 10.0, end: 14.8)

        try await queue.enqueue(chunk: meChunk, sessionId: session.sessionId, provider: "mock")
        try await queue.enqueue(chunk: remoteChunk, sessionId: session.sessionId, provider: "mock")
        await queue.waitUntilIdle()

        let loaded = try await store.loadSession(sessionId: session.sessionId)
        let meSeg = loaded.segments.first(where: { $0.chunkId == "00001_me" })
        let remoteSeg = loaded.segments.first(where: { $0.chunkId == "00002_remote" })
        #expect(remoteSeg?.echoSuppressed == false)
        #expect(meSeg?.echoSuppressed == true)
    }

    @Test("SilenceMonitor triggers once after threshold and resets on activity or snooze")
    func silenceMonitorTriggersOnce() {
        var monitor = SilenceMonitor(thresholdSeconds: 240, activityThresholdRMS: 0.015)
        let t0 = Date(timeIntervalSince1970: 1_765_464_600)
        monitor.start(at: t0)

        #expect(monitor.recordActivity(remoteRMS: 0.002, meRMS: 0.001, now: t0.addingTimeInterval(120)) == nil)
        let triggered = monitor.recordActivity(remoteRMS: 0.002, meRMS: 0.001, now: t0.addingTimeInterval(245))
        #expect(triggered != nil && (triggered ?? 0) >= 240)
        // Does not re-trigger repeatedly for the same silence streak
        #expect(monitor.recordActivity(remoteRMS: 0.001, meRMS: 0.001, now: t0.addingTimeInterval(300)) == nil)

        // Snooze resets the window
        monitor.snooze(at: t0.addingTimeInterval(300))
        #expect(monitor.recordActivity(remoteRMS: 0.001, meRMS: 0.001, now: t0.addingTimeInterval(400)) == nil)
        #expect(monitor.recordActivity(remoteRMS: 0.001, meRMS: 0.001, now: t0.addingTimeInterval(550)) != nil)
    }

    @Test("Backoff sleep releases worker slot so ready jobs are never starved")
    func backoffReleasesWorkerSlot() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-starve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Starvation Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let (c2DoneStream, c2DoneCont) = AsyncStream<Date>.makeStream()
        let transcriber = MockTranscriber { url, _ in
            if url.lastPathComponent == "00001_remote.m4a" {
                throw ASRClientError.httpError(statusCode: 503, message: "busy", retryable: true)
            }
            c2DoneCont.yield(Date())
            c2DoneCont.finish()
            return .text("第二段立即完成", provider: "mock")
        }

        // Single worker with a long 10s backoff for chunk 1
        let queue = TranscriptionQueue(
            store: store,
            transcriber: transcriber,
            maxConcurrent: 1,
            retryDelays: [10.0],
            echoGuardMode: .off
        )

        let c1 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 1, track: .remote, start: 1, end: 5)
        let c2 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 2, track: .me, start: 6, end: 10)

        let startTime = Date()
        try await queue.enqueue(chunk: c1, sessionId: session.sessionId, provider: "mock")
        try await queue.enqueue(chunk: c2, sessionId: session.sessionId, provider: "mock")

        var c2FinishedAt: Date?
        for await ts in c2DoneStream {
            c2FinishedAt = ts
            break
        }
        await queue.stop()

        #expect(c2FinishedAt != nil)
        if let c2FinishedAt {
            // Chunk 2 MUST finish immediately (< 2s) instead of waiting behind chunk 1's 10s backoff
            #expect(c2FinishedAt.timeIntervalSince(startTime) < 2.0)
        }
    }

    @Test("updateTranscriber applies on the very next backoff retry attempt")
    func updateTranscriberTakesEffectOnRetry() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-swap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Transcriber Hot Swap",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let (firstAttemptStream, firstAttemptCont) = AsyncStream<Void>.makeStream()
        let failingTranscriber = MockTranscriber { _, _ in
            firstAttemptCont.yield(())
            firstAttemptCont.finish()
            throw ASRClientError.networkError("old endpoint down")
        }
        let freshTranscriber = MockTranscriber { _, _ in
            .text("新配置转写成功", provider: "mock")
        }

        let queue = TranscriptionQueue(
            store: store,
            transcriber: failingTranscriber,
            maxConcurrent: 1,
            retryDelays: [0.12],
            echoGuardMode: .off
        )

        let c1 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 1, track: .me, start: 1, end: 4)
        try await queue.enqueue(chunk: c1, sessionId: session.sessionId, provider: "mock")

        for await _ in firstAttemptStream { break }
        await queue.updateTranscriber(freshTranscriber)
        await queue.waitUntilIdle()

        #expect(await failingTranscriber.attempts(for: "00001_me.m4a") == 1)
        #expect(await freshTranscriber.attempts(for: "00001_me.m4a") == 1)
        let loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.first?.status == .done)
        #expect(loaded.segments.first?.text == "新配置转写成功")
    }

    @Test("Concurrent retrySegment calls deduplicate synchronously and run only one worker")
    func concurrentRetrySegmentDoesNotDuplicateWork() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-dedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Retry Dedup",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let c1 = try await makeDummyChunk(store: store, sessionId: session.sessionId, seq: 1, track: .me, start: 1, end: 4)
        try await store.appendSegment(TranscriptSegment(
            chunkId: c1.chunkId,
            sequence: 1,
            speaker: .me,
            startOffsetSec: 1,
            endOffsetSec: 4,
            audioFile: c1.relativeAudioPath,
            status: .failed,
            text: "",
            errorMessage: "timeout"
        ), sessionId: session.sessionId)

        let transcriber = MockTranscriber { _, _ in
            try await Task.sleep(nanoseconds: 40_000_000)
            return .text("去重补传成功", provider: "mock")
        }

        let queue = TranscriptionQueue(
            store: store,
            transcriber: transcriber,
            maxConcurrent: 4,
            retryDelays: [],
            echoGuardMode: .off
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await queue.retrySegment(chunkId: c1.chunkId, sessionId: session.sessionId, provider: "mock")
                }
            }
            try await group.waitForAll()
        }
        await queue.waitUntilIdle()

        #expect(await transcriber.attempts(for: "00001_me.m4a") == 1)
    }

    @Test("Batch 2.2: Rolling segment cache supports EchoGuard across >32 segments and refreshes cleanly after clearSessionCache")
    func rollingCacheSupportsEchoGuardAndClearSessionCache() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-qcache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Rolling Cache Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "mock"
        )

        let transcriber = MockTranscriber { url, _ in
            let name = url.lastPathComponent
            if name == "00040_remote.m4a" || name == "00041_me.m4a" {
                return .text("我们把数据库连接池上限调到两百个并发", provider: "mock")
            }
            if name == "00042_me.m4a" {
                return .text("缓存刷新后这段回声必须被正确抑制掉", provider: "mock")
            }
            return .text("常规讨论片段 \(name)", provider: "mock")
        }

        let queue = TranscriptionQueue(
            store: store,
            transcriber: transcriber,
            maxConcurrent: 1,
            retryDelays: [],
            echoGuardMode: .auto,
            routeDetector: { .builtInSpeaker }
        )

        // Enqueue 38 normal segments (> 32 rolling window) followed by an overlapping remote + me echo pair
        for seq in 1...38 {
            let chunk = try await makeDummyChunk(
                store: store,
                sessionId: session.sessionId,
                seq: seq,
                track: seq % 2 == 0 ? .me : .remote,
                start: Double(seq) * 5.0,
                end: Double(seq) * 5.0 + 3.0
            )
            try await queue.enqueue(chunk: chunk, sessionId: session.sessionId, provider: "mock")
        }
        let remote40 = try await makeDummyChunk(
            store: store,
            sessionId: session.sessionId,
            seq: 40,
            track: .remote,
            start: 220.0,
            end: 225.0
        )
        let echoMe41 = try await makeDummyChunk(
            store: store,
            sessionId: session.sessionId,
            seq: 41,
            track: .me,
            start: 220.2,
            end: 225.1
        )
        try await queue.enqueue(chunk: remote40, sessionId: session.sessionId, provider: "mock")
        try await queue.enqueue(chunk: echoMe41, sessionId: session.sessionId, provider: "mock")
        await queue.waitUntilIdle()

        var loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.first(where: { $0.chunkId == "00040_remote" })?.echoSuppressed == false)
        #expect(loaded.segments.first(where: { $0.chunkId == "00041_me" })?.echoSuppressed == true)

        // Append an external remote segment directly to SessionStore, clear queue cache, and verify cold re-warm detects echo
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00042_remote_ext",
            sequence: 42,
            speaker: .remote,
            startOffsetSec: 240.0,
            endOffsetSec: 245.0,
            audioFile: "chunks/00042_remote_ext.m4a",
            status: .done,
            text: "缓存刷新后这段回声必须被正确抑制掉"
        ), sessionId: session.sessionId)
        await queue.clearSessionCache(sessionId: session.sessionId)

        let echoMe42 = try await makeDummyChunk(
            store: store,
            sessionId: session.sessionId,
            seq: 42,
            track: .me,
            start: 240.3,
            end: 245.1
        )
        try await queue.enqueue(chunk: echoMe42, sessionId: session.sessionId, provider: "mock")
        await queue.waitUntilIdle()

        loaded = try await store.loadSession(sessionId: session.sessionId)
        #expect(loaded.segments.first(where: { $0.chunkId == "00042_me" })?.echoSuppressed == true)
    }
}
