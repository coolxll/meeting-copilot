import Foundation

/// Pure Swift 6 protocol and encoding utilities for `asr-hub` real-time streaming preview (`WS /ws/transcribe`).
public enum ASRHubStreamingPreviewClient: Sendable {
    public enum ServerEvent: Equatable, Sendable {
        case ready(provider: String)
        case partial(text: String, provider: String?)
        case final(text: String, provider: String?)
        case error(code: String, detail: String)
    }

    /// Builds the `ws`/`wss` endpoint URL for `asr-hub` `/ws/transcribe`.
    public static func buildWebSocketURL(
        baseURL: URL,
        provider: String,
        sampleRate: Int = 16_000
    ) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return nil
        }

        switch rawScheme {
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        case "ws", "wss":
            components.scheme = rawScheme
        default:
            return nil
        }

        var trimmedPath = components.path
        while trimmedPath.hasSuffix("/") {
            trimmedPath.removeLast()
        }
        if trimmedPath.hasSuffix("/ws/transcribe") {
            components.path = trimmedPath
        } else {
            components.path = trimmedPath + "/ws/transcribe"
        }

        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProvider = cleanProvider.isEmpty ? "auto" : cleanProvider
        let effectiveSampleRate = sampleRate > 0 ? sampleRate : 16_000

        components.queryItems = [
            URLQueryItem(name: "provider", value: effectiveProvider),
            URLQueryItem(name: "llm_mode", value: "off"),
            URLQueryItem(name: "sample_rate", value: String(effectiveSampleRate))
        ]
        components.fragment = nil
        return components.url
    }

    /// Clamps Float32 PCM samples to `[-1.0, 1.0]` and encodes as signed 16-bit little-endian PCM.
    public static func float32ToPCM16LE(_ samples: [Float]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let finiteSample: Float = sample.isNaN ? 0.0 : sample
            let clamped = max(-1.0, min(1.0, finiteSample))
            let scaled = Int((clamped * 32767.0).rounded())
            var littleEndian = Int16(clamping: scaled).littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes in
                data.append(contentsOf: bytes)
            }
        }
        return data
    }

    /// Parses a JSON text frame emitted by `asr-hub` `/ws/transcribe`.
    public static func parseServerMessage(_ text: String) -> ServerEvent? {
        guard let data = text.data(using: .utf8) else { return nil }

        struct RawServerMessage: Decodable {
            let type: String
            let provider: String?
            let text: String?
            let refinedText: String?
            let code: String?
            let detail: String?
            let message: String?

            enum CodingKeys: String, CodingKey {
                case type
                case provider
                case text
                case refinedText = "refined_text"
                case code
                case detail
                case message
            }
        }

        guard let decoded = try? JSONDecoder().decode(RawServerMessage.self, from: data) else {
            return nil
        }

        func nonEmpty(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        let cleanProvider = nonEmpty(decoded.provider)
        switch decoded.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ready":
            return .ready(provider: cleanProvider ?? "")
        case "partial":
            let cleanText = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .partial(text: cleanText, provider: cleanProvider)
        case "final":
            let resolvedText = nonEmpty(decoded.text) ?? nonEmpty(decoded.refinedText) ?? ""
            return .final(text: resolvedText, provider: cleanProvider)
        case "error":
            let code = nonEmpty(decoded.code) ?? "unknown"
            let detail = nonEmpty(decoded.detail) ?? nonEmpty(decoded.message) ?? ""
            return .error(code: code, detail: detail)
        default:
            return nil
        }
    }
}

