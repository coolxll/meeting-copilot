import Foundation
import Security
import Testing
@testable import MeetingCopilotCore

@Suite("KeychainVault")
struct KeychainVaultTests {
    // MARK: - In-Memory Test Backend

    private final class InMemoryKeychainBackend: KeychainItemBackend, @unchecked Sendable {
        enum OpKind: String, Equatable, Sendable {
            case itemExists
            case readData
            case upsertData
            case deleteItem
        }

        struct RecordedOp: Equatable, Sendable {
            let kind: OpKind
            let service: String
            let account: String
            let useDataProtection: Bool
        }

        struct ItemKey: Hashable, Sendable {
            let service: String
            let account: String
            let useDataProtection: Bool
        }

        private let lock = NSLock()
        private var storage: [ItemKey: Data] = [:]
        private var recordedOps: [RecordedOp] = []
        private var _dataProtectionEntitled: Bool
        private var _existsErrors: [ItemKey: KeychainError] = [:]
        private var _readErrors: [ItemKey: KeychainError] = [:]
        private var _upsertErrors: [ItemKey: KeychainError] = [:]
        private var _deleteErrors: [ItemKey: KeychainError] = [:]

        init(dataProtectionEntitled: Bool = true) {
            self._dataProtectionEntitled = dataProtectionEntitled
        }

        var dataProtectionEntitled: Bool {
            get { lock.withLock { _dataProtectionEntitled } }
            set { lock.withLock { _dataProtectionEntitled = newValue } }
        }

        func seedString(
            _ value: String,
            service: String = KeychainStore.defaultService,
            account: String,
            useDataProtection: Bool = false
        ) {
            seedData(Data(value.utf8), service: service, account: account, useDataProtection: useDataProtection)
        }

        func seedData(
            _ data: Data,
            service: String = KeychainStore.defaultService,
            account: String,
            useDataProtection: Bool = false
        ) {
            lock.withLock {
                storage[ItemKey(service: service, account: account, useDataProtection: useDataProtection)] = data
            }
        }

        func storedData(
            service: String = KeychainStore.defaultService,
            account: String,
            useDataProtection: Bool
        ) -> Data? {
            lock.withLock {
                storage[ItemKey(service: service, account: account, useDataProtection: useDataProtection)]
            }
        }

        func setReadError(
            _ error: KeychainError?,
            service: String = KeychainStore.defaultService,
            account: String,
            useDataProtection: Bool
        ) {
            lock.withLock {
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                _readErrors[key] = error
            }
        }

        func setUpsertError(
            _ error: KeychainError?,
            service: String = KeychainStore.defaultService,
            account: String,
            useDataProtection: Bool
        ) {
            lock.withLock {
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                _upsertErrors[key] = error
            }
        }

        func setExistsError(
            _ error: KeychainError?,
            service: String = KeychainStore.defaultService,
            account: String,
            useDataProtection: Bool
        ) {
            lock.withLock {
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                _existsErrors[key] = error
            }
        }

        func ops() -> [RecordedOp] {
            lock.withLock { recordedOps }
        }

        func resetOps() {
            lock.withLock { recordedOps.removeAll() }
        }

        func itemExists(service: String, account: String, useDataProtection: Bool) throws -> Bool {
            try lock.withLock {
                recordedOps.append(RecordedOp(
                    kind: .itemExists,
                    service: service,
                    account: account,
                    useDataProtection: useDataProtection
                ))
                if useDataProtection && !_dataProtectionEntitled {
                    throw KeychainError.unexpectedStatus(errSecMissingEntitlement)
                }
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                if let err = _existsErrors[key] {
                    throw err
                }
                return storage[key] != nil
            }
        }

        func readData(service: String, account: String, useDataProtection: Bool) throws -> Data? {
            try lock.withLock {
                recordedOps.append(RecordedOp(
                    kind: .readData,
                    service: service,
                    account: account,
                    useDataProtection: useDataProtection
                ))
                if useDataProtection && !_dataProtectionEntitled {
                    throw KeychainError.unexpectedStatus(errSecMissingEntitlement)
                }
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                if let err = _readErrors[key] {
                    throw err
                }
                return storage[key]
            }
        }

        func upsertData(_ data: Data, service: String, account: String, useDataProtection: Bool) throws {
            try lock.withLock {
                recordedOps.append(RecordedOp(
                    kind: .upsertData,
                    service: service,
                    account: account,
                    useDataProtection: useDataProtection
                ))
                if useDataProtection && !_dataProtectionEntitled {
                    throw KeychainError.unexpectedStatus(errSecMissingEntitlement)
                }
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                if let err = _upsertErrors[key] {
                    throw err
                }
                storage[key] = data
            }
        }

        func deleteItem(service: String, account: String, useDataProtection: Bool) throws {
            try lock.withLock {
                recordedOps.append(RecordedOp(
                    kind: .deleteItem,
                    service: service,
                    account: account,
                    useDataProtection: useDataProtection
                ))
                if useDataProtection && !_dataProtectionEntitled {
                    return
                }
                let key = ItemKey(service: service, account: account, useDataProtection: useDataProtection)
                if let err = _deleteErrors[key] {
                    throw err
                }
                storage.removeValue(forKey: key)
            }
        }
    }

