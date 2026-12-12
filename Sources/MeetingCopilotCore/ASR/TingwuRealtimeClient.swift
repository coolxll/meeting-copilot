import Foundation
import os

// MARK: - Errors & Options

public enum TingwuRealtimeError: Error, LocalizedError, Sendable, Equatable {
    case invalidJoinURL(String)
    case notConnected
    case handshakeTimedOut(TimeInterval)
    case taskFailed(status: Int, message: String)
    case connectionClosedBeforeStart(String)
    case encodingFailed(String)
    case backpressureOverflow
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJoinURL(let raw):
            return "无效的听悟 WebSocket 地址：\(TingwuRealtimeClient.redactURLForDisplay(raw))"
        case .notConnected:
            return "听悟实时转写连接尚未建立"
        case .handshakeTimedOut(let seconds):
            return "听悟实时转写握手超时（\(Int(seconds.rounded()))s）"
        case .taskFailed(let status, let message):
            return "听悟实时转写失败 (status=\(status))：\(message)"
        case .connectionClosedBeforeStart(let detail):
            return "听悟连接在开始转写前意外断开：\(detail)"
        case .encodingFailed(let detail):
            return "听悟控制帧序列化失败：\(detail)"
        case .backpressureOverflow:
            return "听悟实时音频发送队列持续拥塞，已触发背压熔断"
        case .protocolError(let detail):
            return detail
        }
    }
}

public struct TingwuStartOptions: Sendable, Equatable {
    public var sampleRate: Int
    public var enableIntermediateResult: Bool
    public var enablePunctuationPrediction: Bool
    public var enableInverseTextNormalization: Bool
    public var maxSentenceSilence: Int

    public init(
        sampleRate: Int = 16_000,
        enableIntermediateResult: Bool = true,
        enablePunctuationPrediction: Bool = true,
        enableInverseTextNormalization: Bool = true,
        maxSentenceSilence: Int = 800
    ) {
        self.sampleRate = sampleRate
        self.enableIntermediateResult = enableIntermediateResult
        self.enablePunctuationPrediction = enablePunctuationPrediction
        self.enableInverseTextNormalization = enableInverseTextNormalization
        self.maxSentenceSilence = maxSentenceSilence
    }
}

// MARK: - Inbound Protocol Events

public enum TingwuRealtimeEvent: Sendable, Equatable {
    case started(taskId: String)
    case sentenceBegin(index: Int, timeMs: Int)
    case intermediateResult(index: Int, text: String, timeMs: Int, speakerId: String?)
    case sentenceEnd(
        index: Int,
        text: String,
        beginTimeMs: Int,
        endTimeMs: Int,
        speakerId: String?,
        confidence: Double?
    )
    case completed
    case failed(status: Int, message: String)
}

// MARK: - Injectable WebSocket Transport (Strictly Zero-Cookie by Default)

public enum TingwuWebSocketMessage: Sendable, Equatable {
    case text(String)
    case binary(Data)
}

public protocol TingwuWebSocketConnection: Sendable {
    func send(_ message: TingwuWebSocketMessage) async throws
    func receive() async throws -> TingwuWebSocketMessage
    func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async
}

public protocol TingwuWebSocketTransport: Sendable {
    func connect(url: URL) async throws -> any TingwuWebSocketConnection
}

public final class URLSessionTingwuWebSocketConnection: TingwuWebSocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let closedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

    public init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    public func send(_ message: TingwuWebSocketMessage) async throws {
        switch message {
        case .text(let text):
            try await task.send(.string(text))
        case .binary(let data):
            try await task.send(.data(data))
        }
    }

    public func receive() async throws -> TingwuWebSocketMessage {
        let msg = try await task.receive()
        switch msg {
        case .string(let text):
            return .text(text)
        case .data(let data):
            return .binary(data)
        @unknown default:
            return .binary(Data())
        }
    }

    public func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async {
        let shouldClose = closedFlag.withLock { closed -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        task.cancel(with: code, reason: reason)
    }
}

