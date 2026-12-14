import AppKit
import Foundation
import MeetingCopilotCore

extension MeetingCoordinator {
    public var expiredAudioTotalBytes: Int64 {
        expiredAudioCandidates.reduce(0) { $0 + $1.totalBytes }
    }

    public var formattedExpiredAudioSize: String {
        ByteCountFormatter.string(fromByteCount: expiredAudioTotalBytes, countStyle: .file)
    }

    public var canGeneratePostMeetingSummary: Bool {
        !isSessionActive && currentSession != nil && (!visibleSegments.isEmpty || !bookmarks.isEmpty)
    }

    // MARK: - Local Agent Handoff (Allowed Even When `aiEgressDisabled == true`)

    public func refreshHerdrAgents(forceProbe: Bool = false) async {
        isRefreshingHerdr = true
        defer { isRefreshingHerdr = false }
        let available = await handoffDispatcher.isHerdrAvailable(forceRefresh: forceProbe)
        herdrAvailable = available
        if available {
            activeHerdrAgents = await handoffDispatcher.listActiveHerdrAgents()
        } else {
            activeHerdrAgents = []
        }
    }

    public func dispatchSelectionToAgy(customQuestion: String? = nil) async {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("请先开始或加载一场会议")
            return
        }
        isDispatchingHandoff = true
        defer { isDispatchingHandoff = false }

