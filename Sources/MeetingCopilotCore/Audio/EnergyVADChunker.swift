import Foundation

public struct EnergyVADConfiguration: Sendable, Equatable {
    public var sampleRate: Double
    public var frameDurationSec: Double
    public var minSpeechDurationSec: Double
    public var minChunkBeforeSilenceSplitSec: Double
    public var silenceSplitDurationSec: Double
    public var softMaxChunkDurationSec: Double
    public var softSilenceSplitDurationSec: Double
    public var maxChunkDurationSec: Double
    public var overlapDurationSec: Double
    public var initialNoiseFloorRMS: Float
    public var speechThresholdMultiplier: Float
    public var minSpeechRMS: Float

    public init(
        sampleRate: Double = 16_000.0,
        frameDurationSec: Double = 0.02,
        minSpeechDurationSec: Double = 0.55,
        minChunkBeforeSilenceSplitSec: Double = 1.5,
        silenceSplitDurationSec: Double = 0.90,
        softMaxChunkDurationSec: Double = 12.0,
        softSilenceSplitDurationSec: Double = 0.28,
        maxChunkDurationSec: Double = 20.0,
        overlapDurationSec: Double = 0.6,
        initialNoiseFloorRMS: Float = 0.004,
        speechThresholdMultiplier: Float = 2.3,
        minSpeechRMS: Float = 0.0055
    ) {
        self.sampleRate = sampleRate
        self.frameDurationSec = frameDurationSec
        self.minSpeechDurationSec = minSpeechDurationSec
        self.minChunkBeforeSilenceSplitSec = minChunkBeforeSilenceSplitSec
        self.silenceSplitDurationSec = silenceSplitDurationSec
        self.softMaxChunkDurationSec = softMaxChunkDurationSec
        self.softSilenceSplitDurationSec = softSilenceSplitDurationSec
        self.maxChunkDurationSec = maxChunkDurationSec
        self.overlapDurationSec = overlapDurationSec
        self.initialNoiseFloorRMS = initialNoiseFloorRMS
        self.speechThresholdMultiplier = speechThresholdMultiplier
        self.minSpeechRMS = minSpeechRMS
    }

    public var frameSampleCount: Int {
        max(1, Int((sampleRate * frameDurationSec).rounded()))
    }

    public var overlapSampleCount: Int {
        max(0, Int((sampleRate * overlapDurationSec).rounded()))
    }
}

public struct VADChunkOutput: Sendable, Equatable {
    public let track: SpeakerTrack
    public let startOffsetSec: Double
    public let endOffsetSec: Double
    public let samples: [Float]
    public let speechDurationSec: Double

    public var durationSec: Double {
        max(0.0, endOffsetSec - startOffsetSec)
    }
}

public struct EnergyVADChunker: Sendable {
    public let track: SpeakerTrack
    public let config: EnergyVADConfiguration

    private var noiseFloor: Float
    private var totalSamplesProcessed: Int64 = 0
    private var residualSamples: [Float] = []

    private var preRollBuffer: [Float] = []
    private var activeBuffer: [Float] = []
    private var inSpeech: Bool = false
    private var continuesFromHardCut: Bool = false
    private var chunkStartOffsetSec: Double = 0.0
    private var lastWallClockFrameEndSec: Double?
    private var speechSamplesInChunk: Int = 0
    private var trailingSilenceSamples: Int = 0

    public init(
        track: SpeakerTrack,
        config: EnergyVADConfiguration = EnergyVADConfiguration(),
        initialOffsetSec: Double = 0.0
    ) {
        self.track = track
        self.config = config
        self.noiseFloor = config.initialNoiseFloorRMS
        self.totalSamplesProcessed = max(0, Int64((initialOffsetSec * config.sampleRate).rounded()))
    }

    public var currentNoiseFloor: Float { noiseFloor }

    public var currentSpeechThreshold: Float {
        max(config.minSpeechRMS, noiseFloor * config.speechThresholdMultiplier)
    }

