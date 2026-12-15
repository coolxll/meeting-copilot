import AppKit
import Foundation
import MeetingCopilotCore

public enum StatusBarIconState: Equatable, Sendable {
    case idle
    case recording
    case paused
    case replay
}

/// Renders Meeting Copilot's bespoke monochrome macOS menu bar template icon,
/// derived from the AppIcon geometry (5-bar symmetrical waveform + 4-point AI spark).
/// - `.idle`: pure monochrome template image (`isTemplate = true`), auto-adapts to Light/Dark menu bars.
/// - `.recording`: monochrome appearance-adaptive waveform + crisp `.systemRed` live recording dot.
/// - `.paused`: muted monochrome waveform + `.systemOrange` badge with knocked-out pause bars.
/// - `.replay`: monochrome appearance-adaptive waveform + `.systemPurple` simulation replay dot.
public enum StatusBarIconRenderer {
    public static let canvasSize = NSSize(width: 18, height: 18)

    public static func makeImage(for state: StatusBarIconState) -> NSImage {
        let image = NSImage(size: canvasSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(state: state, in: ctx)
            return true
        }
        image.isTemplate = (state == .idle)
        image.accessibilityDescription = accessibilityDescription(for: state)
        return image
    }

    private static func accessibilityDescription(for state: StatusBarIconState) -> String {
        switch state {
        case .idle:
            return "Meeting Copilot"
        case .recording:
            return "Meeting Copilot 录制中"
        case .paused:
            return "Meeting Copilot 已暂停"
        case .replay:
            return "Meeting Copilot 演练回放中"
        }
    }

    private static func draw(state: StatusBarIconState, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let waveformPath = makeWaveformPath()
        switch state {
        case .idle:
            // Pure black template fill; macOS tints dynamically for light/dark menu bars & inactive displays.
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(waveformPath)
            ctx.fillPath()

            let sparkPath = makeSparkStarPath(
                center: CGPoint(x: 14.25, y: 14.25),
                radius: 3.0,
                concavity: 0.24
            )
            ctx.addPath(sparkPath)
            ctx.fillPath()

        case .recording:
            // Waveform tracks the menu bar's current vibrant appearance (black on light bar, white on dark bar).
            ctx.setFillColor(NSColor.labelColor.cgColor)
            ctx.addPath(waveformPath)
            ctx.fillPath()

            let dotRect = CGRect(x: 14.3 - 2.65, y: 14.2 - 2.65, width: 5.3, height: 5.3)
            ctx.setFillColor(NSColor.systemRed.cgColor)
            ctx.fillEllipse(in: dotRect)

        case .paused:
            ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.78).cgColor)
            ctx.addPath(waveformPath)
            ctx.fillPath()

            let badgeCenter = CGPoint(x: 14.3, y: 14.2)
            let badgeRadius: CGFloat = 2.75
            let badgePath = CGMutablePath()
            badgePath.addEllipse(in: CGRect(
                x: badgeCenter.x - badgeRadius,
                y: badgeCenter.y - badgeRadius,
                width: badgeRadius * 2,
                height: badgeRadius * 2
            ))
            let barWidth: CGFloat = 0.85
            let barHeight: CGFloat = 2.5
            let barOffset: CGFloat = 0.82
            for sign in [-1.0 as CGFloat, 1.0 as CGFloat] {
                let barRect = CGRect(
                    x: badgeCenter.x + sign * barOffset - barWidth / 2,
                    y: badgeCenter.y - barHeight / 2,
                    width: barWidth,
                    height: barHeight
                )
                badgePath.addRoundedRect(in: barRect, cornerWidth: 0.35, cornerHeight: 0.35)
            }
            ctx.setFillColor(NSColor.systemOrange.cgColor)
            ctx.addPath(badgePath)
            ctx.fillPath(using: .evenOdd)

        case .replay:
            ctx.setFillColor(NSColor.labelColor.cgColor)
            ctx.addPath(waveformPath)
            ctx.fillPath()