/// Native zero-Cookie, zero-custom-header `URLSessionWebSocketTask` transport per ARCHITECTURE §5.1.
public final class URLSessionTingwuWebSocketTransport: TingwuWebSocketTransport, @unchecked Sendable {
    private let session: URLSession

    /// Builds a strictly ephemeral, zero-Cookie, zero-additional-header session configuration.
    public static func makeZeroCookieSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    public init() {
        self.session = URLSession(configuration: Self.makeZeroCookieSessionConfiguration())
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public func connect(url: URL) async throws -> any TingwuWebSocketConnection {
        guard let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else {
            throw TingwuRealtimeError.invalidJoinURL(url.absoluteString)
        }
        // Strictly pass raw URL (no custom headers, no cookies).
        let task = session.webSocketTask(with: url)
        task.resume()
        return URLSessionTingwuWebSocketConnection(task: task)
    }
}

// MARK: - Native Tingwu / NLS SpeechTranscriber WebSocket Client

public actor TingwuRealtimeClient {
    /// Strict 1024-byte Int16 PCM frame size (5 × 1024B = 5120B = 160ms @ 16kHz Mono Int16).
    public static let pcmFrameByteSize: Int = 1024

    private let transport: any TingwuWebSocketTransport
    private var connection: (any TingwuWebSocketConnection)?
    private var currentTaskId: String = ""
    private var currentAppKey: String?
    private var connected: Bool = false
    private var started: Bool = false
    private var completedReceived: Bool = false
    private var isStopping: Bool = false
    private var hasReportedError: Bool = false
    private var startFailureError: Error?

    private var pcmBuffer = Data()
    private var isSendingPCM: Bool = false
    private var pcmSendQueueWaiters: [CheckedContinuation<Void, Never>] = []
    private var sendIdleWaiter: CheckedContinuation<Bool, Never>?
    private var sendIdleTimeoutTask: Task<Void, Never>?
    private var stopCompletionWaiters: [CheckedContinuation<Void, Never>] = []

    private var receiveTask: Task<Void, Never>?
    private var eventStreamContinuation: AsyncStream<TingwuRealtimeEvent>.Continuation?
    private var eventConsumerTask: Task<Void, Never>?

    private var startWaitGeneration: UInt64 = 0
    private var startWaiter: CheckedContinuation<Void, Error>?
    private var startTimeoutTask: Task<Void, Never>?
    private var completionWaiter: CheckedContinuation<Void, Never>?
    private var completionTimeoutTask: Task<Void, Never>?

    public init(transport: any TingwuWebSocketTransport = URLSessionTingwuWebSocketTransport()) {
        self.transport = transport
    }

    deinit {
        receiveTask?.cancel()
        startTimeoutTask?.cancel()
        completionTimeoutTask?.cancel()
        sendIdleTimeoutTask?.cancel()
        eventStreamContinuation?.finish()
        eventConsumerTask?.cancel()
    }

    public var isConnected: Bool { connected }
    public var isStarted: Bool { started }
    public var taskId: String { currentTaskId }

    // MARK: - Lifecycle

    public func connectAndStart(
        joinURL: URL,
        options: TingwuStartOptions = TingwuStartOptions(),
        timeoutSeconds: TimeInterval = 10.0,
        onEvent: @escaping @Sendable (TingwuRealtimeEvent) async -> Void
    ) async throws {
        guard let scheme = joinURL.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else {
            throw TingwuRealtimeError.invalidJoinURL(joinURL.absoluteString)
        }

        await stop(drainTimeoutSeconds: 0.2)

        let taskId = Self.makeHex32()
        let resolvedAppKey = Self.resolveAppKey(for: joinURL)
        self.currentTaskId = taskId
        self.currentAppKey = resolvedAppKey
        self.pcmBuffer.removeAll(keepingCapacity: true)
        self.isStopping = false
        self.started = false
        self.completedReceived = false
        self.hasReportedError = false
        self.startFailureError = nil
        self.isSendingPCM = false

        let conn = try await transport.connect(url: joinURL)
        self.connection = conn
        self.connected = true

        // FIFO ordered event stream so callers always receive events in strict protocol order.
        let (stream, continuation) = AsyncStream<TingwuRealtimeEvent>.makeStream()
        self.eventStreamContinuation = continuation
        self.eventConsumerTask = Task {
            for await event in stream {
                await onEvent(event)
            }
        }

        let startJSON = try Self.makeStartTranscriptionJSON(
            taskId: taskId,
            appKey: resolvedAppKey,
            options: options
        )

        self.receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(connection: conn)
        }

        do {
            try await conn.send(.text(startJSON))
        } catch {
            await cleanupAfterFailure()
            throw error
        }

        // Wait for `TranscriptionStarted` or fail cleanly on timeout / TaskFailed / early disconnect.
        do {
            try await waitForStartConfirmation(timeoutSeconds: max(0.1, timeoutSeconds))
        } catch {
            await cleanupAfterFailure()
            throw error
        }
    }

