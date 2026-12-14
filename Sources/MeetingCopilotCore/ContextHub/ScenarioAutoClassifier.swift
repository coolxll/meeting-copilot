import Foundation

/// Lightweight LLM completion protocol used by `ScenarioAutoClassifier.classifyWithLLM`.
public protocol ScenarioClassificationCompleting: Sendable {
    func completeText(
        messages: [OpenAIChatMessage],
        lane: String,
        modelOverride: String?,
        sessionId: String?,
        maxTokens: Int?,
        temperature: Double?
    ) async throws -> String
}

extension OpenAICompatibleCopilotBackend: ScenarioClassificationCompleting {}

/// Hybrid meeting scenario classifier (local high-precision rules + optional lightweight LLM semantic check).
/// Evaluates finalized transcript segments + meeting title to infer concrete `ScenarioProfile`
/// (`.techReview`, `.productReview`, `.interview`, `.oneOnOne`, `.offline`) when a session starts in `.auto`.
/// Neutral or multi-topic meetings intentionally remain `.auto` (general meeting) instead of forcing a fallback.
public enum ScenarioAutoClassifier {
    public struct ClassificationResult: Equatable, Sendable {
        public let scenario: ScenarioProfile
        public let confidence: Double
        public let matchedSignals: Int
        public let reason: String?

        public init(
            scenario: ScenarioProfile,
            confidence: Double,
            matchedSignals: Int,
            reason: String? = nil
        ) {
            self.scenario = scenario
            self.confidence = confidence
            self.matchedSignals = matchedSignals
            self.reason = reason
        }
    }

    private struct SignalRule: Sendable {
        let phrase: String
        let weight: Double
    }

    private static let concreteScenarios: [ScenarioProfile] = [
        .techReview,
        .productReview,
        .interview,
        .oneOnOne,
        .offline,
    ]

    /// Title boost multiplier applied when the meeting title contains explicit scenario signals.
    private static let titleBoostMultiplier: Double = 2.5

    private static let titleOnlyMinTopScore: Double = 3.5
    private static let titleOnlyMinLeadMargin: Double = 1.5

    private static let liveMinSegments: Int = 5
    private static let liveMinChars: Int = 400
    private static let liveMinTopScore: Double = 5.0
    private static let liveMinLeadMargin: Double = 2.5
    private static let liveMinMatchedSignals: Int = 3

    private static let finalMinTopScore: Double = 3.5
    private static let finalMinLeadMargin: Double = 1.5
    private static let finalMinMatchedSignals: Int = 2

    public static let llmMinConfidence: Double = 0.65
    public static let llmMaxTranscriptChars: Int = 1_800

