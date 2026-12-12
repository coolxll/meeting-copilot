import AppKit
import Carbon.HIToolbox
import Foundation
import MeetingCopilotCore

private final class HotKeyCallbackBox: @unchecked Sendable {
    weak var manager: HotKeyManager?

    init(manager: HotKeyManager) {
        self.manager = manager
    }
}

public typealias HotKeyAction = HotKeyManager.Action

@MainActor
public final class HotKeyManager {
    public enum Action: String, Sendable, CaseIterable, Identifiable {
        case toggleHUD = "toggleHUD"
        case microBookmark = "microBookmark"
        case tacticalWhatToSay = "tacticalWhatToSay"
        case focusTacticalDock = "focusTacticalDock"
        case captureScreenOCR = "captureScreenOCR"
        case toggleClickThrough = "toggleClickThrough"

        public var id: String { rawValue }

        public var carbonId: UInt32 {
            switch self {
            case .toggleHUD: return 1
            case .microBookmark: return 2
            case .tacticalWhatToSay: return 3
            case .focusTacticalDock: return 4
            case .captureScreenOCR: return 5
            case .toggleClickThrough: return 6
            }
        }

        public static func from(carbonId: UInt32) -> Action? {
            switch carbonId {
            case 1: return .toggleHUD
            case 2: return .microBookmark
            case 3: return .tacticalWhatToSay
            case 4: return .focusTacticalDock
            case 5: return .captureScreenOCR
            case 6: return .toggleClickThrough
            default: return nil
            }
        }

        public var displayName: String {
            switch self {
            case .toggleHUD:
                return "展开 / 收起工作台与顶部刘海胶囊"
            case .microBookmark:
                return "快速打红旗微书签"
            case .tacticalWhatToSay:
                return "一键「怎么回」（3 条口播提纲）"
            case .focusTacticalDock:
                return "展开并聚焦参谋输入框"
            case .captureScreenOCR:
                return "按需抓取当前屏幕本地 OCR"
            case .toggleClickThrough:
                return "鼠标穿透提词模式"
            }
        }

        public var shortLabel: String {
            switch self {
            case .toggleHUD:
                return "显隐浮窗"
            case .microBookmark:
                return "微书签"
            case .tacticalWhatToSay:
                return "一键怎么回"
            case .focusTacticalDock:
                return "聚焦参谋栏"
            case .captureScreenOCR:
                return "读取当前屏幕"
            case .toggleClickThrough:
                return "鼠标穿透提词模式"
            }
        }

        public var defaultBinding: HotKeyBinding {
            switch self {
            case .toggleHUD:
                return HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
            case .microBookmark:
                return HotKeyBinding(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(optionKey))
            case .tacticalWhatToSay:
                // NEVER hijack ⌘Enter
                return HotKeyBinding(keyCode: UInt32(kVK_Return), modifiers: UInt32(optionKey))
            case .focusTacticalDock:
                return HotKeyBinding(keyCode: UInt32(kVK_ANSI_Slash), modifiers: UInt32(optionKey))
            case .captureScreenOCR:
                return HotKeyBinding(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(optionKey | shiftKey))
            case .toggleClickThrough:
                return HotKeyBinding(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(optionKey))
            }
        }

        public var keyDisplay: String {
            defaultBinding.displayString
        }

        public func conflictDescription(for bindingDisplay: String) -> String {
            "\(bindingDisplay)（\(shortLabel)）"
        }
    }

    public static func resolvedBindings(from overrides: [String: HotKeyBinding]?) -> [Action: HotKeyBinding] {
        var resolved: [Action: HotKeyBinding] = [:]
        for action in Action.allCases {
            resolved[action] = overrides?[action.rawValue] ?? action.defaultBinding
        }
        return resolved
    }

    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        let relevant = flags.intersection(.deviceIndependentFlagsMask)
        var mask: UInt32 = 0
        if relevant.contains(.command) { mask |= UInt32(cmdKey) }
        if relevant.contains(.shift) { mask |= UInt32(shiftKey) }
        if relevant.contains(.option) { mask |= UInt32(optionKey) }
        if relevant.contains(.control) { mask |= UInt32(controlKey) }
        return mask
    }

    public static func isModifierOnlyKeyCode(_ keyCode: UInt32) -> Bool {
        switch Int(keyCode) {
        case kVK_Command, kVK_RightCommand,
             kVK_Shift, kVK_RightShift,
             kVK_Option, kVK_RightOption,
             kVK_Control, kVK_RightControl,
             kVK_CapsLock, kVK_Function:
            return true
        default:
            return false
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
    public func register(bindings: [Action: HotKeyBinding]) -> [Action: String] {
        unregisterAll()

        let enabledEntries: [(action: Action, binding: HotKeyBinding)] = Action.allCases.compactMap { action in
            let binding = bindings[action] ?? action.defaultBinding
            guard binding.isEnabled else { return nil }
            return (action, binding)
        }
        guard !enabledEntries.isEmpty else {
            return [:]
        }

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
                if let action = Action.from(carbonId: rawID) {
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
            var allFailed: [Action: String] = [:]
            for entry in enabledEntries {
                allFailed[entry.action] = entry.binding.displayString
            }
            return allFailed
        }

        storage.install(handlerRef: handlerRef, retainedBoxPtr: boxPtr)

        var failed: [Action: String] = [:]
        for entry in enabledEntries {
            if !registerHotKey(
                keyCode: entry.binding.keyCode,
                modifiers: entry.binding.modifiers,
                action: entry.action
            ) {
                failed[entry.action] = entry.binding.displayString
            }
        }
        return failed
    }

    public func suspendRegistration() {
        unregisterAll()
    }

    @discardableResult
    public func resumeRegistration(bindings: [Action: HotKeyBinding]) -> [Action: String] {
        register(bindings: bindings)
    }

    public func unregisterAll() {
        storage.cleanup()
    }

    private func registerHotKey(keyCode: UInt32, modifiers: UInt32, action: Action) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.carbonId)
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
