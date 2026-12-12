import Foundation
import AVFoundation

public struct AudioResampler: Sendable {
    public let targetSampleRate: Double

    public init(targetSampleRate: Double = 16_000.0) {
        self.targetSampleRate = targetSampleRate
    }

    /// Converts interleaved or non-interleaved Float32 PCM from arbitrary channel count and sample rate to 16 kHz Mono Float32.
    public func toTargetMono(
        samples: [Float],
        sourceSampleRate: Double,
        channelCount: Int,
        isInterleaved: Bool
    ) -> [Float] {
        guard !samples.isEmpty, sourceSampleRate > 0, channelCount > 0 else {
            return []
        }

        let mono = mixDownToMono(samples: samples, channelCount: channelCount, isInterleaved: isInterleaved)
        guard !mono.isEmpty else { return [] }

        if abs(sourceSampleRate - targetSampleRate) < 1.0 {
            return mono
        }

        return resampleMono(mono, from: sourceSampleRate, to: targetSampleRate)
    }

    public func toTargetMono(batch: RawAudioFrameBatch) -> [Float] {
        toTargetMono(
            samples: batch.samples,
            sourceSampleRate: batch.sampleRate,
            channelCount: batch.channelCount,
            isInterleaved: batch.isInterleaved
        )
    }

    public func toTargetMono(buffer: AVAudioPCMBuffer) -> [Float] {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return [] }
        let format = buffer.format
        let channels = Int(format.channelCount)
        guard channels > 0, let channelData = buffer.floatChannelData else { return [] }

        var mono = [Float](repeating: 0, count: frameLength)
        if channels == 1 {
            let ptr = channelData[0]
            for i in 0..<frameLength {
                mono[i] = ptr[i]
            }
        } else {
            let scale = 1.0 / Float(channels)
            for ch in 0..<channels {
                let ptr = channelData[ch]
                for i in 0..<frameLength {
                    mono[i] += ptr[i] * scale
                }
            }
        }

        if abs(format.sampleRate - targetSampleRate) < 1.0 {
            return mono
        }
        return resampleMono(mono, from: format.sampleRate, to: targetSampleRate)
    }

    public static func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return Float((sumSq / Double(samples.count)).squareRoot())
    }

    /// Maps RMS amplitude to perceptual 0.0...1.0 bar meter level (-55 dBFS to -3 dBFS).
    public static func normalizedMeterLevel(rms: Float) -> Float {
        guard rms > 1e-6 else { return 0 }
        let db = 20.0 * log10(Double(rms))
        let minDb = -55.0
        let maxDb = -3.0
        let normalized = (db - minDb) / (maxDb - minDb)
        return Float(min(1.0, max(0.0, normalized)))
    }

    // MARK: - Internal DSP Helpers

    internal static func mixDownToMono(samples: [Float], channelCount: Int, isInterleaved: Bool) -> [Float] {
        if channelCount == 1 {
            return samples
        }
        let frameCount = samples.count / channelCount
        guard frameCount > 0 else { return [] }
        var mono = [Float](repeating: 0, count: frameCount)
        let scale = 1.0 / Float(channelCount)

        if isInterleaved {
            for frame in 0..<frameCount {
                var sum: Float = 0
                let base = frame * channelCount
                for ch in 0..<channelCount {
                    sum += samples[base + ch]
                }
                mono[frame] = sum * scale
            }
        } else {
            for ch in 0..<channelCount {
                let offset = ch * frameCount
                for frame in 0..<frameCount {
                    mono[frame] += samples[offset + frame] * scale
                }
            }
        }
        return mono
    }

    private func mixDownToMono(samples: [Float], channelCount: Int, isInterleaved: Bool) -> [Float] {
        Self.mixDownToMono(samples: samples, channelCount: channelCount, isInterleaved: isInterleaved)
    }

    private func resampleMono(_ input: [Float], from srcRate: Double, to dstRate: Double) -> [Float] {
        let ratio = srcRate / dstRate
        let outputCount = max(1, Int((Double(input.count) / ratio).rounded(.down)))
        var output = [Float](repeating: 0, count: outputCount)

        if ratio >= 2.0 {
            // Simple box-averaged decimation around each target sample center to suppress high-frequency aliasing.
            let halfWindow = ratio * 0.5
            for i in 0..<outputCount {
                let center = (Double(i) + 0.5) * ratio
                let startIdx = max(0, Int(floor(center - halfWindow)))
                let endIdx = min(input.count - 1, Int(ceil(center + halfWindow)) - 1)
                if startIdx <= endIdx {
                    var sum: Float = 0
                    for j in startIdx...endIdx {
                        sum += input[j]
                    }
                    output[i] = sum / Float(endIdx - startIdx + 1)
                } else {
                    let clamped = min(input.count - 1, max(0, Int(center)))
                    output[i] = input[clamped]
                }
            }
        } else {
            for i in 0..<outputCount {
                let pos = Double(i) * ratio
                let idx0 = min(input.count - 1, Int(floor(pos)))
                let idx1 = min(input.count - 1, idx0 + 1)
                let frac = Float(pos - Double(idx0))
                output[i] = input[idx0] * (1.0 - frac) + input[idx1] * frac
            }
        }

        return output
    }
}

