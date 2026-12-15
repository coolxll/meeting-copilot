import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import SwiftUI
import MeetingCopilotCore

@Observable
@MainActor
final class StealthHUDPopoverState {
    static let shared = StealthHUDPopoverState()
    var isPresented: Bool = false

    private init() {}
}

@MainActor
internal func isIMEComposing() -> Bool {
    guard let textView = NSApplication.shared.keyWindow?.firstResponder as? NSTextView else {
        return false
    }
    return textView.hasMarkedText()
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

    @FocusState private var isTopTitleFocused: Bool
    @FocusState private var isHistoryRenameFocused: Bool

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

                if coordinator.workbenchSessionMode != .newDraft && shouldShowTalkRatioStrip {
                    talkRatioStrip
                    Divider().overlay(Color.white.opacity(0.08))
                }

                if coordinator.workbenchSessionMode != .newDraft && coordinator.shouldShowReadinessGuide {
                    readinessGuideStrip
                    Divider().overlay(Color.orange.opacity(0.22))
                }

                if coordinator.workbenchSessionMode != .newDraft {
                    workspaceAndContextStrip
                    Divider().overlay(Color.white.opacity(0.12))
                }

                splitPaneBody
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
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
                let style = toastStyle(for: coordinator.toastSeverity)
                HStack(spacing: 6) {
                    Image(systemName: style.icon)
                        .font(.system(size: 11))
                        .foregroundStyle(style.tint)
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.9), in: Capsule())
                .overlay(Capsule().strokeBorder(style.border, lineWidth: 0.85))
                .padding(.bottom, 12)
                .padding(.horizontal, 20)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.16), value: coordinator.toastMessage)
        .animation(.easeInOut(duration: 0.15), value: coordinator.isClickThroughMode)
        .onChange(of: coordinator.isClickThroughMode) { _, active in
            if active {
                StealthHUDPopoverState.shared.isPresented = false
            }
        }
        .onChange(of: coordinator.renamingSessionId) { _, newId in
            if let newId {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if coordinator.renamingSessionId == newId {
                        isHistoryRenameFocused = true
                    }
                }
            } else {
                isHistoryRenameFocused = false
            }
        }
    }

    private func toastStyle(for severity: ToastSeverity) -> (icon: String, tint: Color, border: Color) {
        switch severity {
        case .success:
            return ("checkmark.circle.fill", .mint, Color.mint.opacity(0.45))
        case .info:
            return ("info.circle.fill", .cyan, Color.white.opacity(0.22))
        case .warning:
            return ("exclamationmark.triangle.fill", .orange, Color.orange.opacity(0.55))
        case .error:
            return ("xmark.octagon.fill", .red, Color.red.opacity(0.6))
        }
    }

    // MARK: - Top Control Bar

    private var topControlBar: some View {
        let canDragWindow = (!coordinator.isWindowPinnedOnTop || !coordinator.isMaximized)
            && !coordinator.isClickThroughMode

        return GeometryReader { proxy in
            topControlBarRow(width: proxy.size.width)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(height: 38)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background {
            WindowDragAreaView(
                isDragEnabled: canDragWindow,
                showsGrabCursor: false,
                onDoubleClick: {
                    coordinator.centerWorkbenchAtTop(resetSize: false)
                }
            )
        }
        .contextMenu {
            topBarWindowContextMenu
        }
    }

    @ViewBuilder
    private var topBarWindowContextMenu: some View {
        Button {
            coordinator.centerWorkbenchAtTop(resetSize: false)
        } label: {
            Label("顶部居中工作台", systemImage: "align.horizontal.center")
        }

        Button {
            coordinator.centerWorkbenchAtTop(resetSize: true)
        } label: {
            Label("重置默认尺寸并顶部居中", systemImage: "arrow.counterclockwise")
        }

        Divider()

        Button {
            coordinator.toggleMaximized()
        } label: {
            Label(
                coordinator.isMaximized ? "还原浮窗尺寸 (⌘⇧F)" : "沉浸最大化 (⌘⇧F)",
                systemImage: coordinator.isMaximized
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right"
            )
        }

        Button {
            coordinator.toggleWindowPinnedOnTop()
        } label: {
            Label(
                coordinator.isWindowPinnedOnTop ? "切换为标准窗口模式 (⌘⇧P)" : "切换为置顶浮窗模式 (⌘⇧P)",
                systemImage: coordinator.isWindowPinnedOnTop ? "macwindow" : "pin"
            )
        }

        Divider()

        Button {
            coordinator.collapseToPill()
        } label: {
            Label("收起到顶部刘海胶囊", systemImage: "chevron.up")
        }
    }

    private func topControlBarRow(width: CGFloat) -> some View {
        let mode = coordinator.workbenchSessionMode
        let isCompact = width < 820

        return HStack(spacing: 4) {
            // Explicit native drag handle (always accessible even when top bar is dense at compact width)
            if coordinator.isWindowPinnedOnTop {
                ZStack {
                    WindowDragAreaView(
                        isDragEnabled: !coordinator.isMaximized && !coordinator.isClickThroughMode,
                        showsGrabCursor: true,
                        onDoubleClick: {
                            coordinator.centerWorkbenchAtTop(resetSize: false)
                        }
                    )
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(coordinator.isMaximized ? 0.28 : 0.56))
                        .allowsHitTesting(false)
                }
                .frame(width: 18, height: 22)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .fixedSize()
                .help(
                    coordinator.isMaximized
                        ? "沉浸最大化中；双击退出并顶部居中（右键更多窗口操作）"
                        : "按住拖动移动浮窗；双击一键顶部居中（右键更多窗口操作）"
                )
                .contextMenu {
                    topBarWindowContextMenu
                }
            }

            // LEFT ZONE (always visible): History Drawer + Mode Badge + Title / Timer
            Button {
                coordinator.toggleHistoryDrawer()
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 10))
                    Text("会话")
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
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(
                    coordinator.showHistoryDrawer ? Color.cyan.opacity(0.2) : Color.white.opacity(0.08),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(coordinator.showHistoryDrawer ? "收起会话列表抽屉" : "展开会话列表（新建 / 历史 / 演练）")

            sessionModeBadge(for: mode)

            if mode != .newDraft {
                TextField(
                    "输入会议标题…",
                    text: $coordinator.sessionTitleDraft
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .focused($isTopTitleFocused)
                .frame(minWidth: isCompact ? 48 : 64, idealWidth: isCompact ? 90 : 124, maxWidth: isCompact ? 130 : 170)
                .layoutPriority(0)
                .onSubmit {
                    guard !isIMEComposing() else { return }
                    isTopTitleFocused = false
                    Task { await coordinator.commitSessionTitle() }
                }
                .onExitCommand {
                    coordinator.suppressNextTopTitleBlurCommit = true
                    if let committed = coordinator.currentSession?.title {
                        coordinator.sessionTitleDraft = committed
                    }
                    isTopTitleFocused = false
                }
                .onChange(of: isTopTitleFocused) { wasFocused, isFocused in
                    if wasFocused && !isFocused {
                        if coordinator.suppressNextTopTitleBlurCommit {
                            coordinator.suppressNextTopTitleBlurCommit = false
                        } else if coordinator.workbenchSessionMode != .newDraft {
                            Task { await coordinator.commitSessionTitle() }
                        }
                    }
                }
                .help("点击直接编辑会议标题，回车或失焦保存，Esc 撤销")

                ElapsedTimerBadgeView(
                    clock: coordinator.clockState,
                    font: .system(size: 10, weight: .medium, design: .monospaced),
                    color: .white.opacity(0.72)
                )
                .fixedSize()

                if !isCompact && mode != .archivedHistory {
                    HStack(spacing: 2.5) {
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
                    .fixedSize()
                    .help("蓝 = 对方（系统音），绿 = 我（麦克风）")
                }
            }

            Spacer(minLength: 4)

            // CENTER ZONE (responsive): Primary recording controls + secondary controls (or compact overflow menu)
            if mode != .newDraft {
                recordingControls

                if !isCompact {
                    Divider()
                        .frame(height: 14)
                        .overlay(Color.white.opacity(0.15))

                    scenarioPickerMenu

                    if mode == .live && !coordinator.isReplaySimulating {
                        recordingModeAndMicMenu
                    }

                    // Bookmark toggle
                    let bookmarkHint = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.microBookmark.rawValue)
                    Button {
                        coordinator.toggleBookmarkBar()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 10))
                            if !bookmarkHint.isEmpty {
                                Text(bookmarkHint)
                                    .font(.system(size: 10, weight: .semibold))
                                    .lineLimit(1)
                            }
                        }
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3.5)
                        .background(
                            coordinator.showBookmarkBar ? Color.yellow.opacity(0.28) : Color.yellow.opacity(0.13),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("添加人工微书签\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.microBookmark.rawValue))")

                    aiEgressToggleButton(isNewDraft: false)
                    stealthHUDButton
                    secondScreenButton

                    Button {
                        coordinator.toggleRightSidebarVisible()
                    } label: {
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 11))
                            .foregroundStyle(coordinator.isRightSidebarVisible ? .cyan : .white.opacity(0.55))
                            .frame(width: 22, height: 22)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(coordinator.isRightSidebarVisible ? "收起右侧 AI 侧边栏" : "展开右侧 AI 侧边栏")
                } else {
                    if coordinator.aiEgressDisabled {
                        aiEgressToggleButton(isNewDraft: false)
                    }
                    compactTopBarOverflowMenu(mode: mode)
                }
            } else {
                // `.newDraft`: no duplicate "关外发" button here (kept in NewMeetingSetupView footer)
                if !isCompact {
                    stealthHUDButton
                    secondScreenButton
                } else {
                    compactTopBarOverflowMenu(mode: mode)
                }
            }

            Divider()
                .frame(height: 14)
                .overlay(Color.white.opacity(0.15))

            // RIGHT ZONE (always pinned, visible even at 640pt width): Settings + Window Mode + Maximize + Collapse
            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(width: 19, height: 22)
            }
            .buttonStyle(.plain)
            .help("偏好设置 (⌘,)")

            Button {
                coordinator.toggleWindowPinnedOnTop()
            } label: {
                Text(coordinator.isWindowPinnedOnTop ? "🪟 普通" : "📌 浮窗")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(coordinator.isWindowPinnedOnTop ? Color.mint : Color.orange)
                    .padding(.horizontal, 5.5)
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
                    .frame(width: 21, height: 21)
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

            Button {
                coordinator.collapseToPill()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 21, height: 21)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("收起到顶部刘海胶囊\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue))")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private var scenarioPickerMenu: some View {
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
                .padding(.horizontal, 5.5)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.1), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("切换会议场景预设（当前：\(coordinator.activeScenario.displayName)）")
    }

    private var recordingModeAndMicMenu: some View {
        Menu {
            Button {
                if coordinator.activeRecordingMode != .dual {
                    Task { await coordinator.toggleRecordingMode() }
                }
            } label: {
                Label(
                    "双轨（系统音 + 麦克风）",
                    systemImage: coordinator.activeRecordingMode == .dual ? "checkmark" : "waveform"
                )
            }

            Button {
                if coordinator.activeRecordingMode != .micOnly {
                    Task { await coordinator.toggleRecordingMode() }
                }
            } label: {
                Label(
                    "仅麦克风单轨",
                    systemImage: coordinator.activeRecordingMode == .micOnly ? "checkmark" : "mic"
                )
            }

            Divider()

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
            Text("🎙 \(coordinator.activeRecordingMode.displayName)")
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(coordinator.activeRecordingMode == .dual ? .cyan : .green)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.09), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("录音模式：\(coordinator.activeRecordingMode.displayName) · 麦克风：\(coordinator.activeMicrophoneDisplayName)（点击切换双轨/纯麦或选择麦克风）")
    }

    private func compactTopBarOverflowMenu(mode: MeetingCoordinator.WorkbenchSessionMode) -> some View {
        Menu {
            if mode != .newDraft {
                Menu("会议场景：\(coordinator.activeScenario.displayName)") {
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
                }

                if mode == .live && !coordinator.isReplaySimulating {
                    Menu("录音模式：\(coordinator.activeRecordingMode.displayName)") {
                        Button {
                            if coordinator.activeRecordingMode != .dual {
                                Task { await coordinator.toggleRecordingMode() }
                            }
                        } label: {
                            Label(
                                "双轨（系统音 + 麦克风）",
                                systemImage: coordinator.activeRecordingMode == .dual ? "checkmark" : "waveform"
                            )
                        }
                        Button {
                            if coordinator.activeRecordingMode != .micOnly {
                                Task { await coordinator.toggleRecordingMode() }
                            }
                        } label: {
                            Label(
                                "仅麦克风单轨",
                                systemImage: coordinator.activeRecordingMode == .micOnly ? "checkmark" : "mic"
                            )
                        }
                        Divider()
                        Button {
                            Task { await coordinator.selectMicrophone(uid: "") }
                        } label: {
                            Label(
                                "跟随系统默认",
                                systemImage: coordinator.config.preferredMicrophoneUID.isEmpty ? "checkmark" : "circle"
                            )
                        }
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
                        Divider()
                        Button("打开设置测麦…") {
                            coordinator.selectedSettingsTab = .audioAndASR
                            onOpenSettings()
                        }
                    }
                }

                Divider()

                Button {
                    coordinator.toggleBookmarkBar()
                } label: {
                    Label("添加微书签\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.microBookmark.rawValue))", systemImage: "bookmark.fill")
                }

                Button {
                    coordinator.toggleAIEgressDisabled()
                } label: {
                    Label(
                        coordinator.aiEgressDisabled ? "恢复允许 AI 外发" : "本场关闭 AI 外发",
                        systemImage: coordinator.aiEgressDisabled ? "shield.slash.fill" : "shield"
                    )
                }

                Button {
                    coordinator.toggleRightSidebarVisible()
                } label: {
                    Label(
                        coordinator.isRightSidebarVisible ? "收起右侧 AI 侧边栏" : "展开右侧 AI 侧边栏",
                        systemImage: "sidebar.right"
                    )
                }

                Divider()
            }

            Button {
                coordinator.toggleHideFromScreenSharing()
            } label: {
                Label(
                    coordinator.isHiddenFromScreenSharing ? "关闭屏幕共享隐身" : "开启屏幕共享隐身",
                    systemImage: coordinator.isHiddenFromScreenSharing ? "eye.slash.fill" : "eye"
                )
            }

            Button {
                coordinator.toggleClickThroughMode()
            } label: {
                let clickThroughSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleClickThrough.rawValue)
                Label(
                    coordinator.isClickThroughMode ? "退出鼠标穿透模式\(clickThroughSuffix)" : "开启鼠标穿透模式\(clickThroughSuffix)",
                    systemImage: "cursorarrow.click.2"
                )
            }

            Button {
                coordinator.toggleSecondScreenServer()
            } label: {
                Label(
                    coordinator.isSecondScreenRunning ? "关闭手机第二屏参谋" : "开启手机第二屏参谋",
                    systemImage: "iphone.radiowaves.left.and.right"
                )
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.84))
                .frame(width: 22, height: 22)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多工具（场景 / 录音模式 / 书签 / 隐身 / 手机第二屏）")
    }

    private func aiEgressToggleButton(isNewDraft: Bool) -> some View {
        Button {
            coordinator.toggleAIEgressDisabled()
        } label: {
            HStack(spacing: 2) {
                Image(systemName: coordinator.aiEgressDisabled ? "shield.slash.fill" : "shield")
                    .font(.system(size: 10))
                Text(coordinator.aiEgressDisabled ? "已禁 AI 外发" : "关外发")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(coordinator.aiEgressDisabled ? .white : .white.opacity(0.7))
            .padding(.horizontal, 5.5)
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
        .help(
            isNewDraft
                ? (coordinator.aiEgressDisabled
                    ? "已预设开录后关闭 AI 外发（点击恢复允许云端 AI 与听悟）"
                    : "开录前预设关闭 AI 外发：开录后仅保留录字与本地 Agent 交接")
                : "本场关闭 AI 外发：暂停右侧栏与远端问答，仅保留录字与本地 Agent 交接"
        )
    }

    // MARK: - v1.7 Stealth Opacity, Click-Through, Second-Screen QR, Talk Ratio & Calendar Prefill

    private var clickThroughBanner: some View {
        HStack(spacing: 6) {
            let exitHint = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.toggleClickThrough.rawValue)
            let exitCopy = exitHint.isEmpty ? "从菜单栏恢复操作" : "按 \(exitHint) 或从菜单栏恢复操作"
            Text("👁 鼠标穿透提词模式已开启（点击直接穿透至下方应用 · \(exitCopy)）")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(minWidth: 0, maxWidth: .infinity)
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
                .frame(width: 22, height: 22)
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
        .help("隐身提词：当前不透明度 \(String(opacityPercent))% · 鼠标穿透\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleClickThrough.rawValue))")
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
                        let clickThroughSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleClickThrough.rawValue)
                        Image(systemName: coordinator.isClickThroughMode ? "cursorarrow.click" : "cursorarrow.motionlines")
                        Text(coordinator.isClickThroughMode ? "退出鼠标穿透提词\(clickThroughSuffix)" : "开启鼠标穿透提词\(clickThroughSuffix)")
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
                    let exitHint = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.toggleClickThrough.rawValue)
                    let exitCopy = exitHint.isEmpty ? "从菜单栏恢复操作" : "按 \(exitHint) 或从菜单栏恢复操作"
                    Text("开启后点击将直接穿透至下方应用；随时\(exitCopy)。")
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
                    .frame(width: 22, height: 22)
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

    private var shouldShowTalkRatioStrip: Bool {
        coordinator.talkRatioSnapshot.hasSpeech
    }

    private var talkRatioStrip: some View {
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4.5)
        .frame(minWidth: 0, maxWidth: .infinity)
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

                    if coordinator.config.recordingMode == .dual && !coordinator.settingsDraft.isScreenCaptureAuthorized {
                        readinessStatusChip(
                            text: "🖥 系统录屏 · 未授权",
                            isReady: false,
                            emphasizedWarning: true,
                            helpText: "双轨录制需要系统「录屏与系统录音」权限，点击打开系统隐私设置"
                        ) {
                            coordinator.openScreenRecordingPrivacySystemSettings()
                        }
                    }

                    if !coordinator.aiEgressDisabled {
                        readinessStatusChip(
                            text: "🗣 实时转写 · \(coordinator.realtimeASRReadinessLabel)",
                            isReady: coordinator.isRealtimeASRConfigured,
                            emphasizedWarning: !coordinator.isRealtimeASRConfigured,
                            helpText: "点击打开「音频与转写」设置配置或实测实时语音转写引擎"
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

                    if !coordinator.failedHotKeys.isEmpty {
                        readinessStatusChip(
                            text: "⌨️ 热键冲突 (\(coordinator.failedHotKeys.count))",
                            isReady: false,
                            emphasizedWarning: true,
                            helpText: "以下全局热键被其他应用占用：\(coordinator.failedHotKeys.joined(separator: "、"))"
                        ) {
                            coordinator.selectedSettingsTab = .storageAndPrivacy
                            onOpenSettings()
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button {
                    coordinator.selectedSettingsTab = coordinator.pendingReadinessItems.first?.targetTab ?? .audioAndASR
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
                .help("打开偏好设置完成待检查项配置")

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
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Color.white.opacity(0.06), in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("暂时隐藏就绪引导条（配置完成后会自动消失）")
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minWidth: 0, maxWidth: .infinity)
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
    private func sessionModeBadge(for mode: MeetingCoordinator.WorkbenchSessionMode) -> some View {
        switch mode {
        case .newDraft:
            HStack(spacing: 3) {
                Circle()
                    .fill(Color.mint)
                    .frame(width: 6, height: 6)
                Text("新会议")
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.mint)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(Color.mint.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.mint.opacity(0.35), lineWidth: 0.6))
            .fixedSize()
            .help("新建会议准备中：可在下方卡片直接开录或按需调整设置")

        case .live:
            let dotColor: Color = coordinator.isReplaySimulating
                ? .purple
                : (coordinator.isRecording ? .red : (coordinator.isPaused ? .orange : .yellow))
            let labelText: String = coordinator.isReplaySimulating
                ? "演练"
                : (coordinator.isRecording ? "录制中" : (coordinator.isPaused ? "已暂停" : "处理中"))
            HStack(spacing: 3) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .shadow(color: dotColor.opacity(0.75), radius: 2.5)
                Text(labelText)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(dotColor)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(dotColor.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(dotColor.opacity(0.45), lineWidth: 0.6))
            .fixedSize()

        case .archivedHistory:
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 8.5, weight: .semibold))
                Text("历史")
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.cyan.opacity(0.92))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(Color.cyan.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.38), lineWidth: 0.6))
            .fixedSize()
            .help("正在查看历史归档会议（不会覆盖旧记录，点击右侧「+ 新会议」开始新录制）")
        }
    }

    @ViewBuilder
    private var recordingControls: some View {
        switch coordinator.workbenchSessionMode {
        case .live:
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
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.8)
                    .padding(.horizontal, 6)
            }

        case .newDraft:
            // `.newDraft` renders its primary start CTA inside `NewMeetingSetupView`.
            EmptyView()

        case .archivedHistory:
            Menu {
                Button {
                    Task { await coordinator.exportCurrentSessionToObsidian() }
                } label: {
                    Label("导出至 Obsidian Vault", systemImage: "square.and.arrow.up")
                }

                Button {
                    Task { await coordinator.generatePostMeetingSummaryAndArchive() }
                } label: {
                    Label(
                        coordinator.aiEgressDisabled
                            ? "生成复盘总结（已禁 AI 外发）"
                            : (coordinator.isGeneratingSummary ? "正在生成复盘总结…" : "生成复盘总结"),
                        systemImage: "doc.text.magnifyingglass"
                    )
                }
                .disabled(coordinator.isGeneratingSummary || coordinator.aiEgressDisabled)

                Divider()

                Button {
                    if let sessionId = coordinator.currentSession?.sessionId {
                        coordinator.revealSessionInFinder(sessionId)
                    }
                } label: {
                    Label("在 Finder 中打开目录", systemImage: "folder")
                }
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 9.5))
                    Text("导出")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 3.5)
                .background(Color.white.opacity(0.1), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("导出历史会议、生成复盘总结或在 Finder 中打开")

            Button {
                Task { await coordinator.prepareNewSessionDraft() }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.mint)
                    Text("新会议")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3.5)
                .background(Color.mint.opacity(0.2), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.mint.opacity(0.5), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("新建会议草稿 (⌘N)")
        }
    }

    // MARK: - Workspace Binding (`boundDirs`) + Pre-Meeting Context Files (`contextFiles`) Strip

    private var workspaceAndContextStrip: some View {
        HStack(spacing: 8) {
            // Multi-directory Workspace Binding Pill (opens management popover) + Capsules
            Button {
                if coordinator.activeBoundDirs.isEmpty {
                    coordinator.pickBoundDirectories()
                } else {
                    coordinator.showBoundDirsPopover.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.indigo.opacity(0.95))
                    Text(
                        coordinator.activeBoundDirs.isEmpty
                            ? "+ 绑定项目目录"
                            : "代码目录 (\(coordinator.activeBoundDirs.count))"
                    )
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(coordinator.activeBoundDirs.isEmpty ? .white.opacity(0.6) : .white.opacity(0.9))
                }
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3)
                .background(
                    coordinator.activeBoundDirs.isEmpty ? Color.white.opacity(0.06) : Color.indigo.opacity(0.22),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            coordinator.activeBoundDirs.isEmpty ? Color.white.opacity(0.1) : Color.indigo.opacity(0.55),
                            lineWidth: 0.7
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $coordinator.showBoundDirsPopover, arrowEdge: .bottom) {
                boundDirsPopoverContent
            }
            .onChange(of: coordinator.showBoundDirsPopover) { _, shown in
                if !shown {
                    coordinator.confirmClearBoundDirs = false
                }
            }
            .help(
                coordinator.activeBoundDirs.isEmpty
                    ? "绑定本地项目目录（供 Agent 查代码）"
                    : "点击管理已绑定目录（设为主目录 / 移除 / 追加 / 全部清空）"
            )

            if !coordinator.activeBoundDirs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(coordinator.activeBoundDirs.enumerated()), id: \.element) { idx, dir in
                            boundDirCapsule(path: dir, isPrimary: idx == 0)
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 4)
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
                    Text("参考文档 (\(coordinator.activeContextFiles.count))")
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
            .fixedSize()
            .popover(isPresented: $coordinator.showContextFilesPopover, arrowEdge: .bottom) {
                contextFilesPopoverContent
            }
            .onChange(of: coordinator.showContextFilesPopover) { _, shown in
                if !shown {
                    coordinator.confirmClearContextFiles = false
                }
            }
            .help("挂载纯文本 / Markdown / 源码参考文档（默认 24,000 字总预算）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5.5)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(Color.white.opacity(0.025))
    }

    private var boundDirsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已绑定代码目录 (\(coordinator.activeBoundDirs.count))")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("+ 继续添加…") {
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
                                        coordinator.showBoundDirsPopover = false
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
                    if coordinator.confirmClearBoundDirs {
                        Text("确认清空全部目录？")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.red)
                        Spacer()
                        Button("取消") {
                            coordinator.confirmClearBoundDirs = false
                        }
                        .controlSize(.small)
                        Button("确认清空", role: .destructive) {
                            coordinator.confirmClearBoundDirs = false
                            coordinator.clearBoundDirectories()
                            coordinator.showBoundDirsPopover = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Spacer()
                        Button("全部清空", role: .destructive) {
                            coordinator.confirmClearBoundDirs = true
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
                    .frame(minWidth: 18, minHeight: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("移除绑定目录：\(path)")
        }
        .padding(.leading, 7)
        .padding(.trailing, 3)
        .padding(.vertical, 1.5)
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
                Text("参考文档（会前纯文本资料）")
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
                        Text("已索引 \(String(coordinator.knowledgeIndexedChunkCount)) 段")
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
                Text("尚未挂载任何参考文档（支持 .md / .txt / .json / 源码文件，零录屏权限）。")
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
                                        .frame(minWidth: 18, minHeight: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)

                Divider()

                HStack {
                    if coordinator.confirmClearContextFiles {
                        Text("确认清空全部参考文档？")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.red)
                        Spacer()
                        Button("取消") {
                            coordinator.confirmClearContextFiles = false
                        }
                        .controlSize(.small)
                        Button("确认清空", role: .destructive) {
                            coordinator.confirmClearContextFiles = false
                            coordinator.clearContextFiles()
                            coordinator.showContextFilesPopover = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Spacer()
                        Button("全部清空", role: .destructive) {
                            coordinator.confirmClearContextFiles = true
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                }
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

                if coordinator.workbenchSessionMode == .newDraft {
                    NewMeetingSetupView(
                        coordinator: coordinator,
                        onOpenSettings: onOpenSettings
                    )
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TranscriptColumnView(
                        coordinator: coordinator,
                        onOpenSettings: onOpenSettings
                    )
                    .frame(width: leftWidth)
                    .frame(maxHeight: .infinity)

                    if coordinator.isRightSidebarVisible {
                        // Draggable vertical split handle (parent coordinate space prevents drag feedback jitter)
                        Rectangle()
                            .fill(Color.white.opacity(coordinator.isHoveringSplitDivider ? 0.18 : 0.11))
                            .frame(width: 5)
                            .overlay(
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(Color.white.opacity(coordinator.isHoveringSplitDivider ? 0.5 : 0.26))
                                    .frame(width: 1.5, height: 32)
                            )
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                if hovering && !coordinator.isHoveringSplitDivider {
                                    coordinator.isHoveringSplitDivider = true
                                    NSCursor.resizeLeftRight.push()
                                } else if !hovering && coordinator.isHoveringSplitDivider {
                                    coordinator.isHoveringSplitDivider = false
                                    NSCursor.pop()
                                }
                            }
                            .onDisappear {
                                if coordinator.isHoveringSplitDivider {
                                    coordinator.isHoveringSplitDivider = false
                                    NSCursor.pop()
                                }
                            }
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
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(name: "workbenchSplitSpace")
    }

    // MARK: - History Meeting Drawer + Accelerated Replay Footer

    private var historyDrawerPanel: some View {
        let isNewDraft = (coordinator.workbenchSessionMode == .newDraft)
        let isLive = (coordinator.workbenchSessionMode == .live)
        let filtered = coordinator.filteredRecentSessions

        return VStack(spacing: 0) {
            // Drawer Header
            HStack(spacing: 6) {
                Image(systemName: "rectangle.stack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text("会话")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                if !coordinator.recentSessions.isEmpty {
                    Text("\(coordinator.recentSessions.count)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.1), in: Capsule())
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
                        .frame(minWidth: 20, minHeight: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭会话抽屉")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.03))

            Divider().overlay(Color.white.opacity(0.1))

            // Primary Create Button + Search Bar
            VStack(spacing: 7) {
                Button {
                    Task { await coordinator.prepareNewSessionDraft() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isNewDraft ? "checkmark.circle.fill" : "plus.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(isLive ? .white.opacity(0.32) : .mint)
                        Text(isNewDraft ? "新建会议 · 准备中" : "新建会议")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isLive ? .white.opacity(0.38) : .white)
                            .lineLimit(1)
                        Spacer()
                        Text("⌘N")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle((isLive || isNewDraft) ? .white.opacity(0.25) : .white.opacity(0.55))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6.5)
                    .background(
                        isNewDraft ? Color.mint.opacity(0.18) : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isNewDraft ? Color.mint.opacity(0.6) : Color.white.opacity(0.14),
                                lineWidth: isNewDraft ? 1.0 : 0.7
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(isLive || isNewDraft)
                .help(
                    isLive
                        ? "请先停止当前录制或演练，再新建会议"
                        : (isNewDraft ? "当前已处于新建会议准备页" : "切换到空白新建会议草稿 (⌘N)")
                )

                // Compact Search Input
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.5))
                    TextField("搜索历史会议…", text: $coordinator.historySearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white)
                    if !coordinator.historySearchQuery.isEmpty {
                        Button {
                            coordinator.historySearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.5))
                                .frame(minWidth: 18, minHeight: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("清空搜索")
                    }
                }
                .padding(.horizontal, 7.5)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.6)
                )
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.015))

            Divider().overlay(Color.white.opacity(0.08))

            // Scrollable Session List + Full-Text Search Matches
            ScrollView {
                let trimmedQuery = coordinator.historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSearching = !trimmedQuery.isEmpty
                let fullTextHits = coordinator.historyFullTextMatches

                LazyVStack(alignment: .leading, spacing: 6) {
                    if coordinator.recentSessions.isEmpty {
                        Text("暂无历史会议记录")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 36)
                    } else if isSearching && filtered.isEmpty && fullTextHits.isEmpty && !coordinator.isSearchingHistoryFullText {
                        VStack(spacing: 8) {
                            Text("未找到匹配的会议或逐字稿")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.48))
                            Button("清空搜索") {
                                coordinator.historySearchQuery = ""
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.cyan)
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 32)
                    } else {
                        if !filtered.isEmpty {
                            if isSearching && (!fullTextHits.isEmpty || coordinator.isSearchingHistoryFullText) {
                                Text("会议标题 / 场景 (\(filtered.count))")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.48))
                                    .padding(.horizontal, 4)
                                    .padding(.top, 2)
                            }
                            ForEach(filtered) { session in
                                historySessionRow(session)
                            }
                        }

                        if isSearching {
                            if coordinator.isSearchingHistoryFullText {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.7)
                                    Text("正在全文检索逐字稿与纪要…")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                            } else if !fullTextHits.isEmpty {
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.mint.opacity(0.85))
                                    Text("全文命中 (\(fullTextHits.count))")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.65))
                                }
                                .padding(.horizontal, 4)
                                .padding(.top, filtered.isEmpty ? 2 : 8)

                                ForEach(Array(fullTextHits.enumerated()), id: \.offset) { _, hit in
                                    historyFullTextHitRow(hit, query: trimmedQuery)
                                }
                            }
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

    private func historyFullTextHitRow(_ hit: TranscriptSearchHit, query: String) -> some View {
        Button {
            Task { await coordinator.openHistorySearchMatch(hit, query: query) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(hit.sessionTitle)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    switch hit.source {
                    case .summary:
                        Text("纪要")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.indigo.opacity(0.95))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color.indigo.opacity(0.22), in: Capsule())
                    case .bookmark:
                        Text("书签 \(MeetingCoding.formatOffset(hit.offsetSec))")
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.orange.opacity(0.95))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                    case .transcript:
                        Text("[\(MeetingCoding.formatOffset(hit.offsetSec))]")
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.cyan.opacity(0.92))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Color.cyan.opacity(0.14), in: Capsule())
                    }
                }

                highlightedSearchSnippet(hit.text, query: query)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(hit.source == .summary ? "点击打开该会议并切换到复盘纪要" : "点击打开该会议并定位到命中原话")
    }

    private func highlightedSearchSnippet(_ text: String, query: String) -> Text {
        var attributed = AttributedString(text)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart...].range(of: trimmed, options: .caseInsensitive) {
                attributed[range].foregroundColor = Color.mint
                attributed[range].backgroundColor = Color.mint.opacity(0.18)
                searchStart = range.upperBound
            }
        }
        return Text(attributed)
    }

    private func historySessionRow(_ session: SessionMetadata) -> some View {
        let isSelected = (coordinator.currentSession?.sessionId == session.sessionId)
        let isLiveActive = isSelected && (coordinator.isSessionActive || coordinator.isReplaySimulating)
        let isRenaming = (coordinator.renamingSessionId == session.sessionId)
        let isConfirmingDelete = (coordinator.confirmDeleteSessionId == session.sessionId)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    Task { await coordinator.selectHistoricalSession(session.sessionId) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            if isLiveActive {
                                Circle()
                                    .fill(coordinator.isReplaySimulating ? Color.purple : (coordinator.isPaused ? Color.orange : Color.red))
                                    .frame(width: 6, height: 6)
                            }
                            Text(session.title)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white : .white.opacity(0.86))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }

                        HStack(spacing: 4) {
                            if isLiveActive {
                                Text(coordinator.isReplaySimulating ? "演练中" : (coordinator.isPaused ? "已暂停" : "进行中"))
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(coordinator.isReplaySimulating ? .purple : (coordinator.isPaused ? .orange : .red))
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(
                                        (coordinator.isReplaySimulating ? Color.purple : (coordinator.isPaused ? Color.orange : Color.red)).opacity(0.18),
                                        in: Capsule()
                                    )
                            } else {
                                Text(Self.formatHistoryDate(session.startedAt))
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.55))
                            }

                            Text(session.scenario.displayName)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.cyan.opacity(0.9))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.cyan.opacity(0.13), in: Capsule())

                            if session.asrProvider == "replay-sim" && !isLiveActive {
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

                // Clean row action menu (`⋯`)
                Menu {
                    Button {
                        coordinator.beginRenamingSession(session)
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }

                    Button {
                        Task { await coordinator.exportSessionToObsidian(sessionId: session.sessionId) }
                    } label: {
                        Label("导出至 Obsidian", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        coordinator.revealSessionInFinder(session.sessionId)
                    } label: {
                        Label("在 Finder 中显示", systemImage: "folder")
                    }

                    Divider()

                    Button(role: .destructive) {
                        coordinator.renamingSessionId = nil
                        coordinator.renameSessionDraft = ""
                        coordinator.confirmDeleteSessionId = session.sessionId
                    } label: {
                        Label("移至废纸篓", systemImage: "trash")
                    }
                    .disabled(isLiveActive)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("更多操作（重命名 / 导出 / Finder / 删除）")
            }

            if isRenaming {
                HStack(spacing: 5) {
                    TextField("输入新标题…", text: $coordinator.renameSessionDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white)
                        .focused($isHistoryRenameFocused)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3.5)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color.cyan.opacity(0.55), lineWidth: 0.7)
                        )
                        .onSubmit {
                            guard !isIMEComposing() else { return }
                            Task { await coordinator.commitRenamingSession(session.sessionId) }
                        }
                        .onExitCommand {
                            isHistoryRenameFocused = false
                            coordinator.cancelRenamingSession()
                        }

                    Button("保存") {
                        Task { await coordinator.commitRenamingSession(session.sessionId) }
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.65), in: Capsule())
                    .buttonStyle(.plain)

                    Button("取消") {
                        isHistoryRenameFocused = false
                        coordinator.cancelRenamingSession()
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(Color.cyan.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .onExitCommand {
                    isHistoryRenameFocused = false
                    coordinator.cancelRenamingSession()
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
                .fill(isSelected ? Color.cyan.opacity(0.13) : Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.cyan.opacity(0.55) : Color.white.opacity(0.08),
                            lineWidth: isSelected ? 1.0 : 0.7
                        )
                )
        )
    }

    private var historyReplayFooter: some View {
        Group {
            if coordinator.isReplaySimulating {
                HStack(spacing: 6) {
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.purple)
                    Text("演练中 \(coordinator.replayProgressText)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.purple.opacity(0.95))
                        .lineLimit(1)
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
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .background(Color.purple.opacity(0.12))
            } else {
                Menu {
                    Button {
                        Task { await coordinator.startQuickSampleReplay() }
                    } label: {
                        Label("快速演练（架构评审 · \(Int(coordinator.replaySpeed))x）", systemImage: "sparkles")
                    }

                    Button {
                        Task { await coordinator.startReplayFromJSONFilePicker() }
                    } label: {
                        Label("导入真实 audio_get.json 回放…", systemImage: "doc.badge.plus")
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
                    HStack(spacing: 5) {
                        Image(systemName: "play.rectangle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.purple.opacity(0.9))
                        Text("演练 / 导入回放")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                        Spacer()
                        Text("\(Int(coordinator.replaySpeed))x ▾")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.purple.opacity(0.88))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.purple.opacity(0.28), lineWidth: 0.6)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .disabled(coordinator.isSessionActive)
                .padding(8)
                .background(Color.white.opacity(0.02))
                .help("快速演练架构评审样例或导入 audio_get.json 倍速回放")
            }
        }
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
