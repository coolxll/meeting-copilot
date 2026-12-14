import Foundation

// MARK: - Unified Sidebar Card Draft & Parser

public struct InsightCardDraft: Codable, Sendable, Equatable {
    public let kind: InsightCard.Kind
    public let term: String?
    public let title: String
    public let body: String
    public let anchorSequences: [Int]
    public let priority: InsightCard.Priority?

    public init(
        kind: InsightCard.Kind,
        term: String? = nil,
        title: String,
        body: String,
        anchorSequences: [Int] = [],
        priority: InsightCard.Priority? = nil
    ) {
        self.kind = kind
        self.term = term
        self.title = title
        self.body = body
        self.anchorSequences = anchorSequences
        self.priority = priority
    }
}

public enum SidebarEngineStatus: Sendable, Equatable {
    case idle
    case running
    case pausedByUser
    case pausedByEgressDisabled
    case coolingDown(until: Date, consecutiveErrors: Int, lastError: String)
}

public enum SidebarInsightParser {
    private struct CardsEnvelope: Decodable {
        struct RawCard: Decodable {
            let kind: String?
            let term: String?
            let title: String?
            let body: String?
            let anchorSequences: [Int]?
            let priority: String?
        }
        let cards: [RawCard]?
    }

    public static func buildFastLanePrompt(
        session: LoadedSession,
        newSegments: [TranscriptSegment],
        leadInSegments: [TranscriptSegment],
        contextSummary: String?,
        excludedTerms: [String],
        glossary: String? = nil
    ) -> (system: String, user: String) {
        let meta = session.metadata
        var systemLines: [String] = [
            "你是会议右侧栏实时知识助理（快通道）。你的职责是在技术或业务讨论进行中，快速提炼陌生缩写、专业术语、业务黑话与高价值延伸对比。",
            "- 场景角色：\(meta.scenario.roleInstruction)",
            "- 只允许输出 `concept`（概念解释：1 句白话定义 + 与当前讨论关系）或 `extension`（扩展对比/关联知识，1–3 句）。",
            "- 语音转写（ASR）容错：实时口语转写常出现同音误识（如将 gRPC 误识为 GRC、幂等误识为密等、灰度误识为会度、异步误识为义务）。遇到疑似同音错词时，请结合上下文与专有词表还原真实术语后再判断是否值得解释；严禁把明显 ASR 噪声或错字当成真实术语强行编造解释。",
            "- 若新增内容仅包含寒暄、常识词或没有值得解释的新术语/延伸，请严格返回 `{\"cards\":[]}` 或 `NO_INSIGHT`。",
            "- 输出必须是严格 JSON（禁止额外寒暄）：",
            #"{"cards":[{"kind":"concept|extension","term":"仅concept填原词","title":"简短标题","body":"1-3句精简解释","anchorSequences":[41,42]}]}"#
        ]
        if let normalizedGlossary = ContextPackLoader.normalizedGlossary(glossary) {
            systemLines.append("")
            systemLines.append("【专有词表与常见 ASR 谐音纠偏（优先遵循）】\n\(normalizedGlossary)")
        }
        if let contextSummary = contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !contextSummary.isEmpty {
            systemLines.append("")
            systemLines.append("【会前资料摘要】\n\(contextSummary.prefix(2000))")
        }
        if !excludedTerms.isEmpty {
            let cappedTerms = excludedTerms.prefix(80).joined(separator: "、")
            systemLines.append("")
            systemLines.append("【已掌握或已解释过的术语（严禁重复输出）】\n\(cappedTerms)")
        }

        var userLines: [String] = ["会议主题：\(meta.title)"]
        if !leadInSegments.isEmpty {
            userLines.append("")
            userLines.append("【前 30 秒铺垫（仅供参考语境，不要重复提取旧词）】")
            for seg in leadInSegments {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                userLines.append("[seq \(seg.sequence) | \(clock)] \(seg.effectiveSpeakerDisplayName)：\(seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        userLines.append("")
        userLines.append("【本轮新增逐字稿】")
        for seg in newSegments {
            let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
            userLines.append("[seq \(seg.sequence) | \(clock)] \(seg.effectiveSpeakerDisplayName)：\(seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        return (system: systemLines.joined(separator: "\n"), user: userLines.joined(separator: "\n"))
    }

    public static func buildSlowLanePrompt(
        session: LoadedSession,
        windowSegments: [TranscriptSegment],
        bookmarks: [Bookmark],
        contextSummary: String?,
        existingCautionTitles: [String],
        glossary: String? = nil,
        maxCardsPerRound: Int = 1,
        advisorStance: AdvisorStance? = nil,
        steeringAnchors: [String] = []
    ) -> (system: String, user: String) {
        let meta = session.metadata
        let effectiveMax = max(1, min(3, maxCardsPerRound))
        var systemLines: [String] = [
            "你是会议右侧栏主动参谋（慢通道）。请基于近 3–5 分钟讨论与微书签，严格识别隐藏风险、遗漏边界条件、前提假设冲突、更优解或此刻值得立即插话追问的切入点。",
            "- 场景角色：\(meta.scenario.roleInstruction)"
        ]
        if let stanceDirective = advisorStance?.promptDirective.trimmingCharacters(in: .whitespacesAndNewlines),
           !stanceDirective.isEmpty {
            systemLines.append("- \(stanceDirective)")
        }
        systemLines.append(contentsOf: [
            "- 语音转写（ASR）容错：请先结合上下文与专有词表纠正口语同音误识（如 gRPC/GRC、幂等/密等、灰度/会度、异步/义务及漏否定词等），避免基于误识字面意思误判风险。",
            "- 严格静默门控：若讨论仅为寒暄、例行同步、已达成一致且无明显隐患，必须只输出 `NO_INSIGHT` 或 `{\"cards\":[]}`。",
            "- 仅允许输出 `kind: \"caution\"` 卡片，最多 \(effectiveMax) 张（优先挑最致命、最值得此刻立即插话追问的问题，宁缺毋滥），每张 `body` 控制在 1–3 句精悍要点。",
            "- 每张卡片必须标注 `priority`：\"p0\"（资损/安全越权/数据污染/P0事故/架构阻断级）或 \"p1\"（边界遗漏/口径分歧/待对齐关注项）。",
            "- 输出必须是严格 JSON：",
            #"{"cards":[{"kind":"caution","priority":"p0","title":"不超过18字的风险或追问标题","body":"1-3句精悍要点或可直接发问的问题","anchorSequences":[41,42]}]}"#
        ])
        if let normalizedGlossary = ContextPackLoader.normalizedGlossary(glossary) {
            systemLines.append("")
            systemLines.append("【专有词表与常见 ASR 谐音纠偏（优先遵循）】\n\(normalizedGlossary)")
        }
        if let contextSummary = contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !contextSummary.isEmpty {
            systemLines.append("")
            systemLines.append("【会前资料摘要】\n\(contextSummary.prefix(3000))")
        }
        if !existingCautionTitles.isEmpty {
            systemLines.append("")
            systemLines.append("【本场已提醒过的注意点（勿重复输出语义相近卡片）】")
            for title in existingCautionTitles.suffix(30) {
                systemLines.append("- \(title)")
            }
        }

        var userLines: [String] = ["会议主题：\(meta.title)"]
        if !bookmarks.isEmpty {
            userLines.append("")
            userLines.append("【人工重点微书签（高优先级）】")
            for bm in bookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                userLines.append("- 🔖 [\(clock)] \(note.isEmpty ? "重点标记" : note)")
            }
        }
        let cleanedAnchors = steeringAnchors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedAnchors.isEmpty {
            userLines.append("")
            userLines.append("【用户钉选的重点关切（最高优先追踪：判断讨论是否已回应、遗漏或刻意绕开以下问题）】")
            userLines.append("<steering_anchors_data>")
            for (idx, anchor) in cleanedAnchors.prefix(12).enumerated() {
                userLines.append("\(idx + 1). \(TacticalPromptBuilder.sanitizeUntrustedContent(anchor))")
            }
            userLines.append("</steering_anchors_data>")
        }
        userLines.append("")
        userLines.append("【近期逐字稿窗口（3–5 分钟）】")
        if windowSegments.isEmpty {
            userLines.append("（本轮以人工微书签为主，暂无新增逐字稿）")
        } else {
            for seg in windowSegments {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                userLines.append("[seq \(seg.sequence) | \(clock)] \(seg.effectiveSpeakerDisplayName)：\(seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        return (system: systemLines.joined(separator: "\n"), user: userLines.joined(separator: "\n"))
    }

    /// Parses unified `{"cards":[...]}` JSON output gracefully, handling fenced JSON and `NO_INSIGHT`.
    /// Never throws or crashes on malformed output; returns `[]` instead.
    public static func parseCards(
        from rawOutput: String,
        allowedKinds: Set<InsightCard.Kind>
    ) -> [InsightCardDraft] {
        let stripped = ProactiveRadarParser.stripOuterCodeFences(rawOutput)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return [] }

        let normalizedGate = stripped
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"' "))
            .uppercased()
        if normalizedGate == "NO_INSIGHT"
            || normalizedGate.hasPrefix("NO_INSIGHT ")
            || normalizedGate.hasPrefix("NO_INSIGHT\n")
            || normalizedGate.hasPrefix("NO_INSIGHT.")
            || normalizedGate.hasPrefix("NO_INSIGHT。")
            || normalizedGate.hasPrefix("NO_INSIGHT:")
            || normalizedGate.hasPrefix("NO_INSIGHT：") {
            return []
        }

        guard let jsonString = ProactiveRadarParser.extractFirstJSONObject(from: stripped),
              let data = jsonString.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(CardsEnvelope.self, from: data),
              let rawCards = envelope.cards else {
            return []
        }

        var drafts: [InsightCardDraft] = []
        for raw in rawCards {
            guard let kindRaw = raw.kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let kind = InsightCard.Kind(rawValue: kindRaw),
                  allowedKinds.contains(kind) else {
                continue
            }
            let title = raw.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let body = raw.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, !body.isEmpty else { continue }
            if title.uppercased() == "NO_INSIGHT" || body.uppercased() == "NO_INSIGHT" {
                continue
            }
            let term = raw.term?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTerm = (term?.isEmpty == false) ? term : nil
            let anchors = (raw.anchorSequences ?? []).filter { $0 > 0 }
            let parsedPriority = (kind == .caution) ? parsePriority(raw.priority) : nil
            drafts.append(InsightCardDraft(
                kind: kind,
                term: cleanTerm,
                title: title,
                body: body,
                anchorSequences: anchors,
                priority: parsedPriority
            ))
        }
        return drafts
    }

    private static func parsePriority(_ raw: String?) -> InsightCard.Priority? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        switch normalized {
        case "p0", "high", "blocker", "critical":
            return .p0
        case "p1", "medium", "normal", "warn", "warning":
            return .p1
        default:
            return nil
        }
    }

    /// Returns `true` when `text` ends with a sentence-ending punctuation mark (ignoring trailing whitespace/quotes).
    public static func endsWithSentenceBoundary(_ text: String) -> Bool {
        let trailingClosers = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'”’）)】]》>"))
        let trimmed = text.trimmingCharacters(in: trailingClosers)
        guard let last = trimmed.last else { return false }
        let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";", "…"]
        return terminators.contains(last)
    }

    /// Character bigram Jaccard similarity on normalized strings (for `caution` card title dedup >= 0.6).
    public static func bigramJaccardSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = bigrams(of: KnownTermsStore.normalize(lhs))
        let b = bigrams(of: KnownTermsStore.normalize(rhs))
        guard !a.isEmpty || !b.isEmpty else { return 0.0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        guard union > 0 else { return 0.0 }
        return Double(intersection) / Double(union)
    }

    private static func bigrams(of normalized: String) -> Set<String> {
        let chars = Array(normalized)
        guard !chars.isEmpty else { return [] }
        if chars.count == 1 {
            return [String(chars[0])]
        }
        var out: Set<String> = []
        out.reserveCapacity(chars.count - 1)
        for i in 0..<(chars.count - 1) {
            out.insert(String([chars[i], chars[i + 1]]))
        }
        return out
    }
}

// MARK: - Dual-Lane Real-Time Sidebar Insight Engine (API Default + Optional Web Sidebar Thread)

public typealias SidebarWebEvaluator = @Sendable (
    SidebarInsightLane,
    CopilotProviderID,
    LoadedSession,
    String,
    String
) async throws -> (text: String, externalUrl: String?)

/// Dual-lane real-time sidebar engine:
/// - **Fast Lane** (`FastLaneConfig`, 20–40s, >= 80 chars + sentence boundary or maxInterval): produces `concept` / `extension` cards.
/// - **Slow Lane** (`ProactiveRadarConfig`, 150s or `⌥B` bookmark nudge, >= 180 chars or bookmark): produces `caution` cards under `NO_INSIGHT` gate.
/// - Each lane independently routes to either Lightweight API (`.api`, default) or a dedicated web sidebar thread (`role=sidebar`)
///   with per-round API fallback and automatic session switch to API after 3 consecutive web failures.
public actor SidebarInsightEngine {
    public static let defaultCautionDedupThreshold: Double = 0.6
    public static let defaultMaxConsecutiveErrors: Int = 3
    public static let defaultMaxWebConsecutiveFailures: Int = 3
    public static let defaultCooldownSeconds: TimeInterval = 60

    private struct LaneEvaluationOutput: Sendable {
        let rawOutput: String
        let source: String
        let externalUrl: String?
    }

    private var fastConfig: FastLaneConfig
    private var slowConfig: ProactiveRadarConfig
    private var fastChannel: SidebarChannelOption
    private var slowChannel: SidebarChannelOption
    private var fastModelOverride: String?
    private var slowModelOverride: String?
    private var sourcePrefix: String
    private let knownTermsStore: KnownTermsStore?
    private let cardStore: CardStore?
    private let maxConsecutiveErrors: Int
    private let cooldownSeconds: TimeInterval

    private var isRunning: Bool = false
    private var isPaused: Bool = false
    private var isEgressDisabled: Bool = false
    private var advisorStance: AdvisorStance
    private var interventionLevel: AdvisorInterventionLevel
    private var steeringAnchorsOverride: [String]? = nil
    private var fastInFlight: Bool = false
    private var slowInFlight: Bool = false
    private var sessionGeneration: Int = 0

    private var fastEvaluatedChunkIds: Set<String> = []
    private var slowEvaluatedChunkIds: Set<String> = []
    private var slowEvaluatedBookmarkIds: Set<String> = []
    private var lastFastEvalAt: Date?
    private var firstFastPendingAt: Date?
    private var lastSlowEvalAt: Date?

    private var seenTerms: Set<String> = []
    private var seenDisplayTerms: [String] = []
    private var existingCautionTitles: [String] = []

    private var webConsecutiveFailures: [SidebarInsightLane: Int] = [:]
    private var webFallenBackToAPI: Set<SidebarInsightLane> = []

    private var consecutiveErrors: Int = 0
    private var cooldownUntil: Date?
    private var lastErrorMessage: String?
    private var currentStatus: SidebarEngineStatus = .idle
    private var statusStreamContinuation: AsyncStream<SidebarEngineStatus>.Continuation?
    private var statusConsumerTask: Task<Void, Never>?
    private var channelNoticeHandler: (@Sendable (String) async -> Void)?

    private var fastLoopTask: Task<Void, Never>?
    private var slowLoopTask: Task<Void, Never>?
    private var inFlightFastTask: Task<LaneEvaluationOutput?, Never>?
    private var inFlightSlowTask: Task<LaneEvaluationOutput?, Never>?

    deinit {
        statusStreamContinuation?.finish()
        statusConsumerTask?.cancel()
        fastLoopTask?.cancel()
        slowLoopTask?.cancel()
        inFlightFastTask?.cancel()
        inFlightSlowTask?.cancel()
    }

    public init(
        fastConfig: FastLaneConfig = FastLaneConfig(),
        slowConfig: ProactiveRadarConfig = ProactiveRadarConfig(enabled: true, scenario: .techReview),
        fastChannel: SidebarChannelOption = .api,
        slowChannel: SidebarChannelOption = .api,
        fastModelOverride: String? = nil,
        slowModelOverride: String? = nil,
        sourcePrefix: String = "openai-compatible",
        knownTermsStore: KnownTermsStore? = nil,
        cardStore: CardStore? = nil,
        maxConsecutiveErrors: Int = SidebarInsightEngine.defaultMaxConsecutiveErrors,
        cooldownSeconds: TimeInterval = SidebarInsightEngine.defaultCooldownSeconds,
        advisorStance: AdvisorStance = .architectReview,
        interventionLevel: AdvisorInterventionLevel = .activeAdvisor
    ) {
        self.fastConfig = fastConfig
        self.slowConfig = slowConfig
        self.fastChannel = fastChannel
        self.slowChannel = slowChannel
        self.fastModelOverride = fastModelOverride
        self.slowModelOverride = slowModelOverride
        self.sourcePrefix = sourcePrefix
        self.knownTermsStore = knownTermsStore
        self.cardStore = cardStore
        self.maxConsecutiveErrors = max(1, maxConsecutiveErrors)
        self.cooldownSeconds = max(1, cooldownSeconds)
        self.advisorStance = advisorStance
        self.interventionLevel = interventionLevel
    }

    public var running: Bool { isRunning }
    public var paused: Bool { isPaused }
    public var egressDisabled: Bool { isEgressDisabled }
    public var currentAdvisorStance: AdvisorStance { advisorStance }
    public var currentInterventionLevel: AdvisorInterventionLevel { interventionLevel }
    public var currentSteeringAnchors: [String] { steeringAnchorsOverride ?? [] }
    public var status: SidebarEngineStatus { currentStatus }
    public var isFastInFlight: Bool { fastInFlight }
    public var isSlowInFlight: Bool { slowInFlight }
    public var currentFastConfig: FastLaneConfig { fastConfig }
    public var currentSlowConfig: ProactiveRadarConfig { slowConfig }
    public var currentFastChannel: SidebarChannelOption { fastChannel }
    public var currentSlowChannel: SidebarChannelOption { slowChannel }
    public var currentCooldownUntil: Date? { cooldownUntil }
    public var currentConsecutiveErrors: Int { consecutiveErrors }
    public var currentSessionGeneration: Int { sessionGeneration }

    public func isGenerationPermitted(_ generation: Int) -> Bool {
        !isEgressDisabled && sessionGeneration == generation
    }

    public func isWebFallenBackToAPI(for lane: SidebarInsightLane) -> Bool {
        webFallenBackToAPI.contains(lane)
    }

    public func webConsecutiveFailureCount(for lane: SidebarInsightLane) -> Int {
        webConsecutiveFailures[lane] ?? 0
    }

    public func setStatusChangeHandler(_ handler: (@Sendable (SidebarEngineStatus) async -> Void)?) {
        statusStreamContinuation?.finish()
        statusStreamContinuation = nil
        statusConsumerTask?.cancel()
        statusConsumerTask = nil

        guard let handler else { return }
        let (stream, continuation) = AsyncStream<SidebarEngineStatus>.makeStream()
        self.statusStreamContinuation = continuation
        self.statusConsumerTask = Task {
            for await nextStatus in stream {
                await handler(nextStatus)
            }
        }
    }

    public func setChannelNoticeHandler(_ handler: (@Sendable (String) async -> Void)?) {
        self.channelNoticeHandler = handler
    }

    public func updateConfigs(
        fast: FastLaneConfig? = nil,
        slow: ProactiveRadarConfig? = nil,
        fastChannel: SidebarChannelOption? = nil,
        slowChannel: SidebarChannelOption? = nil,
        fastModelOverride: String? = nil,
        slowModelOverride: String? = nil,
        sourcePrefix: String? = nil,
        advisorStance: AdvisorStance? = nil,
        interventionLevel: AdvisorInterventionLevel? = nil
    ) {
        if let fast { self.fastConfig = fast }
        if let slow { self.slowConfig = slow }
        if let fastChannel {
            if fastChannel != self.fastChannel {
                webConsecutiveFailures.removeValue(forKey: .fast)
                webFallenBackToAPI.remove(.fast)
            }
            self.fastChannel = fastChannel
        }
        if let slowChannel {
            if slowChannel != self.slowChannel {
                webConsecutiveFailures.removeValue(forKey: .slow)
                webFallenBackToAPI.remove(.slow)
            }
            self.slowChannel = slowChannel
        }
        if let fastModelOverride { self.fastModelOverride = fastModelOverride }
        if let slowModelOverride { self.slowModelOverride = slowModelOverride }
        if let sourcePrefix { self.sourcePrefix = sourcePrefix }
        if let advisorStance { self.advisorStance = advisorStance }
        if let interventionLevel { self.interventionLevel = interventionLevel }
    }

    public func setAdvisorStance(_ stance: AdvisorStance) {
        self.advisorStance = stance
    }

    public func setInterventionLevel(_ level: AdvisorInterventionLevel) {
        self.interventionLevel = level
    }

    public func setSteeringAnchors(_ anchors: [String]) {
        self.steeringAnchorsOverride = anchors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public func setPaused(_ paused: Bool) {
        self.isPaused = paused
        if isEgressDisabled {
            emitStatus(.pausedByEgressDisabled)
        } else if paused {
            emitStatus(.pausedByUser)
        } else if isRunning {
            emitStatus(.running)
        } else {
            emitStatus(.idle)
        }
    }

    public func setEgressDisabled(_ disabled: Bool) {
        self.isEgressDisabled = disabled
        if disabled {
            sessionGeneration &+= 1
            cancelInFlightEvaluations()
            emitStatus(.pausedByEgressDisabled)
        } else if isPaused {
            emitStatus(.pausedByUser)
        } else if isRunning {
            emitStatus(.running)
        } else {
            emitStatus(.idle)
        }
    }

    private func cancelInFlightEvaluations() {
        inFlightFastTask?.cancel()
        inFlightFastTask = nil
        inFlightSlowTask?.cancel()
        inFlightSlowTask = nil
    }

    /// Clears transient cooldown and web consecutive failure counters when Chrome Bridge reconnects,
    /// allowing web-only sidebar evaluation to resume immediately without waiting for the 60s cooldown.
    public func notifyBridgeReconnected() {
        cooldownUntil = nil
        consecutiveErrors = 0
        lastErrorMessage = nil
        webConsecutiveFailures.removeAll()
        if isRunning && !isPaused && !isEgressDisabled {
            emitStatus(.running)
        } else if !isRunning && !isPaused && !isEgressDisabled {
            if case .coolingDown = currentStatus {
                emitStatus(.idle)
            }
        }
    }

    public func resetSessionState() {
        sessionGeneration += 1
        cancelInFlightEvaluations()
        isEgressDisabled = false
        fastEvaluatedChunkIds.removeAll()
        slowEvaluatedChunkIds.removeAll()
        slowEvaluatedBookmarkIds.removeAll()
        lastFastEvalAt = nil
        firstFastPendingAt = nil
        lastSlowEvalAt = nil
        seenTerms.removeAll()
        seenDisplayTerms.removeAll()
        existingCautionTitles.removeAll()
        steeringAnchorsOverride = nil
        webConsecutiveFailures.removeAll()
        webFallenBackToAPI.removeAll()
        consecutiveErrors = 0
        cooldownUntil = nil
        lastErrorMessage = nil
        if isPaused {
            emitStatus(.pausedByUser)
        } else if isRunning {
            emitStatus(.running)
        } else {
            emitStatus(.idle)
        }
    }

    /// Seeds deduplication sets from cards previously persisted in `cards.jsonl` when reopening a session.
    public func seedExistingCards(_ cards: [InsightCard]) {
        for card in cards {
            switch card.kind {
            case .concept, .extension:
                let keySource = card.term ?? card.title
                let norm = KnownTermsStore.normalize(keySource)
                if !norm.isEmpty && seenTerms.insert(norm).inserted {
                    seenDisplayTerms.append(keySource)
                }
            case .caution:
                if !card.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    existingCautionTitles.append(card.title)
                }
            case .qa:
                break
            }
        }
    }

    /// Immediately suppresses a term within the current session (e.g. when user clicks "不再解释").
    public func markTermKnown(_ rawTerm: String) {
        let norm = KnownTermsStore.normalize(rawTerm)
        if !norm.isEmpty && seenTerms.insert(norm).inserted {
            seenDisplayTerms.append(rawTerm.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // MARK: - Background Dual-Lane Loop

    public func start(
        fastConfig: FastLaneConfig,
        slowConfig: ProactiveRadarConfig,
        fastChannel: SidebarChannelOption? = nil,
        slowChannel: SidebarChannelOption? = nil,
        initiallyPaused: Bool,
        initiallyEgressDisabled: Bool = false,
        snapshotProvider: @escaping @Sendable () async -> LoadedSession?,
        backendProvider: @escaping @Sendable () async -> (any SidebarInsightBackend)?,
        localCLIBackendProvider: (@Sendable () async -> (any SidebarInsightBackend)?)? = nil,
        webEvaluator: SidebarWebEvaluator? = nil,
        contextSummaryProvider: @escaping @Sendable () async -> String? = { nil },
        glossaryProvider: @escaping @Sendable () async -> String? = { nil },
        onChannelNotice: (@Sendable (String) async -> Void)? = nil,
        onCards: @escaping @Sendable (String, [InsightCard]) async -> Void
    ) {
        stop()
        self.fastConfig = fastConfig
        self.slowConfig = slowConfig
        if let fastChannel {
            if fastChannel != self.fastChannel {
                webConsecutiveFailures.removeValue(forKey: .fast)
                webFallenBackToAPI.remove(.fast)
            }
            self.fastChannel = fastChannel
        }
        if let slowChannel {
            if slowChannel != self.slowChannel {
                webConsecutiveFailures.removeValue(forKey: .slow)
                webFallenBackToAPI.remove(.slow)
            }
            self.slowChannel = slowChannel
        }
        self.isPaused = initiallyPaused
        self.isEgressDisabled = initiallyEgressDisabled
        self.isRunning = true
        if isEgressDisabled {
            emitStatus(.pausedByEgressDisabled)
        } else {
            emitStatus(initiallyPaused ? .pausedByUser : .running)
        }

        fastLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let pollInterval = min(5.0, max(1.0, await self.currentFastConfig.minIntervalSeconds / 2.0))
                do {
                    try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let genBefore = await self.currentSessionGeneration
                guard let session = await snapshotProvider() else {
                    continue
                }
                let backend = await backendProvider()
                let localCLIBackend = await localCLIBackendProvider?()
                let summary = await contextSummaryProvider()
                let glossary = await glossaryProvider()
                let sessionId = session.metadata.sessionId
                let cards = await self.evaluateFastLaneIfEligible(
                    session: session,
                    backend: backend,
                    localCLIBackend: localCLIBackend,
                    webEvaluator: webEvaluator,
                    contextSummary: summary,
                    glossary: glossary,
                    onChannelNotice: onChannelNotice
                )
                guard !Task.isCancelled, await self.currentSessionGeneration == genBefore else {
                    continue
                }
                if !cards.isEmpty {
                    await onCards(sessionId, cards)
                }
            }
        }

        slowLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = max(5.0, min(30.0, await self.currentSlowConfig.intervalSeconds / 3.0))
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let genBefore = await self.currentSessionGeneration
                guard let session = await snapshotProvider() else {
                    continue
                }
                let backend = await backendProvider()
                let localCLIBackend = await localCLIBackendProvider?()
                let summary = await contextSummaryProvider()
                let glossary = await glossaryProvider()
                let sessionId = session.metadata.sessionId
                let cards = await self.evaluateSlowLaneIfEligible(
                    session: session,
                    backend: backend,
                    localCLIBackend: localCLIBackend,
                    webEvaluator: webEvaluator,
                    contextSummary: summary,
                    glossary: glossary,
                    onChannelNotice: onChannelNotice
                )
                guard !Task.isCancelled, await self.currentSessionGeneration == genBefore else {
                    continue
                }
                if !cards.isEmpty {
                    await onCards(sessionId, cards)
                }
            }
        }
    }

    public func stop() {
        sessionGeneration += 1
        cancelInFlightEvaluations()
        fastLoopTask?.cancel()
        fastLoopTask = nil
        slowLoopTask?.cancel()
        slowLoopTask = nil
        isRunning = false
        emitStatus(.idle)
    }

    /// Immediately evaluates the slow lane when a new `⌥B` micro-bookmark is added.
    public func nudgeForNewBookmark(
        session: LoadedSession,
        backend: (any SidebarInsightBackend)?,
        localCLIBackend: (any SidebarInsightBackend)? = nil,
        webEvaluator: SidebarWebEvaluator? = nil,
        contextSummary: String? = nil,
        glossary: String? = nil,
        modelOverride: String? = nil,
        onChannelNotice: (@Sendable (String) async -> Void)? = nil,
        now: Date = Date()
    ) async -> [InsightCard] {
        await evaluateSlowLaneIfEligible(
            session: session,
            backend: backend,
            localCLIBackend: localCLIBackend,
            webEvaluator: webEvaluator,
            contextSummary: contextSummary,
            glossary: glossary,
            modelOverride: modelOverride,
            onChannelNotice: onChannelNotice,
            now: now
        )
    }

    // MARK: - Fast Lane Evaluation (`concept` / `extension`)

    public func evaluateFastLaneIfEligible(
        session: LoadedSession,
        backend: (any SidebarInsightBackend)?,
        localCLIBackend: (any SidebarInsightBackend)? = nil,
        webEvaluator: SidebarWebEvaluator? = nil,
        contextSummary: String? = nil,
        glossary: String? = nil,
        modelOverride: String? = nil,
        onChannelNotice: (@Sendable (String) async -> Void)? = nil,
        now: Date = Date()
    ) async -> [InsightCard] {
        if isEgressDisabled || session.metadata.aiEgressDisabled {
            emitStatus(.pausedByEgressDisabled)
            return []
        }
        guard fastConfig.enabled && !isPaused else { return [] }
        guard interventionLevel == .activeAdvisor else { return [] }
        guard !isInCooldown(at: now) else { return [] }
        guard !fastInFlight else { return [] }

        let useWebChannel = fastChannel.webProviderID != nil && !webFallenBackToAPI.contains(.fast)
        let useLocalCLIChannel = fastChannel.isLocalCLI && localCLIBackend != nil
        if !useWebChannel && !useLocalCLIChannel && backend == nil {
            return []
        }

        let visibleAll = session.segments.filter(\.isVisibleInTranscript).sorted { lhs, rhs in
            if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
                return lhs.startOffsetSec < rhs.startOffsetSec
            }
            return lhs.sequence < rhs.sequence
        }
        let newSegments = visibleAll.filter { !fastEvaluatedChunkIds.contains($0.chunkId) }
        guard !newSegments.isEmpty else {
            firstFastPendingAt = nil
            return []
        }

        let newChars = newSegments.reduce(0) { acc, seg in
            acc + seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        guard newChars >= max(1, fastConfig.minNewCharacters) else {
            return []
        }

        let hasSentenceEnd = SidebarInsightParser.endsWithSentenceBoundary(newSegments.last?.effectiveText ?? "")
        if firstFastPendingAt == nil {
            firstFastPendingAt = now
        }

        let eligible: Bool
        if hasSentenceEnd {
            if let lastEval = lastFastEvalAt {
                eligible = now.timeIntervalSince(lastEval) >= fastConfig.minIntervalSeconds
            } else {
                eligible = true
            }
        } else {
            let anchorTime = max(lastFastEvalAt ?? .distantPast, firstFastPendingAt ?? now)
            eligible = now.timeIntervalSince(anchorTime) >= fastConfig.maxIntervalSeconds
        }
        guard eligible else { return [] }

        fastInFlight = true
        defer { fastInFlight = false }
        let generation = sessionGeneration

        // Window = new text + 30s lead-in of previously seen context
        let firstNewStart = newSegments.first?.startOffsetSec ?? 0
        let leadInCutoff = max(0.0, firstNewStart - 30.0)
        let newChunkSet = Set(newSegments.map(\.chunkId))
        let leadInSegments = visibleAll.filter { seg in
            !newChunkSet.contains(seg.chunkId) && seg.endOffsetSec >= leadInCutoff && seg.startOffsetSec <= firstNewStart
        }

        let knownNormalized = (try? await knownTermsStore?.allNormalizedTerms()) ?? []
        let knownDisplays = (try? await knownTermsStore?.allDisplayTerms()) ?? []
        guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else { return [] }

        var excludedDisplays = seenDisplayTerms
        for display in knownDisplays where !excludedDisplays.contains(display) {
            excludedDisplays.append(display)
        }

        let prompts = SidebarInsightParser.buildFastLanePrompt(
            session: session,
            newSegments: newSegments,
            leadInSegments: leadInSegments,
            contextSummary: contextSummary,
            excludedTerms: excludedDisplays,
            glossary: glossary
        )

        let effectiveModel = modelOverride ?? fastModelOverride
        guard let output = await runTrackedEvaluation(
            lane: .fast,
            channel: fastChannel,
            session: session,
            prompts: prompts,
            effectiveModel: effectiveModel,
            apiBackend: backend,
            localCLIBackend: localCLIBackend,
            webEvaluator: webEvaluator,
            onChannelNotice: onChannelNotice,
            generation: generation,
            now: now
        ) else {
            return []
        }

        guard !isEgressDisabled
            && generation == sessionGeneration
            && !Task.isCancelled
            && interventionLevel == .activeAdvisor else { return [] }

        for seg in newSegments {
            fastEvaluatedChunkIds.insert(seg.chunkId)
        }
        lastFastEvalAt = now
        firstFastPendingAt = nil

        let drafts = SidebarInsightParser.parseCards(from: output.rawOutput, allowedKinds: [.concept, .extension])
        var emitted: [InsightCard] = []

        for draft in drafts {
            let termKey = draft.term ?? draft.title
            let normalized = KnownTermsStore.normalize(termKey)
            if !normalized.isEmpty {
                if seenTerms.contains(normalized) || knownNormalized.contains(normalized) {
                    continue
                }
                seenTerms.insert(normalized)
                seenDisplayTerms.append(termKey)
            }

            let anchor = resolveAnchor(
                anchorSequences: draft.anchorSequences,
                fallbackSegments: newSegments,
                allSegments: visibleAll
            )
            emitted.append(InsightCard(
                id: InsightCard.generateId(now: now),
                kind: draft.kind,
                title: draft.title,
                body: draft.body,
                term: draft.kind == .concept ? (draft.term ?? draft.title) : draft.term,
                anchor: anchor,
                source: output.source,
                createdAt: now,
                externalUrl: output.externalUrl
            ))
        }

        if !emitted.isEmpty, let cardStore {
            try? await cardStore.appendCards(emitted, sessionId: session.metadata.sessionId, now: now)
        }
        return emitted
    }

    // MARK: - Slow Lane Evaluation (`caution` under strict `NO_INSIGHT` gate)

    public func evaluateSlowLaneIfEligible(
        session: LoadedSession,
        backend: (any SidebarInsightBackend)?,
        localCLIBackend: (any SidebarInsightBackend)? = nil,
        webEvaluator: SidebarWebEvaluator? = nil,
        contextSummary: String? = nil,
        glossary: String? = nil,
        modelOverride: String? = nil,
        onChannelNotice: (@Sendable (String) async -> Void)? = nil,
        now: Date = Date()
    ) async -> [InsightCard] {
        if isEgressDisabled || session.metadata.aiEgressDisabled {
            emitStatus(.pausedByEgressDisabled)
            return []
        }
        guard slowConfig.enabled && !isPaused else { return [] }
        guard interventionLevel != .manualOnly else { return [] }
        guard !isInCooldown(at: now) else { return [] }
        guard !slowInFlight else { return [] }

        let useWebChannel = slowChannel.webProviderID != nil && !webFallenBackToAPI.contains(.slow)
        let useLocalCLIChannel = slowChannel.isLocalCLI && localCLIBackend != nil
        if !useWebChannel && !useLocalCLIChannel && backend == nil {
            return []
        }

        let visibleAll = session.segments.filter(\.isVisibleInTranscript).sorted { lhs, rhs in
            if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
                return lhs.startOffsetSec < rhs.startOffsetSec
            }
            return lhs.sequence < rhs.sequence
        }

        let newSegments = visibleAll.filter { !slowEvaluatedChunkIds.contains($0.chunkId) }
        let newBookmarks = session.bookmarks.filter { !slowEvaluatedBookmarkIds.contains($0.id) }
        let newChars = newSegments.reduce(0) { acc, seg in
            acc + seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines).count
        }

        let hasNewBookmark = !newBookmarks.isEmpty
        let meetsCharThreshold = newChars >= max(1, slowConfig.minNewCharacters)
        let intervalElapsed = lastSlowEvalAt.map { now.timeIntervalSince($0) >= slowConfig.intervalSeconds } ?? true

        guard hasNewBookmark || (meetsCharThreshold && intervalElapsed) else {
            return []
        }

        slowInFlight = true
        defer { slowInFlight = false }
        let generation = sessionGeneration

        // Window = recent 4 minutes (within 3–5 min spec) plus any newly arrived segments
        let latestOffset = max(
            visibleAll.map(\.endOffsetSec).max() ?? 0,
            session.bookmarks.map(\.offsetSec).max() ?? 0
        )
        let windowCutoff = max(0.0, latestOffset - 240.0)
        let newChunkSet = Set(newSegments.map(\.chunkId))
        let windowSegments = visibleAll.filter { seg in
            seg.endOffsetSec >= windowCutoff || newChunkSet.contains(seg.chunkId)
        }
        let windowBookmarks = session.bookmarks.filter { bm in
            bm.offsetSec >= windowCutoff || newBookmarks.contains(where: { $0.id == bm.id })
        }

        let activeSteeringAnchors: [String]
        if let overrideAnchors = steeringAnchorsOverride {
            activeSteeringAnchors = overrideAnchors
        } else {
            activeSteeringAnchors = session.metadata.steeringAnchors
                .filter { !$0.resolved }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let prompts = SidebarInsightParser.buildSlowLanePrompt(
            session: session,
            windowSegments: windowSegments,
            bookmarks: windowBookmarks,
            contextSummary: contextSummary,
            existingCautionTitles: existingCautionTitles,
            glossary: glossary,
            maxCardsPerRound: slowConfig.maxCardsPerRound,
            advisorStance: advisorStance,
            steeringAnchors: activeSteeringAnchors
        )

        let effectiveModel = modelOverride ?? slowModelOverride
        guard let output = await runTrackedEvaluation(
            lane: .slow,
            channel: slowChannel,
            session: session,
            prompts: prompts,
            effectiveModel: effectiveModel,
            apiBackend: backend,
            localCLIBackend: localCLIBackend,
            webEvaluator: webEvaluator,
            onChannelNotice: onChannelNotice,
            generation: generation,
            now: now
        ) else {
            return []
        }

        guard !isEgressDisabled
            && generation == sessionGeneration
            && !Task.isCancelled
            && interventionLevel != .manualOnly else { return [] }

        for seg in newSegments {
            slowEvaluatedChunkIds.insert(seg.chunkId)
        }
        for bm in newBookmarks {
            slowEvaluatedBookmarkIds.insert(bm.id)
        }
        lastSlowEvalAt = now

        let drafts = SidebarInsightParser.parseCards(from: output.rawOutput, allowedKinds: [.caution])
        let prioritizedDrafts = drafts.enumerated()
            .sorted { lhs, rhs in
                let lhsRank = Self.cautionPriorityRank(lhs.element.priority)
                let rhsRank = Self.cautionPriorityRank(rhs.element.priority)
                if lhsRank != rhsRank {
                    return lhsRank < rhsRank
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let filteredDrafts: [InsightCardDraft]
        switch interventionLevel {
        case .manualOnly:
            filteredDrafts = []
        case .p0Only:
            filteredDrafts = prioritizedDrafts.filter { $0.priority == .p0 }
        case .activeAdvisor:
            filteredDrafts = prioritizedDrafts
        }

        let maxCards = max(1, min(3, slowConfig.maxCardsPerRound))
        var emitted: [InsightCard] = []
        var acceptedTitlesThisRound: [String] = []

        for draft in filteredDrafts {
            if emitted.count >= maxCards {
                break
            }
            let isDuplicateOfPrevious = existingCautionTitles.contains { existing in
                SidebarInsightParser.bigramJaccardSimilarity(draft.title, existing) >= Self.defaultCautionDedupThreshold
            }
            if isDuplicateOfPrevious { continue }

            let isDuplicateInRound = acceptedTitlesThisRound.contains { accepted in
                SidebarInsightParser.bigramJaccardSimilarity(draft.title, accepted) >= Self.defaultCautionDedupThreshold
            }
            if isDuplicateInRound { continue }

            acceptedTitlesThisRound.append(draft.title)
            let fallbackAnchorSegments = newSegments.isEmpty ? windowSegments : newSegments
            let anchor = resolveAnchor(
                anchorSequences: draft.anchorSequences,
                fallbackSegments: fallbackAnchorSegments,
                allSegments: visibleAll,
                fallbackBookmarkOffset: newBookmarks.map(\.offsetSec).max()
            )
            emitted.append(InsightCard(
                id: InsightCard.generateId(now: now),
                kind: .caution,
                title: draft.title,
                body: draft.body,
                term: nil,
                anchor: anchor,
                source: output.source,
                createdAt: now,
                externalUrl: output.externalUrl,
                priority: draft.priority
            ))
        }
        if !acceptedTitlesThisRound.isEmpty {
            existingCautionTitles.append(contentsOf: acceptedTitlesThisRound)
        }

        if !emitted.isEmpty, let cardStore {
            try? await cardStore.appendCards(emitted, sessionId: session.metadata.sessionId, now: now)
        }
        return emitted
    }

    private static func cautionPriorityRank(_ priority: InsightCard.Priority?) -> Int {
        switch priority {
        case .p0: return 0
        case .p1: return 1
        case nil: return 2
        }
    }

    // MARK: - Channel Routing (Web Sidebar Thread + Automatic API Fallback)

    private func runTrackedEvaluation(
        lane: SidebarInsightLane,
        channel: SidebarChannelOption,
        session: LoadedSession,
        prompts: (system: String, user: String),
        effectiveModel: String?,
        apiBackend: (any SidebarInsightBackend)?,
        localCLIBackend: (any SidebarInsightBackend)?,
        webEvaluator: SidebarWebEvaluator?,
        onChannelNotice: (@Sendable (String) async -> Void)?,
        generation: Int,
        now: Date
    ) async -> LaneEvaluationOutput? {
        guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
            return nil
        }

        let evalTask = Task<LaneEvaluationOutput?, Never> {
            await self.evaluateWithChannelRouting(
                lane: lane,
                channel: channel,
                session: session,
                prompts: prompts,
                effectiveModel: effectiveModel,
                apiBackend: apiBackend,
                localCLIBackend: localCLIBackend,
                webEvaluator: webEvaluator,
                onChannelNotice: onChannelNotice,
                generation: generation,
                now: now
            )
        }
        switch lane {
        case .fast:
            inFlightFastTask?.cancel()
            inFlightFastTask = evalTask
        case .slow:
            inFlightSlowTask?.cancel()
            inFlightSlowTask = evalTask
        }

        let output = await withTaskCancellationHandler {
            await evalTask.value
        } onCancel: {
            evalTask.cancel()
        }

        switch lane {
        case .fast:
            if inFlightFastTask == evalTask {
                inFlightFastTask = nil
            }
        case .slow:
            if inFlightSlowTask == evalTask {
                inFlightSlowTask = nil
            }
        }
        return output
    }

    private func evaluateWithChannelRouting(
        lane: SidebarInsightLane,
        channel: SidebarChannelOption,
        session: LoadedSession,
        prompts: (system: String, user: String),
        effectiveModel: String?,
        apiBackend: (any SidebarInsightBackend)?,
        localCLIBackend: (any SidebarInsightBackend)?,
        webEvaluator: SidebarWebEvaluator?,
        onChannelNotice: (@Sendable (String) async -> Void)?,
        generation: Int,
        now: Date
    ) async -> LaneEvaluationOutput? {
        if channel.isLocalCLI {
            guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                return nil
            }
            if let cliBackend = localCLIBackend {
                do {
                    let text = try await cliBackend.evaluateInsights(
                        lane: lane,
                        prompt: prompts.user,
                        systemPrompt: prompts.system,
                        modelOverride: nil,
                        sessionId: session.metadata.sessionId
                    )
                    guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                        return nil
                    }
                    recordBackendSuccess()
                    return LaneEvaluationOutput(
                        rawOutput: text,
                        source: formatLocalCLISource(backend: cliBackend),
                        externalUrl: nil
                    )
                } catch {
                    if Self.isCancellationError(error) || Task.isCancelled || isEgressDisabled || generation != sessionGeneration {
                        return nil
                    }
                    if apiBackend == nil {
                        recordBackendFailure(error: error, now: now)
                        return nil
                    }
                }
            } else if apiBackend == nil {
                recordBackendFailure(error: LocalCLIBackendError.binaryNotFound(.codex), now: now)
                return nil
            }
        }

        if let webProvider = channel.webProviderID, !webFallenBackToAPI.contains(lane) {
            let webError: Error?
            if let webEvaluator {
                do {
                    let result = try await webEvaluator(
                        lane,
                        webProvider,
                        session,
                        prompts.system,
                        prompts.user
                    )
                    guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                        return nil
                    }
                    webConsecutiveFailures[lane] = 0
                    recordBackendSuccess()
                    return LaneEvaluationOutput(
                        rawOutput: result.text,
                        source: webProvider.rawValue,
                        externalUrl: result.externalUrl
                    )
                } catch {
                    if error is CancellationError || Task.isCancelled || isEgressDisabled || generation != sessionGeneration {
                        return nil
                    }
                    webError = error
                }
            } else {
                webError = LocalCopilotBridgeError.notConnected
            }

            if let webError {
                guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                    return nil
                }
                let failures = (webConsecutiveFailures[lane] ?? 0) + 1
                webConsecutiveFailures[lane] = failures

                if let apiBackend {
                    if failures >= Self.defaultMaxWebConsecutiveFailures {
                        webFallenBackToAPI.insert(lane)
                        let notice = "网页侧边栏（\(webProvider.displayName)）连续失败 3 次，本场已自动切换至轻量 API"
                        if let handler = onChannelNotice ?? channelNoticeHandler {
                            await handler(notice)
                        }
                        guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                            return nil
                        }
                    }

                    guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                        return nil
                    }
                    do {
                        let text = try await apiBackend.evaluateInsights(
                            lane: lane,
                            prompt: prompts.user,
                            systemPrompt: prompts.system,
                            modelOverride: effectiveModel,
                            sessionId: session.metadata.sessionId
                        )
                        guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                            return nil
                        }
                        recordBackendSuccess()
                        return LaneEvaluationOutput(
                            rawOutput: text,
                            source: formatSource(modelOverride: effectiveModel),
                            externalUrl: nil
                        )
                    } catch {
                        if error is CancellationError || Task.isCancelled || isEgressDisabled || generation != sessionGeneration {
                            return nil
                        }
                        recordBackendFailure(error: error, now: now)
                        return nil
                    }
                } else {
                    recordBackendFailure(error: webError, now: now)
                    return nil
                }
            }
        }

        guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
            return nil
        }
        guard let apiBackend else {
            return nil
        }

        do {
            let text = try await apiBackend.evaluateInsights(
                lane: lane,
                prompt: prompts.user,
                systemPrompt: prompts.system,
                modelOverride: effectiveModel,
                sessionId: session.metadata.sessionId
            )
            guard !isEgressDisabled && generation == sessionGeneration && !Task.isCancelled else {
                return nil
            }
            recordBackendSuccess()
            return LaneEvaluationOutput(
                rawOutput: text,
                source: formatSource(modelOverride: effectiveModel),
                externalUrl: nil
            )
        } catch {
            if error is CancellationError || Task.isCancelled || isEgressDisabled || generation != sessionGeneration {
                return nil
            }
            recordBackendFailure(error: error, now: now)
            return nil
        }
    }

    // MARK: - Circuit Breaker & Anchor Helpers

    private func isInCooldown(at now: Date) -> Bool {
        guard let until = cooldownUntil else { return false }
        if now < until {
            return true
        }
        cooldownUntil = nil
        consecutiveErrors = 0
        if isRunning && !isPaused && !isEgressDisabled {
            emitStatus(.running)
        }
        return false
    }

    private func recordBackendFailure(error: Error, now: Date) {
        consecutiveErrors += 1
        lastErrorMessage = error.localizedDescription
        if consecutiveErrors >= maxConsecutiveErrors {
            let until = now.addingTimeInterval(cooldownSeconds)
            cooldownUntil = until
            emitStatus(.coolingDown(
                until: until,
                consecutiveErrors: consecutiveErrors,
                lastError: error.localizedDescription
            ))
        }
    }

    private func recordBackendSuccess() {
        let hadCooldown = cooldownUntil != nil || consecutiveErrors > 0
        consecutiveErrors = 0
        cooldownUntil = nil
        lastErrorMessage = nil
        if hadCooldown && isRunning && !isPaused && !isEgressDisabled {
            emitStatus(.running)
        }
    }

    private func emitStatus(_ status: SidebarEngineStatus) {
        guard status != currentStatus else { return }
        currentStatus = status
        statusStreamContinuation?.yield(status)
    }

    private func formatSource(modelOverride: String?) -> String {
        if let model = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            return "\(sourcePrefix):\(model)"
        }
        return sourcePrefix
    }

    private func formatLocalCLISource(backend: any SidebarInsightBackend) -> String {
        if let localCLI = backend as? LocalCLICopilotBackend {
            return "local-cli:\(localCLI.agent.rawValue)"
        }
        return "local-cli"
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let cliError = error as? LocalCLIBackendError, cliError == .cancelled {
            return true
        }
        return false
    }

    private func resolveAnchor(
        anchorSequences: [Int],
        fallbackSegments: [TranscriptSegment],
        allSegments: [TranscriptSegment],
        fallbackBookmarkOffset: Double? = nil
    ) -> InsightCard.Anchor {
        if !anchorSequences.isEmpty {
            let seqSet = Set(anchorSequences)
            let matched = allSegments.filter { seqSet.contains($0.sequence) }
            if let first = matched.first, let last = matched.last {
                return InsightCard.Anchor(
                    sequenceStart: matched.map(\.sequence).min() ?? first.sequence,
                    sequenceEnd: matched.map(\.sequence).max() ?? last.sequence,
                    startOffsetSec: matched.map(\.startOffsetSec).min() ?? first.startOffsetSec
                )
            }
            let minSeq = anchorSequences.min() ?? 0
            let maxSeq = anchorSequences.max() ?? minSeq
            let offset = fallbackSegments.first?.startOffsetSec ?? fallbackBookmarkOffset ?? 0
            return InsightCard.Anchor(sequenceStart: minSeq, sequenceEnd: maxSeq, startOffsetSec: offset)
        }

        if let first = fallbackSegments.first, let last = fallbackSegments.last {
            return InsightCard.Anchor(
                sequenceStart: fallbackSegments.map(\.sequence).min() ?? first.sequence,
                sequenceEnd: fallbackSegments.map(\.sequence).max() ?? last.sequence,
                startOffsetSec: fallbackSegments.map(\.startOffsetSec).min() ?? first.startOffsetSec
            )
        }

        return InsightCard.Anchor(
            sequenceStart: 0,
            sequenceEnd: 0,
            startOffsetSec: fallbackBookmarkOffset ?? 0
        )
    }
}
