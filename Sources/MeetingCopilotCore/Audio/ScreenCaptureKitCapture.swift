import Foundation
@preconcurrency import ScreenCaptureKit
import CoreMedia
import AudioToolbox
import os

public enum ScreenCaptureKitError: Error, LocalizedError, Sendable {
    case noDisplayAvailable
    case failedToStart(String)

    public var errorDescription: String? {
        switch self {
        case .noDisplayAvailable:
            return "未找到可用于 ScreenCaptureKit 音频采集的显示器"
        case .failedToStart(let msg):
            return "ScreenCaptureKit 启动失败：\(msg)"
        }
    }
}

public final class ScreenCaptureKitCapture: NSObject, SystemAudioCaptureProvider, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let engineKind: CaptureEngineKind = .screenCaptureKit

    private struct State: Sendable {
        var generation: UInt64 = 0
        var stream: SCStream?
        var onSamples: (@Sendable (RawAudioFrameBatch) -> Void)?
        var onWarning: (@Sendable (AudioCaptureWarning) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let sampleQueue = DispatchQueue(label: "com.meetingcopilot.sck.audio", qos: .userInteractive)

    public override init() {
        super.init()
    }

    public func start(
        onSamples: @escaping @Sendable (RawAudioFrameBatch) -> Void,
        onWarning: @escaping @Sendable (AudioCaptureWarning) -> Void
    ) async throws {
        let (expectedGeneration, previousStream) = state.withLock { s -> (UInt64, SCStream?) in
            s.generation &+= 1
            let current = s.stream
            s.stream = nil
            s.onSamples = nil
            s.onWarning = nil
            return (s.generation, current)
        }
        if let previousStream {
            try? await previousStream.stopCapture()
        }
        guard state.withLock({ $0.generation == expectedGeneration }) else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard state.withLock({ $0.generation == expectedGeneration }) else { return }

        guard let display = content.displays.first else {
            throw ScreenCaptureKitError.noDisplayAvailable
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == currentPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // Minimal video configuration to satisfy SCStream while capturing audio only.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)

        let installed = state.withLock { s -> Bool in
            guard s.generation == expectedGeneration else { return false }
            s.stream = stream
            s.onSamples = onSamples
            s.onWarning = onWarning
            return true
        }
        guard installed else { return }

        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
        } catch {
            state.withLock { s in
                if s.generation == expectedGeneration && s.stream === stream {
                    s.stream = nil
                    s.onSamples = nil
                    s.onWarning = nil
                }
            }
            throw ScreenCaptureKitError.failedToStart(error.localizedDescription)
        }

        // Re-verify generation after startCapture() returns; stop immediately if stopped/superseded concurrently.
        let stillCurrent = state.withLock { $0.generation == expectedGeneration && $0.stream === stream }
        if !stillCurrent {
            try? await stream.stopCapture()
            return
        }
    }

    public func stop() async {
        let existingStream = state.withLock { s -> SCStream? in
            s.generation &+= 1
            let current = s.stream
            s.stream = nil
            s.onSamples = nil
            s.onWarning = nil
            return current
        }

        if let stream = existingStream {
            try? await stream.stopCapture()
        }
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let onSamples = state.withLock({ $0.onSamples }) else { return }
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000.0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        var bufferListSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr || sizeStatus == kCMSampleBufferError_BufferHasNoSampleSizes,
              bufferListSize > 0 else {
            return
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        var retainedBlock: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlock
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        var samples: [Float] = []

        if isFloat {
            for buf in buffers {
                guard let data = buf.mData else { continue }
                let count = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                let typed = data.bindMemory(to: Float.self, capacity: count)
                samples.append(contentsOf: UnsafeBufferPointer(start: typed, count: count))
            }
        } else if asbd.mBitsPerChannel == 16 {
            for buf in buffers {
                guard let data = buf.mData else { continue }
                let count = Int(buf.mDataByteSize) / MemoryLayout<Int16>.size
                let typed = data.bindMemory(to: Int16.self, capacity: count)
                samples.reserveCapacity(samples.count + count)
                for i in 0..<count {
                    samples.append(Float(typed[i]) / Float(Int16.max))
                }
            }
        }

        guard !samples.isEmpty else { return }
        onSamples(RawAudioFrameBatch(
            samples: samples,
            sampleRate: sampleRate,
            channelCount: channels,
            isInterleaved: !isNonInterleaved
        ))
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let onWarning = state.withLock { $0.stream === stream ? $0.onWarning : nil }
        onWarning?(.captureError(engine: .screenCaptureKit, message: error.localizedDescription))
    }
}