            let dotRect = CGRect(x: 14.3 - 2.65, y: 14.2 - 2.65, width: 5.3, height: 5.3)
            ctx.setFillColor(NSColor.systemPurple.cgColor)
            ctx.fillEllipse(in: dotRect)
        }
    }

    private static func makeWaveformPath() -> CGPath {
        let waveCenterX: CGFloat = 7.75
        let waveCenterY: CGFloat = 8.1
        let barWidth: CGFloat = 1.65
        let barPitch: CGFloat = 2.95
        let barHeights: [CGFloat] = [4.6, 8.4, 12.2, 8.4, 4.6]

        let path = CGMutablePath()
        for (idx, height) in barHeights.enumerated() {
            let centerX = waveCenterX + CGFloat(idx - 2) * barPitch
            let rect = CGRect(
                x: centerX - barWidth / 2,
                y: waveCenterY - height / 2,
                width: barWidth,
                height: height
            )
            let radius = min(barWidth, height) / 2
            path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
        }
        return path
    }

    private static func makeSparkStarPath(center: CGPoint, radius: CGFloat, concavity: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let cx = center.x
        let cy = center.y
        let r = radius
        let c = radius * concavity

        let top = CGPoint(x: cx, y: cy + r)
        let right = CGPoint(x: cx + r, y: cy)
        let bottom = CGPoint(x: cx, y: cy - r)
        let left = CGPoint(x: cx - r, y: cy)

        path.move(to: top)
        path.addCurve(
            to: right,
            control1: CGPoint(x: cx, y: cy + c),
            control2: CGPoint(x: cx + c, y: cy)
        )
        path.addCurve(
            to: bottom,
            control1: CGPoint(x: cx + c, y: cy),
            control2: CGPoint(x: cx, y: cy - c)
        )
        path.addCurve(
            to: left,
            control1: CGPoint(x: cx, y: cy - c),
            control2: CGPoint(x: cx - c, y: cy)
        )
        path.addCurve(
            to: top,
            control1: CGPoint(x: cx - c, y: cy),
            control2: CGPoint(x: cx, y: cy + c)
        )
        path.closeSubpath()
        return path
    }
}

