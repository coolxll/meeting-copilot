import SwiftUI
import MeetingCopilotCore

/// Dedicated post-meeting summary document viewer in the right pane (`RightPaneTab.summary`).
/// Supports interactive GFM task checkboxes, clickable `[HH:mm]` / `[MM:SS]` transcript citations,
/// and quick actions (Regenerate, Offline Refinement, Copy Markdown, Sync Obsidian, Reveal in Finder).
public struct SummaryDocumentView: View {
    @Bindable var coordinator: MeetingCoordinator

    public init(coordinator: MeetingCoordinator) {
        self.coordinator = coordinator
    }

    private var hasSummary: Bool {
        guard let md = coordinator.currentSummaryMarkdown else { return false }
        return !md.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            summaryActionBar
            Divider().overlay(Color.white.opacity(0.08))

            if let markdown = coordinator.currentSummaryMarkdown,
               !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 10))
                                .foregroundStyle(.mint.opacity(0.85))
                            Text("点击复选框可更新待办并自动保存 · 点击 [HH:mm] 时间戳可跳转至左侧原话")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        MarkdownContentView(
                            markdown: markdown,
                            baseFontSize: 12.0,
                            textOpacity: 0.92,
                            onToggleTaskItem: { lineIndex in
                                coordinator.toggleSummaryTaskItem(atLineIndex: lineIndex)
                            },
                            onTapTimestamp: { token in
                                coordinator.jumpToTranscriptTimestampToken(token)
                            }
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                }
            } else {
                emptySummaryView
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var summaryActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Regenerate / Generate Summary
                Button {
                    Task { await coordinator.generatePostMeetingSummaryAndArchive() }
                } label: {
                    HStack(spacing: 4) {
                        if coordinator.isGeneratingSummary {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.68)
                            Text("生成中…")
                        } else {
                            Image(systemName: hasSummary ? "arrow.clockwise" : "sparkles")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(hasSummary ? "重新生成" : "生成纪要")
                        }
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        (coordinator.aiEgressDisabled || !coordinator.canGeneratePostMeetingSummary)
                            ? Color.white.opacity(0.08)
                            : Color.indigo.opacity(0.72),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(
                    coordinator.isGeneratingSummary
                        || coordinator.aiEgressDisabled
                        || !coordinator.canGeneratePostMeetingSummary
                )
                .help(
                    coordinator.aiEgressDisabled
                        ? "本场已关闭 AI 外发"
                        : "基于完整逐字稿、书签与高价值卡片生成或重新生成复盘纪要"
                )

                let summaryTargets = coordinator.availableSummaryTargets
                if !summaryTargets.isEmpty {
                    Menu {
                        ForEach(summaryTargets) { target in
                            Button(target.displayName) {
                                Task { await coordinator.generatePostMeetingSummaryAndArchive(targetOverride: target) }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "cpu")
                                .font(.system(size: 9, weight: .semibold))
                            Text("选模型")
                                .font(.system(size: 9.5, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            (coordinator.aiEgressDisabled || !coordinator.canGeneratePostMeetingSummary)
                                ? Color.white.opacity(0.06)
                                : Color.indigo.opacity(0.52),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(
                        coordinator.isGeneratingSummary
                            || coordinator.aiEgressDisabled
                            || !coordinator.canGeneratePostMeetingSummary
                    )
                    .help("选择本次生成/重新生成会议纪要使用的模型或网页会话")
                }

                // Offline Refinement (when available)
                if coordinator.canRefineOffline {
                    Button {
                        Task { await coordinator.refineCurrentSessionOffline() }
                    } label: {
                        HStack(spacing: 4) {
                            if coordinator.isRefiningOffline {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.68)
                                Text("精转中…")
                            } else {
                                Image(systemName: "waveform.badge.magnifyingglass")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("离线精转")
                            }
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            coordinator.isOfflineRefinementBlockedByPrivacy
                                ? Color.white.opacity(0.08)
                                : Color.teal.opacity(0.68),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        coordinator.isRefiningOffline
                            || coordinator.isOfflineRefinementBlockedByPrivacy
                            || coordinator.isSessionActive
                    )
                    .help(
                        coordinator.isOfflineRefinementBlockedByPrivacy
                            ? "本场已关闭 AI 外发，无法执行千问云端离线精转"
                            : (coordinator.resolvedOfflineRefinementBackend == .asrHubLocal
                                ? "合并本地音频切片并提交自控 asr-hub 声纹离线精转（隐私模式下强制 local_only）"
                                : "合并本地音频切片并提交云端离线精转，回填多人声纹与自动章节速览")
                    )
                }

                // Copy Markdown
                Button {
                    coordinator.copyCurrentSummaryMarkdown()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 9.5))
                        Text("复制 Markdown")
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(hasSummary ? .white.opacity(0.88) : .white.opacity(0.35))
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!hasSummary)
                .help("复制完整 summary.md 到剪贴板")

                // Sync Obsidian
                Button {
                    Task { await coordinator.exportCurrentSessionToObsidian() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 9.5))
                        Text("同步 Obsidian")
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(coordinator.currentSession != nil ? .white.opacity(0.88) : .white.opacity(0.35))
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(coordinator.currentSession == nil)
                .help("导出本场逐字稿与复盘纪要至 Obsidian Vault")

                // Reveal in Finder
                Button {
                    coordinator.revealCurrentSummaryInFinder()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 9.5))
                        Text("在 Finder 查看")
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(coordinator.currentSession != nil ? .white.opacity(0.88) : .white.opacity(0.35))
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(coordinator.currentSession == nil)
                .help("在 Finder 中定位 summary.md 或会话目录")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(Color.white.opacity(0.02))
    }

    private var emptySummaryView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.white.opacity(0.32))

            Text("尚未生成复盘纪要")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))

            Text("会后一键汇总完整逐字稿、微书签与高价值参谋卡片，生成可勾选待办与可跳转时间戳的结构化纪要。")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)

            HStack(spacing: 8) {
                Button {
                    Task { await coordinator.generatePostMeetingSummaryAndArchive() }
                } label: {
                    HStack(spacing: 5) {
                        if coordinator.isGeneratingSummary {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.72)
                            Text("正在生成复盘纪要…")
                        } else {
                            Image(systemName: "sparkles")
                            Text("生成复盘纪要")
                        }
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        (coordinator.aiEgressDisabled || !coordinator.canGeneratePostMeetingSummary)
                            ? Color.gray.opacity(0.3)
                            : Color.indigo.opacity(0.82),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(
                    coordinator.isGeneratingSummary
                        || coordinator.aiEgressDisabled
                        || !coordinator.canGeneratePostMeetingSummary
                )

                let emptyStateTargets = coordinator.availableSummaryTargets
                if !emptyStateTargets.isEmpty {
                    Menu {
                        ForEach(emptyStateTargets) { target in
                            Button(target.displayName) {
                                Task { await coordinator.generatePostMeetingSummaryAndArchive(targetOverride: target) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("选模型")
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            (coordinator.aiEgressDisabled || !coordinator.canGeneratePostMeetingSummary)
                                ? Color.gray.opacity(0.25)
                                : Color.indigo.opacity(0.6),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(
                        coordinator.isGeneratingSummary
                            || coordinator.aiEgressDisabled
                            || !coordinator.canGeneratePostMeetingSummary
                    )
                    .help("选择本次生成复盘纪要使用的模型或网页会话")
                }

                if coordinator.canRefineOffline {
                    Button {
                        Task { await coordinator.refineCurrentSessionOffline() }
                    } label: {
                        HStack(spacing: 5) {
                            if coordinator.isRefiningOffline {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.72)
                                Text("精转中…")
                            } else {
                                Image(systemName: "waveform.badge.magnifyingglass")
                                Text("离线精转")
                            }
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            coordinator.isOfflineRefinementBlockedByPrivacy
                                ? Color.gray.opacity(0.3)
                                : Color.teal.opacity(0.75),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        coordinator.isRefiningOffline
                            || coordinator.isOfflineRefinementBlockedByPrivacy
                            || coordinator.isSessionActive
                    )
                }
            }
            .padding(.top, 4)

            if coordinator.aiEgressDisabled {
                Text("本场已关闭 AI 外发，开启后可生成云端/AI 复盘纪要")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange.opacity(0.85))
            } else if coordinator.isSessionActive {
                Text("停止录制后即可生成完整复盘纪要")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.42))
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
