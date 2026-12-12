import Foundation
import os

public struct AudioPipelineConfiguration: Sendable, Equatable {
    public var recordingMode: RecordingMode
    public var captureEngine: CaptureEngineKind
    public var audioFormat: AudioChunkFormat
    public var vadConfig: EnergyVADConfiguration
    public var silenceNudgeSeconds: TimeInterval
    public var preferredMicrophoneUID: String

    public init(
        recordingMode: RecordingMode = .dual,
        captureEngine: CaptureEngineKind = .processTap,
        audioFormat: AudioChunkFormat = .aac,
        vadConfig: EnergyVADConfiguration = EnergyVADConfiguration(),
        silenceNudgeSeconds: TimeInterval = 240,
        preferredMicrophoneUID: String = ""
    ) {
        self.recordingMode = recordingMode
        self.captureEngine = captureEngine
        self.audioFormat = audioFormat
        self.vadConfig = vadConfig
        self.silenceNudgeSeconds = silenceNudgeSeconds
        self.preferredMicrophoneUID = preferredMicrophoneUID
    }
}

public actor AudioPipeline {
    public typealias ChunkHandler = @Sendable (AudioChunkPayload) async -> Void
    public typealias MeterHandler = @Sendable (AudioMeterReading) async -> Void
    public typealias WarningHandler = @Sendable (AudioCaptureWarning) async -> Void
    public typealias LivePCMHandler = @Sendable (SpeakerTrack, [Float], Double) async -> Void

    internal final class DropTracker: Sendable {
        internal struct Snapshot: Sendable, Equatable {
            internal let droppedIngestBatches: [SpeakerTrack: Int]
            internal let droppedDurationSec: [SpeakerTrack: Double]
            internal let droppedLivePCMBatches: [SpeakerTrack: Int]
            internal let droppedChunkPayloads: [SpeakerTrack: Int]
        }

        private struct State: Sendable {
            var droppedIngestBatches: [SpeakerTrack: Int] = [:]
            var droppedDurationSec: [SpeakerTrack: Double] = [:]
            var droppedLivePCMBatches: [SpeakerTrack: Int] = [:]
            var droppedChunkPayloads: [SpeakerTrack: Int] = [:]
            var lastDropWarningAt: [SpeakerTrack: Date] = [:]
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let warningThreshold: Int
        private let warningCooldownSec: TimeInterval

        internal init(warningThreshold: Int = 3, warningCooldownSec: TimeInterval = 15.0) {
            self.warningThreshold = warningThreshold
            self.warningCooldownSec = warningCooldownSec
        }

        internal static func estimatedDuration(for batch: RawAudioFrameBatch) -> Double {
            Double(batch.samples.count) / max(1.0, batch.sampleRate * Double(max(1, batch.channelCount)))
        }

        internal func recordIngestDrop(
            track: SpeakerTrack,
            batch: RawAudioFrameBatch,
            now: Date = Date()
        ) -> AudioCaptureWarning? {
            let estimatedSec = Self.estimatedDuration(for: batch)
            return state.withLock { s in
                let totalDrops = (s.droppedIngestBatches[track] ?? 0) + 1
                s.droppedIngestBatches[track] = totalDrops
                let totalSec = (s.droppedDurationSec[track] ?? 0.0) + estimatedSec
                s.droppedDurationSec[track] = totalSec

                guard totalDrops >= warningThreshold else { return nil }
                if let lastWarned = s.lastDropWarningAt[track],
                   now.timeIntervalSince(lastWarned) < warningCooldownSec {
                    return nil
                }
                s.lastDropWarningAt[track] = now
                return .audioFramesDropped(
                    track: track,
                    droppedCount: totalDrops,
                    estimatedSeconds: totalSec
                )
            }
        }

        internal func recordLivePCMDrop(track: SpeakerTrack) {
            state.withLock { s in
                s.droppedLivePCMBatches[track, default: 0] += 1
            }
        }

        internal func recordChunkPayloadDrop(track: SpeakerTrack) {
            state.withLock { s in
                s.droppedChunkPayloads[track, default: 0] += 1
            }
        }

        internal func snapshot() -> Snapshot {
            state.withLock { s in
                Snapshot(
                    droppedIngestBatches: s.droppedIngestBatches,
                    droppedDurationSec: s.droppedDurationSec,
                    droppedLivePCMBatches: s.droppedLivePCMBatches,
                    droppedChunkPayloads: s.droppedChunkPayloads
                )
            }
        }
    }

    private var remoteResampler = StatefulAudioResampler(targetSampleRate: 16_000.0)
    private var meResampler = StatefulAudioResampler(targetSampleRate: 16_000.0)
    private let encoder = AudioChunkEncoder(sampleRate: 16_000.0, aacBitRate: 32_000)

    private var config: AudioPipelineConfiguration
    private var chunksDirectory: URL?
    private var isRunning: Bool = false
    private var isDraining: Bool = false
    private var startGeneration: UInt64 = 0
    private var activeRunGeneration: UInt64 = 0
    private var micSwitchGeneration: UInt64 = 0
    private var nextSequence: Int = 1
    private var highestSequenceByDirectory: [URL: Int] = [:]
    private var baseOffsetSec: Double = 0.0
    private var activeSessionStartUptime: TimeInterval = 0.0

    private var remoteChunker: EnergyVADChunker
    private var meChunker: EnergyVADChunker
    private var silenceMonitor: SilenceMonitor

    private var systemCapture: (any SystemAudioCaptureProvider)?
    private var microphoneCapture: MicrophoneCapture?

    private var latestRemoteRMS: Float = 0
    private var latestMeRMS: Float = 0
    private var meterTask: Task<Void, Never>?
    private var ingestContinuation: AsyncStream<(SpeakerTrack, RawAudioFrameBatch, TimeInterval)>.Continuation?
    private var ingestTask: Task<Void, Never>?
    private var livePCMContinuation: AsyncStream<(SpeakerTrack, [Float], Double)>.Continuation?
    private var livePCMTask: Task<Void, Never>?
    private var chunkEmitContinuation: AsyncStream<AudioChunkPayload>.Continuation?
    private var chunkEmitTask: Task<Void, Never>?
    private var dropTracker = DropTracker()

    private var onMeter: MeterHandler?
    private var onWarning: WarningHandler?
    private var onLivePCM: LivePCMHandler?

    internal var dropTrackerForTesting: DropTracker { dropTracker }

    public init(config: AudioPipelineConfiguration = AudioPipelineConfiguration()) {
        self.config = config
        self.remoteChunker = EnergyVADChunker(track: .remote, config: config.vadConfig)
        self.meChunker = EnergyVADChunker(track: .me, config: config.vadConfig)
        self.silenceMonitor = SilenceMonitor(thresholdSeconds: config.silenceNudgeSeconds)
    }

    deinit {
        meterTask?.cancel()
        livePCMTask?.cancel()
        livePCMContinuation?.finish()
        ingestContinuation?.finish()
        ingestTask?.cancel()
        chunkEmitContinuation?.finish()
        chunkEmitTask?.cancel()
    }

    public func start(
        chunksDirectory: URL,
        startingSequence: Int = 1,
        initialOffsetSec: Double = 0.0,
        config: AudioPipelineConfiguration,
        customSystemCapture: (any SystemAudioCaptureProvider)? = nil,
        onChunk: @escaping ChunkHandler,
        onMeter: @escaping MeterHandler,
        onWarning: @escaping WarningHandler,
        onLivePCM: LivePCMHandler? = nil
    ) async throws {
        startGeneration &+= 1
        let generation = startGeneration
        await stopInternal(forGeneration: generation)

        guard generation == startGeneration else { return }

        let (continuation, tracker) = try preparePipelineRun(
            generation: generation,
            chunksDirectory: chunksDirectory,
            startingSequence: startingSequence,
            initialOffsetSec: initialOffsetSec,
            config: config,
            onChunk: onChunk,
            onMeter: onMeter,
            onWarning: onWarning,
            onLivePCM: onLivePCM
        )
        let forwardWarningBridge: @Sendable (AudioCaptureWarning) -> Void = { [weak self] warning in
            guard let self else { return }
            Task { await self.forwardWarning(warning) }
        }

        // Start microphone capture (always enabled in both dual and micOnly modes).
        let mic = MicrophoneCapture()
        self.microphoneCapture = mic
        do {
            try await mic.start(
                preferredDeviceUID: config.preferredMicrophoneUID,
                onSamples: { batch in
                    Self.yieldToIngest(
                        continuation: continuation,
                        dropTracker: tracker,
                        track: .me,
                        batch: batch,
                        onDropWarning: forwardWarningBridge
                    )
                },
                onWarning: forwardWarningBridge
            )
        } catch {
            await mic.stop()
            if generation == startGeneration {
                await stop()
            } else {
                if self.microphoneCapture === mic { self.microphoneCapture = nil }
                if !isRunning { await stopHardwareOnly() }
            }
            throw error
        }

        guard generation == startGeneration, isRunning else {
            await mic.stop()
            if self.microphoneCapture === mic { self.microphoneCapture = nil }
            if !isRunning { await stopHardwareOnly() }
            return
        }

        // Start system audio capture when in dual-track mode.
        if config.recordingMode == .dual {
            let sysProvider: any SystemAudioCaptureProvider
            if let customSystemCapture {
                sysProvider = customSystemCapture
            } else {
                switch config.captureEngine {
                case .processTap:
                    sysProvider = CoreAudioProcessTapCapture()
                case .screenCaptureKit:
                    sysProvider = ScreenCaptureKitCapture()
                }
            }
            self.systemCapture = sysProvider
            do {
                try await sysProvider.start(
                    onSamples: { batch in
                        Self.yieldToIngest(
                            continuation: continuation,
                            dropTracker: tracker,
                            track: .remote,
                            batch: batch,
                            onDropWarning: forwardWarningBridge
                        )
                    },
                    onWarning: forwardWarningBridge
                )
            } catch {
                await sysProvider.stop()
                if generation == startGeneration {
                    await stop()
                } else {
                    if self.systemCapture === sysProvider { self.systemCapture = nil }
                    await mic.stop()
                    if self.microphoneCapture === mic { self.microphoneCapture = nil }
                    if !isRunning { await stopHardwareOnly() }
                }
                throw error
            }

            guard generation == startGeneration, isRunning else {
                await sysProvider.stop()
                if self.systemCapture === sysProvider { self.systemCapture = nil }
                await mic.stop()
                if self.microphoneCapture === mic { self.microphoneCapture = nil }
                if !isRunning { await stopHardwareOnly() }
                return
            }
        }

        startMeterLoop(generation: generation)
    }

    /// Starts the pipeline's local VAD, encoder, and decoupled `livePCMStream` without opening hardware capture devices.
    /// Intended for deterministic unit/integration testing via `ingest(batch:track:)`.
    internal func startWithoutHardware(
        chunksDirectory: URL,
        startingSequence: Int = 1,
        initialOffsetSec: Double = 0.0,
        config: AudioPipelineConfiguration,
        onChunk: @escaping ChunkHandler,
        onMeter: @escaping MeterHandler = { _ in },
        onWarning: @escaping WarningHandler = { _ in },
        onLivePCM: LivePCMHandler? = nil
    ) async throws {
        startGeneration &+= 1
        let generation = startGeneration
        await stopInternal(forGeneration: generation)
        guard generation == startGeneration else { return }

        _ = try preparePipelineRun(
            generation: generation,
            chunksDirectory: chunksDirectory,
            startingSequence: startingSequence,
            initialOffsetSec: initialOffsetSec,
            config: config,
            onChunk: onChunk,
            onMeter: onMeter,
            onWarning: onWarning,
            onLivePCM: onLivePCM
        )
    }

    private func preparePipelineRun(
        generation: UInt64,
        chunksDirectory: URL,
        startingSequence: Int,
        initialOffsetSec: Double,
        config: AudioPipelineConfiguration,
        onChunk: @escaping ChunkHandler,
        onMeter: @escaping MeterHandler,
        onWarning: @escaping WarningHandler,
        onLivePCM: LivePCMHandler?
    ) throws -> (
        continuation: AsyncStream<(SpeakerTrack, RawAudioFrameBatch, TimeInterval)>.Continuation,
        dropTracker: DropTracker
    ) {
        try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)

        self.config = config
        self.chunksDirectory = chunksDirectory
        let dirKey = chunksDirectory.standardizedFileURL
        let diskMax = Self.highestSequenceOnDisk(in: chunksDirectory)
        let trackedMax = highestSequenceByDirectory[dirKey] ?? 0
        self.nextSequence = max(1, startingSequence, diskMax + 1, trackedMax + 1)
        let safeInitialOffset = max(0.0, initialOffsetSec)
        self.baseOffsetSec = safeInitialOffset
        self.activeSessionStartUptime = ProcessInfo.processInfo.systemUptime
        self.remoteResampler.reset()
        self.meResampler.reset()
        self.remoteChunker = EnergyVADChunker(track: .remote, config: config.vadConfig, initialOffsetSec: safeInitialOffset)
        self.meChunker = EnergyVADChunker(track: .me, config: config.vadConfig, initialOffsetSec: safeInitialOffset)
        self.silenceMonitor = SilenceMonitor(thresholdSeconds: config.silenceNudgeSeconds)
        self.silenceMonitor.start()
        self.latestRemoteRMS = 0
        self.latestMeRMS = 0
        self.onMeter = onMeter
        self.onWarning = onWarning
        self.onLivePCM = onLivePCM
        let tracker = DropTracker()
        self.dropTracker = tracker
        self.activeRunGeneration = generation
        self.isDraining = false
        self.isRunning = true

        // Dedicated decoupled chunk delivery stream so slow MainActor/UI or network onChunk consumers
        // can NEVER stall ingestTask, real-time RMS metering, EnergyVAD, or local chunk encoding.
        let (chunkStream, chunkCont) = AsyncStream<AudioChunkPayload>.makeStream(
            bufferingPolicy: .bufferingOldest(128)
        )
        self.chunkEmitContinuation = chunkCont
        self.chunkEmitTask = Task {
            for await payload in chunkStream {
                await onChunk(payload)
            }
        }

        // Independent bounded stream for live cloud PCM forwarding so WS backpressure
        // can NEVER stall local RMS metering, EnergyVAD chunking, encoding, or stop().
        if let onLivePCM {
            let (pcmStream, pcmCont) = AsyncStream<(SpeakerTrack, [Float], Double)>.makeStream(
                bufferingPolicy: .bufferingNewest(64)
            )
            self.livePCMContinuation = pcmCont
            self.livePCMTask = Task {
                for await (track, samples, offsetSec) in pcmStream {
                    if Task.isCancelled { break }
                    await onLivePCM(track, samples, offsetSec)
                }
            }
        } else {
            self.livePCMContinuation = nil
            self.livePCMTask = nil
        }

        // Strictly FIFO-ordered bounded stream from real-time audio callbacks to actor ingestion.
        let (stream, continuation) = AsyncStream<(SpeakerTrack, RawAudioFrameBatch, TimeInterval)>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        self.ingestContinuation = continuation
        self.ingestTask = Task { [weak self] in
            for await (track, batch, uptime) in stream {
                guard let self else { break }
                await self.ingestInternal(batch: batch, track: track, receivedUptime: uptime, expectedGeneration: generation)
            }
        }
        return (continuation, tracker)
    }

    public func droppedAudioStats() -> (
        ingestDroppedByTrack: [SpeakerTrack: Int],
        droppedDurationByTrack: [SpeakerTrack: Double],
        livePCMDroppedByTrack: [SpeakerTrack: Int]
    ) {
        let snap = dropTracker.snapshot()
        return (
            ingestDroppedByTrack: snap.droppedIngestBatches,
            droppedDurationByTrack: snap.droppedDurationSec,
            livePCMDroppedByTrack: snap.droppedLivePCMBatches
        )
    }

    internal nonisolated static func yieldToIngest(
        continuation: AsyncStream<(SpeakerTrack, RawAudioFrameBatch, TimeInterval)>.Continuation,
        dropTracker: DropTracker,
        track: SpeakerTrack,
        batch: RawAudioFrameBatch,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        onDropWarning: @escaping @Sendable (AudioCaptureWarning) -> Void
    ) {
        let result = continuation.yield((track, batch, uptime))
        if case .dropped(let (droppedTrack, droppedBatch, _)) = result {
            if let warning = dropTracker.recordIngestDrop(track: droppedTrack, batch: droppedBatch) {
                onDropWarning(warning)
            }
        }
    }

    public func snoozeSilenceNudge() {
        silenceMonitor.snooze()
    }

    public func switchMicrophone(preferredUID: String) async throws {
        self.config.preferredMicrophoneUID = preferredUID

        guard isRunning, let continuation = ingestContinuation else {
            return
        }
        let tracker = self.dropTracker
        let forwardWarningBridge: @Sendable (AudioCaptureWarning) -> Void = { [weak self] warning in
            guard let self else { return }
            Task { await self.forwardWarning(warning) }
        }

        let runGen = activeRunGeneration
        micSwitchGeneration &+= 1
        let switchGen = micSwitchGeneration

        let oldMic = microphoneCapture
        microphoneCapture = nil
        if let oldMic {
            await oldMic.stop()
        }

        guard isRunning,
              activeRunGeneration == runGen,
              micSwitchGeneration == switchGen,
              ingestContinuation != nil else {
            return
        }

        meResampler.reset()
        latestMeRMS = 0

        let newMic = MicrophoneCapture()
        microphoneCapture = newMic
        do {
            try await newMic.start(
                preferredDeviceUID: preferredUID,
                onSamples: { batch in
                    Self.yieldToIngest(
                        continuation: continuation,
                        dropTracker: tracker,
                        track: .me,
                        batch: batch,
                        onDropWarning: forwardWarningBridge
                    )
                },
                onWarning: forwardWarningBridge
            )
        } catch {
            await newMic.stop()
            if self.microphoneCapture === newMic {
                self.microphoneCapture = nil
            }
            throw error
        }

        guard isRunning,
              activeRunGeneration == runGen,
              micSwitchGeneration == switchGen else {
            await newMic.stop()
            if self.microphoneCapture === newMic {
                self.microphoneCapture = nil
            }
            return
        }
    }

    public func stop() async {
        startGeneration &+= 1
        let stopGen = startGeneration
        await stopInternal(forGeneration: stopGen)
    }

    private func stopHardwareOnly() async {
        let sys = systemCapture
        systemCapture = nil
        let mic = microphoneCapture
        microphoneCapture = nil

        if let sys {
            await sys.stop()
        }
        if let mic {
            await mic.stop()
        }
    }

    private func stopInternal(forGeneration expectedGen: UInt64) async {
        // Cancel live cloud PCM forwarding FIRST (without awaiting its task) so stalled network
        // WebSocket backpressure can NEVER delay local recording stop or block local VAD drain.
        let pcmTask = livePCMTask
        livePCMTask = nil
        pcmTask?.cancel()
        let pcmCont = livePCMContinuation
        livePCMContinuation = nil
        pcmCont?.finish()

        meterTask?.cancel()
        meterTask = nil

        let wasRunning = isRunning
        isRunning = false
        isDraining = wasRunning

        // Release hardware capture handles first (protects AirPods Continuity & removes macOS purple dot immediately).
        await stopHardwareOnly()

        // Finish FIFO audio stream and wait for all queued trailing frames to finish ingesting before flushing VAD.
        let cont = ingestContinuation
        ingestContinuation = nil
        cont?.finish()
        if let task = ingestTask {
            await task.value
            if startGeneration == expectedGen {
                ingestTask = nil
            }
        }

        // Only finish teardown/flush if a newer start() hasn't superseded us during an await.
        guard startGeneration == expectedGen else {
            return
        }

        isDraining = false

        // Trailing-speech drain: flush final utterances from both VAD chunkers.
        if wasRunning {
            if let tailRemote = remoteChunker.flush() {
                await encodeAndEmit(tailRemote)
            }
            if let tailMe = meChunker.flush() {
                await encodeAndEmit(tailMe)
            }
        }

        // Finish decoupled chunk delivery stream and wait for ALL queued + flushed chunks to reach onChunk.
        let emitCont = chunkEmitContinuation
        chunkEmitContinuation = nil
        emitCont?.finish()
        if let emitTask = chunkEmitTask {
            await emitTask.value
            if startGeneration == expectedGen {
                chunkEmitTask = nil
            }
        }

        // Only reset meters if a newer start() hasn't superseded us while draining chunk delivery.
        guard startGeneration == expectedGen else {
            return
        }

        latestRemoteRMS = 0
        latestMeRMS = 0
        if let onMeter {
            await onMeter(AudioMeterReading(remoteLevel: 0, meLevel: 0))
        }
    }

    /// Direct PCM ingestion hook (also usable in automated integration tests).
    public func ingest(batch: RawAudioFrameBatch, track: SpeakerTrack) async {
        await ingestInternal(
            batch: batch,
            track: track,
            receivedUptime: ProcessInfo.processInfo.systemUptime,
            expectedGeneration: activeRunGeneration
        )
    }

    private func ingestInternal(
        batch: RawAudioFrameBatch,
        track: SpeakerTrack,
        receivedUptime: TimeInterval,
        expectedGeneration: UInt64
    ) async {
        guard (isRunning || isDraining), expectedGeneration == activeRunGeneration else { return }

        let mono16k: [Float]
        switch track {
        case .remote:
            mono16k = remoteResampler.toTargetMono(batch: batch)
        case .me:
            mono16k = meResampler.toTargetMono(batch: batch)
        }
        guard !mono16k.isEmpty else { return }

        let batchEndOffsetSec = baseOffsetSec + max(0.0, receivedUptime - activeSessionStartUptime)
        let rms = AudioResampler.computeRMS(mono16k)

        // Run local RMS metering, EnergyVAD chunking, and local encoding FIRST so local recording
        // is completely isolated from downstream live WS forwarding.
        switch track {
        case .remote:
            latestRemoteRMS = rms
            let chunks = remoteChunker.append(samples: mono16k, batchEndOffsetSec: batchEndOffsetSec)
            for chunk in chunks {
                await encodeAndEmit(chunk)
            }
        case .me:
            latestMeRMS = rms
            let chunks = meChunker.append(samples: mono16k, batchEndOffsetSec: batchEndOffsetSec)
            for chunk in chunks {
                await encodeAndEmit(chunk)
            }
        }

        // Non-blocking handoff to dedicated bounded live PCM stream (never awaits onLivePCM inline).
        if isRunning, let livePCMContinuation {
            let pcmResult = livePCMContinuation.yield((track, mono16k, batchEndOffsetSec))
            if case .dropped(let (droppedTrack, _, _)) = pcmResult {
                dropTracker.recordLivePCMDrop(track: droppedTrack)
            }
        }
    }

    // MARK: - Internal Helpers

    private func startMeterLoop(generation: UInt64) {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000) // 20 Hz
                guard !Task.isCancelled, let self else { return }
                await self.tickMeters(expectedGeneration: generation)
            }
        }
    }

    private func tickMeters(expectedGeneration: UInt64) async {
        guard isRunning, startGeneration == expectedGeneration else { return }
        let now = Date()
        let remoteRMS = latestRemoteRMS
        let meRMS = latestMeRMS

        // Gentle decay so meter bars settle smoothly between audio callbacks.
        latestRemoteRMS *= 0.82
        latestMeRMS *= 0.82

        let reading = AudioMeterReading(
            remoteLevel: AudioResampler.normalizedMeterLevel(rms: remoteRMS),
            meLevel: AudioResampler.normalizedMeterLevel(rms: meRMS),
            remoteRMS: remoteRMS,
            meRMS: meRMS,
            timestamp: now
        )
        if let onMeter {
            await onMeter(reading)
        }

        if let silentSec = silenceMonitor.recordActivity(remoteRMS: remoteRMS, meRMS: meRMS, now: now) {
            await forwardWarning(.silenceDetected(seconds: silentSec))
        }
    }

    public func nextAvailableSequence(for chunksDirectory: URL) -> Int {
        let dirKey = chunksDirectory.standardizedFileURL
        let diskMax = Self.highestSequenceOnDisk(in: chunksDirectory)
        let trackedMax = highestSequenceByDirectory[dirKey] ?? 0
        let activeMax = (self.chunksDirectory?.standardizedFileURL == dirKey) ? (nextSequence - 1) : 0
        return max(1, diskMax + 1, trackedMax + 1, activeMax + 1)
    }

    private static func highestSequenceOnDisk(in chunksDirectory: URL) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: chunksDirectory.path) else {
            return 0
        }
        var maxSeq = 0
        for name in names {
            if let underscore = name.firstIndex(of: "_"),
               let seq = Int(name[..<underscore]),
               seq > maxSeq {
                maxSeq = seq
            }
        }
        return maxSeq
    }

    private func encodeAndEmit(_ output: VADChunkOutput) async {
        guard let dir = chunksDirectory else { return }
        let dirKey = dir.standardizedFileURL
        let seq = max(nextSequence, (highestSequenceByDirectory[dirKey] ?? 0) + 1)
        nextSequence = seq + 1
        highestSequenceByDirectory[dirKey] = seq

        let chunkId = String(format: "%05d_%@", seq, output.track.rawValue)
        let ext = config.audioFormat.fileExtension
        let filename = "\(chunkId).\(ext)"
        let fileURL = dir.appendingPathComponent(filename)
        let relativePath = "chunks/\(filename)"

        do {
            try encoder.encode(samples: output.samples, format: config.audioFormat, to: fileURL, overwrite: false)
            let payload = AudioChunkPayload(
                chunkId: chunkId,
                sequence: seq,
                track: output.track,
                startOffsetSec: output.startOffsetSec,
                endOffsetSec: output.endOffsetSec,
                fileURL: fileURL,
                relativeAudioPath: relativePath,
                format: config.audioFormat,
                durationSec: max(0.0, output.endOffsetSec - output.startOffsetSec)
            )
            if let chunkEmitContinuation {
                let emitResult = chunkEmitContinuation.yield(payload)
                if case .dropped(let droppedPayload) = emitResult {
                    dropTracker.recordChunkPayloadDrop(track: droppedPayload.track)
                }
            }
        } catch {
            await forwardWarning(.captureError(engine: config.captureEngine, message: "音频片段编码失败：\(error.localizedDescription)"))
        }
    }

    private func forwardWarning(_ warning: AudioCaptureWarning) async {
        if let onWarning {
            await onWarning(warning)
        }
    }
}