    /// Converts 16 kHz Mono Float32 samples into Little-Endian Int16 PCM and emits strictly 1024-byte binary frames.
    public func sendAudio(samples: [Float]) async throws {
        guard !samples.isEmpty else { return }
        let pcm = Self.float32ToInt16PCM(samples)
        try await sendPCMBytes(pcm)
    }

    /// Buffers raw Little-Endian Int16 PCM bytes and emits strictly 1024-byte binary frames.
    /// Serialized against concurrent sends and `stop()`: once `stop()` begins, `sendPCMBytes` becomes
    /// a safe no-op and never transmits binary frames after `StopTranscription`.
    public func sendPCMBytes(_ pcmData: Data) async throws {
        if isStopping { return }
        guard connected, connection != nil else {
            throw TingwuRealtimeError.notConnected
        }
        guard !pcmData.isEmpty else { return }

        while isSendingPCM {
            if isStopping { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !self.isSendingPCM || self.isStopping {
                    continuation.resume()
                } else {
                    self.pcmSendQueueWaiters.append(continuation)
                }
            }
            if isStopping { return }
        }

        if isStopping { return }
        guard connected, let conn = connection else {
            throw TingwuRealtimeError.notConnected
        }

        isSendingPCM = true
        defer {
            isSendingPCM = false
            if isStopping {
                let queued = pcmSendQueueWaiters
                pcmSendQueueWaiters.removeAll()
                for waiter in queued {
                    waiter.resume()
                }
            } else if !pcmSendQueueWaiters.isEmpty {
                let next = pcmSendQueueWaiters.removeFirst()
                next.resume()
            }
            sendIdleTimeoutTask?.cancel()
            sendIdleTimeoutTask = nil
            if let idleWaiter = sendIdleWaiter {
                sendIdleWaiter = nil
                idleWaiter.resume(returning: true)
            }
        }

        pcmBuffer.append(pcmData)
        while !isStopping, connected, pcmBuffer.count >= Self.pcmFrameByteSize {
            let chunk = Data(pcmBuffer.prefix(Self.pcmFrameByteSize))
            pcmBuffer.removeFirst(Self.pcmFrameByteSize)
            do {
                try await conn.send(.binary(chunk))
            } catch {
                if isStopping { return }
                throw error
            }
        }
    }

    /// Immediately aborts the WebSocket connection without flushing PCM or sending `StopTranscription`.
    /// Safe to invoke when the underlying socket is wedged under network backpressure.
    public func abort() async {
        await stop(drainTimeoutSeconds: 0)
    }

