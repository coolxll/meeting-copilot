import AppKit
import Foundation
import MeetingCopilotCore

extension MeetingCoordinator {
    public var pendingDeltaCount: Int {
        guard let sessionId = currentSession?.sessionId else { return 0 }
        return clipboard.pendingDeltaCount(sessionId: sessionId, segments: segments)
    }

    public var isOpenAIAPIConfigured: Bool {
        !config.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !config.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isOpenAIAPIReady: Bool {
        isOpenAIAPIConfigured && openAIBackend != nil
    }

    public var isNonLoopbackInsecureOpenAIURL: Bool {
        let trimmed = config.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return !OpenAICompatibleCopilotBackend.isLoopbackHost(host)
    }

    /// Selected web bridge providers that are currently BOTH connected via bridge AND logged in.
    public var loggedInSelectedWebProviders: [CopilotProviderID] {
        guard bridgeStatus.isConnected, bridgeServer != nil else { return [] }
        let selectedWeb = config.selectedCopilotProviders.filter(\.isWebBridgeProvider)
        let targets = selectedWeb.isEmpty ? [.chatgptWeb] : selectedWeb
        return targets.filter { bridgeStatus.isProviderLoggedIn($0) }
    }

    /// Primary logged-in web provider for button label (`丢给 ChatGPT` / etc.).
    public var primaryLoggedInWebProvider: CopilotProviderID? {
        loggedInSelectedWebProviders.first
    }

    var activeLocalCLIBackend: LocalCLICopilotBackend? {
        guard isLocalCLIAvailable else { return nil }
        return localCLIBackend
    }

    var shouldPreferLocalCLI: Bool {
        config.slowLaneChannel == .localCLI && activeLocalCLIBackend != nil
    }

    var localCLISourceTag: String {
        let trimmedModel = config.localCLIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            return "local-cli:\(config.localCLIAgent.rawValue)"
        }
        return "local-cli:\(config.localCLIAgent.rawValue):\(trimmedModel)"
    }

    public var canAskAI: Bool {
        guard !aiEgressDisabled else { return false }
        return primaryLoggedInWebProvider != nil
            || openAIBackend != nil
            || activeLocalCLIBackend != nil
    }

    /// Dynamic button label for `SelectionAction.askAI` per PRD v1.3 DoD.
    public var primaryAskAIButtonTitle: String {
        if aiEgressDisabled {
            return "复制带上下文"
        }
        if let webPrimary = primaryLoggedInWebProvider {
            return "丢给 \(webPrimary.displayName)"
        }
        if shouldPreferLocalCLI {
            return "问 \(config.localCLIAgent.displayName)"
        }
        if openAIBackend != nil {
            let model = config.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !model.isEmpty {
                return "问 AI · \(model)"
            }
            return "问 AI"
        }
        if activeLocalCLIBackend != nil {
            return "问 \(config.localCLIAgent.displayName)"
        }
        return "复制带上下文"
    }

    public var isSidebarChannelAvailable: Bool {
        if openAIBackend != nil {
            return true
        }
        if isLocalCLIAvailable
            && localCLIBackend != nil
            && (config.fastLaneChannel == .localCLI || config.slowLaneChannel == .localCLI) {
            return true
        }
        let fastWebReady = config.fastLaneChannel.webProviderID.map {
            bridgeStatus.isConnected && bridgeServer != nil && bridgeStatus.isProviderLoggedIn($0)
        } ?? false
        let slowWebReady = config.slowLaneChannel.webProviderID.map {
            bridgeStatus.isConnected && bridgeServer != nil && bridgeStatus.isProviderLoggedIn($0)
        } ?? false
        return fastWebReady || slowWebReady
    }

    public var isSidebarEffectivelyRunning: Bool {
        let activeFeed = isRecording || (isReplaySimulating && !isReplayPaused && isReplayUsingLiveSidebar)
        guard activeFeed && !isSidebarPaused && !aiEgressDisabled && isSidebarChannelAvailable else {
            return false
        }
        let scenario = currentSession?.scenario ?? config.defaultScenario
        return config.effectiveFastLaneEnabled(for: scenario) || isSlowLaneEnabled
    }

    func sidebarChannelShortLabel(_ channel: SidebarChannelOption) -> String {
        switch channel {
        case .api:
            return "API"
        case .localCLI:
            return "CLI(\(config.localCLIAgent.displayName))"
        default:
            return channel.displayName
        }
    }

    public var sidebarStatusDisplayText: String {
        if isReplaySimulating {
            let speedLabel = "\(Int(replaySpeed))x"
            let generatedCount = nonDownvotedInsightCards.count
            if isReplayPaused {
                return "倍速演练已暂停（\(speedLabel) · 已生成 \(generatedCount) 张卡片）"
            }
            if isReplayUsingLiveSidebar {
                if aiEgressDisabled {
                    return "倍速演练中（\(speedLabel) · 本场已关闭 AI 外发）"
                }
                if case .coolingDown(let until, let errs, _) = sidebarStatus {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "HH:mm:ss"
                    return "倍速演练 AI 通道失败 \(errs) 次，冷却至 \(formatter.string(from: until))"
                }
                if isSidebarPaused {
                    return "倍速演练中（\(speedLabel) · 侧边栏已暂停 · 已生成 \(generatedCount) 张卡片）"
                }
            }
            return "倍速演练中（\(speedLabel) · 已生成 \(generatedCount) 张卡片）"
        }
        if aiEgressDisabled {
            return "本场已关闭 AI 外发 · 侧边栏已暂停"
        }
        if !isSidebarChannelAvailable {
            if config.fastLaneChannel == .localCLI || config.slowLaneChannel == .localCLI {
                return "本地 CLI（\(config.localCLIAgent.displayName)）未检测到且未配置轻量 API"
            }
            if config.fastLaneChannel.webProviderID != nil || config.slowLaneChannel.webProviderID != nil {
                return "侧边栏网页通道未就绪且未配置轻量 API"
            }
            if let initErr = openAIBackendInitError, !initErr.isEmpty {
                return "轻量 API 被拦截：\(initErr)"
            }
            if isLocalCLIAvailable {
                return "侧边栏未启通道（本地 CLI 已就绪，可用于问答/终稿）"
            }
            return "未配置轻量 API（可配置 API 或切换本地 CLI 引擎）"
        }
        switch sidebarStatus {
        case .coolingDown(let until, let errs, _):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm:ss"
            return "AI 通道连续失败 \(errs) 次，冷却暂停至 \(formatter.string(from: until))"
        case .pausedByEgressDisabled:
            return "本场已关闭 AI 外发"
        case .pausedByUser:
            return "侧边栏已暂停"
        case .running:
            if config.fastLaneChannel == .api && config.slowLaneChannel == .api {
                let model = config.effectiveFastModel.isEmpty ? config.openAICompatModel : config.effectiveFastModel
                return "快慢双通道运行中 · \(model)"
            }
            let fastLabel = sidebarChannelShortLabel(config.fastLaneChannel)
            let slowLabel = sidebarChannelShortLabel(config.slowLaneChannel)
            return "侧边栏运行中 · 快:\(fastLabel) / 慢:\(slowLabel)"
        case .idle:
            if isRecording {
                return isSidebarPaused ? "侧边栏已暂停" : "等待新增逐字稿触发分析…"
            }
            return "侧边栏待命（开录后自动提炼概念/注意/扩展）"
        }
    }

    public var nonDownvotedInsightCards: [InsightCard] {
        cachedNonDownvotedInsightCards
    }

    public var filteredInsightCards: [InsightCard] {
        cachedFilteredInsightCards
    }

    public func cardCount(for kind: InsightCard.Kind?) -> Int {
        if let kind {
            return cachedCardCountsByKind[kind] ?? 0
        }
        return cachedNonDownvotedInsightCards.count
    }

    public func openLatestCautionCard() {
        isExpanded = true
        isStandardWindowHidden = false
        isRightSidebarVisible = true
        cardFilterKind = .caution
        unreadCautionCardsCount = 0
        onLayoutStateChanged?()
        if let latestCaution = nonDownvotedInsightCards.last(where: { $0.kind == .caution }) {
            jumpToCardAnchor(latestCaution)
        }
    }

    public func toggleSidebarPaused() {
        isSidebarPaused.toggle()
        if var meta = currentSession {
            meta.sidebarPaused = isSidebarPaused
            currentSession = meta
            Task { try? await store.updateSessionMetadata(meta) }
        }
        Task {
            await syncSidebarEngineState()
            let engineRunning = await sidebarEngine.running
            let feedActive = isRecording || (isReplaySimulating && !isReplayPaused && isReplayUsingLiveSidebar)
            if feedActive && !isSidebarPaused && !aiEgressDisabled && !engineRunning {
                await startSidebarEngineForCurrentSession()
            }
        }
        showToast(isSidebarPaused ? "右侧实时卡片已暂停" : "右侧实时卡片已恢复")
    }

