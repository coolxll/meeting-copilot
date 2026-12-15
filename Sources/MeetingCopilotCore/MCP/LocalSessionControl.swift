import Foundation

// MARK: - Control Errors

public enum LocalSessionControlError: Error, LocalizedError, Sendable, Equatable {
    case controlDisabled
    case invalidInput(String)
    case conflict(String)
    case noActiveSession(String)
    case unauthorized(String)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .controlDisabled:
            return "本机 Agent 控制未开启。请在 Meeting Copilot 设置 → 「工作区与 Agent」中开启「允许本机已鉴权 CLI / MCP 启动新会议与推卡」。"
        case .invalidInput(let message):
            return message
        case .conflict(let message):
            return message
        case .noActiveSession(let message):
            return message
        case .unauthorized(let message):
            return message
        case .operationFailed(let message):
            return message
        }
    }

    public var httpStatusString: String {
        switch self {
        case .controlDisabled:
            return "403 Forbidden"
        case .invalidInput:
            return "400 Bad Request"
        case .conflict, .noActiveSession:
            return "409 Conflict"
        case .unauthorized:
            return "401 Unauthorized"
        case .operationFailed:
            return "500 Internal Server Error"
        }
    }
}

// MARK: - Request & Response DTOs

public struct StartMeetingRequest: Codable, Sendable, Equatable {
    public var title: String?
    public var mode: RecordingMode?
    public var scenario: ScenarioProfile?
    public var boundDirs: [String]?
    public var steeringAnchors: [String]?
    public var pauseBuiltinSidebar: Bool?
    public var aiEgressDisabled: Bool?
    public var background: Bool?
    public var clientName: String?

    public init(
        title: String? = nil,
        mode: RecordingMode? = nil,
        scenario: ScenarioProfile? = nil,
        boundDirs: [String]? = nil,
        steeringAnchors: [String]? = nil,
        pauseBuiltinSidebar: Bool? = nil,
        aiEgressDisabled: Bool? = nil,
        background: Bool? = nil,
        clientName: String? = nil
    ) {
        self.title = title
        self.mode = mode
        self.scenario = scenario
        self.boundDirs = boundDirs
        self.steeringAnchors = steeringAnchors
        self.pauseBuiltinSidebar = pauseBuiltinSidebar
        self.aiEgressDisabled = aiEgressDisabled
        self.background = background
        self.clientName = clientName
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case mode
        case scenario
        case boundDirs
        case bound_dirs
        case steeringAnchors
        case steering_anchors
        case pauseBuiltinSidebar
        case pause_builtin_sidebar
        case aiEgressDisabled
        case ai_egress_disabled
        case background
        case clientName
        case client_name
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)

        if let rawMode = try container.decodeIfPresent(String.self, forKey: .mode) {
            let trimmed = rawMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty {
                self.mode = nil
            } else if let parsed = LocalSessionControlSanitizer.parseRecordingMode(trimmed) {
                self.mode = parsed
            } else {
                throw LocalSessionControlError.invalidInput("无效的录制模式 '\(rawMode)'，仅支持 dual 或 mic_only (mic)")
            }
        } else {
            self.mode = nil
        }

        if let rawScenario = try container.decodeIfPresent(String.self, forKey: .scenario) {
            let trimmed = rawScenario.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty {
                self.scenario = nil
            } else if let parsed = ScenarioProfile(rawValue: trimmed) {
                self.scenario = parsed
            } else {
                let allowed = ScenarioProfile.allCases.map(\.rawValue).joined(separator: ", ")
                throw LocalSessionControlError.invalidInput("无效的会议场景 '\(rawScenario)'，可选值：\(allowed)")
            }
        } else {
            self.scenario = nil
        }

