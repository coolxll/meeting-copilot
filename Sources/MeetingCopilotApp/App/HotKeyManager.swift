import Foundation
import Carbon.HIToolbox

private final class HotKeyCallbackBox: @unchecked Sendable {
    weak var manager: HotKeyManager?

    init(manager: HotKeyManager) {
        self.manager = manager
    }
}

public typealias HotKeyAction = HotKeyManager.Action

@MainActor
public final class HotKeyManager {
    public enum Action: UInt32, Sendable, CaseIterable {
        case toggleHUD = 1           // ⌥Space
        case microBookmark = 2       // ⌥B
        case tacticalWhatToSay = 3   // ⌥↩ (NEVER hijack ⌘Enter)
        case focusTacticalDock = 4   // ⌥/
        case captureScreenOCR = 5    // ⌥⇧S
        case toggleClickThrough = 6  // ⌥M

        public var keyDisplay: String {
            switch self {
            case .toggleHUD:
                return "⌥Space"
            case .microBookmark:
                return "⌥B"
            case .tacticalWhatToSay:
                return "⌥↩"
            case .focusTacticalDock:
                return "⌥/"
            case .captureScreenOCR:
                return "⌥⇧S"
            case .toggleClickThrough:
                return "⌥M"
            }
        }

        public var displayDescription: String {
            switch self {
            case .toggleHUD:
                return "⌥Space（显隐浮窗）"
            case .microBookmark:
                return "⌥B（微书签）"
            case .tacticalWhatToSay:
                return "⌥↩（一键怎么回）"
            case .focusTacticalDock:
                return "⌥/（聚焦战术输入）"
            case .captureScreenOCR:
                return "⌥⇧S（读取当前屏幕）"
            case .toggleClickThrough:
                return "⌥M（鼠标穿透提词模式）"
            }
        }
    }

    private static let signature: OSType = 0x4D434F50 // 'MCOP'

    private final class CarbonHandleStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var eventHandlerRef: EventHandlerRef?
        private var hotKeyRefs: [EventHotKeyRef] = []
        private var retainedBoxPtr: UnsafeMutableRawPointer?

        func install(handlerRef: EventHandlerRef, retainedBoxPtr: UnsafeMutableRawPointer) {
            lock.lock()
            defer { lock.unlock() }
            self.eventHandlerRef = handlerRef
            self.retainedBoxPtr = retainedBoxPtr
        }

        func appendHotKey(_ ref: EventHotKeyRef) {
            lock.lock()
            defer { lock.unlock() }
            self.hotKeyRefs.append(ref)
        }

        func cleanup() {
            lock.lock()
            let refs = self.hotKeyRefs
            let handler = self.eventHandlerRef
            let boxPtr = self.retainedBoxPtr
            self.hotKeyRefs.removeAll()
            self.eventHandlerRef = nil
            self.retainedBoxPtr = nil
            lock.unlock()

            for ref in refs {
                UnregisterEventHotKey(ref)
            }
            if let handler {
                RemoveEventHandler(handler)
            }
            if let boxPtr {
                Unmanaged<HotKeyCallbackBox>.fromOpaque(boxPtr).release()
            }
        }
    }

    private nonisolated let storage = CarbonHandleStorage()
    private let onAction: @MainActor (Action) -> Void

    public init(onAction: @escaping @MainActor (Action) -> Void) {
        self.onAction = onAction
    }

    deinit {
        storage.cleanup()
    }

    @discardableResult
    public func registerDefaultHotKeys() -> [String] {
        unregisterAll()

        let defaultHotKeys: [(keyCode: UInt32, modifiers: UInt32, action: Action)] = [
            (UInt32(kVK_Space), UInt32(optionKey), .toggleHUD),
            (UInt32(kVK_ANSI_B), UInt32(optionKey), .microBookmark),
            (UInt32(kVK_Return), UInt32(optionKey), .tacticalWhatToSay),
            (UInt32(kVK_ANSI_Slash), UInt32(optionKey), .focusTacticalDock),
            (UInt32(kVK_ANSI_S), UInt32(optionKey | shiftKey), .captureScreenOCR),
            (UInt32(kVK_ANSI_M), UInt32(optionKey), .toggleClickThrough)
        ]

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let box = HotKeyCallbackBox(manager: self)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == HotKeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let callbackBox = Unmanaged<HotKeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            let rawID = hotKeyID.id
            Task { @MainActor in
                if let action = Action(rawValue: rawID) {
                    callbackBox.manager?.dispatch(action)
                }
            }
            return noErr
        }

        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            boxPtr,
            &handlerRef
        )
        guard installStatus == noErr, let handlerRef else {
            Unmanaged<HotKeyCallbackBox>.fromOpaque(boxPtr).release()
            return defaultHotKeys.map(\.action.displayDescription)
        }

        storage.install(handlerRef: handlerRef, retainedBoxPtr: boxPtr)

        var failedDescriptions: [String] = []
        for entry in defaultHotKeys {
            if !registerHotKey(keyCode: entry.keyCode, modifiers: entry.modifiers, action: entry.action) {
                failedDescriptions.append(entry.action.displayDescription)
            }
        }
        return failedDescriptions
    }

    public func unregisterAll() {
        storage.cleanup()
    }

    private func registerHotKey(keyCode: UInt32, modifiers: UInt32, action: Action) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr, let ref = hotKeyRef {
            storage.appendHotKey(ref)
            return true
        }
        return false
    }

    private func dispatch(_ action: Action) {
        onAction(action)
    }
}
