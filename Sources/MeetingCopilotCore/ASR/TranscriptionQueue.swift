import Foundation
import os

public actor TranscriptionQueue {
    public typealias SegmentUpdateHandler = @Sendable (String, TranscriptSegment) async -> Void
    public typealias RouteDetector = @Sendable () -> AudioOutputRouteKind

    private struct Job: Sendable {
        let sessionId: String
        var segment: TranscriptSegment
        let fileURL: URL
        let provider: String
        var attemptIndex: Int = 0
    }

    private let store: SessionStore
    private var transcriber: any ASRTranscribing
    private let maxConcurrent: Int
    private let retryDelays: [TimeInterval]
    private let echoGuard: EchoGuard
    private var echoGuardMode: EchoGuardMode
    private let routeDetector: RouteDetector

    private struct RecentCompletedSessionCache {
        var segments: [TranscriptSegment]
        var warmedFromStore: Bool
        var lastAccessAt: Date
    }

    private let maxCachedSegmentsPerSession = 32
    private let maxCachedSessions = 8
    private var recentCompletedBySession: [String: RecentCompletedSessionCache] = [:]

    private var pendingJobs: [Job] = []
    /// Covers all reserved, queued, active, and backoff-scheduled jobs to prevent duplicate work across `await` boundaries.
    private var inFlightJobKeys: Set<String> = []
    private var retryingSessions: Set<String> = []
    private var activeWorkers: Int = 0
    private let scheduledRetryTasks = OSAllocatedUnfairLock<[String: Task<Void, Never>]>(initialState: [:])
    private var idleContinuations: [CheckedContinuation<Void, Never>] = []
    private var onSegmentUpdated: SegmentUpdateHandler?

    public init(
        store: SessionStore,
        transcriber: any ASRTranscribing,
        maxConcurrent: Int = 2,
        retryDelays: [TimeInterval] = [2, 5, 15, 30, 60],
        echoGuard: EchoGuard = EchoGuard(),
        echoGuardMode: EchoGuardMode = .auto,
        routeDetector: @escaping RouteDetector = { EchoGuard.detectDefaultOutputRoute() }
    ) {
        self.store = store
        self.transcriber = transcriber
        self.maxConcurrent = max(1, maxConcurrent)
        self.retryDelays = retryDelays
        self.echoGuard = echoGuard
        self.echoGuardMode = echoGuardMode
        self.routeDetector = routeDetector
    }

    deinit {
        let tasks = scheduledRetryTasks.withLock { map -> [Task<Void, Never>] in
            let all = Array(map.values)
            map.removeAll()
            return all
        }
        for task in tasks {
            task.cancel()
        }
    }

    public func setSegmentUpdateHandler(_ handler: SegmentUpdateHandler?) {
        self.onSegmentUpdated = handler
    }

    public func updateTranscriber(_ newTranscriber: any ASRTranscribing) {
        self.transcriber = newTranscriber
    }

    public func updateEchoGuardMode(_ mode: EchoGuardMode) {
        self.echoGuardMode = mode
    }

    public func clearSessionCache(sessionId: String) {
        recentCompletedBySession.removeValue(forKey: sessionId)
    }

    public func stop() {
        let tasks = scheduledRetryTasks.withLock { map -> [Task<Void, Never>] in
            let all = Array(map.values)
            map.removeAll()
            return all
        }
        for task in tasks {
            task.cancel()
        }
        for job in pendingJobs {
            inFlightJobKeys.remove(jobKey(sessionId: job.sessionId, chunkId: job.segment.chunkId))
        }
        pendingJobs.removeAll()
        resumeIdleWaitersIfIdle()
    }

    public var queuedAndActiveCount: Int {
        pendingJobs.count + activeWorkers + scheduledRetryTasks.withLock { $0.count }
    }

    public func enqueue(
        chunk: AudioChunkPayload,
        sessionId: String,
        provider: String
    ) async throws {
        let key = jobKey(sessionId: sessionId, chunkId: chunk.chunkId)
        guard !inFlightJobKeys.contains(key) else {
            return
        }
        inFlightJobKeys.insert(key)
        var enqueued = false
        defer {
            if !enqueued {
                inFlightJobKeys.remove(key)
            }
        }

        let initialSegment = TranscriptSegment(
            chunkId: chunk.chunkId,
            sequence: chunk.sequence,
            speaker: chunk.track,
            startOffsetSec: chunk.startOffsetSec,
            endOffsetSec: chunk.endOffsetSec,
            audioFile: chunk.relativeAudioPath,
            status: .pending,
            text: "",
            provider: nil,
            attempts: 0,
            echoSuppressed: false,
            errorMessage: nil,
            updatedAt: Date()
        )
        let persistedInitial = try await store.appendSegment(initialSegment, sessionId: sessionId)
        await notifyUpdate(sessionId: sessionId, segment: persistedInitial)

        let job = Job(sessionId: sessionId, segment: persistedInitial, fileURL: chunk.fileURL, provider: provider, attemptIndex: 0)
        enqueued = true
        enqueueJobInternal(job)
    }

    @discardableResult
    public func retryFailedChunks(
        sessionId: String,
        provider: String,
        includeFailed: Bool = true
    ) async throws -> Int {
        guard !retryingSessions.contains(sessionId) else {
            return 0
        }
        retryingSessions.insert(sessionId)
        defer { retryingSessions.remove(sessionId) }

        let loaded = try await store.loadSession(sessionId: sessionId)
        var reservedCandidates: [(segment: TranscriptSegment, fileURL: URL, key: String)] = []
        for seg in loaded.segments {
            let isEligible = (seg.status == .pending || seg.status == .transcribing)
                || (includeFailed && seg.status == .failed)
            guard isEligible else {
                continue
            }
            let key = jobKey(sessionId: sessionId, chunkId: seg.chunkId)
            guard !inFlightJobKeys.contains(key) else { continue }
            let fileURL = loaded.directoryURL.appendingPathComponent(seg.audioFile)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            // Reserve synchronously BEFORE any await so concurrent retrySegment / retryFailedChunks cannot duplicate work.
            inFlightJobKeys.insert(key)
            reservedCandidates.append((seg, fileURL, key))
        }

        var count = 0
        var enqueuedKeys: Set<String> = []
        defer {
            for candidate in reservedCandidates where !enqueuedKeys.contains(candidate.key) {
                inFlightJobKeys.remove(candidate.key)
            }
        }

        for candidate in reservedCandidates {
            var seg = candidate.segment
            seg.status = .pending
            seg.errorMessage = nil
            seg.updatedAt = Date()
            let persisted = try await store.updateSegment(seg, sessionId: sessionId)
            await notifyUpdate(sessionId: sessionId, segment: persisted)
            enqueuedKeys.insert(candidate.key)
            enqueueJobInternal(Job(sessionId: sessionId, segment: persisted, fileURL: candidate.fileURL, provider: provider, attemptIndex: 0))
            count += 1
        }
        return count
    }

    public func retrySegment(chunkId: String, sessionId: String, provider: String) async throws {
        let key = jobKey(sessionId: sessionId, chunkId: chunkId)
        // Reserve synchronously BEFORE any await to eliminate duplicate worker dispatch on rapid double-clicks.
        guard !inFlightJobKeys.contains(key) else {
            return
        }
        inFlightJobKeys.insert(key)
        var enqueued = false
        defer {
            if !enqueued {
                inFlightJobKeys.remove(key)
            }
        }

        let loaded = try await store.loadSession(sessionId: sessionId)
        guard var seg = loaded.segments.first(where: { $0.chunkId == chunkId }) else { return }
        let fileURL = loaded.directoryURL.appendingPathComponent(seg.audioFile)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ASRClientError.missingAudioFile(fileURL.path)
        }
        seg.status = .pending
        seg.errorMessage = nil
        seg.updatedAt = Date()
        removeCachedSegment(chunkId: chunkId, sessionId: sessionId)
        let persisted = try await store.updateSegment(seg, sessionId: sessionId)
        await notifyUpdate(sessionId: sessionId, segment: persisted)
        enqueued = true
        enqueueJobInternal(Job(sessionId: sessionId, segment: persisted, fileURL: fileURL, provider: provider, attemptIndex: 0))
    }

    public func waitUntilIdle() async {
        if isIdle {
            return
        }
        await withCheckedContinuation { continuation in
            idleContinuations.append(continuation)
        }
    }

    // MARK: - Worker Scheduling

    private var isIdle: Bool {
        pendingJobs.isEmpty && activeWorkers == 0 && scheduledRetryTasks.withLock { $0.isEmpty }
    }

    private func enqueueJobInternal(_ job: Job) {
        pendingJobs.append(job)
        pumpQueue()
    }

    private func pumpQueue() {
        while activeWorkers < maxConcurrent && !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            activeWorkers += 1

            Task { [weak self] in
                guard let self else { return }
                await self.runAttempt(job)
            }
        }
    }

    private func runAttempt(_ job: Job) async {
        let key = jobKey(sessionId: job.sessionId, chunkId: job.segment.chunkId)
        // Read self.transcriber freshly inside the actor on EVERY attempt so Settings updates apply immediately on retries.
        let activeTranscriber = self.transcriber

        var current = job.segment
        current.attempts = job.attemptIndex + 1
        current.status = .transcribing
        current.errorMessage = nil
        current.updatedAt = Date()
        current = (try? await store.updateSegment(current, sessionId: job.sessionId)) ?? current
        await notifyUpdate(sessionId: job.sessionId, segment: current)

        do {
            let result = try await activeTranscriber.transcribe(fileURL: job.fileURL, provider: job.provider)
            let finalSegment: TranscriptSegment
            switch result {
            case .skippedEmpty:
                current.status = .skippedEmpty
                current.text = ""
                current.errorMessage = nil
                current.updatedAt = Date()
                finalSegment = current
            case .text(let text, let usedProvider):
                current.status = .done
                current.text = text
                current.provider = usedProvider ?? job.provider
                current.errorMessage = nil
                current.updatedAt = Date()
                finalSegment = await applyEchoGuardIfNeeded(segment: current, sessionId: job.sessionId)
            }

            let persistedFinal = (try? await store.updateSegment(finalSegment, sessionId: job.sessionId)) ?? finalSegment
            if persistedFinal.status == .done {
                recordCompletedSegment(persistedFinal, sessionId: job.sessionId)
            }
            await notifyUpdate(sessionId: job.sessionId, segment: persistedFinal)

            // Retroactive echo check: if a remote segment finished slightly after a mic segment, suppress the echo mic segment.
            if persistedFinal.status == .done && persistedFinal.speaker == .remote {
                await retroactivelySuppressEchoes(forRemoteSegment: persistedFinal, sessionId: job.sessionId)
            }

            finishWorkerSlot(releasingKey: key)
        } catch {
            let retryable: Bool
            if let asrErr = error as? ASRClientError {
                retryable = asrErr.isRetryable
            } else {
                retryable = true
            }

            if retryable && job.attemptIndex < retryDelays.count {
                let delaySec = retryDelays[job.attemptIndex]
                current.status = .pending
                current.errorMessage = error.localizedDescription
                current.updatedAt = Date()
                current = (try? await store.updateSegment(current, sessionId: job.sessionId)) ?? current
                await notifyUpdate(sessionId: job.sessionId, segment: current)

                var nextJob = job
                nextJob.segment = current
                nextJob.attemptIndex = job.attemptIndex + 1

                // Release worker slot IMMEDIATELY so backoff sleep never starves other ready chunks.
                let timerTask = Task { [weak self] in
                    if delaySec > 0 {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                        } catch {
                            await self?.handleCancelledBackoff(key: key)
                            return
                        }
                    }
                    guard !Task.isCancelled, let self else { return }
                    await self.requeueAfterBackoff(nextJob, key: key)
                }
                scheduledRetryTasks.withLock { $0[key] = timerTask }

                activeWorkers = max(0, activeWorkers - 1)
                pumpQueue()
                return
            }

            current.status = .failed
            current.errorMessage = error.localizedDescription
            current.updatedAt = Date()
            current = (try? await store.updateSegment(current, sessionId: job.sessionId)) ?? current
            await notifyUpdate(sessionId: job.sessionId, segment: current)

            finishWorkerSlot(releasingKey: key)
        }
    }

    private func requeueAfterBackoff(_ job: Job, key: String) {
        scheduledRetryTasks.withLock { _ = $0.removeValue(forKey: key) }
        guard inFlightJobKeys.contains(key) else {
            resumeIdleWaitersIfIdle()
            return
        }
        pendingJobs.append(job)
        pumpQueue()
    }

    private func handleCancelledBackoff(key: String) {
        scheduledRetryTasks.withLock { _ = $0.removeValue(forKey: key) }
        inFlightJobKeys.remove(key)
        resumeIdleWaitersIfIdle()
    }

    private func finishWorkerSlot(releasingKey key: String) {
        inFlightJobKeys.remove(key)
        activeWorkers = max(0, activeWorkers - 1)
        pumpQueue()
        resumeIdleWaitersIfIdle()
    }

    private func resumeIdleWaitersIfIdle() {
        if isIdle {
            let waiters = idleContinuations
            idleContinuations.removeAll()
            for cont in waiters {
                cont.resume()
            }
        }
    }

    private func isEchoGuardActive() -> Bool {
        EchoGuard.shouldApplyEchoSuppression(mode: echoGuardMode, route: routeDetector())
    }

    private func applyEchoGuardIfNeeded(
        segment: TranscriptSegment,
        sessionId: String
    ) async -> TranscriptSegment {
        guard segment.speaker == .me, isEchoGuardActive() else {
            return segment
        }
        let recent = await recentCompletedSegments(for: sessionId)
        let remoteSegments = recent.filter { $0.speaker == .remote && $0.status == .done }
        var updated = segment
        if echoGuard.isEchoOfRemote(candidate: segment, remoteSegments: remoteSegments) {
            updated.echoSuppressed = true
        }
        return updated
    }

    private func retroactivelySuppressEchoes(
        forRemoteSegment remoteSeg: TranscriptSegment,
        sessionId: String
    ) async {
        guard isEchoGuardActive() else { return }
        var recent = await recentCompletedSegments(for: sessionId)
        if !recent.contains(where: { $0.chunkId == remoteSeg.chunkId }) {
            Self.upsertSegment(remoteSeg, into: &recent)
        }

        let allRemote = recent.filter { $0.speaker == .remote && $0.status == .done }
        let candidates = recent.filter { seg in
            seg.speaker == .me
                && seg.status == .done
                && !seg.echoSuppressed
                && echoGuard.timeWindowsOverlap(
                    startA: seg.startOffsetSec,
                    endA: seg.endOffsetSec,
                    startB: remoteSeg.startOffsetSec,
                    endB: remoteSeg.endOffsetSec
                )
        }

        for var meSeg in candidates {
            if echoGuard.isEchoOfRemote(candidate: meSeg, remoteSegments: allRemote) {
                meSeg.echoSuppressed = true
                meSeg.updatedAt = Date()
                let persistedMe = (try? await store.updateSegment(meSeg, sessionId: sessionId)) ?? meSeg
                recordCompletedSegment(persistedMe, sessionId: sessionId)
                await notifyUpdate(sessionId: sessionId, segment: persistedMe)
            }
        }
    }

    private func recentCompletedSegments(for sessionId: String) async -> [TranscriptSegment] {
        if var existing = recentCompletedBySession[sessionId], existing.warmedFromStore {
            existing.lastAccessAt = Date()
            recentCompletedBySession[sessionId] = existing
            return existing.segments
        }

        let loadedDone: [TranscriptSegment]
        if let loaded = try? await store.loadSession(sessionId: sessionId) {
            loadedDone = loaded.segments.filter { $0.status == .done }
        } else {
            loadedDone = []
        }

        var mergedByChunkId: [String: TranscriptSegment] = [:]
        mergedByChunkId.reserveCapacity(loadedDone.count + maxCachedSegmentsPerSession)
        for seg in loadedDone {
            mergedByChunkId[seg.chunkId] = seg
        }
        if let concurrent = recentCompletedBySession[sessionId] {
            for seg in concurrent.segments {
                if let existing = mergedByChunkId[seg.chunkId] {
                    if seg.updatedAt >= existing.updatedAt || (seg.echoSuppressed && !existing.echoSuppressed) {
                        mergedByChunkId[seg.chunkId] = seg
                    }
                } else {
                    mergedByChunkId[seg.chunkId] = seg
                }
            }
        }

        var sorted = mergedByChunkId.values.sorted(by: Self.segmentComesBefore)
        if sorted.count > maxCachedSegmentsPerSession {
            sorted.removeFirst(sorted.count - maxCachedSegmentsPerSession)
        }

        recentCompletedBySession[sessionId] = RecentCompletedSessionCache(
            segments: sorted,
            warmedFromStore: true,
            lastAccessAt: Date()
        )
        evictOverflowSessionCaches(keeping: sessionId)
        return sorted
    }

    private func recordCompletedSegment(_ segment: TranscriptSegment, sessionId: String) {
        guard segment.status == .done else { return }
        var cache = recentCompletedBySession[sessionId] ?? RecentCompletedSessionCache(
            segments: [],
            warmedFromStore: false,
            lastAccessAt: Date()
        )
        Self.upsertSegment(segment, into: &cache.segments)
        if cache.segments.count > maxCachedSegmentsPerSession {
            cache.segments.removeFirst(cache.segments.count - maxCachedSegmentsPerSession)
        }
        cache.lastAccessAt = Date()
        recentCompletedBySession[sessionId] = cache
        evictOverflowSessionCaches(keeping: sessionId)
    }

    private func removeCachedSegment(chunkId: String, sessionId: String) {
        guard var cache = recentCompletedBySession[sessionId] else { return }
        cache.segments.removeAll { $0.chunkId == chunkId }
        cache.lastAccessAt = Date()
        recentCompletedBySession[sessionId] = cache
    }

    private func evictOverflowSessionCaches(keeping protectedSessionId: String) {
        while recentCompletedBySession.count > maxCachedSessions {
            guard let victim = recentCompletedBySession
                .filter({ $0.key != protectedSessionId })
                .min(by: { $0.value.lastAccessAt < $1.value.lastAccessAt }) else {
                break
            }
            recentCompletedBySession.removeValue(forKey: victim.key)
        }
    }

    private static func segmentComesBefore(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
            return lhs.startOffsetSec < rhs.startOffsetSec
        }
        if lhs.sequence != rhs.sequence {
            return lhs.sequence < rhs.sequence
        }
        return lhs.chunkId < rhs.chunkId
    }

    private static func upsertSegment(_ segment: TranscriptSegment, into segments: inout [TranscriptSegment]) {
        if let idx = segments.lastIndex(where: { $0.chunkId == segment.chunkId }) {
            let old = segments[idx]
            if abs(old.startOffsetSec - segment.startOffsetSec) <= 0.000_001 && old.sequence == segment.sequence {
                segments[idx] = segment
                return
            }
            segments.remove(at: idx)
        }
        if segments.isEmpty || segmentComesBefore(segments[segments.count - 1], segment) {
            segments.append(segment)
            return
        }
        var insertAt = segments.count
        while insertAt > 0 && segmentComesBefore(segment, segments[insertAt - 1]) {
            insertAt -= 1
        }
        segments.insert(segment, at: insertAt)
    }

    private func jobKey(sessionId: String, chunkId: String) -> String {
        "\(sessionId)::\(chunkId)"
    }

    private func notifyUpdate(sessionId: String, segment: TranscriptSegment) async {
        if let onSegmentUpdated {
            await onSegmentUpdated(sessionId, segment)
        }
    }
}
