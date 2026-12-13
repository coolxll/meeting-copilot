import Darwin
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("CopilotSessionManager & PostMeetingSummarizer")
struct CopilotSessionManagerTests {
    private actor MockCopilotBackend: CopilotBackend {
        struct RecordedCall: Sendable {
            let requestId: String
            let providers: [CopilotProviderID]
            let prompt: String
            let cursors: [CopilotProviderID: CopilotThreadCursor]
            let attachment: CopilotAttachment?
        }

        private(set) var calls: [RecordedCall] = []
        private var turnCounterByProvider: [CopilotProviderID: Int] = [:]

        func recordedCalls() -> [RecordedCall] {
            calls
        }

        nonisolated func sendRequest(
            requestId: String,
            providers: [CopilotProviderID],
            prompt: String,
            cursors: [CopilotProviderID: CopilotThreadCursor],
            attachment: CopilotAttachment?
        ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    await self.recordAndEmit(
                        requestId: requestId,
                        providers: providers,
                        prompt: prompt,
                        cursors: cursors,
                        attachment: attachment,
                        continuation: continuation
                    )
                }
            }
        }

        private func recordAndEmit(
            requestId: String,
            providers: [CopilotProviderID],
            prompt: String,
            cursors: [CopilotProviderID: CopilotThreadCursor],
            attachment: CopilotAttachment?,
            continuation: AsyncThrowingStream<CopilotStreamEvent, Error>.Continuation
        ) {
            calls.append(RecordedCall(
                requestId: requestId,
                providers: providers,
                prompt: prompt,
                cursors: cursors,
                attachment: attachment
            ))

            for provider in providers {
                let turn = (turnCounterByProvider[provider] ?? 0) + 1
                turnCounterByProvider[provider] = turn

                let existingConv = cursors[provider]?.conversationId
                let convId = existingConv ?? "conv_\(provider.rawValue)_1"
                let url = "https://example.com/\(provider.rawValue)/\(convId)"
                let newCursor = CopilotThreadCursor(
                    provider: provider,
                    conversationId: convId,
                    parentMessageId: "msg_\(turn)",
                    externalUrl: url
                )
                continuation.yield(.started(provider: provider, externalUrl: url))
                continuation.yield(.snapshot(provider: provider, text: "[\(provider.displayName) T\(turn)] 思考中"))
                continuation.yield(.completed(
                    provider: provider,
                    fullText: "[\(provider.displayName) T\(turn)] 完整答复（[00:01] 证据引用）",
                    cursor: newCursor,
                    externalUrl: url
                ))
            }
            continuation.finish()
        }
    }

    @Test("Turn 0 Bootstrap loads ContextPack files, Turn N sends incremental delta, rolling window preserves cursors, and persists reload")
    func fullMultiModelSameThreadAndPersistence() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-copilot-mgr-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        // Prepare local text file + binary file to verify ContextPackLoader
        let rfcFile = baseDir.appendingPathComponent("rfc-caching.md")
        try Data("# Cache RFC\n最大容量 500MB，禁止同步刷新全量 Key。".utf8).write(to: rfcFile)
        let binaryFile = baseDir.appendingPathComponent("diagram.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: binaryFile)

        let store = SessionStore(baseDirectory: baseDir)
        let t0 = Date(timeIntervalSince1970: 1_765_464_600)
        let meta = try await store.createSession(
            title: "Caching Architecture Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            preMeetingContext: "重点核对缓存击穿与降级策略。",
            boundDirs: ["/Users/demo/workspace/projects/cache-svc"],
            startedAt: t0
        )

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 18, audioFile: "chunks/1.m4a",
            status: .done, text: "我们计划在凌晨全量刷新 Redis 热点缓存。"
        ), sessionId: meta.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_01", offsetSec: 15, note: "全量刷新风险"
        ), sessionId: meta.sessionId)

        let loadedTurn0 = try await store.loadSession(sessionId: meta.sessionId)
        let backend = MockCopilotBackend()
        let manager = CopilotSessionManager(store: store)

        // Turn 0: Multi-model parallel fan-out (ChatGPT + Gemini)
        let card0 = try await manager.askSameThreadDelta(
            session: loadedTurn0,
            preset: .findRisks,
            providers: [.chatgptWeb, .geminiWeb],
            attachedFiles: [rfcFile.path, binaryFile.path],
            backend: backend
        )

        #expect(card0.mode == .sameThreadDelta)
        #expect(card0.providers == [.chatgptWeb, .geminiWeb])
        #expect(card0.responses[.chatgptWeb]?.isStreaming == false)
        #expect(card0.responses[.geminiWeb]?.isStreaming == false)
        #expect(card0.responses[.chatgptWeb]?.externalUrl == "https://example.com/chatgpt-web/conv_chatgpt-web_1")
        #expect(card0.responses[.geminiWeb]?.externalUrl == "https://example.com/gemini-web/conv_gemini-web_1")

        let callsAfterT0 = await backend.recordedCalls()
        #expect(callsAfterT0.count == 1) // Synced multi-provider single fan-out call!
        #expect(callsAfterT0[0].providers == [.chatgptWeb, .geminiWeb])
        #expect(callsAfterT0[0].cursors.isEmpty)
        #expect(callsAfterT0[0].prompt.contains("Turn 0 Bootstrap"))
        #expect(callsAfterT0[0].prompt.contains("最大容量 500MB"))
        #expect(callsAfterT0[0].prompt.contains("重点核对缓存击穿"))
        #expect(callsAfterT0[0].prompt.contains("/Users/demo/workspace/projects/cache-svc"))
        #expect(callsAfterT0[0].prompt.contains("凌晨全量刷新 Redis"))
        #expect(callsAfterT0[0].prompt.contains("全量刷新风险"))

        // Add new Turn 1 transcript segment
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 80, endOffsetSec: 90, audioFile: "chunks/2.m4a",
            status: .done, text: "改成逻辑过期配合单飞 SingleFlight 会不会更稳？"
        ), sessionId: meta.sessionId)
        let loadedTurn1 = try await store.loadSession(sessionId: meta.sessionId)

        // Turn 1: Incremental delta only (passes saved cursors, does NOT repeat Turn 0 Bootstrap or chunk 1!)
        _ = try await manager.askSameThreadDelta(
            session: loadedTurn1,
            preset: .betterSolution,
            providers: [.chatgptWeb, .geminiWeb],
            attachedFiles: [rfcFile.path],
            backend: backend
        )

        let callsAfterT1 = await backend.recordedCalls()
        #expect(callsAfterT1.count == 2)
        #expect(callsAfterT1[1].cursors[.chatgptWeb]?.conversationId == "conv_chatgpt-web_1")
        #expect(callsAfterT1[1].cursors[.chatgptWeb]?.parentMessageId == "msg_1")
        #expect(callsAfterT1[1].cursors[.geminiWeb]?.conversationId == "conv_gemini-web_1")
        #expect(!callsAfterT1[1].prompt.contains("Turn 0 Bootstrap"))
        #expect(!callsAfterT1[1].prompt.contains("凌晨全量刷新 Redis"))
        #expect(callsAfterT1[1].prompt.contains("SingleFlight"))

        // Stateless Rolling 3m window: must pass empty cursors [:] and NOT mutate saved cursors/watermarks!
        let beforeRollingState = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb)
        let rollCard = try await manager.askRollingWindow(
            session: loadedTurn1,
            minutes: 3.0,
            providers: [.chatgptWeb],
            backend: backend
        )
        #expect(rollCard.mode == .rollingWindow)
        let callsAfterRoll = await backend.recordedCalls()
        #expect(callsAfterRoll.last?.cursors.isEmpty == true)
        let afterRollingState = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb)
        #expect(afterRollingState.cursor == beforeRollingState.cursor)
        #expect(afterRollingState.sentChunkIds == beforeRollingState.sentChunkIds)

        // Persistence reload across a brand-new CopilotSessionManager instance
        let reloadedManager = CopilotSessionManager(store: store)
        let reloadedChatGPT = await reloadedManager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb)
        #expect(reloadedChatGPT.bootstrapped == true)
        #expect(reloadedChatGPT.cursor?.parentMessageId == "msg_2")
        #expect(reloadedChatGPT.sentChunkIds == ["00001_remote", "00002_me"])
        #expect(reloadedChatGPT.sentBookmarkIds == ["bm_01"])

        // Resetting only Gemini leaves ChatGPT thread state untouched
        try await reloadedManager.resetThread(sessionId: meta.sessionId, provider: .geminiWeb)
        let resetGemini = await reloadedManager.threadState(sessionId: meta.sessionId, provider: .geminiWeb)
        let intactChatGPT = await reloadedManager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb)
        #expect(resetGemini.bootstrapped == false)
        #expect(resetGemini.cursor == nil)
        #expect(intactChatGPT.bootstrapped == true)
        #expect(intactChatGPT.cursor?.conversationId == "conv_chatgpt-web_1")
    }

    @Test("PostMeetingSummarizer attaches full transcript.md, writes summary.md, and exports to Obsidian without audio")
    func postMeetingSummarizerEndToEnd() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-summary-\(UUID().uuidString)")
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-vault-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: baseDir)
            try? FileManager.default.removeItem(at: vaultDir)
        }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Q4 Payment Refactor",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 12, audioFile: "chunks/1.m4a",
            status: .done, text: "支付回调必须保证幂等键唯一。"
        ), sessionId: meta.sessionId)
        _ = try await store.endSession(sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = MockCopilotBackend()
        let summarizer = PostMeetingSummarizer()
        let result = try await summarizer.generateAndArchive(
            session: loaded,
            provider: .chatgptWeb,
            backend: backend,
            store: store,
            obsidianVaultPath: vaultDir.path,
            obsidianSubdirectory: "Meetings",
            isEgressAllowed: { true }
        )

        // Verified attachment upload
        let calls = await backend.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls[0].attachment?.name.hasSuffix("_transcript.md") == true)
        #expect(calls[0].attachment?.decodedUTF8Text?.contains("支付回调必须保证幂等键唯一") == true)

        // Verified summary.md written locally
        let savedSummary = try String(contentsOf: result.summaryFileURL, encoding: .utf8)
        #expect(savedSummary.contains("完整答复"))

        // Verified Obsidian note exported with summary and zero audio files
        #expect(result.obsidianExportURL != nil)
        if let obsURL = result.obsidianExportURL {
            let obsContent = try String(contentsOf: obsURL, encoding: .utf8)
            #expect(obsContent.contains("完整答复"))
            #expect(obsContent.contains("[原始转写]("))
            let vaultFiles = try FileManager.default.contentsOfDirectory(
                at: obsURL.deletingLastPathComponent(),
                includingPropertiesForKeys: nil
            )
            #expect(vaultFiles.allSatisfy { $0.pathExtension == "md" })
            let transcriptURL = try #require(vaultFiles.first { $0.lastPathComponent.hasSuffix("_原始转写.md") })
            let transcriptContent = try String(contentsOf: transcriptURL, encoding: .utf8)
            #expect(transcriptContent.contains("支付回调必须保证幂等键唯一"))
        }
    }

    @Test("ContextPackLoader enforces per-file and total character budgets and rejects binary files")
    func contextPackLoaderBudgetsAndBinaryRejection() throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ctx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let file1 = baseDir.appendingPathComponent("spec1.md")
        let file2 = baseDir.appendingPathComponent("spec2.txt")
        let binFile = baseDir.appendingPathComponent("image.bin")
        try Data(String(repeating: "A", count: 600).utf8).write(to: file1)
        try Data(String(repeating: "B", count: 600).utf8).write(to: file2)
        try Data([0x00, 0x01, 0x02, 0xFF]).write(to: binFile)

        let loader = ContextPackLoader(maxCharsPerFile: 400, maxTotalChars: 550)
        let pack = loader.load(
            filePaths: [file1.path, binFile.path, file2.path],
            preMeetingText: nil,
            boundDirs: ["/repo/demo", "/repo/shared"]
        )

        #expect(pack.loadedFiles.count == 2)
        #expect(pack.loadedFiles[0].wasTruncated == true)
        #expect(pack.loadedFiles[0].charCount == 400)
        #expect(pack.loadedFiles[1].wasTruncated == true)
        #expect(pack.wasTotalTruncated == true)
        #expect(pack.skippedFiles.count == 1)
        #expect(pack.skippedFiles[0].reason.contains("二进制"))
        #expect(pack.formattedBlock.contains("【会前挂载资料】"))
        #expect(pack.formattedBlock.contains("/repo/demo"))
        #expect(pack.formattedBlock.contains("/repo/shared"))
        #expect(pack.formattedBlock.contains("截断"))
        #expect(pack.formattedBlock.contains("预算上限"))
    }

    @Test("Legacy P0/v1.0 AppConfig and SessionMetadata decode cleanly with v1.3 defaults and boundRepoPath migration")
    func legacyP0ModelsDecodeWithP1Defaults() throws {
        let legacyConfigJSON = Data(#"{"asrBaseURL":"http://127.0.0.1:9000","mcpPort":47821,"boundRepoPath":"/legacy/repo"}"#.utf8)
        let cfg = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: legacyConfigJSON)
        #expect(cfg.bridgePort == 47822)
        #expect(cfg.bridgeEnabled == true)
        #expect(cfg.selectedCopilotProviders == [.chatgptWeb])
        #expect(cfg.proactiveRadarEnabled == true)
        #expect(cfg.proactiveRadarIntervalSeconds == 150)
        #expect(cfg.proactiveRadarMinNewChars == 180)
        #expect(cfg.fastLaneConfig == FastLaneConfig())
        #expect(cfg.attachedContextFiles.isEmpty)
        #expect(cfg.boundDirs == ["/legacy/repo"])
        #expect(cfg.cloudAudioArchivePath.isEmpty)
        #expect(cfg.allowInsecureOpenAIHTTP == false)
        #expect(cfg.pairedExtensionId.isEmpty)
        #expect(cfg.defaultTerminalAgent == .agy)
        #expect(cfg.sidebarVisibleByDefault == true)
        #expect(cfg.fastLaneChannel == .api)
        #expect(cfg.slowLaneChannel == .api)
        #expect(SidebarChannelOption.api.webProviderID == nil)
        #expect(SidebarChannelOption.chatgptWeb.webProviderID == .chatgptWeb)
        #expect(SidebarChannelOption.geminiWeb.webProviderID == .geminiWeb)
        #expect(SidebarChannelOption.deepseekWeb.webProviderID == .deepseekWeb)
        #expect(SidebarChannelOption.kimiWeb.webProviderID == .kimiWeb)

        let legacyMetaJSON = Data(#"{"sessionId":"20261211-100000_old","title":"Legacy","scenario":"tech_review","audioMode":"dual","captureEngine":"process_tap","asrProvider":"auto","startedAt":"2026-12-11T10:00:00Z","status":"ended","audioRetentionDays":30,"boundRepoPath":"/old/workspace"}"#.utf8)
        let meta = try MeetingCoding.makeDecoder().decode(SessionMetadata.self, from: legacyMetaJSON)
        #expect(meta.sessionId == "20261211-100000_old")
        #expect(meta.boundDirs == ["/old/workspace"])
        #expect(meta.contextFiles.isEmpty)
        #expect(meta.sidebarPaused == false)
        #expect(meta.aiEgressDisabled == false)
        #expect(meta.audioCleanedAt == nil)
    }

    @Test("Concurrent askSameThreadDelta calls serialize per (session, provider) without forking cursors or watermarks")
    func concurrentSameThreadCallsSerializeCleanly() async throws {
        actor SlowSerialCheckBackend: CopilotBackend {
            struct CallLog: Sendable {
                let provider: CopilotProviderID
                let incomingParentId: String?
            }

            private var activePerProvider: [CopilotProviderID: Int] = [:]
            private(set) var maxConcurrentPerProvider: [CopilotProviderID: Int] = [:]
            private var turnCounter: [CopilotProviderID: Int] = [:]
            private(set) var logs: [CallLog] = []

            func snapshot() -> (maxConcurrent: [CopilotProviderID: Int], logs: [CallLog]) {
                (maxConcurrentPerProvider, logs)
            }

            nonisolated func sendRequest(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor],
                attachment: CopilotAttachment?
            ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    Task {
                        await self.enter(providers: providers, cursors: cursors)
                        try? await Task.sleep(nanoseconds: 35_000_000)
                        let completedCursors = await self.finish(providers: providers, cursors: cursors)
                        for (p, cur) in completedCursors {
                            continuation.yield(.completed(provider: p, fullText: "ok \(cur.parentMessageId ?? "")", cursor: cur, externalUrl: nil))
                        }
                        continuation.finish()
                    }
                }
            }

            private func enter(providers: [CopilotProviderID], cursors: [CopilotProviderID: CopilotThreadCursor]) {
                for p in providers {
                    let count = (activePerProvider[p] ?? 0) + 1
                    activePerProvider[p] = count
                    maxConcurrentPerProvider[p] = max(maxConcurrentPerProvider[p] ?? 0, count)
                    logs.append(CallLog(provider: p, incomingParentId: cursors[p]?.parentMessageId))
                }
            }

            private func finish(providers: [CopilotProviderID], cursors: [CopilotProviderID: CopilotThreadCursor]) -> [(CopilotProviderID, CopilotThreadCursor)] {
                var out: [(CopilotProviderID, CopilotThreadCursor)] = []
                for p in providers {
                    activePerProvider[p] = max(0, (activePerProvider[p] ?? 1) - 1)
                    let t = (turnCounter[p] ?? 0) + 1
                    turnCounter[p] = t
                    let cur = CopilotThreadCursor(
                        provider: p,
                        conversationId: cursors[p]?.conversationId ?? "conv_\(p.rawValue)",
                        parentMessageId: "msg_\(t)"
                    )
                    out.append((p, cur))
                }
                return out
            }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-serial-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Concurrency Safety",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 12, audioFile: "chunks/1.m4a",
            status: .done, text: "先讨论主流程锁竞争。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = SlowSerialCheckBackend()
        let manager = CopilotSessionManager(store: store)

        // Fire 3 concurrent calls with reversed multi-provider order to test both serialization AND deadlock freedom!
        async let c1 = manager.askSameThreadDelta(session: loaded, preset: .findRisks, providers: [.chatgptWeb, .geminiWeb], backend: backend)
        async let c2 = manager.askSameThreadDelta(session: loaded, preset: .betterSolution, providers: [.geminiWeb, .chatgptWeb], backend: backend)
        async let c3 = manager.askSameThreadDelta(session: loaded, preset: .actionItems, providers: [.chatgptWeb], backend: backend)
        _ = try await (c1, c2, c3)

        let snap = await backend.snapshot()
        #expect(snap.maxConcurrent[.chatgptWeb] == 1)
        #expect(snap.maxConcurrent[.geminiWeb] == 1)

        let chatgptParents = snap.logs.filter { $0.provider == .chatgptWeb }.map(\.incomingParentId)
        #expect(chatgptParents == [nil, "msg_1", "msg_2"])

        let geminiParents = snap.logs.filter { $0.provider == .geminiWeb }.map(\.incomingParentId)
        #expect(geminiParents == [nil, "msg_1"])
    }

    @Test("Turn 0 caps incremental delta to ~3 minutes without re-dumping older 2h segments, and focusSelection pulls ±1 min surrounding context")
    func threeMinDeltaCapAndOlderFocusSelection() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let t0 = Date(timeIntervalSince1970: 1_765_464_600)
        let meta = try await store.createSession(
            title: "2-Hour Architecture Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: t0
        )

        // Segments spanning 2 hours (t=10s, t=560s, t=600s, t=640s, t=7100s, t=7180s)
        let seedSegments: [(Int, Double, Double, String)] = [
            (1, 10, 20, "开场寒暄：今天讨论 2 小时前的背景。"),
            (2, 560, 580, "聚焦前铺垫：账务对账表按天分表。"),
            (3, 600, 615, "焦点原话：我们打算把对账延迟容忍放宽到 T+2。"),
            (4, 640, 655, "聚焦后补充：财务侧其实要求 T+1 完成结算。"),
            (5, 7100, 7120, "两小时后近三分钟讨论：监控告警阈值调到 95%。"),
            (6, 7180, 7200, "最新一句：灰度发布明天上午开始。")
        ]
        for (seq, start, end, text) in seedSegments {
            try await store.appendSegment(TranscriptSegment(
                chunkId: String(format: "%05d_remote", seq),
                sequence: seq,
                speaker: .remote,
                startOffsetSec: start,
                endOffsetSec: end,
                audioFile: "chunks/\(seq).m4a",
                status: .done,
                text: text
            ), sessionId: meta.sessionId)
        }

        let loadedT0 = try await store.loadSession(sessionId: meta.sessionId)
        let focus = TranscriptSelection(
            selectedText: "我们打算把对账延迟容忍放宽到 T+2。",
            sequenceStart: 3,
            sequenceEnd: 3,
            startOffsetSec: 600,
            endOffsetSec: 615,
            speakers: [.remote]
        )

        let backend = MockCopilotBackend()
        let manager = CopilotSessionManager(store: store)
        _ = try await manager.askSameThreadDelta(
            session: loadedT0,
            preset: .findRisks,
            focusSelection: focus,
            maxDeltaWindowSeconds: 180,
            providers: [.chatgptWeb],
            backend: backend
        )

        let callsT0 = await backend.recordedCalls()
        #expect(callsT0.count == 1)
        let prompt0 = callsT0[0].prompt
        // Recent 3 min segments ARE included
        #expect(prompt0.contains("监控告警阈值调到 95%"))
        #expect(prompt0.contains("灰度发布明天上午开始"))
        // Early 2-hour-old segment is NOT dumped
        #expect(!prompt0.contains("今天讨论 2 小时前的背景"))
        #expect(prompt0.contains("已省略"))
        // Focus selection AND its ±1 min surrounding context ARE included!
        #expect(prompt0.contains("【焦点选句】"))
        #expect(prompt0.contains("对账延迟容忍放宽到 T+2"))
        #expect(prompt0.contains("【焦点选句前后约 1 分钟上下文】"))
        #expect(prompt0.contains("账务对账表按天分表"))
        #expect(prompt0.contains("财务侧其实要求 T+1 完成结算"))

        // Add segment 7 and run Turn 1 -> omitted early segments MUST NOT be re-dumped!
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00007_me",
            sequence: 7,
            speaker: .me,
            startOffsetSec: 7220,
            endOffsetSec: 7235,
            audioFile: "chunks/7.m4a",
            status: .done,
            text: "确认一下回滚预案是否就绪。"
        ), sessionId: meta.sessionId)
        let loadedT1 = try await store.loadSession(sessionId: meta.sessionId)

        _ = try await manager.askSameThreadDelta(
            session: loadedT1,
            preset: .actionItems,
            providers: [.chatgptWeb],
            backend: backend
        )
        let callsT1 = await backend.recordedCalls()
        #expect(callsT1.count == 2)
        #expect(callsT1[1].prompt.contains("回滚预案是否就绪"))
        #expect(!callsT1[1].prompt.contains("今天讨论 2 小时前的背景"))
        #expect(!callsT1[1].prompt.contains("灰度发布明天上午开始"))
    }

    @Test("Separates role=qa and role=sidebar threads in copilot_threads.json, shares single sidebar thread across fast/slow lanes, and isolates locking per role")
    func roleSeparationSidebarWebThreadAndPerRoleLocking() async throws {
        actor RoleTestBackend: CopilotBackend {
            struct RecordedCall: Sendable {
                let requestId: String
                let providers: [CopilotProviderID]
                let prompt: String
                let cursors: [CopilotProviderID: CopilotThreadCursor]
            }

            enum Mode: Sendable {
                case succeed(delayNanos: UInt64)
                case fail(String)
                case empty
            }

            private var modeQueue: [Mode] = []
            private var callSeq: Int = 0
            private var activeCount: Int = 0
            private(set) var maxConcurrentCalls: Int = 0
            private(set) var calls: [RecordedCall] = []

            func enqueue(_ modes: [Mode]) {
                modeQueue.append(contentsOf: modes)
            }

            func snapshot() -> (calls: [RecordedCall], maxConcurrent: Int) {
                (calls, maxConcurrentCalls)
            }

            nonisolated func sendRequest(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor],
                attachment: CopilotAttachment?
            ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    Task {
                        let (seq, mode) = await self.begin(
                            requestId: requestId,
                            providers: providers,
                            prompt: prompt,
                            cursors: cursors
                        )
                        if case .succeed(let delay) = mode, delay > 0 {
                            try? await Task.sleep(nanoseconds: delay)
                        }
                        await self.end()
                        for provider in providers {
                            switch mode {
                            case .succeed:
                                let convId = cursors[provider]?.conversationId ?? "conv_\(seq)"
                                let url = "https://chatgpt.com/c/\(convId)"
                                let cursor = CopilotThreadCursor(
                                    provider: provider,
                                    conversationId: convId,
                                    parentMessageId: "msg_\(seq)",
                                    externalUrl: url
                                )
                                continuation.yield(.started(provider: provider, externalUrl: url))
                                continuation.yield(.completed(
                                    provider: provider,
                                    fullText: #"{"cards":[{"kind":"concept","term":"T\#(seq)","title":"T\#(seq)","body":"说明"}]}"#,
                                    cursor: cursor,
                                    externalUrl: url
                                ))
                            case .fail(let message):
                                continuation.yield(.failed(provider: provider, message: message))
                            case .empty:
                                let convId = cursors[provider]?.conversationId ?? "conv_empty"
                                continuation.yield(.completed(
                                    provider: provider,
                                    fullText: "   ",
                                    cursor: CopilotThreadCursor(provider: provider, conversationId: convId, parentMessageId: "bad"),
                                    externalUrl: nil
                                ))
                            }
                        }
                        continuation.finish()
                    }
                }
            }

            private func begin(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor]
            ) -> (Int, Mode) {
                callSeq += 1
                activeCount += 1
                maxConcurrentCalls = max(maxConcurrentCalls, activeCount)
                calls.append(RecordedCall(requestId: requestId, providers: providers, prompt: prompt, cursors: cursors))
                let mode = modeQueue.isEmpty ? .succeed(delayNanos: 0) : modeQueue.removeFirst()
                return (callSeq, mode)
            }

            private func end() {
                activeCount = max(0, activeCount - 1)
            }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-roles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Role Separation Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 12, audioFile: "chunks/1.m4a",
            status: .done, text: "讨论 SingleFlight 与熔断策略。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = RoleTestBackend()
        let manager = CopilotSessionManager(store: store)

        // 1. Run QA turn and Sidebar Turn 0 concurrently on the SAME provider -> must NOT block each other (maxConcurrent == 2)!
        await backend.enqueue([.succeed(delayNanos: 50_000_000), .succeed(delayNanos: 50_000_000)])
        async let qaTask = manager.askSameThreadDelta(
            session: loaded,
            preset: .findRisks,
            providers: [.chatgptWeb],
            backend: backend
        )
        async let sidebarFastTurn0 = manager.askSidebarWebThread(
            sessionId: meta.sessionId,
            lane: .fast,
            provider: .chatgptWeb,
            systemPrompt: "SYSTEM_SIDEBAR_SETUP",
            userPrompt: "FAST_USER_TURN_0",
            backend: backend
        )
        let (qaCard, fastRes0) = try await (qaTask, sidebarFastTurn0)
        #expect(qaCard.responses[.chatgptWeb]?.isStreaming == false)
        #expect(fastRes0.externalUrl != nil)

        let snapAfterParallel = await backend.snapshot()
        #expect(snapAfterParallel.maxConcurrent == 2)

        let qaState = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .qa)
        let sidebarState0 = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .sidebar)
        #expect(qaState.bootstrapped == true)
        #expect(sidebarState0.bootstrapped == true)
        #expect(qaState.cursor?.conversationId != sidebarState0.cursor?.conversationId)

        // 2. Sidebar Turn 1 (slow lane) reuses the SAME sidebar thread, sends cursor, includes current lane rule (F6), adds 【lane: slow】!
        let slowRes1 = try await manager.askSidebarWebThread(
            sessionId: meta.sessionId,
            lane: .slow,
            provider: .chatgptWeb,
            systemPrompt: "SLOW_LANE_RULE_TURN_1",
            userPrompt: "SLOW_USER_TURN_1",
            backend: backend
        )
        #expect(slowRes1.externalUrl == fastRes0.externalUrl)

        let snapAfterT1 = await backend.snapshot()
        let fastCall = snapAfterT1.calls.first { $0.prompt.contains("FAST_USER_TURN_0") }
        let slowCall = snapAfterT1.calls.first { $0.prompt.contains("SLOW_USER_TURN_1") }
        #expect(fastCall?.cursors.isEmpty == true)
        #expect(fastCall?.prompt.contains("会议右侧栏共享分析线程协议") == true)
        #expect(fastCall?.prompt.contains("【本轮通道规则（lane: fast）】") == true)
        #expect(fastCall?.prompt.contains("SYSTEM_SIDEBAR_SETUP") == true)
        #expect(fastCall?.prompt.contains("【lane: fast】") == true)
        #expect(slowCall?.cursors[.chatgptWeb]?.conversationId == sidebarState0.cursor?.conversationId)
        #expect(slowCall?.cursors[.chatgptWeb]?.parentMessageId == sidebarState0.cursor?.parentMessageId)
        #expect(slowCall?.prompt.contains("会议右侧栏共享分析线程协议") == false)
        #expect(slowCall?.prompt.contains("【本轮通道规则（lane: slow）】") == true)
        #expect(slowCall?.prompt.contains("SLOW_LANE_RULE_TURN_1") == true)
        #expect(slowCall?.prompt.contains("【lane: slow】") == true)

        let sidebarState1 = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .sidebar)
        #expect(sidebarState1.cursor?.conversationId == sidebarState0.cursor?.conversationId)
        #expect(sidebarState1.cursor?.parentMessageId != sidebarState0.cursor?.parentMessageId)

        // 3. Failed or empty sidebar turn throws WITHOUT advancing cursor
        await backend.enqueue([.fail("rate limited"), .empty])
        do {
            _ = try await manager.askSidebarWebThread(
                sessionId: meta.sessionId,
                lane: .fast,
                provider: .chatgptWeb,
                systemPrompt: "SYS",
                userPrompt: "WILL_FAIL",
                backend: backend
            )
            Issue.record("Expected sidebarWebRequestFailed error")
        } catch let err as CopilotSessionManagerError {
            if case .sidebarWebRequestFailed(.chatgptWeb, let msg) = err {
                #expect(msg.contains("rate limited"))
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
        do {
            _ = try await manager.askSidebarWebThread(
                sessionId: meta.sessionId,
                lane: .fast,
                provider: .chatgptWeb,
                systemPrompt: "SYS",
                userPrompt: "WILL_EMPTY",
                backend: backend
            )
            Issue.record("Expected emptySidebarWebResponse error")
        } catch let err as CopilotSessionManagerError {
            #expect(err == .emptySidebarWebResponse(provider: .chatgptWeb))
        }
        let sidebarStateAfterErrors = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .sidebar)
        #expect(sidebarStateAfterErrors.cursor == sidebarState1.cursor)

        // 4. Reload from disk: persisted under ::qa and ::sidebar keys independently
        let reloaded = CopilotSessionManager(store: store)
        let persistedRaw = await reloaded.loadThreads(for: meta.sessionId)
        #expect(persistedRaw.threads[CopilotSessionManager.threadKey(provider: .chatgptWeb, role: .qa)] != nil)
        #expect(persistedRaw.threads[CopilotSessionManager.threadKey(provider: .chatgptWeb, role: .sidebar)] != nil)

        // Resetting only .sidebar keeps .qa intact
        try await reloaded.resetThread(sessionId: meta.sessionId, provider: .chatgptWeb, role: .sidebar)
        #expect((await reloaded.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .sidebar)).bootstrapped == false)
        #expect((await reloaded.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .qa)).bootstrapped == true)

        // Legacy key fallback for role=.qa
        let legacyThreads = PersistedCopilotThreads(
            sessionId: meta.sessionId,
            threads: [
                CopilotProviderID.geminiWeb.rawValue: ProviderThreadState(
                    cursor: CopilotThreadCursor(provider: .geminiWeb, conversationId: "legacy_conv"),
                    bootstrapped: true
                )
            ]
        )
        let legacyData = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(legacyThreads)
        _ = try await store.writeSessionArtifact(legacyData, filename: CopilotSessionManager.threadsFilename, sessionId: meta.sessionId)
        let legacyMgr = CopilotSessionManager(store: store)
        let legacyQA = await legacyMgr.threadState(sessionId: meta.sessionId, provider: .geminiWeb, role: .qa)
        let legacySidebar = await legacyMgr.threadState(sessionId: meta.sessionId, provider: .geminiWeb, role: .sidebar)
        #expect(legacyQA.bootstrapped == true)
        #expect(legacyQA.cursor?.conversationId == "legacy_conv")
        #expect(legacySidebar.bootstrapped == false)
    }

    @Test("Cancelled lock waiter aborts immediately without emitting cards or dispatching backend requests")
    func cancelledLockWaiterDoesNotDispatch() async throws {
        actor SlowBlockingBackend: CopilotBackend {
            private(set) var dispatchCount = 0

            func count() -> Int { dispatchCount }

            nonisolated func sendRequest(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor],
                attachment: CopilotAttachment?
            ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    Task {
                        await self.increment()
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        for p in providers {
                            continuation.yield(.completed(
                                provider: p,
                                fullText: "done",
                                cursor: CopilotThreadCursor(provider: p, conversationId: "c1", parentMessageId: "m1"),
                                externalUrl: nil
                            ))
                        }
                        continuation.finish()
                    }
                }
            }

            private func increment() { dispatchCount += 1 }
        }

        actor CardCounter {
            var count = 0
            func bump() { count += 1 }
            func total() -> Int { count }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-cancel-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Cancel Lock Waiter Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        let backend = SlowBlockingBackend()
        let manager = CopilotSessionManager(store: store)
        let waiterCardCounter = CardCounter()

        let holder = Task {
            try await manager.askSameThreadDelta(
                session: loaded,
                preset: .findRisks,
                providers: [.chatgptWeb],
                backend: backend
            )
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        let waiter = Task {
            try await manager.askSameThreadDelta(
                session: loaded,
                preset: .betterSolution,
                providers: [.chatgptWeb],
                backend: backend,
                onCardUpdate: { _ in await waiterCardCounter.bump() }
            )
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        waiter.cancel()

        do {
            _ = try await waiter.value
            Issue.record("Expected cancelled lock waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        _ = try await holder.value
        #expect(await backend.count() == 1)
        #expect(await waiterCardCounter.total() == 0)
    }

    @Test("F6: Shared sidebar web thread fast-first then slow-second preserves slow lane caution schema, rules, and Turn 0 cursor")
    func sharedSidebarWebThreadFastThenSlowPreservesSlowSchemaAndCursor() async throws {
        actor RecordingSidebarBackend: CopilotBackend {
            struct Call: Sendable {
                let prompt: String
                let cursors: [CopilotProviderID: CopilotThreadCursor]
            }

            private(set) var calls: [Call] = []
            private var turn = 0

            func recordedCalls() -> [Call] { calls }

            nonisolated func sendRequest(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor],
                attachment: CopilotAttachment?
            ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    Task {
                        let idx = await self.record(prompt: prompt, cursors: cursors)
                        let provider = providers.first ?? .chatgptWeb
                        let convId = cursors[provider]?.conversationId ?? "conv_sidebar_shared"
                        let cursor = CopilotThreadCursor(
                            provider: provider,
                            conversationId: convId,
                            parentMessageId: "msg_\(idx)",
                            externalUrl: "https://chatgpt.com/c/\(convId)"
                        )
                        let reply = idx == 1
                            ? #"{"cards":[{"kind":"concept","term":"CQRS","title":"CQRS","body":"读写分离模式。","anchorSequences":[1]}]}"#
                            : #"{"cards":[{"kind":"caution","title":"缺少幂等校验风险","body":"重试可能触发重复扣款。","anchorSequences":[1]}]}"#
                        continuation.yield(.completed(
                            provider: provider,
                            fullText: reply,
                            cursor: cursor,
                            externalUrl: cursor.externalUrl
                        ))
                        continuation.finish()
                    }
                }
            }

            private func record(prompt: String, cursors: [CopilotProviderID: CopilotThreadCursor]) -> Int {
                turn += 1
                calls.append(Call(prompt: prompt, cursors: cursors))
                return turn
            }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f6-sidebar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "F6 Shared Sidebar Protocol",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 20, audioFile: "chunks/1.m4a",
            status: .done, text: "我们计划在支付链路里引入 CQRS，但不做幂等表以降低延迟。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = RecordingSidebarBackend()
        let manager = CopilotSessionManager(store: store)

        let fastPrompts = SidebarInsightParser.buildFastLanePrompt(
            session: loaded,
            newSegments: loaded.segments,
            leadInSegments: [],
            contextSummary: nil,
            excludedTerms: ["Redis"]
        )
        _ = try await manager.askSidebarWebThread(
            sessionId: meta.sessionId,
            lane: .fast,
            provider: .chatgptWeb,
            systemPrompt: fastPrompts.system,
            userPrompt: fastPrompts.user,
            backend: backend
        )

        let turn0State = await manager.threadState(sessionId: meta.sessionId, provider: .chatgptWeb, role: .sidebar)
        #expect(turn0State.cursor?.conversationId == "conv_sidebar_shared")
        #expect(turn0State.cursor?.parentMessageId == "msg_1")

        let slowPrompts = SidebarInsightParser.buildSlowLanePrompt(
            session: loaded,
            windowSegments: loaded.segments,
            bookmarks: [],
            contextSummary: nil,
            existingCautionTitles: ["缓存击穿隐患"]
        )
        _ = try await manager.askSidebarWebThread(
            sessionId: meta.sessionId,
            lane: .slow,
            provider: .chatgptWeb,
            systemPrompt: slowPrompts.system,
            userPrompt: slowPrompts.user,
            backend: backend
        )

        let calls = await backend.recordedCalls()
        #expect(calls.count == 2)

        // Turn 0 (fast): includes unified bootstrap header defining BOTH fast & slow schemas, plus fast lane rules
        #expect(calls[0].cursors.isEmpty)
        #expect(calls[0].prompt.contains("【lane: fast】"))
        #expect(calls[0].prompt.contains("concept|extension"))
        #expect(calls[0].prompt.contains(#""kind":"caution""#))
        #expect(calls[0].prompt.contains("NO_INSIGHT"))
        #expect(calls[0].prompt.contains("【本轮通道规则（lane: fast）】"))
        #expect(calls[0].prompt.contains("Redis"))

        // Turn 1 (slow): reuses Turn 0's cursor AND includes full slow lane caution schema, rules, and existing caution titles!
        #expect(calls[1].cursors[.chatgptWeb]?.conversationId == "conv_sidebar_shared")
        #expect(calls[1].cursors[.chatgptWeb]?.parentMessageId == "msg_1")
        #expect(calls[1].prompt.contains("【本轮通道规则（lane: slow）】"))
        #expect(calls[1].prompt.contains(#"kind: "caution""#))
        #expect(calls[1].prompt.contains(#""kind":"caution""#))
        #expect(calls[1].prompt.contains("NO_INSIGHT"))
        #expect(calls[1].prompt.contains("缓存击穿隐患"))
        #expect(calls[1].prompt.contains("【lane: slow】"))
    }

    @Test("F1: Queued sidebar waiter on shared web thread lock aborts without invoking backend when egress is disabled before lock release")
    func queuedSidebarWebThreadAbortsWhenEgressDisabledWhileWaitingForSharedLock() async throws {
        actor GateBackend: CopilotBackend {
            private var callCount = 0
            private var firstStartedContinuation: CheckedContinuation<Void, Never>?
            private var releaseFirstContinuation: CheckedContinuation<Void, Never>?
            private var firstStarted = false

            func waitForFirstStarted() async {
                if firstStarted { return }
                await withCheckedContinuation { cont in
                    firstStartedContinuation = cont
                }
            }

            func releaseFirst() {
                releaseFirstContinuation?.resume()
                releaseFirstContinuation = nil
            }

            func recordedCallCount() -> Int { callCount }

            private func markStarted() {
                callCount += 1
                firstStarted = true
                firstStartedContinuation?.resume()
                firstStartedContinuation = nil
            }

            private func waitForRelease() async {
                await withCheckedContinuation { cont in
                    releaseFirstContinuation = cont
                }
            }

            nonisolated func sendRequest(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor],
                attachment: CopilotAttachment?
            ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    Task {
                        let isFirst = await self.recordAndCheckFirst()
                        if isFirst {
                            await self.waitForRelease()
                        }
                        for provider in providers {
                            let cursor = CopilotThreadCursor(
                                provider: provider,
                                conversationId: "conv_shared_lock",
                                parentMessageId: "msg_\(requestId)",
                                externalUrl: "https://chatgpt.com/c/conv_shared_lock"
                            )
                            continuation.yield(.completed(
                                provider: provider,
                                fullText: #"{"cards":[]}"#,
                                cursor: cursor,
                                externalUrl: cursor.externalUrl
                            ))
                        }
                        continuation.finish()
                    }
                }
            }

            private func recordAndCheckFirst() -> Bool {
                let first = !firstStarted
                markStarted()
                return first
            }
        }

        actor EgressGate {
            var allowed: Bool = true
            func disable() { allowed = false }
            func isAllowed() -> Bool { allowed }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f1-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "F1 Shared Lock Egress Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )

        let backend = GateBackend()
        let egress = EgressGate()
        let manager = CopilotSessionManager(store: store)

        // Start fast lane and wait until it holds the shared `(sessionId, .chatgptWeb, .sidebar)` lock inside backend.
        let fastTask = Task {
            try await manager.askSidebarWebThread(
                sessionId: meta.sessionId,
                lane: .fast,
                provider: .chatgptWeb,
                systemPrompt: "FAST_RULE",
                userPrompt: "FAST_DELTA",
                backend: backend,
                shouldDispatch: { await egress.isAllowed() }
            )
        }
        await backend.waitForFirstStarted()

        // Start slow lane: it queues behind fastTask on the shared `.sidebar` lock.
        let slowTask = Task {
            try await manager.askSidebarWebThread(
                sessionId: meta.sessionId,
                lane: .slow,
                provider: .chatgptWeb,
                systemPrompt: "SLOW_RULE",
                userPrompt: "SLOW_DELTA",
                backend: backend,
                shouldDispatch: { await egress.isAllowed() }
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        // User enables "本场关闭 AI 外发" while fastTask holds the lock and slowTask is queued!
        await egress.disable()
        await backend.releaseFirst()

        _ = try await fastTask.value

        var slowThrewCancellation = false
        do {
            _ = try await slowTask.value
        } catch is CancellationError {
            slowThrewCancellation = true
        }

        #expect(slowThrewCancellation == true)
        // CRITICAL ASSERTION: slowTask MUST NOT have invoked `backend.sendRequest`!
        #expect(await backend.recordedCallCount() == 1)
    }

    @Test("Batch 1: CopilotSessionManager enforces isEgressAllowed across askSameThreadDelta, askRollingWindow, and askSidebarWebThread")
    func copilotSessionManagerEnforcesEgressGate() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-mgr-egress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Egress Guard Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 15, audioFile: "chunks/1.m4a",
            status: .done, text: "敏感财务数据禁止外发。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = MockCopilotBackend()
        let manager = CopilotSessionManager(store: store, isEgressAllowed: { false })

        // 1. askSameThreadDelta throws .egressDisabled with 0 backend calls
        do {
            _ = try await manager.askSameThreadDelta(
                session: loaded,
                preset: .findRisks,
                providers: [.chatgptWeb],
                backend: backend
            )
            Issue.record("Expected CopilotSessionManagerError.egressDisabled on askSameThreadDelta")
        } catch let err as CopilotSessionManagerError {
            #expect(err == .egressDisabled)
            #expect(err.errorDescription == "本场已关闭 AI 外发，已拦截远端 AI 请求")
        }

        // 2. askRollingWindow throws .egressDisabled with 0 backend calls
        do {
            _ = try await manager.askRollingWindow(
                session: loaded,
                minutes: 3.0,
                providers: [.chatgptWeb],
                backend: backend
            )
            Issue.record("Expected CopilotSessionManagerError.egressDisabled on askRollingWindow")
        } catch let err as CopilotSessionManagerError {
            #expect(err == .egressDisabled)
        }

        // 3. askSidebarWebThread throws .egressDisabled with 0 backend calls
        do {
            _ = try await manager.askSidebarWebThread(
                sessionId: meta.sessionId,
                lane: .fast,
                provider: .chatgptWeb,
                systemPrompt: "SYS",
                userPrompt: "USER",
                backend: backend
            )
            Issue.record("Expected CopilotSessionManagerError.egressDisabled on askSidebarWebThread")
        } catch let err as CopilotSessionManagerError {
            #expect(err == .egressDisabled)
        }

        #expect((await backend.recordedCalls()).isEmpty)

        // 4. Updating egress provider to allow resumes normal sending cleanly
        await manager.setEgressAllowedProvider { true }
        let card = try await manager.askRollingWindow(
            session: loaded,
            minutes: 3.0,
            providers: [.chatgptWeb],
            backend: backend
        )
        #expect(card.mode == .rollingWindow)
        #expect((await backend.recordedCalls()).count == 1)
    }

    @Test("Batch 1: ContextPackLoader skips named FIFO and symlink-to-FIFO without opening or hanging")
    func contextPackLoaderSkipsFIFOAndSymlinkToFIFOWithoutHanging() throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ctx-fifo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let fifoURL = baseDir.appendingPathComponent("hang.fifo")
        let rc = Darwin.mkfifo(fifoURL.path, 0o600)
        #expect(rc == 0)

        let fifoLinkURL = baseDir.appendingPathComponent("link-to-fifo.txt")
        try FileManager.default.createSymbolicLink(at: fifoLinkURL, withDestinationURL: fifoURL)

        let normalFile = baseDir.appendingPathComponent("valid.md")
        try Data("# Normal Notes\nSafe regular file.".utf8).write(to: normalFile)

        let loader = ContextPackLoader()
        let pack = loader.load(filePaths: [fifoURL.path, fifoLinkURL.path, normalFile.path])

        #expect(pack.loadedFiles.count == 1)
        #expect(pack.loadedFiles[0].displayName == "valid.md")
        #expect(pack.skippedFiles.count == 2)
        for skipped in pack.skippedFiles {
            #expect(skipped.reason == "非普通文件（仅支持本地普通文本文件）")
        }
    }
}
