import Foundation

public enum OpenAICompatibleBackendError: Error, LocalizedError, Sendable, Equatable {
    case invalidBaseURL(String)
    case insecureBaseURL(String)
    case missingModel
    case httpError(Int, String)
    case emptyResponse
    case truncatedResponse(finishReason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let raw):
            return "无效的 OpenAI 兼容 API Base URL: \(raw)"
        case .insecureBaseURL(let raw):
            return "安全拦截：非本机地址禁止使用明文 HTTP（\(raw)）。请改用 HTTPS，或在设置中显式开启允许不安全 HTTP。"
        case .missingModel:
            return "请先配置 OpenAI 兼容模型名称"
        case .httpError(let code, let detail):
            return "OpenAI 兼容 API 请求失败 (HTTP \(code)): \(detail)"
        case .emptyResponse:
            return "OpenAI 兼容 API 返回空响应"
        case .truncatedResponse(let finishReason):
            return "模型输出因 \(finishReason) 被截断，未完整生成"
        }
    }
}

/// OpenAI-compatible `/chat/completions` API backend powering P1A real-time sidebar lanes,
/// API Q&A streaming, post-meeting API summarization, and offline fallback when Chrome Bridge is unavailable.
public actor OpenAICompatibleCopilotBackend: CopilotBackend, SidebarInsightBackend {
    public static let maxThreadHistoryMessages = 40
    public static let maxThreadHistoryChars = 24_000
    private static let maxCachedThreads = 20

    private struct StreamOptions: Encodable {
        let include_usage: Bool
    }

    private struct ChatCompletionRequest: Encodable {
        let model: String
        let stream: Bool
        let messages: [OpenAIChatMessage]
        let stream_options: StreamOptions?
        let max_tokens: Int?
        let temperature: Double?
    }

    private struct UsagePayload: Decodable {
        let prompt_tokens: Int?
        let completion_tokens: Int?
        let total_tokens: Int?
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [Choice]?
        let usage: UsagePayload?
    }

    private struct NonStreamResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message?
            let finish_reason: String?
        }
        let choices: [Choice]?
        let usage: UsagePayload?
    }

    private let baseURL: URL
    private let apiKey: String
    private let model: String
    private let timeoutSeconds: TimeInterval
    private let urlSession: URLSession
    private let sessionStore: SessionStore?
    private let usageLogger: (@Sendable (LLMUsageRecord) async -> Void)?

    private var threadHistories: [String: [OpenAIChatMessage]] = [:]
    private var inFlightTasks: [String: Task<Void, Never>] = [:]
    private var cancelledRequestIds: Set<String> = []

    public init(
        baseURLString: String,
        apiKey: String,
        model: String,
        allowInsecureHTTP: Bool = false,
        timeoutSeconds: TimeInterval = 60,
        urlSession: URLSession = .shared,
        sessionStore: SessionStore? = nil,
        usageLogger: (@Sendable (LLMUsageRecord) async -> Void)? = nil
    ) throws {
        let trimmedBase = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedBase),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            throw OpenAICompatibleBackendError.invalidBaseURL(baseURLString)
        }
        if scheme == "http" && !allowInsecureHTTP && !Self.isLoopbackHost(host) {
            throw OpenAICompatibleBackendError.insecureBaseURL(trimmedBase)
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw OpenAICompatibleBackendError.missingModel
        }
        self.baseURL = url
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel
        self.timeoutSeconds = max(5, timeoutSeconds)
        self.urlSession = urlSession
        self.sessionStore = sessionStore
        self.usageLogger = usageLogger
    }

    /// Returns `true` strictly for loopback hosts (`127.0.0.1`, `localhost`, `::1`, `[::1]`).
    public static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "127.0.0.1"
            || normalized == "localhost"
            || normalized == "::1"
            || normalized == "[::1]"
    }

    internal var threadHistoryCount: Int {
        threadHistories.count
    }

    internal func threadHistoryChars(for conversationId: String) -> Int {
        (threadHistories[conversationId] ?? []).reduce(0) { $0 + $1.content.count }
    }

    internal func threadHistoryMessages(for conversationId: String) -> [OpenAIChatMessage] {
        threadHistories[conversationId] ?? []
    }

    // MARK: - CopilotBackend Conformance

    public nonisolated func sendRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment? = nil
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let reqId = requestId.isEmpty ? "oai_\(UUID().uuidString.prefix(8))" : requestId
            let targetProvider = providers.first ?? .openaiCompatible
            let cursor = cursors[targetProvider] ?? cursors[.openaiCompatible]

            var userContent = prompt
            if let attachment, let attachmentText = attachment.decodedUTF8Text, !attachmentText.isEmpty {
                userContent += "\n\n【附件：\(attachment.name)】\n\(attachmentText)"
            }

            Task {
                await self.startRequestStream(
                    requestId: reqId,
                    provider: targetProvider,
                    userContent: userContent,
                    existingCursor: cursor,
                    lane: "qa",
                    modelOverride: nil,
                    sessionId: nil,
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
        if let task = inFlightTasks.removeValue(forKey: requestId) {
            task.cancel()
        } else {
            cancelledRequestIds.insert(requestId)
            if cancelledRequestIds.count > 256, let evicted = cancelledRequestIds.first {
                cancelledRequestIds.remove(evicted)
            }
        }
    }

    // MARK: - Explicit Multi-Turn Streaming & Non-Streaming APIs

    /// Streams `/chat/completions` using explicit messages (e.g. from `AskSessionHistory`).
    /// Never writes to internal `threadHistories`.
    public nonisolated func sendMessages(
        requestId: String = "",
        messages: [OpenAIChatMessage],
        lane: String = "qa",
        modelOverride: String? = nil,
        sessionId: String? = nil,
        provider: CopilotProviderID = .openaiCompatible
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let reqId = requestId.isEmpty ? "oai_\(UUID().uuidString.prefix(8))" : requestId
            Task {
                await self.startExplicitMessagesStream(
                    requestId: reqId,
                    provider: provider,
                    messages: messages,
                    lane: lane,
                    modelOverride: modelOverride,
                    sessionId: sessionId,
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

    /// Executes a non-streaming `/chat/completions` request for fast/slow sidebar lanes, transcript polishing, or summary chunking.
    public func completeText(
        messages: [OpenAIChatMessage],
        lane: String,
        modelOverride: String? = nil,
        sessionId: String? = nil,
        maxTokens: Int? = nil,
        temperature: Double? = nil
    ) async throws -> String {
        let effectiveModel = resolveModel(override: modelOverride)
        let promptChars = Self.totalChars(of: messages)
        let startedAt = Date()

        var request = makeBaseURLRequest(accept: "application/json")
        request.httpBody = try JSONEncoder().encode(ChatCompletionRequest(
            model: effectiveModel,
            stream: false,
            messages: messages,
            stream_options: nil,
            max_tokens: maxTokens,
            temperature: temperature
        ))

        do {
            let (data, response) = try await urlSession.data(for: request)
            try Task.checkCancellation()
            let latencyMs = Self.elapsedMs(since: startedAt)
            guard let httpResp = response as? HTTPURLResponse else {
                await recordUsage(
                    lane: lane,
                    model: effectiveModel,
                    promptTokens: Self.estimateTokens(charCount: promptChars, nonZero: true),
                    completionTokens: 0,
                    latencyMs: latencyMs,
                    ok: false,
                    sessionId: sessionId
                )
                throw OpenAICompatibleBackendError.httpError(0, "无效的 HTTP 响应")
            }

            guard (200...299).contains(httpResp.statusCode) else {
                let detail = String((String(data: data, encoding: .utf8) ?? "").prefix(240))
                await recordUsage(
                    lane: lane,
                    model: effectiveModel,
                    promptTokens: Self.estimateTokens(charCount: promptChars, nonZero: true),
                    completionTokens: 0,
                    latencyMs: latencyMs,
                    ok: false,
                    sessionId: sessionId
                )
                throw OpenAICompatibleBackendError.httpError(httpResp.statusCode, detail)
            }

            let decoded = try JSONDecoder().decode(NonStreamResponse.self, from: data)
            let firstChoice = decoded.choices?.first
            let text = firstChoice?.message?.content ?? ""
            let finishReason = firstChoice?.finish_reason?.lowercased()
            let promptTokens = decoded.usage?.prompt_tokens ?? Self.estimateTokens(charCount: promptChars, nonZero: true)
            let completionTokens = decoded.usage?.completion_tokens ?? Self.estimateTokens(charCount: text.count, nonZero: false)
            let isTruncated = (finishReason == "length" || finishReason == "content_filter")
            let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            await recordUsage(
                lane: lane,
                model: effectiveModel,
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                latencyMs: latencyMs,
                ok: !isTruncated && !isEmpty,
                sessionId: sessionId
            )

            if isTruncated, let finishReason {
                throw OpenAICompatibleBackendError.truncatedResponse(finishReason: finishReason)
            }
            if isEmpty {
                throw OpenAICompatibleBackendError.emptyResponse
            }
            return text
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as URLError where err.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch let err as OpenAICompatibleBackendError {
            throw err
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            let latencyMs = Self.elapsedMs(since: startedAt)
            await recordUsage(
                lane: lane,
                model: effectiveModel,
                promptTokens: Self.estimateTokens(charCount: promptChars, nonZero: true),
                completionTokens: 0,
                latencyMs: latencyMs,
                ok: false,
                sessionId: sessionId
            )
            throw error
        }
    }

    // MARK: - SidebarInsightBackend Conformance (API-Only)

    public func evaluateInsights(
        lane: SidebarInsightLane,
        prompt: String,
        systemPrompt: String? = nil,
        modelOverride: String? = nil,
        sessionId: String? = nil
    ) async throws -> String {
        var messages: [OpenAIChatMessage] = []
        if let sys = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !sys.isEmpty {
            messages.append(.system(sys))
        }
        messages.append(.user(prompt))
        return try await completeText(
            messages: messages,
            lane: lane.rawValue,
            modelOverride: modelOverride,
            sessionId: sessionId
        )
    }

    /// Short connectivity ping for Settings UI verification.
    public func testConnection(modelOverride: String? = nil) async throws -> String {
        try await completeText(
            messages: [.user("Reply with OK.")],
            lane: "ping",
            modelOverride: modelOverride,
            sessionId: nil,
            maxTokens: 16
        )
    }

    // MARK: - Actor-Serialized Stream Launch & Execution

    private func startRequestStream(
        requestId: String,
        provider: CopilotProviderID,
        userContent: String,
        existingCursor: CopilotThreadCursor?,
        lane: String,
        modelOverride: String?,
        sessionId: String?,
        continuation: AsyncThrowingStream<CopilotStreamEvent, Error>.Continuation
    ) {
        if cancelledRequestIds.remove(requestId) != nil {
            continuation.finish()
            return
        }

        let persistedConvId = existingCursor?.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeConvId = (persistedConvId?.isEmpty == false) ? persistedConvId : nil
        var messages = activeConvId.flatMap { threadHistories[$0] } ?? []
        messages.append(.user(userContent))

        let task = Task { [weak self] in
            guard let self else {
                continuation.finish()
                return
            }
            await self.executeStream(
                requestId: requestId,
                provider: provider,
                messages: messages,
                persistConversationId: activeConvId,
                lane: lane,
                modelOverride: modelOverride,
                sessionId: sessionId,
                continuation: continuation
            )
        }
        inFlightTasks[requestId] = task
    }

    private func startExplicitMessagesStream(
        requestId: String,
        provider: CopilotProviderID,
        messages: [OpenAIChatMessage],
        lane: String,
        modelOverride: String?,
        sessionId: String?,
        continuation: AsyncThrowingStream<CopilotStreamEvent, Error>.Continuation
    ) {
        if cancelledRequestIds.remove(requestId) != nil {
            continuation.finish()
            return
        }

        let task = Task { [weak self] in
            guard let self else {
                continuation.finish()
                return
            }
            await self.executeStream(
                requestId: requestId,
                provider: provider,
                messages: messages,
                persistConversationId: nil,
                lane: lane,
                modelOverride: modelOverride,
                sessionId: sessionId,
                continuation: continuation
            )
        }
        inFlightTasks[requestId] = task
    }

    private func clearTask(for requestId: String) {
        inFlightTasks.removeValue(forKey: requestId)
        cancelledRequestIds.remove(requestId)
    }

    private func resolveModel(override: String?) -> String {
        if let override = override?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        return model
    }

    private func completionsEndpointURL() -> URL {
        let path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("chat/completions") {
            return baseURL
        }
        return baseURL.appendingPathComponent("chat").appendingPathComponent("completions")
    }

    private func modelsEndpointURL() -> URL {
        let path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("chat/completions") {
            let trimmed = baseURL.deletingLastPathComponent().deletingLastPathComponent()
            return trimmed.appendingPathComponent("models")
        }
        return baseURL.appendingPathComponent("models")
    }

    /// Queries OpenAI-compatible `GET /models` to populate model dropdown options in Settings.
    public func listModels() async throws -> [String] {
        var request = URLRequest(url: modelsEndpointURL())
        request.httpMethod = "GET"
        request.timeoutInterval = min(timeoutSeconds, 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OpenAICompatibleBackendError.httpError(0, "非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let bodySnippet = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
            throw OpenAICompatibleBackendError.httpError(http.statusCode, String(bodySnippet))
        }

        struct ModelsEnvelope: Decodable {
            struct ModelEntry: Decodable {
                let id: String
            }
            let data: [ModelEntry]?
        }

        let ids: [String]
        if let envelope = try? JSONDecoder().decode(ModelsEnvelope.self, from: data),
           let entries = envelope.data {
            ids = entries.map(\.id)
        } else if let direct = try? JSONDecoder().decode([String].self, from: data) {
            ids = direct
        } else {
            throw OpenAICompatibleBackendError.emptyResponse
        }

        var seen: Set<String> = []
        return ids
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func makeBaseURLRequest(accept: String) -> URLRequest {
        var request = URLRequest(url: completionsEndpointURL())
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func executeStream(
        requestId: String,
        provider: CopilotProviderID,
        messages: [OpenAIChatMessage],
        persistConversationId: String?,
        lane: String,
        modelOverride: String?,
        sessionId: String?,
        continuation: AsyncThrowingStream<CopilotStreamEvent, Error>.Continuation
    ) async {
        defer {
            clearTask(for: requestId)
        }

        if Task.isCancelled {
            continuation.finish()
            return
        }

        let effectiveModel = resolveModel(override: modelOverride)
        let promptChars = Self.totalChars(of: messages)
        let startedAt = Date()

        var request = makeBaseURLRequest(accept: "text/event-stream")
        do {
            request.httpBody = try JSONEncoder().encode(ChatCompletionRequest(
                model: effectiveModel,
                stream: true,
                messages: messages,
                stream_options: StreamOptions(include_usage: true),
                max_tokens: nil,
                temperature: nil
            ))
        } catch {
            continuation.yield(.failed(provider: provider, message: error.localizedDescription))
            continuation.finish()
            return
        }

        continuation.yield(.started(provider: provider, externalUrl: nil))

        do {
            let (bytes, response) = try await urlSession.bytes(for: request)
            guard let httpResp = response as? HTTPURLResponse else {
                let latencyMs = Self.elapsedMs(since: startedAt)
                await recordUsage(
                    lane: lane,
                    model: effectiveModel,
                    promptTokens: Self.estimateTokens(charCount: promptChars, nonZero: true),
                    completionTokens: 0,
                    latencyMs: latencyMs,
                    ok: false,
                    sessionId: sessionId
                )
                continuation.yield(.failed(provider: provider, message: "无效的 HTTP 响应"))
                continuation.finish()
                return
            }

            guard (200...299).contains(httpResp.statusCode) else {
                var errLines: [String] = []
                for try await line in bytes.lines {
                    errLines.append(line)
                    if errLines.count >= 8 { break }
                }
                let detail = errLines.joined(separator: " ").prefix(240)
                let latencyMs = Self.elapsedMs(since: startedAt)
                await recordUsage(
                    lane: lane,
                    model: effectiveModel,
                    promptTokens: Self.estimateTokens(charCount: promptChars, nonZero: true),
                    completionTokens: 0,
                    latencyMs: latencyMs,
                    ok: false,
                    sessionId: sessionId
                )
                continuation.yield(.failed(provider: provider, message: "HTTP \(httpResp.statusCode): \(detail)"))
                continuation.finish()
                return
            }

            var accumulated = ""
            var reportedPromptTokens: Int?
            var reportedCompletionTokens: Int?
            var lastFinishReason: String?
            var sawDoneSentinel = false
            let decoder = JSONDecoder()

            for try await rawLine in bytes.lines {
                if Task.isCancelled {
                    continuation.finish()
                    return
                }
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    sawDoneSentinel = true
                    break
                }
                guard let data = payload.data(using: .utf8),
                      let chunk = try? decoder.decode(StreamChunk.self, from: data) else {
                    continue
                }
                if let usage = chunk.usage {
                    if let pt = usage.prompt_tokens { reportedPromptTokens = pt }
                    if let ct = usage.completion_tokens { reportedCompletionTokens = ct }
                }
                if let fr = chunk.choices?.first?.finish_reason, !fr.isEmpty {
                    lastFinishReason = fr.lowercased()
                }
                if let delta = chunk.choices?.first?.delta?.content, !delta.isEmpty {
                    accumulated += delta
                    continuation.yield(.snapshot(provider: provider, text: accumulated))
                }
            }

            if !Task.isCancelled {
                let latencyMs = Self.elapsedMs(since: startedAt)
                let promptTokens = reportedPromptTokens ?? Self.estimateTokens(charCount: promptChars, nonZero: true)
                let completionTokens = reportedCompletionTokens ?? Self.estimateTokens(charCount: accumulated.count, nonZero: false)

                if let reason = lastFinishReason, reason == "length" || reason == "content_filter" {
                    await recordUsage(
                        lane: lane,
                        model: effectiveModel,
                        promptTokens: promptTokens,
                        completionTokens: completionTokens,
                        latencyMs: latencyMs,
                        ok: false,
                        sessionId: sessionId
                    )
                    let message = OpenAICompatibleBackendError.truncatedResponse(finishReason: reason).localizedDescription
                    continuation.yield(.failed(provider: provider, message: message))
                    continuation.finish()
                    return
                }

                let isCleanCompletion = sawDoneSentinel
                    || lastFinishReason == "stop"
                    || lastFinishReason == "end_turn"
                    || lastFinishReason == "tool_calls"
                if !isCleanCompletion {
                    await recordUsage(
                        lane: lane,
                        model: effectiveModel,
                        promptTokens: promptTokens,
                        completionTokens: completionTokens,
                        latencyMs: latencyMs,
                        ok: false,
                        sessionId: sessionId
                    )
                    continuation.yield(.failed(provider: provider, message: "流式连接在收到完成信号前意外中断"))
                    continuation.finish()
                    return
                }

                // Only write to `threadHistories` when caller explicitly passed a cursor with conversationId.
                if let convId = persistConversationId {
                    var updatedHistory = messages
                    updatedHistory.append(.assistant(accumulated))
                    Self.trimThreadHistory(&updatedHistory)
                    if threadHistories.count >= Self.maxCachedThreads && threadHistories[convId] == nil {
                        if let evictKey = threadHistories.keys.first {
                            threadHistories.removeValue(forKey: evictKey)
                        }
                    }
                    threadHistories[convId] = updatedHistory
                }

                await recordUsage(
                    lane: lane,
                    model: effectiveModel,
                    promptTokens: promptTokens,
                    completionTokens: completionTokens,
                    latencyMs: latencyMs,
                    ok: true,
                    sessionId: sessionId
                )

                let newCursor = CopilotThreadCursor(
                    provider: provider,
                    conversationId: persistConversationId
                )
                continuation.yield(.completed(
                    provider: provider,
                    fullText: accumulated,
                    cursor: newCursor,
                    externalUrl: nil
                ))
            }
            continuation.finish()
        } catch is CancellationError {
            continuation.finish()
        } catch let err as URLError where err.code == .cancelled && Task.isCancelled {
            continuation.finish()
        } catch {
            let latencyMs = Self.elapsedMs(since: startedAt)
            await recordUsage(
                lane: lane,
                model: effectiveModel,
                promptTokens: Self.estimateTokens(charCount: promptChars, nonZero: true),
                completionTokens: 0,
                latencyMs: latencyMs,
                ok: false,
                sessionId: sessionId
            )
            continuation.yield(.failed(provider: provider, message: error.localizedDescription))
            continuation.finish()
        }
    }

    // MARK: - History Trimming & Usage Recording Helpers

    internal static func trimThreadHistory(_ messages: inout [OpenAIChatMessage]) {
        while messages.count > maxThreadHistoryMessages {
            if messages.count >= 2 && messages[0].role == "user" && messages[1].role == "assistant" {
                messages.removeFirst(2)
            } else {
                messages.removeFirst()
            }
        }
        while messages.count > 2 && totalChars(of: messages) > maxThreadHistoryChars {
            if messages[0].role == "user" && messages[1].role == "assistant" {
                messages.removeFirst(2)
            } else {
                messages.removeFirst()
            }
        }
        if totalChars(of: messages) > maxThreadHistoryChars {
            if messages.count == 2 {
                let userMsg = messages[0]
                let assistantMsg = messages[1]
                if assistantMsg.content.count >= maxThreadHistoryChars {
                    let half = max(1, maxThreadHistoryChars / 2)
                    let userAllowance = maxThreadHistoryChars - half
                    messages[0] = OpenAIChatMessage(role: userMsg.role, content: String(userMsg.content.prefix(userAllowance)))
                    messages[1] = OpenAIChatMessage(role: assistantMsg.role, content: String(assistantMsg.content.prefix(half)))
                } else {
                    let userAllowance = max(0, maxThreadHistoryChars - assistantMsg.content.count)
                    messages[0] = OpenAIChatMessage(role: userMsg.role, content: String(userMsg.content.prefix(userAllowance)))
                }
            } else if messages.count == 1 {
                let only = messages[0]
                messages[0] = OpenAIChatMessage(role: only.role, content: String(only.content.prefix(maxThreadHistoryChars)))
            }
        }
    }

    private func recordUsage(
        lane: String,
        model: String,
        promptTokens: Int,
        completionTokens: Int,
        latencyMs: Int,
        ok: Bool,
        sessionId: String?
    ) async {
        let record = LLMUsageRecord(
            ts: Date(),
            lane: lane,
            model: model,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            latencyMs: latencyMs,
            ok: ok
        )
        if let sessionStore, let sessionId, !sessionId.isEmpty {
            try? await sessionStore.appendLLMUsage(record, sessionId: sessionId)
        }
        if let usageLogger {
            await usageLogger(record)
        }
    }

    private static func totalChars(of messages: [OpenAIChatMessage]) -> Int {
        messages.reduce(0) { $0 + $1.content.count }
    }

    private static func estimateTokens(charCount: Int, nonZero: Bool) -> Int {
        guard charCount > 0 else { return nonZero ? 1 : 0 }
        return max(1, Int(ceil(Double(charCount) / 4.0)))
    }

    private static func elapsedMs(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1000.0))
    }
}
