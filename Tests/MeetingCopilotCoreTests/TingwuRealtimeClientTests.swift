import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("TingwuRealtimeClient")
struct TingwuRealtimeClientTests {
    // MARK: - Deterministic Mock WebSocket Transport

    private actor MockWSConnection: TingwuWebSocketConnection {
        var sentMessages: [TingwuWebSocketMessage] = []
        var closeCode: URLSessionWebSocketTask.CloseCode?
        private var inboundQueue: [Result<TingwuWebSocketMessage, Error>] = []
        private var receiveWaiter: CheckedContinuation<TingwuWebSocketMessage, Error>?
        private var closed = false
        var onSend: (@Sendable (TingwuWebSocketMessage, MockWSConnection) async -> Void)?

        init(onSend: (@Sendable (TingwuWebSocketMessage, MockWSConnection) async -> Void)? = nil) {
            self.onSend = onSend
        }

        func enqueueInbound(_ message: TingwuWebSocketMessage) {
            if let waiter = receiveWaiter {
                receiveWaiter = nil
                waiter.resume(returning: message)
            } else {
                inboundQueue.append(.success(message))
            }
        }

        func enqueueInboundError(_ error: Error) {
            if let waiter = receiveWaiter {
                receiveWaiter = nil
                waiter.resume(throwing: error)
            } else {
                inboundQueue.append(.failure(error))
            }
        }

        func send(_ message: TingwuWebSocketMessage) async throws {
            guard !closed else {
                throw NSError(domain: "MockWS", code: -1, userInfo: [NSLocalizedDescriptionKey: "Closed"])
            }
            sentMessages.append(message)
            if let onSend {
                await onSend(message, self)
            }
        }

        func receive() async throws -> TingwuWebSocketMessage {
            if !inboundQueue.isEmpty {
                return try inboundQueue.removeFirst().get()
            }
            if closed {
                throw NSError(domain: "MockWS", code: -2, userInfo: [NSLocalizedDescriptionKey: "EOF"])
            }
            return try await withCheckedThrowingContinuation { continuation in
                self.receiveWaiter = continuation
            }
        }

        func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async {
            closed = true
            closeCode = code
            if let waiter = receiveWaiter {
                receiveWaiter = nil
                waiter.resume(throwing: NSError(domain: "MockWS", code: -2, userInfo: [NSLocalizedDescriptionKey: "Closed"]))
            }
        }

        func snapshotSent() -> [TingwuWebSocketMessage] {
            sentMessages
        }
    }

    private actor MockWSTransport: TingwuWebSocketTransport {
        let connection: MockWSConnection
        private(set) var connectedURLs: [URL] = []

        init(connection: MockWSConnection) {
            self.connection = connection
        }

        func connect(url: URL) async throws -> any TingwuWebSocketConnection {
            connectedURLs.append(url)
            return connection
        }
    }

    // MARK: - Zero-Cookie Config & StartTranscription JSON

