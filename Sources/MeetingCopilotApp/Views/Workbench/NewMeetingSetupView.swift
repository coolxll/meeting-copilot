import MeetingCopilotCore
import SwiftUI

/// Centered "New Meeting Setup Card" rendered in `WorkbenchView` during `.newDraft` mode.
/// Keeps all creation-time controls (title, dual vs. mic-only audio, microphone, scenario pills
/// defaulting to Auto, optional pre-meeting context, and primary Start Recording CTA) front-and-center
/// without cluttering the top bar. Zero view-local state macros: all mutable state lives on `coordinator`.
public struct NewMeetingSetupView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    Spacer(minLength: 10)

                    setupCard
                        .frame(maxWidth: 540)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)

                    Spacer(minLength: 10)
                }
                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Main Setup Card

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            titleSection
            audioModeAndMicSection
            scenarioSection
            preMeetingContextSection
            footerSection
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
    }

    // MARK: - 1. Header + Optional Calendar Pill

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("开始新会议")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)

                Text("所有选项均有默认值，可直接开录")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }

            if let meeting = coordinator.activeUpcomingCalendarMeeting,
               !coordinator.setupCalendarBannerDismissed {
                HStack(spacing: 7) {
                    Text("📅 即将开始：\(meeting.title)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.cyan.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Button("一键填入") {
                        coordinator.applyCalendarPrefillTitle()
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.28), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.55), lineWidth: 0.7))
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("将日程标题「\(meeting.title)」填入会议标题")

                    Button {
                        coordinator.dismissSetupCalendarBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(width: 18, height: 18)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("忽略本次日程提示")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.cyan.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.cyan.opacity(0.28), lineWidth: 0.8)
                )
            }
        }
    }

    // MARK: - 2. Title Input

    private var titleSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("会议标题")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.76))

            TextField(
                "输入会议标题（可选，留空按时间自动命名）",
                text: $coordinator.sessionTitleDraft
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.9)
            )
            .onSubmit {
                Task { await coordinator.commitSessionTitle() }
            }
        }
    }

    // MARK: - 3. Audio Mode (Dual vs. Mic-Only) + Microphone Selector

    private var audioModeAndMicSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("收音方式")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.76))

            HStack(spacing: 10) {
                audioModeCard(
                    mode: .dual,
                    icon: "waveform",
                    title: "双轨 · 线上会议",
                    subtitle: "系统音 + 麦克风 · 腾讯/飞书/Zoom",
                    accent: .cyan
                )

                audioModeCard(
                    mode: .micOnly,
                    icon: "mic.fill",
                    title: "仅麦克风 · 线下当面",
                    subtitle: "纯麦克风收音 · 会议室/面聊",
                    accent: .green
                )
            }

            // Compact single-line microphone selector + quick test button
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("🎙 麦克风")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .fixedSize()
                }

                Menu {
                    Button {
                        Task { await coordinator.selectMicrophone(uid: "") }
                    } label: {
                        Label(
                            "跟随系统默认",
                            systemImage: coordinator.config.preferredMicrophoneUID.isEmpty ? "checkmark" : "circle"
                        )
                    }

                    if !coordinator.availableMicrophones.isEmpty {
                        ForEach(coordinator.availableMicrophones) { device in
                            Button {
                                Task { await coordinator.selectMicrophone(uid: device.uid) }
                            } label: {
                                Label(
                                    microphoneLabel(device),
                                    systemImage: coordinator.config.preferredMicrophoneUID == device.uid ? "checkmark" : "mic"
                                )
                            }
                        }
                    }

                    Divider()

                    Button {
                        coordinator.refreshAvailableMicrophones()
                    } label: {
                        Label("刷新设备列表", systemImage: "arrow.clockwise")
                    }

                    Button {
                        coordinator.selectedSettingsTab = .audioAndASR
                        onOpenSettings()
                    } label: {
                        Label("打开设置测麦…", systemImage: "waveform")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(coordinator.activeMicrophoneDisplayName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.7)
                    )
                }
                .menuStyle(.borderlessButton)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .help("选择录制使用的麦克风输入设备")

                Button {
                    coordinator.selectedSettingsTab = .audioAndASR
                    onOpenSettings()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9.5))
                        Text("测麦")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.78))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(Color.white.opacity(0.07), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("打开「音频与转写」设置进行实时测麦")
            }
            .padding(.top, 2)
        }
    }

    private func audioModeCard(
        mode: RecordingMode,
        icon: String,
        title: String,
        subtitle: String,
        accent: Color
    ) -> some View {
        let isSelected = (coordinator.activeRecordingMode == mode)
        return Button {
            guard coordinator.activeRecordingMode != mode else { return }
            Task { await coordinator.toggleRecordingMode() }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isSelected ? accent : .white.opacity(0.65))
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12))
                        .foregroundStyle(isSelected ? accent : .white.opacity(0.28))
                }

                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(isSelected ? .white.opacity(0.78) : .white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.14) : Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? accent.opacity(0.75) : Color.white.opacity(0.11),
                        lineWidth: isSelected ? 1.15 : 0.8
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 4. Scenario Pills (Default: Auto)

    private var scenarioSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("会议场景")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.76))
                    .fixedSize()

                Spacer(minLength: 4)

                Text(coordinator.activeScenario.shortHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(ScenarioProfile.allCases) { profile in
                        scenarioPill(profile)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(Array(ScenarioProfile.allCases.prefix(3))) { profile in
                            scenarioPill(profile)
                        }
                    }
                    HStack(spacing: 6) {
                        ForEach(Array(ScenarioProfile.allCases.dropFirst(3))) { profile in
                            scenarioPill(profile)
                        }
                    }
                }
            }
        }
    }

    private func scenarioPill(_ profile: ScenarioProfile) -> some View {
        let isSelected = (coordinator.activeScenario == profile)
        let title = (profile == .auto) ? "✨ \(profile.displayName)" : profile.displayName
        return Button {
            Task { await coordinator.updateScenario(profile) }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : .white.opacity(0.72))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(
                    isSelected
                        ? LinearGradient(
                            colors: [Color.cyan.opacity(0.32), Color.indigo.opacity(0.38)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        : LinearGradient(
                            colors: [Color.white.opacity(0.06), Color.white.opacity(0.06)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isSelected ? Color.cyan.opacity(0.72) : Color.white.opacity(0.11),
                            lineWidth: isSelected ? 1.0 : 0.7
                        )
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(profile.shortHint)
    }

    // MARK: - 5. Pre-Meeting Context (Compact Optional Row)

    private var preMeetingContextSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    Text("会前资料")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.76))
                        .fixedSize()

                    boundDirsPill
                    contextFilesPill
                    steeringAnchorsPill

                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("会前资料")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.76))

                    HStack(spacing: 6) {
                        boundDirsPill
                        contextFilesPill
                        steeringAnchorsPill
                    }
                }
            }

            if coordinator.showSetupAnchorComposer {
                HStack(spacing: 6) {
                    TextField(
                        "输入希望 AI 重点盯防的讨论要点，回车添加…",
                        text: $coordinator.setupAnchorDraft
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.yellow.opacity(0.35), lineWidth: 0.7)
                    )
                    .onSubmit {
                        coordinator.submitSetupAnchorDraft()
                    }

                    Button("添加") {
                        coordinator.submitSetupAnchorDraft()
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(Color.yellow.opacity(0.28), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.yellow.opacity(0.5), lineWidth: 0.7)
                    )
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(coordinator.setupAnchorDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if !coordinator.steeringAnchors.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(coordinator.steeringAnchors) { anchor in
                            HStack(spacing: 4) {
                                Text("📌 \(anchor.text)")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.yellow.opacity(0.95))
                                    .lineLimit(1)
                                Button {
                                    coordinator.removeSteeringAnchor(anchor.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                .buttonStyle(.plain)
                                .help("移除该讨论重点")
                            }
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3)
                            .background(Color.yellow.opacity(0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.yellow.opacity(0.32), lineWidth: 0.7))
                        }
                    }
                }
            }
        }
    }

    private var boundDirsPill: some View {
        let count = coordinator.activeBoundDirs.count
        return HStack(spacing: 4) {
            Button {
                coordinator.pickBoundDirectories()
            } label: {
                Text(count > 0 ? "📁 代码目录 (\(count))" : "📁 代码目录")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(count > 0 ? .indigo.opacity(0.95) : .white.opacity(0.78))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            if count > 0 {
                Button {
                    coordinator.clearBoundDirectories()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .help("清空已绑定的代码目录")
            }
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 4.5)
        .background(count > 0 ? Color.indigo.opacity(0.18) : Color.white.opacity(0.06), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                count > 0 ? Color.indigo.opacity(0.5) : Color.white.opacity(0.11),
                lineWidth: 0.7
            )
        )
        .fixedSize()
        .help(
            count > 0
                ? "已绑定：\(coordinator.activeBoundDirs.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "、"))（点击继续添加）"
                : "绑定本地项目目录，供会中 Agent 查代码"
        )
    }

    private var contextFilesPill: some View {
        let count = coordinator.activeContextFiles.count
        return HStack(spacing: 4) {
            Button {
                coordinator.pickContextFiles()
            } label: {
                Text(count > 0 ? "📄 参考文档 (\(count))" : "📄 参考文档")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(count > 0 ? .cyan : .white.opacity(0.78))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            if count > 0 {
                Button {
                    coordinator.clearContextFiles()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .help("清空已挂载的参考文档")
            }
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 4.5)
        .background(count > 0 ? Color.cyan.opacity(0.16) : Color.white.opacity(0.06), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                count > 0 ? Color.cyan.opacity(0.45) : Color.white.opacity(0.11),
                lineWidth: 0.7
            )
        )
        .fixedSize()
        .help(
            count > 0
                ? "已挂载：\(coordinator.activeContextFiles.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "、"))（点击继续添加）"
                : "挂载会前 Markdown / 文本 / 源码参考资料"
        )
    }

    private var steeringAnchorsPill: some View {
        let count = coordinator.steeringAnchors.count
        let isHighlighted = coordinator.showSetupAnchorComposer || count > 0
        return Button {
            coordinator.showSetupAnchorComposer.toggle()
        } label: {
            Text(count > 0 ? "📌 讨论重点 (\(count))" : "📌 讨论重点")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isHighlighted ? .yellow : .white.opacity(0.78))
                .lineLimit(1)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 4.5)
                .background(isHighlighted ? Color.yellow.opacity(0.15) : Color.white.opacity(0.06), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        isHighlighted ? Color.yellow.opacity(0.45) : Color.white.opacity(0.11),
                        lineWidth: 0.7
                    )
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("预设本场会议希望 AI 持续盯防的讨论议题，开录后自动带入")
    }

    // MARK: - 6. Readiness Hint & Primary Action Footer

    private var readinessWarningSummary: String? {
        guard !coordinator.aiEgressDisabled else { return nil }
        var issues: [String] = []
        if !coordinator.isMicrophoneReady {
            issues.append("麦克风未授权")
        } else if coordinator.isActiveMicrophoneLikelyVirtualOrRemote {
            issues.append("当前为虚拟/远端麦克风")
        }
        if !coordinator.isRealtimeASRConfigured {
            issues.append("实时转写未配置")
        }
        if !coordinator.isAnyAIEngineReady {
            issues.append("AI 模型未配置")
        }
        guard !issues.isEmpty else { return nil }
        return "待检查：\(issues.joined(separator: " · "))"
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let summary = readinessWarningSummary {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Text(summary)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("前往设置") {
                        if !coordinator.isMicrophoneReady
                            || coordinator.isActiveMicrophoneLikelyVirtualOrRemote
                            || !coordinator.isRealtimeASRConfigured {
                            coordinator.selectedSettingsTab = .audioAndASR
                        } else {
                            coordinator.selectedSettingsTab = .aiSidebar
                        }
                        onOpenSettings()
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 3.5)
                    .background(Color.indigo.opacity(0.78), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.6))
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.7)
                )
            }

            HStack(spacing: 10) {
                Button {
                    Task { await coordinator.startNewSession() }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 8, height: 8)
                        Text(coordinator.isTransitioningSession ? "正在启动…" : "开始录制")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        LinearGradient(
                            colors: [Color.red.opacity(0.92), Color(red: 0.82, green: 0.14, blue: 0.18)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                    )
                    .shadow(color: Color.red.opacity(0.28), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .disabled(coordinator.isTransitioningSession)
                .help("立即开始新会议录制")

                if !coordinator.recentSessions.isEmpty && !coordinator.showHistoryDrawer {
                    Button {
                        coordinator.toggleHistoryDrawer()
                    } label: {
                        Text("查看历史会话 (\(coordinator.recentSessions.count))")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("展开左侧历史会议列表抽屉")
                }
            }
            .padding(.top, 2)
        }
    }

    private func microphoneLabel(_ device: AudioInputDeviceInfo) -> String {
        var tags: [String] = []
        if device.isDefault { tags.append("[默认]") }
        if device.isLikelyVirtualOrRemote { tags.append("[虚拟/远端]") }
        guard !tags.isEmpty else { return device.name }
        return "\(device.name) \(tags.joined(separator: " "))"
    }
}
