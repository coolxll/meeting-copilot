import Foundation

public struct PostMeetingSummaryResult: Sendable, Equatable {
    public let summaryMarkdown: String
    public let summaryFileURL: URL
    public let obsidianExportURL: URL?
    public let provider: CopilotProviderID
    public let externalUrl: String?

    public init(
        summaryMarkdown: String,
        summaryFileURL: URL,
        obsidianExportURL: URL?,
        provider: CopilotProviderID,
        externalUrl: String?
    ) {
        self.summaryMarkdown = summaryMarkdown
        self.summaryFileURL = summaryFileURL
        self.obsidianExportURL = obsidianExportURL
        self.provider = provider
        self.externalUrl = externalUrl
    }
}

public enum PostMeetingSummarizerError: Error, LocalizedError, Sendable {
    case emptyTranscript
    case egressDisabled
    case generationFailed(String)
    case archiveFailed(
        summaryMarkdown: String,
        summaryFileURL: URL?,
        provider: CopilotProviderID,
        externalUrl: String?,
        underlyingMessage: String
    )

    public var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return "当前会话暂无可用的逐字稿或微书签，无法生成终稿纪要"
        case .egressDisabled:
            return "本场已关闭 AI 外发，已中止远端终稿生成"
        case .generationFailed(let msg):
            return "生成终稿纪要失败：\(msg)"
        case .archiveFailed(_, let summaryFileURL, _, _, let underlyingMessage):
            if summaryFileURL != nil {
                return "终稿纪要已生成并保存到本地，但导出到 Obsidian 失败：\(underlyingMessage)"
            }
            return "终稿纪要已生成，但保存到本地失败：\(underlyingMessage)"
        }
    }
}

/// Generates a post-meeting structured summary from full `transcript.md`, `bookmarks.jsonl`, and non-downvoted
/// sidebar `cards.jsonl`, writes `summary.md` atomically, and optionally exports a single Markdown note to
/// Obsidian Vault (never touching audio chunks).
///
/// - Web Bridge providers upload `transcript.md` as an attachment in a single turn.
/// - OpenAI-Compatible API mode automatically chunks long transcripts (> 24,000 chars) into ~14,000-char
///   overlapping slices, summarizes each chunk, and synthesizes the final structured minutes.
public struct PostMeetingSummarizer: Sendable {
    public static let defaultChunkingThresholdChars = 24_000
    public static let defaultChunkSizeChars = 14_000
    public static let defaultChunkOverlapChars = 600

    public let chunkingThresholdChars: Int
    public let chunkSizeChars: Int
    public let chunkOverlapChars: Int

    public init(
        chunkingThresholdChars: Int = PostMeetingSummarizer.defaultChunkingThresholdChars,
        chunkSizeChars: Int = PostMeetingSummarizer.defaultChunkSizeChars,
        chunkOverlapChars: Int = PostMeetingSummarizer.defaultChunkOverlapChars
    ) {
        self.chunkingThresholdChars = max(1_000, chunkingThresholdChars)
        self.chunkSizeChars = max(500, chunkSizeChars)
        self.chunkOverlapChars = max(0, min(chunkOverlapChars, self.chunkSizeChars / 4))
    }

    public static func buildSummaryPrompt(
        session: LoadedSession,
        cards: [InsightCard] = [],
        glossary: String? = nil,
        customPrompt: String? = nil
    ) -> String {
        let meta = session.metadata
        let trimmedCustom = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var lines: [String] = [
            "请根据附件中的会议逐字稿，整理一份清晰、自然、易读的中文会议纪要（Markdown 格式）。",
            "- 会议主题：\(meta.title)",
            "- 场景：\(meta.scenario.displayName)",
            "- 时间：\(MeetingCoding.formatDateOnly(meta.startedAt))",
            "- 要求：忠实于会议讨论内容，不编造未提及的数字或结论；结合上下文与词表自动修正语音转写（ASR）的同音错别字；行文精炼有条理，无需在每句话后面堆砌时间戳或单独罗列原话索引。"
        ]

        if !meta.boundDirs.isEmpty {
            lines.append("- 关联目录：\(meta.boundDirs.joined(separator: "；"))")
        }

        if let normalizedGlossary = ContextPackLoader.normalizedGlossary(glossary) {
            lines.append("")
            lines.append("【专有词表与 ASR 纠偏】\n\(normalizedGlossary)")
        }

        if !session.bookmarks.isEmpty {
            lines.append("")
            lines.append("【会中人工重点标记（请在纪要中覆盖）】")
            for bm in session.bookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("- [\(clock)] \(note.isEmpty ? "重点标记" : note)")
            }
        }

