import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import os

public enum MicrophoneCaptureError: Error, LocalizedError, Sendable {
    case permissionDenied
    case invalidInputFormat
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未授予麦克风访问权限，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Meeting Copilot"
        case .invalidInputFormat:
            return "当前麦克风输入格式无效（采样率或声道数为 0）"
        case .engineStartFailed(let msg):
            return "麦克风引擎启动失败：\(msg)"
        }
    }
}

public final class MicrophoneCapture: @unchecked Sendable {
    private struct SendableListenerBlock: @unchecked Sendable {
        let block: AudioObjectPropertyListenerBlock
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var isRunning: Bool = false
        var preferredDeviceUID: String?
        var activeDeviceName: String = ""
        var lastNonZeroSignalAt: Date = Date()
        var zeroSignalWarningSent: Bool = false
        var onSamples: (@Sendable (RawAudioFrameBatch) -> Void)?
        var onWarning: (@Sendable (AudioCaptureWarning) -> Void)?
        var defaultInputListenerBlock: SendableListenerBlock?
        var observedDefaultInputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var watchdogTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let queue = DispatchQueue(label: "com.meetingcopilot.microphone", qos: .userInitiated)
    private let listenerQueue = DispatchQueue(label: "com.meetingcopilot.microphone.route", qos: .utility)
    private let watchdogThresholdSec: TimeInterval

    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var restartWorkItem: DispatchWorkItem?
    private var pendingNotifyDeviceChanged: Bool = false
    private var activeTapSampleRate: Double = 0
    private var activeTapChannelCount: AVAudioChannelCount = 0
    private var recentConfigRestartTimestamps: [Date] = []

    public init(watchdogThresholdSec: TimeInterval = 8.0) {
        self.watchdogThresholdSec = max(0.05, watchdogThresholdSec)
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stopSynchronously()
    }

    public var activeDeviceName: String {
        state.withLock { $0.activeDeviceName }
    }

    // MARK: - CoreAudio Input Device Enumeration & Resolution

    public static func availableInputDevices() -> [AudioInputDeviceInfo] {
        enumerateInputDevicesWithIDs().map(\.info)
    }

    public static func resolveInputDevice(
        preferredUID: String?
    ) -> (deviceID: AudioDeviceID?, info: AudioInputDeviceInfo?, didFallbackToDefault: Bool) {
        let entries = enumerateInputDevicesWithIDs()
        let trimmedUID = preferredUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !trimmedUID.isEmpty {
            if let match = entries.first(where: { $0.info.uid == trimmedUID }) {
                return (match.deviceID, match.info, false)
            }
            if let defaultEntry = entries.first(where: { $0.info.isDefault }) ?? entries.first {
                return (defaultEntry.deviceID, defaultEntry.info, true)
            }
            return (nil, nil, true)
        }

        if let defaultEntry = entries.first(where: { $0.info.isDefault }) ?? entries.first {
            return (defaultEntry.deviceID, defaultEntry.info, false)
        }
        return (nil, nil, false)
    }

    internal static func isInternalAggregateDevice(name: String, uid: String) -> Bool {
        name.hasPrefix("MeetingCopilot-Tap-")
            || uid.hasPrefix("com.meetingcopilot.aggregate.")
    }

    internal static func isLikelyVirtualOrRemoteDevice(name: String, transportType: UInt32) -> Bool {
        let virtualOrRemoteTransports: Set<UInt32> = [
            kAudioDeviceTransportTypeVirtual,
            kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeUnknown,
            kAudioDeviceTransportTypeAirPlay,
            kAudioDeviceTransportTypeContinuityCaptureWired,
            kAudioDeviceTransportTypeContinuityCaptureWireless,
            0x72736372, // 'rscr' (RemoteScreen)
            0x72737472  // 'rstr' (RemoteStreaming)
        ]
        if virtualOrRemoteTransports.contains(transportType) {
            return true
        }
        let lowered = name.lowercased()
        let virtualKeywords = [
            "blackhole",
            "miremote",
            "soundflower",
            "loopback",
            "virtual",
            "iphone",
            "ipad",
            "continuity",
            "vb-cable",
            "zoomaudio",
            "krisp"
        ]
        return virtualKeywords.contains { lowered.contains($0) }
    }

