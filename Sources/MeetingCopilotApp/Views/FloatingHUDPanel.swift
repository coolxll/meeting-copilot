import AppKit
import SwiftUI
import MeetingCopilotCore

public struct NotchGeometry: Equatable, Sendable {
    public let hasHardwareNotch: Bool
    public let screenFrame: NSRect
    public let visibleFrame: NSRect
    public let notchWidth: CGFloat
    public let notchHeight: CGFloat
    public let notchCenterX: CGFloat
    public let topEdgeY: CGFloat

    public static let standbyEarWidth: CGFloat = 34
    public static let activeEarWidth: CGFloat = 112
    public static let activeTickerRightEarWidth: CGFloat = 196
    public static let nonNotchedActiveCenterGap: CGFloat = 24
    public static let nonNotchedStealthWidth: CGFloat = 76
    public static let nonNotchedStealthHeight: CGFloat = 24
    public static let nonNotchedHiddenWidth: CGFloat = 120
    public static let nonNotchedHiddenHeight: CGFloat = 14
    public static let topConcaveCornerRadius: CGFloat = 8
    public static let bottomCornerRadius: CGFloat = 12

    public init(
        hasHardwareNotch: Bool,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        notchWidth: CGFloat,
        notchHeight: CGFloat,
        notchCenterX: CGFloat,
        topEdgeY: CGFloat
    ) {
        self.hasHardwareNotch = hasHardwareNotch
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame
        self.notchWidth = notchWidth
        self.notchHeight = notchHeight
        self.notchCenterX = notchCenterX
        self.topEdgeY = topEdgeY
    }

    @MainActor
    public static func detect(for screen: NSScreen?) -> NotchGeometry {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            let fallbackFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
            let fallbackVisible = NSRect(x: 0, y: 0, width: 1440, height: 875)
            return NotchGeometry(
                hasHardwareNotch: false,
                screenFrame: fallbackFrame,
                visibleFrame: fallbackVisible,
                notchWidth: 180,
                notchHeight: 25,
                notchCenterX: fallbackFrame.midX,
                topEdgeY: fallbackFrame.maxY
            )
        }

        let frame = screen.frame
        let visible = screen.visibleFrame
        let topInset = screen.safeAreaInsets.top

        if topInset > 0 {
            let leftArea = screen.auxiliaryTopLeftArea
            let rightArea = screen.auxiliaryTopRightArea
            let notchWidth: CGFloat
            let notchHeight: CGFloat
            let notchCenterX: CGFloat

            if let leftArea, let rightArea, leftArea.width > 0, rightArea.width > 0 {
                notchWidth = max(160, frame.width - leftArea.width - rightArea.width)
                notchHeight = max(topInset, leftArea.height, rightArea.height, 32)
                notchCenterX = (leftArea.maxX + rightArea.minX) / 2.0
            } else {
                notchWidth = 186
                notchHeight = max(topInset, 32)
                notchCenterX = frame.midX
            }

            return NotchGeometry(
                hasHardwareNotch: true,
                screenFrame: frame,
                visibleFrame: visible,
                notchWidth: notchWidth,
                notchHeight: notchHeight,
                notchCenterX: notchCenterX,
                topEdgeY: frame.maxY
            )
        } else {
            let menuBarHeight = max(24, frame.maxY - visible.maxY)
            return NotchGeometry(
                hasHardwareNotch: false,
                screenFrame: frame,
                visibleFrame: visible,
                notchWidth: 180,
                notchHeight: menuBarHeight,
                notchCenterX: frame.midX,
                topEdgeY: frame.maxY
            )
        }
    }

    public func collapsedSize(
        activeEars: Bool,
        stealthIdle: Bool = false,
        tickerExpanded: Bool = false
    ) -> NSSize {
        if activeEars {
            let leftWidth = Self.activeEarWidth
            let rightWidth = tickerExpanded ? Self.activeTickerRightEarWidth : Self.activeEarWidth
            let centerGap = hasHardwareNotch ? notchWidth : Self.nonNotchedActiveCenterGap
            let rawWidth = leftWidth + centerGap + rightWidth
            return NSSize(width: min(rawWidth, screenFrame.width), height: notchHeight)
        }
        if stealthIdle {
            if hasHardwareNotch {
                return NSSize(width: notchWidth, height: notchHeight)
            }
            return NSSize(width: Self.nonNotchedHiddenWidth, height: Self.nonNotchedHiddenHeight)
        }
        if hasHardwareNotch {
            let standbyWidth = Self.standbyEarWidth + notchWidth + Self.standbyEarWidth
            return NSSize(width: min(standbyWidth, screenFrame.width), height: notchHeight)
        }
        return NSSize(
            width: Self.nonNotchedStealthWidth,
            height: min(notchHeight, Self.nonNotchedStealthHeight)
        )
    }

    public func collapsedFrame(
        activeEars: Bool,
        stealthIdle: Bool = false,
        tickerExpanded: Bool = false,
        nonNotchedHorizontalOffset: CGFloat = 0
    ) -> NSRect {
        let size = collapsedSize(
            activeEars: activeEars,
            stealthIdle: stealthIdle,
            tickerExpanded: tickerExpanded
        )
        let rawOriginX: CGFloat
        if activeEars && hasHardwareNotch {
            // Keep the center camera spacer strictly aligned with the physical MacBook notch
            // even when the right ear temporarily widens for a tactical ticker or collapsed toast.
            rawOriginX = notchCenterX - (notchWidth / 2.0) - Self.activeEarWidth
        } else if activeEars && !hasHardwareNotch {
            rawOriginX = (notchCenterX - size.width / 2.0) + nonNotchedHorizontalOffset
        } else {
            rawOriginX = notchCenterX - size.width / 2.0
        }
        let minX = hasHardwareNotch ? screenFrame.minX : (screenFrame.minX + 8)
        let maxX = hasHardwareNotch
            ? (screenFrame.maxX - size.width)
            : max(minX, screenFrame.maxX - size.width - 8)
        let originX = min(max(rawOriginX, minX), maxX)
        let originY = topEdgeY - size.height
        return NSRect(x: originX, y: originY, width: size.width, height: size.height)
    }
}

