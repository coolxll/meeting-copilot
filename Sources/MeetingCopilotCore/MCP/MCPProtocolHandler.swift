import Foundation

// MARK: - Sendable JSON Value

public enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(exactly: d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let obj) = self { return obj }
        return nil
    }
}

// MARK: - JSON-RPC 2.0 Envelope

public struct JSONRPCRequest: Codable, Sendable {
    public let jsonrpc: String?
    public let hasId: Bool
    public let id: JSONValue?
    public let method: String
    public let params: JSONValue?

    private enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case method
        case params
    }

    public init(
        jsonrpc: String? = "2.0",
        id: JSONValue? = nil,
        hasId: Bool? = nil,
        method: String,
        params: JSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.hasId = hasId ?? (id != nil)
        self.method = method
        self.params = params
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jsonrpc = try container.decodeIfPresent(String.self, forKey: .jsonrpc)
        self.method = try container.decode(String.self, forKey: .method)
        self.params = try container.decodeIfPresent(JSONValue.self, forKey: .params)
        if container.contains(.id) {
            self.hasId = true
            if try container.decodeNil(forKey: .id) {
                self.id = .null
            } else {
                self.id = try container.decode(JSONValue.self, forKey: .id)
            }
        } else {
            self.hasId = false
            self.id = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(jsonrpc, forKey: .jsonrpc)
        if hasId {
            try container.encode(id ?? .null, forKey: .id)
        }
        try container.encode(method, forKey: .method)
        try container.encodeIfPresent(params, forKey: .params)
    }
}

public struct JSONRPCErrorObject: Codable, Sendable, Equatable {
    public let code: Int
    public let message: String
}

public struct JSONRPCResponse: Codable, Sendable {
    public let jsonrpc: String
    public let id: JSONValue?
    public let result: JSONValue?
    public let error: JSONRPCErrorObject?

    private enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case result
        case error
    }

    public init(jsonrpc: String, id: JSONValue?, result: JSONValue?, error: JSONRPCErrorObject?) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.result = result
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jsonrpc = try container.decode(String.self, forKey: .jsonrpc)
        if container.contains(.id) {
            if try container.decodeNil(forKey: .id) {
                self.id = .null
            } else {
                self.id = try container.decode(JSONValue.self, forKey: .id)
            }
        } else {
            self.id = nil
        }
        self.result = try container.decodeIfPresent(JSONValue.self, forKey: .result)
        self.error = try container.decodeIfPresent(JSONRPCErrorObject.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(id ?? .null, forKey: .id)
        try container.encodeIfPresent(result, forKey: .result)
        try container.encodeIfPresent(error, forKey: .error)
    }

    public static func success(id: JSONValue?, result: JSONValue) -> JSONRPCResponse {
        JSONRPCResponse(jsonrpc: "2.0", id: id ?? .null, result: result, error: nil)
    }

    public static func failure(id: JSONValue?, code: Int, message: String) -> JSONRPCResponse {
        JSONRPCResponse(jsonrpc: "2.0", id: id ?? .null, result: nil, error: JSONRPCErrorObject(code: code, message: message))
    }
}

// MARK: - Strictly Read-Only MCP Protocol Handler

public enum MCPProtocolError: Error, LocalizedError, Sendable, Equatable {
    case egressDisabled(sessionId: String)

    public var errorDescription: String? {
        switch self {
        case .egressDisabled:
            return MCPProtocolHandler.egressDisabledRefusalMessage
        }
    }
}