    public mutating func append(samples: [Float], batchEndOffsetSec: Double? = nil) -> [VADChunkOutput] {
        guard !samples.isEmpty else { return [] }
        residualSamples.append(contentsOf: samples)

        let frameLen = config.frameSampleCount
        var outputs: [VADChunkOutput] = []
        var offset = 0

        while residualSamples.count - offset >= frameLen {
            let frame = Array(residualSamples[offset..<(offset + frameLen)])
            offset += frameLen
            let frameStartSec: Double
            let frameEndSec: Double
            if let batchEndOffsetSec {
                let remainingAfterFrame = residualSamples.count - offset
                frameEndSec = max(0.0, batchEndOffsetSec - Double(remainingAfterFrame) / config.sampleRate)
                frameStartSec = max(0.0, frameEndSec - Double(frame.count) / config.sampleRate)
                totalSamplesProcessed += Int64(frame.count)
                if !inSpeech, let prevEnd = lastWallClockFrameEndSec, frameStartSec - prevEnd > 1.0 {
                    // Clear stale pre-roll collected before a long capture gap/startup delay.
                    preRollBuffer.removeAll(keepingCapacity: true)
                }
                lastWallClockFrameEndSec = frameEndSec
            } else {
                frameStartSec = Double(totalSamplesProcessed) / config.sampleRate
                totalSamplesProcessed += Int64(frame.count)
                frameEndSec = Double(totalSamplesProcessed) / config.sampleRate
            }

            if let chunk = processFrame(frame, frameStartSec: frameStartSec, frameEndSec: frameEndSec) {
                outputs.append(chunk)
            }
        }

        if offset > 0 {
            residualSamples.removeFirst(offset)
        }
        return outputs
    }

    /// Trailing-speech drain invoked on pause/stop so final utterance is not lost.
    public mutating func flush() -> VADChunkOutput? {
        if !residualSamples.isEmpty && inSpeech {
            let frame = residualSamples
            residualSamples.removeAll()
            activeBuffer.append(contentsOf: frame)
            totalSamplesProcessed += Int64(frame.count)
            let rms = AudioResampler.computeRMS(frame)
            if rms >= currentSpeechThreshold {
                speechSamplesInChunk += frame.count
                trailingSilenceSamples = 0
            } else {
                trailingSilenceSamples += frame.count
            }
        } else {
            totalSamplesProcessed += Int64(residualSamples.count)
            residualSamples.removeAll()
        }

        guard inSpeech else {
            resetActiveState()
            return nil
        }

        let speechSec = Double(speechSamplesInChunk) / config.sampleRate
        let requiredSpeechSec = continuesFromHardCut ? min(config.minSpeechDurationSec, 0.25) : config.minSpeechDurationSec
        guard speechSec >= requiredSpeechSec else {
            resetActiveState()
            return nil
        }

        let chunk = buildOutput(from: activeBuffer, startOffsetSec: chunkStartOffsetSec, speechSamples: speechSamplesInChunk)
        resetActiveState()
        return chunk
    }

    // MARK: - Frame State Machine

