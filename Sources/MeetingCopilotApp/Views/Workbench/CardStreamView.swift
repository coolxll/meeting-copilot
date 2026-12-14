import SwiftUI
import MeetingCopilotCore

/// Right column of the split-pane Workbench:
/// - Filter tabs: `全部` / `概念` / `注意` / `扩展` / `问答`
/// - Compact controls row: Web Bridge status + selectable web provider chips, quick presets, Reset Thread, Obsidian Export, Post-Meeting Summary
/// - Live streaming QA card (multi-model tabs + Cancel / Retry)
/// - Persisted `InsightCard` stream with click-to-jump-back, `↗ 去网页续聊`, `👎 没用`, `不再解释`
/// - Always-on v1.6 Tactical Advisor Dock: Incoming Question Banner, Pending Screen OCR Strip, `/` Recipe Autocomplete, 1-tap tactical chips & 5-word thought expansion bar
/// - Footer status line with `SidebarEngineStatus` + cumulative session token telemetry
public struct CardStreamView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void
    @FocusState private var isTacticalInputFocused: Bool

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            cardStreamHeaderBar
            Divider().overlay(Color.white.opacity(0.08))

            if coordinator.rightPaneTab == .summary {
                SummaryDocumentView(coordinator: coordinator)
            } else if coordinator.isCardFocusMode {
                focusModeTeleprompterView
            } else {
                if coordinator.canGeneratePostMeetingSummary || coordinator.canRefineOffline {
                    postMeetingSummaryBar
                    Divider().overlay(Color.white.opacity(0.08))
                }

                if !coordinator.steeringAnchors.isEmpty {
                    steeringAnchorsStrip
                    Divider().overlay(Color.white.opacity(0.08))
                }

                cardListScrollView
            }

            if let incomingQuestion = coordinator.pendingIncomingQuestion {
                Divider().overlay(Color.orange.opacity(0.35))
                incomingQuestionBanner(incomingQuestion)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let screenSnapshot = coordinator.pendingScreenSnapshot {
                Divider().overlay(Color.cyan.opacity(0.28))
                pendingScreenContextStrip(screenSnapshot)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if shouldShowSlashRecipeAutocomplete {
                Divider().overlay(Color.cyan.opacity(0.24))
                slashRecipeAutocompleteStrip
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            Divider().overlay(Color.white.opacity(0.12))
            tacticalAdvisorDock
                .onAppear {
                    consumePendingTacticalInputFocusIfNeeded()
                }

            Divider().overlay(Color.white.opacity(0.1))
            footerStatusBar
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white.opacity(0.015))
        .animation(.easeInOut(duration: 0.16), value: coordinator.pendingIncomingQuestion?.id)
        .animation(.easeInOut(duration: 0.16), value: coordinator.pendingScreenSnapshot?.capturedAt)
        .animation(.easeInOut(duration: 0.14), value: shouldShowSlashRecipeAutocomplete)
        .animation(.easeInOut(duration: 0.14), value: coordinator.steeringAnchors)
        .onAppear {
            consumePendingTacticalInputFocusIfNeeded()
        }
        .onChange(of: coordinator.tacticalInputFocusToken) { _, newToken in
            guard newToken > 0 else { return }
            consumePendingTacticalInputFocusIfNeeded()
        }
        .onChange(of: coordinator.tacticalInputText) { _, _ in
            coordinator.isSlashAutocompleteDismissed = false
            coordinator.selectedSlashIndex = 0
        }
        .onChange(of: coordinator.matchedSlashRecipes.map(\.id)) { _, ids in
            if ids.isEmpty {
                coordinator.selectedSlashIndex = 0
            } else if coordinator.selectedSlashIndex >= ids.count {
                coordinator.selectedSlashIndex = ids.count - 1
            } else if coordinator.selectedSlashIndex < 0 {
                coordinator.selectedSlashIndex = 0
            }
        }
        .confirmationDialog(
            "确认重置本场 AI 线程？",
            isPresented: $coordinator.showResetThreadsConfirm,
            titleVisibility: .visible
        ) {
            Button("确认重置", role: .destructive) {
                Task { await coordinator.resetActiveThreads() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空本场会议的网页/本地 CLI 同线程游标与 API 多轮问答上下文，后续提问将重新带入背景。")
        }
    }

    private func consumePendingTacticalInputFocusIfNeeded() {
        guard coordinator.pendingTacticalInputFocus else { return }
        coordinator.pendingTacticalInputFocus = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            isTacticalInputFocused = true
        }
    }

    // MARK: - Unified Single-Row Header Bar (Filter Tabs + Advisor Popover + Quick Ask)

    private var cardStreamHeaderBar: some View {
        HStack(spacing: 4) {
            // Compact Right Pane Switcher: 卡片 / 纪要
            rightPaneTabSwitcher
                .fixedSize()

            if coordinator.rightPaneTab == .cards {
                Divider()
                    .frame(height: 12)
                    .overlay(Color.white.opacity(0.14))
                    .padding(.horizontal, 2)

                Button {
                    coordinator.toggleCardFocusMode()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: coordinator.isCardFocusMode ? "list.bullet" : "scope")
                            .font(.system(size: 9, weight: .semibold))
                        Text(coordinator.isCardFocusMode ? "全部" : "专注")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(coordinator.isCardFocusMode ? .white : .white.opacity(0.72))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 3)
                    .background(
                        coordinator.isCardFocusMode ? Color.teal.opacity(0.68) : Color.white.opacity(0.08),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                coordinator.isCardFocusMode ? Color.teal.opacity(0.9) : Color.white.opacity(0.12),
                                lineWidth: 0.7
                            )
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(coordinator.isCardFocusMode ? "退出提词专注态，恢复全部卡片流" : "开启会中提词专注态（仅展示最新单卡，⌘[ / ⌘] 翻页）")

                if !coordinator.isCardFocusMode {
                    HStack(spacing: 3) {
                        filterChip(label: "全部", kind: nil, tint: .white)
                        filterChip(label: InsightCard.Kind.concept.displayName, kind: .concept, tint: .blue)
                        filterChip(label: InsightCard.Kind.caution.displayName, kind: .caution, tint: .orange)
                        filterChip(label: InsightCard.Kind.extension.displayName, kind: .extension, tint: .purple)
                        filterChip(label: InsightCard.Kind.qa.displayName, kind: .qa, tint: .teal)
                    }
                    .layoutPriority(1)
                }
            }

            Spacer(minLength: 4)

            // Consolidated Advisor Control Popover ("参谋 ▾")
            Button {
                coordinator.showAdvisorControlPopover.toggle()
            } label: {
                HStack(spacing: 3.5) {
                    Circle()
                        .fill(statusPillDotColor)
                        .frame(width: 5.5, height: 5.5)
                    Text("参谋")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(0.75)
                }
                .foregroundStyle(coordinator.isSidebarEffectivelyRunning ? .cyan : .white.opacity(0.78))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 3)
                .background(
                    coordinator.showAdvisorControlPopover
                        ? Color.cyan.opacity(0.24)
                        : (coordinator.isSidebarEffectivelyRunning ? Color.cyan.opacity(0.13) : Color.white.opacity(0.08)),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            coordinator.isSidebarEffectivelyRunning ? Color.cyan.opacity(0.4) : Color.white.opacity(0.12),
                            lineWidth: 0.7
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $coordinator.showAdvisorControlPopover, arrowEdge: .bottom) {
                advisorControlPopoverContent
            }
            .help("参谋立场（\(coordinator.activeAdvisorStance.displayName)）· 介入度（\(coordinator.activeInterventionLevel.displayName)）· 侧栏开关与多源模型")

            // Quick Ask Menu ("快捷问 ▾")
            Menu {
                Button("怎么回") { Task { await coordinator.triggerPreset(.answerPoints) } }
                Button("犀利追问") { Task { await coordinator.triggerPreset(.findRisks) } }
                Button("近3分速览") { Task { await coordinator.triggerPreset(.threeMinRecap) } }
                Button("找更优解") { Task { await coordinator.triggerPreset(.betterSolution) } }
                Button("提炼待办") { Task { await coordinator.triggerPreset(.actionItems) } }
                Button("无状态滑窗 3 分钟快问") { Task { await coordinator.triggerRollingWindow(minutes: 3.0) } }
                Divider()
                Button("复制智能增量（+\(coordinator.pendingDeltaCount)句）") { coordinator.copyPreset(.copyDelta) }
                Button("复制开场背景") { coordinator.copyBootstrap() }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 9.5))
                    Text("快捷问")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.86))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.08), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("一键触发常用会议参谋提示词或复制增量上下文")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    private var rightPaneTabSwitcher: some View {
        let hasSummary = !(coordinator.currentSummaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return HStack(spacing: 2) {
            rightPaneSegmentButton(tab: .cards, label: "卡片", showDot: false)
            rightPaneSegmentButton(tab: .summary, label: "纪要", showDot: hasSummary)
        }
        .padding(2)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
        )
    }

    private func rightPaneSegmentButton(tab: RightPaneTab, label: String, showDot: Bool) -> some View {
        let selected = coordinator.rightPaneTab == tab
        return Button {
            coordinator.rightPaneTab = tab
        } label: {
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
                if showDot {
                    Circle()
                        .fill(selected ? Color.mint : Color.mint.opacity(0.85))
                        .frame(width: 4.5, height: 4.5)
                }
            }
            .foregroundStyle(selected ? .white : .white.opacity(0.62))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                selected ? Color.indigo.opacity(0.65) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .help(tab == .cards ? "切换到实时参谋卡片流" : "切换到独立复盘纪要文档")
    }

    private var advisorControlPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Engine status header
            HStack(spacing: 6) {
                Circle()
                    .fill(statusPillDotColor)
                    .frame(width: 7, height: 7)
                Text(statusPillLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Text(coordinator.isSidebarEffectivelyRunning ? "运行中" : "已暂停")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(coordinator.isSidebarEffectivelyRunning ? .mint : .secondary)
            }

            Divider()

            // Advisor Stance
            VStack(alignment: .leading, spacing: 5) {
                Text("参谋立场")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 5)], spacing: 5) {
                    ForEach(AdvisorStance.allCases) { stance in
                        let selected = coordinator.activeAdvisorStance == stance
                        Button {
                            coordinator.setLiveAdvisorStance(stance)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: stance.iconSystemName)
                                    .font(.system(size: 9.5))
                                Text(stance.shortLabel)
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4.5)
                            .foregroundStyle(selected ? .white : .primary)
                            .background(
                                selected ? Color.cyan.opacity(0.75) : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(stance.displayName)
                    }
                }
            }

            // 3-Level Intervention Dial
            VStack(alignment: .leading, spacing: 5) {
                Text("主动介入频率")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    ForEach(AdvisorInterventionLevel.allCases) { level in
                        let selected = coordinator.activeInterventionLevel == level
                        let tint = interventionTint(level)
                        Button {
                            coordinator.setLiveInterventionLevel(level)
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: interventionIcon(level))
                                    .font(.system(size: 9.5))
                                Text(interventionPillLabel(level))
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .foregroundStyle(selected ? .white : .primary)
                            .background(
                                selected ? tint.opacity(0.78) : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("\(level.displayName) — \(level.summary)")
                    }
                }
            }

            Divider()

            // Live Sidebar & Radar toggles
            HStack(spacing: 8) {
                Button {
                    coordinator.toggleSidebarPaused()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: coordinator.isSidebarEffectivelyRunning ? "sparkles" : "pause.circle")
                            .font(.system(size: 10.5))
                        Text(coordinator.isSidebarPaused ? "已暂停卡片流" : "卡片流运行中")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .foregroundStyle(coordinator.isSidebarEffectivelyRunning ? .mint : .secondary)
                    .background(
                        coordinator.isSidebarEffectivelyRunning ? Color.mint.opacity(0.16) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    coordinator.toggleSlowLaneEnabled()
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(coordinator.isSlowLaneEnabled ? Color.orange : Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                        Text(coordinator.isSlowLaneEnabled ? "注意雷达开" : "注意雷达关")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .foregroundStyle(coordinator.isSlowLaneEnabled ? .orange : .secondary)
                    .background(
                        coordinator.isSlowLaneEnabled ? Color.orange.opacity(0.16) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }

            // Web Multi-Provider selection when Bridge is connected
            if coordinator.bridgeStatus.isConnected {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("网页多源并发")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 5) {
                        ForEach(CopilotProviderID.webBridgeProviders) { provider in
                            webProviderChip(provider)
                        }
                    }
                }
            }

            Divider()

            // Session utility actions
            HStack(spacing: 8) {
                Button {
                    coordinator.showAdvisorControlPopover = false
                    coordinator.showResetThreadsConfirm = true
                } label: {
                    Label("重置线程", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Button {
                    coordinator.showAdvisorControlPopover = false
                    Task { await coordinator.exportCurrentSessionToObsidian() }
                } label: {
                    Label("导出 Obsidian", systemImage: "square.and.arrow.up")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(coordinator.currentSession == nil)
            }
        }
        .padding(12)
        .frame(width: 316)
    }

    private func filterChip(label: String, kind: InsightCard.Kind?, tint: Color) -> some View {
        let isActive = coordinator.cardFilterKind == kind
        let count = coordinator.cardCount(for: kind)
        return Button {
            coordinator.cardFilterKind = kind
        } label: {
            HStack(spacing: 3) {
                if let kind {
                    Circle()
                        .fill(kindColor(kind))
                        .frame(width: 5, height: 5)
                }
                Text(label)
                    .font(.system(size: 10, weight: isActive ? .semibold : .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(isActive ? .white : .white.opacity(0.6))
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 0.5)
                        .background(Color.white.opacity(isActive ? 0.18 : 0.08), in: Capsule())
                }
            }
            .foregroundStyle(isActive ? .white : .white.opacity(0.68))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                isActive ? tint.opacity(kind == nil ? 0.18 : 0.28) : Color.white.opacity(0.04),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? tint.opacity(0.65) : Color.white.opacity(0.08), lineWidth: 0.7)
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func interventionPillLabel(_ level: AdvisorInterventionLevel) -> String {
        switch level {
        case .manualOnly: return "静默"
        case .p0Only: return "仅P0"
        case .activeAdvisor: return "积极参谋"
        }
    }

    private func interventionIcon(_ level: AdvisorInterventionLevel) -> String {
        switch level {
        case .manualOnly: return "bell.slash.fill"
        case .p0Only: return "exclamationmark.shield.fill"
        case .activeAdvisor: return "sparkles"
        }
    }

    private func interventionTint(_ level: AdvisorInterventionLevel) -> Color {
        switch level {
        case .manualOnly: return .white.opacity(0.68)
        case .p0Only: return .orange
        case .activeAdvisor: return .mint
        }
    }

    private func webProviderChip(_ provider: CopilotProviderID) -> some View {
        let selected = coordinator.isProviderSelected(provider)
        let loggedIn = coordinator.bridgeStatus.isProviderLoggedIn(provider)
        return Button {
            coordinator.toggleProviderSelection(provider)
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(loggedIn ? Color.mint : Color.gray.opacity(0.55))
                    .frame(width: 5, height: 5)
                Text(provider.displayName)
                    .font(.system(size: 9.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? .white : .white.opacity(0.58))
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(
                selected ? Color.purple.opacity(0.28) : Color.white.opacity(0.04),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Color.purple.opacity(0.75) : Color.white.opacity(0.09), lineWidth: 0.7)
            )
        }
        .buttonStyle(.plain)
        .help("\(provider.displayName)（\(loggedIn ? "已登录" : "未登录") · 点击勾选多模型并发）")
    }

    // MARK: - Post-Meeting Summary & Offline Refinement CTA

    private var postMeetingSummaryBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if coordinator.canGeneratePostMeetingSummary {
                    Button {
                        Task { await coordinator.generatePostMeetingSummaryAndArchive() }
                    } label: {
                        HStack(spacing: 5) {
                            if coordinator.isGeneratingSummary {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.72)
                                Text("正在生成终稿纪要…")
                            } else {
                                Image(systemName: "doc.text.magnifyingglass")
                                Text("终稿纪要（含卡片+归档）")
                            }
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5.5)
                        .background(
                            (coordinator.aiEgressDisabled ? Color.gray.opacity(0.3) : Color.indigo.opacity(0.72)),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(
                                    coordinator.aiEgressDisabled ? Color.white.opacity(0.15) : Color.indigo.opacity(0.95),
                                    lineWidth: 0.8
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(coordinator.isGeneratingSummary || coordinator.aiEgressDisabled)
                    .help(coordinator.aiEgressDisabled ? "本场已关闭 AI 外发" : "汇总完整逐字稿、微书签与未被 👎 的高价值卡片生成终稿纪要")

                    let summaryTargets = coordinator.availableSummaryTargets
                    if summaryTargets.count > 1 {
                        Menu {
                            ForEach(summaryTargets) { target in
                                Button(target.displayName) {
                                    Task { await coordinator.generatePostMeetingSummaryAndArchive(targetOverride: target) }
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .background(
                                    (coordinator.aiEgressDisabled ? Color.gray.opacity(0.3) : Color.indigo.opacity(0.6)),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(coordinator.isGeneratingSummary || coordinator.aiEgressDisabled)
                        .help("选择本次生成终稿纪要的模型或通道")
                    }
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
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            (coordinator.isOfflineRefinementBlockedByPrivacy ? Color.gray.opacity(0.3) : Color.teal.opacity(0.68)),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(
                                    coordinator.isOfflineRefinementBlockedByPrivacy ? Color.white.opacity(0.15) : Color.teal.opacity(0.95),
                                    lineWidth: 0.8
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(coordinator.isRefiningOffline || coordinator.isOfflineRefinementBlockedByPrivacy || coordinator.isSessionActive)
                    .help(coordinator.isOfflineRefinementBlockedByPrivacy
                          ? "本场已关闭 AI 外发，无法执行千问云端离线精转（可在设置切换为自动或 asr-hub 本地声纹精转）"
                          : (coordinator.resolvedOfflineRefinementBackend == .asrHubLocal
                             ? "合并本地音频切片并提交自控 asr-hub 声纹离线精转（隐私模式下强制 local_only）"
                             : "合并本地音频切片并提交云端离线精转，回填多人声纹与自动章节速览"))
                }
            }

            if coordinator.isRefiningOffline, let progress = coordinator.offlineRefinementProgress, !progress.isEmpty {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(progress)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.cyan.opacity(0.92))
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - v1.7 Pinned Steering Anchors Strip

    private var steeringAnchorsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(coordinator.steeringAnchors) { anchor in
                    steeringAnchorPill(anchor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.045))
    }

    private func steeringAnchorPill(_ anchor: SteeringAnchor) -> some View {
        HStack(spacing: 5) {
            Button {
                coordinator.toggleSteeringAnchorResolved(anchor.id)
            } label: {
                HStack(spacing: 3.5) {
                    Text("📌")
                        .font(.system(size: 9.5))
                        .opacity(anchor.resolved ? 0.5 : 1.0)
                    Text(anchor.text)
                        .font(.system(size: 10, weight: anchor.resolved ? .regular : .semibold))
                        .strikethrough(anchor.resolved)
                        .foregroundStyle(anchor.resolved ? .white.opacity(0.42) : .white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 190, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .help(
                anchor.resolved
                    ? "已解决（点击重新标记为盯防中）：\(anchor.text)"
                    : "点击标记已解决（慢通道持续盯防）：\(anchor.text)"
            )

            Button {
                coordinator.removeSteeringAnchor(anchor.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(anchor.resolved ? 0.38 : 0.6))
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("移除关注锚点")
        }
        .padding(.leading, 7.5)
        .padding(.trailing, 3.5)
        .padding(.vertical, 2)
        .background(
            anchor.resolved ? Color.white.opacity(0.05) : Color.orange.opacity(0.15),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    anchor.resolved ? Color.white.opacity(0.12) : Color.orange.opacity(0.45),
                    lineWidth: 0.7
                )
        )
    }

    // MARK: - Card Stream

    // MARK: - Teleprompter Focus Mode View (会中提词专注态)

    private var focusModeTeleprompterView: some View {
        let items = coordinator.focusModeCards
        let total = items.count
        let clampedIndex = total > 0 ? min(max(0, coordinator.focusModeCardIndex), total - 1) : 0
        let activeItem: FocusModeCardItem? = total > 0 ? items[clampedIndex] : nil

        return VStack(spacing: 0) {
            if let activeItem {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch activeItem {
                        case .liveQA(let card):
                            focusModeLiveQACard(card)
                        case .insight(let card):
                            focusModeInsightCard(card)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider().overlay(Color.white.opacity(0.08))

                // Compact Focus Mode bottom navigation bar
                HStack(spacing: 8) {
                    Button {
                        coordinator.focusModeStepNewer()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9, weight: .bold))
                            Text("上一条 (⌘[)")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(clampedIndex > 0 ? .white.opacity(0.9) : .white.opacity(0.3))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(clampedIndex > 0 ? 0.09 : 0.03), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(clampedIndex <= 0)

                    Spacer(minLength: 4)

                    Text("\(clampedIndex + 1) / \(total)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))

                    if case .insight(let card) = activeItem {
                        Button {
                            coordinator.jumpToCardAnchor(card)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.uturn.left")
                                    .font(.system(size: 9, weight: .semibold))
                                Text("跳回原话")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .foregroundStyle(.cyan.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(Color.cyan.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("高亮回跳左栏对应原话")
                    }

                    Spacer(minLength: 4)

                    Button {
                        coordinator.focusModeStepOlder()
                    } label: {
                        HStack(spacing: 3) {
                            Text("下一条 (⌘])")
                                .font(.system(size: 10, weight: .semibold))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(clampedIndex < total - 1 ? .white.opacity(0.9) : .white.opacity(0.3))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(clampedIndex < total - 1 ? 0.09 : 0.03), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(clampedIndex >= total - 1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.2))
            } else {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "scope")
                        .font(.system(size: 24))
                        .foregroundStyle(.teal.opacity(0.7))
                    Text("提词专注态已开启")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Text("最新参谋结论、P0 风险提示与流式问答将自动置顶展示于此，按 ⌘[ / ⌘] 可切换历史提词。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.58))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func focusModeLiveQACard(_ card: CopilotCard) -> some View {
        let activeTab = coordinator.selectedTab(for: card)
        let response = card.responses[activeTab]
        let hasAnyStreaming = card.providers.contains { card.responses[$0]?.isStreaming == true }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(hasAnyStreaming ? "流式提词" : "最新问答")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.teal.opacity(0.82), in: Capsule())

                Text(card.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                Spacer()

                if coordinator.isCopilotRequestInFlight {
                    Button {
                        coordinator.cancelLiveQARequest()
                    } label: {
                        Text("取消")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if card.providers.count > 1 {
                HStack(spacing: 5) {
                    ForEach(card.providers) { p in
                        let selected = p == activeTab
                        Button {
                            coordinator.selectTab(p, for: card)
                        } label: {
                            Text(p.displayName)
                                .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                                .foregroundStyle(selected ? .white : .white.opacity(0.62))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(selected ? Color.white.opacity(0.18) : Color.white.opacity(0.05), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let errorMsg = response?.errorMessage, !errorMsg.isEmpty {
                Text(errorMsg)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let text = response?.text, !text.isEmpty {
                MarkdownContentView(markdown: text, baseFontSize: 14.0, textOpacity: 0.96)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else if response?.isStreaming == true {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("\(activeTab.displayName) 正在生成提词…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.72))
                }
                .padding(.vertical, 8)
            }
        }
        .padding(16)
        .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.teal.opacity(0.55), lineWidth: 1.1)
        )
    }

    private func focusModeInsightCard(_ card: InsightCard) -> some View {
        let badgeColor = kindColor(card.kind)
        let isP0Caution = (card.kind == .caution && card.priority == .p0)
        let startedAt = coordinator.currentSession?.startedAt ?? card.createdAt
        let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: card.anchor.startOffsetSec)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(card.kind.displayName)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.88), in: Capsule())

                if card.kind == .caution, let priority = card.priority {
                    priorityBadge(priority)
                }

                Spacer()

                Text(clock)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.58))

                Button {
                    coordinator.copyInsightCard(card)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("复制提词内容")
            }

            Text(card.title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)

            MarkdownContentView(markdown: card.body, baseFontSize: 14.0, textOpacity: 0.96)
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isP0Caution
                        ? Color.red.opacity(0.72)
                        : (card.kind == .caution ? Color.orange.opacity(0.5) : Color.white.opacity(0.14)),
                    lineWidth: isP0Caution ? 1.2 : 0.9
                )
        )
    }

    private var cardListScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if let notice = coordinator.replayMissingAINotice, !coordinator.isSidebarChannelAvailable {
                        replayMissingAINoticeBanner(notice)
                    }

                    if let live = coordinator.liveQACard {
                        liveStreamingQACardView(live)
                            .id("live_qa_card")
                    }

                    if coordinator.filteredInsightCards.isEmpty && coordinator.liveQACard == nil {
                        emptyStateCard
                    } else {
                        ForEach(coordinator.filteredInsightCards) { card in
                            insightCardRow(card)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .onChange(of: coordinator.liveQACard?.id) { _, newId in
                guard newId != nil else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("live_qa_card", anchor: .top)
                }
            }
        }
    }

    private func replayMissingAINoticeBanner(_ notice: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                Text("本次回放未启用实时 AI 卡片")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)

                Spacer(minLength: 4)

                Button {
                    coordinator.replayMissingAINotice = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(minWidth: 18, minHeight: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭此提示")
            }

            Text(notice)
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Button {
                    coordinator.selectedSettingsTab = .aiSidebar
                    onOpenSettings()
                } label: {
                    Text("去配置轻量 API / 插件")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await coordinator.startQuickSampleReplay() }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8))
                        Text("改跑内建卡片演练")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.purple.opacity(0.98))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.purple.opacity(0.22), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.purple.opacity(0.55), lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.52), lineWidth: 0.9)
        )
    }

    private func liveStreamingQACardView(_ card: CopilotCard) -> some View {
        let activeTab = coordinator.selectedTab(for: card)
        let response = card.responses[activeTab]
        let hasAnyStreaming = card.providers.contains { card.responses[$0]?.isStreaming == true }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(hasAnyStreaming ? "流式问答" : "问答状态")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.teal.opacity(0.78), in: Capsule())

                Text(card.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer()

                if coordinator.isCopilotRequestInFlight {
                    Button {
                        coordinator.cancelLiveQARequest()
                    } label: {
                        Text("取消")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        coordinator.dismissLiveQACard()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(minWidth: 18, minHeight: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if card.providers.count > 1 {
                HStack(spacing: 4) {
                    ForEach(card.providers) { p in
                        let selected = p == activeTab
                        let streaming = card.responses[p]?.isStreaming == true
                        let hasErr = card.responses[p]?.errorMessage != nil
                        Button {
                            coordinator.selectTab(p, for: card)
                        } label: {
                            HStack(spacing: 3) {
                                if streaming {
                                    Circle().fill(Color.mint).frame(width: 4.5, height: 4.5)
                                } else if hasErr {
                                    Circle().fill(Color.orange).frame(width: 4.5, height: 4.5)
                                }
                                Text(p.displayName)
                                    .font(.system(size: 9.5, weight: selected ? .bold : .medium))
                            }
                            .foregroundStyle(selected ? .white : .white.opacity(0.62))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(selected ? Color.white.opacity(0.18) : Color.white.opacity(0.05), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let errorMsg = response?.errorMessage, !errorMsg.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text(errorMsg)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let text = response?.text, !text.isEmpty {
                renderedMarkdownText(text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else if response?.isStreaming == true {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                    Text("\(activeTab.displayName) 正在流式生成…")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.68))
                }
                .padding(.vertical, 4)
            }

            if !hasAnyStreaming && response?.errorMessage != nil {
                HStack(spacing: 8) {
                    if coordinator.lastQARetryContext != nil {
                        Button("重试") {
                            Task { await coordinator.retryLastFailedQA() }
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                    Button("复制上下文") {
                        Task { await coordinator.copySelectionWithContext() }
                    }
                    .font(.system(size: 10))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(Color.teal.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.teal.opacity(0.5), lineWidth: 1)
        )
    }

    private func insightCardRow(_ card: InsightCard) -> some View {
        let badgeColor = kindColor(card.kind)
        let isP0Caution = (card.kind == .caution && card.priority == .p0)
        let startedAt = coordinator.currentSession?.startedAt ?? card.createdAt
        let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: card.anchor.startOffsetSec)
        let seqText = card.anchor.sequenceStart > 0
            ? (card.anchor.sequenceStart == card.anchor.sequenceEnd
               ? "#\(card.anchor.sequenceStart)"
               : "#\(card.anchor.sequenceStart)–\(card.anchor.sequenceEnd)")
            : ""

        return VStack(alignment: .leading, spacing: 6) {
            // Header row (explicit header & timestamp jump buttons so body text stays cleanly selectable)
            HStack(spacing: 6) {
                Button {
                    coordinator.jumpToCardAnchor(card)
                } label: {
                    HStack(spacing: 6) {
                        Text(card.kind.displayName)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.85), in: Capsule())
                            .fixedSize()

                        if card.kind == .caution, let priority = card.priority {
                            priorityBadge(priority)
                        }

                        Text(card.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击高亮回跳左栏对应原话")

                Spacer(minLength: 4)

                Button {
                    coordinator.jumpToCardAnchor(card)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.uturn.left")
                            .font(.system(size: 8.5))
                        Text("\(clock)\(seqText.isEmpty ? "" : " \(seqText)")")
                            .font(.system(size: 9.5, design: .monospaced))
                    }
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("跳回左栏对应原话（\(clock)\(seqText.isEmpty ? "" : " \(seqText)")）")
            }

            // Body
            renderedMarkdownText(card.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            // Footer actions
            HStack(spacing: 8) {
                Text(card.source)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if let extURL = card.externalUrl, !extURL.isEmpty {
                    Button {
                        coordinator.openExternalConversation(extURL)
                    } label: {
                        Text("↗ 去网页续聊")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.cyan)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    coordinator.copyInsightCard(card)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("复制卡片内容")

                if card.kind == .concept {
                    Button {
                        Task { await coordinator.markTermNeverExplain(card) }
                    } label: {
                        Text(card.feedback == .neverExplain ? "已忽略此词" : "不再解释")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(card.feedback == .neverExplain ? .mint : .white.opacity(0.68))
                    }
                    .buttonStyle(.plain)
                    .disabled(card.feedback == .neverExplain)
                    .help("加入全局已掌握术语表（known_terms.json），后续会议不再重复解释")
                }

                Button {
                    Task { await coordinator.markCardDownvoted(card) }
                } label: {
                    Text("👎 没用")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("标记没用并从侧边栏与纪要中隐藏")
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isP0Caution
                        ? Color.red.opacity(0.68)
                        : (card.kind == .caution ? Color.orange.opacity(0.45) : Color.white.opacity(0.1)),
                    lineWidth: isP0Caution ? 1.0 : 0.8
                )
        )
    }

    @ViewBuilder
    private func priorityBadge(_ priority: InsightCard.Priority) -> some View {
        switch priority {
        case .p0:
            Text(priority.displayName)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(Color.red.opacity(0.88), in: Capsule())
                .fixedSize()
        case .p1:
            Text(priority.displayName)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.24), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.orange.opacity(0.5), lineWidth: 0.6)
                )
                .fixedSize()
        }
    }

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13))
                    .foregroundStyle(.purple)
                Text(emptyStateTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }

            Text(emptyStateSubtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)

            if !coordinator.isSidebarChannelAvailable && !coordinator.aiEgressDisabled {
                HStack(spacing: 8) {
                    if coordinator.isLocalCLIAvailable {
                        Button("一键切慢通道到本地 CLI") {
                            coordinator.switchSlowLaneToLocalCLI()
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .controlSize(.small)
                    }

                    Button("去设置配置 AI 引擎") {
                        coordinator.selectedSettingsTab = .aiSidebar
                        onOpenSettings()
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if !coordinator.isReplaySimulating && !coordinator.isSessionActive {
                        Button {
                            Task { await coordinator.startQuickSampleReplay() }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 8.5))
                                Text("免配置跑内建演练")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(.purple.opacity(0.96))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.purple.opacity(0.18), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.purple.opacity(0.5), lineWidth: 0.7)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.7)
        )
    }

    private var emptyStateTitle: String {
        if coordinator.cardFilterKind != nil {
            return "当前分类暂无卡片"
        }
        if coordinator.aiEgressDisabled {
            return "本场已关闭 AI 外发"
        }
        if !coordinator.isSidebarChannelAvailable {
            return "配置轻量 API 或本地 CLI 开启右侧实时知识流"
        }
        return "右侧实时 AI 侧边栏已就绪"
    }

    private var emptyStateSubtitle: String {
        if coordinator.cardFilterKind != nil {
            return "切换「全部」查看其他类型卡片，或在左栏选中任意原话直接提问。"
        }
        if coordinator.aiEgressDisabled {
            return "侧边栏与远端 AI 问答均已静默暂停；左栏选句仍可直抛本地 agy / 终端 Agent 或复制上下文。"
        }
        if !coordinator.isSidebarChannelAvailable {
            if coordinator.isLocalCLIAvailable {
                return "已检测到本地 CLI（\(coordinator.config.localCLIAgent.displayName)），可直接划句提问与生成终稿纪要；若需自动生成右侧实时卡片，可在设置中配置轻量 API 或将慢通道切换为「本地 CLI 引擎」。"
            }
            return "推荐使用 DeepSeek 等低价 Flash 模型驱动快慢双通道，或在设置中启用本地 CLI 引擎（Codex / Claude / Gemini / agy）免 API Key；也可通过左栏选句直接丢给本地 agy 或剪贴板。"
        }
        let bookmarkKey = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.microBookmark.rawValue)
        let bookmarkHint = bookmarkKey.isEmpty ? "微书签" : "\(bookmarkKey) 书签"
        return "开始录制后，快通道每 20–40s 自动提炼「概念/扩展」，慢通道每 2–3 分钟或\(bookmarkHint)扫描「注意」风险；点击卡片标题或时间戳即可高亮回跳左栏原话。"
    }

    private var statusPillDotColor: Color {
        if coordinator.bridgeStatus.isConnected { return .mint }
        if coordinator.isOpenAIAPIReady { return .mint }
        if coordinator.isLocalCLIAvailable { return .cyan }
        return Color.gray.opacity(0.6)
    }

    private var statusPillLabel: String {
        if coordinator.bridgeStatus.isConnected { return "伴侣在线" }
        if coordinator.isOpenAIAPIReady { return "API 模式" }
        if coordinator.isLocalCLIAvailable { return "本地 CLI" }
        return "离线"
    }

    private var statusPillTextColor: Color {
        if coordinator.bridgeStatus.isConnected { return .mint }
        if coordinator.isOpenAIAPIReady { return .mint }
        if coordinator.isLocalCLIAvailable { return .cyan }
        return .white.opacity(0.72)
    }

    private var statusPillHelpText: String {
        if coordinator.bridgeStatus.isConnected {
            return "Chrome 伴侣插件已连接（\(coordinator.bridgeStatus.loggedInProviders.count) 个网页模型已登录）"
        }
        if coordinator.isOpenAIAPIReady {
            if coordinator.isLocalCLIAvailable {
                return "轻量 API 已就绪（\(coordinator.config.openAICompatModel)）· 本地 CLI（\(coordinator.config.localCLIAgent.displayName)）可用 · Chrome 伴侣插件未连接"
            }
            return "轻量 API 已就绪（\(coordinator.config.openAICompatModel)）· Chrome 伴侣插件未连接（ws://127.0.0.1:\(String(coordinator.config.bridgePort))/ws）"
        }
        if coordinator.isLocalCLIAvailable {
            return "本地 CLI 引擎已就绪（\(coordinator.config.localCLIAgent.displayName)）· 免 Chrome / 免额外 API Key；Chrome 伴侣插件未连接（ws://127.0.0.1:\(String(coordinator.config.bridgePort))/ws）"
        }
        return "Chrome 伴侣插件未连接（ws://127.0.0.1:\(String(coordinator.config.bridgePort))/ws），且未配置轻量 API 或本地 CLI"
    }

    private var footerStatusTooltip: String {
        if coordinator.aiEgressDisabled {
            return "本场已关闭 AI 外发，侧边栏分析、网页/API/本地 CLI 问答与终稿纪要均已暂停"
        }
        var parts: [String] = [
            "快通道：\(coordinator.config.fastLaneChannel.displayName)",
            "慢通道：\(coordinator.config.slowLaneChannel.displayName)"
        ]
        if coordinator.isLocalCLIAvailable {
            parts.append("本地 CLI 就绪：\(coordinator.config.localCLIAgent.displayName)")
        }
        if coordinator.isOpenAIAPIReady {
            parts.append("轻量 API 就绪：\(coordinator.config.openAICompatModel)")
        }
        if coordinator.bridgeStatus.isConnected {
            parts.append("伴侣插件在线（\(coordinator.bridgeStatus.loggedInProviders.count) 个网页登录）")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - v1.6 Tactical Advisor Dock & Live Banners

    private var shouldShowSlashRecipeAutocomplete: Bool {
        guard !coordinator.isSlashAutocompleteDismissed,
              !coordinator.matchedSlashRecipes.isEmpty else { return false }
        let leadingTrimmed = coordinator.tacticalInputText.drop(while: \.isWhitespace)
        return leadingTrimmed.hasPrefix("/") && !leadingTrimmed.contains(where: \.isWhitespace)
    }

    private func clampedSlashIndex(for recipes: [TacticalRecipe]) -> Int {
        guard !recipes.isEmpty else { return 0 }
        return min(max(0, coordinator.selectedSlashIndex), recipes.count - 1)
    }

    private func submitTacticalOrSelectedSlashRecipe() {
        if shouldShowSlashRecipeAutocomplete {
            let recipes = coordinator.matchedSlashRecipes
            if !recipes.isEmpty {
                let recipe = recipes[clampedSlashIndex(for: recipes)]
                coordinator.selectTacticalRecipe(recipe)
                return
            }
        }
        guard canSubmitTacticalInput else { return }
        coordinator.submitTacticalInput()
    }

    private var canSubmitTacticalInput: Bool {
        !coordinator.aiEgressDisabled
            && !coordinator.isRunningTacticalAsk
            && !coordinator.tacticalInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func incomingQuestionBanner(_ question: DetectedIncomingQuestion) -> some View {
        HStack(alignment: .center, spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.orange, .cyan],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 2.5, height: 22)

            Text("⚡ 对方刚提问：「\(question.questionText)」")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.96))
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .help("\(question.speakerLabel) · \(question.matchedReason)\n\(question.questionText)")

            Spacer(minLength: 4)

            Button {
                coordinator.answerPendingIncomingQuestion()
            } label: {
                Text("💬 怎么回")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        LinearGradient(
                            colors: [.orange, .yellow.opacity(0.95)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(coordinator.aiEgressDisabled || coordinator.isRunningTacticalAsk)
            .opacity(coordinator.aiEgressDisabled ? 0.45 : 1.0)
            .help(coordinator.aiEgressDisabled ? "本场已关闭 AI 外发" : "针对此提问立刻生成 0.5 秒口播提纲\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.tacticalWhatToSay.rawValue))")

            Button {
                coordinator.dismissIncomingQuestion()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("忽略本次提问提醒")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            LinearGradient(
                colors: [Color.orange.opacity(0.18), Color.cyan.opacity(0.14)],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    private func pendingScreenContextStrip(_ snapshot: ScreenContextSnapshot) -> some View {
        let ocrPreview = snapshot.ocrText.prefix(240)
        let titleSuffix = snapshot.windowTitle.isEmpty ? "" : " — \(snapshot.windowTitle)"
        let hasImage = snapshot.hasImageData
        let canAttachImage = coordinator.supportsTacticalImageAttachment && hasImage
        let imageStatusCaption: String? = if !coordinator.supportsTacticalImageAttachment {
            "当前通道仅传本地 OCR 文字"
        } else if !hasImage {
            "需重新截屏以附带原图"
        } else {
            nil
        }
        let toggleHelp: String = if !coordinator.supportsTacticalImageAttachment {
            "当前通道仅支持纯文本，仅发送本地 OCR 文字；连接 Chrome 伴侣插件并登录网页 AI 后可附带同帧原图"
        } else if !hasImage {
            "当前快照不含原图，需重新截屏以附带原图"
        } else {
            "下次参谋提问时附带当前同帧压缩图（默认仅发送本地 OCR 文字，更省 Token）"
        }

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("📸 屏幕上下文 · \(snapshot.sourceAppName)（\(snapshot.ocrText.count) 字 OCR）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.cyan.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("\(snapshot.sourceAppName)\(titleSuffix)\n\(ocrPreview)")

                Spacer(minLength: 4)

                Toggle(isOn: $coordinator.includeScreenImageOnNextAsk) {
                    Text("带图")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(canAttachImage ? .white.opacity(0.84) : .white.opacity(0.4))
                }
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .fixedSize()
                .disabled(!canAttachImage)
                .help(toggleHelp)

                Button {
                    coordinator.clearPendingScreenSnapshot()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(minWidth: 18, minHeight: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("清除当前待注入的屏幕上下文")
            }

            if let imageStatusCaption {
                Text(imageStatusCaption)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.cyan.opacity(0.10))
    }

    private var slashRecipeAutocompleteStrip: some View {
        let recipes = coordinator.matchedSlashRecipes
        let activeIdx = clampedSlashIndex(for: recipes)
        return Group {
            if recipes.count > 4 {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        slashRecipeAutocompleteList(recipes, activeIndex: activeIdx)
                    }
                    .frame(height: 124)
                    .onChange(of: activeIdx) { _, newIdx in
                        if recipes.indices.contains(newIdx) {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(recipes[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            } else {
                slashRecipeAutocompleteList(recipes, activeIndex: activeIdx)
            }
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.96)))
    }

    private func slashRecipeAutocompleteList(_ recipes: [TacticalRecipe], activeIndex: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(recipes.enumerated()), id: \.element.id) { index, recipe in
                let isSelected = (index == activeIndex)
                Button {
                    coordinator.selectTacticalRecipe(recipe)
                } label: {
                    HStack(spacing: 6) {
                        Text(recipe.slashCommand)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSelected ? .white : .cyan)
                            .fixedSize()

                        if !recipe.title.isEmpty {
                            Text(recipe.title)
                                .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white.opacity(0.95) : .white.opacity(0.78))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 4)

                        Text("\(recipe.windowSeconds)s")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(isSelected ? .white.opacity(0.72) : .white.opacity(0.4))

                        if isSelected {
                            Text("↩")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.cyan)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.cyan.opacity(0.22), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(
                        isSelected ? Color.cyan.opacity(0.20) : Color.white.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.cyan.opacity(0.75) : Color.cyan.opacity(0.22),
                                lineWidth: isSelected ? 1.0 : 0.6
                            )
                    )
                    .contentShape(Rectangle())
                }
                .id(recipe.id)
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        coordinator.selectedSlashIndex = index
                    }
                }
                .help(recipe.promptTemplate.isEmpty ? recipe.title : recipe.promptTemplate)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var tacticalAdvisorDock: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Row 1: One-Tap Tactical Chips + On-Demand Screen OCR Capture
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    tacticalChipButton(
                        title: "💬 怎么回",
                        tint: .cyan,
                        isPrimary: true,
                        helpText: "基于最近 90 秒给出 3 条口播提纲\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.tacticalWhatToSay.rawValue))"
                    ) {
                        coordinator.triggerTacticalChip(.whatToSay)
                    }

                    tacticalChipButton(
                        title: "❓ 犀利追问",
                        tint: .orange,
                        isPrimary: false,
                        helpText: "直击假设漏洞与边界隐患，生成可当场发问的犀利追问"
                    ) {
                        coordinator.triggerTacticalChip(.sharpFollowUp)
                    }

                    tacticalChipButton(
                        title: "⏪ 近2分速览",
                        tint: .purple,
                        isPrimary: false,
                        helpText: "极简速览最近 2 分钟的讨论主线、共识与待收敛分歧"
                    ) {
                        coordinator.triggerTacticalChip(.recapLast2Min)
                    }

                    tacticalChipButton(
                        title: "💡 找更优解",
                        tint: .mint,
                        isPrimary: false,
                        helpText: "判断是否存在更稳健、更低成本或更易回滚的替代方案"
                    ) {
                        coordinator.triggerTacticalChip(.betterSolution)
                    }

                    Button {
                        coordinator.captureScreenContextOnDemand(includeImage: coordinator.includeScreenImageOnNextAsk)
                    } label: {
                        HStack(spacing: 3.5) {
                            if coordinator.isCapturingScreenContext {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.68)
                                    .frame(width: 11, height: 11)
                            } else {
                                Text("📸")
                                    .font(.system(size: 10))
                            }
                            Text("截屏")
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(coordinator.pendingScreenSnapshot != nil ? .cyan : .white.opacity(0.86))
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 4)
                        .background(
                            coordinator.pendingScreenSnapshot != nil ? Color.cyan.opacity(0.22) : Color.white.opacity(0.07),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    coordinator.pendingScreenSnapshot != nil ? Color.cyan.opacity(0.62) : Color.white.opacity(0.14),
                                    lineWidth: 0.7
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(coordinator.isCapturingScreenContext)
                    .help("按需抓取当前屏幕本地 OCR 文字入参\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.captureScreenOCR.rawValue))")
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Row 2: Live 5-Word Thought Expansion / `/` Recipe Input
            HStack(spacing: 6) {
                TextField("敲 5 字想法回车扩口播，或输 / 调参谋指令…", text: $coordinator.tacticalInputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .layoutPriority(0)
                    .focused($isTacticalInputFocused)
                    .disabled(coordinator.aiEgressDisabled)
                    .onKeyPress(.upArrow) {
                        guard !isIMEComposing(), shouldShowSlashRecipeAutocomplete else { return .ignored }
                        let count = coordinator.matchedSlashRecipes.count
                        guard count > 0 else { return .ignored }
                        coordinator.selectedSlashIndex = (clampedSlashIndex(for: coordinator.matchedSlashRecipes) - 1 + count) % count
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard !isIMEComposing(), shouldShowSlashRecipeAutocomplete else { return .ignored }
                        let count = coordinator.matchedSlashRecipes.count
                        guard count > 0 else { return .ignored }
                        coordinator.selectedSlashIndex = (clampedSlashIndex(for: coordinator.matchedSlashRecipes) + 1) % count
                        return .handled
                    }
                    .onKeyPress(.tab) {
                        guard !isIMEComposing(), shouldShowSlashRecipeAutocomplete else { return .ignored }
                        let recipes = coordinator.matchedSlashRecipes
                        guard !recipes.isEmpty else { return .ignored }
                        let recipe = recipes[clampedSlashIndex(for: recipes)]
                        coordinator.tacticalInputText = recipe.slashCommand + " "
                        isTacticalInputFocused = true
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard !isIMEComposing(), shouldShowSlashRecipeAutocomplete else { return .ignored }
                        coordinator.isSlashAutocompleteDismissed = true
                        return .handled
                    }
                    .onSubmit {
                        guard !isIMEComposing() else { return }
                        submitTacticalOrSelectedSlashRecipe()
                    }

                let canPinAnchor = !coordinator.tacticalInputText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty
                Button {
                    let draft = coordinator.tacticalInputText
                    if coordinator.addSteeringAnchor(draft) {
                        coordinator.tacticalInputText = ""
                    }
                } label: {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(canPinAnchor ? .orange : .white.opacity(0.24))
                        .frame(width: 22, height: 22)
                        .background(
                            canPinAnchor ? Color.orange.opacity(0.15) : Color.clear,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canPinAnchor)
                .help("将当前输入钉为本场关注锚点，让慢通道持续盯防是否解决")

                if coordinator.isRunningTacticalAsk {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 22, height: 22)
                } else {
                    let isSlashInput = coordinator.tacticalInputText.trimmingCharacters(in: .whitespaces).hasPrefix("/")
                    Button {
                        submitTacticalOrSelectedSlashRecipe()
                    } label: {
                        Image(systemName: isSlashInput ? "sparkles" : "arrow.up.circle.fill")
                            .font(.system(size: isSlashInput ? 11.5 : 14, weight: .semibold))
                            .foregroundStyle(canSubmitTacticalInput ? .cyan : .white.opacity(0.26))
                            .frame(width: 22, height: 22)
                            .background(
                                isSlashInput && canSubmitTacticalInput ? Color.cyan.opacity(0.16) : Color.clear,
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmitTacticalInput)
                    .help(coordinator.aiEgressDisabled ? "本场已关闭 AI 外发" : "回车扩写为 0.5 秒口播提纲或执行 / 参谋指令\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.focusTacticalDock.rawValue))")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(minWidth: 0, maxWidth: .infinity)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .strokeBorder(
                        isTacticalInputFocused ? Color.cyan.opacity(0.58) : Color.white.opacity(0.14),
                        lineWidth: isTacticalInputFocused ? 0.9 : 0.7
                    )
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.96)))
    }

    private func tacticalChipButton(
        title: String,
        tint: Color,
        isPrimary: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        let disabled = coordinator.aiEgressDisabled || coordinator.isRunningTacticalAsk
        return Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: isPrimary ? .bold : .semibold))
                .lineLimit(1)
                .foregroundStyle(isPrimary ? .white : .white.opacity(0.9))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    tint.opacity(isPrimary ? 0.30 : 0.16),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(isPrimary ? 0.72 : 0.42), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(disabled)
        .opacity(disabled ? 0.48 : 1.0)
        .help(coordinator.aiEgressDisabled ? "本场已关闭 AI 外发" : helpText)
    }

    // MARK: - Footer Status Bar

    private var footerStatusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusIndicatorColor)
                .frame(width: 6, height: 6)

            Text(coordinator.sidebarStatusDisplayText)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(0)
                .help(footerStatusTooltip)

            if !coordinator.isSidebarChannelAvailable && !coordinator.aiEgressDisabled {
                Button("去设置") {
                    coordinator.selectedSettingsTab = .aiSidebar
                    onOpenSettings()
                }
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.cyan)
                .buttonStyle(.plain)
                .fixedSize()
            }

            Spacer(minLength: 4)

            if coordinator.knowledgeIndexedChunkCount > 0 {
                Button {
                    coordinator.rebuildSessionKnowledgeIndex()
                } label: {
                    Text("📚 已索引 \(String(coordinator.knowledgeIndexedChunkCount)) 段")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.cyan.opacity(0.92))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.cyan.opacity(0.32), lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("已按需内存索引 \(String(coordinator.knowledgeIndexedFileCount)) 份绑定文档，提问时自动召回引用")
            }

            let usage = coordinator.sessionUsageSummary
            if usage.callCount > 0 {
                Text("已用 \(usage.totalTokens) Tokens · \(usage.callCount) 次")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .fixedSize()
                    .help("本场累计：输入 \(usage.promptTokens) / 输出 \(usage.completionTokens) / 调用 \(usage.callCount) 次（成功 \(usage.successCount)）")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(Color.black.opacity(0.22))
    }

    private var statusIndicatorColor: Color {
        if coordinator.isReplaySimulating {
            return coordinator.isReplayPaused ? .orange : .purple
        }
        if coordinator.aiEgressDisabled { return .red }
        if !coordinator.isSidebarChannelAvailable { return .gray }
        switch coordinator.sidebarStatus {
        case .running: return .mint
        case .coolingDown: return .orange
        case .pausedByUser, .pausedByEgressDisabled: return .yellow
        case .idle: return .cyan.opacity(0.7)
        }
    }

    private func kindColor(_ kind: InsightCard.Kind) -> Color {
        switch kind {
        case .concept: return .blue
        case .caution: return .orange
        case .extension: return .purple
        case .qa: return .teal
        }
    }

    private func renderedMarkdownText(_ raw: String) -> some View {
        MarkdownContentView(markdown: raw, baseFontSize: 11.5)
    }
}
