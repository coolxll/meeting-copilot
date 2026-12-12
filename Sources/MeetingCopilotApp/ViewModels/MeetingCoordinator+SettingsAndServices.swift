import AppKit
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
                return "麦克风权限授权与测麦、系统音频采集及实时转写引擎"
            case .aiSidebar:
                return "轻量 OpenAI-Compatible API、快慢双通道侧边栏、本地 CLI 引擎与 Chrome 伴侣插件"
            case .contextAndTerms:
                return "专有词表纠偏、会前资料上下文与跨会议已掌握术语"
            case .workspaceAndAgent:
                return "本地项目目录绑定、终端 Agent / Herdr 直抛、回眸只读 MCP (stdio / HTTP) 与 URL Scheme"
            case .storageAndPrivacy:
                return "Obsidian 音文分离归档、30 天本机音频留存与隐私浮窗偏好"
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
        await loadOrMigrateTingwuOfficialJoinURL()
        rebuildLocalCLIBackend()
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
        refreshAvailableMicrophones()
        await refreshExpiredAudioCandidates()
        await refreshCurrentSessionLocalChunksFlag()
        await refreshHerdrAgents(forceProbe: true)
        await loadKnownTerms()
        await refreshSessionUsageSummary()
        await refreshMCPAuditLog()
    }

    /// Invoked when Settings window closes; stops mic tester and discards unsaved draft edits cleanly.
    public func onSettingsClosed() async {
        await stopMicrophoneTest()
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
            localCLIHealthCheckMessage = nil
            await refreshExpiredAudioCandidates()
        }
    }

    /// Discards unsaved Settings draft edits back to the live committed config.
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
        localCLIHealthCheckMessage = nil
        Task {
            await refreshExpiredAudioCandidates()
        }
        showToast("已放弃未保存的设置更改")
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

    // MARK: - Bridge Pairing Token, Origin Allowlist & Cloud Archive Picker

    public func copyBridgePairingToken() {
        guard bridgeTokenAvailable && !bridgePairingToken.isEmpty else {
            showToast("配对 Token 未初始化")
            return
        }
        writeToPasteboard(bridgePairingToken)
        showToast("已复制配对 Token（请粘贴至 Chrome 伴侣插件设置页）")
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
            showToast("已重新生成配对 Token，请在 Chrome 扩展中同步更新")
        } catch {
            showToast("重新生成配对 Token 失败：\(error.localizedDescription)")
        }
    }

    public func copyMCPAuthToken() {
        guard mcpAuthTokenAvailable && !currentMCPAuthToken.isEmpty else {
            showToast("HTTP MCP Token 未初始化")
            return
        }
        writeToPasteboard(currentMCPAuthToken)
        showToast("已复制 HTTP MCP Bearer Token")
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
            showToast("已重新生成 HTTP MCP Token 并更新 mcp_token 文件")
        } catch {
            showToast("重新生成 HTTP MCP Token 失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Zero-Port stdio MCP Snippets & Read-Only Access Audit

    public var resolvedMCPHelperBinaryPath: String {
        MCPConfigSnippetGenerator.resolveHelperBinaryPath()
    }

    public func copyMCPHelperPath() {
        writeToPasteboard(resolvedMCPHelperBinaryPath)
        showToast("已复制 stdio MCP 辅助进程路径")
    }

    public func copyMCPClientSnippet(target: MCPClientTarget) {
        let snippet = MCPConfigSnippetGenerator.snippet(
            for: target,
            binaryPath: resolvedMCPHelperBinaryPath
        )
        writeToPasteboard(snippet)
        showToast("已复制 \(target.displayName) MCP 配置")
    }

    public func copyMCPClaudeCodeCommand() {
        let command = MCPConfigSnippetGenerator.claudeCodeCLICommand(
            binaryPath: resolvedMCPHelperBinaryPath
        )
        writeToPasteboard(command)
        showToast("已复制 Claude Code CLI 注册命令")
    }

    public func refreshMCPAuditLog() async {
        recentMCPAuditEntries = await mcpAuditStore.recent(limit: 10)
    }

    public func clearMCPAuditLog() async {
        await mcpAuditStore.clear()
        recentMCPAuditEntries = []
        showToast("已清空 MCP 只读访问审计记录")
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
            showToast("已信任扩展 ID：\(rejected)，请在 Chrome 伴侣插件重连")
        } catch {
            showToast("保存扩展 ID 失败：\(error.localizedDescription)")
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

    // MARK: - Settings & Health Checks

    public func saveSettings() async {
        var candidate = settingsDraft.draftConfig
        guard candidate.mcpPort >= 1024 else {
            showToast("保存失败：HTTP MCP 端口须在 1024–65535 之间")
            return
        }
        guard candidate.bridgePort >= 1024 else {
            showToast("保存失败：伴侣插件 Bridge 端口须在 1024–65535 之间")
            return
        }
        if candidate.mcpEnabled && candidate.bridgeEnabled && candidate.mcpPort == candidate.bridgePort {
            showToast("保存失败：HTTP MCP 端口与伴侣插件 Bridge 端口不能相同")
            return
        }
        let trimmedASRURL = candidate.asrBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedASRURL = URL(string: trimmedASRURL),
              let asrScheme = parsedASRURL.scheme?.lowercased(),
              (asrScheme == "http" || asrScheme == "https"),
              let asrHost = parsedASRURL.host, !asrHost.isEmpty else {
            showToast("保存失败：asr-hub Base URL 无效（须以 http:// 或 https:// 开头）")
            return
        }

        candidate.asrBaseURL = trimmedASRURL
        candidate.openAICompatBaseURL = candidate.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatModel = candidate.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatFastModel = candidate.openAICompatFastModel.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.openAICompatSlowModel = candidate.openAICompatSlowModel.trimmingCharacters(in: .whitespacesAndNewlines)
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
        candidate.customTacticalRecipes = candidate.customTacticalRecipes
            .map { recipe in
                TacticalRecipe(
                    id: recipe.id,
                    slashCommand: recipe.slashCommand,
                    title: recipe.title,
                    promptTemplate: recipe.promptTemplate,
                    windowSeconds: recipe.windowSeconds
                )
            }
            .filter { !$0.slashCommand.isEmpty }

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
                showToast("保存 Keychain 密钥失败：\(error.localizedDescription)")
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
            try await store.saveConfig(candidate)
            config = candidate
            activeAdvisorStance = config.defaultAdvisorStance
            activeInterventionLevel = config.advisorInterventionLevel
            if activeInterventionLevel != .activeAdvisor {
                cancelInFlightAutoTacticalAskIfNeeded()
            }
            await sidebarEngine.setAdvisorStance(activeAdvisorStance)
            await sidebarEngine.setInterventionLevel(activeInterventionLevel)
            let ticketSource = config.tingwuTicketSource
            tingwuTicketSourceLock.withLock { $0 = ticketSource }
            settingsDraft.syncCommittedConfig(config, resetDraft: true)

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
            rebuildOpenAIBackend()
            rebuildLocalCLIBackend()
            settingsDraft.isDraftLocalCLIAvailable = isLocalCLIAvailable
            await configureTranscriptionQueue()
            if let tingwu = activeTingwuSession {
                await tingwu.updateEchoGuardMode(config.echoGuardMode)
            }
            if previousConfig.preferredMicrophoneUID != config.preferredMicrophoneUID, isRecording {
                try? await audioPipeline.switchMicrophone(preferredUID: config.preferredMicrophoneUID)
            }

            let mcpChanged = (previousConfig.mcpEnabled != config.mcpEnabled)
                || (previousConfig.mcpPort != config.mcpPort)
            let shouldRestartMCP = mcpChanged || (config.mcpEnabled && !mcpServerRunning)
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
            isWindowPinnedOnTop = config.workbenchAlwaysOnTop
            if pinPreferenceChanged {
                if isWindowPinnedOnTop {
                    isStandardWindowHidden = false
                }
                onLayoutStateChanged?()
            }
            onSharingTypeChanged?(config.hideFromScreenSharing)

            var failedLocalServices: [String] = []
            if config.mcpEnabled && !mcpServerRunning {
                failedLocalServices.append("本地 MCP(:\(String(config.mcpPort)))")
            }
            if config.bridgeEnabled && !bridgeServerRunning {
                failedLocalServices.append("伴侣 Bridge(:\(String(config.bridgePort)))")
            }

            if !failedLocalServices.isEmpty {
                let servicesText = failedLocalServices.joined(separator: "、")
                if let initErr = openAIBackendInitError {
                    showToast("设置已保存，但\(servicesText)启动失败（请检查端口占用后再次点击保存），且轻量 API 异常：\(initErr)")
                } else {
                    showToast("设置已保存，但\(servicesText)启动失败（请检查端口占用后再次点击保存）")
                }
            } else if let initErr = openAIBackendInitError {
                showToast("设置已保存（注意：\(initErr)）")
            } else {
                showToast("设置已保存")
            }
        } catch {
            showToast("保存设置失败：\(error.localizedDescription)")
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
            if health.isHealthy {
                let providers = health.enabledProviders.isEmpty ? "默认" : health.enabledProviders.joined(separator: ", ")
                healthCheckMessage = "✅ 连接成功 · 可用引擎：\(providers)"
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
        } catch {
            openAIHealthCheckMessage = "❌ 连接失败：\(error.localizedDescription)"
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
        guard config.launchToRecordURLSchemeEnabled else { return }
        guard let action = URLSchemeRouter.parse(url) else { return }

        switch action {
        case .start(let mode, let title, let scenario):
            if isRecording {
                if isStandardWindowHidden {
                    isStandardWindowHidden = false
                    onLayoutStateChanged?()
                }
                showToast("当前已在录制中")
                return
            }
            if isTransitioningSession {
                showToast("当前录制状态切换中，请稍后再试")
                return
            }
            guard confirmURLSchemeStartRecording(mode: mode, title: title, scenario: scenario) else {
                return
            }
            await startNewSession(titleOverride: title, modeOverride: mode, scenarioOverride: scenario)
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
        let backendNotice: String
        switch config.asrStreamingBackend {
        case .asrHub:
            backendNotice = "\(config.asrStreamingBackend.displayName)（本地/自控 asr-hub，不上传云端流式转写）"
        case .tingwuQianwen, .tingwuOpenAPI:
            backendNotice = "\(config.asrStreamingBackend.displayName)（云端实时流式转写）"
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
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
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
        if let server = mcpServer {
            await server.stop()
            mcpServer = nil
            mcpServerRunning = false
        }
        guard config.mcpEnabled else { return }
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
            auditStore: mcpAuditStore
        )
        do {
            try await server.start()
            mcpServer = server
            mcpServerRunning = true
        } catch {
            mcpServerRunning = false
            showToast("本地 MCP 监听端口 \(String(config.mcpPort)) 失败：\(error.localizedDescription)")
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
            showToast("伴侣插件 Bridge 监听端口 \(config.bridgePort) 失败：\(error.localizedDescription)")
        }
    }

    func handleRejectedExtensionOrigin(_ rejectedId: String) {
        lastRejectedExtensionId = rejectedId
        showToast("已拦截未配对扩展 ID：\(rejectedId)，请在设置页填入后重连")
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