@MainActor
public enum WorkbenchFrameStore {
    public static let workbenchFrameAutosaveName: NSWindow.FrameAutosaveName = "MeetingCopilotWorkbenchFrame"
    private static let workbenchFrameDefaultsKey = "MeetingCopilotWorkbenchFrame"
    private static let workbenchScreenVisibleFrameDefaultsKey = "MeetingCopilotWorkbenchScreenVisibleFrame"
    private static var cachedExpandedFrame: NSRect?
    private static var cachedSavedScreenVisibleFrame: NSRect?

    public static func saveExpandedFrameIfValid(from window: NSWindow) {
        let current = window.frame
        guard current.width >= FloatingHUDPanel.minExpandedSize.width - 1,
              current.height >= FloatingHUDPanel.minExpandedSize.height - 1 else {
            return
        }
        let screenVisible = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        cachedExpandedFrame = current
        cachedSavedScreenVisibleFrame = screenVisible
        // Save both under standard AppKit autosave slot and explicit descriptor key;
        // never attach persistent `frameAutosaveName` so collapsing to 368×40 cannot overwrite it.
        window.saveFrame(usingName: workbenchFrameAutosaveName)
        UserDefaults.standard.set(window.frameDescriptor, forKey: workbenchFrameDefaultsKey)
        if let screenVisible {
            UserDefaults.standard.set(formatRectDescriptor(screenVisible), forKey: workbenchScreenVisibleFrameDefaultsKey)
        }
    }

    public static func resolvePreferredExpandedSize(on screen: NSScreen?) -> NSSize {
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let cached = cachedExpandedFrame,
           cached.width >= FloatingHUDPanel.minExpandedSize.width - 1,
           cached.height >= FloatingHUDPanel.minExpandedSize.height - 1 {
            return WorkbenchFramePolicy.clampedSize(
                cached.size,
                in: visible,
                minSize: FloatingHUDPanel.minExpandedSize
            )
        }
        let defaults = UserDefaults.standard
        if let desc = defaults.string(forKey: workbenchFrameDefaultsKey),
           let parsed = parseFrameDescriptor(desc) {
            return WorkbenchFramePolicy.clampedSize(
                parsed.size,
                in: visible,
                minSize: FloatingHUDPanel.minExpandedSize
            )
        }
        return WorkbenchFramePolicy.clampedSize(
            FloatingHUDPanel.defaultExpandedSize,
            in: visible,
            minSize: FloatingHUDPanel.minExpandedSize
        )
    }

    public static func resolveRestoredExpandedFrame(on screen: NSScreen?) -> NSRect {
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let targetVisible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let savedFrame = loadSavedExpandedFrame()
        let savedScreenVisible = loadSavedScreenVisibleFrame()

        return WorkbenchFramePolicy.resolveRestoredFrame(
            savedFrame: savedFrame,
            savedScreenVisibleFrame: savedScreenVisible,
            targetVisibleFrame: targetVisible,
            defaultSize: FloatingHUDPanel.defaultExpandedSize,
            minSize: FloatingHUDPanel.minExpandedSize
        )
    }

    private static func loadSavedExpandedFrame() -> NSRect? {
        if let cached = cachedExpandedFrame,
           cached.width >= FloatingHUDPanel.minExpandedSize.width - 1,
           cached.height >= FloatingHUDPanel.minExpandedSize.height - 1 {
            return cached
        }
        let defaults = UserDefaults.standard
        if let desc = defaults.string(forKey: workbenchFrameDefaultsKey),
           let parsed = parseFrameDescriptor(desc) {
            cachedExpandedFrame = parsed
            return parsed
        }
        if let appKitDesc = defaults.string(forKey: "NSWindow Frame \(workbenchFrameAutosaveName)"),
           let parsed = parseFrameDescriptor(appKitDesc) {
            cachedExpandedFrame = parsed
            return parsed
        }
        return nil
    }

    private static func loadSavedScreenVisibleFrame() -> NSRect? {
        if let cached = cachedSavedScreenVisibleFrame {
            return cached
        }
        if let desc = UserDefaults.standard.string(forKey: workbenchScreenVisibleFrameDefaultsKey),
           let parsed = parseAnyRectDescriptor(desc) {
            cachedSavedScreenVisibleFrame = parsed
            return parsed
        }
        return nil
    }