        let validCards = cards.filter { $0.feedback != .down }
        if !validCards.isEmpty {
            lines.append("")
            lines.append("【会中参考要点】")
            for card in validCards {
                let cleanBody = card.body
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                lines.append("- \(card.title)：\(cleanBody)")
            }
        }

        lines.append("")
        if !trimmedCustom.isEmpty {
            lines.append(trimmedCustom)
        } else {
            lines.append(Self.scenarioTemplate(for: meta.scenario))
        }
        return lines.joined(separator: "\n")
    }

    /// Splits a long Markdown transcript into overlapping chunks aligned to line boundaries whenever possible.
    public static func splitTranscriptIntoChunks(
        _ transcriptMD: String,
        chunkSizeChars: Int = defaultChunkSizeChars,
        overlapChars: Int = defaultChunkOverlapChars
    ) -> [String] {
        let effectiveChunkSize = max(500, chunkSizeChars)
        let effectiveOverlap = max(0, min(overlapChars, effectiveChunkSize / 4))
        guard transcriptMD.count > effectiveChunkSize else {
            return [transcriptMD]
        }

        let lines = transcriptMD.components(separatedBy: "\n")
        var chunks: [String] = []
        var currentLines: [String] = []
        var currentLen = 0

        for line in lines {
            let lineLen = line.count + 1
            if !currentLines.isEmpty && currentLen + lineLen > effectiveChunkSize {
                chunks.append(currentLines.joined(separator: "\n"))

                // Seed next chunk with trailing overlap lines
                var overlapLines: [String] = []
                var overlapLen = 0
                for prev in currentLines.reversed() {
                    if overlapLen + prev.count + 1 > effectiveOverlap && !overlapLines.isEmpty {
                        break
                    }
                    overlapLines.append(prev)
                    overlapLen += prev.count + 1
                    if overlapLen >= effectiveOverlap {
                        break
                    }
                }
                currentLines = Array(overlapLines.reversed())
                currentLen = overlapLen
            }

            if line.count > effectiveChunkSize {
                // Single giant line fallback: slice directly by characters
                if !currentLines.isEmpty {
                    chunks.append(currentLines.joined(separator: "\n"))
                    currentLines.removeAll()
                    currentLen = 0
                }
                var idx = line.startIndex
                while idx < line.endIndex {
                    let end = line.index(idx, offsetBy: effectiveChunkSize, limitedBy: line.endIndex) ?? line.endIndex
                    chunks.append(String(line[idx..<end]))
                    if end == line.endIndex { break }
                    let backStep = min(effectiveOverlap, line.distance(from: idx, to: end))
                    idx = line.index(end, offsetBy: -backStep)
                }
            } else {
                currentLines.append(line)
                currentLen += lineLen
            }
        }

        if !currentLines.isEmpty {
            chunks.append(currentLines.joined(separator: "\n"))
        }
        return chunks
    }

    public func generateAndArchive(
        session: LoadedSession,
        provider: CopilotProviderID,
        backend: any CopilotBackend,
        store: SessionStore,
        obsidianVaultPath: String?,
        obsidianSubdirectory: String = "Meetings",
        obsidianIncludeRawTranscript: Bool = true,
        cards: [InsightCard] = [],
        glossary: String? = nil,
        customPrompt: String? = nil,
        thinkingEffort: String? = nil,
        initialCursor: CopilotThreadCursor? = nil,
        onCursorUpdated: (@Sendable (CopilotThreadCursor) async -> Void)? = nil,
        isEgressAllowed: @escaping @Sendable () async -> Bool,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> PostMeetingSummaryResult {
        let visibleSegments = session.segments.filter(\.isVisibleInTranscript)
        guard !visibleSegments.isEmpty || !session.bookmarks.isEmpty else {
            throw PostMeetingSummarizerError.emptyTranscript
        }

        let transcriptMD = SessionStore.renderTranscriptMarkdown(
            metadata: session.metadata,
            segments: session.segments,
            bookmarks: session.bookmarks
        )

        let shouldChunkForAPI = (provider == .openaiCompatible) && (transcriptMD.count > chunkingThresholdChars)

        let finalSummaryText: String
        let externalUrl: String?

        if shouldChunkForAPI {
            finalSummaryText = try await generateChunkedAPISummary(
                session: session,
                transcriptMD: transcriptMD,
                cards: cards,
                glossary: glossary,
                customPrompt: customPrompt,
                provider: provider,
                backend: backend,
                isEgressAllowed: isEgressAllowed,
                onProgress: onProgress
            )
            externalUrl = nil
        } else {
            try await ensureEgressAllowed(isEgressAllowed)
            let attachment = CopilotAttachment(
                name: "\(session.metadata.sessionId)_transcript.md",
                mimeType: "text/markdown",
                utf8Text: transcriptMD
            )
            let prompt = Self.buildSummaryPrompt(
                session: session,
                cards: cards,
                glossary: glossary,
                customPrompt: customPrompt
            )
            let (text, extUrl) = try await runSinglePass(
                sessionId: session.metadata.sessionId,
                prompt: prompt,
                attachment: attachment,
                provider: provider,
                backend: backend,
                thinkingEffort: thinkingEffort,
                initialCursor: initialCursor,
                onCursorUpdated: onCursorUpdated,
                onProgress: onProgress
            )
            finalSummaryText = text
            externalUrl = extUrl
        }

        let trimmed = finalSummaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PostMeetingSummarizerError.generationFailed("模型返回空纪要内容")
        }

        let summaryFileURL: URL
        do {
            summaryFileURL = try await store.saveSummary(trimmed, sessionId: session.metadata.sessionId)
        } catch {
            throw PostMeetingSummarizerError.archiveFailed(
                summaryMarkdown: trimmed,
                summaryFileURL: nil,
                provider: provider,
                externalUrl: externalUrl,
                underlyingMessage: error.localizedDescription
            )
        }

        var obsidianURL: URL?
        let vaultTrimmed = obsidianVaultPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !vaultTrimmed.isEmpty {
            var targetDir = URL(fileURLWithPath: (vaultTrimmed as NSString).expandingTildeInPath, isDirectory: true)
            let sub = obsidianSubdirectory
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !sub.isEmpty {
                targetDir = targetDir.appendingPathComponent(sub, isDirectory: true)
            }
            let exporter = ObsidianExporter()
            do {
                obsidianURL = try exporter.export(
                    session: session,
                    summary: trimmed,
                    toDirectory: targetDir,
                    overwriteExisting: true,
                    includeRawTranscript: obsidianIncludeRawTranscript
                )
            } catch {
                throw PostMeetingSummarizerError.archiveFailed(
                    summaryMarkdown: trimmed,
                    summaryFileURL: summaryFileURL,
                    provider: provider,
                    externalUrl: externalUrl,
                    underlyingMessage: error.localizedDescription
                )
            }
        }

        return PostMeetingSummaryResult(
            summaryMarkdown: trimmed,
            summaryFileURL: summaryFileURL,
            obsidianExportURL: obsidianURL,
            provider: provider,
            externalUrl: externalUrl
        )
    }

    // MARK: - Execution Helpers

    private func ensureEgressAllowed(_ isEgressAllowed: @Sendable () async -> Bool) async throws {
        try Task.checkCancellation()
        guard await isEgressAllowed() else {
            throw PostMeetingSummarizerError.egressDisabled
        }
    }

    private func generateChunkedAPISummary(
        session: LoadedSession,
        transcriptMD: String,
        cards: [InsightCard],
        glossary: String? = nil,
        customPrompt: String? = nil,
        provider: CopilotProviderID,
        backend: any CopilotBackend,
        isEgressAllowed: @escaping @Sendable () async -> Bool,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> String {
        let chunks = Self.splitTranscriptIntoChunks(
            transcriptMD,
            chunkSizeChars: chunkSizeChars,
            overlapChars: chunkOverlapChars
        )
        var chunkSummaries: [String] = []
        let total = chunks.count
        let normalizedGlossary = ContextPackLoader.normalizedGlossary(glossary)

        for (index, chunk) in chunks.enumerated() {
            try await ensureEgressAllowed(isEgressAllowed)
            let partNum = index + 1
            if let onProgress {
                await onProgress("正在分段整理长逐字稿（\(partNum)/\(total)）…")
            }

            var chunkLines: [String] = [
                "【会后长逐字稿分段摘要 · 第 \(partNum)/\(total) 段】",
                "- 会议主题：\(session.metadata.title)",
                "- 场景模式：\(session.metadata.scenario.displayName)",
                "- 语音转写（ASR）容错：逐字稿为实时语音转写，可能存在同音误识或漏否定词（如 gRPC/GRC、幂等/密等、灰度/会度、异步/义务等）；请结合上下文与专有词表还原真实术语与原意，避免照搬错别字。",
                "- 要求：提炼本段核心结论、方案权衡、暴露的风险/分歧、明确承诺与 Action Items，每条重要信息必须保留 `[HH:mm]` 原话时间戳证据，严禁编造。"
            ]
            if let normalizedGlossary {
                chunkLines.append("")
                chunkLines.append("【专有词表与常见 ASR 谐音纠偏】\n\(normalizedGlossary)")
            }
            chunkLines.append("")
            chunkLines.append("【第 \(partNum)/\(total) 段逐字稿】")
            chunkLines.append(chunk)
            let chunkPrompt = chunkLines.joined(separator: "\n")

            let partSummary: String
            if let apiBackend = backend as? OpenAICompatibleCopilotBackend {
                partSummary = try await apiBackend.completeText(
                    messages: [
                        .system(session.metadata.scenario.roleInstruction),
                        .user(chunkPrompt)
                    ],
                    lane: "summary",
                    sessionId: session.metadata.sessionId
                )
            } else {
                let (text, _) = try await runSinglePass(
                    sessionId: session.metadata.sessionId,
                    prompt: chunkPrompt,
                    attachment: nil,
                    provider: provider,
                    backend: backend,
                    onProgress: nil
                )
                partSummary = text
            }
            chunkSummaries.append("### 分段摘要 \(partNum)/\(total)\n\(partSummary.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        try await ensureEgressAllowed(isEgressAllowed)
        if let onProgress {
            await onProgress("正在合并 \(total) 段摘要生成终稿纪要…")
        }

        let mergePrompt = buildMergePrompt(
            session: session,
            chunkSummaries: chunkSummaries,
            cards: cards,
            glossary: glossary,
            customPrompt: customPrompt
        )

        if let apiBackend = backend as? OpenAICompatibleCopilotBackend {
            let stream = apiBackend.sendMessages(
                requestId: "summary_merge_\(UUID().uuidString.prefix(8))",
                messages: [
                    .system(session.metadata.scenario.roleInstruction),
                    .user(mergePrompt)
                ],
                lane: "summary",
                sessionId: session.metadata.sessionId,
                provider: provider
            )
            let (mergedText, _) = try await consumeStream(stream, onProgress: onProgress)
            return mergedText
        } else {
            let (mergedText, _) = try await runSinglePass(
                sessionId: session.metadata.sessionId,
                prompt: mergePrompt,
                attachment: nil,
                provider: provider,
                backend: backend,
                onProgress: onProgress
            )
            return mergedText
        }
    }

    private func buildMergePrompt(
        session: LoadedSession,
        chunkSummaries: [String],
        cards: [InsightCard],
        glossary: String? = nil,
        customPrompt: String? = nil
    ) -> String {
        let baseHeader = Self.buildSummaryPrompt(
            session: session,
            cards: cards,
            glossary: glossary,
            customPrompt: customPrompt
        )
        return """
        \(baseHeader)

        ---

        【各分段摘要（共 \(chunkSummaries.count) 段，请去重合并为一份精炼完整的终稿纪要）】
        \(chunkSummaries.joined(separator: "\n\n"))
        """
    }

    private func runSinglePass(
        sessionId: String,
        prompt: String,
        attachment: CopilotAttachment?,
        provider: CopilotProviderID,
        backend: any CopilotBackend,
        thinkingEffort: String? = nil,
        initialCursor: CopilotThreadCursor? = nil,
        onCursorUpdated: (@Sendable (CopilotThreadCursor) async -> Void)? = nil,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> (text: String, externalUrl: String?) {
        if let apiBackend = backend as? OpenAICompatibleCopilotBackend, provider == .openaiCompatible {
            var fullPrompt = prompt
            if let attachment, let attachmentText = attachment.decodedUTF8Text, !attachmentText.isEmpty {
                fullPrompt += "\n\n【附件：\(attachment.name)】\n\(attachmentText)"
            }
            let stream = apiBackend.sendMessages(
                requestId: "summary_\(UUID().uuidString.prefix(8))",
                messages: [.user(fullPrompt)],
                lane: "summary",
                sessionId: sessionId,
                provider: provider
            )
            return try await consumeStream(stream, onCursorUpdated: onCursorUpdated, onProgress: onProgress)
        }

        let reqId = "summary_\(UUID().uuidString.prefix(8))"
        let cursors: [CopilotProviderID: CopilotThreadCursor] = initialCursor.map { [provider: $0] } ?? [:]
        let stream: AsyncThrowingStream<CopilotStreamEvent, Error>
        if let bridgeBackend = backend as? LocalCopilotBridgeServer, let thinkingEffort, !thinkingEffort.isEmpty {
            stream = bridgeBackend.sendRequest(
                requestId: reqId,
                providers: [provider],
                prompt: prompt,
                cursors: cursors,
                attachment: attachment,
                thinkingEffort: thinkingEffort
            )
        } else {
            stream = backend.sendRequest(
                requestId: reqId,
                providers: [provider],
                prompt: prompt,
                cursors: cursors,
                attachment: attachment
            )
        }
        return try await consumeStream(stream, onCursorUpdated: onCursorUpdated, onProgress: onProgress)
    }

    private func consumeStream(
        _ stream: AsyncThrowingStream<CopilotStreamEvent, Error>,
        onCursorUpdated: (@Sendable (CopilotThreadCursor) async -> Void)? = nil,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> (text: String, externalUrl: String?) {
        var finalText = ""
        var externalUrl: String?
        var providerError: String?
        var didComplete = false

        for try await event in stream {
            switch event {
            case .started(_, let url):
                if let url, !url.isEmpty { externalUrl = url }
            case .snapshot(_, let text):
                finalText = text
                if let onProgress { await onProgress(text) }
            case .delta(_, let delta):
                finalText += delta
                if let onProgress { await onProgress(finalText) }
            case .completed(_, let fullText, let cursor, let url):
                didComplete = true
                finalText = fullText
                externalUrl = url ?? cursor.externalUrl ?? externalUrl
                if let onCursorUpdated { await onCursorUpdated(cursor) }
                if let onProgress { await onProgress(fullText) }
            case .failed(_, let message):
                providerError = message
            }
        }

        if let err = providerError {
            throw PostMeetingSummarizerError.generationFailed(err)
        }
        if !didComplete {
            try Task.checkCancellation()
            throw PostMeetingSummarizerError.generationFailed("模型流式生成未正常完成")
        }

        let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw PostMeetingSummarizerError.generationFailed("模型返回空纪要内容")
        }
        return (trimmed, externalUrl)
    }

    private static func scenarioTemplate(for scenario: ScenarioProfile) -> String {
        switch scenario {
        case .auto:
            return """
            建议按以下结构自然呈现（可根据实际内容增减，保持简洁）：
            ## 核心结论
            ## 关键讨论与共识
            ## 待办事项（表格：事项 | 责任人 | 时间/备注）
            ## 待确认与风险
            """
        case .techReview:
            return """
            建议按以下结构自然呈现（可根据实际内容增减，保持简洁）：
            ## 核心结论
            ## 方案讨论与关键权衡
            ## 风险、边界条件与待确认项
            ## 下一步行动（表格：事项 | 责任人 | 备注）
            """
        case .productReview:
            return """
            建议按以下结构自然呈现（可根据实际内容增减，保持简洁）：
            ## 核心结论与需求范围（Scope / Non-goals）
            ## 业务目标与关键指标
            ## 交互/异常分支、依赖与待确认项
            ## 验收标准与后续排期（表格：事项 | 责任人 | 时间/备注）
            """
        case .interview:
            return """
            建议按以下结构自然呈现（保持客观简洁）：
            ## 综合评价
            ## 核心问答与亮点
            ## 薄弱点与待验证问题
            ## 后续建议
            """
        case .oneOnOne:
            return """
            建议按以下结构自然呈现（保持简洁）：
            ## 核心同步结论
            ## 共识与关注点
            ## 后续行动（表格：事项 | 责任人 | 时间节点）
            """
        case .offline:
            return """
            建议按以下结构自然呈现（保持简洁）：
            ## 核心主题与观点
            ## 关键方法与案例
            ## 启发与行动项
            """
        }
    }
}
