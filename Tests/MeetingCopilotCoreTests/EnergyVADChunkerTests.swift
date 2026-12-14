import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("EnergyVADChunker")
struct EnergyVADChunkerTests {
    private let sampleRate: Double = 16_000.0

    private func makeSineSpeech(seconds: Double, amplitude: Float = 0.25) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { i in
            amplitude * sin(Float(i) * 2.0 * .pi * 440.0 / Float(sampleRate))
        }
    }

    private func makeSilence(seconds: Double) -> [Float] {
        [Float](repeating: 0.0, count: Int(seconds * sampleRate))
    }

    private var legacyConfig: EnergyVADConfiguration {
        EnergyVADConfiguration(
            minSpeechDurationSec: 1.2,
            minChunkBeforeSilenceSplitSec: 3.0,
            silenceSplitDurationSec: 0.85,
            maxChunkDurationSec: 25.0,
            overlapDurationSec: 0.6,
            initialNoiseFloorRMS: 0.004,
            speechThresholdMultiplier: 2.8,
            minSpeechRMS: 0.012
        )
    }

    @Test("Splits speech on silence pause after >= 3s speech (legacy config)")
    func splitsOnSilencePause() {
        var chunker = EnergyVADChunker(track: .remote, config: legacyConfig)
        let samples = makeSilence(seconds: 0.5)
            + makeSineSpeech(seconds: 3.5)
            + makeSilence(seconds: 1.0)

        let chunks = chunker.append(samples: samples)
        #expect(chunks.count == 1)
        if let first = chunks.first {
            #expect(first.track == .remote)
            #expect(first.speechDurationSec >= 3.0)
            #expect(first.endOffsetSec > first.startOffsetSec)
        }
    }

    @Test("Discards brief noise bursts shorter than minSpeechDurationSec")
    func discardsShortNoiseBurst() {
        var chunker = EnergyVADChunker(track: .me)
        let samples = makeSilence(seconds: 0.4)
            + makeSineSpeech(seconds: 0.4, amplitude: 0.2)
            + makeSilence(seconds: 1.5)

        let chunks = chunker.append(samples: samples)
        #expect(chunks.isEmpty)
        #expect(chunker.flush() == nil)
    }

    @Test("Hard-cuts continuous speech at maxChunkDurationSec with 0.6s overlap (25s legacy config)")
    func hardCutWithOverlap() {
        var chunker = EnergyVADChunker(track: .remote, config: legacyConfig)
        let speech = makeSineSpeech(seconds: 28.0)

        let chunks = chunker.append(samples: speech)
        #expect(chunks.count == 1)
        let first = chunks[0]
        #expect(abs((first.endOffsetSec - first.startOffsetSec) - 25.0) < 0.1)

        // Flush remaining ~3s + 0.6s overlap
        let tail = chunker.flush()
        #expect(tail != nil)
        if let second = tail {
            let overlap = first.endOffsetSec - second.startOffsetSec
            #expect(overlap >= 0.55 && overlap <= 0.65)
            #expect(second.speechDurationSec >= 2.5)
        }
    }

    @Test("Flush drains trailing speech cleanly on stop")
    func flushDrainsTrailingSpeech() {
        var chunker = EnergyVADChunker(track: .me)
        let emitted = chunker.append(samples: makeSineSpeech(seconds: 2.0))
        #expect(emitted.isEmpty)

        let flushed = chunker.flush()
        #expect(flushed != nil)
        #expect((flushed?.speechDurationSec ?? 0) >= 1.9)
        #expect(chunker.flush() == nil)
    }

    @Test("Preserves initialOffsetSec when resuming after a pause")
    func preservesInitialOffsetOnResume() {
        var chunker = EnergyVADChunker(track: .me, initialOffsetSec: 900.0)
        var emitted = chunker.append(samples: makeSineSpeech(seconds: 3.5))
        emitted.append(contentsOf: chunker.append(samples: makeSilence(seconds: 1.2)))

        #expect(emitted.count == 1)
        if let first = emitted.first {
            #expect(first.startOffsetSec >= 900.0)
            #expect(first.endOffsetSec > 903.0)
        }
    }

    @Test("Anchors chunk timestamps to wall-clock batchEndOffsetSec despite 30s startup delay or capture gaps")
    func wallClockAnchoringIgnoresStartupDelay() {
        var chunker = EnergyVADChunker(track: .remote, initialOffsetSec: 0.0)
        // Simulate remote audio staying idle for 30s (e.g. kAudioAggregateDeviceTapAutoStartKey wait),
        // then delivering 3.5s speech + 1.0s silence in 100ms batches from t=30.0s to t=34.5s.
        let speech = makeSineSpeech(seconds: 3.5)
        let silence = makeSilence(seconds: 1.0)
        let allSamples = speech + silence
        let batchSize = Int(0.1 * sampleRate)

        var emitted: [VADChunkOutput] = []
        var cursor = 0
        var batchIndex = 1
        while cursor < allSamples.count {
            let end = min(allSamples.count, cursor + batchSize)
            let batch = Array(allSamples[cursor..<end])
            let batchEndOffset = 30.0 + Double(batchIndex) * 0.1
            emitted.append(contentsOf: chunker.append(samples: batch, batchEndOffsetSec: batchEndOffset))
            cursor = end
            batchIndex += 1
        }

        #expect(emitted.count == 1)
        if let first = emitted.first {
            #expect(first.startOffsetSec >= 29.0)
            #expect(first.startOffsetSec <= 30.5)
            #expect(first.endOffsetSec >= 33.2)
        }
    }

    @Test("StatefulAudioResampler preserves fractional phase across buffers with zero cumulative drift")
    func statefulResamplerZeroDrift() {
        var resampler = StatefulAudioResampler(targetSampleRate: 16_000.0)
        let srcRate = 44_100.0
        let bufferFrames = 512
        let bufferCount = 200

        var totalOutputSamples = 0
        for _ in 0..<bufferCount {
            let input = [Float](repeating: 0.1, count: bufferFrames)
            let out = resampler.toTargetMono(
                samples: input,
                sourceSampleRate: srcRate,
                channelCount: 1,
                isInterleaved: true
            )
            totalOutputSamples += out.count
        }

        let expected = Double(bufferFrames * bufferCount) * (16_000.0 / srcRate)
        #expect(abs(Double(totalOutputSamples) - expected) <= 2.0)
    }

    @Test("Preserves short continuation tail speech after a 25s hard-cut on both flush and silence pause")
    func preservesShortTailAfterHardCut() {
        // Case 1: 25.0s continuous speech (triggers hard-cut) + 0.8s continuation speech + flush()
        var chunkerFlush = EnergyVADChunker(track: .me, config: legacyConfig)
        let hardCutChunks = chunkerFlush.append(samples: makeSineSpeech(seconds: 25.8))
        #expect(hardCutChunks.count == 1)
        let tailFlush = chunkerFlush.flush()
        #expect(tailFlush != nil)
        #expect((tailFlush?.speechDurationSec ?? 0) >= 0.7)

        // Case 2: 25.0s continuous speech + 0.8s continuation speech + 1.2s silence pause
        var chunkerSilence = EnergyVADChunker(track: .remote, config: legacyConfig)
        var emitted = chunkerSilence.append(samples: makeSineSpeech(seconds: 25.8))
        emitted.append(contentsOf: chunkerSilence.append(samples: makeSilence(seconds: 1.2)))
        #expect(emitted.count == 2)
        #expect(emitted[1].speechDurationSec >= 0.7)
    }

    @Test("Responsive defaults detect softer 0.007 RMS speech and short 0.8s utterances cleanly")
    func responsiveDefaultsDetectSoftAndShortUtterances() {
        var chunker = EnergyVADChunker(track: .remote)
        #expect(chunker.config.minSpeechDurationSec == 0.55)
        #expect(chunker.config.minChunkBeforeSilenceSplitSec == 1.5)
        #expect(chunker.config.silenceSplitDurationSec == 0.90)
        #expect(chunker.config.softMaxChunkDurationSec == 12.0)
        #expect(chunker.config.softSilenceSplitDurationSec == 0.28)
        #expect(chunker.config.maxChunkDurationSec == 20.0)
        #expect(chunker.config.speechThresholdMultiplier == 2.3)
        #expect(chunker.config.minSpeechRMS == 0.0055)

        // Sine wave with RMS ~= 0.007 (amplitude = 0.007 * sqrt(2) ~= 0.0099)
        let softAmplitude: Float = 0.007 * sqrt(2.0)
        let softSpeech = makeSineSpeech(seconds: 0.8, amplitude: softAmplitude)
        let samples = makeSilence(seconds: 0.6)
            + softSpeech
            + makeSilence(seconds: 1.4)

        let chunks = chunker.append(samples: samples)
        #expect(chunks.count == 1)
        if let first = chunks.first {
            #expect(first.track == .remote)
            #expect(first.speechDurationSec >= 0.7)
            #expect(first.speechDurationSec <= 0.9)
        }
    }

    @Test("Long continuous speech ignores brief mid-sentence pauses before 12s and splits on clause pause after 12s")
    func softPauseSeekingPreventsMidSentenceCuts() {
        var chunker = EnergyVADChunker(track: .remote)
        // 4s speech + 0.7s thinking pause (< 0.90s -> must NOT split)
        // + 8.5s speech (now > 12s soft ceiling) + 0.32s clause pause (>= 0.28s -> MUST split cleanly here!)
        // + 3.0s remaining speech + 1.0s end pause
        let samples = makeSineSpeech(seconds: 4.0)
            + makeSilence(seconds: 0.7)
            + makeSineSpeech(seconds: 8.5)
            + makeSilence(seconds: 0.32)
            + makeSineSpeech(seconds: 3.0)
            + makeSilence(seconds: 1.0)

        let chunks = chunker.append(samples: samples)
        #expect(chunks.count == 2)
        if chunks.count == 2 {
            // First chunk includes both clauses before the 0.32s pause after 12s (~13.2s total).
            #expect(chunks[0].durationSec >= 12.5 && chunks[0].durationSec <= 14.0)
            // Second chunk carries the remaining ~3s clause cleanly.
            #expect(chunks[1].speechDurationSec >= 2.8)
        }
    }

    @Test("Hard-cut prefers an energy valley in the trailing 2s instead of chopping mid-syllable")
    func hardCutPrefersTrailingEnergyValley() {
        var chunker = EnergyVADChunker(track: .remote)
        // 18.8s continuous speech + 0.12s low-energy dip (too short for 0.28s soft pause) + 1.2s continuous speech
        // Total = 20.12s -> triggers 20.0s hard-cut, which should land at the 18.8s–18.92s valley!
        let samples = makeSineSpeech(seconds: 18.8, amplitude: 0.25)
            + makeSineSpeech(seconds: 0.12, amplitude: 0.02)
            + makeSineSpeech(seconds: 1.2, amplitude: 0.25)

        let chunks = chunker.append(samples: samples)
        #expect(chunks.count == 1)
        if let first = chunks.first {
            // Cut should occur around the ~18.9s dip rather than blindly at 20.0s.
            #expect(first.durationSec >= 18.7 && first.durationSec <= 19.1)
        }
        let tail = chunker.flush()
        #expect(tail != nil)
        #expect((tail?.durationSec ?? 0) >= 1.5)
    }
}
