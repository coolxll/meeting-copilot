import SwiftUI
import MeetingCopilotCore

public struct HUDRootContainerView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        Group {
            if coordinator.isExpanded {
                WorkbenchView(coordinator: coordinator, onOpenSettings: onOpenSettings)
            } else {
                CollapsedPillView(coordinator: coordinator, onOpenSettings: onOpenSettings)
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// Preserved compatibility wrapper forwarding to the v1.3 split-pane `WorkbenchView`.
public struct ExpandedHUDView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        WorkbenchView(coordinator: coordinator, onOpenSettings: onOpenSettings)
    }
}
