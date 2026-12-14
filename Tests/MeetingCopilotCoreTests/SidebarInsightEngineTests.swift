import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("SidebarInsightEngine")
struct SidebarInsightEngineTests {
    private actor StubSidebarBackend: SidebarInsightBackend {
        enum Behavior: Sendable {
            case reply(String)
            case fail(String)
            case delayedReply(nanos: UInt64, text: String)
        }

        private var queue: [Behavior]
        private(set) var calls: [(lane: SidebarInsightLane, prompt: String, systemPrompt: String?)] = []

        init(_ queue: [Behavior]) {
            self.queue = queue
        }

        func recordedCalls() -> [(lane: SidebarInsightLane, prompt: String, systemPrompt: String?)] {
            calls
        }

        func evaluateInsights(
            lane: SidebarInsightLane,
            prompt: String,
            systemPrompt: String?,
            modelOverride: String?,
            sessionId: String?
        ) async throws -> String {
            calls.append((lane, prompt, systemPrompt))
            let next = queue.isEmpty ? .reply("NO_INSIGHT") : queue.removeFirst()
            switch next {
            case .reply(let text):
                return text
            case .fail(let message):
                throw OpenAICompatibleBackendError.httpError(500, message)
            case .delayedReply(let nanos, let text):
                try await Task.sleep(nanoseconds: nanos)
                return text
            }
        }
    }

