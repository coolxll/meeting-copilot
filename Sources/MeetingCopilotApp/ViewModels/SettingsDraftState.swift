import CoreGraphics
import Foundation
import Observation
import MeetingCopilotCore

@MainActor
@Observable
public final class SettingsDraftState {
    public var draftConfig: AppConfig
    public private(set) var committedConfig: AppConfig

    public var asrTokenInput: String = ""
    public var asrTokenModified: Bool = false
    public var asrTokenLoadFailed: Bool = false

    public var openAIAPIKeyInput: String = ""
    public var openAIAPIKeyModified: Bool = false
    public var openAIAPIKeyLoadFailed: Bool = false

    public var tingwuOfficialJoinURLInput: String = ""
    public var tingwuOfficialJoinURLModified: Bool = false
    public var tingwuOfficialJoinURLLoadFailed: Bool = false
    public var isTingwuJoinURLRevealed: Bool = false

    public var bridgePortInput: String
    public var mcpPortInput: String
    public var secondScreenPortInput: String

    public var isDraftLocalCLIAvailable: Bool = false
    public var isScreenCaptureAuthorized: Bool = false
    public var isSettingsWindowOpen: Bool = false
    public var isOpeningSettings: Bool = false

    public var showConfirmRegenerateBridgeToken: Bool = false
    public var showConfirmRegenerateMCPToken: Bool = false
    public var showConfirmClearMCPAuditLog: Bool = false
    public var showSettingsReadinessPopover: Bool = false

    public init(config: AppConfig = AppConfig()) {
        self.draftConfig = config
        self.committedConfig = config
        self.bridgePortInput = String(config.bridgePort)
        self.mcpPortInput = String(config.mcpPort)
        self.secondScreenPortInput = String(config.secondScreenPort)
        self.isScreenCaptureAuthorized = CGPreflightScreenCaptureAccess()
    }

    public func refreshScreenCaptureAccess() {
        isScreenCaptureAuthorized = CGPreflightScreenCaptureAccess()
    }

    public var hasModifiedSecrets: Bool {
        asrTokenModified || openAIAPIKeyModified || tingwuOfficialJoinURLModified
    }

    public func hasModifiedPortInputs(comparedTo liveConfig: AppConfig) -> Bool {
        bridgePortInput.trimmingCharacters(in: .whitespacesAndNewlines) != String(liveConfig.bridgePort)
            || mcpPortInput.trimmingCharacters(in: .whitespacesAndNewlines) != String(liveConfig.mcpPort)
            || secondScreenPortInput.trimmingCharacters(in: .whitespacesAndNewlines) != String(liveConfig.secondScreenPort)
    }

    public var hasUnsavedChanges: Bool {
        hasUnsavedChanges(comparedTo: committedConfig)
    }

    public func hasUnsavedChanges(comparedTo liveConfig: AppConfig) -> Bool {
        draftConfig != liveConfig || hasModifiedSecrets || hasModifiedPortInputs(comparedTo: liveConfig)
    }

    public var isOpenAIAPIConfigured: Bool {
        !draftConfig.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draftConfig.openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isNonLoopbackInsecureOpenAIURL: Bool {
        let trimmed = draftConfig.openAICompatBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return !OpenAICompatibleCopilotBackend.isLoopbackHost(host)
    }

    private static func parsePort(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed), (1024...65535).contains(value) else {
            return nil
        }
        return value
    }

    public var parsedBridgePort: UInt16? {
        Self.parsePort(bridgePortInput).map(UInt16.init)
    }

    public var parsedMCPPort: UInt16? {
        Self.parsePort(mcpPortInput).map(UInt16.init)
    }

    public var parsedSecondScreenPort: Int? {
        Self.parsePort(secondScreenPortInput)
    }

    public func updateBridgePortInput(_ value: String) {
        bridgePortInput = value
        if let port = Self.parsePort(value) {
            draftConfig.bridgePort = UInt16(port)
        }
    }

    public func updateMCPPortInput(_ value: String) {
        mcpPortInput = value
        if let port = Self.parsePort(value) {
            draftConfig.mcpPort = UInt16(port)
        }
    }

    public func updateSecondScreenPortInput(_ value: String) {
        secondScreenPortInput = value
        if let port = Self.parsePort(value) {
            draftConfig.secondScreenPort = port
        }
    }

    public var bridgePortValidationError: String? {
        guard let bridge = parsedBridgePort else {
            return "端口须为 1024–65535 之间的整数"
        }
        let localMCPActive = draftConfig.mcpEnabled || draftConfig.agentControlEnabled
        if draftConfig.bridgeEnabled && localMCPActive,
           let mcp = parsedMCPPort,
           bridge == mcp {
            return "与 HTTP MCP 端口冲突"
        }
        if draftConfig.bridgeEnabled,
           let second = parsedSecondScreenPort,
           Int(bridge) == second {
            return "与手机第二屏端口冲突"
        }
        return nil
    }

    public var mcpPortValidationError: String? {
        guard let mcp = parsedMCPPort else {
            return "端口须为 1024–65535 之间的整数"
        }
        let localMCPActive = draftConfig.mcpEnabled || draftConfig.agentControlEnabled
        if localMCPActive && draftConfig.bridgeEnabled,
           let bridge = parsedBridgePort,
           mcp == bridge {
            return "与 Chrome 伴侣插件端口冲突"
        }
        if localMCPActive,
           let second = parsedSecondScreenPort,
           Int(mcp) == second {
            return "与手机第二屏端口冲突"
        }
        return nil
    }