    private struct EnumeratedInputDevice {
        let deviceID: AudioDeviceID
        let info: AudioInputDeviceInfo
        let isBuiltIn: Bool
    }

    private static func enumerateInputDevicesWithIDs() -> [EnumeratedInputDevice] {
        let defaultID = defaultInputDeviceID()
        let deviceIDs = allAudioDeviceIDs()
        var entries: [EnumeratedInputDevice] = []
        entries.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs {
            let channels = inputChannelCount(for: deviceID)
            guard channels > 0 else { continue }

            let uid = readStringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            guard !uid.isEmpty else { continue }

            let name = readStringProperty(deviceID: deviceID, selector: kAudioObjectPropertyName) ?? uid
            if isInternalAggregateDevice(name: name, uid: uid) {
                continue
            }

            let sampleRate = readNominalSampleRate(for: deviceID)
            let transport = readTransportType(for: deviceID)
            let isVirtualOrRemote = isLikelyVirtualOrRemoteDevice(name: name, transportType: transport)
            let isBuiltIn = (transport == kAudioDeviceTransportTypeBuiltIn) && !isVirtualOrRemote
            let info = AudioInputDeviceInfo(
                uid: uid,
                name: name,
                sampleRate: sampleRate,
                channelCount: channels,
                isDefault: deviceID == defaultID,
                isLikelyVirtualOrRemote: isVirtualOrRemote
            )
            entries.append(EnumeratedInputDevice(deviceID: deviceID, info: info, isBuiltIn: isBuiltIn))
        }

        entries.sort { lhs, rhs in
            if lhs.info.isDefault != rhs.info.isDefault {
                return lhs.info.isDefault
            }
            let lhsRank = sortTier(for: lhs)
            let rhsRank = sortTier(for: rhs)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            let nameOrder = lhs.info.name.localizedCaseInsensitiveCompare(rhs.info.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.info.uid < rhs.info.uid
        }
        return entries
    }

    private static func sortTier(for entry: EnumeratedInputDevice) -> Int {
        if entry.isBuiltIn { return 0 }
        if !entry.info.isLikelyVirtualOrRemote { return 1 }
        return 2
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private static func allAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return [] }

        var deviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        let status = deviceIDs.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let baseAddress = rawBuf.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                baseAddress
            )
        }
        guard status == noErr else { return [] }
        let actualCount = min(count, Int(dataSize) / MemoryLayout<AudioDeviceID>.size)
        return deviceIDs.prefix(actualCount).filter { $0 != AudioDeviceID(kAudioObjectUnknown) }
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawBuffer)
        guard status == noErr else { return 0 }

        let bufferListPtr = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        var totalChannels = 0
        for buffer in buffers {
            totalChannels += Int(buffer.mNumberChannels)
        }
        return totalChannels
    }

    private static func readStringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfStr = value?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    private static func readNominalSampleRate(for deviceID: AudioDeviceID) -> Double {
        var sampleRate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &sampleRate)
        return (status == noErr && sampleRate.isFinite && sampleRate > 0) ? sampleRate : 0
    }

    private static func readTransportType(for deviceID: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = kAudioDeviceTransportTypeUnknown
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : kAudioDeviceTransportTypeUnknown
    }

    // MARK: - Lifecycle

    public func start(
        preferredDeviceUID: String? = nil,
        onSamples: @escaping @Sendable (RawAudioFrameBatch) -> Void,
        onWarning: @escaping @Sendable (AudioCaptureWarning) -> Void
    ) async throws {
        let normalizedUID = preferredDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePreferredUID = (normalizedUID?.isEmpty == false) ? normalizedUID : nil

        let expectedGeneration = state.withLock { s -> UInt64 in
            s.generation &+= 1
            return s.generation
        }

        let granted = await ensureMicrophonePermission()
        guard granted else {
            throw MicrophoneCaptureError.permissionDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.state.withLock({ $0.generation == expectedGeneration }) else {
                    continuation.resume()
                    return
                }
                self.teardownWorkAndEngineOnlyOnQueue()
                let stillCurrent = self.state.withLock { s -> Bool in
                    guard s.generation == expectedGeneration else { return false }
                    s.isRunning = true
                    s.preferredDeviceUID = effectivePreferredUID
                    s.activeDeviceName = ""
                    s.lastNonZeroSignalAt = Date()
                    s.zeroSignalWarningSent = false
                    s.onSamples = onSamples
                    s.onWarning = onWarning
                    return true
                }
                guard stillCurrent else {
                    continuation.resume()
                    return
                }
                do {
                    let started = try self.startEngineOnQueue()
                    if effectivePreferredUID == nil {
                        self.installDefaultInputDeviceListener()
                    }
                    self.startZeroSignalWatchdog()
                    if started.didFallbackToDefault {
                        let warningHandler = self.state.withLock { $0.generation == expectedGeneration ? $0.onWarning : nil }
                        warningHandler?(.microphoneDeviceChanged(deviceName: "\(started.deviceName)（首选麦克风不可用，已回退默认）"))
                    }
                    continuation.resume()
                } catch {
                    if self.state.withLock({ $0.generation == expectedGeneration }) {
                        self.stopOnQueue()
                    } else {
                        self.teardownEngineOnlyOnQueue()
                    }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stop() async {
        removeDefaultInputDeviceListener()
        let watchdog = state.withLock { s -> Task<Void, Never>? in
            s.generation &+= 1
            s.isRunning = false
            s.activeDeviceName = ""
            s.onSamples = nil
            s.onWarning = nil
            let task = s.watchdogTask
            s.watchdogTask = nil
            return task
        }
        watchdog?.cancel()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopOnQueue(bumpGeneration: false)
                continuation.resume()
            }
        }
    }

    private func stopSynchronously() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync {
                stopOnQueue()
            }
        }
    }

    internal static func shouldBindExplicitAudioDevice(
        preferredUID: String?,
        resolvedIsDefault: Bool,
        didFallbackToDefault: Bool
    ) -> Bool {
        guard let trimmed = preferredUID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !didFallbackToDefault,
              !resolvedIsDefault else {
            return false
        }
        return true
    }

    internal static func shouldRestartForConfigurationChange(
        isEngineRunning: Bool,
        activeSampleRate: Double,
        activeChannelCount: UInt32,
        currentSampleRate: Double,
        currentChannelCount: UInt32
    ) -> Bool {
        if !isEngineRunning {
            return true
        }
        if currentSampleRate <= 0 || currentChannelCount == 0 {
            return true
        }
        if activeSampleRate > 0 && abs(currentSampleRate - activeSampleRate) > 0.5 {
            return true
        }
        if activeChannelCount > 0 && currentChannelCount != activeChannelCount {
            return true
        }
        return false
    }

    private func startEngineOnQueue() throws -> (deviceName: String, didFallbackToDefault: Bool) {
        let preferredUID = state.withLock { $0.preferredDeviceUID }
        let resolved = Self.resolveInputDevice(preferredUID: preferredUID)
        let resolvedName = resolved.info?.name ?? "系统默认麦克风"

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        // IMPORTANT: NEVER call setVoiceProcessingEnabled(true) — it degrades Bluetooth AirPods to HFP and breaks multi-channel devices.
        // IMPORTANT: Do NOT call AudioUnitSetProperty(kAudioOutputUnitProperty_CurrentDevice) when using the
        // system default input device: AVAudioEngine already binds the system default via its internal HAL unit,
        // and forcibly overriding it triggers an asynchronous AVAudioEngineConfigurationChange restart loop.
        let shouldBindExplicit = Self.shouldBindExplicitAudioDevice(
            preferredUID: preferredUID,
            resolvedIsDefault: resolved.info?.isDefault ?? true,
            didFallbackToDefault: resolved.didFallbackToDefault
        )
        if shouldBindExplicit,
           var devID = resolved.deviceID,
           devID != AudioDeviceID(kAudioObjectUnknown),
           let audioUnit = inputNode.audioUnit {
            let bindStatus = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if bindStatus != noErr {
                throw MicrophoneCaptureError.engineStartFailed(
                    "绑定麦克风「\(resolvedName)」失败 (OSStatus: \(bindStatus))"
                )
            }
        }

        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw MicrophoneCaptureError.invalidInputFormat
        }

        let tapFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hardwareFormat.sampleRate,
            channels: hardwareFormat.channelCount,
            interleaved: false
        ) ?? hardwareFormat

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }

        do {
            newEngine.prepare()
            try newEngine.start()
            self.engine = newEngine
            self.activeTapSampleRate = tapFormat.sampleRate
            self.activeTapChannelCount = tapFormat.channelCount
            self.state.withLock { s in
                s.activeDeviceName = resolvedName
                s.lastNonZeroSignalAt = Date()
                s.zeroSignalWarningSent = false
            }
            self.installConfigChangeObserver(for: newEngine)
            return (resolvedName, resolved.didFallbackToDefault)
        } catch {
            inputNode.removeTap(onBus: 0)
            throw MicrophoneCaptureError.engineStartFailed(error.localizedDescription)
        }
    }

    internal static func extractSamples(from buffer: AVAudioPCMBuffer) -> (batch: RawAudioFrameBatch, peakMagnitude: Float)? {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData else { return nil }

        let channels = max(1, Int(buffer.format.channelCount))
        let sampleRate = buffer.format.sampleRate
        let isInterleaved = buffer.format.isInterleaved

        var samples = [Float]()
        var peakMagnitude: Float = 0

        if isInterleaved {
            let bufferList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let availableFloats: Int
            if let firstBuf = bufferList.first {
                availableFloats = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
            } else {
                availableFloats = 0
            }
            let sampleCount = min(frameLength * channels, availableFloats)
            guard sampleCount > 0 else { return nil }
            let ptr = channelData[0]
            let slice = UnsafeBufferPointer(start: ptr, count: sampleCount)
            samples.reserveCapacity(sampleCount)
            samples.append(contentsOf: slice)
            for sample in slice {
                let mag = abs(sample)
                if mag > peakMagnitude {
                    peakMagnitude = mag
                }
            }
        } else {
            samples.reserveCapacity(frameLength * channels)
            for ch in 0..<channels {
                let ptr = channelData[ch]
                let slice = UnsafeBufferPointer(start: ptr, count: frameLength)
                samples.append(contentsOf: slice)
                for sample in slice {
                    let mag = abs(sample)
                    if mag > peakMagnitude {
                        peakMagnitude = mag
                    }
                }
            }
        }

        let batch = RawAudioFrameBatch(
            samples: samples,
            sampleRate: sampleRate,
            channelCount: channels,
            isInterleaved: isInterleaved
        )
        return (batch, peakMagnitude)
    }

    internal func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        // Real-time audio thread: copy Float32 samples quickly without blocking or touching MainActor.
        guard let onSamples = state.withLock({ $0.onSamples }) else { return }
        guard let extracted = Self.extractSamples(from: buffer) else { return }

        if extracted.peakMagnitude > 1e-5 {
            state.withLock { s in
                s.lastNonZeroSignalAt = Date()
                s.zeroSignalWarningSent = false
            }
        }

        onSamples(extracted.batch)
    }

    internal func startSimulatedSessionForTesting(
        deviceName: String,
        onSamples: @escaping @Sendable (RawAudioFrameBatch) -> Void,
        onWarning: @escaping @Sendable (AudioCaptureWarning) -> Void
    ) {
        state.withLock { s in
            s.generation &+= 1
            s.isRunning = true
            s.activeDeviceName = deviceName
            s.lastNonZeroSignalAt = Date()
            s.zeroSignalWarningSent = false
            s.onSamples = onSamples
            s.onWarning = onWarning
        }
        startZeroSignalWatchdog()
    }

    // MARK: - Route Change & Zero-Signal Watchdog

    private func installDefaultInputDeviceListener() {
        removeDefaultInputDeviceListener()
        let initialDefaultID = Self.defaultInputDeviceID()
        state.withLock { $0.observedDefaultInputDeviceID = initialDefaultID }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let currentDefaultID = Self.defaultInputDeviceID()
            let changed = self.state.withLock { s -> Bool in
                guard s.isRunning else { return false }
                guard currentDefaultID != AudioDeviceID(kAudioObjectUnknown),
                      currentDefaultID != s.observedDefaultInputDeviceID else {
                    return false
                }
                s.observedDefaultInputDeviceID = currentDefaultID
                return true
            }
            if changed {
                self.scheduleEngineRestart(notifyDeviceChanged: true)
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        if status == noErr {
            let wrapped = SendableListenerBlock(block: block)
            state.withLock { $0.defaultInputListenerBlock = wrapped }
        }
    }

    private func removeDefaultInputDeviceListener() {
        let wrapped = state.withLock { s -> SendableListenerBlock? in
            let existing = s.defaultInputListenerBlock
            s.defaultInputListenerBlock = nil
            return existing
        }
        guard let block = wrapped?.block else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
    }

    private func startZeroSignalWatchdog() {
        let threshold = watchdogThresholdSec
        let pollSeconds = min(1.0, max(0.05, threshold / 4.0))
        let pollNanoseconds = UInt64(pollSeconds * 1_000_000_000.0)
        let newTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
                guard !Task.isCancelled, let self else { return }
                let notification: (callback: @Sendable (AudioCaptureWarning) -> Void, deviceName: String, elapsed: TimeInterval)? = self.state.withLock { s in
                    guard s.isRunning, !s.zeroSignalWarningSent else { return nil }
                    let elapsed = Date().timeIntervalSince(s.lastNonZeroSignalAt)
                    if elapsed >= threshold {
                        s.zeroSignalWarningSent = true
                        guard let onWarning = s.onWarning else { return nil }
                        let activeName = s.activeDeviceName.isEmpty ? "系统默认麦克风" : s.activeDeviceName
                        return (onWarning, activeName, elapsed)
                    }
                    return nil
                }
                if let notify = notification {
                    let activeName = notify.deviceName
                    notify.callback(.microphoneZeroSignal(
                        deviceName: activeName,
                        seconds: notify.elapsed,
                        suggestion: "麦克风「\(activeName)」持续 \(Int(threshold)) 秒未检测到声音信号：请检查是否选错虚拟/iPhone 麦克风、系统输入音量静音，或因重打包导致 TCC 权限失效（在「系统设置 → 隐私 → 麦克风」重新勾选，或运行 ./scripts/setup-signing.sh 固定签名）。"
                    ))
                }
            }
        }
        let previous = state.withLock { s -> Task<Void, Never>? in
            guard s.isRunning else {
                newTask.cancel()
                return nil
            }
            let old = s.watchdogTask
            s.watchdogTask = newTask
            return old
        }
        previous?.cancel()
    }

    private func installConfigChangeObserver(for engine: AVAudioEngine) {
        removeConfigChangeObserver()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            guard let self, let observedEngine = engine else { return }
            self.queue.async { [weak self, weak observedEngine] in
                guard let self, let observedEngine, self.engine === observedEngine else { return }
                guard self.state.withLock({ $0.isRunning }) else { return }
                let currentFmt = observedEngine.inputNode.outputFormat(forBus: 0)
                let needsRestart = Self.shouldRestartForConfigurationChange(
                    isEngineRunning: observedEngine.isRunning,
                    activeSampleRate: self.activeTapSampleRate,
                    activeChannelCount: self.activeTapChannelCount,
                    currentSampleRate: currentFmt.sampleRate,
                    currentChannelCount: currentFmt.channelCount
                )
                guard needsRestart else { return }
                self.scheduleEngineRestart(notifyDeviceChanged: false)
            }
        }
    }

    private func removeConfigChangeObserver() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
    }

    private func scheduleEngineRestart(notifyDeviceChanged: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            let expectedGen: UInt64? = self.state.withLock { $0.isRunning ? $0.generation : nil }
            guard let expectedGen else { return }
            let now = Date()
            self.recentConfigRestartTimestamps.removeAll { now.timeIntervalSince($0) > 10.0 }
            if !notifyDeviceChanged && self.recentConfigRestartTimestamps.count >= 4 {
                let onWarning = self.state.withLock { ($0.isRunning && $0.generation == expectedGen) ? $0.onWarning : nil }
                onWarning?(.captureError(
                    engine: .processTap,
                    message: "麦克风音频配置频繁变更，已暂停自动重连以防循环闪烁；请检查输入设备或重新开始录制。"
                ))
                return
            }
            self.recentConfigRestartTimestamps.append(now)
            let backoffSeconds: TimeInterval = notifyDeviceChanged
                ? 0.3
                : min(1.5, 0.35 * Double(max(1, self.recentConfigRestartTimestamps.count)))

            self.pendingNotifyDeviceChanged = self.pendingNotifyDeviceChanged || notifyDeviceChanged
            self.restartWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let shouldNotify = self.pendingNotifyDeviceChanged
                self.pendingNotifyDeviceChanged = false
                guard self.state.withLock({ $0.isRunning && $0.generation == expectedGen }) else { return }
                let previousName = self.state.withLock { $0.activeDeviceName }
                self.teardownEngineOnlyOnQueue()
                do {
                    let started = try self.startEngineOnQueue()
                    let onWarning = self.state.withLock { ($0.isRunning && $0.generation == expectedGen) ? $0.onWarning : nil }
                    if started.didFallbackToDefault {
                        onWarning?(.microphoneDeviceChanged(deviceName: "\(started.deviceName)（首选麦克风不可用，已回退默认）"))
                    } else if shouldNotify || (!previousName.isEmpty && previousName != started.deviceName) {
                        onWarning?(.microphoneDeviceChanged(deviceName: started.deviceName))
                    }
                } catch {
                    let onWarning = self.state.withLock { $0.generation == expectedGen ? $0.onWarning : nil }
                    onWarning?(.captureError(engine: .processTap, message: "麦克风重连失败：\(error.localizedDescription)"))
                }
            }
            self.restartWorkItem = item
            self.queue.asyncAfter(deadline: .now() + backoffSeconds, execute: item)
        }
    }

    private func teardownWorkAndEngineOnlyOnQueue() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        pendingNotifyDeviceChanged = false
        recentConfigRestartTimestamps.removeAll()
        removeDefaultInputDeviceListener()
        let watchdog = state.withLock { s -> Task<Void, Never>? in
            let task = s.watchdogTask
            s.watchdogTask = nil
            return task
        }
        watchdog?.cancel()
        removeConfigChangeObserver()
        teardownEngineOnlyOnQueue()
    }

    private func stopOnQueue(bumpGeneration: Bool = true) {
        teardownWorkAndEngineOnlyOnQueue()
        state.withLock { s in
            if bumpGeneration {
                s.generation &+= 1
            }
            s.isRunning = false
            s.activeDeviceName = ""
            s.onSamples = nil
            s.onWarning = nil
        }
    }

    private func teardownEngineOnlyOnQueue() {
        activeTapSampleRate = 0
        activeTapChannelCount = 0
        if let existing = engine {
            existing.inputNode.removeTap(onBus: 0)
            existing.stop()
            existing.reset()
            engine = nil
        }
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}