    // MARK: - Tests

    @Test("Fresh install makes zero legacy reads and round-trips through a single vault entry")
    func freshInstallZeroLegacyReadsAndSingleVaultRoundTrip() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        #expect(vault.service == KeychainStore.defaultService)
        #expect(vault.account == KeychainSecretsVault.vaultAccount)
        #expect(KeychainSecretsVault.vaultAccount == "secrets_vault_v1")
        #expect(vault.preferDataProtectionKeychain == true)

        let initial = try vault.loadOrMigrateAll()
        #expect(initial == VaultLoadResult(secrets: [:], migratedLegacyAccounts: [], partialLegacyFailures: []))

        let initialOps = backend.ops()
        let legacyReads = initialOps.filter { $0.kind == .readData && $0.account != KeychainSecretsVault.vaultAccount }
        let vaultWrites = initialOps.filter { $0.kind == .upsertData }
        #expect(legacyReads.isEmpty)
        #expect(vaultWrites.isEmpty)

        backend.resetOps()
        try vault.saveAll([
            KeychainStore.asrTokenAccount: "  asr-token-123  \n",
            KeychainStore.bridgePairingTokenAccount: "bridge-hex-abc",
            KeychainStore.openAICompatAPIKeyAccount: "   ", // pruned
            KeychainStore.mcpAuthTokenAccount: "mcp-hex-def",
            KeychainStore.tingwuOfficialJoinURLAccount: "https://tingwu.example.com/join"
        ])

        let writeOps = backend.ops().filter { $0.kind == .upsertData }
        #expect(writeOps.count == 1)
        #expect(writeOps.first?.account == KeychainSecretsVault.vaultAccount)
        #expect(writeOps.first?.useDataProtection == true)

