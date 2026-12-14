import Foundation
import MeetingCopilotCore

private struct DynamicBridgeQianwenRPCTransport: QianwenRPCTransport {
    let bridgeLookup: @Sendable () async -> LocalCopilotBridgeServer?

    func isQianwenBridgeReady() async -> Bool {
        guard let bridge = await bridgeLookup() else { return false }
        return await bridge.isQianwenBridgeReady()
    }

    func isBridgeConnected() async -> Bool {
        guard let bridge = await bridgeLookup() else { return false }
        return await bridge.isBridgeConnected()
    }

    func sendQianwenRPC(
        action: String,
        payload: [String: JSONValue],
        timeoutSeconds: TimeInterval
    ) async throws -> JSONValue {
        guard let bridge = await bridgeLookup() else {
            throw QianwenRecordError.bridgeNotConnected
        }
        return try await bridge.sendQianwenRPC(
            action: action,
            payload: payload,
            timeoutSeconds: timeoutSeconds
        )
    }
}

extension MeetingCoordinator {
    public func refreshOpenCLIAvailability() {
        openCLIBinaryPath = OpenCLIQianwenRecordProvider.resolveOpenCLIBinary()
    }

    public func clearQianwenHealthCheckBanner() {
        qianwenHealthCheckMessage = nil
    }

    public func clearQianwenHealthCheckState() {
        qianwenHealthCheckMessage = nil
        qianwenHealthCheckPassed = nil
        qianwenHealthCheckUsedOpenCLI = false
    }

    public func testQianwenConnection(ticketSourceOverride: TingwuTicketSourceKind? = nil) async {
        guard !isTestingQianwenConnection else { return }
        refreshOpenCLIAvailability()
        let effectiveSource = ticketSourceOverride ?? config.tingwuTicketSource
        isTestingQianwenConnection = true
        qianwenHealthCheckMessage = nil
        defer { isTestingQianwenConnection = false }

        let startedAt = Date()
        let useCompanionPath = (effectiveSource == .companionExtension)
            || (effectiveSource == .auto && bridgeStatus.isConnected && bridgeStatus.isQianwenRecordLoggedIn)

        if useCompanionPath {
            qianwenHealthCheckUsedOpenCLI = false
            if !bridgeStatus.isConnected {
                qianwenHealthCheckPassed = false
                qianwenHealthCheckMessage = "❌ Chrome 伴侣插件未连接，请先在「AI 引擎与卡片」完成插件配对，或将鉴权方式切换为「仅本机 opencli」"
                showToast("Chrome 伴侣插件未连接", severity: .warning)
            } else if !bridgeStatus.isQianwenRecordLoggedIn {
                qianwenHealthCheckPassed = false
                qianwenHealthCheckMessage = "⚠️ 伴侣插件已连接但未检测到千问登录态，请在 Chrome 打开并登录 www.qianwen.com 后重试"
                showToast("伴侣插件未检测到千问登录态", severity: .warning)
            } else {
                qianwenHealthCheckPassed = true
                qianwenHealthCheckMessage = "✅ Chrome 伴侣插件已就绪（已登录千问）"
                showToast("Chrome 伴侣插件千问已就绪", severity: .success)
            }
            return
        }

        qianwenHealthCheckUsedOpenCLI = true
        guard let bin = openCLIBinaryPath else {
            qianwenHealthCheckPassed = false
            qianwenHealthCheckMessage = "❌ 未检测到本机 opencli（已扫描 PATH / Homebrew / nvm），请先安装 opencli 或配对 Chrome 伴侣插件"
            showToast("未检测到本机 opencli", severity: .error)
            return
        }

        do {
            _ = try await OpenCLIQianwenRecordProvider(opencliPath: bin).checkConnection()
            let elapsed = Date().timeIntervalSince(startedAt)
            let elapsedText = String(format: "%.1fs", max(0.1, elapsed))
            qianwenHealthCheckPassed = true
            qianwenHealthCheckMessage = "✅ opencli 连通正常（已登录千问，耗时 \(elapsedText)）"
            showToast("千问 opencli 连通正常（\(elapsedText)）", severity: .success)
        } catch {
            qianwenHealthCheckPassed = false
            qianwenHealthCheckMessage = "❌ opencli 实测未通过：\(error.localizedDescription)（如未登录，请先在浏览器登录 www.qianwen.com 或运行 opencli qianwen-record list 排查）"
            showToast("千问 opencli 实测未通过", severity: .error)
        }
    }