        let question = effectiveFollowUp(customQuestion)
        let pack = SelectionContextPacker.packForAgent(
            session: loaded,
            selection: currentSelection,
            action: .handoffAgy,
            targetLabel: "agy",
            userQuestion: question,
            contextPack: loadedContextPack
        )
        do {
            let res = try await handoffDispatcher.dispatchToAgy(
                sessionId: loaded.metadata.sessionId,
                markdown: pack.markdown,
                boundDirs: activeBoundDirs
            )
            followUpDraft = ""
            showToast(res.userMessage)
        } catch {
            showToast("丢给 agy 失败：\(error.localizedDescription)")
        }
    }

    public func dispatchSelectionToNewTerminalAgent(
        kind: TerminalAgentKind? = nil,
        customQuestion: String? = nil
    ) async {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("请先开始或加载一场会议")
            return
        }
        isDispatchingHandoff = true
        defer { isDispatchingHandoff = false }

        let targetKind = kind ?? config.defaultTerminalAgent
        let question = effectiveFollowUp(customQuestion)
        let pack = SelectionContextPacker.packForAgent(
            session: loaded,
            selection: currentSelection,
            action: .handoffTerminalAgent,
            targetLabel: targetKind.displayName,
            userQuestion: question,
            contextPack: loadedContextPack
        )
        do {
            let res = try await handoffDispatcher.dispatchToNewTerminalAgent(
                sessionId: loaded.metadata.sessionId,
                kind: targetKind,
                markdown: pack.markdown,
                boundDirs: activeBoundDirs
            )
            followUpDraft = ""
            showToast(res.userMessage)
        } catch {
            showToast("丢给 \(targetKind.displayName) 失败：\(error.localizedDescription)")
        }
    }

    public func dispatchSelectionToExistingHerdrAgent(
        _ agent: HerdrActiveAgent,
        customQuestion: String? = nil
    ) async {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("请先开始或加载一场会议")
            return
        }
        isDispatchingHandoff = true
        defer { isDispatchingHandoff = false }

        let question = effectiveFollowUp(customQuestion)
        let pack = SelectionContextPacker.packForAgent(
            session: loaded,
            selection: currentSelection,
            action: .handoffTerminalAgent,
            targetLabel: agent.displayLabel,
            userQuestion: question,
            contextPack: loadedContextPack
        )
        do {
            let res = try await handoffDispatcher.dispatchToExistingHerdrAgent(
                sessionId: loaded.metadata.sessionId,
                target: agent.targetIdentifier,
                markdown: pack.markdown
            )
            followUpDraft = ""
            showToast(res.userMessage)
        } catch {
            showToast("投递到 Herdr 窗格失败：\(error.localizedDescription)")
        }
    }

    public func copySelectionWithContext(customQuestion: String? = nil) async {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("当前没有可复制的会话")
            return
        }
        let question = effectiveFollowUp(customQuestion)
        let pack = SelectionContextPacker.packForAgent(
            session: loaded,
            selection: currentSelection,
            action: .copyWithContext,
            targetLabel: "clipboard",
            userQuestion: question,
            contextPack: loadedContextPack
        )
        do {
            let res = try await handoffDispatcher.copyWithContext(
                sessionId: loaded.metadata.sessionId,
                markdown: pack.markdown
            )
            followUpDraft = ""
            showToast(res.userMessage)
        } catch {
            writeToPasteboard(pack.markdown)
            showToast("已复制带上下文的交接内容到剪贴板")
        }
    }

    func effectiveFollowUp(_ customQuestion: String?) -> String? {
        let raw = customQuestion ?? followUpDraft
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Post-Meeting Summary & Obsidian Archive (v1.3)

    public enum SummaryTargetOption: Identifiable, Hashable, Sendable {
        case webBridge(CopilotProviderID)
        case openAIModel(String)
        case localCLI(TerminalAgentKind)

        public var id: String {
            switch self {
            case .webBridge(let provider): return "web:\(provider.rawValue)"
            case .openAIModel(let model): return "api:\(model)"
            case .localCLI(let agent): return "cli:\(agent.rawValue)"
            }
        }

        public var displayName: String {
            switch self {
            case .webBridge(let provider): return "网页会话 · \(provider.displayName)"
            case .openAIModel(let model): return "API · \(model)"
            case .localCLI(let agent): return "本地 CLI · \(agent.displayName)"
            }
        }
    }

    public var availableSummaryTargets: [SummaryTargetOption] {
        var options: [SummaryTargetOption] = []
        if bridgeStatus.isConnected, bridgeServer != nil {
            for provider in bridgeStatus.loggedInProviders {
                options.append(.webBridge(provider))
            }
        }
        if isOpenAIAPIConfigured {
            var seenModels: Set<String> = []
            for raw in [
                config.effectiveSummaryModel,
                config.effectiveSlowModel,
                config.openAICompatModel,
                config.effectiveFastModel
            ] {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && seenModels.insert(trimmed).inserted {
                    options.append(.openAIModel(trimmed))
                }
            }
        }
        if activeLocalCLIBackend != nil {
            options.append(.localCLI(config.localCLIAgent))
        }
        return options
    }

    public func generatePostMeetingSummaryAndArchive(targetOverride: SummaryTargetOption? = nil) async {
        guard !isGeneratingSummary else { return }
        guard let initialLoaded = buildCurrentLoadedSession() else {
            showToast("没有可总结的会议会话")
            return
        }
        if aiEgressDisabled {
            showToast("本场已关闭 AI 外发，无法生成远端终稿纪要（仍可本地导出纯逐字稿至 Obsidian）")
            return
        }
        guard let (backend, provider) = resolveSummaryBackendAndProvider(targetOverride: targetOverride) else {
            showToast("请先连接并登录 Chrome 伴侣插件、配置轻量 OpenAI 兼容 API，或启用本地 CLI 引擎")
            return
        }

        let targetSessionId = initialLoaded.metadata.sessionId
        activeSummaryGeneration &+= 1
        let summaryGen = activeSummaryGeneration
        isGeneratingSummary = true

        let summaryCardId = "summary_\(UUID().uuidString.prefix(8))"
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeSummaryGeneration == summaryGen {
                    self.isGeneratingSummary = false
                    self.activeSummaryTask = nil
                }
            }
            await self.runPostMeetingSummaryInCurrentTask(
                summaryGen: summaryGen,
                targetSessionId: targetSessionId,
                summaryCardId: summaryCardId,
                initialLoaded: initialLoaded,
                provider: provider,
                backend: backend
            )
        }
        activeSummaryTask = task
        await task.value
    }

    func runPostMeetingSummaryInCurrentTask(
        summaryGen: Int,
        targetSessionId: String,
        summaryCardId: String,
        initialLoaded: LoadedSession,
        provider: CopilotProviderID,
        backend: any CopilotBackend
    ) async {
        let isStillValid: () -> Bool = {
            !Task.isCancelled
                && !self.aiEgressDisabled
                && self.activeSummaryGeneration == summaryGen
                && self.currentSession?.sessionId == targetSessionId
        }

        let initialTitle = "终稿纪要 · \(initialLoaded.metadata.title)"

        // Step A: Wait up to 30s for pending/transcribing tail chunks to finish before generating summary.
        let waitDeadline = Date().addingTimeInterval(30.0)
        while isStillValid() {
            let pendingCount: Int
            if let diskSession = try? await store.loadSession(sessionId: targetSessionId) {
                pendingCount = diskSession.segments.filter {
                    $0.status == .pending || $0.status == .transcribing
                }.count
            } else {
                pendingCount = segments.filter {
                    $0.status == .pending || $0.status == .transcribing
                }.count
            }
            guard pendingCount > 0 else { break }
            if Date() >= waitDeadline { break }

            liveQACard = CopilotCard(
                id: summaryCardId,
                timestamp: Date(),
                title: initialTitle,
                mode: .summary,
                providers: [provider],
                responses: [
                    provider: CopilotProviderResponse(
                        provider: provider,
                        text: "正在等待尾段转写完成（剩余 \(pendingCount) 段）…",
                        isStreaming: true
                    )
                ]
            )

            do {
                try await Task.sleep(nanoseconds: 400_000_000)
            } catch {
                if liveQACard?.id == summaryCardId {
                    liveQACard = nil
                }
                return
            }
        }
        guard isStillValid() else {
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
            return
        }

        // Step B: Reload fresh session from disk so late-arriving tail transcripts are included.
        var freshSession: LoadedSession
        if let reloaded = try? await store.loadSession(sessionId: targetSessionId) {
            freshSession = reloaded
            if currentSession?.sessionId == targetSessionId {
                self.replaceTranscriptState(segments: reloaded.segments, bookmarks: reloaded.bookmarks)
                self.currentSession = reloaded.metadata
            }
        } else {
            freshSession = initialLoaded
        }
        guard isStillValid() else {
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
            return
        }

        // Step C: Warn user if any segments are still failed, pending, or transcribing.
        let missingSegments = freshSession.segments.filter {
            $0.status == .failed || $0.status == .pending || $0.status == .transcribing
        }
        if !missingSegments.isEmpty {
            let formattedRanges = missingSegments.prefix(6).map { seg -> String in
                let start = MeetingCoding.formatOffset(seg.startOffsetSec)
                let end = MeetingCoding.formatOffset(max(seg.startOffsetSec, seg.endOffsetSec))
                return "[\(start)]–[\(end)]"
            }
            var rangesSummary = formattedRanges.joined(separator: "、")
            if missingSegments.count > 6 {
                rangesSummary += " 等共 \(missingSegments.count) 段"
            }

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "存在未完成的转写片段"
            alert.informativeText = "仍有 \(missingSegments.count) 个音频片段未完成转写（\(rangesSummary)），现在生成终稿可能会缺失这部分内容。建议先重试失败片段，或继续生成。"
            alert.addButton(withTitle: "继续生成终稿")
            alert.addButton(withTitle: "取消去重传")
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            if response != .alertFirstButtonReturn {
                if liveQACard?.id == summaryCardId {
                    liveQACard = nil
                }
                return
            }
            guard isStillValid() else {
                if liveQACard?.id == summaryCardId {
                    liveQACard = nil
                }
                return
            }
            // Reload once more after modal confirmation so any tail chunks finalized while the dialog was open are included.
            if let postAlertReload = try? await store.loadSession(sessionId: targetSessionId) {
                freshSession = postAlertReload
                if currentSession?.sessionId == targetSessionId {
                    self.replaceTranscriptState(segments: postAlertReload.segments, bookmarks: postAlertReload.bookmarks)
                    self.currentSession = postAlertReload.metadata
                }
            }
        }

        let summaryAnchor = resolveAnchor(for: nil)
        let summaryTitle = "终稿纪要 · \(freshSession.metadata.title)"

        let initialStatusText: String
        switch provider {
        case .openaiCompatible:
            initialStatusText = "正在使用轻量 API 汇总完整逐字稿与高价值卡片（超长将自动分段合并）…"
        case .localCLI:
            initialStatusText = "正在通过本地 CLI（\(config.localCLIAgent.displayName)）汇总完整逐字稿与高价值卡片…"
        default:
            initialStatusText = "正在上传完整逐字稿与高价值卡片生成终稿纪要…"
        }

        let initialCard = CopilotCard(
            id: summaryCardId,
            timestamp: Date(),
            title: summaryTitle,
            mode: .summary,
            providers: [provider],
            responses: [
                provider: CopilotProviderResponse(
                    provider: provider,
                    text: initialStatusText,
                    isStreaming: true
                )
            ]
        )
        liveQACard = initialCard

        let cardsForSummary = (try? await cardStore.loadCards(
            sessionId: targetSessionId,
            includeDownvoted: false
        )) ?? nonDownvotedInsightCards
        guard isStillValid() else {
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
            return
        }

        let egressAllowedCheck: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run {
                guard let self else { return false }
                return !self.aiEgressDisabled
                    && self.currentSession?.sessionId == targetSessionId
                    && self.activeSummaryGeneration == summaryGen
            }
        }

        let result: PostMeetingSummaryResult

        let initialWebCursor: CopilotThreadCursor? = provider.isWebBridgeProvider
            ? await copilotSessionManager.savedCursors(for: targetSessionId, providers: [provider], role: .qa)[provider]
            : nil
        let sessionMgrForCursor = copilotSessionManager
        let cursorUpdateHandler: (@Sendable (CopilotThreadCursor) async -> Void)? = provider.isWebBridgeProvider
            ? { @Sendable cursor in
                await sessionMgrForCursor.saveCursor(cursor, sessionId: targetSessionId, provider: provider, role: .qa)
            }
            : nil

        do {
            result = try await summarizer.generateAndArchive(
                session: freshSession,
                provider: provider,
                backend: backend,
                store: store,
                obsidianVaultPath: config.obsidianVaultPath,
                obsidianSubdirectory: config.obsidianSubdirectory,
                obsidianIncludeRawTranscript: config.obsidianIncludeRawTranscript,
                cards: cardsForSummary,
                glossary: config.domainGlossary,
                customPrompt: config.customSummaryPrompt,
                thinkingEffort: config.chatGPTSummaryThinkingEffort.wireValue,
                initialCursor: initialWebCursor,
                onCursorUpdated: cursorUpdateHandler,
                isEgressAllowed: egressAllowedCheck,
                onProgress: { [weak self] partialText in
                    await MainActor.run {
                        guard let self,
                              self.activeSummaryGeneration == summaryGen,
                              !self.aiEgressDisabled,
                              self.currentSession?.sessionId == targetSessionId,
                              var live = self.liveQACard,
                              live.id == summaryCardId else { return }
                        live.responses[provider] = CopilotProviderResponse(
                            provider: provider,
                            text: partialText,
                            isStreaming: true
                        )
                        self.liveQACard = live
                    }
                }
            )
        } catch is CancellationError {
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
            return
        } catch PostMeetingSummarizerError.egressDisabled {
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
            showToast("本场已关闭 AI 外发，已中止终稿生成")
            return
        } catch PostMeetingSummarizerError.archiveFailed(
            let summaryMD,
            let summaryFileURL,
            let usedProvider,
            let extURL,
            let underlyingMessage
        ) {
            // NEVER fall back to a second remote provider when generation succeeded and only local/Obsidian archiving failed.
            await handleSummaryArchiveFailure(
                summaryMarkdown: summaryMD,
                summaryFileURL: summaryFileURL,
                usedProvider: usedProvider,
                externalUrl: extURL,
                underlyingMessage: underlyingMessage,
                targetSessionId: targetSessionId,
                summaryTitle: summaryTitle,
                summaryAnchor: summaryAnchor,
                summaryCardId: summaryCardId
            )
            return
        } catch PostMeetingSummarizerError.emptyTranscript {
            if currentSession?.sessionId == targetSessionId, var live = liveQACard, live.id == summaryCardId {
                live.responses[provider] = CopilotProviderResponse(
                    provider: provider,
                    text: "",
                    isStreaming: false,
                    errorMessage: PostMeetingSummarizerError.emptyTranscript.localizedDescription
                )
                liveQACard = live
            }
            if currentSession?.sessionId == targetSessionId {
                showToast("终稿纪要失败：\(PostMeetingSummarizerError.emptyTranscript.localizedDescription)")
            }
            return
        } catch let primaryError {
            guard !self.aiEgressDisabled,
                  !Task.isCancelled,
                  self.activeSummaryGeneration == summaryGen,
                  self.currentSession?.sessionId == targetSessionId else {
                if liveQACard?.id == summaryCardId {
                    liveQACard = nil
                }
                return
            }

            let fallbackSummaryTarget: (any CopilotBackend, CopilotProviderID)? = {
                guard provider.isWebBridgeProvider else { return nil }
                if shouldPreferLocalCLI, let cli = activeLocalCLIBackend {
                    return (cli, .localCLI)
                }
                if let openAI = openAIBackend {
                    return (openAI, .openaiCompatible)
                }
                if let cli = activeLocalCLIBackend {
                    return (cli, .localCLI)
                }
                return nil
            }()

            if let (fallbackBackend, fallbackProvider) = fallbackSummaryTarget {
                let fallbackStatusText: String
                if fallbackProvider == .localCLI {
                    showToast("网页终稿纪要失败（\(primaryError.localizedDescription)），已自动回落本地 CLI（\(config.localCLIAgent.displayName)）")
                    fallbackStatusText = "网页终稿纪要失败，已自动回落本地 CLI（\(config.localCLIAgent.displayName)）汇总…"
                } else {
                    showToast("网页终稿纪要失败（\(primaryError.localizedDescription)），已自动回落轻量 API 分段汇总")
                    fallbackStatusText = "网页终稿纪要失败，已自动回落轻量 API 分段汇总…"
                }
                if currentSession?.sessionId == targetSessionId, liveQACard?.id == summaryCardId {
                    liveQACard = CopilotCard(
                        id: summaryCardId,
                        timestamp: Date(),
                        title: summaryTitle,
                        mode: .summary,
                        providers: [fallbackProvider],
                        responses: [
                            fallbackProvider: CopilotProviderResponse(
                                provider: fallbackProvider,
                                text: fallbackStatusText,
                                isStreaming: true
                            )
                        ]
                    )
                }

                do {
                    result = try await summarizer.generateAndArchive(
                        session: freshSession,
                        provider: fallbackProvider,
                        backend: fallbackBackend,
                        store: store,
                        obsidianVaultPath: config.obsidianVaultPath,
                        obsidianSubdirectory: config.obsidianSubdirectory,
                        obsidianIncludeRawTranscript: config.obsidianIncludeRawTranscript,
                        cards: cardsForSummary,
                        glossary: config.domainGlossary,
                        customPrompt: config.customSummaryPrompt,
                        isEgressAllowed: egressAllowedCheck,
                        onProgress: { [weak self] partialText in
                            await MainActor.run {
                                guard let self,
                                      self.activeSummaryGeneration == summaryGen,
                                      !self.aiEgressDisabled,
                                      self.currentSession?.sessionId == targetSessionId,
                                      self.liveQACard?.id == summaryCardId else { return }
                                self.liveQACard = CopilotCard(
                                    id: summaryCardId,
                                    timestamp: Date(),
                                    title: summaryTitle,
                                    mode: .summary,
                                    providers: [fallbackProvider],
                                    responses: [
                                        fallbackProvider: CopilotProviderResponse(
                                            provider: fallbackProvider,
                                            text: partialText,
                                            isStreaming: true
                                        )
                                    ]
                                )
                            }
                        }
                    )
                } catch is CancellationError {
                    if liveQACard?.id == summaryCardId {
                        liveQACard = nil
                    }
                    return
                } catch PostMeetingSummarizerError.egressDisabled {
                    if liveQACard?.id == summaryCardId {
                        liveQACard = nil
                    }
                    showToast("本场已关闭 AI 外发，已中止终稿生成")
                    return
                } catch PostMeetingSummarizerError.archiveFailed(
                    let summaryMD,
                    let summaryFileURL,
                    let usedProvider,
                    let extURL,
                    let underlyingMessage
                ) {
                    await handleSummaryArchiveFailure(
                        summaryMarkdown: summaryMD,
                        summaryFileURL: summaryFileURL,
                        usedProvider: usedProvider,
                        externalUrl: extURL,
                        underlyingMessage: underlyingMessage,
                        targetSessionId: targetSessionId,
                        summaryTitle: summaryTitle,
                        summaryAnchor: summaryAnchor,
                        summaryCardId: summaryCardId
                    )
                    return
                } catch let fallbackError {
                    if currentSession?.sessionId == targetSessionId,
                       activeSummaryGeneration == summaryGen,
                       liveQACard?.id == summaryCardId {
                        liveQACard = CopilotCard(
                            id: summaryCardId,
                            timestamp: Date(),
                            title: summaryTitle,
                            mode: .summary,
                            providers: [fallbackProvider],
                            responses: [
                                fallbackProvider: CopilotProviderResponse(
                                    provider: fallbackProvider,
                                    text: "",
                                    isStreaming: false,
                                    errorMessage: fallbackError.localizedDescription
                                )
                            ]
                        )
                    }
                    await refreshSessionUsageSummary()
                    if currentSession?.sessionId == targetSessionId && activeSummaryGeneration == summaryGen {
                        showToast("终稿纪要失败：\(fallbackError.localizedDescription)")
                    }
                    return
                }
            } else {
                if currentSession?.sessionId == targetSessionId, var live = liveQACard, live.id == summaryCardId {
                    live.responses[provider] = CopilotProviderResponse(
                        provider: provider,
                        text: "",
                        isStreaming: false,
                        errorMessage: primaryError.localizedDescription
                    )
                    liveQACard = live
                }
                await refreshSessionUsageSummary()
                if currentSession?.sessionId == targetSessionId {
                    showToast("终稿纪要失败：\(primaryError.localizedDescription)")
                }
                return
            }
        }

        if currentSession?.sessionId == targetSessionId {
            setCommittedSummaryMarkdown(result.summaryMarkdown)
            rightPaneTab = .summary
            lastSummaryResult = result
            lastSummarySessionId = targetSessionId
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
        }

        await refreshSessionUsageSummary()
        await refreshExpiredAudioCandidates()

        if currentSession?.sessionId == targetSessionId {
            if let obsURL = result.obsidianExportURL {
                showToast("✅ 已生成 summary.md 并归档 Obsidian：\(obsURL.lastPathComponent)")
            } else {
                showToast("✅ 已生成 summary.md（未配置 Obsidian Vault 路径）")
            }
        }
    }

    func handleSummaryArchiveFailure(
        summaryMarkdown: String,
        summaryFileURL: URL?,
        usedProvider: CopilotProviderID,
        externalUrl: String?,
        underlyingMessage: String,
        targetSessionId: String,
        summaryTitle: String,
        summaryAnchor: InsightCard.Anchor,
        summaryCardId: String
    ) async {
        let resolvedSummaryURL: URL
        if let summaryFileURL {
            resolvedSummaryURL = summaryFileURL
        } else {
            resolvedSummaryURL = await store.sessionDirectory(for: targetSessionId)
                .appendingPathComponent("summary.md")
        }
        let preservedResult = PostMeetingSummaryResult(
            summaryMarkdown: summaryMarkdown,
            summaryFileURL: resolvedSummaryURL,
            obsidianExportURL: nil,
            provider: usedProvider,
            externalUrl: externalUrl
        )

        if currentSession?.sessionId == targetSessionId {
            setCommittedSummaryMarkdown(summaryMarkdown)
            rightPaneTab = .summary
            lastSummaryResult = preservedResult
            lastSummarySessionId = targetSessionId
            if liveQACard?.id == summaryCardId {
                liveQACard = nil
            }
        }

        await refreshSessionUsageSummary()
        await refreshExpiredAudioCandidates()

        if currentSession?.sessionId == targetSessionId {
            showToast("终稿已生成并保留在右侧栏，但本地/Obsidian 归档失败（\(underlyingMessage)），请检查目录后点击「导出 Obsidian」重试")
        }
    }

    // MARK: - 30-Day Audio Retention & Independent Cloud Archive

    public func refreshExpiredAudioCandidates(retentionDaysOverride: Int? = nil) async {
        let effectiveDays = retentionDaysOverride ?? config.audioRetentionDays
        if let found = try? await audioRetentionManager.scanExpiredAudio(retentionDays: effectiveDays) {
            expiredAudioCandidates = found
            if found.isEmpty {
                expiredAudioBannerDismissed = false
            }
        }
    }

    func confirmAudioRetentionAction(
        title: String,
        confirmButtonTitle: String,
        actionDescription: String,
        retentionDays: Int,
        candidates: [ExpiredAudioCandidate]
    ) -> Bool {
        let totalBytes = candidates.reduce(Int64(0)) { $0 + $1.totalBytes }
        let totalMB = String(format: "%.2f MB", Double(totalBytes) / 1_048_576.0)
        let formattedSize = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        let listedTitles = candidates.prefix(6).map { "• \($0.title)" }
        var titlesBlock = listedTitles.joined(separator: "\n")
        if candidates.count > 6 {
            titlesBlock += "\n…等共 \(candidates.count) 场"
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = """
        当前保留期：\(retentionDays) 天
        涉及会话：\(candidates.count) 场（预计可释放 \(formattedSize) / \(totalMB)）
        \(actionDescription)

        \(titlesBlock)
        """
        alert.addButton(withTitle: confirmButtonTitle)
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func cleanExpiredLocalAudio(sessionIds: [String]? = nil, retentionDaysOverride: Int? = nil) async {
        guard !isManagingAudioRetention else { return }
        isManagingAudioRetention = true
        defer { isManagingAudioRetention = false }

        let retentionDays = retentionDaysOverride ?? config.audioRetentionDays
        let freshCandidates: [ExpiredAudioCandidate]
        do {
            freshCandidates = try await audioRetentionManager.scanExpiredAudio(retentionDays: retentionDays)
        } catch {
            showToast("扫描到期音频失败：\(error.localizedDescription)")
            return
        }
        expiredAudioCandidates = freshCandidates
        if freshCandidates.isEmpty {
            expiredAudioBannerDismissed = false
        }

        let targetCandidates: [ExpiredAudioCandidate]
        if let requestedIds = sessionIds, !requestedIds.isEmpty {
            let requestedSet = Set(requestedIds)
            targetCandidates = freshCandidates.filter { requestedSet.contains($0.sessionId) }
        } else {
            targetCandidates = freshCandidates
        }

        guard !targetCandidates.isEmpty else {
            showToast("按当前保留期（\(retentionDays) 天）重新检查，暂无到期可清理/归档的音频")
            return
        }

        let confirmed = confirmAudioRetentionAction(
            title: "确认清理 \(targetCandidates.count) 场到期音频？",
            confirmButtonTitle: "确认清理音频",
            actionDescription: "仅删除本机 chunks/ 音频切片，完整保留逐字稿、微书签、洞察卡片与终稿纪要。",
            retentionDays: retentionDays,
            candidates: targetCandidates
        )
        guard confirmed else { return }

        let targetIds = targetCandidates.map(\.sessionId)
        do {
            let freed = try await audioRetentionManager.cleanLocalAudioKeepText(
                sessionIds: targetIds,
                minRetentionDays: retentionDays
            )
            await refreshExpiredAudioCandidates(retentionDaysOverride: retentionDaysOverride)
            let formatted = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
            showToast("已清理 \(targetIds.count) 场音频（释放 \(formatted)，逐字稿与纪要完整保留）")
        } catch {
            await refreshExpiredAudioCandidates(retentionDaysOverride: retentionDaysOverride)
            showToast("清理失败：\(error.localizedDescription)")
        }
    }

    public func archiveExpiredAudioToCloud(
        sessionIds: [String]? = nil,
        retentionDaysOverride: Int? = nil,
        archivePathOverride: String? = nil,
        obsidianVaultPathOverride: String? = nil
    ) async {
        guard !isManagingAudioRetention else { return }
        let rawArchive = (archivePathOverride ?? config.cloudAudioArchivePath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawArchive.isEmpty else {
            showToast("请先配置独立的音频云归档目录（严禁指向 Obsidian Vault）", severity: .warning)
            return
        }

        isManagingAudioRetention = true
        defer { isManagingAudioRetention = false }

        let retentionDays = retentionDaysOverride ?? config.audioRetentionDays
        let freshCandidates: [ExpiredAudioCandidate]
        do {
            freshCandidates = try await audioRetentionManager.scanExpiredAudio(retentionDays: retentionDays)
        } catch {
            showToast("扫描到期音频失败：\(error.localizedDescription)", severity: .error)
            return
        }
        expiredAudioCandidates = freshCandidates
        if freshCandidates.isEmpty {
            expiredAudioBannerDismissed = false
        }

        let targetCandidates: [ExpiredAudioCandidate]
        if let requestedIds = sessionIds, !requestedIds.isEmpty {
            let requestedSet = Set(requestedIds)
            targetCandidates = freshCandidates.filter { requestedSet.contains($0.sessionId) }
        } else {
            targetCandidates = freshCandidates
        }

        guard !targetCandidates.isEmpty else {
            showToast("按当前保留期（\(retentionDays) 天）重新检查，暂无到期可清理/归档的音频", severity: .info)
            return
        }

        let expandedArchive = (rawArchive as NSString).expandingTildeInPath
        let archiveURL = URL(fileURLWithPath: expandedArchive, isDirectory: true)

        let confirmed = confirmAudioRetentionAction(
            title: "确认归档并释放 \(targetCandidates.count) 场到期音频？",
            confirmButtonTitle: "确认归档并释放",
            actionDescription: "目标目录：\(archiveURL.path)\n逐文件拷贝并完成字节数校验后，才会释放本机音频切片（文本始终保留）。",
            retentionDays: retentionDays,
            candidates: targetCandidates
        )
        guard confirmed else { return }

        let effectiveObsidianVaultPath = obsidianVaultPathOverride ?? config.obsidianVaultPath
        let targetIds = targetCandidates.map(\.sessionId)
        var totalBytes: Int64 = 0
        var archivedCount = 0
        do {
            for sessionId in targetIds {
                let res = try await audioRetentionManager.archiveAudioToCloudAndReleaseLocal(
                    sessionId: sessionId,
                    cloudArchiveDirectory: archiveURL,
                    obsidianVaultPath: effectiveObsidianVaultPath,
                    minRetentionDays: retentionDays
                )
                totalBytes += res.copiedBytes
                archivedCount += 1
            }
            await refreshExpiredAudioCandidates(retentionDaysOverride: retentionDaysOverride)
            let formatted = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            showToast("已云归档并释放 \(archivedCount) 场本机音频（\(formatted)）", severity: .success)
        } catch {
            await refreshExpiredAudioCandidates(retentionDaysOverride: retentionDaysOverride)
            showToast(error.localizedDescription, severity: .error)
        }
    }

    public func exportCurrentSessionToObsidian(
        vaultPathOverride: String? = nil,
        subdirectoryOverride: String? = nil
    ) async {
        guard let sessionId = currentSession?.sessionId else {
            showToast("没有可导出的会议会话", severity: .warning)
            return
        }
        await exportSessionToObsidian(
            sessionId: sessionId,
            vaultPathOverride: vaultPathOverride,
            subdirectoryOverride: subdirectoryOverride
        )
    }

    public func exportSessionToObsidian(
        sessionId: String,
        vaultPathOverride: String? = nil,
        subdirectoryOverride: String? = nil
    ) async {
        let vaultPath = (vaultPathOverride ?? config.obsidianVaultPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !vaultPath.isEmpty else {
            showToast("请先在设置页配置 Obsidian Vault 路径", severity: .warning)
            return
        }
        var targetDir = URL(fileURLWithPath: (vaultPath as NSString).expandingTildeInPath, isDirectory: true)
        let sub = (subdirectoryOverride ?? config.obsidianSubdirectory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !sub.isEmpty {
            targetDir = targetDir.appendingPathComponent(sub, isDirectory: true)
        }
        do {
            var sessionToExport: LoadedSession
            if let diskSession = try? await store.loadSession(sessionId: sessionId) {
                sessionToExport = diskSession
            } else if currentSession?.sessionId == sessionId, let loaded = buildCurrentLoadedSession() {
                sessionToExport = loaded
            } else {
                showToast("未找到可导出的会议记录", severity: .error)
                return
            }

            let expectedArchiveDir = ObsidianExporter.weeklyArchiveDirectory(
                for: sessionToExport.metadata.startedAt,
                under: targetDir
            ).standardizedFileURL.path
            let isExportedToTargetDir: (URL?) -> Bool = { url in
                guard let url else { return false }
                return url.deletingLastPathComponent().standardizedFileURL.path == expectedArchiveDir
            }

            var summaryToExport = try? await store.loadSummary(sessionId: sessionId)
            var savedSummaryURL: URL?

            if summaryToExport == nil,
               let preserved = lastSummaryResult,
               lastSummarySessionId == sessionId,
               !preserved.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                summaryToExport = preserved.summaryMarkdown
                savedSummaryURL = try? await store.saveSummary(preserved.summaryMarkdown, sessionId: sessionId)
            }

            let isCurrent = (currentSession?.sessionId == sessionId)
            if isCurrent {
                // F3: If a manual summary generation is already in flight for the current session,
                // wait for it to finish, reload the resulting summary, and still export to the
                // caller-requested `targetDir` if it was not already archived there.
                if isGeneratingSummary, let runningTask = activeSummaryTask {
                    showToast("正在等待当前终稿纪要生成完成后导出至 Obsidian…", severity: .info, durationSeconds: 4.0)
                    await runningTask.value
                    if let reloaded = try? await store.loadSession(sessionId: sessionId) {
                        sessionToExport = reloaded
                    }
                    summaryToExport = try? await store.loadSummary(sessionId: sessionId)
                    if summaryToExport != nil,
                       lastSummarySessionId == sessionId,
                       isExportedToTargetDir(lastSummaryResult?.obsidianExportURL) {
                        return
                    }
                }

                // F2: Reuse `generatePostMeetingSummaryAndArchive()` so tail chunks are awaited,
                // session is reloaded from disk, missing segments prompt confirmation, and the task
                // is tracked by `activeSummaryTask` / `cancelInFlightSessionTasks()`.
                let hasExportableContent = sessionToExport.segments.contains(where: \.isVisibleInTranscript)
                    || !sessionToExport.bookmarks.isEmpty
                if summaryToExport == nil,
                   !aiEgressDisabled,
                   !sessionToExport.metadata.aiEgressDisabled,
                   hasExportableContent,
                   resolveSummaryBackendAndProvider() != nil {
                    await generatePostMeetingSummaryAndArchive()
                    if let reloaded = try? await store.loadSession(sessionId: sessionId) {
                        sessionToExport = reloaded
                    }
                    summaryToExport = try? await store.loadSummary(sessionId: sessionId)
                    if summaryToExport == nil {
                        // Generation was cancelled, blocked by privacy toggle, or already surfaced an error toast.
                        return
                    }
                    if lastSummarySessionId == sessionId,
                       isExportedToTargetDir(lastSummaryResult?.obsidianExportURL) {
                        return
                    }
                }
            } else {
                // Historical session: wait up to 30s if tail chunks are still pending/transcribing,
                // reload fresh disk state, and confirm with user if incomplete segments remain (same as current session).
                let waitDeadline = Date().addingTimeInterval(30.0)
                while Date() < waitDeadline {
                    let pendingCount = sessionToExport.segments.filter {
                        $0.status == .pending || $0.status == .transcribing
                    }.count
                    guard pendingCount > 0 else { break }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    if let reloaded = try? await store.loadSession(sessionId: sessionId) {
                        sessionToExport = reloaded
                    } else {
                        break
                    }
                }

                let hasExportableContent = sessionToExport.segments.contains(where: \.isVisibleInTranscript)
                    || !sessionToExport.bookmarks.isEmpty
                if summaryToExport == nil,
                   !sessionToExport.metadata.aiEgressDisabled,
                   hasExportableContent,
                   let (backend, provider) = resolveSummaryBackendAndProvider() {
                    let missingSegments = sessionToExport.segments.filter {
                        $0.status == .failed || $0.status == .pending || $0.status == .transcribing
                    }
                    if !missingSegments.isEmpty {
                        let formattedRanges = missingSegments.prefix(6).map { seg -> String in
                            let start = MeetingCoding.formatOffset(seg.startOffsetSec)
                            let end = MeetingCoding.formatOffset(max(seg.startOffsetSec, seg.endOffsetSec))
                            return "[\(start)]–[\(end)]"
                        }
                        var rangesSummary = formattedRanges.joined(separator: "、")
                        if missingSegments.count > 6 {
                            rangesSummary += " 等共 \(missingSegments.count) 段"
                        }

                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "存在未完成的转写片段"
                        alert.informativeText = "仍有 \(missingSegments.count) 个音频片段未完成转写（\(rangesSummary)），现在生成终稿可能会缺失这部分内容。建议先等待或重试失败片段，或继续生成。"
                        alert.addButton(withTitle: "继续生成终稿")
                        alert.addButton(withTitle: "取消去重传")
                        NSApp.activate(ignoringOtherApps: true)
                        let response = alert.runModal()
                        if response != .alertFirstButtonReturn {
                            return
                        }
                        if let postAlertReload = try? await store.loadSession(sessionId: sessionId) {
                            sessionToExport = postAlertReload
                        }
                    }

                    if let existingTask = activeExportSummaryTasks[sessionId] {
                        await existingTask.value
                        summaryToExport = try? await store.loadSummary(sessionId: sessionId)
                    } else {
                        showToast("正在调用 LLM 校准并生成会议纪要，完成后自动导出 Obsidian…", severity: .info, durationSeconds: 5.0)
                        let cardsForSummary = (try? await cardStore.loadCards(
                            sessionId: sessionId,
                            includeDownvoted: false
                        )) ?? []
                        let sessionSnapshot = sessionToExport
                        let glossarySnapshot = config.domainGlossary
                        let storeRef = store
                        let summarizerRef = summarizer
                        // F1: Fail-closed privacy re-check reading latest on-disk metadata before every chunk.
                        let egressAllowedCheck: @Sendable () async -> Bool = { [weak self] in
                            guard let self else { return false }
                            let currentBlocked = await MainActor.run {
                                self.currentSession?.sessionId == sessionId && self.aiEgressDisabled
                            }
                            if currentBlocked { return false }
                            guard let latest = try? await storeRef.loadSession(sessionId: sessionId) else {
                                return false
                            }
                            return !latest.metadata.aiEgressDisabled
                        }

                        var historicalResult: PostMeetingSummaryResult?
                        var historicalError: Error?
                        let initialWebCursor: CopilotThreadCursor? = provider.isWebBridgeProvider
                            ? await copilotSessionManager.savedCursors(for: sessionId, providers: [provider], role: .qa)[provider]
                            : nil
                        let sessionMgrForCursor = copilotSessionManager
                        let cursorUpdateHandler: (@Sendable (CopilotThreadCursor) async -> Void)? = provider.isWebBridgeProvider
                            ? { @Sendable cursor in
                                await sessionMgrForCursor.saveCursor(cursor, sessionId: sessionId, provider: provider, role: .qa)
                            }
                            : nil
                        let exportTask = Task { @MainActor in
                            do {
                                historicalResult = try await summarizerRef.generateAndArchive(
                                    session: sessionSnapshot,
                                    provider: provider,
                                    backend: backend,
                                    store: storeRef,
                                    obsidianVaultPath: vaultPath,
                                    obsidianSubdirectory: sub,
                                    obsidianIncludeRawTranscript: config.obsidianIncludeRawTranscript,
                                    cards: cardsForSummary,
                                    glossary: glossarySnapshot,
                                    customPrompt: config.customSummaryPrompt,
                                    thinkingEffort: config.chatGPTSummaryThinkingEffort.wireValue,
                                    initialCursor: initialWebCursor,
                                    onCursorUpdated: cursorUpdateHandler,
                                    isEgressAllowed: egressAllowedCheck
                                )
                            } catch {
                                historicalError = error
                            }
                        }
                        activeExportSummaryTasks[sessionId] = exportTask
                        await exportTask.value
                        if activeExportSummaryTasks[sessionId] == exportTask {
                            activeExportSummaryTasks.removeValue(forKey: sessionId)
                        }

                        if let generated = historicalResult {
                            lastSummaryResult = generated
                            lastSummarySessionId = sessionId
                            if let exported = generated.obsidianExportURL {
                                showToast("已通过 LLM 校准并导出至 Obsidian：\(exported.lastPathComponent)", severity: .success)
                            } else {
                                showToast("已通过 LLM 校准生成终稿纪要", severity: .success)
                            }
                            return
                        }
                        if let err = historicalError {
                            if err is CancellationError || (err as? PostMeetingSummarizerError).map({
                                if case .egressDisabled = $0 { return true }
                                return false
                            }) == true {
                                showToast("已中止导出纪要生成（隐私外发已关闭或已取消）", severity: .info)
                                return
                            }
                            showToast("LLM 校准纪要失败（\(err.localizedDescription)），将仅导出原始转写", severity: .warning, durationSeconds: 6.0)
                        }
                    }
                }
            }

            let outputURL = try exporter.export(
                session: sessionToExport,
                summary: summaryToExport,
                toDirectory: targetDir,
                overwriteExisting: false,
                includeRawTranscript: config.obsidianIncludeRawTranscript
            )
            if let preserved = lastSummaryResult, lastSummarySessionId == sessionId {
                lastSummaryResult = PostMeetingSummaryResult(
                    summaryMarkdown: preserved.summaryMarkdown,
                    summaryFileURL: savedSummaryURL ?? preserved.summaryFileURL,
                    obsidianExportURL: outputURL,
                    provider: preserved.provider,
                    externalUrl: preserved.externalUrl
                )
            }
            if summaryToExport == nil {
                showToast("已导出原始转写至 Obsidian（未启用 LLM 校准）：\(outputURL.lastPathComponent)", severity: .info, durationSeconds: 5.0)
            } else {
                showToast("已导出至 Obsidian：\(outputURL.lastPathComponent)", severity: .success)
            }
        } catch {
            showToast("Obsidian 导出失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func summarySourceTag(for provider: CopilotProviderID) -> String {
        switch provider {
        case .openaiCompatible:
            return "openai-compatible:\(config.openAICompatModel)"
        case .localCLI:
            return localCLISourceTag
        default:
            return provider.rawValue
        }
    }

    func makeOpenAISummaryBackend(modelOverride: String? = nil) -> OpenAICompatibleCopilotBackend? {
        guard isOpenAIAPIConfigured else { return nil }
        let chosenModel = (modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? config.effectiveSummaryModel
        if chosenModel == config.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines),
           let existing = openAIBackend {
            return existing
        }
        return try? OpenAICompatibleCopilotBackend(
            baseURLString: config.openAICompatBaseURL,
            apiKey: committedOpenAIAPIKey,
            model: chosenModel,
            allowInsecureHTTP: config.allowInsecureOpenAIHTTP,
            sessionStore: store,
            usageLogger: { [weak self] _ in
                await MainActor.run {
                    guard let self else { return }
                    Task { await self.refreshSessionUsageSummary() }
                }
            }
        )
    }

    func resolveSummaryBackendAndProvider(
        targetOverride: SummaryTargetOption? = nil
    ) -> (any CopilotBackend, CopilotProviderID)? {
        if let targetOverride {
            switch targetOverride {
            case .webBridge(let provider):
                if bridgeStatus.isConnected, let bridge = bridgeServer {
                    return (bridge, provider)
                }
                return nil
            case .openAIModel(let model):
                if let backend = makeOpenAISummaryBackend(modelOverride: model) {
                    return (backend, .openaiCompatible)
                }
                return nil
            case .localCLI:
                if let cli = activeLocalCLIBackend {
                    return (cli, .localCLI)
                }
                return nil
            }
        }
        if bridgeStatus.isConnected, let bridge = bridgeServer {
            if let primary = primaryLoggedInWebProvider {
                return (bridge, primary)
            }
            if let anyLoggedIn = bridgeStatus.loggedInProviders.first {
                return (bridge, anyLoggedIn)
            }
        }
        if shouldPreferLocalCLI, let cli = activeLocalCLIBackend {
            return (cli, .localCLI)
        }
        if let openAI = makeOpenAISummaryBackend() {
            return (openAI, .openaiCompatible)
        }
        if let cli = activeLocalCLIBackend {
            return (cli, .localCLI)
        }
        return nil
    }

}
