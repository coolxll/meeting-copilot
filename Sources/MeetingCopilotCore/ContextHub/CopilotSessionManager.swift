import Foundation

// MARK: - Copilot Card & Thread State Models

public enum CopilotCardMode: String, Codable, Sendable, Equatable {
    case sameThreadDelta = "same_thread_delta"
    case rollingWindow = "rolling_window"
    case radarInsight = "radar_insight"
    case summary = "summary"

    public var badgeTitle: String {
        switch self {
        case .sameThreadDelta: return "同线程"
        case .rollingWindow: return "滑窗3m"
        case .radarInsight: return "💡主动参谋"
        case .summary: return "终稿纪要"
        }
    }
}

public struct CopilotProviderResponse: Codable, Sendable, Equatable {
    public let provider: CopilotProviderID
    public var text: String
    public var isStreaming: Bool
    public var errorMessage: String?
    public var externalUrl: String?

    public init(
        provider: CopilotProviderID,
        text: String = "",
        isStreaming: Bool = false,
        errorMessage: String? = nil,
        externalUrl: String? = nil
    ) {
        self.provider = provider
        self.text = text
        self.isStreaming = isStreaming
        self.errorMessage = errorMessage
        self.externalUrl = externalUrl
    }
}

public struct CopilotCard: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let title: String
    public let preset: CopilotPreset?
    public let mode: CopilotCardMode
    public let providers: [CopilotProviderID]
    public var responses: [CopilotProviderID: CopilotProviderResponse]
    public var targetTimestampSec: Double?
    public var radarCategory: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case title
        case preset
        case mode
        case providers
        case responses
        case targetTimestampSec
        case radarCategory
    }

    public init(
        id: String = "card_\(UUID().uuidString.prefix(8))",
        timestamp: Date = Date(),
        title: String,
        preset: CopilotPreset? = nil,
        mode: CopilotCardMode,
        providers: [CopilotProviderID],
        responses: [CopilotProviderID: CopilotProviderResponse] = [:],
        targetTimestampSec: Double? = nil,
        radarCategory: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.preset = preset
        self.mode = mode
        self.providers = providers
        self.responses = responses
        self.targetTimestampSec = targetTimestampSec
        self.radarCategory = radarCategory
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.title = try container.decode(String.self, forKey: .title)
        self.preset = try container.decodeIfPresent(CopilotPreset.self, forKey: .preset)
        self.mode = try container.decode(CopilotCardMode.self, forKey: .mode)
        self.providers = try container.decode([CopilotProviderID].self, forKey: .providers)
        let rawMap = try container.decodeIfPresent([String: CopilotProviderResponse].self, forKey: .responses) ?? [:]
        var mapped: [CopilotProviderID: CopilotProviderResponse] = [:]
        for (key, value) in rawMap {
            if let pid = CopilotProviderID(rawValue: key) {
                mapped[pid] = value
            }
        }
        self.responses = mapped
        self.targetTimestampSec = try container.decodeIfPresent(Double.self, forKey: .targetTimestampSec)
        self.radarCategory = try container.decodeIfPresent(String.self, forKey: .radarCategory)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(preset, forKey: .preset)
        try container.encode(mode, forKey: .mode)
        try container.encode(providers, forKey: .providers)
        var stringMap: [String: CopilotProviderResponse] = [:]
        for (key, value) in responses {
            stringMap[key.rawValue] = value
        }
        try container.encode(stringMap, forKey: .responses)
        try container.encodeIfPresent(targetTimestampSec, forKey: .targetTimestampSec)
        try container.encodeIfPresent(radarCategory, forKey: .radarCategory)
    }

    public var isAnyStreaming: Bool {
        responses.values.contains(where: \.isStreaming)
    }
}

public struct ProviderThreadState: Codable, Sendable, Equatable {
    public var cursor: CopilotThreadCursor?
    public var sentChunkIds: Set<String>
    public var sentBookmarkIds: Set<String>
    public var bootstrapped: Bool
    public var updatedAt: Date

    public init(
        cursor: CopilotThreadCursor? = nil,
        sentChunkIds: Set<String> = [],
        sentBookmarkIds: Set<String> = [],
        bootstrapped: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.cursor = cursor
        self.sentChunkIds = sentChunkIds
        self.sentBookmarkIds = sentBookmarkIds
        self.bootstrapped = bootstrapped
        self.updatedAt = updatedAt
    }
}

public struct PersistedCopilotThreads: Codable, Sendable, Equatable {
    public let sessionId: String
    public var threads: [String: ProviderThreadState]
    public var updatedAt: Date

    public init(
        sessionId: String,
        threads: [String: ProviderThreadState] = [:],
        updatedAt: Date = Date()
    ) {
        self.sessionId = sessionId
        self.threads = threads
        self.updatedAt = updatedAt
    }
}

public enum CopilotSessionManagerError: Error, LocalizedError, Sendable, Equatable {
    case egressDisabled
    case sidebarWebRequestFailed(provider: CopilotProviderID, message: String)
    case emptySidebarWebResponse(provider: CopilotProviderID)