        self.boundDirs = try container.decodeIfPresent([String].self, forKey: .boundDirs)
            ?? container.decodeIfPresent([String].self, forKey: .bound_dirs)
        self.steeringAnchors = try container.decodeIfPresent([String].self, forKey: .steeringAnchors)
            ?? container.decodeIfPresent([String].self, forKey: .steering_anchors)
        self.pauseBuiltinSidebar = try container.decodeIfPresent(Bool.self, forKey: .pauseBuiltinSidebar)
            ?? container.decodeIfPresent(Bool.self, forKey: .pause_builtin_sidebar)
        self.aiEgressDisabled = try container.decodeIfPresent(Bool.self, forKey: .aiEgressDisabled)
            ?? container.decodeIfPresent(Bool.self, forKey: .ai_egress_disabled)
        self.background = try container.decodeIfPresent(Bool.self, forKey: .background)
        self.clientName = try container.decodeIfPresent(String.self, forKey: .clientName)
            ?? container.decodeIfPresent(String.self, forKey: .client_name)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(mode, forKey: .mode)
        try container.encodeIfPresent(scenario, forKey: .scenario)
        try container.encodeIfPresent(boundDirs, forKey: .boundDirs)
        try container.encodeIfPresent(steeringAnchors, forKey: .steeringAnchors)
        try container.encodeIfPresent(pauseBuiltinSidebar, forKey: .pauseBuiltinSidebar)
        try container.encodeIfPresent(aiEgressDisabled, forKey: .aiEgressDisabled)
        try container.encodeIfPresent(background, forKey: .background)
        try container.encodeIfPresent(clientName, forKey: .clientName)
    }
}

public struct StartMeetingResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let sessionId: String
    public let title: String
    public let status: String
    public let recordingMode: String
    public let scenario: String
    public let sidebarPaused: Bool
    public let aiEgressDisabled: Bool
    public let transcriptMarkdownPath: String
    public let boundDirs: [String]
    public let alreadyRecording: Bool
    public var launchedApp: Bool?

    public init(
        ok: Bool,
        sessionId: String,
        title: String,
        status: String,
        recordingMode: String,
        scenario: String,
        sidebarPaused: Bool,
        aiEgressDisabled: Bool,
        transcriptMarkdownPath: String,
        boundDirs: [String],
        alreadyRecording: Bool,
        launchedApp: Bool? = nil
    ) {
        self.ok = ok
        self.sessionId = sessionId
        self.title = title
        self.status = status
        self.recordingMode = recordingMode
        self.scenario = scenario
        self.sidebarPaused = sidebarPaused
        self.aiEgressDisabled = aiEgressDisabled
        self.transcriptMarkdownPath = transcriptMarkdownPath
        self.boundDirs = boundDirs
        self.alreadyRecording = alreadyRecording
        self.launchedApp = launchedApp
    }

    public func withLaunchedApp(_ launched: Bool) -> StartMeetingResponse {
        var copy = self
        copy.launchedApp = launched
        return copy
    }
}

public struct StopMeetingResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let sessionId: String?
    public let status: String
    public let transcriptMarkdownPath: String?

    public init(
        ok: Bool,
        sessionId: String?,
        status: String,
        transcriptMarkdownPath: String?
    ) {
        self.ok = ok
        self.sessionId = sessionId
        self.status = status
        self.transcriptMarkdownPath = transcriptMarkdownPath
    }
}

public struct PushCardRequest: Codable, Sendable, Equatable {
    public var kind: InsightCard.Kind
    public var title: String
    public var body: String
    public var priority: InsightCard.Priority?
    public var externalUrl: String?
    public var source: String?
    public var flashNotch: Bool?

