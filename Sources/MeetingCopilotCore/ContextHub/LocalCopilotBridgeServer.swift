import CryptoKit
import Foundation
import Network
import os

public enum LocalCopilotBridgeError: Error, LocalizedError, Sendable, Equatable {
    case invalidPort(UInt16)
    case listenerFailed(String)
    case notConnected
    case disconnectedDuringRequest
    case noProvidersSelected
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "无效的本地伴侣插件端口: \(port)"
        case .listenerFailed(let msg):
            return "启动本地 WebSocket Bridge 失败: \(msg)"
        case .notConnected:
            return "Chrome 伴侣插件未连接"
        case .disconnectedDuringRequest:
            return "Chrome 伴侣插件连接中断"
        case .noProvidersSelected:
            return "未选择可用的 AI 引擎"
        case .encodingFailed(let msg):
            return "请求序列化失败: \(msg)"
        }
    }
}

// MARK: - RFC 6455 Frame Codec

internal enum WebSocketFrameOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

internal struct WebSocketFrame: Sendable, Equatable {
    let fin: Bool
    let opcode: WebSocketFrameOpcode
    let payload: Data
}

internal enum WebSocketFrameDecodeResult: Sendable, Equatable {
    case incomplete
    case frame(WebSocketFrame, bytesConsumed: Int)
    case protocolError(String)
    case payloadTooLarge
}

internal enum WebSocketFrameCodec {
    static let maxPreAuthFramePayloadBytes: Int = 64 * 1024 // 64 KB cap before auth completes
    static let maxFramePayloadBytes: Int = 24 * 1024 * 1024 // 24 MB cap post-auth (supports large transcript attachments)
    static let webSocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    static func computeAcceptKey(for secWebSocketKey: String) -> String {
        let combined = secWebSocketKey.trimmingCharacters(in: .whitespacesAndNewlines) + webSocketGUID
        let digest = Insecure.SHA1.hash(data: Data(combined.utf8))
        return Data(digest).base64EncodedString()
    }

    /// Decodes a single client-to-server RFC 6455 frame from `buffer`.
    static func decodeClientFrame(
        from buffer: Data,
        requireMasked: Bool = true,
        maxPayloadBytes: Int = maxFramePayloadBytes
    ) -> WebSocketFrameDecodeResult {
        guard buffer.count >= 2 else { return .incomplete }

        let base = buffer.startIndex
        let b0 = buffer[base]
        let b1 = buffer[buffer.index(base, offsetBy: 1)]

        let fin = (b0 & 0x80) != 0
        let rsv = b0 & 0x70
        guard rsv == 0 else {
            return .protocolError("Non-zero RSV bits are not supported")
        }

        let rawOpcode = b0 & 0x0F
        guard let opcode = WebSocketFrameOpcode(rawValue: rawOpcode) else {
            return .protocolError("Unsupported WebSocket opcode: \(rawOpcode)")
        }

        let isControl = (rawOpcode & 0x08) != 0
        if isControl && !fin {
            return .protocolError("Control frames must not be fragmented")
        }

        let masked = (b1 & 0x80) != 0
        if requireMasked && !masked {
            return .protocolError("Client-to-server frames must be masked")
        }

        let len7 = UInt64(b1 & 0x7F)
        var offset = 2
        let payloadLengthU64: UInt64

        if len7 < 126 {
            payloadLengthU64 = len7
        } else if len7 == 126 {
            guard !isControl else {
                return .protocolError("Control frame payload exceeds 125 bytes")
            }
            guard buffer.count >= offset + 2 else { return .incomplete }
            let hi = UInt64(buffer[buffer.index(base, offsetBy: offset)])
            let lo = UInt64(buffer[buffer.index(base, offsetBy: offset + 1)])
            payloadLengthU64 = (hi << 8) | lo
            offset += 2
        } else {
            guard !isControl else {
                return .protocolError("Control frame payload exceeds 125 bytes")
            }
            guard buffer.count >= offset + 8 else { return .incomplete }
            var value: UInt64 = 0
            for i in 0..<8 {
                value = (value << 8) | UInt64(buffer[buffer.index(base, offsetBy: offset + i)])
            }
            // RFC 6455 §5.2: most significant bit MUST be 0.
            guard (value & 0x8000_0000_0000_0000) == 0 else {
                return .protocolError("64-bit payload length has MSB set")
            }
            payloadLengthU64 = value
            offset += 8
        }

        if payloadLengthU64 > UInt64(maxPayloadBytes) {
            return .payloadTooLarge
        }
        let payloadLength = Int(payloadLengthU64)

        let maskLen = masked ? 4 : 0
        let totalNeeded = offset + maskLen + payloadLength
        guard buffer.count >= totalNeeded else { return .incomplete }

        var payload = Data(count: payloadLength)
        if masked {
            let m0 = buffer[buffer.index(base, offsetBy: offset)]
            let m1 = buffer[buffer.index(base, offsetBy: offset + 1)]
            let m2 = buffer[buffer.index(base, offsetBy: offset + 2)]
            let m3 = buffer[buffer.index(base, offsetBy: offset + 3)]
            let maskBytes = [m0, m1, m2, m3]
            let payloadStart = offset + 4
            if payloadLength > 0 {
                payload.withUnsafeMutableBytes { outPtr in
                    buffer.withUnsafeBytes { inPtr in
                        guard let dst = outPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let src = inPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<payloadLength {
                            dst[i] = src[payloadStart + i] ^ maskBytes[i & 3]
                        }
                    }
                }
            }
        } else if payloadLength > 0 {
            let start = buffer.index(base, offsetBy: offset)
            let end = buffer.index(start, offsetBy: payloadLength)
            payload = Data(buffer[start..<end])
        }

        return .frame(WebSocketFrame(fin: fin, opcode: opcode, payload: payload), bytesConsumed: totalNeeded)
    }