/// Manages voice-triggered per-track real-time draft preview WebSocket sessions against `asr-hub`.
/// Never emits permanent archival transcript segments (those remain owned by `TranscriptionQueue`).
public actor ASRHubLivePreviewManager {
    public typealias ServerEvent = ASRHubStreamingPreviewClient.ServerEvent

    private static let sampleRate: Int = 16_000
    private static let preRollSampleCount: Int = 4_800 // 300ms @ 16 kHz Float32
    private static let pcmFrameByteSize: Int = 3_200 // 100ms @ 16 kHz PCM16LE
    private static let maxQueuedFrames: Int = 50 // ~5s bounded backpressure
    private static let errorCooldownSeconds: TimeInterval = 30.0
    private static let maxConsecutiveErrors: Int = 3
    private static let recentSpeechClearGuardSeconds: TimeInterval = 0.4

    public let baseURL: URL
    public let bearerToken: String?
    public let provider: String
    public let speechRMSThreshold: Float
    public let silenceCloseSeconds: TimeInterval
    public let maxUtteranceSeconds: TimeInterval

    private let onDraftUpdate: @Sendable (LiveDraftCaption) -> Void
    private let nowProvider: @Sendable () -> Date

    private struct TrackState {
        var generation: UInt64 = 0
        var preRollSamples: [Float] = []
        var pcmSendBuffer = Data()
        var sendQueue: [Data] = []
        var session: URLSession?
        var wsTask: URLSessionWebSocketTask?
        var receiveTask: Task<Void, Never>?
        var sendTask: Task<Void, Never>?
        var utteranceStartedAt: Date?
        var utteranceStartOffsetSec: Double = 0.0
        var lastSpeechAt: Date?
        var hasNonEmptyDraft: Bool = false
        var lastDraftStartOffsetSec: Double = 0.0
    }

    private var trackStates: [SpeakerTrack: TrackState] = [:]
    private var consecutiveErrors: Int = 0
    private var cooldownUntil: Date?
    private var disabledForSession: Bool = false
    private var isStopped: Bool = false

    public init(
        baseURL: URL,
        bearerToken: String? = nil,
        provider: String = "auto",
        speechRMSThreshold: Float = 0.0045,
        silenceCloseSeconds: TimeInterval = 0.95,
        maxUtteranceSeconds: TimeInterval = 18.0,
        onDraftUpdate: @escaping @Sendable (LiveDraftCaption) -> Void
    ) {
        self.baseURL = baseURL
        let cleanToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bearerToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        self.provider = cleanProvider.isEmpty ? "auto" : cleanProvider
        self.speechRMSThreshold = max(0.0, speechRMSThreshold)
        self.silenceCloseSeconds = max(0.1, silenceCloseSeconds)
        self.maxUtteranceSeconds = max(1.0, maxUtteranceSeconds)
        self.onDraftUpdate = onDraftUpdate
        self.nowProvider = { Date() }
    }

    internal init(
        baseURL: URL,
        bearerToken: String? = nil,
        provider: String = "auto",
        speechRMSThreshold: Float = 0.0045,
        silenceCloseSeconds: TimeInterval = 0.95,
        maxUtteranceSeconds: TimeInterval = 18.0,
        nowProvider: @escaping @Sendable () -> Date,
        onDraftUpdate: @escaping @Sendable (LiveDraftCaption) -> Void
    ) {
        self.baseURL = baseURL
        let cleanToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bearerToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        self.provider = cleanProvider.isEmpty ? "auto" : cleanProvider
        self.speechRMSThreshold = max(0.0, speechRMSThreshold)
        self.silenceCloseSeconds = max(0.1, silenceCloseSeconds)
        self.maxUtteranceSeconds = max(1.0, maxUtteranceSeconds)
        self.nowProvider = nowProvider
        self.onDraftUpdate = onDraftUpdate
    }

    deinit {
        for state in trackStates.values {
            state.receiveTask?.cancel()
            state.sendTask?.cancel()
            state.wsTask?.cancel(with: .normalClosure, reason: nil)
            state.session?.invalidateAndCancel()
        }
    }

    // MARK: - Static Utility Forwarders

    public static func buildWebSocketURL(
        baseURL: URL,
        provider: String,
        sampleRate: Int = 16_000
    ) -> URL? {
        ASRHubStreamingPreviewClient.buildWebSocketURL(
            baseURL: baseURL,
            provider: provider,
            sampleRate: sampleRate
        )
    }

    public static func float32ToPCM16LE(_ samples: [Float]) -> Data {
        ASRHubStreamingPreviewClient.float32ToPCM16LE(samples)
    }

    public static func parseServerMessage(_ text: String) -> ServerEvent? {
        ASRHubStreamingPreviewClient.parseServerMessage(text)
    }

    // MARK: - Public Streaming Lifecycle

    public func ingestPCM(track: SpeakerTrack, samples: [Float], batchEndOffsetSec: Double) async {
        guard !isStopped, !samples.isEmpty else { return }

        let now = nowProvider()
        let rms = AudioResampler.computeRMS(samples)
        let isSpeech = rms >= speechRMSThreshold

        var state = trackStates[track] ?? TrackState()
        if isSpeech {
            state.lastSpeechAt = now
        }

        if state.wsTask != nil {
            let pcm = Self.float32ToPCM16LE(samples)
            Self.enqueuePCMBytes(pcm, into: &state)
            trackStates[track] = state

            let silenceElapsed = state.lastSpeechAt.map { now.timeIntervalSince($0) } ?? 0.0
            let utteranceElapsed = state.utteranceStartedAt.map { now.timeIntervalSince($0) } ?? 0.0

            if silenceElapsed >= silenceCloseSeconds || utteranceElapsed >= maxUtteranceSeconds {
                closeTrackWS(for: track, sendCancel: true)
                return
            }

            startSendDrainIfNeeded(for: track)
            return
        }

        if isSpeech && canOpenWS(at: now) {
            let initialSamples = state.preRollSamples + samples
            let utteranceStartOffset = max(
                0.0,
                batchEndOffsetSec - Double(initialSamples.count) / Double(Self.sampleRate)
            )
            state.preRollSamples.removeAll(keepingCapacity: true)
            trackStates[track] = state

            openTrackWS(
                for: track,
                utteranceStartedAt: now,
                utteranceStartOffsetSec: utteranceStartOffset,
                initialPCM: Self.float32ToPCM16LE(initialSamples)
            )
        } else {
            Self.appendPreRoll(samples, into: &state.preRollSamples)
            trackStates[track] = state
        }
    }

    public func notifyFinalizedChunkArrived(for track: SpeakerTrack) async {
        guard !isStopped else { return }
        let now = nowProvider()
        var state = trackStates[track] ?? TrackState()

        if let lastSpeechAt = state.lastSpeechAt,
           now.timeIntervalSince(lastSpeechAt) < Self.recentSpeechClearGuardSeconds {
            return
        }

        let startOffset = state.lastDraftStartOffsetSec
        state.hasNonEmptyDraft = false
        trackStates[track] = state

        closeTrackWS(for: track, sendCancel: true)

        onDraftUpdate(
            LiveDraftCaption(
                id: "asrhub_\(track.rawValue)_clear",
                track: track,
                speakerLabel: nil,
                text: "",
                startOffsetSec: startOffset,
                updatedAt: now
            )
        )
    }

    public func stop() async {
        isStopped = true
        let now = nowProvider()
        let tracksToClear: [(SpeakerTrack, Double)] = trackStates.compactMap { track, state in
            state.hasNonEmptyDraft ? (track, state.lastDraftStartOffsetSec) : nil
        }

        for state in trackStates.values {
            state.receiveTask?.cancel()
            state.sendTask?.cancel()
            state.wsTask?.cancel(with: .normalClosure, reason: nil)
            state.session?.invalidateAndCancel()
        }
        trackStates.removeAll()

        for (track, startOffset) in tracksToClear {
            onDraftUpdate(
                LiveDraftCaption(
                    id: "asrhub_\(track.rawValue)_stop",
                    track: track,
                    speakerLabel: nil,
                    text: "",
                    startOffsetSec: startOffset,
                    updatedAt: now
                )
            )
        }
    }

    // MARK: - Internal Helpers

    private func canOpenWS(at now: Date) -> Bool {
        guard !isStopped, !disabledForSession else { return false }
        if let cooldownUntil, now < cooldownUntil {
            return false
        }
        return true
    }

    private func openTrackWS(
        for track: SpeakerTrack,
        utteranceStartedAt: Date,
        utteranceStartOffsetSec: Double,
        initialPCM: Data
    ) {
        guard let wsURL = Self.buildWebSocketURL(
            baseURL: baseURL,
            provider: provider,
            sampleRate: Self.sampleRate
        ) else {
            recordError(at: utteranceStartedAt)
            return
        }

        var state = trackStates[track] ?? TrackState()
        state.generation &+= 1
        let generation = state.generation

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let session = URLSession(configuration: config)
        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 15.0
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }

        let wsTask = session.webSocketTask(with: request)
        state.session = session
        state.wsTask = wsTask
        state.utteranceStartedAt = utteranceStartedAt
        state.utteranceStartOffsetSec = max(0.0, utteranceStartOffsetSec)
        state.pcmSendBuffer.removeAll(keepingCapacity: true)
        state.sendQueue.removeAll(keepingCapacity: true)
        Self.enqueuePCMBytes(initialPCM, into: &state)

        state.receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    guard !Task.isCancelled else { break }
                    switch message {
                    case .string(let text):
                        await self?.handleReceivedText(text, track: track, generation: generation)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            await self?.handleReceivedText(text, track: track, generation: generation)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    if !Task.isCancelled {
                        await self?.handleTransportError(track: track, generation: generation)
                    }
                    break
                }
            }
        }

        trackStates[track] = state
        wsTask.resume()
        startSendDrainIfNeeded(for: track)
    }

    private func startSendDrainIfNeeded(for track: SpeakerTrack) {
        guard var state = trackStates[track],
              state.sendTask == nil,
              !state.sendQueue.isEmpty,
              let wsTask = state.wsTask else {
            return
        }
        let generation = state.generation
        state.sendTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard let frame = await self.dequeueNextFrame(for: track, generation: generation) else {
                    return
                }
                do {
                    try await wsTask.send(.data(frame))
                } catch {
                    if !Task.isCancelled {
                        await self.handleTransportError(track: track, generation: generation)
                    }
                    return
                }
            }
        }
        trackStates[track] = state
    }

    private func dequeueNextFrame(for track: SpeakerTrack, generation: UInt64) -> Data? {
        guard !isStopped,
              var state = trackStates[track],
              state.generation == generation,
              state.wsTask != nil else {
            return nil
        }
        guard !state.sendQueue.isEmpty else {
            state.sendTask = nil
            trackStates[track] = state
            return nil
        }
        let frame = state.sendQueue.removeFirst()
        trackStates[track] = state
        return frame
    }

    private func handleReceivedText(_ text: String, track: SpeakerTrack, generation: UInt64) {
        guard !isStopped,
              var state = trackStates[track],
              state.generation == generation,
              state.wsTask != nil else {
            return
        }

        guard let event = Self.parseServerMessage(text) else { return }

        switch event {
        case .ready:
            consecutiveErrors = 0
            cooldownUntil = nil

        case .partial(let captionText, _), .final(let captionText, _):
            consecutiveErrors = 0
            cooldownUntil = nil
            let clean = captionText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            state.hasNonEmptyDraft = true
            state.lastDraftStartOffsetSec = state.utteranceStartOffsetSec
            trackStates[track] = state

            onDraftUpdate(
                LiveDraftCaption(
                    id: "asrhub_\(track.rawValue)_\(generation)",
                    track: track,
                    speakerLabel: nil,
                    text: clean,
                    startOffsetSec: state.utteranceStartOffsetSec,
                    updatedAt: nowProvider()
                )
            )

        case .error:
            closeTrackWS(for: track, sendCancel: false)
            recordError(at: nowProvider())
        }
    }

    private func handleTransportError(track: SpeakerTrack, generation: UInt64) {
        guard !isStopped,
              let state = trackStates[track],
              state.generation == generation,
              state.wsTask != nil else {
            return
        }
        closeTrackWS(for: track, sendCancel: false)
        recordError(at: nowProvider())
    }

    private func recordError(at now: Date) {
        consecutiveErrors += 1
        if consecutiveErrors >= Self.maxConsecutiveErrors {
            disabledForSession = true
            cooldownUntil = nil
        } else {
            cooldownUntil = now.addingTimeInterval(Self.errorCooldownSeconds)
        }
    }

    private func closeTrackWS(for track: SpeakerTrack, sendCancel: Bool) {
        guard var state = trackStates[track] else { return }
        let wsTask = state.wsTask
        let session = state.session
        let receiveTask = state.receiveTask
        let sendTask = state.sendTask

        state.generation &+= 1
        state.wsTask = nil
        state.session = nil
        state.receiveTask = nil
        state.sendTask = nil
        state.pcmSendBuffer.removeAll(keepingCapacity: false)
        state.sendQueue.removeAll(keepingCapacity: false)
        state.utteranceStartedAt = nil
        trackStates[track] = state

        receiveTask?.cancel()
        sendTask?.cancel()

        guard let wsTask else {
            session?.invalidateAndCancel()
            return
        }

        if sendCancel {
            Task.detached(priority: .utility) { [wsTask, session] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try? await wsTask.send(.string(#"{"type":"cancel"}"#))
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    _ = await group.next()
                    group.cancelAll()
                }
                wsTask.cancel(with: .normalClosure, reason: nil)
                session?.invalidateAndCancel()
            }
        } else {
            wsTask.cancel(with: .normalClosure, reason: nil)
            session?.invalidateAndCancel()
        }
    }

    private static func appendPreRoll(_ samples: [Float], into buffer: inout [Float]) {
        buffer.append(contentsOf: samples)
        if buffer.count > preRollSampleCount {
            buffer.removeFirst(buffer.count - preRollSampleCount)
        }
    }

    private static func enqueuePCMBytes(_ bytes: Data, into state: inout TrackState) {
        guard !bytes.isEmpty else { return }
        state.pcmSendBuffer.append(bytes)
        while state.pcmSendBuffer.count >= pcmFrameByteSize {
            let frame = Data(state.pcmSendBuffer.prefix(pcmFrameByteSize))
            state.pcmSendBuffer.removeFirst(pcmFrameByteSize)
            state.sendQueue.append(frame)
            if state.sendQueue.count > maxQueuedFrames {
                state.sendQueue.removeFirst(state.sendQueue.count - maxQueuedFrames)
            }
        }
    }
}