    public var isRealtimeASRConfigured: Bool {
        switch effectiveASRStreamingBackend {
        case .tingwuQianwen:
            switch config.tingwuTicketSource {
            case .opencli:
                return openCLIBinaryPath != nil && !(qianwenHealthCheckUsedOpenCLI && qianwenHealthCheckPassed == false)
            case .auto:
                if bridgeStatus.isConnected && bridgeStatus.isQianwenRecordLoggedIn {
                    return true
                }
                return openCLIBinaryPath != nil && !(qianwenHealthCheckUsedOpenCLI && qianwenHealthCheckPassed == false)
            case .companionExtension:
                return bridgeStatus.isConnected && bridgeStatus.isQianwenRecordLoggedIn
            }
        case .tingwuOpenAPI:
            return !committedTingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .asrHub:
            return !config.asrBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public var realtimeASRReadinessLabel: String {
        switch effectiveASRStreamingBackend {
        case .asrHub:
            return isRealtimeASRConfigured ? "asr-hub" : "asr-hub 未配置"
        case .tingwuQianwen:
            let openCLIFailed = qianwenHealthCheckUsedOpenCLI && qianwenHealthCheckPassed == false
            let openCLIPassed = qianwenHealthCheckUsedOpenCLI && qianwenHealthCheckPassed == true
            switch config.tingwuTicketSource {
            case .opencli:
                if openCLIPassed && openCLIBinaryPath != nil {
                    return "千问听悟 (opencli 已连通)"
                }
                if openCLIBinaryPath != nil {
                    return openCLIFailed
                        ? "千问听悟 (opencli 校验失败)"
                        : "千问听悟 (opencli 已检测到)"
                }
                return "未找到本机 opencli"
            case .auto:
                if bridgeStatus.isConnected && bridgeStatus.isQianwenRecordLoggedIn {
                    return "千问听悟（伴侣已登录）"
                }
                if openCLIPassed && openCLIBinaryPath != nil {
                    return "千问听悟 (opencli 已连通)"
                }
                if openCLIBinaryPath != nil {
                    return openCLIFailed
                        ? "千问听悟 (opencli 校验失败)"
                        : "千问听悟 (opencli 可用)"
                }
                return "需伴侣登录或安装 opencli"
            case .companionExtension:
                if bridgeStatus.isConnected && bridgeStatus.isQianwenRecordLoggedIn {
                    return "千问听悟（伴侣已登录）"
                }
                return "听悟待伴侣登录"
            }
        case .tingwuOpenAPI:
            return isRealtimeASRConfigured ? "听悟 OpenAPI" : "听悟待填 JoinURL"
        }
    }

    public var sortedLiveDraftCaptions: [LiveDraftCaption] {
        liveDraftCaptions.values
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
                    return lhs.startOffsetSec < rhs.startOffsetSec
                }
                return lhs.track.rawValue < rhs.track.rawValue
            }
    }

    public var resolvedOfflineRefinementBackend: OfflineRefinementBackendKind {
        switch config.offlineRefinementBackend {
        case .auto:
            return aiEgressDisabled ? .asrHubLocal : .qianwenCloud
        case .qianwenCloud:
            return .qianwenCloud
        case .asrHubLocal:
            return .asrHubLocal
        }
    }

    public var isOfflineRefinementBlockedByPrivacy: Bool {
        aiEgressDisabled && resolvedOfflineRefinementBackend == .qianwenCloud
    }

    public var canRefineOffline: Bool {
        guard !isSessionActive, let meta = currentSession, meta.status == .ended else {
            return false
        }
        return currentSessionHasLocalAudioChunks || !segments.isEmpty
    }

    func recoverIncompleteChunksAcrossSessions() async {
        guard let queue = transcriptionQueue else { return }
        guard let recentSessions = try? await store.listSessions(limit: 50) else { return }
        var recoveredTotal = 0
        for meta in recentSessions {
            let provider = meta.asrProvider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? config.asrProvider
                : meta.asrProvider
            if let count = try? await queue.retryFailedChunks(
                sessionId: meta.sessionId,
                provider: provider,
                includeFailed: false
            ) {
                recoveredTotal += count
            }
        }
        if recoveredTotal > 0 {
            showToast("已自动恢复 \(recoveredTotal) 个未完成转写片段")
        }
        await refreshHistoricalRecoverableCount()
    }

