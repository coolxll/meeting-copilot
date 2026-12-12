import AppKit
import Foundation
import MeetingCopilotCore

@MainActor
public final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let coordinator: MeetingCoordinator
    private let onOpenSettings: @MainActor () -> Void
    private let onToggleHUD: @MainActor () -> Void
    private let onTogglePinnedOnTop: @MainActor () -> Void
    private let onToggleMaximize: @MainActor () -> Void
    private let onBringToFront: (@MainActor () -> Void)?
    private let onQuit: @MainActor () -> Void

    private struct RenderedStatusSignature: Equatable {
        let symbolName: String
        let isRecording: Bool
        let isActiveTint: Bool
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
        onBringToFront: (@MainActor () -> Void)? = nil,
        onQuit: @escaping @MainActor () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
        self.onToggleHUD = onToggleHUD
        self.onTogglePinnedOnTop = onTogglePinnedOnTop
        self.onToggleMaximize = onToggleMaximize
        self.onBringToFront = onBringToFront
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

        let symbolName: String
        let tint: NSColor
        let titleText: String
        let toolTip: String
        let isRecording = coordinator.isRecording
        let isPaused = coordinator.isPaused
        let isActiveTint = isRecording || isPaused

        if isRecording {
            let elapsed = coordinator.formattedElapsedTime
            symbolName = "record.circle.fill"
            tint = .systemRed
            titleText = " " + elapsed
            toolTip = "Meeting Copilot · 录制中 \(elapsed)"
        } else if isPaused {
            let elapsed = coordinator.formattedElapsedTime
            symbolName = "pause.circle.fill"
            tint = .systemOrange
            titleText = " " + elapsed
            toolTip = "Meeting Copilot · 已暂停 \(elapsed)"
        } else {
            symbolName = "waveform.circle"
            tint = .labelColor
            titleText = ""
            toolTip = "Meeting Copilot · 待命"
        }

        let effectiveToolTip = coordinator.isClickThroughMode
            ? "\(toolTip) · 鼠标穿透(⌥M)"
            : toolTip

        let signature = RenderedStatusSignature(
            symbolName: symbolName,
            isRecording: isRecording,
            isActiveTint: isActiveTint,
            titleText: titleText,
            toolTip: effectiveToolTip
        )
        guard signature != lastRenderedStatus else { return }

        let needsIconUpdate = lastRenderedStatus == nil
            || lastRenderedStatus?.symbolName != symbolName
            || lastRenderedStatus?.isRecording != isRecording
            || lastRenderedStatus?.isActiveTint != isActiveTint

        if needsIconUpdate,
           let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Meeting Copilot") {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            let configured = image.withSymbolConfiguration(config) ?? image
            configured.isTemplate = !isActiveTint
            button.image = configured
            button.contentTintColor = isActiveTint ? tint : nil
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
        menu.delegate = self
        statusItem.menu = menu
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if coordinator.isClickThroughMode {
            let escapeItem = makeItem(title: "退出鼠标穿透模式 (⌥M)", action: #selector(handleDisableClickThrough))
            if let icon = NSImage(systemSymbolName: "cursorarrow.click.2", accessibilityDescription: nil) {
                escapeItem.image = icon
            }
            menu.addItem(escapeItem)
            menu.addItem(.separator())
        }

        let headerTitle: String
        if let session = coordinator.currentSession {
            let stateText = coordinator.isRecording ? "录制中" : (coordinator.isPaused ? "已暂停" : "已结束")
            headerTitle = "\(session.title) · \(stateText) (\(coordinator.formattedElapsedTime))"
        } else {
            headerTitle = "Meeting Copilot · 待命"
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
            menu.addItem(makeItem(title: "开始录制（双轨）", action: #selector(handleStartDual)))
            menu.addItem(makeItem(title: "开始录制（纯麦克风）", action: #selector(handleStartMicOnly)))
        }

        menu.addItem(.separator())
        if !coordinator.isWindowPinnedOnTop && coordinator.isExpanded && coordinator.isStandardWindowHidden {
            menu.addItem(makeItem(title: "重新打开工作台窗口 (⌥Space)", action: #selector(handleBringToFront)))
            menu.addItem(makeItem(title: "显示顶部刘海胶囊", action: #selector(handleCollapseToPill)))
        } else if !coordinator.isWindowPinnedOnTop && coordinator.isExpanded {
            if onBringToFront != nil {
                menu.addItem(makeItem(title: "前置 / 恢复工作台窗口", action: #selector(handleBringToFront)))
            }
            menu.addItem(makeItem(title: "收起为顶部刘海胶囊 (⌥Space)", action: #selector(handleToggleHUD)))
        } else {
            let toggleTitle: String
            if coordinator.isExpanded {
                toggleTitle = "收起浮窗 (⌥Space)"
            } else {
                toggleTitle = coordinator.isWindowPinnedOnTop ? "展开置顶浮窗 (⌥Space)" : "展开普通窗口 (⌥Space)"
            }
            menu.addItem(makeItem(title: toggleTitle, action: #selector(handleToggleHUD)))
            if coordinator.isExpanded && !coordinator.isEffectivelyPinnedOnTop, onBringToFront != nil {
                menu.addItem(makeItem(title: "前置工作台", action: #selector(handleBringToFront)))
            }
        }
        menu.addItem(makeItem(
            title: coordinator.isWindowPinnedOnTop ? "切换为普通窗口模式 (⌘⇧P)" : "切换为置顶浮窗模式 (⌘⇧P)",
            action: #selector(handleTogglePinnedOnTop)
        ))
        menu.addItem(makeItem(
            title: !coordinator.isWindowPinnedOnTop
                ? "缩放 / 最大化普通窗口 (⌘⇧F)"
                : (coordinator.isMaximized ? "还原浮窗 · 退出沉浸最大化 (⌘⇧F)" : "沉浸最大化 / 还原浮窗 (⌘⇧F)"),
            action: #selector(handleToggleMaximize)
        ))
        let secondScreenItem = makeItem(
            title: coordinator.isSecondScreenRunning ? "手机第二屏参谋（关闭）" : "手机第二屏参谋（开启）",
            action: #selector(handleToggleSecondScreen)
        )
        secondScreenItem.state = coordinator.isSecondScreenRunning ? .on : .off
        menu.addItem(secondScreenItem)
        menu.addItem(makeItem(title: "添加微书签 (⌥B)", action: #selector(handleBookmark)))
        menu.addItem(makeItem(title: "复制新增逐字稿（增量）", action: #selector(handleCopyDelta)))
        menu.addItem(makeItem(title: "导出至 Obsidian Vault", action: #selector(handleExportObsidian)))

        menu.addItem(.separator())
        menu.addItem(makeItem(title: "打开本机会话目录", action: #selector(handleOpenDataFolder)))
        menu.addItem(makeItem(title: "偏好设置…", action: #selector(handleOpenSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "退出 Meeting Copilot (0 MB)", action: #selector(handleQuit), keyEquivalent: "q"))
    }

    private func makeItem(title: String, action: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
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

    @objc private func handleBringToFront() {
        onBringToFront?()
    }

    @objc private func handleCollapseToPill() {
        coordinator.collapseToPill()
    }

    @objc private func handleDisableClickThrough() {
        coordinator.disableClickThroughMode()
        coordinator.showToast("已退出鼠标穿透提词模式")
    }

    @objc private func handleToggleSecondScreen() {
        coordinator.toggleSecondScreenServer()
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