@MainActor
public final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let coordinator: MeetingCoordinator
    private let onOpenSettings: @MainActor () -> Void
    private let onToggleHUD: @MainActor () -> Void
    private let onTogglePinnedOnTop: @MainActor () -> Void
    private let onToggleMaximize: @MainActor () -> Void
    private let onCenterTop: (@MainActor () -> Void)?
    private let onBringToFront: (@MainActor () -> Void)?
    private let isStandardWindowMiniaturized: (@MainActor () -> Bool)?
    private let onTacticalWhatToSay: (@MainActor () -> Void)?
    private let onQuit: @MainActor () -> Void

    private struct RenderedStatusSignature: Equatable {
        let iconState: StatusBarIconState
        let titleText: String
        let toolTip: String
    }

    private var refreshTimer: Timer?
    private var lastRenderedStatus: RenderedStatusSignature?

    public init(
        coordinator: MeetingCoordinator,
        onOpenSettings: @escaping @MainActor () -> Void,
        onToggleHUD: @escaping @MainActor () -> Void,
        onTogglePinnedOnTop: @escaping @MainActor () -> Void,
        onToggleMaximize: @escaping @MainActor () -> Void,
        onCenterTop: (@MainActor () -> Void)? = nil,
        onBringToFront: (@MainActor () -> Void)? = nil,
        isStandardWindowMiniaturized: (@MainActor () -> Bool)? = nil,
        onTacticalWhatToSay: (@MainActor () -> Void)? = nil,
        onQuit: @escaping @MainActor () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
        self.onToggleHUD = onToggleHUD
        self.onTogglePinnedOnTop = onTogglePinnedOnTop
        self.onToggleMaximize = onToggleMaximize
        self.onCenterTop = onCenterTop
        self.onBringToFront = onBringToFront
        self.isStandardWindowMiniaturized = isStandardWindowMiniaturized
        self.onTacticalWhatToSay = onTacticalWhatToSay
        self.onQuit = onQuit
        super.init()

        configureMenu()
        updateStatusButton()

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateStatusButton()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    public func invalidate() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        lastRenderedStatus = nil
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    public func updateStatusButton() {
        guard let button = statusItem.button else { return }

        let isRecordingOrTransitioning = coordinator.isRecording
            || coordinator.recordingState == .starting
            || coordinator.recordingState == .switching
        let isPausedOrPausing = coordinator.isPaused
            || coordinator.recordingState == .pausing

        let iconState: StatusBarIconState
        let baseTitleText: String
        let baseToolTip: String

        if isRecordingOrTransitioning {
            let elapsed = coordinator.formattedElapsedTime
            iconState = .recording
            if coordinator.recordingState == .starting {
                baseTitleText = " 启动中"
                baseToolTip = "Meeting Copilot · 正在启动录制"
            } else if coordinator.recordingState == .switching {
                baseTitleText = " 切换中"
                baseToolTip = "Meeting Copilot · 正在切换音轨"
            } else {
                baseTitleText = " " + elapsed
                baseToolTip = "Meeting Copilot · 录制中 \(elapsed)"
            }
        } else if isPausedOrPausing {
            let elapsed = coordinator.formattedElapsedTime
            iconState = .paused
            baseTitleText = " " + elapsed
            baseToolTip = "Meeting Copilot · 已暂停 \(elapsed)"
        } else if coordinator.isReplaySimulating {
            let speedText = "\(Int(coordinator.replaySpeed.rounded()))x"
            iconState = coordinator.isReplayPaused ? .paused : .replay
            baseTitleText = coordinator.isReplayPaused ? " 回放暂停" : " \(speedText)"
            baseToolTip = coordinator.isReplayPaused
                ? "Meeting Copilot · 演练回放已暂停"
                : "Meeting Copilot · 演练回放中 (\(speedText))"
        } else {
            iconState = .idle
            baseTitleText = ""
            baseToolTip = "Meeting Copilot · 待命"
        }

        let titleText: String
        if coordinator.isClickThroughMode {
            titleText = baseTitleText.isEmpty ? " 穿透" : "\(baseTitleText) 穿透"
        } else {
            titleText = baseTitleText
        }

        let clickThroughKeyHint = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.toggleClickThrough.rawValue)
        let clickThroughTag = clickThroughKeyHint.isEmpty ? "鼠标穿透" : "鼠标穿透(\(clickThroughKeyHint))"
        let effectiveToolTip = coordinator.isClickThroughMode
            ? "\(baseToolTip) · \(clickThroughTag)"
            : baseToolTip

        let signature = RenderedStatusSignature(
            iconState: iconState,
            titleText: titleText,
            toolTip: effectiveToolTip
        )
        guard signature != lastRenderedStatus else { return }

        let needsIconUpdate = lastRenderedStatus == nil
            || lastRenderedStatus?.iconState != iconState

        if needsIconUpdate {
            button.image = StatusBarIconRenderer.makeImage(for: iconState)
            button.contentTintColor = nil
        }

        if lastRenderedStatus == nil {
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.imagePosition = .imageLeading
        }

        if lastRenderedStatus?.titleText != titleText {
            button.title = titleText
        }
        if lastRenderedStatus?.toolTip != effectiveToolTip {
            button.toolTip = effectiveToolTip
        }
        lastRenderedStatus = signature
    }

    private func configureMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let toggleHUDSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue)
        let clickThroughSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleClickThrough.rawValue)
        let whatToSaySuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.tacticalWhatToSay.rawValue)
        let focusDockSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.focusTacticalDock.rawValue)
        let screenOCRSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.captureScreenOCR.rawValue)
        let bookmarkSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.microBookmark.rawValue)

        if coordinator.isClickThroughMode {
            let escapeItem = makeItem(title: "退出鼠标穿透模式\(clickThroughSuffix)", action: #selector(handleDisableClickThrough))
            if let icon = NSImage(systemSymbolName: "cursorarrow.click.2", accessibilityDescription: nil) {
                escapeItem.image = icon
            }
            menu.addItem(escapeItem)
            menu.addItem(.separator())
        }

        if !coordinator.isSessionActive,
           let upcoming = coordinator.activeUpcomingCalendarMeeting,
           upcoming.endDate > Date() {
            let trimmedTitle = upcoming.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty {
                let calendarItem = makeItem(
                    title: "📅 下一场：\(trimmedTitle)",
                    action: #selector(handleStartUpcomingCalendarMeeting)
                )
                calendarItem.toolTip = "点击立即以双轨模式开始录制「\(trimmedTitle)」"
                menu.addItem(calendarItem)
                menu.addItem(.separator())
            }
        }

        if !coordinator.failedHotKeys.isEmpty {
            let summary: String
            if coordinator.failedHotKeys.count <= 2 {
                summary = coordinator.failedHotKeys.joined(separator: "、")
            } else {
                summary = "\(coordinator.failedHotKeys.prefix(2).joined(separator: "、")) 等 \(coordinator.failedHotKeys.count) 项"
            }
            let conflictItem = makeItem(
                title: "⚠️ 热键冲突：\(summary)",
                action: #selector(handleOpenSettings)
            )
            conflictItem.toolTip = "以下全局热键被其他应用占用：\(coordinator.failedHotKeys.joined(separator: "、"))。可通过下方菜单项操作，或点此打开偏好设置。"
            menu.addItem(conflictItem)
            menu.addItem(.separator())
        }

        let headerTitle: String
        switch coordinator.workbenchSessionMode {
        case .live:
            let title = coordinator.currentSession?.title ?? "会议"
            let stateText: String
            if coordinator.recordingState == .starting {
                stateText = "启动中"
            } else if coordinator.recordingState == .switching {
                stateText = "切换中"
            } else if coordinator.recordingState == .pausing {
                stateText = "暂停中"
            } else if coordinator.isReplaySimulating {
                stateText = coordinator.isReplayPaused ? "演练已暂停" : "演练中"
            } else if coordinator.isRecording {
                stateText = "录制中"
            } else if coordinator.isPaused {
                stateText = "已暂停"
            } else {
                stateText = "进行中"
            }
            headerTitle = "\(title) · \(stateText) (\(coordinator.formattedElapsedTime))"
        case .archivedHistory:
            let title = coordinator.currentSession?.title ?? "历史会议"
            headerTitle = "历史：\(title) (\(coordinator.formattedElapsedTime))"
        case .newDraft:
            headerTitle = "Meeting Copilot · 新会议待命"
        }
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        if coordinator.isRecording {
            menu.addItem(makeItem(title: "暂停录制", action: #selector(handlePause)))
            menu.addItem(makeItem(title: "结束会话", action: #selector(handleStop)))
        } else if coordinator.isPaused {
            menu.addItem(makeItem(title: "继续录制", action: #selector(handleResume)))
            menu.addItem(makeItem(title: "结束会话", action: #selector(handleStop)))
        } else {
            if coordinator.workbenchSessionMode == .archivedHistory {
                menu.addItem(makeItem(title: "新建会议草稿", action: #selector(handlePrepareNewDraft), keyEquivalent: "n"))
            }
            menu.addItem(makeItem(title: "开始录制（双轨）", action: #selector(handleStartDual)))
            menu.addItem(makeItem(title: "开始录制（纯麦克风）", action: #selector(handleStartMicOnly)))
        }

        menu.addItem(.separator())
        let isStandardMiniaturized = isStandardWindowMiniaturized?() ?? false
        if !coordinator.isWindowPinnedOnTop && coordinator.isExpanded && coordinator.isStandardWindowHidden {
            menu.addItem(makeItem(title: "重新打开工作台窗口\(toggleHUDSuffix)", action: #selector(handleBringToFront)))
            menu.addItem(makeItem(title: "收起为顶部刘海胶囊", action: #selector(handleCollapseToPill)))
        } else if !coordinator.isWindowPinnedOnTop && coordinator.isExpanded && isStandardMiniaturized {
            menu.addItem(makeItem(title: "恢复工作台窗口\(toggleHUDSuffix)", action: #selector(handleToggleHUD)))
            menu.addItem(makeItem(title: "收起为顶部刘海胶囊", action: #selector(handleCollapseToPill)))
        } else if !coordinator.isWindowPinnedOnTop && coordinator.isExpanded {
            if onBringToFront != nil {
                menu.addItem(makeItem(title: "前置工作台窗口", action: #selector(handleBringToFront)))
            }
            menu.addItem(makeItem(title: "收起为顶部刘海胶囊\(toggleHUDSuffix)", action: #selector(handleCollapseToPill)))
        } else {
            let toggleTitle: String
            if coordinator.isExpanded {
                toggleTitle = "收起浮窗\(toggleHUDSuffix)"
            } else {
                toggleTitle = coordinator.isWindowPinnedOnTop ? "展开置顶浮窗\(toggleHUDSuffix)" : "展开标准窗口\(toggleHUDSuffix)"
            }
            menu.addItem(makeItem(title: toggleTitle, action: #selector(handleToggleHUD)))
            if coordinator.isExpanded && !coordinator.isEffectivelyPinnedOnTop, onBringToFront != nil {
                menu.addItem(makeItem(title: "前置工作台", action: #selector(handleBringToFront)))
            }
        }
        menu.addItem(makeItem(
            title: coordinator.isWindowPinnedOnTop ? "切换为标准窗口模式（窗口内 ⌘⇧P）" : "切换为置顶浮窗模式（窗口内 ⌘⇧P）",
            action: #selector(handleTogglePinnedOnTop)
        ))
        menu.addItem(makeItem(
            title: !coordinator.isWindowPinnedOnTop
                ? "缩放 / 退出全屏（窗口内 ⌘⇧F）"
                : (coordinator.isMaximized ? "还原浮窗尺寸（窗口内 ⌘⇧F）" : "沉浸最大化浮窗（窗口内 ⌘⇧F）"),
            action: #selector(handleToggleMaximize)
        ))
        menu.addItem(makeItem(
            title: coordinator.isWindowPinnedOnTop ? "顶部居中浮窗" : "顶部居中工作台",
            action: #selector(handleCenterTop)
        ))
        // Consolidated Display & Stealth submenu
        let displayStealthSubmenu = NSMenu(title: "显示与隐身")
        displayStealthSubmenu.autoenablesItems = false

        let screenShareHideItem = makeItem(
            title: "屏幕共享隐身",
            action: #selector(handleToggleHideFromScreenSharing)
        )
        screenShareHideItem.state = coordinator.isHiddenFromScreenSharing ? .on : .off
        displayStealthSubmenu.addItem(screenShareHideItem)

        let stealthNotchItem = makeItem(
            title: "待命完全隐匿刘海",
            action: #selector(handleToggleStealthNotchWhenIdle)
        )
        stealthNotchItem.state = coordinator.config.stealthNotchWhenIdle ? .on : .off
        displayStealthSubmenu.addItem(stealthNotchItem)

        let clickThroughItem = makeItem(
            title: "鼠标穿透模式\(clickThroughSuffix)",
            action: #selector(handleToggleClickThrough)
        )
        clickThroughItem.state = coordinator.isClickThroughMode ? .on : .off
        let canToggleClickThrough = coordinator.isClickThroughMode
            || (coordinator.isExpanded && coordinator.isWindowPinnedOnTop && !coordinator.isMaximized)
        clickThroughItem.isEnabled = canToggleClickThrough
        if !canToggleClickThrough {
            clickThroughItem.toolTip = "鼠标穿透提词仅在非最大化的置顶浮窗工作台可用"
        }
        displayStealthSubmenu.addItem(clickThroughItem)

        displayStealthSubmenu.addItem(.separator())

        let secondScreenItem = makeItem(
            title: "手机第二屏参谋",
            action: #selector(handleToggleSecondScreen)
        )
        secondScreenItem.state = coordinator.isSecondScreenRunning ? .on : .off
        displayStealthSubmenu.addItem(secondScreenItem)

        let displayStealthItem = NSMenuItem(title: "显示与隐身", action: nil, keyEquivalent: "")
        displayStealthItem.submenu = displayStealthSubmenu
        menu.addItem(displayStealthItem)

        menu.addItem(.separator())
        let hasSession = coordinator.currentSession != nil && coordinator.workbenchSessionMode != .newDraft

        let whatToSayItem = makeItem(title: "一键怎么回\(whatToSaySuffix)", action: #selector(handleTacticalWhatToSay))
        whatToSayItem.isEnabled = hasSession
        menu.addItem(whatToSayItem)

        let focusDockItem = makeItem(title: "聚焦参谋栏\(focusDockSuffix)", action: #selector(handleFocusTacticalDock))
        focusDockItem.isEnabled = hasSession
        menu.addItem(focusDockItem)

        let screenOCRItem = makeItem(title: "读取当前屏幕\(screenOCRSuffix)", action: #selector(handleCaptureScreenOCR))
        screenOCRItem.isEnabled = hasSession
        menu.addItem(screenOCRItem)

        let bookmarkItem = makeItem(title: "添加微书签\(bookmarkSuffix)", action: #selector(handleBookmark))
        bookmarkItem.isEnabled = hasSession
        menu.addItem(bookmarkItem)

        let copyDeltaItem = makeItem(title: "复制新增逐字稿（增量）", action: #selector(handleCopyDelta))
        copyDeltaItem.isEnabled = hasSession
        menu.addItem(copyDeltaItem)

        let exportItem = makeItem(title: "导出至 Obsidian Vault", action: #selector(handleExportObsidian))
        exportItem.isEnabled = hasSession
        menu.addItem(exportItem)

        menu.addItem(.separator())
        menu.addItem(makeItem(title: "打开本机会话目录", action: #selector(handleOpenDataFolder)))
        menu.addItem(makeItem(title: "偏好设置…", action: #selector(handleOpenSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "退出 Meeting Copilot", action: #selector(handleQuit), keyEquivalent: "q"))
    }

    private func makeItem(title: String, action: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    @objc private func handleStartUpcomingCalendarMeeting() {
        guard let meeting = coordinator.activeUpcomingCalendarMeeting,
              meeting.endDate > Date() else {
            return
        }
        let title = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
        onBringToFront?()
        Task {
            await coordinator.startNewSession(
                titleOverride: title.isEmpty ? nil : title,
                modeOverride: .dual
            )
        }
    }

    @objc private func handlePrepareNewDraft() {
        onBringToFront?()
        Task { await coordinator.prepareNewSessionDraft() }
    }

    @objc private func handleStartDual() {
        Task { await coordinator.startNewSession(modeOverride: .dual) }
    }

    @objc private func handleStartMicOnly() {
        Task { await coordinator.startNewSession(modeOverride: .micOnly) }
    }

    @objc private func handlePause() {
        Task { await coordinator.pauseSession() }
    }

    @objc private func handleResume() {
        Task { await coordinator.resumeSession() }
    }

    @objc private func handleStop() {
        Task { await coordinator.stopSession() }
    }

    @objc private func handleToggleHUD() {
        onToggleHUD()
    }

    @objc private func handleTogglePinnedOnTop() {
        onTogglePinnedOnTop()
    }

    @objc private func handleToggleMaximize() {
        onToggleMaximize()
    }

    @objc private func handleCenterTop() {
        if let onCenterTop {
            onCenterTop()
        } else {
            coordinator.centerWorkbenchAtTop(resetSize: false)
        }
    }

    @objc private func handleBringToFront() {
        onBringToFront?()
    }

    @objc private func handleCollapseToPill() {
        coordinator.collapseToPill()
    }

    @objc private func handleDisableClickThrough() {
        coordinator.disableClickThroughMode()
        coordinator.showToast("已退出鼠标穿透提词模式", severity: .info)
    }

    @objc private func handleToggleClickThrough() {
        coordinator.toggleClickThroughMode()
    }

    @objc private func handleToggleHideFromScreenSharing() {
        coordinator.toggleHideFromScreenSharing()
    }

    @objc private func handleToggleStealthNotchWhenIdle() {
        coordinator.toggleStealthNotchWhenIdle()
    }

    @objc private func handleToggleSecondScreen() {
        coordinator.toggleSecondScreenServer()
    }

    @objc private func handleTacticalWhatToSay() {
        if let onTacticalWhatToSay {
            onTacticalWhatToSay()
        } else {
            coordinator.triggerTacticalChip(.whatToSay)
        }
    }

    @objc private func handleFocusTacticalDock() {
        coordinator.focusTacticalInputBar()
    }

    @objc private func handleCaptureScreenOCR() {
        coordinator.captureScreenContextOnDemandInternal(
            includeImage: coordinator.includeScreenImageOnNextAsk,
            focusTacticalDockOnSuccess: true
        )
    }

    @objc private func handleBookmark() {
        coordinator.openBookmarkBar()
    }

    @objc private func handleCopyDelta() {
        coordinator.copyPreset(.copyDelta)
    }

    @objc private func handleExportObsidian() {
        Task { await coordinator.exportCurrentSessionToObsidian() }
    }

    @objc private func handleOpenDataFolder() {
        let url = coordinator.dataDirectoryURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func handleOpenSettings() {
        onOpenSettings()
    }

    @objc private func handleQuit() {
        onQuit()
    }
}
