import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("PostMeetingSummarizer v1.3")
struct PostMeetingSummarizerTests {
    private actor RecordingSummaryBackend: CopilotBackend {
        struct Call: Sendable {
            let prompt: String
            let attachment: CopilotAttachment?
        }

        private(set) var calls: [Call] = []

        func recordedCalls() -> [Call] {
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
                    let idx = await self.record(prompt: prompt, attachment: attachment)
                    let provider = providers.first ?? .openaiCompatible
                    let reply = "### 摘要输出 #\(idx)\n- [00:05] 关键结论与验证证据。"
                    continuation.yield(.started(provider: provider, externalUrl: nil))
                    continuation.yield(.snapshot(provider: provider, text: reply))
                    continuation.yield(.completed(
                        provider: provider,
                        fullText: reply,
                        cursor: CopilotThreadCursor(provider: provider),
                        externalUrl: nil
                    ))
                    continuation.finish()
                }
            }
        }

        private func record(prompt: String, attachment: CopilotAttachment?) -> Int {
            calls.append(Call(prompt: prompt, attachment: attachment))
            return calls.count
        }
    }

    @Test("Includes non-downvoted InsightCards, excludes feedback == .down cards, and renders boundDirs")
    func includesValidCardsAndExcludesDownvoted() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-cards-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Cards Summary Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            boundDirs: ["/workspace/order-svc", "/workspace/pay-svc"]
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 15, audioFile: "chunks/1.m4a",
            status: .done, text: "订单超时关闭采用延迟消息队列实现。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let cards = [
            InsightCard(
                id: "c1", kind: .caution,
                title: "延迟队列时钟漂移风险",
                body: "需要确认与支付回调并发到达时的状态机幂等性。",
                anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 1, startOffsetSec: 10),
                source: "openai-compatible:deepseek-chat"
            ),
            InsightCard(
                id: "c2", kind: .concept,
                title: "噪声卡片应被剔除",
                body: "用户已点踩的无效解释。",
                term: "Noise",
                anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 1, startOffsetSec: 12),
                source: "openai-compatible:deepseek-chat",
                feedback: .down
            )
        ]

        let prompt = PostMeetingSummarizer.buildSummaryPrompt(session: loaded, cards: cards)
        #expect(prompt.contains("/workspace/order-svc"))
        #expect(prompt.contains("/workspace/pay-svc"))
        #expect(prompt.contains("延迟队列时钟漂移风险"))
        #expect(!prompt.contains("噪声卡片应被剔除"))
    }

    @Test("Long transcript (> 24,000 chars) in API mode chunks into overlapping parts and merges with bookmarks and valid cards")
    func longTranscriptAPIChunkAndMerge() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-chunk-\(UUID().uuidString)")
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-vault-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: baseDir)
            try? FileManager.default.removeItem(at: vaultDir)
        }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "2-Hour Long API Summary",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )

        // Generate ~30,000 chars of realistic transcript lines (> 24,000 threshold!)
        for seq in 1...120 {
            let lineText = "第\(seq)段深入讨论分布式事务、两阶段提交、缓存穿透防护、幂等键设计与线上监控告警阈值收敛方案，补充压测指标数据与回滚预案细节。" + String(repeating: "细节补充内容", count: 30)
            try await store.appendSegment(TranscriptSegment(
                chunkId: String(format: "%05d_remote", seq),
                sequence: seq,
                speaker: seq % 2 == 0 ? .me : .remote,
                startOffsetSec: Double(seq * 30),
                endOffsetSec: Double(seq * 30 + 20),
                audioFile: "chunks/\(seq).m4a",
                status: .done,
                text: lineText
            ), sessionId: meta.sessionId)
        }
        try await store.appendBookmark(Bookmark(id: "bm_key", offsetSec: 1200, note: "确认回滚预案"), sessionId: meta.sessionId)
        _ = try await store.endSession(sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let validCard = InsightCard(
            id: "c_keep", kind: .caution,
            title: "库存扣减防超卖检查",
            body: "乐观锁版本号更新失败需有上限重试。",
            anchor: InsightCard.Anchor(sequenceStart: 10, sequenceEnd: 10, startOffsetSec: 300),
            source: "openai-compatible:deepseek-chat"
        )
        let downvotedCard = InsightCard(
            id: "c_drop", kind: .concept,
            title: "废弃卡片标题",
            body: "不应出现在合并提示词中。",
            anchor: InsightCard.Anchor(sequenceStart: 11, sequenceEnd: 11, startOffsetSec: 330),
            source: "openai-compatible:deepseek-chat",
            feedback: .down
        )

        let backend = RecordingSummaryBackend()
        let summarizer = PostMeetingSummarizer() // default 24k threshold / 14k chunk size
        let result = try await summarizer.generateAndArchive(
            session: loaded,
            provider: .openaiCompatible,
            backend: backend,
            store: store,
            obsidianVaultPath: vaultDir.path,
            obsidianSubdirectory: "Meetings",
            cards: [validCard, downvotedCard],
            isEgressAllowed: { true }
        )

        let calls = await backend.recordedCalls()
        // At least 2 chunk summary passes + 1 final merge pass (>= 3 total calls)
        #expect(calls.count >= 3)
        // Intermediate chunk calls have no attachment and carry chunk index headers
        #expect(calls[0].attachment == nil)
        #expect(calls[0].prompt.contains("第 1/"))
        // Final merge prompt combines chunk summaries + bookmarks + valid card, and excludes downvoted card!
        let mergePrompt = calls.last?.prompt ?? ""
        #expect(mergePrompt.contains("各分段摘要"))
        #expect(mergePrompt.contains("摘要输出 #1"))
        #expect(mergePrompt.contains("确认回滚预案"))
        #expect(mergePrompt.contains("库存扣减防超卖检查"))
        #expect(!mergePrompt.contains("废弃卡片标题"))

        // Summary saved locally & exported to Obsidian
        #expect(FileManager.default.fileExists(atPath: result.summaryFileURL.path))
        let firstExportURL = try #require(result.obsidianExportURL)

        // Regenerating summary for the same session overwrites the Obsidian file in place (no -2.md duplicates)
        let regenResult = try await summarizer.generateAndArchive(
            session: loaded,
            provider: .openaiCompatible,
            backend: backend,
            store: store,
            obsidianVaultPath: vaultDir.path,
            obsidianSubdirectory: "Meetings",
            cards: [validCard, downvotedCard],
            isEgressAllowed: { true }
        )
        let secondExportURL = try #require(regenResult.obsidianExportURL)
        #expect(secondExportURL == firstExportURL)
        let exportedEntries = try FileManager.default.contentsOfDirectory(
            atPath: firstExportURL.deletingLastPathComponent().path
        )
        #expect(exportedEntries.filter { $0.contains("_会议纪要") }.count == 1)
    }

    @Test("Mid-stream .failed or abrupt truncation after partial .snapshot throws generationFailed and never writes summary.md or Obsidian")
    func midStreamFailureNeverPersistsTruncatedSummary() async throws {
        struct PartialFailBackend: CopilotBackend {
            let emitFailedEvent: Bool

            func sendRequest(
                requestId: String,
                providers: [CopilotProviderID],
                prompt: String,
                cursors: [CopilotProviderID: CopilotThreadCursor],
                attachment: CopilotAttachment?
            ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    let p = providers.first ?? .chatgptWeb
                    continuation.yield(.started(provider: p, externalUrl: "https://chatgpt.com/c/partial"))
                    continuation.yield(.snapshot(provider: p, text: "### 1. 半截未完成的纪要内容"))
                    if emitFailedEvent {
                        continuation.yield(.failed(provider: p, message: "stream dropped mid-generation"))
                    }
                    continuation.finish()
                }
            }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-fail-\(UUID().uuidString)")
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-fail-vault-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: baseDir)
            try? FileManager.default.removeItem(at: vaultDir)
        }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Partial Fail Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 15, audioFile: "chunks/1.m4a",
            status: .done, text: "验证流式中断不落盘。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        let summarizer = PostMeetingSummarizer()

        // Case 1: partial .snapshot followed by .failed
        do {
            _ = try await summarizer.generateAndArchive(
                session: loaded,
                provider: .chatgptWeb,
                backend: PartialFailBackend(emitFailedEvent: true),
                store: store,
                obsidianVaultPath: vaultDir.path,
                obsidianSubdirectory: "Meetings",
                isEgressAllowed: { true }
            )
            Issue.record("Expected PostMeetingSummarizerError.generationFailed on mid-stream .failed")
        } catch let err as PostMeetingSummarizerError {
            if case .generationFailed(let msg) = err {
                #expect(msg.contains("stream dropped mid-generation"))
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Case 2: partial .snapshot followed by abrupt stream finish without .completed
        do {
            _ = try await summarizer.generateAndArchive(
                session: loaded,
                provider: .chatgptWeb,
                backend: PartialFailBackend(emitFailedEvent: false),
                store: store,
                obsidianVaultPath: vaultDir.path,
                obsidianSubdirectory: "Meetings",
                isEgressAllowed: { true }
            )
            Issue.record("Expected PostMeetingSummarizerError.generationFailed on uncompleted stream")
        } catch let err as PostMeetingSummarizerError {
            if case .generationFailed = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Neither summary.md nor Obsidian file was created!
        let summaryURL = await store.sessionDirectory(for: meta.sessionId).appendingPathComponent("summary.md")
        #expect(!FileManager.default.fileExists(atPath: summaryURL.path))
        #expect(!FileManager.default.fileExists(atPath: vaultDir.path))
    }

    @Test("F1: isEgressAllowed returning false before chunk 2 aborts chunked API summary with .egressDisabled and stops uploading remaining chunks")
    func chunkedSummaryAbortsWhenEgressDisabledBeforeNextChunk() async throws {
        actor EgressGate {
            var checks = 0
            func allowFirstChunkOnly() -> Bool {
                checks += 1
                return checks == 1
            }
        }

        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-f1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "F1 Egress Mid-Chunk Abort",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        for seq in 1...120 {
            let lineText = "第\(seq)段验证分段纪要在用户关闭 AI 外发后立即中止后续分段上传与合并调用。" + String(repeating: "补充细节", count: 35)
            try await store.appendSegment(TranscriptSegment(
                chunkId: String(format: "%05d_remote", seq),
                sequence: seq,
                speaker: .remote,
                startOffsetSec: Double(seq * 20),
                endOffsetSec: Double(seq * 20 + 10),
                audioFile: "chunks/\(seq).m4a",
                status: .done,
                text: lineText
            ), sessionId: meta.sessionId)
        }
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = RecordingSummaryBackend()
        let gate = EgressGate()
        let summarizer = PostMeetingSummarizer()

        do {
            _ = try await summarizer.generateAndArchive(
                session: loaded,
                provider: .openaiCompatible,
                backend: backend,
                store: store,
                obsidianVaultPath: nil,
                isEgressAllowed: { await gate.allowFirstChunkOnly() }
            )
            Issue.record("Expected PostMeetingSummarizerError.egressDisabled before chunk 2")
        } catch let err as PostMeetingSummarizerError {
            if case .egressDisabled = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Only chunk 1 was sent; remaining chunks and merge were NEVER sent!
        let calls = await backend.recordedCalls()
        #expect(calls.count == 1)
        let summaryURL = await store.sessionDirectory(for: meta.sessionId).appendingPathComponent("summary.md")
        #expect(!FileManager.default.fileExists(atPath: summaryURL.path))

        // Single-pass also aborts with 0 backend calls when isEgressAllowed returns false immediately
        let singleBackend = RecordingSummaryBackend()
        let shortLoaded = LoadedSession(
            metadata: loaded.metadata,
            segments: Array(loaded.segments.prefix(1)),
            bookmarks: [],
            directoryURL: loaded.directoryURL
        )
        do {
            _ = try await summarizer.generateAndArchive(
                session: shortLoaded,
                provider: .chatgptWeb,
                backend: singleBackend,
                store: store,
                obsidianVaultPath: nil,
                isEgressAllowed: { false }
            )
            Issue.record("Expected PostMeetingSummarizerError.egressDisabled for single-pass")
        } catch let err as PostMeetingSummarizerError {
            if case .egressDisabled = err {} else {
                Issue.record("Unexpected error: \(err)")
            }
        }
        #expect((await singleBackend.recordedCalls()).isEmpty)
    }

    @Test("F4: Obsidian export failure throws .archiveFailed carrying preserved summaryMarkdown and summaryFileURL (not .generationFailed)")
    func obsidianExportFailureThrowsArchiveFailedWithPreservedSummary() async throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-f4-\(UUID().uuidString)")
        let baseDir = rootDir.appendingPathComponent("data", isDirectory: true)
        // Create a regular FILE where Obsidian vault directory is expected so createDirectory inside ObsidianExporter throws!
        let invalidVaultFile = rootDir.appendingPathComponent("not-a-directory")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: invalidVaultFile)

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "F4 Archive Failure Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 15, audioFile: "chunks/1.m4a",
            status: .done, text: "验证 Obsidian 导出失败不会触发二次重发远端生成。"
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let backend = RecordingSummaryBackend()
        let summarizer = PostMeetingSummarizer()

        do {
            _ = try await summarizer.generateAndArchive(
                session: loaded,
                provider: .chatgptWeb,
                backend: backend,
                store: store,
                obsidianVaultPath: invalidVaultFile.path,
                obsidianSubdirectory: "Meetings",
                isEgressAllowed: { true }
            )
            Issue.record("Expected PostMeetingSummarizerError.archiveFailed")
        } catch let err as PostMeetingSummarizerError {
            if case .archiveFailed(let summaryMarkdown, let summaryFileURL, let provider, _, let underlyingMessage) = err {
                #expect(summaryMarkdown.contains("摘要输出 #1"))
                #expect(summaryFileURL != nil)
                if let url = summaryFileURL {
                    #expect(FileManager.default.fileExists(atPath: url.path))
                    #expect((try String(contentsOf: url, encoding: .utf8)) == summaryMarkdown)
                }
                #expect(provider == .chatgptWeb)
                #expect(!underlyingMessage.isEmpty)
            } else {
                Issue.record("Expected .archiveFailed, got \(err)")
            }
        }
    }

    @Test("v1.4.1: Summary prompt and chunked API summary inject ASR homophone-tolerance, dedicated glossary block, and InsightCard priority badges")
    func summaryPromptAndChunkedFlowIncludeASRToleranceGlossaryAndPriorityBadges() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sum-v141-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "v1.4.1 Glossary & Priority Summary",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: Date(timeIntervalSince1970: 1_765_464_600)
        )
        for seq in 1...120 {
            let lineText = "第\(seq)段讨论会度发布环境的 GRC 调用密等键与义务队列重试策略问题，需要明确回滚方案。" + String(repeating: "补充技术细节", count: 32)
            try await store.appendSegment(TranscriptSegment(
                chunkId: String(format: "%05d_remote", seq),
                sequence: seq,
                speaker: seq % 2 == 0 ? .me : .remote,
                startOffsetSec: Double(seq * 20),
                endOffsetSec: Double(seq * 20 + 10),
                audioFile: "chunks/\(seq).m4a",
                status: .done,
                text: lineText
            ), sessionId: meta.sessionId)
        }
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let glossary = """
        gRPC = 高性能 RPC 框架（ASR常误识为GRC）
        灰度 = 金丝雀灰度发布（ASR常误识为会度）
        """
        let cards = [
            InsightCard(
                id: "c_p0",
                kind: .caution,
                title: "鉴权中间件绕过越权风险",
                body: "缺少签名校验可能导致跨租户越权访问。",
                anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 1, startOffsetSec: 60),
                source: "openai-compatible:deepseek-chat",
                priority: .p0
            ),
            InsightCard(
                id: "c_p1",
                kind: .caution,
                title: "监控告警口径待对齐",
                body: "需统一灰度与线上超时阈值。",
                anchor: InsightCard.Anchor(sequenceStart: 2, sequenceEnd: 2, startOffsetSec: 120),
                source: "openai-compatible:deepseek-chat",
                priority: .p1
            ),
            InsightCard(
                id: "c_concept",
                kind: .concept,
                title: "幂等键",
                body: "避免重试产生重复副作用。",
                term: "IdempotencyKey",
                anchor: InsightCard.Anchor(sequenceStart: 3, sequenceEnd: 3, startOffsetSec: 180),
                source: "openai-compatible:deepseek-chat"
            )
        ]

        // 1. Direct buildSummaryPrompt check
        let singlePrompt = PostMeetingSummarizer.buildSummaryPrompt(
            session: loaded,
            cards: cards,
            glossary: glossary
        )
        #expect(singlePrompt.contains("语音转写（ASR）"))
        #expect(singlePrompt.contains("【专有词表与 ASR 纠偏】"))
        #expect(singlePrompt.contains("gRPC = 高性能 RPC 框架（ASR常误识为GRC）"))
        #expect(singlePrompt.contains("灰度 = 金丝雀灰度发布（ASR常误识为会度）"))
        #expect(singlePrompt.contains("鉴权中间件绕过越权风险"))
        #expect(singlePrompt.contains("监控告警口径待对齐"))
        #expect(singlePrompt.contains("幂等键"))

        // Custom prompt override replaces default scenario template while keeping glossary & cards
        let customPrompt = PostMeetingSummarizer.buildSummaryPrompt(
            session: loaded,
            cards: cards,
            glossary: glossary,
            customPrompt: "请仅用 3 条要点总结本次会议。"
        )
        #expect(customPrompt.contains("请仅用 3 条要点总结本次会议。"))
        #expect(customPrompt.contains("gRPC = 高性能 RPC 框架（ASR常误识为GRC）"))

        // 2. Chunked API summary passes ASR tolerance + glossary into EVERY chunk prompt AND final merge prompt
        let backend = RecordingSummaryBackend()
        let summarizer = PostMeetingSummarizer()
        _ = try await summarizer.generateAndArchive(
            session: loaded,
            provider: .openaiCompatible,
            backend: backend,
            store: store,
            obsidianVaultPath: nil,
            cards: cards,
            glossary: glossary,
            isEgressAllowed: { true }
        )

        let calls = await backend.recordedCalls()
        #expect(calls.count >= 3)
        for chunkCall in calls.dropLast() {
            #expect(chunkCall.prompt.contains("语音转写（ASR）容错"))
            #expect(chunkCall.prompt.contains("【专有词表与常见 ASR 谐音纠偏】"))
            #expect(chunkCall.prompt.contains("gRPC = 高性能 RPC 框架（ASR常误识为GRC）"))
        }
        let mergePrompt = calls.last?.prompt ?? ""
        #expect(mergePrompt.contains("语音转写（ASR）"))
        #expect(mergePrompt.contains("【专有词表与 ASR 纠偏】"))
        #expect(mergePrompt.contains("灰度 = 金丝雀灰度发布（ASR常误识为会度）"))
        #expect(mergePrompt.contains("鉴权中间件绕过越权风险"))
        #expect(mergePrompt.contains("监控告警口径待对齐"))
    }
}
