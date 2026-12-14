import Foundation
import Security

public enum KeychainError: Error, LocalizedError, Sendable, Equatable {
    case unexpectedStatus(OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain 操作失败 (OSStatus: \(status))"
        case .invalidData:
            return "Keychain 数据格式无效"
        }
    }
}

public struct KeychainStore: Sendable {
    public static let defaultService = "com.meetingcopilot.asr-hub"
    public static let asrTokenAccount = "asr_bearer_token"
    public static let bridgePairingTokenAccount = "bridge_pairing_token"
    public static let openAICompatAPIKeyAccount = "llm.openai_compatible.api_key"
    public static let legacyOpenAICompatAPIKeyAccount = "openai_compat_api_key"
    public static let mcpAuthTokenAccount = "mcp_http_auth_token"
    public static let tingwuOfficialJoinURLAccount = "tingwu.official_join_url"

    public let service: String
    public let account: String
    public let fallbackAccount: String?
    /// When `true`, Keychain operations first target the macOS Data Protection Keychain
    /// (`kSecUseDataProtectionKeychain = true`) so `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
    /// is enforced by `secd`. On ad-hoc / self-signed local builds and `swift test` binaries that
    /// lack an Apple Developer provisioning profile, macOS returns `errSecMissingEntitlement`
    /// (`-34018`); operations then cleanly fall back to the local login Keychain
    /// (`kSecAttrSynchronizable = false`) rather than failing.
    public let preferDataProtectionKeychain: Bool

    public init(
        service: String = KeychainStore.defaultService,
        account: String = KeychainStore.asrTokenAccount,
        fallbackAccount: String? = nil,
        preferDataProtectionKeychain: Bool = false
    ) {
        self.service = service
        self.account = account
        self.fallbackAccount = fallbackAccount
        self.preferDataProtectionKeychain = preferDataProtectionKeychain
    }

    public static func forASRToken(service: String = KeychainStore.defaultService) -> KeychainStore {
        KeychainStore(service: service, account: asrTokenAccount)
    }

    public static func forBridgePairingToken(service: String = KeychainStore.defaultService) -> KeychainStore {
        KeychainStore(service: service, account: bridgePairingTokenAccount)
    }

    public static func forOpenAICompatAPIKey(service: String = KeychainStore.defaultService) -> KeychainStore {
        KeychainStore(
            service: service,
            account: openAICompatAPIKeyAccount,
            fallbackAccount: legacyOpenAICompatAPIKeyAccount
        )
    }

    public static func forMCPAuthToken(service: String = KeychainStore.defaultService) -> KeychainStore {
        KeychainStore(
            service: service,
            account: mcpAuthTokenAccount,
            preferDataProtectionKeychain: true
        )
    }

    public static func forTingwuOfficialJoinURL(service: String = KeychainStore.defaultService) -> KeychainStore {
        KeychainStore(service: service, account: tingwuOfficialJoinURLAccount)
    }