    public var secondScreenPortValidationError: String? {
        guard let second = parsedSecondScreenPort else {
            return "端口须为 1024–65535 之间的整数"
        }
        let localMCPActive = draftConfig.mcpEnabled || draftConfig.agentControlEnabled
        if localMCPActive,
           let mcp = parsedMCPPort,
           second == Int(mcp) {
            return "与 HTTP MCP 端口冲突"
        }
        if draftConfig.bridgeEnabled,
           let bridge = parsedBridgePort,
           second == Int(bridge) {
            return "与 Chrome 伴侣插件端口冲突"
        }
        return nil
    }

    public var parsedTingwuJoinURLs: [String] {
        tingwuOfficialJoinURLInput
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public var tingwuJoinURLFormatError: String? {
        let entries = parsedTingwuJoinURLs
        guard !entries.isEmpty else { return nil }
        if entries.count > 2 {
            return "最多支持 2 条 Join URL（双轨模式分别为对方与本人流）"
        }
        for entry in entries {
            guard let url = URL(string: entry),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "ws" || scheme == "wss"),
                  let host = url.host, !host.isEmpty else {
                return "Join URL 须以 wss:// 或 ws:// 开头且包含有效主机名"
            }
        }
        return nil
    }

    public var tingwuJoinURLHintWarning: String? {
        if let err = tingwuJoinURLFormatError {
            return err
        }
        let entries = parsedTingwuJoinURLs
        if draftConfig.recordingMode == .dual && entries.count == 1 {
            return "当前为双轨模式，如需双轨直连请用换行或逗号提供 2 条不同 Join URL"
        }
        if draftConfig.recordingMode == .dual && entries.count == 2 && entries[0] == entries[1] {
            return "双轨模式下的 2 条 Join URL 不能相同"
        }
        return nil
    }

    public func customRecipeValidationError(for recipe: TacticalRecipe) -> String? {
        let normalized = TacticalRecipe.normalizeSlashCommand(recipe.slashCommand)
        if normalized.isEmpty {
            return "指令名不能为空（如 /容灾评审）"
        }
        let key = normalized.lowercased()
        let builtInKeys = Set(
            TacticalRecipe.builtInRecipes
                .map { TacticalRecipe.normalizeSlashCommand($0.slashCommand).lowercased() }
                .filter { !$0.isEmpty }
        )
        if builtInKeys.contains(key) {
            return "与内建指令 \(normalized) 重名，请更换指令名"
        }
        let duplicateCount = draftConfig.customTacticalRecipes.filter {
            TacticalRecipe.normalizeSlashCommand($0.slashCommand).lowercased() == key
        }.count
        if duplicateCount > 1 {
            return "存在重复的自定义指令 \(normalized)"
        }
        if recipe.promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "提示词模板不能为空"
        }
        return nil
    }

    public func snapshot(
        config: AppConfig,
        asrToken: String,
        asrTokenLoadFailed: Bool,
        openAIAPIKey: String,
        openAIAPIKeyLoadFailed: Bool,
        tingwuOfficialJoinURL: String,
        tingwuOfficialJoinURLLoadFailed: Bool,
        isLocalCLIAvailable: Bool
    ) {
        committedConfig = config
        draftConfig = config
        bridgePortInput = String(config.bridgePort)
        mcpPortInput = String(config.mcpPort)
        secondScreenPortInput = String(config.secondScreenPort)
        asrTokenInput = asrToken
        asrTokenModified = false
        self.asrTokenLoadFailed = asrTokenLoadFailed
        openAIAPIKeyInput = openAIAPIKey
        openAIAPIKeyModified = false
        self.openAIAPIKeyLoadFailed = openAIAPIKeyLoadFailed
        tingwuOfficialJoinURLInput = tingwuOfficialJoinURL
        tingwuOfficialJoinURLModified = false
        self.tingwuOfficialJoinURLLoadFailed = tingwuOfficialJoinURLLoadFailed
        isTingwuJoinURLRevealed = false
        isDraftLocalCLIAvailable = isLocalCLIAvailable
        showConfirmRegenerateBridgeToken = false
        showConfirmRegenerateMCPToken = false
        showConfirmClearMCPAuditLog = false
        showSettingsReadinessPopover = false
        refreshScreenCaptureAccess()
    }

    public func syncCommittedConfig(_ liveConfig: AppConfig, resetDraft: Bool) {
        committedConfig = liveConfig
        if resetDraft {
            draftConfig = liveConfig
            bridgePortInput = String(liveConfig.bridgePort)
            mcpPortInput = String(liveConfig.mcpPort)
            secondScreenPortInput = String(liveConfig.secondScreenPort)
        }
    }

    public func syncLiveConfigField<T: Equatable>(
        _ keyPath: WritableKeyPath<AppConfig, T>,
        newValue: T,
        forceUpdateDraft: Bool = false
    ) {
        let wasUnmodified = (draftConfig[keyPath: keyPath] == committedConfig[keyPath: keyPath])
        committedConfig[keyPath: keyPath] = newValue
        if forceUpdateDraft || wasUnmodified {
            draftConfig[keyPath: keyPath] = newValue
        }
    }
}