    @Test("Zero-cookie URLSessionConfiguration disables cookies, cache, and custom headers")
    func zeroCookieSessionConfiguration() {
        let config = URLSessionTingwuWebSocketTransport.makeZeroCookieSessionConfiguration()
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.httpAdditionalHeaders == nil)
    }

    @Test("Builds valid NLS SpeechTranscriber StartTranscription JSON with appkey extraction")
    func startTranscriptionJSONFormat() throws {
        let urlWithAppKey = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=abc&appkey=myKey123")!
        #expect(TingwuRealtimeClient.resolveAppKey(for: urlWithAppKey) == "myKey123")

        let urlWithMCOnly = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=tokenXYZ")!
        #expect(TingwuRealtimeClient.resolveAppKey(for: urlWithMCOnly) == nil)

        let plainURL = URL(string: "wss://nls-gateway.aliyuncs.com/ws/v1")!
        #expect(TingwuRealtimeClient.resolveAppKey(for: plainURL) == "default")

        let taskId = TingwuRealtimeClient.makeHex32()
        #expect(taskId.count == 32)
        let jsonStr = try TingwuRealtimeClient.makeStartTranscriptionJSON(
            taskId: taskId,
            appKey: TingwuRealtimeClient.resolveAppKey(for: urlWithAppKey)
        )
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(jsonStr.utf8))
        let header = decoded["header"]?.objectValue
        let payload = decoded["payload"]?.objectValue

        #expect(header?["namespace"]?.stringValue == "SpeechTranscriber")
        #expect(header?["name"]?.stringValue == "StartTranscription")
        #expect(header?["task_id"]?.stringValue == taskId)
        #expect(header?["message_id"]?.stringValue?.count == 32)
        #expect(header?["appkey"]?.stringValue == "myKey123")

        #expect(payload?["format"]?.stringValue == "pcm")
        #expect(payload?["sample_rate"]?.intValue == 16_000)
        #expect(payload?["enable_intermediate_result"]?.boolValue == true)
        #expect(payload?["enable_punctuation_prediction"]?.boolValue == true)
        #expect(payload?["enable_inverse_text_normalization"]?.boolValue == true)
        #expect(payload?["max_sentence_silence"]?.intValue == 800)
    }

    // MARK: - Event Parsing

    @Test("Parses TranscriptionStarted, SentenceBegin, TranscriptionResultChanged, SentenceEnd (string & int speaker_id), Completed, TaskFailed")
    func parsesInboundTingwuEvents() {
        let started = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"namespace":"SpeechTranscriber","name":"TranscriptionStarted","status":20000000,"status_text":"Gateway:SUCCESS:Success.","task_id":"t123","message_id":"m1"}}"#
        )
        #expect(started == .started(taskId: "t123"))

        let begin = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"name":"SentenceBegin","status":20000000},"payload":{"index":1,"time":320}}"#
        )
        #expect(begin == .sentenceBegin(index: 1, timeMs: 320))

        // TranscriptionResultChanged with int speaker_id inside stash_result
        let interStash = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":1,"time":950,"result":"我们来看下缓存","stash_result":{"speaker_id":2,"text":"我们来看下缓存"}}}"#
        )
        #expect(interStash == .intermediateResult(index: 1, text: "我们来看下缓存", timeMs: 950, speakerId: "2"))

        // SentenceEnd with string speaker_id
        let endStr = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":320,"time":2450,"result":"我们来看下缓存穿透问题。","speaker_id":"1","confidence":0.96}}"#
        )
        #expect(endStr == .sentenceEnd(
            index: 1,
            text: "我们来看下缓存穿透问题。",
            beginTimeMs: 320,
            endTimeMs: 2450,
            speakerId: "1",
            confidence: 0.96
        ))

        // SentenceEnd with integer speaker_id
        let endInt = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":2600,"time":4100,"result":"可以用布隆过滤器。","speaker_id":2}}"#
        )
        #expect(endInt == .sentenceEnd(
            index: 2,
            text: "可以用布隆过滤器。",
            beginTimeMs: 2600,
            endTimeMs: 4100,
            speakerId: "2",
            confidence: nil
        ))

        let completed = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"name":"TranscriptionCompleted","status":20000000}}"#
        )
        #expect(completed == .completed)

        let failed = TingwuRealtimeClient.parseServerMessage(
            #"{"header":{"name":"TaskFailed","status":43040001,"status_text":"Quota exceeded"}}"#
        )
        #expect(failed == .failed(status: 43040001, message: "Quota exceeded"))
    }

    // MARK: - 1024B Int16 PCM Framing & Stop Drain

    @Test("Frames Float32 audio into strict 1024-byte Int16 PCM frames, flushes remainder, and drains final SentenceEnd on StopTranscription")
    func strict1024BytePCMFramingAndStopDrain() async throws {
        // Verify clamping and Int16 Little-Endian encoding
        let pcmEdge = TingwuRealtimeClient.float32ToInt16PCM([0.0, 1.5, -1.5, Float.nan])
        #expect(pcmEdge.count == 8)
        let samples16 = pcmEdge.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        #expect(Int16(littleEndian: samples16[0]) == 0)
        #expect(Int16(littleEndian: samples16[1]) == Int16.max)
        #expect(Int16(littleEndian: samples16[2]) == -Int16.max)
        #expect(Int16(littleEndian: samples16[3]) == 0)

        let mockConn = MockWSConnection { msg, conn in
            if case .text(let txt) = msg {
                if txt.contains(#""name":"StartTranscription""#) {
                    await conn.enqueueInbound(.text(
                        #"{"header":{"namespace":"SpeechTranscriber","name":"TranscriptionStarted","status":20000000,"task_id":"task-001"}}"#
                    ))
                } else if txt.contains(#""name":"StopTranscription""#) {
                    // Emit a final SentenceEnd right before TranscriptionCompleted to verify drain ordering!
                    await conn.enqueueInbound(.text(
                        #"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":100,"time":1600,"result":"尾句完整保留。","speaker_id":1}}"#
                    ))
                    await conn.enqueueInbound(.text(
                        #"{"header":{"name":"TranscriptionCompleted","status":20000000}}"#
                    ))
                }
            }
        }
        let transport = MockWSTransport(connection: mockConn)
        let client = TingwuRealtimeClient(transport: transport)

        actor EventRecorder {
            var events: [TingwuRealtimeEvent] = []
            func append(_ e: TingwuRealtimeEvent) { events.append(e) }
            func all() -> [TingwuRealtimeEvent] { events }
        }
        let recorder = EventRecorder()

        let joinURL = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=live_test")!
        try await client.connectAndStart(joinURL: joinURL, timeoutSeconds: 3.0) { event in
            await recorder.append(event)
        }
        #expect(await client.isConnected)
        #expect(await client.isStarted)
        #expect(await transport.connectedURLs == [joinURL])

        // Send 1300 Float32 samples = 2600 Int16 bytes -> MUST emit two exact 1024B binary frames, holding 552B buffered!
        let audio = [Float](repeating: 0.25, count: 1300)
        try await client.sendAudio(samples: audio)

        let sentBeforeStop = await mockConn.snapshotSent()
        let binaryBeforeStop = sentBeforeStop.compactMap { msg -> Data? in
            if case .binary(let d) = msg { return d }
            return nil
        }
        #expect(binaryBeforeStop.count == 2)
        #expect(binaryBeforeStop[0].count == 1024)
        #expect(binaryBeforeStop[1].count == 1024)

        // Stop flushes remaining 552B frame, sends StopTranscription, and drains late SentenceEnd + Completed!
        await client.stop(drainTimeoutSeconds: 2.0)

        let sentAll = await mockConn.snapshotSent()
        let binaryAll = sentAll.compactMap { msg -> Data? in
            if case .binary(let d) = msg { return d }
            return nil
        }
        let textAll = sentAll.compactMap { msg -> String? in
            if case .text(let t) = msg { return t }
            return nil
        }

        #expect(binaryAll.count == 3)
        #expect(binaryAll[2].count == 552)
        #expect(textAll.count == 2)
        #expect(textAll[0].contains(#""name":"StartTranscription""#))
        #expect(textAll[1].contains(#""name":"StopTranscription""#))

        let events = await recorder.all()
        #expect(events.contains(.started(taskId: "task-001")))
        #expect(events.contains(.sentenceEnd(index: 1, text: "尾句完整保留。", beginTimeMs: 100, endTimeMs: 1600, speakerId: "1", confidence: nil)))
        #expect(events.contains(.completed))
        #expect(await mockConn.closeCode == .normalClosure)
    }

    @Test("Throws TingwuRealtimeError.taskFailed when server rejects StartTranscription")
    func failsCleanlyOnTaskFailedDuringHandshake() async {
        let mockConn = MockWSConnection { msg, conn in
            if case .text(let txt) = msg, txt.contains(#""name":"StartTranscription""#) {
                await conn.enqueueInbound(.text(
                    #"{"header":{"name":"TaskFailed","status":43040001,"status_text":"Invalid mc token"}}"#
                ))
            }
        }
        let client = TingwuRealtimeClient(transport: MockWSTransport(connection: mockConn))
        let joinURL = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=expired")!

        do {
            try await client.connectAndStart(joinURL: joinURL, timeoutSeconds: 2.0) { _ in }
            Issue.record("Expected TingwuRealtimeError.taskFailed")
        } catch let err as TingwuRealtimeError {
            #expect(err == .taskFailed(status: 43040001, message: "Invalid mc token"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await !client.isConnected)
    }

    @Test("Batch 1: TingwuRealtimeError.invalidJoinURL and redactURLForDisplay strip query tokens and fragments")
    func invalidJoinURLRedactsQueryTokensAndFragments() {
        let signedURL = "https://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?token=supersecret&mc=private123#anchor"
        let err = TingwuRealtimeError.invalidJoinURL(signedURL)
        let desc = err.errorDescription ?? ""

        #expect(desc.contains("https://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1"))
        #expect(!desc.contains("supersecret"))
        #expect(!desc.contains("private123"))
        #expect(!desc.contains("token="))
        #expect(!desc.contains("anchor"))

        // Unparseable URL still strips from '?' onward
        let malformed = "ws://bad host/path?token=supersecret#frag"
        let redactedMalformed = TingwuRealtimeClient.redactURLForDisplay(malformed)
        #expect(redactedMalformed == "ws://bad host/path")
        #expect(!redactedMalformed.contains("supersecret"))

        // Userinfo credentials are also stripped
        let withCreds = "wss://user:pass@tingwu.example.com/ws/v1?token=supersecret"
        let redactedCreds = TingwuRealtimeClient.redactURLForDisplay(withCreds)
        #expect(redactedCreds == "wss://tingwu.example.com/ws/v1")
        #expect(!redactedCreds.contains("pass"))
    }

    // MARK: - Batch 2.1: Handshake Cancellation, Send/Stop Serialization & Single-Shot Failed

    @Test("Batch 2.1: Task cancellation during waitForStartConfirmation unblocks immediately and closes WS")
    func waitForStartConfirmationCancellationUnblocksImmediately() async {
        // Mock server never responds to StartTranscription.
        let silentConn = MockWSConnection()
        let client = TingwuRealtimeClient(transport: MockWSTransport(connection: silentConn))
        let joinURL = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=hang_test")!

        let t0 = ProcessInfo.processInfo.systemUptime
        let connectTask = Task {
            try await client.connectAndStart(joinURL: joinURL, timeoutSeconds: 30.0) { _ in }
        }

        // Wait briefly so StartTranscription has been sent and client is waiting for handshake confirmation.
        try? await Task.sleep(nanoseconds: 30_000_000)
        connectTask.cancel()

        do {
            try await connectTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        #expect(elapsed < 1.5)
        #expect(await !client.isConnected)
        #expect(await silentConn.closeCode == .goingAway)
    }

    @Test("Batch 2.1: Serializes sendPCMBytes vs stop (zero PCM after StopTranscription) and concurrent stop() awaits drain")
    func stopAndSendPCMBytesSerializationAndConcurrentStopDrain() async throws {
        actor GateState {
            var delayedFirstBinary = false
            var completedDelivered = false
            func shouldDelayBinary() -> Bool {
                if !delayedFirstBinary {
                    delayedFirstBinary = true
                    return true
                }
                return false
            }
            func markCompletedDelivered() {
                completedDelivered = true
            }
        }
        let gate = GateState()

        let mockConn = MockWSConnection { msg, conn in
            switch msg {
            case .text(let txt):
                if txt.contains(#""name":"StartTranscription""#) {
                    await conn.enqueueInbound(.text(
                        #"{"header":{"namespace":"SpeechTranscriber","name":"TranscriptionStarted","status":20000000,"task_id":"task-ser"}}"#
                    ))
                } else if txt.contains(#""name":"StopTranscription""#) {
                    // Delay completion drain so concurrent stop() callers must wait for the full drain!
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    await conn.enqueueInbound(.text(
                        #"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":0,"time":1000,"result":"排空尾句"}}"#
                    ))
                    await conn.enqueueInbound(.text(
                        #"{"header":{"name":"TranscriptionCompleted","status":20000000}}"#
                    ))
                }
            case .binary:
                if await gate.shouldDelayBinary() {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        }

        let client = TingwuRealtimeClient(transport: MockWSTransport(connection: mockConn))
        let joinURL = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=serialize")!
        try await client.connectAndStart(joinURL: joinURL, timeoutSeconds: 3.0) { event in
            if case .completed = event {
                await gate.markCompletedDelivered()
            }
        }

        // Kick off a multi-frame send (3 * 1024B) whose first binary frame stalls briefly.
        let inFlightSend = Task {
            try await client.sendPCMBytes(Data(repeating: 0x11, count: 3072))
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Start primary stop() while first frame is mid-send.
        let stopTask1 = Task {
            await client.stop(drainTimeoutSeconds: 2.0)
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Concurrent stop() MUST wait for the same in-flight drain completion (not return early!).
        let stopTask2 = Task<Bool, Never> {
            await client.stop(drainTimeoutSeconds: 2.0)
            return await gate.completedDelivered
        }

        // Calling sendPCMBytes while stopping MUST be a safe no-op (no throw, no 0x22 bytes sent).
        try await client.sendPCMBytes(Data(repeating: 0x22, count: 2048))

        try await inFlightSend.value
        await stopTask1.value
        let secondStopSawCompletedDrain = await stopTask2.value
        #expect(secondStopSawCompletedDrain == true)

        let sent = await mockConn.snapshotSent()
        let stopIdx = sent.firstIndex { msg in
            if case .text(let t) = msg, t.contains(#""name":"StopTranscription""#) { return true }
            return false
        }
        #expect(stopIdx != nil)
        if let stopIdx {
            let binaryAfterStop = sent[(stopIdx + 1)...].filter { msg in
                if case .binary = msg { return true }
                return false
            }
            #expect(binaryAfterStop.isEmpty)
        }

        // Verify no late 0x22 bytes ever hit the wire.
        let leakedLateFrames = sent.filter { msg in
            if case .binary(let data) = msg {
                return data.contains(0x22)
            }
            return false
        }
        #expect(leakedLateFrames.isEmpty)
    }

    @Test("Batch 2.1: WS .failed event followed by receive EOF fires failed event only once")
    func failedEventSingleShotReporting() async throws {
        let mockConn = MockWSConnection { msg, conn in
            if case .text(let txt) = msg, txt.contains(#""name":"StartTranscription""#) {
                await conn.enqueueInbound(.text(
                    #"{"header":{"namespace":"SpeechTranscriber","name":"TranscriptionStarted","status":20000000,"task_id":"task-fail-once"}}"#
                ))
            }
        }
        let client = TingwuRealtimeClient(transport: MockWSTransport(connection: mockConn))

        actor FailureCounter {
            private(set) var failedEvents: [TingwuRealtimeEvent] = []
            func record(_ event: TingwuRealtimeEvent) {
                if case .failed = event {
                    failedEvents.append(event)
                }
            }
        }
        let counter = FailureCounter()

        let joinURL = URL(string: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?mc=fail_once")!
        try await client.connectAndStart(joinURL: joinURL, timeoutSeconds: 3.0) { event in
            await counter.record(event)
        }

        // Server sends TaskFailed AND immediately drops the socket.
        await mockConn.enqueueInbound(.text(
            #"{"header":{"name":"TaskFailed","status":43040002,"status_text":"Session expired"}}"#
        ))
        await mockConn.enqueueInboundError(NSError(domain: "MockWS", code: -99, userInfo: [NSLocalizedDescriptionKey: "Socket reset"]))
        try await Task.sleep(nanoseconds: 80_000_000)

        await client.stop(drainTimeoutSeconds: 0.2)

        let failures = await counter.failedEvents
        #expect(failures.count == 1)
        #expect(failures.first == .failed(status: 43040002, message: "Session expired"))
    }
}