    public init(
        kind: InsightCard.Kind,
        title: String,
        body: String,
        priority: InsightCard.Priority? = nil,
        externalUrl: String? = nil,
        source: String? = nil,
        flashNotch: Bool? = nil
    ) {
        self.kind = kind
        self.title = title
        self.body = body
        self.priority = priority
        self.externalUrl = externalUrl
        self.source = source
        self.flashNotch = flashNotch
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case title
        case body
        case priority
        case externalUrl
        case external_url
        case source
        case flashNotch
        case flash_notch
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decode(InsightCard.Kind.self, forKey: .kind)
        self.title = try container.decode(String.self, forKey: .title)
        self.body = try container.decode(String.self, forKey: .body)
        if let rawPriority = try container.decodeIfPresent(String.self, forKey: .priority) {
            let trimmed = rawPriority.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty {
                self.priority = nil
            } else if let parsed = InsightCard.Priority(rawValue: trimmed) {
                self.priority = parsed
            } else {
                throw LocalSessionControlError.invalidInput("无效的卡片优先级 '\(rawPriority)'，仅支持 p0 或 p1")
            }
        } else {
            self.priority = nil
        }
        self.externalUrl = try container.decodeIfPresent(String.self, forKey: .externalUrl)
            ?? container.decodeIfPresent(String.self, forKey: .external_url)
        self.source = try container.decodeIfPresent(String.self, forKey: .source)
        self.flashNotch = try container.decodeIfPresent(Bool.self, forKey: .flashNotch)
            ?? container.decodeIfPresent(Bool.self, forKey: .flash_notch)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(title, forKey: .title)
        try container.encode(body, forKey: .body)
        try container.encodeIfPresent(priority, forKey: .priority)
        try container.encodeIfPresent(externalUrl, forKey: .externalUrl)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(flashNotch, forKey: .flashNotch)
    }
}

public struct PushCardResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let cardId: String
    public let sessionId: String

    public init(ok: Bool, cardId: String, sessionId: String) {
        self.ok = ok
        self.cardId = cardId
        self.sessionId = sessionId
    }
}

public struct RelabelSpeakersRequest: Codable, Sendable, Equatable {
    public var sessionId: String?
    public var operations: [SpeakerRelabelOperation]
    public var dryRun: Bool?
    public var allowEgressDisabled: Bool?

    public init(
        sessionId: String? = nil,
        operations: [SpeakerRelabelOperation],
        dryRun: Bool? = nil,
        allowEgressDisabled: Bool? = nil
    ) {
        self.sessionId = sessionId
        self.operations = operations
        self.dryRun = dryRun
        self.allowEgressDisabled = allowEgressDisabled
    }
}

// MARK: - Control Handler Protocol

public protocol LocalSessionControlHandling: Sendable {
    func startMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse
    func stopMeeting(clientName: String?) async throws -> StopMeetingResponse
    func pushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse
    func relabelSpeakers(_ request: RelabelSpeakersRequest, clientName: String?) async throws -> SpeakerRelabelResult
}

public extension LocalSessionControlHandling {
    func relabelSpeakers(_ request: RelabelSpeakersRequest, clientName: String?) async throws -> SpeakerRelabelResult {
        throw LocalSessionControlError.operationFailed("当前控制处理器不支持批量重标发言人")
    }
}

// MARK: - Input Sanitizer

public enum LocalSessionControlSanitizer {
    public static let maxTitleChars = 120
    public static let maxCardBodyChars = 4000
    public static let maxSourceChars = 48
    public static let maxClientNameChars = 48
    public static let maxAnchorChars = 200
    public static let maxAnchorsCount = 20
    public static let maxBoundDirsCount = 16
    public static let maxPathChars = 1024
    public static let maxURLChars = 2048
    public static let allowedURLSchemes: Set<String> = ["file", "https", "http", "obsidian"]

