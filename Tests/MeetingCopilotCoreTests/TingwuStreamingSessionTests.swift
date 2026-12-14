import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("TingwuStreamingSession")
struct TingwuStreamingSessionTests {
    // MARK: - Controlled Mock WebSocket Hub

    private actor ScriptedWSConnection: TingwuWebSocketConnection {
        let url: URL
        private var queue: [TingwuWebSocketMessage] = []
        private var waiter: CheckedContinuation<TingwuWebSocketMessage, Error>?
        private var closed = false
        private(set) var binaryBytesSent: Int = 0
        private(set) var receivedStop = false

        init(url: URL) {
            self.url = url
        }

        func push(_ text: String) {
            let msg = TingwuWebSocketMessage.text(text)
            if let w = waiter {
                waiter = nil
                w.resume(returning: msg)
            } else {
                queue.append(msg)
            }
        }

        func send(_ message: TingwuWebSocketMessage) async throws {
            guard !closed else {
                throw NSError(domain: "ScriptedWS", code: -1)
            }
            switch message {
            case .text(let txt):
                if txt.contains(#""name":"StartTranscription""#) {
                    push(#"{"header":{"name":"TranscriptionStarted","status":20000000,"task_id":"\#(url.lastPathComponent)"}}"#)
                } else if txt.contains(#""name":"StopTranscription""#) {
                    receivedStop = true
                    push(#"{"header":{"name":"TranscriptionCompleted","status":20000000}}"#)
                }
            case .binary(let data):
                binaryBytesSent += data.count
            }
        }

        func receive() async throws -> TingwuWebSocketMessage {
            if !queue.isEmpty {
                return queue.removeFirst()
            }
            if closed {
                throw NSError(domain: "ScriptedWS", code: -2)
            }
            return try await withCheckedThrowingContinuation { continuation in
                self.waiter = continuation
            }
        }

        func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async {
            closed = true
            if let w = waiter {
                waiter = nil
                w.resume(throwing: NSError(domain: "ScriptedWS", code: -2))
            }
        }
    }

    private actor ScriptedWSTransport: TingwuWebSocketTransport {
        private var connectionsByURL: [String: ScriptedWSConnection] = [:]
        private(set) var orderedConnections: [ScriptedWSConnection] = []

        func connect(url: URL) async throws -> any TingwuWebSocketConnection {
            let conn = ScriptedWSConnection(url: url)
            connectionsByURL[url.absoluteString] = conn
            orderedConnections.append(conn)
            return conn
        }

        func connection(for urlString: String) -> ScriptedWSConnection? {
            connectionsByURL[urlString]
        }

        func allConnections() -> [ScriptedWSConnection] {
            orderedConnections
        }
    }

    private actor MockTicketProvider: TingwuTicketProviding {
        private var counter = 0
        private(set) var mintCounts: [Int] = []
        private(set) var finishedTickets: [(ticket: TingwuSessionTicket, durationSec: Int)] = []
        private(set) var deletedTickets: [TingwuSessionTicket] = []

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] {
            mintCounts.append(count)
            var out: [TingwuSessionTicket] = []
            for _ in 0..<count {
                counter += 1
                let idx = counter
                out.append(TingwuSessionTicket(
                    minutesId: "min_\(idx)",
                    noteId: "note_\(idx)",
                    taskId: "task_\(idx)",
                    materialId: "mat_\(idx)",
                    meetingJoinUrl: "wss://tingwu.mock.local/api/ws/v1?mc=ticket_\(idx)"
                ))
            }
            return out
        }

        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {
            finishedTickets.append((ticket, durationSec))
        }

        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {
            deletedTickets.append(ticket)
        }

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            throw QianwenRecordError.invalidResponse("unused in streaming test")
        }
    }

    // MARK: - Formatting & Backward Compatibility

