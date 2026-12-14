import Foundation

// MARK: - Detected Incoming Question

public struct DetectedIncomingQuestion: Sendable, Equatable, Identifiable {
    public let id: String
    public let segmentSequence: Int
    public let speakerLabel: String
    public let questionText: String
    public let startOffsetSec: Double
    public let matchedReason: String
    public let detectedAt: Date

    public init(
        id: String,
        segmentSequence: Int,
        speakerLabel: String,
        questionText: String,
        startOffsetSec: Double,
        matchedReason: String,
        detectedAt: Date = Date()
    ) {
        self.id = id
        self.segmentSequence = segmentSequence
        self.speakerLabel = speakerLabel
        self.questionText = questionText
        self.startOffsetSec = max(0, startOffsetSec)
        self.matchedReason = matchedReason
        self.detectedAt = detectedAt
    }
}

// MARK: - Incoming Question Detector

public struct IncomingQuestionDetector: Sendable {
    public static let defaultCooldownSeconds: TimeInterval = 18.0
    public static let defaultMinimumTextLength: Int = 6

    private static let strongChineseInterrogatives: [String] = [
        "怎么看", "你怎么", "你觉得", "你们这边", "能不能", "可以吗", "行不行",
        "有没有", "为什么", "如何保证", "怎么保证", "怎么解决", "怎么回滚",
        "来得及吗", "风险大吗", "你评估"
    ]

    private static let strongEnglishInterrogatives: [String] = [
        "what do you think",
        "how would you",
        "can you",
        "why not"
    ]

    private static let keywordCueSubstrings: [String] = [
        "?", "？", "吗", "呢", "么", "啥", "什么", "怎么", "如何", "能否", "是否",
        "是不是", "可不可以", "有没有", "要不要", "来得及", "行吗", "对吧",
        "请", "麻烦", "帮忙", "看一下", "看看", "看下", "说说", "讲讲", "聊一下",
        "同步一下", "同步下", "确认一下", "确认下", "评估一下", "评估下", "解释一下",
        "介绍一下", "回答", "补充一下", "说一下", "意见", "看法", "想法", "建议",
        "排期", "预期", "方案", "风险",
        "could you", "would you", "please", "thoughts", "opinion",
        "update", "explain", "check", "confirm", "tell us", "share", "any "
    ]

    private static let directAddressPrefixes: [String] = [
        "@", "喂", "那个", "嗯", "诶", "请问", "hi ", "hey ", "hello "
    ]

    private static let directAddressSuffixes: [String] = [
        ",", "，", ":", "：", "!", "！", "你", "您", "这边", "那边",
        "负责", "请", "看", "说", "讲", "来", "先"
    ]

    public let cooldownSeconds: TimeInterval
    public let minimumTextLength: Int

    private var lastDetectedAt: Date?
    private var evaluatedSegmentIDs: Set<String> = []

    public init(
        cooldownSeconds: TimeInterval = IncomingQuestionDetector.defaultCooldownSeconds,
        minimumTextLength: Int = IncomingQuestionDetector.defaultMinimumTextLength
    ) {
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.minimumTextLength = max(1, minimumTextLength)
    }

    public mutating func reset() {
        lastDetectedAt = nil
        evaluatedSegmentIDs.removeAll()
    }

    /// Evaluates a finalized remote transcript segment and emits a `DetectedIncomingQuestion`
    /// if it looks like a live question/challenge directed at the user, subject to segment dedup and cooldown.
    public mutating func evaluate(
        segment: TranscriptSegment,
        triggerKeywords: [String] = [],
        now: Date = Date()
    ) -> DetectedIncomingQuestion? {
        guard segment.speaker == .remote,
              !segment.echoSuppressed,
              segment.status == .done else {
            return nil
        }

        guard !evaluatedSegmentIDs.contains(segment.chunkId) else {
            return nil
        }

        let trimmed = segment.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minimumTextLength else {
            return nil
        }

        if let lastDetectedAt, now.timeIntervalSince(lastDetectedAt) < cooldownSeconds {
            return nil
        }

        guard let reason = matchReason(for: trimmed, triggerKeywords: triggerKeywords) else {
            return nil
        }

        evaluatedSegmentIDs.insert(segment.chunkId)
        lastDetectedAt = now

        return DetectedIncomingQuestion(
            id: segment.chunkId,
            segmentSequence: segment.sequence,
            speakerLabel: segment.effectiveSpeakerDisplayName,
            questionText: trimmed,
            startOffsetSec: segment.startOffsetSec,
            matchedReason: reason,
            detectedAt: now
        )
    }

    /// Splits a raw user-configured keyword string on commas, Chinese commas, semicolons, and newlines.
    public static func parseTriggerKeywords(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，;；\n\r")
        var seenLowercased: Set<String> = []
        var result: [String] = []
        for piece in raw.components(separatedBy: separators) {
            let cleaned = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seenLowercased.insert(key).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    // MARK: - Matching Rules

    private func matchReason(for text: String, triggerKeywords: [String]) -> String? {
        let lowercased = text.lowercased()

        // Priority 1: Trigger keywords paired with a question/request cue or direct address.
        let normalizedKeywords = triggerKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for keyword in normalizedKeywords {
            let lowerKeyword = keyword.lowercased()
            guard let range = lowercased.range(of: lowerKeyword) else { continue }
            if hasQuestionOrRequestCue(lowercased) || isDirectAddress(lowercased: lowercased, keywordRange: range) {
                return "关键词点名：\(keyword)"
            }
        }

        // Priority 2: Explicit question mark punctuation.
        if text.contains("?") || text.contains("？") {
            return "问句标点"
        }

        // Priority 3: Strong Chinese interrogative / challenge phrases.
        for phrase in Self.strongChineseInterrogatives where text.contains(phrase) {
            return "追问句式：\(phrase)"
        }

        // Priority 4: Strong English interrogative / challenge phrases.
        for phrase in Self.strongEnglishInterrogatives where lowercased.contains(phrase) {
            return "追问句式：\(phrase)"
        }

        return nil
    }

    private func hasQuestionOrRequestCue(_ lowercasedText: String) -> Bool {
        if Self.strongChineseInterrogatives.contains(where: { lowercasedText.contains($0) }) {
            return true
        }
        if Self.strongEnglishInterrogatives.contains(where: { lowercasedText.contains($0) }) {
            return true
        }
        return Self.keywordCueSubstrings.contains(where: { lowercasedText.contains($0) })
    }

    private func isDirectAddress(
        lowercased: String,
        keywordRange: Range<String.Index>
    ) -> Bool {
        let before = String(lowercased[..<keywordRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(lowercased[keywordRange.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let addressedAtStart: Bool
        if before.isEmpty {
            addressedAtStart = true
        } else {
            let trimmedBefore = before.trimmingCharacters(in: CharacterSet(charactersIn: ",，:： "))
            addressedAtStart = Self.directAddressPrefixes.contains { prefix in
                let cleanPrefix = prefix.trimmingCharacters(in: .whitespaces)
                return trimmedBefore == cleanPrefix || before.hasSuffix(prefix)
            }
        }

        let followedByAddressMarker = Self.directAddressSuffixes.contains { suffix in
            after.hasPrefix(suffix)
        }

        // At sentence start (e.g. "Alex，来同步一下" / "Hi Alex ...") or directly followed by address marker + request context.
        if addressedAtStart && !after.isEmpty {
            return true
        }
        if followedByAddressMarker && (before.isEmpty || before.hasSuffix("，") || before.hasSuffix(",") || before.hasSuffix("。")) {
            return true
        }
        return false
    }
}