    public static func parseRecordingMode(_ raw: String) -> RecordingMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "dual":
            return .dual
        case "mic", "mic_only", "miconly":
            return .micOnly
        default:
            return nil
        }
    }

    public static func sanitizeSingleLine(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !CharacterSet.newlines.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > maxLength ? String(cleaned.prefix(maxLength)) : cleaned
    }

    public static func sanitizeMultiline(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.filter { scalar in
            if scalar == "\n" || scalar == "\t" { return true }
            if scalar == "\r" { return false }
            return !CharacterSet.controlCharacters.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > maxLength ? String(cleaned.prefix(maxLength)) : cleaned
    }

    public static func sanitizeExternalURL(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxURLChars {
            throw LocalSessionControlError.invalidInput("externalUrl 超过最大长度限制（\(maxURLChars) 字符）")
        }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) {
            throw LocalSessionControlError.invalidInput("externalUrl 包含非法控制字符")
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedURLSchemes.contains(scheme) else {
            throw LocalSessionControlError.invalidInput("无效的 externalUrl：仅允许 file://、https://、http://、obsidian:// 协议")
        }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else {
                throw LocalSessionControlError.invalidInput("无效的 externalUrl：http/https 链接必须包含有效主机名")
            }
        case "file":
            guard !url.path.isEmpty else {
                throw LocalSessionControlError.invalidInput("无效的 externalUrl：file:// 链接必须包含有效路径")
            }
        case "obsidian":
            let hasHost = !(url.host?.isEmpty ?? true)
            let hasPath = !url.path.isEmpty
            let hasQuery = !(url.query?.isEmpty ?? true)
            guard hasHost || hasPath || hasQuery else {
                throw LocalSessionControlError.invalidInput("无效的 externalUrl：obsidian:// 链接不能为空")
            }
        default:
            throw LocalSessionControlError.invalidInput("无效的 externalUrl：仅允许 file://、https://、http://、obsidian:// 协议")
        }
        return trimmed
    }

    public static func sanitize(_ request: StartMeetingRequest, fallbackClientName: String? = nil) -> StartMeetingRequest {
        let sanitizedDirs: [String]? = request.boundDirs.map { rawDirs in
            let cleaned = rawDirs
                .compactMap { sanitizeSingleLine($0, maxLength: maxPathChars) }
            return Array(SessionMetadata.normalizePathList(cleaned).prefix(maxBoundDirsCount))
        }

        let sanitizedAnchors: [String]? = request.steeringAnchors.map { rawAnchors in
            var seen: Set<String> = []
            var result: [String] = []
            for raw in rawAnchors {
                guard let cleaned = sanitizeSingleLine(raw, maxLength: maxAnchorChars) else { continue }
                if seen.insert(cleaned).inserted {
                    result.append(cleaned)
                    if result.count >= maxAnchorsCount { break }
                }
            }
            return result
        }

        return StartMeetingRequest(
            title: sanitizeSingleLine(request.title, maxLength: maxTitleChars),
            mode: request.mode,
            scenario: request.scenario,
            boundDirs: sanitizedDirs,
            steeringAnchors: sanitizedAnchors,
            pauseBuiltinSidebar: request.pauseBuiltinSidebar,
            aiEgressDisabled: request.aiEgressDisabled,
            background: request.background,
            clientName: sanitizeSingleLine(request.clientName ?? fallbackClientName, maxLength: maxClientNameChars)
        )
    }

    public static func sanitize(_ request: PushCardRequest, fallbackSource: String? = nil) throws -> PushCardRequest {
        guard let cleanTitle = sanitizeSingleLine(request.title, maxLength: maxTitleChars) else {
            throw LocalSessionControlError.invalidInput("卡片标题 title 不能为空")
        }
        guard let cleanBody = sanitizeMultiline(request.body, maxLength: maxCardBodyChars) else {
            throw LocalSessionControlError.invalidInput("卡片内容 body 不能为空")
        }
        let cleanURL = try sanitizeExternalURL(request.externalUrl)
        let cleanSource = sanitizeSingleLine(request.source ?? fallbackSource, maxLength: maxSourceChars) ?? "agent"
        return PushCardRequest(
            kind: request.kind,
            title: cleanTitle,
            body: cleanBody,
            priority: request.priority,
            externalUrl: cleanURL,
            source: cleanSource,
            flashNotch: request.flashNotch
        )
    }
}
