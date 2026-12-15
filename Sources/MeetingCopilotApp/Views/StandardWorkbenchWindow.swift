import AppKit
import SwiftUI
import MeetingCopilotCore

/// Dedicated native macOS Standard Window (`NSWindow`) for Normal Window Mode.
/// Provides real Red (Close/Hide without terminating), Yellow (Minimize to Dock),
/// and Green (Maximize / Fullscreen / Split-Screen Tiling) traffic light controls.
@MainActor
public final class StandardWorkbenchWindow: NSWindow, NSWindowDelegate {
    public var onDidHideByCloseButton: (@MainActor () -> Void)?
    public var onFullScreenStateChanged: (@MainActor (Bool) -> Void)?

    public var isInFullScreen: Bool {
        styleMask.contains(.fullScreen)
    }

    public var isExitingOrInFullScreen: Bool {
        isInFullScreen || isTransitioningFullScreen
    }

    private var isTransitioningLayout: Bool = false
    private var isTransitioningFullScreen: Bool = false
    private var pendingAfterExitFullScreen: (@MainActor () -> Void)?
    private var hasMountedWorkbenchContent: Bool = false
    private var lastAppliedSharingType: NSWindow.SharingType = .none
    private var preferredOpacity: Double = 1.0
    private var lastAnchoredVisibleFrame: NSRect?

    public init() {
        let initialFrame = WorkbenchFrameStore.resolveRestoredExpandedFrame(
            on: NSScreen.main ?? NSScreen.screens.first
        )
        super.init(
            contentRect: initialFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        self.delegate = self
        self.title = "Meeting Copilot"
        self.level = .normal
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
        self.minSize = FloatingHUDPanel.minExpandedSize
        self.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        self.collectionBehavior = [.fullScreenPrimary, .managed, .moveToActiveSpace]
        self.appearance = NSAppearance(named: .darkAqua)
        self.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1.0)
        self.sharingType = .none
        self.tabbingMode = .disallowed

        let placeholder = NSView(frame: NSRect(origin: .zero, size: contentRect(forFrameRect: initialFrame).size))
        placeholder.autoresizingMask = [.width, .height]
        self.contentView = placeholder
    }

    // MARK: - Single-Active Workbench Content Lifecycle

