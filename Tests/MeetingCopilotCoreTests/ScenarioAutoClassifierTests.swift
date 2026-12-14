import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("ScenarioProfile Auto & ScenarioAutoClassifier")
struct ScenarioAutoClassifierTests {
    private func makeSegments(_ texts: [String], status: SegmentStatus = .done, echoSuppressed: Bool = false) -> [TranscriptSegment] {
        texts.enumerated().map { idx, text in
            TranscriptSegment(
                chunkId: String(format: "%05d_remote", idx + 1),
                sequence: idx + 1,
                speaker: idx.isMultiple(of: 2) ? .remote : .me,
                startOffsetSec: Double(idx * 10),
                endOffsetSec: Double(idx * 10 + 8),
                audioFile: "chunks/\(idx + 1).m4a",
                status: status,
                text: text,
                echoSuppressed: echoSuppressed
            )
        }
    }

    @Test("ScenarioProfile.auto defaults and AppConfig backward-compatible decoding")
    func scenarioProfileAutoAndAppConfigDecoding() throws {
        #expect(ScenarioProfile.allCases.first == .auto)
        #expect(ScenarioProfile.auto.rawValue == "auto")
        #expect(ScenarioProfile.auto.displayName == "自动判断")
        #expect(ScenarioProfile.auto.defaultFastLaneEnabled == true)
        #expect(ScenarioProfile.auto.defaultSlowLaneEnabled == true)
        #expect(!ScenarioProfile.auto.roleInstruction.isEmpty)

        for profile in ScenarioProfile.allCases {
            #expect(!profile.shortHint.isEmpty)
            #expect(!profile.displayName.isEmpty)
            #expect(!profile.roleInstruction.isEmpty)
        }

        // Default AppConfig starts with `.auto`
        #expect(AppConfig().defaultScenario == .auto)
        #expect(AppConfig.default.defaultScenario == .auto)

        // Legacy JSON explicitly specifying `"tech_review"` MUST preserve `.techReview`
        let explicitLegacyJSON = Data(#"{"defaultScenario": "tech_review"}"#.utf8)
        let decodedExplicit = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: explicitLegacyJSON)
        #expect(decodedExplicit.defaultScenario == .techReview)

        // Legacy JSON omitting `defaultScenario` falls back to `.auto`
        let omittedJSON = Data(#"{"asrBaseURL": "http://127.0.0.1:8765"}"#.utf8)
        let decodedOmitted = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: omittedJSON)
        #expect(decodedOmitted.defaultScenario == .auto)
    }

    @Test("classifyLive returns nil on short small-talk and ignores non-finalized or echo-suppressed segments")
    func classifyLiveGatingAndDraftFiltering() {
        let shortGreeting = makeSegments([
            "喂，听得到吗？",
            "能听到，声音挺清楚的。",
            "那咱们等一下其他人吧。"
        ])
        #expect(
            ScenarioAutoClassifier.classifyLive(
                title: "新会议 2026-12-12",
                segments: shortGreeting,
                recordingMode: .dual
            ) == nil
        )

