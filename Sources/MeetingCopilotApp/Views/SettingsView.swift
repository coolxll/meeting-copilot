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
        .onAppear {
            Task { await coordinator.onSettingsOpened() }
        }
    }

    // MARK: - Left Category Sidebar

    private var categorySidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("偏好设置")
                .font(.headline)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 8)

            VStack(spacing: 3) {
                ForEach(MeetingCoordinator.SettingsTab.allCases) { tab in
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
        let badgeColor = sidebarBadgeColor(for: tab)

        return Button {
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

                if let badgeColor {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 6.5, height: 6.5)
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

    private func sidebarBadgeColor(for tab: MeetingCoordinator.SettingsTab) -> Color? {
        switch tab {
        case .audioAndASR:
            if !coordinator.isMicrophoneReady || coordinator.isActiveMicrophoneLikelyVirtualOrRemote {
                return .orange
            }
            return nil
        case .aiSidebar:
            if !coordinator.isAnyAIEngineReady {
                return .orange
            }
            return nil
        case .storageAndPrivacy:
            if !coordinator.expiredAudioCandidates.isEmpty {
                return .cyan
            }
            return nil
        case .contextAndTerms, .workspaceAndAgent:
            return nil
        }
    }

    private var sidebarFooterSummary: some View {
        let coreReady = coordinator.isMicrophoneReady
            && !coordinator.isActiveMicrophoneLikelyVirtualOrRemote
            && coordinator.isAnyAIEngineReady
            && coordinator.isRealtimeASRConfigured
        let bundleVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let appVersion: String = {
            guard let bundleVersion, !bundleVersion.isEmpty, bundleVersion != "0.1.0", bundleVersion != "__VERSION__" else {
                return "1.7"
            }
            return bundleVersion
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(coreReady ? Color.green : Color.orange)
                    .frame(width: 6.5, height: 6.5)
                Text(coreReady ? "核心配置已就绪" : "尚有待检查项")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(coreReady ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
            Text("Meeting Copilot v\(appVersion)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
        }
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
        return HStack(spacing: 10) {
            Image(systemName: tab.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(tab.title)
                    .font(.headline)
                Text(tab.subtitle)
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
                    .foregroundStyle(toast.contains("失败") || toast.contains("拦截") || toast.contains("拒绝") ? .orange : .green)
                    .lineLimit(2)
            } else if hasUnsaved {
                Text("有未保存的更改，点击「保存设置」生效")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                Text("更改将在点击「保存设置」后写入本机配置与 Keychain")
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
            Button("保存设置") {
                Task { await coordinator.saveSettings() }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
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
        // Section A: Microphone Permission, Device Selection & Live Mic Tester
        Section("麦克风与采集测试") {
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

                Text("提示：若列表含虚拟声卡/iPhone 麦，建议明确固定内置或耳机麦；若重打包后无信号，可运行 ./scripts/setup-signing.sh 创建固定签名证书或在系统设置重开麦克风权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        // Section B: System Audio & Recording Parameters
        Section("系统音频与录制参数") {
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

            Picker("外放 Echo Guard", selection: $settingsDraft.draftConfig.echoGuardMode) {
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
        }

        // Section C: Realtime ASR Streaming & ASR Hub
        Section("实时转写引擎（听悟云流式 / 自控 asr-hub）") {
            Picker("实时语音转写后端", selection: $settingsDraft.draftConfig.asrStreamingBackend) {
                ForEach(RealtimeASRBackendKind.allCases) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }

            if coordinator.settingsDraft.draftConfig.asrStreamingBackend == .tingwuQianwen {
                Picker("票据控制面来源", selection: $settingsDraft.draftConfig.tingwuTicketSource) {
                    ForEach(TingwuTicketSourceKind.allCases) { source in
                        Text(source.displayName).tag(source)
                    }
                }

                let qianwenReady = coordinator.bridgeStatus.isConnected && coordinator.bridgeStatus.isQianwenRecordLoggedIn
                HStack(spacing: 8) {
                    Circle()
                        .fill(qianwenReady ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(qianwenReady ? "伴侣插件千问已登录" : "需在插件登录千问或使用 opencli")
                        .font(.caption)
                        .foregroundStyle(qianwenReady ? .green : .orange)
                }

                Text("千问听悟链路会将音频/纪要暂存于个人千问空间；开启「本场关闭 AI 外发」或插件离线时自动回落自控 asr-hub。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if coordinator.settingsDraft.draftConfig.asrStreamingBackend == .tingwuOpenAPI {
                SecureField(
                    coordinator.settingsDraft.tingwuOfficialJoinURLLoadFailed
                        ? "Keychain 读取失败（重新输入以覆盖）"
                        : "官方听悟 MeetingJoinUrl（存 macOS Keychain：tingwu.official_join_url）",
                    text: Binding(
                        get: { coordinator.settingsDraft.tingwuOfficialJoinURLInput },
                        set: { newValue in
                            coordinator.settingsDraft.tingwuOfficialJoinURLInput = newValue
                            coordinator.settingsDraft.tingwuOfficialJoinURLModified = true
                        }
                    ),
                    prompt: Text("wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1?...")
                )
                .textFieldStyle(.roundedBorder)

                if coordinator.settingsDraft.tingwuOfficialJoinURLLoadFailed && !coordinator.settingsDraft.tingwuOfficialJoinURLModified {
                    Text("⚠️ 无法读取 Keychain 中已存官方听悟 MeetingJoinUrl；未编辑此栏时保存不会覆盖原值。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Text("支持单个 ws:// 或 wss:// Join URL（存 macOS Keychain，不写入 config.json）；双轨录制时也可用逗号或换行分别指定「对方 / 我」两条独立流，连接异常时自动回落 asr-hub。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            if coordinator.settingsDraft.draftConfig.asrStreamingBackend != .asrHub {
                Text("自控 asr-hub 回落网关配置（隐私关闭外发 / 云流式异常时无缝接管）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("Base URL", text: $settingsDraft.draftConfig.asrBaseURL, prompt: Text("http://127.0.0.1:8765"))
                .textFieldStyle(.roundedBorder)

            Picker("Provider / Model", selection: $settingsDraft.draftConfig.asrProvider) {
                ForEach(AppConfig.availableASRProviders, id: \.self) { provider in
                    Text(provider).tag(provider)
                }
            }

            SecureField(
                coordinator.settingsDraft.asrTokenLoadFailed ? "Keychain 读取失败（重新输入以覆盖）" : "Bearer Token（可选，存 macOS Keychain）",
                text: Binding(
                    get: { coordinator.settingsDraft.asrTokenInput },
                    set: { newValue in
                        coordinator.settingsDraft.asrTokenInput = newValue
                        coordinator.settingsDraft.asrTokenModified = true
                    }
                )
            )
            .textFieldStyle(.roundedBorder)

            if coordinator.settingsDraft.asrTokenLoadFailed && !coordinator.settingsDraft.asrTokenModified {
                Text("⚠️ 无法读取 Keychain 中已存 Token；未编辑此栏时保存不会覆盖原 Token。")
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
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    // MARK: - Tab 2: AI Sidebar & Chrome Companion Bridge

    @ViewBuilder
    private var aiSidebarSections: some View {
        // Section A: Lightweight OpenAI-Compatible API
        Section("轻量 OpenAI-Compatible API") {
            TextField("API Base URL", text: $settingsDraft.draftConfig.openAICompatBaseURL, prompt: Text("https://api.deepseek.com/v1"))
                .textFieldStyle(.roundedBorder)

            if coordinator.settingsDraft.isNonLoopbackInsecureOpenAIURL {
                VStack(alignment: .leading, spacing: 4) {
                    Text("⚠️ 安全提示：检测到非本机明文 http:// 地址，API Key 与逐字稿可能明文传输。建议改用 https://，仅在受信内网时开启下方允许项。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Toggle("允许非本机明文 HTTP Base URL（不推荐）", isOn: $settingsDraft.draftConfig.allowInsecureOpenAIHTTP)
                        .font(.caption)
                }
            } else {
                Toggle("允许非本机明文 HTTP Base URL", isOn: $settingsDraft.draftConfig.allowInsecureOpenAIHTTP)
            }

            TextField("主模型 Model", text: $settingsDraft.draftConfig.openAICompatModel, prompt: Text("deepseek-chat"))
                .textFieldStyle(.roundedBorder)

            TextField("快通道模型（可选，留空沿用主模型）", text: $settingsDraft.draftConfig.openAICompatFastModel, prompt: Text("deepseek-chat"))
                .textFieldStyle(.roundedBorder)

            TextField("慢通道模型（可选，留空沿用主模型）", text: $settingsDraft.draftConfig.openAICompatSlowModel, prompt: Text("deepseek-chat"))
                .textFieldStyle(.roundedBorder)

            SecureField(
                coordinator.settingsDraft.openAIAPIKeyLoadFailed ? "Keychain 读取失败（重新输入以覆盖）" : "API Key（存 macOS Keychain：llm.openai_compatible.api_key）",
                text: Binding(
                    get: { coordinator.settingsDraft.openAIAPIKeyInput },
                    set: { newValue in
                        coordinator.settingsDraft.openAIAPIKeyInput = newValue
                        coordinator.settingsDraft.openAIAPIKeyModified = true
                    }
                )
            )
            .textFieldStyle(.roundedBorder)

            if coordinator.settingsDraft.openAIAPIKeyLoadFailed && !coordinator.settingsDraft.openAIAPIKeyModified {
                Text("⚠️ 无法读取 Keychain 中已存 API Key；未编辑此栏时保存不会覆盖原 Key。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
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

                if let status = coordinator.openAIHealthCheckMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(status.hasPrefix("✅") ? .green : .orange)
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
        }

        // Section B: Live In-Meeting AI Advisor Preferences (v1.6)
        Section("实时会中 AI 参谋（场景 · 立场 · 介入度 · 提问点名）") {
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
        }

        // Section C: Built-in & Custom `/` Tactical Slash Recipes
        Section("内建 & 自定义 / 参谋快令") {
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
                        }
                        .padding(8)
                        .background(
                            Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    }
                }
            }
        }

        // Section D: Fast & Slow Dual-Lane Sidebar Strategy
        Section("快慢双通道侧边栏策略") {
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
                Text("提示：侧边栏通道已选择网页模型，需保持 P1B Chrome 伴侣插件已连接且对应网页已登录；未连接或未登录时将每轮自动回落轻量 API（连续 3 次失败后本场切回 API）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if (coordinator.settingsDraft.draftConfig.fastLaneChannel == .localCLI
                || coordinator.settingsDraft.draftConfig.slowLaneChannel == .localCLI)
                && !coordinator.settingsDraft.isDraftLocalCLIAvailable {
                Text("提示：侧边栏通道已选择本地 CLI 引擎，但当前尚未检测到 \(coordinator.settingsDraft.draftConfig.localCLIAgent.cliBinary)；请在下方点击「检测本地 CLI」或在终端确认已安装登录（不可用时将尝试回落轻量 API）。")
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

            Text("面试 / 线下模式默认关闭慢通道，会中可在右侧栏点击「注意雷达」按场次一键开启。严格执行 NO_INSIGHT 静默门控与整场去重；连续 3 次 API 失败自动暂停 60s；收起态仅新增「注意」卡时轻亮 💡。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Section C: Native Local CLI Engine (Milestone A)
        Section("本地 CLI 引擎（免 Chrome / 免额外 API Key）") {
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
                        .foregroundStyle(status.hasPrefix("✅") ? .green : .orange)
                        .lineLimit(2)
                } else {
                    Text(coordinator.settingsDraft.isDraftLocalCLIAvailable
                         ? "已检测到 \(coordinator.settingsDraft.draftConfig.localCLIAgent.displayName)（\(coordinator.settingsDraft.draftConfig.localCLIAgent.cliBinary)）"
                         : "未检测到 \(coordinator.settingsDraft.draftConfig.localCLIAgent.cliBinary)（可点击检测验证）")
                        .font(.caption)
                        .foregroundStyle(coordinator.settingsDraft.isDraftLocalCLIAvailable ? Color.secondary : Color.orange)
                }
            }

            Text("推荐：快通道用轻量 API（低延迟高频），慢通道 / 划句问答 / 终稿纪要选「本地 CLI 引擎」直复用本机订阅额度，完全不依赖 Chrome 扩展。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Section D: Chrome Companion Bridge (P1B)
        Section("Chrome 伴侣插件桥接（P1B）") {
            Toggle("随主端启动本地 WebSocket Bridge (127.0.0.1)", isOn: $settingsDraft.draftConfig.bridgeEnabled)

            HStack {
                Text("Bridge 端口")
                Spacer()
                TextField(
                    "47822",
                    value: $settingsDraft.draftConfig.bridgePort,
                    format: .number.grouping(.never)
                )
                .frame(width: 90)
                .textFieldStyle(.roundedBorder)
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
                    Task { await coordinator.regenerateBridgePairingToken() }
                }
                .controlSize(.small)
            }

            TextField(
                "已配对扩展 ID（Origin 白名单，chrome://extensions 中查看）",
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
                        Text("确认这是你加载的 Meeting Copilot 伴侣插件后，点击右侧一键信任。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("信任并填入该扩展 ID") {
                        Task { await coordinator.trustRejectedExtensionId() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }

        // Section G: Global Tactical Hotkey Reference
        Section("全局战术热键一览") {
            VStack(alignment: .leading, spacing: 6) {
                hotkeyReferenceRow(keys: "⌥Space", description: "展开 / 收起工作台与顶部刘海胶囊")
                hotkeyReferenceRow(keys: "⌥B", description: "快速打红旗微书签")
                hotkeyReferenceRow(keys: "⌥↩", description: "一键「怎么回」（基于近 90 秒速出 3 条口播提纲）")
                hotkeyReferenceRow(keys: "⌥/", description: "展开并聚焦参谋输入框（扩写想法或输入 / 快令）")
                hotkeyReferenceRow(keys: "⌥⇧S", description: "按需抓取当前屏幕本地 OCR 上下文入参")
                hotkeyReferenceRow(keys: "⌥M", description: "鼠标穿透提词模式（浮窗不挡下方点击）")
                hotkeyReferenceRow(keys: "⌘⇧P", description: "置顶浮窗 ↔ 标准 macOS 窗口切换")
            }
            .padding(.vertical, 2)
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
        Section("专有词表与 ASR 谐音纠偏（Domain Glossary）") {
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
        }

        // Section B: Pre-Meeting Context & Mounted Files
        Section("会前资料与默认挂载文件") {
            VStack(alignment: .leading, spacing: 6) {
                Text("默认会前补充说明（Bootstrap）")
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
                    Text("会前挂载本地纯文本 / Markdown 文件")
                        .font(.subheadline)
                    Spacer()
                    Button("添加文件…") {
                        coordinator.pickContextFiles()
                    }
                    .controlSize(.small)
                }

                if coordinator.activeContextFiles.isEmpty {
                    Text("未挂载文件（支持 .md / .txt / 源码，纯文本安全读取，零录屏权限）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.activeContextFiles, id: \.self) { filePath in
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
                                coordinator.removeContextFile(filePath)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }

        // Section C: Zero-Daemon Launch-Time Calendar Prefill (EventKit)
        Section("启动日历预填（零常驻 EventKit）") {
            HStack(spacing: 8) {
                calendarAccessBadge
                Spacer()
                Button("授权并刷新当前日程") {
                    coordinator.refreshCalendarPrefill(requestPermission: true)
                }
                .controlSize(.small)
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

            Text("零后台定时器与常驻进程：仅在启动已授权或手动点击刷新时按需读取 macOS 日历，用于一键预填会议标题与发言人改名快选。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Section D: Cross-Meeting Known Terms (`known_terms.json`)
        Section("已掌握术语表（known_terms.json · 跨会议不再解释）") {
            if coordinator.knownTerms.isEmpty {
                Text("暂无忽略术语。在右侧栏「概念」卡片点击「不再解释」即可加入此表，后续会议自动跳过。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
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
                            .help("从已掌握术语表中移除")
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
        }
    }

    // MARK: - Tab 4: Workspace & Terminal Agent

    @ViewBuilder
    private var workspaceAndAgentSections: some View {
        // Section A: Local Workspace & Terminal Agent Handoff
        Section("本地工作区与终端 Agent 直抛") {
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
                        coordinator.pickBoundDirectories()
                    }
                    .controlSize(.small)
                }

                if coordinator.activeBoundDirs.isEmpty {
                    Text("未绑定目录（不绑定也可正常问答；绑定后直抛 agy/终端 Agent 自动切入对应仓库）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(coordinator.activeBoundDirs.enumerated()), id: \.element) { idx, dirPath in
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
                                    coordinator.promoteBoundDirectoryToPrimary(dirPath)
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
                                coordinator.removeBoundDirectory(dirPath)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }

        // Section B: Recommended Zero-Port stdio MCP ("回眸 MCP")
        Section("回眸 MCP · 零端口 stdio 接入（推荐）") {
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
        }

        // Section C: Optional Local HTTP MCP & URL Scheme
        Section("可选：本地只读 HTTP MCP 与 URL Scheme") {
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
                        ? "HTTP MCP 运行中 (http://127.0.0.1:\(String(coordinator.config.mcpPort))/mcp)"
                        : "HTTP MCP 未运行（零本地端口监听）"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack {
                Text("HTTP MCP 端口")
                Spacer()
                TextField(
                    "47821",
                    value: $settingsDraft.draftConfig.mcpPort,
                    format: .number.grouping(.never)
                )
                .frame(width: 90)
                .textFieldStyle(.roundedBorder)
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
                    Task { await coordinator.regenerateMCPAuthToken() }
                }
                .controlSize(.small)
            }

            Text("本机 CLI/Agent 可读取 ~/Library/Application Support/MeetingCopilot/mcp_token（0600 权限）传入 Authorization: Bearer")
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
        }

        // Section D: Session-Scoped Second-Screen LAN Teleprompter (v1.7)
        Section("会话级手机第二屏（局域网提词）") {
            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.isSecondScreenRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(
                    coordinator.isSecondScreenRunning
                        ? "手机第二屏运行中（端口 \(String(coordinator.config.secondScreenPort))）"
                        : "手机第二屏未开启（默认端口 \(String(settingsDraft.draftConfig.secondScreenPort))）"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(coordinator.isSecondScreenRunning ? "关闭第二屏" : "开启手机第二屏") {
                    coordinator.toggleSecondScreenServer()
                }
                .controlSize(.small)
                if coordinator.isSecondScreenRunning && !coordinator.secondScreenPairingURL.isEmpty {
                    Button("复制链接") {
                        coordinator.copySecondScreenPairingURL()
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                Text("局域网提词端口")
                Spacer()
                TextField(
                    "47823",
                    value: $settingsDraft.draftConfig.secondScreenPort,
                    format: .number.grouping(.never)
                )
                .frame(width: 90)
                .textFieldStyle(.roundedBorder)
            }

            Text("仅限可信局域网明文 HTTP 传输（无 HTTPS 加密），使用一次性随机令牌，关闭会话或退出 App 即销毁（0 MB 常驻）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Section E: Zero-Content MCP Read-Only Access Audit Log
        Section("近期 MCP 只读访问审计") {
            Text("仅记录访问时间、传输方式与工具名，严格不记录转写正文、检索关键词与 Token（0600 权限，最多保留 100 条）。")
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
                    Task { await coordinator.clearMCPAuditLog() }
                }
                .controlSize(.small)
                .disabled(coordinator.recentMCPAuditEntries.isEmpty)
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
        }
    }

    // MARK: - Tab 5: Storage & Privacy

    @ViewBuilder
    private var storageAndPrivacySections: some View {
        // Section A: Obsidian Vault Export
        Section("Obsidian Vault 归档（音文严格分离）") {
            TextField("Obsidian Vault 目录路径", text: $settingsDraft.draftConfig.obsidianVaultPath, prompt: Text("~/Documents/md_document"))
                .textFieldStyle(.roundedBorder)

            TextField("Vault 子目录", text: $settingsDraft.draftConfig.obsidianSubdirectory, prompt: Text("Meetings"))
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("原子导出当前会话至 Obsidian") {
                    Task { await coordinator.exportCurrentSessionToObsidian() }
                }
                .disabled(coordinator.currentSession == nil)

                Spacer()
                Text("仅写纯 Markdown，绝不拷贝音频")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        // Section B: 30-Day Local Audio Retention & Independent Cloud Archive
        Section("30 天本机音频留存与独立云归档") {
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
                                archivePathOverride: coordinator.settingsDraft.draftConfig.cloudAudioArchivePath
                            )
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.isManagingAudioRetention || coordinator.settingsDraft.draftConfig.cloudAudioArchivePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }

        // Section C: Privacy & Workbench Preferences
        Section("隐私与工作台偏好") {
            Toggle("屏幕共享隐藏窗口（基础 sharingType = .none）", isOn: $settingsDraft.draftConfig.hideFromScreenSharing)
            Toggle("待命时完全隐匿刘海（隐藏两侧微耳，点物理刘海或 ⌥Space 展开）", isOn: $settingsDraft.draftConfig.stealthNotchWhenIdle)
            Toggle("展开工作台时默认显示右侧 AI 侧边栏", isOn: $settingsDraft.draftConfig.sidebarVisibleByDefault)
            Toggle("默认使用浮窗模式（刘海胶囊 + 置顶浮窗）", isOn: $settingsDraft.draftConfig.workbenchAlwaysOnTop)
            Text("开启：浮窗模式（顶部刘海胶囊 + 置顶浮窗）；关闭：普通窗口模式（带原生红黄绿关闭/最小化/最大化标题栏，支持 ⌘Tab 与 Dock 最小化）。可随时在工作台右上角或按 ⌘⇧P 无损切换。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("工作台窗口不透明度（实时预览）")
                    Spacer()
                    Text("\(String(Int((settingsDraft.draftConfig.workbenchOpacity * 100).rounded())))%")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: $settingsDraft.draftConfig.workbenchOpacity,
                    in: AppConfig.workbenchOpacityRange
                )
                .onChange(of: settingsDraft.draftConfig.workbenchOpacity) { _, newValue in
                    if abs(coordinator.workbenchOpacity - newValue) > 0.001 {
                        coordinator.setWorkbenchOpacity(newValue)
                    }
                }

                HStack(spacing: 6) {
                    ForEach([0.60, 0.80, 1.0], id: \.self) { preset in
                        let presetPercent = Int((preset * 100).rounded())
                        let isSelected = abs(settingsDraft.draftConfig.workbenchOpacity - preset) < 0.02
                        Button("\(String(presetPercent))%") {
                            settingsDraft.draftConfig.workbenchOpacity = preset
                            coordinator.setWorkbenchOpacity(preset)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                        .tint(isSelected ? .accentColor : .secondary)
                    }
                    Spacer()
                    Text("支持 45%–100%，可搭配 ⌥M 鼠标穿透提词")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers

    private var calendarAccessBadge: some View {
        let (label, color, icon): (String, Color, String) = {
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
