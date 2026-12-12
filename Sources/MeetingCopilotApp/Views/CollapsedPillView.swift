import SwiftUI
import MeetingCopilotCore

/// Hardware-integrated notch silhouette: flat flush top bezel, gentle concave top bezel flares,
/// and smooth convex rounded bottom corners (VoiceInk / BoringNotch style).
public struct NotchShape: Shape {
    public var topCornerRadius: CGFloat
    public var bottomCornerRadius: CGFloat

    public init(
        topCornerRadius: CGFloat = NotchGeometry.topConcaveCornerRadius,
        bottomCornerRadius: CGFloat = NotchGeometry.bottomCornerRadius
    ) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }

    public func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let rTop = max(0, min(topCornerRadius, rect.height * 0.38, rect.width * 0.25))
        let rBot = max(0, min(bottomCornerRadius, rect.height - rTop, (rect.width - 2 * rTop) * 0.5))

        var path = Path()
        // Top-left outer bezel tip
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))

        // Top-left concave flare curving smoothly from the top bezel into the left wall
        if rTop > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + rTop, y: rect.minY + rTop),
                control: CGPoint(x: rect.minX + rTop, y: rect.minY)
            )
        }

        // Left vertical wall down to bottom-left corner start
        path.addLine(to: CGPoint(x: rect.minX + rTop, y: rect.maxY - rBot))

        // Bottom-left convex corner
        if rBot > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + rTop + rBot, y: rect.maxY),
                control: CGPoint(x: rect.minX + rTop, y: rect.maxY)
            )
        }

        // Bottom horizontal edge
        path.addLine(to: CGPoint(x: rect.maxX - rTop - rBot, y: rect.maxY))

        // Bottom-right convex corner
        if rBot > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX - rTop, y: rect.maxY - rBot),
                control: CGPoint(x: rect.maxX - rTop, y: rect.maxY)
            )
        }

        // Right vertical wall up to top-right concave flare start
        path.addLine(to: CGPoint(x: rect.maxX - rTop, y: rect.minY + rTop))

        // Top-right concave flare curving smoothly out into the top bezel
        if rTop > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY),
                control: CGPoint(x: rect.maxX - rTop, y: rect.minY)
            )
        }

        path.closeSubpath()
        return path
    }
}

public struct CollapsedPillView: View {
    @Bindable var coordinator: MeetingCoordinator
    let onOpenSettings: () -> Void

