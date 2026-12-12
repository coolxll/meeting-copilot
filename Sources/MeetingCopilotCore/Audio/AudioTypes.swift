import Foundation

public struct AudioChunkPayload: Sendable, Equatable {
    public let chunkId: String
    public let sequence: Int
    public let track: SpeakerTrack
    public let startOffsetSec: Double
    public let endOffsetSec: Double
    public let fileURL: URL
    public let relativeAudioPath: String
    public let format: AudioChunkFormat
    public let durationSec: Double

    public init(
        chunkId: String,
        sequence: Int,
        track: SpeakerTrack,
        startOffsetSec: Double,
        endOffsetSec: Double,
        fileURL: URL,
        relativeAudioPath: String,
        format: AudioChunkFormat,
        durationSec: Double
    ) {
        self.chunkId = chunkId
        self.sequence = sequence
        self.track = track
        self.startOffsetSec = startOffsetSec
        self.endOffsetSec = endOffsetSec
        self.fileURL = fileURL
        self.relativeAudioPath = relativeAudioPath
        self.format = format
        self.durationSec = durationSec
    }
}

public struct AudioMeterReading: Sendable, Equatable {
    public let remoteLevel: Float
    public let meLevel: Float
    public let remoteRMS: Float
    public let meRMS: Float
    public let timestamp: Date

    public init(
        remoteLevel: Float,
        meLevel: Float,
        remoteRMS: Float = 0,
        meRMS: Float = 0,
        timestamp: Date = Date()
    ) {
        self.remoteLevel = remoteLevel
        self.meLevel = meLevel
        self.remoteRMS = remoteRMS
        self.meRMS = meRMS
        self.timestamp = timestamp
    }
}

public struct AudioInputDeviceInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let sampleRate: Double
    public let channelCount: Int
    public let isDefault: Bool
    public let isLikelyVirtualOrRemote: Bool

    public init(
        uid: String,
        name: String,
        sampleRate: Double,
        channelCount: Int,
        isDefault: Bool,
        isLikelyVirtualOrRemote: Bool
    ) {
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.isDefault = isDefault
        self.isLikelyVirtualOrRemote = isLikelyVirtualOrRemote
    }
}

public enum AudioCaptureWarning: Sendable, Equatable {
    case systemAudioZeroSignal(seconds: TimeInterval, suggestion: String)
    case microphoneZeroSignal(deviceName: String, seconds: TimeInterval, suggestion: String)
    case microphoneDeviceChanged(deviceName: String)
    case routeChanged(deviceName: String)
    case captureRecovered(engine: CaptureEngineKind)
    case captureError(engine: CaptureEngineKind, message: String)
    case asrServiceUnavailable(message: String)
    case silenceDetected(seconds: TimeInterval)
    case audioFramesDropped(track: SpeakerTrack, droppedCount: Int, estimatedSeconds: Double)

    public var message: String {
        switch self {
        case .systemAudioZeroSignal(_, let suggestion):
            return suggestion
        case .microphoneZeroSignal(_, _, let suggestion):
            return suggestion
        case .microphoneDeviceChanged(let deviceName):
            return "麦克风输入设备已切换为 \(deviceName)"
        case .routeChanged(let deviceName):
            return "音频输出设备已切换为 \(deviceName)，已自动重建系统音频采集"
        case .captureRecovered(let engine):
            return "\(engine.displayName) 已恢复正常采集"
        case .captureError(let engine, let msg):
            return "\(engine.displayName) 采集异常：\(msg)"
        case .asrServiceUnavailable(let msg):
            return msg
        case .silenceDetected(let seconds):
            let mins = max(1, Int((seconds / 60.0).rounded()))
            return "双轨已持续静音约 \(mins) 分钟，会议是否已结束？"
        case .audioFramesDropped(let track, let droppedCount, let estimatedSeconds):
            return "\(track.displayName)音频缓冲发生丢包（累计 \(droppedCount) 次，约 \(String(format: "%.1f", estimatedSeconds)) 秒），系统负载较高或磁盘繁忙"
        }
    }
}

public struct RawAudioFrameBatch: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public let channelCount: Int
    public let isInterleaved: Bool

    public init(
        samples: [Float],
        sampleRate: Double,
        channelCount: Int,
        isInterleaved: Bool
    ) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.isInterleaved = isInterleaved
    }
}

public protocol SystemAudioCaptureProvider: AnyObject, Sendable {
    var engineKind: CaptureEngineKind { get }

    func start(
        onSamples: @escaping @Sendable (RawAudioFrameBatch) -> Void,
        onWarning: @escaping @Sendable (AudioCaptureWarning) -> Void
    ) async throws

    func stop() async
}
