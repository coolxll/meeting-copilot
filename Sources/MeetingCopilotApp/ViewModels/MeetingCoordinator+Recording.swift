import AppKit
import AVFoundation
import Foundation
import os
import MeetingCopilotCore

extension MeetingCoordinator {
    public var resolvedActiveMicrophone: AudioInputDeviceInfo? {
        let preferred = config.preferredMicrophoneUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty,
           let match = availableMicrophones.first(where: { $0.uid == preferred }) {
            return match
        }
        return availableMicrophones.first(where: { $0.isDefault })
    }

    public var activeMicrophoneDisplayName: String {
        let preferred = config.preferredMicrophoneUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty,
           let match = availableMicrophones.first(where: { $0.uid == preferred }) {
            return match.name
        }
        if let def = availableMicrophones.first(where: { $0.isDefault }) {
            return "系统默认（\(def.name)）"
        }
        return "系统默认麦克风"
    }

    public var isMicrophoneReady: Bool {
        micAuthorizationStatus == .authorized
    }

    public var isActiveMicrophoneLikelyVirtualOrRemote: Bool {
        resolvedActiveMicrophone?.isLikelyVirtualOrRemote ?? false
    }

    // MARK: - Crash Recovery & Session Control

    /// Scans recent/persisted sessions on startup and normalizes any crash-leftover `.recording`
    /// status on disk to `.ended` via `store.mutateSessionMetadata`.
    func normalizeCrashLeftoverRecordingSessions() async {
        guard let sessions = try? await store.listSessions(limit: 0) else { return }
        let now = Date()
        for meta in sessions where meta.status == .recording {
            _ = try? await store.mutateSessionMetadata(sessionId: meta.sessionId) { updated in
                guard updated.status == .recording else { return }
                updated.status = .ended
                updated.endedAt = updated.endedAt ?? now
            }
        }
    }