    private mutating func processFrame(
        _ frame: [Float],
        frameStartSec: Double,
        frameEndSec: Double
    ) -> VADChunkOutput? {
        let rms = AudioResampler.computeRMS(frame)
        let threshold = currentSpeechThreshold
        let isSpeechFrame = rms >= threshold

        // Adapt noise floor slowly during non-speech frames.
        if !isSpeechFrame {
            let updated = 0.95 * noiseFloor + 0.05 * rms
            noiseFloor = min(0.05, max(0.001, updated))
        }

        let overlapLen = config.overlapSampleCount

        if !inSpeech {
            if isSpeechFrame {
                inSpeech = true
                let preRollToUse = preRollBuffer
                activeBuffer = preRollToUse
                activeBuffer.append(contentsOf: frame)
                chunkStartOffsetSec = max(0.0, frameStartSec - Double(preRollToUse.count) / config.sampleRate)
                speechSamplesInChunk = frame.count
                trailingSilenceSamples = 0
                preRollBuffer.removeAll(keepingCapacity: true)
            } else {
                appendToPreRoll(frame, maxCount: overlapLen)
            }
            return nil
        }

        // Currently in speech.
        activeBuffer.append(contentsOf: frame)
        if isSpeechFrame {
            speechSamplesInChunk += frame.count
            trailingSilenceSamples = 0
        } else {
            trailingSilenceSamples += frame.count
        }

        let activeDurationSec = Double(activeBuffer.count) / config.sampleRate
        let speechDurationSec = Double(speechSamplesInChunk) / config.sampleRate
        let trailingSilenceSec = Double(trailingSilenceSamples) / config.sampleRate

        // 1. Soft-pause seeking for long continuous speech: once past `softMaxChunkDurationSec` (default 12s),
        // split cleanly at the first natural clause/breath pause (`softSilenceSplitDurationSec`, default 0.28s)
        // instead of waiting to hard-cut mid-word at `maxChunkDurationSec`.
        if config.softMaxChunkDurationSec > 0,
           config.softMaxChunkDurationSec < config.maxChunkDurationSec,
           config.softSilenceSplitDurationSec > 0,
           activeDurationSec >= config.softMaxChunkDurationSec,
           speechDurationSec >= config.minSpeechDurationSec,
           trailingSilenceSec >= config.softSilenceSplitDurationSec {
            let emitted = emitAndResetAfterSilence(overlapLen: overlapLen)
            return emitted
        }

        // 2. Hard-cut ceiling (default 20.0s): prefer an energy valley in the trailing 2.0s to avoid
        // slicing mid-syllable when a speaker talks non-stop without a clause pause.
        if activeDurationSec >= config.maxChunkDurationSec {
            let cutIndex = findEnergyValleyCutIndex(in: activeBuffer) ?? activeBuffer.count
            let emitSlice = Array(activeBuffer[0..<cutIndex])
            let postCutTail = (cutIndex < activeBuffer.count) ? Array(activeBuffer[cutIndex...]) : []
            let emitSpeechSamples = (cutIndex == activeBuffer.count)
                ? speechSamplesInChunk
                : countSpeechSamples(in: emitSlice, threshold: threshold)
            let emitSpeechSec = Double(emitSpeechSamples) / config.sampleRate
            let emitted: VADChunkOutput?
            if emitSpeechSec >= config.minSpeechDurationSec && !emitSlice.isEmpty {
                emitted = buildOutput(from: emitSlice, startOffsetSec: chunkStartOffsetSec, speechSamples: emitSpeechSamples)
            } else {
                emitted = nil
            }

            let postCutSpeechSamples = countSpeechSamples(in: postCutTail, threshold: threshold)
            let overlapStart = max(0, cutIndex - overlapLen)
            let carry = (overlapLen > 0 && cutIndex > overlapStart)
                ? Array(activeBuffer[overlapStart..<cutIndex]) + postCutTail
                : postCutTail
            if isSpeechFrame || postCutSpeechSamples > 0 {
                // Continue seamlessly into the next chunk starting with overlap + post-cut context.
                activeBuffer = carry
                chunkStartOffsetSec = max(0.0, frameEndSec - Double(carry.count) / config.sampleRate)
                speechSamplesInChunk = postCutSpeechSamples
                trailingSilenceSamples = isSpeechFrame ? 0 : trailingSilenceSamples
                inSpeech = true
                continuesFromHardCut = (emitted != nil)
            } else {
                preRollBuffer = carry
                resetActiveState()
            }
            return emitted
        }

        // 3. Normal silence boundary split.
        if trailingSilenceSec >= config.silenceSplitDurationSec {
            let requiredSpeechSec = continuesFromHardCut ? min(config.minSpeechDurationSec, 0.25) : config.minSpeechDurationSec

            if speechDurationSec >= config.minChunkBeforeSilenceSplitSec {
                let emitted = emitAndResetAfterSilence(overlapLen: overlapLen)
                return emitted
            }

            // Hard-cut continuation tail: preserve shorter new speech past the hard-cut once pause arrives.
            if continuesFromHardCut && speechDurationSec >= requiredSpeechSec {
                let emitted = emitAndResetAfterSilence(overlapLen: overlapLen)
                return emitted
            }

            // Shorter valid utterance (>= minSpeechDurationSec) followed by clear pause (1.4x split pause).
            if speechDurationSec >= requiredSpeechSec && trailingSilenceSec >= config.silenceSplitDurationSec * 1.4 {
                let emitted = emitAndResetAfterSilence(overlapLen: overlapLen)
                return emitted
            }

            // Brief noise burst (< requiredSpeechSec) followed by silence -> discard cleanly.
            if speechDurationSec < requiredSpeechSec && trailingSilenceSec >= config.silenceSplitDurationSec * 1.2 {
                let carry = overlapLen > 0 ? Array(activeBuffer.suffix(overlapLen)) : []
                preRollBuffer = carry
                resetActiveState()
                return nil
            }
        }

        return nil
    }

