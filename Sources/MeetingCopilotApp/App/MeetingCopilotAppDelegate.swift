import AppKit
import Observation
import SwiftUI
import MeetingCopilotCore

/// Coordinates exclusive `WorkbenchView` ownership so `FloatingHUDRootView` never mounts
/// a second heavy `WorkbenchView` while `StandardWorkbenchWindow` is active or exiting full-screen.
@Observable
@MainActor
private final class FloatingHUDHostGate {
    var allowWorkbenchMount: Bool = false
}

/// Hosts only Collapsed Pill or Expanded Floating HUD inside `FloatingHUDPanel`.
/// Collapses to `Color.clear` whenever `StandardWorkbenchWindow` is the active surface,
/// preventing duplicate heavy `WorkbenchView` trees from ever mounting simultaneously.
private struct FloatingHUDRootView: View {
    @Bindable var coordinator: MeetingCoordinator
    let hostGate: FloatingHUDHostGate
    let onOpenSettings: () -> Void

    var body: some View {
        Group {
            if !coordinator.isExpanded {
                CollapsedPillView(coordinator: coordinator, onOpenSettings: onOpenSettings)
            } else if coordinator.isWindowPinnedOnTop && hostGate.allowWorkbenchMount {
                WorkbenchView(coordinator: coordinator, onOpenSettings: onOpenSettings)
            } else {
                Color.clear
            }
        }
        .preferredColorScheme(.dark)
    }
}