    /// Flushes partial PCM bytes (aligned to 2 bytes), sends `StopTranscription`, drains final events up to `drainTimeoutSeconds`, and closes cleanly.
    /// Bounds outbound flush/stop sends by `drainTimeoutSeconds` so a wedged WebSocket can never hang `stop()`.
    /// Concurrent `stop()` callers await the same in-flight stop completion instead of returning early.
    public func stop(drainTimeoutSeconds: TimeInterval = 3.0) async {
        if isStopping {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if self.isStopping {
                    self.stopCompletionWaiters.append(continuation)
                } else {
                    continuation.resume()
                }
            }
            return
        }
        guard connection != nil || receiveTask != nil || eventConsumerTask != nil else {
            return
        }
        isStopping = true
        defer {
            isStopping = false
            let waiters = stopCompletionWaiters
            stopCompletionWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        // Unblock any queued sendPCMBytes callers immediately so they return as safe no-ops.
        if !pcmSendQueueWaiters.isEmpty {
            let queued = pcmSendQueueWaiters
            pcmSendQueueWaiters.removeAll()
            for waiter in queued {
                waiter.resume()
            }
        }

        var sentCleanStop = false
        if let conn = connection, connected, drainTimeoutSeconds > 0 {
            let stopStart = ProcessInfo.processInfo.systemUptime
            let sendIdle = await waitForInFlightPCMSend(timeoutSeconds: drainTimeoutSeconds)
            if sendIdle, connected {
                var remainingFrames: [Data] = []
                if !pcmBuffer.isEmpty {
                    if pcmBuffer.count % 2 != 0 {
                        pcmBuffer.append(0x00)
                    }
                    while !pcmBuffer.isEmpty {
                        let take = min(Self.pcmFrameByteSize, pcmBuffer.count)
                        remainingFrames.append(Data(pcmBuffer.prefix(take)))
                        pcmBuffer.removeFirst(take)
                    }
                }

                let stopJSON: String? = started
                    ? (try? Self.makeStopTranscriptionJSON(taskId: currentTaskId, appKey: currentAppKey))
                    : nil

                let elapsedBeforeSend = ProcessInfo.processInfo.systemUptime - stopStart
                let remainingForSend = drainTimeoutSeconds - elapsedBeforeSend
                if remainingForSend > 0.01 {
                    let sentOK = await Self.sendStopFramesWithTimeout(
                        conn: conn,
                        frames: remainingFrames,
                        stopJSON: stopJSON,
                        timeoutSeconds: remainingForSend
                    )
                    sentCleanStop = sentOK
                    if sentOK, stopJSON != nil {
                        let elapsed = ProcessInfo.processInfo.systemUptime - stopStart
                        let remainingDrain = drainTimeoutSeconds - elapsed
                        if remainingDrain > 0.01 {
                            await waitForCompletionDrain(timeoutSeconds: remainingDrain)
                        }
                    }
                }
            }
        }

        pcmBuffer.removeAll(keepingCapacity: false)
        connected = false
        started = false

        sendIdleTimeoutTask?.cancel()
        sendIdleTimeoutTask = nil
        if let idleWaiter = sendIdleWaiter {
            sendIdleWaiter = nil
            idleWaiter.resume(returning: false)
        }

        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        if let waiter = startWaiter {
            startWaiter = nil
            waiter.resume(throwing: TingwuRealtimeError.connectionClosedBeforeStart("Client stopped"))
        }

        completionTimeoutTask?.cancel()
        completionTimeoutTask = nil
        if let waiter = completionWaiter {
            completionWaiter = nil
            waiter.resume()
        }

        let rTask = receiveTask
        receiveTask = nil
        rTask?.cancel()

        let conn = connection
        connection = nil
        if let conn {
            let closeCode: URLSessionWebSocketTask.CloseCode = (drainTimeoutSeconds <= 0 || !sentCleanStop) ? .goingAway : .normalClosure
            await conn.close(code: closeCode, reason: nil)
        }

        eventStreamContinuation?.finish()
        eventStreamContinuation = nil
        let consumer = eventConsumerTask
        eventConsumerTask = nil
        if let consumer {
            if drainTimeoutSeconds <= 0 {
                consumer.cancel()
            } else {
                await consumer.value
            }
        }
    }