    public func toggleSlowLaneEnabled() {
        isSlowLaneEnabled.toggle()
        if isSlowLaneEnabled && isSidebarPaused {
            isSidebarPaused = false
            if var meta = currentSession {
                meta.sidebarPaused = false
                currentSession = meta
                Task { try? await store.updateSessionMetadata(meta) }
            }
        }
        Task {
            await syncSidebarEngineState()
            let engineRunning = await sidebarEngine.running
            let feedActive = isRecording || (isReplaySimulating && !isReplayPaused && isReplayUsingLiveSidebar)
            if feedActive && !isSidebarPaused && !aiEgressDisabled && !engineRunning {
                await startSidebarEngineForCurrentSession()
            }
        }
        showToast(isSlowLaneEnabled ? "已开启慢通道（注意/参谋雷达）" : "已关闭慢通道（注意/参谋雷达）")
    }

    public func toggleAIEgressDisabled() {
        aiEgressDisabled.toggle()
        if var meta = currentSession {
            meta.aiEgressDisabled = aiEgressDisabled
            currentSession = meta
            Task { try? await store.updateSessionMetadata(meta) }
        }
        var stoppedCloudASR = false
        if aiEgressDisabled {
            cancelInFlightSessionTasks()
            if isTingwuStreamingActive || activeTingwuSession != nil {
                stoppedCloudASR = true
                activeTingwuGeneration &+= 1
                activeTingwuForwarderLock.withLock { $0 = nil }
                isTingwuStreamingActive = false
                liveDraftCaptions = [:]
                let sessionToStop = activeTingwuSession
                activeTingwuSession = nil
                let fallbackSessionId = currentSession?.sessionId
                tingwuStatusNotice = "本场已关闭 AI 外发，录音转写已自动切回自控 asr-hub"
                Task { @MainActor [weak self] in
                    if let sessionToStop {
                        await sessionToStop.stop(drainTimeoutSeconds: 3.0)
                    }
                    if let self, let fallbackSessionId {
                        await self.backfillUnfinishedChunksAfterTingwuFallback(
                            sessionId: fallbackSessionId,
                            tingwuSession: sessionToStop
                        )
                    }
                }
            } else if isRecording && config.asrStreamingBackend != .asrHub {
                tingwuStatusNotice = "本场已关闭 AI 外发，录音转写已自动切回自控 asr-hub"
            }
        }
        Task {
            await syncSidebarEngineState()
        }
        if aiEgressDisabled {
            showToast(stoppedCloudASR
                      ? "本场已关闭 AI 外发，云上听悟已停止，后续录音自动切回自控 asr-hub"
                      : "本场已关闭 AI 外发（已中止在途远端请求，仅录字与本地 Agent 交接）")
        } else {
            showToast("已重新允许本场 AI 外发")
        }
    }

    // MARK: - Card Feedback & Known Terms

    public func markCardDownvoted(_ card: InsightCard) async {
        guard let sessionId = currentSession?.sessionId else { return }
        do {
            try await cardStore.setFeedback(.down, forCardId: card.id, sessionId: sessionId)
            if let idx = insightCards.firstIndex(where: { $0.id == card.id }) {
                insightCards[idx].feedback = .down
            }
            showToast("已标记没用并隐藏该卡片")
        } catch {
            showToast("保存反馈失败：\(error.localizedDescription)")
        }
    }

    public func markTermNeverExplain(_ card: InsightCard) async {
        guard let sessionId = currentSession?.sessionId else { return }
        let term = (card.term?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? card.term!.trimmingCharacters(in: .whitespacesAndNewlines)
            : card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }

        do {
            try await cardStore.setFeedback(.neverExplain, forCardId: card.id, sessionId: sessionId)
            _ = try await knownTermsStore.addTerm(term)
            await sidebarEngine.markTermKnown(term)
            if let idx = insightCards.firstIndex(where: { $0.id == card.id }) {
                insightCards[idx].feedback = .neverExplain
            }
            await loadKnownTerms()
            showToast("已将「\(term)」加入已掌握术语表，后续不再解释")
        } catch {
            showToast("保存术语偏好失败：\(error.localizedDescription)")
        }
    }

    public func removeKnownTerm(_ entry: KnownTermEntry) async {
        do {
            _ = try await knownTermsStore.removeTerm(entry.normalized)
            await loadKnownTerms()
            showToast("已移除术语「\(entry.displayTerm)」")
        } catch {
            showToast("移除术语失败：\(error.localizedDescription)")
        }
    }

    public func copyInsightCard(_ card: InsightCard) {
        let priorityPrefix = card.priority.map { "[\($0.displayName)] " } ?? ""
        let text = "**\(priorityPrefix)\(card.title)**\n\n\(card.body)"
        writeToPasteboard(text)
        showToast("已复制卡片内容")
    }

    // MARK: - Selection Actions & v1.3 Degradation Matrix (`解释` / `找坑` / `问 AI` / Agent Handoff)

    public func performSelectionAction(_ action: SelectionAction, customQuestion: String? = nil) async {
        let rawQuestion = customQuestion ?? followUpDraft
        let cleanQuestion = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveQuestion: String? = cleanQuestion.isEmpty ? nil : cleanQuestion

        switch action {
        case .handoffAgy:
            await dispatchSelectionToAgy(customQuestion: effectiveQuestion)
        case .handoffTerminalAgent:
            await dispatchSelectionToNewTerminalAgent(customQuestion: effectiveQuestion)
        case .copyWithContext:
            await copySelectionWithContext(customQuestion: effectiveQuestion)
        case .explain, .findRisks, .askAI:
            await executeAIAction(
                action: action,
                selection: currentSelection,
                customQuestion: effectiveQuestion
            )
        }
    }

    public func retryLastFailedQA() async {
        guard let retry = lastQARetryContext else { return }
        await executeAIAction(
            action: retry.action,
            selection: retry.selection,
            customQuestion: retry.customQuestion,
            presetOverride: retry.presetOverride
        )
    }

    public func dismissLiveQACard() {
        liveQACard = nil
        lastQARetryContext = nil
    }

    func cancelInFlightSessionTasks() {
        bookmarkNudgeTask?.cancel()
        bookmarkNudgeTask = nil
        activeQAGeneration &+= 1
        activeLiveQATask?.cancel()
        activeLiveQATask = nil
        activeSummaryGeneration &+= 1
        activeSummaryTask?.cancel()
        activeSummaryTask = nil
        isGeneratingSummary = false
        activeOfflineRefinementGeneration &+= 1
        activeOfflineRefinementTask?.cancel()
        activeOfflineRefinementTask = nil
        isRefiningOffline = false
        offlineRefinementProgress = nil
        let qaBackend = activeQABackend
        activeQABackend = nil
        let oaiReqId = activeOpenAIRequestId
        activeOpenAIRequestId = nil
        let bridge = bridgeServer
        let oai = openAIBackend
        let cli = localCLIBackend
        let manager = copilotSessionManager
        isCopilotRequestInFlight = false
        liveQACard = nil
        lastQARetryContext = nil
        if bridge != nil || cli != nil || (oai != nil && oaiReqId != nil) {
            Task {
                if qaBackend == .localCLI, let cli {
                    await manager.cancelActiveRequests(on: cli)
                } else if let bridge {
                    await manager.cancelActiveRequests(on: bridge)
                } else if let cli {
                    await manager.cancelActiveRequests(on: cli)
                }
                if let oai, let oaiReqId {
                    await oai.cancelRequest(oaiReqId)
                }
            }
        }
    }

    public func cancelLiveQARequest() {
        activeQAGeneration &+= 1
        activeLiveQATask?.cancel()
        activeLiveQATask = nil
        let qaBackend = activeQABackend
        activeQABackend = nil
        let oaiReqId = activeOpenAIRequestId
        activeOpenAIRequestId = nil
        let bridge = bridgeServer
        let oai = openAIBackend
        let cli = localCLIBackend
        let manager = copilotSessionManager
        isCopilotRequestInFlight = false
        liveQACard = nil
        Task {
            if qaBackend == .localCLI, let cli {
                await manager.cancelActiveRequests(on: cli)
            } else if let bridge {
                await manager.cancelActiveRequests(on: bridge)
            } else if let cli {
                await manager.cancelActiveRequests(on: cli)
            }
            if let oai, let oaiReqId {
                await oai.cancelRequest(oaiReqId)
            }
        }
        showToast("已取消当前 AI 请求")
    }

    func executeAIAction(
        action: SelectionAction,
        selection: TranscriptSelection?,
        customQuestion: String?,
        presetOverride: CopilotPreset? = nil
    ) async {
        guard !isCopilotRequestInFlight else {
            showToast("当前已有 AI 请求在进行中，请稍候或先取消")
            return
        }
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("请先开始或加载一场会议")
            return
        }

