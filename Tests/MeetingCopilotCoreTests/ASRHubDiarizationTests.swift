import Foundation
import os
import Testing
@testable import MeetingCopilotCore

@Suite("ASRHub Diarization Phase 1 & Phase 2")
struct ASRHubDiarizationTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockASRURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempAudioFile(ext: String = "m4a") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-diarize-\(UUID().uuidString).\(ext)")
        try Data("FAKE_AUDIO_BYTES_DIARIZE".utf8).write(to: url)
        return url
    }

    private static func readRequestBody(_ request: URLRequest) -> String {
        if let body = request.httpBody {
            return String(data: body, encoding: .utf8) ?? ""
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - 1. ASRHealthStatus backward-compatible decoding

    @Test("ASRHealthStatus decodes diarization capability fields and defaults to false for legacy servers")
    func healthStatusDiarizationDecoding() throws {
        let modernJSON = Data("""
        {
          "status": "ok",
          "asr_enabled": true,
          "enabled_providers": ["local_sensevoice", "doubao"],
          "streaming_ws": true,
          "diarization_enabled": true,
          "diarization_available": true,
          "diarization_engine": "sherpa_onnx",
          "diarization_online_supported": true
        }
        """.utf8)
        let modern = try JSONDecoder().decode(ASRHealthStatus.self, from: modernJSON)
        #expect(modern.isHealthy)
        #expect(modern.diarizationEnabled == true)
        #expect(modern.diarizationAvailable == true)
        #expect(modern.diarizationEngine == "sherpa_onnx")
        #expect(modern.diarizationOnlineSupported == true)

        let legacyJSON = Data("""
        {
          "status": "ok",
          "asr_enabled": true,
          "enabled_providers": ["doubao"]
        }
        """.utf8)
        let legacy = try JSONDecoder().decode(ASRHealthStatus.self, from: legacyJSON)
        #expect(legacy.isHealthy)
        #expect(legacy.diarizationEnabled == false)
        #expect(legacy.diarizationAvailable == false)
        #expect(legacy.diarizationEngine == nil)
        #expect(legacy.diarizationOnlineSupported == false)
    }

    // MARK: - 2. TranscriptSegment.formatDiarizedSpeakerLabel

    @Test("formatDiarizedSpeakerLabel normalizes SPEAKER_00/SPEAKER_01/numeric/speakerName across dual and micOnly")
    func formatDiarizedSpeakerLabelRules() {
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "SPEAKER_00", track: .me, recordingMode: .micOnly) == "发言人1")
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "SPEAKER_01", track: .me, recordingMode: .micOnly) == "发言人1")
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "SPEAKER_02", track: .remote, recordingMode: .dual) == "对方·发言人2")
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "1", track: .me, recordingMode: .micOnly) == "发言人1")
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "发言人3", track: .remote, recordingMode: .dual) == "对方·发言人3")

        // Voiceprint speakerName takes precedence over rawSpeakerId
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "SPEAKER_01", speakerName: "张三", track: .me, recordingMode: .micOnly) == "张三")
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "SPEAKER_02", speakerName: "李四", track: .remote, recordingMode: .dual) == "对方·李四")
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: nil, speakerName: "王五", track: .me, recordingMode: .micOnly) == "王五")

        // Dual mode .me track always returns nil
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "SPEAKER_01", speakerName: "张三", track: .me, recordingMode: .dual) == nil)
        #expect(TranscriptSegment.formatDiarizedSpeakerLabel(rawSpeakerId: "   ", speakerName: "  ", track: .remote, recordingMode: .dual) == nil)
    }

    // MARK: - 3. AppConfig backward-compatible decoding

    @Test("AppConfig decodes offlineRefinementBackend and asrHubOnlineDiarizationEnabled with safe legacy defaults")
    func appConfigDiarizationDecoding() throws {
        let legacyJSON = Data("{}".utf8)
        let decodedLegacy = try JSONDecoder().decode(AppConfig.self, from: legacyJSON)
        #expect(decodedLegacy.offlineRefinementBackend == .auto)
        #expect(decodedLegacy.asrHubOnlineDiarizationEnabled == true)

        var custom = AppConfig()
        custom.offlineRefinementBackend = .asrHubLocal
        custom.asrHubOnlineDiarizationEnabled = false
        let encoded = try JSONEncoder().encode(custom)
        let roundTripped = try JSONDecoder().decode(AppConfig.self, from: encoded)
        #expect(roundTripped.offlineRefinementBackend == .asrHubLocal)
        #expect(roundTripped.asrHubOnlineDiarizationEnabled == false)
    }

    // MARK: - 4. ASRHubClient multipart diarize/local_only + verbose_json + /api/jobs polling

    @Test("ASRHubClient encodes diarize/session_id/track/local_only and decodes multi-subsegment verbose_json")
    func clientDiarizedTranscriptionAndMultipartEncoding() async throws {
        let host = "asr-diarize-\(UUID().uuidString.prefix(8)).test"
        let capturedBody = OSAllocatedUnfairLock<String>(initialState: "")
        MockASRURLProtocol.register(host: host) { request in
            let bodyStr = Self.readRequestBody(request)
            capturedBody.withLock { $0 = bodyStr }

            let json = Data("""
            {
              "text": "这个接口明天能提测吗？没问题，下午三点前给到。",
              "provider": "local_sensevoice",
              "diarized": true,
              "speaker_id": "SPEAKER_01",
              "segments": [
                {
                  "id": 0,
                  "start": 0.12,
                  "end": 3.80,
                  "text": "这个接口明天能提测吗？",
                  "speaker_id": "SPEAKER_01",
                  "speaker_name": null,
                  "speaker_confidence": "high",
                  "provider": "local_sensevoice"
                },
                {
                  "id": 1,
                  "start": 4.05,
                  "end": 8.10,
                  "text": "没问题，下午三点前给到。",
                  "speaker_id": "SPEAKER_02",
                  "speaker_name": "王工",
                  "speaker_confidence": "high",
                  "provider": "local_sensevoice"
                }
              ]
            }
            """.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, json)
        }
        defer { MockASRURLProtocol.unregister(host: host) }

        let fileURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = try ASRHubClient(baseURLString: "http://\(host)", session: makeMockSession())
        let result = try await client.transcribe(
            fileURL: fileURL,
            provider: "local_sensevoice",
            diarize: true,
            sessionId: "20261213-090000_review",
            track: .remote,
            localOnly: true
        )

        let body = capturedBody.withLock { $0 }
        #expect(body.contains("name=\"response_format\"\r\n\r\nverbose_json\r\n"))
        #expect(body.contains("name=\"diarize\"\r\n\r\ntrue\r\n"))
        #expect(body.contains("name=\"session_id\"\r\n\r\n20261213-090000_review\r\n"))
        #expect(body.contains("name=\"track\"\r\n\r\nremote\r\n"))
        #expect(body.contains("name=\"local_only\"\r\n\r\ntrue\r\n"))

        guard case .diarized(let subs, let usedProvider) = result else {
            Issue.record("Expected .diarized result, got \(result)")
            return
        }
        #expect(usedProvider == "local_sensevoice")
        #expect(subs.count == 2)
        #expect(subs[0].speakerId == "SPEAKER_01")
        #expect(subs[0].startOffsetSec == 0.12)
        #expect(subs[1].speakerId == "SPEAKER_02")
        #expect(subs[1].speakerName == "王工")
        #expect(subs[1].endOffsetSec == 8.10)
    }

    @Test("ASRHubClient submits POST /api/jobs and polls GET /api/jobs/{id} until done")
    func clientSubmitsAndPollsDiarizationJob() async throws {
        let host = "asr-jobs-\(UUID().uuidString.prefix(8)).test"
        let pollCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let capturedSubmitBody = OSAllocatedUnfairLock<String>(initialState: "")

        MockASRURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST" && path == "/api/jobs" {
                capturedSubmitBody.withLock { $0 = Self.readRequestBody(request) }
                let json = Data(#"{"job_id":"job_diar_42","status":"queued"}"#.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, json)
            }
            if request.httpMethod == "GET" && path == "/api/jobs/job_diar_42" {
                let n = pollCounter.withLock { count -> Int in
                    count += 1
                    return count
                }
                if n == 1 {
                    let json = Data(#"{"job_id":"job_diar_42","status":"diarizing"}"#.utf8)
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
                let json = Data("""
                {
                  "job_id": "job_diar_42",
                  "status": "done",
                  "provider": "local_sensevoice",
                  "segments": [
                    {
                      "index": 0,
                      "start_s": 0.5,
                      "end_s": 3.2,
                      "start_ms": 500,
                      "end_ms": 3200,
                      "speaker_id": "SPEAKER_01",
                      "speaker_name": null,
                      "text": "我们先对齐接口契约。",
                      "provider": "local_sensevoice"
                    },
                    {
                      "index": 1,
                      "start_s": 3.5,
                      "end_s": 6.8,
                      "start_ms": 3500,
                      "end_ms": 6800,
                      "speaker_id": "SPEAKER_02",
                      "speaker_name": "张总",
                      "text": "同意，今天先落 Phase 1 和 Phase 2。",
                      "provider": "local_sensevoice"
                    }
                  ]
                }
                """.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockASRURLProtocol.unregister(host: host) }

        let fileURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = try ASRHubClient(baseURLString: "http://\(host)", session: makeMockSession())
        let submitted = try await client.submitDiarizationJob(
            audioFileURL: fileURL,
            provider: "local_sensevoice",
            sessionId: "sess_123",
            track: "mic",
            localOnly: true
        )
        #expect(submitted.jobId == "job_diar_42")
        let submitBody = capturedSubmitBody.withLock { $0 }
        #expect(submitBody.contains("name=\"diarize\"\r\n\r\ntrue\r\n"))
        #expect(submitBody.contains("name=\"local_only\"\r\n\r\ntrue\r\n"))
        #expect(submitBody.contains("name=\"session_id\"\r\n\r\nsess_123\r\n"))
        #expect(submitBody.contains("name=\"track\"\r\n\r\nmic\r\n"))

        let progressMessages = OSAllocatedUnfairLock<[String]>(initialState: [])
        let done = try await client.pollDiarizationJob(
            jobId: submitted.jobId,
            timeoutSeconds: 15,
            pollIntervalSeconds: 0.05,
            onProgress: { msg in
                progressMessages.withLock { $0.append(msg) }
            }
        )
        #expect(done.status == "done")
        #expect(done.segments?.count == 2)
        #expect(done.segments?[1].speakerName == "张总")
        #expect(progressMessages.withLock { $0.contains(where: { $0.contains("声纹") }) })
    }

    // MARK: - 5. TranscriptionQueue online diarization + multi-subsegment expansion + idempotent retry

    private actor RecordingDiarizingTranscriber: ASRTranscribing {
        struct Call: Sendable {
            let fileURL: URL
            let diarize: Bool
            let sessionId: String?
            let track: SpeakerTrack?
            let localOnly: Bool
        }

        private(set) var calls: [Call] = []
        var nextResponses: [ASRTranscriptionResult] = []

        func enqueueResponses(_ responses: [ASRTranscriptionResult]) {
            nextResponses.append(contentsOf: responses)
        }

        func checkHealth() async throws -> ASRHealthStatus {
            ASRHealthStatus(
                status: "ok",
                asrEnabled: true,
                enabledProviders: ["local_sensevoice"],
                diarizationEnabled: true,
                diarizationAvailable: true,
                diarizationEngine: "sherpa_onnx",
                diarizationOnlineSupported: true
            )
        }

        func transcribe(fileURL: URL, provider: String) async throws -> ASRTranscriptionResult {
            .text("fallback", provider: provider)
        }

        func transcribe(
            fileURL: URL,
            provider: String,
            diarize: Bool,
            sessionId: String?,
            track: SpeakerTrack?,
            localOnly: Bool
        ) async throws -> ASRTranscriptionResult {
            calls.append(Call(fileURL: fileURL, diarize: diarize, sessionId: sessionId, track: track, localOnly: localOnly))
            if !nextResponses.isEmpty {
                return nextResponses.removeFirst()
            }
            return .text("ok", provider: provider)
        }
    }

    @Test("TranscriptionQueue diarizes remote in dual mode (never me), expands multi-subsegments, and cleans up stale siblings on retry")
    func queueOnlineDiarizationAndSubsegmentExpansion() async throws {
        let tmpBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-q-diarize-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "在线分人测试",
            scenario: .auto,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "local_sensevoice"
        )
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        let meFile = chunksDir.appendingPathComponent("00001_me.m4a")
        let remoteFile = chunksDir.appendingPathComponent("00002_remote.m4a")
        try Data("me".utf8).write(to: meFile)
        try Data("remote".utf8).write(to: remoteFile)

        let transcriber = RecordingDiarizingTranscriber()
        await transcriber.enqueueResponses([
            .text("我先讲一下背景。", provider: "local_sensevoice"),
            .diarized([
                ASRDiarizedSubSegment(startOffsetSec: 0.2, endOffsetSec: 3.5, text: "远端第一人发言。", speakerId: "SPEAKER_01"),
                ASRDiarizedSubSegment(startOffsetSec: 3.8, endOffsetSec: 7.4, text: "远端第二人插话。", speakerId: "SPEAKER_02", speakerName: "李总")
            ], provider: "local_sensevoice"),
            // Retry of 00002_remote returns only 1 segment -> stale #02 must be hidden (.skippedEmpty)
            .diarized([
                ASRDiarizedSubSegment(startOffsetSec: 0.0, endOffsetSec: 7.4, text: "重试后合并为单人。", speakerId: "SPEAKER_01")
            ], provider: "local_sensevoice")
        ])

        let queue = TranscriptionQueue(
            store: store,
            transcriber: transcriber,
            maxConcurrent: 1,
            retryDelays: [],
            echoGuardMode: .off,
            onlineDiarizationEnabled: true,
            recordingMode: .dual,
            localOnly: true
        )

        try await queue.enqueue(
            chunk: AudioChunkPayload(
                chunkId: "00001_me",
                sequence: 1,
                track: .me,
                startOffsetSec: 0.0,
                endOffsetSec: 3.0,
                fileURL: meFile,
                relativeAudioPath: "chunks/00001_me.m4a",
                format: .aac,
                durationSec: 3.0
            ),
            sessionId: meta.sessionId,
            provider: "local_sensevoice"
        )
        try await queue.enqueue(
            chunk: AudioChunkPayload(
                chunkId: "00002_remote",
                sequence: 2,
                track: .remote,
                startOffsetSec: 10.0,
                endOffsetSec: 18.0,
                fileURL: remoteFile,
                relativeAudioPath: "chunks/00002_remote.m4a",
                format: .aac,
                durationSec: 8.0
            ),
            sessionId: meta.sessionId,
            provider: "local_sensevoice"
        )
        await queue.waitUntilIdle()

        let callsAfterInitial = await transcriber.calls
        #expect(callsAfterInitial.count == 2)
        // .me in .dual mode MUST NOT enable diarize, while localOnly is propagated
        #expect(callsAfterInitial[0].diarize == false)
        #expect(callsAfterInitial[0].localOnly == true)
        // .remote in .dual mode MUST enable diarize with sessionId + track
        #expect(callsAfterInitial[1].diarize == true)
        #expect(callsAfterInitial[1].sessionId == meta.sessionId)
        #expect(callsAfterInitial[1].track == .remote)
        #expect(callsAfterInitial[1].localOnly == true)

        let loadedAfterExpand = try await store.loadSession(sessionId: meta.sessionId)
        let visibleExpanded = loadedAfterExpand.segments.filter(\.isVisibleInTranscript)
        #expect(visibleExpanded.count == 3)
        let sub1 = visibleExpanded.first(where: { $0.chunkId == "00002_remote" })
        let sub2 = visibleExpanded.first(where: { $0.chunkId == "00002_remote#02" })
        #expect(sub1?.speakerLabel == "对方·发言人1")
        #expect(sub1?.startOffsetSec == 10.2)
        #expect(sub1?.audioFile == "chunks/00002_remote.m4a")
        #expect(sub2?.speakerLabel == "对方·李总")
        #expect(sub2?.startOffsetSec == 13.8)
        #expect(sub2?.audioFile == "chunks/00002_remote.m4a")

        // Retry original chunk -> stale #02 sibling should be suppressed (not visible, no duplicates)
        try await queue.retrySegment(chunkId: "00002_remote", sessionId: meta.sessionId, provider: "local_sensevoice")
        await queue.waitUntilIdle()

        let loadedAfterRetry = try await store.loadSession(sessionId: meta.sessionId)
        let visibleAfterRetry = loadedAfterRetry.segments.filter(\.isVisibleInTranscript)
        #expect(visibleAfterRetry.count == 2)
        #expect(visibleAfterRetry.first(where: { $0.chunkId == "00002_remote" })?.text == "重试后合并为单人。")
        #expect(visibleAfterRetry.contains(where: { $0.chunkId == "00002_remote#02" }) == false)
    }

    // MARK: - 6. OfflineRefinementService privacy matrix (asr-hub local_only allowed vs Qianwen blocked)

    private actor DummyCloudTicketProvider: TingwuTicketProviding {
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
            Issue.record("Cloud provider should never be invoked when aiEgressDisabled == true")
            return QianwenOfflineTranscriptionResult(minutesId: "m1", noteId: "n1", paragraphs: [], chapters: [])
        }
    }

    @Test("OfflineRefinementService allows ASRHubOfflineRefinementProvider under aiEgressDisabled with local_only=true while blocking Qianwen cloud")
    func offlineRefinementPrivacyMatrix() async throws {
        let tmpBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-refine-privacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "隐私本地离线精转",
            scenario: .auto,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "local_sensevoice",
            aiEgressDisabled: true
        )
        let overrideAudio = try makeTempAudioFile(ext: "m4a")
        defer { try? FileManager.default.removeItem(at: overrideAudio) }

        // 1. Qianwen cloud MUST still throw egressDisabled
        let cloudService = OfflineRefinementService(store: store, ticketProvider: DummyCloudTicketProvider())
        await #expect(throws: QianwenRecordError.egressDisabled) {
            _ = try await cloudService.refineSession(
                sessionId: meta.sessionId,
                audioFileOverrideURL: overrideAudio
            )
        }

        // 2. Self-hosted asr-hub MUST be allowed and MUST send local_only=true
        let host = "asr-local-refine-\(UUID().uuidString.prefix(8)).test"
        let capturedSubmitBody = OSAllocatedUnfairLock<String>(initialState: "")
        MockASRURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST" && path == "/api/jobs" {
                capturedSubmitBody.withLock { $0 = Self.readRequestBody(request) }
                let json = Data(#"{"job_id":"job_priv_1","status":"queued"}"#.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, json)
            }
            if request.httpMethod == "GET" && path == "/api/jobs/job_priv_1" {
                let json = Data("""
                {
                  "job_id": "job_priv_1",
                  "status": "done",
                  "provider": "local_sensevoice",
                  "segments": [
                    {
                      "index": 0,
                      "start_s": 0.0,
                      "end_s": 2.5,
                      "start_ms": 0,
                      "end_ms": 2500,
                      "speaker_id": "SPEAKER_00",
                      "text": "这是本地私有精转第一句。"
                    },
                    {
                      "index": 1,
                      "start_s": 3.0,
                      "end_s": 5.5,
                      "start_ms": 3000,
                      "end_ms": 5500,
                      "speaker_id": "SPEAKER_02",
                      "speaker_name": "陈架构",
                      "text": "这是本地私有精转第二句。"
                    }
                  ]
                }
                """.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockASRURLProtocol.unregister(host: host) }

        let hubClient = try ASRHubClient(baseURLString: "http://\(host)", session: makeMockSession())
        let hubProvider = ASRHubOfflineRefinementProvider(
            client: hubClient,
            asrProvider: "local_sensevoice",
            pollIntervalSeconds: 0.05
        )
        let hubService = OfflineRefinementService(store: store, provider: hubProvider)
        let result = try await hubService.refineSession(
            sessionId: meta.sessionId,
            audioFileOverrideURL: overrideAudio
        )

        let submitBody = capturedSubmitBody.withLock { $0 }
        #expect(submitBody.contains("name=\"local_only\"\r\n\r\ntrue\r\n"))
        #expect(submitBody.contains("name=\"diarize\"\r\n\r\ntrue\r\n"))
        #expect(submitBody.contains("name=\"session_id\"\r\n\r\n\(meta.sessionId)\r\n"))

        #expect(result.minutesId.isEmpty)
        #expect(result.noteId == "job_priv_1")
        #expect(result.refinedSegmentCount == 2)
        #expect(result.session.segments.count == 2)
        #expect(result.session.segments[0].provider == "asr_hub_offline")
        #expect(result.session.segments[0].speakerLabel == "发言人1")
        #expect(result.session.segments[1].speakerLabel == "陈架构")
        #expect(result.session.metadata.offlineRefinedAt != nil)
    }
}
