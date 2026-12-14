import MeetingCopilotCore
import SwiftUI

/// Centered "New Meeting Setup Card" rendered in `WorkbenchView` during `.newDraft` mode.
/// Keeps all creation-time controls (title, dual vs. mic-only audio, microphone, scenario pills
/// defaulting to Auto, optional pre-meeting context, pre-recording privacy mode, and primary
/// Start Recording CTA) front-and-center without cluttering the top bar.
public struct NewMeetingSetupView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    @FocusState private var isTitleFocused: Bool
    @FocusState private var isSetupAnchorFocused: Bool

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
        .onChange(of: coordinator.showSetupAnchorComposer) { _, shown in
            if shown {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if coordinator.showSetupAnchorComposer {
                        isSetupAnchorFocused = true
                    }
                }
            } else {
                isSetupAnchorFocused = false
            }
        }
        .onChange(of: coordinator.showSetupBoundDirsPopover) { _, shown in
            if !shown {
                coordinator.confirmClearSetupBoundDirs = false
            }
        }
        .onChange(of: coordinator.showSetupContextFilesPopover) { _, shown in
            if !shown {
                coordinator.confirmClearSetupContextFiles = false
            }
        }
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
                            .frame(minWidth: 18, minHeight: 18)
                            .background(Color.white.opacity(0.08), in: Circle())
                            .contentShape(Rectangle())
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
            .focused($isTitleFocused)
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isTitleFocused ? Color.cyan.opacity(0.55) : Color.white.opacity(0.14),
                        lineWidth: 0.9
                    )
            )
            .onSubmit {
                guard !isIMEComposing() else { return }
                coordinator.sessionTitleDraft = coordinator.sessionTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await coordinator.commitSessionTitle() }
                isTitleFocused = false
            }
            .onExitCommand {
                isTitleFocused = false
            }
            .onChange(of: isTitleFocused) { wasFocused, isFocused in
                if wasFocused && !isFocused {
                    Task { await coordinator.commitSessionTitle() }
                }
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
                    mode: .micOnly,
                    icon: "mic.fill",
                    title: "仅麦克风 · 线下当面",
                    subtitle: "纯麦克风收音 · 会议室/面聊",
                    accent: .green
                )

                audioModeCard(
                    mode: .dual,
                    icon: "waveform",
                    title: "双轨 · 线上会议",
                    subtitle: "系统音 + 麦克风 · 腾讯/飞书/Zoom",
                    accent: .cyan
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
                .menuIndicator(.hidden)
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

            // Compact single-line per-meeting ASR streaming backend override selector
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("⚡ 转写引擎")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .fixedSize()

                    Menu {
                        Button {
                            coordinator.selectDraftASRStreamingBackend(nil)
                        } label: {
                            Label(
                                "跟随默认（\(coordinator.config.asrStreamingBackend.shortSetupLabel)）",
                                systemImage: coordinator.draftASRStreamingBackend == nil ? "checkmark" : "circle"
                            )
                        }

                        Divider()

                        ForEach(RealtimeASRBackendKind.allCases) { backend in
                            Button {
                                coordinator.selectDraftASRStreamingBackend(backend)
                            } label: {
                                Label(
                                    backend.displayName,
                                    systemImage: coordinator.draftASRStreamingBackend == backend ? "checkmark" : "waveform"
                                )
                            }
                        }

                        Divider()

                        Button {
                            coordinator.selectedSettingsTab = .audioAndASR
                            onOpenSettings()
                        } label: {
                            Label("打开「音频与转写」设置…", systemImage: "gearshape")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if let overridden = coordinator.draftASRStreamingBackend {
                                Text(overridden.shortSetupLabel)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text("本场")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.cyan)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.cyan.opacity(0.16), in: Capsule())
                            } else {
                                Text("默认 · \(coordinator.config.asrStreamingBackend.shortSetupLabel)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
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
                    .menuIndicator(.hidden)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .help("仅覆盖本场会议使用的实时转写引擎，不修改全局默认设置")
                }

                if coordinator.aiEgressDisabled && coordinator.effectiveDraftASRStreamingBackend != .asrHub {
                    Text("已开启本地隐私模式：开录后将自动走自控 asr-hub")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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
            coordinator.selectDraftRecordingMode(mode)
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
                    Text("会前准备")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.76))
                        .fixedSize()

                    boundDirsPill
                    contextFilesPill
                    steeringAnchorsPill

                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("会前准备")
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
                        "输入希望 AI 重点盯防的讨论要点，回车添加，Esc 取消…",
                        text: $coordinator.setupAnchorDraft
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .focused($isSetupAnchorFocused)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.yellow.opacity(0.35), lineWidth: 0.7)
                    )
                    .onSubmit {
                        guard !isIMEComposing() else { return }
                        coordinator.submitSetupAnchorDraft()
                    }
                    .onExitCommand {
                        coordinator.setupAnchorDraft = ""
                        coordinator.showSetupAnchorComposer = false
                        isSetupAnchorFocused = false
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
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        if coordinator.showSetupAnchorComposer {
                            isSetupAnchorFocused = true
                        }
                    }
                }
                .onExitCommand {
                    coordinator.setupAnchorDraft = ""
                    coordinator.showSetupAnchorComposer = false
                    isSetupAnchorFocused = false
                }
            }

            if !coordinator.steeringAnchors.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(coordinator.steeringAnchors) { anchor in
                            HStack(spacing: 3) {
                                Text("📌 \(anchor.text)")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.yellow.opacity(0.95))
                                    .lineLimit(1)
                                Button {
                                    coordinator.removeSteeringAnchor(anchor.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.6))
                                        .frame(minWidth: 18, minHeight: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("移除该讨论重点")
                            }
                            .padding(.leading, 7.5)
                            .padding(.trailing, 3.5)
                            .padding(.vertical, 2)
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
        return Button {
            if count > 0 {
                coordinator.showSetupBoundDirsPopover.toggle()
            } else {
                coordinator.pickBoundDirectories()
            }
        } label: {
            HStack(spacing: 4) {
                Text(count > 0 ? "📁 代码目录 (\(count))" : "📁 代码目录")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(count > 0 ? .indigo.opacity(0.95) : .white.opacity(0.78))
                    .lineLimit(1)
                if count > 0 {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.indigo.opacity(0.85))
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
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $coordinator.showSetupBoundDirsPopover, arrowEdge: .bottom) {
            boundDirsManagementPopover
        }
        .help(
            count > 0
                ? "已绑定：\(coordinator.activeBoundDirs.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "、"))（点击管理或继续添加）"
                : "绑定本地项目目录，供会中 Agent 查代码"
        )
    }

    private var boundDirsManagementPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已绑定代码目录 (\(coordinator.activeBoundDirs.count))")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("继续添加…") {
                    coordinator.pickBoundDirectories()
                }
                .controlSize(.small)
            }

            if coordinator.activeBoundDirs.isEmpty {
                Text("尚未绑定任何本地项目目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(coordinator.activeBoundDirs.enumerated()), id: \.element) { idx, dir in
                            HStack(spacing: 6) {
                                if idx == 0 {
                                    Text("主")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.indigo, in: Capsule())
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(URL(fileURLWithPath: dir).lastPathComponent)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    Text(dir)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 4)
                                if idx > 0 {
                                    Button("设为主目录") {
                                        coordinator.promoteBoundDirectoryToPrimary(dir)
                                    }
                                    .font(.system(size: 9.5))
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                }
                                Button {
                                    coordinator.removeBoundDirectory(dir)
                                    if coordinator.activeBoundDirs.isEmpty {
                                        coordinator.showSetupBoundDirsPopover = false
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 18, minHeight: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("移除目录：\(dir)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)

                Divider()

                HStack {
                    if coordinator.confirmClearSetupBoundDirs {
                        Text("确认清空全部目录？")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.red)
                        Spacer()
                        Button("取消") {
                            coordinator.confirmClearSetupBoundDirs = false
                        }
                        .controlSize(.small)
                        Button("确认清空", role: .destructive) {
                            coordinator.confirmClearSetupBoundDirs = false
                            coordinator.clearBoundDirectories()
                            coordinator.showSetupBoundDirsPopover = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Spacer()
                        Button("全部清空", role: .destructive) {
                            coordinator.confirmClearSetupBoundDirs = true
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 340)
    }

    private var contextFilesPill: some View {
        let count = coordinator.activeContextFiles.count
        return Button {
            if count > 0 {
                coordinator.showSetupContextFilesPopover.toggle()
            } else {
                coordinator.pickContextFiles()
            }
        } label: {
            HStack(spacing: 4) {
                Text(count > 0 ? "📄 参考文档 (\(count))" : "📄 参考文档")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(count > 0 ? .cyan : .white.opacity(0.78))
                    .lineLimit(1)
                if count > 0 {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.cyan.opacity(0.85))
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
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $coordinator.showSetupContextFilesPopover, arrowEdge: .bottom) {
            contextFilesManagementPopover
        }
        .help(
            count > 0
                ? "已挂载：\(coordinator.activeContextFiles.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "、"))（点击管理或继续添加）"
                : "挂载会前 Markdown / 文本 / 源码参考文档"
        )
    }

    private var contextFilesManagementPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已挂载参考文档 (\(coordinator.activeContextFiles.count))")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("继续添加…") {
                    coordinator.pickContextFiles()
                }
                .controlSize(.small)
            }

            if coordinator.activeContextFiles.isEmpty {
                Text("尚未挂载任何参考文档。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(coordinator.activeContextFiles, id: \.self) { filePath in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(URL(fileURLWithPath: filePath).lastPathComponent)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    Text(filePath)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 4)
                                Button {
                                    coordinator.removeContextFile(filePath)
                                    if coordinator.activeContextFiles.isEmpty {
                                        coordinator.showSetupContextFilesPopover = false
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 18, minHeight: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("移除参考文档：\(filePath)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)

                Divider()

                HStack {
                    if coordinator.confirmClearSetupContextFiles {
                        Text("确认清空全部参考文档？")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.red)
                        Spacer()
                        Button("取消") {
                            coordinator.confirmClearSetupContextFiles = false
                        }
                        .controlSize(.small)
                        Button("确认清空", role: .destructive) {
                            coordinator.confirmClearSetupContextFiles = false
                            coordinator.clearContextFiles()
                            coordinator.showSetupContextFilesPopover = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Spacer()
                        Button("全部清空", role: .destructive) {
                            coordinator.confirmClearSetupContextFiles = true
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 340)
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

    // MARK: - 6. Readiness Checklist & Primary Action Footer

    private var footerSection: some View {
        let pendingItems = coordinator.pendingReadinessItems
        return VStack(alignment: .leading, spacing: 10) {
            if !pendingItems.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                        Text("还有 \(pendingItems.count) 项待检查")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.orange)
                        Spacer(minLength: 4)
                        Button("打开设置") {
                            coordinator.selectedSettingsTab = pendingItems.first?.targetTab ?? .audioAndASR
                            onOpenSettings()
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .buttonStyle(.plain)
                    }

                    ForEach(pendingItems) { item in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(item.title)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                                Text(item.detail)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white.opacity(0.62))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            let isTestingThis = (item.actionKind == .testQianwenConnection && coordinator.isTestingQianwenConnection)
                            Button {
                                coordinator.performReadinessAction(item, openSettings: onOpenSettings)
                            } label: {
                                HStack(spacing: 4) {
                                    if isTestingThis {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .scaleEffect(0.75)
                                    }
                                    Text(isTestingThis ? "测试中…" : item.actionLabel)
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8.5)
                                .padding(.vertical, 3.5)
                                .background(Color.indigo.opacity(0.82), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.6))
                            }
                            .buttonStyle(.plain)
                            .disabled(isTestingThis)
                            .fixedSize()
                        }
                    }

                    if let qianwenMsg = coordinator.qianwenHealthCheckMessage,
                       pendingItems.contains(where: { $0.id == "realtime_asr" }) {
                        Text(qianwenMsg)
                            .font(.system(size: 9.5))
                            .foregroundStyle(qianwenMsg.hasPrefix("✅") ? .green : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.7)
                )
            }

            preRecordingPrivacyRow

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

    private var preRecordingPrivacyRow: some View {
        let isPrivacyArmed = coordinator.aiEgressDisabled
        let iconColor: Color = isPrivacyArmed ? .orange : .white.opacity(0.62)
        let titleColor: Color = isPrivacyArmed ? .white : .white.opacity(0.82)
        let subtitleColor: Color = isPrivacyArmed ? .orange.opacity(0.92) : .white.opacity(0.5)
        let buttonTitleColor: Color = isPrivacyArmed ? .white : .white.opacity(0.84)
        let buttonBgColor: Color = isPrivacyArmed ? Color.red.opacity(0.78) : Color.white.opacity(0.08)
        let buttonBorderColor: Color = isPrivacyArmed ? Color.orange.opacity(0.88) : Color.white.opacity(0.16)
        let rowBgColor: Color = isPrivacyArmed ? Color.red.opacity(0.14) : Color.white.opacity(0.035)
        let rowBorderColor: Color = isPrivacyArmed ? Color.orange.opacity(0.55) : Color.white.opacity(0.1)

        return HStack(spacing: 8) {
            Image(systemName: isPrivacyArmed ? "shield.slash.fill" : "shield")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(iconColor)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(isPrivacyArmed ? "已预设本场关闭 AI 外发（本地隐私模式）" : "本地隐私模式（关外发）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                Text(
                    isPrivacyArmed
                        ? "开录后仅保留本地录字与 Agent 交接，不触发云端 AI 卡片、问答或云上听悟"
                        : "敏感会议可在开录前一键禁用云端 AI 外发与云端流式转写"
                )
                .font(.system(size: 10))
                .foregroundStyle(subtitleColor)
                .lineLimit(1)
                .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            Button {
                coordinator.toggleAIEgressDisabled()
            } label: {
                Text(isPrivacyArmed ? "已禁外发" : "关外发")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(buttonTitleColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(buttonBgColor, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(buttonBorderColor, lineWidth: 0.75)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(
                isPrivacyArmed
                    ? "点击恢复允许本场 AI 外发"
                    : "开录前预设关闭 AI 外发：开录后仅保留录字与本地 Agent 交接"
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            rowBgColor,
            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(
                    rowBorderColor,
                    lineWidth: isPrivacyArmed ? 0.9 : 0.7
                )
        )
    }

    private func microphoneLabel(_ device: AudioInputDeviceInfo) -> String {
        var tags: [String] = []
        if device.isDefault { tags.append("[默认]") }
        if device.isLikelyVirtualOrRemote { tags.append("[虚拟/远端]") }
        guard !tags.isEmpty else { return device.name }
        return "\(device.name) \(tags.joined(separator: " "))"
    }
}