    public var errorDescription: String? {
        switch self {
        case .egressDisabled:
            return "本场已关闭 AI 外发，已拦截远端 AI 请求"
        case .sidebarWebRequestFailed(let provider, let message):
            return "\(provider.displayName) 侧边栏请求失败：\(message)"
        case .emptySidebarWebResponse(let provider):
            return "\(provider.displayName) 侧边栏返回空响应"
        }
    }
}

// MARK: - Multi-Model Same-Thread Orchestrator

public actor CopilotSessionManager {
    public static let threadsFilename = "copilot_threads.json"
    public static let defaultMaxDeltaWindowSeconds: TimeInterval = 180
    public static let defaultMaxDeltaChars: Int = 8_000

    private struct ThreadLockKey: Hashable {
        let sessionId: String
        let provider: CopilotProviderID
        let role: CopilotThreadRole
    }

    private struct LockWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let store: SessionStore
    private let contextPackLoader: ContextPackLoader
    private var isEgressAllowedProvider: (@Sendable () async -> Bool)?
    private var cache: [String: PersistedCopilotThreads] = [:]
    private var activeRequestIds: [String] = []
    private var lockedKeys: Set<ThreadLockKey> = []
    private var lockWaiters: [ThreadLockKey: [LockWaiter]] = [:]

    public init(
        store: SessionStore,
        contextPackLoader: ContextPackLoader = ContextPackLoader(),
        isEgressAllowed: (@Sendable () async -> Bool)? = nil
    ) {
        self.store = store
        self.contextPackLoader = contextPackLoader
        self.isEgressAllowedProvider = isEgressAllowed
    }

    public func setEgressAllowedProvider(_ provider: (@Sendable () async -> Bool)?) {
        self.isEgressAllowedProvider = provider
    }

    private func ensureEgressAllowed(sessionMetadata: SessionMetadata? = nil) async throws {
        if let provider = isEgressAllowedProvider {
            guard await provider() else {
                throw CopilotSessionManagerError.egressDisabled
            }
        }
        if sessionMetadata?.aiEgressDisabled == true {
            throw CopilotSessionManagerError.egressDisabled
        }
    }

    public static func threadKey(provider: CopilotProviderID, role: CopilotThreadRole) -> String {
        "\(provider.rawValue)::\(role.rawValue)"
    }

    private static func resolveThreadState(
        from threads: [String: ProviderThreadState],
        provider: CopilotProviderID,
        role: CopilotThreadRole
    ) -> ProviderThreadState {
        let primaryKey = threadKey(provider: provider, role: role)
        if let state = threads[primaryKey] {
            return state
        }
        if role == .qa, let legacyState = threads[provider.rawValue] {
            return legacyState
        }
        return ProviderThreadState()
    }

    private static func lockKeyAscending(_ lhs: ThreadLockKey, _ rhs: ThreadLockKey) -> Bool {
        if lhs.sessionId != rhs.sessionId { return lhs.sessionId < rhs.sessionId }
        if lhs.provider.rawValue != rhs.provider.rawValue { return lhs.provider.rawValue < rhs.provider.rawValue }
        return lhs.role.rawValue < rhs.role.rawValue
    }

    // MARK: - Per-(Session, Provider, Role) Deadlock-Free FIFO Serialization Locks

    private func acquireLocks(
        sessionId: String,
        providers: [CopilotProviderID],
        roles: [CopilotThreadRole]
    ) async throws {
        var keys: [ThreadLockKey] = []
        keys.reserveCapacity(providers.count * roles.count)
        for provider in providers {
            for role in roles {
                keys.append(ThreadLockKey(sessionId: sessionId, provider: provider, role: role))
            }
        }
        let ordered = Array(Set(keys)).sorted(by: Self.lockKeyAscending)
        var acquired: [ThreadLockKey] = []
        do {
            for key in ordered {
                try Task.checkCancellation()
                if lockedKeys.contains(key) {
                    let waiterId = UUID()
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            if Task.isCancelled {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
                            if !lockedKeys.contains(key) {
                                lockedKeys.insert(key)
                                continuation.resume()
                                return
                            }
                            lockWaiters[key, default: []].append(LockWaiter(id: waiterId, continuation: continuation))
                        }
                    } onCancel: {
                        Task {
                            await self.cancelLockWaiter(key: key, waiterId: waiterId)
                        }
                    }
                    acquired.append(key)
                } else {
                    lockedKeys.insert(key)
                    acquired.append(key)
                }
            }
        } catch {
            releaseLockKeys(acquired)
            throw error
        }
    }

    private func cancelLockWaiter(key: ThreadLockKey, waiterId: UUID) {
        guard var queue = lockWaiters[key],
              let idx = queue.firstIndex(where: { $0.id == waiterId }) else {
            return
        }
        let waiter = queue.remove(at: idx)
        if queue.isEmpty {
            lockWaiters.removeValue(forKey: key)
        } else {
            lockWaiters[key] = queue
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseLocks(
        sessionId: String,
        providers: [CopilotProviderID],
        roles: [CopilotThreadRole]
    ) {
        var keys: [ThreadLockKey] = []
        keys.reserveCapacity(providers.count * roles.count)
        for provider in providers {
            for role in roles {
                keys.append(ThreadLockKey(sessionId: sessionId, provider: provider, role: role))
            }
        }
        releaseLockKeys(keys)
    }

    private func releaseLockKeys(_ keys: [ThreadLockKey]) {
        let ordered = Array(Set(keys)).sorted { Self.lockKeyAscending($1, $0) }
        for key in ordered {
            if var queue = lockWaiters[key], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    lockWaiters.removeValue(forKey: key)
                } else {
                    lockWaiters[key] = queue
                }
                next.continuation.resume()
            } else {
                lockedKeys.remove(key)
            }
        }
    }

    // MARK: - Persistence & Thread Inspection

    public func loadThreads(for sessionId: String) async -> PersistedCopilotThreads {
        if let cached = cache[sessionId] {
            return cached
        }
        let dir = await store.sessionDirectory(for: sessionId)
        let fileURL = dir.appendingPathComponent(Self.threadsFilename)
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? MeetingCoding.makeDecoder().decode(PersistedCopilotThreads.self, from: data) {
            cache[sessionId] = decoded
            return decoded
        }
        let fresh = PersistedCopilotThreads(sessionId: sessionId)
        cache[sessionId] = fresh
        return fresh
    }

    public func threadState(
        sessionId: String,
        provider: CopilotProviderID,
        role: CopilotThreadRole = .qa
    ) async -> ProviderThreadState {
        let threads = await loadThreads(for: sessionId)
        return Self.resolveThreadState(from: threads.threads, provider: provider, role: role)
    }

    /// Loads persisted per-meeting cursors for the given providers & thread role so all Web Bridge
    /// turns (live QA, tactical recipes, and post-meeting summary) within one meeting reuse the same
    /// upstream ChatGPT/Gemini/DeepSeek/Kimi conversation thread.
    public func savedCursors(
        for sessionId: String,
        providers: [CopilotProviderID],
        role: CopilotThreadRole = .qa
    ) async -> [CopilotProviderID: CopilotThreadCursor] {
        let persisted = await loadThreads(for: sessionId)
        var result: [CopilotProviderID: CopilotThreadCursor] = [:]
        for provider in providers {
            let state = Self.resolveThreadState(from: persisted.threads, provider: provider, role: role)
            if let cursor = state.cursor {
                result[provider] = cursor
            }
        }
        return result
    }

    /// Persists an updated upstream conversation cursor for a meeting/provider without altering
    /// incremental transcript watermarks.
    public func saveCursor(
        _ cursor: CopilotThreadCursor,
        sessionId: String,
        provider: CopilotProviderID,
        role: CopilotThreadRole = .qa
    ) async {
        let hasUsableToken = (cursor.conversationId?.isEmpty == false)
            || (cursor.parentMessageId?.isEmpty == false)
            || (cursor.responseId?.isEmpty == false)
            || (cursor.choiceId?.isEmpty == false)
            || (cursor.externalUrl?.isEmpty == false)
        guard hasUsableToken else { return }

        var persisted = await loadThreads(for: sessionId)
        let key = Self.threadKey(provider: provider, role: role)
        var state = Self.resolveThreadState(from: persisted.threads, provider: provider, role: role)
        state.cursor = CopilotThreadCursor(
            provider: provider,
            conversationId: cursor.conversationId ?? state.cursor?.conversationId,
            parentMessageId: cursor.parentMessageId ?? state.cursor?.parentMessageId,
            responseId: cursor.responseId ?? state.cursor?.responseId,
            choiceId: cursor.choiceId ?? state.cursor?.choiceId,
            externalUrl: cursor.externalUrl ?? state.cursor?.externalUrl
        )
        state.bootstrapped = true
        state.updatedAt = Date()
        persisted.threads[key] = state
        if role == .qa {
            persisted.threads.removeValue(forKey: provider.rawValue)
        }
        persisted.updatedAt = Date()
        cache[sessionId] = persisted
        try? await persist(persisted)
    }

    public func resetThread(
        sessionId: String,
        provider: CopilotProviderID,
        role: CopilotThreadRole? = nil
    ) async throws {
        let targetRoles = role.map { [$0] } ?? CopilotThreadRole.allCases
        try await acquireLocks(sessionId: sessionId, providers: [provider], roles: targetRoles)
        defer { releaseLocks(sessionId: sessionId, providers: [provider], roles: targetRoles) }
        try Task.checkCancellation()

        var persisted = await loadThreads(for: sessionId)
        for targetRole in targetRoles {
            persisted.threads.removeValue(forKey: Self.threadKey(provider: provider, role: targetRole))
            if targetRole == .qa {
                persisted.threads.removeValue(forKey: provider.rawValue)
            }
        }
        persisted.updatedAt = Date()
        cache[sessionId] = persisted
        try await persist(persisted)
    }

    public func resetAllThreads(sessionId: String) async throws {
        let allProviders = CopilotProviderID.allCases
        let allRoles = CopilotThreadRole.allCases
        try await acquireLocks(sessionId: sessionId, providers: allProviders, roles: allRoles)
        defer { releaseLocks(sessionId: sessionId, providers: allProviders, roles: allRoles) }
        try Task.checkCancellation()

        let persisted = PersistedCopilotThreads(sessionId: sessionId, threads: [:], updatedAt: Date())
        cache[sessionId] = persisted
        try await persist(persisted)
    }

    public func cancelActiveRequests(on backend: any CopilotBackend) async {
        let ids = activeRequestIds
        activeRequestIds.removeAll()
        for reqId in ids {
            await backend.cancelRequest(reqId)
        }
    }

    // MARK: - Turn 0 Bootstrap + Turn N Same-Thread Incremental Delta

    /// Sends an incremental same-thread request to one or more providers concurrently.
    /// Requests targeting the same `(sessionId, provider)` strictly serialize via FIFO locks so
    /// incremental watermarks and `parentMessageId` cursors never fork.
    /// Turn 0 and Turn N incremental transcripts are capped at `maxDeltaWindowSeconds` (~3m) and `maxDeltaChars` (8k)
    /// while advancing watermarks over skipped older segments so later turns never dump an entire meeting.
    public func askSameThreadDelta(
        session: LoadedSession,
        preset: CopilotPreset,
        customInstruction: String? = nil,
        focusSelection: TranscriptSelection? = nil,
        maxDeltaWindowSeconds: TimeInterval = CopilotSessionManager.defaultMaxDeltaWindowSeconds,
        maxDeltaChars: Int = CopilotSessionManager.defaultMaxDeltaChars,
        providers: [CopilotProviderID],
        attachedFiles: [String] = [],
        backend: any CopilotBackend,
        onCardUpdate: @escaping @Sendable (CopilotCard) async -> Void = { _ in }
    ) async throws -> CopilotCard {
        let uniqueProviders = deduplicatePreservingOrder(providers)
        guard !uniqueProviders.isEmpty else {
            throw LocalCopilotBridgeError.noProvidersSelected
        }

        try await ensureEgressAllowed(sessionMetadata: session.metadata)

        let sessionId = session.metadata.sessionId
        try await acquireLocks(sessionId: sessionId, providers: uniqueProviders, roles: [.qa])
        defer { releaseLocks(sessionId: sessionId, providers: uniqueProviders, roles: [.qa]) }
        try Task.checkCancellation()
        try await ensureEgressAllowed(sessionMetadata: session.metadata)

        let persisted = await loadThreads(for: sessionId)
        let visibleAll = session.segments.filter(\.isVisibleInTranscript)
        let combinedContextFiles = SessionMetadata.normalizePathList(attachedFiles + session.metadata.contextFiles)
        let contextPack = contextPackLoader.load(
            filePaths: combinedContextFiles,
            preMeetingText: session.metadata.preMeetingContext,
            boundDirs: session.metadata.boundDirs
        )

        let effectiveInstruction = (customInstruction?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? customInstruction!.trimmingCharacters(in: .whitespacesAndNewlines)
            : preset.instruction

        struct ProviderDispatchPlan: Sendable {
            let provider: CopilotProviderID
            let isBootstrap: Bool
            let cursor: CopilotThreadCursor?
            let coveredChunkIds: [String]
            let coveredBookmarkIds: [String]
            let prompt: String
            let signature: String
        }

        var plans: [ProviderDispatchPlan] = []
        for provider in uniqueProviders {
            let state = Self.resolveThreadState(from: persisted.threads, provider: provider, role: .qa)
            let isBootstrap = !state.bootstrapped
            let unsentSegments = visibleAll.filter { !state.sentChunkIds.contains($0.chunkId) }
            let unsentBookmarks = session.bookmarks.filter { !state.sentBookmarkIds.contains($0.id) }

            let capped = SelectionContextPacker.capDeltaWindow(
                segments: unsentSegments,
                bookmarks: unsentBookmarks,
                maxDeltaSeconds: maxDeltaWindowSeconds,
                maxDeltaChars: maxDeltaChars
            )

            let surroundingForFocus: [TranscriptSegment]
            if let focusSelection {
                surroundingForFocus = SelectionContextPacker.surroundingSegmentsIfNeeded(
                    selection: focusSelection,
                    allVisibleSegments: visibleAll,
                    includedDeltaSegments: capped.includedSegments,
                    paddingSeconds: 60
                )
            } else {
                surroundingForFocus = []
            }

            let prompt = Self.buildSameThreadPrompt(
                session: session,
                preset: preset,
                instruction: effectiveInstruction,
                isBootstrap: isBootstrap,
                contextPack: contextPack,
                deltaSegments: capped.includedSegments,
                deltaBookmarks: capped.includedBookmarks,
                omittedEarlierCount: capped.omittedSegmentCount,
                maxDeltaWindowSeconds: maxDeltaWindowSeconds,
                focusSelection: focusSelection,
                focusSurroundingSegments: surroundingForFocus
            )
            let focusSig = focusSelection.map { "\($0.sequenceStart)-\($0.sequenceEnd):\($0.selectedText.hashValue)" } ?? ""
            let sig = "\(isBootstrap)|\(capped.includedSegments.map(\.chunkId).joined(separator: ","))|\(capped.includedBookmarks.map(\.id).joined(separator: ","))|\(capped.omittedSegmentCount)|\(focusSig)"
            plans.append(ProviderDispatchPlan(
                provider: provider,
                isBootstrap: isBootstrap,
                cursor: state.cursor,
                coveredChunkIds: unsentSegments.map(\.chunkId),
                coveredBookmarkIds: unsentBookmarks.map(\.id),
                prompt: prompt,
                signature: sig
            ))
        }

        // Group providers that share an identical prompt so in-sync multi-model runs issue ONE single
        // parallel bridge `copilot_request` with multiple providers & per-provider cursors.
        var groupedPlans: [[ProviderDispatchPlan]] = []
        for plan in plans {
            if let idx = groupedPlans.firstIndex(where: { $0.first?.signature == plan.signature }) {
                groupedPlans[idx].append(plan)
            } else {
                groupedPlans.append([plan])
            }
        }

        var initialResponses: [CopilotProviderID: CopilotProviderResponse] = [:]
        for p in uniqueProviders {
            let existingURL = Self.resolveThreadState(from: persisted.threads, provider: p, role: .qa).cursor?.externalUrl
            initialResponses[p] = CopilotProviderResponse(
                provider: p,
                text: "",
                isStreaming: true,
                errorMessage: nil,
                externalUrl: existingURL
            )
        }

        let cardId = "card_\(UUID().uuidString.prefix(8))"
        var card = CopilotCard(
            id: cardId,
            timestamp: Date(),
            title: preset.title,
            preset: preset,
            mode: .sameThreadDelta,
            providers: uniqueProviders,
            responses: initialResponses
        )
        await onCardUpdate(card)

        let planByProvider = Dictionary(uniqueKeysWithValues: plans.map { ($0.provider, $0) })

        // Stream groups concurrently while updating card state cleanly on this actor.
        let cardBox = CardStreamCoordinator(initialCard: card, onCardUpdate: onCardUpdate)

        await withTaskGroup(of: Void.self) { group in
            for batch in groupedPlans {
                let batchProviders = batch.map(\.provider)
                let prompt = batch[0].prompt
                var cursors: [CopilotProviderID: CopilotThreadCursor] = [:]
                for item in batch {
                    if let c = item.cursor {
                        cursors[item.provider] = c
                    }
                }
                let reqId = "req_\(UUID().uuidString.prefix(8))"
                activeRequestIds.append(reqId)

                group.addTask {
                    let stream = backend.sendRequest(
                        requestId: reqId,
                        providers: batchProviders,
                        prompt: prompt,
                        cursors: cursors,
                        attachment: nil
                    )
                    do {
                        for try await event in stream {
                            await cardBox.apply(event)
                            if case .completed(let provider, _, let newCursor, let extURL) = event,
                               let plan = planByProvider[provider] {
                                var mergedCursor = newCursor
                                if mergedCursor.externalUrl == nil, let extURL {
                                    mergedCursor.externalUrl = extURL
                                }
                                await self.recordCompletedTurn(
                                    sessionId: sessionId,
                                    provider: provider,
                                    role: .qa,
                                    cursor: mergedCursor,
                                    sentChunkIds: plan.coveredChunkIds,
                                    sentBookmarkIds: plan.coveredBookmarkIds
                                )
                            }
                        }
                        await cardBox.finalizeUnfinished(providers: batchProviders, fallbackError: nil)
                    } catch {
                        await cardBox.finalizeUnfinished(
                            providers: batchProviders,
                            fallbackError: error.localizedDescription
                        )
                    }
                    await self.removeActiveRequestId(reqId)
                }
            }
        }

        card = await cardBox.snapshot()
        return card
    }

    // MARK: - Stateless Rolling 3m Fast-Ask

    /// Stateless fast-ask over the last `minutes` window (default 3m).
    /// Explicitly passes `cursors: [:]` and NEVER mutates saved thread cursors or incremental watermarks.
    public func askRollingWindow(
        session: LoadedSession,
        minutes: Double = 3.0,
        preset: CopilotPreset? = nil,
        providers: [CopilotProviderID],
        backend: any CopilotBackend,
        onCardUpdate: @escaping @Sendable (CopilotCard) async -> Void = { _ in }
    ) async throws -> CopilotCard {
        let uniqueProviders = deduplicatePreservingOrder(providers)
        guard !uniqueProviders.isEmpty else {
            throw LocalCopilotBridgeError.noProvidersSelected
        }

        try await ensureEgressAllowed(sessionMetadata: session.metadata)

        let clipboard = SmartDeltaClipboard()
        let pack = clipboard.buildRollingWindow(session: session, minutes: minutes, preset: preset)

        var initialResponses: [CopilotProviderID: CopilotProviderResponse] = [:]
        for p in uniqueProviders {
            initialResponses[p] = CopilotProviderResponse(provider: p, text: "", isStreaming: true)
        }

        let minsLabel = minutes == floor(minutes) ? "\(Int(minutes))" : String(format: "%.1f", minutes)
        let title = preset.map { "滑窗\(minsLabel)m · \($0.title)" } ?? "滑窗\(minsLabel)m速览"
        let card = CopilotCard(
            timestamp: Date(),
            title: title,
            preset: preset,
            mode: .rollingWindow,
            providers: uniqueProviders,
            responses: initialResponses
        )
        await onCardUpdate(card)

        let cardBox = CardStreamCoordinator(initialCard: card, onCardUpdate: onCardUpdate)
        let reqId = "roll_\(UUID().uuidString.prefix(8))"
        activeRequestIds.append(reqId)

        let stream = backend.sendRequest(
            requestId: reqId,
            providers: uniqueProviders,
            prompt: pack.text,
            cursors: [:],
            attachment: nil
        )
        do {
            for try await event in stream {
                await cardBox.apply(event)
            }
            await cardBox.finalizeUnfinished(providers: uniqueProviders, fallbackError: nil)
        } catch {
            await cardBox.finalizeUnfinished(providers: uniqueProviders, fallbackError: error.localizedDescription)
        }

        removeActiveRequestId(reqId)
        return await cardBox.snapshot()
    }

    // MARK: - Dedicated Sidebar Web Thread (`role=sidebar`, shared across fast/slow lanes)

    private static let sharedSidebarBootstrapHeader = """
    【会议右侧栏共享分析线程协议（双通道复用同一会话）】
    本会话同时服务于当前会议的两条侧边栏通道，每轮请求都会在下方给出【本轮通道规则】与【lane: fast / slow】标识，请严格只按本轮通道规则输出，禁止额外寒暄：
    1. `【lane: fast】`（快通道：术语解释与延伸对比）：仅允许输出 `concept` / `extension` 严格 JSON：`{"cards":[{"kind":"concept|extension","term":"仅concept填原词","title":"简短标题","body":"1-3句精简解释","anchorSequences":[41,42]}]}`；无新术语/延伸时返回 `{"cards":[]}`。
    2. `【lane: slow】`（慢通道：风险提示与追问切入点）：仅允许输出 `caution` 严格 JSON：`{"cards":[{"kind":"caution","title":"不超过18字的风险或追问标题","body":"1-3句精悍要点或可直接发问的问题","anchorSequences":[41,42]}]}`；无明显隐患时严格返回 `NO_INSIGHT` 或 `{"cards":[]}`。
    请始终严格遵循本轮【本轮通道规则】中的输出 schema、允许的 kind、最新排除术语列表与已提醒标题列表。
    """

    /// Executes a single fast-lane or slow-lane sidebar evaluation on the dedicated `(sessionId, provider, .sidebar)`
    /// web thread, strictly serialized and completely isolated from the `role=qa` Q&A thread.
    /// `shouldDispatch`, when supplied, is evaluated AFTER acquiring the shared `.sidebar` lock and reading thread state
    /// right before `backend.sendRequest(...)` so queued waiters immediately abort if AI egress is disabled or session generation changes.
    public func askSidebarWebThread(
        sessionId: String,
        lane: SidebarInsightLane,
        provider: CopilotProviderID,
        systemPrompt: String,
        userPrompt: String,
        backend: any CopilotBackend,
        shouldDispatch: (@Sendable () async -> Bool)? = nil
    ) async throws -> (text: String, externalUrl: String?) {
        try await ensureEgressAllowed()
        try await acquireLocks(sessionId: sessionId, providers: [provider], roles: [.sidebar])
        defer { releaseLocks(sessionId: sessionId, providers: [provider], roles: [.sidebar]) }
        try Task.checkCancellation()

        let state = await threadState(sessionId: sessionId, provider: provider, role: .sidebar)
        try Task.checkCancellation()
        try await ensureEgressAllowed()
        if let shouldDispatch, await !shouldDispatch() {
            throw CancellationError()
        }
        let laneHeader = "【lane: \(lane.rawValue)】\n"
        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let laneRuleBlock = trimmedSystem.isEmpty
            ? ""
            : "【本轮通道规则（lane: \(lane.rawValue)）】\n\(systemPrompt)\n\n"
        let turnPayload = "\(laneRuleBlock)\(laneHeader)\(userPrompt)"

        let prompt: String
        let cursors: [CopilotProviderID: CopilotThreadCursor]
        if !state.bootstrapped {
            prompt = Self.sharedSidebarBootstrapHeader + "\n\n" + turnPayload
            cursors = [:]
        } else {
            prompt = turnPayload
            cursors = state.cursor.map { [provider: $0] } ?? [:]
        }

        let reqId = "sidebar_\(UUID().uuidString.prefix(8))"
        activeRequestIds.append(reqId)
        defer { removeActiveRequestId(reqId) }

        let stream = backend.sendRequest(
            requestId: reqId,
            providers: [provider],
            prompt: prompt,
            cursors: cursors,
            attachment: nil
        )

        var completedText: String?
        var completedCursor: CopilotThreadCursor?
        var resolvedExternalUrl: String? = state.cursor?.externalUrl
        var providerError: String?

        do {
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case .started(let eventProvider, let url):
                    guard eventProvider == provider else { continue }
                    if let url, !url.isEmpty {
                        resolvedExternalUrl = url
                    }
                case .snapshot, .delta:
                    break
                case .completed(let eventProvider, let fullText, let cursor, let url):
                    guard eventProvider == provider else { continue }
                    completedText = fullText
                    var mergedCursor = cursor
                    if mergedCursor.externalUrl == nil, let url, !url.isEmpty {
                        mergedCursor.externalUrl = url
                    }
                    if mergedCursor.externalUrl == nil, let existing = resolvedExternalUrl, !existing.isEmpty {
                        mergedCursor.externalUrl = existing
                    }
                    completedCursor = mergedCursor
                    if let url, !url.isEmpty {
                        resolvedExternalUrl = url
                    } else if let cursorURL = mergedCursor.externalUrl, !cursorURL.isEmpty {
                        resolvedExternalUrl = cursorURL
                    }
                case .failed(let eventProvider, let message):
                    guard eventProvider == provider else { continue }
                    providerError = message
                }
            }
        } catch is CancellationError {
            await backend.cancelRequest(reqId)
            throw CancellationError()
        }

        try Task.checkCancellation()

        if let err = providerError {
            throw CopilotSessionManagerError.sidebarWebRequestFailed(provider: provider, message: err)
        }
        guard let fullText = completedText,
              let newCursor = completedCursor,
              !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CopilotSessionManagerError.emptySidebarWebResponse(provider: provider)
        }

        await recordCompletedTurn(
            sessionId: sessionId,
            provider: provider,
            role: .sidebar,
            cursor: newCursor,
            sentChunkIds: [],
            sentBookmarkIds: []
        )

        return (text: fullText, externalUrl: resolvedExternalUrl)
    }

    // MARK: - Internal State Updates & Prompt Formatting

    private func removeActiveRequestId(_ requestId: String) {
        activeRequestIds.removeAll { $0 == requestId }
    }

    private func recordCompletedTurn(
        sessionId: String,
        provider: CopilotProviderID,
        role: CopilotThreadRole,
        cursor: CopilotThreadCursor,
        sentChunkIds: [String],
        sentBookmarkIds: [String]
    ) async {
        var persisted = await loadThreads(for: sessionId)
        let key = Self.threadKey(provider: provider, role: role)
        var state = Self.resolveThreadState(from: persisted.threads, provider: provider, role: role)
        state.cursor = cursor
        state.bootstrapped = true
        for cid in sentChunkIds {
            state.sentChunkIds.insert(cid)
        }
        for bid in sentBookmarkIds {
            state.sentBookmarkIds.insert(bid)
        }
        state.updatedAt = Date()
        persisted.threads[key] = state
        if role == .qa {
            persisted.threads.removeValue(forKey: provider.rawValue)
        }
        persisted.updatedAt = Date()
        cache[sessionId] = persisted
        try? await persist(persisted)
    }

    private func persist(_ threads: PersistedCopilotThreads) async throws {
        let data = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(threads)
        _ = try await store.writeSessionArtifact(data, filename: Self.threadsFilename, sessionId: threads.sessionId)
    }

    private func deduplicatePreservingOrder(_ providers: [CopilotProviderID]) -> [CopilotProviderID] {
        var seen: Set<CopilotProviderID> = []
        var out: [CopilotProviderID] = []
        for p in providers where seen.insert(p).inserted {
            out.append(p)
        }
        return out
    }

    public static func buildSameThreadPrompt(
        session: LoadedSession,
        preset: CopilotPreset,
        instruction: String,
        isBootstrap: Bool,
        contextPack: LoadedContextPack,
        deltaSegments: [TranscriptSegment],
        deltaBookmarks: [Bookmark],
        omittedEarlierCount: Int = 0,
        maxDeltaWindowSeconds: TimeInterval = CopilotSessionManager.defaultMaxDeltaWindowSeconds,
        focusSelection: TranscriptSelection? = nil,
        focusSurroundingSegments: [TranscriptSegment] = []
    ) -> String {
        let meta = session.metadata
        var sections: [String] = []

        if isBootstrap {
            var bootLines: [String] = [
                "【会议开场背景 / Turn 0 Bootstrap】",
                "- 角色设定：\(meta.scenario.roleInstruction)",
                "- 会议主题：\(meta.title)",
                "- 场景模式：\(meta.scenario.displayName)",
                "- 开始时间：\(ISO8601DateFormatter().string(from: meta.startedAt))",
                "- 协作约束：接下来我会按增量发送实时双轨逐字稿（「对方」与「我」）及 🔖 人工微书签，请保持短小精悍、高信噪比，优先直击更优解、隐藏风险与可当场插话的追问。"
            ]
            if !contextPack.isEmpty {
                bootLines.append("")
                bootLines.append(contextPack.formattedBlock)
            }
            sections.append(bootLines.joined(separator: "\n"))
        }

        var deltaLines: [String] = [
            "【会议增量上下文 · \(preset.title)】(\(meta.title))",
            ""
        ]

        if !deltaBookmarks.isEmpty {
            deltaLines.append("【人工重点微书签（请重点关注）】")
            for bm in deltaBookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                deltaLines.append("- 🔖 [\(clock)] \(note.isEmpty ? "重点标记" : note)")
            }
            deltaLines.append("")
        }

        deltaLines.append("【新增逐字稿】")
        if omittedEarlierCount > 0 {
            let mins = max(1, Int((maxDeltaWindowSeconds / 60.0).rounded()))
            deltaLines.append("（更早的 \(omittedEarlierCount) 段较早逐字稿已省略，仅同步最近约 \(mins) 分钟增量）")
        }
        if deltaSegments.isEmpty {
            deltaLines.append("（距上次同步尚无新增逐字稿，请结合已有线程上下文回答）")
        } else {
            for seg in deltaSegments {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                let clean = seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
                deltaLines.append("[\(clock)] \(seg.effectiveSpeakerDisplayName)：\(clean)")
            }
        }

        if let focusSelection {
            if !focusSurroundingSegments.isEmpty {
                deltaLines.append("")
                deltaLines.append("【焦点选句前后约 1 分钟上下文】")
                for seg in focusSurroundingSegments {
                    let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                    let clean = seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
                    deltaLines.append("[\(clock)] \(seg.effectiveSpeakerDisplayName)（sequence \(seg.sequence)）：\(clean)")
                }
            }

            deltaLines.append("")
            let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: focusSelection.startOffsetSec)
            let speakerLabel = focusSelection.speakers.isEmpty
                ? "参会人"
                : focusSelection.speakers.map(\.displayName).joined(separator: "/")
            let seqLabel = focusSelection.sequenceStart == focusSelection.sequenceEnd
                ? "sequence \(focusSelection.sequenceStart)"
                : "sequence \(focusSelection.sequenceStart)–\(focusSelection.sequenceEnd)"
            deltaLines.append("【焦点选句】")
            deltaLines.append("[\(clock)] \(speakerLabel)（\(seqLabel)）：")
            deltaLines.append(focusSelection.selectedText.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        deltaLines.append("")
        deltaLines.append("【本轮指令】")
        deltaLines.append(instruction)
        sections.append(deltaLines.joined(separator: "\n"))

        return sections.joined(separator: "\n\n---\n\n")
    }
}

