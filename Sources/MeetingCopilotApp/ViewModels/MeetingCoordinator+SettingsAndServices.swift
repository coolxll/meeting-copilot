import AppKit
import Carbon.HIToolbox
import Foundation
import MeetingCopilotCore

extension MeetingCoordinator {
    public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
        case audioAndASR = "audio_asr"
        case aiSidebar = "ai_sidebar"
        case contextAndTerms = "context_terms"
        case workspaceAndAgent = "workspace_agent"
        case storageAndPrivacy = "storage_privacy"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .audioAndASR: return "音频与转写"
            case .aiSidebar: return "AI 引擎与卡片"
            case .contextAndTerms: return "词表与上下文"
            case .workspaceAndAgent: return "工作区与 Agent"
            case .storageAndPrivacy: return "存储与隐私"
            }
        }

        public var icon: String {
            switch self {
            case .audioAndASR: return "mic.fill"
            case .aiSidebar: return "sparkles"
            case .contextAndTerms: return "book.closed.fill"
            case .workspaceAndAgent: return "terminal.fill"
            case .storageAndPrivacy: return "externaldrive.fill"
            }
        }

        public var subtitle: String {
            switch self {
            case .audioAndASR:
                return "麦克风与系统录音权限、采集设备测试及实时语音转写"
            case .aiSidebar:
                return "AI 模型连接（API / 本地 CLI / Chrome 插件）、实时参谋与快慢通道"
            case .contextAndTerms:
                return "领域术语纠偏、会前参考资料、日历预填与已掌握术语"
            case .workspaceAndAgent:
                return "本地项目目录、终端 Agent 直抛、只读 MCP、手机第二屏与 URL Scheme"
            case .storageAndPrivacy:
                return "Obsidian 归档、本机音频留存、隐私浮窗与快捷键"
            }
        }
    }

    /// Backwards-compatible draft accessors forwarding to `settingsDraft`.
    public var asrTokenInput: String {
        get { settingsDraft.asrTokenInput }
        set { settingsDraft.asrTokenInput = newValue }
    }

    public var asrTokenLoadFailed: Bool {
        settingsDraft.asrTokenLoadFailed
    }

    public var asrTokenModified: Bool {
        get { settingsDraft.asrTokenModified }
        set { settingsDraft.asrTokenModified = newValue }
    }

    public var openAIAPIKeyInput: String {
        get { settingsDraft.openAIAPIKeyInput }
        set { settingsDraft.openAIAPIKeyInput = newValue }
    }

    public var openAIAPIKeyLoadFailed: Bool {
        settingsDraft.openAIAPIKeyLoadFailed
    }

    public var openAIAPIKeyModified: Bool {
        get { settingsDraft.openAIAPIKeyModified }
        set { settingsDraft.openAIAPIKeyModified = newValue }
    }

    public var tingwuOfficialJoinURLInput: String {
        get { settingsDraft.tingwuOfficialJoinURLInput }
        set { settingsDraft.tingwuOfficialJoinURLInput = newValue }
    }

    public var tingwuOfficialJoinURLModified: Bool {
        get { settingsDraft.tingwuOfficialJoinURLModified }
        set { settingsDraft.tingwuOfficialJoinURLModified = newValue }
    }

    public var tingwuOfficialJoinURLLoadFailed: Bool {
        get { settingsDraft.tingwuOfficialJoinURLLoadFailed }
        set { settingsDraft.tingwuOfficialJoinURLLoadFailed = newValue }
    }

    /// Invoked whenever Settings opens (both initial open and subsequent reopen).
    public func onSettingsOpened() async {
        guard !settingsDraft.isOpeningSettings else { return }
        settingsDraft.isOpeningSettings = true
        defer { settingsDraft.isOpeningSettings = false }

        let alreadyOpenWithDirtyDraft = settingsDraft.isSettingsWindowOpen
            && settingsDraft.hasUnsavedChanges(comparedTo: config)
        settingsDraft.isSettingsWindowOpen = true

        disableClickThroughMode()
        calendarAccessState = effectiveCalendarService.currentAuthorizationState()
        settingsDraft.refreshScreenCaptureAccess()
        refreshOpenCLIAvailability()
        await loadOrMigrateTingwuOfficialJoinURL()
        rebuildLocalCLIBackend()

        if !alreadyOpenWithDirtyDraft {
            settingsDraft.snapshot(
                config: config,
                asrToken: committedASRToken,
                asrTokenLoadFailed: committedASRTokenLoadFailed,
                openAIAPIKey: committedOpenAIAPIKey,
                openAIAPIKeyLoadFailed: committedOpenAIAPIKeyLoadFailed,
                tingwuOfficialJoinURL: committedTingwuOfficialJoinURL,
                tingwuOfficialJoinURLLoadFailed: committedTingwuOfficialJoinURLLoadFailed,
                isLocalCLIAvailable: isLocalCLIAvailable
            )
        } else {
            settingsDraft.isDraftLocalCLIAvailable = isLocalCLIAvailable
        }
        refreshAvailableMicrophones()
        await refreshExpiredAudioCandidates(retentionDaysOverride: settingsDraft.draftConfig.audioRetentionDays)
        await refreshCurrentSessionLocalChunksFlag()
        await refreshHerdrAgents(forceProbe: true)
        await loadKnownTerms()
        await refreshSessionUsageSummary()
        await refreshMCPAuditLog()
    }

    /// Invoked when Settings window closes; stops mic tester, cancels hotkey recording, flushes pending live-apply opacity save, and discards unsaved draft edits cleanly.
    public func onSettingsClosed() async {
        settingsDraft.isSettingsWindowOpen = false
        settingsDraft.showSettingsReadinessPopover = false
        cancelRecordingHotKey()
        await stopMicrophoneTest()
        await flushPendingWorkbenchOpacitySave()
        healthCheckMessage = nil
        openAIHealthCheckMessage = nil
        localCLIHealthCheckMessage = nil
        clearQianwenHealthCheckBanner()
        if settingsDraft.hasUnsavedChanges(comparedTo: config) {
            settingsDraft.snapshot(
                config: config,
                asrToken: committedASRToken,
                asrTokenLoadFailed: committedASRTokenLoadFailed,
                openAIAPIKey: committedOpenAIAPIKey,
                openAIAPIKeyLoadFailed: committedOpenAIAPIKeyLoadFailed,
                tingwuOfficialJoinURL: committedTingwuOfficialJoinURL,
                tingwuOfficialJoinURLLoadFailed: committedTingwuOfficialJoinURLLoadFailed,
                isLocalCLIAvailable: isLocalCLIAvailable
            )
            await refreshExpiredAudioCandidates()
        }
    }

    /// Discards unsaved Settings draft edits back to the live committed config (preserving live-applied UI preferences).
    public func discardSettingsDraft() {
        settingsDraft.snapshot(
            config: config,
            asrToken: committedASRToken,
            asrTokenLoadFailed: committedASRTokenLoadFailed,
            openAIAPIKey: committedOpenAIAPIKey,
            openAIAPIKeyLoadFailed: committedOpenAIAPIKeyLoadFailed,
            tingwuOfficialJoinURL: committedTingwuOfficialJoinURL,
            tingwuOfficialJoinURLLoadFailed: committedTingwuOfficialJoinURLLoadFailed,
            isLocalCLIAvailable: isLocalCLIAvailable
        )
        healthCheckMessage = nil
        openAIHealthCheckMessage = nil
        localCLIHealthCheckMessage = nil
        clearQianwenHealthCheckBanner()
        Task {
            await refreshExpiredAudioCandidates()
        }
        showToast("已放弃未保存的设置更改", severity: .info)
    }

    public var maskedBridgePairingTokenHint: String {
        guard bridgeTokenAvailable && !bridgePairingToken.isEmpty else {
            return "未初始化"
        }
        let suffix = String(bridgePairingToken.suffix(4))
        return "••••••••••••\(suffix)"
    }

    public var maskedMCPAuthTokenHint: String {
        guard mcpAuthTokenAvailable && !currentMCPAuthToken.isEmpty else {
            return "未初始化"
        }
        let suffix = String(currentMCPAuthToken.suffix(4))
        return "••••••••••••\(suffix)"
    }

    // MARK: - Custom Global HotKeys (Live-Apply)

    public var hasCustomHotKeyBindings: Bool {
        guard let overrides = config.hotKeyBindings, !overrides.isEmpty else {
            return false
        }
        return HotKeyManager.Action.allCases.contains { action in
            guard let custom = overrides[action.rawValue] else { return false }
            return custom != action.defaultBinding
        }
    }

    public func effectiveHotKeyBinding(for actionId: String) -> HotKeyBinding {
        if let custom = config.hotKeyBindings?[actionId] {
            return custom
        }
        if let action = HotKeyManager.Action(rawValue: actionId) {
            return action.defaultBinding
        }
        return HotKeyBinding(keyCode: 0, modifiers: 0, isEnabled: false)
    }

    public func hotKeyDisplayHint(for actionId: String) -> String {
        let binding = effectiveHotKeyBinding(for: actionId)
        guard binding.isEnabled, failedHotKeyByActionId[actionId] == nil else { return "" }
        return binding.displayString
    }

    public func formattedHotKeySuffix(for actionId: String) -> String {
        let hint = hotKeyDisplayHint(for: actionId)
        return hint.isEmpty ? "" : " (\(hint))"
    }

    public func applyHotKeyRegistrationResult(_ conflicts: [HotKeyManager.Action: String]) {
        var byActionId: [String: String] = [:]
        var descriptions: [String] = []
        for action in HotKeyManager.Action.allCases {
            if let display = conflicts[action] {
                byActionId[action.rawValue] = display
                descriptions.append(action.conflictDescription(for: display))
            }
        }
        failedHotKeyByActionId = byActionId
        failedHotKeys = descriptions
    }

    public func startRecordingHotKey(actionId: String) {
        if recordingHotKeyActionId == actionId {
            cancelRecordingHotKey()
            return
        }
        teardownHotKeyRecorderMonitor()
        recordingHotKeyActionId = actionId
        hotKeyRecorderWindow = NSApp.keyWindow
        onSetHotKeySuspended?(true)

        hotKeyRecorderEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activeActionId = self.recordingHotKeyActionId else {
                return event
            }
            if let targetWindow = self.hotKeyRecorderWindow, event.window !== targetWindow {
                self.cancelRecordingHotKey()
                return event
            }
            let keyCode = UInt32(event.keyCode)
            let modifiers = HotKeyManager.carbonModifiers(from: event.modifierFlags)

            // Esc without modifiers cancels recording
            if keyCode == UInt32(kVK_Escape), modifiers == 0 {
                self.cancelRecordingHotKey()
                return nil
            }

            // Ignore pure modifier presses
            if HotKeyManager.isModifierOnlyKeyCode(keyCode) {
                return nil
            }

            // Require at least one modifier key (⌘ / ⌥ / ⌃ / ⇧)
            guard modifiers != 0 else {
                self.showToast("全局热键至少需要包含一个修饰键（⌘ / ⌥ / ⌃ / ⇧）", severity: .warning)
                return nil
            }

            let newBinding = HotKeyBinding(keyCode: keyCode, modifiers: modifiers, isEnabled: true)
            self.teardownHotKeyRecorderMonitor()
            self.recordingHotKeyActionId = nil
            self.updateHotKeyBinding(actionId: activeActionId, binding: newBinding)
            return nil
        }
    }

    public func cancelRecordingHotKey() {
        let wasRecording = recordingHotKeyActionId != nil || hotKeyRecorderEventMonitor != nil
        teardownHotKeyRecorderMonitor()
        recordingHotKeyActionId = nil
        if wasRecording {
            onSetHotKeySuspended?(false)
        }
    }

    private func teardownHotKeyRecorderMonitor() {
        if let monitor = hotKeyRecorderEventMonitor {
            NSEvent.removeMonitor(monitor)
            hotKeyRecorderEventMonitor = nil
        }
        hotKeyRecorderWindow = nil
    }

    public func updateHotKeyBinding(actionId: String, binding: HotKeyBinding) {
        if recordingHotKeyActionId != nil {
            teardownHotKeyRecorderMonitor()
            recordingHotKeyActionId = nil
        }
        var next = config.hotKeyBindings ?? [:]
        if let action = HotKeyManager.Action(rawValue: actionId), binding == action.defaultBinding {
            next.removeValue(forKey: actionId)
        } else {
            next[actionId] = binding
        }
        let persisted: [String: HotKeyBinding]? = next.isEmpty ? nil : next
        commitHotKeyBindings(persisted)
        if let conflictDisplay = failedHotKeyByActionId[actionId] {
            showToast("快捷键 \(conflictDisplay) 与系统或其他应用冲突，请更换组合键", severity: .warning)
        } else if binding.isEnabled {
            showToast("已更新快捷键为 \(binding.displayString)", severity: .success)
        } else {
            showToast("已禁用该全局热键", severity: .info)
        }
    }

    public func toggleHotKeyEnabled(actionId: String, isEnabled: Bool) {
        if recordingHotKeyActionId != nil {
            cancelRecordingHotKey()
        }
        var binding = effectiveHotKeyBinding(for: actionId)
        guard binding.isEnabled != isEnabled else { return }
        binding.isEnabled = isEnabled
        updateHotKeyBinding(actionId: actionId, binding: binding)
    }

    public func resetHotKeyBinding(actionId: String) {
        if recordingHotKeyActionId != nil {
            teardownHotKeyRecorderMonitor()
            recordingHotKeyActionId = nil
        }
        var next = config.hotKeyBindings ?? [:]
        next.removeValue(forKey: actionId)
        let persisted: [String: HotKeyBinding]? = next.isEmpty ? nil : next
        commitHotKeyBindings(persisted)
        if let action = HotKeyManager.Action(rawValue: actionId) {
            showToast("已恢复默认快捷键 \(action.defaultBinding.displayString)", severity: .info)
        }
    }

    public func resetAllHotKeyBindings() {
        teardownHotKeyRecorderMonitor()
        recordingHotKeyActionId = nil
        commitHotKeyBindings(nil)
        showToast("已恢复全部默认全局热键", severity: .info)
    }

    private func commitHotKeyBindings(_ updated: [String: HotKeyBinding]?) {
        config.hotKeyBindings = updated
        settingsDraft.syncLiveConfigField(\.hotKeyBindings, newValue: updated, forceUpdateDraft: true)
        onReloadHotKeys?(updated)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.hotKeyBindings = updated }
            } catch {
                self.showToast("保存全局热键配置失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    // MARK: - Bridge Pairing Token, Origin Allowlist & Cloud Archive Picker

    public func copyBridgePairingToken() {
        guard bridgeTokenAvailable && !bridgePairingToken.isEmpty else {
            showToast("配对 Token 未初始化", severity: .warning)
            return
        }
        writeToPasteboard(bridgePairingToken)
        showToast("已复制配对 Token（请粘贴至 Chrome 伴侣插件设置页）", severity: .success)
    }

    public func regenerateBridgePairingToken() async {
        do {
            try recoverVaultBeforeWriteIfNeeded(overwritingLegacyAccounts: [KeychainStore.bridgePairingTokenAccount])
            let newToken = KeychainStore.generateSecureHexToken(byteCount: 32)
            try secretsVault.update { vault in
                vault[KeychainStore.bridgePairingTokenAccount] = newToken
            }
            bridgePairingToken = newToken
            bridgeTokenAvailable = true
            if let bridge = bridgeServer {
                await bridge.updatePairingToken(newToken)
            }
            showToast("已重新生成配对 Token，请在 Chrome 伴侣插件中同步更新", severity: .success)
        } catch {
            showToast("重新生成配对 Token 失败：\(error.localizedDescription)", severity: .error)
        }
    }

    public func copyMCPAuthToken() {
        guard mcpAuthTokenAvailable && !currentMCPAuthToken.isEmpty else {
            showToast("HTTP MCP Token 未初始化", severity: .warning)
            return
        }
        writeToPasteboard(currentMCPAuthToken)
        showToast("已复制 HTTP MCP Bearer Token", severity: .success)
    }

    public func regenerateMCPAuthToken() async {
        do {
            try recoverVaultBeforeWriteIfNeeded(overwritingLegacyAccounts: [KeychainStore.mcpAuthTokenAccount])
            let fresh = KeychainStore.generateSecureHexToken(byteCount: 32)
            try secretsVault.update { vault in
                vault[KeychainStore.mcpAuthTokenAccount] = fresh
            }
            currentMCPAuthToken = fresh
            mcpAuthTokenAvailable = !fresh.isEmpty
            await mcpServer?.updateAuthToken(fresh)
            try await store.writeMCPTokenFile(fresh)
            showToast("已重新生成 HTTP MCP Token 并更新 mcp_token 文件", severity: .success)
        } catch {
            showToast("重新生成 HTTP MCP Token 失败：\(error.localizedDescription)", severity: .error)
        }
    }

    // MARK: - Zero-Port stdio MCP Snippets & Read-Only Access Audit

    public var resolvedMCPHelperBinaryPath: String {
        MCPConfigSnippetGenerator.resolveHelperBinaryPath()
    }

    public func copyMCPHelperPath() {
        writeToPasteboard(resolvedMCPHelperBinaryPath)
        showToast("已复制 stdio MCP 辅助进程路径", severity: .success)
    }

    public func copyMCPClientSnippet(target: MCPClientTarget) {
        let snippet = MCPConfigSnippetGenerator.snippet(
            for: target,
            binaryPath: resolvedMCPHelperBinaryPath
        )
        writeToPasteboard(snippet)
        showToast("已复制 \(target.displayName) MCP 配置", severity: .success)
    }

    public func copyMCPClaudeCodeCommand() {
        let command = MCPConfigSnippetGenerator.claudeCodeCLICommand(
            binaryPath: resolvedMCPHelperBinaryPath
        )
        writeToPasteboard(command)
        showToast("已复制 Claude Code CLI 注册命令", severity: .success)
    }

    public func refreshMCPAuditLog() async {
        recentMCPAuditEntries = await mcpAuditStore.recent(limit: 10)
    }

    public func clearMCPAuditLog() async {
        await mcpAuditStore.clear()
        recentMCPAuditEntries = []
        showToast("已清空 MCP 只读访问审计记录", severity: .info)
    }

    public func trustRejectedExtensionId() async {
        guard let rejected = lastRejectedExtensionId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rejected.isEmpty else {
            return
        }
        config.pairedExtensionId = rejected
        settingsDraft.syncLiveConfigField(\.pairedExtensionId, newValue: rejected, forceUpdateDraft: true)
        lastRejectedExtensionId = nil
        do {
            try await store.saveConfig(config)
            await bridgeServer?.updateAllowedExtensionId(rejected)
            showToast("已信任扩展 ID：\(rejected)，请在 Chrome 伴侣插件重连", severity: .success)
        } catch {
            showToast("保存扩展 ID 失败：\(error.localizedDescription)", severity: .error)
        }
    }

    // MARK: - Settings Draft-Only Pickers & Privacy Deep Links

    public func pickDefaultContextFilesForDraft() {
        let panel = NSOpenPanel()
        panel.title = "选择默认挂载的本地纯文本 / Markdown / 源码文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            let incoming = panel.urls.map(\.path)
            setDefaultContextFiles(settingsDraft.draftConfig.attachedContextFiles + incoming)
        }
    }

    public func removeDefaultContextFileFromDraft(_ path: String) {
        setDefaultContextFiles(settingsDraft.draftConfig.attachedContextFiles.filter { $0 != path })
    }

    public func pickDefaultBoundDirectoriesForDraft() {
        let panel = NSOpenPanel()
        panel.title = "选择默认绑定的本地项目目录（支持多选，首个为主目录）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            let incoming = panel.urls.map(\.path)
            setDefaultBoundDirs(settingsDraft.draftConfig.boundDirs + incoming)
        }
    }

    public func removeDefaultBoundDirectoryFromDraft(_ path: String) {
        setDefaultBoundDirs(settingsDraft.draftConfig.boundDirs.filter { $0 != path })
    }

    public func promoteDefaultBoundDirectoryInDraft(_ path: String) {
        var dirs = settingsDraft.draftConfig.boundDirs.filter { $0 != path }
        dirs.insert(path, at: 0)
        setDefaultBoundDirs(dirs)
    }

    public func pickObsidianVaultDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 Obsidian Vault 根目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settingsDraft.draftConfig.obsidianVaultPath = url.path
        }
    }

    public func pickCloudAudioArchiveDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择独立音频云归档目录（严禁选 Obsidian Vault）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settingsDraft.draftConfig.cloudAudioArchivePath = url.path
        }
    }

    public func openCalendarPrivacySystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openScreenRecordingPrivacySystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func refreshScreenCapturePermissionStatus() {
        settingsDraft.refreshScreenCaptureAccess()
    }

    public func clearASRHealthCheckMessage() {
        healthCheckMessage = nil
    }

    public func clearOpenAIHealthCheckMessage() {
        openAIHealthCheckMessage = nil
    }

    public func clearLocalCLIHealthCheckMessage() {
        localCLIHealthCheckMessage = nil
    }

    // MARK: - Settings & Health Checks

    public func saveSettings() async {
        var candidate = settingsDraft.draftConfig

        guard let parsedBridgePort = settingsDraft.parsedBridgePort else {
            selectedSettingsTab = .aiSidebar
            showToast("保存失败：Chrome 伴侣插件端口须在 1024–65535 之间", severity: .error)
            return
        }
        candidate.bridgePort = parsedBridgePort

        guard let parsedMCPPort = settingsDraft.parsedMCPPort else {
            selectedSettingsTab = .workspaceAndAgent
            showToast("保存失败：HTTP MCP 端口须在 1024–65535 之间", severity: .error)
            return
        }
        candidate.mcpPort = parsedMCPPort

        guard let parsedSecondScreenPort = settingsDraft.parsedSecondScreenPort else {
            selectedSettingsTab = .workspaceAndAgent
            showToast("保存失败：手机第二屏服务端口须在 1024–65535 之间", severity: .error)
            return
        }
        candidate.secondScreenPort = parsedSecondScreenPort

        let candidateLocalMCPActive = candidate.mcpEnabled || candidate.agentControlEnabled
        if candidateLocalMCPActive && candidate.bridgeEnabled && candidate.mcpPort == candidate.bridgePort {
            selectedSettingsTab = .workspaceAndAgent
            showToast("保存失败：HTTP MCP 端口与 Chrome 伴侣插件端口不能相同", severity: .error)
            return
        }
        if (candidateLocalMCPActive && candidate.secondScreenPort == Int(candidate.mcpPort))
            || (candidate.bridgeEnabled && candidate.secondScreenPort == Int(candidate.bridgePort)) {
            selectedSettingsTab = .workspaceAndAgent
            showToast("保存失败：手机第二屏服务端口不能与 HTTP MCP 或 Chrome 伴侣插件端口冲突", severity: .error)
            return
        }

        let trimmedASRURL = candidate.asrBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.asrStreamingBackend == .asrHub {
            guard let parsedASRURL = URL(string: trimmedASRURL),
                  let asrScheme = parsedASRURL.scheme?.lowercased(),
                  (asrScheme == "http" || asrScheme == "https"),
                  let asrHost = parsedASRURL.host, !asrHost.isEmpty else {
                selectedSettingsTab = .audioAndASR
                showToast("保存失败：asr-hub 服务地址无效（须以 http:// 或 https:// 开头）", severity: .error)
                return
            }
        }
        if candidate.asrStreamingBackend == .tingwuOpenAPI,
           let joinURLError = settingsDraft.tingwuJoinURLFormatError {
            selectedSettingsTab = .audioAndASR
            showToast("保存失败：\(joinURLError)", severity: .error)
            return
        }

        let trimmedOpenAIURL = candidate.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOpenAIURL.isEmpty {
            guard let parsedOpenAIURL = URL(string: trimmedOpenAIURL),
                  let openAIScheme = parsedOpenAIURL.scheme?.lowercased(),
                  (openAIScheme == "http" || openAIScheme == "https"),
                  let openAIHost = parsedOpenAIURL.host, !openAIHost.isEmpty else {
                selectedSettingsTab = .aiSidebar
                showToast("保存失败：AI API 地址无效（须以 http:// 或 https:// 开头）", severity: .error)
                return
            }
            if openAIScheme == "http"
                && !candidate.allowInsecureOpenAIHTTP
                && !OpenAICompatibleCopilotBackend.isLoopbackHost(openAIHost) {
                selectedSettingsTab = .aiSidebar
                showToast("保存失败：非本机地址禁止使用明文 HTTP，请改用 HTTPS 或显式开启允许非本机 HTTP", severity: .error)
                return
            }
        }

        let builtInRecipeKeys = Set(
            TacticalRecipe.builtInRecipes
                .map { TacticalRecipe.normalizeSlashCommand($0.slashCommand).lowercased() }
                .filter { !$0.isEmpty }
        )
        var seenCustomCommands: Set<String> = []
        var validatedRecipes: [TacticalRecipe] = []
        validatedRecipes.reserveCapacity(candidate.customTacticalRecipes.count)
        for recipe in candidate.customTacticalRecipes {
            let normalizedCmd = TacticalRecipe.normalizeSlashCommand(recipe.slashCommand)
            guard !normalizedCmd.isEmpty else {
                selectedSettingsTab = .aiSidebar
                showToast("保存失败：自定义 / 指令名称不能为空", severity: .error)
                return
            }
            let cmdKey = normalizedCmd.lowercased()
            if builtInRecipeKeys.contains(cmdKey) {
                selectedSettingsTab = .aiSidebar
                showToast("保存失败：自定义指令 \(normalizedCmd) 与内建指令重名，请更换指令名", severity: .error)
                return
            }
            if !seenCustomCommands.insert(cmdKey).inserted {
                selectedSettingsTab = .aiSidebar
                showToast("保存失败：存在重复的自定义指令 \(normalizedCmd)", severity: .error)
                return
            }
            let trimmedPrompt = recipe.promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPrompt.isEmpty else {
                selectedSettingsTab = .aiSidebar
                showToast("保存失败：自定义指令 \(normalizedCmd) 的提示词模板不能为空", severity: .error)
                return
            }
            let trimmedTitle = recipe.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = trimmedTitle.isEmpty ? String(normalizedCmd.dropFirst()) : trimmedTitle
            validatedRecipes.append(
                TacticalRecipe(
                    id: recipe.id,
                    slashCommand: normalizedCmd,
                    title: resolvedTitle,
                    promptTemplate: trimmedPrompt,
                    windowSeconds: recipe.windowSeconds
                )
            )
        }

        candidate.asrBaseURL = trimmedASRURL
        candidate.openAICompatBaseURL = trimmedOpenAIURL
        candidate.openAICompatModel = candidate.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatFastModel = candidate.openAICompatFastModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatSlowModel = candidate.openAICompatSlowModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatSummaryModel = candidate.openAICompatSummaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatPolishModel = candidate.openAICompatPolishModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.localCLIModel = candidate.localCLIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.localCLITimeoutSeconds = min(
            AppConfig.localCLITimeoutRange.upperBound,
            max(AppConfig.localCLITimeoutRange.lowerBound, candidate.localCLITimeoutSeconds)
        )
        candidate.proactiveRadarMaxCardsPerRound = max(1, min(3, candidate.proactiveRadarMaxCardsPerRound))
        candidate.pairedExtensionId = candidate.pairedExtensionId.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.boundDirs = SessionMetadata.normalizePathList(candidate.boundDirs)
        candidate.attachedContextFiles = SessionMetadata.normalizePathList(candidate.attachedContextFiles)
        candidate.cloudAudioArchivePath = candidate.cloudAudioArchivePath.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.preferredMicrophoneUID = candidate.preferredMicrophoneUID.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.incomingQuestionKeywords = candidate.incomingQuestionKeywords.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.workbenchOpacity = AppConfig.clampWorkbenchOpacity(candidate.workbenchOpacity)
        candidate.customTacticalRecipes = validatedRecipes

        let previousConfig = config

        let trimmedASRToken = settingsDraft.asrTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrTokenChanged = settingsDraft.asrTokenModified
            && !(committedASRTokenLoadFailed && trimmedASRToken.isEmpty)
            && (committedASRTokenLoadFailed
                || trimmedASRToken != committedASRToken.trimmingCharacters(in: .whitespacesAndNewlines))

        let trimmedOpenAIAPIKey = settingsDraft.openAIAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let openAIAPIKeyChanged = settingsDraft.openAIAPIKeyModified
            && !(committedOpenAIAPIKeyLoadFailed && trimmedOpenAIAPIKey.isEmpty)
            && (committedOpenAIAPIKeyLoadFailed
                || trimmedOpenAIAPIKey != committedOpenAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines))

        let trimmedJoinURL = settingsDraft.tingwuOfficialJoinURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let tingwuJoinURLChanged = settingsDraft.tingwuOfficialJoinURLModified
            && !(committedTingwuOfficialJoinURLLoadFailed && trimmedJoinURL.isEmpty)
            && (committedTingwuOfficialJoinURLLoadFailed
                || trimmedJoinURL != committedTingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines))

        if asrTokenChanged || openAIAPIKeyChanged || tingwuJoinURLChanged {
            var overwritingLegacyAccounts: Set<String> = []
            if asrTokenChanged {
                overwritingLegacyAccounts.insert(KeychainStore.asrTokenAccount)
            }
            if openAIAPIKeyChanged {
                overwritingLegacyAccounts.insert(KeychainStore.openAICompatAPIKeyAccount)
                overwritingLegacyAccounts.insert(KeychainStore.legacyOpenAICompatAPIKeyAccount)
            }
            if tingwuJoinURLChanged {
                overwritingLegacyAccounts.insert(KeychainStore.tingwuOfficialJoinURLAccount)
            }
            do {
                try recoverVaultBeforeWriteIfNeeded(overwritingLegacyAccounts: overwritingLegacyAccounts)
                let legacyPlaintextToMigrate: String? = (
                    !tingwuJoinURLChanged
                    && !committedTingwuOfficialJoinURLLoadFailed
                    && committedTingwuOfficialJoinURL.isEmpty
                ) ? {
                    let trimmed = candidate.tingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }() : nil

                var clearedLogicalAccounts: Set<String> = []
                if asrTokenChanged && trimmedASRToken.isEmpty {
                    clearedLogicalAccounts.insert(KeychainStore.asrTokenAccount)
                }
                if openAIAPIKeyChanged && trimmedOpenAIAPIKey.isEmpty {
                    clearedLogicalAccounts.insert(KeychainStore.openAICompatAPIKeyAccount)
                }
                if tingwuJoinURLChanged && trimmedJoinURL.isEmpty {
                    clearedLogicalAccounts.insert(KeychainStore.tingwuOfficialJoinURLAccount)
                }

                try secretsVault.update(clearedLogicalAccounts: clearedLogicalAccounts) { vault in
                    if asrTokenChanged {
                        if trimmedASRToken.isEmpty {
                            vault.removeValue(forKey: KeychainStore.asrTokenAccount)
                        } else {
                            vault[KeychainStore.asrTokenAccount] = trimmedASRToken
                        }
                    }
                    if openAIAPIKeyChanged {
                        if trimmedOpenAIAPIKey.isEmpty {
                            vault.removeValue(forKey: KeychainStore.openAICompatAPIKeyAccount)
                        } else {
                            vault[KeychainStore.openAICompatAPIKeyAccount] = trimmedOpenAIAPIKey
                        }
                    }
                    if tingwuJoinURLChanged {
                        if trimmedJoinURL.isEmpty {
                            vault.removeValue(forKey: KeychainStore.tingwuOfficialJoinURLAccount)
                        } else {
                            vault[KeychainStore.tingwuOfficialJoinURLAccount] = trimmedJoinURL
                        }
                    } else if let legacyPlaintextToMigrate {
                        vault[KeychainStore.tingwuOfficialJoinURLAccount] = legacyPlaintextToMigrate
                    }
                }

                if asrTokenChanged {
                    committedASRToken = trimmedASRToken
                    committedASRTokenLoadFailed = false
                    settingsDraft.asrTokenInput = trimmedASRToken
                    settingsDraft.asrTokenModified = false
                    settingsDraft.asrTokenLoadFailed = false
                }
                if openAIAPIKeyChanged {
                    committedOpenAIAPIKey = trimmedOpenAIAPIKey
                    committedOpenAIAPIKeyLoadFailed = false
                    settingsDraft.openAIAPIKeyInput = trimmedOpenAIAPIKey
                    settingsDraft.openAIAPIKeyModified = false
                    settingsDraft.openAIAPIKeyLoadFailed = false
                }
                if tingwuJoinURLChanged {
                    committedTingwuOfficialJoinURL = trimmedJoinURL
                    committedTingwuOfficialJoinURLLoadFailed = false
                    settingsDraft.tingwuOfficialJoinURLInput = trimmedJoinURL
                    settingsDraft.tingwuOfficialJoinURLModified = false
                    settingsDraft.tingwuOfficialJoinURLLoadFailed = false
                    candidate.tingwuOfficialJoinURL = ""
                } else if let legacyPlaintextToMigrate {
                    committedTingwuOfficialJoinURL = legacyPlaintextToMigrate
                    committedTingwuOfficialJoinURLLoadFailed = false
                    settingsDraft.tingwuOfficialJoinURLInput = legacyPlaintextToMigrate
                    settingsDraft.tingwuOfficialJoinURLModified = false
                    settingsDraft.tingwuOfficialJoinURLLoadFailed = false
                    candidate.tingwuOfficialJoinURL = ""
                }
            } catch {
                showToast("保存 Keychain 密钥失败：\(error.localizedDescription)", severity: .error)
                return
            }
        }

        // Clear no-op modified flags while preserving unread-secret warnings.
        if settingsDraft.asrTokenModified && !asrTokenChanged {
            settingsDraft.asrTokenInput = committedASRToken
            settingsDraft.asrTokenModified = false
            settingsDraft.asrTokenLoadFailed = committedASRTokenLoadFailed
        }
        if settingsDraft.openAIAPIKeyModified && !openAIAPIKeyChanged {
            settingsDraft.openAIAPIKeyInput = committedOpenAIAPIKey
            settingsDraft.openAIAPIKeyModified = false
            settingsDraft.openAIAPIKeyLoadFailed = committedOpenAIAPIKeyLoadFailed
        }
        if settingsDraft.tingwuOfficialJoinURLModified && !tingwuJoinURLChanged {
            settingsDraft.tingwuOfficialJoinURLInput = committedTingwuOfficialJoinURL
            settingsDraft.tingwuOfficialJoinURLModified = false
            settingsDraft.tingwuOfficialJoinURLLoadFailed = committedTingwuOfficialJoinURLLoadFailed
        }
        if !tingwuJoinURLChanged
            && !committedTingwuOfficialJoinURLLoadFailed
            && !settingsDraft.tingwuOfficialJoinURLLoadFailed
            && (!committedTingwuOfficialJoinURL.isEmpty
                || candidate.tingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            // Only clear legacy plaintext when Keychain load/migration did not fail;
            // if Keychain was locked, preserve any un-migrated plaintext value in config.json.
            candidate.tingwuOfficialJoinURL = ""
        }

        do {
            opacitySaveTask?.cancel()
            opacitySaveTask = nil
            try await store.saveConfig(candidate)
            config = candidate
            workbenchOpacity = AppConfig.clampWorkbenchOpacity(config.workbenchOpacity)
            onOpacityChanged?(workbenchOpacity)
            activeAdvisorStance = config.defaultAdvisorStance
            activeInterventionLevel = config.advisorInterventionLevel
            if activeInterventionLevel != .activeAdvisor {
                cancelInFlightAutoTacticalAskIfNeeded()
            }
            await sidebarEngine.setAdvisorStance(activeAdvisorStance)
            await sidebarEngine.setInterventionLevel(activeInterventionLevel)
            let ticketSource = config.tingwuTicketSource
            tingwuTicketSourceLock.withLock { $0 = ticketSource }
            if previousConfig.asrStreamingBackend != config.asrStreamingBackend
                || previousConfig.tingwuTicketSource != config.tingwuTicketSource {
                clearQianwenHealthCheckState()
            }
            settingsDraft.syncCommittedConfig(config, resetDraft: true)
            if previousConfig.defaultScenario != config.defaultScenario && !hasExplicitDraftScenarioSelection {
                draftScenario = config.defaultScenario
                if currentSession == nil {
                    let defaultSlowEnabled = config.proactiveRadarEnabled && draftScenario.defaultSlowLaneEnabled
                    isSlowLaneEnabled = defaultSlowEnabled
                    isSidebarPaused = !config.effectiveFastLaneEnabled(for: draftScenario) && !defaultSlowEnabled
                }
            }
            if previousConfig.recordingMode != config.recordingMode && !hasExplicitDraftRecordingModeSelection {
                draftRecordingMode = config.recordingMode
            }

            if var meta = currentSession, meta.status != .ended {
                meta.boundDirs = config.boundDirs
                meta.contextFiles = config.attachedContextFiles
                meta.preMeetingContext = config.preMeetingContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? nil
                    : config.preMeetingContext
                currentSession = meta
                try? await store.updateSessionMetadata(meta)
            }
            if !config.pairedExtensionId.isEmpty && lastRejectedExtensionId?.lowercased() == config.pairedExtensionId.lowercased() {
                lastRejectedExtensionId = nil
            }
            reloadContextPack()
            let knowledgeSourcesChanged = (previousConfig.boundDirs != config.boundDirs)
                || (previousConfig.attachedContextFiles != config.attachedContextFiles)
            if knowledgeSourcesChanged {
                rebuildSessionKnowledgeIndex()
            }
            rebuildOpenAIBackend()
            rebuildLocalCLIBackend()
            settingsDraft.isDraftLocalCLIAvailable = isLocalCLIAvailable
            await configureTranscriptionQueue()
            if let tingwu = activeTingwuSession {
                await tingwu.updateEchoGuardMode(config.echoGuardMode)
                await tingwu.updateDomainGlossary(config.domainGlossary)
            }
            if previousConfig.preferredMicrophoneUID != config.preferredMicrophoneUID, isRecording {
                try? await audioPipeline.switchMicrophone(preferredUID: config.preferredMicrophoneUID)
            }

            let localMCPServiceEnabled = config.mcpEnabled || config.agentControlEnabled
            let mcpChanged = (previousConfig.mcpEnabled != config.mcpEnabled)
                || (previousConfig.agentControlEnabled != config.agentControlEnabled)
                || (previousConfig.mcpPort != config.mcpPort)
            let shouldRestartMCP = mcpChanged || (localMCPServiceEnabled && !mcpServerRunning)
            if shouldRestartMCP {
                await restartLocalMCPServerIfNeeded()
            }

            let bridgeChanged = (previousConfig.bridgeEnabled != config.bridgeEnabled)
                || (previousConfig.bridgePort != config.bridgePort)
                || (previousConfig.pairedExtensionId != config.pairedExtensionId)
            let shouldRestartBridge = bridgeChanged || (config.bridgeEnabled && !bridgeServerRunning)
            if shouldRestartBridge {
                await restartLocalBridgeServerIfNeeded()
            }

            if isSidebarChannelAvailable {
                replayMissingAINotice = nil
            }
            await syncSidebarEngineState()
            await refreshExpiredAudioCandidates()
            let pinPreferenceChanged = isWindowPinnedOnTop != config.workbenchAlwaysOnTop
            let stealthNotchChanged = previousConfig.stealthNotchWhenIdle != config.stealthNotchWhenIdle
            isWindowPinnedOnTop = config.workbenchAlwaysOnTop
            if !isWindowPinnedOnTop {
                disableClickThroughMode()
            }
            if pinPreferenceChanged || stealthNotchChanged {
                if pinPreferenceChanged && isWindowPinnedOnTop {
                    isStandardWindowHidden = false
                }
                onLayoutStateChanged?()
            }
            onSharingTypeChanged?(config.hideFromScreenSharing)

            if isSecondScreenRunning,
               (activeSecondScreenPort ?? previousConfig.secondScreenPort) != config.secondScreenPort {
                await restartRunningSecondScreenServer()
            }

            var failedLocalServices: [String] = []
            if (config.mcpEnabled || config.agentControlEnabled) && !mcpServerRunning {
                failedLocalServices.append("本地 MCP/Agent 服务(:\(String(config.mcpPort)))")
            }
            if config.bridgeEnabled && !bridgeServerRunning {
                failedLocalServices.append("Chrome 伴侣插件(:\(String(config.bridgePort)))")
            }

            if !failedLocalServices.isEmpty {
                let servicesText = failedLocalServices.joined(separator: "、")
                if let initErr = openAIBackendInitError {
                    showToast("设置已保存，但\(servicesText)启动失败（请检查端口占用后再次点击保存），且 AI API 异常：\(initErr)", severity: .warning)
                } else {
                    showToast("设置已保存，但\(servicesText)启动失败（请检查端口占用后再次点击保存）", severity: .warning)
                }
            } else if let initErr = openAIBackendInitError {
                showToast("设置已保存（注意：\(initErr)）", severity: .warning)
            } else {
                showToast("设置已保存", severity: .success)
            }
        } catch {
            showToast("保存设置失败：\(error.localizedDescription)", severity: .error)
        }
    }

    public func testASRConnection() async {
        isTestingHealth = true
        healthCheckMessage = nil
        defer { isTestingHealth = false }

        do {
            let client = try ASRHubClient(
                baseURLString: settingsDraft.draftConfig.asrBaseURL,
                bearerToken: settingsDraft.asrTokenInput
            )
            let health = try await client.checkHealth()
            asrHubOnlineDiarizationAvailable = health.diarizationOnlineSupported
            await syncTranscriptionQueueDiarizationState()
            if health.isHealthy {
                let providers = health.enabledProviders.isEmpty ? "默认" : health.enabledProviders.joined(separator: ", ")
                let diarizationNote = health.diarizationAvailable
                    ? (health.diarizationOnlineSupported ? " · 声纹分离已就绪（支持实时+离线）" : " · 声纹分离已就绪（离线）")
                    : ""
                healthCheckMessage = "✅ 连接成功 · 可用引擎：\(providers)\(diarizationNote)"
            } else {
                healthCheckMessage = "⚠️ 服务在线但 ASR 未启用 (status=\(health.status))"
            }
        } catch {
            healthCheckMessage = "❌ 连接失败：\(error.localizedDescription)"
        }
    }

    public func testOpenAIConnection() async {
        isTestingOpenAIAPI = true
        openAIHealthCheckMessage = nil
        defer { isTestingOpenAIAPI = false }

        let draft = settingsDraft.draftConfig
        do {
            let backend = try OpenAICompatibleCopilotBackend(
                baseURLString: draft.openAICompatBaseURL,
                apiKey: settingsDraft.openAIAPIKeyInput,
                model: draft.openAICompatModel,
                allowInsecureHTTP: draft.allowInsecureOpenAIHTTP,
                timeoutSeconds: 20
            )
            let reply = try await backend.testConnection()
            let snippet = reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32)
            openAIHealthCheckMessage = "✅ 连接成功（\(draft.openAICompatModel)）：\(snippet)"
            if let models = try? await backend.listModels(), !models.isEmpty {
                openAIAvailableModels = models
            }
        } catch {
            openAIHealthCheckMessage = "❌ 连接失败：\(error.localizedDescription)"
        }
    }

    public func fetchOpenAIAvailableModels(silent: Bool = false) async {
        let draft = settingsDraft.draftConfig
        let baseURL = draft.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty else {
            if !silent {
                openAIHealthCheckMessage = "❌ 请先填写 API Base URL"
            }
            return
        }
        isFetchingOpenAIModels = true
        defer { isFetchingOpenAIModels = false }

        do {
            let probeModel = draft.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let backend = try OpenAICompatibleCopilotBackend(
                baseURLString: baseURL,
                apiKey: settingsDraft.openAIAPIKeyInput,
                model: probeModel.isEmpty ? "auto" : probeModel,
                allowInsecureHTTP: draft.allowInsecureOpenAIHTTP,
                timeoutSeconds: 15
            )
            let models = try await backend.listModels()
            openAIAvailableModels = models
            if !silent {
                openAIHealthCheckMessage = models.isEmpty
                    ? "⚠️ 接口未返回可用模型列表，可手动输入模型名"
                    : "✅ 已拉取 \(models.count) 个可用模型，可在上方下拉框直接选择"
            }
        } catch {
            if !silent {
                openAIHealthCheckMessage = "❌ 拉取模型列表失败：\(error.localizedDescription)"
            }
        }
    }

    public func refreshLocalCLIAvailability(clearHealthMessage: Bool = false) {
        if clearHealthMessage {
            localCLIHealthCheckMessage = nil
        }
        let draft = settingsDraft.draftConfig
        let trimmedModel = draft.localCLIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelOrNil: String? = trimmedModel.isEmpty ? nil : trimmedModel
        let backend = LocalCLICopilotBackend(
            agent: draft.localCLIAgent,
            model: modelOrNil,
            timeoutSeconds: draft.localCLITimeoutSeconds
        )
        settingsDraft.isDraftLocalCLIAvailable = backend.isAvailable()
    }

    public func testLocalCLIConnection() async {
        isTestingLocalCLI = true
        localCLIHealthCheckMessage = nil
        defer { isTestingLocalCLI = false }

        let draft = settingsDraft.draftConfig
        let trimmedModel = draft.localCLIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelOrNil: String? = trimmedModel.isEmpty ? nil : trimmedModel
        let clampedTimeout = min(
            AppConfig.localCLITimeoutRange.upperBound,
            max(AppConfig.localCLITimeoutRange.lowerBound, draft.localCLITimeoutSeconds)
        )
        let testBackend = LocalCLICopilotBackend(
            agent: draft.localCLIAgent,
            model: modelOrNil,
            timeoutSeconds: clampedTimeout
        )
        do {
            let versionInfo = try await testBackend.checkVersion()
            localCLIHealthCheckMessage = "✅ \(versionInfo)"
            settingsDraft.isDraftLocalCLIAvailable = true
        } catch {
            localCLIHealthCheckMessage = "⚠️ \(error.localizedDescription)"
            settingsDraft.isDraftLocalCLIAvailable = false
        }
    }

    // MARK: - URL Scheme Handling

    public func handleURLScheme(_ url: URL) async {
        guard config.launchToRecordURLSchemeEnabled else {
            showToast("URL Scheme 联动未开启，可在设置页「工作区与 Agent」中启用", severity: .warning)
            return
        }
        guard let action = URLSchemeRouter.parse(url) else { return }

        switch action {
        case .start(let mode, let title, let scenario):
            if isRecording {
                if isStandardWindowHidden {
                    isStandardWindowHidden = false
                    onLayoutStateChanged?()
                }
                showToast("当前已在录制中", severity: .info)
                return
            }
            if isTransitioningSession {
                showToast("当前录制状态切换中，请稍后再试", severity: .warning)
                return
            }
            let resolvedMode = mode ?? config.recordingMode
            let resolvedScenario = scenario ?? config.defaultScenario
            let resolvedTitle: String = {
                if let explicit = title?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                let wasPaused = (recordingState == .paused)
                let draftCandidate = (currentSession == nil ? sessionTitleDraft : (wasPaused ? "" : draftTitle))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let pendingCal = pendingCalendarTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                if !draftCandidate.isEmpty
                    && (currentSession == nil || draftCandidate != currentSession?.title || draftCandidate == pendingCal) {
                    return draftCandidate
                }
                if let pendingCal, !pendingCal.isEmpty {
                    return pendingCal
                }
                return resolvedScenario == .auto
                    ? "新会议 \(MeetingCoding.formatDateOnly(Date()))"
                    : "\(resolvedScenario.displayName) \(MeetingCoding.formatDateOnly(Date()))"
            }()
            guard confirmURLSchemeStartRecording(mode: resolvedMode, title: resolvedTitle, scenario: resolvedScenario) else {
                return
            }
            await startNewSession(titleOverride: resolvedTitle, modeOverride: resolvedMode, scenarioOverride: resolvedScenario)
        case .stop:
            await stopSession()
        case .bookmark(let note):
            if let note {
                await submitBookmark(noteOverride: note)
            } else {
                openBookmarkBar()
            }
        case .toggle:
            toggleExpanded()
        }
    }

    func confirmURLSchemeStartRecording(
        mode: RecordingMode?,
        title: String?,
        scenario: ScenarioProfile?
    ) -> Bool {
        let effectiveMode = mode ?? config.recordingMode
        let displayTitle = title ?? "默认标题"
        let effectiveScenario = scenario ?? config.defaultScenario
        let effectiveBackend = effectiveASRStreamingBackend
        let backendNotice: String
        switch effectiveBackend {
        case .asrHub:
            backendNotice = "\(effectiveBackend.displayName)（本地/自控 asr-hub，不上传云端流式转写）"
        case .tingwuQianwen, .tingwuOpenAPI:
            backendNotice = "\(effectiveBackend.displayName)（云端实时流式转写）"
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认通过外部链接开始录制？"
        alert.informativeText = """
        外部链接（meetingcopilot://start）请求开始会议录制，请确认以下配置：

        • 录音模式：\(effectiveMode.displayName)
        • 会议标题：\(displayTitle)
        • 场景预设：\(effectiveScenario.displayName)
        • ASR 引擎：\(backendNotice)
        """
        alert.addButton(withTitle: "确认开始录制")
        alert.addButton(withTitle: "取消")
        alert.layout()
        alert.window.sharingType = config.hideFromScreenSharing ? .none : .readOnly
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - v1.7 Launch-Time EventKit Calendar Prefill

    public func refreshCalendarPrefill(requestPermission: Bool) {
        let service = effectiveCalendarService
        let source = config.calendarPrefillSource
        Task { @MainActor [weak self] in
            guard let self else { return }
            let meeting = await service.fetchActiveOrUpcomingMeeting(
                withinMinutes: 30,
                requestPermissionIfNeeded: requestPermission
            )
            let updatedState = service.currentAuthorizationState()
            self.calendarAccessState = updatedState
            self.upcomingCalendarMeeting = meeting
            if meeting != nil {
                self.setupCalendarBannerDismissed = false
            }

            if updatedState == .denied && source != .externalCommand {
                self.showToast("日历访问权限被拒绝，可在「系统设置 → 隐私与安全性 → 日历」中开启", severity: .error)
            } else if let meeting {
                self.showToast("📅 已读取日程：\(meeting.title)", severity: .success)
            } else if updatedState == .authorized {
                self.showToast("未来 30 分钟内暂无进行中或即将开始的日程", severity: .info)
            } else if source == .externalCommand {
                self.showToast("请先配置外部日程命令", severity: .warning)
            } else if requestPermission {
                self.showToast("未授予日历访问权限", severity: .warning)
            }
        }
    }

    public func updateCalendarPrefillConfig(
        source: CalendarPrefillSource? = nil,
        externalCommand: String? = nil,
        autoApplyOnStart: Bool? = nil
    ) {
        if let source {
            config.calendarPrefillSource = source
        }
        if let externalCommand {
            config.externalCalendarCommand = externalCommand
        }
        if let autoApplyOnStart {
            config.autoApplyCalendarTitleOnStart = autoApplyOnStart
        }
        calendarAccessState = effectiveCalendarService.currentAuthorizationState()
        let nextSource = config.calendarPrefillSource
        let nextCommand = config.externalCalendarCommand
        let nextAutoApply = config.autoApplyCalendarTitleOnStart
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.store.updateConfig { cfg in
                cfg.calendarPrefillSource = nextSource
                cfg.externalCalendarCommand = nextCommand
                cfg.autoApplyCalendarTitleOnStart = nextAutoApply
            }
        }
    }

    public func testExternalCalendarCommand(_ rawCommand: String) {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            calendarCommandTestMessage = "请先填写外部日程命令或脚本路径"
            return
        }
        isTestingCalendarCommand = true
        calendarCommandTestMessage = nil
        let service = ExternalCommandCalendarPrefillService(command: trimmed)
        Task { @MainActor [weak self] in
            let result = await service.testCommand(withinMinutes: 30)
            guard let self else { return }
            self.isTestingCalendarCommand = false
            if let err = result.errorMessage {
                self.calendarCommandTestMessage = "失败：\(err)"
            } else if let meeting = result.meeting {
                self.upcomingCalendarMeeting = meeting
                self.setupCalendarBannerDismissed = false
                let attendeeText = meeting.attendeeNames.isEmpty ? "" : "（\(meeting.attendeeNames.count) 位参会人）"
                self.calendarCommandTestMessage = "成功：命中「\(meeting.title)」\(attendeeText)"
            } else {
                self.calendarCommandTestMessage = "命令正常（共解析 \(result.parsedEventCount) 条日程，未来 30 分钟内暂无进行中/即将开始的会议）"
            }
        }
    }

    /// One-click preset for DingTalk `dws` CLI: ensures `~/.config/meeting-copilot/dws-calendar.sh` exists,
    /// fills the external calendar command, selects `.externalCommand` if currently on `.appleCalendar`,
    /// and immediately runs a verification test.
    public func applyDingTalkDWSCalendarPreset() {
        let scriptRelative = "~/.config/meeting-copilot/dws-calendar.sh"
        let scriptPath = NSString(string: scriptRelative).expandingTildeInPath
        let fm = FileManager.default
        if !fm.fileExists(atPath: scriptPath) {
            let dirURL = URL(fileURLWithPath: scriptPath).deletingLastPathComponent()
            try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let scriptBody = """
            #!/usr/bin/env bash
            set -euo pipefail

            DWS_BIN="${DWS_BIN:-$(command -v dws || echo "$HOME/.local/bin/dws")}"
            if [[ ! -x "$DWS_BIN" ]]; then
              echo "dws binary not found at $DWS_BIN" >&2
              exit 1
            fi

            ARGS=(calendar event list --format json --timeout 3)
            [[ -n "${MEETING_COPILOT_START:-}" ]] && ARGS+=(--start "$MEETING_COPILOT_START")
            [[ -n "${MEETING_COPILOT_END:-}" ]] && ARGS+=(--end "$MEETING_COPILOT_END")

            "$DWS_BIN" "${ARGS[@]}" | python3 -c '
            import json, sys
            try:
                payload = json.load(sys.stdin)
            except Exception:
                print("[]"); sys.exit(0)
            res = payload.get("result") if isinstance(payload, dict) else None
            events = (res.get("events") or res.get("items") or []) if isinstance(res, dict) else (res if isinstance(res, list) else [])
            out = []
            for ev in events:
                if not isinstance(ev, dict) or ev.get("isAllDay") is True: continue
                if str(ev.get("status") or "").lower() == "cancelled": continue
                title = str(ev.get("summary") or ev.get("title") or "").strip()
                if not title: continue
                s, e = ev.get("start") or {}, ev.get("end") or {}
                sdt = s.get("dateTime") if isinstance(s, dict) else s
                edt = e.get("dateTime") if isinstance(e, dict) else e
                if not sdt or not edt: continue
                atts = [str(a.get("displayName") or a.get("name") or "").strip()
                        for a in (ev.get("attendees") or [])
                        if isinstance(a, dict) and a.get("self") is not True and str(a.get("responseStatus") or "").lower() != "declined"]
                out.append({"title": title, "start": sdt, "end": edt, "attendees": [x for x in atts if x]})
            json.dump(out, sys.stdout, ensure_ascii=False)
            '
            """
            try? scriptBody.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        }

        let targetSource: CalendarPrefillSource = config.calendarPrefillSource == .appleCalendar
            ? .externalCommand
            : config.calendarPrefillSource
        updateCalendarPrefillConfig(
            source: targetSource,
            externalCommand: scriptRelative
        )
        testExternalCalendarCommand(scriptRelative)
    }

    public func applyCalendarPrefillTitle() {
        guard let meeting = activeUpcomingCalendarMeeting else {
            showToast("当前没有可套用的日程标题", severity: .warning)
            return
        }
        let trimmed = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isSessionActive, var meta = currentSession {
            meta.title = trimmed
            currentSession = meta
            sessionTitleDraft = trimmed
            pendingCalendarTitle = nil
            Task {
                try? await store.updateSessionMetadata(meta)
                await refreshSessionHistory()
            }
            showToast("📅 已套用日程标题：\(trimmed)", severity: .success)
        } else {
            pendingCalendarTitle = trimmed
            sessionTitleDraft = trimmed
            showToast("📅 已预填下场会议标题：\(trimmed)", severity: .success)
        }
    }

    public func dismissSetupCalendarBanner() {
        setupCalendarBannerDismissed = true
    }

    public func submitSetupAnchorDraft() {
        let draft = setupAnchorDraft
        if addSteeringAnchor(draft) {
            setupAnchorDraft = ""
        }
    }

    // MARK: - v1.7 Session-Scoped Local-LAN Second-Screen Advisor

    @MainActor
    private static let secondScreenISOFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public var activeSecondScreenPort: Int? {
        guard isSecondScreenRunning else { return nil }
        if let url = URL(string: secondScreenPairingURL), let port = url.port {
            return port
        }
        return config.secondScreenPort
    }

    public func toggleSecondScreenServer(portOverride: Int? = nil) {
        secondScreenLifecycleGeneration &+= 1
        let generation = secondScreenLifecycleGeneration

        if isSecondScreenRunning || secondScreenServer != nil || secondScreenBoundSessionId != nil {
            let existing = secondScreenServer
            secondScreenServer = nil
            secondScreenBoundSessionId = nil
            isSecondScreenRunning = false
            secondScreenPairingURL = ""
            showSecondScreenPopover = false
            Task {
                await existing?.stop()
            }
            showToast("已关闭手机第二屏参谋", severity: .info)
            return
        }

        guard let boundId = currentSession?.sessionId else {
            showToast("请先开始或选择一场会议，再开启手机第二屏", severity: .warning)
            return
        }

        let effectivePort = portOverride ?? config.secondScreenPort
        guard (1024...65535).contains(effectivePort) else {
            showToast("手机第二屏服务端口须在 1024–65535 之间", severity: .error)
            return
        }
        if (mcpServerRunning && effectivePort == Int(config.mcpPort))
            || (bridgeServerRunning && effectivePort == Int(config.bridgePort)) {
            showToast("手机第二屏端口 \(effectivePort) 与本地运行中的服务端口冲突", severity: .error)
            return
        }

        let usingUnsavedDraftPort = (portOverride != nil && effectivePort != config.secondScreenPort)
        secondScreenBoundSessionId = boundId
        let server = makeSecondScreenServer(port: effectivePort, boundSessionId: boundId)
        Task { @MainActor [weak self] in
            guard let self,
                  self.secondScreenLifecycleGeneration == generation,
                  self.currentSession?.sessionId == boundId,
                  self.secondScreenBoundSessionId == boundId else {
                await server.stop()
                return
            }
            do {
                try await server.start()
                guard self.secondScreenLifecycleGeneration == generation,
                      self.currentSession?.sessionId == boundId,
                      self.secondScreenBoundSessionId == boundId else {
                    await server.stop()
                    return
                }
                self.secondScreenServer = server
                self.isSecondScreenRunning = true
                self.secondScreenPairingURL = await server.pairingURL
                if !self.settingsDraft.isSettingsWindowOpen {
                    self.showSecondScreenPopover = true
                }
                if usingUnsavedDraftPort {
                    self.showToast("📱 第二屏已按当前端口 \(effectivePort) 启动（点击「保存设置」以持久化）", severity: .success)
                } else {
                    self.showToast("📱 第二屏已启动，手机扫码即可同步查看", severity: .success)
                }
            } catch {
                await server.stop()
                guard self.secondScreenLifecycleGeneration == generation else { return }
                self.secondScreenServer = nil
                self.secondScreenBoundSessionId = nil
                self.isSecondScreenRunning = false
                self.secondScreenPairingURL = ""
                self.showToast("启动手机第二屏失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    func stopSecondScreenServerForSessionBoundary(reason: String? = nil) async {
        secondScreenLifecycleGeneration &+= 1
        let existing = secondScreenServer
        let wasActive = isSecondScreenRunning || existing != nil || secondScreenBoundSessionId != nil
        secondScreenServer = nil
        secondScreenBoundSessionId = nil
        isSecondScreenRunning = false
        secondScreenPairingURL = ""
        showSecondScreenPopover = false
        await existing?.stop()
        if wasActive, let reason, !reason.isEmpty {
            showToast(reason, severity: .info)
        }
    }

    public func regenerateSecondScreenToken() {
        guard let server = secondScreenServer, isSecondScreenRunning else {
            showToast("手机第二屏参谋尚未启动", severity: .warning)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.secondScreenServer === server else { return }
            _ = await server.regenerateToken()
            self.secondScreenPairingURL = await server.pairingURL
            self.showToast("已刷新第二屏配对口令，旧手机连接已失效", severity: .success)
        }
    }

    public func copySecondScreenPairingURL() {
        let url = secondScreenPairingURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            showToast("手机第二屏尚未启动", severity: .warning)
            return
        }
        writeToPasteboard(url)
        showToast("已复制手机第二屏访问链接", severity: .success)
    }

    func restartRunningSecondScreenServer() async {
        guard isSecondScreenRunning || secondScreenServer != nil else { return }
        guard let boundId = secondScreenBoundSessionId ?? currentSession?.sessionId,
              currentSession?.sessionId == boundId else {
            await stopSecondScreenServerForSessionBoundary()
            return
        }
        secondScreenLifecycleGeneration &+= 1
        let generation = secondScreenLifecycleGeneration
        let oldServer = secondScreenServer
        secondScreenServer = nil
        isSecondScreenRunning = false
        secondScreenPairingURL = ""
        await oldServer?.stop()

        guard secondScreenLifecycleGeneration == generation,
              currentSession?.sessionId == boundId else {
            if secondScreenLifecycleGeneration == generation {
                secondScreenBoundSessionId = nil
            }
            return
        }
        secondScreenBoundSessionId = boundId
        let server = makeSecondScreenServer(port: config.secondScreenPort, boundSessionId: boundId)
        do {
            try await server.start()
            guard secondScreenLifecycleGeneration == generation,
                  currentSession?.sessionId == boundId,
                  secondScreenBoundSessionId == boundId else {
                await server.stop()
                return
            }
            secondScreenServer = server
            isSecondScreenRunning = true
            secondScreenPairingURL = await server.pairingURL
        } catch {
            await server.stop()
            guard secondScreenLifecycleGeneration == generation else { return }
            secondScreenServer = nil
            secondScreenBoundSessionId = nil
            isSecondScreenRunning = false
            secondScreenPairingURL = ""
            showToast("按新端口重启手机第二屏失败：\(error.localizedDescription)", severity: .error)
        }
    }

    private func makeSecondScreenServer(port: Int, boundSessionId: String) -> LocalSecondScreenServer {
        LocalSecondScreenServer(
            port: port,
            bindLocalhostOnly: false,
            stateProvider: { [weak self] in
                await MainActor.run {
                    let endedSnapshot = SecondScreenStateSnapshot(
                        sessionTitle: "会话已结束",
                        isRecording: false,
                        isPaused: false,
                        isReplaySimulating: false,
                        aiEgressDisabled: true,
                        elapsedTime: "00:00:00",
                        stanceLabel: "",
                        interventionLabel: "",
                        meTalkPercent: 0,
                        remoteTalkPercent: 0,
                        shouldNudgeMonologue: false,
                        pendingQuestion: nil,
                        isRunningTacticalAsk: false,
                        steeringAnchors: [],
                        cards: [],
                        recentSegments: []
                    )
                    guard let self,
                          self.currentSession?.sessionId == boundSessionId,
                          self.secondScreenBoundSessionId == boundSessionId else {
                        return endedSnapshot
                    }
                    return self.buildSecondScreenSnapshot()
                }
            },
            actionHandler: { [weak self] action, text in
                guard let self else {
                    return (ok: false, message: "主应用已退出")
                }
                return await self.handleSecondScreenAction(action, text: text, boundSessionId: boundSessionId)
            }
        )
    }

    func buildSecondScreenSnapshot() -> SecondScreenStateSnapshot {
        let isoFormatter = Self.secondScreenISOFormatter
        var cardDTOs: [SecondScreenCardDTO] = []
        cardDTOs.reserveCapacity(12)

        if let live = liveQACard {
            let preferredProvider = selectedProviderTabByCard[live.id] ?? live.providers.first
            let activeResponse = preferredProvider.flatMap { live.responses[$0] } ?? live.responses.values.first
            let isStreaming = activeResponse?.isStreaming == true
            let rawBody = activeResponse?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let errorBody = activeResponse?.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayBody: String
            if !rawBody.isEmpty {
                displayBody = rawBody
            } else if isStreaming {
                displayBody = "正在生成参谋建议…"
            } else if !errorBody.isEmpty {
                displayBody = "⚠️ \(errorBody)"
            } else {
                displayBody = ""
            }
            if isStreaming || !displayBody.isEmpty {
                cardDTOs.append(
                    SecondScreenCardDTO(
                        id: "live_\(live.id)",
                        kind: InsightCard.Kind.qa.rawValue,
                        priority: nil,
                        title: isStreaming ? "⚡ \(live.title)（生成中…）" : live.title,
                        body: displayBody,
                        createdAtISO: isoFormatter.string(from: live.timestamp)
                    )
                )
            }
        }

        let newestPersisted = cachedNonDownvotedInsightCards.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id > rhs.id
        }
        let remainingBudget = max(0, 12 - cardDTOs.count)
        for card in newestPersisted.prefix(remainingBudget) {
            cardDTOs.append(
                SecondScreenCardDTO(
                    id: card.id,
                    kind: card.kind.rawValue,
                    priority: card.priority?.rawValue,
                    title: card.title,
                    body: card.body,
                    createdAtISO: isoFormatter.string(from: card.createdAt)
                )
            )
        }

        let segmentDTOs = visibleSegments.suffix(8).map { seg in
            SecondScreenSegmentDTO(
                sequence: seg.sequence,
                speakerLabel: seg.effectiveSpeakerDisplayName,
                text: seg.text,
                timestampText: MeetingCoding.formatOffset(seg.startOffsetSec)
            )
        }

        return SecondScreenStateSnapshot(
            sessionTitle: currentSession?.title ?? "待命",
            isRecording: isRecording,
            isPaused: isPaused,
            isReplaySimulating: isReplaySimulating,
            aiEgressDisabled: aiEgressDisabled,
            elapsedTime: formattedElapsedTime,
            stanceLabel: activeAdvisorStance.shortLabel,
            interventionLabel: activeInterventionLevel.shortLabel,
            meTalkPercent: talkRatioSnapshot.mePercent,
            remoteTalkPercent: talkRatioSnapshot.remotePercent,
            shouldNudgeMonologue: talkRatioSnapshot.shouldNudgeMonologue,
            pendingQuestion: pendingIncomingQuestion?.questionText,
            isRunningTacticalAsk: isRunningTacticalAsk,
            steeringAnchors: unresolvedSteeringAnchorTexts,
            cards: cardDTOs,
            recentSegments: segmentDTOs
        )
    }

    func handleSecondScreenAction(
        _ action: SecondScreenAction,
        text: String?,
        boundSessionId: String
    ) async -> (ok: Bool, message: String) {
        guard currentSession?.sessionId == boundSessionId,
              secondScreenBoundSessionId == boundSessionId else {
            return (ok: false, message: "绑定会话已结束或已切换，请重新扫码配对")
        }
        if action.requiresAIEgress && aiEgressDisabled {
            return (ok: false, message: "本场已关闭 AI 外发")
        }

        switch action {
        case .whatToSay:
            guard !isRunningTacticalAsk && !isCopilotRequestInFlight else {
                return (ok: false, message: "当前已有 AI 请求在进行中，请稍候")
            }
            triggerTacticalChip(.whatToSay)
            return (ok: true, message: "已触发「怎么回」")
        case .sharpFollowUp:
            guard !isRunningTacticalAsk && !isCopilotRequestInFlight else {
                return (ok: false, message: "当前已有 AI 请求在进行中，请稍候")
            }
            triggerTacticalChip(.sharpFollowUp)
            return (ok: true, message: "已触发「犀利追问」")
        case .recap2Min:
            guard !isRunningTacticalAsk && !isCopilotRequestInFlight else {
                return (ok: false, message: "当前已有 AI 请求在进行中，请稍候")
            }
            triggerTacticalChip(.recapLast2Min)
            return (ok: true, message: "已触发「近2分速览」")
        case .betterSolution:
            guard !isRunningTacticalAsk && !isCopilotRequestInFlight else {
                return (ok: false, message: "当前已有 AI 请求在进行中，请稍候")
            }
            triggerTacticalChip(.betterSolution)
            return (ok: true, message: "已触发「找更优解」")
        case .expandThought:
            guard !isRunningTacticalAsk && !isCopilotRequestInFlight else {
                return (ok: false, message: "当前已有 AI 请求在进行中，请稍候")
            }
            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return (ok: false, message: "请先输入想扩写的论点")
            }
            tacticalInputText = trimmed
            triggerTacticalChip(.expandRoughThought)
            return (ok: true, message: "已触发「扩写论点」")
        case .addAnchor:
            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard addSteeringAnchor(trimmed) else {
                return (ok: false, message: "请先输入关注锚点内容")
            }
            return (ok: true, message: "📌 已钉为本场关注锚点")
        case .addBookmark:
            guard currentSession != nil else {
                return (ok: false, message: "请先开始一场会议录制")
            }
            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            await submitBookmark(noteOverride: trimmed)
            return (ok: true, message: trimmed.isEmpty ? "🔖 已打微书签" : "🔖 已打微书签：\(trimmed)")
        }
    }

    private enum VaultWriteGuardError: LocalizedError {
        case unresolvedLegacySecrets

        var errorDescription: String? {
            switch self {
            case .unresolvedLegacySecrets:
                return "Keychain 当前无法读取旧版密钥，请先解锁钥匙串后重试，以避免覆盖未读密钥"
            }
        }
    }

    private func recoverVaultBeforeWriteIfNeeded(overwritingLegacyAccounts: Set<String> = []) throws {
        guard vaultLoadFailed else { return }
        let recovered = try secretsVault.loadOrMigrateAll()
        let partialFailures = Set(recovered.partialLegacyFailures)
        let unresolvedFailures = partialFailures.subtracting(overwritingLegacyAccounts)
        if recovered.secrets.isEmpty && !unresolvedFailures.isEmpty {
            throw VaultWriteGuardError.unresolvedLegacySecrets
        }
        applyRecoveredVaultSecrets(recovered.secrets, partialFailures: partialFailures, includeTingwu: true)
        vaultLoadFailed = false
    }

    func applyRecoveredVaultSecrets(
        _ secrets: [String: String],
        partialFailures: Set<String>,
        includeTingwu: Bool
    ) {
        if committedASRTokenLoadFailed && !partialFailures.contains(KeychainStore.asrTokenAccount) {
            committedASRToken = secrets[KeychainStore.asrTokenAccount] ?? ""
            committedASRTokenLoadFailed = false
            if !settingsDraft.asrTokenModified {
                settingsDraft.asrTokenInput = committedASRToken
                settingsDraft.asrTokenLoadFailed = false
            }
        }
        let openAIFailed = partialFailures.contains(KeychainStore.openAICompatAPIKeyAccount)
            || partialFailures.contains(KeychainStore.legacyOpenAICompatAPIKeyAccount)
        if committedOpenAIAPIKeyLoadFailed && !openAIFailed {
            committedOpenAIAPIKey = secrets[KeychainStore.openAICompatAPIKeyAccount] ?? ""
            committedOpenAIAPIKeyLoadFailed = false
            if !settingsDraft.openAIAPIKeyModified {
                settingsDraft.openAIAPIKeyInput = committedOpenAIAPIKey
                settingsDraft.openAIAPIKeyLoadFailed = false
            }
        }
        if includeTingwu
            && committedTingwuOfficialJoinURLLoadFailed
            && !partialFailures.contains(KeychainStore.tingwuOfficialJoinURLAccount) {
            let storedJoinURL = secrets[KeychainStore.tingwuOfficialJoinURLAccount] ?? ""
            let hasUnmigratedPlaintext = !config.tingwuOfficialJoinURL
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
            if !storedJoinURL.isEmpty || !hasUnmigratedPlaintext {
                committedTingwuOfficialJoinURL = storedJoinURL
                committedTingwuOfficialJoinURLLoadFailed = false
                if !settingsDraft.tingwuOfficialJoinURLModified {
                    settingsDraft.tingwuOfficialJoinURLInput = committedTingwuOfficialJoinURL
                    settingsDraft.tingwuOfficialJoinURLLoadFailed = false
                }
            }
        }
    }

    func loadOrMigrateTingwuOfficialJoinURL() async {
        let legacyPlaintext = config.tingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // Avoid redundant Keychain reads on Settings reopen when already loaded and no legacy plaintext remains.
        if !vaultLoadFailed && !committedTingwuOfficialJoinURLLoadFailed && config.tingwuOfficialJoinURL.isEmpty {
            return
        }
        let previousOpenAIKey = committedOpenAIAPIKey
        do {
            let result = try secretsVault.loadOrMigrateAll()
            let partialFailures = Set(result.partialLegacyFailures)
            let allLegacyReadsFailed = result.secrets.isEmpty && !partialFailures.isEmpty
            let tingwuFailed = partialFailures.contains(KeychainStore.tingwuOfficialJoinURLAccount)

            if allLegacyReadsFailed {
                committedTingwuOfficialJoinURL = ""
                committedTingwuOfficialJoinURLLoadFailed = tingwuFailed || !legacyPlaintext.isEmpty
            } else if tingwuFailed {
                committedTingwuOfficialJoinURL = ""
                committedTingwuOfficialJoinURLLoadFailed = true
            } else if let stored = result.secrets[KeychainStore.tingwuOfficialJoinURLAccount], !stored.isEmpty {
                committedTingwuOfficialJoinURL = stored
                committedTingwuOfficialJoinURLLoadFailed = false
                if !config.tingwuOfficialJoinURL.isEmpty {
                    config.tingwuOfficialJoinURL = ""
                    settingsDraft.syncLiveConfigField(\.tingwuOfficialJoinURL, newValue: "", forceUpdateDraft: true)
                    try? await store.saveConfig(config)
                }
            } else if !legacyPlaintext.isEmpty {
                try secretsVault.update { vault in
                    vault[KeychainStore.tingwuOfficialJoinURLAccount] = legacyPlaintext
                }
                committedTingwuOfficialJoinURL = legacyPlaintext
                committedTingwuOfficialJoinURLLoadFailed = false
                config.tingwuOfficialJoinURL = ""
                settingsDraft.syncLiveConfigField(\.tingwuOfficialJoinURL, newValue: "", forceUpdateDraft: true)
                try? await store.saveConfig(config)
            } else {
                committedTingwuOfficialJoinURL = ""
                committedTingwuOfficialJoinURLLoadFailed = false
                if !config.tingwuOfficialJoinURL.isEmpty {
                    config.tingwuOfficialJoinURL = ""
                    settingsDraft.syncLiveConfigField(\.tingwuOfficialJoinURL, newValue: "", forceUpdateDraft: true)
                    try? await store.saveConfig(config)
                }
            }

            if !allLegacyReadsFailed {
                vaultLoadFailed = false
                applyRecoveredVaultSecrets(result.secrets, partialFailures: partialFailures, includeTingwu: false)
                if committedOpenAIAPIKey != previousOpenAIKey {
                    rebuildOpenAIBackend()
                }
            }
        } catch {
            committedTingwuOfficialJoinURL = ""
            committedTingwuOfficialJoinURLLoadFailed = true
        }
        if !settingsDraft.tingwuOfficialJoinURLModified {
            settingsDraft.tingwuOfficialJoinURLInput = committedTingwuOfficialJoinURL
            settingsDraft.tingwuOfficialJoinURLLoadFailed = committedTingwuOfficialJoinURLLoadFailed
        }
    }

    func restartLocalMCPServerIfNeeded() async {
        await configureMCPSessionControlBridge()
        if let server = mcpServer {
            await server.stop()
            mcpServer = nil
            mcpServerRunning = false
        }
        guard config.mcpEnabled || config.agentControlEnabled else { return }
        if currentMCPAuthToken.isEmpty {
            do {
                let loaded = try secretsVault.loadOrMigrateAll()
                let partialFailures = Set(loaded.partialLegacyFailures)
                let allLegacyReadsFailed = loaded.secrets.isEmpty && !partialFailures.isEmpty
                let mcpFailed = partialFailures.contains(KeychainStore.mcpAuthTokenAccount)
                if let existing = loaded.secrets[KeychainStore.mcpAuthTokenAccount], !existing.isEmpty {
                    currentMCPAuthToken = existing
                    mcpAuthTokenAvailable = true
                } else if mcpFailed || allLegacyReadsFailed {
                    currentMCPAuthToken = KeychainStore.generateSecureHexToken(byteCount: 32)
                    mcpAuthTokenAvailable = true
                } else {
                    let generated = KeychainStore.generateSecureHexToken(byteCount: 32)
                    try secretsVault.update { vault in
                        vault[KeychainStore.mcpAuthTokenAccount] = generated
                    }
                    currentMCPAuthToken = generated
                    mcpAuthTokenAvailable = true
                }
            } catch {
                let fallback = KeychainStore.generateSecureHexToken(byteCount: 32)
                currentMCPAuthToken = fallback
                mcpAuthTokenAvailable = true
            }
        }
        if !currentMCPAuthToken.isEmpty {
            try? await store.writeMCPTokenFile(currentMCPAuthToken)
        }
        let server = LocalHTTPMCPServer(
            port: config.mcpPort,
            handler: mcpHandler,
            authToken: currentMCPAuthToken,
            auditStore: mcpAuditStore,
            controlHandler: makeSessionControlBridge(),
            mcpEnabled: config.mcpEnabled,
            agentControlEnabled: config.agentControlEnabled
        )
        do {
            try await server.start()
            mcpServer = server
            mcpServerRunning = true
        } catch {
            mcpServerRunning = false
            showToast("本地 MCP 监听端口 \(String(config.mcpPort)) 失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func restartLocalBridgeServerIfNeeded() async {
        if let existing = bridgeServer {
            let bridgeRunning = await existing.running
            if config.bridgeEnabled && existing.port == config.bridgePort && bridgeRunning {
                await existing.updateAllowedExtensionId(config.pairedExtensionId)
                return
            }
            await existing.stop()
            bridgeServer = nil
            bridgeServerRunning = false
            bridgeStatus = .disconnected
        }
        guard config.bridgeEnabled else { return }
        let server = LocalCopilotBridgeServer(
            port: config.bridgePort,
            pairingToken: bridgePairingToken,
            allowedExtensionId: config.pairedExtensionId
        )
        await server.setStatusChangeHandler { [weak self] newStatus in
            await MainActor.run {
                guard let self else { return }
                let previousStatus = self.bridgeStatus
                let wasConnected = previousStatus.isConnected
                let previousLoggedIn = Set(previousStatus.loggedInProviders)
                let newLoggedIn = Set(newStatus.loggedInProviders)
                let newlyLoggedInAppeared = newStatus.isConnected
                    && !newLoggedIn.subtracting(previousLoggedIn).isEmpty

                self.bridgeStatus = newStatus
                if self.isSidebarChannelAvailable {
                    self.replayMissingAINotice = nil
                }

                if (newStatus.isConnected && !wasConnected) || newlyLoggedInAppeared {
                    Task {
                        await self.sidebarEngine.notifyBridgeReconnected()
                    }
                }
            }
        }
        await server.setUnpairedOriginHandler { [weak self] rejectedId in
            await MainActor.run {
                self?.handleRejectedExtensionOrigin(rejectedId)
            }
        }
        do {
            try await server.start()
            bridgeServer = server
            bridgeServerRunning = true
        } catch {
            bridgeServerRunning = false
            bridgeStatus = .disconnected
            showToast("Chrome 伴侣插件监听端口 \(config.bridgePort) 失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func handleRejectedExtensionOrigin(_ rejectedId: String) {
        lastRejectedExtensionId = rejectedId
        showToast("已拦截未配对扩展 ID：\(rejectedId)，请在设置页填入后重连", severity: .warning)
    }

    func rebuildOpenAIBackend() {
        openAIBackendInitError = nil
        guard isOpenAIAPIConfigured else {
            openAIBackend = nil
            return
        }
        do {
            openAIBackend = try OpenAICompatibleCopilotBackend(
                baseURLString: config.openAICompatBaseURL,
                apiKey: committedOpenAIAPIKey,
                model: config.openAICompatModel,
                allowInsecureHTTP: config.allowInsecureOpenAIHTTP,
                sessionStore: store,
                usageLogger: { [weak self] _ in
                    await MainActor.run {
                        guard let self else { return }
                        Task { await self.refreshSessionUsageSummary() }
                    }
                }
            )
        } catch {
            openAIBackend = nil
            openAIBackendInitError = error.localizedDescription
        }
    }

    func rebuildLocalCLIBackend() {
        let trimmedModel = config.localCLIModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelOrNil: String? = trimmedModel.isEmpty ? nil : trimmedModel
        let backend = LocalCLICopilotBackend(
            agent: config.localCLIAgent,
            model: modelOrNil,
            timeoutSeconds: config.localCLITimeoutSeconds
        )
        let available = backend.isAvailable()
        isLocalCLIAvailable = available
        localCLIBackend = available ? backend : nil
    }

}