public actor MCPProtocolHandler {
    public static let serverName = "meeting-copilot"
    public static let serverVersion = "0.1.0"
    public static let supportedProtocolVersions: Set<String> = ["2024-11-05", "2025-03-26"]
    public static let egressDisabledRefusalMessage = "该场会议已关闭 AI 外发（ai_egress_disabled = true），已拒绝本地 MCP 读取正文内容"

    nonisolated public let storeBaseDirectory: URL
    private let store: SessionStore
    private let cardStore: CardStore
    private let auditStore: MCPAccessAuditStore?
    private let defaultClientName: String?
    private var controlHandler: (any LocalSessionControlHandling)?
    private var controlEnabledProvider: (@Sendable () async -> Bool)?
    private var initializedClientName: String?
    private var clientNameBySessionId: [String: String] = [:]
    nonisolated public let transportName: String
    nonisolated public let allowEgressDisabledReads: Bool

    public init(
        store: SessionStore,
        allowEgressDisabledReads: Bool = false,
        auditStore: MCPAccessAuditStore? = nil,
        transportName: String = "stdio",
        defaultClientName: String? = nil,
        controlHandler: (any LocalSessionControlHandling)? = nil,
        controlEnabledProvider: (@Sendable () async -> Bool)? = nil
    ) {
        self.store = store
        self.storeBaseDirectory = store.baseDirectory
        self.cardStore = CardStore(store: store)
        self.allowEgressDisabledReads = allowEgressDisabledReads
        self.auditStore = auditStore
        self.transportName = transportName
        self.defaultClientName = Self.normalizeClientLabel(defaultClientName)
        self.controlHandler = controlHandler
        self.controlEnabledProvider = controlEnabledProvider
    }

    public func configureSessionControl(
        handler: (any LocalSessionControlHandling)?,
        enabledProvider: (@Sendable () async -> Bool)? = nil
    ) {
        self.controlHandler = handler
        self.controlEnabledProvider = enabledProvider
    }

    private func isControlModeEnabled() async -> Bool {
        guard controlHandler != nil else { return false }
        if let provider = controlEnabledProvider {
            return await provider()
        }
        return true
    }

    /// Processes a single JSON-RPC 2.0 request. Returns `nil` for JSON-RPC notifications (no `id`).
    public func handleMessage(_ data: Data) async -> Data? {
        await handleMessage(
            data,
            transportOverride: nil,
            auditStoreOverride: nil,
            clientNameOverride: nil,
            mcpSessionId: nil
        )
    }

    internal func handleMessage(
        _ data: Data,
        transportOverride: String?,
        auditStoreOverride: MCPAccessAuditStore?,
        clientNameOverride: String? = nil,
        mcpSessionId: String? = nil
    ) async -> Data? {
        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: data)
        } catch {
            return encodeResponse(.failure(id: .null, code: -32700, message: "Parse error: \(error.localizedDescription)"))
        }

        // Per JSON-RPC 2.0, any message without an "id" member is a Notification and MUST NOT receive a response.
        if !request.hasId {
            return nil
        }

        let effectiveTransport = transportOverride ?? transportName
        let effectiveAuditStore = auditStore ?? auditStoreOverride
        let response = await dispatch(
            request,
            transport: effectiveTransport,
            auditStore: effectiveAuditStore,
            clientNameOverride: clientNameOverride,
            mcpSessionId: mcpSessionId
        )
        guard let response else { return nil }
        return encodeResponse(response)
    }

    /// Convenience HTTP helper for `GET /v1/transcript/live`.
    public func liveTranscriptSnapshotJSON(query: MCPTranscriptQuery) async throws -> Data {
        let payload = try await buildLiveTranscriptPayload(query: query)
        return try MeetingCoding.makeEncoder(prettyPrinted: false).encode(payload)
    }

    // MARK: - Method Dispatch

    private static func normalizeClientLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let str = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        guard !str.isEmpty else { return nil }
        return str.count > 48 ? String(str.prefix(48)) : str
    }

    private static func extractInitializeClientName(from params: JSONValue?) -> String? {
        guard let clientInfo = params?.objectValue?["clientInfo"]?.objectValue,
              let rawName = clientInfo["name"]?.stringValue,
              let name = normalizeClientLabel(rawName) else {
            return nil
        }
        if let rawVersion = clientInfo["version"]?.stringValue,
           let version = normalizeClientLabel(rawVersion) {
            return normalizeClientLabel("\(name)/\(version)")
        }
        return name
    }

    private func resolveAuditClientName(
        transport: String,
        clientNameOverride: String?,
        mcpSessionId: String?
    ) -> String? {
        if let sid = mcpSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sid.isEmpty,
           let sessionClient = clientNameBySessionId[sid] {
            return sessionClient
        }
        if transport == "stdio", let initializedClientName {
            return initializedClientName
        }
        if let override = Self.normalizeClientLabel(clientNameOverride) {
            return override
        }
        return initializedClientName ?? defaultClientName
    }

    private func dispatch(
        _ request: JSONRPCRequest,
        transport: String,
        auditStore: MCPAccessAuditStore?,
        clientNameOverride: String?,
        mcpSessionId: String?
    ) async -> JSONRPCResponse? {
        switch request.method {
        case "initialize":
            if let clientName = Self.extractInitializeClientName(from: request.params) {
                if let sid = mcpSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                    if clientNameBySessionId.count >= 32 {
                        clientNameBySessionId.removeAll(keepingCapacity: true)
                    }
                    clientNameBySessionId[sid] = clientName
                }
                initializedClientName = clientName
            }
            let requestedVersion = request.params?.objectValue?["protocolVersion"]?.stringValue
            let negotiated = (requestedVersion.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }) ?? "2024-11-05"
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string(Self.serverName),
                    "version": .string(Self.serverVersion)
                ])
            ])
            return .success(id: request.id, result: result)

        case "notifications/initialized":
            return nil

        case "ping":
            return .success(id: request.id, result: .object([:]))

        case "tools/list":
            let tools = await toolDefinitions()
            return .success(id: request.id, result: .object([
                "tools": .array(tools)
            ]))

        case "tools/call":
            let clientName = resolveAuditClientName(
                transport: transport,
                clientNameOverride: clientNameOverride,
                mcpSessionId: mcpSessionId
            )
            guard let params = request.params?.objectValue,
                  let toolName = params["name"]?.stringValue else {
                if let auditStore {
                    await auditStore.record(MCPAccessAuditEntry(
                        timestamp: Date(),
                        transport: transport,
                        toolName: "unknown",
                        status: "error",
                        resultCount: nil,
                        clientName: clientName
                    ))
                }
                return .failure(id: request.id, code: -32602, message: "Missing required tool 'name'")
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let outcome = await executeTool(name: toolName, arguments: args, clientName: clientName)
            if let auditStore {
                await auditStore.record(MCPAccessAuditEntry(
                    timestamp: Date(),
                    transport: transport,
                    toolName: toolName,
                    status: outcome.auditStatus,
                    resultCount: outcome.resultCount,
                    clientName: clientName,
                    sessionId: outcome.sessionId
                ))
            }
            return .success(id: request.id, result: outcome.response)

        default:
            if request.id == nil {
                return nil
            }
            return .failure(id: request.id, code: -32601, message: "Method not found: \(request.method)")
        }
    }

    // MARK: - Tool Schema Definitions (7 Read-Only Tools)

    private func toolDefinitions() async -> [JSONValue] {
        var tools: [JSONValue] = [
            .object([
                "name": .string("get_live_transcript"),
                "description": .string("Read-only: retrieve live or recent transcript segments and bookmarks from the active or specified Meeting Copilot session."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "session_id": .object(["type": .string("string"), "description": .string("Optional session ID. Defaults to the latest session.")]),
                        "last_minutes": .object(["type": .string("number"), "description": .string("Optional rolling window in minutes from the latest timestamp.")]),
                        "since_sequence": .object(["type": .string("integer"), "description": .string("Optional sequence cursor; returns only segments with sequence > since_sequence.")]),
                        "speaker": .object(["type": .string("string"), "enum": .array([.string("remote"), .string("me")]), "description": .string("Optional speaker track filter.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("get_bookmarks"),
                "description": .string("Read-only: retrieve user micro-bookmarks (⌥B anchors) for the latest or specified meeting session."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "session_id": .object(["type": .string("string"), "description": .string("Optional session ID. Defaults to the latest session.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("get_session_status"),
                "description": .string("Read-only: inspect current or latest session metadata, transcript counts, failed chunks, transcript.md path, bound_dirs, context_files, sidebar_paused, and ai_egress_disabled."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "session_id": .object(["type": .string("string"), "description": .string("Optional session ID. Defaults to the latest session.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("get_cards"),
                "description": .string("Read-only: retrieve sidebar insight and Q&A cards (concept, caution, extension, qa) with feedback patches merged; excludes downvoted cards by default."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "session_id": .object(["type": .string("string"), "description": .string("Optional session ID. Defaults to the latest session.")]),
                        "kind": .object(["type": .string("string"), "enum": .array([.string("concept"), .string("caution"), .string("extension"), .string("qa")]), "description": .string("Optional card kind filter.")]),
                        "since_cursor": .object(["type": .string("string"), "description": .string("Optional card ID cursor; returns cards appended after this card ID.")]),
                        "include_downvoted": .object(["type": .string("boolean"), "description": .string("Include cards marked feedback=down (default false).")]),
                        "limit": .object(["type": .string("integer"), "description": .string("Maximum number of cards to return (default 50).")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("get_handoff"),
                "description": .string("Read-only: retrieve the full Markdown content of an agent handoff packet stored under sessions/<id>/handoffs/."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "handoff_id": .object(["type": .string("string"), "description": .string("Exact handoff filename inside handoffs/ (e.g. 20261211-225000_agy.md).")]),
                        "session_id": .object(["type": .string("string"), "description": .string("Optional session ID. Defaults to the latest session.")])
                    ]),
                    "required": .array([.string("handoff_id")]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("search_transcripts"),
                "description": .string("Read-only: keyword search across meeting transcripts and micro-bookmarks with optional cross-day date range, scenario filtering, and pagination."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object(["type": .string("string"), "description": .string("Keyword or phrase to search for.")]),
                        "session_id": .object(["type": .string("string"), "description": .string("Optional session ID to scope the search.")]),
                        "from_date": .object(["type": .string("string"), "description": .string("Optional inclusive start date/time filter: YYYY-MM-DD (local start of day) or ISO-8601 timestamp.")]),
                        "to_date": .object(["type": .string("string"), "description": .string("Optional inclusive end date/time filter: YYYY-MM-DD (local end of day 23:59:59.999) or ISO-8601 timestamp.")]),
                        "scenario": .object([
                            "type": .string("string"),
                            "enum": .array(ScenarioProfile.allCases.map { .string($0.rawValue) }),
                            "description": .string("Optional meeting scenario filter.")
                        ]),
                        "offset": .object(["type": .string("integer"), "minimum": .int(0), "description": .string("Pagination offset >= 0 (default 0).")]),
                        "limit": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(100), "description": .string("Maximum number of matches to return (1-100, default 20).")])
                    ]),
                    "required": .array([.string("query")]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("list_sessions"),
                "description": .string("Read-only: list local Meeting Copilot sessions sorted newest-first with optional cross-day date range, scenario filtering, and pagination (metadata-only)."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "from_date": .object(["type": .string("string"), "description": .string("Optional inclusive start date/time filter: YYYY-MM-DD (local start of day) or ISO-8601 timestamp.")]),
                        "to_date": .object(["type": .string("string"), "description": .string("Optional inclusive end date/time filter: YYYY-MM-DD (local end of day 23:59:59.999) or ISO-8601 timestamp.")]),
                        "scenario": .object([
                            "type": .string("string"),
                            "enum": .array(ScenarioProfile.allCases.map { .string($0.rawValue) }),
                            "description": .string("Optional meeting scenario filter.")
                        ]),
                        "offset": .object(["type": .string("integer"), "minimum": .int(0), "description": .string("Pagination offset >= 0 (default 0).")]),
                        "limit": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(100), "description": .string("Maximum number of sessions to return (1-100, default 20).")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ])
        ]

        if await isControlModeEnabled() {
            tools.append(contentsOf: controlToolDefinitions())
        }
        return tools
    }

    private func controlToolDefinitions() -> [JSONValue] {
        [
            .object([
                "name": .string("start_meeting"),
                "description": .string("Control (opt-in): cold-start Meeting Copilot if needed and start a new recording session with optional session-scoped title, mode, scenario, bound_dirs, steering_anchors, pause_builtin_sidebar, ai_egress_disabled, and background flag."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "title": .object(["type": .string("string"), "description": .string("Optional meeting title (<= 120 chars).")]),
                        "mode": .object(["type": .string("string"), "enum": .array([.string("dual"), .string("mic_only"), .string("mic")]), "description": .string("Optional recording mode: dual or mic_only (mic).")]),
                        "scenario": .object(["type": .string("string"), "enum": .array(ScenarioProfile.allCases.map { .string($0.rawValue) }), "description": .string("Optional meeting scenario profile.")]),
                        "bound_dirs": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Optional session-scoped local workspace directories.")]),
                        "steering_anchors": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Optional session-scoped focus/steering anchors.")]),
                        "pause_builtin_sidebar": .object(["type": .string("boolean"), "description": .string("Pause built-in auto sidebar LLM calls for this session to avoid double spend.")]),
                        "ai_egress_disabled": .object(["type": .string("boolean"), "description": .string("Disable AI egress for this session.")]),
                        "background": .object(["type": .string("boolean"), "description": .string("Keep the main workbench window backgrounded when starting.")])
                    ]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("stop_meeting"),
                "description": .string("Control (opt-in): cleanly stop the active Meeting Copilot recording session."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false)
                ])
            ]),
            .object([
                "name": .string("push_card"),
                "description": .string("Control (opt-in): push a structured insight/caution/extension/qa card into the active Meeting Copilot sidebar and optionally flash the notch ticker."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "kind": .object(["type": .string("string"), "enum": .array([.string("concept"), .string("caution"), .string("extension"), .string("qa")]), "description": .string("Card kind.")]),
                        "title": .object(["type": .string("string"), "description": .string("Card title (<= 120 chars).")]),
                        "body": .object(["type": .string("string"), "description": .string("Card Markdown body (<= 4000 chars).")]),
                        "priority": .object(["type": .string("string"), "enum": .array([.string("p0"), .string("p1")]), "description": .string("Optional priority (p0 or p1). p0 flashes the notch ticker.")]),
                        "external_url": .object(["type": .string("string"), "description": .string("Optional clickable link (file://, https://, http://, obsidian:// only).")]),
                        "source": .object(["type": .string("string"), "description": .string("Optional card source label (e.g. agy, claude, codex).")]),
                        "flash_notch": .object(["type": .string("boolean"), "description": .string("Flash the collapsed notch ticker with this card title.")])
                    ]),
                    "required": .array([.string("kind"), .string("title"), .string("body")]),
                    "additionalProperties": .bool(false)
                ])
            ])
        ]
    }

    // MARK: - Tool Implementations

    private struct ToolExecutionOutcome {
        let response: JSONValue
        let auditStatus: String
        let resultCount: Int?
        let sessionId: String?

        init(response: JSONValue, auditStatus: String, resultCount: Int?, sessionId: String? = nil) {
            self.response = response
            self.auditStatus = auditStatus
            self.resultCount = resultCount
            self.sessionId = sessionId
        }
    }

    private struct SessionFilterParameters {
        let fromDate: Date?
        let toDate: Date?
        let scenario: ScenarioProfile?
        let offset: Int
        let limit: Int
    }

    private enum FilterParseError: Error, LocalizedError {
        case invalidArgument(String)

        var errorDescription: String? {
            switch self {
            case .invalidArgument(let message):
                return message
            }
        }
    }

    private func executeTool(name: String, arguments: [String: JSONValue], clientName: String?) async -> ToolExecutionOutcome {
        do {
            switch name {
            case "get_live_transcript":
                let speakerRaw = arguments["speaker"]?.stringValue
                let speaker: SpeakerTrack?
                if let speakerRaw {
                    guard let parsed = SpeakerTrack(rawValue: speakerRaw) else {
                        return ToolExecutionOutcome(
                            response: toolError("Invalid speaker '\(speakerRaw)'. Expected 'remote' or 'me'."),
                            auditStatus: "error",
                            resultCount: nil
                        )
                    }
                    speaker = parsed
                } else {
                    speaker = nil
                }

                let query = MCPTranscriptQuery(
                    sessionId: arguments["session_id"]?.stringValue,
                    lastMinutes: arguments["last_minutes"]?.doubleValue,
                    sinceSequence: arguments["since_sequence"]?.intValue,
                    speaker: speaker
                )
                let payload = try await buildLiveTranscriptPayload(query: query)
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(payload),
                    auditStatus: "ok",
                    resultCount: payload.segments.count
                )

            case "get_bookmarks":
                let session = try await resolveSession(sessionId: arguments["session_id"]?.stringValue)
                struct BookmarksPayload: Encodable {
                    let sessionId: String
                    let title: String
                    let bookmarks: [Bookmark]
                }
                guard let session else {
                    return ToolExecutionOutcome(
                        response: toolSuccessText("{\"sessionId\":null,\"bookmarks\":[]}"),
                        auditStatus: "ok",
                        resultCount: 0
                    )
                }
                if !allowEgressDisabledReads && session.metadata.aiEgressDisabled {
                    return ToolExecutionOutcome(
                        response: toolError(Self.egressDisabledRefusalMessage),
                        auditStatus: "blocked",
                        resultCount: nil
                    )
                }
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(BookmarksPayload(
                        sessionId: session.metadata.sessionId,
                        title: session.metadata.title,
                        bookmarks: session.bookmarks
                    )),
                    auditStatus: "ok",
                    resultCount: session.bookmarks.count
                )

            case "get_session_status":
                let session = try await resolveSession(sessionId: arguments["session_id"]?.stringValue)
                struct StatusPayload: Encodable {
                    let hasSession: Bool
                    let session: SessionMetadata?
                    let visibleSegmentCount: Int
                    let pendingSegmentCount: Int
                    let failedSegmentCount: Int
                    let echoSuppressedCount: Int
                    let bookmarkCount: Int
                    let latestSequence: Int
                    let transcriptMarkdownPath: String?
                    let bound_dirs: [String]
                    let context_files: [String]
                    let sidebar_paused: Bool
                    let ai_egress_disabled: Bool
                }
                guard let session else {
                    let loadedConfig = try? await store.loadConfig()
                    let configuredDirs = loadedConfig?.boundDirs ?? []
                    let configuredContextFiles = loadedConfig?.attachedContextFiles ?? []
                    return ToolExecutionOutcome(
                        response: try toolSuccessJSON(StatusPayload(
                            hasSession: false,
                            session: nil,
                            visibleSegmentCount: 0,
                            pendingSegmentCount: 0,
                            failedSegmentCount: 0,
                            echoSuppressedCount: 0,
                            bookmarkCount: 0,
                            latestSequence: 0,
                            transcriptMarkdownPath: nil,
                            bound_dirs: configuredDirs,
                            context_files: configuredContextFiles,
                            sidebar_paused: false,
                            ai_egress_disabled: false
                        )),
                        auditStatus: "ok",
                        resultCount: 0
                    )
                }
                let visible = session.segments.filter(\.isVisibleInTranscript).count
                let pending = session.segments.filter { $0.status == .pending || $0.status == .transcribing }.count
                let failed = session.segments.filter { $0.status == .failed }.count
                let suppressed = session.segments.filter(\.echoSuppressed).count
                let latestSeq = session.segments.map(\.sequence).max() ?? 0
                let mdPath = session.directoryURL.appendingPathComponent("transcript.md").path
                var exposedMeta = session.metadata
                if !allowEgressDisabledReads && exposedMeta.aiEgressDisabled {
                    exposedMeta.preMeetingContext = nil
                    exposedMeta.chapters = []
                }
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(StatusPayload(
                        hasSession: true,
                        session: exposedMeta,
                        visibleSegmentCount: visible,
                        pendingSegmentCount: pending,
                        failedSegmentCount: failed,
                        echoSuppressedCount: suppressed,
                        bookmarkCount: session.bookmarks.count,
                        latestSequence: latestSeq,
                        transcriptMarkdownPath: mdPath,
                        bound_dirs: session.metadata.boundDirs,
                        context_files: session.metadata.contextFiles,
                        sidebar_paused: session.metadata.sidebarPaused,
                        ai_egress_disabled: session.metadata.aiEgressDisabled
                    )),
                    auditStatus: "ok",
                    resultCount: 1
                )

            case "get_cards":
                let session = try await resolveSession(sessionId: arguments["session_id"]?.stringValue)
                struct CardsPayload: Encodable {
                    let sessionId: String?
                    let count: Int
                    let next_cursor: String?
                    let cards: [InsightCard]
                }
                guard let session else {
                    return ToolExecutionOutcome(
                        response: try toolSuccessJSON(CardsPayload(sessionId: nil, count: 0, next_cursor: nil, cards: [])),
                        auditStatus: "ok",
                        resultCount: 0
                    )
                }
                if !allowEgressDisabledReads && session.metadata.aiEgressDisabled {
                    return ToolExecutionOutcome(
                        response: toolError(Self.egressDisabledRefusalMessage),
                        auditStatus: "blocked",
                        resultCount: nil
                    )
                }

                let kind: InsightCard.Kind?
                if let kindRaw = arguments["kind"]?.stringValue {
                    guard let parsed = InsightCard.Kind(rawValue: kindRaw) else {
                        return ToolExecutionOutcome(
                            response: toolError("Invalid card kind '\(kindRaw)'. Expected one of: concept, caution, extension, qa."),
                            auditStatus: "error",
                            resultCount: nil
                        )
                    }
                    kind = parsed
                } else {
                    kind = nil
                }

                let sinceCursor = arguments["since_cursor"]?.stringValue
                let includeDownvoted: Bool
                if case .bool(let flag) = arguments["include_downvoted"] {
                    includeDownvoted = flag
                } else {
                    includeDownvoted = false
                }
                let limit = max(1, min(200, arguments["limit"]?.intValue ?? 50))
                let cards = try await cardStore.loadCards(
                    sessionId: session.metadata.sessionId,
                    kind: kind,
                    sinceCardId: sinceCursor,
                    includeDownvoted: includeDownvoted,
                    limit: limit
                )
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(CardsPayload(
                        sessionId: session.metadata.sessionId,
                        count: cards.count,
                        next_cursor: cards.last?.id,
                        cards: cards
                    )),
                    auditStatus: "ok",
                    resultCount: cards.count
                )

            case "get_handoff":
                guard let rawHandoffId = arguments["handoff_id"]?.stringValue else {
                    return ToolExecutionOutcome(
                        response: toolError("Missing required argument 'handoff_id'."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                guard Self.isValidHandoffFilename(rawHandoffId) else {
                    return ToolExecutionOutcome(
                        response: toolError("Invalid handoff_id '\(rawHandoffId)': path traversal and path separators are forbidden."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                guard let session = try await resolveSession(sessionId: arguments["session_id"]?.stringValue) else {
                    return ToolExecutionOutcome(
                        response: toolError("No meeting session found."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                if !allowEgressDisabledReads && session.metadata.aiEgressDisabled {
                    return ToolExecutionOutcome(
                        response: toolError(Self.egressDisabledRefusalMessage),
                        auditStatus: "blocked",
                        resultCount: nil
                    )
                }
                let handoffsDir = await store.handoffsDirectory(for: session.metadata.sessionId)
                let canonicalDir = AudioRetentionManager.canonicalFileURL(for: handoffsDir)
                let candidateURL = handoffsDir.appendingPathComponent(rawHandoffId)
                let canonicalCandidate = AudioRetentionManager.canonicalFileURL(for: candidateURL)
                guard canonicalCandidate.deletingLastPathComponent() == canonicalDir else {
                    return ToolExecutionOutcome(
                        response: toolError("Access denied: handoff_id escapes handoffs directory."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }

                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: canonicalCandidate.path, isDirectory: &isDir), !isDir.boolValue else {
                    return ToolExecutionOutcome(
                        response: toolError("Handoff file not found: \(rawHandoffId)"),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                let content = try String(contentsOf: canonicalCandidate, encoding: .utf8)
                struct HandoffPayload: Encodable {
                    let sessionId: String
                    let handoff_id: String
                    let path: String
                    let content: String
                }
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(HandoffPayload(
                        sessionId: session.metadata.sessionId,
                        handoff_id: rawHandoffId,
                        path: canonicalCandidate.path,
                        content: content
                    )),
                    auditStatus: "ok",
                    resultCount: 1
                )

            case "search_transcripts":
                guard let query = arguments["query"]?.stringValue,
                      !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return ToolExecutionOutcome(
                        response: toolError("Missing required non-empty argument 'query'."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                let filters = try Self.parseSessionFilterParameters(arguments: arguments)
                let rawSessionId = arguments["session_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sessionId = (rawSessionId?.isEmpty == false) ? rawSessionId : nil

                // Pre-filter session metadata BEFORE touching any transcript files.
                let candidateMetas: [SessionMetadata]
                if let sessionId {
                    let meta = try loadSessionMetadataFromDisk(sessionId: sessionId)
                    candidateMetas = Self.matchesSessionFilter(meta, filters: filters) ? [meta] : []
                } else {
                    let allMetas = try await store.listSessions(limit: 0)
                    let sortedMetas = Self.sortSessionsDeterministically(allMetas)
                    candidateMetas = sortedMetas.filter { Self.matchesSessionFilter($0, filters: filters) }
                }

                var filteredEgressCount = 0
                var allHits: [TranscriptSearchHit] = []
                for meta in candidateMetas {
                    if !allowEgressDisabledReads && meta.aiEgressDisabled {
                        filteredEgressCount += 1
                        continue
                    }
                    let sessionResult: TranscriptSearchResult
                    if sessionId != nil {
                        sessionResult = try await store.searchTranscriptsFiltered(
                            query: query,
                            sessionId: meta.sessionId,
                            limit: Int.max,
                            excludeEgressDisabled: !allowEgressDisabledReads
                        )
                    } else if let res = try? await store.searchTranscriptsFiltered(
                        query: query,
                        sessionId: meta.sessionId,
                        limit: Int.max,
                        excludeEgressDisabled: !allowEgressDisabledReads
                    ) {
                        sessionResult = res
                    } else {
                        continue
                    }
                    filteredEgressCount += sessionResult.filteredEgressDisabledSessions
                    allHits.append(contentsOf: sessionResult.hits)
                }

                let totalMatched = allHits.count
                let pageHits: [TranscriptSearchHit]
                if filters.offset < totalMatched {
                    let endIdx = min(totalMatched, filters.offset + filters.limit)
                    pageHits = Array(allHits[filters.offset..<endIdx])
                } else {
                    pageHits = []
                }
                let hasMore = (filters.offset + pageHits.count) < totalMatched

                struct SearchPayload: Encodable {
                    let query: String
                    let count: Int
                    let total_matched: Int
                    let offset: Int
                    let has_more: Bool
                    let filtered_egress_disabled_sessions: Int
                    let hits: [TranscriptSearchHit]
                }
                let auditStatus = (sessionId != nil && filteredEgressCount > 0 && pageHits.isEmpty) ? "blocked" : "ok"
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(SearchPayload(
                        query: query,
                        count: pageHits.count,
                        total_matched: totalMatched,
                        offset: filters.offset,
                        has_more: hasMore,
                        filtered_egress_disabled_sessions: filteredEgressCount,
                        hits: pageHits
                    )),
                    auditStatus: auditStatus,
                    resultCount: pageHits.count
                )

            case "list_sessions":
                let filters = try Self.parseSessionFilterParameters(arguments: arguments)
                let allSessions = try await store.listSessions(limit: 0)
                let matched = Self.sortSessionsDeterministically(allSessions)
                    .filter { Self.matchesSessionFilter($0, filters: filters) }
                let totalMatched = matched.count
                let pageSessions: [SessionMetadata]
                if filters.offset < totalMatched {
                    let endIdx = min(totalMatched, filters.offset + filters.limit)
                    pageSessions = Array(matched[filters.offset..<endIdx])
                } else {
                    pageSessions = []
                }
                let hasMore = (filters.offset + pageSessions.count) < totalMatched

                struct ListedSessionItem: Encodable {
                    let sessionId: String
                    let title: String
                    let scenario: ScenarioProfile
                    let audioMode: RecordingMode
                    let captureEngine: CaptureEngineKind
                    let asrProvider: String
                    let startedAt: Date
                    let endedAt: Date?
                    let status: SessionStatus
                    let audioRetentionDays: Int
                    let boundDirs: [String]
                    let contextFiles: [String]
                    let sidebarPaused: Bool
                    let aiEgressDisabled: Bool
                    let ai_egress_disabled: Bool
                }
                struct ListPayload: Encodable {
                    let total_matched: Int
                    let offset: Int
                    let has_more: Bool
                    let count: Int
                    let sessions: [ListedSessionItem]
                }
                let items = pageSessions.map { meta in
                    ListedSessionItem(
                        sessionId: meta.sessionId,
                        title: meta.title,
                        scenario: meta.scenario,
                        audioMode: meta.audioMode,
                        captureEngine: meta.captureEngine,
                        asrProvider: meta.asrProvider,
                        startedAt: meta.startedAt,
                        endedAt: meta.endedAt,
                        status: meta.status,
                        audioRetentionDays: meta.audioRetentionDays,
                        boundDirs: meta.boundDirs,
                        contextFiles: meta.contextFiles,
                        sidebarPaused: meta.sidebarPaused,
                        aiEgressDisabled: meta.aiEgressDisabled,
                        ai_egress_disabled: meta.aiEgressDisabled
                    )
                }
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(ListPayload(
                        total_matched: totalMatched,
                        offset: filters.offset,
                        has_more: hasMore,
                        count: items.count,
                        sessions: items
                    )),
                    auditStatus: "ok",
                    resultCount: items.count
                )

            case "start_meeting":
                guard let controlHandler, await isControlModeEnabled() else {
                    return ToolExecutionOutcome(
                        response: toolError(LocalSessionControlError.controlDisabled.localizedDescription),
                        auditStatus: "blocked",
                        resultCount: nil
                    )
                }
                let mode: RecordingMode?
                if let rawMode = arguments["mode"]?.stringValue {
                    guard let parsed = LocalSessionControlSanitizer.parseRecordingMode(rawMode) else {
                        return ToolExecutionOutcome(
                            response: toolError("Invalid mode '\(rawMode)'. Expected 'dual' or 'mic_only' (or 'mic')."),
                            auditStatus: "error",
                            resultCount: nil
                        )
                    }
                    mode = parsed
                } else {
                    mode = nil
                }
                let scenario: ScenarioProfile?
                if let rawScenario = arguments["scenario"]?.stringValue {
                    guard let parsed = ScenarioProfile(rawValue: rawScenario) else {
                        let allowed = ScenarioProfile.allCases.map(\.rawValue).joined(separator: ", ")
                        return ToolExecutionOutcome(
                            response: toolError("Invalid scenario '\(rawScenario)'. Expected one of: \(allowed)."),
                            auditStatus: "error",
                            resultCount: nil
                        )
                    }
                    scenario = parsed
                } else {
                    scenario = nil
                }
                let boundDirs = (arguments["bound_dirs"]?.arrayValue ?? arguments["boundDirs"]?.arrayValue)?.compactMap(\.stringValue)
                let steeringAnchors = (arguments["steering_anchors"]?.arrayValue ?? arguments["steeringAnchors"]?.arrayValue)?.compactMap(\.stringValue)
                let req = LocalSessionControlSanitizer.sanitize(
                    StartMeetingRequest(
                        title: arguments["title"]?.stringValue,
                        mode: mode,
                        scenario: scenario,
                        boundDirs: boundDirs,
                        steeringAnchors: steeringAnchors,
                        pauseBuiltinSidebar: arguments["pause_builtin_sidebar"]?.boolValue ?? arguments["pauseBuiltinSidebar"]?.boolValue,
                        aiEgressDisabled: arguments["ai_egress_disabled"]?.boolValue ?? arguments["aiEgressDisabled"]?.boolValue,
                        background: arguments["background"]?.boolValue,
                        clientName: clientName
                    ),
                    fallbackClientName: clientName
                )
                let resp = try await controlHandler.startMeeting(req)
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(resp),
                    auditStatus: "ok",
                    resultCount: 1,
                    sessionId: resp.sessionId
                )

            case "stop_meeting":
                guard let controlHandler, await isControlModeEnabled() else {
                    return ToolExecutionOutcome(
                        response: toolError(LocalSessionControlError.controlDisabled.localizedDescription),
                        auditStatus: "blocked",
                        resultCount: nil
                    )
                }
                let resp = try await controlHandler.stopMeeting(clientName: clientName)
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(resp),
                    auditStatus: "ok",
                    resultCount: resp.sessionId == nil ? 0 : 1,
                    sessionId: resp.sessionId
                )

            case "push_card":
                guard let controlHandler, await isControlModeEnabled() else {
                    return ToolExecutionOutcome(
                        response: toolError(LocalSessionControlError.controlDisabled.localizedDescription),
                        auditStatus: "blocked",
                        resultCount: nil
                    )
                }
                guard let kindRaw = arguments["kind"]?.stringValue,
                      let kind = InsightCard.Kind(rawValue: kindRaw) else {
                    return ToolExecutionOutcome(
                        response: toolError("Missing or invalid 'kind'. Expected one of: concept, caution, extension, qa."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                guard let title = arguments["title"]?.stringValue,
                      let body = arguments["body"]?.stringValue else {
                    return ToolExecutionOutcome(
                        response: toolError("Missing required arguments 'title' and 'body'."),
                        auditStatus: "error",
                        resultCount: nil
                    )
                }
                let priority: InsightCard.Priority?
                if let rawPriority = arguments["priority"]?.stringValue {
                    guard let parsed = InsightCard.Priority(rawValue: rawPriority.lowercased()) else {
                        return ToolExecutionOutcome(
                            response: toolError("Invalid priority '\(rawPriority)'. Expected 'p0' or 'p1'."),
                            auditStatus: "error",
                            resultCount: nil
                        )
                    }
                    priority = parsed
                } else {
                    priority = nil
                }
                let rawRequest = PushCardRequest(
                    kind: kind,
                    title: title,
                    body: body,
                    priority: priority,
                    externalUrl: arguments["external_url"]?.stringValue ?? arguments["externalUrl"]?.stringValue,
                    source: arguments["source"]?.stringValue,
                    flashNotch: arguments["flash_notch"]?.boolValue ?? arguments["flashNotch"]?.boolValue
                )
                let sanitized = try LocalSessionControlSanitizer.sanitize(rawRequest, fallbackSource: clientName)
                let resp = try await controlHandler.pushCard(sanitized, clientName: clientName)
                return ToolExecutionOutcome(
                    response: try toolSuccessJSON(resp),
                    auditStatus: "ok",
                    resultCount: 1,
                    sessionId: resp.sessionId
                )

            default:
                return ToolExecutionOutcome(
                    response: toolError("Unknown tool: \(name)"),
                    auditStatus: "error",
                    resultCount: nil
                )
            }
        } catch let err as MCPProtocolError {
            switch err {
            case .egressDisabled:
                return ToolExecutionOutcome(
                    response: toolError(err.localizedDescription),
                    auditStatus: "blocked",
                    resultCount: nil
                )
            }
        } catch let err as LocalSessionControlError {
            let status: String
            switch err {
            case .controlDisabled, .unauthorized:
                status = "blocked"
            default:
                status = "error"
            }
            return ToolExecutionOutcome(
                response: toolError(err.localizedDescription),
                auditStatus: status,
                resultCount: nil
            )
        } catch {
            return ToolExecutionOutcome(
                response: toolError(error.localizedDescription),
                auditStatus: "error",
                resultCount: nil
            )
        }
    }

    // MARK: - Live Transcript Filtering

    private struct LiveTranscriptPayload: Encodable {
        let sessionId: String?
        let title: String?
        let status: SessionStatus?
        let latestSequence: Int
        let segments: [TranscriptSegment]
        let bookmarks: [Bookmark]
        let formattedText: String
    }

    private func buildLiveTranscriptPayload(query: MCPTranscriptQuery) async throws -> LiveTranscriptPayload {
        guard let session = try await resolveSession(sessionId: query.sessionId) else {
            return LiveTranscriptPayload(
                sessionId: nil,
                title: nil,
                status: nil,
                latestSequence: 0,
                segments: [],
                bookmarks: [],
                formattedText: ""
            )
        }
        if !allowEgressDisabledReads && session.metadata.aiEgressDisabled {
            throw MCPProtocolError.egressDisabled(sessionId: session.metadata.sessionId)
        }

        var filteredSegments = session.segments.filter { seg in
            query.includeEchoSuppressed ? (seg.status == .done && !seg.text.isEmpty) : seg.isVisibleInTranscript
        }

        if let speaker = query.speaker {
            filteredSegments = filteredSegments.filter { $0.speaker == speaker }
        }

        if let sinceSeq = query.sinceSequence {
            filteredSegments = filteredSegments.filter { $0.sequence > sinceSeq }
        }

        var filteredBookmarks = session.bookmarks
        if let lastMinutes = query.lastMinutes, lastMinutes > 0 {
            let maxOffset = max(
                session.segments.map(\.endOffsetSec).max() ?? 0,
                session.bookmarks.map(\.offsetSec).max() ?? 0
            )
            let cutoff = max(0.0, maxOffset - lastMinutes * 60.0)
            filteredSegments = filteredSegments.filter { $0.endOffsetSec >= cutoff }
            filteredBookmarks = filteredBookmarks.filter { $0.offsetSec >= cutoff }
        }

        let formattedLines = filteredSegments.map { seg in
            let clock = MeetingCoding.formatClockTime(startedAt: session.metadata.startedAt, offsetSec: seg.startOffsetSec)
            return "[\(clock)] \(seg.effectiveSpeakerDisplayName): \(seg.effectiveText)"
        }

        return LiveTranscriptPayload(
            sessionId: session.metadata.sessionId,
            title: session.metadata.title,
            status: session.metadata.status,
            latestSequence: Self.contiguousFinalizedSequence(in: session.segments),
            segments: filteredSegments,
            bookmarks: filteredBookmarks,
            formattedText: formattedLines.joined(separator: "\n")
        )
    }

    private static func contiguousFinalizedSequence(in segments: [TranscriptSegment]) -> Int {
        let minIncomplete = segments
            .filter { $0.status == .pending || $0.status == .transcribing || $0.status == .failed }
            .map(\.sequence)
            .min()

        let finalized = segments.filter { $0.status == .done || $0.status == .skippedEmpty }
        if let minIncomplete {
            return finalized.filter { $0.sequence < minIncomplete }.map(\.sequence).max() ?? 0
        }
        return finalized.map(\.sequence).max() ?? 0
    }

    private func resolveSession(sessionId: String?) async throws -> LoadedSession? {
        if let sessionId, !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try await store.loadSession(sessionId: sessionId)
        }
        return try await store.loadLatestSession()
    }

    private func loadSessionMetadataFromDisk(sessionId: String) throws -> SessionMetadata {
        guard SessionStore.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let metaURL = store.sessionsDirectory
            .appendingPathComponent(sessionId, isDirectory: true)
            .appendingPathComponent("meta.json")
        let fm = FileManager()
        guard fm.fileExists(atPath: metaURL.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let data = try Data(contentsOf: metaURL)
        return try MeetingCoding.makeDecoder().decode(SessionMetadata.self, from: data)
    }

    private static func parseSessionFilterParameters(
        arguments: [String: JSONValue]
    ) throws -> SessionFilterParameters {
        let fromDate: Date?
        if let rawFrom = arguments["from_date"], rawFrom != .null {
            guard let fromStr = rawFrom.stringValue else {
                throw FilterParseError.invalidArgument("Invalid 'from_date': expected a YYYY-MM-DD or ISO-8601 date string.")
            }
            guard let parsed = parseDateBoundary(fromStr, isUpperBound: false) else {
                throw FilterParseError.invalidArgument("Invalid 'from_date' value '\(fromStr)': expected YYYY-MM-DD or ISO-8601 timestamp.")
            }
            fromDate = parsed
        } else {
            fromDate = nil
        }

        let toDate: Date?
        if let rawTo = arguments["to_date"], rawTo != .null {
            guard let toStr = rawTo.stringValue else {
                throw FilterParseError.invalidArgument("Invalid 'to_date': expected a YYYY-MM-DD or ISO-8601 date string.")
            }
            guard let parsed = parseDateBoundary(toStr, isUpperBound: true) else {
                throw FilterParseError.invalidArgument("Invalid 'to_date' value '\(toStr)': expected YYYY-MM-DD or ISO-8601 timestamp.")
            }
            toDate = parsed
        } else {
            toDate = nil
        }

        let scenario: ScenarioProfile?
        if let rawScenario = arguments["scenario"], rawScenario != .null {
            guard let scenarioStr = rawScenario.stringValue else {
                throw FilterParseError.invalidArgument("Invalid 'scenario': expected a string.")
            }
            let trimmed = scenarioStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                scenario = nil
            } else {
                guard let parsed = ScenarioProfile(rawValue: trimmed) else {
                    let allowed = ScenarioProfile.allCases.map(\.rawValue).joined(separator: ", ")
                    throw FilterParseError.invalidArgument("Invalid scenario '\(trimmed)'. Expected one of: \(allowed).")
                }
                scenario = parsed
            }
        } else {
            scenario = nil
        }

        let offset = max(0, arguments["offset"]?.intValue ?? 0)
        let limit = max(1, min(100, arguments["limit"]?.intValue ?? 20))
        return SessionFilterParameters(
            fromDate: fromDate,
            toDate: toDate,
            scenario: scenario,
            offset: offset,
            limit: limit
        )
    }

    private static func sortSessionsDeterministically(_ sessions: [SessionMetadata]) -> [SessionMetadata] {
        sessions.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt {
                return lhs.startedAt > rhs.startedAt
            }
            return lhs.sessionId > rhs.sessionId
        }
    }

    private static func matchesSessionFilter(
        _ meta: SessionMetadata,
        filters: SessionFilterParameters
    ) -> Bool {
        if let fromDate = filters.fromDate, meta.startedAt < fromDate {
            return false
        }
        if let toDate = filters.toDate, meta.startedAt > toDate {
            return false
        }
        if let scenario = filters.scenario, meta.scenario != scenario {
            return false
        }
        return true
    }

    /// Parses either a strict `YYYY-MM-DD` local calendar date (start-of-day 00:00:00.000 for lower bound,
    /// end-of-day 23:59:59.999 for upper bound) or an explicit RFC 3339 / ISO-8601 timestamp with timezone.
    internal static func parseDateBoundary(
        _ raw: String,
        isUpperBound: Bool,
        timeZone: TimeZone = .current
    ) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let bytes = Array(trimmed.utf8)
        if bytes.count == 10 && bytes[4] == 0x2D && bytes[7] == 0x2D {
            let digitIndices = [0, 1, 2, 3, 5, 6, 8, 9]
            guard digitIndices.allSatisfy({ bytes[$0] >= 0x30 && bytes[$0] <= 0x39 }) else {
                return nil
            }
            let yearStr = String(trimmed.prefix(4))
            let monthStr = String(trimmed.dropFirst(5).prefix(2))
            let dayStr = String(trimmed.dropFirst(8).prefix(2))
            guard let year = Int(yearStr),
                  let month = Int(monthStr),
                  let day = Int(dayStr),
                  (1...12).contains(month),
                  (1...31).contains(day) else {
                return nil
            }

            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone

            var components = DateComponents()
            components.calendar = calendar
            components.timeZone = timeZone
            components.year = year
            components.month = month
            components.day = day
            components.hour = 0
            components.minute = 0
            components.second = 0
            components.nanosecond = 0

            guard let startOfDay = calendar.date(from: components) else { return nil }
            let verified = calendar.dateComponents([.year, .month, .day], from: startOfDay)
            guard verified.year == year, verified.month == month, verified.day == day else {
                return nil
            }

            if isUpperBound {
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else {
                    return nil
                }
                return nextDay.addingTimeInterval(-0.001)
            }
            return startOfDay
        }

        guard trimmed.range(
            of: #"^\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:[Zz]|[+-]\d{2}:\d{2})$"#,
            options: .regularExpression
        ) != nil else {
            return nil
        }

        // Verify the YYYY-MM-DD calendar date prefix is valid (rejects e.g. 2026-02-30T10:00:00Z).
        let datePrefix = String(trimmed.prefix(10))
        guard parseDateBoundary(datePrefix, isUpperBound: false, timeZone: TimeZone(secondsFromGMT: 0) ?? timeZone) != nil else {
            return nil
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = trimmed.contains(".")
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter.date(from: trimmed)
    }

    internal static func isValidHandoffFilename(_ raw: String) -> Bool {
        guard !raw.isEmpty,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw != ".",
              raw != "..",
              !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains("..") else {
            return false
        }
        return !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    // MARK: - Encoding Helpers

    private func toolSuccessJSON<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(value)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        return toolSuccessText(text)
    }

    private func toolSuccessText(_ text: String) -> JSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text)
                ])
            ]),
            "isError": .bool(false)
        ])
    }

    private func toolError(_ message: String) -> JSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(message)
                ])
            ]),
            "isError": .bool(true)
        ])
    }

    private func encodeResponse(_ response: JSONRPCResponse) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(response)
    }
}
