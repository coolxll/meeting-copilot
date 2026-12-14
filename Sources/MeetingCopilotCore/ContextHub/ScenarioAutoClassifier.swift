import Foundation

/// Deterministic, zero-latency, zero-token meeting scenario classifier.
/// Evaluates finalized transcript segments + meeting title to infer concrete `ScenarioProfile`
/// (`.techReview`, `.interview`, `.oneOnOne`, `.offline`) when a session starts in `.auto`.
public enum ScenarioAutoClassifier {
    public struct ClassificationResult: Equatable, Sendable {
        public let scenario: ScenarioProfile
        public let confidence: Double
        public let matchedSignals: Int

        public init(scenario: ScenarioProfile, confidence: Double, matchedSignals: Int) {
            self.scenario = scenario
            self.confidence = confidence
            self.matchedSignals = matchedSignals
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

    private static let liveMinSegments: Int = 5
    private static let liveMinChars: Int = 160
    private static let liveMinTopScore: Double = 4.0
    private static let liveMinLeadMargin: Double = 2.0
    private static let finalMinTopScore: Double = 2.0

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
            SignalRule(phrase: "1v1", weight: 1.7),
            SignalRule(phrase: "1on1", weight: 1.7),
            SignalRule(phrase: "1-on-1", weight: 1.7),
            SignalRule(phrase: "1对1", weight: 1.7),
            SignalRule(phrase: "一对一", weight: 1.7),
            SignalRule(phrase: "周会", weight: 1.5),
            SignalRule(phrase: "例会", weight: 1.4),
            SignalRule(phrase: "站会", weight: 1.4),
            SignalRule(phrase: "同步", weight: 1.4),
            SignalRule(phrase: "对齐", weight: 1.4),
            SignalRule(phrase: "进度同步", weight: 1.6),
            SignalRule(phrase: "绩效沟通", weight: 1.6),
            SignalRule(phrase: "weekly", weight: 1.4),
            SignalRule(phrase: "standup", weight: 1.5),
            SignalRule(phrase: "check-in", weight: 1.5),
            SignalRule(phrase: "sync", weight: 1.3),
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
            SignalRule(phrase: "1v1", weight: 1.5),
            SignalRule(phrase: "1on1", weight: 1.5),
            SignalRule(phrase: "周会", weight: 1.4),
            SignalRule(phrase: "同步一下", weight: 1.3),
            SignalRule(phrase: "对齐一下", weight: 1.3),
            SignalRule(phrase: "排期", weight: 1.3),
            SignalRule(phrase: "里程碑", weight: 1.2),
            SignalRule(phrase: "截止时间", weight: 1.2),
            SignalRule(phrase: "交付", weight: 1.1),
            SignalRule(phrase: "阻塞", weight: 1.2),
            SignalRule(phrase: "卡点", weight: 1.3),
            SignalRule(phrase: "资源协调", weight: 1.4),
            SignalRule(phrase: "优先级", weight: 1.2),
            SignalRule(phrase: "绩效", weight: 1.4),
            SignalRule(phrase: "晋升", weight: 1.4),
            SignalRule(phrase: "诉求", weight: 1.2),
            SignalRule(phrase: "负责人", weight: 1.1),
            SignalRule(phrase: "跟进", weight: 1.0),
            SignalRule(phrase: "待办", weight: 1.2),
            SignalRule(phrase: "下周计划", weight: 1.4),
            SignalRule(phrase: "本周进展", weight: 1.4),
            SignalRule(phrase: "跨团队", weight: 1.2),
            SignalRule(phrase: "协调一下", weight: 1.2),
            SignalRule(phrase: "okr", weight: 1.4),
            SignalRule(phrase: "kpi", weight: 1.3),
            SignalRule(phrase: "action item", weight: 1.5),
            SignalRule(phrase: "blocker", weight: 1.3),
            SignalRule(phrase: "timeline", weight: 1.2),
            SignalRule(phrase: "deadline", weight: 1.3),
            SignalRule(phrase: "milestone", weight: 1.2),
            SignalRule(phrase: "roadmap", weight: 1.2),
            SignalRule(phrase: "follow up", weight: 1.2),
            SignalRule(phrase: "priority", weight: 1.1),
            SignalRule(phrase: "alignment", weight: 1.3),
            SignalRule(phrase: "sync up", weight: 1.4),
            SignalRule(phrase: "career growth", weight: 1.5),
            SignalRule(phrase: "feedback", weight: 1.1),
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

    /// Evaluates finalized segments during live recording.
    /// Returns `nil` until enough speech has accumulated (>= 5 finalized segments OR >= 160 chars)
    /// and one concrete scenario clearly leads (`topScore >= 4.0` and `topScore - secondScore >= 2.0`).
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

        guard top.score >= liveMinTopScore, (top.score - secondScore) >= liveMinLeadMargin else {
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
    /// Uses a lower threshold (`topScore >= 2.0` and `topScore > secondScore`) and falls back cleanly
    /// by `recordingMode` (`.micOnly -> .offline`, `.dual -> .oneOnOne`) when transcript & title are neutral.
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
            if top.score >= finalMinTopScore && top.score > secondScore {
                return top.scenario
            }
        }

        switch recordingMode {
        case .micOnly:
            return .offline
        case .dual:
            return .oneOnOne
        }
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