    private static let titleSignals: [ScenarioProfile: [SignalRule]] = [
        .techReview: [
            SignalRule(phrase: "技术评审", weight: 1.8),
            SignalRule(phrase: "架构评审", weight: 1.8),
            SignalRule(phrase: "方案评审", weight: 1.8),
            SignalRule(phrase: "设计评审", weight: 1.8),
            SignalRule(phrase: "评审", weight: 1.5),
            SignalRule(phrase: "架构", weight: 1.3),
            SignalRule(phrase: "技术方案", weight: 1.5),
            SignalRule(phrase: "设计方案", weight: 1.5),
            SignalRule(phrase: "压测", weight: 1.3),
            SignalRule(phrase: "容灾", weight: 1.3),
            SignalRule(phrase: "复盘", weight: 1.2),
            SignalRule(phrase: "tech review", weight: 1.8),
            SignalRule(phrase: "design review", weight: 1.8),
            SignalRule(phrase: "code review", weight: 1.6),
            SignalRule(phrase: "architecture", weight: 1.4),
            SignalRule(phrase: "design doc", weight: 1.5),
            SignalRule(phrase: "postmortem", weight: 1.5),
            SignalRule(phrase: "rfc", weight: 1.5),
            SignalRule(phrase: "review", weight: 1.2),
        ],
        .productReview: [
            SignalRule(phrase: "需求评审", weight: 2.4),
            SignalRule(phrase: "prd评审", weight: 2.4),
            SignalRule(phrase: "prd 评审", weight: 2.4),
            SignalRule(phrase: "产品评审", weight: 2.2),
            SignalRule(phrase: "原型评审", weight: 2.2),
            SignalRule(phrase: "交互评审", weight: 2.1),
            SignalRule(phrase: "需求宣讲", weight: 2.0),
            SignalRule(phrase: "需求对齐", weight: 1.9),
            SignalRule(phrase: "需求澄清", weight: 1.9),
            SignalRule(phrase: "产品方案", weight: 1.7),
            SignalRule(phrase: "需求文档", weight: 1.7),
            SignalRule(phrase: "prd", weight: 1.6),
            SignalRule(phrase: "prd review", weight: 2.4),
            SignalRule(phrase: "product review", weight: 2.2),
            SignalRule(phrase: "requirement review", weight: 2.4),
            SignalRule(phrase: "requirements review", weight: 2.4),
            SignalRule(phrase: "spec review", weight: 2.0),
            SignalRule(phrase: "ux review", weight: 1.9),
        ],
        .interview: [
            SignalRule(phrase: "技术面试", weight: 1.8),
            SignalRule(phrase: "面试", weight: 1.6),
            SignalRule(phrase: "一面", weight: 1.5),
            SignalRule(phrase: "二面", weight: 1.5),
            SignalRule(phrase: "三面", weight: 1.5),
            SignalRule(phrase: "终面", weight: 1.5),
            SignalRule(phrase: "社招", weight: 1.4),
            SignalRule(phrase: "校招", weight: 1.4),
            SignalRule(phrase: "候选人", weight: 1.5),
            SignalRule(phrase: "mock interview", weight: 1.8),
            SignalRule(phrase: "interview", weight: 1.6),
            SignalRule(phrase: "candidate", weight: 1.4),
            SignalRule(phrase: "hiring", weight: 1.3),
        ],
        .oneOnOne: [
            SignalRule(phrase: "1v1", weight: 2.0),
            SignalRule(phrase: "1on1", weight: 2.0),
            SignalRule(phrase: "1-on-1", weight: 2.0),
            SignalRule(phrase: "1对1", weight: 2.0),
            SignalRule(phrase: "一对一", weight: 2.0),
            SignalRule(phrase: "绩效沟通", weight: 1.8),
            SignalRule(phrase: "绩效面谈", weight: 1.8),
            SignalRule(phrase: "试用期沟通", weight: 1.7),
            SignalRule(phrase: "转正沟通", weight: 1.7),
            SignalRule(phrase: "周会", weight: 1.5),
            SignalRule(phrase: "例会", weight: 1.4),
            SignalRule(phrase: "站会", weight: 1.4),
            SignalRule(phrase: "进度同步", weight: 1.5),
            SignalRule(phrase: "weekly", weight: 1.4),
            SignalRule(phrase: "standup", weight: 1.5),
            SignalRule(phrase: "check-in", weight: 1.6),
            SignalRule(phrase: "one on one", weight: 2.0),
        ],
        .offline: [
            SignalRule(phrase: "技术分享", weight: 1.8),
            SignalRule(phrase: "分享", weight: 1.5),
            SignalRule(phrase: "演讲", weight: 1.6),
            SignalRule(phrase: "沙龙", weight: 1.6),
            SignalRule(phrase: "讲座", weight: 1.6),
            SignalRule(phrase: "峰会", weight: 1.5),
            SignalRule(phrase: "大会", weight: 1.4),
            SignalRule(phrase: "培训", weight: 1.4),
            SignalRule(phrase: "播客", weight: 1.5),
            SignalRule(phrase: "tech talk", weight: 1.8),
            SignalRule(phrase: "keynote", weight: 1.6),
            SignalRule(phrase: "workshop", weight: 1.5),
            SignalRule(phrase: "seminar", weight: 1.5),
            SignalRule(phrase: "meetup", weight: 1.5),
            SignalRule(phrase: "summit", weight: 1.4),
            SignalRule(phrase: "talk", weight: 1.3),
        ],
    ]

