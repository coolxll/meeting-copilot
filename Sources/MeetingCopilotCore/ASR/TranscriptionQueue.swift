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
        let recordingMode: RecordingMode
        var attemptIndex: Int = 0
    }

    private let store: SessionStore
    private var transcriber: any ASRTranscribing
    private let maxConcurrent: Int
    private let retryDelays: [TimeInterval]
    private let echoGuard: EchoGuard
    private var echoGuardMode: EchoGuardMode
    private let routeDetector: RouteDetector
    private var onlineDiarizationEnabled: Bool
    private var recordingMode: RecordingMode
    private var localOnly: Bool
    private var glossaryReplacer: ASRGlossaryReplacer = .empty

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
        routeDetector: @escaping RouteDetector = { EchoGuard.detectDefaultOutputRoute() },
        onlineDiarizationEnabled: Bool = false,
        recordingMode: RecordingMode = .micOnly,
        localOnly: Bool = false
    ) {
        self.store = store
        self.transcriber = transcriber
        self.maxConcurrent = max(1, maxConcurrent)
        self.retryDelays = retryDelays
        self.echoGuard = echoGuard
        self.echoGuardMode = echoGuardMode
        self.routeDetector = routeDetector
        self.onlineDiarizationEnabled = onlineDiarizationEnabled
        self.recordingMode = recordingMode
        self.localOnly = localOnly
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

    public func updateOnlineDiarization(enabled: Bool, recordingMode: RecordingMode) {
        self.onlineDiarizationEnabled = enabled
        self.recordingMode = recordingMode
    }

    public func updateOnlineDiarizationEnabled(_ enabled: Bool) {
        self.onlineDiarizationEnabled = enabled
    }

    public func updateRecordingMode(_ mode: RecordingMode) {
        self.recordingMode = mode
    }

    public func updateLocalOnly(_ localOnly: Bool) {
        self.localOnly = localOnly
    }

    public func updateDomainGlossary(_ glossary: String) {
        self.glossaryReplacer = ASRGlossaryReplacer(glossary: glossary)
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

        let job = Job(
            sessionId: sessionId,
            segment: persistedInitial,
            fileURL: chunk.fileURL,
            provider: provider,
            recordingMode: self.recordingMode,
            attemptIndex: 0
        )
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
            enqueueJobInternal(Job(
                sessionId: sessionId,
                segment: persisted,
                fileURL: candidate.fileURL,
                provider: provider,
                recordingMode: loaded.metadata.audioMode,
                attemptIndex: 0
            ))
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
        let targetChunkId = Self.baseChunkId(from: chunkId)
        guard var seg = loaded.segments.first(where: { $0.chunkId == targetChunkId })
            ?? loaded.segments.first(where: { $0.chunkId == chunkId }) else { return }
        let fileURL = loaded.directoryURL.appendingPathComponent(seg.audioFile)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ASRClientError.missingAudioFile(fileURL.path)
        }
        seg.status = .pending
        seg.errorMessage = nil
        seg.updatedAt = Date()
        removeCachedSegment(chunkId: seg.chunkId, sessionId: sessionId)
        let persisted = try await store.updateSegment(seg, sessionId: sessionId)
        await notifyUpdate(sessionId: sessionId, segment: persisted)
        enqueued = true
        enqueueJobInternal(Job(
            sessionId: sessionId,
            segment: persisted,
            fileURL: fileURL,
            provider: provider,
            recordingMode: loaded.metadata.audioMode,
            attemptIndex: 0
        ))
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
            let shouldDiarize: Bool
            if self.onlineDiarizationEnabled {
                switch job.recordingMode {
                case .dual:
                    shouldDiarize = (current.speaker == .remote)
                case .micOnly:
                    shouldDiarize = (current.speaker == .me)
                }
            } else {
                shouldDiarize = false
            }

            let result = try await activeTranscriber.transcribe(
                fileURL: job.fileURL,
                provider: job.provider,
                diarize: shouldDiarize,
                sessionId: shouldDiarize ? job.sessionId : nil,
                track: shouldDiarize ? current.speaker : nil,
                localOnly: self.localOnly
            )

            let baseId = Self.baseChunkId(from: current.chunkId)
            switch result {
            case .skippedEmpty:
                await suppressStaleSubSegments(baseChunkId: baseId, keepCount: 1, sessionId: job.sessionId)
                current.status = .skippedEmpty
                current.text = ""
                current.errorMessage = nil
                current.updatedAt = Date()
                let persistedFinal = (try? await store.updateSegment(current, sessionId: job.sessionId)) ?? current
                await notifyUpdate(sessionId: job.sessionId, segment: persistedFinal)

            case .text(let text, let usedProvider):
                await suppressStaleSubSegments(baseChunkId: baseId, keepCount: 1, sessionId: job.sessionId)
                guard let sanitizedText = ASRTranscriptFilter.sanitize(text) else {
                    current.status = .skippedEmpty
                    current.text = ""
                    current.errorMessage = nil
                    current.updatedAt = Date()
                    let persistedFinal = (try? await store.updateSegment(current, sessionId: job.sessionId)) ?? current
                    await notifyUpdate(sessionId: job.sessionId, segment: persistedFinal)
                    break
                }
                current.status = .done
                current.text = glossaryReplacer.apply(to: sanitizedText)
                current.provider = usedProvider ?? job.provider
                current.errorMessage = nil
                current.updatedAt = Date()
                let finalSegment = await applyEchoGuardIfNeeded(segment: current, sessionId: job.sessionId)
                let persistedFinal = (try? await store.updateSegment(finalSegment, sessionId: job.sessionId)) ?? finalSegment
                if persistedFinal.status == .done {
                    recordCompletedSegment(persistedFinal, sessionId: job.sessionId)
                }
                await notifyUpdate(sessionId: job.sessionId, segment: persistedFinal)
                if persistedFinal.status == .done && persistedFinal.speaker == .remote {
                    await retroactivelySuppressEchoes(forRemoteSegment: persistedFinal, sessionId: job.sessionId)
                }

            case .diarized(let rawSubs, let usedProvider):
                let validSubs = rawSubs.filter { !ASRTranscriptFilter.isNoise($0.text) }
                if validSubs.isEmpty {
                    await suppressStaleSubSegments(baseChunkId: baseId, keepCount: 1, sessionId: job.sessionId)
                    current.status = .skippedEmpty
                    current.text = ""
                    current.errorMessage = nil
                    current.updatedAt = Date()
                    let persistedFinal = (try? await store.updateSegment(current, sessionId: job.sessionId)) ?? current
                    await notifyUpdate(sessionId: job.sessionId, segment: persistedFinal)
                } else if validSubs.count == 1 {
                    let sub = validSubs[0]
                    await suppressStaleSubSegments(baseChunkId: baseId, keepCount: 1, sessionId: job.sessionId)
                    current.status = .done
                    current.text = glossaryReplacer.apply(to: sub.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    current.provider = usedProvider ?? job.provider
                    current.applyDiarizedSpeakerLabel(
                        TranscriptSegment.formatDiarizedSpeakerLabel(
                            rawSpeakerId: sub.speakerId,
                            speakerName: sub.speakerName,
                            track: current.speaker,
                            recordingMode: job.recordingMode
                        )
                    )
                    current.errorMessage = nil
                    current.updatedAt = Date()
                    let finalSegment = await applyEchoGuardIfNeeded(segment: current, sessionId: job.sessionId)
                    let persistedFinal = (try? await store.updateSegment(finalSegment, sessionId: job.sessionId)) ?? finalSegment
                    if persistedFinal.status == .done {
                        recordCompletedSegment(persistedFinal, sessionId: job.sessionId)
                    }
                    await notifyUpdate(sessionId: job.sessionId, segment: persistedFinal)
                    if persistedFinal.status == .done && persistedFinal.speaker == .remote {
                        await retroactivelySuppressEchoes(forRemoteSegment: persistedFinal, sessionId: job.sessionId)
                    }
                } else {
                    await suppressStaleSubSegments(baseChunkId: baseId, keepCount: validSubs.count, sessionId: job.sessionId)
                    let origStart = current.startOffsetSec
                    let now = Date()
                    let resolvedProvider = usedProvider ?? job.provider

                    for (idx, sub) in validSubs.enumerated() {
                        let subChunkId = (idx == 0) ? baseId : String(format: "%@#%02d", baseId, idx + 1)
                        let subStart = origStart + sub.startOffsetSec
                        let subEnd: Double
                        if sub.endOffsetSec > 0 || sub.startOffsetSec > 0 {
                            subEnd = max(subStart, origStart + sub.endOffsetSec)
                        } else {
                            subEnd = max(subStart, current.endOffsetSec)
                        }
                        let label = TranscriptSegment.formatDiarizedSpeakerLabel(
                            rawSpeakerId: sub.speakerId,
                            speakerName: sub.speakerName,
                            track: current.speaker,
                            recordingMode: job.recordingMode
                        )
                        let expanded = TranscriptSegment(
                            chunkId: subChunkId,
                            sequence: current.sequence,
                            speaker: current.speaker,
                            startOffsetSec: subStart,
                            endOffsetSec: subEnd,
                            audioFile: current.audioFile,
                            status: .done,
                            text: glossaryReplacer.apply(to: sub.text.trimmingCharacters(in: .whitespacesAndNewlines)),
                            provider: resolvedProvider,
                            attempts: current.attempts,
                            echoSuppressed: false,
                            errorMessage: nil,
                            updatedAt: now,
                            speakerLabel: label
                        )
                        let checked = await applyEchoGuardIfNeeded(segment: expanded, sessionId: job.sessionId)
                        let persisted = (try? await store.updateSegment(checked, sessionId: job.sessionId)) ?? checked
                        if persisted.status == .done {
                            recordCompletedSegment(persisted, sessionId: job.sessionId)
                        }
                        await notifyUpdate(sessionId: job.sessionId, segment: persisted)
                        if persisted.status == .done && persisted.speaker == .remote {
                            await retroactivelySuppressEchoes(forRemoteSegment: persisted, sessionId: job.sessionId)
                        }
                    }
                }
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

    private static func baseChunkId(from chunkId: String) -> String {
        if let hashIdx = chunkId.firstIndex(of: "#") {
            return String(chunkId[..<hashIdx])
        }
        return chunkId
    }

    private func suppressStaleSubSegments(baseChunkId: String, keepCount: Int, sessionId: String) async {
        guard let loaded = try? await store.loadSession(sessionId: sessionId) else { return }
        let prefix = "\(baseChunkId)#"
        let validSiblingIds: Set<String>
        if keepCount > 1 {
            validSiblingIds = Set((2...keepCount).map { String(format: "%@#%02d", baseChunkId, $0) })
        } else {
            validSiblingIds = []
        }

        let stale = loaded.segments.filter { seg in
            seg.chunkId.hasPrefix(prefix)
                && !validSiblingIds.contains(seg.chunkId)
                && seg.status != .skippedEmpty
        }
        for var seg in stale {
            seg.status = .skippedEmpty
            seg.text = ""
            seg.errorMessage = nil
            seg.updatedAt = Date()
            removeCachedSegment(chunkId: seg.chunkId, sessionId: sessionId)
            let persisted = (try? await store.updateSegment(seg, sessionId: sessionId)) ?? seg
            await notifyUpdate(sessionId: sessionId, segment: persisted)
        }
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