/// Per-track streaming resampler that preserves fractional sample phase across buffers
/// so non-integer ratios (e.g. 44.1 kHz -> 16 kHz) incur zero systematic duration drift.
public struct StatefulAudioResampler: Sendable {
    public let targetSampleRate: Double

    private var lastSourceSampleRate: Double = 0
    private var pendingInput: [Float] = []
    private var nextPosition: Double = 0.0

    public init(targetSampleRate: Double = 16_000.0) {
        self.targetSampleRate = targetSampleRate
    }

    public mutating func reset() {
        lastSourceSampleRate = 0
        pendingInput.removeAll(keepingCapacity: false)
        nextPosition = 0.0
    }

    public mutating func toTargetMono(batch: RawAudioFrameBatch) -> [Float] {
        toTargetMono(
            samples: batch.samples,
            sourceSampleRate: batch.sampleRate,
            channelCount: batch.channelCount,
            isInterleaved: batch.isInterleaved
        )
    }

    public mutating func toTargetMono(
        samples: [Float],
        sourceSampleRate: Double,
        channelCount: Int,
        isInterleaved: Bool
    ) -> [Float] {
        guard !samples.isEmpty, sourceSampleRate > 0, channelCount > 0 else {
            return []
        }

        let mono = AudioResampler.mixDownToMono(
            samples: samples,
            channelCount: channelCount,
            isInterleaved: isInterleaved
        )
        guard !mono.isEmpty else { return [] }

        if abs(sourceSampleRate - targetSampleRate) < 1.0 {
            if abs(lastSourceSampleRate - sourceSampleRate) >= 1.0 {
                pendingInput.removeAll(keepingCapacity: false)
                nextPosition = 0.0
                lastSourceSampleRate = sourceSampleRate
            }
            return mono
        }

        if abs(lastSourceSampleRate - sourceSampleRate) >= 1.0 {
            pendingInput.removeAll(keepingCapacity: false)
            nextPosition = 0.0
            lastSourceSampleRate = sourceSampleRate
        }

        pendingInput.append(contentsOf: mono)
        let ratio = sourceSampleRate / targetSampleRate
        let inputCountDouble = Double(pendingInput.count)
        var output: [Float] = []

        if ratio >= 2.0 {
            let estimated = Int(((inputCountDouble - nextPosition) / ratio).rounded(.down))
            if estimated > 0 {
                output.reserveCapacity(estimated)
            }
            while nextPosition + ratio <= inputCountDouble {
                let startIdx = max(0, Int(floor(nextPosition)))
                let endIdx = min(pendingInput.count - 1, Int(ceil(nextPosition + ratio)) - 1)
                if startIdx <= endIdx {
                    var sum: Float = 0
                    for j in startIdx...endIdx {
                        sum += pendingInput[j]
                    }
                    output.append(sum / Float(endIdx - startIdx + 1))
                } else {
                    let clamped = min(pendingInput.count - 1, max(0, Int(nextPosition)))
                    output.append(pendingInput[clamped])
                }
                nextPosition += ratio
            }
        } else {
            let estimated = Int(((inputCountDouble - 1.0 - nextPosition) / ratio).rounded(.down)) + 1
            if estimated > 0 {
                output.reserveCapacity(estimated)
            }
            while nextPosition + 1.0 < inputCountDouble {
                let idx0 = Int(floor(nextPosition))
                let idx1 = idx0 + 1
                let frac = Float(nextPosition - Double(idx0))
                output.append(pendingInput[idx0] * (1.0 - frac) + pendingInput[idx1] * frac)
                nextPosition += ratio
            }
        }

        let consumed = min(pendingInput.count, Int(floor(nextPosition)))
        if consumed > 0 {
            pendingInput.removeFirst(consumed)
            nextPosition -= Double(consumed)
        }

        return output
    }
}
