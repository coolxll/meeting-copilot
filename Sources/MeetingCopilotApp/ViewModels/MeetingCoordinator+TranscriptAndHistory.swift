import AppKit
import Foundation
import MeetingCopilotCore

extension MeetingCoordinator {
    public var visibleSegments: [TranscriptSegment] {
        cachedVisibleSegments
    }

    public var pendingChunksCount: Int {
        cachedPendingChunksCount
    }

    public var failedChunksCount: Int {
        cachedFailedChunksCount
    }

    public var recoverableChunksCount: Int {
        let currentCount = isSessionActive ? cachedFailedChunksCount : cachedSessionInactiveRecoverableCount
        return currentCount + historicalRecoverableChunksCount
    }

    public var activeBoundDirs: [String] {
        if let session = currentSession {
            return session.boundDirs
        }
        return config.boundDirs
    }

    public var activeContextFiles: [String] {
        if let session = currentSession {
            return session.contextFiles
        }
        return config.attachedContextFiles
    }

    public var isContextPackTruncated: Bool {
        guard let pack = loadedContextPack else { return false }
        return pack.wasTotalTruncated || pack.loadedFiles.contains(where: \.wasTruncated)
    }

    public var currentSelection: TranscriptSelection? {
        if isTextSelectionMode {
            return dragSelectedTextSelection
        }
        guard !selectedSegmentIds.isEmpty else { return nil }
        let matched = visibleSegments.filter { selectedSegmentIds.contains($0.chunkId) }
        return TranscriptSelection.from(segments: matched, preferPolished: !showRawTranscript)
    }

    public var hasSelection: Bool {
        currentSelection != nil
    }

    public func openBookmarkBar() {
        guard workbenchSessionMode != .newDraft, currentSession != nil else {
            if showBookmarkBar {
                showBookmarkBar = false
                onLayoutStateChanged?()
            }
            showToast("请先开始录制或打开历史会话", severity: .warning)
            return
        }
        disableClickThroughMode()
        if !isExpanded {
            isExpanded = true
        }
        isStandardWindowHidden = false
        showBookmarkBar = true
        onLayoutStateChanged?()
    }

    public func toggleBookmarkBar() {
        guard workbenchSessionMode != .newDraft, currentSession != nil else {
            if showBookmarkBar {
                showBookmarkBar = false
                onLayoutStateChanged?()
            }
            showToast("请先开始录制或打开历史会话", severity: .warning)
            return
        }
        if !isExpanded || isStandardWindowHidden {
            disableClickThroughMode()
            isExpanded = true
            isStandardWindowHidden = false
            showBookmarkBar = true
        } else {
            showBookmarkBar.toggle()
            if showBookmarkBar {
                disableClickThroughMode()
            }
        }
        onLayoutStateChanged?()
    }

    public func submitBookmark(noteOverride: String? = nil) async {
        guard let session = currentSession else {
            showToast("请先开始录制或打开历史会话", severity: .warning)
            return
        }
        let rawNote = noteOverride ?? bookmarkDraft
        let cleanNote = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        let bm = Bookmark(
            id: "bm_\(String(format: "%02d", bookmarks.count + 1))_\(UUID().uuidString.prefix(4))",
            offsetSec: sessionTimelineOffset(for: session, now: now),
            note: cleanNote.isEmpty ? "重点标记" : cleanNote,
            createdAt: now
        )
        do {
            try await store.appendBookmark(bm, sessionId: session.sessionId)
            appendBookmarkInMemory(bm)
            bookmarkDraft = ""
            if showBookmarkBar {
                showBookmarkBar = false
                onLayoutStateChanged?()
            }
            showToast("🔖 已打微书签：\(bm.note)")

            // Immediately nudge Slow Lane on new ⌥B bookmark when sidebar slow lane is active.
            let slowLocalCLIReady = config.slowLaneChannel == .localCLI && activeLocalCLIBackend != nil
            if isRecording,
               !isSidebarPaused,
               !aiEgressDisabled,
               isSlowLaneEnabled,
               (openAIBackend != nil || slowLocalCLIReady || config.slowLaneChannel.webProviderID != nil),
               let loaded = buildCurrentLoadedSession() {
                let targetSessionId = loaded.metadata.sessionId
                let backend = openAIBackend
                let cliBackend: (any SidebarInsightBackend)? = activeLocalCLIBackend
                let contextSummary = loadedContextPack?.formattedBlock
                let glossary = config.domainGlossary
                let slowModelOverride = config.effectiveSlowModel
                let webEvaluator = makeSidebarWebEvaluator()
                let onChannelNotice: @Sendable (String) async -> Void = { [weak self] msg in
                    await MainActor.run {
                        self?.showToast(msg)
                    }
                }
                bookmarkNudgeTask?.cancel()
                bookmarkNudgeTask = Task { [weak self] in
                    guard let self else { return }
                    let newCards = await self.sidebarEngine.nudgeForNewBookmark(
                        session: loaded,
                        backend: backend,
                        localCLIBackend: cliBackend,
                        webEvaluator: webEvaluator,
                        contextSummary: contextSummary,
                        glossary: glossary,
                        modelOverride: slowModelOverride,
                        onChannelNotice: onChannelNotice
                    )
                    guard !Task.isCancelled else { return }
                    if !newCards.isEmpty {
                        await MainActor.run {
                            self.handleEmittedSidebarCards(newCards, sessionId: targetSessionId)
                        }
                    }
                    await self.refreshSessionUsageSummary()
                }
            }
        } catch {
            showToast("写入微书签失败：\(error.localizedDescription)", severity: .error)
        }
    }

    // MARK: - Left Column Selection & Card Jump-Back

    public func toggleTextSelectionMode(_ enabled: Bool) {
        guard isTextSelectionMode != enabled else { return }
        isTextSelectionMode = enabled
        clearSelection()
    }

    public func handleSegmentClick(_ segment: TranscriptSegment, isShift: Bool, isCommand: Bool) {
        let visible = visibleSegments
        guard visible.contains(where: { $0.chunkId == segment.chunkId }) else { return }

        if isShift,
           let anchorId = lastClickedSegmentId,
           let anchorIdx = visible.firstIndex(where: { $0.chunkId == anchorId }),
           let targetIdx = visible.firstIndex(where: { $0.chunkId == segment.chunkId }) {
            let low = min(anchorIdx, targetIdx)
            let high = max(anchorIdx, targetIdx)
            selectedSegmentIds = Set(visible[low...high].map(\.chunkId))
        } else if isCommand {
            if selectedSegmentIds.contains(segment.chunkId) {
                selectedSegmentIds.remove(segment.chunkId)
            } else {
                selectedSegmentIds.insert(segment.chunkId)
            }
            lastClickedSegmentId = segment.chunkId
        } else {
            if selectedSegmentIds.count == 1 && selectedSegmentIds.contains(segment.chunkId) {
                selectedSegmentIds.removeAll()
                lastClickedSegmentId = nil
            } else {
                selectedSegmentIds = [segment.chunkId]
                lastClickedSegmentId = segment.chunkId
            }
        }
        dragSelectedTextSelection = nil
    }

    public func setDragTextSelection(_ selection: TranscriptSelection?) {
        dragSelectedTextSelection = selection
    }

    public func clearSelection() {
        selectedSegmentIds.removeAll()
        lastClickedSegmentId = nil
        dragSelectedTextSelection = nil
        selectionClearToken &+= 1
    }

    public func enableAutoScroll() {
        isAutoScrollEnabled = true
        scrollJumpRequest = nil
    }