    /// Searches the trailing 2.0s of `buffer` for a clear low-energy dip (word/syllable boundary)
    /// so hard-cuts avoid slicing directly through the middle of a spoken syllable.
    private func findEnergyValleyCutIndex(in buffer: [Float]) -> Int? {
        let frameLen = config.frameSampleCount
        let minPrefixSamples = max(frameLen * 4, Int((config.minSpeechDurationSec * config.sampleRate).rounded()))
        guard buffer.count > minPrefixSamples + frameLen * 4 else { return nil }

        let lookbackSamples = min(
            Int((2.0 * config.sampleRate).rounded()),
            buffer.count - minPrefixSamples
        )
        let searchStart = buffer.count - lookbackSamples
        var bestEndIndex: Int?
        var minRMS: Float = .greatestFiniteMagnitude
        var rmsSum: Double = 0
        var frameCount = 0

        var cursor = searchStart
        while cursor + frameLen <= buffer.count {
            let slice = Array(buffer[cursor..<(cursor + frameLen)])
            let rms = AudioResampler.computeRMS(slice)
            rmsSum += Double(rms)
            frameCount += 1
            if rms < minRMS {
                minRMS = rms
                bestEndIndex = cursor + frameLen
            }
            cursor += frameLen
        }

        guard frameCount >= 4, let bestEndIndex, bestEndIndex < buffer.count else { return nil }
        let meanRMS = Float(rmsSum / Double(frameCount))
        guard meanRMS > 1e-6, minRMS < meanRMS * 0.6 else { return nil }
        return bestEndIndex
    }

    private func countSpeechSamples(in buffer: [Float], threshold: Float) -> Int {
        guard !buffer.isEmpty else { return 0 }
        let frameLen = config.frameSampleCount
        var total = 0
        var cursor = 0
        while cursor < buffer.count {
            let end = min(buffer.count, cursor + frameLen)
            let slice = Array(buffer[cursor..<end])
            if AudioResampler.computeRMS(slice) >= threshold {
                total += (end - cursor)
            }
            cursor = end
        }
        return total
    }

    private mutating func emitAndResetAfterSilence(overlapLen: Int) -> VADChunkOutput {
        // Keep up to 0.25s of natural trailing silence in the emitted clip.
        let maxTrailingKeep = Int((0.25 * config.sampleRate).rounded())
        let trimCount = max(0, trailingSilenceSamples - maxTrailingKeep)
        let emitSlice: [Float]
        if trimCount > 0 && trimCount < activeBuffer.count {
            emitSlice = Array(activeBuffer.dropLast(trimCount))
        } else {
            emitSlice = activeBuffer
        }

        let output = buildOutput(from: emitSlice, startOffsetSec: chunkStartOffsetSec, speechSamples: speechSamplesInChunk)
        let carry = overlapLen > 0 ? Array(activeBuffer.suffix(overlapLen)) : []
        preRollBuffer = carry
        resetActiveState()
        return output
    }

    private func buildOutput(from samples: [Float], startOffsetSec: Double, speechSamples: Int) -> VADChunkOutput {
        let startSec = max(0.0, startOffsetSec)
        let endSec = startSec + Double(samples.count) / config.sampleRate
        return VADChunkOutput(
            track: track,
            startOffsetSec: startSec,
            endOffsetSec: endSec,
            samples: samples,
            speechDurationSec: Double(speechSamples) / config.sampleRate
        )
    }

    private mutating func appendToPreRoll(_ frame: [Float], maxCount: Int) {
        guard maxCount > 0 else { return }
        preRollBuffer.append(contentsOf: frame)
        if preRollBuffer.count > maxCount {
            preRollBuffer.removeFirst(preRollBuffer.count - maxCount)
        }
    }

    private mutating func resetActiveState() {
        inSpeech = false
        continuesFromHardCut = false
        activeBuffer.removeAll(keepingCapacity: true)
        chunkStartOffsetSec = 0.0
        speechSamplesInChunk = 0
        trailingSilenceSamples = 0
    }
}
