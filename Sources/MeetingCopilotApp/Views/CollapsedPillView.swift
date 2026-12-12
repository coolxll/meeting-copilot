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
        .onHover { hovering in
            coordinator.isHoveringNotch = hovering
        }
        .animation(.easeOut(duration: 0.14), value: coordinator.isHoveringNotch)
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

                        if coordinator.isHoveringNotch {
                            NotchShape(topCornerRadius: 0, bottomCornerRadius: 10)
                                .stroke(Color.white.opacity(0.22), lineWidth: 1)
                        }
                    }
                    .frame(width: geometry.notchWidth, height: geometry.notchHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击刘海展开 Meeting Copilot\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue))")
                .accessibilityLabel("展开 Meeting Copilot")
                .accessibilityHint("点击展开 Meeting Copilot 工作台")
                .accessibilityIdentifier("notch.expand")
            } else {
                // Non-notched display: flush top-bezel stealth hit strip (14pt tall) with sleek grab capsule.
                Button {
                    coordinator.toggleExpanded()
                } label: {
                    ZStack(alignment: .center) {
                        Color.black.opacity(coordinator.isHoveringNotch ? 0.24 : 0.03)

                        Capsule()
                            .fill(Color.white.opacity(coordinator.isHoveringNotch ? 0.68 : 0.30))
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.black.opacity(0.28), lineWidth: 0.5)
                            )
                            .frame(width: coordinator.isHoveringNotch ? 44 : 36, height: 3.5)
                            .shadow(
                                color: Color.white.opacity(coordinator.isHoveringNotch ? 0.28 : 0.0),
                                radius: coordinator.isHoveringNotch ? 3 : 0
                            )
                    }
                    .frame(
                        width: NotchGeometry.nonNotchedHiddenWidth,
                        height: NotchGeometry.nonNotchedHiddenHeight
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击顶部胶囊展开 Meeting Copilot\(coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue))")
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
                        .overlay(
                            shape.stroke(
                                Color.white.opacity(coordinator.isHoveringNotch ? 0.22 : 0.0),
                                lineWidth: 0.8
                            )
                        )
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
            .frame(width: targetSize.width, height: targetSize.height)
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
                        .overlay(
                            shape.stroke(
                                Color.white.opacity(coordinator.isHoveringNotch ? 0.22 : 0.0),
                                lineWidth: 0.8
                            )
                        )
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
        let suffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue)
        if coordinator.aiEgressDisabled {
            return "Meeting Copilot 在线待命（离线隐私模式）· 点击展开\(suffix)"
        }
        return "Meeting Copilot 在线待命 · 点击展开\(suffix)"
    }

    private var standbyOnlineDot: some View {
        let dotColor = Color(red: 0.22, green: 0.85, blue: 0.62)
        return Circle()
            .fill(dotColor)
            .frame(width: 5.5, height: 5.5)
            .shadow(
                color: dotColor.opacity(coordinator.isHoveringNotch ? 0.72 : 0.45),
                radius: coordinator.isHoveringNotch ? 3.5 : 2.5
            )
    }

    private var standbyWaveformEmblem: some View {
        let barHeights: [CGFloat] = [3.5, 6.5, 9.5, 6.5, 3.5]
        return HStack(spacing: 1.5) {
            ForEach(Array(barHeights.enumerated()), id: \.offset) { _, height in
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(coordinator.isHoveringNotch ? 1.0 : 0.86))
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
        let isTickerExpanded = activeTickerText != nil
        let targetSize = geometry.collapsedSize(activeEars: true, tickerExpanded: isTickerExpanded)
        let leftEarWidth = NotchGeometry.activeEarWidth
        let rightEarWidth = isTickerExpanded
            ? NotchGeometry.activeTickerRightEarWidth
            : NotchGeometry.activeEarWidth
        let centerGap = geometry.hasHardwareNotch
            ? geometry.notchWidth
            : NotchGeometry.nonNotchedActiveCenterGap
        let toggleSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue)
        let expandHelp = geometry.hasHardwareNotch
            ? "点击展开 Meeting Copilot 工作台\(toggleSuffix)"
            : "点击展开 Meeting Copilot 工作台\(toggleSuffix) · 可左右拖动调整位置"

        return ZStack(alignment: .top) {
            // Full-island pure #000000 bezel-fused expand target
            Button {
                coordinator.toggleExpanded()
            } label: {
                shape
                    .fill(Color.black)
                    .overlay(
                        shape.stroke(
                            Color.white.opacity(coordinator.isHoveringNotch ? 0.20 : 0.0),
                            lineWidth: 0.8
                        )
                    )
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .help(expandHelp)
            .accessibilityLabel("展开 Meeting Copilot")
            .accessibilityHint("点击展开 Meeting Copilot 工作台")
            .accessibilityIdentifier("notch.expand")

            // Left Ear + Hardware Camera Safe Spacer + Right Ear (right ear temporarily widens for tickers).
            // Strictly bounded to `targetSize` so collapse transitions never stretch a black blob across the HUD frame.
            HStack(spacing: 0) {
                leftEarContent
                    .frame(width: leftEarWidth, height: geometry.notchHeight)
                    .allowsHitTesting(false)

                Color.clear
                    .frame(width: centerGap, height: geometry.notchHeight)
                    .allowsHitTesting(false)

                rightEarContent(geometry: geometry)
                    .frame(width: rightEarWidth, height: geometry.notchHeight)
            }
            .frame(width: targetSize.width, height: targetSize.height)
        }
        .frame(width: targetSize.width, height: targetSize.height)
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
            } else if let ticker = activeTickerText {
                if ticker.hasPrefix("❌") {
                    Text("异常提示")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red.opacity(0.95))
                        .lineLimit(1)
                } else if ticker.hasPrefix("⚠️") {
                    Text("提示")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.yellow.opacity(0.95))
                        .lineLimit(1)
                } else {
                    Text("参谋快讯")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange.opacity(0.95))
                        .lineLimit(1)
                }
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
                let isErrorTicker = ticker.hasPrefix("❌")
                let isSuccessTicker = ticker.hasPrefix("✅")
                let pillColors: [Color] = isErrorTicker
                    ? [Color.red.opacity(0.92), Color.orange.opacity(0.88)]
                    : (isQuestionTicker
                        ? [Color.cyan, Color.mint.opacity(0.95)]
                        : (isSuccessTicker
                            ? [Color.mint, Color.green.opacity(0.9)]
                            : [Color.orange, Color.yellow]))
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                        .allowsHitTesting(false)

                    Button {
                        handleNotchTickerTap()
                    } label: {
                        Text(ticker)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(isErrorTicker ? .white : .black)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 2.5)
                            .background(
                                LinearGradient(
                                    colors: pillColors,
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(coordinator.isHoveringNotch ? 0.45 : 0.28), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(ticker)\n点击展开工作台并立即查看")
                    .accessibilityLabel("参谋快讯：\(ticker)")
                    .accessibilityIdentifier("notch.ticker")
                }
                .padding(.leading, 4)
                .padding(.trailing, NotchGeometry.topConcaveCornerRadius + 5)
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
                        .foregroundStyle(.white.opacity(coordinator.isHoveringNotch ? 1.0 : 0.76))
                        .frame(width: 18, height: 18)
                        .background(
                            Color.white.opacity(coordinator.isHoveringNotch ? 0.22 : 0.10),
                            in: Circle()
                        )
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
        let hasSession = coordinator.currentSession != nil && coordinator.workbenchSessionMode != .newDraft

        let toggleSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.toggleHUD.rawValue)
        let whatToSaySuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.tacticalWhatToSay.rawValue)
        let focusDockSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.focusTacticalDock.rawValue)
        let screenOCRSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.captureScreenOCR.rawValue)
        let bookmarkSuffix = coordinator.formattedHotKeySuffix(for: HotKeyManager.Action.microBookmark.rawValue)

        Button("展开工作台\(toggleSuffix)") {
            coordinator.toggleExpanded()
        }
        Button("一键怎么回\(whatToSaySuffix)") {
            guard hasSession else {
                coordinator.triggerTacticalChip(.whatToSay)
                return
            }
            coordinator.isRightSidebarVisible = true
            if !coordinator.isExpanded {
                coordinator.toggleExpanded()
            }
            coordinator.triggerTacticalChip(.whatToSay)
        }
        .disabled(!hasSession)
        Button("聚焦参谋栏\(focusDockSuffix)") {
            coordinator.focusTacticalInputBar()
        }
        .disabled(!hasSession)
        Button("读取当前屏幕\(screenOCRSuffix)") {
            coordinator.captureScreenContextOnDemandInternal(
                includeImage: coordinator.includeScreenImageOnNextAsk,
                focusTacticalDockOnSuccess: true
            )
        }
        .disabled(!hasSession)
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
        Button("添加微书签\(bookmarkSuffix)") {
            coordinator.openBookmarkBar()
        }
        .disabled(!hasSession)
        Divider()
        Toggle("屏幕共享隐身", isOn: Binding(
            get: { coordinator.isHiddenFromScreenSharing },
            set: { newValue in
                if newValue != coordinator.isHiddenFromScreenSharing {
                    coordinator.toggleHideFromScreenSharing()
                }
            }
        ))
        Toggle("待命完全隐匿刘海", isOn: Binding(
            get: { coordinator.config.stealthNotchWhenIdle },
            set: { newValue in
                if newValue != coordinator.config.stealthNotchWhenIdle {
                    coordinator.toggleStealthNotchWhenIdle()
                }
            }
        ))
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
        if let ticker = activeTickerText {
            if ticker.hasPrefix("❌") { return .red }
            if ticker.hasPrefix("⚠️") { return .yellow }
            if ticker.hasPrefix("✅") { return .mint }
            return .orange
        }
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