    func scheduleRefreshHistoricalRecoverableCount(delaySeconds: TimeInterval = 1.5) {
        historicalRecoverableDebounceTask?.cancel()
        historicalRecoverableDebounceTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.0, delaySeconds) * 1_000_000_000)
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard !Task.isCancelled, let self else { return }
            self.historicalRecoverableDebounceTask = nil
            await self.performRefreshHistoricalRecoverableCount()
        }
    }

    func refreshHistoricalRecoverableCount() async {
        historicalRecoverableDebounceTask?.cancel()
        historicalRecoverableDebounceTask = nil
        await performRefreshHistoricalRecoverableCount()
    }

    func performRefreshHistoricalRecoverableCount() async {
        guard let recentSessions = try? await store.listSessions(limit: 50) else {
            historicalRecoverableChunksCount = 0
            return
        }
        let activeId = currentSession?.sessionId
        var count = 0
        for meta in recentSessions where meta.sessionId != activeId {
            guard let loaded = try? await store.loadSession(sessionId: meta.sessionId) else { continue }
            for seg in loaded.segments {
                guard seg.status == .failed || seg.status == .pending || seg.status == .transcribing else { continue }
                let fileURL = loaded.directoryURL.appendingPathComponent(seg.audioFile)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    count += 1
                }
            }
        }
        historicalRecoverableChunksCount = count
    }

    public func refineCurrentSessionOffline(includeMeTrack: Bool = false) async {
        guard !isRefiningOffline, !isSessionActive, let meta = currentSession, meta.status == .ended else {
            return
        }
        let targetBackend = resolvedOfflineRefinementBackend
        if aiEgressDisabled && targetBackend == .qianwenCloud {
            showToast("本场已关闭 AI 外发，无法执行千问云端离线精转（可在设置中切换为自动或 asr-hub 本地声纹精转）")
            return
        }

        activeOfflineRefinementGeneration &+= 1
        let generation = activeOfflineRefinementGeneration
        let targetSessionId = meta.sessionId
        let latestMeta = (try? await store.loadSession(sessionId: targetSessionId).metadata) ?? meta
        let resumeMinutesId: String? = (targetBackend == .qianwenCloud) ? latestMeta.pendingRefinementMinutesId : nil

        let autoCleanupCloudRecords = config.tingwuAutoCleanupCloudRecords
        let service: OfflineRefinementService
        switch targetBackend {
        case .asrHubLocal:
            let token = committedASRToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let client: ASRHubClient
            do {
                client = try ASRHubClient(baseURLString: config.asrBaseURL, bearerToken: token)
            } catch {
                showToast("自控 asr-hub 地址无效：\(error.localizedDescription)")
                return
            }
            let hubProvider = ASRHubOfflineRefinementProvider(
                client: client,
                asrProvider: config.asrProvider
            )
            service = OfflineRefinementService(store: store, provider: hubProvider)
        case .qianwenCloud, .auto:
            service = OfflineRefinementService(
                store: store,
                ticketProvider: makeQianwenTicketProvider(skipChatBind: autoCleanupCloudRecords)
            )
        }

        isRefiningOffline = true
        if targetBackend == .asrHubLocal {
            offlineRefinementProgress = aiEgressDisabled
                ? "正在准备 asr-hub 本地声纹精转（local_only）…"
                : "正在准备 asr-hub 声纹离线精转…"
        } else {
            offlineRefinementProgress = (resumeMinutesId?.isEmpty == false)
                ? "正在恢复云端离线精转…"
                : "正在准备云端离线精转…"
        }

        let storeRef = self.store
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeOfflineRefinementGeneration == generation {
                    self.isRefiningOffline = false
                    self.offlineRefinementProgress = nil
                    self.activeOfflineRefinementTask = nil
                }
            }

            do {
                let result = try await service.refineSession(
                    sessionId: targetSessionId,
                    includeMeTrack: includeMeTrack,
                    includeSummary: false,
                    timeoutSec: nil,
                    resumeMinutesId: resumeMinutesId,
                    onMinutesIdSubmitted: { [weak self] minutesId in
                        let trimmed = minutesId.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let updatedMeta = try? await storeRef.mutateSessionMetadata(sessionId: targetSessionId) {
                            $0.pendingRefinementMinutesId = trimmed
                        }
                        await MainActor.run { [weak self] in
                            guard let self, self.currentSession?.sessionId == targetSessionId else { return }
                            if let updatedMeta {
                                self.currentSession = updatedMeta
                            } else {
                                self.currentSession?.pendingRefinementMinutesId = trimmed
                            }
                        }
                    },
                    onProgress: { [weak self] progress in
                        await MainActor.run { [weak self] in
                            guard let self,
                                  self.activeOfflineRefinementGeneration == generation,
                                  self.currentSession?.sessionId == targetSessionId else {
                                return
                            }
                            self.offlineRefinementProgress = progress
                        }
                    }
                )

                guard !Task.isCancelled,
                      (targetBackend == .asrHubLocal || !self.aiEgressDisabled),
                      self.activeOfflineRefinementGeneration == generation,
                      self.currentSession?.sessionId == targetSessionId else {
                    return
                }

                var finalMeta = result.session.metadata
                if targetBackend == .qianwenCloud && finalMeta.pendingRefinementMinutesId != nil {
                    if let cleared = try? await storeRef.mutateSessionMetadata(sessionId: targetSessionId, {
                        $0.pendingRefinementMinutesId = nil
                    }) {
                        finalMeta = cleared
                    } else {
                        finalMeta.pendingRefinementMinutesId = nil
                    }
                }
                self.currentSession = finalMeta
                self.replaceTranscriptState(
                    segments: result.session.segments,
                    bookmarks: result.session.bookmarks
                )
                if !result.chapters.isEmpty {
                    self.isChaptersExpanded = true
                }
                if result.chapters.isEmpty {
                    self.showToast("✅ 离线精转完成：识别 \(result.speakerLabels.count) 位发言人")
                } else {
                    self.showToast("✅ 离线精转完成：识别 \(result.speakerLabels.count) 位发言人、\(result.chapters.count) 个章节")
                }
                self.triggerAutoPolishAfterOfflineRefinement(sessionId: targetSessionId)

                let refinedMinutesId = result.minutesId.trimmingCharacters(in: .whitespacesAndNewlines)
                if targetBackend == .qianwenCloud, self.config.tingwuAutoCleanupCloudRecords, !refinedMinutesId.isEmpty {
                    let cleanupProvider = self.makeQianwenTicketProvider()
                    let stubTicket = TingwuSessionTicket(
                        minutesId: refinedMinutesId,
                        noteId: result.noteId,
                        taskId: "",
                        materialId: "",
                        meetingJoinUrl: ""
                    )
                    Task { [weak self] in
                        var lastError: Error?
                        let delaysNs: [UInt64] = [1_500_000_000, 3_000_000_000, 5_000_000_000]
                        for delay in delaysNs {
                            try? await Task.sleep(nanoseconds: delay)
                            do {
                                try await cleanupProvider.deleteTicket(stubTicket)
                                return
                            } catch {
                                lastError = error
                            }
                        }
                        let detail = lastError?.localizedDescription ?? "未知错误"
                        await MainActor.run { [weak self] in
                            self?.showToast(
                                "离线精转云端记录自动清理失败（\(refinedMinutesId)）：\(detail)",
                                severity: .warning,
                                durationSeconds: 5.0
                            )
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.activeOfflineRefinementGeneration == generation else {
                    return
                }
                self.showToast("离线精转失败：\(error.localizedDescription)")
            }
        }
        activeOfflineRefinementTask = task
        await task.value
    }

    // MARK: - Retry & Obsidian Export

    public func retryFailedChunks() async {
        if committedASRTokenLoadFailed {
            await configureTranscriptionQueue(retryLockedKeychain: true)
        }
        guard let queue = transcriptionQueue else { return }
        var totalRetried = 0
        var sessionIds: [String] = []
        if let activeId = currentSession?.sessionId {
            sessionIds.append(activeId)
        }
        if let recentSessions = try? await store.listSessions(limit: 50) {
            for meta in recentSessions where !sessionIds.contains(meta.sessionId) {
                sessionIds.append(meta.sessionId)
            }
        }
        do {
            for sessionId in sessionIds {
                let count = try await queue.retryFailedChunks(
                    sessionId: sessionId,
                    provider: config.asrProvider,
                    includeFailed: true
                )
                totalRetried += count
            }
            await refreshHistoricalRecoverableCount()
            showToast(totalRetried > 0 ? "已重新入队 \(totalRetried) 个待补传片段" : "没有需要重试的片段")
        } catch {
            showToast("重试失败：\(error.localizedDescription)")
        }
    }

    public func retrySegment(_ chunkId: String) async {
        guard let session = currentSession else { return }
        if committedASRTokenLoadFailed {
            await configureTranscriptionQueue(retryLockedKeychain: true)
        }
        guard let queue = transcriptionQueue else { return }
        do {
            try await queue.retrySegment(chunkId: chunkId, sessionId: session.sessionId, provider: config.asrProvider)
            showToast("已重新提交片段 \(chunkId)")
        } catch {
            showToast("重试失败：\(error.localizedDescription)")
        }
    }

    func makeQianwenTicketProvider(skipChatBind: Bool? = nil) -> CompositeQianwenRecordProvider {
        let sourceLock = tingwuTicketSourceLock
        let currentTicketSource = config.tingwuTicketSource
        sourceLock.withLock { $0 = currentTicketSource }
        let shouldSkipChatBind = skipChatBind ?? config.tingwuAutoCleanupCloudRecords
        let transport = DynamicBridgeQianwenRPCTransport { [weak self] in
            await MainActor.run {
                self?.bridgeServer
            }
        }
        return CompositeQianwenRecordProvider(
            sourceProvider: { sourceLock.withLock { $0 } },
            bridgeProvider: BridgeQianwenRecordProvider(
                bridge: transport,
                skipChatBindProvider: { shouldSkipChatBind }
            ),
            opencliProvider: OpenCLIQianwenRecordProvider(),
            isBridgeReady: { [weak self] in
                let bridge = await MainActor.run { self?.bridgeServer }
                guard let bridge else { return false }
                return await bridge.isQianwenBridgeReady()
            },
            isBridgeConnected: { [weak self] in
                let bridge = await MainActor.run { self?.bridgeServer }
                guard let bridge else { return false }
                return await bridge.isBridgeConnected()
            }
        )
    }

    func stopTingwuStreaming(drainTimeoutSeconds: TimeInterval = 3.0) async {
        activeTingwuGeneration &+= 1
        activeTingwuForwarderLock.withLock { $0 = nil }
        isTingwuStreamingActive = false
        liveDraftCaptions = [:]
        let session = activeTingwuSession
        activeTingwuSession = nil
        if let session {
            await session.stop(drainTimeoutSeconds: drainTimeoutSeconds)
        }
    }

    func stopASRHubLivePreview() async {
        activeASRHubPreviewGeneration &+= 1
        activeASRHubPreviewLock.withLock { $0 = nil }
        let preview = activeASRHubPreview
        activeASRHubPreview = nil
        if !isTingwuStreamingActive {
            liveDraftCaptions = [:]
        }
        if let preview {
            await preview.stop()
        }
    }

    func startASRHubLivePreviewProbe(for sessionId: String) {
        let probeBaseURL = config.asrBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probeBaseURL.isEmpty else { return }
        let probeToken = committedASRToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let probeProvider = config.asrProvider
        activeASRHubPreviewGeneration &+= 1
        let previewGeneration = activeASRHubPreviewGeneration

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let client = try? ASRHubClient(baseURLString: probeBaseURL, bearerToken: probeToken) else { return }
            do {
                let health = try await client.checkHealth()
                self.asrHubOnlineDiarizationAvailable = health.diarizationOnlineSupported
                await self.syncTranscriptionQueueDiarizationState()
                guard (self.recordingState == .recording || self.recordingState == .starting),
                      self.currentSession?.sessionId == sessionId,
                      !self.isTingwuStreamingActive,
                      self.activeASRHubPreviewGeneration == previewGeneration else {
                    return
                }
                if health.streamingWS {
                    let preview = ASRHubLivePreviewManager(
                        baseURL: client.baseURL,
                        bearerToken: probeToken.isEmpty ? nil : probeToken,
                        provider: probeProvider,
                        onDraftUpdate: { [weak self] caption in
                            Task { @MainActor [weak self] in
                                guard let self,
                                      (self.recordingState == .recording || self.recordingState == .starting),
                                      !self.isTingwuStreamingActive,
                                      self.activeASRHubPreviewGeneration == previewGeneration,
                                      self.currentSession?.sessionId == sessionId else {
                                    return
                                }
                                if caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    self.liveDraftCaptions.removeValue(forKey: caption.track)
                                } else {
                                    self.liveDraftCaptions[caption.track] = caption
                                }
                            }
                        }
                    )
                    self.activeASRHubPreview = preview
                    self.activeASRHubPreviewLock.withLock { $0 = preview }
                }
            } catch {
                guard (self.recordingState == .recording || self.recordingState == .starting),
                      self.currentSession?.sessionId == sessionId,
                      !self.isTingwuStreamingActive,
                      self.activeASRHubPreviewGeneration == previewGeneration else {
                    return
                }
                let msg = "无法连接 ASR 服务（\(probeBaseURL)）：\(error.localizedDescription)。声音已在本地正常录制，请启动 asr-hub 或前往「设置 → 音频与转写」切换为千问听悟云流式。"
                if self.warningBanner == nil {
                    self.warningBanner = .asrServiceUnavailable(message: msg)
                }
                self.showToast(msg, severity: .warning)
            }
        }
    }

    static func conciseTingwuFallbackReason(_ error: Error) -> String {
        let collapsed = error.localizedDescription
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "未知错误" }
        if collapsed.count <= 140 {
            return collapsed
        }
        return String(collapsed.prefix(139)) + "…"
    }

    func handleTingwuStreamError(
        sessionId: String,
        track: SpeakerTrack,
        error: Error,
        generation: UInt64
    ) async {
        guard activeTingwuGeneration == generation, isTingwuStreamingActive else { return }
        activeTingwuGeneration &+= 1
        activeTingwuForwarderLock.withLock { $0 = nil }
        isTingwuStreamingActive = false
        liveDraftCaptions = [:]
        let failedSession = activeTingwuSession
        activeTingwuSession = nil
        let reason = Self.conciseTingwuFallbackReason(error)
        let baseNotice = "听悟不可用，已自动回落 asr-hub（\(reason)）"
        tingwuStatusNotice = baseNotice
        showToast(
            "云上听悟连接中断（\(reason)），后续切片已自动无缝回落 asr-hub",
            severity: .warning,
            durationSeconds: 6.0
        )
        if let failedSession {
            await failedSession.stop(drainTimeoutSeconds: 1.0)
        }
        startASRHubLivePreviewProbe(for: sessionId)
        let backfilledCount = await backfillUnfinishedChunksAfterTingwuFallback(
            sessionId: sessionId,
            tingwuSession: failedSession,
            showSummaryToast: false
        )
        if backfilledCount > 0, tingwuStatusNotice == baseNotice {
            tingwuStatusNotice = "\(baseNotice)，已加入补转队列 \(backfilledCount) 个切片"
        }
    }

    @discardableResult
    func backfillUnfinishedChunksAfterTingwuFallback(
        sessionId: String,
        tingwuSession: TingwuStreamingSession? = nil,
        showSummaryToast: Bool = true
    ) async -> Int {
        guard let queue = transcriptionQueue else { return 0 }
        let targetTingwu = tingwuSession ?? activeTingwuSession
        let sessionWatermarks = await targetTingwu?.lastFinalEndOffsets() ?? [:]
        var watermarkByTrack: [SpeakerTrack: Double] = lastTingwuFinalEndOffsetByTrack
        for (track, offset) in sessionWatermarks {
            watermarkByTrack[track] = max(watermarkByTrack[track] ?? 0.0, offset)
        }

        let coveredChunkIds: Set<String>
        if currentSession?.sessionId == sessionId {
            coveredChunkIds = Set(
                segments
                    .filter { $0.status == .done || $0.status == .pending || $0.status == .transcribing }
                    .map(\.chunkId)
            )
        } else if let loaded = try? await store.loadSession(sessionId: sessionId) {
            coveredChunkIds = Set(
                loaded.segments
                    .filter { $0.status == .done || $0.status == .pending || $0.status == .transcribing }
                    .map(\.chunkId)
            )
        } else {
            coveredChunkIds = []
        }

        let manifest = (try? await store.loadAudioChunkManifest(sessionId: sessionId)) ?? []
        guard !manifest.isEmpty else { return 0 }

        let sessionDir = await store.sessionDirectory(for: sessionId)
        let provider = config.asrProvider
        let fm = FileManager.default
        var backfilledCount = 0

        for entry in manifest {
            let trackWatermark = watermarkByTrack[entry.track] ?? 0.0
            let needsBackfill = (trackWatermark > 0.0) ? (entry.endOffsetSec > trackWatermark) : true
            guard needsBackfill else { continue }
            guard !enqueuedBackfillChunkIds.contains(entry.chunkId) else { continue }
            guard !coveredChunkIds.contains(entry.chunkId) else { continue }

            let fileURL = sessionDir.appendingPathComponent(entry.relativeAudioPath)
            guard fm.fileExists(atPath: fileURL.path) else { continue }

            let ext = fileURL.pathExtension.lowercased()
            let format: AudioChunkFormat = (ext == AudioChunkFormat.wav.fileExtension) ? .wav : .aac
            let durationSec = max(0.0, entry.endOffsetSec - entry.startOffsetSec)
            let payload = AudioChunkPayload(
                chunkId: entry.chunkId,
                sequence: entry.sequence,
                track: entry.track,
                startOffsetSec: entry.startOffsetSec,
                endOffsetSec: entry.endOffsetSec,
                fileURL: fileURL,
                relativeAudioPath: entry.relativeAudioPath,
                format: format,
                durationSec: durationSec
            )

            enqueuedBackfillChunkIds.insert(entry.chunkId)
            do {
                try await queue.enqueue(chunk: payload, sessionId: sessionId, provider: provider)
                backfilledCount += 1
            } catch {
                enqueuedBackfillChunkIds.remove(entry.chunkId)
            }
        }

        if backfilledCount > 0, showSummaryToast {
            showToast("听悟已切换至 asr-hub，已自动补转尾部 \(backfilledCount) 个本地切片防丢字")
        }
        return backfilledCount
    }

    func refreshCurrentSessionLocalChunksFlag() async {
        guard let sessionId = currentSession?.sessionId else {
            currentSessionHasLocalAudioChunks = false
            return
        }
        let chunksDir = await store.chunksDirectory(for: sessionId)
        let hasChunks = (try? FileManager.default.contentsOfDirectory(atPath: chunksDir.path))?
            .contains { $0.hasSuffix(".m4a") || $0.hasSuffix(".wav") } ?? false
        if currentSession?.sessionId == sessionId {
            currentSessionHasLocalAudioChunks = hasChunks
        }
    }

    func configureTranscriptionQueue(retryLockedKeychain: Bool = false) async {
        let shouldRetryKeychain = retryLockedKeychain
            && (committedASRTokenLoadFailed
                || (effectiveASRStreamingBackend == .tingwuOpenAPI && committedTingwuOfficialJoinURLLoadFailed))
        if shouldRetryKeychain {
            let previousOpenAIKey = committedOpenAIAPIKey
            if let result = try? secretsVault.loadOrMigrateAll() {
                let partialFailures = Set(result.partialLegacyFailures)
                let allLegacyReadsFailed = result.secrets.isEmpty && !partialFailures.isEmpty
                vaultLoadFailed = allLegacyReadsFailed
                applyRecoveredVaultSecrets(
                    result.secrets,
                    partialFailures: partialFailures,
                    includeTingwu: !allLegacyReadsFailed
                )
                if committedOpenAIAPIKey != previousOpenAIKey {
                    rebuildOpenAIBackend()
                }
            }
        }

        let token = committedASRToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let client: ASRHubClient
        if let parsed = try? ASRHubClient(baseURLString: config.asrBaseURL, bearerToken: token) {
            client = parsed
        } else {
            client = ASRHubClient(baseURL: URL(string: "http://127.0.0.1:8765")!, bearerToken: token)
        }

        if let existing = transcriptionQueue {
            await existing.updateTranscriber(client)
            await existing.updateEchoGuardMode(config.echoGuardMode)
            await existing.updateDomainGlossary(config.domainGlossary)
        } else {
            let queue = TranscriptionQueue(
                store: store,
                transcriber: client,
                maxConcurrent: 2,
                echoGuardMode: config.echoGuardMode
            )
            await queue.updateDomainGlossary(config.domainGlossary)
            await queue.setSegmentUpdateHandler { [weak self] sessionId, updatedSegment in
                guard let self else { return }
                await MainActor.run {
                    self.upsertSegment(updatedSegment, sessionId: sessionId)
                }
            }
            transcriptionQueue = queue
        }
        await syncTranscriptionQueueDiarizationState()
    }

    func syncTranscriptionQueueDiarizationState() async {
        guard let queue = transcriptionQueue else { return }
        let mode = currentSession?.audioMode ?? config.recordingMode
        let onlineEnabled = config.asrHubOnlineDiarizationEnabled && asrHubOnlineDiarizationAvailable
        await queue.updateOnlineDiarization(enabled: onlineEnabled, recordingMode: mode)
        await queue.updateLocalOnly(aiEgressDisabled)
    }

}
