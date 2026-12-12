// swift-tools-version: 6.0
import Foundation
import PackageDescription

let cltTestingPluginPath = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSwiftSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: cltTestingPluginPath)
    ? [.unsafeFlags(["-plugin-path", cltTestingPluginPath])]
    : []

let package = Package(
    name: "MeetingCopilot",
    platforms: [
        // Runtime minimum is macOS 14.2 (Resources/Info.plist.template LSMinimumSystemVersion = 14.2) for Core Audio Process Tap.
        .macOS("14.2")
    ],
    products: [
        .library(
            name: "MeetingCopilotCore",
            targets: ["MeetingCopilotCore"]
        ),
        .executable(
            name: "MeetingCopilotApp",
            targets: ["MeetingCopilotApp"]
        ),
        .executable(
            name: "meeting-copilot-mcp",
            targets: ["MeetingCopilotMCP"]
        ),
        .executable(
            name: "meeting-copilot-replay",
            targets: ["MeetingCopilotReplay"]
        )
    ],
    dependencies: [],
    targets: [
        .target(
            name: "MeetingCopilotCore",
            path: "Sources/MeetingCopilotCore"
        ),
        .executableTarget(
            name: "MeetingCopilotApp",
            dependencies: ["MeetingCopilotCore"],
            path: "Sources/MeetingCopilotApp"
        ),
        .executableTarget(
            name: "MeetingCopilotMCP",
            dependencies: ["MeetingCopilotCore"],
            path: "Sources/MeetingCopilotMCP"
        ),
        .executableTarget(
            name: "MeetingCopilotReplay",
            dependencies: ["MeetingCopilotCore"],
            path: "Sources/MeetingCopilotReplay"
        ),
        .testTarget(
            name: "MeetingCopilotCoreTests",
            dependencies: ["MeetingCopilotCore"],
            path: "Tests/MeetingCopilotCoreTests",
            swiftSettings: testSwiftSettings
        )
    ]
)
