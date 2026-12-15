import Foundation
import Network
import os

public enum LocalHTTPMCPServerError: Error, LocalizedError, Sendable {
    case invalidPort(UInt16)
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "无效的本地 MCP 端口: \(port)"
        case .listenerFailed(let msg):
            return "启动本地 HTTP MCP 服务失败: \(msg)"
        }
    }
}

/// Strictly loopback-bound (`127.0.0.1`) Streamable HTTP MCP & live transcript server powered by Apple Network.framework.
public actor LocalHTTPMCPServer {
    private final class AuthTokenBox: @unchecked Sendable {
        private let lock: OSAllocatedUnfairLock<String?>

        init(_ initialToken: String?) {
            self.lock = OSAllocatedUnfairLock(initialState: Self.normalize(initialToken))
        }

        func get() -> String? {
            lock.withLock { $0 }
        }

        func set(_ token: String?) {
            let normalized = Self.normalize(token)
            lock.withLock { $0 = normalized }
        }

        private static func normalize(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }

    private final class ActiveConnections: @unchecked Sendable {
        private struct Entry: Sendable {
            let connection: NWConnection
            var timeoutTask: Task<Void, Never>?
        }

        private let maxConcurrentConnections: Int
        private let lock = OSAllocatedUnfairLock<[ObjectIdentifier: Entry]>(initialState: [:])

        init(maxConcurrentConnections: Int) {
            self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        }

        func tryRegister(_ connection: NWConnection, timeoutSeconds: TimeInterval = 15.0) -> Bool {
            let key = ObjectIdentifier(connection)
            let nanos = UInt64(max(0.1, timeoutSeconds) * 1_000_000_000)

            let (accepted, previous) = lock.withLock { map -> (Bool, Task<Void, Never>?) in
                if map[key] == nil && map.count >= maxConcurrentConnections {
                    return (false, nil)
                }
                let old = map[key]?.timeoutTask
                map[key] = Entry(connection: connection, timeoutTask: nil)
                return (true, old)
            }
            previous?.cancel()
            guard accepted else { return false }

            let timeoutTask = Task<Void, Never> { [weak self, weak connection] in
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                guard !Task.isCancelled, let connection else { return }
                self?.unregister(connection)
                connection.cancel()
            }

            let orphaned = lock.withLock { map -> Bool in
                guard var entry = map[key] else { return true }
                entry.timeoutTask = timeoutTask
                map[key] = entry
                return false
            }
            if orphaned {
                timeoutTask.cancel()
            }
            return true
        }

        func clearReadTimeout(_ connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            let task = lock.withLock { map -> Task<Void, Never>? in
                guard var entry = map[key] else { return nil }
                let old = entry.timeoutTask
                entry.timeoutTask = nil
                map[key] = entry
                return old
            }
            task?.cancel()
        }

        func unregister(_ connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            let removed = lock.withLock { $0.removeValue(forKey: key) }
            removed?.timeoutTask?.cancel()
        }

        func cancelAll() {
            let entries = lock.withLock { map -> [Entry] in
                let all = Array(map.values)
                map.removeAll()
                return all
            }
            for entry in entries {
                entry.timeoutTask?.cancel()
                entry.connection.cancel()
            }
        }
    }

    private final class CapabilitiesBox: @unchecked Sendable {
        struct State: Sendable {
            var mcpEnabled: Bool
            var agentControlEnabled: Bool
        }

        private let lock: OSAllocatedUnfairLock<State>

        init(mcpEnabled: Bool, agentControlEnabled: Bool) {
            self.lock = OSAllocatedUnfairLock(initialState: State(mcpEnabled: mcpEnabled, agentControlEnabled: agentControlEnabled))
        }

        func get() -> State {
            lock.withLock { $0 }
        }

        func set(mcpEnabled: Bool, agentControlEnabled: Bool) {
            lock.withLock {
                $0.mcpEnabled = mcpEnabled
                $0.agentControlEnabled = agentControlEnabled
            }
        }
    }

    nonisolated public let port: UInt16
    nonisolated public let maxConcurrentConnections: Int
    private let handler: MCPProtocolHandler
    private let controlHandler: (any LocalSessionControlHandling)?
    private let auditStore: MCPAccessAuditStore
    private let authTokenBox: AuthTokenBox
    private let capabilitiesBox: CapabilitiesBox
    private let queue = DispatchQueue(label: "com.meetingcopilot.mcp.http", qos: .utility)
    private let activeConnections: ActiveConnections

    private var listener: NWListener?
    private var isRunning: Bool = false

    public init(
        port: UInt16 = 47821,
        handler: MCPProtocolHandler,
        authToken: String? = nil,
        maxConcurrentConnections: Int = 16,
        auditStore: MCPAccessAuditStore? = nil,
        controlHandler: (any LocalSessionControlHandling)? = nil,
        mcpEnabled: Bool = true,
        agentControlEnabled: Bool = false
    ) {
        self.port = port
        self.handler = handler
        self.controlHandler = controlHandler
        let capped = max(1, maxConcurrentConnections)
        self.maxConcurrentConnections = capped
        self.authTokenBox = AuthTokenBox(authToken)
        self.capabilitiesBox = CapabilitiesBox(mcpEnabled: mcpEnabled, agentControlEnabled: agentControlEnabled)
        self.activeConnections = ActiveConnections(maxConcurrentConnections: capped)
        self.auditStore = auditStore ?? MCPAccessAuditStore(baseDirectory: handler.storeBaseDirectory)
    }

    public var running: Bool { isRunning }

    public func updateAuthToken(_ token: String?) {
        authTokenBox.set(token)
    }

    public func updateCapabilities(mcpEnabled: Bool, agentControlEnabled: Bool) {
        capabilitiesBox.set(mcpEnabled: mcpEnabled, agentControlEnabled: agentControlEnabled)
    }

    public func start() async throws {
        stop()

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LocalHTTPMCPServerError.invalidPort(port)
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
            throw LocalHTTPMCPServerError.listenerFailed(error.localizedDescription)
        }

        let mcpHandler = self.handler
        let sessionControlHandler = self.controlHandler
        let serverAuditStore = self.auditStore
        let serverPort = self.port
        let workQueue = self.queue
        let connections = self.activeConnections
        let tokenBox = self.authTokenBox
        let capBox = self.capabilitiesBox

        newListener.newConnectionHandler = { connection in
            Self.handleConnection(
                connection,
                handler: mcpHandler,
                controlHandler: sessionControlHandler,
                auditStore: serverAuditStore,
                port: serverPort,
                queue: workQueue,
                connections: connections,
                authTokenBox: tokenBox,
                capabilitiesBox: capBox
            )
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
                        continuation.resume(throwing: LocalHTTPMCPServerError.listenerFailed(err.localizedDescription))
                    }
                case .cancelled:
                    guardOnce.runOnce {
                        continuation.resume(throwing: LocalHTTPMCPServerError.listenerFailed("listener cancelled"))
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
        activeConnections.cancelAll()
    }

    // MARK: - HTTP/1.1 Connection Handling

    private struct ParsedHTTPRequest: Sendable {
        let method: String
        let target: String
        let httpVersion: String
        let headers: [String: String]
        let body: Data
    }

    private static func handleConnection(
        _ connection: NWConnection,
        handler: MCPProtocolHandler,
        controlHandler: (any LocalSessionControlHandling)?,
        auditStore: MCPAccessAuditStore,
        port: UInt16,
        queue: DispatchQueue,
        connections: ActiveConnections,
        authTokenBox: AuthTokenBox,
        capabilitiesBox: CapabilitiesBox
    ) {
        guard connections.tryRegister(connection, timeoutSeconds: 15.0) else {
            rejectExcessConnection(connection, queue: queue)
            return
        }
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .failed, .cancelled:
                if let connection {
                    connections.unregister(connection)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveHTTPRequest(
            connection: connection,
            accumulated: Data(),
            handler: handler,
            controlHandler: controlHandler,
            auditStore: auditStore,
            port: port,
            queue: queue,
            connections: connections,
            authTokenBox: authTokenBox,
            capabilitiesBox: capabilitiesBox
        )
    }

    private static func rejectExcessConnection(_ connection: NWConnection, queue: DispatchQueue) {
        let body = encodeErrorJSON("service unavailable: too many concurrent connections")
        var header = "HTTP/1.1 503 Service Unavailable\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"
        var responseData = Data(header.utf8)
        responseData.append(body)

        connection.start(queue: queue)
        let fallbackCancel = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            connection.cancel()
        }
        connection.send(content: responseData, completion: .contentProcessed { _ in
            fallbackCancel.cancel()
            connection.cancel()
        })
    }

    private static func receiveHTTPRequest(
        connection: NWConnection,
        accumulated: Data,
        handler: MCPProtocolHandler,
        controlHandler: (any LocalSessionControlHandling)?,
        auditStore: MCPAccessAuditStore,
        port: UInt16,
        queue: DispatchQueue,
        connections: ActiveConnections,
        authTokenBox: AuthTokenBox,
        capabilitiesBox: CapabilitiesBox
    ) {
        let maxRequestBytes = 2 * 1024 * 1024 // 2 MB cap
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if error != nil {
                connections.unregister(connection)
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let data {
                buffer.append(data)
            }

            if buffer.count > maxRequestBytes {
                sendHTTPResponse(
                    connection: connection,
                    connections: connections,
                    status: "413 Payload Too Large",
                    body: Data("{\"error\":\"payload too large\"}".utf8)
                )
                return
            }

            switch tryParseHTTPRequest(buffer, maxBodyBytes: maxRequestBytes) {
            case .complete(let parsed):
                // Read phase complete: clear the 15s read timeout so slow legitimate MCP handler calls are not killed.
                connections.clearReadTimeout(connection)
                Task {
                    let response = await routeRequest(
                        parsed,
                        handler: handler,
                        controlHandler: controlHandler,
                        auditStore: auditStore,
                        port: port,
                        authToken: authTokenBox.get(),
                        capabilities: capabilitiesBox.get()
                    )
                    sendHTTPResponse(
                        connection: connection,
                        connections: connections,
                        status: response.status,
                        contentType: response.contentType,
                        extraHeaders: response.extraHeaders,
                        body: response.body
                    )
                }
                return
            case .forbidden(let reason):
                sendHTTPResponse(
                    connection: connection,
                    connections: connections,
                    status: "403 Forbidden",
                    body: encodeErrorJSON(reason)
                )
                return
            case .badRequest(let reason):
                sendHTTPResponse(
                    connection: connection,
                    connections: connections,
                    status: "400 Bad Request",
                    body: encodeErrorJSON(reason)
                )
                return
            case .payloadTooLarge:
                sendHTTPResponse(
                    connection: connection,
                    connections: connections,
                    status: "413 Payload Too Large",
                    body: encodeErrorJSON("payload too large")
                )
                return
            case .incomplete:
                break
            }

            if isComplete {
                connections.unregister(connection)
                connection.cancel()
                return
            }

            receiveHTTPRequest(
                connection: connection,
                accumulated: buffer,
                handler: handler,
                controlHandler: controlHandler,
                auditStore: auditStore,
                port: port,
                queue: queue,
                connections: connections,
                authTokenBox: authTokenBox,
                capabilitiesBox: capabilitiesBox
            )
        }
    }

    private enum HTTPParseOutcome {
        case incomplete
        case complete(ParsedHTTPRequest)
        case forbidden(String)
        case badRequest(String)
        case payloadTooLarge
    }

    private static func tryParseHTTPRequest(_ data: Data, maxBodyBytes: Int) -> HTTPParseOutcome {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else {
            return .incomplete
        }

        let headerData = data[..<headerRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return .badRequest("invalid header encoding")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .badRequest("missing request line") }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return .badRequest("malformed request line") }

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

        // MCP 2025-03-26 DNS rebinding & Origin protection: strictly allow loopback hosts/origins only.
        if let forbiddenReason = validateHostAndOrigin(httpVersion: httpVersion, headers: headers) {
            return .forbidden(forbiddenReason)
        }

        let bodyStart = headerRange.upperBound
        let remaining = data[bodyStart...]

        if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
           transferEncoding.contains("chunked") {
            switch decodeChunkedBody(remaining, maxBodyBytes: maxBodyBytes) {
            case .complete(let decoded):
                return .complete(ParsedHTTPRequest(method: method, target: target, httpVersion: httpVersion, headers: headers, body: decoded))
            case .incomplete:
                return .incomplete
            case .malformed(let msg):
                return .badRequest(msg)
            case .tooLarge:
                return .payloadTooLarge
            }
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsedLen = Int(rawLen), parsedLen >= 0 else {
                return .badRequest("invalid content-length")
            }
            if parsedLen > maxBodyBytes {
                return .payloadTooLarge
            }
            contentLength = parsedLen
        } else {
            contentLength = 0
        }

        guard remaining.count >= contentLength else {
            return .incomplete
        }

        let body = contentLength > 0 ? Data(remaining.prefix(contentLength)) : Data()
        return .complete(ParsedHTTPRequest(method: method, target: target, httpVersion: httpVersion, headers: headers, body: body))
    }

    internal static func validateHostAndOrigin(httpVersion: String, headers: [String: String]) -> String? {
        if let host = headers["host"] {
            if !isAllowedLoopbackHost(host) {
                return "forbidden host header"
            }
        } else if httpVersion == "HTTP/1.1" {
            return "missing host header"
        }

        if let origin = headers["origin"] {
            if !isAllowedLoopbackOrigin(origin) {
                return "forbidden origin header"
            }
        }
        return nil
    }

    internal static func isAllowedLoopbackHost(_ rawHost: String) -> Bool {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }

        let hostPart: String
        let portPart: String?

        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return false }
            hostPart = String(trimmed[...closeIdx])
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.isEmpty {
                portPart = nil
            } else if rest.hasPrefix(":") {
                portPart = String(rest.dropFirst())
            } else {
                return false
            }
        } else if let colonIdx = trimmed.firstIndex(of: ":") {
            hostPart = String(trimmed[..<colonIdx])
            let rest = trimmed[trimmed.index(after: colonIdx)...]
            if rest.contains(":") { return false }
            portPart = String(rest)
        } else {
            hostPart = trimmed
            portPart = nil
        }

        guard hostPart == "127.0.0.1" || hostPart == "localhost" || hostPart == "[::1]" else {
            return false
        }
        if let portPart {
            guard !portPart.isEmpty,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  UInt16(portPart) != nil else {
                return false
            }
        }
        return true
    }

    internal static func isAllowedLoopbackOrigin(_ rawOrigin: String) -> Bool {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let remainder: Substring
        if trimmed.hasPrefix("http://") {
            remainder = trimmed.dropFirst("http://".count)
        } else if trimmed.hasPrefix("https://") {
            remainder = trimmed.dropFirst("https://".count)
        } else {
            return false
        }
        guard !remainder.contains("/"),
              !remainder.contains("?"),
              !remainder.contains("#"),
              !remainder.contains("@") else {
            return false
        }
        return isAllowedLoopbackHost(String(remainder))
    }

    private enum ChunkedDecodeOutcome {
        case incomplete
        case complete(Data)
        case malformed(String)
        case tooLarge
    }

    private static func decodeChunkedBody(_ raw: Data.SubSequence, maxBodyBytes: Int) -> ChunkedDecodeOutcome {
        let crlf = Data("\r\n".utf8)
        var cursor = raw.startIndex
        var decoded = Data()

        while true {
            guard let lineEnd = raw[cursor...].range(of: crlf) else {
                return .incomplete
            }
            let sizeSlice = raw[cursor..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeSlice, encoding: .utf8) else {
                return .malformed("invalid chunk size encoding")
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexPart.isEmpty, let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return .malformed("invalid chunk size")
            }
            cursor = lineEnd.upperBound

            if chunkSize == 0 {
                // Consume final CRLF (or optional trailing headers ending with CRLFCRLF).
                if raw[cursor...].starts(with: crlf) {
                    return .complete(decoded)
                }
                if raw[cursor...].range(of: Data("\r\n\r\n".utf8)) != nil {
                    return .complete(decoded)
                }
                return .incomplete
            }

            // Overflow-safe upper bound check BEFORE any addition with chunkSize.
            guard chunkSize <= maxBodyBytes && chunkSize <= maxBodyBytes - decoded.count else {
                return .tooLarge
            }

            let available = raw.distance(from: cursor, to: raw.endIndex)
            if available < chunkSize + 2 {
                return .incomplete
            }
            let chunkEnd = raw.index(cursor, offsetBy: chunkSize)
            let trailingEnd = raw.index(chunkEnd, offsetBy: 2)
            guard raw[chunkEnd..<trailingEnd] == crlf[...] else {
                return .malformed("missing chunk terminator")
            }
            decoded.append(contentsOf: raw[cursor..<chunkEnd])
            cursor = trailingEnd
        }
    }

    private static func encodeErrorJSON(_ message: String) -> Data {
        let payload = ["error": message]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"error\":\"internal error\"}".utf8)
    }

    internal static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private static func extractBearerToken(from headers: [String: String]) -> String? {
        guard let raw = headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count > 7 else {
            return nil
        }
        guard raw.prefix(7).lowercased() == "bearer " else {
            return nil
        }
        let token = raw.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private static func extractClientName(from headers: [String: String]) -> String? {
        for key in ["x-mcp-client", "x-client-name"] {
            if let val = headers[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
        }
        if let ua = headers["user-agent"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty {
            // Keep the first product token (e.g. "curl/8.7.1", "Claude/1.2", "python-httpx/0.27")
            if let firstToken = ua.split(whereSeparator: \.isWhitespace).first, !firstToken.isEmpty {
                return String(firstToken)
            }
        }
        if let origin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let host = URL(string: origin)?.host, !host.isEmpty {
            return host
        }
        return nil
    }

    private static func routeRequest(
        _ request: ParsedHTTPRequest,
        handler: MCPProtocolHandler,
        controlHandler: (any LocalSessionControlHandling)?,
        auditStore: MCPAccessAuditStore,
        port: UInt16,
        authToken: String?,
        capabilities: CapabilitiesBox.State
    ) async -> (status: String, contentType: String, extraHeaders: [(String, String)], body: Data) {
        let components = URLComponents(string: "http://127.0.0.1\(request.target)")
        let path = components?.path ?? request.target

        if request.method == "OPTIONS" {
            return ("204 No Content", "text/plain", [], Data())
        }

        if request.method == "GET" && path == "/health" {
            let authRequired = (authToken != nil)
            let payload: String
            if capabilities.agentControlEnabled {
                payload = "{\"ok\":true,\"status\":\"ok\",\"service\":\"meeting-copilot-mcp\",\"readonly\":false,\"agent_control\":true,\"mcp_enabled\":\(capabilities.mcpEnabled ? "true" : "false"),\"port\":\(port),\"auth_required\":\(authRequired ? "true" : "false")}"
            } else {
                payload = "{\"ok\":true,\"status\":\"ok\",\"service\":\"meeting-copilot-mcp\",\"readonly\":true,\"port\":\(port),\"auth_required\":\(authRequired ? "true" : "false")}"
            }
            return ("200 OK", "application/json; charset=utf-8", [], Data(payload.utf8))
        }

        let isControlPath = (
            path == "/v1/sessions/start"
                || path == "/v1/sessions/stop"
                || path == "/v1/sessions/relabel-speakers"
                || path == "/v1/cards"
        )
        let isMCPPath = (path == "/mcp" || path == "/v1/transcript/live")

        if isControlPath {
            // SECURITY INVARIANT: control endpoints ALWAYS require a configured constant-time Bearer token.
            guard let expectedToken = authToken,
                  let supplied = extractBearerToken(from: request.headers),
                  constantTimeEqual(supplied, expectedToken) else {
                return (
                    "401 Unauthorized",
                    "application/json; charset=utf-8",
                    [("WWW-Authenticate", "Bearer")],
                    encodeErrorJSON("unauthorized")
                )
            }

            guard request.method == "POST" else {
                return ("405 Method Not Allowed", "application/json; charset=utf-8", [], Data("{\"error\":\"method not allowed\"}".utf8))
            }

            let actionName: String
            switch path {
            case "/v1/sessions/start": actionName = "start_meeting"
            case "/v1/sessions/stop": actionName = "stop_meeting"
            case "/v1/sessions/relabel-speakers": actionName = "relabel_speakers"
            default: actionName = "push_card"
            }
            let httpClientName = extractClientName(from: request.headers)

            guard capabilities.agentControlEnabled, let controlHandler else {
                await auditStore.record(MCPAccessAuditEntry(
                    timestamp: Date(),
                    transport: "http",
                    toolName: actionName,
                    status: "blocked",
                    resultCount: nil,
                    clientName: httpClientName
                ))
                return (
                    "403 Forbidden",
                    "application/json; charset=utf-8",
                    [],
                    encodeErrorJSON(LocalSessionControlError.controlDisabled.localizedDescription)
                )
            }

            return await handleControlRequest(
                path: path,
                actionName: actionName,
                body: request.body,
                httpClientName: httpClientName,
                controlHandler: controlHandler,
                auditStore: auditStore
            )
        }

        if let expectedToken = authToken, isMCPPath {
            guard let supplied = extractBearerToken(from: request.headers),
                  constantTimeEqual(supplied, expectedToken) else {
                return (
                    "401 Unauthorized",
                    "application/json; charset=utf-8",
                    [("WWW-Authenticate", "Bearer")],
                    encodeErrorJSON("unauthorized")
                )
            }
        }

        if isMCPPath && !capabilities.mcpEnabled {
            return (
                "403 Forbidden",
                "application/json; charset=utf-8",
                [],
                encodeErrorJSON("本地 HTTP MCP 已关闭，请在设置 → 「工作区与 Agent」中开启。")
            )
        }

        if request.method == "GET" && path == "/v1/transcript/live" {
            let queryItems = components?.queryItems ?? []
            var query = MCPTranscriptQuery()
            for item in queryItems {
                switch item.name {
                case "session_id":
                    query.sessionId = item.value
                case "last_minutes":
                    if let v = item.value, let d = Double(v) { query.lastMinutes = d }
                case "since_sequence":
                    if let v = item.value, let i = Int(v) { query.sinceSequence = i }
                case "speaker":
                    if let v = item.value, let sp = SpeakerTrack(rawValue: v) { query.speaker = sp }
                case "limit":
                    if let v = item.value, let i = Int(v), i >= 1 { query.limit = i }
                case "max_chars":
                    if let v = item.value, let i = Int(v), i >= 1 { query.maxChars = i }
                default:
                    break
                }
            }
            do {
                let data = try await handler.liveTranscriptSnapshotJSON(query: query)
                return ("200 OK", "application/json; charset=utf-8", [], data)
            } catch let err as MCPProtocolError {
                return ("403 Forbidden", "application/json; charset=utf-8", [], encodeErrorJSON(err.localizedDescription + MCPProtocolHandler.egressDisabledGuidanceSuffix))
            } catch {
                return ("404 Not Found", "application/json; charset=utf-8", [], encodeErrorJSON(error.localizedDescription))
            }
        }

        if request.method == "POST" && path == "/mcp" {
            let httpClientName = extractClientName(from: request.headers)
            let mcpSessionId = request.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let responseData = await handler.handleMessage(
                request.body,
                transportOverride: "http",
                auditStoreOverride: auditStore,
                clientNameOverride: httpClientName,
                mcpSessionId: mcpSessionId
            ) {
                return ("200 OK", "application/json; charset=utf-8", [], responseData)
            } else {
                return ("202 Accepted", "application/json; charset=utf-8", [], Data())
            }
        }

        if path == "/mcp" || path == "/health" || path == "/v1/transcript/live" {
            return ("405 Method Not Allowed", "application/json; charset=utf-8", [], Data("{\"error\":\"method not allowed\"}".utf8))
        }

        return ("404 Not Found", "application/json; charset=utf-8", [], Data("{\"error\":\"not found\"}".utf8))
    }

    private static func handleControlRequest(
        path: String,
        actionName: String,
        body: Data,
        httpClientName: String?,
        controlHandler: any LocalSessionControlHandling,
        auditStore: MCPAccessAuditStore
    ) async -> (status: String, contentType: String, extraHeaders: [(String, String)], body: Data) {
        let decoder = MeetingCoding.makeDecoder()
        let encoder = MeetingCoding.makeEncoder(prettyPrinted: false)

        do {
            switch path {
            case "/v1/sessions/start":
                let decoded: StartMeetingRequest
                if body.isEmpty {
                    decoded = StartMeetingRequest()
                } else {
                    do {
                        decoded = try decoder.decode(StartMeetingRequest.self, from: body)
                    } catch let err as LocalSessionControlError {
                        throw err
                    } catch {
                        throw LocalSessionControlError.invalidInput("无效的 JSON 请求体：\(error.localizedDescription)")
                    }
                }
                let sanitized = LocalSessionControlSanitizer.sanitize(decoded, fallbackClientName: httpClientName)
                let response = try await controlHandler.startMeeting(sanitized)
                let responseData = try encoder.encode(response)
                await auditStore.record(MCPAccessAuditEntry(
                    timestamp: Date(),
                    transport: "http",
                    toolName: actionName,
                    status: "ok",
                    resultCount: 1,
                    clientName: sanitized.clientName ?? httpClientName,
                    sessionId: response.sessionId
                ))
                return ("200 OK", "application/json; charset=utf-8", [], responseData)

            case "/v1/sessions/stop":
                var requestedClient = httpClientName
                if !body.isEmpty {
                    struct StopBody: Decodable {
                        let clientName: String?
                        let client_name: String?
                    }
                    if let parsed = try? decoder.decode(StopBody.self, from: body) {
                        requestedClient = parsed.clientName ?? parsed.client_name ?? httpClientName
                    }
                }
                let cleanClient = LocalSessionControlSanitizer.sanitizeSingleLine(
                    requestedClient,
                    maxLength: LocalSessionControlSanitizer.maxClientNameChars
                )
                let response = try await controlHandler.stopMeeting(clientName: cleanClient)
                let responseData = try encoder.encode(response)
                await auditStore.record(MCPAccessAuditEntry(
                    timestamp: Date(),
                    transport: "http",
                    toolName: actionName,
                    status: "ok",
                    resultCount: response.sessionId == nil ? 0 : 1,
                    clientName: cleanClient,
                    sessionId: response.sessionId
                ))
                return ("200 OK", "application/json; charset=utf-8", [], responseData)

            case "/v1/cards":
                let decoded: PushCardRequest
                do {
                    decoded = try decoder.decode(PushCardRequest.self, from: body)
                } catch let err as LocalSessionControlError {
                    throw err
                } catch {
                    throw LocalSessionControlError.invalidInput("无效的卡片 JSON 请求体：\(error.localizedDescription)")
                }
                let sanitized = try LocalSessionControlSanitizer.sanitize(decoded, fallbackSource: httpClientName)
                let response = try await controlHandler.pushCard(sanitized, clientName: httpClientName)
                let responseData = try encoder.encode(response)
                await auditStore.record(MCPAccessAuditEntry(
                    timestamp: Date(),
                    transport: "http",
                    toolName: actionName,
                    status: "ok",
                    resultCount: 1,
                    clientName: httpClientName ?? sanitized.source,
                    sessionId: response.sessionId
                ))
                return ("200 OK", "application/json; charset=utf-8", [], responseData)

            case "/v1/sessions/relabel-speakers":
                let decoded: RelabelSpeakersRequest
                do {
                    decoded = try decoder.decode(RelabelSpeakersRequest.self, from: body)
                } catch let err as LocalSessionControlError {
                    throw err
                } catch {
                    throw LocalSessionControlError.invalidInput("无效的发言人重标 JSON 请求体：\(error.localizedDescription)")
                }
                let response = try await controlHandler.relabelSpeakers(decoded, clientName: httpClientName)
                let responseData = try encoder.encode(response)
                await auditStore.record(MCPAccessAuditEntry(
                    timestamp: Date(),
                    transport: "http",
                    toolName: response.dryRun ? "relabel_speakers_dry_run" : actionName,
                    status: "ok",
                    resultCount: response.changedSegmentCount,
                    clientName: httpClientName,
                    sessionId: response.sessionId
                ))
                return ("200 OK", "application/json; charset=utf-8", [], responseData)

            default:
                return ("404 Not Found", "application/json; charset=utf-8", [], encodeErrorJSON("not found"))
            }
        } catch let err as LocalSessionControlError {
            let auditStatus: String
            switch err {
            case .controlDisabled, .unauthorized:
                auditStatus = "blocked"
            default:
                auditStatus = "error"
            }
            await auditStore.record(MCPAccessAuditEntry(
                timestamp: Date(),
                transport: "http",
                toolName: actionName,
                status: auditStatus,
                resultCount: nil,
                clientName: httpClientName
            ))
            return (err.httpStatusString, "application/json; charset=utf-8", [], encodeErrorJSON(err.localizedDescription))
        } catch {
            await auditStore.record(MCPAccessAuditEntry(
                timestamp: Date(),
                transport: "http",
                toolName: actionName,
                status: "error",
                resultCount: nil,
                clientName: httpClientName
            ))
            return ("500 Internal Server Error", "application/json; charset=utf-8", [], encodeErrorJSON(error.localizedDescription))
        }
    }

    private static func sendHTTPResponse(
        connection: NWConnection,
        connections: ActiveConnections,
        status: String,
        contentType: String = "application/json; charset=utf-8",
        extraHeaders: [(String, String)] = [],
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        for (key, value) in extraHeaders {
            header += "\(key): \(value)\r\n"
        }
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"

        var responseData = Data(header.utf8)
        responseData.append(body)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connections.unregister(connection)
            connection.cancel()
        })
    }
}
