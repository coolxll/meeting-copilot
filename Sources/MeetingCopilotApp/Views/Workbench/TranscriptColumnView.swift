import AppKit
import SwiftUI
import MeetingCopilotCore

/// Left column of the split-pane Workbench:
/// - P0 warning / silence / expired-audio banners
/// - `⌥B` inline micro-bookmark bar
/// - Chronological transcript stream supporting BOTH Click/Shift+Click/Cmd+Click block selection
///   AND cross-paragraph text drag selection (`SelectableTranscriptTextView`)
/// - Card jump-back (`ScrollViewReader` + animated highlight border)
/// - Floating/docked Selection Action Bar with fast buttons & optional single-line follow-up input
public struct TranscriptColumnView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    @FocusState private var isBookmarkFocused: Bool
    @FocusState private var isSpeakerRenameFocused: Bool
    @FocusState private var isTranscriptSearchFocused: Bool

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            if coordinator.silenceNudgeActive {
                silenceNudgeBanner
            }
            if let warning = coordinator.warningBanner {
                warningBannerView(warning)
            }
            if !coordinator.expiredAudioCandidates.isEmpty && !coordinator.expiredAudioBannerDismissed {
                expiredAudioRetentionBanner
            }

            headerWithSpeakerChips
            Divider().overlay(Color.white.opacity(0.08))

            if coordinator.showTranscriptSearchBar {
                transcriptSearchBar
                Divider().overlay(Color.white.opacity(0.1))
            }

            if let notice = coordinator.tingwuStatusNotice,
               !coordinator.isTingwuStreamingActive,
               coordinator.isSessionActive {
                tingwuStatusNoticeStrip(notice)
                Divider().overlay(Color.white.opacity(0.08))
            }

            if let chapters = coordinator.currentSession?.chapters, !chapters.isEmpty {
                chaptersDisclosureBanner(chapters)
                Divider().overlay(Color.white.opacity(0.08))
            }

            if coordinator.showBookmarkBar {
                microBookmarkBar
                Divider().overlay(Color.white.opacity(0.1))
            }

            if coordinator.isTextSelectionMode {
                VStack(spacing: 0) {
                    if !recoverableSegmentsForCurrentSession.isEmpty {
                        textModeRecoverableStrip
                        Divider().overlay(Color.orange.opacity(0.22))
                    }

                    ZStack(alignment: .bottomTrailing) {
                        SelectableTranscriptTextView(
                            segments: coordinator.visibleSegments,
                            bookmarks: coordinator.bookmarks,
                            sessionStartedAt: coordinator.currentSession?.startedAt ?? Date(timeIntervalSince1970: 0),
                            transcriptRevision: coordinator.transcriptRevision,
                            preFilteredVisibleSegments: true,
                            preferPolished: !coordinator.showRawTranscript,
                            searchQuery: coordinator.showTranscriptSearchBar ? coordinator.transcriptSearchQuery : "",
                            isAutoScrollEnabled: coordinator.isAutoScrollEnabled,
                            scrollJumpRequest: coordinator.scrollJumpRequest,
                            highlightedSequenceRange: coordinator.highlightedSequenceRange,
                            selectionClearToken: coordinator.selectionClearToken,
                            onSelectionChanged: { selection in
                                coordinator.setDragTextSelection(selection)
                            },
                            onUserScrolledManually: {
                                coordinator.isAutoScrollEnabled = false
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if coordinator.visibleSegments.isEmpty
                            && coordinator.bookmarks.isEmpty
                            && coordinator.sortedLiveDraftCaptions.isEmpty {
                            emptyTranscriptPlaceholder
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                                .allowsHitTesting(false)
                        }

                        if !coordinator.isAutoScrollEnabled && !coordinator.visibleSegments.isEmpty {
                            Button {
                                coordinator.enableAutoScroll()
                            } label: {
                                Label("回到底部", systemImage: "arrow.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.blue.opacity(0.85), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(10)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !coordinator.sortedLiveDraftCaptions.isEmpty {
                        Divider().overlay(Color.white.opacity(0.08))
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(coordinator.sortedLiveDraftCaptions) { caption in
                                liveDraftCaptionRow(caption)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.18))
                    }
                }
            } else {
                blockSelectableTranscriptList
            }

            if coordinator.audioPlayer.isActive {
                Divider().overlay(Color.mint.opacity(0.28))
                audioMiniPlayerBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let selection = coordinator.currentSelection {
                Divider().overlay(Color.white.opacity(0.14))
                selectionActionBar(selection: selection)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: coordinator.hasSelection)
        .animation(.easeInOut(duration: 0.16), value: coordinator.audioPlayer.isActive)
        .onChange(of: coordinator.showBookmarkBar, initial: true) { _, shown in
            if shown {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if coordinator.showBookmarkBar {
                        isBookmarkFocused = true
                    }
                }
            } else {
                isBookmarkFocused = false
            }
        }
        .onChange(of: coordinator.transcriptSearchFocusRequestToken) { _, token in
            guard token > 0, coordinator.showTranscriptSearchBar else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if coordinator.showTranscriptSearchBar {
                    isTranscriptSearchFocused = true
                }
            }
        }
        .onChange(of: coordinator.showTranscriptSearchBar) { _, shown in
            if !shown {
                isTranscriptSearchFocused = false
            }
        }
        .onChange(of: coordinator.hasSelection) { _, hasSel in
            if hasSel {
                Task { await coordinator.refreshHerdrAgents(forceProbe: false) }
            }
        }
        .onChange(of: coordinator.showSpeakerRenamePopover) { _, shown in
            if shown {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if coordinator.showSpeakerRenamePopover {
                        isSpeakerRenameFocused = true
                    }
                }
            } else {
                isSpeakerRenameFocused = false
                coordinator.renameSpeakerAnchorSegmentId = nil
                coordinator.renameSpeakerAnchorChipId = nil
            }
        }
    }

    private func speakerRenameChipPopoverBinding(for chipId: String) -> Binding<Bool> {
        Binding(
            get: {
                coordinator.showSpeakerRenamePopover && coordinator.renameSpeakerAnchorChipId == chipId
            },
            set: { newValue in
                if !newValue && coordinator.renameSpeakerAnchorChipId == chipId {
                    coordinator.closeSpeakerRenamePopover()
                }
            }
        )
    }

    private func speakerRenameSegmentPopoverBinding(for chunkId: String) -> Binding<Bool> {
        Binding(
            get: {
                coordinator.showSpeakerRenamePopover && coordinator.renameSpeakerAnchorSegmentId == chunkId
            },
            set: { newValue in
                if !newValue && coordinator.renameSpeakerAnchorSegmentId == chunkId {
                    coordinator.closeSpeakerRenamePopover()
                }
            }
        )
    }

    private var recoverableSegmentsForCurrentSession: [TranscriptSegment] {
        coordinator.segments.filter { seg in
            seg.status == .failed
                || ((seg.status == .pending || seg.status == .transcribing) && !coordinator.isSessionActive)
        }
    }

    private var textModeRecoverableStrip: some View {
        let recoverable = recoverableSegmentsForCurrentSession
        let count = recoverable.count
        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.orange)

            if count == 1, let seg = recoverable.first {
                let startedAt = coordinator.currentSession?.startedAt ?? Date()
                let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: seg.startOffsetSec)
                let reason = seg.status == .failed
                    ? (seg.errorMessage ?? "网络异常")
                    : (seg.status == .pending ? "待补传片段" : "转写中断")
                Text("[\(clock)] 有 1 个片段转写失败/中断（\(reason)）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button("重试") {
                    Task { await coordinator.retrySegment(seg.chunkId) }
                }
                .font(.system(size: 9.5, weight: .semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            } else {
                Text("有 \(count) 个片段转写失败或中断（划词模式仅展示已完成句子）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button("重试全部") {
                    Task { await coordinator.retryFailedChunks() }
                }
                .font(.system(size: 9.5, weight: .semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Button("选块查看") {
                coordinator.toggleTextSelectionMode(false)
            }
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.75))
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5.5)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Sub-Header

    private var columnHeader: some View {
        HStack(spacing: 8) {
            Text("实时对话 (\(coordinator.visibleSegments.count))")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))

            if coordinator.isTingwuStreamingActive {
                HStack(spacing: 3.5) {
                    Circle()
                        .fill(Color.mint)
                        .frame(width: 5, height: 5)
                    Text(coordinator.effectiveASRStreamingBackend == .tingwuOpenAPI ? "听悟直连" : "听悟流式")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.mint)
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Color.mint.opacity(0.16), in: Capsule())
                .help(coordinator.tingwuStatusNotice ?? "千问听悟云流式已连接（600ms + 多人声纹）")
            }

            if coordinator.isEchoGuardEffective {
                Text("回声抑制")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.teal)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.teal.opacity(0.16), in: Capsule())
                    .help("已启用回声抑制，自动过滤扬声器串音")
            }

            // Dual Selection Mode Switcher: Block (Click / Shift / Cmd) vs Text Drag
            HStack(spacing: 2) {
                Button {
                    coordinator.toggleTextSelectionMode(false)
                } label: {
                    Text("选块模式")
                        .font(.system(size: 9.5, weight: !coordinator.isTextSelectionMode ? .semibold : .medium))
                        .foregroundStyle(!coordinator.isTextSelectionMode ? .white : .white.opacity(0.55))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(!coordinator.isTextSelectionMode ? Color.white.opacity(0.16) : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("点击 / Shift+点击 / Cmd+点击快速多选连续对话块")

                Button {
                    coordinator.toggleTextSelectionMode(true)
                } label: {
                    Text("划词模式")
                        .font(.system(size: 9.5, weight: coordinator.isTextSelectionMode ? .semibold : .medium))
                        .foregroundStyle(coordinator.isTextSelectionMode ? .white : .white.opacity(0.55))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(coordinator.isTextSelectionMode ? Color.blue.opacity(0.4) : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("自由跨段拖选任意字句并自动映射到精确句子锚点")
            }
            .padding(2)
            .background(Color.white.opacity(0.06), in: Capsule())

            Spacer(minLength: 4)

            if coordinator.recoverableChunksCount > 0 {
                Button {
                    Task { await coordinator.retryFailedChunks() }
                } label: {
                    Label("重试待补传 (\(coordinator.recoverableChunksCount))", systemImage: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if coordinator.showRawTranscript && coordinator.polishedSegmentsCount > 0 {
                Button {
                    coordinator.toggleShowRawTranscript()
                } label: {
                    Text("原文")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.7)
                        )
                }
                .buttonStyle(.plain)
                .help("当前显示 ASR 原文，点击切回 LLM 润色稿")
            }

            transcriptPolishMenu

            Button {
                if coordinator.showTranscriptSearchBar {
                    coordinator.closeTranscriptSearchBar()
                } else {
                    coordinator.openTranscriptSearchBar()
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(coordinator.showTranscriptSearchBar ? .cyan : .white.opacity(0.62))
                    .frame(width: 20, height: 20)
                    .background(
                        coordinator.showTranscriptSearchBar ? Color.cyan.opacity(0.18) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help("页内搜索逐字稿 (⌘F)")

            Button {
                if coordinator.isAutoScrollEnabled {
                    coordinator.isAutoScrollEnabled = false
                } else {
                    coordinator.enableAutoScroll()
                }
            } label: {
                Image(systemName: coordinator.isAutoScrollEnabled ? "arrow.down.to.line.circle.fill" : "pause.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(coordinator.isAutoScrollEnabled ? .cyan : .white.opacity(0.55))
            }
            .buttonStyle(.plain)
            .help(coordinator.isAutoScrollEnabled ? "自动滚动跟随中（点击暂停）" : "已暂停自动滚动（点击恢复）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var transcriptPolishMenu: some View {
        let isPolishing = coordinator.isPolishingTranscript
        let polishedCount = coordinator.polishedSegmentsCount
        let unpolishedCount = coordinator.unpolishedSegmentsCount
        let canPolish = coordinator.canPolishTranscript

        return Menu {
            if isPolishing {
                Button {
                    coordinator.stopTranscriptPolish()
                } label: {
                    Label(
                        "停止润色 (\(coordinator.polishProgressCompleted)/\(coordinator.polishProgressTotal))",
                        systemImage: "stop.circle"
                    )
                }
            } else {
                Button {
                    coordinator.polishCurrentSessionTranscript(forceRepolish: false)
                } label: {
                    Label("润色未处理片段 (\(unpolishedCount))", systemImage: "sparkles")
                }
                .disabled(unpolishedCount == 0 || !canPolish)
            }

            Button {
                coordinator.polishCurrentSessionTranscript(forceRepolish: true)
            } label: {
                Label("全部重新润色", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(isPolishing || !canPolish)

            Divider()

            if polishedCount > 0 {
                Button {
                    coordinator.toggleShowRawTranscript()
                } label: {
                    Label(
                        coordinator.showRawTranscript ? "切换为查看润色稿" : "切换为查看原文",
                        systemImage: coordinator.showRawTranscript ? "wand.and.stars" : "doc.plaintext"
                    )
                }
            }

            Button {
                coordinator.toggleAutoPolishTranscript()
            } label: {
                if coordinator.config.autoPolishTranscriptEnabled {
                    Label("会中自动润色", systemImage: "checkmark")
                } else {
                    Text("会中自动润色")
                }
            }

            if polishedCount > 0 {
                Divider()
                Button(role: .destructive) {
                    coordinator.clearCurrentSessionPolish()
                } label: {
                    Label("清除润色（还原原文）", systemImage: "trash")
                }
            }
        } label: {
            HStack(spacing: 4) {
                if isPolishing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.65)
                    Text("\(coordinator.polishProgressCompleted)/\(coordinator.polishProgressTotal)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.mint)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            polishedCount > 0 && !coordinator.showRawTranscript
                                ? .mint
                                : .white.opacity(0.62)
                        )
                }
            }
            .padding(.horizontal, isPolishing ? 6 : 0)
            .frame(minWidth: 20, minHeight: 20)
            .background(
                isPolishing
                    ? Color.mint.opacity(0.16)
                    : (polishedCount > 0 && !coordinator.showRawTranscript ? Color.mint.opacity(0.12) : Color.clear),
                in: Capsule()
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(
            isPolishing
                ? "正在润色逐字稿（\(coordinator.polishProgressCompleted)/\(coordinator.polishProgressTotal)）"
                : (polishedCount > 0
                    ? "LLM 逐字稿润色（已润色 \(polishedCount) 段）"
                    : "LLM 逐字稿润色")
        )
    }

    private var transcriptSearchBar: some View {
        let trimmedQuery = coordinator.transcriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = coordinator.transcriptSearchMatchingChunkIds
        let clampedIndex = matches.isEmpty ? 0 : max(0, min(coordinator.transcriptSearchMatchIndex, matches.count - 1))

        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))

            TextField(
                "搜索逐字稿或发言人…",
                text: Binding(
                    get: { coordinator.transcriptSearchQuery },
                    set: { newValue in
                        guard coordinator.transcriptSearchQuery != newValue else { return }
                        coordinator.transcriptSearchQuery = newValue
                        coordinator.onTranscriptSearchQueryChanged()
                    }
                )
            )
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(.white)
                .focused($isTranscriptSearchFocused)
                .onSubmit {
                    guard !isIMEComposing() else { return }
                    if NSEvent.modifierFlags.contains(.shift) {
                        coordinator.previousTranscriptSearchMatch()
                    } else {
                        coordinator.nextTranscriptSearchMatch()
                    }
                }
                .onExitCommand {
                    coordinator.closeTranscriptSearchBar()
                }

            if !trimmedQuery.isEmpty {
                Text(matches.isEmpty ? "无匹配" : "第 \(clampedIndex + 1) / \(matches.count) 处")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(matches.isEmpty ? Color.orange.opacity(0.9) : Color.white.opacity(0.7))
                    .fixedSize()
            }

            Button {
                coordinator.previousTranscriptSearchMatch()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(matches.isEmpty ? .white.opacity(0.28) : .white.opacity(0.82))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .help("上一处匹配 (⇧↩)")

            Button {
                coordinator.nextTranscriptSearchMatch()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(matches.isEmpty ? .white.opacity(0.28) : .white.opacity(0.82))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .help("下一处匹配 (↩)")

            Button {
                coordinator.closeTranscriptSearchBar()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("关闭搜索条 (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.cyan.opacity(0.08))
    }

    private struct SpeakerChipItem: Identifiable {
        let displayName: String
        let track: SpeakerTrack
        let colorSeedLabel: String?
        let rawSpeakerLabel: String
        let showRawDisambiguator: Bool
        var id: String { "\(track.rawValue):\(rawSpeakerLabel):\(displayName)" }
    }

    private var distinctSpeakerChips: [SpeakerChipItem] {
        var rawLabelsByDisplayName: [String: Set<String>] = [:]
        for seg in coordinator.visibleSegments {
            rawLabelsByDisplayName[seg.effectiveSpeakerDisplayName, default: []].insert(seg.effectiveRawSpeakerLabel)
        }

        var seen: Set<String> = []
        var items: [SpeakerChipItem] = []
        for seg in coordinator.visibleSegments {
            let displayName = seg.effectiveSpeakerDisplayName
            let rawLabel = seg.effectiveRawSpeakerLabel
            let stableKey = "\(seg.speaker.rawValue):\(rawLabel):\(displayName)"
            guard seen.insert(stableKey).inserted else { continue }
            let hasMultipleRawsForDisplay = (rawLabelsByDisplayName[displayName]?.count ?? 0) > 1
            items.append(
                SpeakerChipItem(
                    displayName: displayName,
                    track: seg.speaker,
                    colorSeedLabel: seg.speakerLabel,
                    rawSpeakerLabel: rawLabel,
                    showRawDisambiguator: hasMultipleRawsForDisplay && rawLabel != displayName
                )
            )
        }
        return items
    }

    private var headerWithSpeakerChips: some View {
        let chips = distinctSpeakerChips
        let showChips = !chips.isEmpty
        return VStack(spacing: 0) {
            columnHeader
            if showChips {
                Divider().overlay(Color.white.opacity(0.06))
                speakerChipsBar(chips)
            }
        }
    }

    private func speakerChipsBar(_ chips: [SpeakerChipItem]) -> some View {
        HStack(spacing: 6) {
            Text("发言人")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(chips) { chip in
                        let chipColor = SpeakerVisualStyle.swiftUIColor(
                            track: chip.track,
                            speakerLabel: chip.colorSeedLabel
                        )
                        Button {
                            coordinator.beginSpeakerRename(
                                forLabel: chip.displayName,
                                rawSpeakerLabel: chip.rawSpeakerLabel,
                                anchorChipId: chip.id
                            )
                        } label: {
                            HStack(spacing: 3.5) {
                                Text(chip.displayName)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .lineLimit(1)
                                if chip.showRawDisambiguator {
                                    Text("(\(chip.rawSpeakerLabel))")
                                        .font(.system(size: 8.5, weight: .medium))
                                        .opacity(0.72)
                                        .lineLimit(1)
                                }
                                Image(systemName: "pencil")
                                    .font(.system(size: 8))
                                    .opacity(0.75)
                            }
                            .foregroundStyle(chipColor)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(chipColor.opacity(0.15), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(chipColor.opacity(0.38), lineWidth: 0.65)
                            )
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: speakerRenameChipPopoverBinding(for: chip.id), arrowEdge: .bottom) {
                            speakerRenamePopoverContent
                        }
                        .help(
                            chip.rawSpeakerLabel != chip.displayName
                                ? "「\(chip.displayName)」（原声纹：\(chip.rawSpeakerLabel)）· 点击重命名或还原"
                                : "点击重命名原声纹「\(chip.rawSpeakerLabel)」"
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4.5)
        .background(Color.white.opacity(0.02))
    }

    private var speakerRenamePopoverContent: some View {
        let trimmedDraft = coordinator.renameSpeakerDraftName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let canCommit = !trimmedDraft.isEmpty
        let rawLabel = coordinator.renameSpeakerRawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetLabel = coordinator.renameSpeakerTargetLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSegmentAnchor = coordinator.renameSpeakerAnchorSegmentId != nil
        let isAliased = !rawLabel.isEmpty && rawLabel != targetLabel
        let effectiveScope: SpeakerRenameScope = hasSegmentAnchor ? coordinator.renameSpeakerScope : .allMatchingRawSpeaker
        let primaryButtonTitle: String = {
            switch effectiveScope {
            case .singleSegment:
                return "仅改当前段"
            case .fromSegmentForward:
                return "从此段起应用"
            case .allMatchingRawSpeaker:
                return "应用到该声纹全部"
            }
        }()

        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("重命名「\(targetLabel)」")
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if isAliased {
                    Text("原始声纹：\(rawLabel)（无损保留，可随时拆分或还原）")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !rawLabel.isEmpty {
                    Text("原始声纹：\(rawLabel)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            TextField("输入真实姓名（如 张总 / 架构师）", text: $coordinator.renameSpeakerDraftName)
                .textFieldStyle(.roundedBorder)
                .focused($isSpeakerRenameFocused)
                .onSubmit {
                    guard !isIMEComposing(), canCommit else { return }
                    coordinator.commitSpeakerRename()
                }
                .onExitCommand {
                    coordinator.closeSpeakerRenamePopover()
                }

            if hasSegmentAnchor {
                VStack(alignment: .leading, spacing: 5) {
                    Text("应用范围：")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(SpeakerRenameScope.allCases) { scope in
                            let isSelected = coordinator.renameSpeakerScope == scope
                            let count = coordinator.affectedSegmentCountForSpeakerRename(scope: scope)
                            Button {
                                coordinator.renameSpeakerScope = scope
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                        .font(.system(size: 11))
                                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                    Text(scope.displayName)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(count) 段")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text(effectiveScope.shortDescription)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                let allCount = coordinator.affectedSegmentCountForSpeakerRename(scope: .allMatchingRawSpeaker)
                Text("将作用于原始声纹「\(rawLabel)」本场全部 \(allCount) 段；若需按单句或时间段切分，请点击对应句子的发言人标签。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let meeting = coordinator.activeUpcomingCalendarMeeting,
               meeting.endDate > Date(),
               !meeting.attendeeNames.isEmpty {
                let attendees = meeting.attendeeNames
                VStack(alignment: .leading, spacing: 5) {
                    Text("日程参会人快选：")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(attendees, id: \.self) { attendee in
                                let isSelected = coordinator.renameSpeakerDraftName == attendee
                                Button {
                                    coordinator.renameSpeakerDraftName = attendee
                                } label: {
                                    Text(attendee)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                                        .padding(.horizontal, 7.5)
                                        .padding(.vertical, 3)
                                        .background(
                                            isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.14),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                if isAliased {
                    Button("还原原声纹") {
                        coordinator.restoreSpeakerToRawLabel()
                    }
                    .controlSize(.small)
                    .help("按当前所选范围还原为原始声纹标签「\(rawLabel)」")
                }
                Spacer()
                Button("取消") {
                    coordinator.closeSpeakerRenamePopover()
                }
                .controlSize(.small)

                Button(primaryButtonTitle) {
                    coordinator.commitSpeakerRename()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(!canCommit)
            }
        }
        .padding(14)
        .frame(width: 332)
        .onExitCommand {
            coordinator.closeSpeakerRenamePopover()
        }
    }

    // MARK: - Block-Selectable Chronological Transcript (`LazyVStack` + `ScrollViewReader`)

    private var timelineItems: [TranscriptTimelineItem] {
        coordinator.cachedTimelineItems
    }

    private var scrollToken: String {
        let items = coordinator.cachedTimelineItems
        let lastSeg = coordinator.visibleSegments.last
        let lastBm = coordinator.bookmarks.last
        let draftSig = coordinator.sortedLiveDraftCaptions
            .map { "\($0.track.rawValue):\($0.text.count)" }
            .joined(separator: ",")
        return "\(items.count):\(coordinator.visibleSegments.count):\(lastSeg?.chunkId ?? ""):\(lastSeg?.text.count ?? 0):\(lastBm?.id ?? ""):\(draftSig)"
    }

    private struct BlockScrollMetrics: Equatable, Sendable {
        let offsetY: Int
        let contentHeight: Int
        let containerHeight: Int

        var isScrollable: Bool {
            contentHeight > containerHeight + 12
        }

        var distanceFromBottom: Int {
            max(0, contentHeight - (offsetY + containerHeight))
        }
    }

    private func handleBlockScrollMetricsChange(old: BlockScrollMetrics, new: BlockScrollMetrics) {
        guard new.isScrollable else { return }
        let now = Date()
        if new.offsetY < old.offsetY - 2 && new.distanceFromBottom > 28 {
            if coordinator.isAutoScrollEnabled && now >= coordinator.suppressAutoDisableUntil {
                coordinator.isAutoScrollEnabled = false
            }
        } else if new.offsetY > old.offsetY + 2 && new.distanceFromBottom <= 16 {
            if !coordinator.isAutoScrollEnabled && now >= coordinator.suppressAutoResumeUntil {
                coordinator.isAutoScrollEnabled = true
            }
        }
    }

    @ViewBuilder
    private func blockTranscriptScrollContainer<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        if #available(macOS 15.0, *) {
            ScrollView {
                content()
            }
            .onScrollGeometryChange(for: BlockScrollMetrics.self) { geometry in
                BlockScrollMetrics(
                    offsetY: Int(geometry.visibleRect.minY.rounded()),
                    contentHeight: Int(geometry.contentSize.height.rounded()),
                    containerHeight: Int(geometry.visibleRect.height.rounded())
                )
            } action: { oldValue, newValue in
                handleBlockScrollMetricsChange(old: oldValue, new: newValue)
            }
        } else {
            ScrollView {
                content()
                    .background(
                        BlockScrollViewObserver(
                            onUserScrolledUp: {
                                if coordinator.isAutoScrollEnabled && Date() >= coordinator.suppressAutoDisableUntil {
                                    coordinator.isAutoScrollEnabled = false
                                }
                            },
                            onUserReachedBottom: {
                                if !coordinator.isAutoScrollEnabled && Date() >= coordinator.suppressAutoResumeUntil {
                                    coordinator.isAutoScrollEnabled = true
                                }
                            }
                        )
                    )
            }
        }
    }

    private var blockSelectableTranscriptList: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                blockTranscriptScrollContainer {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if timelineItems.isEmpty && coordinator.sortedLiveDraftCaptions.isEmpty {
                            emptyTranscriptPlaceholder
                        } else {
                            ForEach(timelineItems) { item in
                                switch item {
                                case .segment(let seg):
                                    segmentRow(seg)
                                        .id("seg_\(seg.chunkId)")
                                case .bookmark(let bm):
                                    bookmarkRow(bm)
                                        .id("bm_\(bm.id)")
                                }
                            }
                            ForEach(coordinator.sortedLiveDraftCaptions) { caption in
                                liveDraftCaptionRow(caption)
                                    .id("draft_\(caption.track.rawValue)")
                            }
                        }
                        Color.clear.frame(height: 1).id("transcript_bottom_anchor")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .onChange(of: scrollToken) { _, _ in
                    if coordinator.isAutoScrollEnabled {
                        coordinator.suppressAutoDisableUntil = Date().addingTimeInterval(0.35)
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo("transcript_bottom_anchor", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: coordinator.scrollJumpRequest) { _, request in
                    guard let request else { return }
                    let targetId: String?
                    if let cid = request.chunkId {
                        targetId = "seg_\(cid)"
                    } else if let seg = coordinator.visibleSegments.first(where: { $0.sequence >= request.sequenceStart }) {
                        targetId = "seg_\(seg.chunkId)"
                    } else {
                        targetId = nil
                    }
                    if let targetId {
                        coordinator.suppressAutoResumeUntil = Date().addingTimeInterval(0.45)
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(targetId, anchor: .center)
                        }
                    }
                }

                if !coordinator.isAutoScrollEnabled && !timelineItems.isEmpty {
                    Button {
                        coordinator.suppressAutoDisableUntil = Date().addingTimeInterval(0.35)
                        coordinator.enableAutoScroll()
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("transcript_bottom_anchor", anchor: .bottom)
                        }
                    } label: {
                        Label("回到底部", systemImage: "arrow.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.blue.opacity(0.85), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                }
            }
        }
    }

    @ViewBuilder
    private var emptyTranscriptPlaceholder: some View {
        switch coordinator.workbenchSessionMode {
        case .newDraft:
            // `.newDraft` renders `NewMeetingSetupView` in `WorkbenchView`.
            EmptyView()

        case .live:
            let hasMeSignal = coordinator.meLevel > 0.015
            let hasRemoteSignal = coordinator.remoteLevel > 0.015
            let hasActiveSignal = coordinator.isRecording && (hasMeSignal || hasRemoteSignal)
            let liveTitle: String = {
                if coordinator.isPaused {
                    return "录制已暂停 · 点击顶部「继续」恢复转写"
                }
                if hasMeSignal && hasRemoteSignal {
                    return "正在收音（我 + 对方），实时转写中…"
                }
                if hasMeSignal {
                    return "正在收音（我），实时转写中…"
                }
                if hasRemoteSignal {
                    return "正在收音（对方），实时转写中…"
                }
                return "正在监听音频输入，说话后即出实时字幕…"
            }()
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(
                            coordinator.isPaused
                                ? Color.orange.opacity(0.85)
                                : (hasActiveSignal ? Color.mint : Color.white.opacity(0.32))
                        )
                        .frame(width: 7, height: 7)
                    Text(liveTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hasActiveSignal ? .white.opacity(0.85) : .white.opacity(0.62))
                }
                Text("点击 / Shift+点击选中对话块，或切换「划词模式」跨段拖选，即可一键提问或直抛 Agent。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.38))
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 52)
            .padding(.horizontal, 16)

        case .archivedHistory:
            VStack(spacing: 6) {
                Text("该历史会议暂无转写内容")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                Text("可点击顶部「+ 新会议」开始新的录制，或在左侧会话列表中切换其他记录。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.38))
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 52)
            .padding(.horizontal, 16)
        }
    }

    private func highlightedSegmentText(
        _ text: String,
        query: String,
        isActiveMatch: Bool
    ) -> AttributedString {
        var attributed = AttributedString(text)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attributed }

        let highlightColor: Color = isActiveMatch
            ? Color.orange.opacity(0.55)
            : Color.yellow.opacity(0.28)
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(
                of: trimmed,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex
              ) {
            if let attrRange = Range(range, in: attributed) {
                attributed[attrRange].backgroundColor = highlightColor
            }
            searchStart = range.upperBound
        }
        return attributed
    }

    private func segmentRow(_ seg: TranscriptSegment) -> some View {
        let startedAt = coordinator.currentSession?.startedAt ?? Date()
        let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: seg.startOffsetSec)
        let speakerColor = SpeakerVisualStyle.swiftUIColor(track: seg.speaker, speakerLabel: seg.speakerLabel)
        let isSelected = coordinator.selectedSegmentIds.contains(seg.chunkId)
        let isJumpHighlighted = coordinator.highlightedSequenceRange?.contains(seg.sequence) == true
        let activeSearchQuery = coordinator.showTranscriptSearchBar
            ? coordinator.transcriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let isActiveSearchMatch = !activeSearchQuery.isEmpty
            && coordinator.activeTranscriptSearchMatchChunkId == seg.chunkId
        let isHovered = coordinator.hoveredTranscriptSegmentId == seg.chunkId
        let isPlayingThisSegment = coordinator.audioPlayer.isActive
            && coordinator.audioPlayer.playingSegmentId == seg.chunkId
        let isActivelyPlayingThisSegment = isPlayingThisSegment && coordinator.audioPlayer.isPlaying
        let canPlayAudio = coordinator.currentSessionHasLocalAudioChunks || isPlayingThisSegment
        let canQuickCopy = seg.status != .failed
            && seg.status != .transcribing
            && !(seg.status == .pending && !coordinator.isSessionActive)
            && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let rowFill: Color = isJumpHighlighted
            ? Color.orange.opacity(0.22)
            : (isPlayingThisSegment
                ? Color.mint.opacity(0.14)
                : (isSelected
                    ? Color.cyan.opacity(0.16)
                    : (isActiveSearchMatch ? Color.yellow.opacity(0.1) : Color.white.opacity(0.02))))
        let rowStroke: Color = isJumpHighlighted
            ? Color.orange.opacity(0.85)
            : (isPlayingThisSegment
                ? Color.mint.opacity(0.68)
                : (isSelected
                    ? Color.cyan.opacity(0.65)
                    : (isActiveSearchMatch ? Color.yellow.opacity(0.55) : Color.clear)))

        return HStack(alignment: .top, spacing: 7) {
            HStack(spacing: 2.5) {
                Text(clock)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                if seg.isPolished && !coordinator.showRawTranscript {
                    Image(systemName: "sparkle")
                        .font(.system(size: 6.5, weight: .semibold))
                        .foregroundStyle(.mint.opacity(0.85))
                        .help("已 LLM 润色\n原文：\(seg.text)")
                }
            }
            .frame(width: 42, alignment: .leading)
            .padding(.top, 1.5)

            Button {
                coordinator.beginSpeakerRename(
                    forLabel: seg.effectiveSpeakerDisplayName,
                    rawSpeakerLabel: seg.effectiveRawSpeakerLabel,
                    anchorSegmentId: seg.chunkId
                )
            } label: {
                Text(seg.effectiveSpeakerDisplayName)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(speakerColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(speakerColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .buttonStyle(.plain)
            .popover(isPresented: speakerRenameSegmentPopoverBinding(for: seg.chunkId), arrowEdge: .bottom) {
                speakerRenamePopoverContent
            }
            .help(
                seg.hasCustomSpeakerOverride
                    ? "「\(seg.effectiveSpeakerDisplayName)」（原声纹：\(seg.effectiveRawSpeakerLabel)）· 点击重命名/切分/还原"
                    : "点击重命名或按此段切分「\(seg.effectiveSpeakerDisplayName)」"
            )

            segmentRowBody(seg, activeSearchQuery: activeSearchQuery, isActiveSearchMatch: isActiveSearchMatch)

            if canPlayAudio {
                Button {
                    Task { await coordinator.togglePlayback(for: seg) }
                } label: {
                    Image(systemName: isActivelyPlayingThisSegment ? "pause.fill" : "play.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isPlayingThisSegment ? Color.mint : Color.white.opacity(0.75))
                        .frame(width: 20, height: 20)
                        .background(
                            isPlayingThisSegment ? Color.mint.opacity(0.2) : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .opacity((isHovered || isPlayingThisSegment) ? 1 : 0)
                .allowsHitTesting(isHovered || isPlayingThisSegment)
                .help(isActivelyPlayingThisSegment ? "暂停回听" : "回听本句原音")
            }

            if canQuickCopy {
                Button {
                    coordinator.copyTranscriptSegment(seg, includeMetadata: false)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 20, height: 20)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .help("复制本句原文")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(rowFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(rowStroke, lineWidth: isJumpHighlighted ? 1.4 : 0.9)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                coordinator.hoveredTranscriptSegmentId = seg.chunkId
            } else if coordinator.hoveredTranscriptSegmentId == seg.chunkId {
                coordinator.hoveredTranscriptSegmentId = nil
            }
        }
        .onTapGesture {
            guard seg.isVisibleInTranscript else { return }
            let flags = NSEvent.modifierFlags
            coordinator.handleSegmentClick(
                seg,
                isShift: flags.contains(.shift),
                isCommand: flags.contains(.command)
            )
        }
        .contextMenu {
            if canPlayAudio {
                Button {
                    Task { await coordinator.togglePlayback(for: seg) }
                } label: {
                    Label(
                        isActivelyPlayingThisSegment ? "暂停回听" : "回听本句原音",
                        systemImage: isActivelyPlayingThisSegment ? "pause.fill" : "play.fill"
                    )
                }
                Divider()
            }
            if canQuickCopy {
                Button {
                    coordinator.copyTranscriptSegment(seg, includeMetadata: false)
                } label: {
                    Label("复制本句原文", systemImage: "doc.on.doc")
                }
                Button {
                    coordinator.copyTranscriptSegment(seg, includeMetadata: true)
                } label: {
                    Label("复制（含时间戳与说话人）", systemImage: "doc.on.clipboard")
                }
                Divider()
            }
            Button {
                coordinator.beginSpeakerRename(
                    forLabel: seg.effectiveSpeakerDisplayName,
                    rawSpeakerLabel: seg.effectiveRawSpeakerLabel,
                    anchorSegmentId: seg.chunkId
                )
            } label: {
                Label("重命名 / 切分发言人「\(seg.effectiveSpeakerDisplayName)」…", systemImage: "person.text.rectangle")
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isJumpHighlighted)
        .animation(.easeInOut(duration: 0.14), value: isPlayingThisSegment)
        .animation(.easeInOut(duration: 0.12), value: isSelected)
    }

    // MARK: - Local Audio Slice Mini Player Bar

    private var audioMiniPlayerBar: some View {
        let player = coordinator.audioPlayer
        let duration = max(0.1, player.durationSec)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.mint)
                    Text(player.speakerDisplayName.isEmpty ? "原音回听" : player.speakerDisplayName)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.mint)
                        .lineLimit(1)
                    if !player.segmentTimestampLabel.isEmpty {
                        Text(player.segmentTimestampLabel)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.mint.opacity(0.14), in: Capsule())

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Color.mint.opacity(0.75), in: Circle())
                }
                .buttonStyle(.plain)
                .help(player.isPlaying ? "暂停" : "播放")

                Button {
                    player.skip(by: -5)
                } label: {
                    Image(systemName: "gobackward.5")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("后退 5 秒")

                Slider(
                    value: Binding(
                        get: { min(max(0, player.currentTimeSec), duration) },
                        set: { player.seek(to: $0) }
                    ),
                    in: 0...duration
                )
                .controlSize(.mini)
                .tint(.mint)
                .frame(minWidth: 60)

                Text("\(SessionAudioPlayer.formatShortTime(player.currentTimeSec))/\(SessionAudioPlayer.formatShortTime(player.durationSec))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.68))
                    .fixedSize()

                Button {
                    player.skip(by: 5)
                } label: {
                    Image(systemName: "goforward.5")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("前进 5 秒")

                Button {
                    player.cyclePlaybackRate()
                } label: {
                    Text(player.playbackRateLabel)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("切换倍速（1.0x / 1.5x / 2.0x）")

                Button {
                    player.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help("关闭回听并释放音频")
            }

            if let notice = player.statusNotice, !notice.isEmpty {
                Text(notice)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.32))
    }

    @ViewBuilder
    private func segmentRowBody(
        _ seg: TranscriptSegment,
        activeSearchQuery: String,
        isActiveSearchMatch: Bool
    ) -> some View {
        if seg.status == .failed {
            HStack(spacing: 6) {
                Text("转写失败：\(seg.errorMessage ?? "网络异常")")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重试") {
                    Task { await coordinator.retrySegment(seg.chunkId) }
                }
                .font(.system(size: 10, weight: .semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        } else if (seg.status == .pending || seg.status == .transcribing) && !coordinator.isSessionActive {
            HStack(spacing: 6) {
                Text(seg.status == .pending ? "待补传片段（未完成转写）" : "转写中断 / 待补传")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange.opacity(0.92))
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重试") {
                    Task { await coordinator.retrySegment(seg.chunkId) }
                }
                .font(.system(size: 10, weight: .semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        } else if seg.status == .transcribing {
            Text("转写中…")
                .font(.system(size: 11))
                .italic()
                .foregroundStyle(.white.opacity(0.5))
        } else {
            let displayBody = seg.displayText(preferPolished: !coordinator.showRawTranscript)
            Text(highlightedSegmentText(displayBody, query: activeSearchQuery, isActiveMatch: isActiveSearchMatch))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.92))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func bookmarkRow(_ bm: Bookmark) -> some View {
        let startedAt = coordinator.currentSession?.startedAt ?? Date()
        let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: bm.offsetSec)
        return HStack(spacing: 6) {
            Text(clock)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.yellow.opacity(0.85))
                .frame(width: 34, alignment: .leading)

            Image(systemName: "bookmark.fill")
                .font(.system(size: 10))
                .foregroundStyle(.yellow)

            Text(bm.note)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.yellow)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    // MARK: - Selection Action Bar (Fast Buttons + Single-Line Optional Follow-Up Input)

    private func selectionActionBar(selection: TranscriptSelection) -> some View {
        let seqLabel = selection.sequenceStart == selection.sequenceEnd
            ? "第 \(selection.sequenceStart) 句"
            : "第 \(selection.sequenceStart)–\(selection.sequenceEnd) 句"
        let preview = selection.selectedText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 7) {
            // Selection summary + Clear
            HStack(spacing: 6) {
                Image(systemName: "text.quote")
                    .font(.system(size: 10))
                    .foregroundStyle(.cyan)
                Text("已选\(seqLabel) · \(selection.selectedText.count)字")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.cyan)
                Text(preview)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button {
                    coordinator.clearSelection()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(minWidth: 18, minHeight: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("取消选中 (Esc)")
            }

            // Fast action buttons row 1: AI Actions + Agent Handoffs
            HStack(spacing: 5) {
                fastActionButton(
                    title: SelectionAction.explain.title,
                    icon: "book.closed",
                    tint: .blue
                ) {
                    Task { await coordinator.performSelectionAction(.explain) }
                }
                .disabled(coordinator.isCopilotRequestInFlight)

                fastActionButton(
                    title: SelectionAction.findRisks.title,
                    icon: "exclamationmark.shield",
                    tint: .orange
                ) {
                    Task { await coordinator.performSelectionAction(.findRisks) }
                }
                .disabled(coordinator.isCopilotRequestInFlight)

                let primaryUsesClipboard = coordinator.primaryAskAIButtonTitle == "复制带上下文"
                fastActionButton(
                    title: coordinator.primaryAskAIButtonTitle,
                    icon: primaryUsesClipboard
                        ? "doc.on.clipboard"
                        : (coordinator.primaryLoggedInWebProvider != nil ? "globe" : "sparkles"),
                    tint: primaryUsesClipboard
                        ? .gray
                        : (coordinator.primaryLoggedInWebProvider != nil ? .mint : .purple)
                ) {
                    Task { await coordinator.performSelectionAction(.askAI) }
                }
                .disabled(coordinator.isCopilotRequestInFlight)

                Spacer(minLength: 2)
            }

            // Fast action buttons row 2: Local Agent Handoffs + Clipboard
            HStack(spacing: 5) {
                fastActionButton(
                    title: SelectionAction.handoffAgy.title,
                    icon: "terminal",
                    tint: .indigo
                ) {
                    Task { await coordinator.dispatchSelectionToAgy() }
                }
                .disabled(coordinator.isDispatchingHandoff)
                .help("写入 handoffs/*.md 并在 Herdr/终端新窗格启动 agy -i（自动带入绑定目录）")

                // Split button: Primary tap -> new Herdr pane with default terminal CLI; Dropdown -> existing Herdr panes
                HStack(spacing: 0) {
                    Button {
                        Task { await coordinator.dispatchSelectionToNewTerminalAgent() }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "apple.terminal")
                                .font(.system(size: 9.5))
                            Text("丢给终端 Agent")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.leading, 7)
                        .padding(.trailing, 5)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .disabled(coordinator.isDispatchingHandoff)
                    .help("新开 Herdr 窗格启动默认终端 Agent（\(coordinator.config.defaultTerminalAgent.displayName)）")

                    Divider()
                        .frame(height: 14)
                        .overlay(Color.white.opacity(0.25))

                    Menu {
                        Button {
                            Task { await coordinator.dispatchSelectionToNewTerminalAgent() }
                        } label: {
                            Label("新开窗格（\(coordinator.config.defaultTerminalAgent.displayName)）", systemImage: "plus.rectangle.on.rectangle")
                        }

                        Menu("新开其他 CLI 窗格") {
                            ForEach(TerminalAgentKind.allCases) { kind in
                                Button(kind.displayName) {
                                    Task { await coordinator.dispatchSelectionToNewTerminalAgent(kind: kind) }
                                }
                            }
                        }

                        Divider()

                        if !coordinator.herdrAvailable {
                            Text("Herdr 未运行（将自动回落 Terminal .command）")
                        } else if coordinator.activeHerdrAgents.isEmpty {
                            Text("当前无活跃 Herdr Agent 窗格")
                        } else {
                            Section("发送到活跃 Herdr Agent 窗格") {
                                ForEach(coordinator.activeHerdrAgents) { agent in
                                    Button(agent.displayLabel) {
                                        Task { await coordinator.dispatchSelectionToExistingHerdrAgent(agent) }
                                    }
                                }
                            }
                        }

                        Divider()

                        Button {
                            Task { await coordinator.refreshHerdrAgents(forceProbe: true) }
                        } label: {
                            Label("刷新 Herdr 窗格列表", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                .background(Color.teal.opacity(0.28), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.teal.opacity(0.55), lineWidth: 0.7)
                )

                fastActionButton(
                    title: SelectionAction.copyWithContext.title,
                    icon: "doc.on.clipboard",
                    tint: .gray
                ) {
                    Task { await coordinator.copySelectionWithContext() }
                }

                Spacer(minLength: 2)
            }

            // Single-line optional follow-up input (Return sends immediately)
            HStack(spacing: 6) {
                TextField("补充追问（留空直接发送，Esc 取消选中）…", text: $coordinator.followUpDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .onSubmit {
                        guard !isIMEComposing() else { return }
                        Task { await coordinator.performSelectionAction(.askAI) }
                    }
                    .onExitCommand {
                        coordinator.clearSelection()
                    }

                Button {
                    Task { await coordinator.performSelectionAction(.askAI) }
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(coordinator.isCopilotRequestInFlight ? .white.opacity(0.35) : .cyan)
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(coordinator.isCopilotRequestInFlight)
                .help("发送追问（回车也可直接发送）")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7)
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 0.96)))
        .onExitCommand {
            coordinator.clearSelection()
        }
    }

    private func fastActionButton(
        title: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5))
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 4)
            .background(tint.opacity(0.28), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(tint.opacity(0.55), lineWidth: 0.7)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Inline Micro-Bookmark Bar (⌥B)

    private var microBookmarkBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "bookmark.fill")
                .font(.system(size: 11))
                .foregroundStyle(.yellow)

            TextField("输入 3 个词或直接回车打红旗（Esc 收起）…", text: $coordinator.bookmarkDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.white)
                .focused($isBookmarkFocused)
                .onSubmit {
                    guard !isIMEComposing() else { return }
                    Task { await coordinator.submitBookmark() }
                }
                .onExitCommand {
                    isBookmarkFocused = false
                    coordinator.toggleBookmarkBar()
                }

            Button("标记") {
                Task { await coordinator.submitBookmark() }
            }
            .font(.system(size: 10, weight: .semibold))
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
            .controlSize(.mini)

            Button {
                isBookmarkFocused = false
                coordinator.toggleBookmarkBar()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("收起微书签输入栏 (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.yellow.opacity(0.1))
        .onExitCommand {
            isBookmarkFocused = false
            coordinator.toggleBookmarkBar()
        }
    }

    // MARK: - Warning Banners (P0 Reliability & Post-Meeting Audio Retention)

    private var silenceNudgeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12))
            Text("双轨已持续静音，会议是否已结束？")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
            Spacer()
            Button("结束录制") {
                Task { await coordinator.stopSession() }
            }
            .font(.system(size: 10, weight: .semibold))
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.mini)

            Button("继续") {
                coordinator.snoozeSilenceNudge()
            }
            .font(.system(size: 10))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.18))
    }

    private func warningBannerView(_ warning: AudioCaptureWarning) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .font(.system(size: 11))
                .padding(.top, 2)

            Text(warning.message)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if case .systemAudioZeroSignal = warning {
                Button("切至 SCK") {
                    Task { await coordinator.switchToScreenCaptureKit() }
                }
                .font(.system(size: 10, weight: .semibold))
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .controlSize(.mini)
            } else if case .microphoneZeroSignal = warning {
                Button("检查麦克风") {
                    coordinator.selectedSettingsTab = .audioAndASR
                    onOpenSettings()
                }
                .font(.system(size: 10, weight: .semibold))
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)
            } else if case .asrServiceUnavailable = warning {
                Button("前往设置") {
                    coordinator.selectedSettingsTab = .audioAndASR
                    onOpenSettings()
                }
                .font(.system(size: 10, weight: .semibold))
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .controlSize(.mini)
            }

            Button {
                coordinator.dismissWarningBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.yellow.opacity(0.16))
    }

    private var expiredAudioRetentionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.timemachine")
                .foregroundStyle(.cyan)
                .font(.system(size: 11))

            Text("本机有 \(coordinator.expiredAudioCandidates.count) 场超过 \(coordinator.config.audioRetentionDays) 天的音频可清理/云归档（\(coordinator.formattedExpiredAudioSize)）")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            Button("去处理") {
                coordinator.selectedSettingsTab = .storageAndPrivacy
                onOpenSettings()
            }
            .font(.system(size: 10, weight: .semibold))
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .controlSize(.mini)

            Button {
                coordinator.expiredAudioBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.cyan.opacity(0.14))
    }

    // MARK: - v1.4 Live Draft Caption Row, Chapters Banner & Tingwu Status Notice

    private func liveDraftCaptionRow(_ caption: LiveDraftCaption) -> some View {
        let speakerColor = SpeakerVisualStyle.swiftUIColor(
            track: caption.track,
            speakerLabel: caption.speakerLabel
        )
        return HStack(alignment: .top, spacing: 6) {
            TimelineView(.periodic(from: .now, by: 0.65)) { context in
                let isBright = Int(context.date.timeIntervalSinceReferenceDate / 0.65).isMultiple(of: 2)
                Text("●")
                    .font(.system(size: 8.5))
                    .foregroundStyle(Color.mint.opacity(isBright ? 0.95 : 0.35))
                    .padding(.top, 2.5)
            }

            Text("[实时] \(caption.effectiveSpeakerDisplayName)：\(caption.text)")
                .font(.system(size: 11.5))
                .italic()
                .foregroundStyle(speakerColor.opacity(0.95))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(speakerColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(speakerColor.opacity(0.32), style: StrokeStyle(lineWidth: 0.8, dash: [3, 2]))
        )
    }

    private func chaptersDisclosureBanner(_ chapters: [MeetingChapter]) -> some View {
        let startedAt = coordinator.currentSession?.startedAt ?? Date()
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                coordinator.isChaptersExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: coordinator.isChaptersExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 10)

                    Image(systemName: "list.bullet.rectangle.portrait")
                        .font(.system(size: 10))
                        .foregroundStyle(.cyan)

                    Text("章节速览（\(chapters.count)）")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))

                    if coordinator.currentSession?.offlineRefinedAt != nil {
                        Text("离线精转")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.mint)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.mint.opacity(0.16), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    Text(coordinator.isChaptersExpanded ? "收起" : "展开跳转")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if coordinator.isChaptersExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(chapters) { chapter in
                            let clock = MeetingCoding.formatClockTime(
                                startedAt: startedAt,
                                offsetSec: Double(chapter.startMs) / 1000.0
                            )
                            Button {
                                coordinator.jumpToChapter(chapter)
                            } label: {
                                HStack(alignment: .top, spacing: 7) {
                                    Text(clock)
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.cyan)
                                        .padding(.top, 1)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(chapter.headline.isEmpty ? "未命名章节" : chapter.headline)
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .lineLimit(1)

                                        if !chapter.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            && chapter.summary != chapter.headline {
                                            Text(chapter.summary)
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(.white.opacity(0.6))
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4.5)
                                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 7)
                }
                .frame(maxHeight: 144)
            }
        }
        .background(Color.indigo.opacity(0.11))
    }

    private func tingwuStatusNoticeStrip(_ notice: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
            Text(notice)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .help(notice)
            Spacer(minLength: 4)
            Button {
                coordinator.tingwuStatusNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.12))
    }
}

/// macOS 14 fallback observer for SwiftUI `ScrollView`'s backing `NSScrollView`, detecting
/// trackpad / mouse-wheel / scrollbar movement away from or back to bottom.
private struct BlockScrollViewObserver: NSViewRepresentable {
    let onUserScrolledUp: @MainActor () -> Void
    let onUserReachedBottom: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onUserScrolledUp: onUserScrolledUp,
            onUserReachedBottom: onUserReachedBottom
        )
    }

    func makeNSView(context: Context) -> ObserverHostView {
        let view = ObserverHostView()
        let coordinator = context.coordinator
        view.onAttach = { [weak coordinator] host in
            coordinator?.attach(to: host.enclosingScrollView)
        }
        return view
    }

    func updateNSView(_ nsView: ObserverHostView, context: Context) {
        context.coordinator.onUserScrolledUp = onUserScrolledUp
        context.coordinator.onUserReachedBottom = onUserReachedBottom
        if let scrollView = nsView.enclosingScrollView {
            context.coordinator.attach(to: scrollView)
        }
    }

    static func dismantleNSView(_ nsView: ObserverHostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ObserverHostView: NSView {
        var onAttach: (@MainActor (NSView) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onAttach?(self)
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            onAttach?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onUserScrolledUp: @MainActor () -> Void
        var onUserReachedBottom: @MainActor () -> Void
        private weak var observedScrollView: NSScrollView?
        private var boundsObserver: NSObjectProtocol?
        private var lastOffsetFromTop: CGFloat?

        init(
            onUserScrolledUp: @escaping @MainActor () -> Void,
            onUserReachedBottom: @escaping @MainActor () -> Void
        ) {
            self.onUserScrolledUp = onUserScrolledUp
            self.onUserReachedBottom = onUserReachedBottom
        }

        func attach(to scrollView: NSScrollView?) {
            guard let scrollView else { return }
            guard observedScrollView !== scrollView else { return }
            detach()
            observedScrollView = scrollView
            scrollView.contentView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsChanged()
                }
            }
        }

        func detach() {
            if let observer = boundsObserver {
                NotificationCenter.default.removeObserver(observer)
                boundsObserver = nil
            }
            observedScrollView = nil
            lastOffsetFromTop = nil
        }

        private func handleBoundsChanged() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            let visibleRect = scrollView.contentView.documentVisibleRect
            let docHeight = docView.bounds.height
            guard docHeight > visibleRect.height + 12 else { return }

            let offsetFromTop: CGFloat = docView.isFlipped
                ? visibleRect.minY
                : max(0, docHeight - visibleRect.maxY)
            let distanceFromBottom = max(0, docHeight - (offsetFromTop + visibleRect.height))

            defer { lastOffsetFromTop = offsetFromTop }
            guard let prevOffset = lastOffsetFromTop else { return }

            if offsetFromTop < prevOffset - 2.0 && distanceFromBottom > 28 {
                onUserScrolledUp()
            } else if offsetFromTop > prevOffset + 2.0 && distanceFromBottom <= 16 {
                onUserReachedBottom()
            }
        }
    }
}

internal enum SpeakerVisualStyle {
    static func swiftUIColor(track: SpeakerTrack, speakerLabel: String?) -> Color {
        guard let index = speakerPaletteIndex(speakerLabel: speakerLabel) else {
            return track == .me ? .green : .blue
        }
        let palette: [Color] = [
            .blue,
            .cyan,
            .indigo,
            .purple,
            .teal,
            .mint,
            .pink,
            .orange
        ]
        return palette[index % palette.count]
    }

    static func nsColor(track: SpeakerTrack, speakerLabel: String?) -> NSColor {
        guard let index = speakerPaletteIndex(speakerLabel: speakerLabel) else {
            return track == .me
                ? NSColor.systemGreen.withAlphaComponent(0.95)
                : NSColor.systemBlue.withAlphaComponent(0.95)
        }
        let palette: [NSColor] = [
            NSColor.systemBlue.withAlphaComponent(0.95),
            NSColor.systemCyan.withAlphaComponent(0.95),
            NSColor.systemIndigo.withAlphaComponent(0.95),
            NSColor.systemPurple.withAlphaComponent(0.95),
            NSColor.systemTeal.withAlphaComponent(0.95),
            NSColor.systemMint.withAlphaComponent(0.95),
            NSColor.systemPink.withAlphaComponent(0.95),
            NSColor.systemOrange.withAlphaComponent(0.95)
        ]
        return palette[index % palette.count]
    }

    private static func speakerPaletteIndex(speakerLabel: String?) -> Int? {
        guard let raw = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw == "我" {
            return nil
        }
        let digits = raw.reversed().prefix(while: { $0.isASCII && $0.isNumber }).reversed()
        if !digits.isEmpty, let num = Int(String(digits)), num >= 1 {
            return num - 1
        }
        var hash: UInt32 = 2_166_136_261
        for byte in raw.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return Int(hash % 8)
    }
}
