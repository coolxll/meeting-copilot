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

    public var isDraftLocalCLIAvailable: Bool = false

    public init(config: AppConfig = AppConfig()) {
        self.draftConfig = config
        self.committedConfig = config
    }

    public var hasModifiedSecrets: Bool {
        asrTokenModified || openAIAPIKeyModified || tingwuOfficialJoinURLModified
    }

    public var hasUnsavedChanges: Bool {
        draftConfig != committedConfig || hasModifiedSecrets
    }

    public func hasUnsavedChanges(comparedTo liveConfig: AppConfig) -> Bool {
        draftConfig != liveConfig || hasModifiedSecrets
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
        asrTokenInput = asrToken
        asrTokenModified = false
        self.asrTokenLoadFailed = asrTokenLoadFailed
        openAIAPIKeyInput = openAIAPIKey
        openAIAPIKeyModified = false
        self.openAIAPIKeyLoadFailed = openAIAPIKeyLoadFailed
        tingwuOfficialJoinURLInput = tingwuOfficialJoinURL
        tingwuOfficialJoinURLModified = false
        self.tingwuOfficialJoinURLLoadFailed = tingwuOfficialJoinURLLoadFailed
        isDraftLocalCLIAvailable = isLocalCLIAvailable
    }

    public func syncCommittedConfig(_ liveConfig: AppConfig, resetDraft: Bool) {
        committedConfig = liveConfig
        if resetDraft {
            draftConfig = liveConfig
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
