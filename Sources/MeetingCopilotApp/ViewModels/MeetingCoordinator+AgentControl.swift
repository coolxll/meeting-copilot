import Foundation
import MeetingCopilotCore

final class CoordinatorSessionControlBridge: LocalSessionControlHandling, @unchecked Sendable {
    private weak var coordinator: MeetingCoordinator?

    init(coordinator: MeetingCoordinator) {
        self.coordinator = coordinator
    }

    func startMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse {
        guard let coordinator else {
            throw LocalSessionControlError.operationFailed("Meeting Copilot 主应用不可用")
        }
        return try await coordinator.handleAgentStartMeeting(request)
    }

    func stopMeeting(clientName: String?) async throws -> StopMeetingResponse {
        guard let coordinator else {
            throw LocalSessionControlError.operationFailed("Meeting Copilot 主应用不可用")
        }
        return try await coordinator.handleAgentStopMeeting(clientName: clientName)
    }

    func pushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse {
        guard let coordinator else {
            throw LocalSessionControlError.operationFailed("Meeting Copilot 主应用不可用")
        }
        return try await coordinator.handleAgentPushCard(request, clientName: clientName)
    }

    func relabelSpeakers(_ request: RelabelSpeakersRequest, clientName: String?) async throws -> SpeakerRelabelResult {
        guard let coordinator else {
            throw LocalSessionControlError.operationFailed("Meeting Copilot 主应用不可用")
        }
        return try await coordinator.handleAgentRelabelSpeakers(request, clientName: clientName)
    }
}

extension MeetingCoordinator {
    func makeSessionControlBridge() -> CoordinatorSessionControlBridge {
        CoordinatorSessionControlBridge(coordinator: self)
    }

    func configureMCPSessionControlBridge() async {
        let bridge = makeSessionControlBridge()
        await mcpHandler.configureSessionControl(
            handler: bridge,
            enabledProvider: { [weak self] in
                await MainActor.run {
                    self?.config.agentControlEnabled ?? false
                }
            }
        )
    }

    func handleAgentStartMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse {
        guard config.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }

        let sanitized = LocalSessionControlSanitizer.sanitize(request)

        if recordingState == .recording, let existing = currentSession {
            let mdPath = await store.sessionDirectory(for: existing.sessionId)
                .appendingPathComponent("transcript.md").path
            return StartMeetingResponse(
                ok: true,
                sessionId: existing.sessionId,
                title: existing.title,
                status: existing.status.rawValue,
                recordingMode: existing.audioMode.rawValue,
                scenario: existing.scenario.rawValue,
                sidebarPaused: existing.sidebarPaused,
                aiEgressDisabled: existing.aiEgressDisabled,
                transcriptMarkdownPath: mdPath,
                boundDirs: existing.boundDirs,
                alreadyRecording: true,
                launchedApp: nil
            )
        }

        if isTransitioningSession {
            throw LocalSessionControlError.conflict("当前正在切换录制状态，请稍后重试")
        }

        await startNewSession(
            titleOverride: sanitized.title,
            modeOverride: sanitized.mode,
            scenarioOverride: sanitized.scenario,
            aiEgressDisabledOverride: sanitized.aiEgressDisabled,
            boundDirsOverride: sanitized.boundDirs,
            steeringAnchorsOverride: sanitized.steeringAnchors,
            sidebarPausedOverride: sanitized.pauseBuiltinSidebar,
            keepWindowBackgrounded: sanitized.background ?? false,
            triggeredByClient: sanitized.clientName ?? "Agent"
        )

        guard recordingState == .recording, let meta = currentSession else {
            let failureReason = warningBanner?.message ?? "启动录制失败，请检查麦克风或系统音频采集权限"
            throw LocalSessionControlError.operationFailed(failureReason)
        }

