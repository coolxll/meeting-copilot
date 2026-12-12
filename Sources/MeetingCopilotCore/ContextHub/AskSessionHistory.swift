import Foundation

/// Per-session multi-turn message history for API-backed "问 AI / 解释 / 找坑" Q&A mode.
/// Enforces both a rolling character budget and a maximum message cap, trimming oldest
/// `user` + `assistant` turn pairs cleanly so follow-up questions keep coherent history.
public struct AskSessionHistory: Sendable, Equatable {
    public static let defaultMaxTotalChars = 16_000
    public static let defaultMaxMessages = 20

    public let maxTotalChars: Int
    public let maxMessages: Int

    private var historiesBySession: [String: [OpenAIChatMessage]] = [:]

    public init(
        maxTotalChars: Int = AskSessionHistory.defaultMaxTotalChars,
        maxMessages: Int = AskSessionHistory.defaultMaxMessages
    ) {
        self.maxTotalChars = max(0, maxTotalChars)
        self.maxMessages = max(2, maxMessages)
    }

    public func messages(for sessionId: String) -> [OpenAIChatMessage] {
        historiesBySession[sessionId] ?? []
    }

    public func totalChars(for sessionId: String) -> Int {
        Self.characterCount(of: messages(for: sessionId))
    }

    /// Builds the full message array (`[system?] + history + [nextUserMessage]`) ready for `/chat/completions`.
    public func buildMessages(
        for sessionId: String,
        systemPrompt: String? = nil,
        nextUserMessage: String
    ) -> [OpenAIChatMessage] {
        var out: [OpenAIChatMessage] = []
        if let systemPrompt = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !systemPrompt.isEmpty {
            out.append(.system(systemPrompt))
        }
        out.append(contentsOf: messages(for: sessionId))
        out.append(.user(nextUserMessage))
        return out
    }

    /// Appends a completed `user` + `assistant` turn pair and trims oldest pairs to stay within budget.
    public mutating func appendTurn(sessionId: String, user: String, assistant: String) {
        var history = historiesBySession[sessionId] ?? []
        history.append(.user(user))
        history.append(.assistant(assistant))
        trim(&history)
        historiesBySession[sessionId] = history
    }

    public mutating func reset(sessionId: String) {
        historiesBySession.removeValue(forKey: sessionId)
    }

    public mutating func resetAll() {
        historiesBySession.removeAll()
    }

    // MARK: - Rolling Pairwise Trimming

    private func trim(_ messages: inout [OpenAIChatMessage]) {
        guard maxTotalChars > 0 else {
            messages.removeAll()
            return
        }

        // First drop oldest complete user+assistant turn pairs while more than one pair remains
        // and either message count or total character budget is exceeded.
        while messages.count > 2
            && (messages.count > maxMessages || Self.characterCount(of: messages) > maxTotalChars) {
            if messages[0].role == "user" && messages[1].role == "assistant" {
                messages.removeFirst(2)
            } else {
                messages.removeFirst()
            }
        }

        while messages.count > maxMessages {
            if messages.count >= 2 && messages[0].role == "user" && messages[1].role == "assistant" {
                messages.removeFirst(2)
            } else {
                messages.removeFirst()
            }
        }

        // If a single remaining pair still exceeds `maxTotalChars`, trim user content first,
        // then assistant content if needed, preserving valid role ordering and budget invariant.
        if Self.characterCount(of: messages) > maxTotalChars {
            if messages.count == 2 {
                let assistantMsg = messages[1]
                let userMsg = messages[0]
                if assistantMsg.content.count >= maxTotalChars {
                    let half = max(1, maxTotalChars / 2)
                    let userAllowance = maxTotalChars - half
                    messages[0] = OpenAIChatMessage(role: userMsg.role, content: String(userMsg.content.prefix(userAllowance)))
                    messages[1] = OpenAIChatMessage(role: assistantMsg.role, content: String(assistantMsg.content.prefix(half)))
                } else {
                    let userAllowance = max(0, maxTotalChars - assistantMsg.content.count)
                    messages[0] = OpenAIChatMessage(role: userMsg.role, content: String(userMsg.content.prefix(userAllowance)))
                }
            } else if messages.count == 1 {
                let only = messages[0]
                messages[0] = OpenAIChatMessage(role: only.role, content: String(only.content.prefix(maxTotalChars)))
            }
        }
    }

    private static func characterCount(of messages: [OpenAIChatMessage]) -> Int {
        messages.reduce(0) { $0 + $1.content.count }
    }
}
