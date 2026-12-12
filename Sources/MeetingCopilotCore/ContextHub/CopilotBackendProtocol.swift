import Foundation

// MARK: - P1 Extension Seams (Companion Chrome Extension & Proactive Radar)

public enum CopilotProviderID: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case chatgptWeb = "chatgpt-web"
    case geminiWeb = "gemini-web"
    case deepseekWeb = "deepseek-web"
    case kimiWeb = "kimi-web"
    case openaiCompatible = "openai-compatible"
    case localCLI = "local_cli"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chatgptWeb: return "ChatGPT"
        case .geminiWeb: return "Gemini"
        case .deepseekWeb: return "DeepSeek"
        case .kimiWeb: return "Kimi"
        case .openaiCompatible: return "OpenAI API"
        case .localCLI: return "本地 CLI"
        }
    }

    public var isWebBridgeProvider: Bool {
        switch self {
        case .chatgptWeb, .geminiWeb, .deepseekWeb, .kimiWeb:
            return true
        case .openaiCompatible, .localCLI:
            return false
        }
    }

    public static var webBridgeProviders: [CopilotProviderID] {
        [.chatgptWeb, .geminiWeb, .deepseekWeb, .kimiWeb]
    }
}

public struct CopilotAttachment: Codable, Sendable, Equatable {
    public let name: String
    public let mimeType: String
    public let contentBase64: String

    public init(name: String, mimeType: String, contentBase64: String) {
        self.name = name
        self.mimeType = mimeType
        self.contentBase64 = contentBase64
    }

    public init(name: String, mimeType: String = "text/markdown", utf8Text: String) {
        self.name = name
        self.mimeType = mimeType
        self.contentBase64 = Data(utf8Text.utf8).base64EncodedString()
    }

    public var decodedUTF8Text: String? {
        guard let data = Data(base64Encoded: contentBase64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

public struct BridgeProviderStatus: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let loggedIn: Bool
    public let label: String

    public var providerID: CopilotProviderID? {
        CopilotProviderID(rawValue: id)
    }

    public init(id: String, loggedIn: Bool, label: String) {
        self.id = id
        self.loggedIn = loggedIn
        self.label = label
    }
}

public enum BridgeConnectionStatus: Sendable, Equatable {
    case disconnected
    case connected(extensionVersion: String, providers: [BridgeProviderStatus])

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var extensionVersion: String? {
        if case .connected(let version, _) = self { return version }
        return nil
    }

    public var providers: [BridgeProviderStatus] {
        if case .connected(_, let providers) = self { return providers }
        return []
    }

    public var loggedInProviders: [CopilotProviderID] {
        providers.filter(\.loggedIn).compactMap(\.providerID)
    }

    public func isProviderLoggedIn(_ provider: CopilotProviderID) -> Bool {
        providers.first(where: { $0.id == provider.rawValue })?.loggedIn ?? false
    }

    public var isQianwenRecordLoggedIn: Bool {
        providers.first(where: { $0.id == "qianwen-record" })?.loggedIn ?? false
    }
}

public struct CopilotThreadCursor: Codable, Sendable, Equatable {
    public let provider: CopilotProviderID
    public var conversationId: String?
    public var parentMessageId: String?
    public var responseId: String?
    public var choiceId: String?
    public var externalUrl: String?

    public init(
        provider: CopilotProviderID,
        conversationId: String? = nil,
        parentMessageId: String? = nil,
        responseId: String? = nil,
        choiceId: String? = nil,
        externalUrl: String? = nil
    ) {
        self.provider = provider
        self.conversationId = conversationId
        self.parentMessageId = parentMessageId
        self.responseId = responseId
        self.choiceId = choiceId
        self.externalUrl = externalUrl
    }
}

public enum CopilotStreamEvent: Sendable, Equatable {
    case started(provider: CopilotProviderID, externalUrl: String?)
    case snapshot(provider: CopilotProviderID, text: String)
    case delta(provider: CopilotProviderID, text: String)
    case completed(provider: CopilotProviderID, fullText: String, cursor: CopilotThreadCursor, externalUrl: String?)
    case failed(provider: CopilotProviderID, message: String)
}

public enum ProactiveRadarSignal: Sendable, Equatable {
    /// Quiet gate: routine small talk or low-value updates remain completely silent.
    case noOp
    /// High-signal intervention point surfaced gently on the collapsed notch Pill.
    case insight(title: String, bullets: [String], targetTimestampSec: Double, category: String)
}

public struct ProactiveRadarConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var intervalSeconds: TimeInterval
    public var minNewCharacters: Int
    public var quietWhenRoutine: Bool
    public var scenario: ScenarioProfile
    public var maxCardsPerRound: Int

    private enum CodingKeys: String, CodingKey {
        case enabled
        case intervalSeconds
        case minNewCharacters
        case quietWhenRoutine
        case scenario
        case maxCardsPerRound
    }

    public init(
        enabled: Bool = false,
        intervalSeconds: TimeInterval = 150,
        minNewCharacters: Int = 180,
        quietWhenRoutine: Bool = true,
        scenario: ScenarioProfile = .techReview,
        maxCardsPerRound: Int = 1
    ) {
        self.enabled = enabled
        self.intervalSeconds = intervalSeconds
        self.minNewCharacters = minNewCharacters
        self.quietWhenRoutine = quietWhenRoutine
        self.scenario = scenario
        self.maxCardsPerRound = max(1, min(3, maxCardsPerRound))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProactiveRadarConfig()
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        self.intervalSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .intervalSeconds) ?? defaults.intervalSeconds
        self.minNewCharacters = try container.decodeIfPresent(Int.self, forKey: .minNewCharacters) ?? defaults.minNewCharacters
        self.quietWhenRoutine = try container.decodeIfPresent(Bool.self, forKey: .quietWhenRoutine) ?? defaults.quietWhenRoutine
        self.scenario = try container.decodeIfPresent(ScenarioProfile.self, forKey: .scenario) ?? defaults.scenario
        let decodedMaxCards = try container.decodeIfPresent(Int.self, forKey: .maxCardsPerRound) ?? defaults.maxCardsPerRound
        self.maxCardsPerRound = max(1, min(3, decodedMaxCards))
    }
}

public enum SidebarInsightLane: String, Codable, Sendable, Equatable {
    case fast = "fast"
    case slow = "slow"
}

/// API-only backend protocol for real-time sidebar insight extraction (fast/slow lanes).
/// Enforces at compile time that the Chrome Companion Bridge can NEVER run proactive sidebar analysis.
public protocol SidebarInsightBackend: Sendable {
    func evaluateInsights(
        lane: SidebarInsightLane,
        prompt: String,
        systemPrompt: String?,
        modelOverride: String?,
        sessionId: String?
    ) async throws -> String
}

public protocol CopilotBackend: Sendable {
    func sendDelta(
        sessionId: String,
        threadCursor: CopilotThreadCursor?,
        prompt: String,
        providers: [CopilotProviderID]
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error>

    func sendRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment?
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error>

    func cancelRequest(_ requestId: String) async
}

public extension CopilotBackend {
    func sendDelta(
        sessionId: String,
        threadCursor: CopilotThreadCursor?,
        prompt: String,
        providers: [CopilotProviderID]
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        var cursors: [CopilotProviderID: CopilotThreadCursor] = [:]
        if let threadCursor {
            cursors[threadCursor.provider] = threadCursor
        }
        return sendRequest(
            requestId: "req_\(UUID().uuidString.prefix(8))",
            providers: providers,
            prompt: prompt,
            cursors: cursors,
            attachment: nil
        )
    }

    func cancelRequest(_ requestId: String) async {}
}