    private static func sendStopFramesWithTimeout(
        conn: any TingwuWebSocketConnection,
        frames: [Data],
        stopJSON: String?,
        timeoutSeconds: TimeInterval
    ) async -> Bool {
        guard !frames.isEmpty || stopJSON != nil else { return true }
        let sendTask = Task<Bool, Never> {
            for frame in frames {
                if Task.isCancelled { return false }
                do {
                    try await conn.send(.binary(frame))
                } catch {
                    return false
                }
            }
            if let stopJSON {
                if Task.isCancelled { return false }
                do {
                    try await conn.send(.text(stopJSON))
                } catch {
                    return false
                }
            }
            return true
        }

        let clamped = max(0.05, timeoutSeconds)
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finish: @Sendable (Bool) -> Void = { ok in
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: ok)
                }
            }

            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                guard !Task.isCancelled else { return }
                sendTask.cancel()
                await conn.close(code: .goingAway, reason: nil)
                finish(false)
            }

            Task {
                let ok = await sendTask.value
                timeoutTask.cancel()
                finish(ok)
            }
        }
    }

    // MARK: - Protocol Encoding & Parsing (Static & Testable)

    public static func makeHex32() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Redacts query parameters, fragments, and embedded userinfo from a URL before displaying in UI or logs.
    public static func redactURLForDisplay(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if var components = URLComponents(string: trimmed),
           let scheme = components.scheme, !scheme.isEmpty,
           let host = components.host, !host.isEmpty {
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            if let sanitized = components.string, !sanitized.isEmpty {
                return sanitized
            }
        }

        var sanitized = trimmed
        if let qIdx = sanitized.firstIndex(of: "?") {
            sanitized = String(sanitized[..<qIdx])
        }
        if let hashIdx = sanitized.firstIndex(of: "#") {
            sanitized = String(sanitized[..<hashIdx])
        }
        return sanitized
    }

    public static func extractAppKey(from joinURL: URL) -> String? {
        guard let components = URLComponents(url: joinURL, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return nil
        }
        for item in items {
            let lower = item.name.lowercased()
            if (lower == "appkey" || lower == "app_key"),
               let val = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                return val
            }
        }
        return nil
    }

    public static func hasMeetingCode(in joinURL: URL) -> Bool {
        guard let components = URLComponents(url: joinURL, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return false
        }
        return items.contains { item in
            let lower = item.name.lowercased()
            return lower == "mc" && (item.value?.isEmpty == false)
        }
    }

    public static func resolveAppKey(for joinURL: URL) -> String? {
        if let explicit = extractAppKey(from: joinURL) {
            return explicit
        }
        return hasMeetingCode(in: joinURL) ? nil : "default"
    }

    public static func makeStartTranscriptionJSON(
        taskId: String,
        appKey: String?,
        options: TingwuStartOptions = TingwuStartOptions(),
        messageId: String = makeHex32()
    ) throws -> String {
        var header: [String: JSONValue] = [
            "message_id": .string(messageId),
            "task_id": .string(taskId),
            "namespace": .string("SpeechTranscriber"),
            "name": .string("StartTranscription")
        ]
        if let appKey, !appKey.isEmpty {
            header["appkey"] = .string(appKey)
        }
        let payload: [String: JSONValue] = [
            "format": .string("pcm"),
            "sample_rate": .int(options.sampleRate),
            "enable_intermediate_result": .bool(options.enableIntermediateResult),
            "enable_punctuation_prediction": .bool(options.enablePunctuationPrediction),
            "enable_inverse_text_normalization": .bool(options.enableInverseTextNormalization),
            "max_sentence_silence": .int(options.maxSentenceSilence)
        ]
        let root: JSONValue = .object([
            "header": .object(header),
            "payload": .object(payload)
        ])
        return try encodeJSONValue(root)
    }

    public static func makeStopTranscriptionJSON(
        taskId: String,
        appKey: String?,
        messageId: String = makeHex32()
    ) throws -> String {
        var header: [String: JSONValue] = [
            "message_id": .string(messageId),
            "task_id": .string(taskId),
            "namespace": .string("SpeechTranscriber"),
            "name": .string("StopTranscription")
        ]
        if let appKey, !appKey.isEmpty {
            header["appkey"] = .string(appKey)
        }
        let root: JSONValue = .object([
            "header": .object(header)
        ])
        return try encodeJSONValue(root)
    }

    public static func float32ToInt16PCM(_ samples: [Float]) -> Data {
        var out = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let finite = sample.isFinite ? sample : 0.0
            let clamped = max(-1.0, min(1.0, finite))
            let scaled = Int16((clamped * 32767.0).rounded())
            var le = scaled.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        return out
    }

    public static func parseServerMessage(_ rawText: String) -> TingwuRealtimeEvent? {
        guard let data = rawText.data(using: .utf8),
              let root = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              let header = root["header"]?.objectValue else {
            return nil
        }

        let name = header["name"]?.stringValue ?? ""
        let status = extractInt(header["status"]) ?? 0
        let statusText = header["status_text"]?.stringValue
            ?? header["status_message"]?.stringValue
            ?? ""
        let taskId = header["task_id"]?.stringValue ?? ""
        let payload = root["payload"]?.objectValue ?? [:]

        switch name {
        case "TranscriptionStarted":
            if status != 0 && status != 20_000_000 {
                return .failed(
                    status: status,
                    message: statusText.isEmpty ? "TranscriptionStarted error (\(status))" : statusText
                )
            }
            return .started(taskId: taskId)

        case "SentenceBegin":
            let index = extractInt(payload["index"]) ?? 0
            let timeMs = extractInt(payload["time"]) ?? extractInt(payload["begin_time"]) ?? 0
            return .sentenceBegin(index: index, timeMs: timeMs)

        case "TranscriptionResultChanged":
            let index = extractInt(payload["index"]) ?? 0
            let stashObj = payload["stash_result"]?.objectValue
            let text = payload["result"]?.stringValue
                ?? stashObj?["text"]?.stringValue
                ?? ""
            let timeMs = extractInt(payload["time"])
                ?? extractInt(payload["begin_time"])
                ?? extractInt(stashObj?["beginTime"])
                ?? 0
            let speakerId = extractSpeakerId(from: payload)
            return .intermediateResult(
                index: index,
                text: text,
                timeMs: max(0, timeMs),
                speakerId: speakerId
            )

        case "SentenceEnd":
            let index = extractInt(payload["index"]) ?? 0
            let text = payload["result"]?.stringValue ?? ""
            let endTimeMs = extractInt(payload["time"])
                ?? extractInt(payload["end_time"])
                ?? 0
            let beginTimeMs = extractInt(payload["begin_time"]) ?? endTimeMs
            let speakerId = extractSpeakerId(from: payload)
            let confidence = payload["confidence"]?.doubleValue
            return .sentenceEnd(
                index: index,
                text: text,
                beginTimeMs: max(0, beginTimeMs),
                endTimeMs: max(max(0, beginTimeMs), endTimeMs),
                speakerId: speakerId,
                confidence: confidence
            )

        case "TranscriptionCompleted":
            return .completed

        case "TaskFailed":
            let msg = statusText.isEmpty ? "Tingwu TaskFailed (\(status))" : statusText
            return .failed(status: status, message: msg)

        default:
            if status != 0 && status != 20_000_000 {
                let msg = statusText.isEmpty ? "Tingwu error (\(status))" : statusText
                return .failed(status: status, message: msg)
            }
            return nil
        }
    }

    // MARK: - Private Receive Loop & Waiters

    private func runReceiveLoop(connection conn: any TingwuWebSocketConnection) async {
        while !Task.isCancelled {
            do {
                let msg = try await conn.receive()
                switch msg {
                case .text(let text):
                    guard let event = Self.parseServerMessage(text) else { continue }
                    handleParsedEvent(event)
                    if case .completed = event {
                        return
                    }
                    if case .failed = event {
                        return
                    }
                case .binary:
                    break
                }
            } catch {
                handleReceiveTermination(error: error)
                return
            }
        }
    }

    private func handleParsedEvent(_ event: TingwuRealtimeEvent) {
        switch event {
        case .started:
            started = true
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            if let waiter = startWaiter {
                startWaiter = nil
                waiter.resume()
            }
            eventStreamContinuation?.yield(event)

        case .completed:
            completedReceived = true
            eventStreamContinuation?.yield(event)
            completionTimeoutTask?.cancel()
            completionTimeoutTask = nil
            if let waiter = completionWaiter {
                completionWaiter = nil
                waiter.resume()
            }

        case .failed(let status, let message):
            connected = false
            completedReceived = true
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            let taskErr = TingwuRealtimeError.taskFailed(status: status, message: message)
            if !started && startFailureError == nil {
                startFailureError = taskErr
            }
            if let waiter = startWaiter {
                startWaiter = nil
                waiter.resume(throwing: taskErr)
            }
            if !hasReportedError {
                hasReportedError = true
                eventStreamContinuation?.yield(event)
            }
            completionTimeoutTask?.cancel()
            completionTimeoutTask = nil
            if let waiter = completionWaiter {
                completionWaiter = nil
                waiter.resume()
            }

        case .sentenceBegin, .intermediateResult, .sentenceEnd:
            eventStreamContinuation?.yield(event)
        }
    }

    private func handleReceiveTermination(error: Error) {
        connected = false
        completedReceived = true
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        let closeErr = TingwuRealtimeError.connectionClosedBeforeStart(error.localizedDescription)
        if !started && startFailureError == nil {
            startFailureError = closeErr
        }
        if let waiter = startWaiter {
            startWaiter = nil
            waiter.resume(throwing: closeErr)
        }
        if !isStopping && started && !hasReportedError {
            hasReportedError = true
            eventStreamContinuation?.yield(.failed(status: -1, message: error.localizedDescription))
        }
        completionTimeoutTask?.cancel()
        completionTimeoutTask = nil
        if let waiter = completionWaiter {
            completionWaiter = nil
            waiter.resume()
        }
    }

    private func waitForStartConfirmation(timeoutSeconds: TimeInterval) async throws {
        try Task.checkCancellation()
        if started { return }
        if let err = startFailureError {
            throw err
        }
        startWaitGeneration &+= 1
        let waitGen = startWaitGeneration

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if self.started {
                    continuation.resume()
                    return
                }
                if let err = self.startFailureError {
                    continuation.resume(throwing: err)
                    return
                }
                if !self.connected {
                    continuation.resume(throwing: TingwuRealtimeError.connectionClosedBeforeStart("Connection closed"))
                    return
                }
                self.startWaiter = continuation
                self.startTimeoutTask?.cancel()
                self.startTimeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    await self?.handleStartTimeout(timeoutSeconds: timeoutSeconds, generation: waitGen)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.handleStartCancellation(generation: waitGen)
            }
        }
    }

    private func handleStartCancellation(generation: UInt64) {
        guard startWaitGeneration == generation else { return }
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        if let waiter = startWaiter {
            startWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }

    private func handleStartTimeout(timeoutSeconds: TimeInterval, generation: UInt64) {
        guard startWaitGeneration == generation else { return }
        guard let waiter = startWaiter else { return }
        startWaiter = nil
        waiter.resume(throwing: TingwuRealtimeError.handshakeTimedOut(timeoutSeconds))
    }

    private func waitForInFlightPCMSend(timeoutSeconds: TimeInterval) async -> Bool {
        guard isSendingPCM else { return true }
        let clamped = max(0.05, timeoutSeconds)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            if !self.isSendingPCM {
                continuation.resume(returning: true)
                return
            }
            self.sendIdleWaiter = continuation
            self.sendIdleTimeoutTask?.cancel()
            self.sendIdleTimeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.handleSendIdleTimeout()
            }
        }
    }

    private func handleSendIdleTimeout() {
        sendIdleTimeoutTask = nil
        if let waiter = sendIdleWaiter {
            sendIdleWaiter = nil
            waiter.resume(returning: false)
        }
    }

    private func waitForCompletionDrain(timeoutSeconds: TimeInterval) async {
        guard connected, !completedReceived else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !self.connected || self.completedReceived {
                continuation.resume()
                return
            }
            self.completionWaiter = continuation
            self.completionTimeoutTask?.cancel()
            self.completionTimeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.handleCompletionTimeout()
            }
        }
    }

    private func handleCompletionTimeout() {
        guard let waiter = completionWaiter else { return }
        completionWaiter = nil
        waiter.resume()
    }

    private func cleanupAfterFailure() async {
        connected = false
        started = false
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        if let waiter = startWaiter {
            startWaiter = nil
            waiter.resume(throwing: TingwuRealtimeError.connectionClosedBeforeStart("Connection aborted"))
        }
        sendIdleTimeoutTask?.cancel()
        sendIdleTimeoutTask = nil
        if let idleWaiter = sendIdleWaiter {
            sendIdleWaiter = nil
            idleWaiter.resume(returning: false)
        }
        if !pcmSendQueueWaiters.isEmpty {
            let queued = pcmSendQueueWaiters
            pcmSendQueueWaiters.removeAll()
            for waiter in queued {
                waiter.resume()
            }
        }
        receiveTask?.cancel()
        receiveTask = nil
        if let conn = connection {
            connection = nil
            await conn.close(code: .goingAway, reason: nil)
        }
        eventStreamContinuation?.finish()
        eventStreamContinuation = nil
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
    }

    // MARK: - JSON Extraction Helpers

    private static func encodeJSONValue(_ value: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(value)
            guard let text = String(data: data, encoding: .utf8) else {
                throw TingwuRealtimeError.encodingFailed("UTF-8 conversion failed")
            }
            return text
        } catch let err as TingwuRealtimeError {
            throw err
        } catch {
            throw TingwuRealtimeError.encodingFailed(error.localizedDescription)
        }
    }

    private static func extractSpeakerId(from payload: [String: JSONValue]) -> String? {
        if let direct = extractFlexibleString(payload["speaker_id"]) {
            return direct
        }
        if let stash = payload["stash_result"]?.objectValue,
           let fromStash = extractFlexibleString(stash["speaker_id"]) {
            return fromStash
        }
        if let fallback = extractFlexibleString(payload["speaker"]) {
            return fallback
        }
        if let words = payload["words"]?.arrayValue,
           let firstObj = words.first?.objectValue,
           let fromWord = extractFlexibleString(firstObj["speaker_id"]) {
            return fromWord
        }
        return nil
    }

    private static func extractFlexibleString(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let str):
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .int(let num):
            return String(num)
        case .double(let dbl):
            if dbl.isFinite && dbl.rounded() == dbl {
                return String(Int(dbl))
            }
            return dbl.isFinite ? String(dbl) : nil
        default:
            return nil
        }
    }

    private static func extractInt(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .int(let num):
            return num
        case .double(let dbl):
            return dbl.isFinite ? Int(dbl.rounded()) : nil
        case .string(let str):
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }
}