        backend.resetOps()
        let reloaded = try vault.loadOrMigrateAll()
        #expect(reloaded == VaultLoadResult(
            secrets: [
                KeychainStore.asrTokenAccount: "asr-token-123",
                KeychainStore.bridgePairingTokenAccount: "bridge-hex-abc",
                KeychainStore.mcpAuthTokenAccount: "mcp-hex-def",
                KeychainStore.tingwuOfficialJoinURLAccount: "https://tingwu.example.com/join"
            ],
            migratedLegacyAccounts: [],
            partialLegacyFailures: []
        ))

        let reloadOps = backend.ops()
        #expect(reloadOps.count == 1)
        #expect(reloadOps[0].kind == .readData)
        #expect(reloadOps[0].account == KeychainSecretsVault.vaultAccount)
        #expect(reloadOps[0].useDataProtection == true)
    }

    @Test("saveAll with empty secrets writes {} marker so future loads never scan legacy accounts")
    func emptySaveAllWritesMarkerPreventingLegacyScan() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        try vault.saveAll([
            KeychainStore.asrTokenAccount: "   \n "
        ])

        let stored = try #require(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true))
        #expect(String(data: stored, encoding: .utf8) == "{}")

        // Even if a legacy item exists later, vault marker short-circuits before legacy probing.
        backend.seedString("ignored-legacy", account: KeychainStore.asrTokenAccount, useDataProtection: false)
        backend.resetOps()

        let loaded = try vault.loadOrMigrateAll()
        #expect(loaded == VaultLoadResult(secrets: [:], migratedLegacyAccounts: [], partialLegacyFailures: []))
        #expect(backend.ops().count == 1)
        #expect(backend.ops()[0].kind == .readData)
        #expect(backend.ops()[0].account == KeychainSecretsVault.vaultAccount)
    }

    @Test("Legacy migration probes via itemExists, reads only existing items, maps legacy OpenAI key, deletes migrated items, and never touches legacy again")
    func legacyMigrationSelectiveReadMappingAndCleanup() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedString("  asr-legacy  ", account: KeychainStore.asrTokenAccount, useDataProtection: false)
        backend.seedString("bridge-legacy", account: KeychainStore.bridgePairingTokenAccount, useDataProtection: false)
        backend.seedString("sk-legacy-fallback", account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false)
        backend.seedString("mcp-legacy-dp", account: KeychainStore.mcpAuthTokenAccount, useDataProtection: true)
        // Intentionally leave llm.openai_compatible.api_key and tingwu.official_join_url absent.

        let result = try vault.loadOrMigrateAll()

        #expect(result.secrets == [
            KeychainStore.asrTokenAccount: "asr-legacy",
            KeychainStore.bridgePairingTokenAccount: "bridge-legacy",
            KeychainStore.openAICompatAPIKeyAccount: "sk-legacy-fallback",
            KeychainStore.mcpAuthTokenAccount: "mcp-legacy-dp"
        ])
        #expect(result.migratedLegacyAccounts == [
            KeychainStore.asrTokenAccount,
            KeychainStore.bridgePairingTokenAccount,
            KeychainStore.legacyOpenAICompatAPIKeyAccount,
            KeychainStore.mcpAuthTokenAccount
        ])
        #expect(result.partialLegacyFailures.isEmpty)

        let ops = backend.ops()
        let legacyExistsAccounts = Set(ops.filter { $0.kind == .itemExists }.map(\.account))
        #expect(legacyExistsAccounts.contains(KeychainStore.openAICompatAPIKeyAccount))
        #expect(legacyExistsAccounts.contains(KeychainStore.tingwuOfficialJoinURLAccount))

        // Only accounts that actually existed should have been read via readData.
        let legacyReadAccounts = ops
            .filter { $0.kind == .readData && $0.account != KeychainSecretsVault.vaultAccount }
            .map(\.account)
        #expect(legacyReadAccounts == [
            KeychainStore.asrTokenAccount,
            KeychainStore.bridgePairingTokenAccount,
            KeychainStore.legacyOpenAICompatAPIKeyAccount,
            KeychainStore.mcpAuthTokenAccount
        ])
        #expect(!legacyReadAccounts.contains(KeychainStore.openAICompatAPIKeyAccount))
        #expect(!legacyReadAccounts.contains(KeychainStore.tingwuOfficialJoinURLAccount))

        // Exactly 1 vault write occurred.
        let vaultWrites = ops.filter { $0.kind == .upsertData }
        #expect(vaultWrites.count == 1)
        #expect(vaultWrites[0].account == KeychainSecretsVault.vaultAccount)

        // All migrated legacy items were deleted after vault write succeeded.
        #expect(backend.storedData(account: KeychainStore.asrTokenAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.bridgePairingTokenAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.mcpAuthTokenAccount, useDataProtection: true) == nil)

        // Subsequent loadOrMigrateAll makes ZERO legacy calls — strictly 1 vault read.
        backend.resetOps()
        let secondLoad = try vault.loadOrMigrateAll()
        #expect(secondLoad.secrets == result.secrets)
        #expect(secondLoad.migratedLegacyAccounts.isEmpty)
        #expect(secondLoad.partialLegacyFailures.isEmpty)
        #expect(backend.ops() == [
            InMemoryKeychainBackend.RecordedOp(
                kind: .readData,
                service: KeychainStore.defaultService,
                account: KeychainSecretsVault.vaultAccount,
                useDataProtection: true
            )
        ])
    }

    @Test("Primary OpenAI API key takes precedence over legacy fallback without reading fallback")
    func primaryOpenAIKeyPrecedenceSkipsFallbackRead() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedString("sk-primary-new", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
        backend.seedString("sk-legacy-old", account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false)

        let result = try vault.loadOrMigrateAll()
        #expect(result.secrets == [KeychainStore.openAICompatAPIKeyAccount: "sk-primary-new"])
        #expect(result.migratedLegacyAccounts == [KeychainStore.openAICompatAPIKeyAccount])
        #expect(result.partialLegacyFailures.isEmpty)

        // Fallback was never decrypted via readData (no redundant Keychain password prompt).
        let fallbackReads = backend.ops().filter {
            $0.kind == .readData && $0.account == KeychainStore.legacyOpenAICompatAPIKeyAccount
        }
        #expect(fallbackReads.isEmpty)

        // Both primary and superseded fallback were cleaned up after vault persistence.
        #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false) == nil)
    }

    @Test("Partial legacy read failure preserves failed legacy item, migrates readable items, and reports failure")
    func partialLegacyReadFailurePreservesFailedItem() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedString("asr-readable", account: KeychainStore.asrTokenAccount, useDataProtection: false)
        backend.seedString("sk-canceled", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
        backend.seedString("sk-fallback-untouched", account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false)
        backend.seedString("https://tingwu.example/room", account: KeychainStore.tingwuOfficialJoinURLAccount, useDataProtection: false)

        backend.setReadError(
            .unexpectedStatus(errSecUserCanceled),
            account: KeychainStore.openAICompatAPIKeyAccount,
            useDataProtection: false
        )

        let result = try vault.loadOrMigrateAll()
        #expect(result.secrets == [
            KeychainStore.asrTokenAccount: "asr-readable",
            KeychainStore.tingwuOfficialJoinURLAccount: "https://tingwu.example/room"
        ])
        #expect(result.migratedLegacyAccounts == [
            KeychainStore.asrTokenAccount,
            KeychainStore.tingwuOfficialJoinURLAccount
        ])
        #expect(result.partialLegacyFailures == [KeychainStore.openAICompatAPIKeyAccount])

        // Readable items were migrated and deleted.
        #expect(backend.storedData(account: KeychainStore.asrTokenAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.tingwuOfficialJoinURLAccount, useDataProtection: false) == nil)

        // Failed item (and its fallback) MUST NOT be deleted.
        #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == Data("sk-canceled".utf8))
        #expect(backend.storedData(account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false) == Data("sk-fallback-untouched".utf8))

        // Vault now contains the readable items.
        let reloaded = try vault.loadOrMigrateAll()
        #expect(reloaded.secrets == result.secrets)
    }

    @Test("When all legacy reads fail, vault marker is not written and legacy item stays intact")
    func allLegacyReadsFailDoesNotWriteEmptyVaultMarker() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedString("asr-locked", account: KeychainStore.asrTokenAccount, useDataProtection: false)
        backend.setReadError(
            .unexpectedStatus(errSecUserCanceled),
            account: KeychainStore.asrTokenAccount,
            useDataProtection: false
        )

        let result = try vault.loadOrMigrateAll()
        #expect(result.secrets.isEmpty)
        #expect(result.migratedLegacyAccounts.isEmpty)
        #expect(result.partialLegacyFailures == [KeychainStore.asrTokenAccount])

        // Vault must not exist yet so future launches can retry migration.
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true) == nil)
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.asrTokenAccount, useDataProtection: false) == Data("asr-locked".utf8))
    }

    @Test("Vault write failure during legacy migration preserves all legacy items without deletion")
    func vaultWriteFailurePreservesAllLegacyItems() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedString("asr-safe", account: KeychainStore.asrTokenAccount, useDataProtection: false)
        backend.seedString("bridge-safe", account: KeychainStore.bridgePairingTokenAccount, useDataProtection: false)
        backend.setUpsertError(
            .unexpectedStatus(errSecInteractionNotAllowed),
            account: KeychainSecretsVault.vaultAccount,
            useDataProtection: true
        )

        #expect(throws: KeychainError.unexpectedStatus(errSecInteractionNotAllowed)) {
            _ = try vault.loadOrMigrateAll()
        }

        // Neither legacy account was deleted because vault write did not succeed.
        #expect(backend.storedData(account: KeychainStore.asrTokenAccount, useDataProtection: false) == Data("asr-safe".utf8))
        #expect(backend.storedData(account: KeychainStore.bridgePairingTokenAccount, useDataProtection: false) == Data("bridge-safe".utf8))
        let deletes = backend.ops().filter { $0.kind == .deleteItem }
        #expect(deletes.isEmpty)
    }

    @Test("Vault read error prevents update() from clobbering stored secrets")
    func vaultReadErrorPreventsUpdateClobber() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        try vault.saveAll([
            KeychainStore.asrTokenAccount: "asr-keep",
            KeychainStore.mcpAuthTokenAccount: "mcp-keep"
        ])

        backend.setReadError(
            .unexpectedStatus(errSecAuthFailed),
            account: KeychainSecretsVault.vaultAccount,
            useDataProtection: true
        )
        backend.resetOps()

        var transformCalled = false
        #expect(throws: KeychainError.unexpectedStatus(errSecAuthFailed)) {
            _ = try vault.update { secrets in
                transformCalled = true
                secrets[KeychainStore.openAICompatAPIKeyAccount] = "sk-new"
            }
        }

        #expect(transformCalled == false)
        #expect(backend.ops().filter { $0.kind == .upsertData }.isEmpty)

        // Restore read access and confirm original secrets were never clobbered.
        backend.setReadError(nil, account: KeychainSecretsVault.vaultAccount, useDataProtection: true)
        let intact = try vault.loadOrMigrateAll()
        #expect(intact.secrets == [
            KeychainStore.asrTokenAccount: "asr-keep",
            KeychainStore.mcpAuthTokenAccount: "mcp-keep"
        ])
    }

    @Test("update() mutates, trims, prunes empty entries, and performs a single write")
    func updateTrimsPrunesAndWritesOnce() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        // Works when vault does not exist yet (starts from empty dict).
        let first = try vault.update { secrets in
            secrets[KeychainStore.asrTokenAccount] = "  asr-1  "
            secrets[KeychainStore.mcpAuthTokenAccount] = "mcp-1"
            secrets[KeychainStore.openAICompatAPIKeyAccount] = "   "
        }
        #expect(first == [
            KeychainStore.asrTokenAccount: "asr-1",
            KeychainStore.mcpAuthTokenAccount: "mcp-1"
        ])

        backend.resetOps()
        let second = try vault.update { secrets in
            secrets[KeychainStore.asrTokenAccount] = "" // pruned
            secrets[KeychainStore.openAICompatAPIKeyAccount] = " sk-updated \n"
        }
        #expect(second == [
            KeychainStore.mcpAuthTokenAccount: "mcp-1",
            KeychainStore.openAICompatAPIKeyAccount: "sk-updated"
        ])
        #expect(backend.ops().filter { $0.kind == .upsertData }.count == 1)

        // Clearing all secrets leaves a valid {} vault marker.
        let cleared = try vault.update { secrets in
            secrets.removeAll()
        }
        #expect(cleared.isEmpty)
        let raw = try #require(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true))
        #expect(String(data: raw, encoding: .utf8) == "{}")
    }

    @Test("Data Protection -34018 falls back to login Keychain and auto-migrates when DP becomes available")
    func dataProtectionFallbackAndAutoMigration() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: false)
        let vault = KeychainSecretsVault(backend: backend)

        // Seed a legacy MCP token in login Keychain while unentitled (-34018).
        backend.seedString("mcp-login-legacy", account: KeychainStore.mcpAuthTokenAccount, useDataProtection: false)

        let migrated = try vault.loadOrMigrateAll()
        #expect(migrated.secrets == [KeychainStore.mcpAuthTokenAccount: "mcp-login-legacy"])
        #expect(migrated.migratedLegacyAccounts == [KeychainStore.mcpAuthTokenAccount])
        #expect(migrated.partialLegacyFailures.isEmpty)

        // Vault landed in login Keychain (not DP), and legacy login item was cleaned up.
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true) == nil)
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) != nil)
        #expect(backend.storedData(account: KeychainStore.mcpAuthTokenAccount, useDataProtection: false) == nil)

        // Writing while still unentitled continues falling back to login Keychain cleanly.
        try vault.saveAll([
            KeychainStore.asrTokenAccount: "asr-login",
            KeychainStore.mcpAuthTokenAccount: "mcp-login-legacy"
        ])
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true) == nil)
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) != nil)

        // Now simulate running an entitled build where Data Protection Keychain is available.
        backend.dataProtectionEntitled = true
        backend.resetOps()

        let autoMigrated = try vault.loadOrMigrateAll()
        #expect(autoMigrated.secrets == [
            KeychainStore.asrTokenAccount: "asr-login",
            KeychainStore.mcpAuthTokenAccount: "mcp-login-legacy"
        ])
        #expect(autoMigrated.migratedLegacyAccounts.isEmpty)
        #expect(autoMigrated.partialLegacyFailures.isEmpty)

        // Vault has been moved into Data Protection Keychain and removed from login Keychain.
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true) != nil)
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) == nil)

        // Next load hits DP directly in 1 call and never touches login Keychain.
        backend.resetOps()
        let dpLoad = try vault.loadOrMigrateAll()
        #expect(dpLoad.secrets == autoMigrated.secrets)
        #expect(backend.ops() == [
            InMemoryKeychainBackend.RecordedOp(
                kind: .readData,
                service: KeychainStore.defaultService,
                account: KeychainSecretsVault.vaultAccount,
                useDataProtection: true
            )
        ])
    }

    @Test("Corrupt vault payload throws invalidData without scanning legacy accounts or overwriting")
    func corruptVaultPayloadThrowsInvalidData() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedData(Data("not-valid-json".utf8), account: KeychainSecretsVault.vaultAccount, useDataProtection: true)
        backend.seedString("legacy-asr", account: KeychainStore.asrTokenAccount, useDataProtection: false)

        #expect(throws: KeychainError.invalidData) {
            _ = try vault.loadOrMigrateAll()
        }
        #expect(backend.ops().filter { $0.account != KeychainSecretsVault.vaultAccount }.isEmpty)

        #expect(throws: KeychainError.invalidData) {
            _ = try vault.update { $0[KeychainStore.asrTokenAccount] = "overwrite-attempt" }
        }
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true) == Data("not-valid-json".utf8))
    }

    @Test("Partial legacy migration failure retries only the failed account on next load, then makes zero legacy calls")
    func partialLegacyFailureRetriesOnlyFailedAccountThenZeroLegacyCalls() throws {
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let vault = KeychainSecretsVault(backend: backend)

        backend.seedString("asr-run1", account: KeychainStore.asrTokenAccount, useDataProtection: false)
        backend.seedString("sk-locked-run1", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
        backend.setReadError(
            .unexpectedStatus(errSecAuthFailed),
            account: KeychainStore.openAICompatAPIKeyAccount,
            useDataProtection: false
        )

        // Run 1: ASR migrates, OpenAI fails and is recorded as pending (stripped from public secrets).
        let run1 = try vault.loadOrMigrateAll()
        #expect(run1.secrets == [KeychainStore.asrTokenAccount: "asr-run1"])
        #expect(run1.secrets[KeychainSecretsVault.pendingLegacyAccountsMetaKey] == nil)
        #expect(run1.migratedLegacyAccounts == [KeychainStore.asrTokenAccount])
        #expect(run1.partialLegacyFailures == [KeychainStore.openAICompatAPIKeyAccount])
        #expect(backend.storedData(account: KeychainStore.asrTokenAccount, useDataProtection: false) == nil)
        #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == Data("sk-locked-run1".utf8))

        let rawAfterRun1 = try #require(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true))
        let decodedAfterRun1 = try JSONDecoder().decode([String: String].self, from: rawAfterRun1)
        #expect(decodedAfterRun1[KeychainSecretsVault.pendingLegacyAccountsMetaKey] == KeychainStore.openAICompatAPIKeyAccount)

        // While still locked, a subsequent load retries ONLY the failed account and keeps reporting partialLegacyFailures.
        backend.resetOps()
        let stillLocked = try vault.loadOrMigrateAll()
        #expect(stillLocked.secrets == [KeychainStore.asrTokenAccount: "asr-run1"])
        #expect(stillLocked.migratedLegacyAccounts.isEmpty)
        #expect(stillLocked.partialLegacyFailures == [KeychainStore.openAICompatAPIKeyAccount])
        let stillLockedLegacyAccounts = Set(
            backend.ops()
                .filter { $0.account != KeychainSecretsVault.vaultAccount }
                .map(\.account)
        )
        #expect(stillLockedLegacyAccounts == [KeychainStore.openAICompatAPIKeyAccount])
        #expect(backend.ops().filter { $0.kind == .upsertData }.isEmpty)

        // Run 2: Unlock OpenAI legacy item; loadOrMigrateAll retries ONLY that account, merges, clears pending, and deletes legacy item.
        backend.setReadError(nil, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
        backend.resetOps()

        let run2 = try vault.loadOrMigrateAll()
        #expect(run2.secrets == [
            KeychainStore.asrTokenAccount: "asr-run1",
            KeychainStore.openAICompatAPIKeyAccount: "sk-locked-run1"
        ])
        #expect(run2.migratedLegacyAccounts == [KeychainStore.openAICompatAPIKeyAccount])
        #expect(run2.partialLegacyFailures.isEmpty)

        let run2LegacyAccounts = Set(
            backend.ops()
                .filter { $0.account != KeychainSecretsVault.vaultAccount }
                .map(\.account)
        )
        #expect(run2LegacyAccounts == [KeychainStore.openAICompatAPIKeyAccount])
        #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == nil)

        let rawAfterRun2 = try #require(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true))
        let decodedAfterRun2 = try JSONDecoder().decode([String: String].self, from: rawAfterRun2)
        #expect(decodedAfterRun2[KeychainSecretsVault.pendingLegacyAccountsMetaKey] == nil)

        // Run 3: Zero legacy Keychain calls — strictly 1 vault read.
        backend.resetOps()
        let run3 = try vault.loadOrMigrateAll()
        #expect(run3 == VaultLoadResult(
            secrets: [
                KeychainStore.asrTokenAccount: "asr-run1",
                KeychainStore.openAICompatAPIKeyAccount: "sk-locked-run1"
            ],
            migratedLegacyAccounts: [],
            partialLegacyFailures: []
        ))
        #expect(backend.ops() == [
            InMemoryKeychainBackend.RecordedOp(
                kind: .readData,
                service: KeychainStore.defaultService,
                account: KeychainSecretsVault.vaultAccount,
                useDataProtection: true
            )
        ])
    }

    @Test("Explicit user replacement or clearing via update() clears pending legacy marker, deletes stale legacy items, and preserves unrelated pending accounts")
    func updateReplacingOrClearingPendingKeyOverridesStaleLegacyItem() throws {
        // Case A: Explicit replacement of OpenAI key clears both primary & fallback legacy items while preserving unrelated pending Tingwu URL.
        do {
            let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
            let vault = KeychainSecretsVault(backend: backend)

            backend.seedString("asr-ok", account: KeychainStore.asrTokenAccount, useDataProtection: false)
            backend.seedString("sk-stale-primary", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.seedString("sk-stale-fallback", account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false)
            backend.seedString("https://tingwu.pending", account: KeychainStore.tingwuOfficialJoinURLAccount, useDataProtection: false)
            backend.setReadError(.unexpectedStatus(errSecAuthFailed), account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setReadError(.unexpectedStatus(errSecAuthFailed), account: KeychainStore.tingwuOfficialJoinURLAccount, useDataProtection: false)

            let run1 = try vault.loadOrMigrateAll()
            #expect(run1.secrets == [KeychainStore.asrTokenAccount: "asr-ok"])
            #expect(run1.partialLegacyFailures == [
                KeychainStore.openAICompatAPIKeyAccount,
                KeychainStore.tingwuOfficialJoinURLAccount
            ])

            // User explicitly sets a new OpenAI API key.
            let updated = try vault.update { secrets in
                secrets[KeychainStore.openAICompatAPIKeyAccount] = "sk-user-new"
            }
            #expect(updated == [
                KeychainStore.asrTokenAccount: "asr-ok",
                KeychainStore.openAICompatAPIKeyAccount: "sk-user-new"
            ])
            // Both stale OpenAI legacy items were deleted, while unrelated pending Tingwu item stays intact.
            #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == nil)
            #expect(backend.storedData(account: KeychainStore.legacyOpenAICompatAPIKeyAccount, useDataProtection: false) == nil)
            #expect(backend.storedData(account: KeychainStore.tingwuOfficialJoinURLAccount, useDataProtection: false) == Data("https://tingwu.pending".utf8))

            // Unlock remaining pending account; next load recovers Tingwu without touching OpenAI replacement.
            backend.setReadError(nil, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setReadError(nil, account: KeychainStore.tingwuOfficialJoinURLAccount, useDataProtection: false)
            backend.resetOps()

            let run2 = try vault.loadOrMigrateAll()
            #expect(run2.secrets == [
                KeychainStore.asrTokenAccount: "asr-ok",
                KeychainStore.openAICompatAPIKeyAccount: "sk-user-new",
                KeychainStore.tingwuOfficialJoinURLAccount: "https://tingwu.pending"
            ])
            #expect(run2.migratedLegacyAccounts == [KeychainStore.tingwuOfficialJoinURLAccount])
            #expect(run2.partialLegacyFailures.isEmpty)
            let run2LegacyAccounts = Set(
                backend.ops()
                    .filter { $0.account != KeychainSecretsVault.vaultAccount }
                    .map(\.account)
            )
            #expect(run2LegacyAccounts == [KeychainStore.tingwuOfficialJoinURLAccount])
        }

        // Case B: Explicit clearing via empty assignment (`vault[key] = ""`) clears pending marker and deletes stale legacy item.
        do {
            let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
            let vault = KeychainSecretsVault(backend: backend)

            backend.seedString("asr-ok", account: KeychainStore.asrTokenAccount, useDataProtection: false)
            backend.seedString("sk-stale", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setReadError(.unexpectedStatus(errSecAuthFailed), account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            _ = try vault.loadOrMigrateAll()
            backend.setReadError(nil, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            let updated = try vault.update { secrets in
                secrets[KeychainStore.openAICompatAPIKeyAccount] = ""
            }
            #expect(updated == [KeychainStore.asrTokenAccount: "asr-ok"])
            #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == nil)

            backend.resetOps()
            let reloaded = try vault.loadOrMigrateAll()
            #expect(reloaded == VaultLoadResult(
                secrets: [KeychainStore.asrTokenAccount: "asr-ok"],
                migratedLegacyAccounts: [],
                partialLegacyFailures: []
            ))
            #expect(backend.ops().count == 1)
            #expect(backend.ops()[0].account == KeychainSecretsVault.vaultAccount)
        }

        // Case C: Explicit clearing via `clearedLogicalAccounts` + `removeValue` clears pending marker and deletes stale legacy item.
        do {
            let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
            let vault = KeychainSecretsVault(backend: backend)

            backend.seedString("asr-ok", account: KeychainStore.asrTokenAccount, useDataProtection: false)
            backend.seedString("sk-stale", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setReadError(.unexpectedStatus(errSecAuthFailed), account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            _ = try vault.loadOrMigrateAll()
            backend.setReadError(nil, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            let updated = try vault.update(clearedLogicalAccounts: [KeychainStore.openAICompatAPIKeyAccount]) { secrets in
                secrets.removeValue(forKey: KeychainStore.openAICompatAPIKeyAccount)
            }
            #expect(updated == [KeychainStore.asrTokenAccount: "asr-ok"])
            #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == nil)

            backend.resetOps()
            let reloaded = try vault.loadOrMigrateAll()
            #expect(reloaded == VaultLoadResult(
                secrets: [KeychainStore.asrTokenAccount: "asr-ok"],
                migratedLegacyAccounts: [],
                partialLegacyFailures: []
            ))
            #expect(backend.ops().count == 1)
            #expect(backend.ops()[0].account == KeychainSecretsVault.vaultAccount)
        }
    }

    @Test("Pending legacy account removed externally drops marker cleanly and write failure during retry preserves legacy item")
    func pendingLegacyExternalDeletionAndRetryWriteFailure() throws {
        // External deletion: pending item disappears before Run 2 -> marker dropped, Run 3 makes 0 legacy calls.
        do {
            let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
            let vault = KeychainSecretsVault(backend: backend)

            backend.seedString("asr-ok", account: KeychainStore.asrTokenAccount, useDataProtection: false)
            backend.seedString("sk-vanished", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setReadError(.unexpectedStatus(errSecAuthFailed), account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            _ = try vault.loadOrMigrateAll()
            backend.setReadError(nil, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            try backend.deleteItem(service: KeychainStore.defaultService, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            let run2 = try vault.loadOrMigrateAll()
            #expect(run2 == VaultLoadResult(
                secrets: [KeychainStore.asrTokenAccount: "asr-ok"],
                migratedLegacyAccounts: [],
                partialLegacyFailures: []
            ))

            backend.resetOps()
            let run3 = try vault.loadOrMigrateAll()
            #expect(run3.secrets == [KeychainStore.asrTokenAccount: "asr-ok"])
            #expect(backend.ops().count == 1)
            #expect(backend.ops()[0].account == KeychainSecretsVault.vaultAccount)
        }

        // Vault write failure during retry MUST NOT delete the recovered legacy item.
        do {
            let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
            let vault = KeychainSecretsVault(backend: backend)

            backend.seedString("asr-ok", account: KeychainStore.asrTokenAccount, useDataProtection: false)
            backend.seedString("sk-safe", account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setReadError(.unexpectedStatus(errSecAuthFailed), account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)

            _ = try vault.loadOrMigrateAll()
            backend.setReadError(nil, account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false)
            backend.setUpsertError(.unexpectedStatus(errSecInteractionNotAllowed), account: KeychainSecretsVault.vaultAccount, useDataProtection: true)

            #expect(throws: KeychainError.unexpectedStatus(errSecInteractionNotAllowed)) {
                _ = try vault.loadOrMigrateAll()
            }
            #expect(backend.storedData(account: KeychainStore.openAICompatAPIKeyAccount, useDataProtection: false) == Data("sk-safe".utf8))
        }
    }

    @Test("Unentitled build uses 0600 local fallback file, migrates once from login Keychain, and avoids future login Keychain reads")
    func localFallbackFileMigratesOnceAndAvoidsLoginKeychain() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-local-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("secrets_vault.json")

        let backend = InMemoryKeychainBackend(dataProtectionEntitled: false)
        let vault = KeychainSecretsVault(
            localFallbackFileURL: fileURL,
            backend: backend
        )

        // Seed an existing login.keychain-db consolidated vault to simulate pre-upgrade state.
        let seededPayload = try JSONSerialization.data(withJSONObject: [
            KeychainStore.asrTokenAccount: "asr-from-login",
            KeychainStore.openAICompatAPIKeyAccount: "sk-from-login"
        ])
        backend.seedData(seededPayload, account: KeychainSecretsVault.vaultAccount, useDataProtection: false)

        // 1. First load migrates login.keychain-db -> 0600 local file and removes login.keychain-db copy.
        let firstLoad = try vault.loadOrMigrateAll()
        #expect(firstLoad.secrets[KeychainStore.asrTokenAccount] == "asr-from-login")
        #expect(firstLoad.secrets[KeychainStore.openAICompatAPIKeyAccount] == "sk-from-login")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) == nil)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        // 2. Subsequent load reads ONLY the local file (zero login.keychain-db reads!).
        backend.resetOps()
        let secondLoad = try vault.loadOrMigrateAll()
        #expect(secondLoad.secrets == firstLoad.secrets)
        let loginReads = backend.ops().filter { $0.useDataProtection == false && $0.kind == .readData }
        #expect(loginReads.isEmpty)

        // 3. Updates write to the local 0600 file without writing back to login.keychain-db.
        backend.resetOps()
        try vault.saveAll([
            KeychainStore.asrTokenAccount: "asr-updated",
            KeychainStore.mcpAuthTokenAccount: "mcp-123"
        ])
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) == nil)
        let thirdLoad = try vault.loadOrMigrateAll()
        #expect(thirdLoad.secrets == [
            KeychainStore.asrTokenAccount: "asr-updated",
            KeychainStore.mcpAuthTokenAccount: "mcp-123"
        ])

        // 4. Upgrading to an entitled build migrates the local file into Data Protection Keychain and removes the file.
        let entitledBackend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        let entitledVault = KeychainSecretsVault(
            localFallbackFileURL: fileURL,
            backend: entitledBackend
        )
        let migratedToDP = try entitledVault.loadOrMigrateAll()
        #expect(migratedToDP.secrets == thirdLoad.secrets)
        #expect(entitledBackend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: true) != nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test("Migrates login Keychain to 0600 local file when DP read returns itemNotFound but DP write throws -34018")
    func localFallbackFileMigratesWhenDPReadReturnsNotFoundAndWriteThrowsMissingEntitlement() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-local-vault-dpwrite-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("secrets_vault.json")

        // Simulate macOS secd behavior on self-signed builds:
        // DP read returns nil (errSecItemNotFound), while DP upsert throws errSecMissingEntitlement (-34018).
        let backend = InMemoryKeychainBackend(dataProtectionEntitled: true)
        backend.setUpsertError(
            .unexpectedStatus(errSecMissingEntitlement),
            account: KeychainSecretsVault.vaultAccount,
            useDataProtection: true
        )
        let seededPayload = try JSONSerialization.data(withJSONObject: [
            KeychainStore.asrTokenAccount: "asr-migrated",
            KeychainStore.openAICompatAPIKeyAccount: "sk-migrated"
        ])
        backend.seedData(seededPayload, account: KeychainSecretsVault.vaultAccount, useDataProtection: false)

        let vault = KeychainSecretsVault(localFallbackFileURL: fileURL, backend: backend)
        let firstLoad = try vault.loadOrMigrateAll()
        #expect(firstLoad.secrets[KeychainStore.asrTokenAccount] == "asr-migrated")
        #expect(firstLoad.secrets[KeychainStore.openAICompatAPIKeyAccount] == "sk-migrated")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(backend.storedData(account: KeychainSecretsVault.vaultAccount, useDataProtection: false) == nil)

        // Next load reads directly from the 0600 local file with zero login.keychain-db reads.
        backend.resetOps()
        let secondLoad = try vault.loadOrMigrateAll()
        #expect(secondLoad.secrets == firstLoad.secrets)
        let loginReads = backend.ops().filter { $0.useDataProtection == false && $0.kind == .readData }
        #expect(loginReads.isEmpty)
    }
}