    public func startNewSession(
        titleOverride: String? = nil,
        modeOverride: RecordingMode? = nil,
        scenarioOverride: ScenarioProfile? = nil,
        aiEgressDisabledOverride: Bool? = nil,
        boundDirsOverride: [String]? = nil,
        steeringAnchorsOverride: [String]? = nil,
        sidebarPausedOverride: Bool? = nil,
        keepWindowBackgrounded: Bool = false,
        triggeredByClient: String? = nil
    ) async {
        guard !isTransitioningSession else { return }
        if recordingState == .recording {
            showToast("当前已在录制中", severity: .warning)
            return
        }
        let wasPaused = (recordingState == .paused)
        let wasInNewDraft = (currentSession == nil)
        var standbyAnchorsToCarry: [SteeringAnchor] = wasInNewDraft
            ? (!steeringAnchors.isEmpty ? steeringAnchors : draftSteeringAnchors)
            : (wasPaused ? [] : draftSteeringAnchors)
        if let steeringAnchorsOverride {
            var seenTexts = Set(standbyAnchorsToCarry.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
            for raw in steeringAnchorsOverride {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenTexts.insert(trimmed).inserted else { continue }
                standbyAnchorsToCarry.append(SteeringAnchor(text: trimmed))
            }
        }
        let initialAIEgressDisabled = aiEgressDisabledOverride ?? (wasPaused ? false : draftAIEgressDisabled)
        pendingStopAfterTransition = false
        recordingState = .starting
        if !keepWindowBackgrounded && isStandardWindowHidden {
            isStandardWindowHidden = false
            onLayoutStateChanged?()
        }

        stopAudioPlaybackAndClearManifestCache()
        focusModeCardIndex = 0
        await stopSecondScreenServerForSessionBoundary()
        await stopMicrophoneTest()
        if isReplaySimulating {
            await stopReplaySimulationInternal(showToastMessage: false)
        }

        if wasPaused {
            await stopSessionInternal(triggerRetentionScan: false, finalizeToIdle: false)
        }
        if pendingStopAfterTransition {
            pendingStopAfterTransition = false
            recordingState = .idle
            return
        }

        // Session-scoped overrides: apply ONLY to this session's metadata and AudioPipelineConfiguration
        // without mutating global `config.recordingMode` or `config.defaultScenario`.
        let effectiveMode = modeOverride ?? (wasPaused ? config.recordingMode : draftRecordingMode)
        let effectiveScenario = scenarioOverride
            ?? (wasPaused ? config.defaultScenario : (hasExplicitDraftScenarioSelection ? draftScenario : config.defaultScenario))
        let effectiveASRBackend = wasPaused ? config.asrStreamingBackend : effectiveDraftASRStreamingBackend
        activeSessionASRStreamingBackend = effectiveASRBackend

        let resolvedTitle: String
        var usedDefaultPlaceholderTitle = false
        var initialCalendarAttendeeCount: Int? = nil
        let trimmedDraft = (wasInNewDraft ? sessionTitleDraft : (wasPaused ? "" : draftTitle))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPendingCalendar = pendingCalendarTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let titleOverride, !titleOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = titleOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if !trimmedDraft.isEmpty
                    && (wasInNewDraft || trimmedDraft != currentSession?.title || trimmedDraft == trimmedPendingCalendar) {
            resolvedTitle = trimmedDraft
            if let cachedMeeting = activeUpcomingCalendarMeeting,
               cachedMeeting.title.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedDraft {
                initialCalendarAttendeeCount = cachedMeeting.attendeeNames.count
            }
        } else if let trimmedPendingCalendar, !trimmedPendingCalendar.isEmpty {
            resolvedTitle = trimmedPendingCalendar
            if let cachedMeeting = activeUpcomingCalendarMeeting {
                initialCalendarAttendeeCount = cachedMeeting.attendeeNames.count
            }
        } else if config.autoApplyCalendarTitleOnStart,
                  let cachedMeeting = activeUpcomingCalendarMeeting,
                  !cachedMeeting.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = cachedMeeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
            initialCalendarAttendeeCount = cachedMeeting.attendeeNames.count
        } else if effectiveScenario == .auto {
            resolvedTitle = "新会议 \(MeetingCoding.formatDateOnly(Date()))"
            usedDefaultPlaceholderTitle = true
        } else {
            resolvedTitle = "\(effectiveScenario.displayName) \(MeetingCoding.formatDateOnly(Date()))"
            usedDefaultPlaceholderTitle = true
        }
        pendingCalendarTitle = nil

        await configureTranscriptionQueue(retryLockedKeychain: true)
        cancelInFlightSessionTasks()

        let defaultSlowEnabled = config.proactiveRadarEnabled && effectiveScenario.defaultSlowLaneEnabled
        let defaultPaused = !config.effectiveFastLaneEnabled(for: effectiveScenario)
            && !defaultSlowEnabled
        let effectiveSidebarPaused = sidebarPausedOverride ?? defaultPaused
        let effectiveSlowEnabled = effectiveSidebarPaused ? false : defaultSlowEnabled
        let effectiveBoundDirs = boundDirsOverride.map(SessionMetadata.normalizePathList) ?? config.boundDirs

        var createdMeta: SessionMetadata?
        do {
            var meta = try await store.createSession(
                title: resolvedTitle,
                scenario: effectiveScenario,
                audioMode: effectiveMode,
                captureEngine: config.captureEngine,
                asrProvider: config.asrProvider,
                audioRetentionDays: config.audioRetentionDays,
                preMeetingContext: config.preMeetingContext,
                boundDirs: effectiveBoundDirs,
                contextFiles: config.attachedContextFiles,
                sidebarPaused: effectiveSidebarPaused,
                aiEgressDisabled: initialAIEgressDisabled
            )
            if !standbyAnchorsToCarry.isEmpty {
                if let persistedWithAnchors = try? await store.updateSteeringAnchors(
                    sessionId: meta.sessionId,
                    anchors: standbyAnchorsToCarry
                ) {
                    meta = persistedWithAnchors
                } else {
                    meta.steeringAnchors = standbyAnchorsToCarry
                }
            }
            clearPreservedNewSessionDraftFields()
            createdMeta = meta
            currentSession = meta
            activeSessionCalendarAttendeeCount = initialCalendarAttendeeCount
            closeSpeakerRenamePopover()
            closeTranscriptSearchBar()
            sessionTitleDraft = meta.title
            if !usedDefaultPlaceholderTitle && meta.scenario == .auto,
               let titleHit = ScenarioAutoClassifier.classifyTitleOnly(title: meta.title),
               titleHit.scenario != .auto {
                applyAutoDetectedScenario(titleHit.scenario, forSessionId: meta.sessionId)
            }
            if usedDefaultPlaceholderTitle && config.autoApplyCalendarTitleOnStart {
                schedulePostStartCalendarAutoNaming(
                    sessionId: meta.sessionId,
                    placeholderTitle: resolvedTitle
                )
            }
            replaceTranscriptState(segments: [], bookmarks: [])
            insightCards = []
            lastTingwuFinalEndOffsetByTrack = [:]
            enqueuedBackfillChunkIds = []
            liveQACard = nil
            lastQARetryContext = nil
            selectedProviderTabByCard = [:]
            unreadCautionCardsCount = 0
            sessionUsageSummary = .empty
            lastSummaryResult = nil
            lastSummarySessionId = nil
            setCommittedSummaryMarkdown(nil)
            rightPaneTab = .cards
            isSlowLaneEnabled = effectiveSlowEnabled
            isSidebarPaused = effectiveSidebarPaused
            aiEgressDisabled = meta.aiEgressDisabled
            liveDraftCaptions = [:]
            isTingwuStreamingActive = false
            tingwuStatusNotice = nil
            replayMissingAINotice = nil
            isChaptersExpanded = false
            currentSessionHasLocalAudioChunks = false
            confirmDeleteSessionId = nil
            renamingSessionId = nil
            renameSessionDraft = ""
            highlightClearTask?.cancel()
            highlightClearTask = nil
            highlightedSequenceRange = nil
            scrollJumpRequest = nil
            isAutoScrollEnabled = true
            clearSelection()
            askSessionHistory.reset(sessionId: meta.sessionId)
            apiQASentChunkIdsBySession[meta.sessionId] = []
            apiQASentBookmarkIdsBySession[meta.sessionId] = []
            clipboard.resetCursor(for: meta.sessionId)
            accumulatedActiveSeconds = 0
            elapsedSeconds = 0
            warningBanner = nil
            silenceNudgeActive = false
            reloadContextPack()
            await syncSessionAnchorsAndKnowledge(for: meta)
            await syncTranscriptionQueueDiarizationState()

            let captureNotice = try await startAudioCapture(for: meta, startingSequence: 1, initialOffsetSec: 0.0)
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                recordingState = .stopping
                await stopSessionInternal(triggerRetentionScan: true)
                return
            }

            recordingState = .recording
            startElapsedTimer()
            await startSidebarEngineForCurrentSession()
            await refreshHistoricalRecoverableCount()
            await refreshSessionHistory()
            guard recordingState == .recording else { return }
            let cleanClient = triggeredByClient?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let captureNotice {
                if let cleanClient, !cleanClient.isEmpty {
                    showToast("由 \(cleanClient) 开始录制：\(meta.title)（\(captureNotice)）", durationSeconds: 6.0)
                } else {
                    showToast(captureNotice, durationSeconds: 6.0)
                }
            } else if let cleanClient, !cleanClient.isEmpty {
                showToast("由 \(cleanClient) 开始录制：\(meta.title)")
            } else if isTingwuStreamingActive {
                showToast("开始录制（云上听悟流式）：\(meta.title)")
            } else {
                showToast("开始录制：\(meta.title)")
            }
        } catch {
            await audioPipeline.stop()
            await stopTingwuStreaming(drainTimeoutSeconds: 0.5)
            await stopASRHubLivePreview()
            if let created = createdMeta {
                if let ended = try? await store.endSession(sessionId: created.sessionId),
                   currentSession?.sessionId == created.sessionId {
                    currentSession = ended
                }
            }
            pendingStopAfterTransition = false
            activeSessionASRStreamingBackend = nil
            recordingState = .idle
            await refreshSessionHistory()
            warningBanner = .captureError(engine: config.captureEngine, message: error.localizedDescription)
            showToast("启动录制失败：\(error.localizedDescription)", severity: .error)
        }
    }

    public func pauseSession() async {
        guard recordingState == .recording, var meta = currentSession else { return }
        recordingState = .pausing

        await audioPipeline.stop()
        await stopTingwuStreaming(drainTimeoutSeconds: 3.0)
        await stopASRHubLivePreview()
        stopAudioPlaybackAndClearManifestCache()
        stopElapsedTimer()
        if let segStart = currentSegmentStartDate {
            accumulatedActiveSeconds += Date().timeIntervalSince(segStart)
            currentSegmentStartDate = nil
        }
        elapsedSeconds = accumulatedActiveSeconds
        remoteLevel = 0
        meLevel = 0
        meta.status = .paused
        currentSession = meta
        try? await store.updateSessionMetadata(meta)
        await sidebarEngine.setPaused(true)
        recordingState = .paused

        if pendingStopAfterTransition {
            pendingStopAfterTransition = false
            await stopSession()
            return
        }
        showToast("已暂停录制（系统音频句柄已释放）")
    }

    public func resumeSession() async {
        guard recordingState == .paused, var meta = currentSession else { return }
        recordingState = .starting

        stopAudioPlaybackAndClearManifestCache()
        await stopMicrophoneTest()
        if activeSessionASRStreamingBackend == nil {
            activeSessionASRStreamingBackend = effectiveDraftASRStreamingBackend
        }
        if committedASRTokenLoadFailed
            || (effectiveASRStreamingBackend == .tingwuOpenAPI && committedTingwuOfficialJoinURLLoadFailed) {
            await configureTranscriptionQueue(retryLockedKeychain: true)
        }
        let nextSeq = await nextSequenceForSession(meta)
        let resumeOffset = sessionTimelineOffset(for: meta)
        do {
            let captureNotice = try await startAudioCapture(for: meta, startingSequence: nextSeq, initialOffsetSec: resumeOffset)
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                recordingState = .stopping
                await stopSessionInternal(triggerRetentionScan: true)
                return
            }
            meta.status = .recording
            currentSession = meta
            try? await store.updateSessionMetadata(meta)
            recordingState = .recording
            silenceNudgeActive = false
            startElapsedTimer()
            await syncSidebarEngineState()
            guard recordingState == .recording else { return }
            if let captureNotice {
                showToast(captureNotice, durationSeconds: 6.0)
            } else {
                showToast("已恢复录制")
            }
        } catch {
            await audioPipeline.stop()
            await stopTingwuStreaming(drainTimeoutSeconds: 0.5)
            await stopASRHubLivePreview()
            recordingState = .paused
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                await stopSession()
                return
            }
            warningBanner = .captureError(engine: meta.captureEngine, message: error.localizedDescription)
            showToast("恢复录制失败：\(error.localizedDescription)")
        }
    }

    public func stopSession() async {
        if isReplaySimulating {
            await stopReplaySimulationInternal(showToastMessage: true)
            return
        }
        switch recordingState {
        case .starting, .switching, .pausing:
            pendingStopAfterTransition = true
            return
        case .stopping:
            return
        case .idle:
            guard let meta = currentSession, meta.status != .ended else { return }
        case .recording, .paused:
            break
        }
        pendingStopAfterTransition = false
        recordingState = .stopping
        await stopSessionInternal(triggerRetentionScan: true)
    }

    func stopSessionInternal(
        triggerRetentionScan: Bool,
        finalizeToIdle: Bool = true,
        triggerAutoPolishFlush: Bool = true
    ) async {
        await stopSecondScreenServerForSessionBoundary()
        guard let meta = currentSession else {
            activeSessionASRStreamingBackend = nil
            if finalizeToIdle {
                recordingState = .idle
            }
            return
        }
        cancelInFlightSessionTasks()
        await sidebarEngine.stop()
        await audioPipeline.stop()
        await stopTingwuStreaming(drainTimeoutSeconds: 3.0)
        await stopASRHubLivePreview()
        stopAudioPlaybackAndClearManifestCache()
        tingwuStatusNotice = nil
        activeSessionASRStreamingBackend = nil
        stopElapsedTimer()
        if let segStart = currentSegmentStartDate {
            accumulatedActiveSeconds += Date().timeIntervalSince(segStart)
            currentSegmentStartDate = nil
        }
        elapsedSeconds = accumulatedActiveSeconds
        remoteLevel = 0
        meLevel = 0
        silenceNudgeActive = false

        var shouldRunPostStopLLMClassify = false
        if meta.scenario == .auto && !segments.isEmpty {
            let alreadyClassifiedByLLM = llmScenarioClassifiedSessionIds.contains(meta.sessionId)
            // If LLM already judged the meeting to be general (`.auto`), only let explicit title keywords override it.
            let resolvedScenario: ScenarioProfile
            if alreadyClassifiedByLLM {
                resolvedScenario = ScenarioAutoClassifier.classifyTitleOnly(title: meta.title)?.scenario ?? .auto
            } else {
                resolvedScenario = ScenarioAutoClassifier.classifyFinal(
                    title: meta.title,
                    segments: segments,
                    recordingMode: meta.audioMode
                )
            }
            if resolvedScenario != .auto {
                if let updated = try? await store.mutateSessionMetadata(sessionId: meta.sessionId, { stored in
                    if stored.scenario == .auto {
                        stored.scenario = resolvedScenario
                    }
                }) {
                    currentSession = updated
                } else {
                    var fallbackMeta = meta
                    fallbackMeta.scenario = resolvedScenario
                    currentSession = fallbackMeta
                }
            } else if !alreadyClassifiedByLLM {
                let visibleChars = segments
                    .filter(\.isVisibleInTranscript)
                    .reduce(0) { $0 + $1.effectiveText.count }
                if visibleChars >= 300 {
                    shouldRunPostStopLLMClassify = true
                }
            }
        }

        if let ended = try? await store.endSession(sessionId: meta.sessionId) {
            currentSession = ended
        }
        if finalizeToIdle {
            recordingState = .idle
        }
        await refreshCurrentSessionLocalChunksFlag()
        await refreshSessionHistory()
        if triggerRetentionScan {
            await refreshExpiredAudioCandidates()
        }
        showToast("会话已结束并落盘 transcript.md")
        if shouldRunPostStopLLMClassify, let endedMeta = currentSession, endedMeta.scenario == .auto {
            scheduleLLMScenarioClassificationIfEligible(
                meta: endedMeta,
                segments: segments,
                allowFallbackToLocalRules: false
            )
        }
        if triggerAutoPolishFlush && finalizeToIdle {
            flushLiveTranscriptPolishOnStop(sessionId: meta.sessionId)
        }
    }

    public func commitSessionTitle() async {
        let trimmed = sessionTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var meta = currentSession else {
            // In `.newDraft`, preserve the trimmed draft title for the upcoming meeting without reverting.
            sessionTitleDraft = trimmed
            draftTitle = trimmed
            return
        }
        guard !trimmed.isEmpty else {
            sessionTitleDraft = meta.title
            return
        }
        guard trimmed != meta.title else { return }
        meta.title = trimmed
        currentSession = meta
        do {
            try await store.updateSessionMetadata(meta)
        } catch {
            showToast("保存会议标题失败：\(error.localizedDescription)", severity: .error)
            return
        }
        await refreshSessionHistory()
        showToast("已更新会议标题", severity: .success)

        // Re-evaluate scenario if still `.auto` when the user provides a meaningful title.
        if meta.scenario == .auto {
            if let titleHit = ScenarioAutoClassifier.classifyTitleOnly(title: trimmed),
               titleHit.scenario != .auto {
                applyAutoDetectedScenario(titleHit.scenario, forSessionId: meta.sessionId)
            } else {
                let visibleChars = cachedVisibleSegments.reduce(0) { $0 + $1.effectiveText.count }
                if visibleChars >= 300 {
                    llmScenarioClassifiedSessionIds.remove(meta.sessionId)
                    scheduleLLMScenarioClassificationIfEligible(
                        meta: meta,
                        segments: cachedVisibleSegments,
                        allowFallbackToLocalRules: false
                    )
                }
            }
        }
    }

    func schedulePostStartCalendarAutoNaming(sessionId: String, placeholderTitle: String) {
        let service = effectiveCalendarService
        guard service.currentAuthorizationState() == .authorized else { return }
        activeCalendarAutoTitleTask?.cancel()
        activeCalendarAutoTitleTask = Task { [weak self] in
            let meeting = await service.fetchActiveOrUpcomingMeeting(
                withinMinutes: 30,
                requestPermissionIfNeeded: false
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.activeCalendarAutoTitleTask = nil
                guard let meeting else { return }
                self.upcomingCalendarMeeting = meeting
                let newTitle = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !newTitle.isEmpty else { return }
                guard var current = self.currentSession,
                      current.sessionId == sessionId,
                      current.title == placeholderTitle else {
                    return
                }
                current.title = newTitle
                self.currentSession = current
                self.sessionTitleDraft = newTitle
                if !meeting.attendeeNames.isEmpty {
                    self.activeSessionCalendarAttendeeCount = meeting.attendeeNames.count
                }
                Task { [weak self] in
                    guard let self else { return }
                    _ = try? await self.store.mutateSessionMetadata(sessionId: sessionId) { stored in
                        if stored.title == placeholderTitle {
                            stored.title = newTitle
                        }
                    }
                    await self.refreshSessionHistory()
                }
                self.showToast("📅 已根据日程自动命名：\(newTitle)", severity: .success)
                if current.scenario == .auto,
                   let titleHit = ScenarioAutoClassifier.classifyTitleOnly(title: newTitle),
                   titleHit.scenario != .auto {
                    self.applyAutoDetectedScenario(titleHit.scenario, forSessionId: sessionId)
                }
            }
        }
    }

    public func switchToScreenCaptureKit() async {
        guard !isTransitioningSession else { return }
        let stateBeforeSwitch = recordingState
        let previousEngine = (stateBeforeSwitch == .idle) ? config.captureEngine : (currentSession?.captureEngine ?? config.captureEngine)
        let previousGlobalMode = config.recordingMode
        let previousSessionMode = activeRecordingMode

        if stateBeforeSwitch == .idle {
            config.captureEngine = .screenCaptureKit
            settingsDraft.syncLiveConfigField(\.captureEngine, newValue: .screenCaptureKit)
            warningBanner = nil
            pendingStopAfterTransition = false
            do {
                _ = try await store.updateConfig { $0.captureEngine = .screenCaptureKit }
                showToast("系统音频引擎已切换为 ScreenCaptureKit", severity: .success)
            } catch {
                showToast("保存音频引擎配置失败：\(error.localizedDescription)", severity: .error)
            }
            return
        }

        recordingState = .switching

        config.captureEngine = .screenCaptureKit
        settingsDraft.syncLiveConfigField(\.captureEngine, newValue: .screenCaptureKit)
        do {
            _ = try await store.updateConfig { $0.captureEngine = .screenCaptureKit }
        } catch {
            showToast("保存音频引擎配置失败：\(error.localizedDescription)", severity: .error)
        }
        warningBanner = nil

        if stateBeforeSwitch == .paused, var pausedMeta = currentSession {
            pausedMeta.captureEngine = .screenCaptureKit
            currentSession = pausedMeta
            do {
                try await store.updateSessionMetadata(pausedMeta)
            } catch {
                showToast("保存会话音频引擎失败：\(error.localizedDescription)", severity: .error)
            }
            recordingState = .paused
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                await stopSession()
                return
            }
            showToast("系统音频引擎已切换为 ScreenCaptureKit（恢复录制后生效）", severity: .success)
            return
        }

        guard stateBeforeSwitch == .recording, var meta = currentSession else {
            recordingState = stateBeforeSwitch
            showToast("系统音频引擎已切换为 ScreenCaptureKit", severity: .success)
            return
        }

        await audioPipeline.stop()
        await stopTingwuStreaming(drainTimeoutSeconds: 3.0)
        await stopASRHubLivePreview()
        meta.captureEngine = .screenCaptureKit
        currentSession = meta
        do {
            try await store.updateSessionMetadata(meta)
        } catch {
            showToast("保存会话音频引擎失败：\(error.localizedDescription)", severity: .error)
        }
        let nextSeq = await nextSequenceForSession(meta)
        let resumeOffset = sessionTimelineOffset(for: meta)
        do {
            let captureNotice = try await startAudioCapture(for: meta, startingSequence: nextSeq, initialOffsetSec: resumeOffset)
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                recordingState = .stopping
                await stopSessionInternal(triggerRetentionScan: true)
                return
            }
            recordingState = .recording
            if let captureNotice {
                showToast(captureNotice, durationSeconds: 6.0)
            } else {
                showToast("已切换至 ScreenCaptureKit 系统音频采集", severity: .success)
            }
        } catch let switchError {
            if await attemptRollbackCapture(
                meta: meta,
                preferredEngine: previousEngine,
                preferredMode: previousSessionMode,
                preservingGlobalRecordingMode: previousGlobalMode
            ) {
                if pendingStopAfterTransition {
                    pendingStopAfterTransition = false
                    recordingState = .stopping
                    await stopSessionInternal(triggerRetentionScan: true)
                    return
                }
                recordingState = .recording
                warningBanner = .captureError(
                    engine: .screenCaptureKit,
                    message: "切换 ScreenCaptureKit 失败，已自动回退继续录制：\(switchError.localizedDescription)"
                )
                showToast("切换 SCK 失败，已自动回退继续录制", severity: .warning)
            } else {
                await transitionToPausedAfterSwitchFailure(
                    restoringEngine: previousEngine,
                    restoringSessionMode: previousSessionMode,
                    restoringGlobalMode: previousGlobalMode,
                    syncGlobalModeToDraft: false,
                    meta: meta
                )
                if pendingStopAfterTransition {
                    pendingStopAfterTransition = false
                    await stopSession()
                    return
                }
                warningBanner = .captureError(
                    engine: .screenCaptureKit,
                    message: "切换失败且回退失败，已安全暂停录制：\(switchError.localizedDescription)"
                )
                showToast("切换失败，已自动暂停录制", severity: .error)
            }
        }
    }

    public func toggleRecordingMode() async {
        guard !isTransitioningSession else { return }
        let stateBeforeSwitch = recordingState
        let previousEngine = (stateBeforeSwitch == .idle) ? config.captureEngine : (currentSession?.captureEngine ?? config.captureEngine)
        let previousGlobalMode = config.recordingMode
        let previousSessionMode = activeRecordingMode
        let targetMode: RecordingMode = (previousSessionMode == .dual) ? .micOnly : .dual

        if stateBeforeSwitch == .idle {
            config.recordingMode = targetMode
            settingsDraft.syncLiveConfigField(\.recordingMode, newValue: targetMode)
            pendingStopAfterTransition = false
            do {
                _ = try await store.updateConfig { $0.recordingMode = targetMode }
                showToast("录音模式：\(config.recordingMode.displayName)", severity: .info)
            } catch {
                showToast("保存录音模式失败：\(error.localizedDescription)", severity: .error)
            }
            return
        }

        recordingState = .switching

        config.recordingMode = targetMode
        settingsDraft.syncLiveConfigField(\.recordingMode, newValue: targetMode)
        do {
            _ = try await store.updateConfig { $0.recordingMode = targetMode }
        } catch {
            showToast("保存录音模式失败：\(error.localizedDescription)", severity: .error)
        }

        if stateBeforeSwitch == .paused, var pausedMeta = currentSession {
            pausedMeta.audioMode = targetMode
            currentSession = pausedMeta
            do {
                try await store.updateSessionMetadata(pausedMeta)
            } catch {
                showToast("保存会话录音模式失败：\(error.localizedDescription)", severity: .error)
            }
            recordingState = .paused
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                await stopSession()
                return
            }
            showToast("录音模式已切换为\(targetMode.displayName)（恢复录制后生效）", severity: .info)
            return
        }

        guard stateBeforeSwitch == .recording, var meta = currentSession else {
            recordingState = stateBeforeSwitch
            showToast("录音模式：\(config.recordingMode.displayName)", severity: .info)
            return
        }

        await audioPipeline.stop()
        await stopTingwuStreaming(drainTimeoutSeconds: 3.0)
        await stopASRHubLivePreview()
        meta.audioMode = targetMode
        currentSession = meta
        do {
            try await store.updateSessionMetadata(meta)
        } catch {
            showToast("保存会话录音模式失败：\(error.localizedDescription)", severity: .error)
        }
        let nextSeq = await nextSequenceForSession(meta)
        let resumeOffset = sessionTimelineOffset(for: meta)
        await syncTranscriptionQueueDiarizationState()
        do {
            let captureNotice = try await startAudioCapture(for: meta, startingSequence: nextSeq, initialOffsetSec: resumeOffset)
            if pendingStopAfterTransition {
                pendingStopAfterTransition = false
                recordingState = .stopping
                await stopSessionInternal(triggerRetentionScan: true)
                return
            }
            recordingState = .recording
            if let captureNotice {
                showToast(captureNotice, durationSeconds: 6.0)
            } else {
                showToast("已切换为\(targetMode.displayName)模式", severity: .success)
            }
        } catch let switchError {
            if await attemptRollbackCapture(
                meta: meta,
                preferredEngine: previousEngine,
                preferredMode: previousSessionMode
            ) {
                if pendingStopAfterTransition {
                    pendingStopAfterTransition = false
                    recordingState = .stopping
                    await stopSessionInternal(triggerRetentionScan: true)
                    return
                }
                recordingState = .recording
                warningBanner = .captureError(
                    engine: config.captureEngine,
                    message: "切换\(targetMode.displayName)模式失败，已回退继续录制：\(switchError.localizedDescription)"
                )
                showToast("模式切换失败，已回退继续录制", severity: .warning)
            } else {
                await transitionToPausedAfterSwitchFailure(
                    restoringEngine: previousEngine,
                    restoringSessionMode: previousSessionMode,
                    restoringGlobalMode: previousGlobalMode,
                    syncGlobalModeToDraft: true,
                    meta: meta
                )
                if pendingStopAfterTransition {
                    pendingStopAfterTransition = false
                    await stopSession()
                    return
                }
                warningBanner = .captureError(
                    engine: previousEngine,
                    message: "模式切换与回退均失败，已安全暂停录制：\(switchError.localizedDescription)"
                )
                showToast("模式切换失败，已自动暂停录制", severity: .error)
            }
        }
    }

    func attemptRollbackCapture(
        meta: SessionMetadata,
        preferredEngine: CaptureEngineKind,
        preferredMode: RecordingMode,
        preservingGlobalRecordingMode: RecordingMode? = nil
    ) async -> Bool {
        var candidates: [(CaptureEngineKind, RecordingMode)] = [(preferredEngine, preferredMode)]
        if preferredMode == .dual {
            candidates.append((preferredEngine, .micOnly))
        }

        for (candidateEngine, candidateMode) in candidates {
            var candidateMeta = meta
            candidateMeta.captureEngine = candidateEngine
            candidateMeta.audioMode = candidateMode
            let freshSeq = await nextSequenceForSession(candidateMeta)
            let freshOffset = sessionTimelineOffset(for: candidateMeta)
            do {
                try await startAudioCapture(
                    for: candidateMeta,
                    startingSequence: freshSeq,
                    initialOffsetSec: freshOffset
                )
                config.captureEngine = candidateEngine
                settingsDraft.syncLiveConfigField(\.captureEngine, newValue: candidateEngine)
                if let preservedGlobalMode = preservingGlobalRecordingMode {
                    config.recordingMode = preservedGlobalMode
                } else {
                    config.recordingMode = candidateMode
                    settingsDraft.syncLiveConfigField(\.recordingMode, newValue: candidateMode)
                }
                try? await store.saveConfig(config)
                currentSession = candidateMeta
                try? await store.updateSessionMetadata(candidateMeta)
                return true
            } catch {
                await audioPipeline.stop()
                await stopTingwuStreaming(drainTimeoutSeconds: 0.5)
                await stopASRHubLivePreview()
            }
        }
        return false
    }

    func nextSequenceForSession(_ meta: SessionMetadata) async -> Int {
        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        let pipelineNext = await audioPipeline.nextAvailableSequence(for: chunksDir)
        let uiMax = (currentSession?.sessionId == meta.sessionId) ? (segments.map(\.sequence).max() ?? 0) : 0
        let persistedMax = (try? await store.loadSession(sessionId: meta.sessionId).segments.map(\.sequence).max()) ?? 0
        return max(1, pipelineNext, uiMax + 1, persistedMax + 1)
    }

    func sessionTimelineOffset(for meta: SessionMetadata, now: Date = Date()) -> Double {
        let wallClockOffset: Double
        if isRecording || isPaused || meta.endedAt == nil {
            wallClockOffset = max(0.0, now.timeIntervalSince(meta.startedAt))
        } else if let endedAt = meta.endedAt {
            wallClockOffset = max(0.0, endedAt.timeIntervalSince(meta.startedAt))
        } else {
            wallClockOffset = 0.0
        }
        let maxRecordedEnd = (currentSession?.sessionId == meta.sessionId)
            ? (segments.map(\.endOffsetSec).max() ?? 0.0)
            : 0.0
        return max(wallClockOffset, maxRecordedEnd)
    }

    func transitionToPausedAfterSwitchFailure(
        restoringEngine: CaptureEngineKind,
        restoringSessionMode: RecordingMode,
        restoringGlobalMode: RecordingMode,
        syncGlobalModeToDraft: Bool,
        meta: SessionMetadata
    ) async {
        await audioPipeline.stop()
        await stopTingwuStreaming(drainTimeoutSeconds: 1.0)
        await stopASRHubLivePreview()
        stopElapsedTimer()
        if let segStart = currentSegmentStartDate {
            accumulatedActiveSeconds += Date().timeIntervalSince(segStart)
            currentSegmentStartDate = nil
        }
        elapsedSeconds = accumulatedActiveSeconds
        remoteLevel = 0
        meLevel = 0

        config.captureEngine = restoringEngine
        settingsDraft.syncLiveConfigField(\.captureEngine, newValue: restoringEngine)
        config.recordingMode = restoringGlobalMode
        if syncGlobalModeToDraft {
            settingsDraft.syncLiveConfigField(\.recordingMode, newValue: restoringGlobalMode)
        }
        try? await store.saveConfig(config)

        var pausedMeta = meta
        pausedMeta.captureEngine = restoringEngine
        pausedMeta.audioMode = restoringSessionMode
        pausedMeta.status = .paused
        currentSession = pausedMeta
        recordingState = .paused
        try? await store.updateSessionMetadata(pausedMeta)
    }

    public func updateScenario(_ scenario: ScenarioProfile) async {
        if let meta = currentSession {
            guard meta.scenario != scenario else { return }
            var updatedMeta = meta
            updatedMeta.scenario = scenario
            currentSession = updatedMeta
            if let persisted = try? await store.mutateSessionMetadata(sessionId: meta.sessionId, { stored in
                stored.scenario = scenario
            }) {
                if currentSession?.sessionId == meta.sessionId {
                    currentSession = persisted
                }
            }
            await refreshSessionHistory()
        } else {
            hasExplicitDraftScenarioSelection = true
            guard draftScenario != scenario else { return }
            draftScenario = scenario
        }
        isSlowLaneEnabled = config.proactiveRadarEnabled && scenario.defaultSlowLaneEnabled
        await syncSidebarEngineState()
    }

    public func snoozeSilenceNudge() {
        silenceNudgeActive = false
        Task { await audioPipeline.snoozeSilenceNudge() }
        showToast("已继续录制，稍后重新监测静音")
    }

    public func dismissWarningBanner() {
        warningBanner = nil
    }

    @discardableResult
    func startAudioCapture(
        for meta: SessionMetadata,
        startingSequence: Int,
        initialOffsetSec: Double
    ) async throws -> String? {
        await stopTingwuStreaming(drainTimeoutSeconds: 1.0)
        await stopASRHubLivePreview()

        let chunksDir = await store.chunksDirectory(for: meta.sessionId)
        let pipelineConfig = AudioPipelineConfiguration(
            recordingMode: meta.audioMode,
            captureEngine: meta.captureEngine,
            audioFormat: config.audioFormat,
            silenceNudgeSeconds: config.silenceNudgeSeconds,
            preferredMicrophoneUID: config.preferredMicrophoneUID
        )
        let sessionId = meta.sessionId
        let provider = config.asrProvider
        var fallbackToast: String? = nil

        let activeASRBackend = effectiveASRStreamingBackend
        if activeASRBackend != .asrHub {
            if aiEgressDisabled {
                tingwuStatusNotice = "本场已关闭 AI 外发，录音转写已自动切回自控 asr-hub"
                fallbackToast = tingwuStatusNotice
            } else {
                activeTingwuGeneration &+= 1
                let generation = activeTingwuGeneration
                let autoCleanupCloudRecords = config.tingwuAutoCleanupCloudRecords
                let tingwu = TingwuStreamingSession(
                    store: store,
                    ticketProvider: makeQianwenTicketProvider(skipChatBind: autoCleanupCloudRecords),
                    droppedDurationProvider: { [weak pipeline = audioPipeline] track in
                        guard let pipeline else { return 0 }
                        return await pipeline.droppedAudioStats().droppedDurationByTrack[track] ?? 0
                    }
                )
                await tingwu.updateDomainGlossary(config.domainGlossary)
                do {
                    try await tingwu.start(
                        sessionId: sessionId,
                        recordingMode: meta.audioMode,
                        title: meta.title,
                        backendKind: activeASRBackend,
                        officialJoinURL: committedTingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        initialOffsetSec: initialOffsetSec,
                        startingSequence: startingSequence,
                        echoGuardMode: config.echoGuardMode,
                        rolloverSeconds: config.tingwuAutoRolloverSeconds,
                        autoCleanupCloudRecords: autoCleanupCloudRecords,
                        onDraftUpdate: { [weak self] caption in
                            await MainActor.run { [weak self] in
                                guard let self,
                                      self.isTingwuStreamingActive,
                                      self.activeTingwuGeneration == generation,
                                      self.currentSession?.sessionId == sessionId else {
                                    return
                                }
                                if caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    self.liveDraftCaptions.removeValue(forKey: caption.track)
                                } else {
                                    self.liveDraftCaptions[caption.track] = caption
                                }
                            }
                        },
                        onFinalSegment: { [weak self] targetSessionId, segment in
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                if self.currentSession?.sessionId == targetSessionId {
                                    self.liveDraftCaptions.removeValue(forKey: segment.speaker)
                                    let prev = self.lastTingwuFinalEndOffsetByTrack[segment.speaker] ?? 0.0
                                    self.lastTingwuFinalEndOffsetByTrack[segment.speaker] = max(prev, segment.endOffsetSec)
                                }
                                self.upsertSegment(segment, sessionId: targetSessionId)
                            }
                        },
                        onStreamError: { [weak self] track, error in
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                Task { @MainActor [weak self] in
                                    await self?.handleTingwuStreamError(
                                        sessionId: sessionId,
                                        track: track,
                                        error: error,
                                        generation: generation
                                    )
                                }
                            }
                        },
                        onTicketLifecycleWarning: { [weak self] warning in
                            await MainActor.run { [weak self] in
                                self?.showToast(warning, severity: .warning, durationSeconds: 5.0)
                            }
                        }
                    )

                    if aiEgressDisabled || activeTingwuGeneration != generation {
                        await tingwu.stop(drainTimeoutSeconds: 0.2)
                        activeTingwuSession = nil
                        isTingwuStreamingActive = false
                        activeTingwuForwarderLock.withLock { $0 = nil }
                        liveDraftCaptions = [:]
                        if aiEgressDisabled {
                            tingwuStatusNotice = "本场已关闭 AI 外发，录音转写已自动切回自控 asr-hub"
                            fallbackToast = tingwuStatusNotice
                        }
                    } else {
                        activeTingwuSession = tingwu
                        isTingwuStreamingActive = true
                        activeTingwuForwarderLock.withLock { $0 = tingwu }
                        tingwuStatusNotice = (activeASRBackend == .tingwuQianwen)
                            ? "千问听悟云流式已连接（600ms + 多人声纹）"
                            : "官方通义听悟云流式已连接（600ms）"
                    }
                } catch {
                    await tingwu.stop(drainTimeoutSeconds: 0.2)
                    activeTingwuSession = nil
                    isTingwuStreamingActive = false
                    activeTingwuForwarderLock.withLock { $0 = nil }
                    liveDraftCaptions = [:]
                    let reason = Self.conciseTingwuFallbackReason(error)
                    tingwuStatusNotice = "听悟不可用，已自动回落 asr-hub（\(reason)）"
                    fallbackToast = "云上听悟启动失败（\(reason)），已自动无缝回落 asr-hub"
                }
            }
        } else {
            tingwuStatusNotice = nil
        }

        let forwarderLock = activeTingwuForwarderLock
        let previewLock = activeASRHubPreviewLock
        do {
            try await audioPipeline.start(
                chunksDirectory: chunksDir,
                startingSequence: startingSequence,
                initialOffsetSec: initialOffsetSec,
                config: pipelineConfig,
                onChunk: { [weak self] payload in
                    guard let self else { return }
                    await self.handleEncodedChunk(payload, sessionId: sessionId, provider: provider)
                },
                onMeter: { [weak self] reading in
                    guard let self else { return }
                    await MainActor.run {
                        self.remoteLevel = reading.remoteLevel
                        self.meLevel = reading.meLevel
                    }
                },
                onWarning: { [weak self] warning in
                    guard let self else { return }
                    await MainActor.run {
                        self.handleAudioWarning(warning)
                    }
                },
                onLivePCM: { track, samples, offset in
                    if let tingwu = forwarderLock.withLock({ $0 }) {
                        await tingwu.ingestPCM(track: track, samples: samples, batchEndOffsetSec: offset)
                    } else if let preview = previewLock.withLock({ $0 }) {
                        await preview.ingestPCM(track: track, samples: samples, batchEndOffsetSec: offset)
                    }
                }
            )
        } catch {
            await stopTingwuStreaming(drainTimeoutSeconds: 0.5)
            await stopASRHubLivePreview()
            throw error
        }

        if !isTingwuStreamingActive && activeTingwuForwarderLock.withLock({ $0 == nil }) {
            startASRHubLivePreviewProbe(for: sessionId)
        }

        return fallbackToast
    }

    func handleEncodedChunk(_ payload: AudioChunkPayload, sessionId: String, provider: String) async {
        // Always persist exact chunk track & timeline offsets into `chunks_manifest.jsonl`
        // so post-meeting offline refinement preserves session timeline even during cloud streaming.
        try? await store.appendAudioChunkManifest(
            AudioChunkManifestEntry(payload: payload),
            sessionId: sessionId
        )
        if currentSession?.sessionId == sessionId {
            currentSessionHasLocalAudioChunks = true
        }
        if isTingwuStreamingActive || activeTingwuForwarderLock.withLock({ $0 != nil }) {
            return
        }
        guard let queue = transcriptionQueue else { return }
        try? await queue.enqueue(chunk: payload, sessionId: sessionId, provider: provider)
    }

    func handleAudioWarning(_ warning: AudioCaptureWarning) {
        switch warning {
        case .silenceDetected:
            silenceNudgeActive = true
        case .captureRecovered:
            if case .systemAudioZeroSignal = warningBanner {
                warningBanner = nil
            } else if case .microphoneZeroSignal = warningBanner {
                warningBanner = nil
            }
            showToast(warning.message)
        case .routeChanged:
            activeOutputRoute = EchoGuard.detectDefaultOutputRoute()
            showToast(warning.message)
        case .microphoneZeroSignal(_, _, let suggestion):
            warningBanner = warning
            showToast(suggestion)
        case .microphoneDeviceChanged(let deviceName):
            refreshAvailableMicrophones()
            showToast("麦克风已切换为：\(deviceName)")
        case .systemAudioZeroSignal, .captureError, .asrServiceUnavailable:
            warningBanner = warning
        case .audioFramesDropped(_, _, _):
            warningBanner = warning
            showToast(warning.message)
        }
    }

    func startElapsedTimer() {
        stopElapsedTimer()
        currentSegmentStartDate = Date()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording, let start = self.currentSegmentStartDate else { return }
                self.elapsedSeconds = self.accumulatedActiveSeconds + Date().timeIntervalSince(start)
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - Microphone Selection & Live Mic Tester (v1.4.1)

    private struct MicTestThrottleState: Sendable {
        var lastEmitTime: CFAbsoluteTime = 0
        var pendingPeakLevel: Float = 0
        var hasConfirmedSignal: Bool = false
    }

    public func refreshAvailableMicrophones() {
        availableMicrophones = MicrophoneCapture.availableInputDevices()
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        micAuthorizationStatus = status
        switch status {
        case .authorized:
            micPermissionStatusText = "已授权"
        case .notDetermined:
            micPermissionStatusText = "未询问"
        case .denied:
            micPermissionStatusText = "已拒绝"
        case .restricted:
            micPermissionStatusText = "受限"
        @unknown default:
            micPermissionStatusText = "未知"
        }
    }

    public func openMicrophonePrivacySystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        showToast("已打开系统「麦克风」隐私设置，勾选 Meeting Copilot 后返回即可")
    }

    @discardableResult
    public func requestMicrophonePermissionDirectly() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            refreshAvailableMicrophones()
            return true
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            let granted = await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { allowed in
                    cont.resume(returning: allowed)
                }
            }
            refreshAvailableMicrophones()
            if granted {
                showToast("✅ 麦克风权限已授权")
                return true
            } else {
                showToast("麦克风权限被拒绝，可在系统设置中开启")
                return false
            }
        case .denied, .restricted:
            openMicrophonePrivacySystemSettings()
            refreshAvailableMicrophones()
            return false
        @unknown default:
            refreshAvailableMicrophones()
            return false
        }
    }

    public func selectMicrophone(uid: String, commitImmediately: Bool = true) async {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        refreshAvailableMicrophones()

        if !commitImmediately {
            settingsDraft.draftConfig.preferredMicrophoneUID = trimmed
            if isTestingMicrophone {
                await stopMicrophoneTest()
                await startMicrophoneTest(preferredUIDOverride: trimmed)
            }
            return
        }

        let changed = (config.preferredMicrophoneUID != trimmed)
        config.preferredMicrophoneUID = trimmed
        settingsDraft.syncLiveConfigField(\.preferredMicrophoneUID, newValue: trimmed)
        try? await store.saveConfig(config)

        if isRecording {
            do {
                try await audioPipeline.switchMicrophone(preferredUID: trimmed)
                showToast("麦克风已切换为：\(activeMicrophoneDisplayName)")
            } catch {
                showToast("切换麦克风失败：\(error.localizedDescription)")
            }
            return
        }

        if isTestingMicrophone {
            await stopMicrophoneTest()
            await startMicrophoneTest(preferredUIDOverride: trimmed)
            return
        }

        if changed {
            showToast("已选择麦克风：\(activeMicrophoneDisplayName)")
        }
    }

    public func toggleMicrophoneTest(preferredUIDOverride: String? = nil) async {
        if isTestingMicrophone {
            await stopMicrophoneTest()
            return
        }
        await startMicrophoneTest(preferredUIDOverride: preferredUIDOverride)
    }

    public func stopMicrophoneTest() async {
        micTestGeneration &+= 1
        let capture = micTestCapture
        micTestCapture = nil
        isTestingMicrophone = false
        micTestLevel = 0
        if let capture {
            await capture.stop()
        }
        if micTestStatusText.hasPrefix("正在监听：") {
            micTestStatusText = ""
        }
    }

    func microphoneDisplayName(forPreferredUID uid: String) -> String {
        let preferred = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty,
           let match = availableMicrophones.first(where: { $0.uid == preferred }) {
            return match.name
        }
        if let def = availableMicrophones.first(where: { $0.isDefault }) {
            return "系统默认（\(def.name)）"
        }
        return "系统默认麦克风"
    }

    func startMicrophoneTest(preferredUIDOverride: String? = nil) async {
        if isRecording || isTransitioningSession {
            showToast("当前正在录制中，请直接观察绿色麦克风电平条")
            return
        }

        let targetUID = (preferredUIDOverride ?? config.preferredMicrophoneUID)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        micAuthorizationStatus = authStatus
        switch authStatus {
        case .notDetermined:
            let granted = await requestMicrophonePermissionDirectly()
            guard granted else {
                micTestStatusText = "⚠️ 未授予麦克风权限"
                return
            }
        case .denied, .restricted:
            openMicrophonePrivacySystemSettings()
            refreshAvailableMicrophones()
            micTestStatusText = "⚠️ 权限被拒，已为你打开系统「隐私与安全性 → 麦克风」"
            return
        case .authorized:
            break
        @unknown default:
            break
        }

        await stopMicrophoneTest()
        micTestGeneration &+= 1
        let generation = micTestGeneration
        let capture = MicrophoneCapture(watchdogThresholdSec: 5.0)
        let throttle = OSAllocatedUnfairLock(initialState: MicTestThrottleState())

        micTestCapture = capture
        isTestingMicrophone = true
        micTestLevel = 0
        micTestStatusText = "正在启动麦克风测试…"

        do {
            try await capture.start(
                preferredDeviceUID: targetUID,
                onSamples: { [weak self, weak capture] batch in
                    let rms = AudioResampler.computeRMS(batch.samples)
                    let level = min(1.0, max(0.0, rms * 8.0))
                    let now = CFAbsoluteTimeGetCurrent()
                    let emission: (level: Float, newlyConfirmed: Bool)? = throttle.withLock { state in
                        state.pendingPeakLevel = max(state.pendingPeakLevel, level)
                        guard now - state.lastEmitTime >= 0.05 else { return nil }
                        let outLevel = state.pendingPeakLevel
                        state.pendingPeakLevel = 0
                        state.lastEmitTime = now
                        let confirmedNow = !state.hasConfirmedSignal && outLevel > 0.04
                        if confirmedNow {
                            state.hasConfirmedSignal = true
                        }
                        return (outLevel, confirmedNow)
                    }
                    guard let emission else { return }
                    let deviceName = capture?.activeDeviceName ?? ""
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.micTestGeneration == generation,
                              self.isTestingMicrophone else {
                            return
                        }
                        self.micTestLevel = emission.level
                        if emission.newlyConfirmed {
                            let label = deviceName.isEmpty
                                ? self.microphoneDisplayName(forPreferredUID: targetUID)
                                : deviceName
                            self.micTestStatusText = "✅ 收到清晰麦克风信号（\(label)）"
                        }
                    }
                },
                onWarning: { [weak self] warning in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.micTestGeneration == generation,
                              self.isTestingMicrophone else {
                            return
                        }
                        switch warning {
                        case .microphoneZeroSignal:
                            self.micTestStatusText = "⚠️ 5 秒未收到声音信号，请换麦或检查权限/签名"
                        case .microphoneDeviceChanged(let deviceName):
                            self.refreshAvailableMicrophones()
                            if !self.micTestStatusText.hasPrefix("✅") {
                                self.micTestStatusText = "正在监听：\(deviceName) · 请说话测试"
                            }
                        case .captureError(_, let message):
                            self.micTestStatusText = "⚠️ 测麦异常：\(message)"
                        default:
                            break
                        }
                    }
                }
            )

            refreshAvailableMicrophones()
            guard micTestGeneration == generation else {
                await capture.stop()
                return
            }
            let activeName = capture.activeDeviceName.isEmpty
                ? microphoneDisplayName(forPreferredUID: targetUID)
                : capture.activeDeviceName
            if !micTestStatusText.hasPrefix("✅") && !micTestStatusText.hasPrefix("⚠️") {
                micTestStatusText = "正在监听：\(activeName) · 请说话测试"
            }
        } catch {
            refreshAvailableMicrophones()
            if micTestGeneration == generation {
                micTestCapture = nil
                isTestingMicrophone = false
                micTestLevel = 0
                micTestStatusText = "⚠️ \(error.localizedDescription)"
                showToast("测试麦克风失败：\(error.localizedDescription)")
            }
            await capture.stop()
        }
    }

}
