import Foundation
import CoreAudio
import AudioToolbox
import os

public enum CoreAudioProcessTapError: Error, LocalizedError, Sendable {
    case unsupportedMacOSVersion
    case createTapFailed(OSStatus)
    case readTapFormatFailed(OSStatus)
    case readTapUIDFailed(OSStatus)
    case createAggregateFailed(OSStatus)
    case createIOProcFailed(OSStatus)
    case startDeviceFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unsupportedMacOSVersion:
            return "Core Audio Process Tap 需要 macOS 14.2 及以上系统"
        case .createTapFailed(let s):
            return "创建系统音频 Tap 失败 (OSStatus: \(s))，请检查「仅录制系统音频」权限"
        case .readTapFormatFailed(let s):
            return "读取系统音频 Tap 格式失败 (OSStatus: \(s))"
        case .readTapUIDFailed(let s):
            return "读取系统音频 Tap UID 失败 (OSStatus: \(s))"
        case .createAggregateFailed(let s):
            return "创建私有聚合音频设备失败 (OSStatus: \(s))"
        case .createIOProcFailed(let s):
            return "注册音频 IO 回调失败 (OSStatus: \(s))"
        case .startDeviceFailed(let s):
            return "启动系统音频采集设备失败 (OSStatus: \(s))"
        }
    }
}

public final class CoreAudioProcessTapCapture: SystemAudioCaptureProvider, @unchecked Sendable {
    public let engineKind: CaptureEngineKind = .processTap

    private struct SendableListenerBlock: @unchecked Sendable {
        let block: AudioObjectPropertyListenerBlock
    }

    private struct SharedState: Sendable {
        var generation: UInt64 = 0
        var isRunning: Bool = false
        var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var sampleRate: Double = 48_000.0
        var channelCount: Int = 2
        var isInterleaved: Bool = true
        var lastNonZeroSignalAt: Date = Date()
        var zeroSignalWarningSent: Bool = false
        var hasEverSeenNonZeroSignal: Bool = false
        var onSamples: (@Sendable (RawAudioFrameBatch) -> Void)?
        var onWarning: (@Sendable (AudioCaptureWarning) -> Void)?
        var routeListenerBlock: SendableListenerBlock?
        var observedDefaultOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var watchdogTask: Task<Void, Never>?
        var rebuildTask: Task<Void, Never>?
        var isRebuildLoopActive: Bool = false
        var pendingRebuildVersion: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: SharedState())
    private let ioQueue = DispatchQueue(label: "com.meetingcopilot.processtap.io", qos: .userInteractive)
    private let listenerQueue = DispatchQueue(label: "com.meetingcopilot.processtap.route", qos: .utility)

    private let watchdogThresholdSec: TimeInterval

    public init(watchdogThresholdSec: TimeInterval = 8.0) {
        self.watchdogThresholdSec = watchdogThresholdSec
    }

    deinit {
        teardownSynchronously()
    }

    public func start(
        onSamples: @escaping @Sendable (RawAudioFrameBatch) -> Void,
        onWarning: @escaping @Sendable (AudioCaptureWarning) -> Void
    ) async throws {
        guard #available(macOS 14.2, *) else {
            throw CoreAudioProcessTapError.unsupportedMacOSVersion
        }

        await stop()

        let expectedGen = state.withLock { s -> UInt64 in
            s.generation &+= 1
            s.onSamples = onSamples
            s.onWarning = onWarning
            s.lastNonZeroSignalAt = Date()
            s.zeroSignalWarningSent = false
            s.hasEverSeenNonZeroSignal = false
            s.isRunning = true
            return s.generation
        }