// MARK: - Concurrent Card Stream Coordinator

private actor CardStreamCoordinator {
    private var card: CopilotCard
    private let onCardUpdate: @Sendable (CopilotCard) async -> Void

    init(initialCard: CopilotCard, onCardUpdate: @escaping @Sendable (CopilotCard) async -> Void) {
        self.card = initialCard
        self.onCardUpdate = onCardUpdate
    }

    func apply(_ event: CopilotStreamEvent) async {
        switch event {
        case .started(let provider, let externalUrl):
            var resp = card.responses[provider] ?? CopilotProviderResponse(provider: provider)
            resp.isStreaming = true
            resp.errorMessage = nil
            if let externalUrl, !externalUrl.isEmpty {
                resp.externalUrl = externalUrl
            }
            card.responses[provider] = resp

        case .snapshot(let provider, let text):
            var resp = card.responses[provider] ?? CopilotProviderResponse(provider: provider)
            resp.isStreaming = true
            resp.text = text
            card.responses[provider] = resp

        case .delta(let provider, let delta):
            var resp = card.responses[provider] ?? CopilotProviderResponse(provider: provider)
            resp.isStreaming = true
            resp.text += delta
            card.responses[provider] = resp

        case .completed(let provider, let fullText, let cursor, let externalUrl):
            var resp = card.responses[provider] ?? CopilotProviderResponse(provider: provider)
            resp.isStreaming = false
            resp.text = fullText
            resp.errorMessage = nil
            if let url = externalUrl ?? cursor.externalUrl, !url.isEmpty {
                resp.externalUrl = url
            }
            card.responses[provider] = resp

        case .failed(let provider, let message):
            var resp = card.responses[provider] ?? CopilotProviderResponse(provider: provider)
            resp.isStreaming = false
            resp.errorMessage = message
            card.responses[provider] = resp
        }
        await onCardUpdate(card)
    }

    func finalizeUnfinished(providers: [CopilotProviderID], fallbackError: String?) async {
        var changed = false
        for p in providers {
            guard var resp = card.responses[p], resp.isStreaming else { continue }
            resp.isStreaming = false
            if let fallbackError, resp.errorMessage == nil, resp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resp.errorMessage = fallbackError
            }
            card.responses[p] = resp
            changed = true
        }
        if changed {
            await onCardUpdate(card)
        }
    }

    func snapshot() -> CopilotCard {
        card
    }
}
