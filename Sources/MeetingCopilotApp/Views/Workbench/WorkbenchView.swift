import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import SwiftUI
import MeetingCopilotCore

@Observable
@MainActor
private final class StealthHUDPopoverState {
    static let shared = StealthHUDPopoverState()
    var isPresented: Bool = false

    private init() {}
}

enum QRCodeImageHelper {
    @MainActor
    private static let context = CIContext()

    @MainActor
    static func makeNSImage(from string: String, size: CGFloat = 168) -> NSImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let extent = outputImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let targetPixels = max(1, size * 2)
        let scale = max(1, ceil(targetPixels / max(extent.width, extent.height)))
        let scaledImage = outputImage
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
        image.isTemplate = false
        return image
    }
}

/// Resizable Split-Pane Workbench (v1.3):
/// - Top Bar: editable meeting title, scenario badge, recording controls, elapsed timer, `⌥B` bookmark toggle,
///   Sidebar Pause/Resume, 「本场关闭 AI 外发」toggle, Collapse/Expand Right Sidebar, Settings, Collapse to Pill
/// - Workspace Strip: Multi-directory Workspace Binding (`boundDirs`) + Pre-meeting Context Files (`contextFiles`) with char budget warning
/// - Split Body: Left `TranscriptColumnView` + draggable divider + collapsible Right `CardStreamView`
public struct WorkbenchView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        let isStandardWindow = !coordinator.isWindowPinnedOnTop
        let outerCornerRadius: CGFloat = isStandardWindow ? 0 : (coordinator.isMaximized ? 6 : 14)
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if coordinator.isClickThroughMode {
                    clickThroughBanner
                    Divider().overlay(Color.orange.opacity(0.45))
                }

                topControlBar
                Divider().overlay(Color.white.opacity(0.09))

                if shouldShowTalkRatioOrCalendarStrip {
                    talkRatioAndCalendarStrip
                    Divider().overlay(Color.white.opacity(0.08))
                }

                if coordinator.shouldShowReadinessGuide {
                    readinessGuideStrip
                    Divider().overlay(Color.orange.opacity(0.22))
                }

                workspaceAndContextStrip
                Divider().overlay(Color.white.opacity(0.12))

                splitPaneBody
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if isStandardWindow {
                    Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 1.0))
                } else {
                    RoundedRectangle(cornerRadius: outerCornerRadius, style: .continuous)
                        .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.95)))
                        .overlay(
                            RoundedRectangle(cornerRadius: outerCornerRadius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                        )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: outerCornerRadius, style: .continuous))

            if let toast = coordinator.toastMessage {
                HStack(spacing: 6) {
                    Image(systemName: toast.contains("失败") || toast.contains("拦截") ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(toast.contains("失败") || toast.contains("拦截") ? .orange : .mint)
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.9), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.8))
                .padding(.bottom, 12)
                .padding(.horizontal, 20)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: coordinator.toastMessage)
        .animation(.easeInOut(duration: 0.15), value: coordinator.isClickThroughMode)
        .onChange(of: coordinator.isClickThroughMode) { _, active in
            if active {
                StealthHUDPopoverState.shared.isPresented = false
            }
        }
    }

    // MARK: - Top Control Bar

    private var topControlBar: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(
                    coordinator.isRecording
                        ? Color.red
                        : (coordinator.isPaused ? Color.orange : (coordinator.isReplaySimulating ? Color.purple : Color.gray))
                )
                .frame(width: 8, height: 8)
                .shadow(
                    color: (coordinator.isRecording ? Color.red : (coordinator.isReplaySimulating ? Color.purple : Color.clear)).opacity(0.7),
                    radius: 3
                )

            // History Drawer toggle
            Button {
                coordinator.toggleHistoryDrawer()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 10))
                    Text("历史")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                    if !coordinator.recentSessions.isEmpty {
                        Text("\(coordinator.recentSessions.count)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 0.5)
                            .background(Color.white.opacity(0.16), in: Capsule())
                    }
                }
                .foregroundStyle(coordinator.showHistoryDrawer ? .cyan : .white.opacity(0.84))
                .padding(.horizontal, 5.5)
                .padding(.vertical, 3)
                .background(
                    coordinator.showHistoryDrawer ? Color.cyan.opacity(0.2) : Color.white.opacity(0.08),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(coordinator.showHistoryDrawer ? "收起历史会议抽屉" : "展开历史会议与演练回放抽屉")

            TextField("输入会议标题…", text: $coordinator.sessionTitleDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 44, maxWidth: 120)
                .onSubmit {
                    Task { await coordinator.commitSessionTitle() }
                }
                .help("点击直接编辑会议标题，回车保存")

            ElapsedTimerBadgeView(
                clock: coordinator.clockState,
                font: .system(size: 10.5, weight: .medium, design: .monospaced),
                color: .white.opacity(0.72)
            )
            .fixedSize()

            // Scenario picker
            Menu {
                ForEach(ScenarioProfile.allCases) { profile in
                    Button {
                        Task { await coordinator.updateScenario(profile) }
                    } label: {
                        Label(
                            profile.displayName,
                            systemImage: coordinator.activeScenario == profile ? "checkmark" : "circle"
                        )
                    }
                }
            } label: {
                Text(coordinator.activeScenario.displayName)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Live Advisor Stance switcher pill (v1.6)
            Menu {
                ForEach(AdvisorStance.allCases) { stance in
                    Button {
                        coordinator.setLiveAdvisorStance(stance)
                    } label: {
                        Label(
                            stance.displayName,
                            systemImage: coordinator.activeAdvisorStance == stance ? "checkmark" : stance.iconSystemName
                        )
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: coordinator.activeAdvisorStance.iconSystemName)
                        .font(.system(size: 9))
                    Text("\(coordinator.activeAdvisorStance.shortLabel) ▾")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.cyan)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.cyan.opacity(0.14), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.cyan.opacity(0.4), lineWidth: 0.7)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("会中随时切换 AI 参谋立场，实时生效（当前：\(coordinator.activeAdvisorStance.displayName)）")

            // 3-Level Advisor Intervention Dial pill (v1.6)
            Menu {
                ForEach(AdvisorInterventionLevel.allCases) { level in
                    Button {
                        coordinator.setLiveInterventionLevel(level)
                    } label: {
                        Label(
                            "\(level.displayName) — \(level.summary)",
                            systemImage: coordinator.activeInterventionLevel == level ? "checkmark" : interventionIcon(level)
                        )
                    }
                }
            } label: {
                let level = coordinator.activeInterventionLevel
                let tint = interventionTint(level)
                HStack(spacing: 3) {
                    Image(systemName: interventionIcon(level))
                        .font(.system(size: 9))
                    Text(interventionPillLabel(level))
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(tint.opacity(0.15), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(0.42), lineWidth: 0.7)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("控制参谋主动介入频率（当前：\(coordinator.activeInterventionLevel.displayName)）")

            // Dual / Mic-Only toggle
            Button {
                Task { await coordinator.toggleRecordingMode() }
            } label: {
                Text(coordinator.activeRecordingMode.displayName)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(coordinator.activeRecordingMode == .dual ? .cyan : .green)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.09), in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("切换双轨（系统音+麦克风）或纯麦克风单轨")

            // Dual-track live micro audio meters (Blue = Remote, Green = Me)
            HStack(spacing: 3) {
                MicroLevelBar(
                    level: coordinator.remoteLevel,
                    color: .blue,
                    active: coordinator.activeRecordingMode == .dual,
                    height: 16
                )
                MicroLevelBar(
                    level: coordinator.meLevel,
                    color: .green,
                    active: true,
                    height: 16
                )
            }
            .help("蓝 = 对方（系统音），绿 = 我（麦克风）")

            // 1-click Microphone selector Menu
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
                    Divider()
                    ForEach(coordinator.availableMicrophones) { device in
                        Button {
                            Task { await coordinator.selectMicrophone(uid: device.uid) }
                        } label: {
                            Label(
                                workbenchMicLabel(device),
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
                HStack(spacing: 2.5) {
                    Text("🎙")
                        .font(.system(size: 10))
                    Text(coordinator.activeMicrophoneDisplayName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 48, alignment: .leading)
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.08), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("一键切换麦克风输入设备：\(coordinator.activeMicrophoneDisplayName)")

            Spacer(minLength: 2)

            // Recording & Replay Controls
            recordingControls

            Divider()
                .frame(height: 14)
                .overlay(Color.white.opacity(0.15))

            // ⌥B Bookmark toggle
            Button {
                coordinator.toggleBookmarkBar()
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 10))
                    Text("⌥B")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.yellow)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 3.5)
                .background(
                    coordinator.showBookmarkBar ? Color.yellow.opacity(0.28) : Color.yellow.opacity(0.13),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("添加人工微书签 (⌥B)")

            // Sidebar Pause / Resume toggle
            Button {
                coordinator.toggleSidebarPaused()
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: coordinator.isSidebarEffectivelyRunning ? "sparkles" : "pause.circle")
                        .font(.system(size: 10))
                    Text(coordinator.isSidebarPaused ? "侧栏停" : "侧栏开")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(coordinator.isSidebarEffectivelyRunning ? .mint : .white.opacity(0.65))
                .padding(.horizontal, 5.5)
                .padding(.vertical, 3.5)
                .background(
                    coordinator.isSidebarEffectivelyRunning ? Color.mint.opacity(0.16) : Color.white.opacity(0.07),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(coordinator.isSidebarPaused ? "右侧实时卡片已暂停（点击恢复）" : "点击暂停右侧实时 AI 卡片流")

            // 「本场关闭 AI 外发」Privacy Toggle (highlighted prominently in red/amber when active)
            Button {
                coordinator.toggleAIEgressDisabled()
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: coordinator.aiEgressDisabled ? "shield.slash.fill" : "shield")
                        .font(.system(size: 10))
                    Text(coordinator.aiEgressDisabled ? "已禁 AI 外发" : "关外发")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(coordinator.aiEgressDisabled ? .white : .white.opacity(0.7))
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
                .background(
                    coordinator.aiEgressDisabled ? Color.red.opacity(0.78) : Color.white.opacity(0.07),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            coordinator.aiEgressDisabled ? Color.orange.opacity(0.9) : Color.white.opacity(0.12),
                            lineWidth: 0.8
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("本场关闭 AI 外发：暂停右侧栏与远端问答，仅保留录字与本地 Agent 交接")

            // Stealth Opacity & Click-Through Teleprompter Popover (v1.7)
            stealthHUDButton

            // Second-Screen LAN Teleprompter QR Popover (v1.7)
            secondScreenButton

            // Collapse / Expand Right Sidebar toggle
            Button {
                coordinator.toggleRightSidebarVisible()
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 11.5))
                    .foregroundStyle(coordinator.isRightSidebarVisible ? .cyan : .white.opacity(0.55))
                    .frame(width: 24, height: 22)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(coordinator.isRightSidebarVisible ? "收起右侧 AI 侧边栏" : "展开右侧 AI 侧边栏")

            // Settings gear
            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(width: 20, height: 22)
            }
            .buttonStyle(.plain)
            .help("偏好设置 (⌘,)")

            // Switch between Floating HUD Mode ↔ Standard macOS Window Mode
            Button {
                coordinator.toggleWindowPinnedOnTop()
            } label: {
                Text(coordinator.isWindowPinnedOnTop ? "🪟 普通窗口" : "📌 浮窗")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(coordinator.isWindowPinnedOnTop ? Color.mint : Color.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3.5)
                    .background(
                        coordinator.isWindowPinnedOnTop ? Color.mint.opacity(0.14) : Color.orange.opacity(0.18),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                coordinator.isWindowPinnedOnTop ? Color.mint.opacity(0.35) : Color.orange.opacity(0.45),
                                lineWidth: 0.7
                            )
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(
                coordinator.isWindowPinnedOnTop
                    ? "切换为带红黄绿最小化/最大化栏的标准窗口模式 (⌘⇧P)"
                    : "切换为置顶浮窗模式 (⌘⇧P)"
            )

            // Floating HUD fill-screen maximize toggle (hidden in Standard Window Mode where macOS Green traffic light handles Maximize/Fullscreen/Tiling)
            if coordinator.isWindowPinnedOnTop {
                Button {
                    coordinator.toggleMaximized()
                } label: {
                    Image(
                        systemName: coordinator.isMaximized
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right"
                    )
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(coordinator.isMaximized ? .cyan : .white.opacity(0.82))
                    .frame(width: 22, height: 22)
                    .background(
                        coordinator.isMaximized ? Color.cyan.opacity(0.22) : Color.white.opacity(0.08),
                        in: Circle()
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                coordinator.isMaximized ? Color.cyan.opacity(0.65) : Color.clear,
                                lineWidth: 0.7
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(
                    coordinator.isMaximized
                        ? "还原为置顶浮窗 (⌘⇧F)"
                        : "沉浸最大化（铺满当前屏幕，切换其他 App 不遮挡 · ⌘⇧F）"
                )
            }

            // Collapse to Notch Pill (available in both Floating HUD and Standard Window modes)
            Button {
                coordinator.collapseToPill()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("收起到顶部刘海胶囊 (⌥Space)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    coordinator.toggleMaximized()
                }
        }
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

    // MARK: - v1.7 Stealth Opacity, Click-Through, Second-Screen QR, Talk Ratio & Calendar Prefill

    private var clickThroughBanner: some View {
        HStack(spacing: 6) {
            Text("👁 鼠标穿透提词模式已开启（点击直接穿透至下方应用 · 按 ⌥M 或从菜单栏恢复操作）")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.32))
    }

    private var stealthPopoverIsPresentedBinding: Binding<Bool> {
        Binding(
            get: { StealthHUDPopoverState.shared.isPresented },
            set: { StealthHUDPopoverState.shared.isPresented = $0 }
        )
    }

    private var stealthHUDButton: some View {
        let _ = StealthHUDPopoverState.shared.isPresented
        let isStealthActive = coordinator.workbenchOpacity < 0.99 || coordinator.isClickThroughMode
        let opacityPercent = Int((coordinator.workbenchOpacity * 100).rounded())
        let iconName: String = {
            if coordinator.isClickThroughMode {
                return "eye.slash.fill"
            }
            if coordinator.workbenchOpacity < 0.99 {
                return "circle.lefthalf.filled"
            }
            return "eye"
        }()

        return Button {
            StealthHUDPopoverState.shared.isPresented.toggle()
        } label: {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: isStealthActive ? .semibold : .regular))
                .foregroundStyle(isStealthActive ? Color.orange : Color.white.opacity(0.75))
                .frame(width: 24, height: 22)
                .background(
                    isStealthActive ? Color.orange.opacity(0.20) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(isStealthActive ? Color.orange.opacity(0.65) : Color.clear, lineWidth: 0.7)
                )
        }
        .buttonStyle(.plain)
        .popover(isPresented: stealthPopoverIsPresentedBinding, arrowEdge: .bottom) {
            stealthHUDPopoverContent
        }
        .help("隐身提词：当前不透明度 \(String(opacityPercent))% · 鼠标穿透 (⌥M)")
    }

    private var stealthHUDPopoverContent: some View {
        let opacityPercent = Int((coordinator.workbenchOpacity * 100).rounded())
        let opacityBinding = Binding<Double>(
            get: { coordinator.workbenchOpacity },
            set: { coordinator.setWorkbenchOpacity($0) }
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("隐身提词控制", systemImage: "eye")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(String(opacityPercent))%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(coordinator.workbenchOpacity < 0.99 ? .orange : .secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Slider(value: opacityBinding, in: AppConfig.workbenchOpacityRange)

                HStack(spacing: 6) {
                    ForEach([0.60, 0.80, 1.0], id: \.self) { preset in
                        let presetPercent = Int((preset * 100).rounded())
                        let isSelected = abs(coordinator.workbenchOpacity - preset) < 0.02
                        Button("\(String(presetPercent))%") {
                            coordinator.setWorkbenchOpacity(preset)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .tint(isSelected ? .orange : .secondary)
                    }
                    Spacer()
                    Text("45%–100%")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 5) {
                Button {
                    StealthHUDPopoverState.shared.isPresented = false
                    coordinator.toggleClickThroughMode()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: coordinator.isClickThroughMode ? "cursorarrow.click" : "cursorarrow.motionlines")
                        Text(coordinator.isClickThroughMode ? "退出鼠标穿透提词 (⌥M)" : "开启鼠标穿透提词 (⌥M)")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(coordinator.isClickThroughMode ? .orange : .accentColor)
                .controlSize(.small)
                .disabled(!coordinator.isWindowPinnedOnTop)

                if !coordinator.isWindowPinnedOnTop {
                    Text("仅置顶浮窗模式可用（点击右上角「📌 浮窗」或按 ⌘⇧P 切回浮窗）")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("开启后点击将直接穿透至下方应用；随时按 ⌥M 或从菜单栏恢复操作。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(width: 268)
    }

    private var secondScreenButton: some View {
        Button {
            coordinator.showSecondScreenPopover.toggle()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .font(.system(size: 11))
                    .foregroundStyle(coordinator.isSecondScreenRunning ? .green : .white.opacity(0.75))
                    .frame(width: 24, height: 22)
                    .background(
                        coordinator.isSecondScreenRunning ? Color.green.opacity(0.16) : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(
                                coordinator.isSecondScreenRunning ? Color.green.opacity(0.55) : Color.clear,
                                lineWidth: 0.7
                            )
                    )

                if coordinator.isSecondScreenRunning {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().stroke(Color.black.opacity(0.7), lineWidth: 0.8))
                        .offset(x: 1.5, y: -1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $coordinator.showSecondScreenPopover, arrowEdge: .bottom) {
            secondScreenPopoverContent
        }
        .help(coordinator.isSecondScreenRunning ? "手机第二屏运行中（点击扫码或复制一次性配对链接）" : "手机第二屏提词（局域网一次性令牌，默认关闭）")
    }

    private var secondScreenPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.isSecondScreenRunning ? Color.green : Color.gray)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text("手机第二屏提词")
                        .font(.system(size: 12, weight: .semibold))
                    Text(coordinator.isSecondScreenRunning ? "同局域网已开启" : "未开启（0 MB 常驻）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Button(coordinator.isSecondScreenRunning ? "关闭第二屏" : "开启手机第二屏") {
                    coordinator.toggleSecondScreenServer()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(coordinator.isSecondScreenRunning ? .red : .accentColor)
            }

            if coordinator.isSecondScreenRunning && !coordinator.secondScreenPairingURL.isEmpty {
                if let qrImage = QRCodeImageHelper.makeNSImage(from: coordinator.secondScreenPairingURL) {
                    HStack {
                        Spacer()
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 168, height: 168)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .shadow(color: Color.black.opacity(0.16), radius: 4, y: 1)
                        Spacer()
                    }
                }

                Text(coordinator.secondScreenPairingURL)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                HStack(spacing: 8) {
                    Button("复制链接") {
                        coordinator.copySecondScreenPairingURL()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Button("刷新一次性 Token") {
                        coordinator.regenerateSecondScreenToken()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Spacer()
                }
            } else {
                Text("开启后将在本机局域网临时生成二维码，手机/iPad 扫码即可同步查看实时提词卡片与字幕。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Text("仅限可信局域网明文 HTTP 传输（无 HTTPS 加密），使用一次性随机令牌，关闭会话或退出 App 即销毁（0 MB 常驻）。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 296)
    }

    private var visibleCalendarMeetingForStrip: UpcomingCalendarMeeting? {
        guard !coordinator.isRecording else { return nil }
        guard let meeting = coordinator.activeUpcomingCalendarMeeting,
              meeting.endDate > Date() else {
            return nil
        }
        return meeting
    }

    private var shouldShowTalkRatioOrCalendarStrip: Bool {
        coordinator.talkRatioSnapshot.hasSpeech || visibleCalendarMeetingForStrip != nil
    }

    private var talkRatioAndCalendarStrip: some View {
        let snapshot = coordinator.talkRatioSnapshot
        let meFraction = CGFloat(min(100, max(0, snapshot.mePercent))) / 100.0

        return HStack(spacing: 8) {
            if snapshot.hasSpeech {
                HStack(spacing: 6) {
                    GeometryReader { geo in
                        let meWidth = max(0, geo.size.width * meFraction)
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(snapshot.shouldNudgeMonologue ? Color.orange : Color.green.opacity(0.85))
                                .frame(width: meWidth)
                            Rectangle()
                                .fill(Color.blue.opacity(0.82))
                        }
                    }
                    .frame(width: 68, height: 5.5)
                    .clipShape(Capsule())
                    .background(Color.white.opacity(0.1), in: Capsule())

                    Text("我 \(String(snapshot.mePercent))% · 对方 \(String(snapshot.remotePercent))%")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(snapshot.shouldNudgeMonologue ? .orange : .white.opacity(0.82))
                        .fixedSize()

                    if snapshot.shouldNudgeMonologue {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8.5))
                            Text("独白已超 90s，可抛反问交互")
                                .font(.system(size: 9.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.5), lineWidth: 0.7)
                        )
                        .fixedSize()
                    }
                }
                .help(
                    "实时发言占比：我方 \(String(Int(snapshot.meSeconds.rounded())))s · 对方 \(String(Int(snapshot.remoteSeconds.rounded())))s · 连续独白 \(String(Int(snapshot.consecutiveMeMonologueSec.rounded())))s"
                )
            }

            Spacer(minLength: 6)

            if let meeting = visibleCalendarMeetingForStrip {
                HStack(spacing: 6) {
                    Text("📅 即将开始：\(meeting.title)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.cyan.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Button("采用标题") {
                        coordinator.applyCalendarPrefillTitle()
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.28), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.cyan.opacity(0.6), lineWidth: 0.7)
                    )
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("一键将日程标题「\(meeting.title)」填入当前会议标题")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4.5)
        .background(
            snapshot.shouldNudgeMonologue
                ? Color.orange.opacity(0.08)
                : Color.white.opacity(0.025)
        )
    }

    // MARK: - First-Run Setup Readiness Guide Strip

    private var readinessGuideStrip: some View {
        let micAllGood = coordinator.isMicrophoneReady && !coordinator.isActiveMicrophoneLikelyVirtualOrRemote
        let micText: String = {
            if !coordinator.isMicrophoneReady {
                return coordinator.micAuthorizationStatus == .notDetermined
                    ? "🎙 麦克风 · 点击授权"
                    : "🎙 麦克风 · 未授权（前往开启）"
            }
            if coordinator.isActiveMicrophoneLikelyVirtualOrRemote {
                return "🎙 麦克风 · 当前为虚拟/iPhone麦"
            }
            return "🎙 麦克风已就绪"
        }()
        let micHelpText: String = {
            if !coordinator.isMicrophoneReady {
                return coordinator.micAuthorizationStatus == .notDetermined
                    ? "点击直接弹出系统麦克风授权弹窗"
                    : "麦克风权限被拒，点击直接打开系统「隐私与安全性 → 麦克风」"
            }
            return "点击打开「音频与转写」设置检查麦克风设备或切换本机物理麦"
        }()

        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    readinessStatusChip(
                        text: micText,
                        isReady: micAllGood,
                        emphasizedWarning: !micAllGood,
                        helpText: micHelpText
                    ) {
                        if !coordinator.isMicrophoneReady {
                            Task { await coordinator.requestMicrophonePermissionDirectly() }
                        } else {
                            coordinator.selectedSettingsTab = .audioAndASR
                            onOpenSettings()
                        }
                    }

                    readinessStatusChip(
                        text: "🗣 实时转写 · \(coordinator.realtimeASRReadinessLabel)",
                        isReady: coordinator.isRealtimeASRConfigured,
                        emphasizedWarning: !coordinator.isRealtimeASRConfigured,
                        helpText: "点击打开「音频与转写」设置配置实时语音转写引擎"
                    ) {
                        coordinator.selectedSettingsTab = .audioAndASR
                        onOpenSettings()
                    }

                    readinessStatusChip(
                        text: coordinator.isAnyAIEngineReady
                            ? "✨ AI 卡片与问答 · 已就绪"
                            : "✨ AI 卡片与问答 · 未配置模型（卡片/问答暂不可用）",
                        isReady: coordinator.isAnyAIEngineReady,
                        emphasizedWarning: !coordinator.isAnyAIEngineReady,
                        helpText: "点击配置轻量 API（推荐 DeepSeek Flash）、本地 CLI 引擎或配对 Chrome 伴侣插件"
                    ) {
                        coordinator.selectedSettingsTab = .aiSidebar
                        onOpenSettings()
                    }
                }
            }

            HStack(spacing: 6) {
                Button {
                    if !coordinator.isAnyAIEngineReady {
                        coordinator.selectedSettingsTab = .aiSidebar
                    } else if !coordinator.isMicrophoneReady
                        || coordinator.isActiveMicrophoneLikelyVirtualOrRemote
                        || !coordinator.isRealtimeASRConfigured {
                        coordinator.selectedSettingsTab = .audioAndASR
                    }
                    onOpenSettings()
                } label: {
                    Text("去配置")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color.indigo.opacity(0.85), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .help("打开偏好设置完成 AI 模型、转写与麦克风配置")

                if !coordinator.isReplaySimulating && !coordinator.isSessionActive {
                    Button {
                        Task { await coordinator.startQuickSampleReplay() }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8))
                            Text("免配置体验演练")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.purple.opacity(0.96))
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(Color.purple.opacity(0.18), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.purple.opacity(0.55), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .help("无需 API Key 即可跑一场带过程卡片与回跳的内建会议演练")
                }

                Button {
                    coordinator.dismissReadinessGuide()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 18, height: 18)
                        .background(Color.white.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("暂时隐藏就绪引导条（配置完成后会自动消失）")
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            LinearGradient(
                colors: [Color.orange.opacity(0.11), Color.indigo.opacity(0.13)],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    private func readinessStatusChip(
        text: String,
        isReady: Bool,
        emphasizedWarning: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isReady {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.mint)
                } else {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                }
                Text(text)
                    .font(.system(size: 10, weight: emphasizedWarning ? .semibold : .medium))
                    .foregroundStyle(isReady ? .white.opacity(0.84) : .orange.opacity(0.98))
                    .lineLimit(1)
            }
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background(
                isReady
                    ? Color.mint.opacity(0.11)
                    : (emphasizedWarning ? Color.orange.opacity(0.2) : Color.white.opacity(0.06)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isReady
                            ? Color.mint.opacity(0.35)
                            : Color.orange.opacity(emphasizedWarning ? 0.62 : 0.35),
                        lineWidth: 0.7
                    )
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    @ViewBuilder
    private var recordingControls: some View {
        if coordinator.isReplaySimulating {
            HStack(spacing: 5) {
                Menu {
                    ForEach([1.0, 4.0, 10.0, 20.0], id: \.self) { speed in
                        Button {
                            coordinator.setReplaySpeed(speed)
                        } label: {
                            Label(
                                "\(Int(speed))x 倍速",
                                systemImage: Int(coordinator.replaySpeed) == Int(speed) ? "checkmark" : "gauge.medium"
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.purple)
                        Text("演练 \(Int(coordinator.replaySpeed))x")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                        if !coordinator.replayProgressText.isEmpty {
                            Text(coordinator.replayProgressText)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("点击切换演练回放倍速")

                Button {
                    coordinator.toggleReplayPaused()
                } label: {
                    Image(systemName: coordinator.isReplayPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(coordinator.isReplayPaused ? .green : .orange)
                        .frame(width: 20, height: 20)
                        .background(Color.white.opacity(0.1), in: Circle())
                }
                .buttonStyle(.plain)
                .help(coordinator.isReplayPaused ? "继续演练回放" : "暂停演练回放")

                Button {
                    Task { await coordinator.stopReplaySimulation() }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.red)
                        .frame(width: 20, height: 20)
                        .background(Color.white.opacity(0.1), in: Circle())
                }
                .buttonStyle(.plain)
                .help("停止演练回放")
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Color.purple.opacity(0.24), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.purple.opacity(0.6), lineWidth: 0.75))
        } else if coordinator.isRecording {
            Button {
                Task { await coordinator.pauseSession() }
            } label: {
                Image(systemName: "pause.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            .help("暂停录制")

            Button {
                Task { await coordinator.stopSession() }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            .help("结束当前会议")
        } else if coordinator.isPaused {
            Button {
                Task { await coordinator.resumeSession() }
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            .help("恢复录制")

            Button {
                Task { await coordinator.stopSession() }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            .help("结束当前会议")
        } else {
            Button {
                Task { await coordinator.startNewSession() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                    Text("开录")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.red.opacity(0.24), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.red.opacity(0.55), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .help("开始新会议录制")

            Menu {
                Button {
                    Task { await coordinator.startQuickSampleReplay() }
                } label: {
                    Label("快速演练（内建架构评审 · \(Int(coordinator.replaySpeed))x）", systemImage: "sparkles")
                }

                Button {
                    Task { await coordinator.startReplayFromJSONFilePicker() }
                } label: {
                    Label("导入真实 audio_get.json 倍速回放…", systemImage: "doc.badge.plus")
                }

                Divider()
                ForEach([1.0, 4.0, 10.0, 20.0], id: \.self) { speed in
                    Button {
                        coordinator.setReplaySpeed(speed)
                    } label: {
                        Label(
                            "演练倍速：\(Int(speed))x",
                            systemImage: Int(coordinator.replaySpeed) == Int(speed) ? "checkmark" : "gauge.medium"
                        )
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 8.5))
                    Text("演练")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.purple.opacity(0.95))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Color.purple.opacity(0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.purple.opacity(0.45), lineWidth: 0.7))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("倍速模拟实时会议与右侧卡片流")
        }
    }

    // MARK: - Workspace Binding (`boundDirs`) + Pre-Meeting Context Files (`contextFiles`) Strip

    private var workspaceAndContextStrip: some View {
        HStack(spacing: 8) {
            // Multi-directory Workspace Binding Capsules
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.indigo.opacity(0.9))

                    if coordinator.activeBoundDirs.isEmpty {
                        Button {
                            coordinator.pickBoundDirectories()
                        } label: {
                            Text("+ 绑定项目目录（供 Agent 查代码）")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.58))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.white.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    } else {
                        ForEach(Array(coordinator.activeBoundDirs.enumerated()), id: \.element) { idx, dir in
                            boundDirCapsule(path: dir, isPrimary: idx == 0)
                        }

                        Button {
                            coordinator.pickBoundDirectories()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 19, height: 19)
                                .background(Color.white.opacity(0.1), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("追加绑定更多本地项目目录（多目录将作为 --add-dir 传入 agy/Claude）")
                    }
                }
            }

            Divider()
                .frame(height: 14)
                .overlay(Color.white.opacity(0.14))

            // Pre-meeting Context Files Popover Button + Truncation Warning Badge
            Button {
                coordinator.showContextFilesPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.cyan)
                    Text("会前资料 (\(coordinator.activeContextFiles.count))")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))

                    if coordinator.isContextPackTruncated {
                        Text("⚠️ 超24k已截断")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange, in: Capsule())
                    }
                }
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.07), in: Capsule())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $coordinator.showContextFilesPopover, arrowEdge: .bottom) {
                contextFilesPopoverContent
            }
            .help("挂载会前纯文本 / Markdown / 源码参考资料（默认 24,000 字总预算）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5.5)
        .background(Color.white.opacity(0.025))
    }

    private func boundDirCapsule(path: String, isPrimary: Bool) -> some View {
        let folderName = URL(fileURLWithPath: path).lastPathComponent
        return HStack(spacing: 4) {
            if isPrimary {
                Text("主")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 0.5)
                    .background(Color.indigo, in: Capsule())
            }
            Text(folderName)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            Button {
                coordinator.removeBoundDirectory(path)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .buttonStyle(.plain)
            .help("移除绑定目录：\(path)")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            isPrimary ? Color.indigo.opacity(0.24) : Color.white.opacity(0.08),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(isPrimary ? Color.indigo.opacity(0.6) : Color.white.opacity(0.12), lineWidth: 0.7)
        )
        .help(isPrimary ? "主工作目录：\(path)" : "附加目录（--add-dir）：\(path)")
    }

    private var contextFilesPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("会前挂载纯文本资料")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("+ 添加文件…") {
                    coordinator.pickContextFiles()
                }
                .controlSize(.small)
            }

            if let pack = coordinator.loadedContextPack {
                HStack(spacing: 6) {
                    Text("已加载 \(pack.totalChars) / \(ContextPackLoader.defaultMaxTotalChars) 字")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(coordinator.isContextPackTruncated ? .orange : .secondary)
                    if coordinator.isContextPackTruncated {
                        Text("超出预算已截断")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    if coordinator.knowledgeIndexedChunkCount > 0 {
                        Text("RAG \(String(coordinator.knowledgeIndexedChunkCount))段")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.cyan)
                    }
                    Button("重建索引") {
                        coordinator.rebuildSessionKnowledgeIndex()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                }
            }

            if coordinator.activeContextFiles.isEmpty {
                Text("尚未挂载任何文件（支持 .md / .txt / .json / 源码文件，零录屏权限）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(coordinator.activeContextFiles, id: \.self) { filePath in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(URL(fileURLWithPath: filePath).lastPathComponent)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                Text(filePath)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    coordinator.removeContextFile(filePath)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }

            if let skipped = coordinator.loadedContextPack?.skippedFiles, !skipped.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("已跳过文件：")
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                    ForEach(skipped, id: \.path) { item in
                        Text("• \(URL(fileURLWithPath: item.path).lastPathComponent)：\(item.reason)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 360)
    }

    // MARK: - Split-Pane Body (Optional History Drawer + Left Transcript + Draggable Divider + Right Card Stream)

    private var splitPaneBody: some View {
        GeometryReader { geo in
            let drawerWidth: CGFloat = 236
            let drawerOverhead: CGFloat = coordinator.showHistoryDrawer ? (drawerWidth + 1) : 0
            let totalWidth = max(1, geo.size.width)
            let contentWidth = max(1, totalWidth - drawerOverhead)
            let clampedRatio = max(0.36, min(0.74, coordinator.workbenchSplitRatio))
            let minLeft = min(280, contentWidth * 0.45)
            let minRight = min(260, contentWidth * 0.4)
            let leftWidth = coordinator.isRightSidebarVisible
                ? max(minLeft, min(contentWidth - minRight, contentWidth * clampedRatio))
                : contentWidth

            HStack(spacing: 0) {
                if coordinator.showHistoryDrawer {
                    historyDrawerPanel
                        .frame(width: drawerWidth)
                        .frame(maxHeight: .infinity)

                    Divider()
                        .overlay(Color.white.opacity(0.12))
                }

                TranscriptColumnView(
                    coordinator: coordinator,
                    onOpenSettings: onOpenSettings
                )
                .frame(width: leftWidth)
                .frame(maxHeight: .infinity)

                if coordinator.isRightSidebarVisible {
                    // Draggable vertical split handle (parent coordinate space prevents drag feedback jitter)
                    Rectangle()
                        .fill(Color.white.opacity(0.11))
                        .frame(width: 5)
                        .overlay(
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.white.opacity(0.26))
                                .frame(width: 1.5, height: 32)
                        )
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named("workbenchSplitSpace"))
                                .onChanged { value in
                                    let proposed = (value.location.x - drawerOverhead) / contentWidth
                                    coordinator.workbenchSplitRatio = max(0.36, min(0.74, proposed))
                                }
                        )
                        .help("拖动调整左右分栏比例")

                    CardStreamView(
                        coordinator: coordinator,
                        onOpenSettings: onOpenSettings
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .coordinateSpace(name: "workbenchSplitSpace")
    }

    // MARK: - History Meeting Drawer + Accelerated Replay Footer

    private var historyDrawerPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text("历史会议")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                if !coordinator.recentSessions.isEmpty {
                    Text("\(coordinator.recentSessions.count)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Spacer()
                Button {
                    coordinator.revealAllSessionsInFinder()
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("在 Finder 中打开全部会话目录")

                Button {
                    coordinator.toggleHistoryDrawer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("关闭历史抽屉")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.03))

            Divider().overlay(Color.white.opacity(0.1))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if coordinator.recentSessions.isEmpty {
                        Text("暂无历史会议记录")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 36)
                    } else {
                        ForEach(coordinator.recentSessions) { session in
                            historySessionRow(session)
                        }
                    }
                }
                .padding(8)
            }

            Divider().overlay(Color.white.opacity(0.1))

            historyReplayFooter
        }
        .background(Color.black.opacity(0.24))
    }

    private func historySessionRow(_ session: SessionMetadata) -> some View {
        let isActive = (coordinator.currentSession?.sessionId == session.sessionId)
        let isLiveActive = isActive && (coordinator.isSessionActive || coordinator.isReplaySimulating)
        let isConfirmingDelete = (coordinator.confirmDeleteSessionId == session.sessionId)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    Task { await coordinator.selectHistoricalSession(session.sessionId) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.title)
                            .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                            .foregroundStyle(isActive ? .white : .white.opacity(0.86))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 4) {
                            Text(Self.formatHistoryDate(session.startedAt))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))

                            Text(session.scenario.displayName)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.cyan.opacity(0.9))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.cyan.opacity(0.13), in: Capsule())

                            if session.asrProvider == "replay-sim" {
                                Text("演练")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.purple.opacity(0.95))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.18), in: Capsule())
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(spacing: 4) {
                    Button {
                        coordinator.revealSessionInFinder(session.sessionId)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.62))
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("在 Finder 中定位此会话")

                    Button {
                        if coordinator.confirmDeleteSessionId == session.sessionId {
                            coordinator.confirmDeleteSessionId = nil
                        } else {
                            coordinator.confirmDeleteSessionId = session.sessionId
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10))
                            .foregroundStyle(isLiveActive ? .white.opacity(0.22) : .red.opacity(0.78))
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .disabled(isLiveActive)
                    .help(isLiveActive ? "正在进行中的会议不能删除" : "移至废纸篓")
                }
            }

            if isConfirmingDelete {
                HStack(spacing: 6) {
                    Text("移至废纸篓？")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.red.opacity(0.95))
                    Spacer(minLength: 2)
                    Button("取消") {
                        coordinator.confirmDeleteSessionId = nil
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .buttonStyle(.plain)

                    Button("确认删除") {
                        Task { await coordinator.deleteHistoricalSession(session.sessionId) }
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.75), in: Capsule())
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.38), lineWidth: 0.7)
                )
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.cyan.opacity(0.13) : Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isActive ? Color.cyan.opacity(0.55) : Color.white.opacity(0.08),
                            lineWidth: isActive ? 1.0 : 0.7
                        )
                )
        )
    }

    private var historyReplayFooter: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text("▶ 演练回放")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.purple.opacity(0.95))
                Spacer()
                HStack(spacing: 3) {
                    ForEach([1.0, 4.0, 10.0, 20.0], id: \.self) { speed in
                        let selected = Int(coordinator.replaySpeed) == Int(speed)
                        Button("\(Int(speed))x") {
                            coordinator.setReplaySpeed(speed)
                        }
                        .font(.system(size: 9, weight: selected ? .bold : .medium, design: .monospaced))
                        .foregroundStyle(selected ? .white : .white.opacity(0.65))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            selected ? Color.purple.opacity(0.65) : Color.white.opacity(0.08),
                            in: Capsule()
                        )
                        .buttonStyle(.plain)
                    }
                }
            }

            if coordinator.isReplaySimulating {
                HStack(spacing: 6) {
                    Text("演练中 \(coordinator.replayProgressText)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.purple.opacity(0.95))
                    Spacer()
                    Button(coordinator.isReplayPaused ? "继续" : "暂停") {
                        coordinator.toggleReplayPaused()
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.35), in: Capsule())
                    .buttonStyle(.plain)

                    Button("停止") {
                        Task { await coordinator.stopReplaySimulation() }
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.45), in: Capsule())
                    .buttonStyle(.plain)
                }
            } else {
                Button {
                    Task { await coordinator.startQuickSampleReplay() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10))
                        Text("快速演练（架构评审 · \(Int(coordinator.replaySpeed))x）")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.purple.opacity(0.32), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.purple.opacity(0.55), lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
                .disabled(coordinator.isSessionActive)

                Button {
                    Task { await coordinator.startReplayFromJSONFilePicker() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.badge.plus")
                            .font(.system(size: 10))
                        Text("导入真实 audio_get.json 回放…")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                    }
                    .foregroundStyle(.white.opacity(0.86))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(coordinator.isSessionActive)
            }
        }
        .padding(9)
        .background(Color.purple.opacity(0.07))
    }

    private func workbenchMicLabel(_ device: AudioInputDeviceInfo) -> String {
        var tags: [String] = []
        if device.isDefault { tags.append("[默认]") }
        if device.isLikelyVirtualOrRemote { tags.append("[虚拟/远端]") }
        guard !tags.isEmpty else { return device.name }
        return "\(device.name) \(tags.joined(separator: " "))"
    }

    private static let historyDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static func formatHistoryDate(_ date: Date) -> String {
        historyDateFormatter.string(from: date)
    }
}
