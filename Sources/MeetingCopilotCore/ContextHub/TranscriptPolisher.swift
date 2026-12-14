import Foundation

public protocol TranscriptPolishCompleting: Sendable {
    func completeText(
        messages: [OpenAIChatMessage],
        lane: String,
        modelOverride: String?,
        sessionId: String?,
        maxTokens: Int?,
        temperature: Double?
    ) async throws -> String
}

extension OpenAICompatibleCopilotBackend: TranscriptPolishCompleting {}

public enum TranscriptPolisherError: LocalizedError, Sendable, Equatable {
    case egressDisabled

    public var errorDescription: String? {
        switch self {
        case .egressDisabled:
            return "本场会议已关闭 AI 外发，已中止逐字稿润色。"
        }
    }
}

public struct TranscriptPolishContext: Sendable, Equatable {
    public let sessionId: String
    public let meetingTitle: String
    public let scenario: ScenarioProfile
    public let domainGlossary: String?
    public let preMeetingContext: String?
    public let modelOverride: String?

    public init(
        sessionId: String,
        meetingTitle: String,
        scenario: ScenarioProfile,
        domainGlossary: String? = nil,
        preMeetingContext: String? = nil,
        modelOverride: String? = nil
    ) {
        self.sessionId = sessionId
        self.meetingTitle = meetingTitle
        self.scenario = scenario
        self.domainGlossary = domainGlossary
        self.preMeetingContext = preMeetingContext
        self.modelOverride = modelOverride
    }
}

public struct TranscriptPolishBatchResult: Sendable, Equatable {
    public let polishedByChunkId: [String: String]
    public let attemptedCount: Int
    public let acceptedCount: Int
    public let skippedCount: Int

    public init(
        polishedByChunkId: [String: String],
        attemptedCount: Int,
        acceptedCount: Int,
        skippedCount: Int
    ) {
        self.polishedByChunkId = polishedByChunkId
        self.attemptedCount = attemptedCount
        self.acceptedCount = acceptedCount
        self.skippedCount = skippedCount
    }
}

/// Conservative 1:1 LLM transcript polisher mapped strictly by `chunkId`.
public struct TranscriptPolisher: Sendable {
    public let maxSegmentsPerBatch: Int
    public let maxCharsPerBatch: Int
    public let rollingContextSegments: Int
    public let maxPreMeetingContextChars: Int
    public let temperature: Double?

    public static let systemPrompt: String = """
    你是会议逐字稿专业校对助手。你的任务是对语音识别（ASR）生成的逐字稿片段进行保守、忠实原意的 1:1 润色。

    严格规则：
    1. 仅修正同音错别字、专业术语拼写、中英文大小写与空格、标点与断句，并去除明显无意义的口头禅/卡顿词（如“嗯、呃、啊、那个、就是说”等纯填充语）。
    2. 严格按 chunkId 一一对应：禁止合并片段、禁止拆分片段、禁止增删事实信息、禁止脑补未说的内容、禁止改写说话人或时间戳、禁止总结或翻译。
    3. 如果某条片段已经通顺准确，请原样返回其文本。
    4. 仅输出严格合法的 JSON，格式为：
    {"items":[{"chunkId":"...","text":"..."}]}
    不要输出任何解释、前后缀或 Markdown 以外的多余内容。
    """

    private struct BatchInputItem: Encodable {
        let chunkId: String
        let speaker: String
        let text: String
    }

    private struct ResponseEnvelope: Decodable {
        let items: [ResponseItem]
    }

    private struct ResponseItem: Decodable {
        let chunkId: String
        let text: String
    }

    public init(
        maxSegmentsPerBatch: Int = 14,
        maxCharsPerBatch: Int = 3_000,
        rollingContextSegments: Int = 4,
        maxPreMeetingContextChars: Int = 600,
        temperature: Double? = 0.15
    ) {
        self.maxSegmentsPerBatch = max(1, maxSegmentsPerBatch)
        self.maxCharsPerBatch = max(200, maxCharsPerBatch)
        self.rollingContextSegments = max(0, rollingContextSegments)
        self.maxPreMeetingContextChars = max(100, maxPreMeetingContextChars)
        self.temperature = temperature
    }

