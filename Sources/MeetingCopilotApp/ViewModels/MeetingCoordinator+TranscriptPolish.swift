import Foundation
import MeetingCopilotCore

extension MeetingCoordinator {
    // MARK: - Derived Transcript Polish State

    public var polishedSegmentsCount: Int {
        visibleSegments.reduce(0) { $0 + ($1.isPolished ? 1 : 0) }
    }

    public var unpolishedSegmentsCount: Int {
        visibleSegments.reduce(0) { $0 + ($1.isPolished ? 0 : 1) }
    }

    public var canPolishTranscript: Bool {
        isOpenAIAPIConfigured && openAIBackend != nil && !aiEgressDisabled && !visibleSegments.isEmpty
    }

    // MARK: - User Actions

    public func toggleShowRawTranscript() {
        showRawTranscript.toggle()
    }

    public func toggleAutoPolishTranscript() {
        let newValue = !config.autoPolishTranscriptEnabled
        config.autoPolishTranscriptEnabled = newValue
        settingsDraft.draftConfig.autoPolishTranscriptEnabled = newValue
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.store.updateConfig { $0.autoPolishTranscriptEnabled = newValue }
        }
        if !newValue {
            livePolishDebounceTask?.cancel()
            livePolishDebounceTask = nil
            livePolishQueueFirstSeenAt = nil
        } else if isSessionActive, let sessionId = currentSession?.sessionId {
            evaluateLiveTranscriptPolishQueue(sessionId: sessionId)
        }
        showToast(
            newValue ? "已开启会中及精转后自动润色逐字稿" : "已关闭自动润色（仍可随时手动润色）",
            severity: .info
        )
    }

    public func polishCurrentSessionTranscript(forceRepolish: Bool = false) {
        guard let meta = currentSession else {
            showToast("请先开始录制或打开一场会议", severity: .info)
            return
        }
        guard !aiEgressDisabled else {
            showToast("本场已关闭 AI 外发，无法进行 LLM 逐字稿润色", severity: .warning)
            return
        }
        guard isOpenAIAPIConfigured, openAIBackend != nil else {
            showToast("请先在设置中配置 OpenAI 兼容 API（Base URL / Model / Key）", severity: .warning)
            return
        }
        guard !visibleSegments.isEmpty else {
            showToast("当前暂无可润色的逐字稿内容", severity: .info)
            return
        }
        if isPolishingTranscript {
            showToast("逐字稿润色正在进行中（\(polishProgressCompleted)/\(polishProgressTotal)）", severity: .info)
            return
        }

        startTranscriptPolish(
            sessionId: meta.sessionId,
            forceRepolish: forceRepolish,
            isAutomatic: false
        )
    }

    public func stopTranscriptPolish() {
        guard isPolishingTranscript else { return }
        cancelTranscriptPolishTasks()
        showToast("已停止逐字稿润色（已完成片段已保存）", severity: .info)
    }

    public func clearCurrentSessionPolish() {
        guard let meta = currentSession else { return }
        let targetSessionId = meta.sessionId
        cancelTranscriptPolishTasks()
        if livePolishSessionId == targetSessionId {
            livePolishAttemptedChunkIds.removeAll()
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let updatedSegments = try await self.store.clearPolishedSegments(sessionId: targetSessionId)
                guard self.currentSession?.sessionId == targetSessionId else { return }
                self.replaceTranscriptState(segments: updatedSegments, bookmarks: self.bookmarks)
                self.showRawTranscript = false
                self.showToast("已清除润色，还原为 ASR 原文", severity: .success)
            } catch {
                self.showToast("清除润色失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    // MARK: - Live Rolling-Window Scheduling & Lifecycle Hooks

    func cancelTranscriptPolishTasks() {
        activeTranscriptPolishGeneration &+= 1
        activeTranscriptPolishTask?.cancel()
        activeTranscriptPolishTask = nil
        livePolishDebounceTask?.cancel()
        livePolishDebounceTask = nil
        livePolishQueueFirstSeenAt = nil
        isPolishingTranscript = false
        polishProgressCompleted = 0
        polishProgressTotal = 0
    }

    func scheduleLiveTranscriptPolishIfNeeded(for segment: TranscriptSegment, sessionId: String) {
        guard segment.isVisibleInTranscript,
              !segment.isPolished,
              isSessionActive,
              config.autoPolishTranscriptEnabled,
              isOpenAIAPIConfigured,
              openAIBackend != nil,
              !aiEgressDisabled,
              currentSession?.sessionId == sessionId else {
            return
        }
        evaluateLiveTranscriptPolishQueue(sessionId: sessionId)
    }

    func flushLiveTranscriptPolishOnStop(sessionId: String) {
        guard config.autoPolishTranscriptEnabled,
              isOpenAIAPIConfigured,
              openAIBackend != nil,
              !aiEgressDisabled,
              currentSession?.sessionId == sessionId else {
            return
        }
        let remaining = visibleSegments.filter { !$0.isPolished && !livePolishAttemptedChunkIds.contains($0.chunkId) }
        guard !remaining.isEmpty else { return }
        startTranscriptPolish(
            sessionId: sessionId,
            forceRepolish: false,
            isAutomatic: true
        )
    }

    func triggerAutoPolishAfterOfflineRefinement(sessionId: String) {
        guard config.autoPolishTranscriptEnabled,
              isOpenAIAPIConfigured,
              openAIBackend != nil,
              !aiEgressDisabled,
              currentSession?.sessionId == sessionId else {
            return
        }
        livePolishSessionId = sessionId
        livePolishAttemptedChunkIds.removeAll()
        let unpolished = visibleSegments.filter { !$0.isPolished }
        guard !unpolished.isEmpty else { return }
        startTranscriptPolish(
            sessionId: sessionId,
            forceRepolish: false,
            isAutomatic: true
        )
    }

    // MARK: - Internal Engine

    private func evaluateLiveTranscriptPolishQueue(sessionId: String) {
        guard isSessionActive,
              config.autoPolishTranscriptEnabled,
              isOpenAIAPIConfigured,
              openAIBackend != nil,
              !aiEgressDisabled,
              currentSession?.sessionId == sessionId else {
            return
        }

        if livePolishSessionId != sessionId {
            livePolishSessionId = sessionId
            livePolishAttemptedChunkIds.removeAll()
            livePolishQueueFirstSeenAt = nil
        }

        let unpolished = visibleSegments.filter {
            !$0.isPolished && !livePolishAttemptedChunkIds.contains($0.chunkId)
        }
        guard !unpolished.isEmpty else {
            livePolishQueueFirstSeenAt = nil
            livePolishDebounceTask?.cancel()
            livePolishDebounceTask = nil
            return
        }

        let now = Date()
        if livePolishQueueFirstSeenAt == nil {
            livePolishQueueFirstSeenAt = now
        }
        let firstSeen = livePolishQueueFirstSeenAt ?? now

        // Serialize: if a polish run is already active, let its completion handler re-evaluate the queue.
        guard !isPolishingTranscript else { return }

        let elapsed = now.timeIntervalSince(firstSeen)
        if unpolished.count >= 5 || elapsed >= 20.0 {
            startTranscriptPolish(
                sessionId: sessionId,
                forceRepolish: false,
                isAutomatic: true
            )
            return
        }

        if livePolishDebounceTask == nil {
            let remainingDelay = max(0.5, 20.0 - elapsed)
            livePolishDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remainingDelay * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.livePolishDebounceTask = nil
                self.evaluateLiveTranscriptPolishQueue(sessionId: sessionId)
            }
        }
    }

    private func startTranscriptPolish(
        sessionId: String,
        forceRepolish: Bool,
        isAutomatic: Bool
    ) {
        guard let meta = currentSession,
              meta.sessionId == sessionId,
              let backend = openAIBackend,
              !aiEgressDisabled else {
            return
        }

        if livePolishSessionId != sessionId {
            livePolishSessionId = sessionId
            livePolishAttemptedChunkIds.removeAll()
        }

        livePolishDebounceTask?.cancel()
        livePolishDebounceTask = nil
        livePolishQueueFirstSeenAt = nil

        let allVisible = visibleSegments
        let targetSegments: [TranscriptSegment]
        if forceRepolish {
            targetSegments = allVisible
            livePolishAttemptedChunkIds.removeAll()
        } else if isAutomatic {
            targetSegments = allVisible.filter { !$0.isPolished && !livePolishAttemptedChunkIds.contains($0.chunkId) }
        } else {
            targetSegments = allVisible.filter { !$0.isPolished }
        }

        guard !targetSegments.isEmpty else {
            if !isAutomatic {
                showToast("当前逐字稿已全部润色", severity: .info)
            }
            return
        }

        activeTranscriptPolishGeneration &+= 1
        let generation = activeTranscriptPolishGeneration
        activeTranscriptPolishTask?.cancel()

        isPolishingTranscript = true
        polishProgressCompleted = 0
        polishProgressTotal = targetSegments.count

        let effectiveModel = config.effectivePolishModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = TranscriptPolishContext(
            sessionId: sessionId,
            meetingTitle: meta.title,
            scenario: meta.scenario,
            domainGlossary: config.domainGlossary,
            preMeetingContext: meta.preMeetingContext,
            modelOverride: effectiveModel.isEmpty ? nil : effectiveModel
        )

        let polisher = TranscriptPolisher()
        let storeRef = store

        activeTranscriptPolishTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeTranscriptPolishGeneration == generation {
                    self.isPolishingTranscript = false
                    self.activeTranscriptPolishTask = nil
                }
            }

            do {
                let result = try await polisher.polishSegments(
                    targetSegments: targetSegments,
                    allVisibleSegments: allVisible,
                    context: context,
                    backend: backend,
                    isEgressAllowed: { @MainActor [weak self] in
                        guard let self else { return false }
                        guard self.activeTranscriptPolishGeneration == generation,
                              self.currentSession?.sessionId == sessionId else {
                            return false
                        }
                        return !self.aiEgressDisabled
                    },
                    onBatchCompleted: { [weak self] batchChunkIds, batchUpdates, completed, total in
                        let now = Date()
                        if !batchUpdates.isEmpty {
                            _ = try await storeRef.applyPolishedSegments(
                                batchUpdates,
                                polishedAt: now,
                                sessionId: sessionId
                            )
                        }
                        await MainActor.run { [weak self] in
                            guard let self,
                                  self.activeTranscriptPolishGeneration == generation,
                                  self.currentSession?.sessionId == sessionId else {
                                return
                            }
                            if isAutomatic, self.livePolishSessionId == sessionId {
                                for chunkId in batchChunkIds {
                                    self.livePolishAttemptedChunkIds.insert(chunkId)
                                }
                            }
                            self.polishProgressCompleted = completed
                            self.polishProgressTotal = total
                            if !batchUpdates.isEmpty {
                                self.applyPolishedUpdatesInMemory(batchUpdates, polishedAt: now)
                            }
                        }
                    }
                )

                guard !Task.isCancelled,
                      self.activeTranscriptPolishGeneration == generation,
                      self.currentSession?.sessionId == sessionId else {
                    return
                }

                if !isAutomatic {
                    if result.acceptedCount > 0 {
                        self.showToast(
                            "已完成逐字稿润色（\(result.acceptedCount)/\(result.attemptedCount) 段）",
                            severity: .success
                        )
                    } else {
                        self.showToast("本次润色未产生有效变更（已保留原文）", severity: .info)
                    }
                } else if self.isSessionActive && self.config.autoPolishTranscriptEnabled && !self.aiEgressDisabled {
                    self.isPolishingTranscript = false
                    self.evaluateLiveTranscriptPolishQueue(sessionId: sessionId)
                }
            } catch is CancellationError {
                return
            } catch TranscriptPolisherError.egressDisabled {
                if !isAutomatic {
                    self.showToast("本场已关闭 AI 外发，已中止逐字稿润色", severity: .warning)
                }
            } catch {
                guard !Task.isCancelled,
                      self.activeTranscriptPolishGeneration == generation else {
                    return
                }
                if !isAutomatic {
                    self.showToast("逐字稿润色失败：\(error.localizedDescription)", severity: .error)
                }
            }
        }
    }

    private func applyPolishedUpdatesInMemory(_ updates: [String: String], polishedAt: Date) {
        var didMutate = false
        for (chunkId, rawPolished) in updates {
            let trimmed = rawPolished.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let idx = segmentIndexByChunkId[chunkId],
                  idx < segments.count,
                  segments[idx].chunkId == chunkId else {
                continue
            }
            let previous = segments[idx]
            var updated = previous
            updated.polishedText = trimmed
            updated.polishedAt = polishedAt
            if updated != previous {
                segments[idx] = updated
                updateVisibleSegmentInPlace(previous: previous, updated: updated)
                updateTimelineSegmentInPlace(previous: previous, updated: updated)
                didMutate = true
            }
        }
        if didMutate {
            transcriptRevision &+= 1
        }
    }
}