    @Test("formatTingwuSpeakerLabel respects dual vs micOnly rules and models preserve backward compatibility")
    func speakerLabelFormattingAndBackwardCompatibility() throws {
        // Dual + Me is ALWAYS nil ("我")
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "1", track: .me, recordingMode: .dual) == nil)
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "发言人2", track: .me, recordingMode: .dual) == nil)
        // Dual + Remote gets "对方·发言人N"
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "1", track: .remote, recordingMode: .dual) == "对方·发言人1")
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "发言人2", track: .remote, recordingMode: .dual) == "对方·发言人2")
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "Alice", track: .remote, recordingMode: .dual) == "对方·Alice")
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "  ", track: .remote, recordingMode: .dual) == nil)
        // MicOnly gets direct "发言人N"
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "1", track: .me, recordingMode: .micOnly) == "发言人1")
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: "2", track: .me, recordingMode: .micOnly) == "发言人2")
        #expect(TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: nil, track: .me, recordingMode: .micOnly) == nil)

        // Legacy TranscriptSegment without speakerLabel decodes cleanly
        let legacySegJSON = Data(#"{"attempts":1,"audioFile":"chunks/00001_remote.m4a","chunkId":"00001_remote","echoSuppressed":false,"endOffsetSec":10,"sequence":1,"speaker":"remote","startOffsetSec":2,"status":"done","text":"旧版数据","updatedAt":"2026-12-11T10:00:00Z"}"#.utf8)
        let decodedSeg = try MeetingCoding.makeDecoder().decode(TranscriptSegment.self, from: legacySegJSON)
        #expect(decodedSeg.speakerLabel == nil)
        #expect(decodedSeg.effectiveSpeakerDisplayName == "对方")

        // Legacy AppConfig without P1B Tingwu fields decodes cleanly with defaults
        let legacyConfigJSON = Data(#"{"asrProvider":"doubao"}"#.utf8)
        let decodedCfg = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: legacyConfigJSON)
        #expect(decodedCfg.asrStreamingBackend == .asrHub)
        #expect(decodedCfg.tingwuTicketSource == .auto)
        #expect(decodedCfg.tingwuAutoRolloverSeconds == 10_200)
        #expect(decodedCfg.tingwuOfficialJoinURL == "")

        // Legacy SessionMetadata without chapters/offlineRefinedAt/pendingRefinementMinutesId decodes cleanly
        let legacyMetaJSON = Data(#"{"sessionId":"s1","title":"Old","startedAt":"2026-12-11T10:00:00Z"}"#.utf8)
        let decodedMeta = try MeetingCoding.makeDecoder().decode(SessionMetadata.self, from: legacyMetaJSON)
        #expect(decodedMeta.chapters.isEmpty)
        #expect(decodedMeta.offlineRefinedAt == nil)
        #expect(decodedMeta.pendingRefinementMinutesId == nil)

        var metaWithPending = decodedMeta
        metaWithPending.pendingRefinementMinutesId = "min_pending_99"
        let roundTrippedMeta = try MeetingCoding.makeDecoder().decode(
            SessionMetadata.self,
            from: MeetingCoding.makeEncoder().encode(metaWithPending)
        )
        #expect(roundTrippedMeta.pendingRefinementMinutesId == "min_pending_99")
    }

    // MARK: - Dual Mode (2 Tickets, Remote Diarized, Me Hard-Labeled + EchoGuard)

    @Test("Dual mode mints 2 tickets, labels Remote as 对方·发言人N, keeps Me as 我 with EchoGuard active")
    func dualModeTwoTicketsDiarizationAndEchoGuard() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-tw-dual-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Dual Streaming Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            routeDetector: { .builtInSpeaker }
        )

        actor CaptureBox {
            var drafts: [LiveDraftCaption] = []
            var finals: [TranscriptSegment] = []
            func addDraft(_ d: LiveDraftCaption) { drafts.append(d) }
            func addFinal(_ s: TranscriptSegment) { finals.append(s) }
        }
        let box = CaptureBox()

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .dual,
            title: meta.title,
            echoGuardMode: .auto,
            onDraftUpdate: { draft in await box.addDraft(draft) },
            onFinalSegment: { _, seg in await box.addFinal(seg) }
        )

        #expect(await ticketProvider.mintCounts == [2])
        #expect(await streaming.activeTrackCount == 2)

        guard let remoteTicket = await streaming.activeTicket(for: .remote),
              let meTicket = await streaming.activeTicket(for: .me),
              let remoteConn = await transport.connection(for: remoteTicket.meetingJoinUrl),
              let meConn = await transport.connection(for: meTicket.meetingJoinUrl) else {
            Issue.record("Missing remote or me connections")
            return
        }

        // 1. Remote emits intermediate + final with speaker_id=1
        await remoteConn.push(#"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":1,"time":1000,"result":"我们讨论下缓存穿透","speaker_id":1}}"#)
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1000,"time":4500,"result":"我们讨论下缓存穿透与布隆过滤器。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 80_000_000)

        // 2. Me emits speaker bleed echo of remote at overlapping time (even with speaker_id="2" -> must stay "我" AND be echoSuppressed!)
        await meConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1200,"time":4600,"result":"我们讨论下缓存穿透与布隆过滤器","speaker_id":"2"}}"#)
        // 3. Me emits genuine distinct speech later -> must stay "我" and NOT echoSuppressed!
        await meConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":8000,"time":10500,"result":"我建议加一层本地短 TTL 缓存。","speaker_id":3}}"#)
        try await Task.sleep(nanoseconds: 120_000_000)

        await streaming.stop()

        let drafts = await box.drafts
        #expect(drafts.count == 1)
        #expect(drafts.first?.effectiveSpeakerDisplayName == "对方·发言人1")

        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        #expect(loaded.segments.count == 3)

        let remoteSeg = loaded.segments.first { $0.speaker == .remote }
        #expect(remoteSeg?.speakerLabel == "对方·发言人1")
        #expect(remoteSeg?.effectiveSpeakerDisplayName == "对方·发言人1")
        #expect(remoteSeg?.echoSuppressed == false)

        let echoSeg = loaded.segments.first { $0.speaker == .me && $0.text.contains("缓存穿透") }
        #expect(echoSeg?.speakerLabel == nil)
        #expect(echoSeg?.effectiveSpeakerDisplayName == "我")
        #expect(echoSeg?.echoSuppressed == true)

        let realMeSeg = loaded.segments.first { $0.speaker == .me && $0.text.contains("本地短 TTL") }
        #expect(realMeSeg?.speakerLabel == nil)
        #expect(realMeSeg?.effectiveSpeakerDisplayName == "我")
        #expect(realMeSeg?.echoSuppressed == false)

        // transcript.md renders "对方·发言人1" and "我", excluding echo-suppressed line
        let md = try String(contentsOf: loaded.directoryURL.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(md.contains("对方·发言人1"))
        #expect(md.contains("] 我**：我建议加一层本地短 TTL 缓存。"))

        // Both tickets finished on stop()
        let finished = await ticketProvider.finishedTickets
        #expect(finished.count == 2)
    }

    // MARK: - MicOnly Mode (1 Ticket, Multi-Speaker Diarized, EchoGuard Bypassed)

    @Test("MicOnly mode mints 1 ticket, labels speakers as 发言人1/发言人2, and bypasses EchoGuard")
    func micOnlySingleTicketMultiSpeakerNoEchoGuard() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-tw-mic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Offline Sharing",
            scenario: .offline,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            routeDetector: { .builtInSpeaker }
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            echoGuardMode: .on
        )

        #expect(await ticketProvider.mintCounts == [1])
        #expect(await streaming.activeTrackCount == 1)

        guard let micTicket = await streaming.activeTicket(for: .me),
              let micConn = await transport.connection(for: micTicket.meetingJoinUrl) else {
            Issue.record("Missing mic connection")
            return
        }

        await micConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":500,"time":3000,"result":"大家好欢迎来到线下分享。","speaker_id":"1"}}"#)
        await micConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":3200,"time":6000,"result":"谢谢主持人，我先介绍背景。","speaker_id":2}}"#)
        try await Task.sleep(nanoseconds: 100_000_000)

        await streaming.stop()

        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        #expect(loaded.segments.count == 2)
        #expect(loaded.segments[0].effectiveSpeakerDisplayName == "发言人1")
        #expect(loaded.segments[0].echoSuppressed == false)
        #expect(loaded.segments[1].effectiveSpeakerDisplayName == "发言人2")
        #expect(loaded.segments[1].echoSuppressed == false)

        let finished = await ticketProvider.finishedTickets
        #expect(finished.count == 1)
    }

    // MARK: - Seamless Silent Rollover (2h50m Limit Avoidance)

    @Test("Triggers background silent rollover at rolloverSeconds, preserves continuous timeline offset, and finishes old ticket")
    func silentRolloverSeamlessOffsetContinuity() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-tw-roll-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Long Marathon Meeting",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) }
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            initialOffsetSec: 0.0,
            rolloverSeconds: 0.2
        )

        guard let firstTicket = await streaming.activeTicket(for: .me),
              let conn1 = await transport.connection(for: firstTicket.meetingJoinUrl) else {
            Issue.record("Missing initial ticket/connection")
            return
        }

        // Sentence on generation 1 at 500ms -> startOffsetSec == 0.5
        await conn1.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":500,"time":2000,"result":"换票前的第一段发言。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 250_000_000) // exceed 0.2s rolloverSeconds

        // Push audio with batchEndOffsetSec = 10200.0 (2h50m mark) to trigger silent rollover
        let pcm = [Float](repeating: 0.1, count: 1024)
        await streaming.ingestPCM(track: .me, samples: pcm, batchEndOffsetSec: 10_200.0)

        // Wait for background rollover to complete
        for _ in 0..<30 {
            if await streaming.rolloverCount >= 1 { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }

        #expect(await streaming.rolloverCount == 1)
        #expect(await ticketProvider.mintCounts == [1, 1])

        guard let secondTicket = await streaming.activeTicket(for: .me),
              secondTicket.minutesId != firstTicket.minutesId,
              let conn2 = await transport.connection(for: secondTicket.meetingJoinUrl) else {
            Issue.record("Expected active ticket to rotate to second ticket")
            return
        }

        // Wait briefly for old ticket finish task to complete
        for _ in 0..<20 {
            if await ticketProvider.finishedTickets.contains(where: { $0.ticket.minutesId == firstTicket.minutesId }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(await ticketProvider.finishedTickets.contains(where: { $0.ticket.minutesId == firstTicket.minutesId }))
        #expect(await conn1.receivedStop == true)

        // Sentence on generation 2 starts at Tingwu relative time 1000ms -> must land at ~10201.0s!
        await conn2.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1000,"time":3500,"result":"换票后无缝衔接的第二段发言。","speaker_id":"2"}}"#)
        try await Task.sleep(nanoseconds: 100_000_000)

        await streaming.stop()

        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        #expect(loaded.segments.count == 2)
        #expect(abs(loaded.segments[0].startOffsetSec - 0.5) < 0.05)
        #expect(loaded.segments[1].startOffsetSec >= 10_200.9)
        #expect(loaded.segments[1].effectiveSpeakerDisplayName == "发言人2")

        // Both old and new tickets finished cleanly
        let finishedIds = Set(await ticketProvider.finishedTickets.map(\.ticket.minutesId))
        #expect(finishedIds.contains(firstTicket.minutesId))
        #expect(finishedIds.contains(secondTicket.minutesId))
    }

    // MARK: - F4 Regression: AudioPipeline Backpressure Isolation & TingwuStreamingSession Overflow Circuit Breaker

    @Test("F4: Blocking onLivePCM handler in AudioPipeline never blocks local VAD chunk emission or stop()")
    func f4AudioPipelineIsolatesBlockingLivePCMHandler() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f4-pipe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        actor ChunkCollector {
            private(set) var payloads: [AudioChunkPayload] = []
            func append(_ p: AudioChunkPayload) { payloads.append(p) }
        }
        let collector = ChunkCollector()

        let pipeline = AudioPipeline()
        var vadCfg = EnergyVADConfiguration()
        vadCfg.minSpeechDurationSec = 0.3
        vadCfg.minChunkBeforeSilenceSplitSec = 0.4
        vadCfg.silenceSplitDurationSec = 0.25
        let config = AudioPipelineConfiguration(
            recordingMode: .micOnly,
            captureEngine: .processTap,
            audioFormat: .aac,
            vadConfig: vadCfg
        )

        // Intentionally wedged onLivePCM handler that sleeps for 30s per call.
        try await pipeline.startWithoutHardware(
            chunksDirectory: tmpDir,
            config: config,
            onChunk: { payload in
                await collector.append(payload)
            },
            onLivePCM: { _, _, _ in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        )

        // Feed 0.6s speech + 0.4s silence (16 kHz mono Float32) -> must emit local VAD chunk immediately!
        let speech = (0..<9_600).map { i in Float(0.25 * sin(2.0 * Double.pi * 440.0 * Double(i) / 16_000.0)) }
        let silence = [Float](repeating: 0.0, count: 6_400)

        let t0 = ProcessInfo.processInfo.systemUptime
        await pipeline.ingest(batch: RawAudioFrameBatch(samples: speech, sampleRate: 16_000, channelCount: 1, isInterleaved: false), track: .me)
        await pipeline.ingest(batch: RawAudioFrameBatch(samples: silence, sampleRate: 16_000, channelCount: 1, isInterleaved: false), track: .me)
        let ingestElapsed = ProcessInfo.processInfo.systemUptime - t0
        #expect(ingestElapsed < 1.5)

        let tStop = ProcessInfo.processInfo.systemUptime
        await pipeline.stop()
        let stopElapsed = ProcessInfo.processInfo.systemUptime - tStop
        #expect(stopElapsed < 1.5)

        let emitted = await collector.payloads
        #expect(emitted.count >= 1)
        #expect(FileManager.default.fileExists(atPath: emitted[0].fileURL.path))
    }

    private actor StallingBinaryWSConnection: TingwuWebSocketConnection {
        let url: URL
        private var queue: [TingwuWebSocketMessage] = []
        private var receiveWaiter: CheckedContinuation<TingwuWebSocketMessage, Error>?
        private var closed = false

        init(url: URL) { self.url = url }

        func push(_ text: String) {
            let msg = TingwuWebSocketMessage.text(text)
            if let w = receiveWaiter {
                receiveWaiter = nil
                w.resume(returning: msg)
            } else {
                queue.append(msg)
            }
        }

        func send(_ message: TingwuWebSocketMessage) async throws {
            guard !closed else {
                throw NSError(domain: "StallingWS", code: -1)
            }
            switch message {
            case .text(let txt):
                if txt.contains(#""name":"StartTranscription""#) {
                    push(#"{"header":{"name":"TranscriptionStarted","status":20000000,"task_id":"stall"}}"#)
                } else {
                    // Simulate wedged socket on StopTranscription as well.
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                }
            case .binary:
                // Simulate wedged network socket under severe backpressure.
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }

        func receive() async throws -> TingwuWebSocketMessage {
            if !queue.isEmpty { return queue.removeFirst() }
            if closed { throw NSError(domain: "StallingWS", code: -2) }
            return try await withCheckedThrowingContinuation { self.receiveWaiter = $0 }
        }

        func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async {
            closed = true
            if let w = receiveWaiter {
                receiveWaiter = nil
                w.resume(throwing: NSError(domain: "StallingWS", code: -2))
            }
        }
    }

    private actor StallingWSTransport: TingwuWebSocketTransport {
        func connect(url: URL) async throws -> any TingwuWebSocketConnection {
            StallingBinaryWSConnection(url: url)
        }
    }

    @Test("F4: Sustained WS backpressure in TingwuStreamingSession triggers backpressureOverflow without blocking ingestPCM or stop()")
    func f4TingwuStreamingBackpressureCircuitBreakerAndFastStop() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f4-bp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Backpressure Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = StallingWSTransport()
        let ticketProvider = MockTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) }
        )

        actor ErrorCapture {
            private(set) var errors: [(SpeakerTrack, TingwuRealtimeError?)] = []
            func add(track: SpeakerTrack, error: Error) {
                errors.append((track, error as? TingwuRealtimeError))
            }
        }
        let errBox = ErrorCapture()

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            onStreamError: { track, error in
                await errBox.add(track: track, error: error)
            }
        )

        // Feed 110 PCM batches while the WS socket is stalled on batch #1.
        // Buffer holds 64 batches, threshold is >32 drops -> must return immediately & fire backpressureOverflow!
        let batch = [Float](repeating: 0.1, count: 1024)
        let t0 = ProcessInfo.processInfo.systemUptime
        for i in 0..<110 {
            await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: Double(i) * 0.1)
            if i == 0 {
                // Let sendTask dequeue batch #1 and enter stalled conn.send(...)
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        let ingestTotal = ProcessInfo.processInfo.systemUptime - t0
        #expect(ingestTotal < 1.5)

        let captured = await errBox.errors
        #expect(captured.count == 1)
        #expect(captured.first?.0 == .me)
        #expect(captured.first?.1 == .backpressureOverflow)

        // Also test calling stop() directly on a freshly started wedged WS never hangs.
        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title
        )
        await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.1)
        try await Task.sleep(nanoseconds: 30_000_000)
        let tStop = ProcessInfo.processInfo.systemUptime
        await streaming.stop(drainTimeoutSeconds: 0.2)
        let stopTotal = ProcessInfo.processInfo.systemUptime - tStop
        #expect(stopTotal < 1.2)
    }

    // MARK: - F5 Regression: Retroactive EchoGuard When Remote SentenceEnd Arrives After Me

    @Test("F5: Dual-track retroactive EchoGuard suppresses earlier echoed Me segment once late Remote arrives, while micOnly skips EchoGuard")
    func f5RetroactiveEchoGuardWhenRemoteArrivesLate() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f5-retro-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Retroactive EchoGuard Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            routeDetector: { .builtInSpeaker }
        )

        actor EmissionBox {
            private(set) var events: [TranscriptSegment] = []
            func append(_ s: TranscriptSegment) { events.append(s) }
        }
        let box = EmissionBox()

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .dual,
            title: meta.title,
            echoGuardMode: .auto,
            onFinalSegment: { _, seg in await box.append(seg) }
        )

        guard let remoteTicket = await streaming.activeTicket(for: .remote),
              let meTicket = await streaming.activeTicket(for: .me),
              let remoteConn = await transport.connection(for: remoteTicket.meetingJoinUrl),
              let meConn = await transport.connection(for: meTicket.meetingJoinUrl) else {
            Issue.record("Missing dual connections")
            return
        }

        // 1. Echoed `.me` SentenceEnd arrives FIRST (before `.remote` has arrived yet!).
        await meConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":2100,"time":5400,"result":"我们下周二上线灰度发布方案。","speaker_id":"1"}}"#)
        // 2. Genuine distinct `.me` speech at a different time window.
        await meConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":12000,"time":14500,"result":"我这边数据库迁移脚本已经准备好了。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 100_000_000)

        // Confirm echoed `.me` was initially emitted unsuppressed.
        let beforeRemote = await box.events
        #expect(beforeRemote.count == 2)
        #expect(beforeRemote.first(where: { $0.text.contains("灰度发布方案") })?.echoSuppressed == false)

        // 3. Late `.remote` SentenceEnd arrives in overlapping time window (±2.5s)!
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":2000,"time":5500,"result":"我们下周二上线灰度发布方案。","speaker_id":"2"}}"#)
        try await Task.sleep(nanoseconds: 120_000_000)

        await streaming.stop()

        // Verify onFinalSegment received a retroactive suppressed update for the echoed `.me` chunkId!
        let allEmitted = await box.events
        let echoedChunkId = beforeRemote.first(where: { $0.text.contains("灰度发布方案") })?.chunkId
        let retroactiveUpdate = allEmitted.last(where: { $0.chunkId == echoedChunkId })
        #expect(retroactiveUpdate?.echoSuppressed == true)

        // Verify SessionStore & transcript.md reflect echoSuppressed == true for the echoed `.me` segment!
        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        let persistedEcho = loaded.segments.first(where: { $0.chunkId == echoedChunkId })
        #expect(persistedEcho?.echoSuppressed == true)

        let persistedRealMe = loaded.segments.first(where: { $0.speaker == .me && $0.text.contains("数据库迁移脚本") })
        #expect(persistedRealMe?.echoSuppressed == false)

        let persistedRemote = loaded.segments.first(where: { $0.speaker == .remote })
        #expect(persistedRemote?.echoSuppressed == false)
        #expect(persistedRemote?.effectiveSpeakerDisplayName == "对方·发言人2")

        let md = try String(contentsOf: loaded.directoryURL.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(md.contains("对方·发言人2"))
        #expect(md.contains("数据库迁移脚本"))
        #expect(!md.contains("] 我**：我们下周二上线灰度发布方案"))
    }

    // MARK: - Batch 2.1: Dual-Track Failure Cleanup, OpenAPI Validation, Stall Watchdog & Final Watermarks

    private actor TrackedPartialFailWSConnection: TingwuWebSocketConnection {
        enum Behavior: Sendable {
            case succeedImmediately
            case failAfterDelay(UInt64)
            case hangHandshake
        }

        let url: URL
        let behavior: Behavior
        private var queue: [TingwuWebSocketMessage] = []
        private var waiter: CheckedContinuation<TingwuWebSocketMessage, Error>?
        private(set) var closed = false
        private(set) var closeCount = 0

        init(url: URL, behavior: Behavior) {
            self.url = url
            self.behavior = behavior
        }

        private func push(_ text: String) {
            let msg = TingwuWebSocketMessage.text(text)
            if let w = waiter {
                waiter = nil
                w.resume(returning: msg)
            } else {
                queue.append(msg)
            }
        }

        func send(_ message: TingwuWebSocketMessage) async throws {
            guard !closed else { throw NSError(domain: "PartialFailWS", code: -1) }
            if case .text(let txt) = message, txt.contains(#""name":"StartTranscription""#) {
                switch behavior {
                case .succeedImmediately:
                    push(#"{"header":{"name":"TranscriptionStarted","status":20000000,"task_id":"ok_track"}}"#)
                case .failAfterDelay(let delayNs):
                    if delayNs > 0 {
                        try? await Task.sleep(nanoseconds: delayNs)
                    }
                    push(#"{"header":{"name":"TaskFailed","status":43040099,"status_text":"Track 2 handshake rejected"}}"#)
                case .hangHandshake:
                    break
                }
            }
        }

        func receive() async throws -> TingwuWebSocketMessage {
            if !queue.isEmpty { return queue.removeFirst() }
            if closed { throw NSError(domain: "PartialFailWS", code: -2) }
            return try await withCheckedThrowingContinuation { self.waiter = $0 }
        }

        func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async {
            closed = true
            closeCount += 1
            if let w = waiter {
                waiter = nil
                w.resume(throwing: NSError(domain: "PartialFailWS", code: -2))
            }
        }
    }

    private actor TrackedPartialFailWSTransport: TingwuWebSocketTransport {
        let track1Behavior: TrackedPartialFailWSConnection.Behavior
        let track2Behavior: TrackedPartialFailWSConnection.Behavior
        private(set) var connections: [TrackedPartialFailWSConnection] = []

        init(
            track1Behavior: TrackedPartialFailWSConnection.Behavior,
            track2Behavior: TrackedPartialFailWSConnection.Behavior
        ) {
            self.track1Behavior = track1Behavior
            self.track2Behavior = track2Behavior
        }

        func connect(url: URL) async throws -> any TingwuWebSocketConnection {
            let isFirstTrack = url.absoluteString.contains("ticket_1")
            let behavior = isFirstTrack ? track1Behavior : track2Behavior
            let conn = TrackedPartialFailWSConnection(url: url, behavior: behavior)
            connections.append(conn)
            return conn
        }
    }

    @Test("Batch 2.1: Dual-track startup failure on track 2 cleanly aborts already-connected or hanging track 1 with 0 leaked clients")
    func dualTrackConnectFailureAbortsSiblingWithZeroLeaks() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-dual-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Dual Failure Cleanup Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        // Scenario A: Track 1 connects immediately, Track 2 fails 40ms later -> Track 1 MUST be aborted & closed!
        let transportA = TrackedPartialFailWSTransport(
            track1Behavior: .succeedImmediately,
            track2Behavior: .failAfterDelay(40_000_000)
        )
        let ticketsA = MockTicketProvider()
        let streamingA = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketsA,
            clientFactory: { TingwuRealtimeClient(transport: transportA) }
        )

        do {
            try await streamingA.start(
                sessionId: meta.sessionId,
                recordingMode: .dual,
                title: meta.title,
                handshakeTimeoutSeconds: 5.0
            )
            Issue.record("Expected dual startup to fail when track 2 rejects handshake")
        } catch let err as TingwuRealtimeError {
            #expect(err == .taskFailed(status: 43040099, message: "Track 2 handshake rejected"))
        }

        #expect(await !streamingA.running)
        #expect(await streamingA.activeTrackCount == 0)
        let connsA = await transportA.connections
        #expect(connsA.count == 2)
        for conn in connsA {
            #expect(await conn.closed == true)
        }
        #expect(await ticketsA.deletedTickets.count == 2)

        // Scenario B: Track 1 hangs on handshake (30s timeout), Track 2 fails fast -> Track 1 cancels immediately with 0 leaks!
        let transportB = TrackedPartialFailWSTransport(
            track1Behavior: .hangHandshake,
            track2Behavior: .failAfterDelay(20_000_000)
        )
        let ticketsB = MockTicketProvider()
        let streamingB = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketsB,
            clientFactory: { TingwuRealtimeClient(transport: transportB) }
        )

        let t0 = ProcessInfo.processInfo.systemUptime
        do {
            try await streamingB.start(
                sessionId: meta.sessionId,
                recordingMode: .dual,
                title: meta.title,
                handshakeTimeoutSeconds: 30.0
            )
            Issue.record("Expected dual startup to fail quickly when track 2 fails and track 1 hangs")
        } catch let err as TingwuRealtimeError {
            #expect(err == .taskFailed(status: 43040099, message: "Track 2 handshake rejected"))
        }
        let elapsedB = ProcessInfo.processInfo.systemUptime - t0
        #expect(elapsedB < 1.5)
        let connsB = await transportB.connections
        #expect(connsB.count == 2)
        for conn in connsB {
            #expect(await conn.closed == true)
        }
        #expect(await ticketsB.deletedTickets.count == 2)
    }

    @Test("Batch 2.1: Official OpenAPI dual mode rejects single or duplicate Join URL and accepts two distinct URLs")
    func officialOpenAPISingleURLRejectedInDualMode() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-openapi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "OpenAPI Validation Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_openapi"
        )

        let transport = ScriptedWSTransport()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: nil,
            clientFactory: { TingwuRealtimeClient(transport: transport) }
        )

        // 1. Single Join URL in `.dual` mode MUST fail fast with descriptive message and open 0 connections.
        do {
            try await streaming.start(
                sessionId: meta.sessionId,
                recordingMode: .dual,
                title: meta.title,
                backendKind: .tingwuOpenAPI,
                officialJoinURL: "wss://tingwu.mock.local/api/ws/v1?mc=only_one"
            )
            Issue.record("Expected single OpenAPI URL to be rejected in .dual mode")
        } catch let err as TingwuRealtimeError {
            #expect(err == .protocolError("官方听悟 OpenAPI 双轨模式需提供两条独立 MeetingJoinUrl（以逗号或换行分隔），或切换为「纯麦克风单轨」"))
        }
        #expect(await transport.allConnections().isEmpty)

        // 2. Duplicate identical Join URLs in `.dual` mode are also rejected.
        do {
            try await streaming.start(
                sessionId: meta.sessionId,
                recordingMode: .dual,
                title: meta.title,
                backendKind: .tingwuOpenAPI,
                officialJoinURL: "wss://tingwu.mock.local/api/ws/v1?mc=same, wss://tingwu.mock.local/api/ws/v1?mc=same"
            )
            Issue.record("Expected duplicate OpenAPI URLs to be rejected in .dual mode")
        } catch let err as TingwuRealtimeError {
            #expect(err == .protocolError("官方听悟 OpenAPI 双轨模式需提供两条独立 MeetingJoinUrl（以逗号或换行分隔），或切换为「纯麦克风单轨」"))
        }
        #expect(await transport.allConnections().isEmpty)

        // 3. Two distinct newline-separated Join URLs succeed in `.dual` mode.
        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .dual,
            title: meta.title,
            backendKind: .tingwuOpenAPI,
            officialJoinURL: "wss://tingwu.mock.local/api/ws/v1?mc=track_remote\nwss://tingwu.mock.local/api/ws/v1?mc=track_me"
        )
        #expect(await streaming.activeTrackCount == 2)
        #expect(await transport.allConnections().count == 2)
        await streaming.stop()
    }

    @Test("Batch 2.1: Stream stall watchdog emits protocolError when PCM flows without transcript events and resets on transcript")
    func streamStallWatchdogTriggersAndResetsOnTranscript() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-stall-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Stall Watchdog Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        actor ErrorBox {
            private(set) var items: [(SpeakerTrack, TingwuRealtimeError?)] = []
            func append(_ track: SpeakerTrack, _ err: Error) {
                items.append((track, err as? TingwuRealtimeError))
            }
        }

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let errBox = ErrorBox()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            stallWatchdogSeconds: 0.15
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            onStreamError: { track, err in
                await errBox.append(track, err)
            }
        )
        guard let ticket = await streaming.activeTicket(for: .me),
              let conn = await transport.connection(for: ticket.meetingJoinUrl) else {
            Issue.record("Missing connection")
            return
        }

        let batch = [Float](repeating: 0.15, count: 1024)

        // 1. Feed PCM, wait 90ms (< 150ms), receive intermediate event -> watchdog MUST reset!
        await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.1)
        try await Task.sleep(nanoseconds: 90_000_000)
        await conn.push(#"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":1,"time":100,"result":"正在识别"}}"#)
        try await Task.sleep(nanoseconds: 40_000_000)
        // Next PCM starts a fresh unanswered window; another 80ms (< 150ms) MUST NOT trigger stall.
        await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.2)
        try await Task.sleep(nanoseconds: 80_000_000)
        await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.3)
        #expect(await errBox.items.isEmpty)

        // 2. Now let >= 150ms elapse with zero transcript events while PCM keeps flowing -> MUST trigger stall error ONCE!
        try await Task.sleep(nanoseconds: 120_000_000)
        await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.5)
        await streaming.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.6)

        let captured = await errBox.items
        #expect(captured.count == 1)
        #expect(captured.first?.0 == .me)
        #expect(captured.first?.1 == .protocolError("云端听悟流式转写长时间无响应（0s），已触发自动降级补转"))

        await streaming.stop()

        // 3. stallWatchdogSeconds == 0 disables the watchdog completely.
        let disabledBox = ErrorBox()
        let disabledSession = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            stallWatchdogSeconds: 0
        )
        try await disabledSession.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            onStreamError: { track, err in
                await disabledBox.append(track, err)
            }
        )
        await disabledSession.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.1)
        try await Task.sleep(nanoseconds: 100_000_000)
        await disabledSession.ingestPCM(track: .me, samples: batch, batchEndOffsetSec: 0.2)
        #expect(await disabledBox.items.isEmpty)
        await disabledSession.stop()
    }

    @Test("Stall watchdog ignores silence and brief noise bursts, and resets on SentenceBegin")
    func streamStallWatchdogIgnoresSilenceAndResetsOnSentenceBegin() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-stall-silence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Stall Watchdog Silence Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        actor ErrorBox {
            private(set) var items: [(SpeakerTrack, TingwuRealtimeError?)] = []
            func append(_ track: SpeakerTrack, _ err: Error) {
                items.append((track, err as? TingwuRealtimeError))
            }
        }

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let errBox = ErrorBox()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            stallWatchdogSeconds: 0.12,
            stallWatchdogMinSpeechRMS: 0.012,
            stallWatchdogMinSpeechDurationSeconds: 0.15
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            onStreamError: { track, err in
                await errBox.append(track, err)
            }
        )
        guard let ticket = await streaming.activeTicket(for: .me),
              let conn = await transport.connection(for: ticket.meetingJoinUrl) else {
            Issue.record("Missing connection")
            return
        }

        let silenceBatch = [Float](repeating: 0.002, count: 1600) // RMS 0.002 < 0.012, 100ms
        let speechBatch = [Float](repeating: 0.15, count: 1600)   // RMS 0.15 >= 0.012, 100ms

        // 1. Continuous silence longer than watchdog window MUST NOT trigger stall.
        await streaming.ingestPCM(track: .me, samples: silenceBatch, batchEndOffsetSec: 0.1)
        try await Task.sleep(nanoseconds: 160_000_000)
        await streaming.ingestPCM(track: .me, samples: silenceBatch, batchEndOffsetSec: 0.3)
        #expect(await errBox.items.isEmpty)

        // 2. A single brief noise/speech burst (0.10s < required 0.12s) followed by silence MUST NOT trigger stall.
        await streaming.ingestPCM(track: .me, samples: speechBatch, batchEndOffsetSec: 0.4)
        try await Task.sleep(nanoseconds: 160_000_000)
        await streaming.ingestPCM(track: .me, samples: silenceBatch, batchEndOffsetSec: 0.6)
        #expect(await errBox.items.isEmpty)

        // 3. SentenceBegin resets the unanswered speech window.
        await conn.push(#"{"header":{"name":"SentenceBegin","status":20000000},"payload":{"index":1,"time":500}}"#)
        try await Task.sleep(nanoseconds: 40_000_000)
        await streaming.ingestPCM(track: .me, samples: speechBatch, batchEndOffsetSec: 0.7)
        try await Task.sleep(nanoseconds: 60_000_000)
        await streaming.ingestPCM(track: .me, samples: speechBatch, batchEndOffsetSec: 0.8)
        #expect(await errBox.items.isEmpty)

        // 4. Sustained speech exceeding both wall-clock watchdog (>= 0.12s) and speech duration (>= 0.12s) triggers stall.
        try await Task.sleep(nanoseconds: 90_000_000)
        await streaming.ingestPCM(track: .me, samples: speechBatch, batchEndOffsetSec: 0.9)
        let captured = await errBox.items
        #expect(captured.count == 1)
        #expect(captured.first?.0 == .me)

        await streaming.stop()
    }

    @Test("Batch 2.1: lastFinalEndOffsets accurately tracks monotonic per-track SentenceEnd watermarks and persists across stop()")
    func lastFinalEndOffsetsReportsPerTrackWatermarks() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-wm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Watermark Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedWSTransport()
        let ticketProvider = MockTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            routeDetector: { .builtInSpeaker }
        )

        #expect(await streaming.lastFinalEndOffsets().isEmpty)

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .dual,
            title: meta.title,
            initialOffsetSec: 10.0
        )

        guard let remoteTicket = await streaming.activeTicket(for: .remote),
              let meTicket = await streaming.activeTicket(for: .me),
              let remoteConn = await transport.connection(for: remoteTicket.meetingJoinUrl),
              let meConn = await transport.connection(for: meTicket.meetingJoinUrl) else {
            Issue.record("Missing dual connections")
            return
        }

        // Intermediate events should NOT advance final watermarks.
        await remoteConn.push(#"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":1,"time":5000,"result":"草稿"}}"#)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await streaming.lastFinalEndOffsets().isEmpty)

        // SentenceEnd events advance per-track watermarks (initialOffsetSec 10.0 + endTimeMs / 1000).
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1000,"time":3500,"result":"远端第一句","speaker_id":"1"}}"#)
        await meConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":2000,"time":6000,"result":"我的第一句","speaker_id":"1"}}"#)
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":4000,"time":8200,"result":"远端第二句","speaker_id":"2"}}"#)
        // Out-of-order earlier SentenceEnd MUST NOT regress watermark.
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":3,"begin_time":3600,"time":4100,"result":"迟到补句","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 120_000_000)

        let liveWatermarks = await streaming.lastFinalEndOffsets()
        #expect(liveWatermarks[.remote] == 18.2)
        #expect(liveWatermarks[.me] == 16.0)

        // Watermarks MUST remain readable right after stop() so Coordinator can backfill missed tail chunks.
        await streaming.stop()
        let postStopWatermarks = await streaming.lastFinalEndOffsets()
        #expect(postStopWatermarks[.remote] == 18.2)
        #expect(postStopWatermarks[.me] == 16.0)
    }

    // MARK: - Ticket Finish Protocol Completeness, Retry & Auto-Cleanup

    private actor DetailedTicketProvider: TingwuTicketProviding {
        struct FinishCall: Sendable {
            let ticket: TingwuSessionTicket
            let durationMs: Int
            let title: String?
            let paragraphs: [TingwuRealtimeParagraph]
        }

        private var counter = 0
        var finishFailuresRemaining: Int
        var deleteFailuresRemaining: Int
        private(set) var finishAttempts: Int = 0
        private(set) var deleteAttempts: Int = 0
        private(set) var finishCalls: [FinishCall] = []
        private(set) var deletedMinutesIds: [String] = []

        init(finishFailuresRemaining: Int = 0, deleteFailuresRemaining: Int = 0) {
            self.finishFailuresRemaining = finishFailuresRemaining
            self.deleteFailuresRemaining = deleteFailuresRemaining
        }

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] {
            var out: [TingwuSessionTicket] = []
            for _ in 0..<count {
                counter += 1
                let idx = counter
                out.append(TingwuSessionTicket(
                    minutesId: "min_detail_\(idx)",
                    noteId: "note_detail_\(idx)",
                    taskId: "task_detail_\(idx)",
                    materialId: "mat_detail_\(idx)",
                    meetingJoinUrl: "wss://tingwu.mock.local/api/ws/v1?mc=detail_\(idx)"
                ))
            }
            return out
        }

        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {
            try await finishTicket(ticket, durationMs: durationSec * 1000, title: title, realtimeParagraphs: [])
        }

        func finishTicket(
            _ ticket: TingwuSessionTicket,
            durationMs: Int,
            title: String?,
            realtimeParagraphs: [TingwuRealtimeParagraph]
        ) async throws {
            finishAttempts += 1
            if finishFailuresRemaining > 0 {
                finishFailuresRemaining -= 1
                throw QianwenRecordError.invalidResponse("transient finish failure")
            }
            finishCalls.append(FinishCall(
                ticket: ticket,
                durationMs: durationMs,
                title: title,
                paragraphs: realtimeParagraphs
            ))
        }

        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {
            deleteAttempts += 1
            if deleteFailuresRemaining > 0 {
                deleteFailuresRemaining -= 1
                throw QianwenRecordError.invalidResponse("ticket delete not confirmed (status=not_in_space)")
            }
            deletedMinutesIds.append(ticket.minutesId)
        }

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            throw QianwenRecordError.invalidResponse("unused")
        }
    }

    private actor WarningCollector {
        private(set) var warnings: [String] = []
        func append(_ msg: String) { warnings.append(msg) }
    }

    @Test("finishTicket receives millisecond durationMs and collected realtimeParagraphs")
    func finishTicketReceivesDurationMsAndRealtimeParagraphs() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-fin-ms-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Finish Protocol Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedWSTransport()
        let provider = DetailedTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: provider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            sleep: { _ in }
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title
        )

        guard let ticket = await streaming.activeTicket(for: .me),
              let conn = await transport.connection(for: ticket.meetingJoinUrl) else {
            Issue.record("Missing micOnly connection")
            return
        }

        // Send 2.5s of 16kHz PCM so durationMs is at least 2500ms.
        let samples = Array(repeating: Float(0.05), count: 40_000)
        await streaming.ingestPCM(track: .me, samples: samples, batchEndOffsetSec: 2.5)
        await conn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":420,"time":1500,"result":"第一段实时转写","speaker_id":"1"}}"#)
        await conn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":1600,"time":2400,"result":"第二段实时转写","speaker_id":"2"}}"#)
        try await Task.sleep(nanoseconds: 100_000_000)

        await streaming.stop()

        let calls = await provider.finishCalls
        #expect(calls.count == 1)
        #expect(calls[0].durationMs >= 2500)
        #expect(calls[0].title == "Finish Protocol Test")
        #expect(calls[0].paragraphs.count == 2)
        #expect(calls[0].paragraphs[0] == TingwuRealtimeParagraph(speaker: "发言人1", content: "第一段实时转写", wordFirstStartMs: 420))
        #expect(calls[0].paragraphs[1] == TingwuRealtimeParagraph(speaker: "发言人2", content: "第二段实时转写", wordFirstStartMs: 1600))
    }

    @Test("finishTicket retries transient failures and emits warning when retries are exhausted")
    func finishTicketRetriesAndWarnsWhenExhausted() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-fin-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Retry Finish Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        // Case 1: Succeeds on 3rd attempt (2 transient failures) -> no warning
        let transport1 = ScriptedWSTransport()
        let provider1 = DetailedTicketProvider(finishFailuresRemaining: 2)
        let warnings1 = WarningCollector()
        let session1 = TingwuStreamingSession(
            store: store,
            ticketProvider: provider1,
            clientFactory: { TingwuRealtimeClient(transport: transport1) },
            sleep: { _ in }
        )
        try await session1.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            onTicketLifecycleWarning: { msg in await warnings1.append(msg) }
        )
        await session1.stop()

        #expect(await provider1.finishAttempts == 3)
        #expect(await provider1.finishCalls.count == 1)
        #expect(await warnings1.warnings.isEmpty)

        // Case 2: Fails all 3 attempts -> emits warning and does NOT trigger deleteTicket
        let transport2 = ScriptedWSTransport()
        let provider2 = DetailedTicketProvider(finishFailuresRemaining: 5)
        let warnings2 = WarningCollector()
        let session2 = TingwuStreamingSession(
            store: store,
            ticketProvider: provider2,
            clientFactory: { TingwuRealtimeClient(transport: transport2) },
            sleep: { _ in }
        )
        try await session2.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            autoCleanupCloudRecords: true,
            onTicketLifecycleWarning: { msg in await warnings2.append(msg) }
        )
        await session2.stop()
        await session2.waitForPendingCloudCleanups()

        #expect(await provider2.finishAttempts == 3)
        #expect(await provider2.deleteAttempts == 0)
        let collected2 = await warnings2.warnings
        #expect(collected2.count == 1)
        #expect(collected2[0].contains("归档失败"))
    }

    @Test("autoCleanupCloudRecords retries deleteTicket on transient not_in_space and warns if exhausted")
    func autoCleanupCloudRecordsRetriesAndWarns() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-cleanup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Auto Cleanup Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        // Case 1: Transient not_in_space on first attempt, succeeds on 2nd attempt
        let transport1 = ScriptedWSTransport()
        let provider1 = DetailedTicketProvider(deleteFailuresRemaining: 1)
        let warnings1 = WarningCollector()
        let session1 = TingwuStreamingSession(
            store: store,
            ticketProvider: provider1,
            clientFactory: { TingwuRealtimeClient(transport: transport1) },
            sleep: { _ in }
        )
        try await session1.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            autoCleanupCloudRecords: true,
            onTicketLifecycleWarning: { msg in await warnings1.append(msg) }
        )
        await session1.stop()
        await session1.waitForPendingCloudCleanups()

        #expect(await provider1.deleteAttempts == 2)
        #expect(await provider1.deletedMinutesIds == ["min_detail_1"])
        #expect(await warnings1.warnings.isEmpty)

        // Case 2: All 3 delete attempts fail -> emits non-blocking warning
        let transport2 = ScriptedWSTransport()
        let provider2 = DetailedTicketProvider(deleteFailuresRemaining: 5)
        let warnings2 = WarningCollector()
        let session2 = TingwuStreamingSession(
            store: store,
            ticketProvider: provider2,
            clientFactory: { TingwuRealtimeClient(transport: transport2) },
            sleep: { _ in }
        )
        try await session2.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            autoCleanupCloudRecords: true,
            onTicketLifecycleWarning: { msg in await warnings2.append(msg) }
        )
        await session2.stop()
        await session2.waitForPendingCloudCleanups()

        #expect(await provider2.deleteAttempts == 3)
        #expect(await provider2.deletedMinutesIds.isEmpty)
        let collected2 = await warnings2.warnings
        #expect(collected2.count == 1)
        #expect(collected2[0].contains("自动清理失败"))
    }
}