    private static func formatRectDescriptor(_ rect: NSRect) -> String {
        "\(rect.origin.x) \(rect.origin.y) \(rect.size.width) \(rect.size.height)"
    }

    private static func parseAnyRectDescriptor(_ descriptor: String) -> NSRect? {
        let parts = descriptor
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { Double($0) }
        guard parts.count >= 4, parts[2] > 0, parts[3] > 0 else { return nil }
        return NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    public static func parseFrameDescriptor(_ descriptor: String) -> NSRect? {
        guard let rect = parseAnyRectDescriptor(descriptor) else { return nil }
        guard rect.width >= FloatingHUDPanel.minExpandedSize.width - 1,
              rect.height >= FloatingHUDPanel.minExpandedSize.height - 1 else {
            return nil
        }
        return rect
    }

    public static func clampedExpandedFrame(_ candidate: NSRect, on screen: NSScreen?) -> NSRect {
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return WorkbenchFramePolicy.clampedFrame(
            candidate,
            in: visible,
            minSize: FloatingHUDPanel.minExpandedSize
        )
    }

    public static func topCenterFrame(for size: NSSize, on screen: NSScreen?) -> NSRect {
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return WorkbenchFramePolicy.topCenterFrame(
            for: size,
            in: visible,
            minSize: FloatingHUDPanel.minExpandedSize
        )
    }
}

/// Native AppKit drag capture surface for SwiftUI top bars & explicit drag handles.
/// Uses `window.performDrag(with:)` and `acceptsFirstMouse = true` so dragging a non-activating
/// floating HUD works on the first press without being swallowed by SwiftUI tap gestures.
@MainActor
public final class WindowDragCaptureNSView: NSView {
    public var isDragEnabled: Bool = true
    public var showsGrabCursor: Bool = false
    public var onDoubleClick: (@MainActor () -> Void)?

    public override var mouseDownCanMoveWindow: Bool {
        isDragEnabled
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        if showsGrabCursor && isDragEnabled {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2, let onDoubleClick {
            onDoubleClick()
            return
        }
        if isDragEnabled, let window {
            if let panel = window as? FloatingHUDPanel {
                panel.beginUserWindowDrag(with: event)
            } else {
                window.performDrag(with: event)
            }
            return
        }
        super.mouseDown(with: event)
    }
}

@MainActor
public struct WindowDragAreaView: NSViewRepresentable {
    public var isDragEnabled: Bool
    public var showsGrabCursor: Bool
    public var onDoubleClick: (@MainActor () -> Void)?

    public init(
        isDragEnabled: Bool = true,
        showsGrabCursor: Bool = false,
        onDoubleClick: (@MainActor () -> Void)? = nil
    ) {
        self.isDragEnabled = isDragEnabled
        self.showsGrabCursor = showsGrabCursor
        self.onDoubleClick = onDoubleClick
    }

    public func makeNSView(context: Context) -> WindowDragCaptureNSView {
        let view = WindowDragCaptureNSView()
        view.isDragEnabled = isDragEnabled
        view.showsGrabCursor = showsGrabCursor
        view.onDoubleClick = onDoubleClick
        return view
    }

    public func updateNSView(_ nsView: WindowDragCaptureNSView, context: Context) {
        let cursorChanged = (nsView.showsGrabCursor != showsGrabCursor) || (nsView.isDragEnabled != isDragEnabled)
        nsView.isDragEnabled = isDragEnabled
        nsView.showsGrabCursor = showsGrabCursor
        nsView.onDoubleClick = onDoubleClick
        if cursorChanged {
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }
}

@MainActor
public final class FloatingHUDPanel: NSPanel, NSWindowDelegate {
    public static let collapsedSize = NSSize(width: 368, height: 40)
    public static let defaultExpandedSize = NSSize(width: 900, height: 580)
    public static let minExpandedSize = NSSize(width: 640, height: 420)
    public static let expandedSize = defaultExpandedSize
    public static let collapsedNotchWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)

    public static let workbenchFrameAutosaveName: NSWindow.FrameAutosaveName = WorkbenchFrameStore.workbenchFrameAutosaveName

    public var allowsKeyInput: Bool = false
    public private(set) var isExpandedMode: Bool = false
    public private(set) var isMaximizedMode: Bool = false
    public private(set) var isPinnedOnTop: Bool = true
    public private(set) var isActiveNotchEarsMode: Bool = false
    public private(set) var currentNotchGeometry: NotchGeometry
    public var onNotchGeometryChanged: (@MainActor (NotchGeometry) -> Void)?
    public var onRequestCollapseFromKeyEquivalent: (@MainActor () -> Void)?
    public var onTogglePinnedOnTopKeyEquivalent: (@MainActor () -> Void)?
    public var onToggleMaximizeKeyEquivalent: (@MainActor () -> Void)?
    public var onOpenTranscriptSearchKeyEquivalent: (@MainActor () -> Void)?
    public var isCardFocusModeActive: (@MainActor () -> Bool)?
    public var onFocusModeStepNewerKeyEquivalent: (@MainActor () -> Void)?
    public var onFocusModeStepOlderKeyEquivalent: (@MainActor () -> Void)?

