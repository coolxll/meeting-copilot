import AVFoundation
import CoreAudio
import Foundation
import os
import Testing
@testable import MeetingCopilotCore

@Suite("MicrophoneCapture, AudioTypes & Qianwen Dual-End Clipping")
struct MicrophoneCaptureAndClippingTests {
    // MARK: - AppConfig Backwards Compatibility

    @Test("AppConfig decodes legacy JSON without preferredMicrophoneUID and round-trips explicit UID")
    func appConfigPreferredMicrophoneUIDBackwardsCompatibility() throws {
        let legacyJSON = Data(#"{"asrBaseURL":"http://127.0.0.1:9000","recordingMode":"mic_only"}"#.utf8)
        let decodedLegacy = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: legacyJSON)
        #expect(decodedLegacy.preferredMicrophoneUID == "")
        #expect(decodedLegacy.recordingMode == .micOnly)

        let defaultInit = AppConfig()
        #expect(defaultInit.preferredMicrophoneUID == "")
        #expect(defaultInit.recordingMode == .micOnly)

        let legacyWithoutRecordingModeJSON = Data(#"{"asrBaseURL":"http://127.0.0.1:9000"}"#.utf8)
        let decodedWithoutRecordingMode = try MeetingCoding.makeDecoder().decode(
            AppConfig.self,
            from: legacyWithoutRecordingModeJSON
        )
        #expect(decodedWithoutRecordingMode.recordingMode == .micOnly)

        for backend in RealtimeASRBackendKind.allCases {
            #expect(!backend.shortSetupLabel.isEmpty)
        }

        var custom = AppConfig(preferredMicrophoneUID: "BuiltInMicrophoneDevice")
        #expect(custom.preferredMicrophoneUID == "BuiltInMicrophoneDevice")
        custom.preferredMicrophoneUID = "AppleUSBAudioEngine:Mic:1234"
        let encoded = try MeetingCoding.makeEncoder().encode(custom)
        let roundTripped = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: encoded)
        #expect(roundTripped.preferredMicrophoneUID == "AppleUSBAudioEngine:Mic:1234")
    }

    // MARK: - AudioCaptureWarning & AudioInputDeviceInfo

    @Test("AudioCaptureWarning microphone cases produce expected user-facing messages and AudioInputDeviceInfo round-trips")
    func audioCaptureWarningMessagesAndDeviceInfo() throws {
        let suggestion = "麦克风「BlackHole 2ch」持续 8 秒未检测到声音信号：请检查是否选错虚拟/iPhone 麦克风。"
        let zeroWarning = AudioCaptureWarning.microphoneZeroSignal(
            deviceName: "BlackHole 2ch",
            seconds: 8.5,
            suggestion: suggestion
        )
        #expect(zeroWarning.message == suggestion)

        let changedWarning = AudioCaptureWarning.microphoneDeviceChanged(deviceName: "MacBook Pro麦克风")
        #expect(changedWarning.message.contains("MacBook Pro麦克风"))
        #expect(changedWarning.message.contains("麦克风"))

        let info = AudioInputDeviceInfo(
            uid: "BuiltInMicrophoneDevice",
            name: "MacBook Pro麦克风",
            sampleRate: 48_000,
            channelCount: 1,
            isDefault: true,
            isLikelyVirtualOrRemote: false
        )
        #expect(info.id == "BuiltInMicrophoneDevice")
        let encoded = try MeetingCoding.makeEncoder().encode(info)
        let decoded = try MeetingCoding.makeDecoder().decode(AudioInputDeviceInfo.self, from: encoded)
        #expect(decoded == info)
    }

    // MARK: - CoreAudio Enumeration, Filtering & Classification