    public func splitIntoBatches(_ segments: [TranscriptSegment]) -> [[TranscriptSegment]] {
        guard !segments.isEmpty else { return [] }
        var batches: [[TranscriptSegment]] = []
        var currentBatch: [TranscriptSegment] = []
        var currentChars = 0

        for seg in segments {
            let segChars = seg.text.trimmingCharacters(in: .whitespacesAndNewlines).count
            if !currentBatch.isEmpty &&
                (currentBatch.count >= maxSegmentsPerBatch || (currentChars + segChars) > maxCharsPerBatch) {
                batches.append(currentBatch)
                currentBatch = []
                currentChars = 0
            }
            currentBatch.append(seg)
            currentChars += segChars
        }
        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }
        return batches
    }

    public func buildMessages(
        context: TranscriptPolishContext,
        precedingSegments: [TranscriptSegment],
        batch: [TranscriptSegment]
    ) -> [OpenAIChatMessage] {
        var sections: [String] = []

        let title = context.meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        sections.append("""
        【会议信息】
        - 会议标题：\(title.isEmpty ? "未命名会议" : title)
        - 会议场景：\(context.scenario.displayName)
        """)

        if let glossary = ContextPackLoader.normalizedGlossary(context.domainGlossary) {
            sections.append("""
            【领域术语表（优先按此纠正同音词与大小写）】
            \(glossary)
            """)
        }

        if let rawPreMeeting = context.preMeetingContext?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPreMeeting.isEmpty {
            let compactPreMeeting: String
            if rawPreMeeting.count > maxPreMeetingContextChars {
                compactPreMeeting = String(rawPreMeeting.prefix(maxPreMeetingContextChars)) + "…"
            } else {
                compactPreMeeting = rawPreMeeting
            }
            sections.append("""
            【会前背景摘要（仅供参考）】
            \(compactPreMeeting)
            """)
        }

        if !precedingSegments.isEmpty {
            let contextLines = precedingSegments.map { seg in
                let text = seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
                return "- \(seg.effectiveSpeakerDisplayName)：\(text)"
            }
            sections.append("""
            【前文只读上下文（仅用于保持语境连贯，请勿输出这些片段）】
            \(contextLines.joined(separator: "\n"))
            """)
        }

        let inputItems = batch.map { seg in
            BatchInputItem(
                chunkId: seg.chunkId,
                speaker: seg.effectiveSpeakerDisplayName,
                text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let batchJSON = (try? encoder.encode(inputItems)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

        sections.append("""
        【待润色片段（请严格按 chunkId 原样一一对应返回 JSON）】
        \(batchJSON)
        """)

        return [
            OpenAIChatMessage(role: "system", content: Self.systemPrompt),
            OpenAIChatMessage(role: "user", content: sections.joined(separator: "\n\n"))
        ]
    }

    public static func parseModelResponse(_ rawOutput: String) -> [(chunkId: String, text: String)] {
        let stripped = stripMarkdownCodeFences(rawOutput)
        guard !stripped.isEmpty else { return [] }

        let candidates = extractJSONCandidates(from: stripped)
        let decoder = JSONDecoder()

        for candidate in candidates {
            guard let data = candidate.data(using: .utf8) else { continue }
            if let envelope = try? decoder.decode(ResponseEnvelope.self, from: data) {
                return envelope.items.map { (chunkId: $0.chunkId, text: $0.text) }
            }
            if let array = try? decoder.decode([ResponseItem].self, from: data) {
                return array.map { (chunkId: $0.chunkId, text: $0.text) }
            }
        }
        return []
    }

    public static func validatePolishedText(_ polished: String, raw: String) -> String? {
        let trimmedPolished = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPolished.isEmpty, !trimmedRaw.isEmpty else {
            return nil
        }

        let maxAllowed = max(trimmedRaw.count * 2 + 24, Int(Double(trimmedRaw.count) * 2.5))
        if trimmedPolished.count > maxAllowed {
            return nil
        }

        if trimmedRaw.count >= 12 {
            let minAllowed = max(2, Int(Double(trimmedRaw.count) * 0.30))
            if trimmedPolished.count < minAllowed {
                return nil
            }
        }

        return trimmedPolished
    }

    public static func filterValidatedUpdates(
        parsedItems: [(chunkId: String, text: String)],
        batch: [TranscriptSegment]
    ) -> [String: String] {
        var rawByChunkId: [String: String] = [:]
        rawByChunkId.reserveCapacity(batch.count)
        for seg in batch {
            rawByChunkId[seg.chunkId] = seg.text
        }

        var accepted: [String: String] = [:]
        accepted.reserveCapacity(batch.count)

        for item in parsedItems {
            let id = item.chunkId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, accepted[id] == nil, let raw = rawByChunkId[id] else {
                continue
            }
            if let validated = validatePolishedText(item.text, raw: raw) {
                accepted[id] = validated
            }
        }
        return accepted
    }

    public func polishSegments(
        targetSegments: [TranscriptSegment],
        allVisibleSegments: [TranscriptSegment],
        context: TranscriptPolishContext,
        backend: any TranscriptPolishCompleting,
        isEgressAllowed: @escaping @Sendable () async -> Bool,
        onBatchCompleted: (@Sendable ([String], [String: String], Int, Int) async throws -> Void)? = nil,
        onProgress: (@Sendable (Int, Int) async -> Void)? = nil
    ) async throws -> TranscriptPolishBatchResult {
        let validTargets = targetSegments.filter(\.isVisibleInTranscript)
        guard !validTargets.isEmpty else {
            return TranscriptPolishBatchResult(
                polishedByChunkId: [:],
                attemptedCount: 0,
                acceptedCount: 0,
                skippedCount: 0
            )
        }

        let batches = splitIntoBatches(validTargets)
        let totalCount = validTargets.count
        var completedCount = 0
        var allAccepted: [String: String] = [:]
        allAccepted.reserveCapacity(totalCount)

        // Index visible segments for fast rolling-context lookup
        var indexByChunkId: [String: Int] = [:]
        indexByChunkId.reserveCapacity(allVisibleSegments.count)
        for (idx, seg) in allVisibleSegments.enumerated() {
            indexByChunkId[seg.chunkId] = idx
        }

        for batch in batches {
            try Task.checkCancellation()
            guard await isEgressAllowed() else {
                throw TranscriptPolisherError.egressDisabled
            }

            let preceding = resolvePrecedingSegments(
                before: batch.first,
                in: allVisibleSegments,
                indexByChunkId: indexByChunkId,
                polishedSoFar: allAccepted
            )

            let messages = buildMessages(
                context: context,
                precedingSegments: preceding,
                batch: batch
            )

            let rawOutput = try await backend.completeText(
                messages: messages,
                lane: "polish",
                modelOverride: context.modelOverride,
                sessionId: context.sessionId,
                maxTokens: nil,
                temperature: temperature
            )

            try Task.checkCancellation()
            guard await isEgressAllowed() else {
                throw TranscriptPolisherError.egressDisabled
            }

            let parsed = Self.parseModelResponse(rawOutput)
            let batchAccepted = Self.filterValidatedUpdates(parsedItems: parsed, batch: batch)
            let batchChunkIds = batch.map(\.chunkId)
            let nextCompletedCount = completedCount + batch.count

            if let onBatchCompleted {
                try await onBatchCompleted(batchChunkIds, batchAccepted, nextCompletedCount, totalCount)
            }

            for (chunkId, text) in batchAccepted {
                allAccepted[chunkId] = text
            }
            completedCount = nextCompletedCount

            if let onProgress {
                await onProgress(completedCount, totalCount)
            }
        }

        return TranscriptPolishBatchResult(
            polishedByChunkId: allAccepted,
            attemptedCount: totalCount,
            acceptedCount: allAccepted.count,
            skippedCount: max(0, totalCount - allAccepted.count)
        )
    }

    // MARK: - Private Helpers

    private func resolvePrecedingSegments(
        before firstTarget: TranscriptSegment?,
        in allVisibleSegments: [TranscriptSegment],
        indexByChunkId: [String: Int],
        polishedSoFar: [String: String]
    ) -> [TranscriptSegment] {
        guard rollingContextSegments > 0,
              let firstTarget,
              let idx = indexByChunkId[firstTarget.chunkId],
              idx > 0 else {
            return []
        }
        let startIdx = max(0, idx - rollingContextSegments)
        return allVisibleSegments[startIdx..<idx].map { seg in
            if let updated = polishedSoFar[seg.chunkId] {
                var copy = seg
                copy.polishedText = updated
                return copy
            }
            return seg
        }
    }

    private static func stripMarkdownCodeFences(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        if !lines.isEmpty && lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractJSONCandidates(from text: String) -> [String] {
        var candidates: [String] = [text]
        if let objStart = text.firstIndex(of: "{"),
           let objEnd = text.lastIndex(of: "}"),
           objStart <= objEnd {
            let slice = String(text[objStart...objEnd])
            if slice != text {
                candidates.append(slice)
            }
        }
        if let arrStart = text.firstIndex(of: "["),
           let arrEnd = text.lastIndex(of: "]"),
           arrStart <= arrEnd {
            let slice = String(text[arrStart...arrEnd])
            if slice != text {
                candidates.append(slice)
            }
        }
        return candidates
    }
}