    private static let expandedTopBarDragZoneHeight: CGFloat = 42
    private var isStealthIdleMode: Bool = false
    private var isTickerExpandedMode: Bool = false
    private var nonNotchedActiveHorizontalOffset: CGFloat = 0
    private var pillDragStartScreenPoint: NSPoint?
    private var pillDragStartOriginX: CGFloat = 0
    private var isPillHorizontalDragging: Bool = false
    private var isTransitioningLayout: Bool = false
    private var layoutTransitionGeneration: Int = 0
    private var needsFrameRefreshOnShow: Bool = false
    private var preferredExpandedOpacity: Double = 1.0
    private var clickThroughEnabled: Bool = false
    private var lastAnchoredVisibleFrame: NSRect?
    private var isUserDraggingWindow: Bool = false
    private var pendingCrossScreenOriginVisibleFrame: NSRect?

    public override var canBecomeKey: Bool {
        !ignoresMouseEvents && (allowsKeyInput || isExpandedMode)
    }

    public override var canBecomeMain: Bool {
        isExpandedMode && !isPinnedOnTop
    }

    public override func performClose(_ sender: Any?) {
        if isExpandedMode {
            onRequestCollapseFromKeyEquivalent?()
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isExpandedMode, event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased()
            if flags == [.command], key == "w" {
                onRequestCollapseFromKeyEquivalent?()
                return true
            }
            if flags == [.command, .shift], key == "p" {
                onTogglePinnedOnTopKeyEquivalent?()
                return true
            }
            if flags == [.command], key == "f" {
                onOpenTranscriptSearchKeyEquivalent?()
                return true
            }
            if flags == [.command, .shift], key == "f" {
                onToggleMaximizeKeyEquivalent?()
                return true
            }
            if flags == [.command], key == "[", isCardFocusModeActive?() == true {
                onFocusModeStepNewerKeyEquivalent?()
                return true
            }
            if flags == [.command], key == "]", isCardFocusModeActive?() == true {
                onFocusModeStepOlderKeyEquivalent?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func sendEvent(_ event: NSEvent) {
        // Scope expanded Floating HUD window dragging strictly to the top control bar (~42pt)
        // so dragging inside transcript text or the split-pane divider is never hijacked.
        if event.type == .leftMouseDown {
            if isExpandedMode && isPinnedOnTop && !isMaximizedMode && !clickThroughEnabled {
                let inTopBar = event.locationInWindow.y >= (self.frame.height - Self.expandedTopBarDragZoneHeight)
                self.isMovableByWindowBackground = inTopBar
            } else {
                self.isMovableByWindowBackground = false
            }
        } else if event.type == .leftMouseUp,
                  !isUserDraggingWindow,
                  let previousVisible = pendingCrossScreenOriginVisibleFrame {
            pendingCrossScreenOriginVisibleFrame = nil
            recenterForCrossScreenIfNeeded(
                previousVisibleFrame: previousVisible,
                targetScreen: self.screen ?? NSScreen.main ?? NSScreen.screens.first,
                animated: true
            )
        }

        // Allow horizontal dragging of the active collapsed pill on non-notched displays
        // so users can slide it out of the way of centered browser/meeting tabs.
        if !isExpandedMode && isActiveNotchEarsMode && !currentNotchGeometry.hasHardwareNotch {
            switch event.type {
            case .leftMouseDown:
                pillDragStartScreenPoint = NSEvent.mouseLocation
                pillDragStartOriginX = self.frame.origin.x
                isPillHorizontalDragging = false
            case .leftMouseDragged:
                if let start = pillDragStartScreenPoint {
                    let dx = NSEvent.mouseLocation.x - start.x
                    if !isPillHorizontalDragging && abs(dx) >= 6 {
                        isPillHorizontalDragging = true
                    }
                    if isPillHorizontalDragging {
                        let minX = currentNotchGeometry.screenFrame.minX + 8
                        let maxX = max(minX, currentNotchGeometry.screenFrame.maxX - self.frame.width - 8)
                        let clampedX = min(max(pillDragStartOriginX + dx, minX), maxX)
                        let originY = currentNotchGeometry.topEdgeY - self.frame.height
                        self.setFrameOrigin(NSPoint(x: clampedX, y: originY))
                        nonNotchedActiveHorizontalOffset = clampedX - (currentNotchGeometry.notchCenterX - self.frame.width / 2.0)
                        return
                    }
                }
            case .leftMouseUp:
                if isPillHorizontalDragging {
                    pillDragStartScreenPoint = nil
                    isPillHorizontalDragging = false
                    if let syntheticUp = NSEvent.mouseEvent(
                        with: .leftMouseUp,
                        location: NSPoint(x: -10_000, y: -10_000),
                        modifierFlags: event.modifierFlags,
                        timestamp: event.timestamp,
                        windowNumber: self.windowNumber,
                        context: nil,
                        eventNumber: event.eventNumber,
                        clickCount: 0,
                        pressure: 0
                    ) {
                        super.sendEvent(syntheticUp)
                    }
                    return
                }
                pillDragStartScreenPoint = nil
            default:
                break
            }
        } else if pillDragStartScreenPoint != nil || isPillHorizontalDragging {
            pillDragStartScreenPoint = nil
            isPillHorizontalDragging = false
        }

        super.sendEvent(event)
    }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if !isExpandedMode {
            // Allow the collapsed hardware notch panel to sit flush with `screen.frame.maxY`
            // without AppKit pushing it down below the menu bar.
            return frameRect
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    public init(rootView: some View) {
        let geometry = NotchGeometry.detect(for: NSScreen.main ?? NSScreen.screens.first)
        let initialFrame = geometry.collapsedFrame(activeEars: false)
        self.currentNotchGeometry = geometry
        self.lastAnchoredVisibleFrame = geometry.visibleFrame
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.delegate = self
        self.level = Self.collapsedNotchWindowLevel
        self.isFloatingPanel = true
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isMovableByWindowBackground = false
        self.ignoresMouseEvents = false
        self.minSize = initialFrame.size
        self.maxSize = initialFrame.size
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        // Fail-closed on screen-share visibility until config.json explicitly loads.
        self.sharingType = .none

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: initialFrame.size)
        hostingView.autoresizingMask = [.width, .height]
        self.contentView = hostingView
        self.setFrame(initialFrame, display: false)
    }

    // MARK: - NSWindowDelegate (Persist Expanded Workbench Frame Only)

    public func beginUserWindowDrag(with event: NSEvent) {
        guard isExpandedMode, !isMaximizedMode, !clickThroughEnabled else { return }
        let originVisible = lastAnchoredVisibleFrame
            ?? (self.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        isUserDraggingWindow = true
        pendingCrossScreenOriginVisibleFrame = nil
        self.performDrag(with: event)
        isUserDraggingWindow = false

        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let previousVisible = pendingCrossScreenOriginVisibleFrame ?? originVisible
        pendingCrossScreenOriginVisibleFrame = nil
        if let previousVisible,
           let targetVisible = targetScreen?.visibleFrame,
           WorkbenchFramePolicy.screensDifferMaterially(previousVisible, targetVisible) {
            recenterForCrossScreenIfNeeded(
                previousVisibleFrame: previousVisible,
                targetScreen: targetScreen,
                animated: true
            )
        } else if isVisible && isExpandedMode && !isMaximizedMode && !isTransitioningLayout {
            persistExpandedWorkbenchFrameIfValid()
        }
    }

    public func windowDidResize(_ notification: Notification) {
        guard isVisible, isExpandedMode, !isMaximizedMode, !isTransitioningLayout, !isUserDraggingWindow else { return }
        persistExpandedWorkbenchFrameIfValid()
    }

    public func windowDidMove(_ notification: Notification) {
        guard isVisible, isExpandedMode, !isMaximizedMode, !isTransitioningLayout else { return }
        // Do not overwrite `lastAnchoredVisibleFrame` mid-drag while the mouse button is still pressed.
        if isUserDraggingWindow || (NSEvent.pressedMouseButtons & 1) != 0 {
            return
        }
        if let previousVisible = pendingCrossScreenOriginVisibleFrame {
            pendingCrossScreenOriginVisibleFrame = nil
            recenterForCrossScreenIfNeeded(
                previousVisibleFrame: previousVisible,
                targetScreen: self.screen ?? NSScreen.main ?? NSScreen.screens.first,
                animated: true
            )
            return
        }
        persistExpandedWorkbenchFrameIfValid()
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        guard isVisible, isExpandedMode, !isMaximizedMode, !isTransitioningLayout else { return }
        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let previousVisible = pendingCrossScreenOriginVisibleFrame ?? lastAnchoredVisibleFrame

        if isUserDraggingWindow || (NSEvent.pressedMouseButtons & 1) != 0 {
            // Preserve the origin screen geometry until the user finishes dragging and releases the mouse.
            if pendingCrossScreenOriginVisibleFrame == nil {
                pendingCrossScreenOriginVisibleFrame = previousVisible
            }
            return
        }

        recenterForCrossScreenIfNeeded(
            previousVisibleFrame: previousVisible,
            targetScreen: targetScreen,
            animated: true
        )
    }

    private func recenterForCrossScreenIfNeeded(
        previousVisibleFrame: NSRect?,
        targetScreen: NSScreen?,
        animated: Bool
    ) {
        guard isVisible, isExpandedMode, !isMaximizedMode else { return }
        let geometry = NotchGeometry.detect(for: targetScreen)
        updateNotchGeometry(geometry)
        lastAnchoredVisibleFrame = geometry.visibleFrame

        let resolved = WorkbenchFramePolicy.resolveScreenChangeFrame(
            currentFrame: self.frame,
            previousScreenVisibleFrame: previousVisibleFrame,
            targetVisibleFrame: geometry.visibleFrame,
            minSize: Self.minExpandedSize
        )

        let needsReposition = abs(resolved.origin.x - self.frame.origin.x) > 1.0
            || abs(resolved.origin.y - self.frame.origin.y) > 1.0
            || abs(resolved.size.width - self.frame.size.width) > 1.0
            || abs(resolved.size.height - self.frame.size.height) > 1.0

        guard needsReposition else {
            persistExpandedWorkbenchFrameIfValid()
            return
        }

        layoutTransitionGeneration &+= 1
        let generation = layoutTransitionGeneration
        isTransitioningLayout = true

        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.animator().setFrame(resolved, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.layoutTransitionGeneration == generation else { return }
                    self.isTransitioningLayout = false
                    if self.isVisible && self.isExpandedMode && !self.isMaximizedMode {
                        self.persistExpandedWorkbenchFrameIfValid()
                    }
                }
            })
        } else {
            self.setFrame(resolved, display: true)
            self.isTransitioningLayout = false
            persistExpandedWorkbenchFrameIfValid()
        }
    }

    // MARK: - Layout Transitions

    public func hideForStandardWindow() {
        layoutTransitionGeneration &+= 1
        isTransitioningLayout = false
        pillDragStartScreenPoint = nil
        isPillHorizontalDragging = false
        needsFrameRefreshOnShow = true
        self.orderOut(nil)
    }

    public func updateLayout(
        expanded: Bool,
        maximized: Bool = false,
        pinnedOnTop: Bool = true,
        allowsKeyInput: Bool,
        activeNotchEars: Bool = false,
        stealthIdle: Bool = false,
        tickerExpanded: Bool = false,
        animated: Bool = true,
        preferredScreen: NSScreen? = nil
    ) {
        self.allowsKeyInput = allowsKeyInput
        pillDragStartScreenPoint = nil
        isPillHorizontalDragging = false
        let targetScreen = preferredScreen ?? self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let resolvedNotchGeometry = NotchGeometry.detect(for: targetScreen)
        let notchGeometryChanged = (resolvedNotchGeometry != currentNotchGeometry)
        updateNotchGeometry(resolvedNotchGeometry)

        let targetMaximized = expanded && maximized
        let targetEffectivePinned = !expanded || pinnedOnTop
        let targetActiveNotchEars = !expanded && activeNotchEars
        let targetStealthIdle = stealthIdle
        let targetTickerExpanded = targetActiveNotchEars && tickerExpanded

        let wasHidden = !self.isVisible || needsFrameRefreshOnShow
        needsFrameRefreshOnShow = false

        let wasExpanded = isExpandedMode
        let wasMaximized = isMaximizedMode
        let wasActiveNotchEars = isActiveNotchEarsMode
        let wasStealthIdle = isStealthIdleMode
        let wasTickerExpanded = isTickerExpandedMode
        let wasEffectivePinned = !wasExpanded || isPinnedOnTop

        let geometryChanged = (wasExpanded != expanded)
            || (wasMaximized != targetMaximized)
            || (!expanded && (wasActiveNotchEars != targetActiveNotchEars
                || (targetActiveNotchEars && wasTickerExpanded != targetTickerExpanded)
                || (!targetActiveNotchEars && wasStealthIdle != targetStealthIdle)
                || notchGeometryChanged))
            || wasHidden
        let pinModeChanged = (wasEffectivePinned != targetEffectivePinned) || (isPinnedOnTop != pinnedOnTop) || wasHidden

        if !wasHidden && wasExpanded && !wasMaximized && (targetMaximized || !expanded) {
            // Save normal expanded Workbench dimensions BEFORE collapsing to Notch or entering Immersive Maximized mode.
            persistExpandedWorkbenchFrameIfValid()
        }

        isExpandedMode = expanded
        isMaximizedMode = targetMaximized
        isPinnedOnTop = pinnedOnTop
        isActiveNotchEarsMode = targetActiveNotchEars
        isStealthIdleMode = targetStealthIdle
        isTickerExpandedMode = targetTickerExpanded

        if geometryChanged || pinModeChanged {
            if !expanded {
                // Collapsed Hardware Notch Island (Stealth Retracted or Active Left+Right Ears)
                // IMPORTANT: set styleMask & isFloatingPanel BEFORE level, because AppKit's
                // NSPanel.isFloatingPanel setter resets `level` back to `.floating` (3), which
                // would drop the hardware notch island behind the macOS menu bar (layer 24).
                self.styleMask = [.borderless, .nonactivatingPanel]
                self.isFloatingPanel = true
                self.level = Self.collapsedNotchWindowLevel
                self.collectionBehavior = [
                    .canJoinAllSpaces,
                    .fullScreenAuxiliary,
                    .stationary,
                    .ignoresCycle
                ]
                self.isMovableByWindowBackground = false
                self.ignoresMouseEvents = false
                self.hasShadow = false
                if NSApp.activationPolicy() != .accessory {
                    NSApp.setActivationPolicy(.accessory)
                }
            } else if targetEffectivePinned {
                // Expanded Floating HUD (both normal and immersive maximized stay floating on
                // full-screen Spaces without switching NSApp to .regular).
                self.styleMask = [.borderless, .nonactivatingPanel, .resizable]
                self.isFloatingPanel = true
                self.level = .floating
                self.collectionBehavior = [
                    .canJoinAllSpaces,
                    .fullScreenAuxiliary,
                    .stationary,
                    .ignoresCycle
                ]
                self.isMovableByWindowBackground = false
                self.ignoresMouseEvents = targetMaximized ? false : clickThroughEnabled
                self.hasShadow = true
                if NSApp.activationPolicy() != .accessory {
                    NSApp.setActivationPolicy(.accessory)
                }
            } else {
                // Fallback non-pinned panel mode
                self.styleMask = [.borderless, .resizable]
                self.isFloatingPanel = false
                self.level = .normal
                self.collectionBehavior = [.moveToActiveSpace, .managed]
                self.isMovableByWindowBackground = false
                self.ignoresMouseEvents = false
                self.hasShadow = true
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
            }

            self.isOpaque = false
            self.backgroundColor = .clear
        }

        let effectiveClickThrough = (isExpandedMode && isPinnedOnTop && !isMaximizedMode) ? clickThroughEnabled : false
        self.ignoresMouseEvents = effectiveClickThrough
        self.alphaValue = isExpandedMode ? CGFloat(preferredExpandedOpacity) : 1.0

        if geometryChanged {
            layoutTransitionGeneration &+= 1
            let generation = layoutTransitionGeneration
            isTransitioningLayout = true

            let targetFrame: NSRect
            if expanded && targetMaximized {
                targetFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            } else if expanded {
                targetFrame = WorkbenchFrameStore.resolveRestoredExpandedFrame(on: targetScreen)
            } else {
                targetFrame = resolvedNotchGeometry.collapsedFrame(
                    activeEars: targetActiveNotchEars,
                    stealthIdle: targetStealthIdle,
                    tickerExpanded: targetTickerExpanded,
                    nonNotchedHorizontalOffset: nonNotchedActiveHorizontalOffset
                )
            }

            let finalMinSize = expanded ? Self.minExpandedSize : targetFrame.size
            let finalMaxSize = expanded
                ? NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                : targetFrame.size

            // Relax size constraints before animating or snapping so AppKit never clamps intermediate frames.
            self.minSize = NSSize(width: 1, height: 1)
            self.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )

            if animated && !wasHidden {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.20
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.animator().setFrame(targetFrame, display: true)
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.layoutTransitionGeneration == generation else { return }
                        self.minSize = finalMinSize
                        self.maxSize = finalMaxSize
                        self.isTransitioningLayout = false
                        if !self.isExpandedMode {
                            self.level = Self.collapsedNotchWindowLevel
                            self.alphaValue = 1.0
                            self.ignoresMouseEvents = false
                        } else if self.isVisible && !self.isMaximizedMode {
                            self.persistExpandedWorkbenchFrameIfValid()
                        }
                    }
                })
            } else {
                self.setFrame(targetFrame, display: true)
                self.minSize = finalMinSize
                self.maxSize = finalMaxSize
                self.isTransitioningLayout = false
                if expanded && !targetMaximized {
                    persistExpandedWorkbenchFrameIfValid()
                }
            }
        }