    @Test("MicrophoneCapture.availableInputDevices runs safely, excludes MeetingCopilot-Tap aggregate devices, and classifies virtual/remote devices")
    func microphoneEnumerationAndFiltering() {
        let devices = MicrophoneCapture.availableInputDevices()

        // Must never include our internal CoreAudio Process Tap aggregate devices.
        for device in devices {
            #expect(!device.name.hasPrefix("MeetingCopilot-Tap-"))
            #expect(!device.uid.hasPrefix("com.meetingcopilot.aggregate."))
            #expect(device.channelCount > 0)
            #expect(!device.uid.isEmpty)
        }

        // If default input is present, it must sort first.
        if let firstDefaultIdx = devices.firstIndex(where: { $0.isDefault }) {
            #expect(firstDefaultIdx == 0)
        }

        // Verify internal aggregate filter predicate directly.
        #expect(MicrophoneCapture.isInternalAggregateDevice(
            name: "MeetingCopilot-Tap-1234ABCD",
            uid: "some-uid"
        ))
        #expect(MicrophoneCapture.isInternalAggregateDevice(
            name: "Any Name",
            uid: "com.meetingcopilot.aggregate.9999"
        ))
        #expect(!MicrophoneCapture.isInternalAggregateDevice(
            name: "MacBook Pro麦克风",
            uid: "BuiltInMicrophoneDevice"
        ))

        // Verify virtual/remote classification by transport and driver name.
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "BlackHole 2ch",
            transportType: kAudioDeviceTransportTypeBuiltIn
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "MiRemote Mic",
            transportType: kAudioDeviceTransportTypeUSB
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Soundflower (2ch)",
            transportType: kAudioDeviceTransportTypeUSB
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Loopback Audio",
            transportType: kAudioDeviceTransportTypeUSB
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Virtual Input",
            transportType: kAudioDeviceTransportTypeUSB
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Demo的iPhone麦克风",
            transportType: kAudioDeviceTransportTypeContinuityCaptureWireless
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Custom Aggregate",
            transportType: kAudioDeviceTransportTypeAggregate
        ))
        #expect(MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Unknown Driver",
            transportType: kAudioDeviceTransportTypeUnknown
        ))
        #expect(!MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "MacBook Pro麦克风",
            transportType: kAudioDeviceTransportTypeBuiltIn
        ))
        #expect(!MicrophoneCapture.isLikelyVirtualOrRemoteDevice(
            name: "Shure MV7",
            transportType: kAudioDeviceTransportTypeUSB
        ))

        // Resolving a nonexistent UID must signal fallback to default safely.
        let fallback = MicrophoneCapture.resolveInputDevice(preferredUID: "com.nonexistent.mic.uid.\(UUID().uuidString)")
        #expect(fallback.didFallbackToDefault == true)
        if let first = devices.first {
            #expect(fallback.info?.uid == first.uid)
        }

        // Resolving empty/nil UID follows system default without fallback flag.
        let followDefault = MicrophoneCapture.resolveInputDevice(preferredUID: "")
        #expect(followDefault.didFallbackToDefault == false)
    }

    @Test("MicrophoneCapture.handleTapBuffer copies both non-interleaved and interleaved Float32 PCM buffers and drives zero-signal watchdog")
    func handleTapBufferInterleavedAndNonInterleaved() async throws {
        // Non-interleaved stereo Float32 buffer
        let nonInterleavedFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let nonInterleavedBuffer = try #require(AVAudioPCMBuffer(
            pcmFormat: nonInterleavedFormat,
            frameCapacity: 4
        ))
        nonInterleavedBuffer.frameLength = 4
        let niData = try #require(nonInterleavedBuffer.floatChannelData)
        niData[0][0] = 0.1; niData[0][1] = 0.2; niData[0][2] = 0.3; niData[0][3] = 0.4
        niData[1][0] = -0.1; niData[1][1] = -0.2; niData[1][2] = -0.3; niData[1][3] = -0.4

        // Interleaved stereo Float32 buffer
        let interleavedFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: true
        ))
        let interleavedBuffer = try #require(AVAudioPCMBuffer(
            pcmFormat: interleavedFormat,
            frameCapacity: 3
        ))
        interleavedBuffer.frameLength = 3
        let iData = try #require(interleavedBuffer.floatChannelData)
        let expectedInterleaved: [Float] = [0.25, -0.25, 0.5, -0.5, 0.75, -0.75]
        for (idx, val) in expectedInterleaved.enumerated() {
            iData[0][idx] = val
        }

        // Verify direct extractSamples on both non-interleaved and interleaved buffers.
        let niExtracted = try #require(MicrophoneCapture.extractSamples(from: nonInterleavedBuffer))
        #expect(niExtracted.batch.isInterleaved == false)
        #expect(niExtracted.batch.channelCount == 2)
        #expect(niExtracted.batch.sampleRate == 48_000)
        #expect(niExtracted.batch.samples == [0.1, 0.2, 0.3, 0.4, -0.1, -0.2, -0.3, -0.4])
        #expect(abs(niExtracted.peakMagnitude - 0.4) < 1e-5)

        let iExtracted = try #require(MicrophoneCapture.extractSamples(from: interleavedBuffer))
        #expect(iExtracted.batch.isInterleaved == true)
        #expect(iExtracted.batch.channelCount == 2)
        #expect(iExtracted.batch.sampleRate == 48_000)
        #expect(iExtracted.batch.samples == expectedInterleaved)
        #expect(abs(iExtracted.peakMagnitude - 0.75) < 1e-5)

        // Verify AudioResampler can consume both extracted batches cleanly.
        let resampler = AudioResampler(targetSampleRate: 48_000)
        let niMono = resampler.toTargetMono(batch: niExtracted.batch)
        #expect(niMono.count == 4)
        #expect(niMono.allSatisfy { abs($0) < 1e-6 })

        let iMono = resampler.toTargetMono(batch: iExtracted.batch)
        #expect(iMono.count == 3)
        #expect(iMono.allSatisfy { abs($0) < 1e-6 })

        // Verify end-to-end handleTapBuffer delivery and zero-signal watchdog trigger + recovery.
        let collectedBatches = OSAllocatedUnfairLock(initialState: [RawAudioFrameBatch]())
        let collectedWarnings = OSAllocatedUnfairLock(initialState: [AudioCaptureWarning]())
        let mic = MicrophoneCapture(watchdogThresholdSec: 0.15)
        mic.startSimulatedSessionForTesting(
            deviceName: "BlackHole 2ch",
            onSamples: { batch in
                collectedBatches.withLock { $0.append(batch) }
            },
            onWarning: { warning in
                collectedWarnings.withLock { $0.append(warning) }
            }
        )
        #expect(mic.activeDeviceName == "BlackHole 2ch")

        // Feed an all-zero buffer: should NOT prevent watchdog firing.
        let zeroBuffer = try #require(AVAudioPCMBuffer(pcmFormat: nonInterleavedFormat, frameCapacity: 4))
        zeroBuffer.frameLength = 4
        if let zData = zeroBuffer.floatChannelData {
            for ch in 0..<2 {
                for i in 0..<4 { zData[ch][i] = 0 }
            }
        }
        mic.handleTapBuffer(zeroBuffer)
        for _ in 0..<60 {
            if collectedWarnings.withLock({ $0.count }) >= 1 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let firstWarnings = collectedWarnings.withLock { $0 }
        #expect(firstWarnings.count == 1)
        if case .microphoneZeroSignal(let devName, let seconds, let suggestion) = firstWarnings.first {
            #expect(devName == "BlackHole 2ch")
            #expect(seconds >= 0.15)
            #expect(suggestion.contains("BlackHole 2ch"))
            #expect(suggestion.contains("setup-signing.sh"))
        } else {
            Issue.record("Expected .microphoneZeroSignal warning")
        }

        // Feed non-zero interleaved & non-interleaved buffers: resets zero-signal warning flag and emits batches.
        mic.handleTapBuffer(nonInterleavedBuffer)
        mic.handleTapBuffer(interleavedBuffer)
        let batches = collectedBatches.withLock { $0 }
        #expect(batches.count == 3)
        #expect(batches[1].isInterleaved == false)
        #expect(batches[2].isInterleaved == true)

        // Since non-zero signal reset zeroSignalWarningSent, staying silent again triggers a second warning.
        for _ in 0..<60 {
            if collectedWarnings.withLock({ $0.count }) >= 2 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(collectedWarnings.withLock { $0.count } == 2)

        await mic.stop()
        #expect(mic.activeDeviceName == "")
    }

    @Test("AudioPipelineConfiguration defaults preferredMicrophoneUID and idle switchMicrophone succeeds without opening hardware")
    func audioPipelineSwitchMicrophoneWhenIdle() async throws {
        let cfg = AudioPipelineConfiguration()
        #expect(cfg.preferredMicrophoneUID == "")

        let pipeline = AudioPipeline(config: cfg)
        try await pipeline.switchMicrophone(preferredUID: "BuiltInMicrophoneDevice")
        // Stopping an idle pipeline after updating preferredUID remains clean and safe.
        await pipeline.stop()
    }

    @Test("MicrophoneCapture skips redundant CurrentDevice binding on default input and ignores benign config changes while running")
    func testMicrophoneCaptureRestartLoopGuards() {
        #expect(MicrophoneCapture.shouldBindExplicitAudioDevice(
            preferredUID: nil,
            resolvedIsDefault: true,
            didFallbackToDefault: false
        ) == false)
        #expect(MicrophoneCapture.shouldBindExplicitAudioDevice(
            preferredUID: "",
            resolvedIsDefault: false,
            didFallbackToDefault: false
        ) == false)
        #expect(MicrophoneCapture.shouldBindExplicitAudioDevice(
            preferredUID: "BuiltInMicrophoneDevice",
            resolvedIsDefault: true,
            didFallbackToDefault: false
        ) == false)
        #expect(MicrophoneCapture.shouldBindExplicitAudioDevice(
            preferredUID: "MissingDeviceUID",
            resolvedIsDefault: false,
            didFallbackToDefault: true
        ) == false)
        #expect(MicrophoneCapture.shouldBindExplicitAudioDevice(
            preferredUID: "USB_Mic_UID",
            resolvedIsDefault: false,
            didFallbackToDefault: false
        ) == true)

        // Benign config change while engine is still running with unchanged format -> MUST NOT restart
        #expect(MicrophoneCapture.shouldRestartForConfigurationChange(
            isEngineRunning: true,
            activeSampleRate: 48_000,
            activeChannelCount: 1,
            currentSampleRate: 48_000,
            currentChannelCount: 1
        ) == false)

        // Engine actually stopped -> MUST restart
        #expect(MicrophoneCapture.shouldRestartForConfigurationChange(
            isEngineRunning: false,
            activeSampleRate: 48_000,
            activeChannelCount: 1,
            currentSampleRate: 48_000,
            currentChannelCount: 1
        ) == true)

        // Sample rate or channel count changed -> MUST restart
        #expect(MicrophoneCapture.shouldRestartForConfigurationChange(
            isEngineRunning: true,
            activeSampleRate: 48_000,
            activeChannelCount: 1,
            currentSampleRate: 16_000,
            currentChannelCount: 1
        ) == true)
        #expect(MicrophoneCapture.shouldRestartForConfigurationChange(
            isEngineRunning: true,
            activeSampleRate: 48_000,
            activeChannelCount: 1,
            currentSampleRate: 48_000,
            currentChannelCount: 2
        ) == true)
    }

    // MARK: - Batch 2.4: Audio Pipeline Decoupling, Drop Telemetry & Process Tap Watchdog

    @Test("AudioCaptureWarning.audioFramesDropped formats track, count, and estimated duration")
    func testAudioCaptureWarningFramesDroppedFormatting() {
        let remoteWarning = AudioCaptureWarning.audioFramesDropped(
            track: .remote,
            droppedCount: 5,
            estimatedSeconds: 1.26
        )
        #expect(remoteWarning.message == "对方音频缓冲发生丢包（累计 5 次，约 1.3 秒），系统负载较高或磁盘繁忙")

        let meWarning = AudioCaptureWarning.audioFramesDropped(
            track: .me,
            droppedCount: 3,
            estimatedSeconds: 0.44
        )
        #expect(meWarning.message == "我音频缓冲发生丢包（累计 3 次，约 0.4 秒），系统负载较高或磁盘繁忙")
    }

    @Test("AudioPipeline decouples slow onChunk consumer from ingest and drains all queued chunks on stop")
    func testAudioPipelineDecoupledChunkDeliveryAndStopDrain() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-b24-decouple-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let delivered = OSAllocatedUnfairLock(initialState: [AudioChunkPayload]())

        let pipeline = AudioPipeline()
        var vadCfg = EnergyVADConfiguration()
        vadCfg.minSpeechDurationSec = 0.25
        vadCfg.minChunkBeforeSilenceSplitSec = 0.30
        vadCfg.silenceSplitDurationSec = 0.20

        let config = AudioPipelineConfiguration(
            recordingMode: .micOnly,
            captureEngine: .processTap,
            audioFormat: .wav,
            vadConfig: vadCfg
        )

        try await pipeline.startWithoutHardware(
            chunksDirectory: tmpDir,
            config: config,
            onChunk: { payload in
                // Deliberately slow consumer (80ms per chunk) simulating busy UI / network handoff.
                try? await Task.sleep(nanoseconds: 80_000_000)
                delivered.withLock { $0.append(payload) }
            }
        )

        let speech = (0..<5_600).map { i in
            Float(0.25 * sin(2.0 * Double.pi * 440.0 * Double(i) / 16_000.0))
        }
        let silence = [Float](repeating: 0.0, count: 4_000)
        let speechBatch = RawAudioFrameBatch(samples: speech, sampleRate: 16_000, channelCount: 1, isInterleaved: false)
        let silenceBatch = RawAudioFrameBatch(samples: silence, sampleRate: 16_000, channelCount: 1, isInterleaved: false)

        // Emit 4 complete utterances during ingest (4 * 80ms = 320ms if onChunk blocked ingest),
        // plus 1 trailing utterance flushed only during stop().
        let t0 = ProcessInfo.processInfo.systemUptime
        for _ in 0..<4 {
            await pipeline.ingest(batch: speechBatch, track: .me)
            await pipeline.ingest(batch: silenceBatch, track: .me)
        }
        await pipeline.ingest(batch: speechBatch, track: .me)
        let ingestElapsed = ProcessInfo.processInfo.systemUptime - t0

        // ingest() must NOT block waiting for 4 * 80ms = 320ms of onChunk sleeps.
        #expect(ingestElapsed < 0.24)
        let deliveredBeforeStop = delivered.withLock { $0.count }
        #expect(deliveredBeforeStop < 4)

        // stop() must flush the trailing utterance and drain ALL 5 queued chunks before returning.
        await pipeline.stop()

        let finalChunks = delivered.withLock { $0 }
        #expect(finalChunks.count == 5)
        #expect(finalChunks.map(\.sequence) == [1, 2, 3, 4, 5])
        for payload in finalChunks {
            #expect(FileManager.default.fileExists(atPath: payload.fileURL.path))
        }
    }

    @Test("AudioPipeline droppedAudioStats starts at zero, tracks DropTracker counts, throttles warnings, and observes real AsyncStream overflow")
    func testAudioPipelineDropTelemetryAndStats() async throws {
        let pipeline = AudioPipeline()

        // 1. Fresh pipeline starts at zero drops across all tracks.
        let initial = await pipeline.droppedAudioStats()
        #expect(initial.ingestDroppedByTrack.isEmpty)
        #expect(initial.droppedDurationByTrack.isEmpty)
        #expect(initial.livePCMDroppedByTrack.isEmpty)

        // 2. DropTracker tracks per-track counts, estimated durations, and 15s warning throttling.
        let tracker = await pipeline.dropTrackerForTesting
        // 48 kHz stereo, 4800 samples => 4800 / (48000 * 2) = 0.05s per batch.
        let stereoBatch = RawAudioFrameBatch(
            samples: [Float](repeating: 0.1, count: 4_800),
            sampleRate: 48_000,
            channelCount: 2,
            isInterleaved: true
        )
        let t0 = Date(timeIntervalSince1970: 1_000)

        #expect(tracker.recordIngestDrop(track: .remote, batch: stereoBatch, now: t0) == nil)
        #expect(tracker.recordIngestDrop(track: .remote, batch: stereoBatch, now: t0.addingTimeInterval(1)) == nil)

        let thirdWarning = tracker.recordIngestDrop(track: .remote, batch: stereoBatch, now: t0.addingTimeInterval(2))
        if case .audioFramesDropped(let track, let count, let sec) = thirdWarning {
            #expect(track == .remote)
            #expect(count == 3)
            #expect(abs(sec - 0.15) < 1e-9)
        } else {
            Issue.record("Expected .audioFramesDropped warning on 3rd remote drop")
        }

        // Throttled within 15s cooldown window.
        #expect(tracker.recordIngestDrop(track: .remote, batch: stereoBatch, now: t0.addingTimeInterval(10)) == nil)

        // Fires again once >= 15s elapsed since last warning (t0 + 2s -> t0 + 17.5s).
        let fifthWarning = tracker.recordIngestDrop(track: .remote, batch: stereoBatch, now: t0.addingTimeInterval(17.5))
        if case .audioFramesDropped(let track, let count, let sec) = fifthWarning {
            #expect(track == .remote)
            #expect(count == 5)
            #expect(abs(sec - 0.25) < 1e-9)
        } else {
            Issue.record("Expected throttled warning to re-fire after 15s cooldown")
        }

        // Independent per-track tracking for .me.
        #expect(tracker.recordIngestDrop(track: .me, batch: stereoBatch, now: t0.addingTimeInterval(3)) == nil)
        #expect(tracker.recordIngestDrop(track: .me, batch: stereoBatch, now: t0.addingTimeInterval(4)) == nil)
        let meWarning = tracker.recordIngestDrop(track: .me, batch: stereoBatch, now: t0.addingTimeInterval(5))
        if case .audioFramesDropped(let track, let count, let sec) = meWarning {
            #expect(track == .me)
            #expect(count == 3)
            #expect(abs(sec - 0.15) < 1e-9)
        } else {
            Issue.record("Expected independent .audioFramesDropped warning on 3rd me drop")
        }

        tracker.recordLivePCMDrop(track: .me)
        tracker.recordLivePCMDrop(track: .me)
        tracker.recordChunkPayloadDrop(track: .remote)

        let stats = await pipeline.droppedAudioStats()
        #expect(stats.ingestDroppedByTrack[.remote] == 5)
        #expect(stats.ingestDroppedByTrack[.me] == 3)
        #expect(abs((stats.droppedDurationByTrack[.remote] ?? 0) - 0.25) < 1e-9)
        #expect(abs((stats.droppedDurationByTrack[.me] ?? 0) - 0.15) < 1e-9)
        #expect(stats.livePCMDroppedByTrack[.me] == 2)
        #expect(tracker.snapshot().droppedChunkPayloads[.remote] == 1)

        // 3. Real AsyncStream(.bufferingNewest(2)) overflow via AudioPipeline.yieldToIngest.
        let (stream, cont) = AsyncStream<(SpeakerTrack, RawAudioFrameBatch, TimeInterval)>.makeStream(
            bufferingPolicy: .bufferingNewest(2)
        )
        defer { cont.finish(); _ = stream }
        let overflowTracker = AudioPipeline.DropTracker()
        let overflowWarnings = OSAllocatedUnfairLock(initialState: [AudioCaptureWarning]())
        for idx in 0..<5 {
            AudioPipeline.yieldToIngest(
                continuation: cont,
                dropTracker: overflowTracker,
                track: .remote,
                batch: stereoBatch,
                uptime: Double(idx)
            ) { warning in
                overflowWarnings.withLock { $0.append(warning) }
            }
        }
        let overflowSnap = overflowTracker.snapshot()
        #expect(overflowSnap.droppedIngestBatches[.remote] == 3)
        #expect(abs((overflowSnap.droppedDurationSec[.remote] ?? 0) - 0.15) < 1e-9)
        #expect(overflowWarnings.withLock { $0.count } == 1)

        // 4. Starting a fresh pipeline run resets drop telemetry to zero and records livePCM overflow cleanly.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-b24-livepcm-drop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try await pipeline.startWithoutHardware(
            chunksDirectory: tmpDir,
            config: AudioPipelineConfiguration(recordingMode: .micOnly, audioFormat: .wav),
            onChunk: { _ in },
            onLivePCM: { _, _, _ in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        )
        let resetStats = await pipeline.droppedAudioStats()
        #expect(resetStats.ingestDroppedByTrack.isEmpty)
        #expect(resetStats.livePCMDroppedByTrack.isEmpty)

        // Exceed livePCMContinuation's bufferingNewest(64) capacity while onLivePCM is blocked.
        let tinyBatch = RawAudioFrameBatch(
            samples: [Float](repeating: 0.0, count: 160),
            sampleRate: 16_000,
            channelCount: 1,
            isInterleaved: false
        )
        for _ in 0..<80 {
            await pipeline.ingest(batch: tinyBatch, track: .me)
        }
        let afterOverflow = await pipeline.droppedAudioStats()
        #expect((afterOverflow.livePCMDroppedByTrack[.me] ?? 0) > 0)
        await pipeline.stop()
    }

    @Test("CoreAudioProcessTapCapture watchdog suppresses false permission warnings after real signal has flowed")
    func coreAudioProcessTapWatchdogSuppressesFalseWarningsAfterRealSignal() async throws {
        // 1. Deterministic evaluation of watchdog state machine.
        let warnings = OSAllocatedUnfairLock(initialState: [AudioCaptureWarning]())
        let capture = CoreAudioProcessTapCapture(watchdogThresholdSec: 8.0)
        capture.startSimulatedSessionForTesting(
            onWarning: { warning in
                warnings.withLock { $0.append(warning) }
            },
            startWatchdog: false
        )

        let t0 = Date()
        // All-zero and sub-threshold (rms <= 1e-6) frames must NOT mark hasEverSeenNonZeroSignal.
        capture.observeSamples([0, 0, 0, 0], now: t0.addingTimeInterval(1.0))
        capture.observeSamples([1e-7, -1e-7, 1e-7, -1e-7], now: t0.addingTimeInterval(2.0))

        let beforeThreshold = capture.evaluateZeroRMSWatchdog(now: t0.addingTimeInterval(4.0))
        #expect(beforeThreshold.shouldStopWatchdog == false)
        #expect(beforeThreshold.warningCallback == nil)

        // Never saw real audio for >= 8s => must trigger permission warning once.
        let atThreshold = capture.evaluateZeroRMSWatchdog(now: t0.addingTimeInterval(8.5))
        #expect(atThreshold.shouldStopWatchdog == false)
        #expect(atThreshold.warningCallback != nil)

        // Repeated checks while still silent must not spam duplicate warnings.
        let afterAlreadyWarned = capture.evaluateZeroRMSWatchdog(now: t0.addingTimeInterval(12.0))
        #expect(afterAlreadyWarned.warningCallback == nil)

        // Once real audio arrives (rms > 1e-6), recovery warning fires and hasEverSeenNonZeroSignal becomes true.
        capture.observeSamples([0.2, -0.2, 0.2, -0.2], now: t0.addingTimeInterval(13.0))
        let recordedWarnings = warnings.withLock { $0 }
        #expect(recordedWarnings == [.captureRecovered(engine: .processTap)])

        // Subsequent mid-meeting silence gap (> 8s) must NEVER trigger systemAudioZeroSignal again!
        let duringMidMeetingSilence = capture.evaluateZeroRMSWatchdog(now: t0.addingTimeInterval(35.0))
        #expect(duringMidMeetingSilence.shouldStopWatchdog == true)
        #expect(duringMidMeetingSilence.warningCallback == nil)

        // 2. End-to-end live async watchdog task: real audio right away => zero false warnings across silence gap.
        let liveWarnings = OSAllocatedUnfairLock(initialState: [AudioCaptureWarning]())
        let liveCapture = CoreAudioProcessTapCapture(watchdogThresholdSec: 0.15)
        liveCapture.startSimulatedSessionForTesting(
            onWarning: { warning in
                liveWarnings.withLock { $0.append(warning) }
            },
            startWatchdog: true
        )
        // Confirm real system audio immediately, then stay completely silent past threshold.
        liveCapture.observeSamples([0.15, -0.15, 0.15, -0.15])
        try await Task.sleep(nanoseconds: 280_000_000)
        #expect(liveWarnings.withLock { $0 }.isEmpty)

        // Restarting a fresh session resets hasEverSeenNonZeroSignal to false, so all-zero startup warns once,
        // recovers when real audio arrives, and never re-warns on subsequent silence.
        liveCapture.startSimulatedSessionForTesting(
            onWarning: { warning in
                liveWarnings.withLock { $0.append(warning) }
            },
            startWatchdog: true
        )
        try await Task.sleep(nanoseconds: 280_000_000)
        let afterInitialZero = liveWarnings.withLock { $0 }
        #expect(afterInitialZero.count == 1)
        if case .systemAudioZeroSignal = afterInitialZero.first {
            // Expected
        } else {
            Issue.record("Expected initial .systemAudioZeroSignal when never saw non-zero signal")
        }

        liveCapture.observeSamples([0.2, -0.2, 0.2, -0.2])
        try await Task.sleep(nanoseconds: 280_000_000)
        let afterRecoveryAndSilence = liveWarnings.withLock { $0 }
        #expect(afterRecoveryAndSilence.count == 2)
        #expect(afterRecoveryAndSilence[1] == .captureRecovered(engine: .processTap))

        await liveCapture.stop()
        await capture.stop()
    }

    // MARK: - QianwenOfflineParser Dual-End Word-Level Reference Clipping (Codex F1)

    @Test("QianwenOfflineParser preserves originalSequence, clips words strictly to [minStartMs, maxEndMs], and drops boundary-crossing wordless paragraphs")
    func qianwenOfflineParserDualEndClipping() throws {
        // Construct an audioGet payload with 5 paragraphs (deliberately unsorted to verify chronological originalSequence 1...5):
        // Seq 1 (0s–8s): completely before minStartMs=20_000 -> dropped
        // Seq 2 (10s–25s, word-level): spans minStartMs=20_000 -> only words with startMs >= 20_000 survive!
        //   - word A: 10_000–15_000 ("前半句") -> dropped (startMs < 20_000)
        //   - word B: 19_500–20_500 ("跨界词") -> dropped (startMs < 20_000, zero bleeding!)
        //   - word C: 20_000–22_000 ("精确保留一") -> kept
        //   - word D: 22_100–24_900 ("精确保留二") -> kept
        // Seq 3 (26s–35s, wordless): completely inside [20_000, 40_000] -> kept with originalSequence = 3
        // Seq 4 (36s–44s, wordless): crosses maxEndMs=40_000 -> strictly excluded!
        // Seq 5 (38s–46s, word-level): crosses maxEndMs=40_000 -> only words with endMs <= 40_000 survive!
        //   - word X: 38_000–39_800 ("尾段保留") -> kept
        //   - word Y: 39_900–40_200 ("超界尾词") -> dropped (endMs > 40_000)
        //   - word Z: 41_000–46_000 ("窗外尾句") -> dropped
        let payloadJSON = """
        {
          "data": {
            "transfer_task": {
              "transfer_info": {
                "paragraphs": [
                  {
                    "paragraph_id": "p_span_start",
                    "speaker_id": "2",
                    "word_first_start": 10000,
                    "word_last_end": 25000,
                    "words": [
                      { "start": 10000, "end": 15000, "text": "前半句" },
                      { "start": 19500, "end": 20500, "text": "跨界词" },
                      { "start": 20000, "end": 22000, "text": "精确保留一" },
                      { "start": 22100, "end": 24900, "text": "精确保留二" }
                    ]
                  },
                  {
                    "paragraph_id": "p_early",
                    "speaker_id": "1",
                    "start": 0,
                    "end": 8000,
                    "text": "开场白完全在窗口前"
                  },
                  {
                    "paragraph_id": "p_wordless_inside",
                    "speaker_id": "1",
                    "start": 26000,
                    "end": 35000,
                    "text": "无词级时间戳但完整在窗内"
                  },
                  {
                    "paragraph_id": "p_wordless_cross_end",
                    "speaker_id": "2",
                    "start": 36000,
                    "end": 44000,
                    "text": "无词级时间戳且跨越右边界"
                  },
                  {
                    "paragraph_id": "p_span_end",
                    "speaker_id": "3",
                    "word_first_start": 38000,
                    "word_last_end": 46000,
                    "words": [
                      { "start": 38000, "end": 39800, "text": "尾段保留" },
                      { "start": 39900, "end": 40200, "text": "超界尾词" },
                      { "start": 41000, "end": 46000, "text": "窗外尾句" }
                    ]
                  }
                ]
              }
            }
          }
        }
        """
        let data = Data(payloadJSON.utf8)

        // 1. Full unclipped parse assigns originalSequence 1...5 in chronological order.
        let full = try QianwenOfflineParser.parseAudioGet(data: data).paragraphs
        #expect(full.count == 5)
        #expect(full.map(\.paragraphId) == [
            "p_early",
            "p_span_start",
            "p_wordless_inside",
            "p_wordless_cross_end",
            "p_span_end"
        ])
        #expect(full.map(\.originalSequence) == [1, 2, 3, 4, 5])

        // 2. minStartMs = 20_000 only: trims p_span_start to words with startMs >= 20_000.
        let minOnly = try QianwenOfflineParser.parseAudioGet(data: data, minStartMs: 20_000).paragraphs
        #expect(minOnly.count == 4)
        #expect(minOnly[0].paragraphId == "p_span_start")
        #expect(minOnly[0].originalSequence == 2)
        #expect(minOnly[0].text == "精确保留一精确保留二")
        #expect(minOnly[0].startMs == 20_000)
        #expect(minOnly[0].endMs == 24_900)

        // 3. Dual-end [20_000, 40_000]: trims both ends, drops wordless boundary-crossing paragraph p_wordless_cross_end, preserves originalSequence!
        let dualClipped = try QianwenOfflineParser.parseAudioGet(
            data: data,
            minStartMs: 20_000,
            maxEndMs: 40_000
        ).paragraphs

        #expect(dualClipped.count == 3)

        #expect(dualClipped[0].paragraphId == "p_span_start")
        #expect(dualClipped[0].originalSequence == 2)
        #expect(dualClipped[0].text == "精确保留一精确保留二")
        #expect(dualClipped[0].startMs == 20_000)
        #expect(dualClipped[0].endMs == 24_900)

        #expect(dualClipped[1].paragraphId == "p_wordless_inside")
        #expect(dualClipped[1].originalSequence == 3)
        #expect(dualClipped[1].text == "无词级时间戳但完整在窗内")
        #expect(dualClipped[1].startMs == 26_000)
        #expect(dualClipped[1].endMs == 35_000)

        #expect(dualClipped[2].paragraphId == "p_span_end")
        #expect(dualClipped[2].originalSequence == 5)
        #expect(dualClipped[2].text == "尾段保留")
        #expect(dualClipped[2].startMs == 38_000)
        #expect(dualClipped[2].endMs == 39_800)

        // 4. Wordless paragraph crossing minStartMs is also strictly excluded.
        let wordlessCrossStartPayload = Data("""
        {
          "paragraphs": [
            { "paragraph_id": "w_cross_min", "start": 10000, "end": 25000, "text": "无词级跨左界" },
            { "paragraph_id": "w_exact_in", "start": 20000, "end": 25000, "text": "无词级刚好在界内" }
          ]
        }
        """.utf8)
        let wordlessClipped = try QianwenOfflineParser.parseAudioGet(
            data: wordlessCrossStartPayload,
            minStartMs: 20_000,
            maxEndMs: 25_000
        ).paragraphs
        #expect(wordlessClipped.count == 1)
        #expect(wordlessClipped[0].paragraphId == "w_exact_in")
        #expect(wordlessClipped[0].originalSequence == 2)
    }

    @Test("QianwenOfflineParagraph decodes legacy JSON without originalSequence")
    func qianwenOfflineParagraphCodableBackwardsCompatibility() throws {
        let legacyJSON = Data("""
        {"paragraphId":"p1","speakerId":"1","startMs":1000,"endMs":2500,"text":"旧格式段落"}
        """.utf8)
        let decoded = try JSONDecoder().decode(QianwenOfflineParagraph.self, from: legacyJSON)
        #expect(decoded.paragraphId == "p1")
        #expect(decoded.originalSequence == nil)

        let withSeq = QianwenOfflineParagraph(
            paragraphId: "p2",
            speakerId: "2",
            startMs: 3000,
            endMs: 4500,
            text: "带序号段落",
            originalSequence: 7
        )
        let data = try JSONEncoder().encode(withSeq)
        let roundTripped = try JSONDecoder().decode(QianwenOfflineParagraph.self, from: data)
        #expect(roundTripped == withSeq)
        #expect(roundTripped.originalSequence == 7)
    }
}