    public func saveToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteToken()
            return
        }
        try saveToken(trimmed, account: account)
    }

    public func loadToken() throws -> String? {
        if let primary = try loadToken(account: account) {
            return primary
        }
        if let fallbackAccount {
            return try loadToken(account: fallbackAccount)
        }
        return nil
    }

    public func deleteToken() throws {
        try deleteToken(account: account)
        if let fallbackAccount {
            try deleteToken(account: fallbackAccount)
        }
    }

    public func saveToken(_ token: String, account targetAccount: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteToken(account: targetAccount)
            return
        }
        guard let encoded = trimmed.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        if preferDataProtectionKeychain {
            do {
                try upsertTokenData(encoded, account: targetAccount, useDataProtection: true)
                // Clean up any pre-existing legacy login Keychain copy once DP write succeeds.
                try? removeToken(account: targetAccount, useDataProtection: false)
                return
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Ad-hoc / unentitled local builds and swift test lack Data Protection Keychain
                // entitlements (-34018); fall back to the local login Keychain below.
            }
        }
        try upsertTokenData(encoded, account: targetAccount, useDataProtection: false)
    }

    public func loadToken(account targetAccount: String) throws -> String? {
        var dpAvailable = false
        if preferDataProtectionKeychain {
            do {
                if let token = try fetchToken(account: targetAccount, useDataProtection: true) {
                    return token
                }
                dpAvailable = true
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Fall back to standard local login Keychain when -34018 entitlement is absent.
            }
        }
        guard let legacyToken = try fetchToken(account: targetAccount, useDataProtection: false) else {
            return nil
        }
        // Automatically migrate legacy token to Data Protection Keychain when running an entitled build.
        if dpAvailable, let encoded = legacyToken.data(using: .utf8) {
            do {
                try upsertTokenData(encoded, account: targetAccount, useDataProtection: true)
                try? removeToken(account: targetAccount, useDataProtection: false)
            } catch {
                // Keep legacy token intact if migration write fails.
            }
        }
        return legacyToken
    }

    public func deleteToken(account targetAccount: String) throws {
        if preferDataProtectionKeychain {
            try removeToken(account: targetAccount, useDataProtection: true)
        }
        try removeToken(account: targetAccount, useDataProtection: false)
    }

    private func baseQuery(account targetAccount: String, useDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: targetAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        if useDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    private func upsertTokenData(
        _ encoded: Data,
        account targetAccount: String,
        useDataProtection: Bool
    ) throws {
        let query = baseQuery(account: targetAccount, useDataProtection: useDataProtection)

        var attributesToUpdate: [String: Any] = [
            kSecValueData as String: encoded
        ]
        if useDataProtection {
            attributesToUpdate[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var insertQuery = query
        insertQuery[kSecValueData as String] = encoded
        insertQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(insertQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    private func fetchToken(account targetAccount: String, useDataProtection: Bool) throws -> String? {
        var query = baseQuery(account: targetAccount, useDataProtection: useDataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func removeToken(account targetAccount: String, useDataProtection: Bool) throws {
        let query = baseQuery(account: targetAccount, useDataProtection: useDataProtection)
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        if useDataProtection && status == errSecMissingEntitlement {
            return
        }
        throw KeychainError.unexpectedStatus(status)
    }

    /// Loads the persisted bridge pairing token or auto-generates a cryptographically secure 32-byte hex token on first run.
    public func loadOrCreateBridgePairingToken() throws -> String {
        if let existing = try loadToken(account: Self.bridgePairingTokenAccount) {
            return existing
        }
        let generated = Self.generateSecureHexToken(byteCount: 32)
        try saveToken(generated, account: Self.bridgePairingTokenAccount)
        return generated
    }

    /// Generates and persists a fresh 32-byte hex bridge pairing token, invalidating the previous token.
    public func regenerateBridgePairingToken() throws -> String {
        let generated = Self.generateSecureHexToken(byteCount: 32)
        try saveToken(generated, account: Self.bridgePairingTokenAccount)
        return generated
    }

    /// Loads the persisted local HTTP MCP bearer token or auto-generates a cryptographically secure 32-byte hex token on first run.
    public func loadOrCreateMCPAuthToken() throws -> String {
        if let existing = try loadToken(account: Self.mcpAuthTokenAccount) {
            return existing
        }
        let generated = Self.generateSecureHexToken(byteCount: 32)
        try saveToken(generated, account: Self.mcpAuthTokenAccount)
        return generated
    }

    /// Generates and persists a fresh 32-byte hex local HTTP MCP bearer token, invalidating the previous token.
    public func regenerateMCPAuthToken() throws -> String {
        let generated = Self.generateSecureHexToken(byteCount: 32)
        try saveToken(generated, account: Self.mcpAuthTokenAccount)
        return generated
    }

    public static func generateSecureHexToken(byteCount: Int = 32) -> String {
        let count = max(16, byteCount)
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...UInt8.max, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Keychain Item Backend & Consolidated Secrets Vault

/// Low-level Keychain generic-password persistence backend.
/// Defaults to `SystemKeychainItemBackend` backed by Security.framework `SecItem*` APIs,
/// and can be replaced with an in-memory fake in unit tests so tests never touch the macOS login Keychain.
public protocol KeychainItemBackend: Sendable {
    /// Metadata-only existence check (`kSecReturnAttributes = true`, without `kSecReturnData`).
    /// Never decrypts item data and therefore avoids triggering macOS Keychain password prompts
    /// when probing whether legacy accounts exist.
    func itemExists(service: String, account: String, useDataProtection: Bool) throws -> Bool

    /// Reads raw secret bytes for `(service, account)`, returning `nil` on `errSecItemNotFound`.
    func readData(service: String, account: String, useDataProtection: Bool) throws -> Data?

    /// Inserts or updates raw secret bytes for `(service, account)`.
    func upsertData(_ data: Data, service: String, account: String, useDataProtection: Bool) throws

    /// Deletes the item for `(service, account)` if present.
    func deleteItem(service: String, account: String, useDataProtection: Bool) throws
}

/// Default `KeychainItemBackend` backed directly by macOS Security.framework `SecItem*` APIs.
public struct SystemKeychainItemBackend: KeychainItemBackend {
    public init() {}

    public func itemExists(service: String, account: String, useDataProtection: Bool) throws -> Bool {
        var query = baseQuery(service: service, account: account, useDataProtection: useDataProtection)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return false
        }
        if status == errSecSuccess {
            return true
        }
        throw KeychainError.unexpectedStatus(status)
    }

    public func readData(service: String, account: String, useDataProtection: Bool) throws -> Data? {
        var query = baseQuery(service: service, account: account, useDataProtection: useDataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            throw KeychainError.invalidData
        }
        return data
    }

    public func upsertData(_ data: Data, service: String, account: String, useDataProtection: Bool) throws {
        let query = baseQuery(service: service, account: account, useDataProtection: useDataProtection)

        var attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]
        if useDataProtection {
            attributesToUpdate[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var insertQuery = query
        insertQuery[kSecValueData as String] = data
        insertQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(insertQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    public func deleteItem(service: String, account: String, useDataProtection: Bool) throws {
        let query = baseQuery(service: service, account: account, useDataProtection: useDataProtection)
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        if useDataProtection && status == errSecMissingEntitlement {
            return
        }
        throw KeychainError.unexpectedStatus(status)
    }

    private func baseQuery(service: String, account: String, useDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        if useDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}

/// Outcome of loading or one-time migrating secrets from `KeychainSecretsVault`.
public struct VaultLoadResult: Sendable, Equatable {
    /// Non-empty trimmed secrets keyed by logical account identifier.
    public let secrets: [String: String]
    /// Legacy Keychain accounts whose secrets were migrated into `secrets_vault_v1` during this load.
    public let migratedLegacyAccounts: [String]
    /// Legacy Keychain accounts that failed to probe or read during migration (left intact in Keychain).
    public let partialLegacyFailures: [String]

    public init(
        secrets: [String: String] = [:],
        migratedLegacyAccounts: [String] = [],
        partialLegacyFailures: [String] = []
    ) {
        self.secrets = secrets
        self.migratedLegacyAccounts = migratedLegacyAccounts
        self.partialLegacyFailures = partialLegacyFailures
    }
}

/// Consolidated single-entry Keychain vault storing all Meeting Copilot secrets in one JSON-encoded
/// generic password item (`secrets_vault_v1`) to reduce macOS Keychain startup reads from 5–6 items down to 1.
///
/// Uses macOS Data Protection Keychain (`kSecUseDataProtectionKeychain = true`,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) by default, with automatic `-34018`
/// (`errSecMissingEntitlement`) fallback to the local login Keychain (`kSecAttrSynchronizable = false`)
/// and automatic upgrade back to Data Protection Keychain when running an entitled build.
public struct KeychainSecretsVault: Sendable {
    public static let vaultAccount = "secrets_vault_v1"

    /// Reserved internal metadata key stored inside `secrets_vault_v1` to record legacy Keychain accounts
    /// that failed during partial migration so subsequent loads retry only those pending accounts.
    /// Always stripped from public `VaultLoadResult.secrets` and `normalizeSecrets(_:)`.
    static let pendingLegacyAccountsMetaKey = "__mc_pending_legacy_accounts__"

    /// Canonical logical secret keys stored inside the vault JSON payload.
    public static let logicalSecretAccounts: [String] = [
        KeychainStore.asrTokenAccount,
        KeychainStore.bridgePairingTokenAccount,
        KeychainStore.openAICompatAPIKeyAccount,
        KeychainStore.mcpAuthTokenAccount,
        KeychainStore.tingwuOfficialJoinURLAccount
    ]

    /// Legacy individual Keychain accounts probed during one-time migration when `secrets_vault_v1` does not yet exist.
    public static let legacyAccounts: [String] = [
        KeychainStore.asrTokenAccount,
        KeychainStore.bridgePairingTokenAccount,
        KeychainStore.openAICompatAPIKeyAccount,
        KeychainStore.legacyOpenAICompatAPIKeyAccount,
        KeychainStore.mcpAuthTokenAccount,
        KeychainStore.tingwuOfficialJoinURLAccount
    ]

    private struct LegacyAccountSpec: Sendable {
        let legacyAccount: String
        let targetLogicalKey: String
        let checkDataProtection: Bool
        let isFallback: Bool
    }

    private static let legacySpecs: [LegacyAccountSpec] = [
        LegacyAccountSpec(
            legacyAccount: KeychainStore.asrTokenAccount,
            targetLogicalKey: KeychainStore.asrTokenAccount,
            checkDataProtection: false,
            isFallback: false
        ),
        LegacyAccountSpec(
            legacyAccount: KeychainStore.bridgePairingTokenAccount,
            targetLogicalKey: KeychainStore.bridgePairingTokenAccount,
            checkDataProtection: false,
            isFallback: false
        ),
        LegacyAccountSpec(
            legacyAccount: KeychainStore.openAICompatAPIKeyAccount,
            targetLogicalKey: KeychainStore.openAICompatAPIKeyAccount,
            checkDataProtection: false,
            isFallback: false
        ),
        LegacyAccountSpec(
            legacyAccount: KeychainStore.legacyOpenAICompatAPIKeyAccount,
            targetLogicalKey: KeychainStore.openAICompatAPIKeyAccount,
            checkDataProtection: false,
            isFallback: true
        ),
        LegacyAccountSpec(
            legacyAccount: KeychainStore.mcpAuthTokenAccount,
            targetLogicalKey: KeychainStore.mcpAuthTokenAccount,
            checkDataProtection: true,
            isFallback: false
        ),
        LegacyAccountSpec(
            legacyAccount: KeychainStore.tingwuOfficialJoinURLAccount,
            targetLogicalKey: KeychainStore.tingwuOfficialJoinURLAccount,
            checkDataProtection: false,
            isFallback: false
        )
    ]

    public let service: String
    public let account: String
    public let preferDataProtectionKeychain: Bool
    /// Optional `0600` local file fallback used when Data Protection Keychain is unavailable
    /// (`errSecMissingEntitlement`, e.g. local self-signed or ad-hoc dev builds) so startup never
    /// triggers legacy `login.keychain-db` ACL password prompts across rebuilds.
    public let localFallbackFileURL: URL?
    private let backend: any KeychainItemBackend

    public init(
        service: String = KeychainStore.defaultService,
        account: String = KeychainSecretsVault.vaultAccount,
        preferDataProtectionKeychain: Bool = true,
        localFallbackFileURL: URL? = nil,
        backend: any KeychainItemBackend = SystemKeychainItemBackend()
    ) {
        self.service = service
        self.account = account
        self.preferDataProtectionKeychain = preferDataProtectionKeychain
        self.localFallbackFileURL = localFallbackFileURL
        self.backend = backend
    }

    /// Loads all secrets from the single `secrets_vault_v1` entry.
    ///
    /// - If `secrets_vault_v1` exists, decodes cleanly, and has no pending legacy accounts recorded from an
    ///   earlier partial migration failure, returns immediately without touching any legacy accounts.
    /// - If `secrets_vault_v1` exists with pending legacy accounts from an earlier partial failure, probes
    ///   (`itemExists`) and retries reading ONLY those pending accounts, merging newly recovered values into
    ///   the vault only when the canonical logical key is not already populated, persisting the updated vault,
    ///   and deleting recovered legacy items only after the vault write succeeds.
    /// - If `secrets_vault_v1` is absent (`errSecItemNotFound`), performs a zero-prompt metadata probe across
    ///   legacy accounts, reads only accounts that exist, maps `openai_compat_api_key` into
    ///   `llm.openai_compatible.api_key` if primary is absent, writes the consolidated vault (recording any
    ///   `partialLegacyFailures` so future loads retry them) if any secrets were migrated, and deletes
    ///   successfully-migrated legacy items only after the vault write succeeds.
    public func loadOrMigrateAll() throws -> VaultLoadResult {
        let vaultRead = try readVaultData()
        if let vaultData = vaultRead.data {
            let payload = try decodeVaultPayload(vaultData)
            var secrets = payload.secrets
            let originalPending = payload.pendingLegacyAccounts

            if originalPending.isEmpty {
                if vaultRead.fromLoginFallback && vaultRead.dpAvailable {
                    migrateVaultDataToDataProtectionBestEffort(vaultData)
                }
                return VaultLoadResult(
                    secrets: secrets,
                    migratedLegacyAccounts: [],
                    partialLegacyFailures: []
                )
            }

            let pendingSet = Set(originalPending)
            var dpAvailableForLegacy = vaultRead.dpAvailable
            var migratedLegacyAccounts: [String] = []
            var remainingPending: [String] = []
            var legacyDeletions: [(account: String, useDataProtection: Bool)] = []

            for spec in Self.legacySpecs where pendingSet.contains(spec.legacyAccount) {
                let outcome = probeAndReadLegacySpec(spec, dpAvailableForLegacy: &dpAvailableForLegacy)
                if outcome.failed {
                    remainingPending.append(spec.legacyAccount)
                    continue
                }
                if let value = outcome.resolvedValue {
                    if secrets[spec.targetLogicalKey] == nil {
                        secrets[spec.targetLogicalKey] = value
                        migratedLegacyAccounts.append(spec.legacyAccount)
                    }
                    for useDP in outcome.storesToDelete {
                        legacyDeletions.append((account: spec.legacyAccount, useDataProtection: useDP))
                    }
                }
            }

            let canonicalRemaining = Self.canonicalizePendingLegacyAccounts(remainingPending)
            let payloadChanged = (secrets != payload.secrets) || (canonicalRemaining != originalPending)

            if payloadChanged {
                let encoded = try encodeVaultPayload(
                    secrets: secrets,
                    pendingLegacyAccounts: canonicalRemaining
                )
                try writeVaultData(
                    encoded,
                    tryDataProtection: preferDataProtectionKeychain && dpAvailableForLegacy
                )
                for deletion in legacyDeletions {
                    try? backend.deleteItem(
                        service: service,
                        account: deletion.account,
                        useDataProtection: deletion.useDataProtection
                    )
                }
            } else if vaultRead.fromLoginFallback && vaultRead.dpAvailable {
                migrateVaultDataToDataProtectionBestEffort(vaultData)
            }

            return VaultLoadResult(
                secrets: secrets,
                migratedLegacyAccounts: migratedLegacyAccounts,
                partialLegacyFailures: canonicalRemaining
            )
        }
        let dpAvailable = vaultRead.dpAvailable

        var migratedSecrets: [String: String] = [:]
        var migratedLegacyAccounts: [String] = []
        var partialLegacyFailures: [String] = []
        var legacyDeletions: [(account: String, useDataProtection: Bool)] = []
        var failedLogicalTargets: Set<String> = []
        var dpAvailableForLegacy = dpAvailable

        for spec in Self.legacySpecs {
            // If primary read failed, leave fallback untouched (neither read nor delete).
            if spec.isFallback && failedLogicalTargets.contains(spec.targetLogicalKey) {
                continue
            }

            // If primary already migrated a non-empty value, never prompt/read fallback;
            // only probe metadata to clean up any superseded fallback item after vault save.
            if spec.isFallback && migratedSecrets[spec.targetLogicalKey] != nil {
                if (try? backend.itemExists(
                    service: service,
                    account: spec.legacyAccount,
                    useDataProtection: false
                )) == true {
                    legacyDeletions.append((account: spec.legacyAccount, useDataProtection: false))
                }
                continue
            }

            let outcome = probeAndReadLegacySpec(spec, dpAvailableForLegacy: &dpAvailableForLegacy)

            if outcome.failed {
                partialLegacyFailures.append(spec.legacyAccount)
                failedLogicalTargets.insert(spec.targetLogicalKey)
                continue
            }

            if let value = outcome.resolvedValue {
                migratedSecrets[spec.targetLogicalKey] = value
                migratedLegacyAccounts.append(spec.legacyAccount)
                for useDP in outcome.storesToDelete {
                    legacyDeletions.append((account: spec.legacyAccount, useDataProtection: useDP))
                }
            }
        }

        let canonicalPending = Self.canonicalizePendingLegacyAccounts(partialLegacyFailures)

        if !migratedSecrets.isEmpty {
            let encoded = try encodeVaultPayload(
                secrets: migratedSecrets,
                pendingLegacyAccounts: canonicalPending
            )
            try writeVaultData(encoded, tryDataProtection: preferDataProtectionKeychain && dpAvailableForLegacy)
            for deletion in legacyDeletions {
                try? backend.deleteItem(
                    service: service,
                    account: deletion.account,
                    useDataProtection: deletion.useDataProtection
                )
            }
        }

        return VaultLoadResult(
            secrets: migratedSecrets,
            migratedLegacyAccounts: migratedLegacyAccounts,
            partialLegacyFailures: canonicalPending
        )
    }

    /// Authoritatively replaces the full secrets dictionary inside the single `secrets_vault_v1` Keychain entry
    /// and clears all pending legacy migration markers.
    /// Trims whitespace and drops empty values; writes `{}` when all secrets are empty so the vault
    /// entry exists as a marker and future startups never re-scan legacy accounts.
    public func saveAll(_ secrets: [String: String]) throws {
        let normalized = Self.normalizeSecrets(secrets)
        let encoded = try encodeVaultPayload(secrets: normalized, pendingLegacyAccounts: [])
        try writeVaultData(encoded, tryDataProtection: preferDataProtectionKeychain)
    }

    /// Reads the current vault secrets (or `{}` if `secrets_vault_v1` does not yet exist), applies `transform`,
    /// trims/prunes empty values, and writes the updated vault in a single Keychain write.
    ///
    /// Preserves unrelated pending legacy migration markers while removing markers (and best-effort deleting
    /// stale legacy items after vault write succeeds) for any logical account modified, set, or explicitly
    /// cleared via `transform` or `clearedLogicalAccounts`.
    ///
    /// Propagates any real Keychain error (e.g. `errSecAuthFailed`, `errSecUserCanceled`, `KeychainError.invalidData`)
    /// without invoking `transform` or writing, ensuring unread secrets are never clobbered.
    @discardableResult
    public func update(
        clearedLogicalAccounts: Set<String> = [],
        _ transform: (inout [String: String]) throws -> Void
    ) throws -> [String: String] {
        let vaultRead = try readVaultData()
        let payload = try vaultRead.data.map { try decodeVaultPayload($0) }
            ?? VaultPayload(secrets: [:], pendingLegacyAccounts: [])
        let before = payload.secrets
        var working = before
        try transform(&working)
        let normalized = Self.normalizeSecrets(working)

        var touchedLogicalAccounts = Set(
            clearedLogicalAccounts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != Self.pendingLegacyAccountsMetaKey }
        )
        let rawWorkingKeys = Set(
            working.keys
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != Self.pendingLegacyAccountsMetaKey }
        )
        for key in rawWorkingKeys {
            if before[key] == nil || before[key] != normalized[key] {
                touchedLogicalAccounts.insert(key)
            }
        }
        for key in before.keys where normalized[key] == nil {
            touchedLogicalAccounts.insert(key)
        }

        let touchedSpecs = Self.legacySpecs(forLogicalAccounts: touchedLogicalAccounts)
        let touchedLegacyAccounts = Set(touchedSpecs.map(\.legacyAccount))
        let remainingPending = Self.canonicalizePendingLegacyAccounts(
            payload.pendingLegacyAccounts.filter { !touchedLegacyAccounts.contains($0) }
        )

        let encoded = try encodeVaultPayload(
            secrets: normalized,
            pendingLegacyAccounts: remainingPending
        )
        try writeVaultData(encoded, tryDataProtection: preferDataProtectionKeychain && vaultRead.dpAvailable)

        let pendingBeforeSet = Set(payload.pendingLegacyAccounts)
        let pendingTargetLogicalKeysBefore = Set(
            Self.legacySpecs
                .filter { pendingBeforeSet.contains($0.legacyAccount) }
                .map(\.targetLogicalKey)
        )
        let specsToCleanup = touchedSpecs.filter { spec in
            vaultRead.data == nil
                || pendingBeforeSet.contains(spec.legacyAccount)
                || pendingTargetLogicalKeysBefore.contains(spec.targetLogicalKey)
        }
        for spec in specsToCleanup {
            if spec.checkDataProtection && vaultRead.dpAvailable {
                try? backend.deleteItem(
                    service: service,
                    account: spec.legacyAccount,
                    useDataProtection: true
                )
            }
            try? backend.deleteItem(
                service: service,
                account: spec.legacyAccount,
                useDataProtection: false
            )
        }

        return normalized
    }

    /// Deletes the consolidated vault entry from Data Protection Keychain, local fallback file, and login Keychain.
    public func deleteVault() throws {
        if preferDataProtectionKeychain {
            try backend.deleteItem(service: service, account: account, useDataProtection: true)
        }
        if let fileURL = localFallbackFileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        try backend.deleteItem(service: service, account: account, useDataProtection: false)
    }

    /// Trims keys and values, discarding reserved internal metadata keys and entries with empty keys or values.
    public static func normalizeSecrets(_ secrets: [String: String]) -> [String: String] {
        var normalized: [String: String] = [:]
        normalized.reserveCapacity(secrets.count)
        for (rawKey, rawValue) in secrets {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard key != pendingLegacyAccountsMetaKey else { continue }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !value.isEmpty {
                normalized[key] = value
            }
        }
        return normalized
    }

    private func readVaultData() throws -> (data: Data?, fromLoginFallback: Bool, dpAvailable: Bool) {
        var dpAvailable = false
        if preferDataProtectionKeychain {
            do {
                if let dpData = try backend.readData(
                    service: service,
                    account: account,
                    useDataProtection: true
                ) {
                    return (dpData, false, true)
                }
                dpAvailable = true
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Ad-hoc / self-signed local builds and swift test lack Data Protection Keychain
                // entitlements (-34018); fall back to the local 0600 file (if configured) or login Keychain.
            }
        }

        if let fileURL = localFallbackFileURL,
           let fileData = try readLocalFallbackFile(at: fileURL) {
            // If DP Keychain is now available (upgraded to entitled build), mark for best-effort migration.
            return (fileData, dpAvailable, dpAvailable)
        }

        if let fileURL = localFallbackFileURL {
            // Zero-prompt metadata check before touching legacy login.keychain-db data.
            let existsInLogin = (try? backend.itemExists(
                service: service,
                account: account,
                useDataProtection: false
            )) ?? false
            guard existsInLogin else {
                return (nil, false, dpAvailable)
            }
            guard let loginData = try backend.readData(
                service: service,
                account: account,
                useDataProtection: false
            ) else {
                return (nil, false, dpAvailable)
            }
            if !dpAvailable {
                // One-time migration out of login.keychain-db into the 0600 local vault file so
                // future rebuilds/launches never trigger legacy Keychain ACL prompts again.
                do {
                    try writeLocalFallbackFile(loginData, to: fileURL)
                    try? backend.deleteItem(service: service, account: account, useDataProtection: false)
                } catch {
                    // Keep login Keychain copy intact if local file write fails.
                }
                return (loginData, false, false)
            }
            return (loginData, true, true)
        }

        guard let loginData = try backend.readData(
            service: service,
            account: account,
            useDataProtection: false
        ) else {
            return (nil, false, dpAvailable)
        }

        return (loginData, true, dpAvailable)
    }

    private func writeVaultData(_ data: Data, tryDataProtection: Bool) throws {
        if tryDataProtection {
            do {
                try backend.upsertData(
                    data,
                    service: service,
                    account: account,
                    useDataProtection: true
                )
                // Clean up any pre-existing login Keychain or local fallback file copy once DP write succeeds.
                try? backend.deleteItem(
                    service: service,
                    account: account,
                    useDataProtection: false
                )
                if let fileURL = localFallbackFileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                    try? FileManager.default.removeItem(at: fileURL)
                }
                return
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Ad-hoc / self-signed local builds and swift test lack Data Protection Keychain
                // entitlements (-34018); fall back to the local 0600 file (if configured) or login Keychain.
            }
        }
        if let fileURL = localFallbackFileURL {
            try writeLocalFallbackFile(data, to: fileURL)
            try? backend.deleteItem(
                service: service,
                account: account,
                useDataProtection: false
            )
            return
        }
        try backend.upsertData(
            data,
            service: service,
            account: account,
            useDataProtection: false
        )
    }

    private func readLocalFallbackFile(at fileURL: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: fileURL)
        return data.isEmpty ? nil : data
    }

    /// Atomically writes vault bytes with strict `0o600` permissions (`0o700` parent directory)
    /// so the file is never world-readable even briefly.
    private func writeLocalFallbackFile(_ data: Data, to targetURL: URL) throws {
        let fm = FileManager.default
        let dirURL = targetURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dirURL.path) {
            try fm.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)

        let tmpURL = dirURL.appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
        var fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw KeychainError.unexpectedStatus(errSecIO)
        }

        var promoted = false
        defer {
            if fd >= 0 {
                Darwin.close(fd)
            }
            if !promoted {
                try? fm.removeItem(at: tmpURL)
            }
        }

        _ = Darwin.fchmod(fd, mode_t(0o600))
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw KeychainError.unexpectedStatus(errSecIO)
                }
                offset += written
                remaining -= written
            }
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        fd = -1

        guard Darwin.rename(tmpURL.path, targetURL.path) == 0 else {
            throw KeychainError.unexpectedStatus(errSecIO)
        }
        promoted = true
    }

    private struct VaultPayload {
        var secrets: [String: String]
        var pendingLegacyAccounts: [String]
    }

    private struct LegacyProbeReadOutcome {
        let resolvedValue: String?
        let storesToDelete: [Bool]
        let failed: Bool
    }

    private static func canonicalizePendingLegacyAccounts<S: Sequence>(_ accounts: S) -> [String] where S.Element == String {
        let requested = Set(
            accounts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        guard !requested.isEmpty else { return [] }
        return legacySpecs.map(\.legacyAccount).filter { requested.contains($0) }
    }

    private static func legacySpecs(forLogicalAccounts logicalAccounts: Set<String>) -> [LegacyAccountSpec] {
        legacySpecs.filter {
            logicalAccounts.contains($0.targetLogicalKey) || logicalAccounts.contains($0.legacyAccount)
        }
    }

    private func probeAndReadLegacySpec(
        _ spec: LegacyAccountSpec,
        dpAvailableForLegacy: inout Bool
    ) -> LegacyProbeReadOutcome {
        let storesToProbe: [Bool] = (spec.checkDataProtection && dpAvailableForLegacy) ? [true, false] : [false]
        var resolvedValue: String?
        var accountFailed = false
        var storesToDeleteForAccount: [Bool] = []

        for useDP in storesToProbe {
            // Once DP already yielded a value for this account, do not prompt/read the redundant login copy;
            // only check metadata so we can remove the duplicate after vault write succeeds.
            if resolvedValue != nil {
                if (try? backend.itemExists(
                    service: service,
                    account: spec.legacyAccount,
                    useDataProtection: useDP
                )) == true {
                    storesToDeleteForAccount.append(useDP)
                }
                continue
            }

            let exists: Bool
            do {
                exists = try backend.itemExists(
                    service: service,
                    account: spec.legacyAccount,
                    useDataProtection: useDP
                )
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) where useDP {
                dpAvailableForLegacy = false
                continue
            } catch {
                accountFailed = true
                break
            }

            guard exists else { continue }

            do {
                if let rawData = try backend.readData(
                    service: service,
                    account: spec.legacyAccount,
                    useDataProtection: useDP
                ) {
                    guard let decoded = String(data: rawData, encoding: .utf8) else {
                        accountFailed = true
                        break
                    }
                    let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        resolvedValue = trimmed
                        storesToDeleteForAccount.append(useDP)
                    }
                }
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) where useDP {
                dpAvailableForLegacy = false
                continue
            } catch {
                accountFailed = true
                break
            }
        }

        return LegacyProbeReadOutcome(
            resolvedValue: resolvedValue,
            storesToDelete: storesToDeleteForAccount,
            failed: accountFailed
        )
    }

    private func migrateVaultDataToDataProtectionBestEffort(_ vaultData: Data) {
        do {
            try backend.upsertData(
                vaultData,
                service: service,
                account: account,
                useDataProtection: true
            )
            try? backend.deleteItem(
                service: service,
                account: account,
                useDataProtection: false
            )
            if let fileURL = localFallbackFileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
            // On macOS, Data Protection reads (`SecItemCopyMatching`) can return `errSecItemNotFound`
            // on unentitled/self-signed builds and only surface `-34018` on write (`SecItemAdd`).
            // Persist to the 0600 local fallback file and delete the login Keychain copy so future launches
            // never prompt again.
            if let fileURL = localFallbackFileURL {
                do {
                    try writeLocalFallbackFile(vaultData, to: fileURL)
                    try? backend.deleteItem(
                        service: service,
                        account: account,
                        useDataProtection: false
                    )
                } catch {
                    // Keep login Keychain copy intact if local file write fails.
                }
            }
        } catch {
            // Keep fallback copy intact if Data Protection migration write fails.
        }
    }

    private func encodeVaultPayload(
        secrets: [String: String],
        pendingLegacyAccounts: [String]
    ) throws -> Data {
        var raw = Self.normalizeSecrets(secrets)
        let canonicalPending = Self.canonicalizePendingLegacyAccounts(pendingLegacyAccounts)
        if !canonicalPending.isEmpty {
            raw[Self.pendingLegacyAccountsMetaKey] = canonicalPending.joined(separator: ",")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(raw)
        } catch {
            throw KeychainError.invalidData
        }
    }

    private func decodeVaultPayload(_ data: Data) throws -> VaultPayload {
        do {
            let decoded = try JSONDecoder().decode([String: String].self, from: data)
            let pendingRaw = decoded[Self.pendingLegacyAccountsMetaKey] ?? ""
            let pendingAccounts = Self.canonicalizePendingLegacyAccounts(
                pendingRaw.split(separator: ",").map(String.init)
            )
            return VaultPayload(
                secrets: Self.normalizeSecrets(decoded),
                pendingLegacyAccounts: pendingAccounts
            )
        } catch {
            throw KeychainError.invalidData
        }
    }
}