        if effectiveClickThrough {
            if self.isKeyWindow {
                self.resignKey()
            }
            self.orderFrontRegardless()
        } else if allowsKeyInput {
            NSApp.activate(ignoringOtherApps: true)
            self.makeKeyAndOrderFront(nil)
        } else if !targetEffectivePinned {
            if geometryChanged || pinModeChanged {
                NSApp.activate(ignoringOtherApps: true)
                self.makeKeyAndOrderFront(nil)
            }
        } else {
            if !expanded {
                if self.isKeyWindow {
                    self.resignKey()
                }
                self.level = Self.collapsedNotchWindowLevel
            }
            self.orderFrontRegardless()
        }
    }

    public func applyOpacity(_ opacity: Double) {
        preferredExpandedOpacity = AppConfig.clampWorkbenchOpacity(opacity)
        self.alphaValue = isExpandedMode ? CGFloat(preferredExpandedOpacity) : 1.0
    }

    public func applyClickThrough(_ enabled: Bool) {
        clickThroughEnabled = enabled
        let effective = (isExpandedMode && isPinnedOnTop && !isMaximizedMode) ? enabled : false
        self.ignoresMouseEvents = effective
        if effective && self.isKeyWindow {
            self.resignKey()
        }
    }

    public func bringNormalWindowToFront() {
        guard isVisible && isExpandedMode else { return }
        NSApp.activate(ignoringOtherApps: true)
        self.makeKeyAndOrderFront(nil)
    }

    public func applyHideFromScreenSharing(_ hide: Bool) {
        self.sharingType = hide ? .none : .readOnly
    }

    public func snapToNotchTopCenter(
        expanded: Bool = false,
        activeNotchEars: Bool? = nil,
        stealthIdle: Bool? = nil,
        tickerExpanded: Bool? = nil
    ) {
        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let geometry = NotchGeometry.detect(for: targetScreen)
        updateNotchGeometry(geometry)

        let frame: NSRect
        if expanded {
            frame = WorkbenchFrameStore.topCenterFrame(for: Self.defaultExpandedSize, on: targetScreen)
            self.alphaValue = CGFloat(preferredExpandedOpacity)
        } else {
            let showEars = activeNotchEars ?? isActiveNotchEarsMode
            let useStealthIdle = stealthIdle ?? isStealthIdleMode
            let useTickerExpanded = showEars && (tickerExpanded ?? isTickerExpandedMode)
            isActiveNotchEarsMode = showEars
            isStealthIdleMode = useStealthIdle
            isTickerExpandedMode = useTickerExpanded
            self.level = Self.collapsedNotchWindowLevel
            self.hasShadow = false
            self.isMovableByWindowBackground = false
            self.ignoresMouseEvents = false
            self.alphaValue = 1.0
            frame = geometry.collapsedFrame(
                activeEars: showEars,
                stealthIdle: useStealthIdle,
                tickerExpanded: useTickerExpanded,
                nonNotchedHorizontalOffset: nonNotchedActiveHorizontalOffset
            )
        }

        self.minSize = NSSize(width: 1, height: 1)
        self.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        self.setFrame(frame, display: true)
        if !expanded {
            self.minSize = frame.size
            self.maxSize = frame.size
        }
    }

    /// Smoothly centers the expanded Floating HUD at the top-center of the active screen.
    /// Optionally resets dimensions back to `defaultExpandedSize` and persists the new frame.
    public func centerExpandedAtTop(resetSize: Bool = false, animated: Bool = true) {
        guard isVisible, isExpandedMode else { return }
        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let targetVisible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let desiredSize: NSSize
        if resetSize {
            desiredSize = Self.defaultExpandedSize
        } else if isMaximizedMode {
            desiredSize = WorkbenchFrameStore.resolvePreferredExpandedSize(on: targetScreen)
        } else {
            desiredSize = self.frame.size
        }

        let targetFrame = WorkbenchFrameStore.topCenterFrame(for: desiredSize, on: targetScreen)
        isMaximizedMode = false
        layoutTransitionGeneration &+= 1
        let generation = layoutTransitionGeneration
        isTransitioningLayout = true
        lastAnchoredVisibleFrame = targetVisible

        self.minSize = NSSize(width: 1, height: 1)
        self.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.animator().setFrame(targetFrame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.layoutTransitionGeneration == generation else { return }
                    self.minSize = Self.minExpandedSize
                    self.maxSize = NSSize(
                        width: CGFloat.greatestFiniteMagnitude,
                        height: CGFloat.greatestFiniteMagnitude
                    )
                    self.isTransitioningLayout = false
                    if self.isVisible && self.isExpandedMode && !self.isMaximizedMode {
                        self.persistExpandedWorkbenchFrameIfValid()
                    }
                }
            })
        } else {
            self.setFrame(targetFrame, display: true)
            self.minSize = Self.minExpandedSize
            self.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            self.isTransitioningLayout = false
            persistExpandedWorkbenchFrameIfValid()
        }
    }

    public func reanchorForScreenChange() {
        guard isVisible else { return }
        let targetScreen = self.screen ?? NSScreen.main ?? NSScreen.screens.first
        let geometry = NotchGeometry.detect(for: targetScreen)
        let previousVisible = lastAnchoredVisibleFrame ?? currentNotchGeometry.visibleFrame
        updateNotchGeometry(geometry)
        lastAnchoredVisibleFrame = geometry.visibleFrame

        let targetFrame: NSRect
        if !isExpandedMode {
            targetFrame = geometry.collapsedFrame(
                activeEars: isActiveNotchEarsMode,
                stealthIdle: isStealthIdleMode,
                tickerExpanded: isTickerExpandedMode,
                nonNotchedHorizontalOffset: nonNotchedActiveHorizontalOffset
            )
        } else if isMaximizedMode {
            targetFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        } else {
            targetFrame = WorkbenchFramePolicy.resolveScreenChangeFrame(
                currentFrame: self.frame,
                previousScreenVisibleFrame: previousVisible,
                targetVisibleFrame: geometry.visibleFrame,
                minSize: Self.minExpandedSize
            )
        }

        layoutTransitionGeneration &+= 1
        isTransitioningLayout = true
        self.minSize = NSSize(width: 1, height: 1)
        self.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        self.setFrame(targetFrame, display: true)
        if !isExpandedMode {
            self.minSize = targetFrame.size
            self.maxSize = targetFrame.size
        } else {
            self.minSize = Self.minExpandedSize
            self.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        isTransitioningLayout = false

        if isExpandedMode && !isMaximizedMode {
            persistExpandedWorkbenchFrameIfValid()
        }
    }

    // MARK: - Notch Geometry & Workbench Frame Persistence Helpers

    private func updateNotchGeometry(_ geometry: NotchGeometry) {
        guard geometry != currentNotchGeometry else { return }
        currentNotchGeometry = geometry
        onNotchGeometryChanged?(geometry)
    }

    public func saveWorkbenchFrameIfExpanded() {
        guard isVisible, isExpandedMode, !isMaximizedMode, !isTransitioningLayout else { return }
        persistExpandedWorkbenchFrameIfValid()
    }

    private func persistExpandedWorkbenchFrameIfValid() {
        lastAnchoredVisibleFrame = (self.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        WorkbenchFrameStore.saveExpandedFrameIfValid(from: self)
    }
}