    private static let transcriptSignals: [ScenarioProfile: [SignalRule]] = [
        .productReview: [
            SignalRule(phrase: "需求评审", weight: 1.6),
            SignalRule(phrase: "产品需求", weight: 1.5),
            SignalRule(phrase: "prd", weight: 1.5),
            SignalRule(phrase: "原型", weight: 1.3),
            SignalRule(phrase: "交互稿", weight: 1.4),
            SignalRule(phrase: "交互流程", weight: 1.3),
            SignalRule(phrase: "用户故事", weight: 1.3),
            SignalRule(phrase: "user story", weight: 1.3),
            SignalRule(phrase: "验收标准", weight: 1.5),
            SignalRule(phrase: "acceptance criteria", weight: 1.5),
            SignalRule(phrase: "需求范围", weight: 1.4),
            SignalRule(phrase: "non-goal", weight: 1.4),
            SignalRule(phrase: "一期", weight: 1.1),
            SignalRule(phrase: "二期", weight: 1.1),
            SignalRule(phrase: "mvp", weight: 1.2),
            SignalRule(phrase: "埋点", weight: 1.3),
            SignalRule(phrase: "转化率", weight: 1.2),
            SignalRule(phrase: "留存", weight: 1.1),
            SignalRule(phrase: "漏斗", weight: 1.2),
            SignalRule(phrase: "核心指标", weight: 1.2),
            SignalRule(phrase: "异常流程", weight: 1.3),
            SignalRule(phrase: "空态", weight: 1.3),
            SignalRule(phrase: "弹窗", weight: 1.1),
            SignalRule(phrase: "运营配置", weight: 1.2),
            SignalRule(phrase: "功能点", weight: 1.2),
            SignalRule(phrase: "提测", weight: 1.1),
            SignalRule(phrase: "上线排期", weight: 1.2),
            SignalRule(phrase: "figma", weight: 1.2),
            SignalRule(phrase: "wireframe", weight: 1.3),
            SignalRule(phrase: "product spec", weight: 1.4),
        ],
        .techReview: [
            SignalRule(phrase: "技术方案", weight: 1.4),
            SignalRule(phrase: "架构", weight: 1.2),
            SignalRule(phrase: "方案权衡", weight: 1.5),
            SignalRule(phrase: "边界条件", weight: 1.2),
            SignalRule(phrase: "吞吐", weight: 1.1),
            SignalRule(phrase: "延迟", weight: 1.0),
            SignalRule(phrase: "压测", weight: 1.3),
            SignalRule(phrase: "容灾", weight: 1.4),
            SignalRule(phrase: "降级", weight: 1.2),
            SignalRule(phrase: "熔断", weight: 1.3),
            SignalRule(phrase: "限流", weight: 1.2),
            SignalRule(phrase: "幂等", weight: 1.3),
            SignalRule(phrase: "一致性", weight: 1.2),
            SignalRule(phrase: "分布式", weight: 1.1),
            SignalRule(phrase: "缓存击穿", weight: 1.4),
            SignalRule(phrase: "缓存", weight: 0.9),
            SignalRule(phrase: "分库分表", weight: 1.4),
            SignalRule(phrase: "数据库", weight: 0.9),
            SignalRule(phrase: "索引", weight: 0.9),
            SignalRule(phrase: "接口设计", weight: 1.3),
            SignalRule(phrase: "灰度", weight: 1.2),
            SignalRule(phrase: "回滚", weight: 1.2),
            SignalRule(phrase: "链路", weight: 1.0),
            SignalRule(phrase: "高并发", weight: 1.2),
            SignalRule(phrase: "瓶颈", weight: 1.1),
            SignalRule(phrase: "选型", weight: 1.2),
            SignalRule(phrase: "评审", weight: 1.3),
            SignalRule(phrase: "告警", weight: 1.0),
            SignalRule(phrase: "qps", weight: 1.2),
            SignalRule(phrase: "tps", weight: 1.1),
            SignalRule(phrase: "rto", weight: 1.4),
            SignalRule(phrase: "rpo", weight: 1.4),
            SignalRule(phrase: "sla", weight: 1.2),
            SignalRule(phrase: "rfc", weight: 1.4),
            SignalRule(phrase: "schema", weight: 1.1),
            SignalRule(phrase: "latency", weight: 1.2),
            SignalRule(phrase: "throughput", weight: 1.2),
            SignalRule(phrase: "failover", weight: 1.4),
            SignalRule(phrase: "rollback", weight: 1.3),
            SignalRule(phrase: "idempotent", weight: 1.4),
            SignalRule(phrase: "architecture", weight: 1.3),
            SignalRule(phrase: "microservice", weight: 1.2),
            SignalRule(phrase: "benchmark", weight: 1.2),
            SignalRule(phrase: "bottleneck", weight: 1.2),
            SignalRule(phrase: "trade-off", weight: 1.3),
            SignalRule(phrase: "tradeoff", weight: 1.3),
            SignalRule(phrase: "singleflight", weight: 1.4),
            SignalRule(phrase: "kafka", weight: 1.0),
            SignalRule(phrase: "redis", weight: 1.0),
            SignalRule(phrase: "kubernetes", weight: 1.1),
        ],
        .interview: [
            SignalRule(phrase: "面试", weight: 1.5),
            SignalRule(phrase: "自我介绍", weight: 1.6),
            SignalRule(phrase: "候选人", weight: 1.6),
            SignalRule(phrase: "面试官", weight: 1.6),
            SignalRule(phrase: "简历", weight: 1.5),
            SignalRule(phrase: "离职原因", weight: 1.6),
            SignalRule(phrase: "职业规划", weight: 1.4),
            SignalRule(phrase: "期望薪资", weight: 1.5),
            SignalRule(phrase: "反问环节", weight: 1.6),
            SignalRule(phrase: "有什么想问", weight: 1.4),
            SignalRule(phrase: "算法题", weight: 1.6),
            SignalRule(phrase: "手写代码", weight: 1.5),
            SignalRule(phrase: "时间复杂度", weight: 1.5),
            SignalRule(phrase: "空间复杂度", weight: 1.5),
            SignalRule(phrase: "底层原理", weight: 1.3),
            SignalRule(phrase: "你在这个项目", weight: 1.4),
            SignalRule(phrase: "你负责的部分", weight: 1.4),
            SignalRule(phrase: "最有挑战", weight: 1.3),
            SignalRule(phrase: "实习经历", weight: 1.5),
            SignalRule(phrase: "工作经历", weight: 1.4),
            SignalRule(phrase: "聊聊你的项目", weight: 1.4),
            SignalRule(phrase: "介绍一下项目", weight: 1.3),
            SignalRule(phrase: "为什么看机会", weight: 1.5),
            SignalRule(phrase: "interview", weight: 1.5),
            SignalRule(phrase: "candidate", weight: 1.5),
            SignalRule(phrase: "resume", weight: 1.5),
            SignalRule(phrase: "tell me about yourself", weight: 1.7),
            SignalRule(phrase: "time complexity", weight: 1.5),
            SignalRule(phrase: "space complexity", weight: 1.5),
            SignalRule(phrase: "leetcode", weight: 1.5),
            SignalRule(phrase: "coding question", weight: 1.5),
            SignalRule(phrase: "system design question", weight: 1.5),
            SignalRule(phrase: "any questions for me", weight: 1.6),
            SignalRule(phrase: "walk me through your", weight: 1.3),
            SignalRule(phrase: "strengths and weaknesses", weight: 1.5),
        ],
        .oneOnOne: [
            // Keep only high-specificity 1v1 / performance / career / personal check-in signals.
            // Generic workplace words (同步一下/对齐一下/排期/交付/待办/跟进/优先级/阻塞/周会)
            // appear in almost every tech/product discussion and must NOT pull meetings into 1v1.
            SignalRule(phrase: "1v1", weight: 1.8),
            SignalRule(phrase: "1on1", weight: 1.8),
            SignalRule(phrase: "1-on-1", weight: 1.8),
            SignalRule(phrase: "1对1", weight: 1.8),
            SignalRule(phrase: "一对一", weight: 1.6),
            SignalRule(phrase: "绩效", weight: 1.6),
            SignalRule(phrase: "绩效沟通", weight: 1.8),
            SignalRule(phrase: "绩效反馈", weight: 1.7),
            SignalRule(phrase: "晋升", weight: 1.6),
            SignalRule(phrase: "职业成长", weight: 1.6),
            SignalRule(phrase: "职业发展", weight: 1.6),
            SignalRule(phrase: "个人成长", weight: 1.6),
            SignalRule(phrase: "个人诉求", weight: 1.5),
            SignalRule(phrase: "个人目标", weight: 1.5),
            SignalRule(phrase: "试用期", weight: 1.5),
            SignalRule(phrase: "转正", weight: 1.4),
            SignalRule(phrase: "下周计划", weight: 1.5),
            SignalRule(phrase: "本周进展", weight: 1.5),
            SignalRule(phrase: "okr", weight: 1.4),
            SignalRule(phrase: "kpi", weight: 1.3),
            SignalRule(phrase: "career growth", weight: 1.7),
            SignalRule(phrase: "performance review", weight: 1.7),
            SignalRule(phrase: "one on one", weight: 1.8),
            SignalRule(phrase: "check-in", weight: 1.4),
        ],
        .offline: [
            SignalRule(phrase: "大家好", weight: 1.3),
            SignalRule(phrase: "感谢邀请", weight: 1.5),
            SignalRule(phrase: "今天分享", weight: 1.6),
            SignalRule(phrase: "和大家分享", weight: 1.5),
            SignalRule(phrase: "分享主题", weight: 1.6),
            SignalRule(phrase: "演讲", weight: 1.5),
            SignalRule(phrase: "下一页", weight: 1.3),
            SignalRule(phrase: "下一张", weight: 1.2),
            SignalRule(phrase: "幻灯片", weight: 1.4),
            SignalRule(phrase: "ppt", weight: 1.2),
            SignalRule(phrase: "案例研究", weight: 1.4),
            SignalRule(phrase: "行业趋势", weight: 1.4),
            SignalRule(phrase: "干货", weight: 1.3),
            SignalRule(phrase: "实践经验", weight: 1.3),
            SignalRule(phrase: "最佳实践", weight: 1.3),
            SignalRule(phrase: "方法论", weight: 1.3),
            SignalRule(phrase: "听众", weight: 1.5),
            SignalRule(phrase: "观众", weight: 1.4),
            SignalRule(phrase: "在座各位", weight: 1.5),
            SignalRule(phrase: "现场", weight: 1.1),
            SignalRule(phrase: "问答环节", weight: 1.4),
            SignalRule(phrase: "沙龙", weight: 1.5),
            SignalRule(phrase: "峰会", weight: 1.4),
            SignalRule(phrase: "谢谢大家", weight: 1.3),
            SignalRule(phrase: "欢迎来到", weight: 1.4),
            SignalRule(phrase: "核心观点", weight: 1.3),
            SignalRule(phrase: "keynote", weight: 1.6),
            SignalRule(phrase: "next slide", weight: 1.6),
            SignalRule(phrase: "slides", weight: 1.3),
            SignalRule(phrase: "audience", weight: 1.5),
            SignalRule(phrase: "thank you for having me", weight: 1.7),
            SignalRule(phrase: "today i want to share", weight: 1.7),
            SignalRule(phrase: "case study", weight: 1.4),
            SignalRule(phrase: "takeaway", weight: 1.4),
            SignalRule(phrase: "takeaways", weight: 1.4),
            SignalRule(phrase: "best practices", weight: 1.3),
            SignalRule(phrase: "methodology", weight: 1.3),
            SignalRule(phrase: "q&a session", weight: 1.5),
        ],
    ]

