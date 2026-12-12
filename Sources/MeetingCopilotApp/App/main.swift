import AppKit

let app = NSApplication.shared
let delegate = MeetingCopilotAppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