        do {
            try await setupTapAndAggregateDevice(expectedGeneration: expectedGen)
            let stillCurrent = state.withLock { $0.generation == expectedGen && $0.isRunning }
            guard stillCurrent else {
                throw CancellationError()
            }
            installDefaultOutputRouteListener()
            startZeroRMSWatchdog()
        } catch {
            let shouldTeardown = state.withLock { $0.generation == expectedGen }
            if shouldTeardown {
                teardownSynchronously()
            }
            if error is CancellationError {
                return
            }
            throw error
        }
    }

    public func stop() async {
        removeDefaultOutputRouteListener()
        let (watchdog, rebuild) = state.withLock { s -> (Task<Void, Never>?, Task<Void, Never>?) in
            s.generation &+= 1
            s.isRunning = false
            s.onSamples = nil
            s.onWarning = nil
            let tasks = (s.watchdogTask, s.rebuildTask)
            s.watchdogTask = nil
            s.rebuildTask = nil
            return tasks
        }
        watchdog?.cancel()
        rebuild?.cancel()
        await rebuild?.value
        destroyCoreAudioHandlesOnly()
    }

    // MARK: - Setup & Retry (Sequoia 15.7.x safe)

    @available(macOS 14.2, *)
    private func setupTapAndAggregateDevice(expectedGeneration: UInt64) async throws {
        guard state.withLock({ $0.generation == expectedGeneration && $0.isRunning }) else {
            throw CancellationError()
        }

        let excludedProcesses = resolveSelfAudioProcessObjectIDs()
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tapDesc.name = "MeetingCopilot System Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let createStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard createStatus == noErr, tapID != kAudioObjectUnknown else {
            throw CoreAudioProcessTapError.createTapFailed(createStatus)
        }

        // Sequoia 15.7.x race mitigation: retry reading kAudioTapPropertyFormat up to 10 × 50ms.
        let streamFormat: AudioStreamBasicDescription
        do {
            streamFormat = try await readTapFormatWithRetry(tapID: tapID, maxAttempts: 10, delayNanoseconds: 50_000_000)
        } catch {
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }

        // Re-check generation after async suspension; if stopped or superseded, destroy tap immediately.
        guard state.withLock({ $0.generation == expectedGeneration && $0.isRunning }) else {
            AudioHardwareDestroyProcessTap(tapID)
            throw CancellationError()
        }

        let tapUID: String
        if let fetchedUID = readTapUID(tapID: tapID), !fetchedUID.isEmpty {
            tapUID = fetchedUID
        } else {
            tapUID = tapDesc.uuid.uuidString
        }

        let aggregateUID = "com.meetingcopilot.aggregate.\(UUID().uuidString)"
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MeetingCopilot-Tap-\(UUID().uuidString.prefix(8))",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
        guard aggStatus == noErr, aggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            throw CoreAudioProcessTapError.createAggregateFailed(aggStatus)
        }

        let resolvedTapID = tapID
        let resolvedAggregateID = aggregateID
        let detectedSampleRate = streamFormat.mSampleRate > 0 ? streamFormat.mSampleRate : 48_000.0
        let detectedChannels = max(1, Int(streamFormat.mChannelsPerFrame))
        let isNonInterleaved = (streamFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        let stillValidBeforeIO = state.withLock { s -> Bool in
            guard s.generation == expectedGeneration, s.isRunning else { return false }
            s.sampleRate = detectedSampleRate
            s.channelCount = detectedChannels
            s.isInterleaved = !isNonInterleaved
            return true
        }
        guard stillValidBeforeIO else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw CancellationError()
        }

        var ioProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.handleIOBufferList(inInputData)
        }
        guard ioStatus == noErr, let validProcID = ioProcID else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw CoreAudioProcessTapError.createIOProcFailed(ioStatus)
        }

        let startStatus = AudioDeviceStart(aggregateID, validProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, validProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw CoreAudioProcessTapError.startDeviceFailed(startStatus)
        }

        // Only store handles if generation is still active; otherwise tear down immediately to prevent leaks.
        let committed = state.withLock { s -> Bool in
            guard s.generation == expectedGeneration, s.isRunning else { return false }
            s.tapID = resolvedTapID
            s.aggregateDeviceID = resolvedAggregateID
            s.ioProcID = validProcID
            return true
        }
        if !committed {
            _ = AudioDeviceStop(resolvedAggregateID, validProcID)
            _ = AudioDeviceDestroyIOProcID(resolvedAggregateID, validProcID)
            _ = AudioHardwareDestroyAggregateDevice(resolvedAggregateID)
            _ = AudioHardwareDestroyProcessTap(resolvedTapID)
            throw CancellationError()
        }
    }

    private func handleIOBufferList(_ inputData: UnsafePointer<AudioBufferList>) {
        // Real-time audio callback: NO disk I/O, NO network, NO MainActor access.
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !bufferList.isEmpty else { return }

        let (sampleRate, configuredChannels, onSamples) = state.withLock { s in
            (s.sampleRate, s.channelCount, s.onSamples)
        }
        guard let onSamples else { return }

        var samples: [Float] = []
        let isInterleaved: Bool
        let channelCount: Int

        if bufferList.count == 1 {
            let buf = bufferList[0]
            guard let ptr = buf.mData else { return }
            let floatCount = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            guard floatCount > 0 else { return }
            let typed = ptr.bindMemory(to: Float.self, capacity: floatCount)
            samples = Array(UnsafeBufferPointer(start: typed, count: floatCount))
            channelCount = max(1, Int(buf.mNumberChannels))
            isInterleaved = true
        } else {
            channelCount = bufferList.count
            isInterleaved = false
            var totalFloats = 0
            for buf in bufferList {
                totalFloats += Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            }
            guard totalFloats > 0 else { return }
            samples.reserveCapacity(totalFloats)
            for buf in bufferList {
                guard let ptr = buf.mData else { continue }
                let count = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                let typed = ptr.bindMemory(to: Float.self, capacity: count)
                samples.append(contentsOf: UnsafeBufferPointer(start: typed, count: count))
            }
        }

        guard !samples.isEmpty else { return }

        observeSamples(samples)

        let batch = RawAudioFrameBatch(
            samples: samples,
            sampleRate: sampleRate,
            channelCount: channelCount > 0 ? channelCount : configuredChannels,
            isInterleaved: isInterleaved
        )
        onSamples(batch)
    }

    internal func observeSamples(_ samples: [Float], now: Date = Date()) {
        guard !samples.isEmpty else { return }
        let rms = AudioResampler.computeRMS(samples)
        guard rms > 1e-6 else { return }

        let recoveryCallback: (@Sendable (AudioCaptureWarning) -> Void)? = state.withLock { s in
            s.lastNonZeroSignalAt = now
            s.hasEverSeenNonZeroSignal = true
            if s.zeroSignalWarningSent {
                s.zeroSignalWarningSent = false
                return s.onWarning
            }
            return nil
        }
        recoveryCallback?(.captureRecovered(engine: .processTap))
    }

    internal func startSimulatedSessionForTesting(
        onWarning: @escaping @Sendable (AudioCaptureWarning) -> Void,
        startWatchdog: Bool = true
    ) {
        state.withLock { s in
            s.generation &+= 1
            s.isRunning = true
            s.lastNonZeroSignalAt = Date()
            s.zeroSignalWarningSent = false
            s.hasEverSeenNonZeroSignal = false
            s.onWarning = onWarning
        }
        if startWatchdog {
            startZeroRMSWatchdog()
        }
    }

    internal func evaluateZeroRMSWatchdog(
        now: Date = Date()
    ) -> (shouldStopWatchdog: Bool, warningCallback: (@Sendable (AudioCaptureWarning) -> Void)?) {
        let threshold = watchdogThresholdSec
        return state.withLock { s in
            guard s.isRunning else { return (true, nil) }
            if s.hasEverSeenNonZeroSignal {
                return (true, nil)
            }
            guard !s.zeroSignalWarningSent else { return (false, nil) }
            let elapsed = now.timeIntervalSince(s.lastNonZeroSignalAt)
            if elapsed >= threshold {
                s.zeroSignalWarningSent = true
                return (false, s.onWarning)
            }
            return (false, nil)
        }
    }

    // MARK: - Route Change Recovery & Zero-RMS Watchdog

    private static func defaultOutputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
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

    private func installDefaultOutputRouteListener() {
        removeDefaultOutputRouteListener()
        let initialOutputID = Self.defaultOutputDeviceID()
        state.withLock { $0.observedDefaultOutputDeviceID = initialOutputID }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let currentOutputID = Self.defaultOutputDeviceID()
            let changed = self.state.withLock { s -> Bool in
                guard s.isRunning else { return false }
                guard currentOutputID != AudioDeviceID(kAudioObjectUnknown),
                      currentOutputID != s.observedDefaultOutputDeviceID else {
                    return false
                }
                s.observedDefaultOutputDeviceID = currentOutputID
                return true
            }
            if changed {
                self.scheduleRouteRebuild()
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
            state.withLock { $0.routeListenerBlock = wrapped }
        }
    }

    private func removeDefaultOutputRouteListener() {
        let wrapped = state.withLock { s -> SendableListenerBlock? in
            let existing = s.routeListenerBlock
            s.routeListenerBlock = nil
            return existing
        }
        guard let block = wrapped?.block else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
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

    private func scheduleRouteRebuild() {
        let shouldSpawn = state.withLock { s -> Bool in
            guard s.isRunning else { return false }
            s.pendingRebuildVersion &+= 1
            if s.isRebuildLoopActive {
                return false
            }
            s.isRebuildLoopActive = true
            return true
        }
        guard shouldSpawn else { return }

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runSerializedRebuildLoop()
        }

        let shouldCancel = state.withLock { s -> Bool in
            if s.isRunning {
                s.rebuildTask = task
                return false
            } else {
                s.isRebuildLoopActive = false
                return true
            }
        }
        if shouldCancel {
            task.cancel()
        }
    }

    private func runSerializedRebuildLoop() async {
        defer {
            state.withLock { s in
                s.isRebuildLoopActive = false
                s.rebuildTask = nil
            }
        }

        while !Task.isCancelled {
            let observedVersion = state.withLock { $0.pendingRebuildVersion }
            // Debounce rapid Bluetooth/AirPods routing transitions.
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            let nextStep: (shouldDebounceAgain: Bool, generation: UInt64, onWarning: (@Sendable (AudioCaptureWarning) -> Void)?)? = state.withLock { s in
                guard s.isRunning else { return nil }
                if s.pendingRebuildVersion != observedVersion {
                    return (true, 0, nil)
                }
                s.generation &+= 1
                return (false, s.generation, s.onWarning)
            }
            guard let step = nextStep else { return }
            if step.shouldDebounceAgain {
                continue
            }

            let expectedGen = step.generation
            let onWarning = step.onWarning
            let deviceName = EchoGuard.defaultOutputDeviceName()

            destroyCoreAudioHandlesOnly()
            if #available(macOS 14.2, *) {
                do {
                    try await setupTapAndAggregateDevice(expectedGeneration: expectedGen)
                    let stillCurrent = state.withLock { s -> Bool in
                        guard s.isRunning, s.generation == expectedGen else { return false }
                        s.lastNonZeroSignalAt = Date()
                        s.zeroSignalWarningSent = false
                        return true
                    }
                    if stillCurrent {
                        onWarning?(.routeChanged(deviceName: deviceName))
                    }
                } catch is CancellationError {
                    return
                } catch {
                    let stillCurrent = state.withLock { $0.isRunning && $0.generation == expectedGen }
                    if stillCurrent {
                        onWarning?(.captureError(engine: .processTap, message: error.localizedDescription))
                    }
                }
            }

            let finished = state.withLock { s -> Bool in
                if !s.isRunning || s.pendingRebuildVersion == observedVersion {
                    s.isRebuildLoopActive = false
                    s.rebuildTask = nil
                    return true
                }
                return false
            }
            if finished {
                return
            }
        }
    }

    private func startZeroRMSWatchdog() {
        let threshold = watchdogThresholdSec
        let pollSeconds = min(1.0, max(0.05, threshold / 4.0))
        let pollNanoseconds = UInt64(pollSeconds * 1_000_000_000.0)
        let newTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
                guard !Task.isCancelled, let self else { return }
                let evaluation = self.evaluateZeroRMSWatchdog()
                if let notify = evaluation.warningCallback {
                    notify(.systemAudioZeroSignal(
                        seconds: threshold,
                        suggestion: "系统音频连续 \(Int(threshold)) 秒无信号：请检查「系统设置 → 隐私与安全性 → 录屏与系统录音」底部“仅录制系统音频”权限，或在蓝牙通话时一键切换至 ScreenCaptureKit。"
                    ))
                }
                if evaluation.shouldStopWatchdog {
                    return
                }
            }
        }
        let previous = state.withLock { s -> Task<Void, Never>? in
            let old = s.watchdogTask
            s.watchdogTask = newTask
            return old
        }
        previous?.cancel()
    }

    // MARK: - Strict Teardown

    private func teardownSynchronously() {
        removeDefaultOutputRouteListener()
        let (watchdog, rebuild) = state.withLock { s -> (Task<Void, Never>?, Task<Void, Never>?) in
            s.generation &+= 1
            s.isRunning = false
            s.onSamples = nil
            s.onWarning = nil
            let tasks = (s.watchdogTask, s.rebuildTask)
            s.watchdogTask = nil
            s.rebuildTask = nil
            return tasks
        }
        watchdog?.cancel()
        rebuild?.cancel()
        destroyCoreAudioHandlesOnly()
    }

    private func destroyCoreAudioHandlesOnly() {
        let (tapID, aggID, ioProcID) = state.withLock { s -> (AudioObjectID, AudioObjectID, AudioDeviceIOProcID?) in
            let current = (s.tapID, s.aggregateDeviceID, s.ioProcID)
            s.tapID = AudioObjectID(kAudioObjectUnknown)
            s.aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
            s.ioProcID = nil
            return current
        }

        if aggID != kAudioObjectUnknown {
            if let proc = ioProcID {
                _ = AudioDeviceStop(aggID, proc)
                _ = AudioDeviceDestroyIOProcID(aggID, proc)
            }
            _ = AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
        }
    }

    // MARK: - CoreAudio Helpers

    private func resolveSelfAudioProcessObjectIDs() -> [AudioObjectID] {
        var pid = ProcessInfo.processInfo.processIdentifier
        var processObjectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &processObjectID
        )
        if status == noErr && processObjectID != kAudioObjectUnknown {
            return [processObjectID]
        }
        return []
    }

    private func readTapFormatWithRetry(
        tapID: AudioObjectID,
        maxAttempts: Int,
        delayNanoseconds: UInt64
    ) async throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var lastStatus: OSStatus = noErr

        for attempt in 0..<maxAttempts {
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
            if status == noErr {
                return asbd
            }
            lastStatus = status
            if attempt + 1 < maxAttempts {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            }
        }
        throw CoreAudioProcessTapError.readTapFormatFailed(lastStatus)
    }

    private func readTapUID(tapID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfUID = uid?.takeRetainedValue() else { return nil }
        return cfUID as String
    }
}