        lastQARetryContext = PendingQARetryContext(
            action: action,
            customQuestion: customQuestion,
            selection: selection,
            presetOverride: presetOverride
        )

        // 1. Strict Privacy Gate: AI egress disabled -> refuse network call, copy context locally.
        if aiEgressDisabled {
            let pack = SelectionContextPacker.packForAgent(
                session: loaded,
                selection: selection,
                action: action,
                targetLabel: "clipboard",
                userQuestion: customQuestion,
                contextPack: loadedContextPack
            )
            let markdown = applyPresetInstructionOverride(toAgentMarkdown: pack.markdown, action: action, presetOverride: presetOverride)
            writeToPasteboard(markdown)
            showToast("本场已关闭 AI 外发，已复制上下文到剪贴板")
            return
        }

        let anchor = resolveAnchor(for: selection)
        let cardTitle = makeQACardTitle(
            action: action,
            selection: selection,
            customQuestion: customQuestion,
            presetOverride: presetOverride
        )

        // 2. Chrome Companion Bridge ONLINE AND at least one selected web provider LOGGED IN
        let webProviders = loggedInSelectedWebProviders
        if !webProviders.isEmpty, let bridge = bridgeServer {
            let mappedPreset = presetOverride ?? presetForSelectionAction(action)
            let baseInstruction = presetOverride?.instruction ?? action.defaultInstruction
            let combinedInstruction: String
            if let customQuestion, !customQuestion.isEmpty {
                combinedInstruction = "\(baseInstruction)\n\n【补充追问】\n\(customQuestion)"
            } else {
                combinedInstruction = baseInstruction
            }

            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .webBridge
            isCopilotRequestInFlight = true

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                do {
                    let finalCard = try await self.copilotSessionManager.askSameThreadDelta(
                        session: loaded,
                        preset: mappedPreset,
                        customInstruction: combinedInstruction,
                        focusSelection: selection,
                        providers: webProviders,
                        attachedFiles: self.activeContextFiles,
                        backend: bridge,
                        onCardUpdate: { [weak self] updatedCard in
                            await MainActor.run {
                                guard let self,
                                      self.activeQAGeneration == generation,
                                      !self.aiEgressDisabled,
                                      self.currentSession?.sessionId == loaded.metadata.sessionId else { return }
                                self.liveQACard = updatedCard
                            }
                        }
                    )
                    guard !Task.isCancelled,
                          self.activeQAGeneration == generation,
                          !self.aiEgressDisabled,
                          self.currentSession?.sessionId == loaded.metadata.sessionId else { return }

                    let succeededProviders = finalCard.providers.filter { provider in
                        guard let resp = finalCard.responses[provider] else { return false }
                        let cleanText = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return resp.errorMessage == nil && !cleanText.isEmpty
                    }

                    if !succeededProviders.isEmpty {
                        for provider in succeededProviders {
                            guard let resp = finalCard.responses[provider] else { continue }
                            let qaCard = InsightCard(
                                kind: .qa,
                                title: succeededProviders.count > 1 ? "\(cardTitle) · \(provider.displayName)" : cardTitle,
                                body: resp.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                term: nil,
                                anchor: anchor,
                                source: provider.rawValue,
                                externalUrl: resp.externalUrl
                            )
                            await self.persistAndAppendInsightCard(qaCard, sessionId: loaded.metadata.sessionId)
                        }
                        let failedProviders = finalCard.providers.filter { !succeededProviders.contains($0) }
                        if !failedProviders.isEmpty {
                            let names = failedProviders.map(\.displayName).joined(separator: "/")
                            self.showToast("部分网页模型失败（\(names)），其余结果已保存")
                        }
                        if self.activeQAGeneration == generation {
                            self.liveQACard = nil
                            self.lastQARetryContext = nil
                            self.followUpDraft = ""
                        }
                        return
                    }

                    // ALL web providers failed -> re-check cancellation, generation, egress & session before fallback!
                    guard !Task.isCancelled,
                          self.activeQAGeneration == generation,
                          !self.aiEgressDisabled,
                          self.currentSession?.sessionId == loaded.metadata.sessionId else { return }

                    let failureReason = finalCard.providers
                        .compactMap { finalCard.responses[$0]?.errorMessage }
                        .first ?? "网页引擎无响应或已断连"
                    self.liveQACard = nil

                    if self.shouldPreferLocalCLI, let cli = self.activeLocalCLIBackend {
                        self.showToast("网页引擎失败（\(failureReason)），自动回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIQAInCurrentTask(
                            generation: generation,
                            session: loaded,
                            selection: selection,
                            action: action,
                            customQuestion: customQuestion,
                            presetOverride: presetOverride,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else if let openAI = self.openAIBackend {
                        self.showToast("网页引擎失败（\(failureReason)），自动回落轻量 API（\(self.config.openAICompatModel)）")
                        await self.performOpenAIQAInCurrentTask(
                            generation: generation,
                            session: loaded,
                            selection: selection,
                            action: action,
                            customQuestion: customQuestion,
                            presetOverride: presetOverride,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: openAI
                        )
                    } else if let cli = self.activeLocalCLIBackend {
                        self.showToast("网页引擎失败（\(failureReason)），自动回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIQAInCurrentTask(
                            generation: generation,
                            session: loaded,
                            selection: selection,
                            action: action,
                            customQuestion: customQuestion,
                            presetOverride: presetOverride,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else {
                        let pack = SelectionContextPacker.packForAgent(
                            session: loaded,
                            selection: selection,
                            action: action,
                            targetLabel: "clipboard",
                            userQuestion: customQuestion,
                            contextPack: self.loadedContextPack
                        )
                        let markdown = self.applyPresetInstructionOverride(toAgentMarkdown: pack.markdown, action: action, presetOverride: presetOverride)
                        self.writeToPasteboard(markdown)
                        self.showToast("网页引擎失败（\(failureReason)）且未配置轻量 API 或本地 CLI，已复制上下文到剪贴板")
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled,
                          self.activeQAGeneration == generation,
                          !self.aiEgressDisabled,
                          self.currentSession?.sessionId == loaded.metadata.sessionId else { return }
                    self.liveQACard = nil
                    if self.shouldPreferLocalCLI, let cli = self.activeLocalCLIBackend {
                        self.showToast("伴侣插件请求异常（\(error.localizedDescription)），已回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIQAInCurrentTask(
                            generation: generation,
                            session: loaded,
                            selection: selection,
                            action: action,
                            customQuestion: customQuestion,
                            presetOverride: presetOverride,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else if let openAI = self.openAIBackend {
                        self.showToast("伴侣插件请求异常（\(error.localizedDescription)），已回落轻量 API")
                        await self.performOpenAIQAInCurrentTask(
                            generation: generation,
                            session: loaded,
                            selection: selection,
                            action: action,
                            customQuestion: customQuestion,
                            presetOverride: presetOverride,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: openAI
                        )
                    } else if let cli = self.activeLocalCLIBackend {
                        self.showToast("伴侣插件请求异常（\(error.localizedDescription)），已回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIQAInCurrentTask(
                            generation: generation,
                            session: loaded,
                            selection: selection,
                            action: action,
                            customQuestion: customQuestion,
                            presetOverride: presetOverride,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else {
                        let pack = SelectionContextPacker.packForAgent(
                            session: loaded,
                            selection: selection,
                            action: action,
                            targetLabel: "clipboard",
                            userQuestion: customQuestion,
                            contextPack: self.loadedContextPack
                        )
                        let markdown = self.applyPresetInstructionOverride(toAgentMarkdown: pack.markdown, action: action, presetOverride: presetOverride)
                        self.writeToPasteboard(markdown)
                        self.showToast("伴侣插件异常且未配置 API 或本地 CLI，已复制上下文到剪贴板")
                    }
                }
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 3. Slow lane explicitly configured to Local CLI -> route directly through Local CLI
        if shouldPreferLocalCLI, let cli = activeLocalCLIBackend {
            if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
                showToast("所选网页模型未登录，已使用本地 CLI（\(config.localCLIAgent.displayName)）")
            }
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .localCLI
            isCopilotRequestInFlight = true
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                await self.performLocalCLIQAInCurrentTask(
                    generation: generation,
                    session: loaded,
                    selection: selection,
                    action: action,
                    customQuestion: customQuestion,
                    presetOverride: presetOverride,
                    cardTitle: cardTitle,
                    anchor: anchor,
                    backend: cli
                )
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 4. OpenAI-Compatible API configured -> run API Q&A with AskSessionHistory
        if let openAI = openAIBackend {
            if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
                showToast("所选网页模型未登录，已使用轻量 API（\(config.openAICompatModel)）")
            }
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .openAI
            isCopilotRequestInFlight = true
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                await self.performOpenAIQAInCurrentTask(
                    generation: generation,
                    session: loaded,
                    selection: selection,
                    action: action,
                    customQuestion: customQuestion,
                    presetOverride: presetOverride,
                    cardTitle: cardTitle,
                    anchor: anchor,
                    backend: openAI
                )
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 5. No OpenAI API configured & Local CLI available -> route directly through Local CLI
        if let cli = activeLocalCLIBackend {
            if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
                showToast("所选网页模型未登录，已使用本地 CLI（\(config.localCLIAgent.displayName)）")
            }
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .localCLI
            isCopilotRequestInFlight = true
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                await self.performLocalCLIQAInCurrentTask(
                    generation: generation,
                    session: loaded,
                    selection: selection,
                    action: action,
                    customQuestion: customQuestion,
                    presetOverride: presetOverride,
                    cardTitle: cardTitle,
                    anchor: anchor,
                    backend: cli
                )
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 6. Final fallback: Copy context to clipboard with accurate reason
        let pack = SelectionContextPacker.packForAgent(
            session: loaded,
            selection: selection,
            action: action,
            targetLabel: "clipboard",
            userQuestion: customQuestion,
            contextPack: loadedContextPack
        )
        let markdown = applyPresetInstructionOverride(toAgentMarkdown: pack.markdown, action: action, presetOverride: presetOverride)
        writeToPasteboard(markdown)
        if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
            showToast("未配置轻量 API 或本地 CLI 且所选网页模型未登录，已复制上下文到剪贴板")
        } else if let initErr = openAIBackendInitError, !initErr.isEmpty {
            showToast("轻量 API 不可用（\(initErr)）且伴侣插件/本地 CLI 未就绪，已复制上下文到剪贴板")
        } else {
            showToast("未配置轻量 API、未检测到本地 CLI 且伴侣插件未连接，已复制上下文到剪贴板")
        }
    }

    func applyPresetInstructionOverride(
        toLLMPrompt prompt: String,
        action: SelectionAction,
        presetOverride: CopilotPreset?
    ) -> String {
        guard let preset = presetOverride else { return prompt }
        var updated = prompt.replacingOccurrences(
            of: "· \(action.title)】",
            with: "· \(preset.title)】"
        )
        updated = updated.replacingOccurrences(
            of: "【本轮指令】\n\(action.defaultInstruction)",
            with: "【本轮指令】\n\(preset.instruction)"
        )
        return updated
    }

    func applyPresetInstructionOverride(
        toAgentMarkdown markdown: String,
        action: SelectionAction,
        presetOverride: CopilotPreset?
    ) -> String {
        guard let preset = presetOverride else { return markdown }
        return markdown.replacingOccurrences(
            of: "## 任务\n\(action.defaultInstruction)",
            with: "## 任务\n\(preset.instruction)"
        )
    }

    func performOpenAIQAInCurrentTask(
        generation: Int,
        session: LoadedSession,
        selection: TranscriptSelection?,
        action: SelectionAction,
        customQuestion: String?,
        presetOverride: CopilotPreset? = nil,
        cardTitle: String,
        anchor: InsightCard.Anchor,
        backend: OpenAICompatibleCopilotBackend
    ) async {
        guard !Task.isCancelled,
              activeQAGeneration == generation,
              !self.aiEgressDisabled,
              self.currentSession?.sessionId == session.metadata.sessionId else { return }

        let sessionId = session.metadata.sessionId
        let sentChunks = apiQASentChunkIdsBySession[sessionId] ?? []
        let sentBookmarks = apiQASentBookmarkIdsBySession[sessionId] ?? []
        let isBootstrap = askSessionHistory.messages(for: sessionId).isEmpty && sentChunks.isEmpty

        let visibleAll = session.segments.filter(\.isVisibleInTranscript)
        let deltaSegments = visibleAll.filter { !sentChunks.contains($0.chunkId) }
        let deltaBookmarks = session.bookmarks.filter { !sentBookmarks.contains($0.id) }

        let pack = SelectionContextPacker.packForLLM(
            session: session,
            selection: selection,
            action: action,
            userQuestion: customQuestion,
            deltaSegments: deltaSegments,
            deltaBookmarks: deltaBookmarks,
            contextPack: loadedContextPack,
            isBootstrap: isBootstrap
        )
        let effectiveUserPrompt = applyPresetInstructionOverride(
            toLLMPrompt: pack.userPrompt,
            action: action,
            presetOverride: presetOverride
        )

        let messages = askSessionHistory.buildMessages(
            for: sessionId,
            systemPrompt: pack.systemPrompt,
            nextUserMessage: effectiveUserPrompt
        )

        let reqId = "oai_qa_\(UUID().uuidString.prefix(8))"
        activeQABackend = .openAI
        activeOpenAIRequestId = reqId

        let streamingCardId = "live_\(reqId)"
        var card = CopilotCard(
            id: streamingCardId,
            timestamp: Date(),
            title: cardTitle,
            mode: .sameThreadDelta,
            providers: [.openaiCompatible],
            responses: [
                .openaiCompatible: CopilotProviderResponse(
                    provider: .openaiCompatible,
                    text: "",
                    isStreaming: true
                )
            ]
        )
        liveQACard = card

        let stream = backend.sendMessages(
            requestId: reqId,
            messages: messages,
            lane: "qa",
            modelOverride: nil,
            sessionId: sessionId,
            provider: .openaiCompatible
        )

        var finalFullText = ""
        var streamError: String?

        do {
            for try await event in stream {
                guard !Task.isCancelled,
                      activeQAGeneration == generation,
                      !self.aiEgressDisabled,
                      self.currentSession?.sessionId == sessionId else { return }
                switch event {
                case .started:
                    break
                case .delta(_, let delta):
                    finalFullText += delta
                    card.responses[.openaiCompatible] = CopilotProviderResponse(
                        provider: .openaiCompatible,
                        text: finalFullText,
                        isStreaming: true
                    )
                    self.liveQACard = card
                case .snapshot(_, let text):
                    finalFullText = text
                    card.responses[.openaiCompatible] = CopilotProviderResponse(
                        provider: .openaiCompatible,
                        text: finalFullText,
                        isStreaming: true
                    )
                    self.liveQACard = card
                case .completed(_, let fullText, _, _):
                    finalFullText = fullText
                case .failed(_, let message):
                    streamError = message
                }
            }
        } catch is CancellationError {
            return
        } catch {
            streamError = error.localizedDescription
        }

        await self.refreshSessionUsageSummary()
        guard !Task.isCancelled,
              activeQAGeneration == generation,
              !self.aiEgressDisabled,
              self.currentSession?.sessionId == sessionId else { return }

        let cleanText = finalFullText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let streamError {
            card.responses[.openaiCompatible] = CopilotProviderResponse(
                provider: .openaiCompatible,
                text: cleanText,
                isStreaming: false,
                errorMessage: streamError
            )
            self.liveQACard = card
            self.showToast("API 问答失败：\(streamError)")
            return
        }

        guard !cleanText.isEmpty else {
            card.responses[.openaiCompatible] = CopilotProviderResponse(
                provider: .openaiCompatible,
                text: "",
                isStreaming: false,
                errorMessage: "模型返回空内容"
            )
            self.liveQACard = card
            return
        }

        // Commit multi-turn history & watermarks
        self.askSessionHistory.appendTurn(sessionId: sessionId, user: effectiveUserPrompt, assistant: cleanText)
        var nextChunks = self.apiQASentChunkIdsBySession[sessionId] ?? []
        for seg in deltaSegments { nextChunks.insert(seg.chunkId) }
        self.apiQASentChunkIdsBySession[sessionId] = nextChunks
        var nextBookmarks = self.apiQASentBookmarkIdsBySession[sessionId] ?? []
        for bm in deltaBookmarks { nextBookmarks.insert(bm.id) }
        self.apiQASentBookmarkIdsBySession[sessionId] = nextBookmarks

        let sourceTag = "openai-compatible:\(self.config.openAICompatModel)"
        let qaCard = InsightCard(
            kind: .qa,
            title: cardTitle,
            body: cleanText,
            term: nil,
            anchor: anchor,
            source: sourceTag
        )
        await self.persistAndAppendInsightCard(qaCard, sessionId: sessionId)
        self.liveQACard = nil
        self.lastQARetryContext = nil
        self.followUpDraft = ""
    }

    func performLocalCLIQAInCurrentTask(
        generation: Int,
        session: LoadedSession,
        selection: TranscriptSelection?,
        action: SelectionAction,
        customQuestion: String?,
        presetOverride: CopilotPreset? = nil,
        cardTitle: String,
        anchor: InsightCard.Anchor,
        backend: LocalCLICopilotBackend
    ) async {
        guard !Task.isCancelled,
              activeQAGeneration == generation,
              !self.aiEgressDisabled,
              self.currentSession?.sessionId == session.metadata.sessionId else { return }

        let sessionId = session.metadata.sessionId
        activeQABackend = .localCLI
        let mappedPreset = presetOverride ?? presetForSelectionAction(action)
        let baseInstruction = presetOverride?.instruction ?? action.defaultInstruction
        let combinedInstruction: String
        if let customQuestion, !customQuestion.isEmpty {
            combinedInstruction = "\(baseInstruction)\n\n【补充追问】\n\(customQuestion)"
        } else {
            combinedInstruction = baseInstruction
        }

        do {
            let finalCard = try await self.copilotSessionManager.askSameThreadDelta(
                session: session,
                preset: mappedPreset,
                customInstruction: combinedInstruction,
                focusSelection: selection,
                providers: [.localCLI],
                attachedFiles: self.activeContextFiles,
                backend: backend,
                onCardUpdate: { [weak self] updatedCard in
                    await MainActor.run {
                        guard let self,
                              self.activeQAGeneration == generation,
                              !self.aiEgressDisabled,
                              self.currentSession?.sessionId == sessionId else { return }
                        self.liveQACard = updatedCard
                    }
                }
            )
            guard !Task.isCancelled,
                  self.activeQAGeneration == generation,
                  !self.aiEgressDisabled,
                  self.currentSession?.sessionId == sessionId else { return }

            let resp = finalCard.responses[.localCLI]
            let cleanText = resp?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if resp?.errorMessage == nil && !cleanText.isEmpty {
                let qaCard = InsightCard(
                    kind: .qa,
                    title: cardTitle,
                    body: cleanText,
                    term: nil,
                    anchor: anchor,
                    source: self.localCLISourceTag
                )
                await self.persistAndAppendInsightCard(qaCard, sessionId: sessionId)
                if self.activeQAGeneration == generation {
                    self.liveQACard = nil
                    self.lastQARetryContext = nil
                    self.followUpDraft = ""
                }
                return
            }

            let failureReason = resp?.errorMessage ?? "本地 CLI 返回空内容"
            var failedCard = finalCard
            failedCard.responses[.localCLI] = CopilotProviderResponse(
                provider: .localCLI,
                text: cleanText,
                isStreaming: false,
                errorMessage: failureReason
            )
            self.liveQACard = failedCard
            self.showToast("本地 CLI 问答失败：\(failureReason)")
        } catch is CancellationError {
            return
        } catch CopilotSessionManagerError.egressDisabled {
            self.liveQACard = nil
            self.showToast("本场已关闭 AI 外发，已中止本地 CLI 请求")
        } catch {
            guard !Task.isCancelled,
                  self.activeQAGeneration == generation,
                  !self.aiEgressDisabled,
                  self.currentSession?.sessionId == sessionId else { return }
            self.liveQACard = CopilotCard(
                id: "live_cli_\(UUID().uuidString.prefix(8))",
                timestamp: Date(),
                title: cardTitle,
                preset: mappedPreset,
                mode: .sameThreadDelta,
                providers: [.localCLI],
                responses: [
                    .localCLI: CopilotProviderResponse(
                        provider: .localCLI,
                        text: "",
                        isStreaming: false,
                        errorMessage: error.localizedDescription
                    )
                ]
            )
            self.showToast("本地 CLI 问答失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Context Hub: Smart Delta Clipboard & Quick Presets

    public func copyBootstrap() {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("当前没有可复制的会话")
            return
        }
        let pack = clipboard.buildBootstrap(session: loaded, extraContext: config.preMeetingContext)
        writeToPasteboard(pack.text)
        showToast("已复制开场背景（Bootstrap）")
    }

    public func copyPreset(_ preset: CopilotPreset) {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("当前没有可复制的会话")
            return
        }
        let pack = clipboard.buildDelta(session: loaded, preset: preset)
        writeToPasteboard(pack.text)
        showToast("已复制「\(preset.title)」· 新增 \(pack.includedSegmentCount) 句")
    }

    public func copyRollingWindow(minutes: Double = 3.0) {
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("当前没有可复制的会话")
            return
        }
        let pack = clipboard.buildRollingWindow(session: loaded, minutes: minutes)
        writeToPasteboard(pack.text)
        showToast("已复制最近 \(Int(minutes)) 分钟滑窗 · \(pack.includedSegmentCount) 句")
    }

    public func triggerPreset(_ preset: CopilotPreset) async {
        if preset == .copyDelta {
            copyPreset(.copyDelta)
            return
        }
        let mappedAction: SelectionAction
        switch preset {
        case .findRisks:
            mappedAction = .findRisks
        case .betterSolution, .threeMinRecap, .actionItems, .answerPoints, .copyDelta:
            mappedAction = .askAI
        }
        await executeAIAction(
            action: mappedAction,
            selection: currentSelection,
            customQuestion: nil,
            presetOverride: preset
        )
    }

    public func triggerRollingWindow(minutes: Double = 3.0, preset: CopilotPreset? = nil) async {
        guard !isCopilotRequestInFlight else {
            showToast("当前已有 AI 请求在进行中，请稍候或先取消")
            return
        }
        guard let loaded = buildCurrentLoadedSession() else {
            showToast("请先开始或加载一场会议")
            return
        }
        if aiEgressDisabled {
            let pack = clipboard.buildRollingWindow(session: loaded, minutes: minutes, preset: preset)
            writeToPasteboard(pack.text)
            showToast("本场已关闭 AI 外发，已复制滑窗上下文到剪贴板")
            return
        }

        let minsLabel = minutes == floor(minutes) ? "\(Int(minutes))" : String(format: "%.1f", minutes)
        let cardTitle = preset.map { "滑窗\(minsLabel)m · \($0.title)" } ?? "滑窗\(minsLabel)m速览"
        let anchor = resolveAnchor(for: nil)
        let webProviders = loggedInSelectedWebProviders

        // 1. Chrome Companion Bridge online & logged in -> try web rolling window first, auto-fallback to Local CLI / API on failure
        if !webProviders.isEmpty, let bridge = bridgeServer {
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .webBridge
            isCopilotRequestInFlight = true
            lastQARetryContext = nil

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                do {
                    let finalCard = try await self.copilotSessionManager.askRollingWindow(
                        session: loaded,
                        minutes: minutes,
                        preset: preset,
                        providers: webProviders,
                        backend: bridge,
                        onCardUpdate: { [weak self] updated in
                            await MainActor.run {
                                guard let self,
                                      self.activeQAGeneration == generation,
                                      !self.aiEgressDisabled,
                                      self.currentSession?.sessionId == loaded.metadata.sessionId else { return }
                                self.liveQACard = updated
                            }
                        }
                    )
                    guard !Task.isCancelled,
                          self.activeQAGeneration == generation,
                          !self.aiEgressDisabled,
                          self.currentSession?.sessionId == loaded.metadata.sessionId else { return }

                    let succeededProviders = finalCard.providers.filter { provider in
                        guard let resp = finalCard.responses[provider] else { return false }
                        let cleanText = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return resp.errorMessage == nil && !cleanText.isEmpty
                    }

                    if !succeededProviders.isEmpty {
                        for provider in succeededProviders {
                            guard let resp = finalCard.responses[provider] else { continue }
                            let qaCard = InsightCard(
                                kind: .qa,
                                title: succeededProviders.count > 1 ? "\(cardTitle) · \(provider.displayName)" : cardTitle,
                                body: resp.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                term: nil,
                                anchor: anchor,
                                source: provider.rawValue,
                                externalUrl: resp.externalUrl
                            )
                            await self.persistAndAppendInsightCard(qaCard, sessionId: loaded.metadata.sessionId)
                        }
                        let failedProviders = finalCard.providers.filter { !succeededProviders.contains($0) }
                        if !failedProviders.isEmpty {
                            let names = failedProviders.map(\.displayName).joined(separator: "/")
                            self.showToast("部分网页模型失败（\(names)），其余结果已保存")
                        }
                        if self.activeQAGeneration == generation {
                            self.liveQACard = nil
                        }
                        return
                    }

                    // All web providers failed -> re-check cancellation, generation, egress & session before fallback!
                    guard !Task.isCancelled,
                          self.activeQAGeneration == generation,
                          !self.aiEgressDisabled,
                          self.currentSession?.sessionId == loaded.metadata.sessionId else { return }

                    let failureReason = finalCard.providers
                        .compactMap { finalCard.responses[$0]?.errorMessage }
                        .first ?? "网页引擎无响应或已断连"
                    self.liveQACard = nil

                    if self.shouldPreferLocalCLI, let cli = self.activeLocalCLIBackend {
                        self.showToast("网页滑窗快问失败（\(failureReason)），已自动回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIRollingWindowInCurrentTask(
                            generation: generation,
                            session: loaded,
                            minutes: minutes,
                            preset: preset,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else if let openAI = self.openAIBackend {
                        self.showToast("网页滑窗快问失败（\(failureReason)），已自动回落轻量 API（\(self.config.openAICompatModel)）")
                        await self.performOpenAIRollingWindowInCurrentTask(
                            generation: generation,
                            session: loaded,
                            minutes: minutes,
                            preset: preset,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: openAI
                        )
                    } else if let cli = self.activeLocalCLIBackend {
                        self.showToast("网页滑窗快问失败（\(failureReason)），已自动回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIRollingWindowInCurrentTask(
                            generation: generation,
                            session: loaded,
                            minutes: minutes,
                            preset: preset,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else {
                        let pack = self.clipboard.buildRollingWindow(session: loaded, minutes: minutes, preset: preset)
                        self.writeToPasteboard(pack.text)
                        self.showToast("网页滑窗快问失败（\(failureReason)）且未配置轻量 API 或本地 CLI，已复制滑窗上下文到剪贴板")
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled,
                          self.activeQAGeneration == generation,
                          !self.aiEgressDisabled,
                          self.currentSession?.sessionId == loaded.metadata.sessionId else { return }
                    self.liveQACard = nil
                    if self.shouldPreferLocalCLI, let cli = self.activeLocalCLIBackend {
                        self.showToast("伴侣插件滑窗请求异常（\(error.localizedDescription)），已回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIRollingWindowInCurrentTask(
                            generation: generation,
                            session: loaded,
                            minutes: minutes,
                            preset: preset,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else if let openAI = self.openAIBackend {
                        self.showToast("伴侣插件滑窗请求异常（\(error.localizedDescription)），已回落轻量 API")
                        await self.performOpenAIRollingWindowInCurrentTask(
                            generation: generation,
                            session: loaded,
                            minutes: minutes,
                            preset: preset,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: openAI
                        )
                    } else if let cli = self.activeLocalCLIBackend {
                        self.showToast("伴侣插件滑窗请求异常（\(error.localizedDescription)），已回落本地 CLI（\(self.config.localCLIAgent.displayName)）")
                        await self.performLocalCLIRollingWindowInCurrentTask(
                            generation: generation,
                            session: loaded,
                            minutes: minutes,
                            preset: preset,
                            cardTitle: cardTitle,
                            anchor: anchor,
                            backend: cli
                        )
                    } else {
                        let pack = self.clipboard.buildRollingWindow(session: loaded, minutes: minutes, preset: preset)
                        self.writeToPasteboard(pack.text)
                        self.showToast("伴侣插件滑窗异常且未配置 API 或本地 CLI，已复制滑窗上下文到剪贴板")
                    }
                }
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 2. Slow lane explicitly configured to Local CLI -> run rolling window via Local CLI
        if shouldPreferLocalCLI, let cli = activeLocalCLIBackend {
            if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
                showToast("所选网页模型未登录，已使用本地 CLI（\(config.localCLIAgent.displayName)）")
            }
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .localCLI
            isCopilotRequestInFlight = true
            lastQARetryContext = nil

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                await self.performLocalCLIRollingWindowInCurrentTask(
                    generation: generation,
                    session: loaded,
                    minutes: minutes,
                    preset: preset,
                    cardTitle: cardTitle,
                    anchor: anchor,
                    backend: cli
                )
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 3. OpenAI-Compatible API configured -> call sendMessages directly with sessionId & lane="qa"
        if let openAI = openAIBackend {
            if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
                showToast("所选网页模型未登录，已使用轻量 API（\(config.openAICompatModel)）")
            }
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .openAI
            isCopilotRequestInFlight = true
            lastQARetryContext = nil

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                await self.performOpenAIRollingWindowInCurrentTask(
                    generation: generation,
                    session: loaded,
                    minutes: minutes,
                    preset: preset,
                    cardTitle: cardTitle,
                    anchor: anchor,
                    backend: openAI
                )
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 4. No OpenAI API configured & Local CLI available -> run rolling window via Local CLI
        if let cli = activeLocalCLIBackend {
            if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
                showToast("所选网页模型未登录，已使用本地 CLI（\(config.localCLIAgent.displayName)）")
            }
            activeQAGeneration &+= 1
            let generation = activeQAGeneration
            activeQABackend = .localCLI
            isCopilotRequestInFlight = true
            lastQARetryContext = nil

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeQAGeneration == generation {
                        self.isCopilotRequestInFlight = false
                        self.activeLiveQATask = nil
                        self.activeQABackend = nil
                        self.activeOpenAIRequestId = nil
                    }
                }
                await self.performLocalCLIRollingWindowInCurrentTask(
                    generation: generation,
                    session: loaded,
                    minutes: minutes,
                    preset: preset,
                    cardTitle: cardTitle,
                    anchor: anchor,
                    backend: cli
                )
            }
            activeLiveQATask = task
            await task.value
            return
        }

        // 5. Final fallback: Copy rolling window to clipboard with accurate reason
        let pack = clipboard.buildRollingWindow(session: loaded, minutes: minutes, preset: preset)
        writeToPasteboard(pack.text)
        if bridgeStatus.isConnected && loggedInSelectedWebProviders.isEmpty {
            showToast("未配置轻量 API 或本地 CLI 且所选网页模型未登录，已复制最近 \(minsLabel)m 滑窗到剪贴板")
        } else if let initErr = openAIBackendInitError, !initErr.isEmpty {
            showToast("轻量 API 不可用（\(initErr)）且伴侣插件/本地 CLI 未就绪，已复制最近 \(minsLabel)m 滑窗到剪贴板")
        } else {
            showToast("未配置轻量 API、未检测到本地 CLI 且伴侣插件未连接，已复制最近 \(minsLabel)m 滑窗到剪贴板")
        }
    }

    func performOpenAIRollingWindowInCurrentTask(
        generation: Int,
        session: LoadedSession,
        minutes: Double,
        preset: CopilotPreset?,
        cardTitle: String,
        anchor: InsightCard.Anchor,
        backend: OpenAICompatibleCopilotBackend
    ) async {
        guard !Task.isCancelled,
              activeQAGeneration == generation,
              !self.aiEgressDisabled,
              self.currentSession?.sessionId == session.metadata.sessionId else { return }

        let sessionId = session.metadata.sessionId
        let pack = clipboard.buildRollingWindow(session: session, minutes: minutes, preset: preset)

        var sysLines: [String] = [
            session.metadata.scenario.roleInstruction,
            "",
            "- 会议主题：\(session.metadata.title)",
            "- 场景模式：\(session.metadata.scenario.displayName)",
            "- 回复要求：短小精悍、高信噪比，直接输出核心要点，禁止冗长寒暄。"
        ]
        if let contextBlock = loadedContextPack?.formattedBlock, !contextBlock.isEmpty {
            sysLines.append("")
            sysLines.append(contextBlock)
        }
        let systemPrompt = sysLines.joined(separator: "\n")

        let reqId = "oai_roll_\(UUID().uuidString.prefix(8))"
        activeQABackend = .openAI
        activeOpenAIRequestId = reqId

        let streamingCardId = "live_\(reqId)"
        var card = CopilotCard(
            id: streamingCardId,
            timestamp: Date(),
            title: cardTitle,
            preset: preset,
            mode: .rollingWindow,
            providers: [.openaiCompatible],
            responses: [
                .openaiCompatible: CopilotProviderResponse(
                    provider: .openaiCompatible,
                    text: "",
                    isStreaming: true
                )
            ]
        )
        liveQACard = card

        let stream = backend.sendMessages(
            requestId: reqId,
            messages: [.system(systemPrompt), .user(pack.text)],
            lane: "qa",
            modelOverride: nil,
            sessionId: sessionId,
            provider: .openaiCompatible
        )

        var finalFullText = ""
        var streamError: String?

        do {
            for try await event in stream {
                guard !Task.isCancelled,
                      activeQAGeneration == generation,
                      !self.aiEgressDisabled,
                      self.currentSession?.sessionId == sessionId else { return }
                switch event {
                case .started:
                    break
                case .delta(_, let delta):
                    finalFullText += delta
                    card.responses[.openaiCompatible] = CopilotProviderResponse(
                        provider: .openaiCompatible,
                        text: finalFullText,
                        isStreaming: true
                    )
                    self.liveQACard = card
                case .snapshot(_, let text):
                    finalFullText = text
                    card.responses[.openaiCompatible] = CopilotProviderResponse(
                        provider: .openaiCompatible,
                        text: finalFullText,
                        isStreaming: true
                    )
                    self.liveQACard = card
                case .completed(_, let fullText, _, _):
                    finalFullText = fullText
                case .failed(_, let message):
                    streamError = message
                }
            }
        } catch is CancellationError {
            return
        } catch {
            streamError = error.localizedDescription
        }

        await self.refreshSessionUsageSummary()
        guard !Task.isCancelled,
              activeQAGeneration == generation,
              !self.aiEgressDisabled,
              self.currentSession?.sessionId == sessionId else { return }

        let cleanText = finalFullText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let streamError {
            card.responses[.openaiCompatible] = CopilotProviderResponse(
                provider: .openaiCompatible,
                text: cleanText,
                isStreaming: false,
                errorMessage: streamError
            )
            self.liveQACard = card
            self.showToast("滑窗快问失败：\(streamError)")
            return
        }

        guard !cleanText.isEmpty else {
            card.responses[.openaiCompatible] = CopilotProviderResponse(
                provider: .openaiCompatible,
                text: "",
                isStreaming: false,
                errorMessage: "模型返回空内容"
            )
            self.liveQACard = card
            self.showToast("滑窗快问失败：模型返回空内容")
            return
        }

        let sourceTag = "openai-compatible:\(self.config.openAICompatModel)"
        let qaCard = InsightCard(
            kind: .qa,
            title: cardTitle,
            body: cleanText,
            term: nil,
            anchor: anchor,
            source: sourceTag
        )
        await self.persistAndAppendInsightCard(qaCard, sessionId: sessionId)
        if self.activeQAGeneration == generation {
            self.liveQACard = nil
        }
    }

    func performLocalCLIRollingWindowInCurrentTask(
        generation: Int,
        session: LoadedSession,
        minutes: Double,
        preset: CopilotPreset?,
        cardTitle: String,
        anchor: InsightCard.Anchor,
        backend: LocalCLICopilotBackend
    ) async {
        guard !Task.isCancelled,
              activeQAGeneration == generation,
              !self.aiEgressDisabled,
              self.currentSession?.sessionId == session.metadata.sessionId else { return }

        let sessionId = session.metadata.sessionId
        activeQABackend = .localCLI

        do {
            let finalCard = try await self.copilotSessionManager.askRollingWindow(
                session: session,
                minutes: minutes,
                preset: preset,
                providers: [.localCLI],
                backend: backend,
                onCardUpdate: { [weak self] updated in
                    await MainActor.run {
                        guard let self,
                              self.activeQAGeneration == generation,
                              !self.aiEgressDisabled,
                              self.currentSession?.sessionId == sessionId else { return }
                        self.liveQACard = updated
                    }
                }
            )
            guard !Task.isCancelled,
                  self.activeQAGeneration == generation,
                  !self.aiEgressDisabled,
                  self.currentSession?.sessionId == sessionId else { return }

            let resp = finalCard.responses[.localCLI]
            let cleanText = resp?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if resp?.errorMessage == nil && !cleanText.isEmpty {
                let qaCard = InsightCard(
                    kind: .qa,
                    title: cardTitle,
                    body: cleanText,
                    term: nil,
                    anchor: anchor,
                    source: self.localCLISourceTag
                )
                await self.persistAndAppendInsightCard(qaCard, sessionId: sessionId)
                if self.activeQAGeneration == generation {
                    self.liveQACard = nil
                }
                return
            }

            let failureReason = resp?.errorMessage ?? "本地 CLI 返回空内容"
            var failedCard = finalCard
            failedCard.responses[.localCLI] = CopilotProviderResponse(
                provider: .localCLI,
                text: cleanText,
                isStreaming: false,
                errorMessage: failureReason
            )
            self.liveQACard = failedCard
            self.showToast("本地 CLI 滑窗快问失败：\(failureReason)")
        } catch is CancellationError {
            return
        } catch CopilotSessionManagerError.egressDisabled {
            self.liveQACard = nil
            self.showToast("本场已关闭 AI 外发，已中止本地 CLI 请求")
        } catch {
            guard !Task.isCancelled,
                  self.activeQAGeneration == generation,
                  !self.aiEgressDisabled,
                  self.currentSession?.sessionId == sessionId else { return }
            self.liveQACard = CopilotCard(
                id: "live_cli_roll_\(UUID().uuidString.prefix(8))",
                timestamp: Date(),
                title: cardTitle,
                preset: preset,
                mode: .rollingWindow,
                providers: [.localCLI],
                responses: [
                    .localCLI: CopilotProviderResponse(
                        provider: .localCLI,
                        text: "",
                        isStreaming: false,
                        errorMessage: error.localizedDescription
                    )
                ]
            )
            self.showToast("本地 CLI 滑窗快问失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Web Provider Selection & Thread Reset

    public func toggleProviderSelection(_ provider: CopilotProviderID) {
        var current = config.selectedCopilotProviders
        if let idx = current.firstIndex(of: provider) {
            if current.count > 1 {
                current.remove(at: idx)
            } else {
                showToast("至少保留一个网页引擎")
                return
            }
        } else {
            current.append(provider)
        }
        config.selectedCopilotProviders = current
        settingsDraft.syncLiveConfigField(\.selectedCopilotProviders, newValue: current, forceUpdateDraft: true)
        Task { try? await store.saveConfig(config) }
    }

    public func isProviderSelected(_ provider: CopilotProviderID) -> Bool {
        config.selectedCopilotProviders.contains(provider)
    }

    public func selectedTab(for card: CopilotCard) -> CopilotProviderID {
        if let chosen = selectedProviderTabByCard[card.id], card.providers.contains(chosen) {
            return chosen
        }
        return card.providers.first ?? .chatgptWeb
    }

    public func selectTab(_ provider: CopilotProviderID, for card: CopilotCard) {
        selectedProviderTabByCard[card.id] = provider
    }

    public func copyCardResponse(_ card: CopilotCard, provider: CopilotProviderID) {
        guard let text = card.responses[provider]?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            showToast("当前卡片暂无可复制内容")
            return
        }
        writeToPasteboard(text)
        showToast("已复制 \(provider.displayName) 回复")
    }

    public func openExternalConversation(_ urlString: String) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            showToast("无效的原网页续聊链接")
            return
        }
        NSWorkspace.shared.open(url)
    }

    public func resetActiveThreads() async {
        guard let sessionId = currentSession?.sessionId else {
            showToast("当前没有活动会话")
            return
        }
        askSessionHistory.reset(sessionId: sessionId)
        apiQASentChunkIdsBySession[sessionId] = []
        apiQASentBookmarkIdsBySession[sessionId] = []
        do {
            try await copilotSessionManager.resetAllThreads(sessionId: sessionId)
            showToast("已重置本场会议全部 AI 对话线程与多轮历史")
        } catch {
            showToast("重置线程失败：\(error.localizedDescription)")
        }
    }

    public func resetThread(for provider: CopilotProviderID) async {
        guard let sessionId = currentSession?.sessionId else { return }
        do {
            try await copilotSessionManager.resetThread(sessionId: sessionId, provider: provider)
            showToast("已重置 \(provider.displayName) 对话线程")
        } catch {
            showToast("重置失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Internal Helpers

    func loadSessionCardsAndUsage(sessionId: String) async {
        if let cards = try? await cardStore.loadCards(sessionId: sessionId, includeDownvoted: false) {
            insightCards = cards
        } else {
            insightCards = []
        }
        await refreshSessionUsageSummary()
    }

    public func refreshSessionUsageSummary() async {
        guard let sessionId = currentSession?.sessionId else {
            sessionUsageSummary = .empty
            return
        }
        if let summary = try? await store.loadLLMUsageSummary(sessionId: sessionId) {
            sessionUsageSummary = summary
        }
    }

    public func loadKnownTerms() async {
        if let terms = try? await knownTermsStore.loadTerms() {
            knownTerms = terms
        }
    }

    func persistAndAppendInsightCard(_ card: InsightCard, sessionId: String) async {
        try? await cardStore.appendCard(card, sessionId: sessionId)
        guard currentSession?.sessionId == sessionId else { return }
        if !insightCards.contains(where: { $0.id == card.id }) {
            insightCards.append(card)
        }
    }

    func handleEmittedSidebarCards(_ newCards: [InsightCard], sessionId: String) {
        guard !newCards.isEmpty, currentSession?.sessionId == sessionId else { return }
        var existingIds = Set(insightCards.map(\.id))
        var toAppend: [InsightCard] = []
        var addedCautions = 0
        for card in newCards {
            if existingIds.insert(card.id).inserted {
                toAppend.append(card)
                if card.kind == .caution {
                    addedCautions += 1
                }
            }
        }
        if !toAppend.isEmpty {
            insightCards.append(contentsOf: toAppend)
        }
        // Collapsed Pill 💡 unread badge lights up ONLY when new `caution` cards arrive while collapsed!
        if !isExpanded && addedCautions > 0 {
            unreadCautionCardsCount += addedCautions
        }
    }

    func rebuildInsightCardCaches() {
        var nonDownvoted: [InsightCard] = []
        nonDownvoted.reserveCapacity(insightCards.count)
        var counts: [InsightCard.Kind: Int] = [:]
        for card in insightCards where card.feedback != .down {
            nonDownvoted.append(card)
            counts[card.kind, default: 0] += 1
        }
        cachedNonDownvotedInsightCards = nonDownvoted
        cachedCardCountsByKind = counts
        rebuildFilteredInsightCardsCache()
    }

    func rebuildFilteredInsightCardsCache() {
        let matching: [InsightCard]
        if let filter = cardFilterKind {
            matching = cachedNonDownvotedInsightCards.filter { $0.kind == filter }
        } else {
            matching = cachedNonDownvotedInsightCards
        }
        cachedFilteredInsightCards = matching.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id > rhs.id
        }
    }

    func makeSidebarWebEvaluator() -> SidebarWebEvaluator {
        let sessionManager = self.copilotSessionManager
        let engine = self.sidebarEngine
        return { [weak self] lane, webProvider, session, systemPrompt, userPrompt in
            let expectedGeneration = await engine.currentSessionGeneration
            let targetSessionId = session.metadata.sessionId
            let readiness: (egressDisabled: Bool, sameSession: Bool, connected: Bool, loggedIn: Bool, bridge: LocalCopilotBridgeServer?) = await MainActor.run {
                guard let self else {
                    return (true, false, false, false, nil)
                }
                return (
                    self.aiEgressDisabled,
                    self.currentSession?.sessionId == targetSessionId,
                    self.bridgeStatus.isConnected,
                    self.bridgeStatus.isProviderLoggedIn(webProvider),
                    self.bridgeServer
                )
            }
            guard !readiness.egressDisabled, readiness.sameSession else {
                throw CancellationError()
            }
            guard readiness.connected, let bridge = readiness.bridge else {
                throw LocalCopilotBridgeError.notConnected
            }
            guard readiness.loggedIn else {
                throw NSError(
                    domain: "MeetingCopilotSidebar",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "\(webProvider.displayName) 未登录"]
                )
            }
            return try await sessionManager.askSidebarWebThread(
                sessionId: targetSessionId,
                lane: lane,
                provider: webProvider,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                backend: bridge,
                shouldDispatch: { [weak self, engine] in
                    let appPermitted = await MainActor.run {
                        guard let self else { return false }
                        return !self.aiEgressDisabled
                            && self.currentSession?.sessionId == targetSessionId
                            && self.bridgeStatus.isConnected
                            && self.bridgeStatus.isProviderLoggedIn(webProvider)
                    }
                    guard appPermitted else { return false }
                    return await engine.isGenerationPermitted(expectedGeneration)
                }
            )
        }
    }

    func startSidebarEngineForCurrentSession() async {
        await sidebarEngine.resetSessionState()
        if !insightCards.isEmpty {
            await sidebarEngine.seedExistingCards(insightCards)
        }

        let scenario = currentSession?.scenario ?? config.defaultScenario
        let fastCfg = effectiveFastLaneConfig(for: scenario)
        let slowCfg = effectiveSlowLaneConfig(for: scenario)
        let webEvaluator = makeSidebarWebEvaluator()
        let onChannelNotice: @Sendable (String) async -> Void = { [weak self] msg in
            await MainActor.run {
                self?.showToast(msg)
            }
        }

        await sidebarEngine.updateConfigs(
            fast: fastCfg,
            slow: slowCfg,
            fastChannel: config.fastLaneChannel,
            slowChannel: config.slowLaneChannel,
            fastModelOverride: config.effectiveFastModel,
            slowModelOverride: config.effectiveSlowModel,
            sourcePrefix: "openai-compatible"
        )
        await sidebarEngine.setChannelNoticeHandler(onChannelNotice)

        await sidebarEngine.start(
            fastConfig: fastCfg,
            slowConfig: slowCfg,
            fastChannel: config.fastLaneChannel,
            slowChannel: config.slowLaneChannel,
            initiallyPaused: isSidebarPaused,
            initiallyEgressDisabled: aiEgressDisabled,
            snapshotProvider: { [weak self] in
                await MainActor.run {
                    guard let self,
                          self.isRecording || (self.isReplaySimulating && !self.isReplayPaused && self.isReplayUsingLiveSidebar) else {
                        return nil
                    }
                    return self.buildCurrentLoadedSession()
                }
            },
            backendProvider: { [weak self] in
                await MainActor.run {
                    guard let self, !self.aiEgressDisabled else { return nil }
                    return self.openAIBackend
                }
            },
            localCLIBackendProvider: { [weak self] in
                await MainActor.run {
                    guard let self, !self.aiEgressDisabled, self.isLocalCLIAvailable else { return nil }
                    return self.localCLIBackend
                }
            },
            webEvaluator: webEvaluator,
            contextSummaryProvider: { [weak self] in
                await MainActor.run {
                    self?.loadedContextPack?.formattedBlock
                }
            },
            glossaryProvider: { [weak self] in
                await MainActor.run {
                    self?.config.domainGlossary
                }
            },
            onChannelNotice: onChannelNotice,
            onCards: { [weak self] sessionId, newCards in
                await MainActor.run {
                    self?.handleEmittedSidebarCards(newCards, sessionId: sessionId)
                }
                await self?.refreshSessionUsageSummary()
            }
        )
        await sidebarEngine.setEgressDisabled(aiEgressDisabled)
    }

    func syncSidebarEngineState() async {
        let scenario = currentSession?.scenario ?? config.defaultScenario
        let fastCfg = effectiveFastLaneConfig(for: scenario)
        let slowCfg = effectiveSlowLaneConfig(for: scenario)
        await sidebarEngine.updateConfigs(
            fast: fastCfg,
            slow: slowCfg,
            fastChannel: config.fastLaneChannel,
            slowChannel: config.slowLaneChannel,
            fastModelOverride: config.effectiveFastModel,
            slowModelOverride: config.effectiveSlowModel,
            sourcePrefix: "openai-compatible"
        )
        await sidebarEngine.setEgressDisabled(aiEgressDisabled)
        let feedActive = isRecording || (isReplaySimulating && !isReplayPaused && isReplayUsingLiveSidebar)
        await sidebarEngine.setPaused(isSidebarPaused || !feedActive)
    }

    func effectiveFastLaneConfig(for scenario: ScenarioProfile) -> FastLaneConfig {
        var cfg = config.fastLaneConfig
        cfg.enabled = config.effectiveFastLaneEnabled(for: scenario)
        return cfg
    }

    func effectiveSlowLaneConfig(for scenario: ScenarioProfile) -> ProactiveRadarConfig {
        ProactiveRadarConfig(
            enabled: isSlowLaneEnabled,
            intervalSeconds: config.proactiveRadarIntervalSeconds,
            minNewCharacters: config.proactiveRadarMinNewChars,
            quietWhenRoutine: true,
            scenario: scenario,
            maxCardsPerRound: config.proactiveRadarMaxCardsPerRound
        )
    }

    func resolveAnchor(for selection: TranscriptSelection?) -> InsightCard.Anchor {
        if let selection {
            return InsightCard.Anchor(
                sequenceStart: selection.sequenceStart,
                sequenceEnd: selection.sequenceEnd,
                startOffsetSec: selection.startOffsetSec
            )
        }
        if let last = visibleSegments.last {
            return InsightCard.Anchor(
                sequenceStart: last.sequence,
                sequenceEnd: last.sequence,
                startOffsetSec: last.startOffsetSec
            )
        }
        return InsightCard.Anchor(sequenceStart: 0, sequenceEnd: 0, startOffsetSec: elapsedSeconds)
    }

    func makeQACardTitle(
        action: SelectionAction,
        selection: TranscriptSelection?,
        customQuestion: String?,
        presetOverride: CopilotPreset? = nil
    ) -> String {
        if let preset = presetOverride {
            if let q = customQuestion?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                let shortQ = q.count > 22 ? String(q.prefix(22)) + "…" : q
                return "\(preset.title) · \(shortQ)"
            }
            return preset.title
        }
        if let q = customQuestion?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            let shortQ = q.count > 22 ? String(q.prefix(22)) + "…" : q
            return "\(action.title) · \(shortQ)"
        }
        if let selection {
            let snippet = selection.selectedText
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let short = snippet.count > 18 ? String(snippet.prefix(18)) + "…" : snippet
            return "\(action.title) · \(short)"
        }
        return action.title
    }

    func presetForSelectionAction(_ action: SelectionAction) -> CopilotPreset {
        switch action {
        case .explain: return .answerPoints
        case .findRisks: return .findRisks
        case .askAI, .handoffAgy, .handoffTerminalAgent, .copyWithContext: return .betterSolution
        }
    }

}
