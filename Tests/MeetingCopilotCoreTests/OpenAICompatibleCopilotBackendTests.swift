import Foundation
import Network
import Testing
@testable import MeetingCopilotCore

@Suite("OpenAICompatibleCopilotBackend & AskSessionHistory")
struct OpenAICompatibleCopilotBackendTests {
    // MARK: - Lightweight Loopback HTTP/SSE Stub Server

    private actor LoopbackOpenAIStubServer {
        struct CapturedRequest: Sendable {
            let path: String
            let authorization: String?
            let body: String
        }

        struct StubResponse: Sendable {
            let statusLine: String
            let contentType: String
            let body: String
            let delayNanos: UInt64

            init(statusLine: String, contentType: String, body: String, delayNanos: UInt64 = 0) {
                self.statusLine = statusLine
                self.contentType = contentType
                self.body = body
                self.delayNanos = delayNanos
            }
        }

        private let queue = DispatchQueue(label: "com.meetingcopilot.test.oai.stub")
        private var listener: NWListener?
        private var queuedResponses: [StubResponse]
        private(set) var requests: [CapturedRequest] = []
        private(set) var port: UInt16 = 0

        init(responses: [StubResponse]) {
            self.queuedResponses = responses
        }

        func capturedRequests() -> [CapturedRequest] {
            requests
        }

        func start() async throws -> UInt16 {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let newListener = try NWListener(using: params)
            newListener.newConnectionHandler = { [weak self] conn in
                Task { await self?.handleConnection(conn) }
            }

            let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
                final class Once: @unchecked Sendable {
                    let lock = NSLock()
                    var done = false
                    func run(_ block: () -> Void) {
                        lock.lock()
                        defer { lock.unlock() }
                        guard !done else { return }
                        done = true
                        block()
                    }
                }
                let once = Once()
                newListener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.run { cont.resume(returning: newListener.port?.rawValue ?? 0) }
                    case .failed(let err):
                        once.run { cont.resume(throwing: err) }
                    default:
                        break
                    }
                }
                newListener.start(queue: self.queue)
            }
            self.listener = newListener
            self.port = boundPort
            return boundPort
        }

        func stop() {
            listener?.cancel()
            listener = nil
        }

        private func nextResponse(for captured: CapturedRequest) -> StubResponse {
            requests.append(captured)
            if queuedResponses.isEmpty {
                return StubResponse(
                    statusLine: "200 OK",
                    contentType: "application/json",
                    body: #"{"choices":[{"message":{"content":"OK"}}]}"#
                )
            }
            return queuedResponses.removeFirst()
        }

        private func handleConnection(_ conn: NWConnection) {
            conn.start(queue: queue)
            Task { [weak self] in
                guard let self else {
                    conn.cancel()
                    return
                }
                let raw = await Self.readHTTPRequest(from: conn)
                let captured = Self.parseHTTP(raw)
                let stub = await self.nextResponse(for: captured)
                if stub.delayNanos > 0 {
                    try? await Task.sleep(nanoseconds: stub.delayNanos)
                }
                let bodyData = Data(stub.body.utf8)
                let header =
                    "HTTP/1.1 \(stub.statusLine)\r\n" +
                    "Content-Type: \(stub.contentType)\r\n" +
                    "Content-Length: \(bodyData.count)\r\n" +
                    "Connection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(bodyData)
                conn.send(content: payload, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }

        private static func readHTTPRequest(from conn: NWConnection) async -> Data {
            var buffer = Data()
            let sep = Data("\r\n\r\n".utf8)
            var expectedTotal: Int?

            while true {
                let chunk: Data? = await withCheckedContinuation { cont in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                        if error != nil {
                            cont.resume(returning: nil)
                            return
                        }
                        if let data, !data.isEmpty {
                            cont.resume(returning: data)
                        } else if isComplete {
                            cont.resume(returning: Data())
                        } else {
                            cont.resume(returning: nil)
                        }
                    }
                }
                guard let chunk, !chunk.isEmpty else { break }
                buffer.append(chunk)

                if expectedTotal == nil, let range = buffer.range(of: sep) {
                    let headerText = String(data: buffer[..<range.lowerBound], encoding: .utf8) ?? ""
                    var contentLength = 0
                    for line in headerText.components(separatedBy: "\r\n").dropFirst() {
                        if line.lowercased().hasPrefix("content-length:") {
                            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val) ?? 0
                        }
                    }
                    expectedTotal = range.upperBound + contentLength
                }
                if let total = expectedTotal, buffer.count >= total {
                    break
                }
            }
            return buffer
        }

        private static func parseHTTP(_ raw: Data) -> CapturedRequest {
            let sep = Data("\r\n\r\n".utf8)
            guard let range = raw.range(of: sep) else {
                return CapturedRequest(path: "", authorization: nil, body: "")
            }
            let headerStr = String(data: raw[..<range.lowerBound], encoding: .utf8) ?? ""
            let bodyStr = String(data: raw[range.upperBound...], encoding: .utf8) ?? ""
            let lines = headerStr.components(separatedBy: "\r\n")
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            var auth: String?
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    if key == "authorization" {
                        auth = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    }
                }
            }
            return CapturedRequest(path: path, authorization: auth, body: bodyStr)
        }
    }

    // MARK: - Tests

    @Test("Rejects non-loopback http:// BaseURL unless allowInsecureHTTP is true, and verifies Keychain primary/fallback accounts")
    func rejectsInsecureNonLoopbackHTTPAndChecksKeychainKeys() throws {
        // Non-loopback http:// rejected by default
        do {
            _ = try OpenAICompatibleCopilotBackend(
                baseURLString: "http://api.remote.example/v1",
                apiKey: "sk-test",
                model: "deepseek-chat"
            )
            Issue.record("Expected insecureBaseURL error for non-loopback http://")
        } catch let err as OpenAICompatibleBackendError {
            if case .insecureBaseURL = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Explicitly opting in allows non-loopback http://
        _ = try OpenAICompatibleCopilotBackend(
            baseURLString: "http://api.remote.example/v1",
            apiKey: "sk-test",
            model: "deepseek-chat",
            allowInsecureHTTP: true
        )

        // Loopback http:// and remote https:// are allowed by default
        #expect(OpenAICompatibleCopilotBackend.isLoopbackHost("127.0.0.1"))
        #expect(OpenAICompatibleCopilotBackend.isLoopbackHost("localhost"))
        #expect(OpenAICompatibleCopilotBackend.isLoopbackHost("::1"))
        #expect(OpenAICompatibleCopilotBackend.isLoopbackHost("[::1]"))
        #expect(!OpenAICompatibleCopilotBackend.isLoopbackHost("192.168.1.10"))
        #expect(!OpenAICompatibleCopilotBackend.isLoopbackHost("api.deepseek.com"))

        _ = try OpenAICompatibleCopilotBackend(baseURLString: "http://127.0.0.1:8080/v1", apiKey: "", model: "local-llm")
        _ = try OpenAICompatibleCopilotBackend(baseURLString: "http://localhost:11434/v1", apiKey: "", model: "qwen")
        _ = try OpenAICompatibleCopilotBackend(baseURLString: "https://api.deepseek.com/v1", apiKey: "sk-test", model: "deepseek-chat")

        // Verify v1.3 Keychain primary & legacy fallback account names
        #expect(KeychainStore.openAICompatAPIKeyAccount == "llm.openai_compatible.api_key")
        let kc = KeychainStore.forOpenAICompatAPIKey()
        #expect(kc.account == "llm.openai_compatible.api_key")
        #expect(kc.fallbackAccount == "openai_compat_api_key")
    }

    @Test("Streams SSE with include_usage, logs llm_usage.jsonl, keeps stateless calls out of threadHistories, caps cursor history by char budget, and avoids cancel race")
    func sseStreamingUsageLoggingMemoryBoundsAndCancelRace() async throws {
        let sseWithUsage = """
        data: {"choices":[{"delta":{"content":"你好，"}}]}

        data: {"choices":[{"delta":{"content":"这是流式回复。"}}]}

        data: {"choices":[],"usage":{"prompt_tokens":123,"completion_tokens":45,"total_tokens":168}}

        data: [DONE]

        """
        let sseWithoutUsage = """
        data: {"choices":[{"delta":{"content":"Fallback token estimate reply"}}]}

        data: [DONE]

        """
        let nonStreamJSON = #"{"choices":[{"message":{"content":"{\"cards\":[]}"}}],"usage":{"prompt_tokens":80,"completion_tokens":12}}"#
        let pingJSON = #"{"choices":[{"message":{"content":"OK"}}]}"#

        let stubServer = LoopbackOpenAIStubServer(responses: [
            .init(statusLine: "200 OK", contentType: "text/event-stream", body: sseWithUsage),
            .init(statusLine: "200 OK", contentType: "text/event-stream", body: sseWithoutUsage),
            .init(statusLine: "200 OK", contentType: "application/json", body: nonStreamJSON),
            .init(statusLine: "200 OK", contentType: "application/json", body: pingJSON)
        ])
        let port = try await stubServer.start()
        defer { Task { await stubServer.stop() } }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-oai-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Usage Log Session",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )

        actor UsageCollector {
            var records: [LLMUsageRecord] = []
            func append(_ r: LLMUsageRecord) { records.append(r) }
            func all() -> [LLMUsageRecord] { records }
        }
        let collector = UsageCollector()

        let urlConfig = URLSessionConfiguration.ephemeral
        let urlSession = URLSession(configuration: urlConfig)
        let backend = try OpenAICompatibleCopilotBackend(
            baseURLString: "http://127.0.0.1:\(port)/v1",
            apiKey: "sk-unit-test",
            model: "deepseek-chat",
            urlSession: urlSession,
            sessionStore: store,
            usageLogger: { record in
                await collector.append(record)
            }
        )

        // 1. Pre-cancelled request MUST NOT hit HTTP server (cancel race check)
        await backend.cancelRequest("req_pre_cancelled")
        let cancelledStream = backend.sendRequest(
            requestId: "req_pre_cancelled",
            providers: [.openaiCompatible],
            prompt: "Should never send",
            cursors: [:],
            attachment: nil
        )
        var cancelledEvents = 0
        for try await _ in cancelledStream { cancelledEvents += 1 }
        #expect(cancelledEvents == 0)
        #expect((await stubServer.capturedRequests()).isEmpty)

        // 2. Stateless `sendMessages` SSE stream with explicit usage -> parses usage, logs to llm_usage.jsonl, does NOT touch threadHistories
        let stream1 = backend.sendMessages(
            requestId: "req_sse_1",
            messages: [.system("你是参谋"), .user("解释一下 SingleFlight")],
            lane: "qa",
            modelOverride: "deepseek-flash",
            sessionId: meta.sessionId
        )
        var completedText1 = ""
        for try await event in stream1 {
            if case .completed(_, let full, _, _) = event {
                completedText1 = full
            }
        }
        #expect(completedText1 == "你好，这是流式回复。")
        #expect(await backend.threadHistoryCount == 0)

        // Verify wire request included `stream_options.include_usage` and Bearer header
        let reqs1 = await stubServer.capturedRequests()
        #expect(reqs1.count == 1)
        #expect(reqs1[0].path == "/v1/chat/completions")
        #expect(reqs1[0].authorization == "Bearer sk-unit-test")
        #expect(reqs1[0].body.contains("\"include_usage\":true"))
        #expect(reqs1[0].body.contains("\"model\":\"deepseek-flash\""))

        // 3. Stateless `sendRequest` (cursors: [:]) with omitted server usage -> fallback char/4 estimate AND threadHistories STILL 0!
        let stream2 = backend.sendRequest(
            requestId: "req_stateless_2",
            providers: [.openaiCompatible],
            prompt: String(repeating: "a", count: 40),
            cursors: [:],
            attachment: nil
        )
        var completedText2 = ""
        for try await event in stream2 {
            if case .completed(_, let full, _, _) = event {
                completedText2 = full
            }
        }
        #expect(completedText2 == "Fallback token estimate reply")
        #expect(await backend.threadHistoryCount == 0)

        // 4. Non-streaming `evaluateInsights` (SidebarInsightBackend) + `testConnection`
        let insightRaw = try await backend.evaluateInsights(
            lane: .fast,
            prompt: "测试快通道",
            systemPrompt: "输出 JSON",
            modelOverride: nil,
            sessionId: meta.sessionId
        )
        #expect(insightRaw.contains("\"cards\":[]"))

        let pingText = try await backend.testConnection()
        #expect(pingText == "OK")

        // Verify usageLogger & persisted llm_usage.jsonl
        let allLogged = await collector.all()
        #expect(allLogged.count == 4)
        #expect(allLogged[0].lane == "qa")
        #expect(allLogged[0].model == "deepseek-flash")
        #expect(allLogged[0].promptTokens == 123)
        #expect(allLogged[0].completionTokens == 45)
        #expect(allLogged[0].ok == true)
        #expect(allLogged[1].promptTokens == 10) // 40 / 4 fallback
        #expect(allLogged[1].completionTokens > 0)
        #expect(allLogged[2].lane == "fast")
        #expect(allLogged[2].promptTokens == 80)
        #expect(allLogged[3].lane == "ping")

        let persistedUsage = try await store.loadLLMUsage(sessionId: meta.sessionId)
        #expect(persistedUsage.count == 2) // req_sse_1 + evaluateInsights (both passed sessionId)
        let summary = try await store.loadLLMUsageSummary(sessionId: meta.sessionId)
        #expect(summary.callCount == 2)
        #expect(summary.totalTokens == 123 + 45 + 80 + 12)

        // 5. Cursor-based history trimming enforces BOTH 40-message cap AND 24,000-char cap
        var oversizedHistory: [OpenAIChatMessage] = []
        for i in 0..<25 {
            oversizedHistory.append(.user("U\(i):" + String(repeating: "x", count: 1500)))
            oversizedHistory.append(.assistant("A\(i):" + String(repeating: "y", count: 1500)))
        }
        OpenAICompatibleCopilotBackend.trimThreadHistory(&oversizedHistory)
        #expect(oversizedHistory.count <= OpenAICompatibleCopilotBackend.maxThreadHistoryMessages)
        let trimmedChars = oversizedHistory.reduce(0) { $0 + $1.content.count }
        #expect(trimmedChars <= OpenAICompatibleCopilotBackend.maxThreadHistoryChars)
        #expect(oversizedHistory.first?.role == "user")
        #expect(oversizedHistory.last?.role == "assistant")
    }

    @Test("AskSessionHistory trims oldest user+assistant pairs cleanly under both character and message caps")
    func askSessionHistoryRollingTruncation() {
        var history = AskSessionHistory(maxTotalChars: 160, maxMessages: 6)

        history.appendTurn(sessionId: "s1", user: String(repeating: "1", count: 35), assistant: String(repeating: "a", count: 35)) // 70
        history.appendTurn(sessionId: "s1", user: String(repeating: "2", count: 35), assistant: String(repeating: "b", count: 35)) // 140
        #expect(history.messages(for: "s1").count == 4)
        #expect(history.totalChars(for: "s1") == 140)

        // Turn 3 brings total to 210 > 160 -> Turn 1 pair must be dropped cleanly!
        history.appendTurn(sessionId: "s1", user: String(repeating: "3", count: 35), assistant: String(repeating: "c", count: 35))
        let msgs = history.messages(for: "s1")
        #expect(msgs.count == 4)
        #expect(history.totalChars(for: "s1") == 140)
        #expect(msgs[0].role == "user" && msgs[0].content.hasPrefix("2"))
        #expect(msgs[1].role == "assistant" && msgs[1].content.hasPrefix("b"))
        #expect(msgs[2].role == "user" && msgs[2].content.hasPrefix("3"))
        #expect(msgs[3].role == "assistant" && msgs[3].content.hasPrefix("c"))

        // buildMessages prepends system prompt and appends next user message
        let built = history.buildMessages(for: "s1", systemPrompt: "系统提示", nextUserMessage: "追问4")
        #expect(built.count == 6)
        #expect(built.first == .system("系统提示"))
        #expect(built.last == .user("追问4"))

        // Reset clears only target session
        history.appendTurn(sessionId: "s2", user: "hi", assistant: "hello")
        history.reset(sessionId: "s1")
        #expect(history.messages(for: "s1").isEmpty)
        #expect(history.messages(for: "s2").count == 2)
    }

    @Test("completeText logs ok=false on empty response and does NOT log ok=false on task cancellation")
    func completeTextEmptyResponseAndCancellationUsageAccuracy() async throws {
        let emptyJSON = #"{"choices":[{"message":{"content":"   \n\t  "}}],"usage":{"prompt_tokens":20,"completion_tokens":0}}"#
        let delayedOKJSON = #"{"choices":[{"message":{"content":"Delayed OK"}}]}"#

        let stubServer = LoopbackOpenAIStubServer(responses: [
            .init(statusLine: "200 OK", contentType: "application/json", body: emptyJSON),
            .init(statusLine: "200 OK", contentType: "application/json", body: delayedOKJSON, delayNanos: 400_000_000)
        ])
        let port = try await stubServer.start()
        defer { Task { await stubServer.stop() } }

        actor UsageCollector {
            var records: [LLMUsageRecord] = []
            func append(_ r: LLMUsageRecord) { records.append(r) }
            func all() -> [LLMUsageRecord] { records }
        }
        let collector = UsageCollector()
        let urlSession = URLSession(configuration: .ephemeral)
        let backend = try OpenAICompatibleCopilotBackend(
            baseURLString: "http://127.0.0.1:\(port)/v1",
            apiKey: "sk-test",
            model: "deepseek-chat",
            urlSession: urlSession,
            usageLogger: { rec in await collector.append(rec) }
        )

        // 1. Empty response throws .emptyResponse AND logs ok: false!
        do {
            _ = try await backend.completeText(messages: [.user("empty test")], lane: "fast")
            Issue.record("Expected OpenAICompatibleBackendError.emptyResponse")
        } catch let err as OpenAICompatibleBackendError {
            #expect(err == .emptyResponse)
        }
        let afterEmpty = await collector.all()
        #expect(afterEmpty.count == 1)
        #expect(afterEmpty[0].ok == false)
        #expect(afterEmpty[0].lane == "fast")

        // 2. Cancelling in-flight completeText rethrows CancellationError WITHOUT logging an ok: false usage record!
        let cancelTask = Task {
            try await backend.completeText(messages: [.user("cancel me")], lane: "slow")
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected CancellationError when completeText task is cancelled")
        } catch is CancellationError {
            // Expected
        }

        let afterCancel = await collector.all()
        #expect(afterCancel.count == 1) // No additional ok:false record logged for cancelled request!
    }

    @Test("F5: Rejects finish_reason length/content_filter and abrupt EOF in both streaming and non-streaming modes")
    func rejectsTruncatedAndAbruptEOFResponses() async throws {
        // 1. Streaming truncated with finish_reason: "length" (even when followed by [DONE])
        let sseTruncatedLength = """
        data: {"choices":[{"delta":{"content":"前半截输出"}}]}

        data: {"choices":[{"delta":{"content":"被截断"},"finish_reason":"length"}]}

        data: [DONE]

        """
        // 2. Streaming truncated with finish_reason: "content_filter"
        let sseContentFilter = """
        data: {"choices":[{"delta":{"content":"敏感词"},"finish_reason":"content_filter"}]}

        data: [DONE]

        """
        // 3. Streaming abrupt EOF (no [DONE], no clean finish_reason)
        let sseAbruptEOF = """
        data: {"choices":[{"delta":{"content":"连接突然断开"}}]}

        """
        // 4. Streaming clean completion via finish_reason: "stop" without [DONE]
        let sseCleanStopWithoutDone = """
        data: {"choices":[{"delta":{"content":"完整输出"},"finish_reason":"stop"}]}

        """
        // 5. Non-streaming finish_reason: "length"
        let nonStreamTruncatedLength = #"{"choices":[{"message":{"content":"被截断的非流式文本"},"finish_reason":"length"}],"usage":{"prompt_tokens":30,"completion_tokens":100}}"#
        // 6. Non-streaming finish_reason: "content_filter"
        let nonStreamContentFilter = #"{"choices":[{"message":{"content":"触发内容过滤"},"finish_reason":"content_filter"}],"usage":{"prompt_tokens":20,"completion_tokens":5}}"#

        let stubServer = LoopbackOpenAIStubServer(responses: [
            .init(statusLine: "200 OK", contentType: "text/event-stream", body: sseTruncatedLength),
            .init(statusLine: "200 OK", contentType: "text/event-stream", body: sseContentFilter),
            .init(statusLine: "200 OK", contentType: "text/event-stream", body: sseAbruptEOF),
            .init(statusLine: "200 OK", contentType: "text/event-stream", body: sseCleanStopWithoutDone),
            .init(statusLine: "200 OK", contentType: "application/json", body: nonStreamTruncatedLength),
            .init(statusLine: "200 OK", contentType: "application/json", body: nonStreamContentFilter)
        ])
        let port = try await stubServer.start()
        defer { Task { await stubServer.stop() } }

        actor UsageCollector {
            var records: [LLMUsageRecord] = []
            func append(_ r: LLMUsageRecord) { records.append(r) }
            func all() -> [LLMUsageRecord] { records }
        }
        let collector = UsageCollector()
        let urlSession = URLSession(configuration: .ephemeral)
        let backend = try OpenAICompatibleCopilotBackend(
            baseURLString: "http://127.0.0.1:\(port)/v1",
            apiKey: "sk-f5-test",
            model: "deepseek-chat",
            urlSession: urlSession,
            usageLogger: { rec in await collector.append(rec) }
        )

        let threadCursor: [CopilotProviderID: CopilotThreadCursor] = [
            .openaiCompatible: CopilotThreadCursor(provider: .openaiCompatible, conversationId: "conv_f5")
        ]

        // Case 1: Stream finish_reason == "length" -> emits .failed (NOT .completed), ok == false, does NOT persist threadHistories
        var sawCompleted1 = false
        var failMsg1: String?
        for try await event in backend.sendRequest(
            requestId: "req_trunc_len",
            providers: [.openaiCompatible],
            prompt: "test length",
            cursors: threadCursor,
            attachment: nil
        ) {
            if case .completed = event { sawCompleted1 = true }
            if case .failed(_, let msg) = event { failMsg1 = msg }
        }
        #expect(sawCompleted1 == false)
        #expect(failMsg1?.contains("length") == true)
        #expect(await backend.threadHistoryCount == 0)

        // Case 2: Stream finish_reason == "content_filter" -> emits .failed (NOT .completed), ok == false
        var sawCompleted2 = false
        var failMsg2: String?
        for try await event in backend.sendRequest(
            requestId: "req_trunc_cf",
            providers: [.openaiCompatible],
            prompt: "test content filter",
            cursors: threadCursor,
            attachment: nil
        ) {
            if case .completed = event { sawCompleted2 = true }
            if case .failed(_, let msg) = event { failMsg2 = msg }
        }
        #expect(sawCompleted2 == false)
        #expect(failMsg2?.contains("content_filter") == true)
        #expect(await backend.threadHistoryCount == 0)

        // Case 3: Stream abrupt EOF without [DONE] or clean finish_reason -> emits .failed (NOT .completed), ok == false
        var sawCompleted3 = false
        var failMsg3: String?
        for try await event in backend.sendRequest(
            requestId: "req_abrupt_eof",
            providers: [.openaiCompatible],
            prompt: "test abrupt eof",
            cursors: threadCursor,
            attachment: nil
        ) {
            if case .completed = event { sawCompleted3 = true }
            if case .failed(_, let msg) = event { failMsg3 = msg }
        }
        #expect(sawCompleted3 == false)
        #expect(failMsg3?.contains("意外中断") == true)
        #expect(await backend.threadHistoryCount == 0)

        // Case 4: Stream clean finish_reason == "stop" (without [DONE]) -> emits .completed, ok == true
        var completedText4: String?
        for try await event in backend.sendRequest(
            requestId: "req_clean_stop",
            providers: [.openaiCompatible],
            prompt: "test clean stop",
            cursors: [:],
            attachment: nil
        ) {
            if case .completed(_, let full, _, _) = event { completedText4 = full }
        }
        #expect(completedText4 == "完整输出")

        // Case 5: Non-streaming finish_reason == "length" -> throws .truncatedResponse(finishReason: "length") and logs ok == false
        do {
            _ = try await backend.completeText(messages: [.user("nonstream length")], lane: "summary")
            Issue.record("Expected truncatedResponse(finishReason: length)")
        } catch let err as OpenAICompatibleBackendError {
            #expect(err == .truncatedResponse(finishReason: "length"))
        }

        // Case 6: Non-streaming finish_reason == "content_filter" -> throws .truncatedResponse(finishReason: "content_filter") and logs ok == false
        do {
            _ = try await backend.completeText(messages: [.user("nonstream content_filter")], lane: "summary")
            Issue.record("Expected truncatedResponse(finishReason: content_filter)")
        } catch let err as OpenAICompatibleBackendError {
            #expect(err == .truncatedResponse(finishReason: "content_filter"))
        }

        let logged = await collector.all()
        #expect(logged.count == 6)
        #expect(logged[0].ok == false)
        #expect(logged[1].ok == false)
        #expect(logged[2].ok == false)
        #expect(logged[3].ok == true)
        #expect(logged[4].ok == false)
        #expect(logged[5].ok == false)
    }
}
