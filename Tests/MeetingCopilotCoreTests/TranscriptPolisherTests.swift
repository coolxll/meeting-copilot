import Foundation
import Testing
@testable import MeetingCopilotCore

private actor MockPolishCompleter: TranscriptPolishCompleting {
    struct RecordedCall: Sendable {
        let messages: [OpenAIChatMessage]
        let lane: String
        let modelOverride: String?
        let sessionId: String?
        let temperature: Double?
    }

    private var responses: [String]
    private(set) var calls: [RecordedCall] = []

    init(responses: [String]) {
        self.responses = responses
    }

    func completeText(
        messages: [OpenAIChatMessage],
        lane: String,
        modelOverride: String?,
        sessionId: String?,
        maxTokens: Int?,
        temperature: Double?
    ) async throws -> String {
        calls.append(RecordedCall(
            messages: messages,
            lane: lane,
            modelOverride: modelOverride,
            sessionId: sessionId,
            temperature: temperature
        ))
        if responses.isEmpty {
            return #"{"items":[]}"#
        }
        return responses.removeFirst()
    }

    func callCount() -> Int {
        calls.count
    }

    func recordedCalls() -> [RecordedCall] {
        calls
    }
}

private actor ToggleFlag {
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    func get() -> Bool { value }
    func set(_ newValue: Bool) { value = newValue }
}

private actor ProgressRecorder {
    private(set) var progressEvents: [(Int, Int)] = []
    private(set) var batchResults: [[String: String]] = []

    func recordProgress(_ completed: Int, _ total: Int) {
        progressEvents.append((completed, total))
    }

    func recordBatch(_ updates: [String: String]) {
        batchResults.append(updates)
    }

    func snapshot() -> (progress: [(Int, Int)], batches: [[String: String]]) {
        (progressEvents, batchResults)
    }
}

@Suite("TranscriptPolisher & Polish Data Model")
struct TranscriptPolisherTests {

    private func makeSegment(
        id: String,
        seq: Int,
        speaker: SpeakerTrack = .remote,
        text: String,
        polishedText: String? = nil,
        polishedAt: Date? = nil,
        speakerLabel: String? = nil
    ) -> TranscriptSegment {
        TranscriptSegment(
            chunkId: id,
            sequence: seq,
            speaker: speaker,
            startOffsetSec: Double(seq) * 5.0,
            endOffsetSec: Double(seq) * 5.0 + 4.0,
            audioFile: "chunks/\(id).m4a",
            status: .done,
            text: text,
            speakerLabel: speakerLabel,
            polishedText: polishedText,
            polishedAt: polishedAt
        )
    }

    @Test("TranscriptSegment decodes legacy JSON without polishedText/polishedAt and computes effectiveText")
    func segmentLegacyDecodeAndHelpers() throws {
        let legacyJSON = """
        {
            "chunkId": "00001_remote",
            "sequence": 1,
            "speaker": "remote",
            "startOffsetSec": 1.0,
            "endOffsetSec": 5.0,
            "audioFile": "chunks/00001_remote.m4a",
            "status": "done",
            "text": "嗯那个我们用快慢通道做实时术语",
            "attempts": 1,
            "echoSuppressed": false,
            "updatedAt": "2026-01-01T00:00:00Z"
        }
        """
        let decoded = try MeetingCoding.makeDecoder().decode(TranscriptSegment.self, from: Data(legacyJSON.utf8))
        #expect(decoded.polishedText == nil)
        #expect(decoded.polishedAt == nil)
        #expect(!decoded.isPolished)
        #expect(decoded.effectiveText == "嗯那个我们用快慢通道做实时术语")
        #expect(decoded.displayText(preferPolished: true) == "嗯那个我们用快慢通道做实时术语")
        #expect(decoded.displayText(preferPolished: false) == "嗯那个我们用快慢通道做实时术语")

        var whitespaceOnly = decoded
        whitespaceOnly.polishedText = "   \n  "
        #expect(!whitespaceOnly.isPolished)
        #expect(whitespaceOnly.effectiveText == decoded.text)

        var polished = decoded
        polished.polishedText = "我们用快慢通道做实时术语。"
        polished.polishedAt = Date(timeIntervalSince1970: 1_765_464_700)
        #expect(polished.isPolished)
        #expect(polished.effectiveText == "我们用快慢通道做实时术语。")
        #expect(polished.displayText(preferPolished: true) == "我们用快慢通道做实时术语。")
        #expect(polished.displayText(preferPolished: false) == "嗯那个我们用快慢通道做实时术语")
    }

    @Test("AppConfig decodes defaults and resolves effectivePolishModel fallback chain")
    func appConfigDefaultsAndModelFallback() throws {
        let emptyJSON = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: emptyJSON)
        #expect(decoded.autoPolishTranscriptEnabled == true)
        #expect(decoded.openAICompatPolishModel == "")

