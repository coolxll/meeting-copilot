import Darwin
import Foundation
import Network
import os

// MARK: - Second-Screen DTOs & Actions

public struct SecondScreenCardDTO: Codable, Sendable, Equatable {
    public var id: String
    public var kind: String
    public var priority: String?
    public var title: String
    public var body: String
    public var createdAtISO: String

    public init(
        id: String,
        kind: String,
        priority: String? = nil,
        title: String,
        body: String,
        createdAtISO: String
    ) {
        self.id = id
        self.kind = kind
        self.priority = priority
        self.title = title
        self.body = body
        self.createdAtISO = createdAtISO
    }
}

public struct SecondScreenSegmentDTO: Codable, Sendable, Equatable {
    public var sequence: Int
    public var speakerLabel: String
    public var text: String
    public var timestampText: String

    public init(
        sequence: Int,
        speakerLabel: String,
        text: String,
        timestampText: String
    ) {
        self.sequence = sequence
        self.speakerLabel = speakerLabel
        self.text = text
        self.timestampText = timestampText
    }
}

public struct SecondScreenStateSnapshot: Codable, Sendable, Equatable {
    public var sessionTitle: String
    public var isRecording: Bool
    public var isPaused: Bool
    public var isReplaySimulating: Bool
    public var aiEgressDisabled: Bool
    public var elapsedTime: String
    public var stanceLabel: String
    public var interventionLabel: String
    public var meTalkPercent: Int
    public var remoteTalkPercent: Int
    public var shouldNudgeMonologue: Bool
    public var pendingQuestion: String?
    public var isRunningTacticalAsk: Bool
    public var steeringAnchors: [String]
    /// Newest cards (callers typically supply up to 12).
    public var cards: [SecondScreenCardDTO]
    /// Latest transcript segments (callers typically supply up to 8).
    public var recentSegments: [SecondScreenSegmentDTO]

    public init(
        sessionTitle: String,
        isRecording: Bool,
        isPaused: Bool,
        isReplaySimulating: Bool,
        aiEgressDisabled: Bool,
        elapsedTime: String,
        stanceLabel: String,
        interventionLabel: String,
        meTalkPercent: Int,
        remoteTalkPercent: Int,
        shouldNudgeMonologue: Bool,
        pendingQuestion: String? = nil,
        isRunningTacticalAsk: Bool = false,
        steeringAnchors: [String] = [],
        cards: [SecondScreenCardDTO] = [],
        recentSegments: [SecondScreenSegmentDTO] = []
    ) {
        self.sessionTitle = sessionTitle
        self.isRecording = isRecording
        self.isPaused = isPaused
        self.isReplaySimulating = isReplaySimulating
        self.aiEgressDisabled = aiEgressDisabled
        self.elapsedTime = elapsedTime
        self.stanceLabel = stanceLabel
        self.interventionLabel = interventionLabel
        self.meTalkPercent = meTalkPercent
        self.remoteTalkPercent = remoteTalkPercent
        self.shouldNudgeMonologue = shouldNudgeMonologue
        self.pendingQuestion = pendingQuestion
        self.isRunningTacticalAsk = isRunningTacticalAsk
        self.steeringAnchors = steeringAnchors
        self.cards = cards
        self.recentSegments = recentSegments
    }
}

public enum SecondScreenAction: String, Codable, Sendable, CaseIterable {
    case whatToSay = "what_to_say"
    case sharpFollowUp = "sharp_follow_up"
    case recap2Min = "recap_2m"
    case betterSolution = "better_solution"
    case expandThought = "expand_thought"
    case addAnchor = "add_anchor"
    case addBookmark = "add_bookmark"

    /// Whether this action triggers outbound AI model calls and must be blocked when `aiEgressDisabled == true`.
    public var requiresAIEgress: Bool {
        switch self {
        case .whatToSay, .sharpFollowUp, .recap2Min, .betterSolution, .expandThought:
            return true
        case .addAnchor, .addBookmark:
            return false
        }
    }
}

public enum LocalSecondScreenServerError: Error, LocalizedError, Sendable {
    case invalidPort(Int)
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "无效的副屏参谋服务端口: \(port)"
        case .listenerFailed(let msg):
            return "启动本地副屏参谋服务失败: \(msg)"
        }
    }
}

// MARK: - LocalSecondScreenServer