        // Even with strong keywords, non-finalized (`.transcribing` / `.pending`) or echo-suppressed segments do not trigger
        let pendingTech = makeSegments([
            "今天我们来评审一下分布式缓存击穿和熔断降级的架构方案。",
            "压测 QPS 瓶颈主要在数据库分库分表和幂等链路。",
            "需要确认容灾切换的 RTO 和灰度回滚策略。",
            "关于 SingleFlight 和限流选型有什么权衡？",
            "我们还需要补充接口设计和 SLA 告警指标。"
        ], status: .transcribing)
        #expect(
            ScenarioAutoClassifier.classifyLive(
                title: "架构技术评审",
                segments: pendingTech,
                recordingMode: .dual
            ) == nil
        )

        let echoTech = makeSegments([
            "今天我们来评审一下分布式缓存击穿和熔断降级的架构方案。",
            "压测 QPS 瓶颈主要在数据库分库分表和幂等链路。",
            "需要确认容灾切换的 RTO 和灰度回滚策略。",
            "关于 SingleFlight 和限流选型有什么权衡？",
            "我们还需要补充接口设计和 SLA 告警指标。"
        ], status: .done, echoSuppressed: true)
        #expect(
            ScenarioAutoClassifier.classifyLive(
                title: "架构技术评审",
                segments: echoTech,
                recordingMode: .dual
            ) == nil
        )
    }

    @Test("classifyLive detects techReview, interview, oneOnOne, and offline accurately")
    func classifyLiveConcreteScenarios() {
        let techReviewSegments = makeSegments([
            "今天我们主要看一下订单网关的技术方案和接口设计。",
            "目前压测结果在峰值 QPS 下延迟飙升，主要瓶颈在 Redis 缓存击穿。",
            "我们打算引入 SingleFlight 并做好限流、熔断和降级策略。",
            "同时要确认跨机房容灾切换的 RTO、RPO 以及幂等性如何保证。",
            "灰度发布期间一旦触发告警，回滚链路需要控制在 30 秒以内。"
        ])
        let techResult = ScenarioAutoClassifier.classifyLive(
            title: "新会议 2026-12-12",
            segments: techReviewSegments,
            recordingMode: .dual
        )
        #expect(techResult?.scenario == .techReview)
        #expect((techResult?.confidence ?? 0) > 0.5)
        #expect((techResult?.matchedSignals ?? 0) >= 4)

        let productReviewSegments = makeSegments([
            "今天我们来过一下新版会员中心的 PRD 和交互稿，先对齐一期需求范围和 MVP 边界。",
            "这个页面的空态、异常流程和弹窗提示需要在原型里补齐验收标准。",
            "核心指标看付费转化率和次日留存，需要同步加上关键漏斗埋点。",
            "二期再考虑运营配置能力，本期先锁定主要功能点和提测、上线排期。",
            "大家看下 Figma 里的交互流程还有没有遗漏的边缘用户故事。"
        ])
        let productResult = ScenarioAutoClassifier.classifyLive(
            title: "新会议 2026-12-12",
            segments: productReviewSegments,
            recordingMode: .dual
        )
        #expect(productResult?.scenario == .productReview)
        #expect((productResult?.confidence ?? 0) > 0.5)
        #expect((productResult?.matchedSignals ?? 0) >= 4)

        let interviewSegments = makeSegments([
            "你好，先请你做一个简短的自我介绍，顺便聊聊简历里最有挑战的项目。",
            "我在上一家公司负责核心检索服务，下面介绍一下我在项目里负责的部分。",
            "好的，那我们来做一道算法题，请你手写代码并分析时间复杂度和空间复杂度。",
            "顺便问一下你对这个组件底层原理的理解，以及这次看机会的离职原因。",
            "最后进入反问环节，你对我们团队或者岗位有什么想问的吗？"
        ])
        let interviewResult = ScenarioAutoClassifier.classifyLive(
            title: "新会议 2026-12-12",
            segments: interviewSegments,
            recordingMode: .dual
        )
        #expect(interviewResult?.scenario == .interview)
        #expect((interviewResult?.matchedSignals ?? 0) >= 4)

        let oneOnOneSegments = makeSegments([
            "这次 1v1 咱们先同步一下你这周的本周进展和下周计划。",
            "关于 Q4 OKR 的个人目标，你觉得目前有哪些地方需要我支持？",
            "另外也聊聊你近期的绩效反馈，以及接下来的晋升和职业发展规划。",
            "试用期转正评估快到了，你对团队氛围和个人成长有什么个人诉求都可以直接说。",
            "好的，那我们下次一对一 check-in 再重点复盘你的 career growth。"
        ])
        let oneOnOneResult = ScenarioAutoClassifier.classifyLive(
            title: "新会议 2026-12-12",
            segments: oneOnOneSegments,
            recordingMode: .dual
        )
        #expect(oneOnOneResult?.scenario == .oneOnOne)
        #expect((oneOnOneResult?.matchedSignals ?? 0) >= 4)

        let offlineSegments = makeSegments([
            "大家好，感谢邀请，非常高兴今天来到现场和在座各位做这次主题演讲。",
            "今天分享的核心观点是围绕过去两年的实践经验与行业趋势总结出的方法论。",
            "请看下一页幻灯片，这是一个完整的案例研究和可复用的最佳实践。",
            "希望听众朋友能带走三条核心干货，最后我们会留十分钟进入问答环节。",
            "谢谢大家，欢迎来到我们的沙龙分享，下面看下一张 PPT。"
        ])
        let offlineResult = ScenarioAutoClassifier.classifyLive(
            title: "新会议 2026-12-12",
            segments: offlineSegments,
            recordingMode: .micOnly
        )
        #expect(offlineResult?.scenario == .offline)
        #expect((offlineResult?.matchedSignals ?? 0) >= 4)

        // English transcript detection (Tech Review)
        let englishTechSegments = makeSegments([
            "Let's walk through the RFC for the new payment microservice architecture.",
            "Our benchmark shows latency spikes and a clear bottleneck under peak throughput.",
            "We need strict idempotent retries, clean failover, and a fast rollback path.",
            "What is the main trade-off between strong consistency and lower latency here?",
            "Also let's verify the database schema migration before rollout."
        ])
        let englishResult = ScenarioAutoClassifier.classifyLive(
            title: "New Meeting",
            segments: englishTechSegments,
            recordingMode: .dual
        )
        #expect(englishResult?.scenario == .techReview)
    }

    @Test("classifyLive stays nil on neutral transcripts and classifyFinal falls back cleanly or respects strong titles")
    func classifyFinalFallbackAndTitleSignals() {
        let neutralSegments = makeSegments([
            "今天天气不错，大家吃过午饭了吗？",
            "刚吃完，楼下新开的那家店味道还挺好的。",
            "周末打算去附近公园散散步，顺便买杯咖啡。",
            "听起来不错，最近确实需要多出去走走放松一下。",
            "行，那咱们下午再接着聊别的事情吧。"
        ])

        // Neutral transcript with generic title must NOT trigger premature live switch
        #expect(
            ScenarioAutoClassifier.classifyLive(
                title: "新会议 2026-12-12",
                segments: neutralSegments,
                recordingMode: .dual
            ) == nil
        )

        // Neutral transcript stays `.auto` (general meeting) instead of forcing `.oneOnOne` or `.offline`
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "新会议 2026-12-12",
                segments: neutralSegments,
                recordingMode: .micOnly
            ) == .auto
        )
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "新会议 2026-12-12",
                segments: neutralSegments,
                recordingMode: .dual
            ) == .auto
        )

        // Strong explicit title overrides neutral fallback
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "后端社招二面 - 候选人沟通",
                segments: neutralSegments,
                recordingMode: .dual
            ) == .interview
        )
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "支付网关架构 RFC 评审",
                segments: neutralSegments,
                recordingMode: .micOnly
            ) == .techReview
        )
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "会员中心 2.0 需求评审",
                segments: neutralSegments,
                recordingMode: .dual
            ) == .productReview
        )
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "AI 工程化落地技术分享沙龙",
                segments: neutralSegments,
                recordingMode: .dual
            ) == .offline
        )
    }

    @Test("Generic workplace sync words do not misclassify general meetings as oneOnOne")
    func genericWorkplaceWordsDoNotMisclassifyAsOneOnOne() {
        let genericProjectSync = makeSegments([
            "今天周会大家先同步一下各自的排期和交付时间。",
            "这边对齐一下跨团队的阻塞和卡点，看看优先级怎么安排。",
            "相关待办和 Action Item 责任人记得会后跟进一下。",
            "这个里程碑的截止时间比较紧，有资源协调诉求随时说。",
            "行，今天先这样，下周周会再继续同步一下。"
        ])

        #expect(
            ScenarioAutoClassifier.classifyLive(
                title: "新会议 2026-12-14",
                segments: genericProjectSync,
                recordingMode: .dual
            ) == nil
        )
        #expect(
            ScenarioAutoClassifier.classifyFinal(
                title: "新会议 2026-12-14",
                segments: genericProjectSync,
                recordingMode: .dual
            ) == .auto
        )
    }

    @Test("classifyTitleOnly recognizes explicit titles and ignores generic ones")
    func classifyTitleOnlyBehavior() {
        #expect(ScenarioAutoClassifier.classifyTitleOnly(title: "分润制毛利率调整需求评审")?.scenario == .productReview)
        #expect(ScenarioAutoClassifier.classifyTitleOnly(title: "订单网关架构评审")?.scenario == .techReview)
        #expect(ScenarioAutoClassifier.classifyTitleOnly(title: "张三 1v1 沟通")?.scenario == .oneOnOne)
        #expect(ScenarioAutoClassifier.classifyTitleOnly(title: "后端社招二面")?.scenario == .interview)
        #expect(ScenarioAutoClassifier.classifyTitleOnly(title: "新会议 2026-12-14") == nil)
        #expect(ScenarioAutoClassifier.classifyTitleOnly(title: "账户签收逻辑优化") == nil)
    }

    private struct StubScenarioCompleter: ScenarioClassificationCompleting {
        let result: Result<String, Error>
        func completeText(
            messages: [OpenAIChatMessage],
            lane: String,
            modelOverride: String?,
            sessionId: String?,
            maxTokens: Int?,
            temperature: Double?
        ) async throws -> String {
            try result.get()
        }
    }

    @Test("classifyWithLLM parses high-confidence concrete scenarios, preserves auto on low confidence, and returns nil on error")
    func classifyWithLLMBehavior() async {
        let sample = makeSegments([
            "今天我们主要讨论一下分润制毛利率调整的需求范围和前后端联动。",
            "这个页面需要增加一个毛利校验提示，异常时弹窗拦截。",
            "一期先上核心流程，二期再补运营后台配置。"
        ])

        let concrete = await ScenarioAutoClassifier.classifyWithLLM(
            title: "新会议 2026-12-14",
            segments: sample,
            recordingMode: .micOnly,
            sessionId: "sess-1",
            completer: StubScenarioCompleter(
                result: .success("```json\n{\"scenario\":\"product_review\",\"confidence\":0.88,\"reason\":\"讨论需求范围与分期方案\"}\n```")
            )
        )
        #expect(concrete?.scenario == .productReview)
        #expect((concrete?.confidence ?? 0) >= 0.85)

        let lowConfidence = await ScenarioAutoClassifier.classifyWithLLM(
            title: "新会议 2026-12-14",
            segments: sample,
            recordingMode: .dual,
            sessionId: "sess-2",
            completer: StubScenarioCompleter(
                result: .success("{\"scenario\":\"one_on_one\",\"confidence\":0.42,\"reason\":\"信息不足\"}")
            )
        )
        #expect(lowConfidence?.scenario == .auto)

        let failed = await ScenarioAutoClassifier.classifyWithLLM(
            title: "新会议 2026-12-14",
            segments: sample,
            recordingMode: .dual,
            sessionId: "sess-3",
            completer: StubScenarioCompleter(result: .failure(CancellationError()))
        )
        #expect(failed == nil)
    }
}