        let mdPath = await store.sessionDirectory(for: meta.sessionId)
            .appendingPathComponent("transcript.md").path
        return StartMeetingResponse(
            ok: true,
            sessionId: meta.sessionId,
            title: meta.title,
            status: meta.status.rawValue,
            recordingMode: meta.audioMode.rawValue,
            scenario: meta.scenario.rawValue,
            sidebarPaused: meta.sidebarPaused,
            aiEgressDisabled: meta.aiEgressDisabled,
            transcriptMarkdownPath: mdPath,
            boundDirs: meta.boundDirs,
            alreadyRecording: false,
            launchedApp: nil
        )
    }

    func handleAgentStopMeeting(clientName: String?) async throws -> StopMeetingResponse {
        guard config.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }

        let priorSession = currentSession

        if recordingState == .idle, (priorSession == nil || priorSession?.status == .ended) {
            let mdPath: String?
            if let sid = priorSession?.sessionId {
                mdPath = await store.sessionDirectory(for: sid).appendingPathComponent("transcript.md").path
            } else {
                mdPath = nil
            }
            return StopMeetingResponse(
                ok: true,
                sessionId: priorSession?.sessionId,
                status: priorSession?.status.rawValue ?? "idle",
                transcriptMarkdownPath: mdPath
            )
        }

        if isTransitioningSession {
            throw LocalSessionControlError.conflict("当前正在切换录制状态，请稍后重试")
        }

        await stopSession()

        let finalSession = currentSession ?? priorSession
        let mdPath: String?
        if let sid = finalSession?.sessionId {
            mdPath = await store.sessionDirectory(for: sid).appendingPathComponent("transcript.md").path
        } else {
            mdPath = nil
        }
        if let cleanClient = LocalSessionControlSanitizer.sanitizeSingleLine(
            clientName,
            maxLength: LocalSessionControlSanitizer.maxClientNameChars
        ) {
            showToast("由 \(cleanClient) 停止录制")
        }

        return StopMeetingResponse(
            ok: true,
            sessionId: finalSession?.sessionId,
            status: finalSession?.status.rawValue ?? SessionStatus.ended.rawValue,
            transcriptMarkdownPath: mdPath
        )
    }

    func handleAgentPushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse {
        guard config.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }
        let sanitized = try LocalSessionControlSanitizer.sanitize(request, fallbackSource: clientName)
        guard let session = currentSession else {
            throw LocalSessionControlError.noActiveSession("当前没有活动会议，无法推送卡片")
        }

        let latestSeq = segments.map(\.sequence).max() ?? 0
        let latestOffset = segments.last?.endOffsetSec ?? elapsedSeconds
        let anchor = InsightCard.Anchor(
            sequenceStart: latestSeq,
            sequenceEnd: latestSeq,
            startOffsetSec: max(0, latestOffset)
        )
        let resolvedSource = sanitized.source ?? "agent"
        let card = InsightCard(
            kind: sanitized.kind,
            title: sanitized.title,
            body: sanitized.body,
            anchor: anchor,
            source: resolvedSource,
            externalUrl: sanitized.externalUrl,
            priority: sanitized.priority
        )

        try await cardStore.appendCard(card, sessionId: session.sessionId)
        if currentSession?.sessionId == session.sessionId {
            if !insightCards.contains(where: { $0.id == card.id }) {
                insightCards.append(card)
            }
            if !isExpanded && card.kind == .caution {
                unreadCautionCardsCount += 1
            }
            if sanitized.flashNotch == true || card.priority == .p0 {
                let summary = Self.compactTickerLine(card.title, maxChars: 24)
                if card.priority == .p0 {
                    flashNotchTacticalTicker("🔴 P0：\(summary)")
                } else if card.kind == .caution {
                    flashNotchTacticalTicker("⚠️ \(summary)")
                } else {
                    flashNotchTacticalTicker("💡 \(summary)")
                }
            }
        }

        return PushCardResponse(
            ok: true,
            cardId: card.id,
            sessionId: session.sessionId
        )
    }

    func handleAgentRelabelSpeakers(
        _ request: RelabelSpeakersRequest,
        clientName: String?
    ) async throws -> SpeakerRelabelResult {
        guard config.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }
        guard !request.operations.isEmpty else {
            throw LocalSessionControlError.invalidInput("批量重标操作列表不能为空")
        }

        let dryRun = request.dryRun ?? false
        let allowEgressDisabled = request.allowEgressDisabled ?? false

        let resolvedSession: LoadedSession?
        if let sid = request.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            resolvedSession = try await store.loadSession(sessionId: sid)
        } else {
            resolvedSession = try await store.loadLatestSession()
        }
        guard let targetSession = resolvedSession else {
            throw LocalSessionControlError.noActiveSession("未找到可重标发言人的会话")
        }
        let targetId = targetSession.metadata.sessionId

        if targetSession.metadata.aiEgressDisabled && !allowEgressDisabled {
            throw LocalSessionControlError.unauthorized(
                "会话「\(targetId)」已关闭 AI 外发（ai_egress_disabled=true），拒绝外部批量重标。"
            )
        }

        let isActiveTarget = (targetSession.metadata.status == .recording || targetSession.metadata.status == .paused)
            || (currentSession?.sessionId == targetId && isSessionActive)
        if !dryRun && isActiveTarget {
            throw LocalSessionControlError.invalidInput(
                "会话「\(targetId)」正在录音或已暂停，禁止执行离线批量重标（请先结束会议，或使用 --dry-run 预览）。"
            )
        }

        let result: SpeakerRelabelResult
        do {
            result = try await store.relabelSpeakers(
                sessionId: targetId,
                operations: request.operations,
                dryRun: dryRun
            )
        } catch {
            throw LocalSessionControlError.operationFailed(error.localizedDescription)
        }

        if !dryRun && currentSession?.sessionId == targetId {
            if let refreshed = try? await store.loadSession(sessionId: targetId),
               currentSession?.sessionId == targetId {
                currentSession = refreshed.metadata
                replaceTranscriptState(segments: refreshed.segments, bookmarks: refreshed.bookmarks)
            }
            if result.changedSegmentCount > 0 {
                showToast("已通过本机 CLI 批量重标 \(result.changedSegmentCount) 段发言人", severity: .success)
            }
        }

        return result
    }
}
