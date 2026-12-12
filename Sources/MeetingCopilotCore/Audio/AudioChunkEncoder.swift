import Foundation
import AudioToolbox

public enum AudioChunkEncoderError: Error, LocalizedError, Sendable {
    case emptySamples
    case destinationAlreadyExists(String)
    case createExtAudioFileFailed(OSStatus)
    case setClientFormatFailed(OSStatus)
    case writeAudioFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .emptySamples:
            return "音频片段为空，无法编码"
        case .destinationAlreadyExists(let path):
            return "音频切片文件已存在，拒绝覆盖：\(path)"
        case .createExtAudioFileFailed(let status):
            return "创建原生 AAC 文件失败 (OSStatus: \(status))"
        case .setClientFormatFailed(let status):
            return "配置 CoreAudio 编码器格式失败 (OSStatus: \(status))"
        case .writeAudioFailed(let status):
            return "写入编码音频数据失败 (OSStatus: \(status))"
        }
    }
}

public struct AudioChunkEncoder: Sendable {
    public let sampleRate: Double
    public let aacBitRate: UInt32

    public init(sampleRate: Double = 16_000.0, aacBitRate: UInt32 = 32_000) {
        self.sampleRate = sampleRate
        self.aacBitRate = aacBitRate
    }

    /// Encodes 16 kHz Mono Float32 PCM to native CoreAudio AAC (.m4a) or 16-bit PCM WAV (.wav).
    public func encode(
        samples: [Float],
        format: AudioChunkFormat,
        to outputURL: URL,
        overwrite: Bool = false
    ) throws {
        guard !samples.isEmpty else {
            throw AudioChunkEncoderError.emptySamples
        }

        let dir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            guard overwrite else {
                throw AudioChunkEncoderError.destinationAlreadyExists(outputURL.path)
            }
            try FileManager.default.removeItem(at: outputURL)
        }

        switch format {
        case .wav:
            try encodeWAV(samples: samples, to: outputURL)
        case .aac:
            try encodeAAC(samples: samples, to: outputURL)
        }
    }

    private func encodeWAV(samples: [Float], to outputURL: URL) throws {
        let sampleRateInt = UInt32(sampleRate.rounded())
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRateInt * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataByteCount = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize: UInt32 = 36 + dataByteCount

        var data = Data(capacity: 44 + Int(dataByteCount))
        data.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(chunkSize, to: &data)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data) // PCM
        appendLittleEndian(numChannels, to: &data)
        appendLittleEndian(sampleRateInt, to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(blockAlign, to: &data)
        appendLittleEndian(bitsPerSample, to: &data)
        data.append(contentsOf: "data".utf8)
        appendLittleEndian(dataByteCount, to: &data)

        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let int16Sample = Int16((clamped * Float(Int16.max)).rounded())
            appendLittleEndian(int16Sample, to: &data)
        }

        try data.write(to: outputURL, options: [.atomic])
    }

    private func encodeAAC(samples: [Float], to outputURL: URL) throws {
        var outputASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var extAudioFile: ExtAudioFileRef?
        let createStatus = ExtAudioFileCreateWithURL(
            outputURL as CFURL,
            kAudioFileM4AType,
            &outputASBD,
            nil,
            AudioFileFlags.eraseFile.rawValue,
            &extAudioFile
        )
        guard createStatus == noErr, let fileRef = extAudioFile else {
            throw AudioChunkEncoderError.createExtAudioFileFailed(createStatus)
        }
        defer {
            ExtAudioFileDispose(fileRef)
        }

        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let clientStatus = ExtAudioFileSetProperty(
            fileRef,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard clientStatus == noErr else {
            throw AudioChunkEncoderError.setClientFormatFailed(clientStatus)
        }

        // Best-effort 32 kbps AAC bitrate setting.
        var converterRef: AudioConverterRef?
        var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
        if ExtAudioFileGetProperty(fileRef, kExtAudioFileProperty_AudioConverter, &converterSize, &converterRef) == noErr,
           let converter = converterRef {
            var bitRate = aacBitRate
            _ = AudioConverterSetProperty(
                converter,
                kAudioConverterEncodeBitRate,
                UInt32(MemoryLayout<UInt32>.size),
                &bitRate
            )
            // Re-sync converter config to ExtAudioFile after property change without bridging warnings.
            var converterConfig: Unmanaged<CFArray>?
            var cfgSize = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
            if ExtAudioFileGetProperty(fileRef, kExtAudioFileProperty_ConverterConfig, &cfgSize, &converterConfig) == noErr {
                _ = ExtAudioFileSetProperty(fileRef, kExtAudioFileProperty_ConverterConfig, cfgSize, &converterConfig)
                converterConfig?.release()
            }
        }

        let writeStatus: OSStatus = samples.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return kAudioFileInvalidChunkError }
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(rawBuffer.count),
                    mData: UnsafeMutableRawPointer(mutating: baseAddress)
                )
            )
            return ExtAudioFileWrite(fileRef, UInt32(samples.count), &bufferList)
        }

        guard writeStatus == noErr else {
            throw AudioChunkEncoderError.writeAudioFailed(writeStatus)
        }
    }

    private func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