        var cfg = AppConfig()
        cfg.openAICompatModel = "default-model"
        cfg.openAICompatFastModel = ""
        cfg.openAICompatPolishModel = ""
        #expect(cfg.effectivePolishModel == "default-model")

        cfg.openAICompatFastModel = "fast-model"
        #expect(cfg.effectivePolishModel == "fast-model")

        cfg.openAICompatPolishModel = "  polish-mini  "
        #expect(cfg.effectivePolishModel == "polish-mini")
    }

    @Test("TranscriptPolisher builds prompt with glossary, truncated pre-meeting context, and preceding effectiveText")
    func promptConstruction() {
        let polisher = TranscriptPolisher(
            maxSegmentsPerBatch: 12,
            maxCharsPerBatch: 3000,
            rollingContextSegments: 3,
            maxPreMeetingContextChars: 120
        )
        let longPreMeeting = String(repeating: "背景信息", count: 60) // 240 chars > 120
        let context = TranscriptPolishContext(
            sessionId: "sess_01",
            meetingTitle: "微服务架构评审",
            scenario: .techReview,
            domainGlossary: "gRPC\nKubernetes\n  gRPC  ",
            preMeetingContext: longPreMeeting,
            modelOverride: "gpt-4o-mini"
        )
        let preceding = [
            makeSegment(
                id: "c1",
                seq: 1,
                speaker: .remote,
                text: "原始前文卡顿词",
                polishedText: "润色后的前文内容。",
                speakerLabel: "张总"
            )
        ]
        let batch = [
            makeSegment(id: "c2", seq: 2, speaker: .me, text: "嗯那个我们用 grpc 部署到 k8s 上")
        ]

        let messages = polisher.buildMessages(context: context, precedingSegments: preceding, batch: batch)
        #expect(messages.count == 2)
        #expect(messages[0].role == "system")
        #expect(messages[0].content.contains("chunkId"))
        #expect(messages[1].role == "user")
        let userContent = messages[1].content
        #expect(userContent.contains("微服务架构评审"))
        #expect(userContent.contains(ScenarioProfile.techReview.displayName))
        #expect(userContent.contains("gRPC"))
        #expect(userContent.contains("Kubernetes"))
        #expect(userContent.contains("…")) // truncated preMeetingContext
        #expect(userContent.contains("润色后的前文内容。")) // preceding uses effectiveText
        #expect(userContent.contains("张总"))
        #expect(userContent.contains("c2"))
        #expect(userContent.contains("嗯那个我们用 grpc 部署到 k8s 上"))
    }

    @Test("TranscriptPolisher parses plain JSON, fenced JSON, top-level array, and filters/validates strictly")
    func jsonParsingAndAntiHallucination() {
        let plain = #"{"items":[{"chunkId":"c1","text":"修正后一"},{"chunkId":"c2","text":"修正后二"}]}"#
        let parsedPlain = TranscriptPolisher.parseModelResponse(plain)
        #expect(parsedPlain.count == 2)
        #expect(parsedPlain[0].chunkId == "c1")

        let fenced = """
        ```json
        {"items":[{"chunkId":"c1","text":"围栏内文本"}]}
        ```
        """
        let parsedFenced = TranscriptPolisher.parseModelResponse(fenced)
        #expect(parsedFenced.count == 1)
        #expect(parsedFenced[0].text == "围栏内文本")

        let arrayWrapped = """
        Here is the result:
        [{"chunkId":"c1","text":"数组格式文本"}]
        """
        let parsedArray = TranscriptPolisher.parseModelResponse(arrayWrapped)
        #expect(parsedArray.count == 1)
        #expect(parsedArray[0].text == "数组格式文本")

        let batch = [
            makeSegment(id: "c1", seq: 1, text: "嗯那个我们用 grpc 和 k8s 跑服务"),
            makeSegment(id: "c2", seq: 2, text: "这是一句比较长的原始转写内容用于测试过度截断保护机制是否生效"),
            makeSegment(id: "c3", seq: 3, text: "好的收到"),
            makeSegment(id: "c4", seq: 4, text: "接口超时")
        ]

        let items: [(chunkId: String, text: String)] = [
            ("c1", "我们用 gRPC 和 K8s 跑服务。"),          // valid
            ("c1", "重复ID应该被忽略"),                     // duplicate -> ignored
            ("unknown_id", "未知ID应该被忽略"),             // unknown -> ignored
            ("c2", "太短"),                                // <30% of 30 chars -> rejected
            ("c3", "   "),                                 // empty -> rejected
            ("c4", String(repeating: "脑补了很多不存在的细节内容", count: 10)) // runaway expansion -> rejected
        ]

        let filtered = TranscriptPolisher.filterValidatedUpdates(parsedItems: items, batch: batch)
        #expect(filtered.count == 1)
        #expect(filtered["c1"] == "我们用 gRPC 和 K8s 跑服务。")
        #expect(filtered["c2"] == nil)
        #expect(filtered["c3"] == nil)
        #expect(filtered["c4"] == nil)
        #expect(filtered["unknown_id"] == nil)
    }

    @Test("TranscriptPolisher batches large inputs, reports progress, and carries rolling context")
    func batchingAndProgress() async throws {
        let polisher = TranscriptPolisher(
            maxSegmentsPerBatch: 2,
            maxCharsPerBatch: 3000,
            rollingContextSegments: 2,
            temperature: 0.15
        )
        let segments = [
            makeSegment(id: "c1", seq: 1, text: "嗯第一句原文"),
            makeSegment(id: "c2", seq: 2, text: "呃第二句原文"),
            makeSegment(id: "c3", seq: 3, text: "那个第三句原文")
        ]
        let mock = MockPolishCompleter(responses: [
            #"{"items":[{"chunkId":"c1","text":"第一句润色。"},{"chunkId":"c2","text":"第二句润色。"}]}"#,
            #"{"items":[{"chunkId":"c3","text":"第三句润色。"}]}"#
        ])
        let recorder = ProgressRecorder()

        let result = try await polisher.polishSegments(
            targetSegments: segments,
            allVisibleSegments: segments,
            context: TranscriptPolishContext(
                sessionId: "sess_batch",
                meetingTitle: "测试会议",
                scenario: .techReview,
                modelOverride: "polish-model"
            ),
            backend: mock,
            isEgressAllowed: { true },
            onBatchCompleted: { batchChunkIds, updates, _, _ in
                #expect(!batchChunkIds.isEmpty)
                await recorder.recordBatch(updates)
            },
            onProgress: { completed, total in
                await recorder.recordProgress(completed, total)
            }
        )

        #expect(result.attemptedCount == 3)
        #expect(result.acceptedCount == 3)
        #expect(result.skippedCount == 0)
        #expect(result.polishedByChunkId["c1"] == "第一句润色。")
        #expect(result.polishedByChunkId["c2"] == "第二句润色。")
        #expect(result.polishedByChunkId["c3"] == "第三句润色。")

        let calls = await mock.recordedCalls()
        #expect(calls.count == 2)
        #expect(calls[0].lane == "polish")
        #expect(calls[0].modelOverride == "polish-model")
        #expect(calls[0].temperature == 0.15)
        // Second batch should include first batch's polished text as rolling read-only context
        #expect(calls[1].messages[1].content.contains("第一句润色。"))
        #expect(calls[1].messages[1].content.contains("第二句润色。"))

        let snapshot = await recorder.snapshot()
        #expect(snapshot.progress.count == 2)
        #expect(snapshot.progress[0] == (2, 3))
        #expect(snapshot.progress[1] == (3, 3))
        #expect(snapshot.batches.count == 2)
    }

    @Test("TranscriptPolisher propagates persistence errors from onBatchCompleted and halts subsequent batches")
    func persistenceErrorPropagates() async throws {
        enum MockPersistError: Error, Equatable { case diskFull }

        let polisher = TranscriptPolisher(maxSegmentsPerBatch: 1, maxCharsPerBatch: 3000)
        let segments = [
            makeSegment(id: "c1", seq: 1, text: "第一句原文"),
            makeSegment(id: "c2", seq: 2, text: "第二句原文")
        ]
        let mock = MockPolishCompleter(responses: [
            #"{"items":[{"chunkId":"c1","text":"第一句润色。"}]}"#,
            #"{"items":[{"chunkId":"c2","text":"第二句润色。"}]}"#
        ])
        let recorder = ProgressRecorder()

        await #expect(throws: MockPersistError.diskFull) {
            _ = try await polisher.polishSegments(
                targetSegments: segments,
                allVisibleSegments: segments,
                context: TranscriptPolishContext(
                    sessionId: "sess_err",
                    meetingTitle: "测试会议",
                    scenario: .techReview
                ),
                backend: mock,
                isEgressAllowed: { true },
                onBatchCompleted: { _, _, _, _ in
                    throw MockPersistError.diskFull
                },
                onProgress: { completed, total in
                    await recorder.recordProgress(completed, total)
                }
            )
        }

        // Only the first batch ran before persistence failed, and onProgress was never called.
        #expect(await mock.callCount() == 1)
        let snapshot = await recorder.snapshot()
        #expect(snapshot.progress.isEmpty)
    }

    @Test("TranscriptPolisher enforces fail-closed isEgressAllowed before and after LLM request")
    func failClosedEgressGate() async throws {
        let polisher = TranscriptPolisher()
        let segments = [makeSegment(id: "c1", seq: 1, text: "机密会议内容")]
        let ctx = TranscriptPolishContext(sessionId: "sess_priv", meetingTitle: "机密", scenario: .techReview)

        // Case 1: Blocked BEFORE request -> 0 backend calls
        let mockBefore = MockPolishCompleter(responses: [#"{"items":[{"chunkId":"c1","text":"润色"}]}"#])
        await #expect(throws: TranscriptPolisherError.egressDisabled) {
            _ = try await polisher.polishSegments(
                targetSegments: segments,
                allVisibleSegments: segments,
                context: ctx,
                backend: mockBefore,
                isEgressAllowed: { false }
            )
        }
        #expect(await mockBefore.callCount() == 0)

        // Case 2: Allowed before request, then toggled OFF while request is in flight -> throws before returning/persisting
        let flag = ToggleFlag(true)
        actor FlippingCompleter: TranscriptPolishCompleting {
            let flag: ToggleFlag
            init(flag: ToggleFlag) { self.flag = flag }
            func completeText(
                messages: [OpenAIChatMessage],
                lane: String,
                modelOverride: String?,
                sessionId: String?,
                maxTokens: Int?,
                temperature: Double?
            ) async throws -> String {
                await flag.set(false)
                return #"{"items":[{"chunkId":"c1","text":"不应被落盘"}]}"#
            }
        }
        let flipping = FlippingCompleter(flag: flag)
        let batchRecorder = ProgressRecorder()

        await #expect(throws: TranscriptPolisherError.egressDisabled) {
            _ = try await polisher.polishSegments(
                targetSegments: segments,
                allVisibleSegments: segments,
                context: ctx,
                backend: flipping,
                isEgressAllowed: { await flag.get() },
                onBatchCompleted: { _, updates, _, _ in
                    await batchRecorder.recordBatch(updates)
                }
            )
        }
        let snap = await batchRecorder.snapshot()
        #expect(snap.batches.isEmpty)
    }

    @Test("SessionStore persists and clears polished segments and searches both raw and polished text")
    func sessionStorePolishPersistenceAndSearch() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-polish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "润色持久化测试",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "auto"
        )

        _ = try await store.appendSegment(
            makeSegment(id: "c1", seq: 1, speaker: .me, text: "嗯我们用酷伯内提斯部署"),
            sessionId: session.sessionId
        )
        _ = try await store.appendSegment(
            makeSegment(id: "c2", seq: 2, speaker: .remote, text: "好的没有问题"),
            sessionId: session.sessionId
        )

        let polishedAt = Date(timeIntervalSince1970: 1_765_464_800)
        let afterApply = try await store.applyPolishedSegments(
            ["c1": "我们用 Kubernetes 部署。"],
            polishedAt: polishedAt,
            sessionId: session.sessionId
        )
        #expect(afterApply.count == 2)
        let c1 = try #require(afterApply.first(where: { $0.chunkId == "c1" }))
        #expect(c1.text == "嗯我们用酷伯内提斯部署") // raw preserved
        #expect(c1.polishedText == "我们用 Kubernetes 部署。")
        #expect(c1.polishedAt != nil)

        // Verify disk transcript.md uses effectiveText
        let mdURL = await store.sessionDirectory(for: session.sessionId).appendingPathComponent("transcript.md")
        let mdAfterApply = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(mdAfterApply.contains("我们用 Kubernetes 部署。"))
        #expect(!mdAfterApply.contains("酷伯内提斯"))

        // Reload fresh from disk via a new store instance
        let freshStore = SessionStore(baseDirectory: baseDir)
        let reloaded = try await freshStore.loadSession(sessionId: session.sessionId)
        #expect(reloaded.segments.first(where: { $0.chunkId == "c1" })?.polishedText == "我们用 Kubernetes 部署。")

        // Search matches polished term AND raw ASR typo, returning effectiveText
        let polishedHits = try await freshStore.searchTranscripts(query: "kubernetes")
        #expect(polishedHits.count == 1)
        #expect(polishedHits[0].text == "我们用 Kubernetes 部署。")

        let rawHits = try await freshStore.searchTranscripts(query: "酷伯内提斯")
        #expect(rawHits.count == 1)
        #expect(rawHits[0].text == "我们用 Kubernetes 部署。")

        // Clear polish restores raw text on disk and in transcript.md
        let afterClear = try await store.clearPolishedSegments(sessionId: session.sessionId)
        let clearedC1 = try #require(afterClear.first(where: { $0.chunkId == "c1" }))
        #expect(clearedC1.polishedText == nil)
        #expect(clearedC1.polishedAt == nil)
        #expect(clearedC1.effectiveText == "嗯我们用酷伯内提斯部署")

        let mdAfterClear = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(mdAfterClear.contains("嗯我们用酷伯内提斯部署"))
        #expect(!mdAfterClear.contains("Kubernetes"))
    }
}
