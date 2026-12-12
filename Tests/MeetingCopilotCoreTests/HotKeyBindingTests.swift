import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("HotKeyBinding & AppConfig.hotKeyBindings")
struct HotKeyBindingTests {
    @Test("Legacy AppConfig JSON without hotKeyBindings decodes cleanly as nil")
    func legacyAppConfigWithoutHotKeyBindingsDecodesAsNil() throws {
        let legacyJSON = """
        {
          "asrBaseURL": "http://127.0.0.1:8765",
          "asrProvider": "auto",
          "captureEngine": "process_tap",
          "recordingMode": "dual",
          "audioFormat": "m4a",
          "echoGuardMode": "auto",
          "defaultScenario": "auto",
          "silenceNudgeSeconds": 240,
          "mcpPort": 47821,
          "mcpEnabled": true,
          "obsidianVaultPath": "",
          "obsidianSubdirectory": "Meetings",
          "audioRetentionDays": 30,
          "hideFromScreenSharing": false,
          "stealthNotchWhenIdle": false,
          "launchToRecordURLSchemeEnabled": false,
          "preMeetingContext": ""
        }
        """
        let data = try #require(legacyJSON.data(using: .utf8))
        let decoded = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: data)
        #expect(decoded.hotKeyBindings == nil)
        #expect(decoded.asrBaseURL == "http://127.0.0.1:8765")
        #expect(decoded.mcpPort == 47821)
    }

    @Test("Custom hotKeyBindings round-trip encode and decode")
    func appConfigCustomHotKeyBindingsRoundTrip() throws {
        var config = AppConfig()
        config.hotKeyBindings = [
            "toggleHUD": HotKeyBinding(
                keyCode: 0x28, // K
                modifiers: HotKeyBinding.cmdKeyMask | HotKeyBinding.shiftKeyMask,
                isEnabled: true
            ),
            "microBookmark": HotKeyBinding(
                keyCode: 0x0B, // B
                modifiers: HotKeyBinding.optionKeyMask,
                isEnabled: false
            ),
            "captureScreenOCR": HotKeyBinding(
                keyCode: 0x01, // S
                modifiers: HotKeyBinding.controlKeyMask | HotKeyBinding.optionKeyMask | HotKeyBinding.shiftKeyMask,
                isEnabled: true
            )
        ]

        let data = try MeetingCoding.makeEncoder().encode(config)
        let decoded = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: data)

        #expect(decoded.hotKeyBindings == config.hotKeyBindings)
        #expect(decoded.hotKeyBindings?["toggleHUD"]?.displayString == "⇧⌘K")
        #expect(decoded.hotKeyBindings?["microBookmark"]?.isEnabled == false)
        #expect(decoded.hotKeyBindings?["captureScreenOCR"]?.displayString == "⌃⌥⇧S")
    }

    @Test("HotKeyBinding.displayString formats common shortcuts accurately")
    func hotKeyBindingDisplayStringFormatsCommonShortcuts() {
        #expect(HotKeyBinding(keyCode: 0x31, modifiers: HotKeyBinding.optionKeyMask).displayString == "⌥Space")
        #expect(HotKeyBinding(keyCode: 0x0B, modifiers: HotKeyBinding.optionKeyMask).displayString == "⌥B")
        #expect(HotKeyBinding(keyCode: 0x24, modifiers: HotKeyBinding.optionKeyMask).displayString == "⌥↩")
        #expect(HotKeyBinding(keyCode: 0x2C, modifiers: HotKeyBinding.optionKeyMask).displayString == "⌥/")
        #expect(HotKeyBinding(keyCode: 0x01, modifiers: HotKeyBinding.optionKeyMask | HotKeyBinding.shiftKeyMask).displayString == "⌥⇧S")
        #expect(HotKeyBinding(keyCode: 0x2E, modifiers: HotKeyBinding.optionKeyMask).displayString == "⌥M")
        #expect(HotKeyBinding(keyCode: 0x28, modifiers: HotKeyBinding.cmdKeyMask | HotKeyBinding.shiftKeyMask).displayString == "⇧⌘K")
        #expect(
            HotKeyBinding(
                keyCode: 0x6F, // F12
                modifiers: HotKeyBinding.controlKeyMask | HotKeyBinding.optionKeyMask | HotKeyBinding.shiftKeyMask | HotKeyBinding.cmdKeyMask
            ).displayString == "⌃⌥⇧⌘F12"
        )
        #expect(HotKeyBinding(keyCode: 0x21, modifiers: HotKeyBinding.cmdKeyMask).displayString == "⌘[")
        #expect(HotKeyBinding(keyCode: 0x1E, modifiers: HotKeyBinding.cmdKeyMask).displayString == "⌘]")
    }
}