    /// Evaluates explicit scenario keywords in the meeting title alone (zero-latency).
    /// Useful when the user edits the session title mid-meeting or starts with an explicit title.
    public static func classifyTitleOnly(title: String) -> ClassificationResult? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ranked = scoreScenarios(title: trimmed, transcript: "")
        guard let top = ranked.first else { return nil }
        let secondScore = ranked.dropFirst().first?.score ?? 0
        guard top.score >= titleOnlyMinTopScore,
              (top.score - secondScore) >= titleOnlyMinLeadMargin,
              top.matchedSignals >= 1 else {
            return nil
        }
        let totalScore = ranked.reduce(0.0) { $0 + $1.score }
        let confidence = computeConfidence(topScore: top.score, secondScore: secondScore, totalScore: totalScore)
        return ClassificationResult(
            scenario: top.scenario,
            confidence: confidence,
            matchedSignals: top.matchedSignals,
            reason: "title"
        )
    }

    /// Evaluates finalized segments during live recording using local rules.
    /// Returns `nil` until enough speech has accumulated (>= 5 finalized segments OR >= 400 chars)
    /// and one concrete scenario clearly leads (`topScore >= 5.0`, `margin >= 2.5`, and enough distinct signals).
    public static func classifyLive(
        title: String,
        segments: [TranscriptSegment],
        recordingMode: RecordingMode
    ) -> ClassificationResult? {
        let finalized = segments.filter(\.isVisibleInTranscript)
        let combinedTranscript = finalized
            .map { $0.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        guard finalized.count >= liveMinSegments || combinedTranscript.count >= liveMinChars else {
            return nil
        }

        let ranked = scoreScenarios(title: title, transcript: combinedTranscript)
        guard let top = ranked.first else { return nil }
        let secondScore = ranked.dropFirst().first?.score ?? 0
        let hasStrongTitleSignal = classifyTitleOnly(title: title)?.scenario == top.scenario
        let requiredSignals = hasStrongTitleSignal ? 1 : liveMinMatchedSignals

        guard top.score >= liveMinTopScore,
              (top.score - secondScore) >= liveMinLeadMargin,
              top.matchedSignals >= requiredSignals else {
            return nil
        }

        let totalScore = ranked.reduce(0.0) { $0 + $1.score }
        let confidence = computeConfidence(topScore: top.score, secondScore: secondScore, totalScore: totalScore)
        return ClassificationResult(
            scenario: top.scenario,
            confidence: confidence,
            matchedSignals: top.matchedSignals
        )
    }

    /// Final post-meeting classification for sessions still in `.auto` when stopping.
    /// Returns a concrete scenario only when clear signals exist; otherwise keeps `.auto` (general meeting)
    /// instead of misclassifying neutral meetings into `.oneOnOne` or `.offline`.
    public static func classifyFinal(
        title: String,
        segments: [TranscriptSegment],
        recordingMode: RecordingMode
    ) -> ScenarioProfile {
        let finalized = segments.filter(\.isVisibleInTranscript)
        let combinedTranscript = finalized
            .map { $0.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        let ranked = scoreScenarios(title: title, transcript: combinedTranscript)
        if let top = ranked.first {
            let secondScore = ranked.dropFirst().first?.score ?? 0
            let hasStrongTitleSignal = classifyTitleOnly(title: title)?.scenario == top.scenario
            let requiredSignals = hasStrongTitleSignal ? 1 : finalMinMatchedSignals
            if top.score >= finalMinTopScore
                && (top.score - secondScore) >= finalMinLeadMargin
                && top.matchedSignals >= requiredSignals {
                return top.scenario
            }
        }

        return .auto
    }

    // MARK: - Lightweight LLM Semantic Classifier

    private struct LLMClassificationResponse: Decodable {
        let scenario: String
        let confidence: Double?
        let reason: String?
    }

    public static let llmSystemPrompt: String = """
    你是会议场景分类器。请根据会议标题、说话人信息和逐字稿摘录，判断这场会议最符合以下哪一种场景：
    - tech_review：技术方案评审、架构设计、接口/数据库/性能优化、容量压测或线上故障复盘
    - product_review：产品需求评审、PRD/原型/交互讨论、验收标准、需求范围或埋点指标对齐
    - interview：招聘面试（自我介绍、简历项目深挖、算法/系统设计提问、反问环节）
    - one_on_one：明确的一对一沟通（1v1、个人绩效反馈、职业发展/晋升/个人诉求或双人定期 check-in）；注意：多人周会、普通项目进度同步、需求或技术讨论不要判为 one_on_one
    - offline：单人主讲的技术分享、演讲、培训、沙龙、峰会或播客
    - auto：通用日常讨论、跨主题综合会、或当前信息不足以明确归类

    规则：
    1. 宁缺毋滥：如果没有把握，请返回 "auto"。
    2. 仅输出严格合法的单行 JSON，不要任何解释或多余字符：
    {"scenario":"tech_review|product_review|interview|one_on_one|offline|auto","confidence":0.0,"reason":"不超过20字"}
    """

    /// Runs a single low-token LLM classification request.
    /// Returns:
    /// - `ClassificationResult(scenario: concrete, ...)` when LLM predicts a concrete scenario with `confidence >= llmMinConfidence`
    /// - `ClassificationResult(scenario: .auto, ...)` when LLM succeeds but deems the meeting general / low-confidence
    /// - `nil` when the LLM request fails or returns unparseable output (allowing caller to fall back to local rules)
    public static func classifyWithLLM(
        title: String,
        segments: [TranscriptSegment],
        recordingMode: RecordingMode,
        sessionId: String?,
        modelOverride: String? = nil,
        calendarAttendeeCount: Int? = nil,
        completer: any ScenarioClassificationCompleting
    ) async -> ClassificationResult? {
        let finalized = segments.filter(\.isVisibleInTranscript)
        let excerpt = buildRepresentativeExcerpt(from: finalized, maxChars: llmMaxTranscriptChars)
        guard !excerpt.isEmpty else { return nil }

        let speakerLabels = extractDistinctSpeakerLabels(from: finalized)
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let attendeeHintLine: String
        if let count = calendarAttendeeCount, count > 0 {
            attendeeHintLine = "\n日程邀请人数（弱参考，实际发言人数可能不同，请以逐字稿内容为主）：\(count) 人"
        } else {
            attendeeHintLine = ""
        }
        let userContent = """
        会议标题：\(cleanedTitle.isEmpty ? "（未命名）" : cleanedTitle)
        录音模式：\(recordingMode.displayName)
        识别到的说话人（\(speakerLabels.count)）：\(speakerLabels.isEmpty ? "未知" : speakerLabels.joined(separator: "、"))\(attendeeHintLine)
        逐字稿摘录：
        \(excerpt)
        """

        let messages = [
            OpenAIChatMessage(role: "system", content: llmSystemPrompt),
            OpenAIChatMessage(role: "user", content: userContent),
        ]

        do {
            let raw = try await completer.completeText(
                messages: messages,
                lane: "scenario_classify",
                modelOverride: modelOverride,
                sessionId: sessionId,
                maxTokens: 120,
                temperature: 0.1
            )
            return parseLLMResponse(raw)
        } catch {
            return nil
        }
    }

    static func parseLLMResponse(_ raw: String) -> ClassificationResult? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let jsonSlice: String
        if let start = trimmed.firstIndex(of: "{"),
           let end = trimmed.lastIndex(of: "}"),
           start <= end {
            jsonSlice = String(trimmed[start...end])
        } else {
            return nil
        }

        guard let data = jsonSlice.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(LLMClassificationResponse.self, from: data) else {
            return nil
        }

        let normalizedKey = decoded.scenario
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let parsedScenario = ScenarioProfile(rawValue: normalizedKey) else {
            return nil
        }

        let confidence = min(1.0, max(0.0, decoded.confidence ?? 0.0))
        let reason = decoded.reason?.trimmingCharacters(in: .whitespacesAndNewlines)

        if parsedScenario == .auto || confidence < llmMinConfidence {
            return ClassificationResult(
                scenario: .auto,
                confidence: confidence,
                matchedSignals: 0,
                reason: reason
            )
        }

        return ClassificationResult(
            scenario: parsedScenario,
            confidence: confidence,
            matchedSignals: 1,
            reason: reason
        )
    }

    private static func extractDistinctSpeakerLabels(from segments: [TranscriptSegment]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for seg in segments {
            let label = (seg.speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? seg.speaker.displayName
            if seen.insert(label).inserted {
                ordered.append(label)
                if ordered.count >= 8 { break }
            }
        }
        return ordered
    }

    private static func buildRepresentativeExcerpt(from segments: [TranscriptSegment], maxChars: Int) -> String {
        let formatted: [String] = segments.compactMap { seg -> String? in
            let text = seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let speaker = (seg.speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? seg.speaker.displayName
            return "[\(speaker)] \(text)"
        }
        guard !formatted.isEmpty else { return "" }

        let total = formatted.reduce(0) { $0 + $1.count + 1 }
        if total <= maxChars {
            return formatted.joined(separator: "\n")
        }

        // Sample first ~55% budget from opening + ~45% from middle/recent discussion so small-talk openers don't dominate.
        let headBudget = max(100, Int(Double(maxChars) * 0.55))
        let tailBudget = max(80, maxChars - headBudget - 5)

        var headLines: [String] = []
        var headChars = 0
        var headEndIndex = 0
        for (idx, line) in formatted.enumerated() {
            let clipped = line.count > headBudget ? String(line.prefix(headBudget)) : line
            if headChars + clipped.count + 1 > headBudget, !headLines.isEmpty {
                break
            }
            headLines.append(clipped)
            headChars += clipped.count + 1
            headEndIndex = idx + 1
        }

        var tailLines: [String] = []
        var tailChars = 0
        if headEndIndex < formatted.count {
            for line in formatted[headEndIndex...].reversed() {
                let clipped = line.count > tailBudget ? String(line.prefix(tailBudget)) : line
                if tailChars + clipped.count + 1 > tailBudget, !tailLines.isEmpty {
                    break
                }
                tailLines.append(clipped)
                tailChars += clipped.count + 1
            }
            tailLines.reverse()
        }

        if tailLines.isEmpty {
            return headLines.joined(separator: "\n")
        }
        return headLines.joined(separator: "\n") + "\n...\n" + tailLines.joined(separator: "\n")
    }

    // MARK: - Scoring Engine

    private struct RankedScore {
        let scenario: ScenarioProfile
        let score: Double
        let matchedSignals: Int
    }

    private static func scoreScenarios(title: String, transcript: String) -> [RankedScore] {
        let lowerTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerTranscript = transcript.lowercased()

        var results: [RankedScore] = []
        results.reserveCapacity(concreteScenarios.count)

        for scenario in concreteScenarios {
            var score = 0.0
            var matched = 0

            if !lowerTitle.isEmpty, let rules = titleSignals[scenario] {
                for rule in rules {
                    if containsSignal(rule.phrase, in: lowerTitle) {
                        score += rule.weight * titleBoostMultiplier
                        matched += 1
                    }
                }
            }

            if !lowerTranscript.isEmpty, let rules = transcriptSignals[scenario] {
                for rule in rules {
                    let count = countOccurrences(of: rule.phrase, in: lowerTranscript, cap: 3)
                    if count > 0 {
                        // First occurrence contributes full weight; up to 2 repeats add diminishing 35% bonus.
                        score += rule.weight * (1.0 + Double(count - 1) * 0.35)
                        matched += 1
                    }
                }
            }

            results.append(RankedScore(scenario: scenario, score: score, matchedSignals: matched))
        }

        results.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.matchedSignals != rhs.matchedSignals {
                return lhs.matchedSignals > rhs.matchedSignals
            }
            return lhs.scenario.rawValue < rhs.scenario.rawValue
        }
        return results
    }

    private static func computeConfidence(topScore: Double, secondScore: Double, totalScore: Double) -> Double {
        let share = totalScore > 0 ? (topScore / totalScore) : 0
        let marginFactor = min(1.0, max(0.0, (topScore - secondScore) / 6.0))
        let raw = share * 0.7 + marginFactor * 0.3
        return min(0.99, max(0.0, raw))
    }

    private static func containsSignal(_ phrase: String, in haystack: String) -> Bool {
        countOccurrences(of: phrase, in: haystack, cap: 1) > 0
    }

    /// Counts occurrences of `phrase` in `haystack` up to `cap`.
    /// For short ASCII words/acronyms (e.g. `rfc`, `sync`, `talk`, `okr`, `kpi`, `ppt`, `qps`),
    /// requires ASCII alphanumeric word boundaries so substrings inside unrelated English words never false-trigger.
    private static func countOccurrences(of phrase: String, in haystack: String, cap: Int) -> Int {
        guard !phrase.isEmpty, !haystack.isEmpty, cap > 0 else { return 0 }
        let needsASCIIBoundaries = phrase.unicodeScalars.allSatisfy(\.isASCII)

        var count = 0
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: phrase, range: searchStart..<haystack.endIndex) {
            let boundaryOK: Bool
            if needsASCIIBoundaries {
                let leftOK: Bool = {
                    guard range.lowerBound > haystack.startIndex else { return true }
                    let prev = haystack[haystack.index(before: range.lowerBound)]
                    return !isASCIIAlphaNumeric(prev)
                }()
                let rightOK: Bool = {
                    guard range.upperBound < haystack.endIndex else { return true }
                    let next = haystack[range.upperBound]
                    return !isASCIIAlphaNumeric(next)
                }()
                boundaryOK = leftOK && rightOK
            } else {
                boundaryOK = true
            }

            if boundaryOK {
                count += 1
                if count >= cap {
                    return count
                }
            }
            searchStart = range.upperBound
        }
        return count
    }

    private static func isASCIIAlphaNumeric(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        return (scalar >= "a" && scalar <= "z")
            || (scalar >= "A" && scalar <= "Z")
            || (scalar >= "0" && scalar <= "9")
    }
}