/// Session-scoped local-LAN "Second-Screen Advisor" HTTP server powered purely by Apple Network.framework.
///
/// Security invariants:
/// - Explicit opt-in & session-scoped lifecycle (`start()` / `stop()` -> 0 MB idle).
/// - Generates a fresh 32-byte cryptographically random ephemeral pairing token on every `start()` and
///   never persists it to disk; invalidated immediately on `stop()` or `regenerateToken()`.
/// - Constant-time token verification (`constantTimeEqual`) on all endpoints.
/// - `GET /live?t=<token>` sets an `HttpOnly; SameSite=Strict` cookie and strict CSP without ever
///   interpolating the pairing token into the HTML/JS body.
/// - Never exposes filesystem paths, API keys, Keychain secrets, or MCP tools.
public actor LocalSecondScreenServer {
    public static let defaultPort: Int = 47823
    public static let cookieName: String = "mc_ss_token"
    public static let maxConcurrentConnections: Int = 8
    public static let maxRequestBodyBytes: Int = 16 * 1024
    public static let maxRequestHeaderBytes: Int = 16 * 1024
    public static let receiveTimeoutSeconds: TimeInterval = 5.0

    private static let aiEgressDisabledMessage = "本场已关闭 AI 外发"
    private static let strictCSP = "default-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'"

    // MARK: - Synchronized Concurrency Helpers

    private final class AuthTokenBox: @unchecked Sendable {
        private let lock: OSAllocatedUnfairLock<String?>

        init(_ initialToken: String? = nil) {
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

        func tryRegister(_ connection: NWConnection, timeoutSeconds: TimeInterval) -> Bool {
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

    // MARK: - Stored Properties

    nonisolated public let requestedPort: Int
    nonisolated public let bindLocalhostOnly: Bool
    private let stateProvider: @Sendable () async -> SecondScreenStateSnapshot
    private let actionHandler: @Sendable (SecondScreenAction, String?) async -> (ok: Bool, message: String)
    private let authTokenBox = AuthTokenBox(nil)
    private let activeConnections = ActiveConnections(maxConcurrentConnections: LocalSecondScreenServer.maxConcurrentConnections)
    private let queue = DispatchQueue(label: "com.meetingcopilot.secondscreen.http", qos: .utility)

    private var listener: NWListener?
    private var isRunning: Bool = false
    private var boundPort: Int = 0
    private var currentLANAddress: String

    // MARK: - Initialization

    public init(
        port: Int = 47823,
        bindLocalhostOnly: Bool = false,
        stateProvider: @escaping @Sendable () async -> SecondScreenStateSnapshot,
        actionHandler: @escaping @Sendable (SecondScreenAction, String?) async -> (ok: Bool, message: String)
    ) {
        self.requestedPort = port
        self.bindLocalhostOnly = bindLocalhostOnly
        self.stateProvider = stateProvider
        self.actionHandler = actionHandler
        self.currentLANAddress = bindLocalhostOnly ? "127.0.0.1" : Self.detectPrimaryLANIPv4()
    }

    // MARK: - Public State

    public var running: Bool { isRunning }

    public var actualPort: Int { boundPort }

    public var lanAddress: String { currentLANAddress }

    public var pairingToken: String? { authTokenBox.get() }

    public var pairingURL: String {
        guard isRunning, boundPort > 0, let token = authTokenBox.get(), !token.isEmpty else {
            return ""
        }
        return "http://\(currentLANAddress):\(boundPort)/live?t=\(token)"
    }

    // MARK: - Lifecycle

    public func start() async throws {
        stop()

        guard requestedPort >= 0 && requestedPort <= Int(UInt16.max) else {
            throw LocalSecondScreenServerError.invalidPort(requestedPort)
        }

        let nwPort: NWEndpoint.Port
        if requestedPort == 0 {
            nwPort = .any
        } else if let explicitPort = NWEndpoint.Port(rawValue: UInt16(requestedPort)) {
            nwPort = explicitPort
        } else {
            throw LocalSecondScreenServerError.invalidPort(requestedPort)
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let ipOptions = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let bindHost: NWEndpoint.Host = bindLocalhostOnly ? .ipv4(.loopback) : .ipv4(.any)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: bindHost, port: nwPort)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            throw LocalSecondScreenServerError.listenerFailed(error.localizedDescription)
        }

        let freshToken = KeychainStore.generateSecureHexToken(byteCount: 32)
        authTokenBox.set(freshToken)

        let workQueue = self.queue
        let connections = self.activeConnections
        let tokenBox = self.authTokenBox
        let provideState = self.stateProvider
        let handleAction = self.actionHandler

        newListener.newConnectionHandler = { connection in
            Self.handleConnection(
                connection,
                queue: workQueue,
                connections: connections,
                authTokenBox: tokenBox,
                stateProvider: provideState,
                actionHandler: handleAction
            )
        }

        let resolvedPort: Int
        do {
            resolvedPort = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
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
                        let portValue = Int(newListener.port?.rawValue ?? 0)
                        guardOnce.runOnce {
                            if portValue > 0 {
                                continuation.resume(returning: portValue)
                            } else {
                                continuation.resume(throwing: LocalSecondScreenServerError.listenerFailed("listener ready without valid port"))
                            }
                        }
                    case .failed(let err):
                        guardOnce.runOnce {
                            continuation.resume(throwing: LocalSecondScreenServerError.listenerFailed(err.localizedDescription))
                        }
                    case .cancelled:
                        guardOnce.runOnce {
                            continuation.resume(throwing: LocalSecondScreenServerError.listenerFailed("listener cancelled"))
                        }
                    default:
                        break
                    }
                }
                newListener.start(queue: workQueue)
            }
        } catch {
            newListener.cancel()
            authTokenBox.set(nil)
            isRunning = false
            boundPort = 0
            throw error
        }

        self.listener = newListener
        self.boundPort = resolvedPort
        self.currentLANAddress = bindLocalhostOnly ? "127.0.0.1" : Self.detectPrimaryLANIPv4()
        self.isRunning = true
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        boundPort = 0
        authTokenBox.set(nil)
        activeConnections.cancelAll()
    }

    /// Immediately rotates the ephemeral pairing token in memory, invalidating all previous sessions/cookies.
    @discardableResult
    public func regenerateToken() -> String {
        guard isRunning else {
            authTokenBox.set(nil)
            return ""
        }
        let freshToken = KeychainStore.generateSecureHexToken(byteCount: 32)
        authTokenBox.set(freshToken)
        return freshToken
    }

    // MARK: - LAN IPv4 Detection

    /// Detects the primary active non-loopback IPv4 LAN address via POSIX `getifaddrs`.
    /// Prefers `en0`/`en1` and RFC1918 private LAN addresses (`192.168.*`, `10.*`, `172.16–31.*`),
    /// falling back to `127.0.0.1` when no suitable LAN interface is active.
    public static func detectPrimaryLANIPv4() -> String {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(firstAddr) }

        var candidates: [(name: String, ip: String, isRunning: Bool)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next

            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else {
                continue
            }
            guard let sa = entry.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            var sin = sockaddr_in()
            memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ipBytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let ip = String(decoding: ipBytes, as: UTF8.self)
            let name = String(cString: entry.ifa_name)
            let isRunning = (flags & IFF_RUNNING) != 0
            candidates.append((name: name, ip: ip, isRunning: isRunning))
        }

        return selectBestLANIPv4(from: candidates)
    }

    internal static func selectBestLANIPv4(
        from candidates: [(name: String, ip: String, isRunning: Bool)]
    ) -> String {
        struct ScoredCandidate {
            let name: String
            let ip: String
            let runningScore: Int
            let rfc1918Score: Int
            let interfaceScore: Int
            let subnetPreference: Int
        }

        var scored: [ScoredCandidate] = []
        for candidate in candidates {
            guard let octets = parseIPv4Octets(candidate.ip) else { continue }
            // Exclude loopback (127.0.0.0/8), unspecified (0.0.0.0), and APIPA link-local (169.254.0.0/16).
            if octets.0 == 127 || octets.0 == 0 || (octets.0 == 169 && octets.1 == 254) {
                continue
            }

            let subnetPref: Int
            let isRFC1918: Bool
            if octets.0 == 192 && octets.1 == 168 {
                isRFC1918 = true
                subnetPref = 3
            } else if octets.0 == 10 {
                isRFC1918 = true
                subnetPref = 2
            } else if octets.0 == 172 && (16...31).contains(octets.1) {
                isRFC1918 = true
                subnetPref = 1
            } else {
                isRFC1918 = false
                subnetPref = 0
            }

            let lowerName = candidate.name.lowercased()
            let interfaceScore: Int
            if lowerName == "en0" {
                interfaceScore = 5
            } else if lowerName == "en1" {
                interfaceScore = 4
            } else if lowerName.hasPrefix("en") {
                interfaceScore = 3
            } else if lowerName.hasPrefix("utun")
                || lowerName.hasPrefix("bridge")
                || lowerName.hasPrefix("awdl")
                || lowerName.hasPrefix("llw")
                || lowerName.hasPrefix("ap") {
                interfaceScore = 1
            } else {
                interfaceScore = 2
            }

            scored.append(
                ScoredCandidate(
                    name: lowerName,
                    ip: candidate.ip,
                    runningScore: candidate.isRunning ? 1 : 0,
                    rfc1918Score: isRFC1918 ? 1 : 0,
                    interfaceScore: interfaceScore,
                    subnetPreference: subnetPref
                )
            )
        }

        guard let best = scored.max(by: { lhs, rhs in
            if lhs.runningScore != rhs.runningScore { return lhs.runningScore < rhs.runningScore }
            if lhs.rfc1918Score != rhs.rfc1918Score { return lhs.rfc1918Score < rhs.rfc1918Score }
            if lhs.interfaceScore != rhs.interfaceScore { return lhs.interfaceScore < rhs.interfaceScore }
            if lhs.subnetPreference != rhs.subnetPreference { return lhs.subnetPreference < rhs.subnetPreference }
            return lhs.name > rhs.name
        }) else {
            return "127.0.0.1"
        }

        return best.ip
    }

    private static func parseIPv4Octets(_ ip: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = UInt8(parts[0]),
              let b = UInt8(parts[1]),
              let c = UInt8(parts[2]),
              let d = UInt8(parts[3]) else {
            return nil
        }
        return (a, b, c, d)
    }

    // MARK: - HTTP/1.1 Connection Handling

    private struct ParsedHTTPRequest: Sendable {
        let method: String
        let target: String
        let httpVersion: String
        let headers: [String: String]
        let body: Data
    }

    private enum HTTPParseOutcome {
        case incomplete
        case complete(ParsedHTTPRequest)
        case badRequest(String)
        case payloadTooLarge
    }

    private struct ActionRequestBody: Decodable {
        let action: String
        let text: String?
    }

    private struct ActionOKResponse: Encodable {
        let ok: Bool
        let message: String
    }

    private struct ActionErrorResponse: Encodable {
        let ok: Bool
        let error: String
        let message: String?
    }

    private static func handleConnection(
        _ connection: NWConnection,
        queue: DispatchQueue,
        connections: ActiveConnections,
        authTokenBox: AuthTokenBox,
        stateProvider: @escaping @Sendable () async -> SecondScreenStateSnapshot,
        actionHandler: @escaping @Sendable (SecondScreenAction, String?) async -> (ok: Bool, message: String)
    ) {
        guard connections.tryRegister(connection, timeoutSeconds: receiveTimeoutSeconds) else {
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
            queue: queue,
            connections: connections,
            authTokenBox: authTokenBox,
            stateProvider: stateProvider,
            actionHandler: actionHandler
        )
    }

    private static func rejectExcessConnection(_ connection: NWConnection, queue: DispatchQueue) {
        let body = encodeErrorJSON("too many concurrent connections")
        var header = "HTTP/1.1 503 Service Unavailable\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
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
        queue: DispatchQueue,
        connections: ActiveConnections,
        authTokenBox: AuthTokenBox,
        stateProvider: @escaping @Sendable () async -> SecondScreenStateSnapshot,
        actionHandler: @escaping @Sendable (SecondScreenAction, String?) async -> (ok: Bool, message: String)
    ) {
        let maxTotalBytes = maxRequestHeaderBytes + maxRequestBodyBytes
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
            if error != nil {
                connections.unregister(connection)
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let data {
                buffer.append(data)
            }

            if buffer.count > maxTotalBytes {
                sendHTTPResponse(
                    connection: connection,
                    connections: connections,
                    status: "413 Payload Too Large",
                    body: encodeErrorJSON("payload too large")
                )
                return
            }

            switch tryParseHTTPRequest(buffer, maxHeaderBytes: maxRequestHeaderBytes, maxBodyBytes: maxRequestBodyBytes) {
            case .complete(let parsed):
                connections.clearReadTimeout(connection)
                Task {
                    let response = await routeRequest(
                        parsed,
                        expectedToken: authTokenBox.get(),
                        stateProvider: stateProvider,
                        actionHandler: actionHandler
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
                queue: queue,
                connections: connections,
                authTokenBox: authTokenBox,
                stateProvider: stateProvider,
                actionHandler: actionHandler
            )
        }
    }

    private static func tryParseHTTPRequest(
        _ data: Data,
        maxHeaderBytes: Int,
        maxBodyBytes: Int
    ) -> HTTPParseOutcome {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else {
            if data.count > maxHeaderBytes {
                return .payloadTooLarge
            }
            return .incomplete
        }

        let headerData = data[..<headerRange.lowerBound]
        if headerData.count > maxHeaderBytes {
            return .payloadTooLarge
        }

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

        guard target.hasPrefix("/") else {
            return .badRequest("invalid request target")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if key == "cookie", let existing = headers[key], !existing.isEmpty {
                    headers[key] = "\(existing); \(value)"
                } else {
                    headers[key] = value
                }
            }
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
                if raw[cursor...].starts(with: crlf) || raw[cursor...].range(of: Data("\r\n\r\n".utf8)) != nil {
                    return .complete(decoded)
                }
                return .incomplete
            }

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

    // MARK: - Auth & Routing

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

    internal static func extractCookieToken(from headers: [String: String], name: String = cookieName) -> String? {
        guard let cookieHeader = headers["cookie"], !cookieHeader.isEmpty else {
            return nil
        }
        for rawPair in cookieHeader.split(separator: ";") {
            let trimmed = rawPair.trimmingCharacters(in: .whitespaces)
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            if key == name {
                let value = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private static func extractQueryToken(from components: URLComponents?) -> (present: Bool, value: String?) {
        guard let items = components?.queryItems else {
            return (false, nil)
        }
        for item in items where item.name == "t" {
            let trimmed = item.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, trimmed?.isEmpty == false ? trimmed : nil)
        }
        return (false, nil)
    }

    private static func isSameOriginIfPresent(headers: [String: String]) -> Bool {
        guard let rawOrigin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawOrigin.isEmpty else {
            return true
        }
        guard let hostHeader = headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !hostHeader.isEmpty,
              let originURL = URL(string: rawOrigin),
              let scheme = originURL.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let originHost = originURL.host?.lowercased() else {
            return false
        }
        let originAuthority: String
        if let port = originURL.port {
            originAuthority = "\(originHost):\(port)"
        } else {
            originAuthority = originHost
        }
        return originAuthority == hostHeader
    }

    private static func routeRequest(
        _ request: ParsedHTTPRequest,
        expectedToken: String?,
        stateProvider: @escaping @Sendable () async -> SecondScreenStateSnapshot,
        actionHandler: @escaping @Sendable (SecondScreenAction, String?) async -> (ok: Bool, message: String)
    ) async -> (status: String, contentType: String, extraHeaders: [(String, String)], body: Data) {
        let components = URLComponents(string: "http://127.0.0.1\(request.target)")
        let path = components?.path ?? request.target

        if request.method == "OPTIONS" {
            return ("204 No Content", "text/plain; charset=utf-8", [], Data())
        }

        // Known protected routes always enforce active ephemeral token first.
        guard path == "/live" || path == "/api/state" || path == "/api/action" else {
            return ("404 Not Found", "application/json; charset=utf-8", [], encodeErrorJSON("not found"))
        }

        guard let activeToken = expectedToken, !activeToken.isEmpty else {
            return unauthorizedResponse(forHTML: path == "/live")
        }

        switch path {
        case "/live":
            guard request.method == "GET" else {
                return ("405 Method Not Allowed", "application/json; charset=utf-8", [], encodeErrorJSON("method not allowed"))
            }
            let queryToken = extractQueryToken(from: components)
            let authorized: Bool
            if queryToken.present {
                if let candidate = queryToken.value {
                    authorized = constantTimeEqual(candidate, activeToken)
                } else {
                    authorized = false
                }
            } else if let cookieToken = extractCookieToken(from: request.headers) {
                authorized = constantTimeEqual(cookieToken, activeToken)
            } else {
                authorized = false
            }

            guard authorized else {
                return unauthorizedResponse(forHTML: true)
            }

            let headers: [(String, String)] = [
                ("Set-Cookie", "\(cookieName)=\(activeToken); Path=/; HttpOnly; SameSite=Strict"),
                ("Content-Security-Policy", strictCSP),
                ("Referrer-Policy", "no-referrer")
            ]
            return ("200 OK", "text/html; charset=utf-8", headers, Data(livePageHTML.utf8))

        case "/api/state":
            guard request.method == "GET" else {
                return ("405 Method Not Allowed", "application/json; charset=utf-8", [], encodeErrorJSON("method not allowed"))
            }
            guard isAuthorizedAPIRequest(
                headers: request.headers,
                components: components,
                allowQueryToken: true,
                expectedToken: activeToken
            ) else {
                return unauthorizedResponse(forHTML: false)
            }

            let snapshot = await stateProvider()
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(snapshot)
                return ("200 OK", "application/json; charset=utf-8", [], data)
            } catch {
                return ("500 Internal Server Error", "application/json; charset=utf-8", [], encodeErrorJSON("state serialization failed"))
            }

        case "/api/action":
            guard request.method == "POST" else {
                return ("405 Method Not Allowed", "application/json; charset=utf-8", [], encodeErrorJSON("method not allowed"))
            }
            guard isAuthorizedAPIRequest(
                headers: request.headers,
                components: components,
                allowQueryToken: false,
                expectedToken: activeToken
            ) else {
                return unauthorizedResponse(forHTML: false)
            }
            guard isSameOriginIfPresent(headers: request.headers) else {
                return ("403 Forbidden", "application/json; charset=utf-8", [], encodeErrorJSON("forbidden origin"))
            }

            let payload: ActionRequestBody
            do {
                payload = try JSONDecoder().decode(ActionRequestBody.self, from: request.body)
            } catch {
                return ("400 Bad Request", "application/json; charset=utf-8", [], encodeErrorJSON("无效的请求体 JSON"))
            }

            guard let action = SecondScreenAction(rawValue: payload.action) else {
                return ("400 Bad Request", "application/json; charset=utf-8", [], encodeErrorJSON("不支持的操作类型"))
            }

            if action.requiresAIEgress {
                let snapshot = await stateProvider()
                if snapshot.aiEgressDisabled {
                    return ("403 Forbidden", "application/json; charset=utf-8", [], encodeErrorJSON(aiEgressDisabledMessage))
                }
            }

            let result = await actionHandler(action, payload.text)
            if result.ok {
                let data = (try? JSONEncoder().encode(ActionOKResponse(ok: true, message: result.message)))
                    ?? Data("{\"ok\":true,\"message\":\"\"}".utf8)
                return ("200 OK", "application/json; charset=utf-8", [], data)
            } else {
                let data = (try? JSONEncoder().encode(ActionErrorResponse(ok: false, error: result.message, message: result.message)))
                    ?? encodeErrorJSON(result.message)
                return ("400 Bad Request", "application/json; charset=utf-8", [], data)
            }

        default:
            return ("404 Not Found", "application/json; charset=utf-8", [], encodeErrorJSON("not found"))
        }
    }

    private static func isAuthorizedAPIRequest(
        headers: [String: String],
        components: URLComponents?,
        allowQueryToken: Bool,
        expectedToken: String
    ) -> Bool {
        if headers["authorization"] != nil {
            guard let bearer = extractBearerToken(from: headers) else {
                return false
            }
            return constantTimeEqual(bearer, expectedToken)
        }

        if allowQueryToken {
            let queryToken = extractQueryToken(from: components)
            if queryToken.present {
                guard let candidate = queryToken.value else {
                    return false
                }
                return constantTimeEqual(candidate, expectedToken)
            }
        }

        if let cookieToken = extractCookieToken(from: headers) {
            return constantTimeEqual(cookieToken, expectedToken)
        }

        return false
    }

    private static func unauthorizedResponse(
        forHTML: Bool
    ) -> (status: String, contentType: String, extraHeaders: [(String, String)], body: Data) {
        if forHTML {
            let headers: [(String, String)] = [
                ("Set-Cookie", "\(cookieName)=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict"),
                ("Content-Security-Policy", strictCSP),
                ("Referrer-Policy", "no-referrer")
            ]
            return ("401 Unauthorized", "text/html; charset=utf-8", headers, Data(unauthorizedPageHTML.utf8))
        }
        return (
            "401 Unauthorized",
            "application/json; charset=utf-8",
            [("WWW-Authenticate", "Bearer")],
            encodeErrorJSON("unauthorized")
        )
    }

    private static func encodeErrorJSON(_ message: String) -> Data {
        let payload = ActionErrorResponse(ok: false, error: message, message: nil)
        return (try? JSONEncoder().encode(payload)) ?? Data("{\"ok\":false,\"error\":\"internal error\"}".utf8)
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
        header += "X-Content-Type-Options: nosniff\r\n"
        header += "\r\n"

        var responseData = Data(header.utf8)
        responseData.append(body)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connections.unregister(connection)
            connection.cancel()
        })
    }

    // MARK: - Embedded Single-File Mobile Web UI (100% Offline, Zero Token Interpolation)

    private static let unauthorizedPageHTML: String = """
    <!doctype html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="theme-color" content="#0b0f17">
    <title>Meeting Copilot · 未授权</title>
    <style>
      body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;background:#0b0f17;color:#eef2f8;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC",sans-serif;}
      .box{max-width:360px;padding:22px 20px;border-radius:16px;background:rgba(22,29,43,.86);border:1px solid rgba(255,255,255,.1);text-align:center;}
      h1{margin:0 0 8px;font-size:18px;font-weight:600;}
      p{margin:0;font-size:14px;line-height:1.55;color:#9aa7bd;}
    </style>
    </head>
    <body>
      <div class="box">
        <h1>配对链接无效或已过期</h1>
        <p>请回到 Mac 端 Meeting Copilot 重新扫码或复制最新局域网副屏链接。</p>
      </div>
    </body>
    </html>
    """

    private static let livePageHTML: String = """
    <!doctype html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover">
    <meta name="theme-color" content="#0b0f17">
    <title>Meeting Copilot · 副屏参谋</title>
    <style>
      :root {
        --bg: #0b0f17;
        --glass: rgba(20, 27, 40, 0.82);
        --glass-strong: rgba(27, 36, 54, 0.92);
        --border: rgba(255, 255, 255, 0.09);
        --text: #f1f5fb;
        --muted: #93a3bd;
        --dim: #66758f;
        --green: #34d399;
        --amber: #f59e0b;
        --red: #fb7185;
        --blue: #60a5fa;
        --purple: #c084fc;
        --teal: #2dd4bf;
      }
      * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
      html, body {
        margin: 0; padding: 0;
        background: radial-gradient(circle at 20% 0%, rgba(59,130,246,0.14), transparent 45%),
                    radial-gradient(circle at 85% 15%, rgba(168,85,247,0.12), transparent 40%),
                    var(--bg);
        color: var(--text);
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", sans-serif;
        min-height: 100vh;
      }
      .app {
        max-width: 680px;
        margin: 0 auto;
        padding: calc(12px + env(safe-area-inset-top)) 14px calc(28px + env(safe-area-inset-bottom));
        display: flex;
        flex-direction: column;
        gap: 12px;
      }
      .glass {
        background: var(--glass);
        border: 1px solid var(--border);
        border-radius: 16px;
        backdrop-filter: blur(14px);
        -webkit-backdrop-filter: blur(14px);
      }
      .header { padding: 14px 15px; display: flex; flex-direction: column; gap: 10px; }
      .header-top { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
      .title-wrap { display: flex; align-items: center; gap: 8px; min-width: 0; flex: 1; }
      .live-dot {
        width: 9px; height: 9px; border-radius: 50%; flex-shrink: 0;
        background: var(--dim);
      }
      .live-dot.recording {
        background: var(--green);
        box-shadow: 0 0 0 0 rgba(52, 211, 153, 0.55);
        animation: pulse-live 1.8s infinite;
      }
      .live-dot.paused { background: var(--amber); }
      .live-dot.replay { background: var(--blue); }
      @keyframes pulse-live {
        0% { box-shadow: 0 0 0 0 rgba(52, 211, 153, 0.55); }
        70% { box-shadow: 0 0 0 7px rgba(52, 211, 153, 0); }
        100% { box-shadow: 0 0 0 0 rgba(52, 211, 153, 0); }
      }
      .title {
        font-size: 16px; font-weight: 650; letter-spacing: -0.01em;
        white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
      }
      .timer {
        font-variant-numeric: tabular-nums;
        font-size: 13px; font-weight: 600; color: var(--muted);
        padding: 3px 8px; border-radius: 999px;
        background: rgba(255,255,255,0.06); flex-shrink: 0;
      }
      .badges { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; }
      .badge {
        font-size: 11px; font-weight: 600; padding: 3px 9px; border-radius: 999px;
        background: rgba(96, 165, 250, 0.14); color: #bfdbfe;
        border: 1px solid rgba(96, 165, 250, 0.24);
      }
      .badge.secondary {
        background: rgba(255,255,255,0.06); color: var(--muted);
        border-color: rgba(255,255,255,0.08);
      }
      .badge.warn {
        background: rgba(245, 158, 11, 0.16); color: #fde68a;
        border-color: rgba(245, 158, 11, 0.34);
      }
      .talk-wrap {
        display: flex; flex-direction: column; gap: 6px;
        padding: 8px 10px; border-radius: 11px;
        background: rgba(11, 15, 23, 0.55);
        border: 1px solid rgba(255, 255, 255, 0.06);
        transition: border-color 0.25s ease;
      }
      .talk-wrap.nudge {
        border-color: rgba(245, 158, 11, 0.65);
        animation: pulse-nudge 1.9s ease-in-out infinite;
      }
      @keyframes pulse-nudge {
        0%, 100% { box-shadow: 0 0 0 0 rgba(245, 158, 11, 0.24); }
        50% { box-shadow: 0 0 0 5px rgba(245, 158, 11, 0.06); }
      }
      .talk-meta {
        display: flex; align-items: center; justify-content: space-between;
        font-size: 12px; color: var(--muted); font-variant-numeric: tabular-nums;
      }
      .talk-nudge-tag { color: #fbbf24; font-weight: 600; display: none; }
      .talk-wrap.nudge .talk-nudge-tag { display: inline; }
      .talk-bar {
        height: 6px; border-radius: 999px; overflow: hidden;
        background: rgba(255,255,255,0.09); display: flex;
      }
      .talk-me { background: linear-gradient(90deg, #3b82f6, #60a5fa); transition: width 0.35s ease; }
      .talk-remote { background: linear-gradient(90deg, #14b8a6, #34d399); transition: width 0.35s ease; }

      .banner {
        display: none; padding: 11px 13px; border-radius: 13px;
        font-size: 13px; line-height: 1.45;
      }
      .banner.visible { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
      .banner.error { background: rgba(251,113,133,0.16); border: 1px solid rgba(251,113,133,0.35); color: #fecdd3; }
      .banner.egress { background: rgba(245,158,11,0.14); border: 1px solid rgba(245,158,11,0.3); color: #fde68a; }

      .question-pill {
        display: none; padding: 12px 13px; border-radius: 14px;
        background: rgba(59, 130, 246, 0.14);
        border: 1px solid rgba(96, 165, 250, 0.38);
        gap: 10px; align-items: center; justify-content: space-between;
      }
      .question-pill.visible { display: flex; }
      .question-body { min-width: 0; flex: 1; }
      .question-label { font-size: 11px; font-weight: 700; color: #93c5fd; margin-bottom: 3px; }
      .question-text { font-size: 13.5px; line-height: 1.4; color: var(--text); word-break: break-word; }

      .btn {
        appearance: none; border: 1px solid var(--border); border-radius: 13px;
        background: var(--glass-strong); color: var(--text);
        font-family: inherit; font-weight: 600; cursor: pointer;
        display: inline-flex; align-items: center; justify-content: center; gap: 6px;
        transition: transform 0.08s ease, background 0.15s ease, opacity 0.15s ease;
        user-select: none; -webkit-user-select: none;
      }
      .btn:active:not(:disabled) { transform: scale(0.97); }
      .btn:disabled { opacity: 0.42; cursor: not-allowed; }
      .btn-tactical-grid {
        display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 9px;
      }
      .btn-tactical {
        min-height: 54px; padding: 12px 10px; font-size: 15px;
        background: linear-gradient(180deg, rgba(36, 48, 72, 0.92), rgba(22, 30, 46, 0.92));
      }
      .btn-tactical.primary {
        border-color: rgba(96, 165, 250, 0.42);
        background: linear-gradient(180deg, rgba(37, 99, 235, 0.34), rgba(29, 78, 216, 0.22));
      }
      .btn-mini {
        min-height: 36px; padding: 7px 11px; font-size: 13px; flex-shrink: 0;
        border-radius: 10px;
      }
      .btn-accent {
        border-color: rgba(192, 132, 252, 0.38);
        background: rgba(147, 51, 234, 0.24);
      }
      .btn-local {
        border-color: rgba(45, 212, 191, 0.35);
        background: rgba(20, 184, 166, 0.18);
      }

      .input-bar { padding: 11px; display: flex; flex-direction: column; gap: 8px; }
      .input-field {
        width: 100%; padding: 11px 12px; border-radius: 11px;
        border: 1px solid rgba(255,255,255,0.11);
        background: rgba(9, 13, 21, 0.72); color: var(--text);
        font-family: inherit; font-size: 15px; outline: none;
      }
      .input-field:focus { border-color: rgba(96, 165, 250, 0.55); }
      .input-actions { display: flex; gap: 8px; }
      .input-actions .btn { flex: 1; min-height: 42px; font-size: 13.5px; }
      .input-actions .btn.bookmark { flex: 0 0 auto; padding: 0 12px; }

      .anchors { display: none; flex-wrap: wrap; gap: 6px; }
      .anchors.visible { display: flex; }
      .anchor-chip {
        font-size: 12px; color: #cbd5e1; padding: 5px 10px; border-radius: 999px;
        background: rgba(20, 184, 166, 0.12); border: 1px solid rgba(45, 212, 191, 0.28);
        max-width: 100%; word-break: break-word;
      }

      .section-head {
        display: flex; align-items: center; justify-content: space-between;
        padding: 0 2px; font-size: 12px; font-weight: 650; color: var(--muted);
        letter-spacing: 0.02em;
      }
      .asking-pill {
        display: none; font-size: 11.5px; color: #93c5fd; font-weight: 600;
      }
      .asking-pill.visible { display: inline; }

      .cards { display: flex; flex-direction: column; gap: 10px; }
      .card {
        padding: 13px 14px; border-radius: 15px;
        background: var(--glass); border: 1px solid var(--border);
        border-left: 3.5px solid var(--teal);
        display: flex; flex-direction: column; gap: 6px;
      }
      .card.p0 { border-left-color: var(--red); background: rgba(45, 19, 28, 0.72); }
      .card.p1 { border-left-color: var(--amber); background: rgba(43, 31, 16, 0.72); }
      .card.concept { border-left-color: var(--blue); }
      .card.extension { border-left-color: var(--purple); }
      .card.caution { border-left-color: var(--amber); }
      .card.qa { border-left-color: var(--teal); }
      .card-top { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
      .card-tag {
        font-size: 11px; font-weight: 700; padding: 2px 7px; border-radius: 6px;
        background: rgba(255,255,255,0.08); color: var(--text); flex-shrink: 0;
      }
      .card.p0 .card-tag { background: rgba(251,113,133,0.22); color: #fda4af; }
      .card.p1 .card-tag, .card.caution .card-tag { background: rgba(245,158,11,0.22); color: #fcd34d; }
      .card.concept .card-tag { background: rgba(96,165,250,0.22); color: #93c5fd; }
      .card.extension .card-tag { background: rgba(192,132,252,0.22); color: #d8b4fe; }
      .card.qa .card-tag { background: rgba(45,212,191,0.2); color: #5eead4; }
      .card-time { font-size: 11px; color: var(--dim); font-variant-numeric: tabular-nums; }
      .card-title { font-size: 15px; font-weight: 650; line-height: 1.38; color: var(--text); word-break: break-word; }
      .card-body { font-size: 14px; line-height: 1.56; color: #d7e0ef; white-space: pre-wrap; word-break: break-word; }
      .empty-state {
        padding: 22px 14px; text-align: center; font-size: 13.5px; color: var(--dim);
      }

      details.transcript { overflow: hidden; }
      details.transcript summary {
        list-style: none; padding: 12px 14px; cursor: pointer;
        display: flex; align-items: center; justify-content: space-between;
        font-size: 13px; font-weight: 600; color: var(--muted);
      }
      details.transcript summary::-webkit-details-marker { display: none; }
      .transcript-list {
        border-top: 1px solid var(--border); padding: 10px 14px 12px;
        display: flex; flex-direction: column; gap: 9px;
      }
      .seg-row { display: flex; flex-direction: column; gap: 2px; }
      .seg-meta { font-size: 11px; color: var(--dim); display: flex; gap: 6px; font-variant-numeric: tabular-nums; }
      .seg-speaker { color: #93c5fd; font-weight: 600; }
      .seg-text { font-size: 13.5px; line-height: 1.48; color: #dbe3f0; word-break: break-word; }

      .toast {
        position: fixed; left: 50%; bottom: calc(18px + env(safe-area-inset-bottom));
        transform: translateX(-50%) translateY(18px);
        opacity: 0; pointer-events: none;
        padding: 10px 15px; border-radius: 999px; max-width: 90vw;
        background: rgba(15, 23, 42, 0.94); border: 1px solid rgba(255,255,255,0.14);
        color: var(--text); font-size: 13px; font-weight: 500;
        transition: opacity 0.2s ease, transform 0.2s ease;
        z-index: 99; text-align: center;
      }
      .toast.visible { opacity: 1; transform: translateX(-50%) translateY(0); }
      .toast.error { border-color: rgba(251, 113, 133, 0.5); color: #fecdd3; }
    </style>
    </head>
    <body>
      <main class="app">
        <section class="glass header">
          <div class="header-top">
            <div class="title-wrap">
              <span id="liveDot" class="live-dot" aria-hidden="true"></span>
              <div id="sessionTitle" class="title">Meeting Copilot 副屏参谋</div>
            </div>
            <div id="elapsedTime" class="timer">00:00</div>
          </div>
          <div class="badges">
            <span id="stanceBadge" class="badge">参谋立场</span>
            <span id="interventionBadge" class="badge secondary">介入模式</span>
            <span id="replayBadge" class="badge warn" style="display:none;">回放模拟</span>
          </div>
          <div id="talkWrap" class="talk-wrap">
            <div class="talk-meta">
              <span id="talkRatioText">我 0% | 对方 0%</span>
              <span class="talk-nudge-tag">发言偏长 · 建议留白</span>
            </div>
            <div class="talk-bar">
              <div id="talkMeBar" class="talk-me" style="width:0%"></div>
              <div id="talkRemoteBar" class="talk-remote" style="width:0%"></div>
            </div>
          </div>
        </section>

        <div id="authBanner" class="banner error" role="alert">
          <span id="authBannerText">连接已失效，请在 Mac 端重新扫码配对。</span>
        </div>

        <div id="egressBanner" class="banner egress" role="status">
          <span>本场已关闭 AI 外发：快捷 AI 参谋已禁用，仍可记录锚点与书签。</span>
        </div>

        <section id="questionPill" class="question-pill" aria-live="polite">
          <div class="question-body">
            <div class="question-label">检测到对方提问</div>
            <div id="questionText" class="question-text"></div>
          </div>
          <button id="btnQuestionReply" class="btn btn-mini primary" type="button">💬 怎么回</button>
        </section>

        <section class="btn-tactical-grid" aria-label="参谋快捷指令">
          <button class="btn btn-tactical primary" type="button" data-ai-action="what_to_say">💬 怎么回</button>
          <button class="btn btn-tactical" type="button" data-ai-action="sharp_follow_up">❓ 犀利追问</button>
          <button class="btn btn-tactical" type="button" data-ai-action="recap_2m">⏪ 近2分速览</button>
          <button class="btn btn-tactical" type="button" data-ai-action="better_solution">💡 找更优解</button>
        </section>

        <section class="glass input-bar">
          <input id="noteInput" class="input-field" type="text" maxlength="500" autocomplete="off" placeholder="输入零散想法、本场锚点或书签备注…">
          <div class="input-actions">
            <button id="btnExpandThought" class="btn btn-accent" type="button">✨ 扩写论点</button>
            <button id="btnAddAnchor" class="btn btn-local" type="button">📌 记锚点</button>
            <button id="btnAddBookmark" class="btn bookmark" type="button" title="记录书签">🔖</button>
          </div>
        </section>

        <section id="anchorsBox" class="anchors" aria-label="本场锚点"></section>

        <div class="section-head">
          <span>参谋提词与风险卡片</span>
          <span id="askingPill" class="asking-pill">参谋思考中…</span>
        </div>
        <section id="cardsList" class="cards">
          <div class="glass empty-state">等待参谋卡片或点击上方快捷指令…</div>
        </section>

        <details id="transcriptDetails" class="glass transcript">
          <summary>
            <span id="transcriptSummary">最近转写 (0)</span>
            <span>展开 / 收起</span>
          </summary>
          <div id="transcriptList" class="transcript-list">
            <div class="empty-state">暂无转写片段</div>
          </div>
        </details>
      </main>
      <div id="toast" class="toast" role="status" aria-live="polite"></div>

      <script>
      (function () {
        'use strict';

        // Strip one-time query token from address bar immediately once HttpOnly cookie is set.
        if (window.location.search) {
          try { window.history.replaceState(null, '', '/live'); } catch (_) {}
        }

        const els = {
          liveDot: document.getElementById('liveDot'),
          sessionTitle: document.getElementById('sessionTitle'),
          elapsedTime: document.getElementById('elapsedTime'),
          stanceBadge: document.getElementById('stanceBadge'),
          interventionBadge: document.getElementById('interventionBadge'),
          replayBadge: document.getElementById('replayBadge'),
          talkWrap: document.getElementById('talkWrap'),
          talkRatioText: document.getElementById('talkRatioText'),
          talkMeBar: document.getElementById('talkMeBar'),
          talkRemoteBar: document.getElementById('talkRemoteBar'),
          authBanner: document.getElementById('authBanner'),
          authBannerText: document.getElementById('authBannerText'),
          egressBanner: document.getElementById('egressBanner'),
          questionPill: document.getElementById('questionPill'),
          questionText: document.getElementById('questionText'),
          btnQuestionReply: document.getElementById('btnQuestionReply'),
          noteInput: document.getElementById('noteInput'),
          btnExpandThought: document.getElementById('btnExpandThought'),
          btnAddAnchor: document.getElementById('btnAddAnchor'),
          btnAddBookmark: document.getElementById('btnAddBookmark'),
          anchorsBox: document.getElementById('anchorsBox'),
          askingPill: document.getElementById('askingPill'),
          cardsList: document.getElementById('cardsList'),
          transcriptSummary: document.getElementById('transcriptSummary'),
          transcriptList: document.getElementById('transcriptList'),
          toast: document.getElementById('toast')
        };

        const aiButtons = Array.from(document.querySelectorAll('[data-ai-action]'));
        let pollTimer = null;
        let isFetching = false;
        let authExpired = false;
        let toastTimer = null;
        let lastSnapshot = null;

        function showToast(message, isError) {
          els.toast.textContent = message || (isError ? '操作失败' : '已执行');
          els.toast.classList.toggle('error', Boolean(isError));
          els.toast.classList.add('visible');
          if (toastTimer) clearTimeout(toastTimer);
          toastTimer = setTimeout(function () {
            els.toast.classList.remove('visible');
          }, 2600);
        }

        function formatCardTime(iso) {
          if (!iso) return '';
          const d = new Date(iso);
          if (Number.isNaN(d.getTime())) return String(iso);
          return d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false });
        }

        function cardStyle(card) {
          const pri = (card.priority || '').toLowerCase();
          const kind = (card.kind || '').toLowerCase();
          if (pri === 'p0') return { cls: 'p0', tag: 'P0 阻断' };
          if (pri === 'p1') return { cls: 'p1', tag: 'P1 提醒' };
          if (kind === 'concept') return { cls: 'concept', tag: '概念' };
          if (kind === 'extension') return { cls: 'extension', tag: '扩展' };
          if (kind === 'caution') return { cls: 'caution', tag: '风险' };
          return { cls: 'qa', tag: '参谋' };
        }

        function clearNode(node) {
          while (node.firstChild) node.removeChild(node.firstChild);
        }

        function renderState(s) {
          lastSnapshot = s;
          els.sessionTitle.textContent = s.sessionTitle || 'Meeting Copilot';
          els.elapsedTime.textContent = s.elapsedTime || '00:00';
          els.stanceBadge.textContent = s.stanceLabel || '默认立场';
          els.interventionBadge.textContent = s.interventionLabel || '克制默认';
          els.replayBadge.style.display = s.isReplaySimulating ? 'inline-flex' : 'none';

          els.liveDot.className = 'live-dot';
          if (s.isReplaySimulating) {
            els.liveDot.classList.add('replay');
          } else if (s.isRecording && s.isPaused) {
            els.liveDot.classList.add('paused');
          } else if (s.isRecording) {
            els.liveDot.classList.add('recording');
          }

          const mePct = Math.max(0, Math.min(100, Number(s.meTalkPercent) || 0));
          const remPct = Math.max(0, Math.min(100, Number(s.remoteTalkPercent) || 0));
          els.talkRatioText.textContent = '我 ' + mePct + '% | 对方 ' + remPct + '%';
          els.talkMeBar.style.width = mePct + '%';
          els.talkRemoteBar.style.width = remPct + '%';
          els.talkWrap.classList.toggle('nudge', Boolean(s.shouldNudgeMonologue));

          const egressBlocked = Boolean(s.aiEgressDisabled);
          const busy = Boolean(s.isRunningTacticalAsk);
          els.egressBanner.classList.toggle('visible', egressBlocked);
          els.askingPill.classList.toggle('visible', busy);

          const disableAI = egressBlocked || busy || authExpired;
          aiButtons.forEach(function (btn) { btn.disabled = disableAI; });
          els.btnQuestionReply.disabled = disableAI;
          els.btnExpandThought.disabled = disableAI;
          els.btnAddAnchor.disabled = authExpired;
          els.btnAddBookmark.disabled = authExpired;

          const pending = (s.pendingQuestion || '').trim();
          if (pending) {
            els.questionText.textContent = pending;
            els.questionPill.classList.add('visible');
          } else {
            els.questionText.textContent = '';
            els.questionPill.classList.remove('visible');
          }

          // Anchors
          clearNode(els.anchorsBox);
          const anchors = Array.isArray(s.steeringAnchors) ? s.steeringAnchors : [];
          if (anchors.length > 0) {
            anchors.forEach(function (item) {
              const chip = document.createElement('span');
              chip.className = 'anchor-chip';
              chip.textContent = '📌 ' + String(item);
              els.anchorsBox.appendChild(chip);
            });
            els.anchorsBox.classList.add('visible');
          } else {
            els.anchorsBox.classList.remove('visible');
          }

          // Cards
          clearNode(els.cardsList);
          const cards = Array.isArray(s.cards) ? s.cards.slice(0, 12) : [];
          if (cards.length === 0) {
            const empty = document.createElement('div');
            empty.className = 'glass empty-state';
            empty.textContent = '等待参谋卡片或点击上方快捷指令…';
            els.cardsList.appendChild(empty);
          } else {
            cards.forEach(function (c) {
              const st = cardStyle(c);
              const cardEl = document.createElement('article');
              cardEl.className = 'card ' + st.cls;

              const top = document.createElement('div');
              top.className = 'card-top';
              const tag = document.createElement('span');
              tag.className = 'card-tag';
              tag.textContent = st.tag;
              const time = document.createElement('span');
              time.className = 'card-time';
              time.textContent = formatCardTime(c.createdAtISO);
              top.appendChild(tag);
              top.appendChild(time);

              const title = document.createElement('div');
              title.className = 'card-title';
              title.textContent = c.title || '';

              const body = document.createElement('div');
              body.className = 'card-body';
              body.textContent = c.body || '';

              cardEl.appendChild(top);
              cardEl.appendChild(title);
              cardEl.appendChild(body);
              els.cardsList.appendChild(cardEl);
            });
          }

          // Recent transcript tail
          const segments = Array.isArray(s.recentSegments) ? s.recentSegments.slice(-8) : [];
          els.transcriptSummary.textContent = '最近转写 (' + segments.length + ')';
          clearNode(els.transcriptList);
          if (segments.length === 0) {
            const emptySeg = document.createElement('div');
            emptySeg.className = 'empty-state';
            emptySeg.textContent = '暂无转写片段';
            els.transcriptList.appendChild(emptySeg);
          } else {
            segments.forEach(function (seg) {
              const row = document.createElement('div');
              row.className = 'seg-row';
              const meta = document.createElement('div');
              meta.className = 'seg-meta';
              const sp = document.createElement('span');
              sp.className = 'seg-speaker';
              sp.textContent = seg.speakerLabel || '';
              const ts = document.createElement('span');
              ts.textContent = seg.timestampText || '';
              meta.appendChild(sp);
              meta.appendChild(ts);

              const text = document.createElement('div');
              text.className = 'seg-text';
              text.textContent = seg.text || '';

              row.appendChild(meta);
              row.appendChild(text);
              els.transcriptList.appendChild(row);
            });
          }
        }

        async function pollState() {
          if (document.hidden || isFetching || authExpired) return;
          isFetching = true;
          try {
            const res = await fetch('/api/state', {
              method: 'GET',
              credentials: 'same-origin',
              cache: 'no-store'
            });
            if (res.status === 401) {
              authExpired = true;
              els.authBannerText.textContent = '配对已过期或服务已停止，请在 Mac 端重新扫码。';
              els.authBanner.classList.add('visible');
              stopPolling();
              if (lastSnapshot) renderState(lastSnapshot);
              return;
            }
            if (!res.ok) {
              throw new Error('HTTP ' + res.status);
            }
            const snapshot = await res.json();
            els.authBanner.classList.remove('visible');
            renderState(snapshot);
          } catch (_) {
            els.authBannerText.textContent = '与 Mac 端连接中断，正在重试…';
            els.authBanner.classList.add('visible');
          } finally {
            isFetching = false;
          }
        }

        async function triggerAction(action, text) {
          if (authExpired) return;
          const payload = { action: action };
          if (typeof text === 'string' && text.length > 0) {
            payload.text = text;
          }
          try {
            const res = await fetch('/api/action', {
              method: 'POST',
              credentials: 'same-origin',
              cache: 'no-store',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify(payload)
            });
            if (res.status === 401) {
              authExpired = true;
              els.authBannerText.textContent = '配对已过期，请在 Mac 端重新扫码。';
              els.authBanner.classList.add('visible');
              stopPolling();
              showToast('配对已过期', true);
              return;
            }
            let body = null;
            try { body = await res.json(); } catch (_) {}
            if (!res.ok || (body && body.ok === false)) {
              showToast((body && (body.error || body.message)) || ('请求失败 (' + res.status + ')'), true);
            } else {
              showToast((body && body.message) || '已发送至 Mac 端', false);
            }
            pollState();
          } catch (_) {
            showToast('网络异常，发送失败', true);
          }
        }

        aiButtons.forEach(function (btn) {
          btn.addEventListener('click', function () {
            const action = btn.getAttribute('data-ai-action');
            if (action) triggerAction(action, null);
          });
        });

        els.btnQuestionReply.addEventListener('click', function () {
          triggerAction('what_to_say', null);
        });

        els.btnExpandThought.addEventListener('click', function () {
          const val = els.noteInput.value.trim();
          if (!val) { showToast('请先输入想扩写的论点', true); return; }
          els.noteInput.value = '';
          triggerAction('expand_thought', val);
        });

        els.btnAddAnchor.addEventListener('click', function () {
          const val = els.noteInput.value.trim();
          if (!val) { showToast('请先输入锚点内容', true); return; }
          els.noteInput.value = '';
          triggerAction('add_anchor', val);
        });

        els.btnAddBookmark.addEventListener('click', function () {
          const val = els.noteInput.value.trim();
          els.noteInput.value = '';
          triggerAction('add_bookmark', val || null);
        });

        function startPolling() {
          if (pollTimer || authExpired) return;
          pollState();
          pollTimer = setInterval(pollState, 1500);
        }

        function stopPolling() {
          if (pollTimer) {
            clearInterval(pollTimer);
            pollTimer = null;
          }
        }

        document.addEventListener('visibilitychange', function () {
          if (document.hidden) {
            stopPolling();
          } else {
            startPolling();
          }
        });

        startPolling();
      })();
      </script>
    </body>
    </html>
    """
}