    private func makeStoreAndSession(
        aiEgressDisabled: Bool = false
    ) async throws -> (baseDir: URL, store: SessionStore, meta: SessionMetadata) {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-sidebar-\(UUID().uuidString)")
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Sidebar Engine Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: aiEgressDisabled,
            startedAt: Date(timeIntervalSince1970: 1_765_464_600)
        )
        return (baseDir, store, meta)
    }

    @Test("Fast lane triggers at >=80 chars with sentence boundary or maxInterval, includes 30s lead-in, and deduplicates seenTerms + KnownTermsStore")
    func fastLaneTriggerWindowAndTermDedup() async throws {
        // Verify scenario defaults
        for scenario in ScenarioProfile.allCases {
            #expect(scenario.defaultFastLaneEnabled == true)
        }
        #expect(ScenarioProfile.techReview.defaultSlowLaneEnabled == true)
        #expect(ScenarioProfile.productReview.defaultSlowLaneEnabled == true)
        #expect(ScenarioProfile.oneOnOne.defaultSlowLaneEnabled == true)
        #expect(ScenarioProfile.interview.defaultSlowLaneEnabled == false)
        #expect(ScenarioProfile.offline.defaultSlowLaneEnabled == false)

        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let knownTerms = KnownTermsStore(baseDirectory: baseDir)
        try await knownTerms.addTerm("Redis")
        let cardStore = CardStore(store: store)

        let fastReply1 = """
        ```json
        {
          "cards": [
            {"kind":"concept","term":"Redis","title":"Redis","body":"已知熟词，应被本地二次过滤。","anchorSequences":[1]},
            {"kind":"concept","term":"SingleFlight","title":"SingleFlight（单飞合并）","body":"并发回源时只放行一个请求，其余共享结果，防缓存击穿。","anchorSequences":[1]},
            {"kind":"extension","title":"布隆过滤器对比 Cuckoo Filter","body":"Cuckoo Filter 支持删除且查找常数时间。","anchorSequences":[1]}
          ]
        }
        ```
        """
        let fastReply2 = """
        {
          "cards": [
            {"kind":"concept","term":"Ｓｉｎｇｌｅ－Ｆｌｉｇｈｔ","title":"SingleFlight 重复词","body":"归一化后与本场 seenTerms 重复，必须跳过。","anchorSequences":[2]},
            {"kind":"concept","term":"Write-Behind","title":"Write-Behind 异步写回","body":"先写缓存再批量异步落库。","anchorSequences":[2]}
          ]
        }
        """

        let backend = StubSidebarBackend([.reply(fastReply1), .reply(fastReply2)])
        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 80),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 180, scenario: .techReview),
            knownTermsStore: knownTerms,
            cardStore: cardStore
        )

        let t0 = Date(timeIntervalSince1970: 1_765_465_000)

        // 1. >= 80 chars WITHOUT sentence-ending punctuation -> waits until maxIntervalSeconds (40s)
        let noPunctText = String(repeating: "我们在高并发回源路径上准备引入 SingleFlight 并评估布隆过滤器与缓存击穿防护策略", count: 2)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 25, audioFile: "chunks/1.m4a",
            status: .done, text: noPunctText
        ), sessionId: meta.sessionId)
        let session1 = try await store.loadSession(sessionId: meta.sessionId)

        let earlyCards = await engine.evaluateFastLaneIfEligible(session: session1, backend: backend, now: t0)
        #expect(earlyCards.isEmpty)
        #expect((await backend.recordedCalls()).isEmpty)

        // At t0 + 40s (maxIntervalSeconds reached) -> triggers even without sentence-ending punctuation!
        let cards1 = await engine.evaluateFastLaneIfEligible(session: session1, backend: backend, now: t0.addingTimeInterval(40))
        #expect((await backend.recordedCalls()).count == 1)
        // Prompt injected known term "Redis" into excluded terms
        #expect((await backend.recordedCalls())[0].systemPrompt?.contains("Redis") == true)
        // "Redis" was filtered locally by KnownTermsStore; SingleFlight + extension survived!
        #expect(cards1.count == 2)
        #expect(cards1.map(\.kind) == [.concept, .extension])
        #expect(cards1[0].term == "SingleFlight")
        #expect(cards1[0].anchor.sequenceStart == 1)

        // 2. Append segment 2 ending with sentence punctuation ("。")
        let seg2Text = String(repeating: "接下来考虑 Write-Behind 异步写回配合 SingleFlight 保护主库写入吞吐。", count: 2)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 35, endOffsetSec: 45, audioFile: "chunks/2.m4a",
            status: .done, text: seg2Text
        ), sessionId: meta.sessionId)
        let session2 = try await store.loadSession(sessionId: meta.sessionId)

        // Only 10s since last eval (< minIntervalSeconds = 20s) -> gated
        let tooSoon = await engine.evaluateFastLaneIfEligible(session: session2, backend: backend, now: t0.addingTimeInterval(50))
        #expect(tooSoon.isEmpty)
        #expect((await backend.recordedCalls()).count == 1)

        // At +21s since last eval (>= 20s) -> triggers; lead-in includes seg 1 (within 30s before seg 2)!
        let cards2 = await engine.evaluateFastLaneIfEligible(session: session2, backend: backend, now: t0.addingTimeInterval(61))
        #expect((await backend.recordedCalls()).count == 2)
        #expect((await backend.recordedCalls())[1].prompt.contains("前 30 秒铺垫"))
        // Fullwidth/hyphenated SingleFlight deduplicated by per-session seenTerms; Write-Behind emitted!
        #expect(cards2.count == 1)
        #expect(cards2[0].term == "Write-Behind")

        // Verify persisted in CardStore
        let persisted = try await cardStore.loadCards(sessionId: meta.sessionId)
        #expect(persisted.count == 3)
    }

    @Test("Slow lane enforces NO_INSIGHT gate, bookmark nudge, caution bigram Jaccard >= 0.6 dedup, concurrency cap, 3-error 60s cooldown, and aiEgressDisabled")
    func slowLaneDedupCircuitBreakerConcurrencyAndEgressGuard() async throws {
        // Direct bigram Jaccard verification
        let simHigh = SidebarInsightParser.bigramJaccardSimilarity("分库键热点倾斜风险", "分库键热点倾斜隐患")
        #expect(simHigh >= 0.6)
        let simLow = SidebarInsightParser.bigramJaccardSimilarity("分库键热点倾斜风险", "支付回调缺少幂等键")
        #expect(simLow < 0.3)

        // Malformed JSON returns [] gracefully without crashing
        #expect(SidebarInsightParser.parseCards(from: "{broken json!!!", allowedKinds: [.caution]).isEmpty)
        #expect(SidebarInsightParser.parseCards(from: "NO_INSIGHT", allowedKinds: [.caution]).isEmpty)

        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let slowBackend = StubSidebarBackend([
            .reply("NO_INSIGHT"),
            .reply(#"{"cards":[{"kind":"caution","title":"分库键热点倾斜风险","body":"大客户可能打满单分片。","anchorSequences":[1]}]}"#),
            .reply(#"{"cards":[{"kind":"caution","title":"分库键热点倾斜隐患","body":"重复语义，应被 Jaccard 去重。","anchorSequences":[2]},{"kind":"caution","title":"支付回调缺少幂等键","body":"超时重试会导致重复扣款。","anchorSequences":[2]}]}"#)
        ])
        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 80),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 180, scenario: .techReview)
        )

        let t0 = Date(timeIntervalSince1970: 1_765_466_000)

        // Bookmark bypasses 180-char threshold -> first reply is NO_INSIGHT -> 0 cards
        try await store.appendBookmark(Bookmark(id: "bm_1", offsetSec: 15, note: "检查分片策略"), sessionId: meta.sessionId)
        let sBm = try await store.loadSession(sessionId: meta.sessionId)
        let res0 = await engine.nudgeForNewBookmark(session: sBm, backend: slowBackend, now: t0)
        #expect(res0.isEmpty)
        #expect((await slowBackend.recordedCalls()).count == 1)

        // Add >= 180 chars + advance 150s -> produces first caution card
        let long1 = String(repeating: "按租户分库在头部大客户流量突增时容易造成单分片连接池与磁盘 IO 热点倾斜问题。", count: 6)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 30, endOffsetSec: 60, audioFile: "chunks/1.m4a",
            status: .done, text: long1
        ), sessionId: meta.sessionId)
        let s1 = try await store.loadSession(sessionId: meta.sessionId)
        let res1 = await engine.evaluateSlowLaneIfEligible(session: s1, backend: slowBackend, now: t0.addingTimeInterval(155))
        #expect(res1.count == 1)
        #expect(res1[0].kind == .caution)
        #expect(res1[0].title == "分库键热点倾斜风险")

        // Add another >= 180 chars + advance 150s -> near-duplicate caution title filtered by Jaccard >= 0.6, distinct card kept!
        let long2 = String(repeating: "支付回调重试队列如果没有全局唯一幂等键，网络抖动重发会引发资金侧重复记账。", count: 6)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_remote", sequence: 2, speaker: .remote,
            startOffsetSec: 210, endOffsetSec: 240, audioFile: "chunks/2.m4a",
            status: .done, text: long2
        ), sessionId: meta.sessionId)
        let s2 = try await store.loadSession(sessionId: meta.sessionId)
        let res2 = await engine.evaluateSlowLaneIfEligible(session: s2, backend: slowBackend, now: t0.addingTimeInterval(310))
        #expect(res2.count == 1)
        #expect(res2[0].title == "支付回调缺少幂等键")

        // Concurrency guard: max 1 in-flight per lane
        let slowInFlightBackend = StubSidebarBackend([
            .delayedReply(nanos: 80_000_000, text: #"{"cards":[{"kind":"concept","term":"WAL","title":"WAL","body":"预写日志。","anchorSequences":[1]}]}"#)
        ])
        let concurrentEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 20)
        )
        async let rA = concurrentEngine.evaluateFastLaneIfEligible(session: s1, backend: slowInFlightBackend, now: t0)
        try await Task.sleep(nanoseconds: 15_000_000)
        let rB = await concurrentEngine.evaluateFastLaneIfEligible(session: s1, backend: slowInFlightBackend, now: t0)
        let cardsA = await rA
        #expect(cardsA.count == 1)
        #expect(rB.isEmpty)
        #expect((await slowInFlightBackend.recordedCalls()).count == 1)

        // Circuit breaker: 3 consecutive failures -> auto-pause 60s -> resumes after 60s and resets on success
        let flakyBackend = StubSidebarBackend([
            .fail("err 1"),
            .fail("err 2"),
            .fail("err 3"),
            .reply(#"{"cards":[{"kind":"concept","term":"Raft","title":"Raft","body":"一致性协议。","anchorSequences":[1]}]}"#)
        ])
        let breakerEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 20),
            maxConsecutiveErrors: 3,
            cooldownSeconds: 60
        )

        _ = await breakerEngine.evaluateFastLaneIfEligible(session: s1, backend: flakyBackend, now: t0)
        _ = await breakerEngine.evaluateFastLaneIfEligible(session: s1, backend: flakyBackend, now: t0.addingTimeInterval(1))
        _ = await breakerEngine.evaluateFastLaneIfEligible(session: s1, backend: flakyBackend, now: t0.addingTimeInterval(2))
        #expect(await breakerEngine.currentConsecutiveErrors == 3)
        #expect(await breakerEngine.currentCooldownUntil != nil)
        if case .coolingDown(_, let errCount, _) = await breakerEngine.status {
            #expect(errCount == 3)
        } else {
            Issue.record("Expected .coolingDown status after 3 consecutive failures")
        }

        // During 60s cooldown -> skipped immediately (still 3 backend calls, not 4)
        let duringCooldown = await breakerEngine.evaluateFastLaneIfEligible(session: s1, backend: flakyBackend, now: t0.addingTimeInterval(30))
        #expect(duringCooldown.isEmpty)
        #expect((await flakyBackend.recordedCalls()).count == 3)

        // After 60s cooldown expires -> calls backend, succeeds, and resets consecutiveErrors to 0!
        let afterCooldown = await breakerEngine.evaluateFastLaneIfEligible(session: s1, backend: flakyBackend, now: t0.addingTimeInterval(65))
        #expect(afterCooldown.count == 1)
        #expect(await breakerEngine.currentConsecutiveErrors == 0)
        #expect(await breakerEngine.currentCooldownUntil == nil)

        // aiEgressDisabled -> skips immediately with 0 backend calls
        var disabledSession = s1
        disabledSession.metadata.aiEgressDisabled = true
        let guardBackend = StubSidebarBackend([.reply(#"{"cards":[]}"#)])
        let guardEngine = SidebarInsightEngine()
        let blockedFast = await guardEngine.evaluateFastLaneIfEligible(session: disabledSession, backend: guardBackend, now: t0)
        let blockedSlow = await guardEngine.evaluateSlowLaneIfEligible(session: disabledSession, backend: guardBackend, now: t0)
        #expect(blockedFast.isEmpty)
        #expect(blockedSlow.isEmpty)
        #expect((await guardBackend.recordedCalls()).isEmpty)
        #expect(await guardEngine.status == .pausedByEgressDisabled)
    }

    @Test("resetSessionState clears isEgressDisabled, stale-generation/cancelled evaluations never count errors or leak cards, and quiet gap waits maxInterval from firstFastPendingAt")
    func resetEgressStaleGenerationCancellationAndQuietGap() async throws {
        let (baseDir, store, metaA) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let cardStore = CardStore(store: store)

        let textA = String(repeating: "讨论分布式事务两阶段提交与超时补偿策略细节。", count: 3)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 15, audioFile: "chunks/1.m4a",
            status: .done, text: textA
        ), sessionId: metaA.sessionId)
        let sessionA = try await store.loadSession(sessionId: metaA.sessionId)

        let t0 = Date(timeIntervalSince1970: 1_765_470_000)

        // 1. resetSessionState() clears isEgressDisabled (R2-1)
        let egressEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 20),
            cardStore: cardStore
        )
        await egressEngine.setEgressDisabled(true)
        #expect(await egressEngine.egressDisabled == true)
        #expect(await egressEngine.status == .pausedByEgressDisabled)
        await egressEngine.resetSessionState()
        #expect(await egressEngine.egressDisabled == false)
        #expect(await egressEngine.status == .idle)

        let okBackend = StubSidebarBackend([
            .reply(#"{"cards":[{"kind":"concept","term":"2PC","title":"两阶段提交","body":"分布式原子提交协议。","anchorSequences":[1]}]}"#)
        ])
        let afterResetCards = await egressEngine.evaluateFastLaneIfEligible(session: sessionA, backend: okBackend, now: t0)
        #expect(afterResetCards.count == 1)

        // 2. Stale generation (resetSessionState called while backend is in-flight) MUST NOT leak cards or persist to CardStore (R2-2)
        let metaB = try await store.createSession(
            title: "Session B",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let staleBackend = StubSidebarBackend([
            .delayedReply(
                nanos: 80_000_000,
                text: #"{"cards":[{"kind":"concept","term":"LeakedTerm","title":"不应该泄露","body":"旧会话延迟返回。","anchorSequences":[1]}]}"#
            )
        ])
        let genEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 20),
            cardStore: cardStore
        )
        let inFlightTask = Task {
            await genEngine.evaluateFastLaneIfEligible(session: sessionA, backend: staleBackend, now: t0)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await genEngine.resetSessionState()
        let leaked = await inFlightTask.value
        #expect(leaked.isEmpty)
        #expect(await genEngine.currentConsecutiveErrors == 0)
        let persistedInA = try await cardStore.loadCards(sessionId: metaA.sessionId)
        #expect(!persistedInA.contains(where: { $0.term == "LeakedTerm" }))
        let persistedInB = try await cardStore.loadCards(sessionId: metaB.sessionId)
        #expect(persistedInB.isEmpty)

        // 3. Cancelled evaluation task MUST NOT count toward consecutiveErrors (R2-2)
        let cancelBackend = StubSidebarBackend([
            .delayedReply(nanos: 200_000_000, text: #"{"cards":[]}"#)
        ])
        let cancelEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 20)
        )
        let cancelTask = Task {
            await cancelEngine.evaluateFastLaneIfEligible(session: sessionA, backend: cancelBackend, now: t0)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        cancelTask.cancel()
        let cancelledCards = await cancelTask.value
        #expect(cancelledCards.isEmpty)
        #expect(await cancelEngine.currentConsecutiveErrors == 0)
        #expect(await cancelEngine.currentCooldownUntil == nil)

        // 4. Fast-lane quiet-gap > 40s MUST still wait maxIntervalSeconds from firstFastPendingAt (P2)
        let gapBackend = StubSidebarBackend([
            .reply(#"{"cards":[{"kind":"concept","term":"CQRS","title":"CQRS","body":"命令查询职责分离。","anchorSequences":[1]}]}"#),
            .reply(#"{"cards":[{"kind":"concept","term":"EventSourcing","title":"EventSourcing","body":"事件溯源。","anchorSequences":[2]}]}"#)
        ])
        let gapEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 40)
        )
        let initialCards = await gapEngine.evaluateFastLaneIfEligible(session: sessionA, backend: gapBackend, now: t0)
        #expect(initialCards.count == 1)

        // Quiet gap of 120s (> maxIntervalSeconds=40s), then incomplete sentence (NO punctuation!) arrives
        let incompleteText = String(repeating: "接下来我们在事件溯源模型里讨论投影读模型与最终一致性延迟问题", count: 2)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_remote", sequence: 2, speaker: .remote,
            startOffsetSec: 130, endOffsetSec: 140, audioFile: "chunks/2.m4a",
            status: .done, text: incompleteText
        ), sessionId: metaA.sessionId)
        let sessionAfterGap = try await store.loadSession(sessionId: metaA.sessionId)

        // At t0 + 120s (first seen) -> must NOT fire immediately!
        let at120 = await gapEngine.evaluateFastLaneIfEligible(session: sessionAfterGap, backend: gapBackend, now: t0.addingTimeInterval(120))
        #expect(at120.isEmpty)
        // At t0 + 150s (30s after firstFastPendingAt < 40s) -> still waiting!
        let at150 = await gapEngine.evaluateFastLaneIfEligible(session: sessionAfterGap, backend: gapBackend, now: t0.addingTimeInterval(150))
        #expect(at150.isEmpty)
        // At t0 + 160s (40s after firstFastPendingAt >= 40s) -> fires!
        let at160 = await gapEngine.evaluateFastLaneIfEligible(session: sessionAfterGap, backend: gapBackend, now: t0.addingTimeInterval(160))
        #expect(at160.count == 1)
        #expect(at160[0].term == "EventSourcing")
    }

    @Test("Web sidebar channel routes through single role=sidebar thread, works without API, falls back to API on failure, and switches session to API after 3 consecutive web failures")
    func webSidebarChannelRoutingFallbackAndAutoSwitch() async throws {
        actor WebTracker {
            var calls: [(lane: SidebarInsightLane, provider: CopilotProviderID)] = []
            var notices: [String] = []
            var shouldFail: Bool = false

            func setShouldFail(_ flag: Bool) { shouldFail = flag }
            func recordCall(lane: SidebarInsightLane, provider: CopilotProviderID) -> Bool {
                calls.append((lane, provider))
                return shouldFail
            }
            func recordNotice(_ msg: String) { notices.append(msg) }
            func snapshot() -> (calls: [(lane: SidebarInsightLane, provider: CopilotProviderID)], notices: [String]) {
                (calls, notices)
            }
        }

        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let t0 = Date(timeIntervalSince1970: 1_765_472_000)
        for i in 1...5 {
            try await store.appendSegment(TranscriptSegment(
                chunkId: String(format: "%05d_remote", i),
                sequence: i,
                speaker: .remote,
                startOffsetSec: Double(i * 15),
                endOffsetSec: Double(i * 15 + 10),
                audioFile: "chunks/\(i).m4a",
                status: .done,
                text: "第\(i)段讨论分布式缓存回源、令牌桶限流与一致性哈希架构权衡方案。第\(i)段继续补充边界条件。"
            ), sessionId: meta.sessionId)
        }
        let session = try await store.loadSession(sessionId: meta.sessionId)

        let tracker = WebTracker()
        let webEvaluator: SidebarWebEvaluator = { lane, provider, _, _, _ in
            let fail = await tracker.recordCall(lane: lane, provider: provider)
            if fail {
                throw CopilotSessionManagerError.sidebarWebRequestFailed(provider: provider, message: "web rate limit")
            }
            if lane == .fast {
                return (
                    text: #"{"cards":[{"kind":"concept","term":"ConsistentHash","title":"一致性哈希","body":"节点扩缩容时减少数据迁移。","anchorSequences":[1]}]}"#,
                    externalUrl: "https://chatgpt.com/c/sidebar_1"
                )
            } else {
                return (
                    text: #"{"cards":[{"kind":"caution","title":"虚拟节点数过少风险","body":"虚拟节点太少会导致哈希环负载倾斜。","anchorSequences":[1]}]}"#,
                    externalUrl: "https://chatgpt.com/c/sidebar_1"
                )
            }
        }

        let apiFallbackBackend = StubSidebarBackend([
            .reply(#"{"cards":[{"kind":"concept","term":"Fallback1","title":"Fallback1","body":"第1次降级API。","anchorSequences":[2]}]}"#),
            .reply(#"{"cards":[{"kind":"concept","term":"Fallback2","title":"Fallback2","body":"第2次降级API。","anchorSequences":[3]}]}"#),
            .reply(#"{"cards":[{"kind":"concept","term":"Fallback3","title":"Fallback3","body":"第3次降级API。","anchorSequences":[4]}]}"#),
            .reply(#"{"cards":[{"kind":"concept","term":"DirectAPI4","title":"DirectAPI4","body":"已切换API直连。","anchorSequences":[5]}]}"#)
        ])

        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 5, maxIntervalSeconds: 10, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 30, minNewCharacters: 20, scenario: .techReview),
            fastChannel: .chatgptWeb,
            slowChannel: .chatgptWeb,
            fastModelOverride: "deepseek-chat"
        )

        // 1. Web-only mode (backend == nil) works cleanly for both fast and slow lanes!
        let s1 = LoadedSession(
            metadata: session.metadata,
            segments: Array(session.segments.prefix(1)),
            bookmarks: [],
            directoryURL: session.directoryURL
        )
        let webFastCards = await engine.evaluateFastLaneIfEligible(
            session: s1,
            backend: nil,
            webEvaluator: webEvaluator,
            now: t0
        )
        #expect(webFastCards.count == 1)
        #expect(webFastCards[0].source == "chatgpt-web")
        #expect(webFastCards[0].externalUrl == "https://chatgpt.com/c/sidebar_1")

        let webSlowCards = await engine.evaluateSlowLaneIfEligible(
            session: s1,
            backend: nil,
            webEvaluator: webEvaluator,
            now: t0
        )
        #expect(webSlowCards.count == 1)
        #expect(webSlowCards[0].source == "chatgpt-web")
        #expect(webSlowCards[0].externalUrl == "https://chatgpt.com/c/sidebar_1")

        // 2. Simulate 3 consecutive web failures on Fast Lane -> each round falls back to API;
        //    on failure #3, switches fast lane to API for the rest of the session & emits notice!
        await tracker.setShouldFail(true)
        for idx in 2...4 {
            let subSession = LoadedSession(
                metadata: session.metadata,
                segments: Array(session.segments.prefix(idx)),
                bookmarks: [],
                directoryURL: session.directoryURL
            )
            let cards = await engine.evaluateFastLaneIfEligible(
                session: subSession,
                backend: apiFallbackBackend,
                webEvaluator: webEvaluator,
                onChannelNotice: { msg in await tracker.recordNotice(msg) },
                now: t0.addingTimeInterval(Double(idx * 10))
            )
            #expect(cards.count == 1)
            #expect(cards[0].source == "openai-compatible:deepseek-chat")
            #expect(cards[0].externalUrl == nil)
        }

        #expect(await engine.isWebFallenBackToAPI(for: .fast) == true)
        #expect(await engine.isWebFallenBackToAPI(for: .slow) == false)
        let snapBefore4th = await tracker.snapshot()
        #expect(snapBefore4th.notices.count == 1)
        #expect(snapBefore4th.notices[0].contains("ChatGPT"))
        #expect(snapBefore4th.notices[0].contains("连续失败 3 次"))
        let webFastCallsBefore4th = snapBefore4th.calls.filter { $0.lane == .fast }.count
        #expect(webFastCallsBefore4th == 4) // 1 success + 3 failures

        // 3. Round 5 (after auto-switch): MUST call API directly WITHOUT touching webEvaluator!
        let cards4th = await engine.evaluateFastLaneIfEligible(
            session: session,
            backend: apiFallbackBackend,
            webEvaluator: webEvaluator,
            onChannelNotice: { msg in await tracker.recordNotice(msg) },
            now: t0.addingTimeInterval(60)
        )
        #expect(cards4th.count == 1)
        #expect(cards4th[0].term == "DirectAPI4")
        let snapAfter4th = await tracker.snapshot()
        #expect(snapAfter4th.calls.filter { $0.lane == .fast }.count == 4) // Unchanged!
        #expect((await apiFallbackBackend.recordedCalls()).count == 4)

        // 4. resetSessionState clears web fallback state for next session
        await engine.resetSessionState()
        #expect(await engine.isWebFallenBackToAPI(for: .fast) == false)
        #expect(await engine.webConsecutiveFailureCount(for: .fast) == 0)

        // 5. Verify start(...) accepts initiallyEgressDisabled and passes (sessionId, cards) to onCards
        let startEngine = SidebarInsightEngine()
        await startEngine.start(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 2, maxIntervalSeconds: 4, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: false, scenario: .techReview),
            fastChannel: .api,
            slowChannel: .api,
            initiallyPaused: false,
            initiallyEgressDisabled: true,
            snapshotProvider: { nil },
            backendProvider: { nil },
            onCards: { _, _ in }
        )
        #expect(await startEngine.egressDisabled == true)
        #expect(await startEngine.status == .pausedByEgressDisabled)
        await startEngine.stop()
        #expect(await startEngine.status == .idle)
    }

    @Test("F1: Disabling egress while web evaluator is failing immediately invalidates evaluation and blocks API fallback")
    func egressDisabledMidFlightBlocksWebToAPIFallback() async throws {
        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 5,
            endOffsetSec: 15,
            audioFile: "chunks/1.m4a",
            status: .done,
            text: "本段讨论熔断降级与实时外发拦截策略，验证关闭 AI 外发后不会回落调用轻量 API。"
        ), sessionId: meta.sessionId)
        let session = try await store.loadSession(sessionId: meta.sessionId)

        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 5, maxIntervalSeconds: 10, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: false, scenario: .techReview),
            fastChannel: .chatgptWeb,
            slowChannel: .chatgptWeb
        )

        let apiBackend = StubSidebarBackend([
            .reply(#"{"cards":[{"kind":"concept","term":"ShouldNotCall","title":"不应调用","body":"关闭外发后禁止调用API。","anchorSequences":[1]}]}"#)
        ])

        let genBefore = await engine.currentSessionGeneration
        let webEvaluator: SidebarWebEvaluator = { _, provider, _, _, _ in
            // Simulate user toggling "本场禁外发" while web evaluation is in flight right before web fails
            await engine.setEgressDisabled(true)
            throw CopilotSessionManagerError.sidebarWebRequestFailed(provider: provider, message: "bridge timeout")
        }

        let cards = await engine.evaluateFastLaneIfEligible(
            session: session,
            backend: apiBackend,
            webEvaluator: webEvaluator,
            now: Date(timeIntervalSince1970: 1_765_472_000)
        )

        #expect(cards.isEmpty)
        #expect(await engine.egressDisabled == true)
        #expect(await engine.status == .pausedByEgressDisabled)
        #expect(await engine.currentSessionGeneration > genBefore)
        #expect((await apiBackend.recordedCalls()).isEmpty)
        #expect(await engine.isWebFallenBackToAPI(for: .fast) == false)
        #expect(await engine.webConsecutiveFailureCount(for: .fast) == 0)
    }

    @Test("F7: Web-only sidebar (apiBackend == nil) enters cooldown on 3 failures without locking API fallback, and notifyBridgeReconnected restores .running immediately")
    func webOnlySidebarCooldownAndBridgeReconnectRecovery() async throws {
        actor WebFailGate {
            var shouldFail: Bool = true
            var calls: Int = 0
            var notices: [String] = []

            func setShouldFail(_ flag: Bool) { shouldFail = flag }
            func nextCallShouldFail() -> Bool {
                calls += 1
                return shouldFail
            }
            func addNotice(_ msg: String) { notices.append(msg) }
            func snapshot() -> (calls: Int, notices: [String]) { (calls, notices) }
        }

        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 5,
            endOffsetSec: 15,
            audioFile: "chunks/1.m4a",
            status: .done,
            text: "这里讨论浏览器扩展 WebSocket 断线重连后纯网页侧边栏如何自动恢复并继续分析讨论。"
        ), sessionId: meta.sessionId)
        let session = try await store.loadSession(sessionId: meta.sessionId)

        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 5, maxIntervalSeconds: 10, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: false, scenario: .techReview),
            fastChannel: .chatgptWeb,
            slowChannel: .chatgptWeb,
            maxConsecutiveErrors: 3,
            cooldownSeconds: 60
        )

        // Mark engine running so notifyBridgeReconnected transitions .coolingDown -> .running
        await engine.start(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 5, maxIntervalSeconds: 10, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: false, scenario: .techReview),
            fastChannel: .chatgptWeb,
            slowChannel: .chatgptWeb,
            initiallyPaused: false,
            snapshotProvider: { nil },
            backendProvider: { nil },
            onCards: { _, _ in }
        )
        defer { Task { await engine.stop() } }

        let gate = WebFailGate()
        let webEvaluator: SidebarWebEvaluator = { _, provider, _, _, _ in
            if await gate.nextCallShouldFail() {
                throw LocalCopilotBridgeError.notConnected
            }
            return (
                text: #"{"cards":[{"kind":"concept","term":"ReconnectRecovery","title":"断线重连恢复","body":"扩展重连后纯网页侧边栏立即恢复运行。","anchorSequences":[1]}]}"#,
                externalUrl: "https://chatgpt.com/c/recovered_1"
            )
        }

        let t0 = Date(timeIntervalSince1970: 1_765_472_000)
        for i in 0..<3 {
            let cards = await engine.evaluateFastLaneIfEligible(
                session: session,
                backend: nil,
                webEvaluator: webEvaluator,
                onChannelNotice: { msg in await gate.addNotice(msg) },
                now: t0.addingTimeInterval(Double(i * 6))
            )
            #expect(cards.isEmpty)
        }

        // Entered cooldown after 3 failures, did NOT lock webFallenBackToAPI, and did NOT emit API switch notice
        if case .coolingDown(_, let count, _) = await engine.status {
            #expect(count == 3)
        } else {
            Issue.record("Expected .coolingDown status after 3 web-only failures, got \(await engine.status)")
        }
        #expect(await engine.isWebFallenBackToAPI(for: .fast) == false)
        #expect(await engine.currentCooldownUntil != nil)
        #expect((await gate.snapshot()).notices.isEmpty)

        // While cooling down (t0 + 20s < cooldown), evaluation is suppressed
        let duringCooldown = await engine.evaluateFastLaneIfEligible(
            session: session,
            backend: nil,
            webEvaluator: webEvaluator,
            now: t0.addingTimeInterval(20)
        )
        #expect(duringCooldown.isEmpty)
        #expect((await gate.snapshot()).calls == 3)

        // Bridge reconnects -> notifyBridgeReconnected immediately restores .running and next evaluation succeeds!
        await gate.setShouldFail(false)
        await engine.notifyBridgeReconnected()
        #expect(await engine.status == .running)
        #expect(await engine.currentCooldownUntil == nil)
        #expect(await engine.currentConsecutiveErrors == 0)
        #expect(await engine.webConsecutiveFailureCount(for: .fast) == 0)
        #expect(await engine.isWebFallenBackToAPI(for: .fast) == false)

        let recoveredCards = await engine.evaluateFastLaneIfEligible(
            session: session,
            backend: nil,
            webEvaluator: webEvaluator,
            now: t0.addingTimeInterval(21)
        )
        #expect(recoveredCards.count == 1)
        #expect(recoveredCards[0].term == "ReconnectRecovery")
        #expect(recoveredCards[0].source == "chatgpt-web")
        #expect(recoveredCards[0].externalUrl == "https://chatgpt.com/c/recovered_1")
    }

    @Test("v1.4.1: InsightCard.Priority parsing, legacy JSON decoding, config clamping, and ContextPackLoader.normalizedGlossary")
    func priorityParsingLegacyDecodingAndGlossaryNormalization() throws {
        // 1. Display names
        #expect(InsightCard.Priority.p0.displayName == "P0 阻断")
        #expect(InsightCard.Priority.p1.displayName == "P1 关注")

        // 2. Priority parsing across case variants, aliases, unknown values, and non-caution kinds
        let rawJSON = """
        {
          "cards": [
            {"kind":"caution","priority":"p0","title":"P0小写","body":"阻断风险","anchorSequences":[1]},
            {"kind":"caution","priority":"P0","title":"P0大写","body":"阻断风险","anchorSequences":[1]},
            {"kind":"caution","priority":"HIGH","title":"High别名","body":"高危风险","anchorSequences":[1]},
            {"kind":"caution","priority":"blocker","title":"Blocker别名","body":"阻断项","anchorSequences":[1]},
            {"kind":"caution","priority":"critical","title":"Critical别名","body":"致命项","anchorSequences":[1]},
            {"kind":"caution","priority":"p1","title":"P1小写","body":"关注项","anchorSequences":[1]},
            {"kind":"caution","priority":"warning","title":"Warning别名","body":"关注项","anchorSequences":[1]},
            {"kind":"caution","priority":"unknown_level","title":"未知等级","body":"回落为nil","anchorSequences":[1]},
            {"kind":"concept","priority":"p0","term":"gRPC","title":"gRPC概念","body":"非caution卡片忽略priority","anchorSequences":[1]},
            {"kind":"extension","priority":"high","title":"扩展卡片","body":"非caution卡片忽略priority","anchorSequences":[1]}
          ]
        }
        """
        let drafts = SidebarInsightParser.parseCards(from: rawJSON, allowedKinds: [.caution, .concept, .extension])
        #expect(drafts.count == 10)
        #expect(drafts[0].priority == .p0)
        #expect(drafts[1].priority == .p0)
        #expect(drafts[2].priority == .p0)
        #expect(drafts[3].priority == .p0)
        #expect(drafts[4].priority == .p0)
        #expect(drafts[5].priority == .p1)
        #expect(drafts[6].priority == .p1)
        #expect(drafts[7].priority == nil)
        #expect(drafts[8].kind == .concept && drafts[8].priority == nil)
        #expect(drafts[9].kind == .extension && drafts[9].priority == nil)

        // 3. Legacy InsightCard JSON without "priority" decodes cleanly as nil; new card with priority round-trips
        let legacyCardJSON = Data(#"""
        {
          "id": "card_legacy_1",
          "kind": "caution",
          "title": "旧版卡片无priority字段",
          "body": "兼容旧版 cards.jsonl 反序列化。",
          "anchor": { "sequenceStart": 1, "sequenceEnd": 2, "startOffsetSec": 12.5 },
          "source": "openai-compatible:deepseek-chat",
          "createdAt": "2026-04-01T10:00:00Z"
        }
        """#.utf8)
        let decoder = MeetingCoding.makeDecoder()
        let legacyCard = try decoder.decode(InsightCard.self, from: legacyCardJSON)
        #expect(legacyCard.id == "card_legacy_1")
        #expect(legacyCard.kind == .caution)
        #expect(legacyCard.priority == nil)

        let p0Card = InsightCard(
            id: "card_p0_1",
            kind: .caution,
            title: "资损风险",
            body: "需补充幂等键。",
            anchor: InsightCard.Anchor(sequenceStart: 3, sequenceEnd: 3, startOffsetSec: 25),
            source: "openai-compatible",
            priority: .p0
        )
        let encodedP0 = try MeetingCoding.makeEncoder().encode(p0Card)
        let decodedP0 = try decoder.decode(InsightCard.self, from: encodedP0)
        #expect(decodedP0.priority == .p0)

        // 4. Legacy ProactiveRadarConfig JSON without maxCardsPerRound decodes with default 1 & clamps out-of-range
        let legacyRadarJSON = Data(#"{"enabled":true,"intervalSeconds":120,"minNewCharacters":200,"quietWhenRoutine":true,"scenario":"tech_review"}"#.utf8)
        let decodedRadar = try decoder.decode(ProactiveRadarConfig.self, from: legacyRadarJSON)
        #expect(decodedRadar.enabled == true)
        #expect(decodedRadar.intervalSeconds == 120)
        #expect(decodedRadar.maxCardsPerRound == 1)

        let radarTooLow = try decoder.decode(ProactiveRadarConfig.self, from: Data(#"{"maxCardsPerRound":0}"#.utf8))
        let radarTooHigh = try decoder.decode(ProactiveRadarConfig.self, from: Data(#"{"maxCardsPerRound":9}"#.utf8))
        #expect(radarTooLow.maxCardsPerRound == 1)
        #expect(radarTooHigh.maxCardsPerRound == 3)
        #expect(ProactiveRadarConfig(maxCardsPerRound: -2).maxCardsPerRound == 1)
        #expect(ProactiveRadarConfig(maxCardsPerRound: 5).maxCardsPerRound == 3)

        // 5. Legacy AppConfig JSON without new fields decodes cleanly with defaults & clamps proactiveRadarMaxCardsPerRound
        let legacyConfigJSON = Data(#"{"asrProvider":"qwen","proactiveRadarMinNewChars":220}"#.utf8)
        let decodedAppConfig = try decoder.decode(AppConfig.self, from: legacyConfigJSON)
        #expect(decodedAppConfig.proactiveRadarMaxCardsPerRound == 1)
        #expect(decodedAppConfig.domainGlossary == "")

        let clampedLowCfg = try decoder.decode(AppConfig.self, from: Data(#"{"proactiveRadarMaxCardsPerRound":0}"#.utf8))
        let clampedHighCfg = try decoder.decode(AppConfig.self, from: Data(#"{"proactiveRadarMaxCardsPerRound":10,"domainGlossary":"gRPC=远程过程调用"}"#.utf8))
        #expect(clampedLowCfg.proactiveRadarMaxCardsPerRound == 1)
        #expect(clampedHighCfg.proactiveRadarMaxCardsPerRound == 3)
        #expect(clampedHighCfg.domainGlossary == "gRPC=远程过程调用")
        #expect(AppConfig(proactiveRadarMaxCardsPerRound: 0).proactiveRadarMaxCardsPerRound == 1)
        #expect(AppConfig(proactiveRadarMaxCardsPerRound: 7).proactiveRadarMaxCardsPerRound == 3)

        // 6. ContextPackLoader.normalizedGlossary trims, returns nil for empty, and caps length safely
        #expect(ContextPackLoader.normalizedGlossary(nil) == nil)
        #expect(ContextPackLoader.normalizedGlossary("   \n\t  ") == nil)
        #expect(ContextPackLoader.normalizedGlossary("  gRPC=远程过程调用\n ") == "gRPC=远程过程调用")
        let longGlossary = String(repeating: "词条", count: 60) // 120 chars
        let capped = ContextPackLoader.normalizedGlossary(longGlossary, maxChars: 50)
        #expect(capped?.hasPrefix(String(longGlossary.prefix(50))) == true)
        #expect(capped?.contains("…（词表已按 50 字上限截断）") == true)
    }

    @Test("v1.4.1: Slow lane enforces maxCardsPerRound=1 cap, prioritizes P0 over earlier P1 without poisoning existingCautionTitles, and deduplicates intra-round duplicates")
    func slowLanePriorityCapIntraRoundDedupAndNoFalsePoisoning() async throws {
        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let t0 = Date(timeIntervalSince1970: 1_765_480_000)
        let seg1Text = String(repeating: "我们准备在账号迁移流程直接覆盖绑定凭据并同步记录日志，先不加二次鉴权校验。", count: 6)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 40, audioFile: "chunks/1.m4a",
            status: .done, text: seg1Text
        ), sessionId: meta.sessionId)
        let s1 = try await store.loadSession(sessionId: meta.sessionId)

        // Part A: maxCardsPerRound == 1; model returns P1 BEFORE P0
        let backendCap1 = StubSidebarBackend([
            .reply(#"""
            {"cards":[
              {"kind":"caution","priority":"p1","title":"日志脱敏口径待对齐","body":"日志字段是否脱敏尚未确认。","anchorSequences":[1]},
              {"kind":"caution","priority":"p0","title":"迁移无二次鉴权越权风险","body":"直接覆盖凭据存在账号接管与越权风险。","anchorSequences":[1]}
            ]}
            """#),
            .reply(#"""
            {"cards":[
              {"kind":"caution","priority":"p1","title":"日志脱敏口径待对齐","body":"再次提出时应能正常发出，说明上一轮未被误加入已提醒列表。","anchorSequences":[2]}
            ]}
            """#)
        ])
        let engineCap1 = SidebarInsightEngine(
            slowConfig: ProactiveRadarConfig(
                enabled: true,
                intervalSeconds: 150,
                minNewCharacters: 180,
                scenario: .techReview,
                maxCardsPerRound: 1
            )
        )

        let round1 = await engineCap1.evaluateSlowLaneIfEligible(session: s1, backend: backendCap1, now: t0)
        #expect(round1.count == 1)
        #expect(round1[0].title == "迁移无二次鉴权越权风险")
        #expect(round1[0].priority == .p0)

        let seg2Text = String(repeating: "日志采集链路准备直接打印完整请求体，方便后续排查线上异常堆栈信息。", count: 6)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_remote", sequence: 2, speaker: .remote,
            startOffsetSec: 180, endOffsetSec: 210, audioFile: "chunks/2.m4a",
            status: .done, text: seg2Text
        ), sessionId: meta.sessionId)
        let s2 = try await store.loadSession(sessionId: meta.sessionId)

        let round2 = await engineCap1.evaluateSlowLaneIfEligible(session: s2, backend: backendCap1, now: t0.addingTimeInterval(160))
        // Round 2 prompt must list accepted P0 in existingCautionTitles, and MUST NOT list dropped P1!
        let cap1Calls = await backendCap1.recordedCalls()
        #expect(cap1Calls.count == 2)
        #expect(cap1Calls[1].systemPrompt?.contains("迁移无二次鉴权越权风险") == true)
        #expect(cap1Calls[1].systemPrompt?.contains("日志脱敏口径待对齐") == false)
        // Dropped P1 from round 1 is accepted in round 2!
        #expect(round2.count == 1)
        #expect(round2[0].title == "日志脱敏口径待对齐")
        #expect(round2[0].priority == .p1)

        // Part B: maxCardsPerRound == 2; intra-round near-duplicates are deduplicated & ties preserve model order stably
        let backendCap2 = StubSidebarBackend([
            .reply(#"""
            {"cards":[
              {"kind":"caution","priority":"p1","title":"支付回调缺少幂等键","body":"第一个P1，应排在第二个P1之前。","anchorSequences":[1]},
              {"kind":"caution","priority":"p0","title":"资金账户并发扣减风险","body":"首个P0阻断问题。","anchorSequences":[1]},
              {"kind":"caution","priority":"p0","title":"资金账户并发扣减隐患","body":"与上一条P0同轮近重复，应被同轮去重。","anchorSequences":[1]},
              {"kind":"caution","priority":"p1","title":"分片扩容双写延迟","body":"第二个P1，受maxCardsPerRound=2截断。","anchorSequences":[1]}
            ]}
            """#)
        ])
        let engineCap2 = SidebarInsightEngine(
            slowConfig: ProactiveRadarConfig(
                enabled: true,
                intervalSeconds: 150,
                minNewCharacters: 180,
                scenario: .techReview,
                maxCardsPerRound: 2
            )
        )
        let cap2Cards = await engineCap2.evaluateSlowLaneIfEligible(session: s1, backend: backendCap2, now: t0)
        #expect(cap2Cards.count == 2)
        #expect(cap2Cards[0].title == "资金账户并发扣减风险")
        #expect(cap2Cards[0].priority == .p0)
        #expect(cap2Cards[1].title == "支付回调缺少幂等键")
        #expect(cap2Cards[1].priority == .p1)
    }

    @Test("v1.4.1: Fast and slow lane prompts include ASR homophone-tolerance rules and dedicated glossary untruncated by long contextSummary")
    func fastAndSlowLanePromptsIncludeASRToleranceAndDedicatedGlossary() async throws {
        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let segText = String(repeating: "我们在会度发布环境验证 GRC 调用密等键与义务队列流程时发现了边界回退隐患。", count: 6)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 25, audioFile: "chunks/1.m4a",
            status: .done, text: segText
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let hugeContextSummary = String(repeating: "冗长会前资料正文背景说明", count: 400) // ~4,800 chars > 2000 & 3000 limits
        let glossary = """
        gRPC = 高性能 RPC 框架（ASR常误识为GRC）
        灰度 = 金丝雀灰度发布（ASR常误识为会度）
        幂等 = 请求幂等校验（ASR常误识为密等）
        """

        // Direct parser checks
        let fastPrompt = SidebarInsightParser.buildFastLanePrompt(
            session: loaded,
            newSegments: loaded.segments,
            leadInSegments: [],
            contextSummary: hugeContextSummary,
            excludedTerms: [],
            glossary: glossary
        )
        #expect(fastPrompt.system.contains("语音转写（ASR）容错"))
        #expect(fastPrompt.system.contains("【专有词表与常见 ASR 谐音纠偏（优先遵循）】"))
        #expect(fastPrompt.system.contains("gRPC = 高性能 RPC 框架（ASR常误识为GRC）"))
        #expect(fastPrompt.system.contains("幂等 = 请求幂等校验（ASR常误识为密等）"))

        let slowPromptDefault = SidebarInsightParser.buildSlowLanePrompt(
            session: loaded,
            windowSegments: loaded.segments,
            bookmarks: [],
            contextSummary: hugeContextSummary,
            existingCautionTitles: [],
            glossary: glossary
        )
        #expect(slowPromptDefault.system.contains("语音转写（ASR）容错"))
        #expect(slowPromptDefault.system.contains("最多 1 张（优先挑最致命、最值得此刻立即插话追问的问题，宁缺毋滥）"))
        #expect(slowPromptDefault.system.contains(#""priority":"p0""#))
        #expect(slowPromptDefault.system.contains("【专有词表与常见 ASR 谐音纠偏（优先遵循）】"))
        #expect(slowPromptDefault.system.contains("灰度 = 金丝雀灰度发布（ASR常误识为会度）"))

        // Engine forwarding checks for fast & slow lanes
        let backend = StubSidebarBackend([.reply("NO_INSIGHT"), .reply("NO_INSIGHT")])
        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 10, maxIntervalSeconds: 20, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 60, minNewCharacters: 20, scenario: .techReview, maxCardsPerRound: 2)
        )
        let t0 = Date(timeIntervalSince1970: 1_765_482_000)
        _ = await engine.evaluateFastLaneIfEligible(
            session: loaded,
            backend: backend,
            contextSummary: hugeContextSummary,
            glossary: glossary,
            now: t0
        )
        _ = await engine.evaluateSlowLaneIfEligible(
            session: loaded,
            backend: backend,
            contextSummary: hugeContextSummary,
            glossary: glossary,
            now: t0
        )

        let calls = await backend.recordedCalls()
        #expect(calls.count == 2)
        #expect(calls[0].lane == .fast)
        #expect(calls[0].systemPrompt?.contains("【专有词表与常见 ASR 谐音纠偏（优先遵循）】") == true)
        #expect(calls[0].systemPrompt?.contains("幂等 = 请求幂等校验（ASR常误识为密等）") == true)
        #expect(calls[1].lane == .slow)
        #expect(calls[1].systemPrompt?.contains("最多 2 张") == true)
        #expect(calls[1].systemPrompt?.contains("【专有词表与常见 ASR 谐音纠偏（优先遵循）】") == true)
        #expect(calls[1].systemPrompt?.contains("灰度 = 金丝雀灰度发布（ASR常误识为会度）") == true)
    }

    @Test("Batch 1: setEgressDisabled(true) immediately cancels in-flight delayed fast and slow backend tasks without waiting for full sleep")
    func setEgressDisabledCancelsInFlightDelayedTasksImmediately() async throws {
        let (baseDir, store, meta) = try await makeStoreAndSession()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let segText = String(repeating: "讨论生产集群扩容、令牌桶限流与跨机房数据同步延迟问题，需要核对核心指标与容灾降级阈值。", count: 5)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 25, audioFile: "chunks/1.m4a",
            status: .done, text: segText
        ), sessionId: meta.sessionId)
        let loaded = try await store.loadSession(sessionId: meta.sessionId)

        let delayedBackend = StubSidebarBackend([
            .delayedReply(
                nanos: 5_000_000_000,
                text: #"{"cards":[{"kind":"concept","term":"DelayedFast","title":"延迟快卡","body":"不应返回","anchorSequences":[1]}]}"#
            ),
            .delayedReply(
                nanos: 5_000_000_000,
                text: #"{"cards":[{"kind":"caution","title":"延迟慢卡","body":"不应返回","anchorSequences":[1]}]}"#
            )
        ])

        let engine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 5, maxIntervalSeconds: 10, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 30, minNewCharacters: 20, scenario: .techReview)
        )
        let t0 = Date(timeIntervalSince1970: 1_765_490_000)

        let fastEvalTask = Task {
            await engine.evaluateFastLaneIfEligible(session: loaded, backend: delayedBackend, now: t0)
        }
        let slowEvalTask = Task {
            await engine.evaluateSlowLaneIfEligible(session: loaded, backend: delayedBackend, now: t0)
        }

        // Give both evaluations a brief moment to enter the 5-second backend sleep
        try await Task.sleep(nanoseconds: 40_000_000)
        let cancelStart = Date()
        await engine.setEgressDisabled(true)

        let fastCards = await fastEvalTask.value
        let slowCards = await slowEvalTask.value
        let elapsed = Date().timeIntervalSince(cancelStart)

        #expect(fastCards.isEmpty)
        #expect(slowCards.isEmpty)
        // Must cancel immediately (well under the 5-second backend sleep!)
        #expect(elapsed < 1.0)
        #expect(await engine.status == .pausedByEgressDisabled)
        #expect(await engine.currentConsecutiveErrors == 0)
        #expect(await engine.isFastInFlight == false)
        #expect(await engine.isSlowInFlight == false)
    }
}
