import Foundation

public actor TingwuStreamingSession {
    public typealias DraftUpdateHandler = @Sendable (LiveDraftCaption) async -> Void
    public typealias FinalSegmentHandler = @Sendable (String, TranscriptSegment) async -> Void
    public typealias StreamErrorHandler = @Sendable (SpeakerTrack, Error) async -> Void
    public typealias TicketLifecycleWarningHandler = @Sendable (String) async -> Void
    public typealias SleepHandler = @Sendable (UInt64) async -> Void
    public typealias ClientFactory = @Sendable () -> TingwuRealtimeClient
    public typealias RouteDetector = @Sendable () -> AudioOutputRouteKind
    public typealias DroppedDurationProvider = @Sendable (SpeakerTrack) async -> Double

    public static let defaultMaxQueuedPCMBatches: Int = 64
    public static let defaultMaxDroppedPCMBatches: Int = 32
    public static let defaultStallWatchdogSeconds: TimeInterval = 45.0
    public static let defaultStallWatchdogMinSpeechRMS: Float = 0.012
    public static let defaultStallWatchdogMinSpeechDurationSeconds: TimeInterval = 3.0
    private static let finishRetryDelaysNs: [UInt64] = [600_000_000, 1_200_000_000]
    private static let deleteRetryDelaysNs: [UInt64] = [1_500_000_000, 3_000_000_000, 5_000_000_000]

    private struct TrackGenerationKey: Hashable {
        let track: SpeakerTrack
        let generation: UInt64
    }

    private struct TimelineAnchorPoint: Sendable {
        let streamSec: Double
        let sessionSec: Double
    }

    private struct QueuedPCMItem: Sendable {
        let samples: [Float]
        let sessionStartOffsetSec: Double
        let durationSec: Double
        let enqueuedAudioStartSec: Double
        let externalDroppedAtEnqueueSec: Double
    }

    private struct GenerationTimelineAnchor {
        var baseOffsetSec: Double
        var isAnchoredToFirstPCM: Bool
        var providerDroppedBaselineSec: Double
        var transmittedStreamSec: Double
        var enqueuedAudioSec: Double
        var anchors: [TimelineAnchorPoint]
    }

    private struct TrackStreamState {
        let track: SpeakerTrack
        var generation: UInt64
        var client: TingwuRealtimeClient
        var ticket: TingwuSessionTicket?
        var startedAtUptime: TimeInterval
        var streamBaseOffsetSec: Double
        var latestBatchEndOffsetSec: Double
        var hasAnchoredFirstPCM: Bool
        var sentSamples: Int64
        var isRollingOver: Bool
        var rolloverRetryAfterUptime: TimeInterval
        var sendContinuation: AsyncStream<QueuedPCMItem>.Continuation
        var sendTask: Task<Void, Never>
        var droppedPCMBatches: Int
        var hasReportedError: Bool
        var firstUnansweredPCMAt: Date?
        var unansweredSpeechDurationSec: Double
        var realtimeParagraphs: [TingwuRealtimeParagraph]
    }

    private let store: SessionStore
    private let ticketProvider: (any TingwuTicketProviding)?
    private let clientFactory: ClientFactory
    private let echoGuard: EchoGuard
    private let routeDetector: RouteDetector
    private let maxQueuedPCMBatches: Int
    private let maxDroppedPCMBatches: Int
    private let stallWatchdogSeconds: TimeInterval
    private let stallWatchdogMinSpeechRMS: Float
    private let stallWatchdogMinSpeechDurationSeconds: TimeInterval
    private let droppedDurationProvider: DroppedDurationProvider?
    private let sleep: SleepHandler

    private var isRunning: Bool = false
    private var isStopping: Bool = false
    private var sessionId: String = ""
    private var sessionTitle: String = ""
    private var recordingMode: RecordingMode = .dual
    private var backendKind: RealtimeASRBackendKind = .tingwuQianwen
    private var echoGuardMode: EchoGuardMode = .auto
    private var glossaryReplacer: ASRGlossaryReplacer = .empty
    private var rolloverSeconds: TimeInterval = 10_200
    private var autoCleanupCloudRecords: Bool = false
    private var nextSequence: Int = 1

    private var tracks: [SpeakerTrack: TrackStreamState] = [:]
    private var trackBaseOffsetSec: [SpeakerTrack: Double] = [:]
    private var cumulativeDroppedDurationSec: [SpeakerTrack: Double] = [:]
    private var generationAnchors: [TrackGenerationKey: GenerationTimelineAnchor] = [:]
    private var drainingRealtimeParagraphs: [TrackGenerationKey: [TingwuRealtimeParagraph]] = [:]
    private var lastFinalEndOffsetByTrack: [SpeakerTrack: Double] = [:]
    private var rolloverTasks: [SpeakerTrack: Task<Void, Never>] = [:]
    private var drainingOldTasks: [Task<Void, Never>] = []
    private var pendingCloudCleanupTasks: [Task<Void, Never>] = []
    private var recentRemoteSegments: [TranscriptSegment] = []
    private var recentMeSegments: [TranscriptSegment] = []

    private var completedRollovers: Int = 0
    private var onDraftUpdate: DraftUpdateHandler?
    private var onFinalSegment: FinalSegmentHandler?
    private var onStreamError: StreamErrorHandler?
    private var onTicketLifecycleWarning: TicketLifecycleWarningHandler?

    public init(
        store: SessionStore,
        ticketProvider: (any TingwuTicketProviding)? = nil,
        clientFactory: @escaping ClientFactory = { TingwuRealtimeClient() },
        echoGuard: EchoGuard = EchoGuard(),
        routeDetector: @escaping RouteDetector = { EchoGuard.detectDefaultOutputRoute() },
        maxQueuedPCMBatches: Int = TingwuStreamingSession.defaultMaxQueuedPCMBatches,
        maxDroppedPCMBatches: Int = TingwuStreamingSession.defaultMaxDroppedPCMBatches,
        stallWatchdogSeconds: TimeInterval = TingwuStreamingSession.defaultStallWatchdogSeconds,
        stallWatchdogMinSpeechRMS: Float = TingwuStreamingSession.defaultStallWatchdogMinSpeechRMS,
        stallWatchdogMinSpeechDurationSeconds: TimeInterval = TingwuStreamingSession.defaultStallWatchdogMinSpeechDurationSeconds,
        droppedDurationProvider: DroppedDurationProvider? = nil,
        sleep: @escaping SleepHandler = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.store = store
        self.ticketProvider = ticketProvider
        self.clientFactory = clientFactory
        self.echoGuard = echoGuard
        self.routeDetector = routeDetector
        self.maxQueuedPCMBatches = max(1, maxQueuedPCMBatches)
        self.maxDroppedPCMBatches = max(1, maxDroppedPCMBatches)
        self.stallWatchdogSeconds = max(0, stallWatchdogSeconds)
        self.stallWatchdogMinSpeechRMS = max(0, stallWatchdogMinSpeechRMS)
        self.stallWatchdogMinSpeechDurationSeconds = max(0, stallWatchdogMinSpeechDurationSeconds)
        self.droppedDurationProvider = droppedDurationProvider
        self.sleep = sleep
    }

    deinit {
        for state in tracks.values {
            state.sendTask.cancel()
            state.sendContinuation.finish()
        }
        for task in rolloverTasks.values {
            task.cancel()
        }
        for task in drainingOldTasks {
            task.cancel()
        }
    }

    public var running: Bool { isRunning }
    public var activeTrackCount: Int { tracks.count }
    public var rolloverCount: Int { completedRollovers }

    public func activeTicket(for track: SpeakerTrack) -> TingwuSessionTicket? {
        tracks[track]?.ticket
    }

    /// Returns the latest persisted `SentenceEnd` end-offset watermark per track (retained after `stop()`
    /// until the next `start(...)` so callers can backfill missed tail chunks from `chunks_manifest.jsonl`).
    public func lastFinalEndOffsets() -> [SpeakerTrack: Double] {
        lastFinalEndOffsetByTrack
    }

    /// Returns per-track timeline base offsets anchored on each track's first arriving PCM batch
    /// (and updated seamlessly upon silent rollover).
    public func trackBaseOffsets() -> [SpeakerTrack: Double] {
        trackBaseOffsetSec
    }

    /// Returns cumulative audio duration (seconds) dropped inside the session's bounded send queue per track.
    public func cumulativeDroppedDurations() -> [SpeakerTrack: Double] {
        cumulativeDroppedDurationSec
    }

    public func updateEchoGuardMode(_ mode: EchoGuardMode) {
        self.echoGuardMode = mode
    }

    public func updateDomainGlossary(_ glossary: String) {
        self.glossaryReplacer = ASRGlossaryReplacer(glossary: glossary)
    }

    public func waitForPendingCloudCleanups() async {
        let tasks = pendingCloudCleanupTasks
        pendingCloudCleanupTasks.removeAll()
        for task in tasks {
            await task.value
        }
    }

    // MARK: - Start / Stop

    public func start(
        sessionId: String,
        recordingMode: RecordingMode,
        title: String,
        backendKind: RealtimeASRBackendKind = .tingwuQianwen,
        officialJoinURL: String = "",
        initialOffsetSec: Double = 0.0,
        startingSequence: Int = 1,
        echoGuardMode: EchoGuardMode = .auto,
        rolloverSeconds: TimeInterval = 10_200,
        handshakeTimeoutSeconds: TimeInterval = 12.0,
        autoCleanupCloudRecords: Bool = false,
        onDraftUpdate: DraftUpdateHandler? = nil,
        onFinalSegment: FinalSegmentHandler? = nil,
        onStreamError: StreamErrorHandler? = nil,
        onTicketLifecycleWarning: TicketLifecycleWarningHandler? = nil
    ) async throws {
        await stop()

        let requiredTracks: [SpeakerTrack] = (recordingMode == .dual) ? [.remote, .me] : [.me]
        let safeOffset = max(0.0, initialOffsetSec)

        // Resolve tickets or official join URLs before opening WebSocket connections.
        var assignedTickets: [SpeakerTrack: TingwuSessionTicket] = [:]
        var assignedJoinURLs: [SpeakerTrack: URL] = [:]

        switch backendKind {
        case .tingwuQianwen:
            guard let ticketProvider else {
                throw QianwenRecordError.bridgeNotConnected
            }
            let tickets = try await ticketProvider.mintTickets(count: requiredTracks.count, title: title)
            guard tickets.count >= requiredTracks.count else {
                throw QianwenRecordError.invalidResponse("期望 \(requiredTracks.count) 张票据，实际返回 \(tickets.count) 张")
            }
            for (idx, track) in requiredTracks.enumerated() {
                let ticket = tickets[idx]
                guard let url = URL(string: ticket.meetingJoinUrl),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "ws" || scheme == "wss" else {
                    await cleanupUnusedTickets(Array(tickets), provider: ticketProvider)
                    throw TingwuRealtimeError.invalidJoinURL(ticket.meetingJoinUrl)
                }
                assignedTickets[track] = ticket
                assignedJoinURLs[track] = url
            }

        case .tingwuOpenAPI:
            let rawURLs = officialJoinURL
                .components(separatedBy: CharacterSet(charactersIn: ",\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard let primaryRaw = rawURLs.first,
                  let primaryURL = URL(string: primaryRaw),
                  let primaryScheme = primaryURL.scheme?.lowercased(),
                  primaryScheme == "ws" || primaryScheme == "wss" else {
                throw QianwenRecordError.officialJoinURLMissing
            }
            if recordingMode == .dual && (rawURLs.count < 2 || Set(rawURLs).count < 2) {
                throw TingwuRealtimeError.protocolError(
                    "官方听悟 OpenAPI 双轨模式需提供两条独立 MeetingJoinUrl（以逗号或换行分隔），或切换为「纯麦克风单轨」"
                )
            }
            for (idx, track) in requiredTracks.enumerated() {
                let candidateRaw = idx < rawURLs.count ? rawURLs[idx] : primaryRaw
                guard let url = URL(string: candidateRaw),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "ws" || scheme == "wss" else {
                    throw TingwuRealtimeError.invalidJoinURL(candidateRaw)
                }
                assignedJoinURLs[track] = url
            }

        case .asrHub:
            throw QianwenRecordError.invalidResponse("asr_hub 模式不应启动 TingwuStreamingSession")
        }

        // Seed existing session sequence, remote segments & non-suppressed me segments for monotonic ordering and EchoGuard continuity.
        let existingLoaded = try? await store.loadSession(sessionId: sessionId)
        let existingMaxSeq = existingLoaded?.segments.map(\.sequence).max() ?? 0
        self.nextSequence = max(1, startingSequence, existingMaxSeq + 1)
        self.recentRemoteSegments = Array(
            (existingLoaded?.segments ?? [])
                .filter { $0.speaker == .remote && $0.isVisibleInTranscript }
                .suffix(200)
        )
        self.recentMeSegments = Array(
            (existingLoaded?.segments ?? [])
                .filter { $0.speaker == .me && !$0.echoSuppressed && $0.isVisibleInTranscript }
                .suffix(60)
        )

        self.sessionId = sessionId
        self.sessionTitle = title
        self.recordingMode = recordingMode
        self.backendKind = backendKind
        self.echoGuardMode = echoGuardMode
        self.rolloverSeconds = max(0, rolloverSeconds)
        self.autoCleanupCloudRecords = autoCleanupCloudRecords
        self.completedRollovers = 0
        self.onDraftUpdate = onDraftUpdate
        self.onFinalSegment = onFinalSegment
        self.onStreamError = onStreamError
        self.onTicketLifecycleWarning = onTicketLifecycleWarning
        self.trackBaseOffsetSec.removeAll()
        self.cumulativeDroppedDurationSec.removeAll()
        self.generationAnchors.removeAll()
        self.drainingRealtimeParagraphs.removeAll()
        self.lastFinalEndOffsetByTrack.removeAll()
        self.isStopping = false
        self.isRunning = true

        // Open 1 (micOnly) or 2 (dual) TingwuRealtimeClient connections concurrently using a non-throwing
        // task group so ANY already-connected client is cleanly aborted if a sibling track fails.
        let factory = self.clientFactory
        let nowUptime = ProcessInfo.processInfo.systemUptime

        for track in requiredTracks {
            let initialProviderDropped = await queryDroppedDuration(for: track)
            generationAnchors[TrackGenerationKey(track: track, generation: 1)] = GenerationTimelineAnchor(
                baseOffsetSec: safeOffset,
                isAnchoredToFirstPCM: false,
                providerDroppedBaselineSec: initialProviderDropped,
                transmittedStreamSec: 0.0,
                enqueuedAudioSec: 0.0,
                anchors: []
            )
        }

        let startupResults: [(SpeakerTrack, TingwuRealtimeClient, Result<Void, Error>)] = await withTaskGroup(
            of: (SpeakerTrack, TingwuRealtimeClient, Result<Void, Error>).self
        ) { group in
            for track in requiredTracks {
                guard let joinURL = assignedJoinURLs[track] else { continue }
                let client = factory()
                group.addTask { [weak self] in
                    do {
                        try await client.connectAndStart(
                            joinURL: joinURL,
                            timeoutSeconds: handshakeTimeoutSeconds,
                            onEvent: { [weak self] event in
                                guard let self else { return }
                                await self.handleEvent(track: track, generation: 1, event: event)
                            }
                        )
                        return (track, client, .success(()))
                    } catch {
                        return (track, client, .failure(error))
                    }
                }
            }

            var collected: [(SpeakerTrack, TingwuRealtimeClient, Result<Void, Error>)] = []
            var sawFailure = false
            for await item in group {
                collected.append(item)
                if case .failure = item.2, !sawFailure {
                    sawFailure = true
                    group.cancelAll()
                }
            }
            return collected
        }

        var rootFailure: Error?
        var fallbackFailure: Error?
        for (_, _, outcome) in startupResults {
            if case .failure(let err) = outcome {
                if fallbackFailure == nil {
                    fallbackFailure = err
                }
                if rootFailure == nil && !(err is CancellationError) {
                    rootFailure = err
                }
            }
        }

        if let startupError = rootFailure ?? fallbackFailure {
            self.isRunning = false
            await withTaskGroup(of: Void.self) { cleanupGroup in
                for (_, client, _) in startupResults {
                    cleanupGroup.addTask {
                        await client.abort()
                    }
                }
            }
            if let provider = ticketProvider, !assignedTickets.isEmpty {
                await cleanupUnusedTickets(Array(assignedTickets.values), provider: provider)
            }
            self.trackBaseOffsetSec.removeAll()
            self.cumulativeDroppedDurationSec.removeAll()
            self.generationAnchors.removeAll()
            self.lastFinalEndOffsetByTrack.removeAll()
            throw startupError
        }

        for (track, client, _) in startupResults {
            let (sendCont, sendTask) = makeSendPipeline(track: track, generation: 1, client: client)
            tracks[track] = TrackStreamState(
                track: track,
                generation: 1,
                client: client,
                ticket: assignedTickets[track],
                startedAtUptime: nowUptime,
                streamBaseOffsetSec: safeOffset,
                latestBatchEndOffsetSec: safeOffset,
                hasAnchoredFirstPCM: false,
                sentSamples: 0,
                isRollingOver: false,
                rolloverRetryAfterUptime: 0,
                sendContinuation: sendCont,
                sendTask: sendTask,
                droppedPCMBatches: 0,
                hasReportedError: false,
                firstUnansweredPCMAt: nil,
                unansweredSpeechDurationSec: 0.0,
                realtimeParagraphs: []
            )
        }
    }

    /// Enqueues 16 kHz Mono Float32 PCM samples onto the track's independent bounded send queue without blocking
    /// on network WebSocket I/O, anchors each track's timeline base offset on its first arriving PCM batch,
    /// triggers backpressure circuit-breaker on sustained overflow, and initiates 2h50m silent rollover when due.
    public func ingestPCM(track: SpeakerTrack, samples: [Float], batchEndOffsetSec: Double) async {
        guard isRunning, !isStopping, !samples.isEmpty else { return }

        let externalDroppedAtEnqueue: Double
        if droppedDurationProvider != nil {
            externalDroppedAtEnqueue = await queryDroppedDuration(for: track)
            guard isRunning, !isStopping else { return }
        } else {
            externalDroppedAtEnqueue = 0.0
        }

        guard var state = tracks[track], !state.hasReportedError else { return }

        let generation = state.generation
        let genKey = TrackGenerationKey(track: track, generation: generation)
        let batchDurationSec = Double(samples.count) / 16_000.0
        let rawSessionStart = max(0.0, batchEndOffsetSec - batchDurationSec)

        // Anchor each track's timeline to its first arriving PCM batch so dual-track Tingwu timestamps
        // (relative to WS start) remain aligned even when tracks start producing audio at different offsets.
        if !state.hasAnchoredFirstPCM {
            let existingAnchor = generationAnchors[genKey]
            let anchoredOffset: Double
            if generation > 1 {
                let baselineExtDrop = existingAnchor?.providerDroppedBaselineSec ?? 0.0
                let extDropSinceRollover = max(0.0, externalDroppedAtEnqueue - baselineExtDrop)
                anchoredOffset = max(state.streamBaseOffsetSec + extDropSinceRollover, rawSessionStart)
            } else {
                anchoredOffset = rawSessionStart
            }
            state.hasAnchoredFirstPCM = true
            state.streamBaseOffsetSec = anchoredOffset
            trackBaseOffsetSec[track] = anchoredOffset
            if var anchor = existingAnchor {
                anchor.baseOffsetSec = anchoredOffset
                anchor.isAnchoredToFirstPCM = true
                if generation > 1 {
                    anchor.providerDroppedBaselineSec = max(anchor.providerDroppedBaselineSec, externalDroppedAtEnqueue)
                } else {
                    anchor.providerDroppedBaselineSec = externalDroppedAtEnqueue
                }
                generationAnchors[genKey] = anchor
            } else {
                generationAnchors[genKey] = GenerationTimelineAnchor(
                    baseOffsetSec: anchoredOffset,
                    isAnchoredToFirstPCM: true,
                    providerDroppedBaselineSec: externalDroppedAtEnqueue,
                    transmittedStreamSec: 0.0,
                    enqueuedAudioSec: 0.0,
                    anchors: []
                )
            }
        }

        let itemSessionStart = (generation > 1)
            ? max(state.streamBaseOffsetSec, rawSessionStart)
            : rawSessionStart
        let enqueuedAudioStartSec = generationAnchors[genKey]?.enqueuedAudioSec ?? 0.0
        let item = QueuedPCMItem(
            samples: samples,
            sessionStartOffsetSec: itemSessionStart,
            durationSec: batchDurationSec,
            enqueuedAudioStartSec: enqueuedAudioStartSec,
            externalDroppedAtEnqueueSec: externalDroppedAtEnqueue
        )

        state.latestBatchEndOffsetSec = max(state.latestBatchEndOffsetSec, batchEndOffsetSec)
        state.sentSamples += Int64(samples.count)

        let yieldResult = state.sendContinuation.yield(item)
        switch yieldResult {
        case .enqueued:
            generationAnchors[genKey]?.enqueuedAudioSec = enqueuedAudioStartSec + batchDurationSec
            if stallWatchdogSeconds > 0 {
                let batchRMS = AudioResampler.computeRMS(samples)
                if batchRMS >= stallWatchdogMinSpeechRMS {
                    let now = Date()
                    state.unansweredSpeechDurationSec += batchDurationSec
                    if state.firstUnansweredPCMAt == nil {
                        state.firstUnansweredPCMAt = now
                    }
                    let requiredSpeechSec = min(stallWatchdogMinSpeechDurationSeconds, stallWatchdogSeconds)
                    if let firstAt = state.firstUnansweredPCMAt,
                       now.timeIntervalSince(firstAt) >= stallWatchdogSeconds,
                       state.unansweredSpeechDurationSec >= requiredSpeechSec {
                        tracks[track] = state
                        await handleTrackStall(track: track, generation: generation)
                        return
                    }
                }
            }
            tracks[track] = state
        case .dropped(let droppedItem):
            // With `.bufferingNewest(maxQueuedPCMBatches)` (maxQueuedPCMBatches >= 1), `item` enters the queue
            // while the oldest buffered item (`droppedItem`) is evicted.
            generationAnchors[genKey]?.enqueuedAudioSec = enqueuedAudioStartSec + batchDurationSec
            state.droppedPCMBatches += 1
            let droppedSec = droppedItem.durationSec
            if droppedSec > 0 {
                cumulativeDroppedDurationSec[track, default: 0.0] += droppedSec
            }
            tracks[track] = state
            if state.droppedPCMBatches > maxDroppedPCMBatches {
                await handleTrackBackpressureOverflow(track: track, generation: generation)
                return
            }
        case .terminated:
            return
        @unknown default:
            generationAnchors[genKey]?.enqueuedAudioSec = enqueuedAudioStartSec + batchDurationSec
            tracks[track] = state
        }

        // Check silent 2h50m rollover threshold (only in Qianwen managed-ticket mode).
        if backendKind == .tingwuQianwen,
           rolloverSeconds > 0,
           var latest = tracks[track],
           latest.generation == generation,
           !latest.isRollingOver {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let wallElapsed = nowUptime - latest.startedAtUptime
            let audioElapsed = Double(latest.sentSamples) / 16_000.0
            if nowUptime >= latest.rolloverRetryAfterUptime &&
                (wallElapsed >= rolloverSeconds || audioElapsed >= rolloverSeconds) {
                latest.isRollingOver = true
                tracks[track] = latest
                rolloverTasks[track]?.cancel()
                rolloverTasks[track] = Task { [weak self] in
                    await self?.performSilentRollover(for: track, expectedGeneration: generation)
                }
            }
        }
    }

    /// Cancels active PCM send tasks immediately, drains all active WS streams (`StopTranscription`),
    /// waits for final `SentenceEnd` persistence, and finishes Qianwen tickets.
    public func stop(drainTimeoutSeconds: TimeInterval = 3.0) async {
        guard isRunning || !tracks.isEmpty || !rolloverTasks.isEmpty || !drainingOldTasks.isEmpty else {
            return
        }

        isRunning = false
        isStopping = true

        let pendingRollovers = Array(rolloverTasks.values)
        rolloverTasks.removeAll()
        for task in pendingRollovers {
            task.cancel()
        }

        let activeStates = Array(tracks.values)
        tracks.removeAll()
        for state in activeStates {
            drainingRealtimeParagraphs[TrackGenerationKey(track: state.track, generation: state.generation)] = state.realtimeParagraphs
        }

        // Cancel active send tasks immediately BEFORE draining so a wedged WebSocket never hangs stop().
        for state in activeStates {
            state.sendTask.cancel()
            state.sendContinuation.finish()
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let provider = self.ticketProvider
        let title = self.sessionTitle
        let shouldAutoCleanup = self.autoCleanupCloudRecords
        let sleepFn = self.sleep
        let onWarning = self.onTicketLifecycleWarning

        let ticketsToCleanup: [TingwuSessionTicket] = await withTaskGroup(of: TingwuSessionTicket?.self) { group in
            for state in activeStates {
                group.addTask {
                    await state.client.stop(drainTimeoutSeconds: drainTimeoutSeconds)
                    let paragraphs = await self.consumeDrainingRealtimeParagraphs(
                        track: state.track,
                        generation: state.generation
                    )
                    if let ticket = state.ticket, let provider {
                        let durationMs = Self.computeDurationMs(
                            nowUptime: nowUptime,
                            startedAtUptime: state.startedAtUptime,
                            sentSamples: state.sentSamples
                        )
                        let finished = await Self.finishTicketWithRetry(
                            provider: provider,
                            ticket: ticket,
                            durationMs: durationMs,
                            title: title,
                            realtimeParagraphs: paragraphs,
                            sleep: sleepFn,
                            onWarning: onWarning
                        )
                        if finished && shouldAutoCleanup {
                            return ticket
                        }
                    }
                    return nil
                }
            }
            var collected: [TingwuSessionTicket] = []
            for await maybeTicket in group {
                if let ticket = maybeTicket {
                    collected.append(ticket)
                }
            }
            return collected
        }

        if let provider, !ticketsToCleanup.isEmpty {
            for ticket in ticketsToCleanup {
                scheduleCloudCleanup(ticket: ticket, provider: provider, onWarning: onWarning)
            }
        }

        let oldDrains = drainingOldTasks
        drainingOldTasks.removeAll()
        for task in oldDrains {
            await task.value
        }

        generationAnchors.removeAll()
        drainingRealtimeParagraphs.removeAll()
        isStopping = false
    }

    // MARK: - Per-Track Bounded Send Queue & Backpressure Circuit Breaker

    private func makeSendPipeline(
        track: SpeakerTrack,
        generation: UInt64,
        client: TingwuRealtimeClient
    ) -> (AsyncStream<QueuedPCMItem>.Continuation, Task<Void, Never>) {
        let (stream, continuation) = AsyncStream<QueuedPCMItem>.makeStream(
            bufferingPolicy: .bufferingNewest(maxQueuedPCMBatches)
        )
        let task = Task { [weak self] in
            for await item in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                let shouldSend = await self.recordTransmittedBatchAnchor(
                    track: track,
                    generation: generation,
                    item: item
                )
                if !shouldSend || Task.isCancelled { break }
                do {
                    try await client.sendAudio(samples: item.samples)
                    await self.noteTrackSendSucceeded(track: track, generation: generation)
                } catch {
                    if Task.isCancelled { break }
                    await self.handleTrackSendError(track: track, generation: generation, error: error)
                    break
                }
            }
        }
        return (continuation, task)
    }

    private func noteTrackSendSucceeded(track: SpeakerTrack, generation: UInt64) {
        guard var state = tracks[track], state.generation == generation else { return }
        if state.droppedPCMBatches > 0 {
            state.droppedPCMBatches = 0
            tracks[track] = state
        }
    }

    private func handleTrackSendError(track: SpeakerTrack, generation: UInt64, error: Error) async {
        guard isRunning, !isStopping,
              var state = tracks[track],
              state.generation == generation,
              !state.hasReportedError else {
            return
        }
        state.hasReportedError = true
        tracks[track] = state
        state.sendContinuation.finish()
        if let onStreamError {
            await onStreamError(track, error)
        }
    }

    private func handleTrackBackpressureOverflow(track: SpeakerTrack, generation: UInt64) async {
        guard isRunning, !isStopping,
              let state = tracks[track],
              state.generation == generation,
              !state.hasReportedError else {
            return
        }
        tracks.removeValue(forKey: track)
        rolloverTasks[track]?.cancel()
        rolloverTasks.removeValue(forKey: track)

        state.sendTask.cancel()
        state.sendContinuation.finish()

        let clientToAbort = state.client
        let ticketToFinish = state.ticket
        let paragraphsToFinish = state.realtimeParagraphs
        let provider = self.ticketProvider
        let title = self.sessionTitle
        let shouldAutoCleanup = self.autoCleanupCloudRecords
        let sleepFn = self.sleep
        let onWarning = self.onTicketLifecycleWarning
        let durationMs = Self.computeDurationMs(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            startedAtUptime: state.startedAtUptime,
            sentSamples: state.sentSamples
        )
        let abortTask = Task { [weak self] in
            await clientToAbort.abort()
            if let ticketToFinish, let provider {
                let finished = await Self.finishTicketWithRetry(
                    provider: provider,
                    ticket: ticketToFinish,
                    durationMs: durationMs,
                    title: title,
                    realtimeParagraphs: paragraphsToFinish,
                    sleep: sleepFn,
                    onWarning: onWarning
                )
                if finished && shouldAutoCleanup {
                    await self?.scheduleCloudCleanup(ticket: ticketToFinish, provider: provider, onWarning: onWarning)
                }
            }
        }
        drainingOldTasks.append(abortTask)

        if let onStreamError {
            await onStreamError(track, TingwuRealtimeError.backpressureOverflow)
        }
    }

    private func handleTrackStall(track: SpeakerTrack, generation: UInt64) async {
        guard isRunning, !isStopping,
              var state = tracks[track],
              state.generation == generation,
              !state.hasReportedError else {
            return
        }
        state.hasReportedError = true
        tracks[track] = state
        state.sendContinuation.finish()
        let err = TingwuRealtimeError.protocolError(
            "云端听悟流式转写长时间无响应（\(Int(stallWatchdogSeconds))s），已触发自动降级补转"
        )
        if let onStreamError {
            await onStreamError(track, err)
        }
    }

    // MARK: - Silent Background Rollover (2h50m Limit Avoidance)

    private func performSilentRollover(for track: SpeakerTrack, expectedGeneration: UInt64) async {
        guard isRunning, !isStopping, let provider = ticketProvider else {
            clearRolloverFlag(for: track, expectedGeneration: expectedGeneration)
            return
        }

        let newGeneration = expectedGeneration + 1
        let factory = self.clientFactory
        let title = self.sessionTitle

        let newTicket: TingwuSessionTicket
        do {
            let minted = try await provider.mintTickets(count: 1, title: title)
            guard let first = minted.first else {
                throw QianwenRecordError.invalidResponse("rollover mint returned empty ticket list")
            }
            newTicket = first
        } catch {
            markRolloverRetryBackoff(for: track, expectedGeneration: expectedGeneration)
            return
        }

        guard !Task.isCancelled, isRunning, !isStopping,
              let current = tracks[track], current.generation == expectedGeneration else {
            try? await provider.deleteTicket(newTicket)
            return
        }

        guard let joinURL = URL(string: newTicket.meetingJoinUrl) else {
            try? await provider.deleteTicket(newTicket)
            markRolloverRetryBackoff(for: track, expectedGeneration: expectedGeneration)
            return
        }

        let newBaseOffset = max(current.latestBatchEndOffsetSec, current.streamBaseOffsetSec)
        let newKey = TrackGenerationKey(track: track, generation: newGeneration)
        generationAnchors[newKey] = GenerationTimelineAnchor(
            baseOffsetSec: newBaseOffset,
            isAnchoredToFirstPCM: false,
            providerDroppedBaselineSec: 0.0,
            transmittedStreamSec: 0.0,
            enqueuedAudioSec: 0.0,
            anchors: []
        )

        let replacementClient = factory()
        do {
            try await replacementClient.connectAndStart(
                joinURL: joinURL,
                timeoutSeconds: 12.0,
                onEvent: { [weak self] event in
                    guard let self else { return }
                    await self.handleEvent(track: track, generation: newGeneration, event: event)
                }
            )
        } catch {
            await replacementClient.stop(drainTimeoutSeconds: 0.2)
            try? await provider.deleteTicket(newTicket)
            generationAnchors.removeValue(forKey: newKey)
            markRolloverRetryBackoff(for: track, expectedGeneration: expectedGeneration)
            return
        }

        let swapProviderDropped = await queryDroppedDuration(for: track)

        guard !Task.isCancelled, isRunning, !isStopping,
              let beforeSwap = tracks[track], beforeSwap.generation == expectedGeneration else {
            await replacementClient.stop(drainTimeoutSeconds: 0.2)
            try? await provider.deleteTicket(newTicket)
            generationAnchors.removeValue(forKey: newKey)
            return
        }

        let swapUptime = ProcessInfo.processInfo.systemUptime
        let oldClient = beforeSwap.client
        let oldTicket = beforeSwap.ticket
        let oldSendTask = beforeSwap.sendTask
        let oldSendCont = beforeSwap.sendContinuation
        let oldDurationMs = Self.computeDurationMs(
            nowUptime: swapUptime,
            startedAtUptime: beforeSwap.startedAtUptime,
            sentSamples: beforeSwap.sentSamples
        )
        let shouldAutoCleanup = self.autoCleanupCloudRecords
        let sleepFn = self.sleep
        let onWarning = self.onTicketLifecycleWarning
        drainingRealtimeParagraphs[TrackGenerationKey(track: track, generation: expectedGeneration)] = beforeSwap.realtimeParagraphs
        let oldTransmittedEndSec: Double
        if let oldAnchor = generationAnchors[TrackGenerationKey(track: track, generation: expectedGeneration)],
           oldAnchor.transmittedStreamSec > 0 {
            oldTransmittedEndSec = resolveSessionOffset(
                for: track,
                generation: expectedGeneration,
                eventStreamSec: oldAnchor.transmittedStreamSec,
                isIntervalEnd: true
            )
        } else {
            oldTransmittedEndSec = 0.0
        }
        let finalBaseOffset = max(beforeSwap.latestBatchEndOffsetSec, newBaseOffset, oldTransmittedEndSec)
        generationAnchors[newKey] = GenerationTimelineAnchor(
            baseOffsetSec: finalBaseOffset,
            isAnchoredToFirstPCM: false,
            providerDroppedBaselineSec: swapProviderDropped,
            transmittedStreamSec: 0.0,
            enqueuedAudioSec: 0.0,
            anchors: []
        )
        trackBaseOffsetSec[track] = finalBaseOffset

        let (newSendCont, newSendTask) = makeSendPipeline(
            track: track,
            generation: newGeneration,
            client: replacementClient
        )

        // Atomically swap active track client to replacement with seamless offset continuity.
        tracks[track] = TrackStreamState(
            track: track,
            generation: newGeneration,
            client: replacementClient,
            ticket: newTicket,
            startedAtUptime: swapUptime,
            streamBaseOffsetSec: finalBaseOffset,
            latestBatchEndOffsetSec: finalBaseOffset,
            hasAnchoredFirstPCM: false,
            sentSamples: 0,
            isRollingOver: false,
            rolloverRetryAfterUptime: 0,
            sendContinuation: newSendCont,
            sendTask: newSendTask,
            droppedPCMBatches: 0,
            hasReportedError: false,
            firstUnansweredPCMAt: nil,
            unansweredSpeechDurationSec: 0.0,
            realtimeParagraphs: []
        )
        completedRollovers += 1

        // Cancel old send task, drain old client & finish old ticket cleanly in the background.
        oldSendTask.cancel()
        oldSendCont.finish()
        let drainTask = Task { [weak self] in
            await oldClient.stop(drainTimeoutSeconds: 3.0)
            let oldParagraphs = await self?.consumeDrainingRealtimeParagraphs(
                track: track,
                generation: expectedGeneration
            ) ?? []
            if let oldTicket {
                let finished = await Self.finishTicketWithRetry(
                    provider: provider,
                    ticket: oldTicket,
                    durationMs: oldDurationMs,
                    title: title,
                    realtimeParagraphs: oldParagraphs,
                    sleep: sleepFn,
                    onWarning: onWarning
                )
                if finished && shouldAutoCleanup {
                    await self?.scheduleCloudCleanup(ticket: oldTicket, provider: provider, onWarning: onWarning)
                }
            }
            await self?.pruneGenerationBaseOffset(track: track, generation: expectedGeneration)
        }
        drainingOldTasks.append(drainTask)
    }

    private func clearRolloverFlag(for track: SpeakerTrack, expectedGeneration: UInt64) {
        guard var state = tracks[track], state.generation == expectedGeneration else { return }
        state.isRollingOver = false
        tracks[track] = state
    }

    private func markRolloverRetryBackoff(for track: SpeakerTrack, expectedGeneration: UInt64) {
        guard var state = tracks[track], state.generation == expectedGeneration else { return }
        state.isRollingOver = false
        state.rolloverRetryAfterUptime = ProcessInfo.processInfo.systemUptime + 15.0
        tracks[track] = state
    }

    private func pruneGenerationBaseOffset(track: SpeakerTrack, generation: UInt64) {
        generationAnchors.removeValue(forKey: TrackGenerationKey(track: track, generation: generation))
    }

    private func queryDroppedDuration(for track: SpeakerTrack) async -> Double {
        guard let provider = droppedDurationProvider else { return 0.0 }
        let reported = await provider(track)
        return reported.isFinite ? max(0.0, reported) : 0.0
    }

    /// Records a piecewise `(streamSec -> sessionSec)` anchor at the exact cumulative audio duration
    /// actually transmitted on this WS generation. Contiguous batches within 50ms drift are compressed
    /// into the current anchor so a multi-hour stream keeps O(1 + drops) anchor entries.
    private func recordTransmittedBatchAnchor(
        track: SpeakerTrack,
        generation: UInt64,
        item: QueuedPCMItem
    ) -> Bool {
        guard isRunning, !isStopping,
              let state = tracks[track],
              state.generation == generation else {
            return false
        }

        let key = TrackGenerationKey(track: track, generation: generation)
        var anchor = generationAnchors[key] ?? GenerationTimelineAnchor(
            baseOffsetSec: state.streamBaseOffsetSec,
            isAnchoredToFirstPCM: state.hasAnchoredFirstPCM,
            providerDroppedBaselineSec: item.externalDroppedAtEnqueueSec,
            transmittedStreamSec: 0.0,
            enqueuedAudioSec: item.enqueuedAudioStartSec + item.durationSec,
            anchors: []
        )

        let streamPos = anchor.transmittedStreamSec
        let internalDroppedBeforeItem = max(0.0, item.enqueuedAudioStartSec - streamPos)
        let externalDroppedDelta = max(0.0, item.externalDroppedAtEnqueueSec - anchor.providerDroppedBaselineSec)
        let dropAdjustedSessionStart = anchor.baseOffsetSec
            + streamPos
            + internalDroppedBeforeItem
            + externalDroppedDelta
        let rawBatchSessionStart = max(item.sessionStartOffsetSec, dropAdjustedSessionStart)

        if let last = anchor.anchors.last {
            let monotonicSessionStart = max(last.sessionSec, rawBatchSessionStart)
            let deltaSession = monotonicSessionStart - last.sessionSec
            let deltaStream = streamPos - last.streamSec
            if streamPos <= last.streamSec {
                anchor.anchors[anchor.anchors.count - 1] = TimelineAnchorPoint(
                    streamSec: last.streamSec,
                    sessionSec: monotonicSessionStart
                )
            } else if abs(deltaSession - deltaStream) >= 0.05 {
                anchor.anchors.append(
                    TimelineAnchorPoint(
                        streamSec: streamPos,
                        sessionSec: monotonicSessionStart
                    )
                )
            }
        } else {
            anchor.anchors.append(
                TimelineAnchorPoint(
                    streamSec: streamPos,
                    sessionSec: max(0.0, rawBatchSessionStart)
                )
            )
        }

        anchor.transmittedStreamSec = streamPos + item.durationSec
        generationAnchors[key] = anchor
        return true
    }

    /// Maps an ASR stream timestamp (`eventStreamSec`) back to session timeline seconds using the latest
    /// piecewise anchor recorded at or before that stream position (`<` for interval end timestamps so
    /// segments ending exactly on a post-drop boundary keep their pre-drop anchor).
    private func resolveSessionOffset(
        for track: SpeakerTrack,
        generation: UInt64,
        eventStreamSec: Double,
        isIntervalEnd: Bool = false
    ) -> Double {
        let key = TrackGenerationKey(track: track, generation: generation)
        let anchorState = generationAnchors[key]
        if let anchors = anchorState?.anchors, !anchors.isEmpty {
            var lo = 0
            var hi = anchors.count - 1
            var chosenIndex: Int? = nil
            while lo <= hi {
                let mid = lo + (hi - lo) / 2
                let matches = isIntervalEnd
                    ? (anchors[mid].streamSec < eventStreamSec)
                    : (anchors[mid].streamSec <= eventStreamSec)
                if matches {
                    chosenIndex = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            let chosen = anchors[chosenIndex ?? 0]
            return max(0.0, chosen.sessionSec + (eventStreamSec - chosen.streamSec))
        }
        let fallbackBase = anchorState?.baseOffsetSec
            ?? tracks[track]?.streamBaseOffsetSec
            ?? trackBaseOffsetSec[track]
            ?? 0.0
        return max(0.0, fallbackBase + eventStreamSec)
    }

    // MARK: - Event Handling

    private func handleEvent(track: SpeakerTrack, generation: UInt64, event: TingwuRealtimeEvent) async {

        switch event {
        case .started, .completed:
            break

        case .sentenceBegin:
            guard isRunning, !isStopping else { return }
            if var state = tracks[track], state.generation == generation,
               state.firstUnansweredPCMAt != nil || state.unansweredSpeechDurationSec > 0 {
                state.firstUnansweredPCMAt = nil
                state.unansweredSpeechDurationSec = 0.0
                tracks[track] = state
            }

        case .intermediateResult(let index, let text, let timeMs, let speakerId):
            guard isRunning, !isStopping else { return }
            guard var state = tracks[track], state.generation == generation else { return }
            if state.firstUnansweredPCMAt != nil || state.unansweredSpeechDurationSec > 0 {
                state.firstUnansweredPCMAt = nil
                state.unansweredSpeechDurationSec = 0.0
                tracks[track] = state
            }
            guard let clean = ASRTranscriptFilter.sanitize(text) else { return }
            let corrected = glossaryReplacer.apply(to: clean)

            let startOffsetSec = resolveSessionOffset(
                for: track,
                generation: generation,
                eventStreamSec: Double(timeMs) / 1000.0
            )

            let speakerLabel = TranscriptSegment.formatTingwuSpeakerLabel(
                rawSpeakerId: speakerId,
                track: track,
                recordingMode: recordingMode
            )
            let caption = LiveDraftCaption(
                id: "\(track.rawValue)_\(generation)_\(index)",
                track: track,
                speakerLabel: speakerLabel,
                text: corrected,
                startOffsetSec: startOffsetSec,
                updatedAt: Date()
            )
            if let onDraftUpdate {
                await onDraftUpdate(caption)
            }

        case .sentenceEnd(_, let text, let beginTimeMs, let endTimeMs, let speakerId, _):
            guard isRunning || isStopping else { return }
            if var state = tracks[track], state.generation == generation,
               state.firstUnansweredPCMAt != nil || state.unansweredSpeechDurationSec > 0 {
                state.firstUnansweredPCMAt = nil
                state.unansweredSpeechDurationSec = 0.0
                tracks[track] = state
            }
            guard let clean = ASRTranscriptFilter.sanitize(text) else { return }
            let corrected = glossaryReplacer.apply(to: clean)

            let beginStreamSec = Double(beginTimeMs) / 1000.0
            let endStreamSec = Double(endTimeMs) / 1000.0
            let startSec = resolveSessionOffset(
                for: track,
                generation: generation,
                eventStreamSec: beginStreamSec
            )
            let endSec = (endStreamSec > beginStreamSec)
                ? max(startSec, resolveSessionOffset(
                    for: track,
                    generation: generation,
                    eventStreamSec: endStreamSec,
                    isIntervalEnd: true
                ))
                : startSec

            let seq = nextSequence
            nextSequence += 1
            if let existingWatermark = lastFinalEndOffsetByTrack[track] {
                lastFinalEndOffsetByTrack[track] = max(existingWatermark, endSec)
            } else {
                lastFinalEndOffsetByTrack[track] = endSec
            }
            let speakerLabel = TranscriptSegment.formatTingwuSpeakerLabel(
                rawSpeakerId: speakerId,
                track: track,
                recordingMode: recordingMode
            )
            let realtimeParagraph = TingwuRealtimeParagraph(
                speaker: speakerLabel ?? "发言人1",
                content: corrected,
                wordFirstStartMs: max(0, beginTimeMs)
            )
            if var state = tracks[track], state.generation == generation {
                state.realtimeParagraphs.append(realtimeParagraph)
                tracks[track] = state
            } else {
                let drainKey = TrackGenerationKey(track: track, generation: generation)
                if drainingRealtimeParagraphs[drainKey] != nil {
                    drainingRealtimeParagraphs[drainKey]?.append(realtimeParagraph)
                }
            }
            let chunkId = String(format: "tw_%05d_%@", seq, track.rawValue)
            let providerTag = (backendKind == .tingwuOpenAPI) ? "tingwu_openapi" : "tingwu_qianwen"

            var segment = TranscriptSegment(
                chunkId: chunkId,
                sequence: seq,
                speaker: track,
                startOffsetSec: startSec,
                endOffsetSec: endSec,
                audioFile: "",
                status: .done,
                text: corrected,
                provider: providerTag,
                attempts: 1,
                echoSuppressed: false,
                errorMessage: nil,
                updatedAt: Date(),
                speakerLabel: speakerLabel
            )

            // EchoGuard applies ONLY in `.dual` mode — NEVER in `.micOnly` mode!
            let isEchoGuardActive = (recordingMode == .dual)
                && EchoGuard.shouldApplyEchoSuppression(mode: echoGuardMode, route: routeDetector())

            if track == .me && isEchoGuardActive {
                if echoGuard.shouldSuppressMeSegment(segment, against: recentRemoteSegments) {
                    segment.echoSuppressed = true
                }
            }

            if track == .remote && !segment.echoSuppressed {
                recentRemoteSegments.append(segment)
                if recentRemoteSegments.count > 200 {
                    recentRemoteSegments.removeFirst(recentRemoteSegments.count - 200)
                }
            }

            let targetSessionId = self.sessionId
            segment = (try? await store.appendSegment(segment, sessionId: targetSessionId)) ?? segment
            if let onFinalSegment {
                await onFinalSegment(targetSessionId, segment)
            }

            if track == .me && recordingMode == .dual && !segment.echoSuppressed {
                // Re-check against recentRemoteSegments in case a matching `.remote` arrived while persisting.
                if isEchoGuardActive && echoGuard.shouldSuppressMeSegment(segment, against: recentRemoteSegments) {
                    var suppressed = segment
                    suppressed.echoSuppressed = true
                    suppressed.updatedAt = Date()
                    let persistedSuppressed = (try? await store.updateSegment(suppressed, sessionId: targetSessionId)) ?? suppressed
                    if let onFinalSegment {
                        await onFinalSegment(targetSessionId, persistedSuppressed)
                    }
                } else {
                    recentMeSegments.append(segment)
                    if recentMeSegments.count > 60 {
                        recentMeSegments.removeFirst(recentMeSegments.count - 60)
                    }
                }
            } else if track == .remote && !segment.echoSuppressed && isEchoGuardActive && !recentMeSegments.isEmpty {
                // Retroactive EchoGuard suppression: if echoed `.me` SentenceEnd arrived BEFORE `.remote` SentenceEnd,
                // mark matching overlapping `.me` segments as `echoSuppressed = true`, persist, and re-emit immediately.
                var remainingMe: [TranscriptSegment] = []
                remainingMe.reserveCapacity(recentMeSegments.count)
                var retroactivelySuppressed: [TranscriptSegment] = []

                for meSeg in recentMeSegments {
                    guard !meSeg.echoSuppressed else { continue }
                    let overlaps = echoGuard.timeWindowsOverlap(
                        startA: meSeg.startOffsetSec,
                        endA: meSeg.endOffsetSec,
                        startB: segment.startOffsetSec,
                        endB: segment.endOffsetSec
                    )
                    if overlaps &&
                        (echoGuard.shouldSuppressMeSegment(meSeg, against: [segment])
                         || echoGuard.shouldSuppressMeSegment(meSeg, against: recentRemoteSegments)) {
                        var updated = meSeg
                        updated.echoSuppressed = true
                        updated.updatedAt = Date()
                        retroactivelySuppressed.append(updated)
                    } else {
                        remainingMe.append(meSeg)
                    }
                }

                recentMeSegments = remainingMe

                for suppressed in retroactivelySuppressed {
                    let persistedSuppressed = (try? await store.updateSegment(suppressed, sessionId: targetSessionId)) ?? suppressed
                    if let onFinalSegment {
                        await onFinalSegment(targetSessionId, persistedSuppressed)
                    }
                }
            }

        case .failed(let status, let message):
            guard isRunning, !isStopping else { return }
            guard var state = tracks[track],
                  state.generation == generation,
                  !state.hasReportedError else {
                return
            }
            state.hasReportedError = true
            tracks[track] = state
            state.sendContinuation.finish()
            let err = TingwuRealtimeError.taskFailed(status: status, message: message)
            if let onStreamError {
                await onStreamError(track, err)
            }
        }
    }

    private func consumeDrainingRealtimeParagraphs(
        track: SpeakerTrack,
        generation: UInt64
    ) -> [TingwuRealtimeParagraph] {
        drainingRealtimeParagraphs.removeValue(forKey: TrackGenerationKey(track: track, generation: generation)) ?? []
    }

    private func scheduleCloudCleanup(
        ticket: TingwuSessionTicket,
        provider: any TingwuTicketProviding,
        onWarning: TicketLifecycleWarningHandler?
    ) {
        let sleepFn = self.sleep
        let task = Task {
            await Self.deleteTicketWithRetry(
                ticket: ticket,
                provider: provider,
                sleep: sleepFn,
                onWarning: onWarning
            )
        }
        pendingCloudCleanupTasks.append(task)
    }

    private static func computeDurationMs(
        nowUptime: TimeInterval,
        startedAtUptime: TimeInterval,
        sentSamples: Int64
    ) -> Int {
        let elapsedSeconds = max(nowUptime - startedAtUptime, Double(sentSamples) / 16_000.0)
        return max(1000, Int((elapsedSeconds * 1000.0).rounded()))
    }

    private static func finishTicketWithRetry(
        provider: any TingwuTicketProviding,
        ticket: TingwuSessionTicket,
        durationMs: Int,
        title: String?,
        realtimeParagraphs: [TingwuRealtimeParagraph],
        sleep: SleepHandler,
        onWarning: TicketLifecycleWarningHandler?
    ) async -> Bool {
        let maxAttempts = finishRetryDelaysNs.count + 1
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                try await provider.finishTicket(
                    ticket,
                    durationMs: durationMs,
                    title: title,
                    realtimeParagraphs: realtimeParagraphs
                )
                return true
            } catch {
                lastError = error
                if attempt < maxAttempts {
                    await sleep(finishRetryDelaysNs[attempt - 1])
                }
            }
        }
        let detail = lastError?.localizedDescription ?? "未知错误"
        await onWarning?("千问录音结束归档失败（\(ticket.minutesId)）：\(detail)，请检查千问云空间记录状态")
        return false
    }

    private static func deleteTicketWithRetry(
        ticket: TingwuSessionTicket,
        provider: any TingwuTicketProviding,
        sleep: SleepHandler,
        onWarning: TicketLifecycleWarningHandler?
    ) async {
        var lastError: Error?
        for delay in deleteRetryDelaysNs {
            await sleep(delay)
            do {
                try await provider.deleteTicket(ticket)
                return
            } catch {
                lastError = error
            }
        }
        let detail = lastError?.localizedDescription ?? "未知错误"
        await onWarning?("千问云空间记录自动清理失败（\(ticket.minutesId)）：\(detail)，请稍后在千问空间手动删除")
    }

    private func cleanupUnusedTickets(
        _ tickets: [TingwuSessionTicket],
        provider: any TingwuTicketProviding
    ) async {
        for ticket in tickets {
            try? await provider.deleteTicket(ticket)
        }
    }
}