    public init(coordinator: MeetingCoordinator, onOpenSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        let geometry = coordinator.activeNotchGeometry
        Group {
            if coordinator.shouldShowActiveNotchEars {
                activeNotchIslandView(geometry: geometry)
            } else {
                stealthRetractedNotchView(geometry: geometry)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .contextMenu {
            notchContextMenu
        }
    }

    // MARK: - Sub-State A: Idle & Collapsed — Mini Standby Notch Ears OR Stealth Retracted

    @ViewBuilder
    private func stealthRetractedNotchView(geometry: NotchGeometry) -> some View {
        if coordinator.config.stealthNotchWhenIdle {
            if geometry.hasHardwareNotch {
                Button {
                    coordinator.toggleExpanded()
                } label: {
                    ZStack(alignment: .top) {
                        // Full hardware-notch click region strictly bounded to `notchWidth × notchHeight`
                        // with zero visible pixel bleed outside the physical camera cutout.
                        NotchShape(topCornerRadius: 0, bottomCornerRadius: 10)
                            .fill(Color.black.opacity(0.01))

                        // Opaque hit-test core strictly recessed inside the physical MacBook camera housing
                        // (100% occluded by the physical black bezel; guarantees reliable WindowServer clicks).
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.black)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 6)
                    }
                    .frame(width: geometry.notchWidth, height: geometry.notchHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击刘海展开 Meeting Copilot (⌥Space)")
                .accessibilityLabel("展开 Meeting Copilot")
                .accessibilityHint("点击展开 Meeting Copilot 工作台")
                .accessibilityIdentifier("notch.expand")
            } else {
                // Non-notched display: whisper-thin flush top-bezel stealth hit strip with subtle grab capsule.
                Button {
                    coordinator.toggleExpanded()
                } label: {
                    ZStack(alignment: .top) {
                        Color.black.opacity(0.05)

                        Capsule()
                            .fill(Color.white.opacity(0.28))
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.black.opacity(0.22), lineWidth: 0.5)
                            )
                            .frame(width: 36, height: 3)
                            .padding(.top, 2.5)
                    }
                    .frame(
                        width: NotchGeometry.nonNotchedHiddenWidth,
                        height: NotchGeometry.nonNotchedHiddenHeight
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击顶部胶囊展开 Meeting Copilot (⌥Space)")
                .accessibilityLabel("展开 Meeting Copilot")
                .accessibilityHint("点击展开 Meeting Copilot 工作台")
                .accessibilityIdentifier("notch.expand")
            }
        } else if geometry.hasHardwareNotch {
            let shape = NotchShape(
                topCornerRadius: NotchGeometry.topConcaveCornerRadius,
                bottomCornerRadius: NotchGeometry.bottomCornerRadius
            )
            let targetSize = geometry.collapsedSize(activeEars: false, stealthIdle: false)
            let earWidth = NotchGeometry.standbyEarWidth
            let flare = NotchGeometry.topConcaveCornerRadius

            ZStack(alignment: .top) {
                Button {
                    coordinator.toggleExpanded()
                } label: {
                    shape
                        .fill(Color.black)
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .help(standbyTooltip)
                .accessibilityLabel("展开 Meeting Copilot")
                .accessibilityHint("点击展开 Meeting Copilot 工作台")
                .accessibilityIdentifier("notch.expand")

                HStack(spacing: 0) {
                    // Left mini ear: subtle online indicator dot centered in the solid 26pt ear
                    HStack {
                        Spacer(minLength: 0)
                        standbyOnlineDot
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, flare)
                    .frame(width: earWidth, height: geometry.notchHeight)

                    // Center hardware camera spacer
                    Color.clear
                        .frame(width: geometry.notchWidth, height: geometry.notchHeight)

                    // Right mini ear: bespoke 5-bar monochrome waveform emblem centered in the solid 26pt ear
                    HStack {
                        Spacer(minLength: 0)
                        standbyWaveformEmblem
                        Spacer(minLength: 0)
                    }
                    .padding(.trailing, flare)
                    .frame(width: earWidth, height: geometry.notchHeight)
                }
                .frame(width: targetSize.width, height: targetSize.height)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(shape)
        } else {
            // Non-notched display: compact flush top-bezel pill with online dot + mini monochrome waveform.
            let pillSize = geometry.collapsedSize(activeEars: false, stealthIdle: false)
            let shape = NotchShape(topCornerRadius: 6, bottomCornerRadius: 10)

            ZStack {
                Button {
                    coordinator.toggleExpanded()
                } label: {
                    shape
                        .fill(Color.black)
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .help(standbyTooltip)
                .accessibilityLabel("展开 Meeting Copilot")
                .accessibilityHint("点击展开 Meeting Copilot 工作台")
                .accessibilityIdentifier("notch.expand")

                HStack(spacing: 10) {
                    standbyOnlineDot
                    standbyWaveformEmblem
                }
                .allowsHitTesting(false)
            }
            .frame(width: pillSize.width, height: pillSize.height)
            .clipShape(shape)
        }
    }

    private var standbyTooltip: String {
        if coordinator.isClickThroughMode {
            return "Meeting Copilot 在线待命（鼠标穿透 ⌥M）· 点击展开 (⌥Space)"
        }
        if coordinator.aiEgressDisabled {
            return "Meeting Copilot 在线待命（离线隐私模式）· 点击展开 (⌥Space)"
        }
        return "Meeting Copilot 在线待命 · 点击展开 (⌥Space)"
    }

    private var standbyOnlineDot: some View {
        let dotColor: Color = coordinator.isClickThroughMode
            ? Color(red: 0.22, green: 0.74, blue: 0.97)
            : Color(red: 0.22, green: 0.85, blue: 0.62)
        return Circle()
            .fill(dotColor)
            .frame(width: 5.5, height: 5.5)
            .shadow(color: dotColor.opacity(0.45), radius: 2.5)
    }

    private var standbyWaveformEmblem: some View {
        let barHeights: [CGFloat] = [3.5, 6.5, 9.5, 6.5, 3.5]
        return HStack(spacing: 1.5) {
            ForEach(Array(barHeights.enumerated()), id: \.offset) { _, height in
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.86))
                    .frame(width: 1.3, height: height)
            }
        }
        .frame(height: 10)
    }

    // MARK: - Sub-State B: Active & Collapsed — Seamless Left + Right Ear Extension

    private func activeNotchIslandView(geometry: NotchGeometry) -> some View {
        let shape = NotchShape(
            topCornerRadius: NotchGeometry.topConcaveCornerRadius,
            bottomCornerRadius: NotchGeometry.bottomCornerRadius
        )
        let targetSize = geometry.collapsedSize(activeEars: true)
        let earWidth = NotchGeometry.activeEarWidth
        let centerGap = geometry.hasHardwareNotch
            ? geometry.notchWidth
            : NotchGeometry.nonNotchedActiveCenterGap

        return ZStack(alignment: .top) {
            // Full-island pure #000000 bezel-fused expand target
            Button {
                coordinator.toggleExpanded()
            } label: {
                shape
                    .fill(Color.black)
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .help("点击展开 Meeting Copilot 工作台 (⌥Space)")
            .accessibilityLabel("展开 Meeting Copilot")
            .accessibilityHint("点击展开 Meeting Copilot 工作台")
            .accessibilityIdentifier("notch.expand")

            // Symmetrical Left Ear + Hardware Camera Safe Spacer + Right Ear.
            // Centered at the target active width inside the clipped NotchShape so the camera spacer
            // never drifts behind the physical camera while the ears animate outward/inward.
            HStack(spacing: 0) {
                leftEarContent
                    .frame(width: earWidth, height: geometry.notchHeight)
                    .allowsHitTesting(false)

                Color.clear
                    .frame(width: centerGap, height: geometry.notchHeight)
                    .allowsHitTesting(false)

                rightEarContent(geometry: geometry)
                    .frame(width: earWidth, height: geometry.notchHeight)
            }
            .frame(width: targetSize.width, height: targetSize.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(shape)
    }

    private var leftEarContent: some View {
        HStack(spacing: 6) {
            statusIndicatorDot

            if coordinator.isReplaySimulating && !coordinator.isRecording && !coordinator.isPaused {
                HStack(spacing: 4) {
                    Text("\(Int(coordinator.replaySpeed.rounded()))x")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.85), in: Capsule())

                    Text("回放")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                }
            } else if isRecordingOrTransitioning || isPausedOrPausing {
                ElapsedTimerBadgeView(
                    clock: coordinator.clockState,
                    font: .system(size: 11, weight: .semibold, design: .monospaced),
                    color: isPausedOrPausing ? .white.opacity(0.74) : .white.opacity(0.96)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            } else if coordinator.pendingIncomingQuestion != nil {
                Text("⚡ 提问")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
            } else if coordinator.unreadCautionCardsCount > 0 {
                Text("风险提示")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.yellow.opacity(0.95))
                    .lineLimit(1)
            } else if activeTickerText != nil {
                Text("参谋快讯")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange.opacity(0.95))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, NotchGeometry.topConcaveCornerRadius + 6)
        .padding(.trailing, 8)
    }

    private func rightEarContent(geometry: NotchGeometry) -> some View {
        let meterHeight = min(14, max(10, geometry.notchHeight - 16))
        return Group {
            if let ticker = activeTickerText {
                let isQuestionTicker = coordinator.pendingIncomingQuestion != nil || ticker.hasPrefix("⚡")
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                        .allowsHitTesting(false)

                    Button {
                        handleNotchTickerTap()
                    } label: {
                        Text(ticker)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.black)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(
                                LinearGradient(
                                    colors: isQuestionTicker
                                        ? [Color.cyan, Color.mint.opacity(0.95)]
                                        : [Color.orange, Color.yellow],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(ticker)\n点击展开工作台并立即查看")
                    .accessibilityLabel("参谋快讯：\(ticker)")
                    .accessibilityIdentifier("notch.ticker")
                }
                .padding(.leading, 4)
                .padding(.trailing, NotchGeometry.topConcaveCornerRadius + 4)
            } else {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                        .allowsHitTesting(false)

                    if coordinator.unreadCautionCardsCount > 0 {
                        Button {
                            coordinator.openLatestCautionCard()
                        } label: {
                            HStack(spacing: 3) {
                                Text("💡")
                                    .font(.system(size: 10))
                                Text("\(coordinator.unreadCautionCardsCount)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.black)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.yellow, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("收到 \(coordinator.unreadCautionCardsCount) 条新的「注意」风险卡片，点击展开查看")
                        .accessibilityLabel("查看 \(coordinator.unreadCautionCardsCount) 条风险提示")
                        .accessibilityIdentifier("notch.caution")
                    } else if isRecordingOrTransitioning {
                        HStack(spacing: 3) {
                            MicroLevelBar(
                                level: coordinator.remoteLevel,
                                color: .blue,
                                active: coordinator.activeRecordingMode == .dual,
                                height: meterHeight
                            )
                            MicroLevelBar(
                                level: coordinator.meLevel,
                                color: .green,
                                active: true,
                                height: meterHeight
                            )
                        }
                        .allowsHitTesting(false)
                    } else if isPausedOrPausing {
                        Text("已暂停")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange.opacity(0.92))
                            .lineLimit(1)
                            .allowsHitTesting(false)
                    } else if coordinator.isReplaySimulating {
                        Text(coordinator.isReplayPaused ? "已暂停" : "回放中")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.purple.opacity(0.92))
                            .lineLimit(1)
                            .allowsHitTesting(false)
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.76))
                        .frame(width: 18, height: 18)
                        .background(Color.white.opacity(0.10), in: Circle())
                        .allowsHitTesting(false)
                }
                .padding(.leading, 8)
                .padding(.trailing, NotchGeometry.topConcaveCornerRadius + 6)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: activeTickerText)
    }

    private var activeTickerText: String? {
        guard let raw = coordinator.notchTacticalTickerText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private func handleNotchTickerTap() {
        if coordinator.pendingIncomingQuestion != nil {
            if !coordinator.isExpanded {
                coordinator.toggleExpanded()
            }
            coordinator.answerPendingIncomingQuestion()
        } else if coordinator.unreadCautionCardsCount > 0 {
            coordinator.openLatestCautionCard()
        } else {
            coordinator.toggleExpanded()
        }
    }

    @ViewBuilder
    private var statusIndicatorDot: some View {
        let dotColor = statusDotColor
        let shouldPulse = isRecordingOrTransitioning
            || (coordinator.isReplaySimulating && !coordinator.isReplayPaused)

        if shouldPulse {
            PhaseAnimator([false, true]) { isPulsing in
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .opacity(isPulsing ? 1.0 : 0.42)
                    .scaleEffect(isPulsing ? 1.0 : 0.84)
                    .shadow(color: dotColor.opacity(isPulsing ? 0.78 : 0.2), radius: 3)
            } animation: { _ in
                .easeInOut(duration: 0.85)
            }
        } else {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .shadow(color: dotColor.opacity(0.55), radius: 2.5)
        }
    }

    @ViewBuilder
    private var notchContextMenu: some View {
        Button("展开工作台 (⌥Space)") {
            coordinator.toggleExpanded()
        }
        Button("一键怎么回 (⌥↩)") {
            if !coordinator.isExpanded {
                coordinator.toggleExpanded()
            }
            coordinator.triggerTacticalChip(.whatToSay)
        }
        Button("聚焦参谋栏 (⌥/)") {
            coordinator.focusTacticalInputBar()
        }
        Divider()
        if coordinator.isRecording {
            Button("暂停录制") {
                Task { await coordinator.pauseSession() }
            }
            Button("结束会话") {
                Task { await coordinator.stopSession() }
            }
        } else if coordinator.isPaused {
            Button("继续录制") {
                Task { await coordinator.resumeSession() }
            }
            Button("结束会话") {
                Task { await coordinator.stopSession() }
            }
        } else {
            Button("开始录制") {
                Task { await coordinator.startNewSession() }
            }
        }
        Button("添加微书签 (⌥B)") {
            coordinator.openBookmarkBar()
        }
        Divider()
        Button(coordinator.config.stealthNotchWhenIdle ? "✓ 待命完全隐匿刘海" : "待命完全隐匿刘海") {
            coordinator.toggleStealthNotchWhenIdle()
        }
        Button("偏好设置…") {
            onOpenSettings()
        }
    }

    private var isRecordingOrTransitioning: Bool {
        coordinator.isRecording
            || coordinator.recordingState == .starting
            || coordinator.recordingState == .switching
    }

    private var isPausedOrPausing: Bool {
        coordinator.isPaused || coordinator.recordingState == .pausing
    }

    private var statusDotColor: Color {
        if isRecordingOrTransitioning { return .red }
        if isPausedOrPausing { return .orange }
        if coordinator.isReplaySimulating { return .purple }
        if coordinator.pendingIncomingQuestion != nil { return .cyan }
        if coordinator.unreadCautionCardsCount > 0 { return .yellow }
        if activeTickerText != nil { return .orange }
        return .gray
    }
}

internal struct ElapsedTimerBadgeView: View {
    let clock: MeetingClockState
    var font: Font = .system(size: 11, weight: .medium, design: .monospaced)
    var color: Color = .white.opacity(0.72)

    var body: some View {
        Text(clock.formattedElapsedTime)
            .font(font)
            .foregroundStyle(color)
    }
}

internal struct MicroLevelBar: View {
    let level: Float
    let color: Color
    let active: Bool
    var height: CGFloat = 18

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.white.opacity(active ? 0.14 : 0.05))
                .frame(width: 5, height: height)

            if active {
                RoundedRectangle(cornerRadius: 2)
                    .fill(color)
                    .frame(width: 5, height: max(2, CGFloat(min(1, max(0, level))) * height))
                    .animation(.linear(duration: 0.06), value: level)
            }
        }
    }
}