    public func jumpToCardAnchor(_ card: InsightCard) {
        let range = card.anchor.sequenceRange
        let visible = visibleSegments

        let sequenceCandidate = visible.first(where: { range.contains($0.sequence) })
        let sequenceStillMatchesTimeline: Bool
        if sequenceCandidate != nil, currentSession?.offlineRefinedAt == nil {
            sequenceStillMatchesTimeline = true
        } else if let seqSeg = sequenceCandidate {
            sequenceStillMatchesTimeline = abs(seqSeg.startOffsetSec - card.anchor.startOffsetSec) <= 8.0
        } else {
            sequenceStillMatchesTimeline = false
        }

        let matchedSegment: TranscriptSegment?
        let resolvedRange: ClosedRange<Int>
        if sequenceStillMatchesTimeline, let seqSeg = sequenceCandidate {
            matchedSegment = seqSeg
            resolvedRange = range
        } else if let timeSeg = visible.min(by: {
            abs($0.startOffsetSec - card.anchor.startOffsetSec) < abs($1.startOffsetSec - card.anchor.startOffsetSec)
        }) {
            matchedSegment = timeSeg
            resolvedRange = timeSeg.sequence...timeSeg.sequence
        } else {
            matchedSegment = nil
            resolvedRange = range
        }

        isAutoScrollEnabled = false
        scrollJumpRequest = ScrollJumpRequest(
            sequenceStart: resolvedRange.lowerBound,
            sequenceEnd: resolvedRange.upperBound,
            chunkId: matchedSegment?.chunkId
        )
        highlightedSequenceRange = resolvedRange

        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.highlightedSequenceRange = nil
        }
    }

    public func jumpToChapter(_ chapter: MeetingChapter) {
        let targetSec = Double(chapter.startMs) / 1000.0
        let visible = visibleSegments
        guard !visible.isEmpty else { return }

        let matched = visible.first(where: { $0.endOffsetSec >= targetSec - 0.5 })
            ?? visible.min(by: {
                abs($0.startOffsetSec - targetSec) < abs($1.startOffsetSec - targetSec)
            })
        guard let matched else { return }

        let endSec = Double(chapter.endMs) / 1000.0
        let endMatched = visible.last(where: { $0.startOffsetSec <= max(targetSec, endSec) })
        let seqEnd = max(matched.sequence, endMatched?.sequence ?? matched.sequence)

        isAutoScrollEnabled = false
        scrollJumpRequest = ScrollJumpRequest(
            sequenceStart: matched.sequence,
            sequenceEnd: seqEnd,
            chunkId: matched.chunkId
        )
        highlightedSequenceRange = matched.sequence...matched.sequence

        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.highlightedSequenceRange = nil
        }
    }

    public func jumpToTranscriptTimestamp(seconds: Double) {
        let visible = visibleSegments
        guard !visible.isEmpty else {
            showToast("当前会议暂无逐字稿可跳转", severity: .info)
            return
        }

        let targetSec = max(0, seconds)
        let matched = visible.first(where: { $0.endOffsetSec >= targetSec - 0.5 })
            ?? visible.min(by: {
                abs($0.startOffsetSec - targetSec) < abs($1.startOffsetSec - targetSec)
            })
        guard let matched else { return }

        isAutoScrollEnabled = false
        scrollJumpRequest = ScrollJumpRequest(
            sequenceStart: matched.sequence,
            sequenceEnd: matched.sequence,
            chunkId: matched.chunkId
        )
        highlightedSequenceRange = matched.sequence...matched.sequence

        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.highlightedSequenceRange = nil
        }
    }

    public func jumpToTranscriptTimestampToken(_ rawToken: String) {
        let durationSec = max(elapsedSeconds, visibleSegments.map(\.endOffsetSec).max() ?? 0)
        guard let seconds = SummaryMarkdownHelper.resolveTimestampSeconds(
            rawToken,
            sessionStartedAt: currentSession?.startedAt,
            sessionDurationSec: durationSec
        ) else {
            showToast("无法解析时间戳 \(rawToken)", severity: .warning)
            return
        }
        jumpToTranscriptTimestamp(seconds: seconds)
    }

    func setCommittedSummaryMarkdown(_ markdown: String?) {
        summarySaveTask?.cancel()
        summarySaveTask = nil
        summarySaveGeneration &+= 1
        currentSummaryMarkdown = markdown
        persistedSummaryMarkdown = markdown
    }

    public func toggleSummaryTaskItem(atLineIndex lineIndex: Int) {
        guard let currentMarkdown = currentSummaryMarkdown,
              let updated = SummaryMarkdownHelper.toggleTaskItem(in: currentMarkdown, atLineIndex: lineIndex) else {
            return
        }
        currentSummaryMarkdown = updated
        guard let sessionId = currentSession?.sessionId else { return }
        summarySaveGeneration &+= 1
        let saveGen = summarySaveGeneration
        let previousSaveTask = summarySaveTask
        summarySaveTask = Task { @MainActor [weak self] in
            await previousSaveTask?.value
            guard let self, self.currentSession?.sessionId == sessionId else { return }
            // If a newer toggle already superseded this one, skip writing stale intermediate markdown.
            guard self.summarySaveGeneration == saveGen else { return }
            do {
                _ = try await self.store.saveSummary(updated, sessionId: sessionId)
                if self.currentSession?.sessionId == sessionId {
                    self.persistedSummaryMarkdown = updated
                }
            } catch {
                if self.currentSession?.sessionId == sessionId && self.summarySaveGeneration == saveGen {
                    self.currentSummaryMarkdown = self.persistedSummaryMarkdown
                }
                self.showToast("保存纪要待办状态失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    public func copyCurrentSummaryMarkdown() {
        guard let markdown = currentSummaryMarkdown,
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast("暂无可复制的纪要内容", severity: .warning)
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(markdown, forType: .string)
        showToast("已复制复盘纪要 Markdown", severity: .success)
    }

    public func revealCurrentSummaryInFinder() {
        guard let sessionId = currentSession?.sessionId, SessionStore.isValidSessionId(sessionId) else {
            showToast("当前没有可查看的会议会话", severity: .warning)
            return
        }
        let dir = store.baseDirectory
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(sessionId, isDirectory: true)
        let summaryURL = dir.appendingPathComponent("summary.md")
        if FileManager.default.fileExists(atPath: summaryURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([summaryURL])
        } else if FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        } else {
            showToast("会话目录不存在", severity: .warning)
        }
    }

    public func scheduleHistoryFullTextSearch() {
        historySearchDebounceTask?.cancel()
        let trimmed = historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            historyFullTextMatches = []
            isSearchingHistoryFullText = false
            return
        }
        isSearchingHistoryFullText = true
        let storeRef = self.store
        historySearchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else {
                return
            }
            let hits = (try? await Task.detached(priority: .userInitiated) {
                try await storeRef.searchTranscripts(query: trimmed, limit: 30)
            }.value) ?? []
            guard !Task.isCancelled else { return }
            guard self.historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else {
                return
            }
            self.historyFullTextMatches = hits
            self.isSearchingHistoryFullText = false
        }
    }

    public func openHistorySearchMatch(_ hit: TranscriptSearchHit, query: String) async {
        if currentSession?.sessionId != hit.sessionId {
            await selectHistoricalSession(hit.sessionId)
        }
        guard currentSession?.sessionId == hit.sessionId else { return }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        switch hit.source {
        case .summary:
            isRightSidebarVisible = true
            rightPaneTab = .summary
        case .transcript:
            showTranscriptSearchBar = true
            transcriptSearchQuery = trimmedQuery
            let matchingIds = transcriptSearchMatchingChunkIds
            if let chunkId = hit.chunkId, let idx = matchingIds.firstIndex(of: chunkId) {
                transcriptSearchMatchIndex = idx
            } else {
                transcriptSearchMatchIndex = 0
            }

            let targetSegment: TranscriptSegment?
            if let chunkId = hit.chunkId, let seg = visibleSegments.first(where: { $0.chunkId == chunkId }) {
                targetSegment = seg
            } else if let seq = hit.sequence, let seg = visibleSegments.first(where: { $0.sequence == seq }) {
                targetSegment = seg
            } else {
                targetSegment = visibleSegments.min(by: {
                    abs($0.startOffsetSec - hit.offsetSec) < abs($1.startOffsetSec - hit.offsetSec)
                })
            }

            if let seg = targetSegment {
                isAutoScrollEnabled = false
                scrollJumpRequest = ScrollJumpRequest(
                    sequenceStart: seg.sequence,
                    sequenceEnd: seg.sequence,
                    chunkId: seg.chunkId
                )
                highlightedSequenceRange = seg.sequence...seg.sequence
                highlightClearTask?.cancel()
                highlightClearTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_800_000_000)
                    guard !Task.isCancelled else { return }
                    self?.highlightedSequenceRange = nil
                }
            }
        case .bookmark:
            jumpToTranscriptTimestamp(seconds: hit.offsetSec)
        }
    }

    // MARK: - Multi-Directory Workspace Binding & Pre-Meeting Context Files

    public func pickBoundDirectories() {
        let panel = NSOpenPanel()
        panel.title = "绑定本地项目目录（支持多选，首个为主目录）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            let incoming = panel.urls.map(\.path)
            let merged = SessionMetadata.normalizePathList(activeBoundDirs + incoming)
            applyBoundDirs(merged)
            showToast("已绑定 \(merged.count) 个本地目录")
        }
    }

    public func removeBoundDirectory(_ path: String) {
        let updated = activeBoundDirs.filter { $0 != path }
        applyBoundDirs(updated)
    }

    public func clearBoundDirectories() {
        guard !activeBoundDirs.isEmpty else { return }
        applyBoundDirs([])
        showToast("已清空绑定目录")
    }

    public func promoteBoundDirectoryToPrimary(_ path: String) {
        var dirs = activeBoundDirs.filter { $0 != path }
        dirs.insert(path, at: 0)
        applyBoundDirs(dirs)
        showToast("已设为主目录：\(URL(fileURLWithPath: path).lastPathComponent)")
    }

    public func setDefaultBoundDirs(_ paths: [String]) {
        settingsDraft.draftConfig.boundDirs = SessionMetadata.normalizePathList(paths)
    }

    public func setDefaultContextFiles(_ paths: [String]) {
        settingsDraft.draftConfig.attachedContextFiles = SessionMetadata.normalizePathList(paths)
    }

    func applyBoundDirs(_ dirs: [String]) {
        let normalized = SessionMetadata.normalizePathList(dirs)
        config.boundDirs = normalized
        settingsDraft.syncLiveConfigField(\.boundDirs, newValue: normalized, forceUpdateDraft: true)
        if var meta = currentSession {
            meta.boundDirs = normalized
            currentSession = meta
            let updatedMeta = meta
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.store.updateSessionMetadata(updatedMeta)
                } catch {
                    self.showToast("保存会话绑定目录失败：\(error.localizedDescription)", severity: .error)
                }
            }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.boundDirs = normalized }
            } catch {
                self.showToast("保存绑定目录配置失败：\(error.localizedDescription)", severity: .error)
            }
        }
        reloadContextPack()
        rebuildSessionKnowledgeIndex()
    }

    public func pickContextFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择会前挂载的本地纯文本/Markdown/源码文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            let existing = activeContextFiles
            let merged = SessionMetadata.normalizePathList(existing + panel.urls.map(\.path))
            let added = max(0, merged.count - existing.count)
            applyContextFiles(merged)
            if added > 0 {
                showToast("已挂载 \(added) 个会前参考文件")
            }
        }
    }

    public func removeContextFile(_ path: String) {
        let updated = activeContextFiles.filter { $0 != path }
        applyContextFiles(updated)
    }

    public func clearContextFiles() {
        guard !activeContextFiles.isEmpty else { return }
        applyContextFiles([])
        showToast("已清空参考文档")
    }

    func applyContextFiles(_ files: [String]) {
        let normalized = SessionMetadata.normalizePathList(files)
        config.attachedContextFiles = normalized
        settingsDraft.syncLiveConfigField(\.attachedContextFiles, newValue: normalized, forceUpdateDraft: true)
        if var meta = currentSession {
            meta.contextFiles = normalized
            currentSession = meta
            let updatedMeta = meta
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.store.updateSessionMetadata(updatedMeta)
                } catch {
                    self.showToast("保存会话参考文件失败：\(error.localizedDescription)", severity: .error)
                }
            }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.attachedContextFiles = normalized }
            } catch {
                self.showToast("保存参考文件配置失败：\(error.localizedDescription)", severity: .error)
            }
        }
        reloadContextPack()
        rebuildSessionKnowledgeIndex()
    }

    public func reloadContextPack() {
        loadedContextPack = contextPackLoader.load(
            filePaths: activeContextFiles,
            preMeetingText: currentSession?.preMeetingContext ?? config.preMeetingContext,
            boundDirs: activeBoundDirs
        )
    }

    func upsertSegment(_ incomingSegment: TranscriptSegment, sessionId: String) {
        guard currentSession?.sessionId == sessionId else {
            if incomingSegment.status == .done || incomingSegment.status == .failed || incomingSegment.status == .skippedEmpty {
                scheduleRefreshHistoricalRecoverableCount()
            }
            return
        }

        var segment = incomingSegment
        var aliasApplied = false
        if !segment.hasCustomSpeakerOverride,
           let sessionMeta = currentSession,
           (!sessionMeta.speakerAliases.isEmpty || !sessionMeta.speakerForwardAliasRules.isEmpty) {
            let rawKey = segment.effectiveRawSpeakerLabel
            if let mapped = sessionMeta.resolvedSpeakerAlias(for: segment),
               !mapped.isEmpty,
               mapped != rawKey {
                segment.applySpeakerDisplayOverride(mapped)
                aliasApplied = true
            }
        }
        if aliasApplied && segment.status == .done {
            let aliasedForDisk = segment
            Task {
                _ = try? await store.updateSegment(aliasedForDisk, sessionId: sessionId)
            }
        }

        if let existingIdx = segmentIndexByChunkId[segment.chunkId],
           existingIdx < segments.count,
           segments[existingIdx].chunkId == segment.chunkId {
            let previous = segments[existingIdx]
            if previous == segment {
                return
            }

            let affectsTalkRatio = previous.isVisibleInTranscript || segment.isVisibleInTranscript
            let prevOrderOk = (existingIdx == 0) || !Self.segmentComesBefore(segment, segments[existingIdx - 1])
            let nextOrderOk = (existingIdx + 1 >= segments.count) || !Self.segmentComesBefore(segments[existingIdx + 1], segment)
            if prevOrderOk && nextOrderOk {
                segments[existingIdx] = segment
                applySegmentCounterDelta(removing: previous, adding: segment)
                updateVisibleSegmentInPlace(previous: previous, updated: segment)
                updateTimelineSegmentInPlace(previous: previous, updated: segment)
                if affectsTalkRatio {
                    recomputeTalkRatio()
                }
                transcriptRevision &+= 1
                notifyASRHubPreviewIfFinalized(segment)
                evaluateIncomingQuestionIfNeeded(segment)
                evaluateAutoScenarioIfNeeded(segment)
                scheduleLiveTranscriptPolishIfNeeded(for: segment, sessionId: sessionId)
                return
            }

            // Rare out-of-order timestamp shift on an existing segment
            segments.remove(at: existingIdx)
            let insertIdx = binarySearchSegmentInsertIndex(for: segment)
            segments.insert(segment, at: insertIdx)
            rebuildSegmentIndexMap(from: min(existingIdx, insertIdx))
            rebuildTranscriptCaches()
            if affectsTalkRatio {
                recomputeTalkRatio()
            }
            transcriptRevision &+= 1
            notifyASRHubPreviewIfFinalized(segment)
            evaluateIncomingQuestionIfNeeded(segment)
            evaluateAutoScenarioIfNeeded(segment)
            scheduleLiveTranscriptPolishIfNeeded(for: segment, sessionId: sessionId)
            return
        }

        // New segment: O(1) tail append when chronological (common path)
        if let last = segments.last, Self.segmentComesBefore(segment, last) {
            let insertIdx = binarySearchSegmentInsertIndex(for: segment)
            segments.insert(segment, at: insertIdx)
            rebuildSegmentIndexMap(from: insertIdx)
            applySegmentCounterDelta(removing: nil, adding: segment)
            if segment.isVisibleInTranscript {
                insertVisibleSegmentSorted(segment)
            }
            if isSegmentIncludedInTimeline(segment, isSessionActive: isSessionActive) {
                insertTimelineItemSorted(.segment(segment))
            }
        } else {
            let newIdx = segments.count
            segments.append(segment)
            segmentIndexByChunkId[segment.chunkId] = newIdx
            applySegmentCounterDelta(removing: nil, adding: segment)
            if segment.isVisibleInTranscript {
                cachedVisibleSegments.append(segment)
            }
            if isSegmentIncludedInTimeline(segment, isSessionActive: isSessionActive) {
                let item = TranscriptTimelineItem.segment(segment)
                if let lastItem = cachedTimelineItems.last, Self.timelineItemComesBefore(item, lastItem) {
                    insertTimelineItemSorted(item)
                } else {
                    cachedTimelineItems.append(item)
                }
            }
        }
        if segment.isVisibleInTranscript {
            recomputeTalkRatio()
        }
        transcriptRevision &+= 1
        notifyASRHubPreviewIfFinalized(segment)
        evaluateIncomingQuestionIfNeeded(segment)
        evaluateAutoScenarioIfNeeded(segment)
        scheduleLiveTranscriptPolishIfNeeded(for: segment, sessionId: sessionId)
    }

    private func notifyASRHubPreviewIfFinalized(_ segment: TranscriptSegment) {
        guard (segment.status == .done || segment.status == .skippedEmpty),
              let preview = activeASRHubPreview else { return }
        let track = segment.speaker
        Task {
            await preview.notifyFinalizedChunkArrived(for: track)
        }
    }

    func evaluateAutoScenarioIfNeeded(_ segment: TranscriptSegment) {
        guard segment.isVisibleInTranscript else { return }
        guard let meta = currentSession,
              meta.scenario == .auto,
              meta.status != .ended else {
            return
        }

        // 1. Explicit strong title keyword can lock immediately without waiting for LLM.
        if let titleHit = ScenarioAutoClassifier.classifyTitleOnly(title: meta.title),
           titleHit.scenario != .auto {
            applyAutoDetectedScenario(titleHit.scenario, forSessionId: meta.sessionId)
            return
        }

        let visibleChars = cachedVisibleSegments.reduce(0) { $0 + $1.effectiveText.count }

        // 2. When lightweight OpenAI-compatible API is available and egress is allowed,
        // prefer one semantic LLM check over keyword matching to avoid false 1v1 triggers.
        if isOpenAIAPIConfigured && openAIBackend != nil && !aiEgressDisabled {
            let readyForLLM = visibleChars >= 450 || (cachedVisibleSegments.count >= 10 && visibleChars >= 300)
            guard readyForLLM,
                  llmScenarioClassifyInFlightSessionId != meta.sessionId,
                  !llmScenarioClassifiedSessionIds.contains(meta.sessionId) else {
                return
            }
            scheduleLLMScenarioClassificationIfEligible(
                meta: meta,
                segments: cachedVisibleSegments,
                allowFallbackToLocalRules: true
            )
            return
        }

        // 3. Offline / privacy-mode fallback: strict local keyword rules.
        guard cachedVisibleSegments.count >= 5 || visibleChars >= 400 else {
            return
        }
        guard let result = ScenarioAutoClassifier.classifyLive(
            title: meta.title,
            segments: cachedVisibleSegments,
            recordingMode: meta.audioMode
        ) else {
            return
        }
        applyAutoDetectedScenario(result.scenario, forSessionId: meta.sessionId)
    }

    func scheduleLLMScenarioClassificationIfEligible(
        meta: SessionMetadata,
        segments sourceSegments: [TranscriptSegment],
        allowFallbackToLocalRules: Bool
    ) {
        guard meta.scenario == .auto,
              isOpenAIAPIConfigured,
              let backend = openAIBackend,
              !aiEgressDisabled else {
            return
        }
        let targetSessionId = meta.sessionId
        let titleSnapshot = meta.title
        let modeSnapshot = meta.audioMode
        let modelOverride = config.openAICompatFastModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : config.openAICompatFastModel.trimmingCharacters(in: .whitespacesAndNewlines)

        let attendeeCountHint = (currentSession?.sessionId == targetSessionId)
            ? activeSessionCalendarAttendeeCount
            : nil

        activeScenarioClassifyTask?.cancel()
        llmScenarioClassifyInFlightSessionId = targetSessionId
        activeScenarioClassifyTask = Task { [weak self] in
            let llmResult = await ScenarioAutoClassifier.classifyWithLLM(
                title: titleSnapshot,
                segments: sourceSegments,
                recordingMode: modeSnapshot,
                sessionId: targetSessionId,
                modelOverride: modelOverride,
                calendarAttendeeCount: attendeeCountHint,
                completer: backend
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                if self.llmScenarioClassifyInFlightSessionId == targetSessionId {
                    self.llmScenarioClassifyInFlightSessionId = nil
                }
                self.activeScenarioClassifyTask = nil
                if let llmResult {
                    self.llmScenarioClassifiedSessionIds.insert(targetSessionId)
                    if llmResult.scenario != .auto {
                        self.applyAutoDetectedScenario(llmResult.scenario, forSessionId: targetSessionId)
                    }
                    // If LLM explicitly returned `.auto`, keep general meeting without overriding.
                } else if allowFallbackToLocalRules,
                          let localHit = ScenarioAutoClassifier.classifyLive(
                              title: titleSnapshot,
                              segments: sourceSegments,
                              recordingMode: modeSnapshot
                          ) {
                    self.applyAutoDetectedScenario(localHit.scenario, forSessionId: targetSessionId)
                }
            }
        }
    }

    func applyAutoDetectedScenario(_ detected: ScenarioProfile, forSessionId targetSessionId: String) {
        guard detected != .auto else { return }
        if var meta = currentSession, meta.sessionId == targetSessionId {
            guard meta.scenario == .auto else { return }
            meta.scenario = detected
            currentSession = meta
            if meta.status != .ended {
                isSlowLaneEnabled = config.proactiveRadarEnabled && detected.defaultSlowLaneEnabled
            }
        }

        Task { [weak self] in
            guard let self else { return }
            let updated = try? await self.store.mutateSessionMetadata(sessionId: targetSessionId) { stored in
                if stored.scenario == .auto {
                    stored.scenario = detected
                }
            }
            guard updated?.scenario == detected else { return }
            await self.refreshSessionHistory()
            await self.syncSidebarEngineState()
            if self.currentSession?.sessionId == targetSessionId {
                self.showToast("已自动识别会议场景：\(detected.displayName)")
            }
        }
    }

    // MARK: - Zero-Cost Talk Ratio & Inline Speaker Rename (v1.7)

    func recomputeTalkRatio() {
        let snapshot = TalkRatioCalculator.compute(segments: segments)
        if snapshot != talkRatioSnapshot {
            talkRatioSnapshot = snapshot
        }
    }

    public func beginSpeakerRename(
        forLabel label: String,
        rawSpeakerLabel: String? = nil,
        anchorSegmentId: String? = nil,
        anchorChipId: String? = nil
    ) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let resolvedRaw: String
        if let explicit = rawSpeakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            resolvedRaw = explicit
        } else if let segId = anchorSegmentId,
                  let idx = segmentIndexByChunkId[segId],
                  idx < segments.count {
            resolvedRaw = segments[idx].effectiveRawSpeakerLabel
        } else {
            resolvedRaw = trimmed
        }

        renameSpeakerTargetLabel = trimmed
        renameSpeakerRawLabel = resolvedRaw
        renameSpeakerDraftName = trimmed
        renameSpeakerAnchorSegmentId = anchorSegmentId
        renameSpeakerAnchorChipId = anchorChipId
        renameSpeakerScope = .allMatchingRawSpeaker
        showSpeakerRenamePopover = true
    }

    public func closeSpeakerRenamePopover() {
        showSpeakerRenamePopover = false
        renameSpeakerAnchorSegmentId = nil
        renameSpeakerAnchorChipId = nil
        renameSpeakerRawLabel = ""
        renameSpeakerScope = .allMatchingRawSpeaker
    }

    /// Returns the number of visible transcript segments affected by a given rename scope
    /// for the currently open speaker rename popover.
    public func affectedSegmentCountForSpeakerRename(scope: SpeakerRenameScope) -> Int {
        let rawKey = renameSpeakerRawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawKey.isEmpty else { return 0 }
        let visible = visibleSegments
        switch scope {
        case .singleSegment:
            guard let anchorId = renameSpeakerAnchorSegmentId else { return 0 }
            return visible.contains(where: { $0.chunkId == anchorId }) ? 1 : 0
        case .fromSegmentForward:
            guard let anchorId = renameSpeakerAnchorSegmentId,
                  let anchorIdx = visible.firstIndex(where: { $0.chunkId == anchorId }) else {
                return 0
            }
            return visible[anchorIdx...].filter { $0.effectiveRawSpeakerLabel == rawKey }.count
        case .allMatchingRawSpeaker:
            return visible.filter { $0.effectiveRawSpeakerLabel == rawKey }.count
        }
    }

    public func restoreSpeakerToRawLabel() {
        let rawKey = renameSpeakerRawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawKey.isEmpty else { return }
        renameSpeakerDraftName = rawKey
        commitSpeakerRename()
    }

    public func commitSpeakerRename() {
        let from = renameSpeakerTargetLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKey = renameSpeakerRawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveRaw = rawKey.isEmpty ? from : rawKey
        let to = renameSpeakerDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchorId = renameSpeakerAnchorSegmentId
        let effectiveScope: SpeakerRenameScope = (anchorId == nil) ? .allMatchingRawSpeaker : renameSpeakerScope

        guard !effectiveRaw.isEmpty, !to.isEmpty else {
            showToast("说话人名称不能为空")
            return
        }
        // Only short-circuit as no-op when renaming the single segment to its exact current display name
        // or when all affected segments already display `to`.
        if effectiveScope == .singleSegment && from == to {
            closeSpeakerRenamePopover()
            return
        }
        guard let sessionId = currentSession?.sessionId else {
            closeSpeakerRenamePopover()
            showToast("当前没有可重命名的会话")
            return
        }

        closeSpeakerRenamePopover()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.store.renameSpeaker(
                    sessionId: sessionId,
                    fromLabel: from.isEmpty ? effectiveRaw : from,
                    toName: to,
                    scope: effectiveScope,
                    anchorChunkId: anchorId,
                    rawSpeakerLabel: effectiveRaw
                )
                guard self.currentSession?.sessionId == sessionId else { return }
                self.currentSession = result.metadata

                var mergedByChunkId: [String: TranscriptSegment] = [:]
                mergedByChunkId.reserveCapacity(max(result.updatedSegments.count, self.segments.count))
                for seg in result.updatedSegments {
                    mergedByChunkId[seg.chunkId] = seg
                }
                let anchorSegment = anchorId.flatMap { mergedByChunkId[$0] }
                for existing in self.segments where mergedByChunkId[existing.chunkId] == nil {
                    var copy = existing
                    switch effectiveScope {
                    case .singleSegment:
                        if copy.chunkId == anchorId {
                            copy.applySpeakerDisplayOverride(to)
                        }
                    case .fromSegmentForward:
                        if copy.effectiveRawSpeakerLabel == effectiveRaw,
                           let anchor = anchorSegment,
                           !Self.segmentComesBefore(copy, anchor) {
                            copy.applySpeakerDisplayOverride(to)
                        }
                    case .allMatchingRawSpeaker:
                        if copy.effectiveRawSpeakerLabel == effectiveRaw {
                            copy.applySpeakerDisplayOverride(to)
                        }
                    }
                    mergedByChunkId[copy.chunkId] = copy
                }

                self.replaceTranscriptState(
                    segments: Array(mergedByChunkId.values),
                    bookmarks: self.bookmarks
                )

                let isRestoring = (to == effectiveRaw)
                switch effectiveScope {
                case .singleSegment:
                    self.showToast(isRestoring ? "已将当前段还原为「\(effectiveRaw)」" : "已仅将当前段改为「\(to)」")
                case .fromSegmentForward:
                    self.showToast(isRestoring ? "已从此段起将「\(effectiveRaw)」还原" : "已从此段起将「\(effectiveRaw)」往后改为「\(to)」")
                case .allMatchingRawSpeaker:
                    self.showToast(isRestoring ? "已将原始声纹「\(effectiveRaw)」本场全部还原" : "已将原始声纹「\(effectiveRaw)」本场全部改为「\(to)」")
                }
            } catch {
                self.showToast("重命名说话人失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Indexed Transcript & Card Caches

    static func segmentComesBefore(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
            return lhs.startOffsetSec < rhs.startOffsetSec
        }
        if lhs.sequence != rhs.sequence {
            return lhs.sequence < rhs.sequence
        }
        return lhs.chunkId < rhs.chunkId
    }

    static func bookmarkComesBefore(_ lhs: Bookmark, _ rhs: Bookmark) -> Bool {
        if abs(lhs.offsetSec - rhs.offsetSec) > 0.001 {
            return lhs.offsetSec < rhs.offsetSec
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id < rhs.id
    }

    public static func timelineItemComesBefore(_ lhs: TranscriptTimelineItem, _ rhs: TranscriptTimelineItem) -> Bool {
        if abs(lhs.offsetSec - rhs.offsetSec) > 0.001 {
            return lhs.offsetSec < rhs.offsetSec
        }
        if lhs.tieBreaker != rhs.tieBreaker {
            return lhs.tieBreaker < rhs.tieBreaker
        }
        return lhs.id < rhs.id
    }

    func isSegmentIncludedInTimeline(_ seg: TranscriptSegment, isSessionActive: Bool) -> Bool {
        seg.isVisibleInTranscript
            || seg.status == .failed
            || seg.status == .transcribing
            || (!isSessionActive && seg.status == .pending)
    }

    func replaceTranscriptState(segments newSegments: [TranscriptSegment], bookmarks newBookmarks: [Bookmark]) {
        var sortedSegments = newSegments
        var segmentsAlreadySorted = true
        if sortedSegments.count > 1 {
            for i in 1..<sortedSegments.count {
                if Self.segmentComesBefore(sortedSegments[i], sortedSegments[i - 1]) {
                    segmentsAlreadySorted = false
                    break
                }
            }
        }
        if !segmentsAlreadySorted {
            sortedSegments.sort(by: Self.segmentComesBefore)
        }

        var sortedBookmarks = newBookmarks
        var bookmarksAlreadySorted = true
        if sortedBookmarks.count > 1 {
            for i in 1..<sortedBookmarks.count {
                if Self.bookmarkComesBefore(sortedBookmarks[i], sortedBookmarks[i - 1]) {
                    bookmarksAlreadySorted = false
                    break
                }
            }
        }
        if !bookmarksAlreadySorted {
            sortedBookmarks.sort(by: Self.bookmarkComesBefore)
        }

        segments = sortedSegments
        bookmarks = sortedBookmarks
        rebuildSegmentIndexMap(from: 0)
        rebuildTranscriptCaches()
        recomputeTalkRatio()
        transcriptRevision &+= 1
    }

    func appendBookmarkInMemory(_ bookmark: Bookmark) {
        if let last = bookmarks.last, Self.bookmarkComesBefore(bookmark, last) {
            var lo = 0
            var hi = bookmarks.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if Self.bookmarkComesBefore(bookmarks[mid], bookmark) {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            bookmarks.insert(bookmark, at: lo)
        } else {
            bookmarks.append(bookmark)
        }
        let item = TranscriptTimelineItem.bookmark(bookmark)
        if let lastItem = cachedTimelineItems.last, Self.timelineItemComesBefore(item, lastItem) {
            insertTimelineItemSorted(item)
        } else {
            cachedTimelineItems.append(item)
        }
        transcriptRevision &+= 1
    }

    func rebuildSegmentIndexMap(from startIndex: Int) {
        if startIndex <= 0 {
            segmentIndexByChunkId.removeAll(keepingCapacity: true)
            segmentIndexByChunkId.reserveCapacity(segments.count)
            for (idx, seg) in segments.enumerated() {
                segmentIndexByChunkId[seg.chunkId] = idx
            }
        } else {
            for idx in startIndex..<segments.count {
                segmentIndexByChunkId[segments[idx].chunkId] = idx
            }
        }
    }

    func binarySearchSegmentInsertIndex(for segment: TranscriptSegment) -> Int {
        var lo = 0
        var hi = segments.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if Self.segmentComesBefore(segments[mid], segment) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    func insertVisibleSegmentSorted(_ segment: TranscriptSegment) {
        var lo = 0
        var hi = cachedVisibleSegments.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if Self.segmentComesBefore(cachedVisibleSegments[mid], segment) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        cachedVisibleSegments.insert(segment, at: lo)
    }

    func insertTimelineItemSorted(_ item: TranscriptTimelineItem) {
        var lo = 0
        var hi = cachedTimelineItems.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if Self.timelineItemComesBefore(cachedTimelineItems[mid], item) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        cachedTimelineItems.insert(item, at: lo)
    }

    func applySegmentCounterDelta(removing previous: TranscriptSegment?, adding current: TranscriptSegment) {
        if let previous {
            if previous.status == .pending || previous.status == .transcribing {
                cachedPendingChunksCount = max(0, cachedPendingChunksCount - 1)
            }
            if previous.status == .failed {
                cachedFailedChunksCount = max(0, cachedFailedChunksCount - 1)
            }
            if previous.status == .failed || previous.status == .pending || previous.status == .transcribing {
                cachedSessionInactiveRecoverableCount = max(0, cachedSessionInactiveRecoverableCount - 1)
            }
        }
        if current.status == .pending || current.status == .transcribing {
            cachedPendingChunksCount += 1
        }
        if current.status == .failed {
            cachedFailedChunksCount += 1
        }
        if current.status == .failed || current.status == .pending || current.status == .transcribing {
            cachedSessionInactiveRecoverableCount += 1
        }
    }

    func updateVisibleSegmentInPlace(previous: TranscriptSegment, updated: TranscriptSegment) {
        let wasVisible = previous.isVisibleInTranscript
        let isVisible = updated.isVisibleInTranscript
        if wasVisible && isVisible {
            if let idx = cachedVisibleSegments.lastIndex(where: { $0.chunkId == updated.chunkId }) {
                cachedVisibleSegments[idx] = updated
            } else {
                insertVisibleSegmentSorted(updated)
            }
        } else if !wasVisible && isVisible {
            if let last = cachedVisibleSegments.last, Self.segmentComesBefore(updated, last) {
                insertVisibleSegmentSorted(updated)
            } else {
                cachedVisibleSegments.append(updated)
            }
        } else if wasVisible && !isVisible {
            if let idx = cachedVisibleSegments.lastIndex(where: { $0.chunkId == updated.chunkId }) {
                cachedVisibleSegments.remove(at: idx)
            }
        }
    }

    func updateTimelineSegmentInPlace(previous: TranscriptSegment, updated: TranscriptSegment) {
        let active = isSessionActive
        let wasIncluded = isSegmentIncludedInTimeline(previous, isSessionActive: active)
        let isIncluded = isSegmentIncludedInTimeline(updated, isSessionActive: active)
        let targetId = "seg_\(updated.chunkId)"

        if wasIncluded && isIncluded {
            if let idx = cachedTimelineItems.lastIndex(where: { $0.id == targetId }) {
                cachedTimelineItems[idx] = .segment(updated)
            } else {
                insertTimelineItemSorted(.segment(updated))
            }
        } else if !wasIncluded && isIncluded {
            let item = TranscriptTimelineItem.segment(updated)
            if let last = cachedTimelineItems.last, Self.timelineItemComesBefore(item, last) {
                insertTimelineItemSorted(item)
            } else {
                cachedTimelineItems.append(item)
            }
        } else if wasIncluded && !isIncluded {
            if let idx = cachedTimelineItems.lastIndex(where: { $0.id == targetId }) {
                cachedTimelineItems.remove(at: idx)
            }
        }
    }

    func rebuildTranscriptCaches() {
        var visible: [TranscriptSegment] = []
        visible.reserveCapacity(segments.count)
        var pending = 0
        var failed = 0
        var inactiveRecoverable = 0

        for seg in segments {
            if seg.isVisibleInTranscript {
                visible.append(seg)
            }
            if seg.status == .pending || seg.status == .transcribing {
                pending += 1
                inactiveRecoverable += 1
            } else if seg.status == .failed {
                failed += 1
                inactiveRecoverable += 1
            }
        }

        cachedVisibleSegments = visible
        cachedPendingChunksCount = pending
        cachedFailedChunksCount = failed
        cachedSessionInactiveRecoverableCount = inactiveRecoverable
        cachedTimelineSessionActive = isSessionActive
        rebuildTimelineItemsCache()
    }

    func rebuildTimelineItemsCache() {
        let active = isSessionActive
        var merged: [TranscriptTimelineItem] = []
        merged.reserveCapacity(segments.count + bookmarks.count)

        var segIdx = 0
        var bmIdx = 0
        while segIdx < segments.count || bmIdx < bookmarks.count {
            while segIdx < segments.count && !isSegmentIncludedInTimeline(segments[segIdx], isSessionActive: active) {
                segIdx += 1
            }
            if segIdx < segments.count && bmIdx < bookmarks.count {
                let segItem = TranscriptTimelineItem.segment(segments[segIdx])
                let bmItem = TranscriptTimelineItem.bookmark(bookmarks[bmIdx])
                if Self.timelineItemComesBefore(bmItem, segItem) {
                    merged.append(bmItem)
                    bmIdx += 1
                } else {
                    merged.append(segItem)
                    segIdx += 1
                }
            } else if segIdx < segments.count {
                merged.append(.segment(segments[segIdx]))
                segIdx += 1
            } else if bmIdx < bookmarks.count {
                merged.append(.bookmark(bookmarks[bmIdx]))
                bmIdx += 1
            }
        }

        cachedTimelineItems = merged
    }

    func syncTimelineForSessionActivityChange() {
        let active = isSessionActive
        guard active != cachedTimelineSessionActive else { return }
        cachedTimelineSessionActive = active
        if cachedPendingChunksCount > 0 || cachedSessionInactiveRecoverableCount > 0 {
            rebuildTimelineItemsCache()
            transcriptRevision &+= 1
        }
    }

    // MARK: - History Meeting Drawer & Safe Trash Deletion (v1.4.1)

    public func refreshSessionHistory() async {
        recentSessions = (try? await store.listSessions(limit: 50)) ?? []
    }

    public func toggleHistoryDrawer() {
        showHistoryDrawer.toggle()
        confirmDeleteSessionId = nil
        renamingSessionId = nil
        renameSessionDraft = ""
        if showHistoryDrawer {
            Task { await refreshSessionHistory() }
        }
    }

    func captureCurrentNewSessionDraft() {
        guard workbenchSessionMode == .newDraft else { return }
        draftTitle = sessionTitleDraft
        draftSteeringAnchors = steeringAnchors
        draftAIEgressDisabled = aiEgressDisabled
    }

    // MARK: - In-Transcript Search (`⌘F`) & Quick Copy

    public var transcriptSearchMatchingChunkIds: [String] {
        let query = transcriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return visibleSegments.compactMap { seg in
            if seg.text.localizedCaseInsensitiveContains(query)
                || (seg.polishedText?.localizedCaseInsensitiveContains(query) == true)
                || seg.effectiveSpeakerDisplayName.localizedCaseInsensitiveContains(query) {
                return seg.chunkId
            }
            return nil
        }
    }

    public var activeTranscriptSearchMatchChunkId: String? {
        let matches = transcriptSearchMatchingChunkIds
        guard !matches.isEmpty else { return nil }
        let clamped = max(0, min(transcriptSearchMatchIndex, matches.count - 1))
        return matches[clamped]
    }

    public func openTranscriptSearchBar() {
        guard workbenchSessionMode != .newDraft else {
            showToast("开始录制或打开历史会议后可按 ⌘F 搜索逐字稿", severity: .info)
            return
        }
        showTranscriptSearchBar = true
        transcriptSearchFocusRequestToken &+= 1
    }

    public func closeTranscriptSearchBar() {
        showTranscriptSearchBar = false
        transcriptSearchQuery = ""
        transcriptSearchMatchIndex = 0
    }

    public func onTranscriptSearchQueryChanged() {
        transcriptSearchMatchIndex = 0
        scrollToActiveTranscriptSearchMatch()
    }

    public func nextTranscriptSearchMatch() {
        let matches = transcriptSearchMatchingChunkIds
        guard !matches.isEmpty else { return }
        transcriptSearchMatchIndex = (transcriptSearchMatchIndex + 1) % matches.count
        scrollToActiveTranscriptSearchMatch()
    }

    public func previousTranscriptSearchMatch() {
        let matches = transcriptSearchMatchingChunkIds
        guard !matches.isEmpty else { return }
        transcriptSearchMatchIndex = (transcriptSearchMatchIndex - 1 + matches.count) % matches.count
        scrollToActiveTranscriptSearchMatch()
    }

    public func scrollToActiveTranscriptSearchMatch() {
        guard let chunkId = activeTranscriptSearchMatchChunkId,
              let seg = visibleSegments.first(where: { $0.chunkId == chunkId }) else {
            return
        }
        isAutoScrollEnabled = false
        scrollJumpRequest = ScrollJumpRequest(
            sequenceStart: seg.sequence,
            sequenceEnd: seg.sequence,
            chunkId: seg.chunkId
        )
    }

    public func copyTranscriptSegment(_ seg: TranscriptSegment, includeMetadata: Bool) {
        let clean = seg.displayText(preferPolished: !showRawTranscript).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let payload: String
        if includeMetadata {
            let startedAt = currentSession?.startedAt ?? Date()
            let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: seg.startOffsetSec)
            payload = "[\(clock)] \(seg.effectiveSpeakerDisplayName)：\(clean)"
        } else {
            payload = clean
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload, forType: .string)
        showToast(
            includeMetadata ? "已复制本句（含时间戳与说话人）" : "已复制本句原文",
            severity: .success
        )
    }

    public func selectDraftRecordingMode(_ mode: RecordingMode) {
        draftRecordingMode = mode
        hasExplicitDraftRecordingModeSelection = true
    }

    public func selectDraftASRStreamingBackend(_ backend: RealtimeASRBackendKind?) {
        draftASRStreamingBackend = backend
    }

    func clearPreservedNewSessionDraftFields() {
        draftTitle = ""
        draftScenario = config.defaultScenario
        hasExplicitDraftScenarioSelection = false
        draftRecordingMode = config.recordingMode
        hasExplicitDraftRecordingModeSelection = false
        draftASRStreamingBackend = nil
        draftSteeringAnchors = []
        draftAIEgressDisabled = false
        hasStandbyAnchorsPending = false
        setupCalendarBannerDismissed = false
        showSetupAnchorComposer = false
        setupAnchorDraft = ""
        pendingCalendarTitle = nil
    }

    public func clearNewSessionDraft() {
        clearPreservedNewSessionDraftFields()
        if workbenchSessionMode == .newDraft {
            sessionTitleDraft = ""
            steeringAnchors = []
            aiEgressDisabled = false
            let defaultSlowEnabled = config.proactiveRadarEnabled && draftScenario.defaultSlowLaneEnabled
            let defaultPaused = !config.effectiveFastLaneEnabled(for: draftScenario) && !defaultSlowEnabled
            isSlowLaneEnabled = defaultSlowEnabled
            isSidebarPaused = defaultPaused
            syncSteeringAnchorsToSidebarEngine()
        }
    }

    public func prepareNewSessionDraft() async {
        guard !isSessionActive && !isReplaySimulating else {
            showToast("请先停止当前录制或演练，再新建会议", severity: .warning)
            return
        }

        // Idempotent no-op when already in `.newDraft`: preserve the user's in-progress setup fields.
        if workbenchSessionMode == .newDraft {
            showBookmarkBar = false
            pendingTacticalInputFocus = false
            tacticalFocusRetryTask?.cancel()
            tacticalFocusRetryTask = nil
            captureCurrentNewSessionDraft()
            return
        }

        if secondScreenBoundSessionId != nil {
            await stopSecondScreenServerForSessionBoundary(reason: "已切换至新建会议，手机第二屏已自动断开")
        }
        guard !isSessionActive && !isReplaySimulating else {
            return
        }

        stopAudioPlaybackAndClearManifestCache()
        focusModeCardIndex = 0
        cancelInFlightSessionTasks()
        resetIncomingQuestionDetectorState()
        clearNotchTacticalTicker()
        highlightClearTask?.cancel()
        highlightClearTask = nil
        highlightedSequenceRange = nil
        scrollJumpRequest = nil
        clearSelection()
        tacticalFocusRetryTask?.cancel()
        tacticalFocusRetryTask = nil
        showBookmarkBar = false
        pendingTacticalInputFocus = false

        currentSession = nil
        activeSessionASRStreamingBackend = nil
        closeSpeakerRenamePopover()
        closeTranscriptSearchBar()
        replaceTranscriptState(segments: [], bookmarks: [])
        insightCards = []
        lastTingwuFinalEndOffsetByTrack = [:]
        enqueuedBackfillChunkIds = []
        // Restore preserved New Meeting Setup draft fields seamlessly across History peeks.
        sessionTitleDraft = draftTitle
        if !hasExplicitDraftScenarioSelection {
            draftScenario = config.defaultScenario
        }
        if !hasExplicitDraftRecordingModeSelection {
            draftRecordingMode = config.recordingMode
        }
        elapsedSeconds = 0
        accumulatedActiveSeconds = 0
        talkRatioSnapshot = .empty
        liveDraftCaptions = [:]
        dragSelectedTextSelection = nil
        followUpDraft = ""
        liveQACard = nil
        lastQARetryContext = nil
        selectedProviderTabByCard = [:]
        unreadCautionCardsCount = 0
        lastSummaryResult = nil
        lastSummarySessionId = nil
        setCommittedSummaryMarkdown(nil)
        rightPaneTab = .cards
        currentSessionHasLocalAudioChunks = false
        sessionUsageSummary = .empty
        isChaptersExpanded = false
        warningBanner = nil
        silenceNudgeActive = false
        tingwuStatusNotice = nil
        replayMissingAINotice = nil
        confirmDeleteSessionId = nil
        renamingSessionId = nil
        renameSessionDraft = ""

        let defaultSlowEnabled = config.proactiveRadarEnabled && draftScenario.defaultSlowLaneEnabled
        let defaultPaused = !config.effectiveFastLaneEnabled(for: draftScenario) && !defaultSlowEnabled
        isSlowLaneEnabled = defaultSlowEnabled
        isSidebarPaused = defaultPaused
        aiEgressDisabled = draftAIEgressDisabled
        isAutoScrollEnabled = true

        reloadContextPack()
        await syncSessionAnchorsAndKnowledge(for: nil)
    }

    public func beginRenamingSession(_ session: SessionMetadata) {
        renamingSessionId = session.sessionId
        renameSessionDraft = session.title
        confirmDeleteSessionId = nil
    }

    public func cancelRenamingSession() {
        renamingSessionId = nil
        renameSessionDraft = ""
    }

    public func commitRenamingSession(_ sessionId: String) async {
        let trimmed = renameSessionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelRenamingSession()
            return
        }
        do {
            let updated = try await store.mutateSessionMetadata(sessionId: sessionId) { meta in
                meta.title = trimmed
            }
            if currentSession?.sessionId == sessionId {
                currentSession = updated
                sessionTitleDraft = updated.title
            }
            await refreshSessionHistory()
            cancelRenamingSession()
            showToast("已重命名为「\(trimmed)」", severity: .success)
        } catch {
            showToast("重命名失败：\(error.localizedDescription)", severity: .error)
        }
    }

    public func selectHistoricalSession(_ sessionId: String) async {
        guard !isSessionActive && !isReplaySimulating else {
            showToast("请先停止当前录制或演练，再切换历史会议", severity: .warning)
            return
        }

        do {
            let loaded = try await store.loadSession(sessionId: sessionId)
            guard !isSessionActive && !isReplaySimulating else {
                return
            }
            if secondScreenBoundSessionId != loaded.metadata.sessionId {
                await stopSecondScreenServerForSessionBoundary(reason: "已切换会议，手机第二屏已自动断开")
            }
            guard !isSessionActive && !isReplaySimulating else {
                return
            }
            // Preserve unsaved New Meeting Setup draft before switching into historical session view.
            captureCurrentNewSessionDraft()

            stopAudioPlaybackAndClearManifestCache()
            focusModeCardIndex = 0
            cancelInFlightSessionTasks()
            resetIncomingQuestionDetectorState()
            clearNotchTacticalTicker()
            highlightClearTask?.cancel()
            highlightClearTask = nil
            highlightedSequenceRange = nil
            scrollJumpRequest = nil
            clearSelection()

            currentSession = loaded.metadata
            closeSpeakerRenamePopover()
            closeTranscriptSearchBar()
            replaceTranscriptState(segments: loaded.segments, bookmarks: loaded.bookmarks)
            lastTingwuFinalEndOffsetByTrack = [:]
            enqueuedBackfillChunkIds = []
            sessionTitleDraft = loaded.metadata.title
            isSlowLaneEnabled = config.proactiveRadarEnabled && loaded.metadata.scenario.defaultSlowLaneEnabled
            isSidebarPaused = loaded.metadata.sidebarPaused
            aiEgressDisabled = loaded.metadata.aiEgressDisabled
            isChaptersExpanded = !loaded.metadata.chapters.isEmpty
            liveDraftCaptions = [:]
            dragSelectedTextSelection = nil
            followUpDraft = ""
            liveQACard = nil
            lastQARetryContext = nil
            selectedProviderTabByCard = [:]
            unreadCautionCardsCount = 0
            lastSummaryResult = nil
            lastSummarySessionId = nil
            warningBanner = nil
            silenceNudgeActive = false
            tingwuStatusNotice = nil
            replayMissingAINotice = nil
            confirmDeleteSessionId = nil
            renamingSessionId = nil
            renameSessionDraft = ""

            let segDuration = loaded.segments.map(\.endOffsetSec).max() ?? 0
            let wallDuration: TimeInterval
            if let endedAt = loaded.metadata.endedAt {
                wallDuration = max(0, endedAt.timeIntervalSince(loaded.metadata.startedAt))
            } else {
                wallDuration = 0
            }
            elapsedSeconds = max(segDuration, wallDuration)
            accumulatedActiveSeconds = elapsedSeconds

            clipboard.resetCursor(for: loaded.metadata.sessionId)
            askSessionHistory.reset(sessionId: loaded.metadata.sessionId)
            let loadedSummary = try? await store.loadSummary(sessionId: loaded.metadata.sessionId)
            guard currentSession?.sessionId == loaded.metadata.sessionId else { return }
            if let loadedSummary, !loadedSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                setCommittedSummaryMarkdown(loadedSummary)
                rightPaneTab = .summary
            } else {
                setCommittedSummaryMarkdown(nil)
                rightPaneTab = .cards
            }

            await loadSessionCardsAndUsage(sessionId: loaded.metadata.sessionId)
            await refreshCurrentSessionLocalChunksFlag()
            reloadContextPack()
            await syncSessionAnchorsAndKnowledge(for: loaded.metadata)
        } catch {
            showToast("加载历史会议失败：\(error.localizedDescription)", severity: .error)
        }
    }

    public func deleteHistoricalSession(_ sessionId: String) async {
        guard !(currentSession?.sessionId == sessionId && (isSessionActive || isReplaySimulating)) else {
            showToast("正在进行中的会议不能删除，请先停止", severity: .warning)
            return
        }

        let title = recentSessions.first(where: { $0.sessionId == sessionId })?.title
            ?? (currentSession?.sessionId == sessionId ? currentSession?.title : nil)
            ?? sessionId

        if audioPlayer.isActive && currentSession?.sessionId == sessionId {
            stopAudioPlaybackAndClearManifestCache()
        }

        do {
            try await store.deleteSession(sessionId: sessionId, moveToTrash: true)
        } catch {
            showToast("删除会议失败：\(error.localizedDescription)", severity: .error)
            return
        }

        let wasCurrent = (currentSession?.sessionId == sessionId)
        if secondScreenBoundSessionId == sessionId {
            await stopSecondScreenServerForSessionBoundary()
        }
        confirmDeleteSessionId = nil
        if renamingSessionId == sessionId {
            cancelRenamingSession()
        }
        await refreshSessionHistory()

        if wasCurrent && currentSession?.sessionId == sessionId && !isSessionActive && !isReplaySimulating {
            if let next = recentSessions.first {
                await selectHistoricalSession(next.sessionId)
            } else {
                await prepareNewSessionDraft()
            }
        }

        showToast("已将「\(title)」移至废纸篓", severity: .info)
    }

    public func revealSessionInFinder(_ sessionId: String) {
        guard SessionStore.isValidSessionId(sessionId) else {
            showToast("无效的会话 ID", severity: .error)
            return
        }
        let dir = store.baseDirectory
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(sessionId, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        } else {
            showToast("会话目录不存在", severity: .warning)
        }
    }

    public func revealAllSessionsInFinder() {
        let dir = store.baseDirectory.appendingPathComponent("sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    // MARK: - Local Audio Slice Playback (声文同步回听)

    func stopAudioPlaybackAndClearManifestCache() {
        audioPlayer.stop()
        cachedAudioManifestSessionId = nil
        cachedAudioManifestEntries = []
    }

    public func togglePlayback(for segment: TranscriptSegment) async {
        if audioPlayer.isActive && audioPlayer.playingSegmentId == segment.chunkId {
            audioPlayer.togglePlayPause()
            return
        }

        guard let session = currentSession else {
            showToast("原音已清理或归档，无法回听", severity: .warning)
            return
        }

        let sessionId = session.sessionId
        let canUseManifestCache = !isSessionActive && session.status == .ended
        let manifest: [AudioChunkManifestEntry]
        if canUseManifestCache && cachedAudioManifestSessionId == sessionId {
            manifest = cachedAudioManifestEntries
        } else {
            do {
                let loaded = try await store.loadAudioChunkManifest(sessionId: sessionId)
                guard currentSession?.sessionId == sessionId else { return }
                if !isSessionActive && currentSession?.status == .ended {
                    cachedAudioManifestSessionId = sessionId
                    cachedAudioManifestEntries = loaded
                } else if cachedAudioManifestSessionId == sessionId {
                    cachedAudioManifestSessionId = nil
                    cachedAudioManifestEntries = []
                }
                manifest = loaded
            } catch {
                guard currentSession?.sessionId == sessionId else { return }
                manifest = []
            }
        }

        let sessionDir = await store.sessionDirectory(for: sessionId)
        guard currentSession?.sessionId == sessionId else { return }
        guard let slice = AudioPlaybackSliceResolver.resolve(
            for: segment,
            sessionDirectory: sessionDir,
            manifest: manifest
        ) else {
            showToast("原音已清理或归档，无法回听", severity: .warning)
            return
        }

        let timestampLabel = MeetingCoding.formatClockTime(
            startedAt: session.startedAt,
            offsetSec: segment.startOffsetSec
        )
        do {
            try audioPlayer.play(
                slice: slice,
                segmentId: segment.chunkId,
                speakerDisplayName: segment.effectiveSpeakerDisplayName,
                timestampLabel: timestampLabel
            )
        } catch {
            showToast("音频回听失败：\(error.localizedDescription)", severity: .error)
        }
    }
}