@MainActor
public final class MeetingCopilotAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let coordinator = MeetingCoordinator()
    private var appDataDirectoryLock: AppDataDirectoryLock?
    private let floatingHUDHostGate = FloatingHUDHostGate()
    private var hudPanel: FloatingHUDPanel?
    private var standardWindow: StandardWorkbenchWindow?
    private var lastPresentedStandardMode: Bool = false
    private var statusBarController: StatusBarController?
    private var hotKeyManager: HotKeyManager?
    private var settingsWindow: NSWindow?
    private var pendingLaunchURLs: [URL] = []
    private var hasBootstrapped: Bool = false
    private var isTerminating: Bool = false
    private var didReplyToTerminate: Bool = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let dirLock = AppDataDirectoryLock(baseDirectory: coordinator.dataDirectoryURL)
        dirLock.acquire()
        self.appDataDirectoryLock = dirLock

        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        let rootView = FloatingHUDRootView(
            coordinator: coordinator,
            hostGate: floatingHUDHostGate,
            onOpenSettings: { [weak self] in self?.openSettingsWindow() }
        )
        let panel = FloatingHUDPanel(rootView: rootView)
        coordinator.activeNotchGeometry = panel.currentNotchGeometry
        panel.onNotchGeometryChanged = { [weak self] geometry in
            self?.coordinator.activeNotchGeometry = geometry
        }
        panel.onRequestCollapseFromKeyEquivalent = { [weak self] in
            self?.coordinator.collapseToPill()
        }
        panel.onTogglePinnedOnTopKeyEquivalent = { [weak self] in
            self?.coordinator.toggleWindowPinnedOnTop()
        }
        panel.onToggleMaximizeKeyEquivalent = { [weak self] in
            self?.coordinator.toggleMaximized()
        }
        panel.onOpenTranscriptSearchKeyEquivalent = { [weak self] in
            self?.coordinator.openTranscriptSearchBar()
        }
        panel.isCardFocusModeActive = { [weak self] in
            guard let self else { return false }
            return self.coordinator.isCardFocusMode && self.coordinator.rightPaneTab == .cards
        }
        panel.onFocusModeStepNewerKeyEquivalent = { [weak self] in
            self?.coordinator.focusModeStepNewer()
        }
        panel.onFocusModeStepOlderKeyEquivalent = { [weak self] in
            self?.coordinator.focusModeStepOlder()
        }
        // Keep the fail-closed HUD panel hidden until bootstrap() loads config.json so
        // screen-share stealth and stealthNotchWhenIdle are respected with zero startup flash.
        self.hudPanel = panel

        coordinator.onLayoutStateChanged = { [weak self] in
            // Defer one main-queue turn when cross-window presentation changes so the triggering
            // SwiftUI button/AXPress action finishes cleanly before its hosting window hides or
            // NSApp switches activation policy (.accessory <-> .regular).
            DispatchQueue.main.async { [weak self] in
                self?.syncWindowPresentation()
            }
        }

        coordinator.onToggleStandardWindowZoom = { [weak self] in
            guard let self else { return }
            if self.coordinator.isStandardWindowHidden || self.standardWindow?.isVisible != true {
                self.bringWorkbenchToFront()
            }
            self.standardWindow?.toggleNativeZoomOrExitFullScreen()
        }

        coordinator.onSharingTypeChanged = { [weak self] hide in
            self?.hudPanel?.applyHideFromScreenSharing(hide)
            self?.standardWindow?.applyHideFromScreenSharing(hide)
            self?.settingsWindow?.sharingType = hide ? .none : .readOnly
        }

        coordinator.onOpacityChanged = { [weak self] opacity in
            self?.hudPanel?.applyOpacity(opacity)
            self?.standardWindow?.applyOpacity(opacity)
        }

        coordinator.onClickThroughChanged = { [weak self] enabled in
            self?.hudPanel?.applyClickThrough(enabled)
        }

        coordinator.onCenterWorkbenchAtTop = { [weak self] resetSize in
            guard let self else { return }
            if self.coordinator.isWindowPinnedOnTop {
                self.hudPanel?.centerExpandedAtTop(resetSize: resetSize, animated: true)
            } else {
                if self.coordinator.isStandardWindowHidden || self.standardWindow?.isVisible != true {
                    self.bringWorkbenchToFront()
                }
                self.standardWindow?.centerAtTop(resetSize: resetSize)
            }
        }

        coordinator.onRequestKeyWindowFocus = { [weak self] deferToNextRunLoop in
            guard let self else { return }
            if deferToNextRunLoop {
                DispatchQueue.main.async { [weak self] in
                    self?.activateActiveWorkbenchWindowForKeyInput()
                }
            } else {
                self.activateActiveWorkbenchWindowForKeyInput()
            }
        }

        statusBarController = StatusBarController(
            coordinator: coordinator,
            onOpenSettings: { [weak self] in self?.openSettingsWindow() },
            onToggleHUD: { [weak self] in self?.toggleHUDFromUser() },
            onTogglePinnedOnTop: { [weak self] in self?.coordinator.toggleWindowPinnedOnTop() },
            onToggleMaximize: { [weak self] in self?.coordinator.toggleMaximized() },
            onCenterTop: { [weak self] in self?.coordinator.centerWorkbenchAtTop(resetSize: false) },
            onBringToFront: { [weak self] in self?.bringWorkbenchToFront() },
            isStandardWindowMiniaturized: { [weak self] in self?.standardWindow?.isMiniaturized == true },
            onTacticalWhatToSay: { [weak self] in self?.triggerTacticalWhatToSayFromUser() },
            onQuit: { NSApp.terminate(nil) }
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        let hk = HotKeyManager { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleHUD:
                self.toggleHUDFromUser()
            case .microBookmark:
                guard self.coordinator.workbenchSessionMode != .newDraft,
                      self.coordinator.currentSession != nil else {
                    self.coordinator.openBookmarkBar()
                    return
                }
                if !self.coordinator.isWindowPinnedOnTop && self.standardWindow?.isMiniaturized == true {
                    self.coordinator.openBookmarkBar()
                } else {
                    self.coordinator.toggleBookmarkBar()
                }
            case .tacticalWhatToSay:
                self.triggerTacticalWhatToSayFromUser()
            case .focusTacticalDock:
                self.coordinator.focusTacticalInputBar()
            case .captureScreenOCR:
                self.coordinator.captureScreenContextOnDemandInternal(
                    includeImage: self.coordinator.includeScreenImageOnNextAsk,
                    focusTacticalDockOnSuccess: true
                )
            case .toggleClickThrough:
                self.coordinator.toggleClickThroughMode()
            }
        }
        self.hotKeyManager = hk
        coordinator.onReloadHotKeys = { [weak self] overrides in
            guard let self, let manager = self.hotKeyManager else { return }
            let resolved = HotKeyManager.resolvedBindings(from: overrides)
            let conflicts = manager.register(bindings: resolved)
            self.coordinator.applyHotKeyRegistrationResult(conflicts)
        }
        coordinator.onSetHotKeySuspended = { [weak self] suspended in
            guard let self, let manager = self.hotKeyManager else { return }
            if suspended {
                manager.suspendRegistration()
            } else {
                let resolved = HotKeyManager.resolvedBindings(from: self.coordinator.config.hotKeyBindings)
                let conflicts = manager.resumeRegistration(bindings: resolved)
                self.coordinator.applyHotKeyRegistrationResult(conflicts)
            }
        }

        Task { @MainActor in
            await coordinator.bootstrap()
            hasBootstrapped = true
            let resolvedHotKeys = HotKeyManager.resolvedBindings(from: coordinator.config.hotKeyBindings)
            let hotKeyConflicts = hk.register(bindings: resolvedHotKeys)
            coordinator.applyHotKeyRegistrationResult(hotKeyConflicts)
            hudPanel?.applyHideFromScreenSharing(coordinator.config.hideFromScreenSharing)
            standardWindow?.applyHideFromScreenSharing(coordinator.config.hideFromScreenSharing)
            settingsWindow?.sharingType = coordinator.config.hideFromScreenSharing ? .none : .readOnly
            if hudPanel?.isVisible != true && standardWindow?.isVisible != true {
                syncWindowPresentation()
            }
            if !coordinator.failedHotKeys.isEmpty {
                coordinator.showToast(
                    "全局热键冲突（\(coordinator.failedHotKeys.joined(separator: "、"))），可通过菜单栏或界面按钮操作",
                    severity: .warning
                )
            }
            let urls = pendingLaunchURLs
            pendingLaunchURLs.removeAll()
            for url in urls {
                await handleIncomingURL(url)
            }
        }
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        coordinator.refreshAvailableMicrophones()
        syncSettingsWindowLevel(appIsActive: true)
    }

    public func applicationDidResignActive(_ notification: Notification) {
        coordinator.cancelRecordingHotKey()
        syncSettingsWindowLevel(appIsActive: false)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator.disableClickThroughMode()
        if !coordinator.isWindowPinnedOnTop {
            bringWorkbenchToFront()
            return true
        }
        NSApp.activate(ignoringOtherApps: true)
        if coordinator.isExpanded {
            floatingHUDHostGate.allowWorkbenchMount = true
            hudPanel?.makeKeyAndOrderFront(nil)
        } else {
            coordinator.toggleExpanded()
        }
        syncSettingsWindowLevel(appIsActive: true)
        return true
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            dispatchIncomingURL(url)
        }
    }

    private func dispatchIncomingURL(_ url: URL) {
        if hasBootstrapped {
            Task { @MainActor in
                await handleIncomingURL(url)
            }
        } else {
            pendingLaunchURLs.append(url)
        }
    }

    private func handleIncomingURL(_ url: URL) async {
        if coordinator.config.launchToRecordURLSchemeEnabled,
           URLSchemeRouter.parse(url) == .toggle {
            toggleHUDFromUser()
            return
        }
        await coordinator.handleURLScheme(url)
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        // Perform clean ordered async teardown (stop capture + flush VAD + destroy Process Tap + stop HTTP MCP + save meta.json).
        // Save Workbench dimensions before teardown if currently expanded.
        hudPanel?.saveWorkbenchFrameIfExpanded()
        standardWindow?.saveWorkbenchFrameIfNormal()
        hotKeyManager?.unregisterAll()
        statusBarController?.invalidate()
        hudPanel?.orderOut(nil)
        standardWindow?.hideAndDetach()
        settingsWindow?.close()

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self?.finishTermination()
        }

        Task { @MainActor [weak self] in
            guard let self else {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            await self.coordinator.shutdown()
            timeoutTask.cancel()
            self.finishTermination()
        }
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) {
        appDataDirectoryLock?.release()
        appDataDirectoryLock = nil
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleScreenParametersDidChange(_ notification: Notification) {
        hudPanel?.reanchorForScreenChange()
        standardWindow?.reanchorForScreenChange()
    }

    // MARK: - Two-Mode Window Coordinator (Floating HUD ↔ Standard macOS Window)

    private func ensureStandardWindow() -> StandardWorkbenchWindow {
        if let existing = standardWindow {
            return existing
        }
        let window = StandardWorkbenchWindow()
        window.applyHideFromScreenSharing(coordinator.config.hideFromScreenSharing)
        window.applyOpacity(coordinator.workbenchOpacity)
        window.onDidHideByCloseButton = { [weak self] in
            guard let self else { return }
            self.coordinator.isStandardWindowHidden = true
            self.syncSettingsWindowLevel(appIsActive: NSApp.isActive)
        }
        window.onFullScreenStateChanged = { [weak self] _ in
            guard let self else { return }
            self.syncSettingsWindowLevel(appIsActive: NSApp.isActive)
        }
        self.standardWindow = window
        return window
    }

    private func makeStandardWorkbenchView() -> some View {
        WorkbenchView(
            coordinator: coordinator,
            onOpenSettings: { [weak self] in self?.openSettingsWindow() }
        )
        .preferredColorScheme(.dark)
    }

    private func syncWindowPresentation() {
        let isExpanded = coordinator.isExpanded
        let useStandardWindow = isExpanded && !coordinator.isWindowPinnedOnTop

        if useStandardWindow {
            floatingHUDHostGate.allowWorkbenchMount = false
            if !coordinator.isStandardWindowHidden {
                let settingsWasKey = (settingsWindow?.isVisible == true && settingsWindow?.isKeyWindow == true)
                let preferredScreen = (hudPanel?.isVisible == true ? hudPanel?.screen : nil)
                    ?? standardWindow?.screen
                    ?? NSScreen.main
                    ?? NSScreen.screens.first

                if hudPanel?.isVisible == true {
                    hudPanel?.saveWorkbenchFrameIfExpanded()
                    hudPanel?.hideForStandardWindow()
                }

                let window = ensureStandardWindow()
                let needsRestoreFrame = !lastPresentedStandardMode || (!window.isVisible && !window.isMiniaturized)
                let switchedPolicyToRegular = (NSApp.activationPolicy() != .regular)
                if switchedPolicyToRegular {
                    NSApp.setActivationPolicy(.regular)
                }
                let keepSettingsInFront = settingsWasKey && !coordinator.showBookmarkBar
                window.present(
                    on: preferredScreen,
                    restoreSharedFrame: needsRestoreFrame,
                    activateAndFocus: !keepSettingsInFront
                ) {
                    self.makeStandardWorkbenchView()
                }
                lastPresentedStandardMode = true
                syncSettingsWindowLevel(appIsActive: NSApp.isActive)
                if keepSettingsInFront {
                    settingsWindow?.makeKeyAndOrderFront(nil)
                } else if switchedPolicyToRegular {
                    // On the first .accessory -> .regular transition, WindowServer may still be
                    // promoting the process; re-assert key/front on the next runloop turn.
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let self, let window,
                              self.coordinator.isExpanded,
                              !self.coordinator.isWindowPinnedOnTop,
                              !self.coordinator.isStandardWindowHidden else {
                            return
                        }
                        NSApp.activate(ignoringOtherApps: true)
                        window.makeKeyAndOrderFront(nil)
                        self.syncSettingsWindowLevel(appIsActive: true)
                    }
                }
                return
            } else {
                hudPanel?.hideForStandardWindow()
                if let window = standardWindow, window.isVisible {
                    window.hideAndDetach()
                }
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
                lastPresentedStandardMode = true
            }
            syncSettingsWindowLevel(appIsActive: NSApp.isActive)
            return
        }

        // Target is Collapsed Notch Pill OR Expanded Floating HUD.
        if let window = standardWindow, window.isExitingOrInFullScreen {
            floatingHUDHostGate.allowWorkbenchMount = false
            window.exitFullScreenIfNeeded { [weak self] in
                self?.syncWindowPresentation()
            }
            return
        }

        let preferredScreen = (standardWindow?.isVisible == true ? standardWindow?.screen : nil)
            ?? hudPanel?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let cameFromStandardWindow = lastPresentedStandardMode

        if let window = standardWindow {
            window.saveWorkbenchFrameIfNormal()
            window.hideAndDetach()
        }
        lastPresentedStandardMode = false
        floatingHUDHostGate.allowWorkbenchMount = isExpanded

        let hasActiveTicker = !(coordinator.notchTacticalTickerText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty ?? true)
        let shouldAnimate = !(cameFromStandardWindow && isExpanded)
        hudPanel?.updateLayout(
            expanded: isExpanded,
            maximized: coordinator.isMaximized,
            pinnedOnTop: true,
            allowsKeyInput: coordinator.showBookmarkBar,
            activeNotchEars: coordinator.shouldShowActiveNotchEars,
            stealthIdle: coordinator.config.stealthNotchWhenIdle,
            tickerExpanded: hasActiveTicker,
            animated: shouldAnimate,
            preferredScreen: preferredScreen
        )
        syncSettingsWindowLevel(appIsActive: NSApp.isActive)
    }

    private func toggleHUDFromUser() {
        if coordinator.isExpanded && !coordinator.isWindowPinnedOnTop {
            if coordinator.isStandardWindowHidden || standardWindow?.isMiniaturized == true {
                bringWorkbenchToFront()
                return
            }
        }
        coordinator.toggleExpanded()
    }

    private func triggerTacticalWhatToSayFromUser() {
        guard coordinator.workbenchSessionMode != .newDraft,
              coordinator.currentSession != nil else {
            // Do not expand or steal focus in .newDraft; let Coordinator emit the warning toast / collapsed ticker.
            coordinator.triggerTacticalChip(.whatToSay)
            return
        }
        ensureWorkbenchVisibleForTacticalAction(requiresKeyFocus: false)
        coordinator.triggerTacticalChip(.whatToSay)
    }

    private func bringWorkbenchToFront() {
        coordinator.disableClickThroughMode()
        if !coordinator.isWindowPinnedOnTop {
            floatingHUDHostGate.allowWorkbenchMount = false
            coordinator.isExpanded = true
            coordinator.isStandardWindowHidden = false
            let window = ensureStandardWindow()
            if hudPanel?.isVisible == true {
                hudPanel?.saveWorkbenchFrameIfExpanded()
                hudPanel?.hideForStandardWindow()
            }
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            lastPresentedStandardMode = true
            window.bringToFrontAndFocus {
                self.makeStandardWorkbenchView()
            }
            syncSettingsWindowLevel(appIsActive: true)
            return
        }

        if coordinator.isExpanded {
            floatingHUDHostGate.allowWorkbenchMount = true
            NSApp.activate(ignoringOtherApps: true)
            hudPanel?.makeKeyAndOrderFront(nil)
            syncSettingsWindowLevel(appIsActive: true)
        } else {
            coordinator.toggleExpanded()
        }
    }

    private func ensureWorkbenchVisibleForTacticalAction(requiresKeyFocus: Bool = false) {
        let needsLayout = !coordinator.isExpanded
            || coordinator.isStandardWindowHidden
            || (!coordinator.isWindowPinnedOnTop && standardWindow?.isMiniaturized == true)
        coordinator.isRightSidebarVisible = true
        coordinator.clearNotchTacticalTicker()
        if coordinator.unreadCautionCardsCount > 0 {
            coordinator.unreadCautionCardsCount = 0
        }
        if !coordinator.isWindowPinnedOnTop {
            if requiresKeyFocus {
                if needsLayout || standardWindow?.isVisible != true {
                    bringWorkbenchToFront()
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    standardWindow?.makeKeyAndOrderFront(nil)
                    syncSettingsWindowLevel(appIsActive: true)
                }
            } else {
                // Read-only teleprompter reveal (e.g. ⌥↩): surface the Standard Window without
                // activating NSApp or stealing keyboard focus from Zoom/Meet.
                if needsLayout || standardWindow?.isVisible != true {
                    floatingHUDHostGate.allowWorkbenchMount = false
                    coordinator.isExpanded = true
                    coordinator.isStandardWindowHidden = false
                    let window = ensureStandardWindow()
                    let preferredScreen = (hudPanel?.isVisible == true ? hudPanel?.screen : nil)
                        ?? window.screen
                        ?? NSScreen.main
                        ?? NSScreen.screens.first
                    if hudPanel?.isVisible == true {
                        hudPanel?.saveWorkbenchFrameIfExpanded()
                        hudPanel?.hideForStandardWindow()
                    }
                    if NSApp.activationPolicy() != .regular {
                        NSApp.setActivationPolicy(.regular)
                    }
                    lastPresentedStandardMode = true
                    window.present(
                        on: preferredScreen,
                        restoreSharedFrame: !window.isVisible && !window.isMiniaturized,
                        activateAndFocus: false
                    ) {
                        self.makeStandardWorkbenchView()
                    }
                    syncSettingsWindowLevel(appIsActive: NSApp.isActive)
                } else {
                    standardWindow?.orderFrontRegardless()
                }
            }
            return
        }
        if needsLayout {
            coordinator.isExpanded = true
            coordinator.isStandardWindowHidden = false
            coordinator.onLayoutStateChanged?()
        } else {
            hudPanel?.orderFrontRegardless()
        }
    }

    private func activateActiveWorkbenchWindowForKeyInput() {
        guard coordinator.isExpanded, !coordinator.isStandardWindowHidden else { return }
        if coordinator.isClickThroughMode {
            coordinator.disableClickThroughMode()
        }
        if !coordinator.isWindowPinnedOnTop {
            let window = ensureStandardWindow()
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else if let panel = hudPanel {
            panel.allowsKeyInput = true
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
        syncSettingsWindowLevel(appIsActive: true)
    }

    private func desiredSettingsWindowLevel(appIsActive: Bool) -> NSWindow.Level {
        if appIsActive,
           let panel = hudPanel,
           panel.isVisible,
           panel.isExpandedMode,
           panel.level.rawValue >= NSWindow.Level.floating.rawValue {
            let elevated = min(panel.level.rawValue + 1, NSWindow.Level.floating.rawValue + 1)
            return NSWindow.Level(rawValue: min(elevated, NSWindow.Level.statusBar.rawValue - 1))
        }
        return .normal
    }

    private func syncSettingsWindowLevel(appIsActive: Bool) {
        guard let settingsWindow, settingsWindow.isVisible else { return }
        let targetLevel = desiredSettingsWindowLevel(appIsActive: appIsActive)
        if settingsWindow.level != targetLevel {
            settingsWindow.level = targetLevel
        }
    }

    private func finishTermination() {
        guard !didReplyToTerminate else { return }
        didReplyToTerminate = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Meeting Copilot")
        let settingsItem = NSMenuItem(
            title: "偏好设置…",
            action: #selector(openSettingsFromMenu),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: "退出 Meeting Copilot",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = NSApp
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File Menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        let newMeetingItem = NSMenuItem(
            title: "新建会议",
            action: #selector(prepareNewSessionFromMenu),
            keyEquivalent: "n"
        )
        newMeetingItem.keyEquivalentModifierMask = [.command]
        newMeetingItem.target = self
        fileMenu.addItem(newMeetingItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit Menu (targets nil to route cleanly through the responder chain for Cmd+Z/X/C/V/A)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        let undoItem = NSMenuItem(title: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        undoItem.target = nil
        editMenu.addItem(undoItem)

        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        redoItem.target = nil
        editMenu.addItem(redoItem)

        editMenu.addItem(.separator())

        let cutItem = NSMenuItem(title: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.target = nil
        editMenu.addItem(cutItem)

        let copyItem = NSMenuItem(title: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copyItem.target = nil
        editMenu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pasteItem.target = nil
        editMenu.addItem(pasteItem)

        let selectAllItem = NSMenuItem(title: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = nil
        editMenu.addItem(selectAllItem)

        editMenu.addItem(.separator())

        let findTranscriptItem = NSMenuItem(
            title: "查找逐字稿…",
            action: #selector(openTranscriptSearchFromMenu),
            keyEquivalent: "f"
        )
        findTranscriptItem.keyEquivalentModifierMask = [.command]
        findTranscriptItem.target = self
        editMenu.addItem(findTranscriptItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View Menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "视图")
        let toggleFocusModeItem = NSMenuItem(
            title: "切换提词专注态",
            action: #selector(toggleCardFocusModeFromMenu),
            keyEquivalent: ""
        )
        toggleFocusModeItem.target = self
        viewMenu.addItem(toggleFocusModeItem)

        let focusNewerItem = NSMenuItem(
            title: "上一条提词卡片",
            action: #selector(focusModeStepNewerFromMenu),
            keyEquivalent: "["
        )
        focusNewerItem.keyEquivalentModifierMask = [.command]
        focusNewerItem.target = self
        viewMenu.addItem(focusNewerItem)

        let focusOlderItem = NSMenuItem(
            title: "下一条提词卡片",
            action: #selector(focusModeStepOlderFromMenu),
            keyEquivalent: "]"
        )
        focusOlderItem.keyEquivalentModifierMask = [.command]
        focusOlderItem.target = self
        viewMenu.addItem(focusOlderItem)

        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        let togglePinnedItem = NSMenuItem(
            title: "置顶浮窗 / 标准窗口",
            action: #selector(togglePinnedOnTopFromMenu),
            keyEquivalent: "p"
        )
        togglePinnedItem.keyEquivalentModifierMask = [.command, .shift]
        togglePinnedItem.target = self
        windowMenu.addItem(togglePinnedItem)

        let toggleMaximizeItem = NSMenuItem(
            title: "缩放 / 沉浸最大化",
            action: #selector(toggleMaximizeFromMenu),
            keyEquivalent: "f"
        )
        toggleMaximizeItem.keyEquivalentModifierMask = [.command, .shift]
        toggleMaximizeItem.target = self
        windowMenu.addItem(toggleMaximizeItem)

        let centerTopItem = NSMenuItem(
            title: "顶部居中工作台",
            action: #selector(centerWorkbenchAtTopFromMenu),
            keyEquivalent: ""
        )
        centerTopItem.target = self
        windowMenu.addItem(centerTopItem)

        let resetFrameItem = NSMenuItem(
            title: "重置默认尺寸并顶部居中",
            action: #selector(resetWorkbenchFrameFromMenu),
            keyEquivalent: ""
        )
        resetFrameItem.target = self
        windowMenu.addItem(resetFrameItem)
        windowMenu.addItem(.separator())

        let minimizeItem = NSMenuItem(
            title: "最小化",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        minimizeItem.target = nil
        windowMenu.addItem(minimizeItem)

        let zoomItem = NSMenuItem(
            title: "缩放",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        zoomItem.target = nil
        windowMenu.addItem(zoomItem)

        let fullScreenItem = NSMenuItem(
            title: "进入全屏幕",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        fullScreenItem.target = nil
        windowMenu.addItem(fullScreenItem)

        windowMenu.addItem(.separator())
        let closeWindowItem = NSMenuItem(
            title: "关闭窗口",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        closeWindowItem.target = nil
        windowMenu.addItem(closeWindowItem)
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func prepareNewSessionFromMenu() {
        bringWorkbenchToFront()
        Task { await coordinator.prepareNewSessionDraft() }
    }

    @objc private func openTranscriptSearchFromMenu() {
        coordinator.openTranscriptSearchBar()
    }

    @objc private func openSettingsFromMenu() {
        openSettingsWindow()
    }

    @objc private func togglePinnedOnTopFromMenu() {
        coordinator.toggleWindowPinnedOnTop()
    }

    @objc private func toggleMaximizeFromMenu() {
        coordinator.toggleMaximized()
    }

    @objc private func centerWorkbenchAtTopFromMenu() {
        coordinator.centerWorkbenchAtTop(resetSize: false)
    }

    @objc private func resetWorkbenchFrameFromMenu() {
        coordinator.centerWorkbenchAtTop(resetSize: true)
    }

    @objc private func toggleCardFocusModeFromMenu() {
        coordinator.toggleCardFocusMode()
    }

    @objc private func focusModeStepNewerFromMenu() {
        coordinator.focusModeStepNewer()
    }

    @objc private func focusModeStepOlderFromMenu() {
        coordinator.focusModeStepOlder()
    }

    public func openSettingsWindow() {
        coordinator.disableClickThroughMode()
        let targetSharingType: NSWindow.SharingType = coordinator.config.hideFromScreenSharing ? .none : .readOnly
        if let existing = settingsWindow {
            let wasVisible = existing.isVisible
            if !wasVisible {
                Task { @MainActor in
                    await coordinator.onSettingsOpened()
                }
            }
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.delegate = self
            existing.hidesOnDeactivate = false
            existing.level = desiredSettingsWindowLevel(appIsActive: true)
            existing.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            existing.sharingType = targetSharingType
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            syncSettingsWindowLevel(appIsActive: true)
            return
        }

        Task { @MainActor in
            await coordinator.onSettingsOpened()
        }
        let settingsView = SettingsView(coordinator: coordinator)
        let hosting = NSHostingController(rootView: settingsView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Meeting Copilot 偏好设置"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.hidesOnDeactivate = false
        window.level = desiredSettingsWindowLevel(appIsActive: true)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.sharingType = targetSharingType
        window.minSize = NSSize(width: 680, height: 520)
        window.setContentSize(NSSize(width: 780, height: 640))
        window.center()
        self.settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        syncSettingsWindowLevel(appIsActive: true)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isTerminating,
              sender === settingsWindow,
              coordinator.settingsDraft.hasUnsavedChanges(comparedTo: coordinator.config) else {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "有未保存的设置更改"
        alert.informativeText = "直接关闭将丢弃当前未保存的修改。"
        alert.addButton(withTitle: "保存并关闭")
        alert.addButton(withTitle: "放弃更改并关闭")
        alert.addButton(withTitle: "取消")
        alert.window.sharingType = coordinator.isHiddenFromScreenSharing ? .none : .readOnly

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            Task { @MainActor [weak self, weak sender] in
                guard let self, let sender else { return }
                await self.coordinator.saveSettings()
                if !self.coordinator.settingsDraft.hasUnsavedChanges(comparedTo: self.coordinator.config) {
                    sender.close()
                }
            }
            return false
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === settingsWindow else {
            return
        }
        coordinator.cancelRecordingHotKey()
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow,
              closedWindow === settingsWindow else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.coordinator.onSettingsClosed()
        }
    }
}
