import AVFoundation
import SwiftUI
import MeetingCopilotCore

public struct SettingsView: View {
    @Bindable var coordinator: MeetingCoordinator
    @Bindable var settingsDraft: SettingsDraftState

    public init(coordinator: MeetingCoordinator) {
        self.coordinator = coordinator
        self.settingsDraft = coordinator.settingsDraft
    }

    public var body: some View {
        HStack(spacing: 0) {
            categorySidebar
            Divider()
            detailPane
        }
        .frame(minWidth: 680, idealWidth: 780, minHeight: 520, idealHeight: 640)
        .animation(.easeInOut(duration: 0.16), value: coordinator.toastMessage)
        .onChange(of: settingsDraft.draftConfig.asrStreamingBackend) { _, _ in
            coordinator.clearQianwenHealthCheckBanner()
        }
        .onChange(of: settingsDraft.draftConfig.tingwuTicketSource) { _, _ in
            coordinator.clearQianwenHealthCheckBanner()
        }
        .confirmationDialog(
            "重新生成 Chrome 伴侣插件配对 Token？",
            isPresented: $settingsDraft.showConfirmRegenerateBridgeToken,
            titleVisibility: .visible
        ) {
            Button("确认重新生成", role: .destructive) {
                Task { await coordinator.regenerateBridgePairingToken() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该操作会立即生效并使现有 Chrome 伴侣插件连接断开，你需要在插件设置页重新粘贴新 Token。")
        }
        .confirmationDialog(
            "重新生成 HTTP MCP Token？",
            isPresented: $settingsDraft.showConfirmRegenerateMCPToken,
            titleVisibility: .visible
        ) {
            Button("确认重新生成", role: .destructive) {
                Task { await coordinator.regenerateMCPAuthToken() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该操作会立即生效并更新本机 mcp_token 文件，使用旧 Token 的 HTTP MCP 客户端将立即鉴权失败。")
        }
        .confirmationDialog(
            "清空 MCP 只读访问审计记录？",
            isPresented: $settingsDraft.showConfirmClearMCPAuditLog,
            titleVisibility: .visible
        ) {
            Button("确认清空", role: .destructive) {
                Task { await coordinator.clearMCPAuditLog() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该操作会立即生效并永久删除所有本地 MCP 访问审计日志，无法撤销。")
        }
    }

    // MARK: - Left Category Sidebar

    private var categorySidebar: some View {
        let coreTabs: [MeetingCoordinator.SettingsTab] = [.audioAndASR, .aiSidebar]
        let optionalTabs: [MeetingCoordinator.SettingsTab] = [.contextAndTerms, .workspaceAndAgent, .storageAndPrivacy]

        return VStack(alignment: .leading, spacing: 0) {
            Text("偏好设置")
                .font(.headline)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 3) {
                Text("核心配置")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
                    .padding(.bottom, 2)

                ForEach(coreTabs) { tab in
                    sidebarTabButton(tab)
                }

                Text("可选增强")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .padding(.bottom, 2)

                ForEach(optionalTabs) { tab in
                    sidebarTabButton(tab)
                }
            }
            .padding(.horizontal, 8)

            Spacer(minLength: 12)

            Divider()
                .padding(.horizontal, 10)

            sidebarFooterSummary
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
        .frame(width: 176)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }

    private func sidebarTabButton(_ tab: MeetingCoordinator.SettingsTab) -> some View {
        let isSelected = coordinator.selectedSettingsTab == tab
        let pendingCount = coordinator.pendingReadinessItems.filter { $0.targetTab == tab }.count

        return Button {
            coordinator.cancelRecordingHotKey()
            coordinator.selectedSettingsTab = tab
            if tab == .workspaceAndAgent {
                Task { await coordinator.refreshMCPAuditLog() }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: tab.icon)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 18, alignment: .center)

                Text(tab.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange, in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? Color.accentColor.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var sidebarFooterSummary: some View {
        let pendingItems = coordinator.pendingReadinessItems
        let coreReady = pendingItems.isEmpty
        let bundleVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let appVersion: String = {
            guard let bundleVersion, !bundleVersion.isEmpty, bundleVersion != "0.1.0", bundleVersion != "__VERSION__" else {
                return "1.7"
            }
            return bundleVersion
        }()

        return VStack(alignment: .leading, spacing: 4) {
            if coreReady {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6.5, height: 6.5)
                    Text("核心配置已就绪")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            } else {
                Button {
                    settingsDraft.showSettingsReadinessPopover.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6.5, height: 6.5)
                        Text("还有 \(pendingItems.count) 项待检查")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.orange)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.orange.opacity(0.85))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $settingsDraft.showSettingsReadinessPopover, arrowEdge: .trailing) {
                    readinessChecklistPopover(items: pendingItems)
                }
            }
            Text("Meeting Copilot v\(appVersion)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
        }
    }

    private func readinessChecklistPopover(items: [ReadinessCheckItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("还有 \(items.count) 项待检查")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                            Text(item.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        let isTestingThis = (item.actionKind == .testQianwenConnection && coordinator.isTestingQianwenConnection)
                        Button {
                            coordinator.performReadinessAction(item) {
                                settingsDraft.showSettingsReadinessPopover = false
                            }
                        } label: {
                            if isTestingThis {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Text(item.actionLabel)
                            }
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(isTestingThis)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - Right Detail Pane

    private var detailPane: some View {
        VStack(spacing: 0) {
            categoryHeader
            Divider()

            Form {
                selectedTabSections
            }
            .formStyle(.grouped)

            Divider()
            bottomActionBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var categoryHeader: some View {
        let tab = coordinator.selectedSettingsTab
        let subtitle: String = {
            if tab == .storageAndPrivacy {
                return "Obsidian 归档、\(coordinator.settingsDraft.draftConfig.audioRetentionDays) 天本机音频留存、隐私浮窗与快捷键"
            }
            return tab.subtitle
        }()
        return HStack(spacing: 10) {
            Image(systemName: tab.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(tab.title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var bottomActionBar: some View {
        let hasUnsaved = coordinator.settingsDraft.hasUnsavedChanges(comparedTo: coordinator.config)
        return HStack(spacing: 10) {
            if let toast = coordinator.toastMessage {
                Text(toast)
                    .font(.caption)
                    .foregroundStyle(Self.toastColor(for: coordinator.toastSeverity))
                    .lineLimit(2)
            } else if hasUnsaved {
                Text("有未保存的连接与服务配置更改，点击「保存并应用」或按 ⌘S 生效")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                Text("连接与服务配置修改后请点击「保存并应用」(⌘S)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if hasUnsaved {
                Button("放弃更改") {
                    coordinator.discardSettingsDraft()
                }
                .buttonStyle(.bordered)
            }
            Button("保存并应用") {
                Task { await coordinator.saveSettings() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .buttonStyle(.borderedProminent)
            .help("保存并应用设置 (⌘S)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var selectedTabSections: some View {
        switch coordinator.selectedSettingsTab {
        case .audioAndASR:
            audioAndASRSections
        case .aiSidebar:
            aiSidebarSections
        case .contextAndTerms:
            contextAndTermsSections
        case .workspaceAndAgent:
            workspaceAndAgentSections
        case .storageAndPrivacy:
            storageAndPrivacySections
        }
    }

    // MARK: - Tab 1: Audio & Realtime ASR

    @ViewBuilder
    private var audioAndASRSections: some View {
        // Section A: Microphone & Screen Recording Permissions, Device Selection & Live Mic Tester
        Section {
            HStack(spacing: 8) {
                Text("麦克风权限")
                Spacer()
                micPermissionBadge

                switch coordinator.micAuthorizationStatus {
                case .notDetermined:
                    Button("立即授权") {
                        Task { _ = await coordinator.requestMicrophonePermissionDirectly() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                case .denied, .restricted:
                    Button("打开系统隐私设置") {
                        coordinator.openMicrophonePrivacySystemSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                case .authorized:
                    EmptyView()
                @unknown default:
                    EmptyView()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("录屏与系统录音权限")
                    Spacer()
                    screenCapturePermissionBadge

                    Button("刷新") {
                        coordinator.refreshScreenCapturePermissionStatus()
                    }
                    .controlSize(.small)

                    if !settingsDraft.isScreenCaptureAuthorized {
                        Button("打开系统隐私设置") {
                            coordinator.openScreenRecordingPrivacySystemSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                let ocrHint = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.captureScreenOCR.rawValue)
                let ocrLabel = ocrHint.isEmpty ? "本地屏幕 OCR" : "\(ocrHint) 本地屏幕 OCR"
                Text("用于系统音频采集（Core Audio / ScreenCaptureKit）与 \(ocrLabel)；修改系统授权后点「刷新」更新状态。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                let draftMicUID = coordinator.settingsDraft.draftConfig.preferredMicrophoneUID
                Picker(
                    "麦克风输入设备",
                    selection: Binding(
                        get: { coordinator.settingsDraft.draftConfig.preferredMicrophoneUID },
                        set: { uid in
                            Task { await coordinator.selectMicrophone(uid: uid, commitImmediately: false) }
                        }
                    )
                ) {
                    Text("跟随系统默认").tag("")
                    if !draftMicUID.isEmpty
                        && !coordinator.availableMicrophones.contains(where: { $0.uid == draftMicUID }) {
                        Text("已选设备（当前未连接）").tag(draftMicUID)
                    }
                    ForEach(coordinator.availableMicrophones) { device in
                        Text(microphoneDeviceLabel(device)).tag(device.uid)
                    }
                }

                Button("刷新") {
                    coordinator.refreshAvailableMicrophones()
                    coordinator.refreshScreenCapturePermissionStatus()
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                let displayLevel = coordinator.isRecording ? coordinator.meLevel : coordinator.micTestLevel
                HStack(spacing: 10) {
                    Button(coordinator.isTestingMicrophone ? "停止测麦" : "测试麦克风") {
                        Task {
                            await coordinator.toggleMicrophoneTest(
                                preferredUIDOverride: coordinator.settingsDraft.draftConfig.preferredMicrophoneUID
                            )
                        }
                    }
                    .controlSize(.small)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.secondary.opacity(0.22))
                            Capsule()
                                .fill(Color.green)
                                .frame(
                                    width: max(
                                        displayLevel > 0.005 ? 4 : 0,
                                        geo.size.width * CGFloat(min(1, max(0, displayLevel)))
                                    )
                                )
                                .animation(.linear(duration: 0.06), value: displayLevel)
                        }
                    }
                    .frame(height: 8)
                }

                if !coordinator.micTestStatusText.isEmpty {
                    Text(coordinator.micTestStatusText)
                        .font(.caption)
                        .foregroundStyle(
                            coordinator.micTestStatusText.hasPrefix("⚠️")
                                ? .orange
                                : (coordinator.micTestStatusText.hasPrefix("✅") ? .green : .secondary)
                        )
                }

                Text("提示：若列表含虚拟声卡或远端麦克风，建议固定内置或耳机麦；若更新应用后无输入信号，请在系统隐私设置中重新开关麦克风权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            sectionHeader("麦克风与采集权限", mode: .saveBuffered)
        }

        // Section B: System Audio & Recording Parameters
        Section {
            Picker("系统音频引擎", selection: $settingsDraft.draftConfig.captureEngine) {
                ForEach(CaptureEngineKind.allCases, id: \.self) { engine in
                    Text(engine.displayName).tag(engine)
                }
            }

            Picker("默认录音模式", selection: $settingsDraft.draftConfig.recordingMode) {
                ForEach(RecordingMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Picker("本地切片格式", selection: $settingsDraft.draftConfig.audioFormat) {
                ForEach(AudioChunkFormat.allCases, id: \.self) { fmt in
                    Text(fmt.displayName).tag(fmt)
                }
            }

            Picker("外放回声抑制", selection: $settingsDraft.draftConfig.echoGuardMode) {
                ForEach(EchoGuardMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            HStack {
                Text("静音防遗忘提醒")
                Spacer()
                Stepper(
                    "\(Int((coordinator.settingsDraft.draftConfig.silenceNudgeSeconds / 60.0).rounded())) 分钟",
                    value: Binding(
                        get: { max(1, Int((coordinator.settingsDraft.draftConfig.silenceNudgeSeconds / 60.0).rounded())) },
                        set: { coordinator.settingsDraft.draftConfig.silenceNudgeSeconds = TimeInterval($0 * 60) }
                    ),
                    in: 1...30
                )
            }
        } header: {
            sectionHeader("系统音频与录制参数", mode: .saveBuffered)
        }

        // Section C: Realtime ASR Streaming & ASR Hub
        Section {
            Picker("实时语音转写后端", selection: $settingsDraft.draftConfig.asrStreamingBackend) {
                ForEach(RealtimeASRBackendKind.allCases) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }

            if coordinator.settingsDraft.draftConfig.asrStreamingBackend == .tingwuQianwen {
                Picker("鉴权方式", selection: $settingsDraft.draftConfig.tingwuTicketSource) {
                    ForEach(TingwuTicketSourceKind.allCases) { source in
                        Text(source.displayName).tag(source)
                    }
                }

                let bridgeConnected = coordinator.bridgeStatus.isConnected
                let bridgeQianwenReady = bridgeConnected && coordinator.bridgeStatus.isQianwenRecordLoggedIn

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(bridgeQianwenReady ? Color.green : (bridgeConnected ? Color.orange : Color.secondary.opacity(0.5)))
                            .frame(width: 7.5, height: 7.5)
                        Text("Chrome 伴侣插件：")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(
                            bridgeQianwenReady
                                ? "已连接 · 千问已登录"
                                : (bridgeConnected ? "已连接 · 未检测到千问登录态" : "未连接")
                        )
                        .font(.caption)
                        .foregroundStyle(bridgeQianwenReady ? .green : (bridgeConnected ? .orange : .secondary))
                        Spacer(minLength: 4)
                        if !bridgeConnected {
                            Button("前往配对伴侣插件") {
                                coordinator.selectedSettingsTab = .aiSidebar
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                    }

                    HStack(spacing: 8) {
                        Circle()
                            .fill(coordinator.openCLIBinaryPath != nil ? Color.green : Color.orange)
                            .frame(width: 7.5, height: 7.5)
                        Text("本机 opencli：")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        if let binPath = coordinator.openCLIBinaryPath {
                            Text("已检测到（\(binPath)）")
                                .font(.caption.monospaced())
                                .foregroundStyle(.green)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("未检测到（已扫描 PATH / Homebrew / nvm）")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .padding(.vertical, 2)

                HStack(spacing: 8) {
                    Button {
                        Task {
                            await coordinator.testQianwenConnection(
                                ticketSourceOverride: coordinator.settingsDraft.draftConfig.tingwuTicketSource
                            )
                        }
                    } label: {
                        if coordinator.isTestingQianwenConnection {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在测试千问连接…")
                            }
                        } else {
                            Text("测试千问连接")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(coordinator.isTestingQianwenConnection)

                    Button("重新扫描 opencli") {
                        coordinator.refreshOpenCLIAvailability()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }

                if let qianwenStatus = coordinator.qianwenHealthCheckMessage {
                    Text(qianwenStatus)
                        .font(.caption)
                        .foregroundStyle(Self.healthMessageColor(qianwenStatus))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle("录制/离线精转结束后自动清理千问云空间记录", isOn: $settingsDraft.draftConfig.tingwuAutoCleanupCloudRecords)

                Text(
                    settingsDraft.draftConfig.tingwuAutoCleanupCloudRecords
                        ? "已开启自动清理：实时录制或离线精转结束后会自动删除千问云空间中的对应记录（本地纪要与音频不受影响）；开启「本场关闭 AI 外发」或插件离线时自动回落自控 asr-hub。"
                        : "默认保留云端记录：千问听悟链路会将音频与纪要保留在个人千问空间（便于千问网页端复查）；开启上方开关后可在结束后自动清理，开启「本场关闭 AI 外发」或插件离线时自动回落自控 asr-hub。"
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if coordinator.settingsDraft.draftConfig.asrStreamingBackend == .tingwuOpenAPI {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(
                            coordinator.settingsDraft.tingwuOfficialJoinURLLoadFailed
                                ? "官方听悟 Join URL（钥匙串读取失败，重新输入以覆盖）"
                                : "官方听悟 Join URL（安全存本机钥匙串）"
                        )
                        .font(.subheadline)
                        Spacer()
                        Button {
                            settingsDraft.isTingwuJoinURLRevealed.toggle()
                        } label: {
                            Label(
                                settingsDraft.isTingwuJoinURLRevealed ? "隐藏" : "显示明文",
                                systemImage: settingsDraft.isTingwuJoinURLRevealed ? "eye.slash" : "eye"
                            )
                            .font(.caption)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }

                    let joinURLBinding = Binding<String>(
                        get: { coordinator.settingsDraft.tingwuOfficialJoinURLInput },
                        set: { newValue in
                            coordinator.settingsDraft.tingwuOfficialJoinURLInput = newValue
                            coordinator.settingsDraft.tingwuOfficialJoinURLModified = true
                        }
                    )

                    if settingsDraft.isTingwuJoinURLRevealed {
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: joinURLBinding)
                                .font(.system(.caption, design: .monospaced))
                                .scrollContentBackground(.hidden)
                                .padding(4)
                                .frame(minHeight: 56, maxHeight: 96)
                                .background(
                                    Color(nsColor: .textBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                                )

                            if coordinator.settingsDraft.tingwuOfficialJoinURLInput
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .isEmpty {
                                Text("wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?...\n双轨录制可用换行或逗号分隔两条 Join URL")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 8)
                                    .allowsHitTesting(false)
                            }
                        }
                    } else if coordinator.settingsDraft.tingwuOfficialJoinURLInput.contains("\n") {
                        let urlCount = coordinator.settingsDraft.parsedTingwuJoinURLs.count
                        HStack(spacing: 8) {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("已填写 \(urlCount) 条多行 Join URL（已隐藏保护）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("显示并编辑") {
                                settingsDraft.isTingwuJoinURLRevealed = true
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    } else {
                        SecureField(
                            "Join URL",
                            text: joinURLBinding,
                            prompt: Text("wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?...")
                        )
                        .textFieldStyle(.roundedBorder)
                    }

                    if coordinator.settingsDraft.tingwuOfficialJoinURLLoadFailed && !coordinator.settingsDraft.tingwuOfficialJoinURLModified {
                        Text("⚠️ 无法读取钥匙串中已存的官方听悟 Join URL；未编辑此栏时保存不会覆盖原值。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if let warning = coordinator.settingsDraft.tingwuJoinURLHintWarning {
                        Text("⚠️ \(warning)")
                            .font(.caption)
                            .foregroundStyle(coordinator.settingsDraft.tingwuJoinURLFormatError != nil ? .red : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("支持单条 ws:// 或 wss:// Join URL；双轨录制时可点击「显示明文」用换行或逗号分别填写「对方 / 本人」两条独立流，异常时自动回落 asr-hub。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            if coordinator.settingsDraft.draftConfig.asrStreamingBackend != .asrHub {
                Text("自控 asr-hub 回落网关配置（隐私关闭外发 / 云流式异常时无缝接管）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("服务地址", text: $settingsDraft.draftConfig.asrBaseURL, prompt: Text("http://127.0.0.1:8765"))
                .textFieldStyle(.roundedBorder)
                .onChange(of: settingsDraft.draftConfig.asrBaseURL) { _, _ in
                    coordinator.clearASRHealthCheckMessage()
                }

            Picker("识别引擎", selection: $settingsDraft.draftConfig.asrProvider) {
                ForEach(AppConfig.availableASRProviders, id: \.self) { provider in
                    Text(provider).tag(provider)
                }
            }
            .onChange(of: settingsDraft.draftConfig.asrProvider) { _, _ in
                coordinator.clearASRHealthCheckMessage()
            }

            SecureField(
                coordinator.settingsDraft.asrTokenLoadFailed ? "钥匙串读取失败（重新输入以覆盖）" : "访问令牌（可选，安全存本机钥匙串）",
                text: Binding(
                    get: { coordinator.settingsDraft.asrTokenInput },
                    set: { newValue in
                        coordinator.settingsDraft.asrTokenInput = newValue
                        coordinator.settingsDraft.asrTokenModified = true
                        coordinator.clearASRHealthCheckMessage()
                    }
                )
            )
            .textFieldStyle(.roundedBorder)

            if coordinator.settingsDraft.asrTokenLoadFailed && !coordinator.settingsDraft.asrTokenModified {
                Text("⚠️ 无法读取钥匙串中已存令牌；未编辑此栏时保存不会覆盖原值。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button {
                    Task { await coordinator.testASRConnection() }
                } label: {
                    if coordinator.isTestingHealth {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("测试连通性 (/health)")
                    }
                }
                .disabled(coordinator.isTestingHealth)

                if let status = coordinator.healthCheckMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(Self.healthMessageColor(status))
                        .lineLimit(2)
                }
            }

            Divider()

            Picker("会后离线精转后端", selection: $settingsDraft.draftConfig.offlineRefinementBackend) {
                ForEach(OfflineRefinementBackendKind.allCases) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }

            Toggle("asr-hub 会中实时声纹分离（需服务端支持）", isOn: $settingsDraft.draftConfig.asrHubOnlineDiarizationEnabled)

            Text("自动模式下，常规会议默认走千问听悟云端精转（含章节），开启「本场关闭 AI 外发」后自动切换至自控 asr-hub 本地声纹精转并强制附带 local_only=true；会中实时声纹仅对双轨远端或纯麦轨生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            sectionHeader("实时转写引擎（听悟云流式 / 自控 asr-hub）", mode: .saveBuffered)
        }
    }

    // MARK: - Tab 2: AI Engines, Advisor & Dual-Lane Strategy

    @ViewBuilder
    private var aiSidebarSections: some View {
        // Section A: Lightweight OpenAI-Compatible API
        Section {
            TextField("API 地址", text: $settingsDraft.draftConfig.openAICompatBaseURL, prompt: Text("https://api.deepseek.com/v1"))
                .textFieldStyle(.roundedBorder)
                .onChange(of: settingsDraft.draftConfig.openAICompatBaseURL) { _, _ in
                    coordinator.clearOpenAIHealthCheckMessage()
                }

            if coordinator.settingsDraft.isNonLoopbackInsecureOpenAIURL {
                VStack(alignment: .leading, spacing: 4) {
                    Text("⚠️ 安全提示：检测到非本机明文 http:// 地址，API Key 与逐字稿可能明文传输。建议改用 https://，仅在受信内网时开启下方允许项。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Toggle("允许非本机明文 HTTP 地址（不推荐）", isOn: $settingsDraft.draftConfig.allowInsecureOpenAIHTTP)
                        .font(.caption)
                        .onChange(of: settingsDraft.draftConfig.allowInsecureOpenAIHTTP) { _, _ in
                            coordinator.clearOpenAIHealthCheckMessage()
                        }
                }
            } else {
                Toggle("允许非本机明文 HTTP 地址", isOn: $settingsDraft.draftConfig.allowInsecureOpenAIHTTP)
                    .onChange(of: settingsDraft.draftConfig.allowInsecureOpenAIHTTP) { _, _ in
                        coordinator.clearOpenAIHealthCheckMessage()
                    }
            }

            openAIModelRow(
                label: "默认模型（问答 / 兜底）",
                hint: "用于会中手动提问、划句分析，以及下方留空时的兜底模型",
                prompt: "deepseek-chat",
                text: $settingsDraft.draftConfig.openAICompatModel,
                allowClear: false
            )

            openAIModelRow(
                label: "实时术语模型（快通道，可选）",
                hint: "会中每 20–40 秒快速提取生僻术语卡片，建议选轻量快模型；留空沿用默认模型",
                prompt: "留空沿用默认模型",
                text: $settingsDraft.draftConfig.openAICompatFastModel,
                allowClear: true
            )

            openAIModelRow(
                label: "风险雷达模型（慢通道，可选）",
                hint: "会中定期扫描潜在风险、盲区与扩展建议；留空沿用默认模型",
                prompt: "留空沿用默认模型",
                text: $settingsDraft.draftConfig.openAICompatSlowModel,
                allowClear: true
            )

            openAIModelRow(
                label: "会后终稿纪要模型（可选）",
                hint: "会后汇总全文、纠偏并生成结构化纪要；留空沿用风险雷达/默认模型",
                prompt: "留空沿用风险雷达或默认模型",
                text: $settingsDraft.draftConfig.openAICompatSummaryModel,
                allowClear: true
            )

            openAIModelRow(
                label: "逐字稿润色模型（可选）",
                hint: "会中增量与会后一键润色左侧逐字稿，建议选轻量快模型；留空沿用实时术语/默认模型",
                prompt: "留空沿用实时术语或默认模型",
                text: $settingsDraft.draftConfig.openAICompatPolishModel,
                allowClear: true
            )

            Toggle(
                "会中自动增量润色逐字稿（及离线精转后自动润色）",
                isOn: $settingsDraft.draftConfig.autoPolishTranscriptEnabled
            )

            Picker("ChatGPT Web 纪要思考强度", selection: $settingsDraft.draftConfig.chatGPTSummaryThinkingEffort) {
                ForEach(ChatGPTThinkingEffort.allCases) { effort in
                    Text(effort.displayName).tag(effort)
                }
            }

            SecureField(
                coordinator.settingsDraft.openAIAPIKeyLoadFailed ? "钥匙串读取失败（重新输入以覆盖）" : "API Key（安全存本机钥匙串）",
                text: Binding(
                    get: { coordinator.settingsDraft.openAIAPIKeyInput },
                    set: { newValue in
                        coordinator.settingsDraft.openAIAPIKeyInput = newValue
                        coordinator.settingsDraft.openAIAPIKeyModified = true
                        coordinator.clearOpenAIHealthCheckMessage()
                    }
                )
            )
            .textFieldStyle(.roundedBorder)

            if coordinator.settingsDraft.openAIAPIKeyLoadFailed && !coordinator.settingsDraft.openAIAPIKeyModified {
                Text("⚠️ 无法读取钥匙串中已存 API Key；未编辑此栏时保存不会覆盖原值。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await coordinator.testOpenAIConnection() }
                } label: {
                    if coordinator.isTestingOpenAIAPI {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("测试 API 连接")
                    }
                }
                .disabled(coordinator.isTestingOpenAIAPI || !coordinator.settingsDraft.isOpenAIAPIConfigured)

                Button {
                    Task { await coordinator.fetchOpenAIAvailableModels() }
                } label: {
                    if coordinator.isFetchingOpenAIModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(coordinator.openAIAvailableModels.isEmpty ? "拉取模型列表" : "刷新模型列表 (\(coordinator.openAIAvailableModels.count))")
                    }
                }
                .disabled(
                    coordinator.isFetchingOpenAIModels
                        || coordinator.settingsDraft.draftConfig.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )

                if let status = coordinator.openAIHealthCheckMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(Self.healthMessageColor(status))
                        .lineLimit(2)
                }
            }

            HStack(spacing: 8) {
                let usage = coordinator.sessionUsageSummary
                Text("本场累计 Token 用量")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("输入 \(usage.promptTokens) · 输出 \(usage.completionTokens) · 合计 \(usage.totalTokens)（\(usage.callCount) 次调用）")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        } header: {
            sectionHeader("轻量 OpenAI-Compatible API", mode: .saveBuffered)
        }

        // Section B: Native Local CLI Engine
        Section {
            Picker(
                "本地 CLI 工具",
                selection: Binding(
                    get: { coordinator.settingsDraft.draftConfig.localCLIAgent },
                    set: { newAgent in
                        coordinator.settingsDraft.draftConfig.localCLIAgent = newAgent
                        coordinator.refreshLocalCLIAvailability(clearHealthMessage: true)
                    }
                )
            ) {
                ForEach(TerminalAgentKind.allCases) { agent in
                    Text("\(agent.displayName) (\(agent.cliBinary))").tag(agent)
                }
            }

            TextField(
                "指定模型（可选，留空沿用 CLI 默认模型）",
                text: $settingsDraft.draftConfig.localCLIModel,
                prompt: Text("如 o4-mini / haiku / gemini-2.5-flash")
            )
            .textFieldStyle(.roundedBorder)
            .onChange(of: settingsDraft.draftConfig.localCLIModel) { _, _ in
                coordinator.clearLocalCLIHealthCheckMessage()
            }

            HStack {
                Text("超时上限")
                Spacer()
                Stepper(
                    "\(Int(coordinator.settingsDraft.draftConfig.localCLITimeoutSeconds)) 秒",
                    value: Binding(
                        get: {
                            let val = Int(coordinator.settingsDraft.draftConfig.localCLITimeoutSeconds.rounded())
                            return min(300, max(30, val))
                        },
                        set: { newValue in
                            coordinator.settingsDraft.draftConfig.localCLITimeoutSeconds = TimeInterval(min(300, max(30, newValue)))
                            coordinator.clearLocalCLIHealthCheckMessage()
                        }
                    ),
                    in: 30...300,
                    step: 15
                )
            }

            HStack {
                Button {
                    Task { await coordinator.testLocalCLIConnection() }
                } label: {
                    if coordinator.isTestingLocalCLI {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("检测本地 CLI")
                    }
                }
                .disabled(coordinator.isTestingLocalCLI)

                if let status = coordinator.localCLIHealthCheckMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(Self.healthMessageColor(status))
                        .lineLimit(2)
                } else {
                    Text(coordinator.settingsDraft.isDraftLocalCLIAvailable
                         ? "已检测到 \(coordinator.settingsDraft.draftConfig.localCLIAgent.displayName)（\(coordinator.settingsDraft.draftConfig.localCLIAgent.cliBinary)）"
                         : "未检测到 \(coordinator.settingsDraft.draftConfig.localCLIAgent.cliBinary)（可点击检测验证）")
                        .font(.caption)
                        .foregroundStyle(coordinator.settingsDraft.isDraftLocalCLIAvailable ? Color.secondary : Color.orange)
                }
            }

            Text("推荐：快通道用轻量 API（低延迟高频），慢通道 / 划句问答 / 终稿纪要选「本地 CLI 引擎」直复用本机订阅额度，不依赖 Chrome 插件。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            sectionHeader("本地 CLI 引擎（免 Chrome / 免额外 API Key）", mode: .saveBuffered)
        }

        // Section C: Chrome Companion Plugin
        Section {
            Toggle("随主端启动本地桥接服务 (127.0.0.1)", isOn: $settingsDraft.draftConfig.bridgeEnabled)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("伴侣插件端口")
                    Spacer()
                    TextField(
                        "47822",
                        text: Binding(
                            get: { settingsDraft.bridgePortInput },
                            set: { settingsDraft.updateBridgePortInput($0) }
                        )
                    )
                    .frame(width: 90)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                }
                if let portErr = settingsDraft.bridgePortValidationError {
                    Text("⚠️ \(portErr)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.bridgeStatus.isConnected ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                if coordinator.bridgeStatus.isConnected {
                    let onlineNames = coordinator.bridgeStatus.loggedInProviders.map(\.displayName)
                    Text("已连接 · 已登录网页引擎：\(onlineNames.isEmpty ? "无已登录引擎" : onlineNames.joined(separator: " / "))")
                        .font(.caption)
                } else {
                    Text(coordinator.bridgeServerRunning
                         ? "等待 Chrome 伴侣插件连接 (ws://127.0.0.1:\(String(coordinator.config.bridgePort))/ws)"
                         : "桥接服务未运行")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Text("配对 Token：\(coordinator.maskedBridgePairingTokenHint)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制 Token") {
                    coordinator.copyBridgePairingToken()
                }
                .controlSize(.small)
                Button("重新生成") {
                    settingsDraft.showConfirmRegenerateBridgeToken = true
                }
                .controlSize(.small)
                immediateEffectBadge
            }

            TextField(
                "已配对扩展 ID（在 chrome://extensions 中查看）",
                text: $settingsDraft.draftConfig.pairedExtensionId,
                prompt: Text("例如：abcdefghijklmnopabcdefghijklmnop")
            )
            .textFieldStyle(.roundedBorder)

            if let rejectedId = coordinator.lastRejectedExtensionId, !rejectedId.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已拦截未配对扩展 ID：\(rejectedId)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.orange)
                        Text("确认这是你加载的 Chrome 伴侣插件后，点击右侧一键信任（即时生效）。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("信任并填入") {
                        Task { await coordinator.trustRejectedExtensionId() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        } header: {
            sectionHeader("Chrome 伴侣插件", mode: .saveBuffered)
        }

        // Section D: Live In-Meeting AI Advisor Preferences
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Picker("默认会议场景", selection: $settingsDraft.draftConfig.defaultScenario) {
                    ForEach(ScenarioProfile.allCases) { profile in
                        Text(profile == .auto ? "✨ \(profile.displayName)" : profile.displayName)
                            .tag(profile)
                    }
                }
                Text(coordinator.settingsDraft.draftConfig.defaultScenario.shortHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker("默认参谋立场", selection: $settingsDraft.draftConfig.defaultAdvisorStance) {
                    ForEach(AdvisorStance.allCases) { stance in
                        Label(stance.displayName, systemImage: stance.iconSystemName)
                            .tag(stance)
                    }
                }
                Text(coordinator.settingsDraft.draftConfig.defaultAdvisorStance.promptDirective)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker("默认参谋介入度", selection: $settingsDraft.draftConfig.advisorInterventionLevel) {
                    ForEach(AdvisorInterventionLevel.allCases) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                Text(coordinator.settingsDraft.draftConfig.advisorInterventionLevel.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                TextField(
                    "对方提问触发关键词",
                    text: $settingsDraft.draftConfig.incomingQuestionKeywords,
                    prompt: Text("可选：你的名字、负责的模块名（逗号分隔），被点名提问时高亮提醒")
                )
                .textFieldStyle(.roundedBorder)

                Text("在「积极参谋」模式下，当对方发言包含以上关键词并伴随问句或点名语气时，立即在参谋栏与顶部刘海弹出高优「⚡ 怎么回」提醒并自动作答。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            sectionHeader("实时会中 AI 参谋（场景 · 立场 · 介入度 · 提问点名）", mode: .saveBuffered)
        }

        // Section E: Built-in & Custom `/` Tactical Slash Recipes
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("内建快令（在参谋输入框键入 `/` 即可联想触发）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(TacticalRecipe.builtInRecipes) { recipe in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(recipe.slashCommand)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                            .fixedSize()

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(recipe.title)
                                    .font(.caption.weight(.semibold))
                                Text("\(recipe.windowSeconds)s 窗口")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(recipe.promptTemplate)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.vertical, 2)
                    .help(recipe.promptTemplate)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("自定义 / 指令")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button("添加自定义 / 指令") {
                        let nextIndex = settingsDraft.draftConfig.customTacticalRecipes.count + 1
                        settingsDraft.draftConfig.customTacticalRecipes.append(
                            TacticalRecipe(
                                slashCommand: "/自定义\(nextIndex)",
                                title: "自定义战术指令",
                                promptTemplate: "",
                                windowSeconds: 120
                            )
                        )
                    }
                    .controlSize(.small)
                }

                if settingsDraft.draftConfig.customTacticalRecipes.isEmpty {
                    Text("暂无自定义指令。点击「添加自定义 / 指令」可配置团队专属评审、谈判或复盘模板。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach($settingsDraft.draftConfig.customTacticalRecipes) { $recipe in
                        let validationError = settingsDraft.customRecipeValidationError(for: recipe)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                TextField("/指令名", text: $recipe.slashCommand, prompt: Text("/例如：/容灾评审"))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 118)

                                TextField("标题", text: $recipe.title, prompt: Text("简短标题"))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)

                                Stepper("\(recipe.windowSeconds)s", value: $recipe.windowSeconds, in: 15...600, step: 15)
                                    .controlSize(.small)
                                    .fixedSize()

                                Button {
                                    let targetID = recipe.id
                                    settingsDraft.draftConfig.customTacticalRecipes.removeAll { $0.id == targetID }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("删除此自定义指令")
                            }

                            TextField(
                                "提示词模板",
                                text: $recipe.promptTemplate,
                                prompt: Text("输入该 / 指令要让 AI 参谋执行的战术提示词模板…"),
                                axis: .vertical
                            )
                            .lineLimit(2...4)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                            if let validationError {
                                Text("⚠️ \(validationError)")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                        .padding(8)
                        .background(
                            (validationError != nil ? Color.red.opacity(0.06) : Color.secondary.opacity(0.08)),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    }
                }
            }
        } header: {
            sectionHeader("内建 & 自定义 / 参谋快令", mode: .saveBuffered)
        }

        // Section F: Fast & Slow Dual-Lane Sidebar Strategy
        Section {
            Toggle("快通道（概念解释 / 延伸扩展 · 20–40s 句末触发）", isOn: $settingsDraft.draftConfig.fastLaneConfig.enabled)

            Picker("快通道模型通道", selection: $settingsDraft.draftConfig.fastLaneChannel) {
                ForEach(SidebarChannelOption.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }

            if coordinator.settingsDraft.draftConfig.fastLaneChannel.webProviderID != nil {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text("⚠️ 快通道选网页单场会产生约 180–360 条消息，可能触发网页限流/风控；建议快通道保持 API，慢通道按需选网页。网页失败时本轮自动回落 API，连续 3 次失败本场切回 API。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if coordinator.settingsDraft.draftConfig.fastLaneChannel == .localCLI {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.cyan)
                        .padding(.top, 1)
                    Text("提示：本地 CLI 每次调用有 2–5 秒冷启动开销，快通道建议优先轻量 API，慢通道非常适合本地 CLI。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background(Color.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack {
                Text("快通道节奏窗口")
                Spacer()
                Stepper(
                    "最短 \(Int(coordinator.settingsDraft.draftConfig.fastLaneConfig.minIntervalSeconds))s",
                    value: Binding(
                        get: { Int(coordinator.settingsDraft.draftConfig.fastLaneConfig.minIntervalSeconds) },
                        set: {
                            let clamped = max(10, min(120, $0))
                            coordinator.settingsDraft.draftConfig.fastLaneConfig.minIntervalSeconds = TimeInterval(clamped)
                            if coordinator.settingsDraft.draftConfig.fastLaneConfig.maxIntervalSeconds < TimeInterval(clamped) {
                                coordinator.settingsDraft.draftConfig.fastLaneConfig.maxIntervalSeconds = TimeInterval(clamped)
                            }
                        }
                    ),
                    in: 10...120,
                    step: 5
                )
                Stepper(
                    "最长 \(Int(coordinator.settingsDraft.draftConfig.fastLaneConfig.maxIntervalSeconds))s",
                    value: Binding(
                        get: { Int(coordinator.settingsDraft.draftConfig.fastLaneConfig.maxIntervalSeconds) },
                        set: {
                            let clamped = max(Int(coordinator.settingsDraft.draftConfig.fastLaneConfig.minIntervalSeconds), min(180, $0))
                            coordinator.settingsDraft.draftConfig.fastLaneConfig.maxIntervalSeconds = TimeInterval(clamped)
                        }
                    ),
                    in: 15...180,
                    step: 5
                )
            }

            HStack {
                Text("快通道最小新增字数")
                Spacer()
                Stepper(
                    "\(coordinator.settingsDraft.draftConfig.fastLaneConfig.minNewCharacters) 字",
                    value: $settingsDraft.draftConfig.fastLaneConfig.minNewCharacters,
                    in: 30...300,
                    step: 10
                )
            }

            Divider()

            Toggle("慢通道（注意 / 主动参谋 · 技术评审默认开，面试/线下默认关）", isOn: $settingsDraft.draftConfig.proactiveRadarEnabled)

            Picker("慢通道模型通道", selection: $settingsDraft.draftConfig.slowLaneChannel) {
                ForEach(SidebarChannelOption.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }

            if (coordinator.settingsDraft.draftConfig.fastLaneChannel.webProviderID != nil
                || coordinator.settingsDraft.draftConfig.slowLaneChannel.webProviderID != nil)
                && !coordinator.bridgeStatus.isConnected {
                Text("提示：侧边栏通道已选择网页模型，需保持 Chrome 伴侣插件已连接且对应网页已登录；未连接或未登录时将每轮自动回落轻量 API（连续 3 次失败后本场切回 API）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if (coordinator.settingsDraft.draftConfig.fastLaneChannel == .localCLI
                || coordinator.settingsDraft.draftConfig.slowLaneChannel == .localCLI)
                && !coordinator.settingsDraft.isDraftLocalCLIAvailable {
                Text("提示：侧边栏通道已选择本地 CLI 引擎，但当前尚未检测到 \(coordinator.settingsDraft.draftConfig.localCLIAgent.cliBinary)；请在上方点击「检测本地 CLI」或在终端确认已安装登录（不可用时将尝试回落轻量 API）。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("慢通道扫描周期")
                Spacer()
                Stepper(
                    "\(Int(coordinator.settingsDraft.draftConfig.proactiveRadarIntervalSeconds)) 秒（\(String(format: "%.1f", coordinator.settingsDraft.draftConfig.proactiveRadarIntervalSeconds / 60.0)) 分钟）",
                    value: $settingsDraft.draftConfig.proactiveRadarIntervalSeconds,
                    in: 60...600,
                    step: 30
                )
            }

            HStack {
                Text("慢通道最小触发字数")
                Spacer()
                Stepper(
                    "\(coordinator.settingsDraft.draftConfig.proactiveRadarMinNewChars) 字",
                    value: $settingsDraft.draftConfig.proactiveRadarMinNewChars,
                    in: 60...600,
                    step: 30
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("慢通道每轮最多卡片数")
                    Spacer()
                    Stepper(
                        "\(coordinator.settingsDraft.draftConfig.proactiveRadarMaxCardsPerRound) 张",
                        value: $settingsDraft.draftConfig.proactiveRadarMaxCardsPerRound,
                        in: 1...3
                    )
                }
                Text("默认 1 张最高优先级 P0/P1，避免争论期刷屏。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("面试 / 线下模式默认关闭慢通道，会中可在右侧栏点击「注意雷达」按场次一键开启。无新洞察时保持静默并自动整场去重；连续 3 次 API 失败自动暂停 60s；收起态仅新增「注意」卡时轻亮 💡。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            sectionHeader("快慢双通道侧边栏策略", mode: .saveBuffered)
        }
    }

    private func hotkeyReferenceRow(keys: String, description: String) -> some View {
        HStack(spacing: 10) {
            Text(keys)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 64, alignment: .center)
                .padding(.vertical, 2.5)
                .background(
                    Color.secondary.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 0.7)
                )

            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)
        }
    }

    // MARK: - Tab 3: Context & Domain Terms

    @ViewBuilder
    private var contextAndTermsSections: some View {
        // Section A: Domain Glossary & ASR Homophone Correction
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("每行一条，支持「术语」或「正确术语（常被误识为 谐音词）」，自动注入快/慢通道与会后纪要，上限 2000 字且不会被长附件截断。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextEditor(text: $settingsDraft.draftConfig.domainGlossary)
                    .font(.system(.caption, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(minHeight: 88, maxHeight: 150)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                    )

                HStack(alignment: .top, spacing: 8) {
                    Text("示例：gRPC（常被误识为 GRC） / 幂等（常被误识为 密等） / 灰度（常被误识为 会度） / 异步（常被误识为 义务）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    let charCount = coordinator.settingsDraft.draftConfig.domainGlossary.trimmingCharacters(in: .whitespacesAndNewlines).count
                    Text("\(charCount) / 2000 字")
                        .font(.caption2.monospaced())
                        .foregroundStyle(charCount > 2_000 ? .orange : .secondary)
                        .fixedSize()
                }
            }
        } header: {
            sectionHeader("领域术语表与谐音纠偏", mode: .saveBuffered)
        }

        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("留空使用精简自然默认模板；填写后会替代默认结构模板（仍自动附带会议信息、术语表与重点标记）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextEditor(text: $settingsDraft.draftConfig.customSummaryPrompt)
                    .font(.system(.caption, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(minHeight: 72, maxHeight: 130)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                    )
            }
        } header: {
            sectionHeader("会后终稿纪要自定义提示词（可选）", mode: .saveBuffered)
        }

        // Section B: Pre-Meeting Context & Default Mounted Files
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("默认开场背景说明")
                    .font(.subheadline)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $settingsDraft.draftConfig.preMeetingContext)
                        .font(.system(.caption))
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .frame(minHeight: 72, maxHeight: 120)
                        .background(
                            Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                        )

                    if coordinator.settingsDraft.draftConfig.preMeetingContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("可选：填写会议背景、议程目标或系统架构摘要，开会时自动作为背景注入侧边栏…")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("默认挂载的本地纯文本 / Markdown 文件")
                        .font(.subheadline)
                    Spacer()
                    Button("添加文件…") {
                        coordinator.pickDefaultContextFilesForDraft()
                    }
                    .controlSize(.small)
                }

                let draftContextFiles = coordinator.settingsDraft.draftConfig.attachedContextFiles
                if draftContextFiles.isEmpty {
                    Text("未挂载默认文件（支持 .md / .txt / 源码，点击底部「保存设置」后对新会议生效，不会修改已归档历史会议）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(draftContextFiles, id: \.self) { filePath in
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(filePath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                coordinator.removeDefaultContextFileFromDraft(filePath)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text("点击底部「保存设置」后生效，不会修改已归档的历史会议。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            sectionHeader("会前背景与默认挂载文件", mode: .saveBuffered)
        }

        // Section C: Launch-Time Calendar Prefill
        Section {
            Picker("日程来源", selection: Binding(
                get: { coordinator.config.calendarPrefillSource },
                set: { coordinator.updateCalendarPrefillConfig(source: $0) }
            )) {
                ForEach(CalendarPrefillSource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.menu)

            if coordinator.config.calendarPrefillSource != .appleCalendar {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(
                            "例如：~/.config/meeting-copilot/dws-calendar.sh",
                            text: Binding(
                                get: { coordinator.config.externalCalendarCommand },
                                set: { coordinator.updateCalendarPrefillConfig(externalCommand: $0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))

                        Button(coordinator.isTestingCalendarCommand ? "测试中…" : "测试命令") {
                            coordinator.testExternalCalendarCommand(coordinator.config.externalCalendarCommand)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(
                            coordinator.isTestingCalendarCommand
                                || coordinator.config.externalCalendarCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }

                    HStack(spacing: 6) {
                        Text("快捷预设：")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button("钉钉（dws）") {
                            coordinator.applyDingTalkDWSCalendarPreset()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("一键生成并填入本机 ~/.config/meeting-copilot/dws-calendar.sh 脚本并测试")
                    }

                    if let testMsg = coordinator.calendarCommandTestMessage {
                        Text(testMsg)
                            .font(.caption)
                            .foregroundStyle(testMsg.hasPrefix("失败") ? .red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("命令需在 4 秒内输出标准 JSON（[{\"title\",\"start\",\"end\",\"attendees\"}]），App 会注入 MEETING_COPILOT_START / MEETING_COPILOT_END 环境变量。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Toggle("开录未填标题时自动采用当前日程标题", isOn: Binding(
                get: { coordinator.config.autoApplyCalendarTitleOnStart },
                set: { coordinator.updateCalendarPrefillConfig(autoApplyOnStart: $0) }
            ))
            .font(.callout)

            HStack(spacing: 8) {
                calendarAccessBadge
                Spacer()
                if coordinator.config.calendarPrefillSource == .externalCommand {
                    Button("刷新当前日程") {
                        coordinator.refreshCalendarPrefill(requestPermission: false)
                    }
                    .controlSize(.small)
                    .disabled(coordinator.config.externalCalendarCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    switch coordinator.calendarAccessState {
                    case .denied:
                        Button("打开系统隐私设置") {
                            coordinator.openCalendarPrivacySystemSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("刷新") {
                            coordinator.refreshCalendarPrefill(requestPermission: false)
                        }
                        .controlSize(.small)
                    case .notDetermined:
                        Button("授权并刷新日程") {
                            coordinator.refreshCalendarPrefill(requestPermission: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    case .authorized:
                        Button("刷新当前日程") {
                            coordinator.refreshCalendarPrefill(requestPermission: false)
                        }
                        .controlSize(.small)
                    }
                }
            }

            if let meeting = coordinator.activeUpcomingCalendarMeeting {
                HStack(spacing: 8) {
                    Text("已识别日程：\(meeting.title)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !meeting.attendeeNames.isEmpty {
                        Text("（\(String(meeting.attendeeNames.count)) 位参会人）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("采用标题") {
                        coordinator.applyCalendarPrefillTitle()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                }
            }

            Text("纯可选功能，不配置不影响录音与 AI。支持 macOS 系统日历或任意本地命令脚本（如钉钉 dws、飞书、Google Calendar 桥接脚本），按需读取无后台轮询。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            sectionHeader("日历日程预填（可选）", mode: .liveApply)
        }

        // Section D: Cross-Meeting Known Terms
        Section {
            if coordinator.knownTerms.isEmpty {
                Text("暂无忽略术语。在右侧栏「概念」卡片点击「不再解释」即可加入此表，后续会议自动跳过。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("点击术语右侧 × 移除后立即生效")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    immediateEffectBadge
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: 8)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    ForEach(coordinator.knownTerms) { entry in
                        HStack(spacing: 5) {
                            Text(entry.displayTerm)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            if entry.normalized.caseInsensitiveCompare(entry.displayTerm) != .orderedSame {
                                Text("(\(entry.normalized))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 2)
                            Button {
                                Task { await coordinator.removeKnownTerm(entry) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("从已掌握术语表中移除（即时生效）")
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    }
                }
            }
        } header: {
            sectionHeader("已掌握术语表（跨会议不再解释）", mode: .liveApply)
        }
    }

    // MARK: - Tab 4: Workspace & Terminal Agent

    @ViewBuilder
    private var workspaceAndAgentSections: some View {
        // Section A: Local Workspace & Terminal Agent Handoff
        Section {
            Picker("默认终端 Agent CLI", selection: $settingsDraft.draftConfig.defaultTerminalAgent) {
                ForEach(TerminalAgentKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.herdrAvailable ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                if coordinator.herdrAvailable {
                    Text("Herdr 在线 · 活跃 Agent 窗格：\(coordinator.activeHerdrAgents.count)")
                        .font(.caption)
                } else {
                    Text("Herdr 未运行（直抛将自动通过 .command 在系统 Terminal 启动）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await coordinator.refreshHerdrAgents(forceProbe: true) }
                } label: {
                    if coordinator.isRefreshingHerdr {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("刷新探测")
                    }
                }
                .controlSize(.small)
                .disabled(coordinator.isRefreshingHerdr)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("默认绑定本地项目目录（首个为主目录，支持多目录 --add-dir）")
                        .font(.subheadline)
                    Spacer()
                    Button("添加目录…") {
                        coordinator.pickDefaultBoundDirectoriesForDraft()
                    }
                    .controlSize(.small)
                }

                let draftBoundDirs = coordinator.settingsDraft.draftConfig.boundDirs
                if draftBoundDirs.isEmpty {
                    Text("未绑定默认目录（不绑定也可正常问答；点击底部「保存设置」后对新会议生效，不会修改已归档历史会议）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(draftBoundDirs.enumerated()), id: \.element) { idx, dirPath in
                        HStack(spacing: 6) {
                            if idx == 0 {
                                Text("主")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.indigo, in: Capsule())
                            } else {
                                Button("设为主") {
                                    coordinator.promoteDefaultBoundDirectoryInDraft(dirPath)
                                }
                                .font(.caption2)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            Text(dirPath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                coordinator.removeDefaultBoundDirectoryFromDraft(dirPath)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text("点击底部「保存设置」后生效，不会修改已归档的历史会议。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            sectionHeader("本地工作区与终端 Agent 直抛", mode: .saveBuffered)
        }

        // Section B: Recommended Zero-Port stdio MCP ("回眸 MCP")
        Section {
            let helperBinaryPath = coordinator.resolvedMCPHelperBinaryPath
            let selectedTarget = coordinator.selectedMCPClientTarget
            let generatedSnippet = MCPConfigSnippetGenerator.snippet(
                for: selectedTarget,
                binaryPath: helperBinaryPath
            )

            Text("推荐：原生 Swift 辅助进程，由 Codex / Claude Code / Cursor / AGY 按需通过 stdio 拉起、用完即退，无需 Node.js，也无需开启本地 HTTP 端口。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("辅助进程路径")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(helperBinaryPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                Button("拷贝路径") {
                    coordinator.copyMCPHelperPath()
                }
                .controlSize(.small)
            }

            Picker("目标 AI 客户端", selection: $coordinator.selectedMCPClientTarget) {
                ForEach(MCPClientTarget.allCases) { target in
                    Text(target.displayName).tag(target)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("配置片段预览（\(selectedTarget.format.uppercased())）")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(selectedTarget.configFileHint)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                ScrollView([.vertical, .horizontal]) {
                    Text(generatedSnippet)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(minHeight: 92, maxHeight: 116)
                .background(
                    Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )

                HStack(spacing: 8) {
                    Button("一键复制配置") {
                        coordinator.copyMCPClientSnippet(target: selectedTarget)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)

                    if selectedTarget == .claudeCode {
                        Button("复制 claude mcp add 命令") {
                            coordinator.copyMCPClaudeCodeCommand()
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }

                    Spacer()
                }
            }
        } header: {
            sectionHeader("回眸 MCP · 零端口 stdio 接入（推荐）", mode: .liveApply)
        }

        // Section C: Optional Local HTTP MCP & URL Scheme
        Section {
            Toggle("随主端启动本地只读 HTTP MCP (127.0.0.1)", isOn: $settingsDraft.draftConfig.mcpEnabled)

            Text("可选：仅给需要 HTTP 接入的客户端使用；纯 stdio 用户可关闭此开关，实现零本地端口监听。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.mcpServerRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(
                    coordinator.mcpServerRunning
                        ? (coordinator.config.agentControlEnabled && !coordinator.config.mcpEnabled
                            ? "本机 Agent 控制运行中 (http://127.0.0.1:\(String(coordinator.config.mcpPort))，/mcp 已关闭)"
                            : (coordinator.config.agentControlEnabled
                                ? "HTTP MCP + Agent 控制运行中 (http://127.0.0.1:\(String(coordinator.config.mcpPort)))"
                                : "HTTP MCP 运行中 (http://127.0.0.1:\(String(coordinator.config.mcpPort))/mcp)"))
                        : "HTTP MCP 未运行（零本地端口监听）"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("HTTP MCP 端口")
                    Spacer()
                    TextField(
                        "47821",
                        text: Binding(
                            get: { settingsDraft.mcpPortInput },
                            set: { settingsDraft.updateMCPPortInput($0) }
                        )
                    )
                    .frame(width: 90)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                }
                if let portErr = settingsDraft.mcpPortValidationError {
                    Text("⚠️ \(portErr)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            HStack(spacing: 8) {
                Text("HTTP MCP Token：\(coordinator.maskedMCPAuthTokenHint)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制 Token") {
                    coordinator.copyMCPAuthToken()
                }
                .controlSize(.small)
                Button("重新生成") {
                    settingsDraft.showConfirmRegenerateMCPToken = true
                }
                .controlSize(.small)
                immediateEffectBadge
            }

            Text("本机 CLI/Agent 可读取 ~/Library/Application Support/MeetingCopilot/mcp_token（0600 权限）传入 Authorization: Bearer")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("允许本机已鉴权 CLI / MCP 启动新会议与推卡", isOn: $settingsDraft.draftConfig.agentControlEnabled)

            Text("开启后本机持有 0600 Token 的 Agent（agy / Claude / Codex）可冷启动 App 并免弹窗开启新会议、停止录制及向刘海/侧边栏推送卡片（默认关闭，仍受「关闭 AI 外发」约束且保留审计记录与红灯录制提示）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("启用 URL Scheme 冷启即录 (meetingcopilot://)", isOn: $settingsDraft.draftConfig.launchToRecordURLSchemeEnabled)

            Text("默认关闭；开启后外部链接触发开录仍会弹出原生确认对话框，防止网页静默启动录音。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("示例：open \"meetingcopilot://start?mode=dual&title=TechReview\"")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        } header: {
            sectionHeader("可选：本地只读 HTTP MCP 与 URL Scheme", mode: .saveBuffered)
        }

        // Section D: Session-Scoped Second-Screen LAN Teleprompter
        Section {
            let activePort = coordinator.activeSecondScreenPort ?? coordinator.config.secondScreenPort
            let canStartSecondScreen = coordinator.currentSession != nil
                && settingsDraft.secondScreenPortValidationError == nil

            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.isSecondScreenRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(
                    coordinator.isSecondScreenRunning
                        ? "手机第二屏运行中（端口 \(String(activePort))）"
                        : "手机第二屏未开启（端口 \(settingsDraft.secondScreenPortInput)）"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(coordinator.isSecondScreenRunning ? "关闭第二屏" : "开启手机第二屏") {
                    coordinator.toggleSecondScreenServer(
                        portOverride: coordinator.isSecondScreenRunning ? nil : settingsDraft.parsedSecondScreenPort
                    )
                }
                .controlSize(.small)
                .disabled(!coordinator.isSecondScreenRunning && !canStartSecondScreen)
            }

            if !coordinator.isSecondScreenRunning && coordinator.currentSession == nil {
                Text("需先开始录制或打开一场会议后开启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if coordinator.isSecondScreenRunning && !coordinator.secondScreenPairingURL.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("局域网访问链接（端口 \(String(activePort))）")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        immediateEffectBadge
                    }
                    HStack(spacing: 6) {
                        Text(coordinator.secondScreenPairingURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button("复制链接") {
                            coordinator.copySecondScreenPairingURL()
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                        Button("刷新口令") {
                            coordinator.regenerateSecondScreenToken()
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                }
                .padding(8)
                .background(
                    Color.green.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("局域网提词端口")
                    Spacer()
                    TextField(
                        "47823",
                        text: Binding(
                            get: { settingsDraft.secondScreenPortInput },
                            set: { settingsDraft.updateSecondScreenPortInput($0) }
                        )
                    )
                    .frame(width: 90)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                }
                if let portErr = settingsDraft.secondScreenPortValidationError {
                    Text("⚠️ \(portErr)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Text("仅限可信局域网明文 HTTP 传输（无 HTTPS 加密），使用一次性随机令牌，关闭会话或退出 App 即销毁（0 MB 常驻）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            sectionHeader("会话级手机第二屏（局域网提词）", mode: .saveBuffered)
        }

        // Section E: Zero-Content MCP Read-Only Access Audit Log
        Section {
            Text("仅记录访问时间、来源客户端、传输方式与工具名，严格不记录转写正文、检索关键词与 Token（0600 权限，最多保留 100 条）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(
                    coordinator.recentMCPAuditEntries.isEmpty
                        ? "暂无 MCP 访问记录"
                        : "最近 \(String(min(coordinator.recentMCPAuditEntries.count, 10))) 条访问记录"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button("刷新") {
                    Task { await coordinator.refreshMCPAuditLog() }
                }
                .controlSize(.small)
                Button("清空") {
                    settingsDraft.showConfirmClearMCPAuditLog = true
                }
                .controlSize(.small)
                .disabled(coordinator.recentMCPAuditEntries.isEmpty)
                immediateEffectBadge
            }

            let visibleAuditEntries = Array(coordinator.recentMCPAuditEntries.prefix(10))
            if !visibleAuditEntries.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(visibleAuditEntries.enumerated()), id: \.offset) { _, entry in
                        HStack(spacing: 6) {
                            Text(Self.formatMCPAuditTimestamp(entry.timestamp))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .frame(width: 74, alignment: .leading)

                            Text("[\(entry.transport)]")
                                .font(.caption2.monospaced().weight(.medium))
                                .foregroundStyle(entry.transport == "stdio" ? Color.indigo : Color.blue)

                            let clientLabel = entry.clientName ?? "未知来源"
                            let clientColor: Color = entry.clientName == nil ? Color.secondary : Color.cyan
                            Text(clientLabel)
                                .font(.caption2.monospaced())
                                .foregroundStyle(clientColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(clientColor.opacity(0.12), in: Capsule())
                                .help(entry.clientName ?? "历史记录或未上报来源客户端")

                            Text(entry.toolName)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 4)

                            if let count = entry.resultCount {
                                Text("\(String(count)) 条")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }

                            Text(entry.status)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(Self.mcpAuditStatusColor(entry.status))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Self.mcpAuditStatusColor(entry.status).opacity(0.14),
                                    in: Capsule()
                                )
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            sectionHeader("近期 MCP 只读访问审计", mode: .liveApply)
        }
    }

    // MARK: - Tab 5: Storage & Privacy

    @ViewBuilder
    private var storageAndPrivacySections: some View {
        // Section A: Obsidian Vault Export
        Section {
            HStack(spacing: 6) {
                TextField("Obsidian Vault 目录路径", text: $settingsDraft.draftConfig.obsidianVaultPath, prompt: Text("~/Documents/md_document"))
                    .textFieldStyle(.roundedBorder)
                Button("选择…") {
                    coordinator.pickObsidianVaultDirectory()
                }
            }

            TextField("Vault 子目录", text: $settingsDraft.draftConfig.obsidianSubdirectory, prompt: Text("02_工作/07_会议纪要"))
                .textFieldStyle(.roundedBorder)

            Toggle("导出时附带原始转写文件（*_原始转写.md）", isOn: $settingsDraft.draftConfig.obsidianIncludeRawTranscript)
                .font(.caption)

            HStack {
                Button("导出当前会话至 Obsidian") {
                    Task {
                        await coordinator.exportCurrentSessionToObsidian(
                            vaultPathOverride: coordinator.settingsDraft.draftConfig.obsidianVaultPath,
                            subdirectoryOverride: coordinator.settingsDraft.draftConfig.obsidianSubdirectory
                        )
                    }
                }
                .disabled(coordinator.currentSession == nil)

                Spacer()
                Text("仅写纯 Markdown，绝不拷贝音频")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            sectionHeader("Obsidian Vault 归档（音文严格分离）", mode: .saveBuffered)
        }

        // Section B: Local Audio Retention & Independent Cloud Archive
        Section {
            HStack {
                Text("本机音频保留天数（仅会后/设置页提醒，绝不静默删档）")
                Spacer()
                Stepper(
                    "\(coordinator.settingsDraft.draftConfig.audioRetentionDays) 天",
                    value: $settingsDraft.draftConfig.audioRetentionDays,
                    in: 7...365
                )
                .onChange(of: coordinator.settingsDraft.draftConfig.audioRetentionDays) { _, newDays in
                    Task { await coordinator.refreshExpiredAudioCandidates(retentionDaysOverride: newDays) }
                }
            }

            HStack(spacing: 6) {
                TextField("独立音频云归档目录", text: $settingsDraft.draftConfig.cloudAudioArchivePath, prompt: Text("~/Library/Mobile Documents/.../MeetingAudioArchive"))
                    .textFieldStyle(.roundedBorder)
                Button("选择…") {
                    coordinator.pickCloudAudioArchiveDirectory()
                }
            }

            Text("⚠️ 硬隔离安全规则：音频云归档目录严禁与 Obsidian Vault 或本机 sessions 根重叠。")
                .font(.caption)
                .foregroundStyle(.orange)

            HStack(spacing: 8) {
                if coordinator.expiredAudioCandidates.isEmpty {
                    Text("当前无超过 \(coordinator.settingsDraft.draftConfig.audioRetentionDays) 天的到期音频")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("发现 \(coordinator.expiredAudioCandidates.count) 场到期音频（共 \(coordinator.formattedExpiredAudioSize)）")
                        .font(.caption)
                        .foregroundStyle(.cyan)
                }
                Spacer()
                Button("刷新扫描") {
                    Task {
                        await coordinator.refreshExpiredAudioCandidates(
                            retentionDaysOverride: coordinator.settingsDraft.draftConfig.audioRetentionDays
                        )
                    }
                }
                .controlSize(.small)
                .disabled(coordinator.isManagingAudioRetention)
            }

            if !coordinator.expiredAudioCandidates.isEmpty {
                HStack(spacing: 8) {
                    Button("清理音频（仅留文本）") {
                        Task {
                            await coordinator.cleanExpiredLocalAudio(
                                retentionDaysOverride: coordinator.settingsDraft.draftConfig.audioRetentionDays
                            )
                        }
                    }
                    .controlSize(.small)
                    .disabled(coordinator.isManagingAudioRetention)

                    Button("独立云归档后释放本机") {
                        Task {
                            await coordinator.archiveExpiredAudioToCloud(
                                retentionDaysOverride: coordinator.settingsDraft.draftConfig.audioRetentionDays,
                                archivePathOverride: coordinator.settingsDraft.draftConfig.cloudAudioArchivePath,
                                obsidianVaultPathOverride: coordinator.settingsDraft.draftConfig.obsidianVaultPath
                            )
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.isManagingAudioRetention || coordinator.settingsDraft.draftConfig.cloudAudioArchivePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            sectionHeader("\(coordinator.settingsDraft.draftConfig.audioRetentionDays) 天本机音频留存与独立云归档", mode: .saveBuffered)
        }

        // Section C: Privacy & Workbench Preferences (Immediate Live-Apply)
        Section {
            let toggleHUDHint = coordinator.hotKeyDisplayHint(for: HotKeyManager.Action.toggleHUD.rawValue)
            let stealthNotchLabel = toggleHUDHint.isEmpty
                ? "待命时完全隐匿刘海（隐藏两侧微耳，点物理刘海展开）"
                : "待命时完全隐匿刘海（隐藏两侧微耳，点物理刘海或 \(toggleHUDHint) 展开）"

            Toggle(
                "屏幕共享时隐藏窗口",
                isOn: Binding(
                    get: { coordinator.config.hideFromScreenSharing },
                    set: { coordinator.setHideFromScreenSharing($0) }
                )
            )
            Toggle(
                stealthNotchLabel,
                isOn: Binding(
                    get: { coordinator.config.stealthNotchWhenIdle },
                    set: { coordinator.setStealthNotchWhenIdle($0) }
                )
            )
            Toggle(
                "展开工作台时默认显示右侧 AI 侧边栏",
                isOn: Binding(
                    get: { coordinator.config.sidebarVisibleByDefault },
                    set: { coordinator.setSidebarVisibleByDefault($0) }
                )
            )
            Toggle(
                "默认使用浮窗模式（刘海胶囊 + 置顶浮窗）",
                isOn: Binding(
                    get: { coordinator.config.workbenchAlwaysOnTop },
                    set: { coordinator.setWorkbenchAlwaysOnTop($0) }
                )
            )
            Text("开启：浮窗模式（顶部刘海胶囊 + 置顶浮窗）；关闭：普通窗口模式（带原生红黄绿关闭/最小化/最大化标题栏，支持 ⌘Tab 与 Dock 最小化）。可随时在工作台右上角或按 ⌘⇧P 无损切换。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("工作台窗口不透明度")
                    Spacer()
                    Text("\(String(Int((coordinator.workbenchOpacity * 100).rounded())))%")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: Binding(
                        get: { coordinator.workbenchOpacity },
                        set: { coordinator.setWorkbenchOpacity($0) }
                    ),
                    in: AppConfig.workbenchOpacityRange
                )

                HStack(spacing: 6) {
                    ForEach([0.60, 0.80, 1.0], id: \.self) { preset in
                        let presetPercent = Int((preset * 100).rounded())
                        let isSelected = abs(coordinator.workbenchOpacity - preset) < 0.02
                        Button("\(String(presetPercent))%") {
                            coordinator.setWorkbenchOpacity(preset)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                        .tint(isSelected ? .accentColor : .secondary)
                    }
                    Spacer()
                    Text("支持 45%–100%，调整后即时生效并自动保存")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            sectionHeader("隐私与工作台偏好", mode: .liveApply)
        }

        // Section D: Custom Global HotKeys & In-Window Shortcuts (Immediate Live-Apply)
        Section {
            if !coordinator.failedHotKeys.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text("以下全局热键存在系统或应用冲突：\(coordinator.failedHotKeys.joined(separator: "、"))。可点击右侧按钮重新录制组合键，或通过菜单栏图标操作。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("全局热键（任意应用前台可用 · 点击快捷键按钮后按下新组合键）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(HotKeyManager.Action.allCases) { action in
                    hotKeyRecorderRow(for: action)
                }

                HStack {
                    Text("至少需要包含一个修饰键（⌘ / ⌥ / ⌃ / ⇧），按 Esc 取消录制。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("全部恢复默认") {
                        coordinator.resetAllHotKeyBindings()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .disabled(!coordinator.hasCustomHotKeyBindings)
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 2)
            .onDisappear {
                coordinator.cancelRecordingHotKey()
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("窗口内快捷键（应用处于前台时可用）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                hotkeyReferenceRow(keys: "⌘⇧P", description: "置顶浮窗 ↔ 普通窗口切换")
                hotkeyReferenceRow(keys: "⌘⇧F", description: "工作台 ↔ 沉浸最大化切换")
                hotkeyReferenceRow(keys: "⌘F", description: "搜索当前会议逐字稿")
                hotkeyReferenceRow(keys: "⌘N", description: "新建会议草稿")
                hotkeyReferenceRow(keys: "⌘,", description: "打开偏好设置")
                hotkeyReferenceRow(keys: "⌘S", description: "保存并应用设置（在偏好设置窗口内）")
                hotkeyReferenceRow(keys: "⌘W", description: "关闭当前窗口")
            }
            .padding(.vertical, 2)
        } header: {
            sectionHeader("全局热键与快捷键", mode: .liveApply)
        }
    }

    // MARK: - HotKey Recorder Row & Section Header Helpers

    private enum SectionPersistenceMode {
        case liveApply
        case saveBuffered
    }

    private func sectionHeader(_ title: String, mode: SectionPersistenceMode) -> some View {
        HStack(spacing: 6) {
            Text(title)
            switch mode {
            case .liveApply:
                Text("即时生效")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.green.opacity(0.12), in: Capsule())
            case .saveBuffered:
                Text("需保存生效")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }
        }
    }

    private func hotKeyRecorderRow(for action: HotKeyManager.Action) -> some View {
        let binding = coordinator.effectiveHotKeyBinding(for: action.rawValue)
        let isRecording = coordinator.recordingHotKeyActionId == action.rawValue
        let hasConflict = coordinator.failedHotKeyByActionId[action.rawValue] != nil
        let isDefault = (binding == action.defaultBinding)

        return HStack(spacing: 8) {
            Toggle(
                "",
                isOn: Binding(
                    get: { binding.isEnabled },
                    set: { coordinator.toggleHotKeyEnabled(actionId: action.rawValue, isEnabled: $0) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .help(binding.isEnabled ? "点击禁用此全局热键" : "点击启用此全局热键")

            Text(action.displayName)
                .font(.caption)
                .foregroundStyle(binding.isEnabled ? .primary : .secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if hasConflict && binding.isEnabled {
                Text("冲突")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.red.opacity(0.14), in: Capsule())
                    .help("快捷键 \(binding.displayString) 与系统或其他应用冲突，请点击按钮重新录制")
            }

            Button {
                coordinator.startRecordingHotKey(actionId: action.rawValue)
            } label: {
                Text(
                    isRecording
                        ? "按下组合键 (Esc 取消)"
                        : (binding.isEnabled ? binding.displayString : "已禁用")
                )
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(
                    isRecording
                        ? Color.accentColor
                        : (hasConflict && binding.isEnabled ? Color.red : (binding.isEnabled ? Color.primary : Color.secondary))
                )
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .frame(minWidth: isRecording ? 132 : 76)
                .background(
                    isRecording
                        ? Color.accentColor.opacity(0.16)
                        : (hasConflict && binding.isEnabled ? Color.red.opacity(0.10) : Color.secondary.opacity(0.14)),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isRecording
                                ? Color.accentColor
                                : (hasConflict && binding.isEnabled ? Color.red.opacity(0.65) : Color.clear),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .help(isRecording ? "按下新组合键完成录制，或按 Esc 取消" : "点击后按下新组合键以自定义快捷键")

            Button("恢复默认") {
                coordinator.resetHotKeyBinding(actionId: action.rawValue)
            }
            .controlSize(.mini)
            .buttonStyle(.bordered)
            .disabled(isDefault)
            .opacity(isDefault ? 0.45 : 1.0)
        }
    }

    // MARK: - Helpers

    private var immediateEffectBadge: some View {
        Text("即时生效")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    private var screenCapturePermissionBadge: some View {
        let authorized = settingsDraft.isScreenCaptureAuthorized
        let label = authorized ? "已授权" : "未授权"
        let color: Color = authorized ? .green : .orange
        let icon = authorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"

        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(label)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }

    private static func toastColor(for severity: ToastSeverity) -> Color {
        switch severity {
        case .success:
            return .green
        case .info:
            return .accentColor
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }

    private static func healthMessageColor(_ status: String) -> Color {
        if status.hasPrefix("✅") {
            return .green
        }
        if status.hasPrefix("❌") {
            return .red
        }
        if status.hasPrefix("⚠️") {
            return .orange
        }
        return .secondary
    }

    private var calendarAccessBadge: some View {
        let isExternalOnly = coordinator.config.calendarPrefillSource == .externalCommand
        let (label, color, icon): (String, Color, String) = {
            if isExternalOnly {
                let configured = !coordinator.config.externalCalendarCommand
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return configured
                    ? ("外部日程命令：已配置", .green, "checkmark.circle.fill")
                    : ("外部日程命令：未配置", .orange, "questionmark.circle.fill")
            }
            switch coordinator.calendarAccessState {
            case .authorized:
                return ("日历权限：已授权", .green, "checkmark.circle.fill")
            case .notDetermined:
                return ("日历权限：未询问", .orange, "questionmark.circle.fill")
            case .denied:
                return ("日历权限：已拒绝 / 受限", .red, "xmark.circle.fill")
            }
        }()

        return HStack(spacing: 5) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
        }
    }

    private var micPermissionBadge: some View {
        let (label, color, icon): (String, Color, String) = {
            switch coordinator.micAuthorizationStatus {
            case .authorized:
                return ("已授权", .green, "checkmark.circle.fill")
            case .notDetermined:
                return ("未询问", .orange, "questionmark.circle.fill")
            case .denied:
                return ("已拒绝", .red, "xmark.circle.fill")
            case .restricted:
                return ("受限", .red, "lock.circle.fill")
            @unknown default:
                let fallback = coordinator.micPermissionStatusText.isEmpty ? "检查中" : coordinator.micPermissionStatusText
                return (fallback, .secondary, "circle.dotted")
            }
        }()

        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(label)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }

    private func microphoneDeviceLabel(_ device: AudioInputDeviceInfo) -> String {
        var suffixes: [String] = []
        if device.isDefault {
            suffixes.append("[默认]")
        }
        if device.isLikelyVirtualOrRemote {
            suffixes.append("[虚拟/远端]")
        }
        guard !suffixes.isEmpty else { return device.name }
        return "\(device.name) \(suffixes.joined(separator: " "))"
    }

    @MainActor
    private static let auditTimeOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    @MainActor
    private static let auditMonthDayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    @MainActor
    private static func formatMCPAuditTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return auditTimeOnlyFormatter.string(from: date)
        }
        return auditMonthDayTimeFormatter.string(from: date)
    }

    @ViewBuilder
    private func openAIModelRow(
        label: String,
        hint: String,
        prompt: String,
        text: Binding<String>,
        allowClear: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                TextField(label, text: text, prompt: Text(prompt))
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: text.wrappedValue) { _, _ in
                        coordinator.clearOpenAIHealthCheckMessage()
                    }

                Menu {
                    if allowClear {
                        Button("留空（沿用默认模型）") {
                            text.wrappedValue = ""
                        }
                        if !coordinator.openAIAvailableModels.isEmpty {
                            Divider()
                        }
                    }
                    if coordinator.openAIAvailableModels.isEmpty {
                        Button("拉取可用模型列表…") {
                            Task { await coordinator.fetchOpenAIAvailableModels() }
                        }
                    } else {
                        ForEach(coordinator.openAIAvailableModels, id: \.self) { modelID in
                            Button {
                                text.wrappedValue = modelID
                            } label: {
                                if text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) == modelID {
                                    Label(modelID, systemImage: "checkmark")
                                } else {
                                    Text(modelID)
                                }
                            }
                        }
                        Divider()
                        Button("刷新模型列表") {
                            Task { await coordinator.fetchOpenAIAvailableModels() }
                        }
                    }
                } label: {
                    Text("选择")
                        .font(.caption)
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .disabled(
                    coordinator.isFetchingOpenAIModels
                        || coordinator.settingsDraft.draftConfig.openAICompatBaseURL
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private static func mcpAuditStatusColor(_ status: String) -> Color {
        switch status {
        case "ok":
            return .green
        case "blocked":
            return .orange
        default:
            return .red
        }
    }
}
