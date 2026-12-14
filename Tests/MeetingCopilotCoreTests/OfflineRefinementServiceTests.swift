import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("OfflineRefinementService & QianwenControlPlane")
struct OfflineRefinementServiceTests {
    // MARK: - Helpers

    private static func makeSineSamples(durationSec: Double, frequency: Double = 440.0, sampleRate: Double = 16_000.0) -> [Float] {
        let count = Int((durationSec * sampleRate).rounded())
        return (0..<count).map { i in
            Float(0.2 * sin(2.0 * Double.pi * frequency * Double(i) / sampleRate))
        }
    }

    private actor MockOfflineTicketProvider: TingwuTicketProviding {
        var result: QianwenOfflineTranscriptionResult
        private(set) var uploadedFileSizes: [Int] = []
        private(set) var offlineCallCount: Int = 0

        init(result: QianwenOfflineTranscriptionResult) {
            self.result = result
        }

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] { [] }
        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {}
        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {}

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            offlineCallCount += 1
            let data = try Data(contentsOf: audioFileURL)
            uploadedFileSizes.append(data.count)
            await onProgress?("mock offline done")
            return result
        }
    }

    // MARK: - Dual Mode Merge + Native M4A Chunk Merger + Chapters Rendering

    @Test("Dual mode merges native .m4a chunks, preserves local Me & bookmarks, refines Remote diarized speakers, and renders chapters")
    func dualModeNativeMergeAndOfflineRefinement() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-refine-dual-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let started = Date(timeIntervalSince1970: 1_765_464_600)
        let meta = try await store.createSession(
            title: "双轨精转评审",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "doubao",
            startedAt: started
        )

        // Write real native CoreAudio .m4a chunks into session chunks/
        let encoder = AudioChunkEncoder(sampleRate: 16_000.0, aacBitRate: 32_000)
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.0, frequency: 440), format: .aac, to: chunksDir.appendingPathComponent("00001_remote.m4a"))
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.0, frequency: 520), format: .aac, to: chunksDir.appendingPathComponent("00002_me.m4a"))
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.0, frequency: 660), format: .aac, to: chunksDir.appendingPathComponent("00003_remote.m4a"))

        // Existing un-diarized live segments + ⌥B bookmark
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 0.0,
            endOffsetSec: 5.0,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "原始未分人远端句子一"
        ), sessionId: meta.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me",
            sequence: 2,
            speaker: .me,
            startOffsetSec: 6.0,
            endOffsetSec: 9.0,
            audioFile: "chunks/00002_me.m4a",
            status: .done,
            text: "我本地精准录音的回应，必须 100% 保留。"
        ), sessionId: meta.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00003_remote",
            sequence: 3,
            speaker: .remote,
            startOffsetSec: 10.0,
            endOffsetSec: 14.0,
            audioFile: "chunks/00003_remote.m4a",
            status: .done,
            text: "原始未分人远端句子二"
        ), sessionId: meta.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_keep_01",
            offsetSec: 7.5,
            note: "关键决策锚点"
        ), sessionId: meta.sessionId)

        let offlineResult = QianwenOfflineTranscriptionResult(
            minutesId: "min_off_1",
            noteId: "note_off_1",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 1_000, endMs: 4_800, text: "精转后的第一位远端同事观点。"),
                QianwenOfflineParagraph(paragraphId: "p2", speakerId: "2", startMs: 10_200, endMs: 14_500, text: "精转后的第二位远端同事补充。")
            ],
            chapters: [
                MeetingChapter(id: "ch_1", startMs: 0, endMs: 15_000, headline: "核心架构方案讨论", summary: "两位远端同事与我讨论了缓存一致性与落地路径。")
            ],
            summaryRaw: "data: 精转摘要"
        )

        let provider = MockOfflineTicketProvider(result: offlineResult)
        let service = OfflineRefinementService(store: store, ticketProvider: provider)

        let refined = try await service.refineSession(
            sessionId: meta.sessionId,
            includeMeTrack: false,
            includeSummary: true,
            keepMergedAudio: true
        )

        // Merged native M4A audio was created and readable by AVFoundation
        #expect(await provider.offlineCallCount == 1)
        #expect((await provider.uploadedFileSizes.first ?? 0) > 100)
        if let mergedURL = refined.mergedAudioURL {
            let asset = AVURLAsset(url: mergedURL)
            let duration = try await asset.load(.duration)
            #expect(CMTimeGetSeconds(duration) >= 1.5)
        } else {
            Issue.record("Expected mergedAudioURL when keepMergedAudio=true")
        }

        // Verify persisted segments: 2 diarized remote + 1 preserved local Me, ordered chronologically!
        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        #expect(loaded.segments.count == 3)
        #expect(loaded.segments[0].effectiveSpeakerDisplayName == "对方·发言人1")
        #expect(loaded.segments[0].text == "精转后的第一位远端同事观点。")
        #expect(loaded.segments[1].speaker == .me)
        #expect(loaded.segments[1].effectiveSpeakerDisplayName == "我")
        #expect(loaded.segments[1].text == "我本地精准录音的回应，必须 100% 保留。")
        #expect(loaded.segments[2].effectiveSpeakerDisplayName == "对方·发言人2")
        #expect(loaded.segments[2].text == "精转后的第二位远端同事补充。")

        // Bookmarks preserved 100%
        #expect(loaded.bookmarks.count == 1)
        #expect(loaded.bookmarks.first?.note == "关键决策锚点")

        // Chapters & offlineRefinedAt persisted
        #expect(loaded.metadata.chapters.count == 1)
        #expect(loaded.metadata.offlineRefinedAt != nil)

        // transcript.md contains "## 章节速览" + diarized labels + preserved "我" + bookmark
        let md = try String(contentsOf: loaded.directoryURL.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(md.contains("## 章节速览"))
        #expect(md.contains("核心架构方案讨论"))
        #expect(md.contains("对方·发言人1"))
        #expect(md.contains("对方·发言人2"))
        #expect(md.contains("] 我**：我本地精准录音的回应"))
        #expect(md.contains("关键决策锚点"))

        // ObsidianExporter also renders "## 章节速览" and diarized speaker names
        let obsidianMD = ObsidianExporter().renderMarkdown(session: loaded, summary: "终稿结论")
        #expect(obsidianMD.contains("## 章节速览"))
        #expect(obsidianMD.contains("核心架构方案讨论"))
        #expect(obsidianMD.contains("对方·发言人1"))
        #expect(obsidianMD.contains("对方·发言人2"))
    }

    // MARK: - MicOnly Mode Replacement & Privacy Hard Gate

    @Test("MicOnly mode replaces single-mic transcript with globally diarized 发言人1/发言人2")
    func micOnlyGlobalDiarizationReplacement() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-refine-mic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "线下多人访谈",
            scenario: .offline,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let encoder = AudioChunkEncoder()
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.2), format: .aac, to: chunksDir.appendingPathComponent("00001_me.m4a"))

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_me",
            sequence: 1,
            speaker: .me,
            startOffsetSec: 0,
            endOffsetSec: 5,
            audioFile: "chunks/00001_me.m4a",
            status: .done,
            text: "旧的单麦未分离文本"
        ), sessionId: meta.sessionId)

        let offlineResult = QianwenOfflineTranscriptionResult(
            minutesId: "min_mic",
            noteId: "note_mic",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 500, endMs: 2500, text: "第一位线下嘉宾发言。"),
                QianwenOfflineParagraph(paragraphId: "p2", speakerId: "2", startMs: 3000, endMs: 5200, text: "第二位线下嘉宾提问。")
            ],
            chapters: []
        )
        let service = OfflineRefinementService(store: store, ticketProvider: MockOfflineTicketProvider(result: offlineResult))
        let res = try await service.refineSession(sessionId: meta.sessionId)

        #expect(res.session.segments.count == 2)
        #expect(res.session.segments[0].effectiveSpeakerDisplayName == "发言人1")
        #expect(res.session.segments[1].effectiveSpeakerDisplayName == "发言人2")
        #expect(!res.session.segments.contains(where: { $0.text.contains("旧的单麦") }))
    }

    @Test("Rejects offline cloud refinement immediately when aiEgressDisabled is true")
    func rejectsWhenAIEgressDisabled() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-refine-priv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "强机密会议",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "local_whisper",
            aiEgressDisabled: true
        )

        let provider = MockOfflineTicketProvider(result: QianwenOfflineTranscriptionResult(
            minutesId: "m", noteId: "n", paragraphs: [], chapters: []
        ))
        let service = OfflineRefinementService(store: store, ticketProvider: provider)

        do {
            _ = try await service.refineSession(sessionId: meta.sessionId)
            Issue.record("Expected QianwenRecordError.egressDisabled")
        } catch let err as QianwenRecordError {
            #expect(err == .egressDisabled)
        }
        #expect(await provider.offlineCallCount == 0)
    }

    // MARK: - BridgeQianwenRecordProvider Direct OSS Single-Part & Multipart Tests

    private actor MockRPCTransport: QianwenRPCTransport {
        var connected = true
        var loggedIn = true
        private(set) var calls: [(action: String, payload: [String: JSONValue])] = []
        private var handler: @Sendable (String, [String: JSONValue]) async throws -> JSONValue

        init(handler: @escaping @Sendable (String, [String: JSONValue]) async throws -> JSONValue) {
            self.handler = handler
        }

        func isQianwenBridgeReady() async -> Bool { connected && loggedIn }
        func isBridgeConnected() async -> Bool { connected }

        func sendQianwenRPC(
            action: String,
            payload: [String: JSONValue],
            timeoutSeconds: TimeInterval
        ) async throws -> JSONValue {
            calls.append((action, payload))
            return try await handler(action, payload)
        }
    }

    private actor MockOSSUploader: OSSBinaryUploading {
        struct PutCall: Sendable {
            let url: URL
            let headers: [String: String]
            let body: Data
        }
        private(set) var puts: [PutCall] = []

        func put(
            url: URL,
            headers: [String: String],
            body: Data,
            timeoutSeconds: TimeInterval
        ) async throws -> HTTPPUTResponse {
            puts.append(PutCall(url: url, headers: headers, body: body))
            return HTTPPUTResponse(statusCode: 200, headers: ["etag": "\"etag-part-\(puts.count)\""], bodyText: "")
        }
    }

    @Test("BridgeQianwenRecordProvider handles <10MB direct OSS PUT and >=10MB multipart OSS PUT without sending binary over WS")
    func bridgeProviderSingleAndMultipartOSSUpload() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-oss-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Single-part (< threshold)
        let smallFile = tmpDir.appendingPathComponent("small.m4a")
        let smallPayload = Data("hello-small-m4a-bytes".utf8)
        try smallPayload.write(to: smallFile)
        let expectedSmallMD5 = BridgeQianwenRecordProvider.md5Base64(smallPayload)

        let pollCounter = PollCounter()
        let singleRPC = MockRPCTransport { action, payload in
            switch action {
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/small.m4a"),
                    "authorization": .string("OSS test-key:sig"),
                    "content_type": .string("application/octet-stream"),
                    "endpoint": .string("oss-cn-beijing.aliyuncs.com"),
                    "bucket": .string("qw-bucket"),
                    "oss_headers": .array([
                        .object(["key": .string("x-oss-date"), "value": .string("Thu, 11 Dec 2026 00:00:00 GMT")])
                    ])
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/small.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_1"), "note_id": .string("note_1")])
            case "offline_poll":
                let n = await pollCounter.next()
                if n == 1 {
                    return .object(["transfer_task": .object(["status": .int(1)])])
                }
                return .object([
                    "transfer_task": .object([
                        "status": .int(0),
                        "transfer_info": .object([
                            "paragraphs": .array([
                                .object([
                                    "paragraph_id": .string("p1"),
                                    "speaker_id": .string("1"),
                                    "word_first_start": .int(1000),
                                    "word_last_end": .int(3500),
                                    "words": .array([
                                        .object(["start": .int(1000), "end": .int(2000), "text": .string("直传")]),
                                        .object(["start": .int(2000), "end": .int(3500), "text": .string("成功。")])
                                    ])
                                ])
                            ])
                        ])
                    ]),
                    "chapter_task": .object([
                        "status": .int(0),
                        "chapter_info": .array([
                            .object(["start": .int(0), "end": .int(4000), "headline": .string("开场"), "summary": .string("验证直传")])
                        ])
                    ])
                ])
            case "offline_summary":
                return .object(["summary": .string("SSE 纪要正文")])
            default:
                return .object([:])
            }
        }
        let singleUploader = MockOSSUploader()
        let singleProvider = BridgeQianwenRecordProvider(
            bridge: singleRPC,
            ossUploader: singleUploader,
            multipartThresholdBytes: 1024,
            partSizeBytes: 512,
            pollIntervalSeconds: 0.01
        )

        let res1 = try await singleProvider.runOfflineTranscription(
            audioFileURL: smallFile,
            title: "Small Test",
            includeSummary: true,
            timeoutSec: 10
        )

        #expect(res1.minutesId == "min_1")
        #expect(res1.paragraphs.count == 1)
        #expect(res1.paragraphs[0].text == "直传成功。")
        #expect(res1.chapters.count == 1)
        #expect(res1.summaryRaw == "SSE 纪要正文")

        let singlePuts = await singleUploader.puts
        #expect(singlePuts.count == 1)
        #expect(singlePuts[0].body == smallPayload)
        #expect(singlePuts[0].headers["Content-MD5"] == expectedSmallMD5)
        #expect(singlePuts[0].headers["x-oss-date"] == "Thu, 11 Dec 2026 00:00:00 GMT")
        let singleActions = await singleRPC.calls.map(\.action)
        #expect(singleActions == ["oss_token", "oss_callback", "offline_start", "offline_poll", "offline_poll", "offline_summary"])

        // 2. Multipart (>= threshold)
        let bigFile = tmpDir.appendingPathComponent("big.m4a")
        let bigPayload = Data(repeating: 0x42, count: 150)
        try bigPayload.write(to: bigFile)

        let multiRPC = MockRPCTransport { action, payload in
            switch action {
            case "partupload_init":
                return .object(["upload_id": .string("up_99"), "object": .string("uploads/big.m4a")])
            case "partupload_urls":
                return .object([
                    "upload_urls": .array([
                        .object(["upload_url": .string("https://oss.example.com/part/1")]),
                        .object(["upload_url": .string("https://oss.example.com/part/2")]),
                        .object(["upload_url": .string("https://oss.example.com/part/3")])
                    ])
                ])
            case "partupload_complete":
                return .object(["material_cdn_url": .string("https://cdn.example.com/big.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_2"), "note_id": .string("note_2")])
            case "offline_poll":
                return .object([
                    "transfer_task": .object(["status": .int(0), "transfer_info": .object(["paragraphs": .array([])])]),
                    "chapter_task": .object(["status": .int(0), "chapter_info": .array([])])
                ])
            default:
                return .object([:])
            }
        }
        let multiUploader = MockOSSUploader()
        let multiProvider = BridgeQianwenRecordProvider(
            bridge: multiRPC,
            ossUploader: multiUploader,
            multipartThresholdBytes: 100,
            partSizeBytes: 60,
            pollIntervalSeconds: 0.01
        )

        let res2 = try await multiProvider.runOfflineTranscription(
            audioFileURL: bigFile,
            title: "Big Test",
            includeSummary: false,
            timeoutSec: 10
        )
        #expect(res2.minutesId == "min_2")
        let multiPuts = await multiUploader.puts
        #expect(multiPuts.count == 3)
        #expect(multiPuts.map(\.body.count) == [60, 60, 30])
        let multiActions = await multiRPC.calls.map(\.action)
        #expect(multiActions == ["partupload_init", "partupload_urls", "partupload_complete", "offline_start", "offline_poll"])
    }

    private actor PollCounter {
        private var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    // MARK: - OpenCLI & Composite Routing Tests

    private actor MockCommandRunner: CommandRunning {
        private(set) var invocations: [(executable: String, arguments: [String])] = []
        private let handler: @Sendable (String, [String]) -> ProcessExecutionResult

        init(handler: @escaping @Sendable (String, [String]) -> ProcessExecutionResult) {
            self.handler = handler
        }

        func run(executable: String, arguments: [String], timeoutSeconds: TimeInterval) async -> ProcessExecutionResult {
            invocations.append((executable, arguments))
            return handler(executable, arguments)
        }
    }

    @Test("OpenCLIQianwenRecordProvider mints/finishes/deletes tickets and reads transcribe out-dir artifacts")
    func openCLIProviderAndCompositeRouting() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-opencli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dummyAudio = tmpDir.appendingPathComponent("audio.m4a")
        try Data("audio-bytes".utf8).write(to: dummyAudio)

        let runner = MockCommandRunner { _, args in
            if args.contains("ticket") && args.contains("create") {
                return ProcessExecutionResult(
                    exitCode: 0,
                    stdout: #"[{"action":"create","minutes_id":"m1","note_id":"n1","task_id":"t1","material_id":"mat1","meeting_join_url":"wss://tingwu.test/ws?mc=1"}]"#,
                    stderr: ""
                )
            }
            if args.contains("transcribe"), let outIdx = args.firstIndex(of: "--out-dir"), outIdx + 1 < args.count {
                let outDir = URL(fileURLWithPath: args[outIdx + 1])
                let agJSON = #"{"transfer_task":{"status":0,"transfer_info":{"paragraphs":[{"paragraph_id":"p1","speaker_id":2,"word_first_start":500,"word_last_end":2000,"words":[{"text":"离线精转测试"}]}]}},"chapter_task":{"status":0,"chapter_info":[{"start":0,"end":2000,"headline":"测试章节","summary":"概要"}]}}"#
                try? Data(agJSON.utf8).write(to: outDir.appendingPathComponent("audio_get.json"))
                try? Data("SSE summary".utf8).write(to: outDir.appendingPathComponent("summary.sse.txt"))
                return ProcessExecutionResult(
                    exitCode: 0,
                    stdout: #"[{"minutes_id":"m_cli","note_id":"n_cli","paragraphs":1,"chapters":1}]"#,
                    stderr: ""
                )
            }
            if args.contains("ticket") && args.contains("delete") {
                return ProcessExecutionResult(
                    exitCode: 0,
                    stdout: #"{"ok":true,"data":[{"action":"delete","minutes_id":"m1","status":"deleted"}]}"#,
                    stderr: ""
                )
            }
            return ProcessExecutionResult(exitCode: 0, stdout: "[]", stderr: "")
        }

        let opencli = OpenCLIQianwenRecordProvider(commandRunner: runner, opencliPath: "/usr/local/bin/opencli")
        let tickets = try await opencli.mintTickets(count: 1, title: "Test")
        #expect(tickets.count == 1)
        #expect(tickets[0].minutesId == "m1")

        try await opencli.finishTicket(tickets[0], durationSec: 42, title: "Test")
        try await opencli.deleteTicket(tickets[0])

        let off = try await opencli.runOfflineTranscription(audioFileURL: dummyAudio, title: "Test", includeSummary: true, timeoutSec: 60)
        #expect(off.minutesId == "m_cli")
        #expect(off.paragraphs.first?.text == "离线精转测试")
        #expect(off.chapters.first?.headline == "测试章节")
        #expect(off.summaryRaw == "SSE summary")

        // Composite auto mode falls back to opencli when bridge is disconnected
        let offlineBridge = MockRPCTransport { _, _ in .null }
        await MainActor.run {} // no-op
        let disconnectedComposite = CompositeQianwenRecordProvider(
            source: .auto,
            bridge: offlineBridge,
            opencliProvider: opencli
        )
        // offlineBridge defaults to loggedIn=true, so let's explicitly test bridge-not-ready fallback:
        let fallbackComposite = CompositeQianwenRecordProvider(
            sourceProvider: { .auto },
            bridgeProvider: BridgeQianwenRecordProvider(bridge: offlineBridge),
            opencliProvider: opencli,
            isBridgeReady: { false },
            isBridgeConnected: { false }
        )
        let fallbackTickets = try await fallbackComposite.mintTickets(count: 1, title: "Fallback")
        #expect(fallbackTickets.first?.minutesId == "m1")

        // Companion-only mode throws bridgeNotConnected when bridge is offline
        let companionOnly = CompositeQianwenRecordProvider(
            sourceProvider: { .companionExtension },
            bridgeProvider: BridgeQianwenRecordProvider(bridge: offlineBridge),
            opencliProvider: opencli,
            isBridgeReady: { false },
            isBridgeConnected: { false }
        )
        do {
            _ = try await companionOnly.mintTickets(count: 1, title: "OnlyBridge")
            Issue.record("Expected QianwenRecordError.bridgeNotConnected")
        } catch let err as QianwenRecordError {
            #expect(err == .bridgeNotConnected)
        }
        _ = disconnectedComposite
    }

    @Test("OpenCLIQianwenRecordProvider unwraps ok/data JSON envelope with trailing CLI update notice")
    func openCLIUnwrapsOkDataEnvelopeWithTrailingNotice() async throws {
        let wrappedStdout = """
        {"ok":true,"data":[{"action":"create","minutes_id":"m_env","note_id":"n_env","task_id":"t_env","material_id":"mat_env","meeting_join_url":"wss://tingwu.test/ws?mc=env"}]}

          Update available: v2.0.3 → v2.1.0
          Run: npm install -g @jackwener/opencli
        """
        let runner = MockCommandRunner { _, _ in
            ProcessExecutionResult(exitCode: 0, stdout: wrappedStdout, stderr: "")
        }
        let opencli = OpenCLIQianwenRecordProvider(commandRunner: runner, opencliPath: "/usr/local/bin/opencli")
        let tickets = try await opencli.mintTickets(count: 1, title: "Envelope Test")
        #expect(tickets.count == 1)
        #expect(tickets[0].minutesId == "m_env")
        #expect(tickets[0].meetingJoinUrl == "wss://tingwu.test/ws?mc=env")
    }

    // MARK: - F1 Regression: Process Cancellation & Atomic Privacy Commit Guard

    @Test("F1: PathAugmentedCommandRunner terminates long-running child promptly on Task cancellation and OpenCLI throws CancellationError")
    func f1CommandRunnerTerminatesOnTaskCancellation() async throws {
        let runner = PathAugmentedCommandRunner()

        // 1. Running child (`sleep 30`) is terminated within < 1.5s on Swift Task cancellation.
        let t0 = ProcessInfo.processInfo.systemUptime
        let task = Task {
            await runner.run(executable: "/bin/sleep", arguments: ["30"], timeoutSeconds: 30)
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        task.cancel()
        let result = await task.value
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        #expect(elapsed < 1.5)
        #expect(!result.succeeded)
        #expect(!result.timedOut)

        // 2. Pre-cancelled Task does NOT spawn child process at all.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f1-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let markerFile = tmpDir.appendingPathComponent("spawned.marker")
        let markerScript = tmpDir.appendingPathComponent("touch_marker.sh")
        try Data("#!/bin/sh\ntouch \"\(markerFile.path)\"\n".utf8).write(to: markerScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markerScript.path)

        let preCancelledTask = Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            return await runner.run(executable: markerScript.path, arguments: [], timeoutSeconds: 5)
        }
        preCancelledTask.cancel()
        let preCancelResult = await preCancelledTask.value
        #expect(!preCancelResult.succeeded)
        #expect(!FileManager.default.fileExists(atPath: markerFile.path))

        // 3. OpenCLIQianwenRecordProvider propagates CancellationError and kills fake opencli script promptly.
        let tmpAudio = tmpDir.appendingPathComponent("audio.m4a")
        try Data("audio".utf8).write(to: tmpAudio)
        let fakeOpenCLI = tmpDir.appendingPathComponent("fake_opencli.sh")
        try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to: fakeOpenCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpenCLI.path)

        let tOpenCLI = ProcessInfo.processInfo.systemUptime
        let opencli = OpenCLIQianwenRecordProvider(commandRunner: runner, opencliPath: fakeOpenCLI.path)
        let providerTask = Task {
            try await opencli.runOfflineTranscription(
                audioFileURL: tmpAudio,
                title: "Cancel Me",
                includeSummary: false,
                timeoutSec: 30
            )
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        providerTask.cancel()
        do {
            _ = try await providerTask.value
            Issue.record("Expected CancellationError when cancelling OpenCLIQianwenRecordProvider")
        } catch is CancellationError {
            // Expected
        }
        #expect(ProcessInfo.processInfo.systemUptime - tOpenCLI < 1.5)
    }

    private actor MidUploadHookTicketProvider: TingwuTicketProviding {
        let result: QianwenOfflineTranscriptionResult
        let onUpload: @Sendable () async throws -> Void

        init(result: QianwenOfflineTranscriptionResult, onUpload: @escaping @Sendable () async throws -> Void) {
            self.result = result
            self.onUpload = onUpload
        }

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] { [] }
        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {}
        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {}

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            try await onUpload()
            return result
        }
    }

    @Test("F1: Rejects commit & preserves aiEgressDisabled + latest metadata when privacy guard is toggled ON during upload")
    func f1RejectsCommitWhenEgressToggledDuringUpload() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f1-egress-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "原始标题",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: false
        )
        let encoder = AudioChunkEncoder()
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.0), format: .aac, to: chunksDir.appendingPathComponent("00001_me.m4a"))
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_me",
            sequence: 1,
            speaker: .me,
            startOffsetSec: 0,
            endOffsetSec: 2,
            audioFile: "chunks/00001_me.m4a",
            status: .done,
            text: "原始本地内容"
        ), sessionId: meta.sessionId)

        let sessionId = meta.sessionId
        let offlineResult = QianwenOfflineTranscriptionResult(
            minutesId: "m_race",
            noteId: "n_race",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 0, endMs: 2000, text: "不应落盘的云端精转结果")
            ],
            chapters: [
                MeetingChapter(id: "c1", startMs: 0, endMs: 2000, headline: "不应落盘的章节", summary: "desc")
            ]
        )
        let provider = MidUploadHookTicketProvider(result: offlineResult) {
            var latest = try await store.loadSession(sessionId: sessionId).metadata
            latest.aiEgressDisabled = true
            latest.title = "上传期间用户修改的新标题"
            latest.boundDirs = ["/tmp/bound-during-upload"]
            try await store.updateSessionMetadata(latest)
        }

        let service = OfflineRefinementService(store: store, ticketProvider: provider)
        do {
            _ = try await service.refineSession(sessionId: sessionId)
            Issue.record("Expected QianwenRecordError.egressDisabled on commit")
        } catch let err as QianwenRecordError {
            #expect(err == .egressDisabled)
        }

        let after = try await store.loadSession(sessionId: sessionId)
        #expect(after.metadata.aiEgressDisabled == true)
        #expect(after.metadata.title == "上传期间用户修改的新标题")
        #expect(after.metadata.boundDirs == ["/tmp/bound-during-upload"])
        #expect(after.metadata.chapters.isEmpty)
        #expect(after.metadata.offlineRefinedAt == nil)
        #expect(after.segments.count == 1)
        #expect(after.segments.first?.text == "原始本地内容")

        // Also verify successful commit preserves concurrent metadata updates (boundDirs / title / audioArchivedPath).
        var reenabled = after.metadata
        reenabled.aiEgressDisabled = false
        try await store.updateSessionMetadata(reenabled)

        let preservingProvider = MidUploadHookTicketProvider(result: offlineResult) {
            var latest = try await store.loadSession(sessionId: sessionId).metadata
            latest.title = "最终保留标题"
            latest.audioArchivedPath = "/tmp/archive/session.tar.gz"
            latest.sidebarPaused = true
            try await store.updateSessionMetadata(latest)
        }
        let service2 = OfflineRefinementService(store: store, ticketProvider: preservingProvider)
        let committed = try await service2.refineSession(sessionId: sessionId)
        #expect(committed.session.metadata.title == "最终保留标题")
        #expect(committed.session.metadata.audioArchivedPath == "/tmp/archive/session.tar.gz")
        #expect(committed.session.metadata.sidebarPaused == true)
        #expect(committed.session.metadata.chapters.count == 1)
        #expect(committed.session.metadata.offlineRefinedAt != nil)
    }

    // MARK: - F2 Regression: Preserve Remote Segments Across Dual -> MicOnly Mid-Session Switch

    @Test("F2: Mixed session (started dual, switched to micOnly) strictly preserves earlier Remote & Me segments")
    func f2MixedModePreservesRemoteSegmentsOnModeSwitch() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f2-mixed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        var meta = try await store.createSession(
            title: "中途切单麦会议",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let encoder = AudioChunkEncoder()
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        // Part 1 (dual): remote + me chunks
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 440), format: .aac, to: chunksDir.appendingPathComponent("00001_remote.m4a"))
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 520), format: .aac, to: chunksDir.appendingPathComponent("00002_me.m4a"))
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00001_remote", sequence: 1, track: .remote, relativeAudioPath: "chunks/00001_remote.m4a", startOffsetSec: 0.0, endOffsetSec: 5.0
        ), sessionId: meta.sessionId)
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00002_me", sequence: 2, track: .me, relativeAudioPath: "chunks/00002_me.m4a", startOffsetSec: 6.0, endOffsetSec: 9.0
        ), sessionId: meta.sessionId)

        // Part 2: User switches mid-session to `.micOnly` and records later `.me` chunk.
        meta.audioMode = .micOnly
        try await store.updateSessionMetadata(meta)
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 660), format: .aac, to: chunksDir.appendingPathComponent("00003_me.m4a"))
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00003_me", sequence: 3, track: .me, relativeAudioPath: "chunks/00003_me.m4a", startOffsetSec: 20.0, endOffsetSec: 25.0
        ), sessionId: meta.sessionId)

        // Existing transcript segments from both dual phase and micOnly phase
        try await store.appendSegment(TranscriptSegment(
            chunkId: "tw_00001_remote", sequence: 1, speaker: .remote, startOffsetSec: 0.5, endOffsetSec: 4.5,
            audioFile: "", status: .done, text: "前半段双轨远端原话"
        ), sessionId: meta.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "tw_00002_me", sequence: 2, speaker: .me, startOffsetSec: 6.5, endOffsetSec: 8.5,
            audioFile: "", status: .done, text: "前半段双轨我的原话"
        ), sessionId: meta.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "tw_00003_me", sequence: 3, speaker: .me, startOffsetSec: 20.5, endOffsetSec: 24.5,
            audioFile: "", status: .done, text: "后半段切单麦后的现场讨论"
        ), sessionId: meta.sessionId)

        // Case A: Mixed session WITH remote chunks on disk & includeMeTrack == false -> refines remote only, preserves ALL me segments!
        let remoteRefined = QianwenOfflineTranscriptionResult(
            minutesId: "m_mix_a",
            noteId: "n_mix_a",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 400, endMs: 4600, text: "精转后的前半段远端同事观点。")
            ],
            chapters: []
        )
        let serviceA = OfflineRefinementService(store: store, ticketProvider: MockOfflineTicketProvider(result: remoteRefined))
        let resA = try await serviceA.refineSession(sessionId: meta.sessionId, includeMeTrack: false)

        #expect(resA.session.segments.count == 3)
        #expect(resA.session.segments[0].speaker == .remote)
        #expect(resA.session.segments[0].effectiveSpeakerDisplayName == "对方·发言人1")
        #expect(resA.session.segments[0].text == "精转后的前半段远端同事观点。")
        #expect(resA.session.segments[1].text == "前半段双轨我的原话")
        #expect(resA.session.segments[2].text == "后半段切单麦后的现场讨论")

        // Case B: Mixed session WITHOUT remote chunks on disk (only `.me` chunks remain) -> uploads `.me` chunks, preserves 100% of earlier `.remote` segments!
        try FileManager.default.removeItem(at: chunksDir.appendingPathComponent("00001_remote.m4a"))
        let meRefined = QianwenOfflineTranscriptionResult(
            minutesId: "m_mix_b",
            noteId: "n_mix_b",
            paragraphs: [
                // Relative to baseOffsetSec == 6.0 (00002_me starts at 6.0, 00003_me at 20.0)
                QianwenOfflineParagraph(paragraphId: "pm1", speakerId: "1", startMs: 500, endMs: 2500, text: "单麦精转前半段我发言。"),
                QianwenOfflineParagraph(paragraphId: "pm2", speakerId: "2", startMs: 14500, endMs: 18500, text: "单麦精转后半段嘉宾发言。")
            ],
            chapters: []
        )
        let serviceB = OfflineRefinementService(store: store, ticketProvider: MockOfflineTicketProvider(result: meRefined))
        let resB = try await serviceB.refineSession(sessionId: meta.sessionId, includeMeTrack: false)

        // Earlier `.remote` segment MUST still be preserved!
        let preservedRemote = resB.session.segments.filter { $0.speaker == .remote }
        #expect(preservedRemote.count == 1)
        #expect(preservedRemote.first?.text == "精转后的前半段远端同事观点。")
        let refinedMe = resB.session.segments.filter { $0.speaker == .me }
        #expect(refinedMe.count == 2)
        #expect(refinedMe[0].effectiveSpeakerDisplayName == "发言人1")
        #expect(abs(refinedMe[0].startOffsetSec - 6.5) < 0.1)
        #expect(refinedMe[1].effectiveSpeakerDisplayName == "发言人2")
        #expect(abs(refinedMe[1].startOffsetSec - 20.5) < 0.1)
    }

    // MARK: - F3 Regression: Chunk Timeline Manifest, Inter-Chunk Gap Preservation & 0.6s Overlap Trimming

    @Test("F3: Persists chunks_manifest.jsonl, preserves inter-chunk gaps & baseOffsetSec shift, and trims 0.6s VAD overlap")
    func f3ChunkManifestTimelineAlignmentAndOverlapTrim() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f3-timeline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "精准时间轴精转",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let encoder = AudioChunkEncoder(sampleRate: 16_000.0, aacBitRate: 32_000)
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 440), format: .aac, to: chunksDir.appendingPathComponent("00001_remote.m4a"))
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 660), format: .aac, to: chunksDir.appendingPathComponent("00002_remote.m4a"))

        // Persist exact chunk offsets to chunks_manifest.jsonl (10.0s-11.5s and 16.0s-17.5s -> 4.5s silence gap!)
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00001_remote", sequence: 1, track: .remote,
            relativeAudioPath: "chunks/00001_remote.m4a", startOffsetSec: 10.0, endOffsetSec: 11.5
        ), sessionId: meta.sessionId)
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00002_remote", sequence: 2, track: .remote,
            relativeAudioPath: "chunks/00002_remote.m4a", startOffsetSec: 16.0, endOffsetSec: 17.5
        ), sessionId: meta.sessionId)

        let manifest = try await store.loadAudioChunkManifest(sessionId: meta.sessionId)
        #expect(manifest.count == 2)
        #expect(manifest[0].startOffsetSec == 10.0)
        #expect(manifest[1].startOffsetSec == 16.0)

        // 1. Verify NativeAudioChunkMerger preserves the 4.5s gap: exported duration ~= 7.5s, baseOffsetSec == 10.0!
        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        let mergedOut = tmpBase.appendingPathComponent("merged_gap.m4a")
        let mergeResult = try await NativeAudioChunkMerger().mergeSessionChunksWithTimeline(
            session: loaded,
            manifestEntries: manifest,
            selection: .remoteOnly,
            outputURL: mergedOut
        )
        #expect(abs(mergeResult.baseOffsetSec - 10.0) < 0.01)
        #expect(mergeResult.exportedDurationSec >= 7.0 && mergeResult.exportedDurationSec <= 8.1)

        // 2. Verify OfflineRefinementService adds baseOffsetSec (10.0s) back to returned paragraphs & chapters!
        let offlineRes = QianwenOfflineTranscriptionResult(
            minutesId: "m_f3",
            noteId: "n_f3",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 0, endMs: 1_500, text: "第10秒开场白"),
                QianwenOfflineParagraph(paragraphId: "p2", speakerId: "2", startMs: 6_000, endMs: 7_500, text: "第16秒补充说明")
            ],
            chapters: [
                MeetingChapter(id: "ch_f3", startMs: 0, endMs: 7_500, headline: "对齐章节", summary: "验证偏移恢复")
            ]
        )
        let service = OfflineRefinementService(store: store, ticketProvider: MockOfflineTicketProvider(result: offlineRes))
        let refined = try await service.refineSession(sessionId: meta.sessionId, includeMeTrack: false)
        #expect(refined.session.segments.count == 2)
        #expect(abs(refined.session.segments[0].startOffsetSec - 10.0) < 0.05)
        #expect(abs(refined.session.segments[0].endOffsetSec - 11.5) < 0.05)
        #expect(abs(refined.session.segments[1].startOffsetSec - 16.0) < 0.05)
        #expect(abs(refined.session.segments[1].endOffsetSec - 17.5) < 0.05)
        #expect(refined.chapters.first?.startMs == 10_000)
        #expect(refined.chapters.first?.endMs == 17_500)

        // 3. Verify 0.6s VAD carry-over overlap is trimmed without duplicating time!
        let metaOverlap = try await store.createSession(
            title: "Overlap Trim Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let overlapDir = await store.chunksDirectory(for: metaOverlap.sessionId)
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 440), format: .aac, to: overlapDir.appendingPathComponent("00001_remote.m4a"))
        try encoder.encode(samples: Self.makeSineSamples(durationSec: 1.5, frequency: 520), format: .aac, to: overlapDir.appendingPathComponent("00002_remote.m4a"))
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00001_remote", sequence: 1, track: .remote,
            relativeAudioPath: "chunks/00001_remote.m4a", startOffsetSec: 10.0, endOffsetSec: 11.5
        ), sessionId: metaOverlap.sessionId)
        try await store.appendAudioChunkManifest(AudioChunkManifestEntry(
            chunkId: "00002_remote", sequence: 2, track: .remote,
            relativeAudioPath: "chunks/00002_remote.m4a", startOffsetSec: 10.9, endOffsetSec: 12.4
        ), sessionId: metaOverlap.sessionId)

        let overlapSession = try await store.loadSession(sessionId: metaOverlap.sessionId)
        let overlapOut = tmpBase.appendingPathComponent("merged_overlap.m4a")
        let overlapMerge = try await NativeAudioChunkMerger().mergeSessionChunksWithTimeline(
            session: overlapSession,
            selection: .remoteOnly,
            outputURL: overlapOut
        )
        // Expected duration: 10.0 -> 12.4 = 2.4s (NOT 3.0s duplicated!).
        #expect(abs(overlapMerge.baseOffsetSec - 10.0) < 0.01)
        #expect(overlapMerge.exportedDurationSec >= 2.1 && overlapMerge.exportedDurationSec <= 2.7)
    }

    // MARK: - F6 Regression: Pre-Submit Auto Fallback vs Post-Submit No-Duplicate Guard

    @Test("F6: Composite(.auto) falls back to opencli on pre-submit qianwenNotLoggedIn, but NEVER duplicates after offline_start")
    func f6AutoFallbackAndPostSubmitNoDuplicateGuard() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f6-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dummyAudio = tmpDir.appendingPathComponent("audio.m4a")
        try Data("audio-bytes".utf8).write(to: dummyAudio)

        let fallbackOpenCLI = MockOfflineTicketProvider(result: QianwenOfflineTranscriptionResult(
            minutesId: "m_opencli_fb",
            noteId: "n_opencli_fb",
            paragraphs: [QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 0, endMs: 1000, text: "opencli 回落成功")],
            chapters: []
        ))

        // 1. Pre-submission `qianwenNotLoggedIn` during `oss_token` -> cleanly falls back to opencli!
        let preSubmitAuthRPC = MockRPCTransport { action, _ in
            if action == "oss_token" {
                throw QianwenRecordError.qianwenNotLoggedIn
            }
            return .object([:])
        }
        let preComposite = CompositeQianwenRecordProvider(
            source: .auto,
            bridge: preSubmitAuthRPC,
            ossUploader: MockOSSUploader(),
            opencliProvider: fallbackOpenCLI
        )
        let fbResult = try await preComposite.runOfflineTranscription(
            audioFileURL: dummyAudio,
            title: "PreSubmitAuth",
            includeSummary: false,
            timeoutSec: 15
        )
        #expect(fbResult.minutesId == "m_opencli_fb")
        #expect(await fallbackOpenCLI.offlineCallCount == 1)

        // 2. Post-submission `qianwenNotLoggedIn` during `offline_poll` (AFTER `offline_start` created cloud job)
        //    -> MUST wrap as rpcFailed(code: "post-submit-auth-expired") and NEVER call opencli!
        let postOpenCLI = MockOfflineTicketProvider(result: QianwenOfflineTranscriptionResult(
            minutesId: "m_should_not_run",
            noteId: "n_should_not_run",
            paragraphs: [],
            chapters: []
        ))
        let postSubmitAuthRPC = MockRPCTransport { action, _ in
            switch action {
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/audio.m4a"),
                    "authorization": .string("OSS key:sig")
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/audio.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_created"), "note_id": .string("note_created")])
            case "offline_poll":
                throw QianwenRecordError.qianwenNotLoggedIn
            default:
                return .object([:])
            }
        }
        let postBridge = BridgeQianwenRecordProvider(
            bridge: postSubmitAuthRPC,
            ossUploader: MockOSSUploader(),
            pollIntervalSeconds: 0.01
        )
        let postComposite = CompositeQianwenRecordProvider(
            sourceProvider: { .auto },
            bridgeProvider: postBridge,
            opencliProvider: postOpenCLI,
            isBridgeReady: { true },
            isBridgeConnected: { true }
        )
        do {
            _ = try await postComposite.runOfflineTranscription(
                audioFileURL: dummyAudio,
                title: "PostSubmitAuth",
                includeSummary: false,
                timeoutSec: 15
            )
            Issue.record("Expected post-submit rpcFailed error without fallback")
        } catch let err as QianwenRecordError {
            if case .rpcFailed(let code, _) = err {
                #expect(code == "post-submit-auth-expired")
            } else {
                Issue.record("Expected .rpcFailed(code: post-submit-auth-expired), got \(err)")
            }
        }
        #expect(await postOpenCLI.offlineCallCount == 0)
    }

    // MARK: - F7 Regression: Guaranteed Cleanup on Replay Error & Honest `ticketCleanedUp` Flag

    private actor ReplayCleanupTrackingProvider: TingwuTicketProviding {
        var deleteShouldThrow: Bool = false
        private(set) var deleteCount: Int = 0
        private(set) var finishCount: Int = 0

        func setDeleteShouldThrow(_ flag: Bool) {
            deleteShouldThrow = flag
        }

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] { [] }
        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {
            finishCount += 1
        }
        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {
            deleteCount += 1
            if deleteShouldThrow {
                throw QianwenRecordError.rpcFailed(code: "DELETE_FAIL", message: "simulated delete error")
            }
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

    @Test("F7: TingwuLiveReplayLifecycle guarantees stop + deleteTicket on WS throw and sets ticketCleanedUp only on delete success")
    func f7GuaranteedCleanupOnThrowAndHonestCleanupFlag() async throws {
        let ticket = TingwuSessionTicket(
            minutesId: "m_f7", noteId: "n_f7", taskId: "t_f7", materialId: "mat_f7",
            meetingJoinUrl: "wss://tingwu.test/ws?mc=f7"
        )

        actor StopTracker {
            private(set) var stopCount = 0
            func markStopped() { stopCount += 1 }
        }

        // 1. Body throws WS error -> stopClient & deleteTicket MUST still run before rethrowing!
        let provider1 = ReplayCleanupTrackingProvider()
        let tracker1 = StopTracker()
        do {
            let _: Int = try await TingwuLiveReplayLifecycle.runWithGuaranteedCleanup(
                ticket: ticket,
                provider: provider1,
                cleanupTicket: true,
                durationSec: 12,
                title: "replay",
                stopClient: { await tracker1.markStopped() },
                body: {
                    throw TingwuRealtimeError.handshakeTimedOut(15.0)
                }
            ).value
            Issue.record("Expected original TingwuRealtimeError to rethrow")
        } catch let err as TingwuRealtimeError {
            #expect(err == .handshakeTimedOut(15.0))
        }
        #expect(await tracker1.stopCount == 1)
        #expect(await provider1.deleteCount == 1)

        // 2. Body succeeds + deleteTicket throws -> ticketCleanedUp MUST be false!
        let provider2 = ReplayCleanupTrackingProvider()
        await provider2.setDeleteShouldThrow(true)
        let tracker2 = StopTracker()
        let outcomeFailDelete = try await TingwuLiveReplayLifecycle.runWithGuaranteedCleanup(
            ticket: ticket,
            provider: provider2,
            cleanupTicket: true,
            durationSec: 12,
            title: "replay",
            stopClient: { await tracker2.markStopped() },
            body: { 42 }
        )
        #expect(outcomeFailDelete.value == 42)
        #expect(outcomeFailDelete.ticketCleanedUp == false)
        #expect(await tracker2.stopCount == 1)
        #expect(await provider2.deleteCount == 1)

        // 3. Body succeeds + deleteTicket succeeds -> ticketCleanedUp == true!
        let provider3 = ReplayCleanupTrackingProvider()
        let outcomeSuccess = try await TingwuLiveReplayLifecycle.runWithGuaranteedCleanup(
            ticket: ticket,
            provider: provider3,
            cleanupTicket: true,
            durationSec: 12,
            title: "replay",
            stopClient: {},
            body: { 99 }
        )
        #expect(outcomeSuccess.value == 99)
        #expect(outcomeSuccess.ticketCleanedUp == true)
        #expect(await provider3.deleteCount == 1)
    }

    @Test("F7: OpenCLI deleteTicket rejects exit-0 unconfirmed statuses like not_in_space and reports ticketCleanedUp=false")
    func openCLIDeleteTicketRejectsUnconfirmedStatus() async throws {
        let ticket = TingwuSessionTicket(
            minutesId: "m_not_deleted",
            noteId: "n_not_deleted",
            taskId: "t_not_deleted",
            materialId: "mat_not_deleted",
            meetingJoinUrl: "wss://tingwu.test/ws?mc=f7"
        )
        let notInSpaceRunner = MockCommandRunner { _, _ in
            ProcessExecutionResult(
                exitCode: 0,
                stdout: #"{"ok":true,"data":[{"action":"delete","minutes_id":"m_not_deleted","status":"not_in_space"}]}"#,
                stderr: ""
            )
        }
        let opencli = OpenCLIQianwenRecordProvider(commandRunner: notInSpaceRunner, opencliPath: "/usr/local/bin/opencli")

        var didThrow = false
        do {
            try await opencli.deleteTicket(ticket)
        } catch let err as QianwenRecordError {
            didThrow = true
            #expect(err.localizedDescription.contains("not_in_space"))
        }
        #expect(didThrow == true)

        // End-to-end through TingwuLiveReplayLifecycle: exit-0 `not_in_space` MUST report ticketCleanedUp == false!
        let outcome = try await TingwuLiveReplayLifecycle.runWithGuaranteedCleanup(
            ticket: ticket,
            provider: opencli,
            cleanupTicket: true,
            durationSec: 10,
            title: "replay",
            stopClient: {},
            body: { "ok" }
        )
        #expect(outcome.value == "ok")
        #expect(outcome.ticketCleanedUp == false)
    }

    // MARK: - Batch 2.1: Dynamic Poll Timeout & Resume by Existing minutesId

    private actor MockResumableOfflineProvider: ResumableOfflineTranscriptionProviding {
        var result: QianwenOfflineTranscriptionResult
        private(set) var uploadSubmitCount: Int = 0
        private(set) var pollDirectCount: Int = 0
        private(set) var polledMinutesIds: [String] = []
        private(set) var receivedTimeouts: [Int] = []

        init(result: QianwenOfflineTranscriptionResult) {
            self.result = result
        }

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] { [] }
        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {}
        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {}

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            try await runOfflineTranscription(
                audioFileURL: audioFileURL,
                title: title,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress,
                onMinutesIdSubmitted: nil
            )
        }

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?,
            onMinutesIdSubmitted: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            uploadSubmitCount += 1
            receivedTimeouts.append(timeoutSec)
            _ = try Data(contentsOf: audioFileURL)
            await onMinutesIdSubmitted?(result.minutesId)
            await onProgress?("submitted & polled")
            return result
        }

        func pollOfflineTranscription(
            minutesId: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            pollDirectCount += 1
            polledMinutesIds.append(minutesId)
            receivedTimeouts.append(timeoutSec)
            await onProgress?("resumed poll done")
            return QianwenOfflineTranscriptionResult(
                minutesId: minutesId,
                noteId: result.noteId,
                paragraphs: result.paragraphs,
                chapters: result.chapters,
                summaryRaw: result.summaryRaw
            )
        }
    }

    @Test("Batch 2.1: OfflineRefinementService dynamic timeout formula clamps [240, 1800] and respects explicit caller override")
    func dynamicTimeoutFormulaAndCallerOverride() async throws {
        // Formula: min(1800, max(240, Int(mergedDurationSec * 0.6) + 180))
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: 0) == 240)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: 60) == 240)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: 100) == 240)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: 600) == 540)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: 1800) == 1260)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: 3600) == 1800)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: -10) == 240)
        #expect(OfflineRefinementService.dynamicTimeoutSeconds(forAudioDurationSec: .nan) == 240)

        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-timeout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Timeout Override Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        try AudioChunkEncoder().encode(
            samples: Self.makeSineSamples(durationSec: 1.0),
            format: .aac,
            to: chunksDir.appendingPathComponent("00001_me.m4a")
        )

        let mockResult = QianwenOfflineTranscriptionResult(
            minutesId: "min_timeout_1",
            noteId: "note_timeout_1",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 0, endMs: 1000, text: "超时测试语句")
            ],
            chapters: []
        )
        let provider = MockResumableOfflineProvider(result: mockResult)
        let service = OfflineRefinementService(store: store, ticketProvider: provider)

        // Default (timeoutSec == nil) uses dynamic timeout (240s for 1s audio).
        _ = try await service.refineSession(sessionId: meta.sessionId)
        // Explicit caller override MUST be respected.
        _ = try await service.refineSession(sessionId: meta.sessionId, timeoutSec: 777)

        #expect(await provider.receivedTimeouts == [240, 777])
    }

    @Test("Batch 2.1: resumeMinutesId skips upload/submit, polls existing job with dynamic timeout, and clears pendingRefinementMinutesId")
    func resumeMinutesIdSkipsUploadAndPollsExistingJobDirectly() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b21-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        var meta = try await store.createSession(
            title: "Resume Job Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )
        let sessionId = meta.sessionId
        let chunksDir = await store.chunksDirectory(for: sessionId)
        try AudioChunkEncoder().encode(
            samples: Self.makeSineSamples(durationSec: 1.0),
            format: .aac,
            to: chunksDir.appendingPathComponent("00001_remote.m4a")
        )
        // Manifest covers 100s..700s (600s span -> dynamicTimeoutSec = Int(600 * 0.6) + 180 = 540s, baseOffsetSec = 100s).
        try await store.appendAudioChunkManifest(
            AudioChunkManifestEntry(
                chunkId: "00001_remote",
                sequence: 1,
                track: .remote,
                relativeAudioPath: "chunks/00001_remote.m4a",
                startOffsetSec: 100.0,
                endOffsetSec: 700.0
            ),
            sessionId: sessionId
        )
        try await store.appendSegment(
            TranscriptSegment(
                chunkId: "00001_me",
                sequence: 1,
                speaker: .me,
                startOffsetSec: 105.0,
                endOffsetSec: 108.0,
                audioFile: "",
                status: .done,
                text: "我本地的发言必须保留"
            ),
            sessionId: meta.sessionId
        )

        // Part 1: Fresh submission invokes onMinutesIdSubmitted immediately upon submit.
        let freshResult = QianwenOfflineTranscriptionResult(
            minutesId: "min_submitted_01",
            noteId: "note_01",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p1", speakerId: "1", startMs: 1_000, endMs: 4_000, text: "首次精转结果")
            ],
            chapters: []
        )
        let freshProvider = MockResumableOfflineProvider(result: freshResult)
        let freshService = OfflineRefinementService(store: store, ticketProvider: freshProvider)

        actor SubmittedRecorder {
            private(set) var ids: [String] = []
            func record(_ id: String) { ids.append(id) }
        }
        let recorder = SubmittedRecorder()

        let freshRefined = try await freshService.refineSession(
            sessionId: sessionId,
            onMinutesIdSubmitted: { minutesId in
                await recorder.record(minutesId)
                // Simulate Coordinator persisting pendingRefinementMinutesId immediately on submit.
                if var m = try? await store.loadSession(sessionId: sessionId).metadata {
                    m.pendingRefinementMinutesId = minutesId
                    try? await store.updateSessionMetadata(m)
                }
            }
        )
        #expect(await recorder.ids == ["min_submitted_01"])
        #expect(await freshProvider.uploadSubmitCount == 1)
        #expect(await freshProvider.pollDirectCount == 0)
        // Must clear pendingRefinementMinutesId on successful commit!
        #expect(freshRefined.session.metadata.pendingRefinementMinutesId == nil)
        #expect(try await store.loadSession(sessionId: meta.sessionId).metadata.pendingRefinementMinutesId == nil)

        // Part 2: Resume an already-submitted minutesId -> skips merge & upload, polls directly with dynamic timeout 540s!
        meta = try await store.loadSession(sessionId: meta.sessionId).metadata
        meta.pendingRefinementMinutesId = "min_prev_42"
        try await store.updateSessionMetadata(meta)

        let resumeResult = QianwenOfflineTranscriptionResult(
            minutesId: "min_prev_42",
            noteId: "note_42",
            paragraphs: [
                QianwenOfflineParagraph(paragraphId: "p_res", speakerId: "2", startMs: 2_000, endMs: 5_000, text: "断点恢复精转结果")
            ],
            chapters: [
                MeetingChapter(id: "ch_res", startMs: 0, endMs: 10_000, headline: "恢复章节", summary: "直接拉取已有任务结果")
            ]
        )
        let resumeProvider = MockResumableOfflineProvider(result: resumeResult)
        let resumeService = OfflineRefinementService(store: store, ticketProvider: resumeProvider)

        let resumed = try await resumeService.refineSession(
            sessionId: meta.sessionId,
            resumeMinutesId: "min_prev_42"
        )

        #expect(await resumeProvider.uploadSubmitCount == 0)
        #expect(await resumeProvider.pollDirectCount == 1)
        #expect(await resumeProvider.polledMinutesIds == ["min_prev_42"])
        #expect(await resumeProvider.receivedTimeouts == [540])
        #expect(resumed.minutesId == "min_prev_42")
        #expect(resumed.mergedAudioURL == nil)
        #expect(resumed.session.metadata.pendingRefinementMinutesId == nil)
        // Base offset (100s) preserved cleanly when shifting resumed paragraph timestamps!
        let remoteSeg = resumed.session.segments.first { $0.speaker == .remote }
        #expect(remoteSeg?.text == "断点恢复精转结果")
        #expect(remoteSeg?.startOffsetSec == 102.0)
        #expect(remoteSeg?.endOffsetSec == 105.0)
        // Preserved local Me segment!
        #expect(resumed.session.segments.contains { $0.speaker == .me && $0.text == "我本地的发言必须保留" })
        // Cleared on disk!
        #expect(try await store.loadSession(sessionId: meta.sessionId).metadata.pendingRefinementMinutesId == nil)
    }

    @Test("BridgeQianwenRecordProvider conforms to ResumableOfflineTranscriptionProviding: emits minutesId immediately after submit and polls without re-uploading")
    func bridgeProviderResumableSubmitCallbackAndDirectPoll() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-bridge-resumable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let audioFile = tmpDir.appendingPathComponent("resumable.m4a")
        try Data("resumable-audio-bytes".utf8).write(to: audioFile)

        actor EventLog {
            private(set) var events: [String] = []
            func append(_ event: String) { events.append(event) }
        }

        // 1. Fresh submit invokes onMinutesIdSubmitted immediately after offline_start, BEFORE offline_poll!
        let submitLog = EventLog()
        let submitPollCounter = PollCounter()
        let submitRPC = MockRPCTransport { action, _ in
            await submitLog.append("rpc:\(action)")
            switch action {
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/resumable.m4a"),
                    "authorization": .string("OSS key:sig")
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/resumable.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_resumable_submit_1"), "note_id": .string("note_resumable_submit_1")])
            case "offline_poll":
                let n = await submitPollCounter.next()
                if n == 1 {
                    return .object(["transfer_task": .object(["status": .int(1)])])
                }
                return .object([
                    "transfer_task": .object([
                        "status": .int(0),
                        "transfer_info": .object([
                            "paragraphs": .array([
                                .object([
                                    "paragraph_id": .string("p_sub"),
                                    "speaker_id": .string("1"),
                                    "word_first_start": .int(500),
                                    "word_last_end": .int(2000),
                                    "words": .array([.object(["start": .int(500), "end": .int(2000), "text": .string("提交回调验证")])])
                                ])
                            ])
                        ])
                    ]),
                    "chapter_task": .object([
                        "status": .int(0),
                        "chapter_info": .array([
                            .object(["start": .int(0), "end": .int(2500), "headline": .string("提交章节"), "summary": .string("回调顺序正确")])
                        ])
                    ])
                ])
            default:
                return .object([:])
            }
        }
        let submitUploader = MockOSSUploader()
        let submitProvider = BridgeQianwenRecordProvider(
            bridge: submitRPC,
            ossUploader: submitUploader,
            pollIntervalSeconds: 0.01
        )
        let submitAsResumable: any ResumableOfflineTranscriptionProviding = submitProvider

        let submitRes = try await submitAsResumable.runOfflineTranscription(
            audioFileURL: audioFile,
            title: "Resumable Submit Test",
            includeSummary: false,
            timeoutSec: 10,
            onProgress: nil,
            onMinutesIdSubmitted: { minutesId in
                await submitLog.append("submitted:\(minutesId)")
            }
        )
        #expect(submitRes.minutesId == "min_resumable_submit_1")
        #expect(submitRes.noteId == "note_resumable_submit_1")
        #expect(submitRes.paragraphs.first?.text == "提交回调验证")
        #expect(submitRes.chapters.first?.headline == "提交章节")
        #expect(await submitLog.events == [
            "rpc:oss_token",
            "rpc:oss_callback",
            "rpc:offline_start",
            "submitted:min_resumable_submit_1",
            "rpc:offline_poll",
            "rpc:offline_poll"
        ])

        // 2. Direct pollOfflineTranscription polls an already-submitted minutesId without calling upload/submit!
        let directPollCounter = PollCounter()
        let directPollRPC = MockRPCTransport { action, payload in
            switch action {
            case "offline_poll":
                let n = await directPollCounter.next()
                if n == 1 {
                    return .object(["transfer_task": .object(["status": .int(1)])])
                }
                return .object([
                    "note_id": .string("note_discovered_99"),
                    "transfer_task": .object([
                        "status": .int(0),
                        "transfer_info": .object([
                            "paragraphs": .array([
                                .object([
                                    "paragraph_id": .string("p_poll"),
                                    "speaker_id": .string("2"),
                                    "word_first_start": .int(1000),
                                    "word_last_end": .int(3000),
                                    "words": .array([.object(["start": .int(1000), "end": .int(3000), "text": .string("直接轮询恢复成功")])])
                                ])
                            ])
                        ])
                    ]),
                    "chapter_task": .object([
                        "status": .int(0),
                        "chapter_info": .array([
                            .object(["start": .int(0), "end": .int(3500), "headline": .string("恢复章节"), "summary": .string("跳过上传与提交")])
                        ])
                    ])
                ])
            case "offline_summary":
                #expect(payload["minutes_id"] == .string("min_resumable_poll_only_99"))
                #expect(payload["note_id"] == .string("note_discovered_99"))
                return .object(["summaryRaw": .string("恢复后的 AI 纪要")])
            default:
                Issue.record("Unexpected RPC action during pollOfflineTranscription: \(action)")
                return .object([:])
            }
        }
        let directPollUploader = MockOSSUploader()
        let directPollProvider = BridgeQianwenRecordProvider(
            bridge: directPollRPC,
            ossUploader: directPollUploader,
            pollIntervalSeconds: 0.01
        )

        let pollRes = try await directPollProvider.pollOfflineTranscription(
            minutesId: "min_resumable_poll_only_99",
            includeSummary: true,
            timeoutSec: 10
        )
        #expect(pollRes.minutesId == "min_resumable_poll_only_99")
        #expect(pollRes.noteId == "note_discovered_99")
        #expect(pollRes.paragraphs.first?.text == "直接轮询恢复成功")
        #expect(pollRes.chapters.first?.headline == "恢复章节")
        #expect(pollRes.summaryRaw == "恢复后的 AI 纪要")
        #expect(await directPollUploader.puts.isEmpty)
        let directPollActions = await directPollRPC.calls.map(\.action)
        #expect(directPollActions == ["offline_poll", "offline_poll", "offline_summary"])
        #expect(await directPollRPC.calls.first?.payload["minutes_id"] == .string("min_resumable_poll_only_99"))

        // 3. Post-submit failure still emits minutesId first, and subsequent resume reuses remembered note_id!
        let failSubmitLog = EventLog()
        let failRPC = MockRPCTransport { action, _ in
            switch action {
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/retry.m4a"),
                    "authorization": .string("OSS key:sig")
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/retry.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_resumable_retry_7"), "note_id": .string("note_resumable_retry_7")])
            case "offline_poll":
                throw QianwenRecordError.qianwenNotLoggedIn
            default:
                return .object([:])
            }
        }
        let failProvider = BridgeQianwenRecordProvider(
            bridge: failRPC,
            ossUploader: MockOSSUploader(),
            pollIntervalSeconds: 0.01
        )
        do {
            _ = try await failProvider.runOfflineTranscription(
                audioFileURL: audioFile,
                title: "PostSubmitFail",
                includeSummary: false,
                timeoutSec: 10,
                onMinutesIdSubmitted: { id in
                    await failSubmitLog.append(id)
                }
            )
            Issue.record("Expected post-submit-auth-expired error")
        } catch let err as QianwenRecordError {
            if case .rpcFailed(let code, _) = err {
                #expect(code == "post-submit-auth-expired")
            } else {
                Issue.record("Expected rpcFailed(post-submit-auth-expired), got \(err)")
            }
        }
        #expect(await failSubmitLog.events == ["min_resumable_retry_7"])

        let resumeRPC = MockRPCTransport { action, _ in
            guard action == "offline_poll" else {
                Issue.record("Unexpected RPC action on resume: \(action)")
                return .object([:])
            }
            return .object([
                "transfer_task": .object([
                    "status": .int(0),
                    "transfer_info": .object([
                        "paragraphs": .array([
                            .object(["paragraph_id": .string("p_r"), "speaker_id": .string("1"), "start": .int(0), "end": .int(1000), "text": .string("断点续查成功")])
                        ])
                    ])
                ]),
                "chapter_task": .object(["status": .int(0), "chapter_info": .array([])])
            ])
        }
        let resumeProvider = BridgeQianwenRecordProvider(
            bridge: resumeRPC,
            ossUploader: MockOSSUploader(),
            pollIntervalSeconds: 0.01
        )
        let resumedRes = try await resumeProvider.pollOfflineTranscription(
            minutesId: "min_resumable_retry_7",
            includeSummary: false,
            timeoutSec: 10
        )
        #expect(resumedRes.minutesId == "min_resumable_retry_7")
        #expect(resumedRes.noteId == "note_resumable_retry_7")
        #expect(resumedRes.paragraphs.first?.text == "断点续查成功")
        let resumeCalls = await resumeRPC.calls
        #expect(resumeCalls.count == 1)
        #expect(resumeCalls[0].action == "offline_poll")
        #expect(resumeCalls[0].payload["minutes_id"] == .string("min_resumable_retry_7"))
        #expect(resumeCalls[0].payload["note_id"] == .string("note_resumable_retry_7"))
    }

    @Test("CompositeQianwenRecordProvider conforms to ResumableOfflineTranscriptionProviding and handles fallback cleanly")
    func compositeProviderResumableForwardingAndFallback() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-comp-resumable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let audioFile = tmpDir.appendingPathComponent("comp.m4a")
        try Data("comp-audio".utf8).write(to: audioFile)

        actor IdRecorder {
            private(set) var ids: [String] = []
            func record(_ id: String) { ids.append(id) }
        }

        // 1. Auto mode with ready Bridge forwards both runOfflineTranscription(..., onMinutesIdSubmitted:) and pollOfflineTranscription.
        let bridgeRPC = MockRPCTransport { action, _ in
            switch action {
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/comp.m4a"),
                    "authorization": .string("OSS key:sig")
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/comp.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_comp_1"), "note_id": .string("note_comp_1")])
            case "offline_poll":
                return .object([
                    "transfer_task": .object([
                        "status": .int(0),
                        "transfer_info": .object([
                            "paragraphs": .array([
                                .object(["paragraph_id": .string("p1"), "speaker_id": .string("1"), "start": .int(0), "end": .int(1000), "text": .string("组合路由成功")])
                            ])
                        ])
                    ]),
                    "chapter_task": .object(["status": .int(0), "chapter_info": .array([])])
                ])
            default:
                return .object([:])
            }
        }
        let opencliFallback = MockOfflineTicketProvider(result: QianwenOfflineTranscriptionResult(
            minutesId: "min_cli_fallback",
            noteId: "note_cli_fallback",
            paragraphs: [QianwenOfflineParagraph(paragraphId: "p_cli", speakerId: "1", startMs: 0, endMs: 1000, text: "CLI 回落")],
            chapters: []
        ))
        let readyComposite = CompositeQianwenRecordProvider(
            sourceProvider: { .auto },
            bridgeProvider: BridgeQianwenRecordProvider(bridge: bridgeRPC, ossUploader: MockOSSUploader(), pollIntervalSeconds: 0.01),
            opencliProvider: opencliFallback,
            isBridgeReady: { true },
            isBridgeConnected: { true }
        )
        let readyAsResumable: any ResumableOfflineTranscriptionProviding = readyComposite

        let recorder = IdRecorder()
        let compSubmit = try await readyAsResumable.runOfflineTranscription(
            audioFileURL: audioFile,
            title: "Composite Submit",
            includeSummary: false,
            timeoutSec: 10,
            onProgress: nil,
            onMinutesIdSubmitted: { id in await recorder.record(id) }
        )
        #expect(compSubmit.minutesId == "min_comp_1")
        #expect(await recorder.ids == ["min_comp_1"])
        #expect(await opencliFallback.offlineCallCount == 0)

        let compPoll = try await readyAsResumable.pollOfflineTranscription(
            minutesId: "min_comp_1",
            includeSummary: false,
            timeoutSec: 10,
            onProgress: nil
        )
        #expect(compPoll.minutesId == "min_comp_1")
        #expect(compPoll.paragraphs.first?.text == "组合路由成功")

        // 2. Auto mode when Bridge is unavailable falls back to OpenCLI on submit and reports clear error when OpenCLI lacks standalone poll.
        let offlineCompositeWithNonResumableOpenCLI = CompositeQianwenRecordProvider(
            sourceProvider: { .auto },
            bridgeProvider: BridgeQianwenRecordProvider(bridge: bridgeRPC, ossUploader: MockOSSUploader(), pollIntervalSeconds: 0.01),
            opencliProvider: opencliFallback,
            isBridgeReady: { false },
            isBridgeConnected: { false }
        )
        let cliRecorder = IdRecorder()
        let fbSubmit = try await offlineCompositeWithNonResumableOpenCLI.runOfflineTranscription(
            audioFileURL: audioFile,
            title: "Composite Fallback",
            includeSummary: false,
            timeoutSec: 10,
            onMinutesIdSubmitted: { id in await cliRecorder.record(id) }
        )
        #expect(fbSubmit.minutesId == "min_cli_fallback")
        #expect(await cliRecorder.ids == ["min_cli_fallback"])
        #expect(await opencliFallback.offlineCallCount == 1)

        do {
            _ = try await offlineCompositeWithNonResumableOpenCLI.pollOfflineTranscription(
                minutesId: "min_comp_1",
                includeSummary: false,
                timeoutSec: 10
            )
            Issue.record("Expected clear invalidResponse error when OpenCLI does not support standalone poll")
        } catch let err as QianwenRecordError {
            if case .invalidResponse(let detail) = err {
                #expect(detail.contains("min_comp_1"))
            } else {
                Issue.record("Expected .invalidResponse for unsupported OpenCLI poll, got \(err)")
            }
        }

        // 3. Auto mode when Bridge is unavailable falls back to OpenCLI on poll ONLY if OpenCLI supports ResumableOfflineTranscriptionProviding.
        let resumableOpenCLI = MockResumableOfflineProvider(result: QianwenOfflineTranscriptionResult(
            minutesId: "min_resumable_cli",
            noteId: "note_resumable_cli",
            paragraphs: [QianwenOfflineParagraph(paragraphId: "p_rc", speakerId: "1", startMs: 0, endMs: 1000, text: "Resumable OpenCLI 轮询")],
            chapters: []
        ))
        let offlineCompositeWithResumableOpenCLI = CompositeQianwenRecordProvider(
            sourceProvider: { .auto },
            bridgeProvider: BridgeQianwenRecordProvider(bridge: bridgeRPC, ossUploader: MockOSSUploader(), pollIntervalSeconds: 0.01),
            opencliProvider: resumableOpenCLI,
            isBridgeReady: { false },
            isBridgeConnected: { false }
        )
        let fbPoll = try await offlineCompositeWithResumableOpenCLI.pollOfflineTranscription(
            minutesId: "min_resumable_cli",
            includeSummary: false,
            timeoutSec: 10
        )
        #expect(fbPoll.minutesId == "min_resumable_cli")
        #expect(await resumableOpenCLI.pollDirectCount == 1)
        #expect(await resumableOpenCLI.uploadSubmitCount == 0)

        // 4. Companion-only mode throws .bridgeNotConnected when Bridge is disconnected.
        let companionOnlyComposite = CompositeQianwenRecordProvider(
            sourceProvider: { .companionExtension },
            bridgeProvider: BridgeQianwenRecordProvider(bridge: bridgeRPC, ossUploader: MockOSSUploader(), pollIntervalSeconds: 0.01),
            opencliProvider: resumableOpenCLI,
            isBridgeReady: { false },
            isBridgeConnected: { false }
        )
        do {
            _ = try await companionOnlyComposite.pollOfflineTranscription(
                minutesId: "min_comp_1",
                includeSummary: false,
                timeoutSec: 10
            )
            Issue.record("Expected .bridgeNotConnected in companionExtension mode")
        } catch let err as QianwenRecordError {
            #expect(err == .bridgeNotConnected)
        }
    }

    private actor RecordingCommandRunner: CommandRunning {
        let result: ProcessExecutionResult
        private(set) var lastExecutable: String?
        private(set) var lastArguments: [String]?
        private(set) var lastTimeoutSeconds: TimeInterval?

        init(result: ProcessExecutionResult) {
            self.result = result
        }

        func run(
            executable: String,
            arguments: [String],
            timeoutSeconds: TimeInterval
        ) async -> ProcessExecutionResult {
            lastExecutable = executable
            lastArguments = arguments
            lastTimeoutSeconds = timeoutSeconds
            return result
        }
    }

    @Test("OpenCLIQianwenRecordProvider.checkConnection succeeds on valid JSON list output")
    func openCLICheckConnectionSuccess() async throws {
        let runner = RecordingCommandRunner(
            result: ProcessExecutionResult(
                exitCode: 0,
                stdout: "Update available: 1.2.3\n{\"data\":[{\"minutes_id\":\"min_1\"}]}",
                stderr: ""
            )
        )
        let provider = OpenCLIQianwenRecordProvider(
            commandRunner: runner,
            opencliPath: "/opt/homebrew/bin/opencli"
        )
        let detail = try await provider.checkConnection()
        #expect(detail == "opencli 通道正常（/opt/homebrew/bin/opencli）")
        #expect(await runner.lastExecutable == "/opt/homebrew/bin/opencli")
        #expect(await runner.lastArguments == ["qianwen-record", "list", "--limit", "1", "-f", "json"])
        #expect(await runner.lastTimeoutSeconds == 25)
    }

    @Test("OpenCLIQianwenRecordProvider.checkConnection fails cleanly on non-zero exit (not logged in)")
    func openCLICheckConnectionNonZeroExit() async throws {
        let runner = RecordingCommandRunner(
            result: ProcessExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "Error: qianwen cookie missing or not logged in\nPlease login first"
            )
        )
        let provider = OpenCLIQianwenRecordProvider(
            commandRunner: runner,
            opencliPath: "/usr/local/bin/opencli"
        )
        do {
            _ = try await provider.checkConnection()
            Issue.record("Expected commandFailed error on non-zero exit")
        } catch let err as QianwenRecordError {
            if case .commandFailed(let command, let exitCode, let detail) = err {
                #expect(command == "opencli qianwen-record list")
                #expect(exitCode == 1)
                #expect(detail.contains("not logged in"))
            } else {
                Issue.record("Expected .commandFailed, got \(err)")
            }
        }
    }

    @Test("OpenCLIQianwenRecordProvider.checkConnection rejects non-JSON / login HTML output")
    func openCLICheckConnectionInvalidJSON() async throws {
        let runner = RecordingCommandRunner(
            result: ProcessExecutionResult(
                exitCode: 0,
                stdout: "<html><body>Please sign in to Qianwen</body></html>",
                stderr: ""
            )
        )
        let provider = OpenCLIQianwenRecordProvider(
            commandRunner: runner,
            opencliPath: "/usr/local/bin/opencli"
        )
        do {
            _ = try await provider.checkConnection()
            Issue.record("Expected invalidResponse error on non-JSON stdout")
        } catch let err as QianwenRecordError {
            if case .invalidResponse = err {
                // expected
            } else {
                Issue.record("Expected .invalidResponse, got \(err)")
            }
        }
    }

    @Test("OpenCLIQianwenRecordProvider.checkConnection throws opencliNotFound when binary is missing")
    func openCLICheckConnectionMissingBinary() async throws {
        let runner = RecordingCommandRunner(
            result: ProcessExecutionResult(exitCode: 0, stdout: "[]", stderr: "")
        )
        let provider = OpenCLIQianwenRecordProvider(
            commandRunner: runner,
            opencliPath: nil,
            binaryResolver: { nil }
        )
        do {
            _ = try await provider.checkConnection()
            Issue.record("Expected opencliNotFound when binary cannot be resolved")
        } catch let err as QianwenRecordError {
            #expect(err == .opencliNotFound)
        }
    }

    @Test("OpenCLIQianwenRecordProvider.checkConnection rejects exit-0 business error JSON payloads")
    func openCLICheckConnectionRejectsBusinessErrorJSON() async throws {
        let runner = RecordingCommandRunner(
            result: ProcessExecutionResult(
                exitCode: 0,
                stdout: #"{"ok":false,"error":"qianwen session expired"}"#,
                stderr: ""
            )
        )
        let provider = OpenCLIQianwenRecordProvider(
            commandRunner: runner,
            opencliPath: "/usr/local/bin/opencli"
        )
        do {
            _ = try await provider.checkConnection()
            Issue.record("Expected commandFailed on ok=false JSON payload")
        } catch let err as QianwenRecordError {
            if case .commandFailed(_, _, let detail) = err {
                #expect(detail.contains("session expired"))
            } else {
                Issue.record("Expected .commandFailed, got \(err)")
            }
        }
    }

    @Test("OpenCLIQianwenRecordProvider.finishTicket passes --duration-ms and bounded --realtime-paragraphs-json")
    func openCLIFinishTicketPassesDurationMsAndBoundedParagraphs() async throws {
        let runner = RecordingCommandRunner(
            result: ProcessExecutionResult(
                exitCode: 0,
                stdout: #"[{"action":"finish","status":"finished"}]"#,
                stderr: ""
            )
        )
        let provider = OpenCLIQianwenRecordProvider(
            commandRunner: runner,
            opencliPath: "/usr/local/bin/opencli"
        )
        let ticket = TingwuSessionTicket(
            minutesId: "min_cli_1",
            noteId: "note_cli_1",
            taskId: "task_cli_1",
            materialId: "mat_cli_1",
            meetingJoinUrl: ""
        )
        try await provider.finishTicket(
            ticket,
            durationMs: 6543,
            title: "CLI 测试",
            realtimeParagraphs: [
                TingwuRealtimeParagraph(speaker: "发言人1", content: "第一句", wordFirstStartMs: 120),
                TingwuRealtimeParagraph(speaker: "", content: "   ", wordFirstStartMs: 200)
            ]
        )

        let args = await runner.lastArguments ?? []
        #expect(args.contains("--duration-ms"))
        #expect(args.contains("6543"))
        #expect(args.contains("--duration"))
        #expect(args.contains("7"))
        #expect(args.contains("--realtime-paragraphs-json"))
        if let jsonIdx = args.firstIndex(of: "--realtime-paragraphs-json"), jsonIdx + 1 < args.count {
            let jsonText = args[jsonIdx + 1]
            let decoded = try JSONDecoder().decode([TingwuRealtimeParagraph].self, from: Data(jsonText.utf8))
            #expect(decoded == [TingwuRealtimeParagraph(speaker: "发言人1", content: "第一句", wordFirstStartMs: 120)])
        } else {
            Issue.record("Missing --realtime-paragraphs-json value")
        }

        // Verify 60KB cap keeps latest paragraphs within budget
        let huge = (0..<400).map { idx in
            TingwuRealtimeParagraph(
                speaker: "发言人1",
                content: "段落\(idx)_" + String(repeating: "测", count: 120),
                wordFirstStartMs: idx * 1000
            )
        }
        let bounded = OpenCLIQianwenRecordProvider.encodeBoundedRealtimeParagraphsJSON(huge, maxBytes: 60_000)
        #expect(bounded != nil)
        #expect((bounded?.utf8.count ?? Int.max) <= 60_000)
        #expect(bounded?.contains("段落399_") == true)
    }

    @Test("BridgeQianwenRecordProvider sends skip_chat_bind=true on ticket_finish and offline_start when skipChatBindProvider returns true")
    func bridgeProviderSendsSkipChatBindWhenEnabled() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-skip-bind-true-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let audioFile = tmpDir.appendingPathComponent("sample.m4a")
        try Data("skip-bind-audio".utf8).write(to: audioFile)

        let rpc = MockRPCTransport { action, _ in
            switch action {
            case "ticket_finish":
                return .object(["status": .string("finished")])
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/sample.m4a"),
                    "authorization": .string("OSS key:sig"),
                    "content_type": .string("application/octet-stream"),
                    "endpoint": .string("oss-cn-beijing.aliyuncs.com"),
                    "bucket": .string("qw-bucket"),
                    "oss_headers": .array([])
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/sample.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_skip_1"), "note_id": .string("note_skip_1")])
            case "offline_poll":
                return .object([
                    "transfer_task": .object(["status": .int(0), "transfer_info": .object(["paragraphs": .array([])])]),
                    "chapter_task": .object(["status": .int(0), "chapter_info": .array([])])
                ])
            default:
                return .object([:])
            }
        }
        let provider = BridgeQianwenRecordProvider(
            bridge: rpc,
            ossUploader: MockOSSUploader(),
            pollIntervalSeconds: 0.01,
            skipChatBindProvider: { true }
        )
        let ticket = TingwuSessionTicket(
            minutesId: "min_fin_skip",
            noteId: "note_fin_skip",
            taskId: "task_fin_skip",
            materialId: "mat_fin_skip",
            meetingJoinUrl: ""
        )

        try await provider.finishTicket(
            ticket,
            durationMs: 4200,
            title: "Auto Cleanup Finish",
            realtimeParagraphs: [
                TingwuRealtimeParagraph(speaker: "发言人1", content: "测试跳过绑定", wordFirstStartMs: 100)
            ]
        )
        let offlineResult = try await provider.runOfflineTranscription(
            audioFileURL: audioFile,
            title: "Auto Cleanup Offline",
            includeSummary: false,
            timeoutSec: 10
        )
        #expect(offlineResult.minutesId == "min_skip_1")

        let calls = await rpc.calls
        let finishCall = calls.first { $0.action == "ticket_finish" }
        #expect(finishCall != nil)
        #expect(finishCall?.payload["skip_chat_bind"] == .bool(true))
        #expect(finishCall?.payload["minutes_id"] == .string("min_fin_skip"))

        let offlineStartCall = calls.first { $0.action == "offline_start" }
        #expect(offlineStartCall != nil)
        #expect(offlineStartCall?.payload["skip_chat_bind"] == .bool(true))
        #expect(offlineStartCall?.payload["backup_audio_url"] == .string("https://cdn.example.com/sample.m4a"))
        #expect(offlineStartCall?.payload["title"] == .string("Auto Cleanup Offline"))

        // Also verify CompositeQianwenRecordProvider convenience init forwards skipChatBindProvider.
        let compositeRPC = MockRPCTransport { action, _ in
            action == "ticket_finish" ? .object(["status": .string("finished")]) : .object([:])
        }
        let composite = CompositeQianwenRecordProvider(
            source: .companionExtension,
            bridge: compositeRPC,
            ossUploader: MockOSSUploader(),
            skipChatBindProvider: { true }
        )
        try await composite.finishTicket(ticket, durationSec: 5, title: "Composite Skip")
        let compositeFinishCall = await compositeRPC.calls.first { $0.action == "ticket_finish" }
        #expect(compositeFinishCall?.payload["skip_chat_bind"] == .bool(true))
    }

    @Test("BridgeQianwenRecordProvider omits skip_chat_bind on ticket_finish and offline_start by default")
    func bridgeProviderOmitsSkipChatBindByDefault() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-skip-bind-default-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let audioFile = tmpDir.appendingPathComponent("sample.m4a")
        try Data("default-bind-audio".utf8).write(to: audioFile)

        let rpc = MockRPCTransport { action, _ in
            switch action {
            case "ticket_finish":
                return .object(["status": .string("finished")])
            case "oss_token":
                return .object([
                    "host": .string("https://oss.example.com"),
                    "object": .string("uploads/sample.m4a"),
                    "authorization": .string("OSS key:sig"),
                    "content_type": .string("application/octet-stream"),
                    "endpoint": .string("oss-cn-beijing.aliyuncs.com"),
                    "bucket": .string("qw-bucket"),
                    "oss_headers": .array([])
                ])
            case "oss_callback":
                return .object(["material_cdn_url": .string("https://cdn.example.com/sample.m4a")])
            case "offline_start":
                return .object(["minutes_id": .string("min_def_1"), "note_id": .string("note_def_1")])
            case "offline_poll":
                return .object([
                    "transfer_task": .object(["status": .int(0), "transfer_info": .object(["paragraphs": .array([])])]),
                    "chapter_task": .object(["status": .int(0), "chapter_info": .array([])])
                ])
            default:
                return .object([:])
            }
        }
        let provider = BridgeQianwenRecordProvider(
            bridge: rpc,
            ossUploader: MockOSSUploader(),
            pollIntervalSeconds: 0.01
        )
        let ticket = TingwuSessionTicket(
            minutesId: "min_fin_def",
            noteId: "note_fin_def",
            taskId: "task_fin_def",
            materialId: "mat_fin_def",
            meetingJoinUrl: ""
        )

        try await provider.finishTicket(
            ticket,
            durationMs: 4200,
            title: "Keep Cloud Finish",
            realtimeParagraphs: []
        )
        let offlineResult = try await provider.runOfflineTranscription(
            audioFileURL: audioFile,
            title: "Keep Cloud Offline",
            includeSummary: false,
            timeoutSec: 10
        )
        #expect(offlineResult.minutesId == "min_def_1")

        let calls = await rpc.calls
        let finishCall = calls.first { $0.action == "ticket_finish" }
        #expect(finishCall != nil)
        #expect(finishCall?.payload["skip_chat_bind"] == nil)

        let offlineStartCall = calls.first { $0.action == "offline_start" }
        #expect(offlineStartCall != nil)
        #expect(offlineStartCall?.payload["skip_chat_bind"] == nil)
    }
}
