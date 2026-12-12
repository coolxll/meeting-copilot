import Foundation
import AVFoundation
import Testing
@testable import MeetingCopilotCore

@Suite("AudioChunkEncoder")
struct AudioChunkEncoderTests {
    private func makeTestTone(seconds: Double = 2.0, sampleRate: Double = 16_000.0) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { i in
            0.3 * sin(Float(i) * 2.0 * .pi * 330.0 / Float(sampleRate))
        }
    }

    @Test("Encodes valid 16-bit PCM WAV file")
    func encodesWAV() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-enc-wav-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wavURL = tmpDir.appendingPathComponent("00001_remote.wav")
        let samples = makeTestTone(seconds: 1.5)
        let encoder = AudioChunkEncoder(sampleRate: 16_000.0)
        try encoder.encode(samples: samples, format: .wav, to: wavURL)

        let data = try Data(contentsOf: wavURL)
        #expect(data.count == 44 + samples.count * 2)
        #expect(String(data: data.prefix(4), encoding: .ascii) == "RIFF")
        #expect(String(data: data[8..<12], encoding: .ascii) == "WAVE")

        let audioFile = try AVAudioFile(forReading: wavURL)
        #expect(audioFile.length == AVAudioFramePosition(samples.count))
        #expect(Int(audioFile.fileFormat.sampleRate) == 16_000)
        #expect(audioFile.fileFormat.channelCount == 1)
    }

    @Test("Encodes valid native CoreAudio AAC .m4a file")
    func encodesAAC() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-enc-aac-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wavURL = tmpDir.appendingPathComponent("00001_remote.wav")
        let m4aURL = tmpDir.appendingPathComponent("00001_remote.m4a")
        let samples = makeTestTone(seconds: 2.0)
        let encoder = AudioChunkEncoder(sampleRate: 16_000.0, aacBitRate: 32_000)

        try encoder.encode(samples: samples, format: .wav, to: wavURL)
        try encoder.encode(samples: samples, format: .aac, to: m4aURL)

        let wavSize = try Data(contentsOf: wavURL).count
        let m4aData = try Data(contentsOf: m4aURL)
        #expect(m4aData.count > 500)
        #expect(m4aData.count < wavSize)

        let audioFile = try AVAudioFile(forReading: m4aURL)
        #expect(audioFile.length > 0)
        #expect(Int(audioFile.fileFormat.sampleRate) == 16_000)
        #expect(audioFile.fileFormat.channelCount == 1)
    }

    @Test("AudioResampler downsamples 48kHz stereo to 16kHz mono with expected RMS")
    func resamplesStereo48kToMono16k() {
        let resampler = AudioResampler(targetSampleRate: 16_000.0)
        let frameCount = 48_000 // 1 second
        var stereoInterleaved = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let v = 0.5 * sin(Float(i) * 2.0 * .pi * 440.0 / 48_000.0)
            stereoInterleaved[i * 2] = v
            stereoInterleaved[i * 2 + 1] = v
        }
        let mono = resampler.toTargetMono(
            samples: stereoInterleaved,
            sourceSampleRate: 48_000.0,
            channelCount: 2,
            isInterleaved: true
        )
        #expect(mono.count == 16_000)
        let rms = AudioResampler.computeRMS(mono)
        #expect(rms > 0.30 && rms < 0.40)
    }

    @Test("AudioChunkEncoder refuses to overwrite an existing audio file by default")
    func refusesOverwriteByDefault() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-enc-no-overwrite-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetURL = dir.appendingPathComponent("00001_me.wav")
        let encoder = AudioChunkEncoder(sampleRate: 16_000.0)
        let samples = [Float](repeating: 0.2, count: 1600)

        try encoder.encode(samples: samples, format: .wav, to: targetURL)
        do {
            try encoder.encode(samples: samples, format: .wav, to: targetURL)
            Issue.record("Expected destinationAlreadyExists error")
        } catch let err as AudioChunkEncoderError {
            if case .destinationAlreadyExists = err {
                // Expected
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }
}