    /// Encodes a server-to-client unmasked RFC 6455 frame.
    static func encodeServerFrame(opcode: WebSocketFrameOpcode, payload: Data) -> Data {
        var out = Data()
        let len = payload.count
        out.reserveCapacity(10 + len)
        out.append(0x80 | opcode.rawValue)

        if len < 126 {
            out.append(UInt8(len))
        } else if len <= Int(UInt16.max) {
            out.append(126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    static func encodeCloseFrame(code: UInt16 = 1000, reason: String = "") -> Data {
        var payload = Data()
        payload.append(UInt8((code >> 8) & 0xFF))
        payload.append(UInt8(code & 0xFF))
        if !reason.isEmpty {
            let reasonBytes = Data(reason.utf8).prefix(123)
            payload.append(reasonBytes)
        }
        return encodeServerFrame(opcode: .close, payload: payload)
    }
}

// MARK: - Local RFC 6455 WebSocket Bridge Server

/// Strictly loopback-bound (`127.0.0.1`) RFC 6455 WebSocket bridge server for the Chrome Companion Extension.
public actor LocalCopilotBridgeServer: CopilotBackend {
    public static let appVersion = "0.1.0"
    public static let supportedProtocolVersion: Int = 2
    public static let defaultMaxUnauthenticatedConnections = 16

    private final class ConnectionBox: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

        private struct State {
            var upgraded: Bool = false
            var authenticated: Bool = false
            var protocolVersion: Int = 1
            var closing: Bool = false
            var originExtensionId: String?
            var buffer: Data = Data()
            var fragmentedOpcode: WebSocketFrameOpcode?
            var fragmentedBuffer: Data = Data()
            var authTimeoutTask: Task<Void, Never>?
        }

        init(connection: NWConnection) {
            self.connection = connection
        }

        func setOriginExtensionId(_ extId: String?) {
            stateLock.withLock { $0.originExtensionId = extId }
        }

        func originExtensionId() -> String? {
            stateLock.withLock { $0.originExtensionId }
        }

        func setProtocolVersion(_ version: Int) {
            stateLock.withLock { $0.protocolVersion = version }
        }

        func protocolVersion() -> Int {
            stateLock.withLock { $0.protocolVersion }
        }

        func markClosing() -> Bool {
            stateLock.withLock { state in
                if state.closing { return false }
                state.closing = true
                return true
            }
        }

        func isClosing() -> Bool {
            stateLock.withLock { $0.closing }
        }

        func setAuthTimeoutTask(_ task: Task<Void, Never>?) {
            let prev = stateLock.withLock { state -> Task<Void, Never>? in
                let old = state.authTimeoutTask
                state.authTimeoutTask = task
                return old
            }
            prev?.cancel()
        }

        func markUpgraded(leftover: Data) {
            stateLock.withLock { state in
                state.upgraded = true
                state.buffer = leftover
            }
        }

        func isUpgraded() -> Bool {
            stateLock.withLock { $0.upgraded }
        }

        func markAuthenticated() {
            let prev = stateLock.withLock { state -> Task<Void, Never>? in
                state.authenticated = true
                let old = state.authTimeoutTask
                state.authTimeoutTask = nil
                return old
            }
            prev?.cancel()
        }

        func isAuthenticated() -> Bool {
            stateLock.withLock { $0.authenticated }
        }

        func appendBuffer(_ data: Data) -> Data {
            stateLock.withLock { state in
                state.buffer.append(data)
                return state.buffer
            }
        }

        func consumeNextFrame(maxPayloadBytes: Int) -> (frame: WebSocketFrame?, error: String?, closeCode: UInt16?) {
            stateLock.withLock { state in
                while true {
                    switch WebSocketFrameCodec.decodeClientFrame(from: state.buffer, requireMasked: true, maxPayloadBytes: maxPayloadBytes) {
                    case .incomplete:
                        return (nil, nil, nil)
                    case .protocolError(let msg):
                        return (nil, msg, 1002)
                    case .payloadTooLarge:
                        return (nil, "Payload too large", 1009)
                    case .frame(let frame, let consumed):
                        state.buffer.removeFirst(consumed)
                        switch frame.opcode {
                        case .ping, .pong, .close:
                            return (frame, nil, nil)
                        case .text, .binary:
                            if state.fragmentedOpcode != nil {
                                return (nil, "Unexpected data frame during fragmented message", 1002)
                            }
                            if frame.fin {
                                return (frame, nil, nil)
                            } else {
                                state.fragmentedOpcode = frame.opcode
                                state.fragmentedBuffer = frame.payload
                            }
                        case .continuation:
                            guard let fragOp = state.fragmentedOpcode else {
                                return (nil, "Unexpected continuation frame", 1002)
                            }
                            if state.fragmentedBuffer.count + frame.payload.count > maxPayloadBytes {
                                return (nil, "Fragmented message exceeds size limit", 1009)
                            }
                            state.fragmentedBuffer.append(frame.payload)
                            if frame.fin {
                                let assembled = WebSocketFrame(fin: true, opcode: fragOp, payload: state.fragmentedBuffer)
                                state.fragmentedOpcode = nil
                                state.fragmentedBuffer.removeAll(keepingCapacity: false)
                                return (assembled, nil, nil)
                            }
                        }
                    }
                }
            }
        }

        func closeAndCancel() {
            let task = stateLock.withLock { state -> Task<Void, Never>? in
                let old = state.authTimeoutTask
                state.authTimeoutTask = nil
                return old
            }
            task?.cancel()
            connection.cancel()
        }
    }

    private struct PendingRequest {
        let requestId: String
        var remainingProviders: Set<CopilotProviderID>
        let continuation: AsyncThrowingStream<CopilotStreamEvent, Error>.Continuation
        var watchdogTask: Task<Void, Never>?
    }

    private struct PendingQianwenRPC {
        let requestId: String
        let action: String
        let continuation: CheckedContinuation<JSONValue, Error>
        var watchdogTask: Task<Void, Never>?
    }

    internal enum BridgeOriginValidationResult: Equatable, Sendable {
        case allowed
        case rejectedUnpairedExtension(extractedId: String)
        case rejectedForbidden
    }

    nonisolated public let port: UInt16
    private let requestTimeoutSeconds: TimeInterval
    private let maxUnauthenticatedConnections: Int
    private var pairingToken: String
    private var allowedExtensionId: String?
    private let queue = DispatchQueue(label: "com.meetingcopilot.bridge.ws", qos: .utility)

    private var listener: NWListener?
    private var isRunning: Bool = false
    private var connections: [UUID: ConnectionBox] = [:]
    private var activeClientId: UUID?
    private var connectionStatus: BridgeConnectionStatus = .disconnected
    private var pendingRequests: [String: PendingRequest] = [:]
    private var pendingQianwenRPCs: [String: PendingQianwenRPC] = [:]
    private var cancelledRequestIds: Set<String> = []
    private var statusStreamContinuation: AsyncStream<BridgeConnectionStatus>.Continuation?
    private var statusConsumerTask: Task<Void, Never>?
    private var onUnpairedOriginRejected: (@Sendable (String) async -> Void)?

    public init(
        port: UInt16 = 47822,
        pairingToken: String,
        allowedExtensionId: String? = nil,
        requestTimeoutSeconds: TimeInterval = 120,
        maxUnauthenticatedConnections: Int = LocalCopilotBridgeServer.defaultMaxUnauthenticatedConnections
    ) {
        self.port = port
        self.pairingToken = pairingToken
        let trimmedExt = allowedExtensionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.allowedExtensionId = (trimmedExt?.isEmpty == false) ? trimmedExt : nil
        self.requestTimeoutSeconds = max(0.05, requestTimeoutSeconds)
        self.maxUnauthenticatedConnections = max(1, maxUnauthenticatedConnections)
    }

    deinit {
        statusStreamContinuation?.finish()
        statusConsumerTask?.cancel()
    }

    public var running: Bool { isRunning }
    public var status: BridgeConnectionStatus { connectionStatus }
    public var clientProtocolVersion: Int? {
        guard let activeId = activeClientId,
              let box = connections[activeId],
              box.isAuthenticated() else {
            return nil
        }
        return box.protocolVersion()
    }
    internal var pendingRequestCount: Int { pendingRequests.count }
    internal var pendingQianwenRPCCount: Int { pendingQianwenRPCs.count }

    public func setStatusChangeHandler(_ handler: (@Sendable (BridgeConnectionStatus) async -> Void)?) {
        statusStreamContinuation?.finish()
        statusStreamContinuation = nil
        statusConsumerTask?.cancel()
        statusConsumerTask = nil

        guard let handler else { return }
        let (stream, continuation) = AsyncStream<BridgeConnectionStatus>.makeStream()
        self.statusStreamContinuation = continuation
        self.statusConsumerTask = Task {
            for await nextStatus in stream {
                await handler(nextStatus)
            }
        }
    }

    public func updateAllowedExtensionId(_ id: String?) {
        let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        self.allowedExtensionId = normalized

        // Revoke any active connection whose origin ID no longer matches the updated allowlist.
        if let activeId = activeClientId,
           let box = connections[activeId] {
            let allowedLower = normalized?.lowercased() ?? ""
            let connectedExtId = box.originExtensionId()?.lowercased()
            if !allowedLower.isEmpty {
                if connectedExtId != allowedLower {
                    sendCloseAndDisconnect(box: box, code: 1008, reason: "Paired extension ID updated")
                }
            } else if connectedExtId != nil {
                sendCloseAndDisconnect(box: box, code: 1008, reason: "Paired extension ID updated")
            }
        }
    }

    public func setUnpairedOriginHandler(_ handler: (@Sendable (String) async -> Void)?) {
        self.onUnpairedOriginRejected = handler
    }

    public func updatePairingToken(_ newToken: String) {
        self.pairingToken = newToken
        // Disconnect any active client authenticated with the old token after flushing close frame.
        if let activeId = activeClientId, let box = connections[activeId] {
            sendCloseAndDisconnect(box: box, code: 1008, reason: "Pairing token rotated")
        }
    }

    public func start() async throws {
        stop()

        guard port >= 1, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LocalCopilotBridgeError.invalidPort(port)
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // SECURITY INVARIANT: bind strictly to 127.0.0.1 loopback only.
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host.ipv4(.loopback),
            port: nwPort
        )

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            throw LocalCopilotBridgeError.listenerFailed(error.localizedDescription)
        }

        let workQueue = self.queue
        newListener.newConnectionHandler = { [weak self] connection in
            Task {
                await self?.acceptConnection(connection)
            }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class ResumeGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func runOnce(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    body()
                }
            }
            let guardOnce = ResumeGuard()
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guardOnce.runOnce { continuation.resume() }
                case .failed(let err):
                    guardOnce.runOnce {
                        continuation.resume(throwing: LocalCopilotBridgeError.listenerFailed(err.localizedDescription))
                    }
                case .cancelled:
                    guardOnce.runOnce {
                        continuation.resume(throwing: LocalCopilotBridgeError.listenerFailed("listener cancelled"))
                    }
                default:
                    break
                }
            }
            newListener.start(queue: workQueue)
        }

        self.listener = newListener
        self.isRunning = true
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false

        let allConnections = Array(connections.values)
        connections.removeAll()
        activeClientId = nil
        for box in allConnections {
            box.closeAndCancel()
        }

        failAllPendingRequests(with: LocalCopilotBridgeError.disconnectedDuringRequest)
        updateStatus(.disconnected)
    }

    // MARK: - CopilotBackend Conformance

    public nonisolated func sendRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment? = nil
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        sendRequest(
            requestId: requestId,
            providers: providers,
            prompt: prompt,
            cursors: cursors,
            attachment: attachment,
            thinkingEffort: nil
        )
    }

    public nonisolated func sendRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment? = nil,
        thinkingEffort: String?
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let reqId = requestId.isEmpty ? "req_\(UUID().uuidString.prefix(8))" : requestId
            Task {
                await self.dispatchCopilotRequest(
                    requestId: reqId,
                    providers: providers,
                    prompt: prompt,
                    cursors: cursors,
                    attachment: attachment,
                    thinkingEffort: thinkingEffort,
                    continuation: continuation
                )
            }
            continuation.onTermination = { @Sendable termination in
                if case .cancelled = termination {
                    Task {
                        await self.cancelRequest(reqId)
                    }
                }
            }
        }
    }

    public func cancelRequest(_ requestId: String) async {
        if let pending = pendingRequests.removeValue(forKey: requestId) {
            pending.watchdogTask?.cancel()
            pending.continuation.finish()
            sendCopilotCancelFrame(requestId: requestId)
        } else {
            cancelledRequestIds.insert(requestId)
            if cancelledRequestIds.count > 256, let evicted = cancelledRequestIds.first {
                cancelledRequestIds.remove(evicted)
            }
        }
    }

    private func sendCopilotCancelFrame(requestId: String) {
        guard let activeId = activeClientId, let box = connections[activeId] else { return }
        struct CancelEnvelope: Encodable {
            let type = "copilot_cancel"
            let requestId: String
        }
        if let data = try? JSONEncoder().encode(CancelEnvelope(requestId: requestId)) {
            sendWSFrame(box: box, frame: WebSocketFrameCodec.encodeServerFrame(opcode: .text, payload: data))
        }
    }

    // MARK: - Generic Qianwen Control-Plane RPC (`qianwen_rpc_request` / `qianwen_rpc_response`)

    public func sendQianwenRPC(
        action: String,
        payload: [String: JSONValue] = [:],
        timeoutSeconds: TimeInterval = 45
    ) async throws -> JSONValue {
        guard let activeId = activeClientId,
              let box = connections[activeId],
              box.isAuthenticated() else {
            throw QianwenRecordError.bridgeNotConnected
        }

        let requestId = "qw_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let envelope: JSONValue = .object([
            "type": .string("qianwen_rpc_request"),
            "requestId": .string(requestId),
            "action": .string(action),
            "payload": .object(payload)
        ])

        let payloadData: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            payloadData = try encoder.encode(envelope)
        } catch {
            throw LocalCopilotBridgeError.encodingFailed(error.localizedDescription)
        }

        let clampedTimeout = max(0.05, timeoutSeconds)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let currentActiveId = self.activeClientId,
                      let currentBox = self.connections[currentActiveId],
                      currentBox.id == box.id,
                      currentBox.isAuthenticated() else {
                    continuation.resume(throwing: QianwenRecordError.bridgeNotConnected)
                    return
                }

                let watchdog = Task { [weak self] in
                    let nanos = UInt64(clampedTimeout * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: nanos)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    await self?.handleQianwenRPCTimeout(requestId: requestId)
                }

                self.pendingQianwenRPCs[requestId] = PendingQianwenRPC(
                    requestId: requestId,
                    action: action,
                    continuation: continuation,
                    watchdogTask: watchdog
                )
                let frame = WebSocketFrameCodec.encodeServerFrame(opcode: .text, payload: payloadData)
                self.sendWSFrame(box: currentBox, frame: frame)
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingQianwenRPC(requestId: requestId)
            }
        }
    }

    private func handleQianwenRPCTimeout(requestId: String) {
        guard let pending = pendingQianwenRPCs.removeValue(forKey: requestId) else { return }
        sendQianwenRPCCancelFrameIfSupported(requestId: requestId)
        pending.watchdogTask?.cancel()
        pending.continuation.resume(throwing: QianwenRecordError.rpcTimedOut(action: pending.action))
    }

    private func cancelPendingQianwenRPC(requestId: String) {
        guard let pending = pendingQianwenRPCs.removeValue(forKey: requestId) else { return }
        sendQianwenRPCCancelFrameIfSupported(requestId: requestId)
        pending.watchdogTask?.cancel()
        pending.continuation.resume(throwing: CancellationError())
    }

    private func sendQianwenRPCCancelFrameIfSupported(requestId: String) {
        guard let activeId = activeClientId,
              let box = connections[activeId],
              box.isAuthenticated(),
              box.protocolVersion() >= 2 else {
            return
        }
        struct QianwenRPCCancelEnvelope: Encodable {
            let type = "qianwen_rpc_cancel"
            let requestId: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(QianwenRPCCancelEnvelope(requestId: requestId)) {
            sendWSFrame(box: box, frame: WebSocketFrameCodec.encodeServerFrame(opcode: .text, payload: data))
        }
    }

    // MARK: - Request Dispatch & Timeout Watchdog

    private func dispatchCopilotRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment?,
        thinkingEffort: String? = nil,
        continuation: AsyncThrowingStream<CopilotStreamEvent, Error>.Continuation
    ) {
        if cancelledRequestIds.remove(requestId) != nil || Task.isCancelled {
            continuation.finish()
            return
        }

        let webProviders = providers.filter(\.isWebBridgeProvider)
        guard !webProviders.isEmpty else {
            continuation.finish(throwing: LocalCopilotBridgeError.noProvidersSelected)
            return
        }
        guard let activeId = activeClientId, let box = connections[activeId], box.isAuthenticated() else {
            continuation.finish(throwing: LocalCopilotBridgeError.notConnected)
            return
        }

        struct OutgoingRequest: Encodable {
            let type = "copilot_request"
            let requestId: String
            let providers: [String]
            let prompt: String
            let cursors: [String: CopilotThreadCursor]
            let attachment: CopilotAttachment?
            let thinkingEffort: String?
        }

        var stringCursors: [String: CopilotThreadCursor] = [:]
        for (provider, cursor) in cursors {
            stringCursors[provider.rawValue] = cursor
        }

        let cleanEffort = thinkingEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envelope = OutgoingRequest(
            requestId: requestId,
            providers: webProviders.map(\.rawValue),
            prompt: prompt,
            cursors: stringCursors,
            attachment: attachment,
            thinkingEffort: (cleanEffort?.isEmpty == false) ? cleanEffort : nil
        )

        let payloadData: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            payloadData = try encoder.encode(envelope)
        } catch {
            continuation.finish(throwing: LocalCopilotBridgeError.encodingFailed(error.localizedDescription))
            return
        }

        let watchdog = makeWatchdogTask(for: requestId)
        pendingRequests[requestId] = PendingRequest(
            requestId: requestId,
            remainingProviders: Set(webProviders),
            continuation: continuation,
            watchdogTask: watchdog
        )

        let frame = WebSocketFrameCodec.encodeServerFrame(opcode: .text, payload: payloadData)
        sendWSFrame(box: box, frame: frame)
    }

    private func makeWatchdogTask(for requestId: String) -> Task<Void, Never> {
        let timeoutSec = self.requestTimeoutSeconds
        return Task { [weak self] in
            let nanos = UInt64(max(0.05, timeoutSec) * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleRequestTimeout(requestId)
        }
    }

    private func resetWatchdog(for requestId: String) {
        guard var pending = pendingRequests[requestId] else { return }
        pending.watchdogTask?.cancel()
        pending.watchdogTask = makeWatchdogTask(for: requestId)
        pendingRequests[requestId] = pending
    }

    private func handleRequestTimeout(_ requestId: String) {
        guard let pending = pendingRequests.removeValue(forKey: requestId) else { return }
        pending.watchdogTask?.cancel()
        for provider in pending.remainingProviders.sorted(by: { $0.rawValue < $1.rawValue }) {
            pending.continuation.yield(.failed(provider: provider, message: "伴侣插件响应超时，已自动中止"))
        }
        pending.continuation.finish()
        sendCopilotCancelFrame(requestId: requestId)
    }

    // MARK: - Connection Lifecycle & Handshake

    private func acceptConnection(_ connection: NWConnection) {
        let unauthenticatedCount = connections.values.reduce(0) { acc, box in
            acc + (box.isAuthenticated() ? 0 : 1)
        }
        if unauthenticatedCount >= maxUnauthenticatedConnections {
            let bodyData = Data("Too many unauthenticated connections".utf8)
            let response =
                "HTTP/1.1 503 Service Unavailable\r\n" +
                "Content-Type: text/plain; charset=utf-8\r\n" +
                "Content-Length: \(bodyData.count)\r\n" +
                "Connection: close\r\n" +
                "\r\n"
            var full = Data(response.utf8)
            full.append(bodyData)
            connection.start(queue: queue)
            let cancelDeadline = Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                connection.cancel()
            }
            connection.send(content: full, completion: .contentProcessed { _ in
                cancelDeadline.cancel()
                connection.cancel()
            })
            return
        }

        let box = ConnectionBox(connection: connection)
        connections[box.id] = box

        // Enforce 10-second handshake + auth deadline so unauthenticated sockets cannot linger.
        let timeoutTask = Task { [weak self, id = box.id] in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.enforceAuthTimeout(id: id)
        }
        box.setAuthTimeoutTask(timeoutTask)

        connection.stateUpdateHandler = { [weak self, id = box.id] state in
            switch state {
            case .failed, .cancelled:
                Task {
                    await self?.handleClientDisconnected(id: id)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        scheduleReceive(box: box)
    }

    private func enforceAuthTimeout(id: UUID) {
        guard let box = connections[id], !box.isAuthenticated() else { return }
        if box.isUpgraded() {
            sendJSONMessage(box: box, object: ["type": "auth_error", "message": "Authentication timed out"])
            sendCloseAndDisconnect(box: box, code: 1008, reason: "Auth timeout")
        } else {
            handleClientDisconnected(id: id)
        }
    }

    private func scheduleReceive(box: ConnectionBox) {
        guard !box.isClosing() else { return }
        box.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, id = box.id] data, _, isComplete, error in
            Task {
                await self?.handleReceive(id: id, data: data, isComplete: isComplete, error: error)
            }
        }
    }

    private func handleReceive(id: UUID, data: Data?, isComplete: Bool, error: NWError?) {
        guard let box = connections[id], !box.isClosing() else { return }

        if error != nil {
            handleClientDisconnected(id: id)
            return
        }

        if let data, !data.isEmpty {
            let snapshot = box.appendBuffer(data)
            if !box.isUpgraded() {
                if !processHTTPUpgrade(box: box, buffer: snapshot) {
                    return
                }
            }
            if box.isUpgraded() {
                if !processWebSocketFrames(box: box) {
                    return
                }
            }
        }

        if isComplete {
            handleClientDisconnected(id: id)
            return
        }

        scheduleReceive(box: box)
    }

    /// Returns `true` if the connection stays alive (either still waiting for more header bytes or upgraded).
    private func processHTTPUpgrade(box: ConnectionBox, buffer: Data) -> Bool {
        let maxHeaderBytes = 32 * 1024
        if buffer.count > maxHeaderBytes {
            sendRawHTTPAndClose(box: box, status: "431 Request Header Fields Too Large", body: "Headers too large")
            return false
        }

        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = buffer.range(of: separator) else {
            return true
        }

        let headerData = buffer[..<headerRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            sendRawHTTPAndClose(box: box, status: "400 Bad Request", body: "Invalid header encoding")
            return false
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendRawHTTPAndClose(box: box, status: "400 Bad Request", body: "Missing request line")
            return false
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else {
            sendRawHTTPAndClose(box: box, status: "400 Bad Request", body: "Malformed request line")
            return false
        }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let httpVersion = parts.count >= 3 ? String(parts[2]).uppercased() : "HTTP/1.0"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        // Security gate: strict Host & paired-extension Origin verification (reject unpaired/evil origins with 403).
        if let host = headers["host"] {
            if !LocalHTTPMCPServer.isAllowedLoopbackHost(host) {
                sendRawHTTPAndClose(box: box, status: "403 Forbidden", body: "Forbidden Host header")
                return false
            }
        } else if httpVersion == "HTTP/1.1" {
            sendRawHTTPAndClose(box: box, status: "403 Forbidden", body: "Missing Host header")
            return false
        }

        if let origin = headers["origin"] {
            switch Self.validateBridgeOrigin(origin, allowedExtensionId: allowedExtensionId) {
            case .allowed:
                box.setOriginExtensionId(Self.extractExtensionId(from: origin))
            case .rejectedUnpairedExtension(let extractedId):
                if let handler = onUnpairedOriginRejected {
                    Task {
                        await handler(extractedId)
                    }
                }
                sendRawHTTPAndClose(box: box, status: "403 Forbidden", body: "Unpaired extension Origin: \(extractedId)")
                return false
            case .rejectedForbidden:
                sendRawHTTPAndClose(box: box, status: "403 Forbidden", body: "Forbidden Origin header")
                return false
            }
        } else if let allowedExt = allowedExtensionId, !allowedExt.isEmpty {
            sendRawHTTPAndClose(box: box, status: "403 Forbidden", body: "Missing Origin header")
            return false
        }

        let path = URLComponents(string: "http://127.0.0.1\(target)")?.path ?? target
        guard path == "/ws" else {
            sendRawHTTPAndClose(box: box, status: "404 Not Found", body: "WebSocket endpoint is /ws")
            return false
        }

        guard method == "GET" else {
            sendRawHTTPAndClose(box: box, status: "405 Method Not Allowed", body: "Expected GET")
            return false
        }

        let upgrade = headers["upgrade"]?.lowercased() ?? ""
        let connectionHeader = headers["connection"]?.lowercased() ?? ""
        let version = headers["sec-websocket-version"]?.trimmingCharacters(in: .whitespaces) ?? ""
        let secKey = headers["sec-websocket-key"]?.trimmingCharacters(in: .whitespaces) ?? ""

        guard upgrade == "websocket",
              connectionHeader.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }),
              version == "13",
              !secKey.isEmpty else {
            sendRawHTTPAndClose(box: box, status: "400 Bad Request", body: "Invalid WebSocket upgrade headers")
            return false
        }

        let acceptKey = WebSocketFrameCodec.computeAcceptKey(for: secKey)
        let handshakeResponse =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(acceptKey)\r\n" +
            "\r\n"

        let leftover = Data(buffer[headerRange.upperBound...])
        box.markUpgraded(leftover: leftover)
        box.connection.send(content: Data(handshakeResponse.utf8), completion: .contentProcessed { _ in })
        return true
    }

    private func processWebSocketFrames(box: ConnectionBox) -> Bool {
        while true {
            let maxBytes = box.isAuthenticated()
                ? WebSocketFrameCodec.maxFramePayloadBytes
                : WebSocketFrameCodec.maxPreAuthFramePayloadBytes
            let (maybeFrame, errorMsg, closeCode) = box.consumeNextFrame(maxPayloadBytes: maxBytes)

            if let errorMsg {
                sendCloseAndDisconnect(box: box, code: closeCode ?? 1002, reason: errorMsg)
                return false
            }

            guard let frame = maybeFrame else {
                return true
            }

            switch frame.opcode {
            case .ping:
                let pong = WebSocketFrameCodec.encodeServerFrame(opcode: .pong, payload: frame.payload.prefix(125))
                sendWSFrame(box: box, frame: pong)
            case .pong:
                break
            case .close:
                sendCloseAndDisconnect(box: box, code: 1000, reason: "")
                return false
            case .text:
                guard let text = String(data: frame.payload, encoding: .utf8) else {
                    sendCloseAndDisconnect(box: box, code: 1007, reason: "Invalid UTF-8")
                    return false
                }
                if !handleIncomingTextMessage(box: box, text: text) {
                    return false
                }
            case .binary:
                sendCloseAndDisconnect(box: box, code: 1003, reason: "Binary frames unsupported")
                return false
            case .continuation:
                break
            }
        }
    }

    // MARK: - Wire JSON Protocol Dispatch

    private func handleIncomingTextMessage(box: ConnectionBox, text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let json = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              let msgType = json["type"]?.stringValue else {
            if !box.isAuthenticated() {
                sendAuthErrorAndClose(box: box, message: "Invalid auth frame")
                return false
            }
            return true
        }

        if !box.isAuthenticated() {
            guard msgType == "auth" else {
                sendAuthErrorAndClose(box: box, message: "First frame must be auth")
                return false
            }
            let suppliedToken = json["token"]?.stringValue ?? ""
            guard !pairingToken.isEmpty, Self.constantTimeEqual(suppliedToken, pairingToken) else {
                sendAuthErrorAndClose(box: box, message: "Invalid pairing token")
                return false
            }

            // Protocol version negotiation: omit -> v1 (backwards-compatible), outside 1...supportedProtocolVersion -> auth_error.
            let negotiatedProtocolVersion: Int
            if let rawVersion = json["protocolVersion"], rawVersion != .null {
                guard let ver = rawVersion.intValue else {
                    sendAuthErrorAndClose(
                        box: box,
                        message: "协议版本无效：protocolVersion 必须为 1–\(Self.supportedProtocolVersion) 的整数"
                    )
                    return false
                }
                guard (1...Self.supportedProtocolVersion).contains(ver) else {
                    sendAuthErrorAndClose(
                        box: box,
                        message: "协议版本不兼容：客户端 v\(ver)，服务端支持 v1–v\(Self.supportedProtocolVersion)"
                    )
                    return false
                }
                negotiatedProtocolVersion = ver
            } else {
                negotiatedProtocolVersion = 1
            }

            let extVersion = json["extensionVersion"]?.stringValue ?? "0.0.0"
            let providers = decodeProviders(from: data)

            // Replace any previously active client connection cleanly (failing old in-flight requests and flushing close frame first).
            if let oldActiveId = activeClientId, oldActiveId != box.id {
                failAllPendingRequests(with: LocalCopilotBridgeError.disconnectedDuringRequest)
                if let oldBox = connections.removeValue(forKey: oldActiveId) {
                    sendCloseFrameThenCancel(box: oldBox, code: 1000, reason: "Replaced by newer connection")
                }
            }

            box.setProtocolVersion(negotiatedProtocolVersion)
            box.markAuthenticated()
            activeClientId = box.id
            sendJSONValue(box: box, value: .object([
                "type": .string("auth_ok"),
                "appVersion": .string(Self.appVersion),
                "protocolVersion": .int(Self.supportedProtocolVersion)
            ]))
            updateStatus(.connected(extensionVersion: extVersion, providers: providers))
            return true
        }

        switch msgType {
        case "ping":
            var pong: [String: JSONValue] = ["type": .string("pong")]
            if let ts = json["ts"] {
                pong["ts"] = ts
            }
            sendJSONValue(box: box, value: .object(pong))

        case "provider_status":
            let providers = decodeProviders(from: data)
            let version = connectionStatus.extensionVersion ?? "0.1.0"
            updateStatus(.connected(extensionVersion: version, providers: providers))

        case "stream_started":
            guard let requestId = json["requestId"]?.stringValue,
                  let providerRaw = json["provider"]?.stringValue,
                  let provider = CopilotProviderID(rawValue: providerRaw) else { return true }
            let externalUrl = json["externalUrl"]?.stringValue
            resetWatchdog(for: requestId)
            pendingRequests[requestId]?.continuation.yield(.started(provider: provider, externalUrl: externalUrl))

        case "stream_snapshot":
            guard let requestId = json["requestId"]?.stringValue,
                  let providerRaw = json["provider"]?.stringValue,
                  let provider = CopilotProviderID(rawValue: providerRaw),
                  let snapshotText = json["text"]?.stringValue else { return true }
            resetWatchdog(for: requestId)
            pendingRequests[requestId]?.continuation.yield(.snapshot(provider: provider, text: snapshotText))

        case "stream_done":
            struct StreamDoneFrame: Decodable {
                let requestId: String
                let provider: CopilotProviderID
                let fullText: String
                let externalUrl: String?
                let cursor: CopilotThreadCursor?
            }
            guard let done = try? JSONDecoder().decode(StreamDoneFrame.self, from: data) else { return true }
            let resolvedCursor = done.cursor ?? CopilotThreadCursor(
                provider: done.provider,
                externalUrl: done.externalUrl
            )
            let resolvedURL = done.externalUrl ?? resolvedCursor.externalUrl
            if var pending = pendingRequests[done.requestId] {
                pending.continuation.yield(.completed(
                    provider: done.provider,
                    fullText: done.fullText,
                    cursor: resolvedCursor,
                    externalUrl: resolvedURL
                ))
                pending.remainingProviders.remove(done.provider)
                if pending.remainingProviders.isEmpty {
                    pending.watchdogTask?.cancel()
                    pendingRequests.removeValue(forKey: done.requestId)
                    pending.continuation.finish()
                } else {
                    pendingRequests[done.requestId] = pending
                    resetWatchdog(for: done.requestId)
                }
            }

        case "stream_error":
            guard let requestId = json["requestId"]?.stringValue,
                  let providerRaw = json["provider"]?.stringValue,
                  let provider = CopilotProviderID(rawValue: providerRaw) else { return true }
            let code = json["code"]?.stringValue
            let rawMessage = json["message"]?.stringValue
            let finalMessage = Self.formatStreamErrorMessage(code: code, message: rawMessage)
            if var pending = pendingRequests[requestId] {
                pending.continuation.yield(.failed(provider: provider, message: finalMessage))
                pending.remainingProviders.remove(provider)
                if pending.remainingProviders.isEmpty {
                    pending.watchdogTask?.cancel()
                    pendingRequests.removeValue(forKey: requestId)
                    pending.continuation.finish()
                } else {
                    pendingRequests[requestId] = pending
                    resetWatchdog(for: requestId)
                }
            }

        case "qianwen_rpc_response":
            guard let requestId = json["requestId"]?.stringValue,
                  let pending = pendingQianwenRPCs.removeValue(forKey: requestId) else {
                return true
            }
            pending.watchdogTask?.cancel()
            let ok = json["ok"]?.boolValue ?? false
            if ok {
                pending.continuation.resume(returning: json["result"] ?? .null)
            } else {
                let code = json["code"]?.stringValue ?? "RPC_ERROR"
                let message = json["message"]?.stringValue ?? "Qianwen RPC failed"
                let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalizedCode == "auth-required" || normalizedCode == "auth_required" {
                    pending.continuation.resume(throwing: QianwenRecordError.qianwenNotLoggedIn)
                } else {
                    pending.continuation.resume(throwing: QianwenRecordError.rpcFailed(code: code, message: message))
                }
            }

        default:
            break
        }

        return true
    }

    private func decodeProviders(from rawData: Data) -> [BridgeProviderStatus] {
        struct ProvidersWrapper: Decodable {
            let providers: [BridgeProviderStatus]?
        }
        return (try? JSONDecoder().decode(ProvidersWrapper.self, from: rawData).providers) ?? []
    }

    private func handleClientDisconnected(id: UUID) {
        guard let box = connections.removeValue(forKey: id) else { return }
        box.closeAndCancel()

        if activeClientId == id {
            activeClientId = nil
            failAllPendingRequests(with: LocalCopilotBridgeError.disconnectedDuringRequest)
            updateStatus(.disconnected)
        }
    }

    private func failAllPendingRequests(with error: Error) {
        let all = Array(pendingRequests.values)
        pendingRequests.removeAll()
        for pending in all {
            pending.watchdogTask?.cancel()
            pending.continuation.finish(throwing: error)
        }

        let allRPCs = Array(pendingQianwenRPCs.values)
        pendingQianwenRPCs.removeAll()
        for rpc in allRPCs {
            rpc.watchdogTask?.cancel()
            rpc.continuation.resume(throwing: error)
        }
    }

    private func updateStatus(_ newStatus: BridgeConnectionStatus) {
        guard newStatus != connectionStatus else { return }
        connectionStatus = newStatus
        statusStreamContinuation?.yield(newStatus)
    }

    // MARK: - Outbound Frame Helpers

    private func sendCloseAndDisconnect(box: ConnectionBox, code: UInt16, reason: String) {
        guard box.markClosing() else { return }
        connections.removeValue(forKey: box.id)
        if activeClientId == box.id {
            activeClientId = nil
            failAllPendingRequests(with: LocalCopilotBridgeError.disconnectedDuringRequest)
            updateStatus(.disconnected)
        }
        sendCloseFrameThenCancel(box: box, code: code, reason: reason)
    }

    private func sendCloseFrameThenCancel(box: ConnectionBox, code: UInt16, reason: String) {
        _ = box.markClosing()
        let closeFrame = WebSocketFrameCodec.encodeCloseFrame(code: code, reason: reason)
        let fallbackTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            box.closeAndCancel()
        }
        box.connection.send(content: closeFrame, completion: .contentProcessed { _ in
            fallbackTask.cancel()
            box.closeAndCancel()
        })
    }

    private func sendAuthErrorAndClose(box: ConnectionBox, message: String) {
        sendJSONMessage(box: box, object: [
            "type": "auth_error",
            "message": message
        ])
        sendCloseAndDisconnect(box: box, code: 1008, reason: message)
    }

    private func sendJSONMessage(box: ConnectionBox, object: [String: String]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(object) else { return }
        sendWSFrame(box: box, frame: WebSocketFrameCodec.encodeServerFrame(opcode: .text, payload: data))
    }

    private func sendJSONValue(box: ConnectionBox, value: JSONValue) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        sendWSFrame(box: box, frame: WebSocketFrameCodec.encodeServerFrame(opcode: .text, payload: data))
    }

    private func sendWSFrame(box: ConnectionBox, frame: Data) {
        box.connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func sendRawHTTPAndClose(box: ConnectionBox, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let response =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: text/plain; charset=utf-8\r\n" +
            "Content-Length: \(bodyData.count)\r\n" +
            "Connection: close\r\n" +
            "\r\n"
        var full = Data(response.utf8)
        full.append(bodyData)
        box.connection.send(content: full, completion: .contentProcessed { [weak self, id = box.id] _ in
            Task {
                await self?.handleClientDisconnected(id: id)
            }
        })
    }

    // MARK: - Security Validation Helpers

    internal static func validateUpgradeHostAndOrigin(
        httpVersion: String,
        headers: [String: String],
        allowedExtensionId: String? = nil
    ) -> String? {
        if let host = headers["host"] {
            if !LocalHTTPMCPServer.isAllowedLoopbackHost(host) {
                return "Forbidden Host header"
            }
        } else if httpVersion == "HTTP/1.1" {
            return "Missing Host header"
        }

        let normalizedAllowed = allowedExtensionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let origin = headers["origin"] {
            if !isAllowedBridgeOrigin(origin, allowedExtensionId: allowedExtensionId) {
                return "Forbidden Origin header"
            }
        } else if !normalizedAllowed.isEmpty {
            return "Missing Origin header"
        }
        return nil
    }

    internal static func validateBridgeOrigin(
        _ rawOrigin: String,
        allowedExtensionId: String?
    ) -> BridgeOriginValidationResult {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return .rejectedForbidden }

        let allowed = allowedExtensionId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !allowed.isEmpty {
            let chromePrefix = "chrome-extension://"
            guard trimmed.hasPrefix(chromePrefix) else {
                return .rejectedForbidden
            }
            let extId = String(trimmed.dropFirst(chromePrefix.count))
            guard !extId.isEmpty,
                  !extId.contains("/"),
                  !extId.contains("?"),
                  !extId.contains("#"),
                  !extId.contains("@"),
                  !extId.contains(" ") else {
                return .rejectedForbidden
            }
            if extId == allowed {
                return .allowed
            }
            return .rejectedUnpairedExtension(extractedId: extId)
        }

        let extensionPrefixes = [
            "chrome-extension://",
            "moz-extension://",
            "safari-web-extension://"
        ]
        for prefix in extensionPrefixes {
            if trimmed.hasPrefix(prefix) {
                let extId = String(trimmed.dropFirst(prefix.count))
                guard !extId.isEmpty,
                      !extId.contains("/"),
                      !extId.contains("?"),
                      !extId.contains("#"),
                      !extId.contains("@"),
                      !extId.contains(" ") else {
                    return .rejectedForbidden
                }
                return .rejectedUnpairedExtension(extractedId: extId)
            }
        }

        if LocalHTTPMCPServer.isAllowedLoopbackOrigin(trimmed) {
            return .allowed
        }
        return .rejectedForbidden
    }

    internal static func extractExtensionId(from rawOrigin: String) -> String? {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let extensionPrefixes = [
            "chrome-extension://",
            "moz-extension://",
            "safari-web-extension://"
        ]
        for prefix in extensionPrefixes where trimmed.hasPrefix(prefix) {
            let extId = String(trimmed.dropFirst(prefix.count))
            guard !extId.isEmpty,
                  !extId.contains("/"),
                  !extId.contains("?"),
                  !extId.contains("#"),
                  !extId.contains("@"),
                  !extId.contains(" ") else {
                return nil
            }
            return extId
        }
        return nil
    }

    internal static func isAllowedBridgeOrigin(_ rawOrigin: String, allowedExtensionId: String?) -> Bool {
        validateBridgeOrigin(rawOrigin, allowedExtensionId: allowedExtensionId) == .allowed
    }

    internal static func formatStreamErrorMessage(code: String?, message: String?) -> String {
        let cleanCode = code?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanMessage = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !cleanCode.isEmpty {
            if cleanMessage.isEmpty {
                return "[\(cleanCode)]"
            }
            if cleanMessage.lowercased().hasPrefix("[\(cleanCode.lowercased())]") {
                return cleanMessage
            }
            return "[\(cleanCode)] \(cleanMessage)"
        }
        return cleanMessage.isEmpty ? "Unknown provider error" : cleanMessage
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

extension LocalCopilotBridgeServer: QianwenRPCTransport {
    public func isQianwenBridgeReady() async -> Bool {
        status.isConnected && status.isQianwenRecordLoggedIn
    }

    public func isBridgeConnected() async -> Bool {
        status.isConnected
    }
}