    public func attachWorkbenchContent<Content: View>(@ViewBuilder _ makeRootView: () -> Content) {
        guard !hasMountedWorkbenchContent else { return }
        let hostingView = NSHostingView(rootView: makeRootView())
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: contentRect(forFrameRect: self.frame).size)
        hostingView.autoresizingMask = [.width, .height]
        self.contentView = hostingView
        hasMountedWorkbenchContent = true
    }

    public func detachWorkbenchContent() {
        StealthHUDPopoverState.shared.isPresented = false
        guard hasMountedWorkbenchContent else { return }
        let placeholder = NSView(frame: NSRect(origin: .zero, size: contentRect(forFrameRect: self.frame).size))
        placeholder.autoresizingMask = [.width, .height]
        self.contentView = placeholder
        hasMountedWorkbenchContent = false
    }

    // MARK: - Presentation & Lifecycle

    public func present<Content: View>(
        on preferredScreen: NSScreen? = nil,
        restoreSharedFrame: Bool,
        activateAndFocus: Bool,
        @ViewBuilder makeRootView: () -> Content
    ) {
        pendingAfterExitFullScreen = nil
        attachWorkbenchContent(makeRootView)

        if restoreSharedFrame && !isInFullScreen && !isTransitioningFullScreen {
            let targetScreen = preferredScreen ?? self.screen ?? NSScreen.main ?? NSScreen.screens.first
            let targetFrame = WorkbenchFrameStore.resolveRestoredExpandedFrame(on: targetScreen)
            isTransitioningLayout = true
            self.setFrame(targetFrame, display: true)
            isTransitioningLayout = false
        }

        if self.isMiniaturized {
            self.deminiaturize(nil)
        }
        self.sharingType = lastAppliedSharingType
        self.alphaValue = CGFloat(preferredOpacity)

        if activateAndFocus {
            NSApp.activate(ignoringOtherApps: true)
            self.makeKeyAndOrderFront(nil)
        } else {
            self.orderFrontRegardless()
        }
    }

    public func bringToFrontAndFocus<Content: View>(@ViewBuilder makeRootView: () -> Content) {
        pendingAfterExitFullScreen = nil
        let wasHidden = !self.isVisible && !self.isMiniaturized
        attachWorkbenchContent(makeRootView)

        if wasHidden && !isInFullScreen && !isTransitioningFullScreen {
            let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
            let targetFrame = WorkbenchFrameStore.resolveRestoredExpandedFrame(on: targetScreen)
            isTransitioningLayout = true
            self.setFrame(targetFrame, display: true)
            isTransitioningLayout = false
        }

        if self.isMiniaturized {
            self.deminiaturize(nil)
        }
        self.sharingType = lastAppliedSharingType
        self.alphaValue = CGFloat(preferredOpacity)
        NSApp.activate(ignoringOtherApps: true)
        self.makeKeyAndOrderFront(nil)
    }

    public func exitFullScreenIfNeeded(then completion: @escaping @MainActor () -> Void) {
        guard isInFullScreen || isTransitioningFullScreen else {
            completion()
            return
        }
        pendingAfterExitFullScreen = completion
        if isInFullScreen && !isTransitioningFullScreen {
            isTransitioningFullScreen = true
            self.toggleFullScreen(nil)
        }
    }

    public func hideAndDetach() {
        StealthHUDPopoverState.shared.isPresented = false
        pendingAfterExitFullScreen = nil
        saveWorkbenchFrameIfNormal()
        self.orderOut(nil)
        detachWorkbenchContent()
    }

    public func toggleNativeZoomOrExitFullScreen() {
        if self.isMiniaturized {
            self.deminiaturize(nil)
        }
        if isInFullScreen {
            self.toggleFullScreen(nil)
        } else {
            self.zoom(nil)
        }
    }

    public func applyHideFromScreenSharing(_ hide: Bool) {
        let target: NSWindow.SharingType = hide ? .none : .readOnly
        lastAppliedSharingType = target
        self.sharingType = target
    }

    public func applyOpacity(_ opacity: Double) {
        let clamped = AppConfig.clampWorkbenchOpacity(opacity)
        preferredOpacity = clamped
        self.alphaValue = CGFloat(clamped)
    }

    public func centerAtTop(resetSize: Bool = false) {
        if isInFullScreen || isTransitioningFullScreen {
            exitFullScreenIfNeeded { [weak self] in
                self?.centerAtTop(resetSize: resetSize)
            }
            return
        }
        if self.isMiniaturized {
            self.deminiaturize(nil)
        }
        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let desiredSize = resetSize ? FloatingHUDPanel.defaultExpandedSize : self.frame.size
        let targetFrame = WorkbenchFrameStore.topCenterFrame(for: desiredSize, on: targetScreen)
        isTransitioningLayout = true
        self.setFrame(targetFrame, display: true, animate: true)
        isTransitioningLayout = false
        lastAnchoredVisibleFrame = targetScreen?.visibleFrame
        saveWorkbenchFrameIfNormal()
    }

    public func reanchorForScreenChange() {
        guard isVisible, !isMiniaturized, !isInFullScreen, !isTransitioningFullScreen else { return }
        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let targetVisible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let resolved = WorkbenchFramePolicy.resolveScreenChangeFrame(
            currentFrame: self.frame,
            previousScreenVisibleFrame: lastAnchoredVisibleFrame,
            targetVisibleFrame: targetVisible,
            minSize: FloatingHUDPanel.minExpandedSize
        )
        lastAnchoredVisibleFrame = targetVisible
        isTransitioningLayout = true
        self.setFrame(resolved, display: true)
        isTransitioningLayout = false
        saveWorkbenchFrameIfNormal()
    }

    public func saveWorkbenchFrameIfNormal() {
        guard isVisible,
              !isMiniaturized,
              !isZoomed,
              !isInFullScreen,
              !isTransitioningFullScreen,
              !isTransitioningLayout else {
            return
        }
        lastAnchoredVisibleFrame = (self.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        WorkbenchFrameStore.saveExpandedFrameIfValid(from: self)
    }

    // MARK: - NSWindowDelegate

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        StealthHUDPopoverState.shared.isPresented = false
        // Red Close button hides the window cleanly without terminating the app or interrupting recording/ASR/replay.
        if isInFullScreen || isTransitioningFullScreen {
            exitFullScreenIfNeeded { [weak self] in
                guard let self else { return }
                self.orderOut(nil)
                self.detachWorkbenchContent()
                self.onDidHideByCloseButton?()
            }
            return false
        }

        saveWorkbenchFrameIfNormal()
        self.orderOut(nil)
        self.detachWorkbenchContent()
        self.onDidHideByCloseButton?()
        return false
    }

    public func windowWillMiniaturize(_ notification: Notification) {
        StealthHUDPopoverState.shared.isPresented = false
        saveWorkbenchFrameIfNormal()
    }

    public func windowDidResize(_ notification: Notification) {
        saveWorkbenchFrameIfNormal()
    }

    public func windowDidMove(_ notification: Notification) {
        saveWorkbenchFrameIfNormal()
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        saveWorkbenchFrameIfNormal()
        isTransitioningFullScreen = true
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        isTransitioningFullScreen = false
        onFullScreenStateChanged?(true)
        if pendingAfterExitFullScreen != nil {
            isTransitioningFullScreen = true
            self.toggleFullScreen(nil)
        }
    }

    public func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        isTransitioningFullScreen = false
        if let pending = pendingAfterExitFullScreen {
            pendingAfterExitFullScreen = nil
            pending()
        }
    }

    public func windowWillExitFullScreen(_ notification: Notification) {
        isTransitioningFullScreen = true
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        isTransitioningFullScreen = false
        onFullScreenStateChanged?(false)
        if let pending = pendingAfterExitFullScreen {
            pendingAfterExitFullScreen = nil
            pending()
        }
    }

    public func windowDidFailToExitFullScreen(_ window: NSWindow) {
        isTransitioningFullScreen = false
        if let pending = pendingAfterExitFullScreen {
            pendingAfterExitFullScreen = nil
            pending()
        }
    }
}
