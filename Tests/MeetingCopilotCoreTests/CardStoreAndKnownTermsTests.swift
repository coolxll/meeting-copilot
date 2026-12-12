import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("CardStore & KnownTermsStore")
struct CardStoreAndKnownTermsTests {
    @Test("CardStore writes append-only cards.jsonl, merges feedback patches without rewriting, filters/paginates, and survives truncated lines")
    func cardStoreAppendOnlyAndFeedbackMerge() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-cards-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Card Store Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let cardStore = CardStore(store: store)
        let t0 = Date(timeIntervalSince1970: 1_765_464_600)

        let c1 = InsightCard(
            id: "card_001",
            kind: .concept,
            title: "MVCC",
            body: "多版本并发控制，读写互不阻塞。",
            term: "MVCC",
            anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 2, startOffsetSec: 12),
            source: "openai-compatible:deepseek-chat",
            createdAt: t0
        )
        let c2 = InsightCard(
            id: "card_002",
            kind: .caution,
            title: "长事务导致 Undo 膨胀",
            body: "需检查是否存在未及时提交的只读事务。",
            anchor: InsightCard.Anchor(sequenceStart: 3, sequenceEnd: 4, startOffsetSec: 55),
            source: "openai-compatible:deepseek-chat",
            createdAt: t0.addingTimeInterval(40)
        )
        let c3 = InsightCard(
            id: "card_003",
            kind: .qa,
            title: "如何定位长事务",
            body: "查看 information_schema.innodb_trx。",
            anchor: InsightCard.Anchor(sequenceStart: 5, sequenceEnd: 5, startOffsetSec: 90),
            source: "chatgpt-web",
            createdAt: t0.addingTimeInterval(80),
            externalUrl: "https://chatgpt.com/c/abc"
        )

        try await cardStore.appendCards([c1, c2, c3], sessionId: meta.sessionId, now: t0)
        try await cardStore.setFeedback(.neverExplain, forCardId: "card_001", sessionId: meta.sessionId, now: t0.addingTimeInterval(10))
        try await cardStore.setFeedback(.down, forCardId: "card_002", sessionId: meta.sessionId, now: t0.addingTimeInterval(20))

        // Verify raw cards.jsonl is strictly append-only (3 add lines + 2 feedback patch lines = 5 lines)
        let cardsURL = await store.cardsFileURL(for: meta.sessionId)
        let rawLines = try String(contentsOf: cardsURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(rawLines.count == 5)
        #expect(rawLines[3].contains("\"op\":\"feedback\""))
        #expect(rawLines[3].contains("never_explain"))
        #expect(rawLines[4].contains("\"op\":\"feedback\""))
        #expect(rawLines[4].contains("\"down\""))

        // Inject a crash-truncated trailing line and confirm loadCards stays resilient
        let corruptHandle = try FileHandle(forUpdating: cardsURL)
        try corruptHandle.seekToEnd()
        try corruptHandle.write(contentsOf: Data(#"{"op":"add","card":{"id":"broken"#.utf8))
        try corruptHandle.close()

        // Default load excludes .down (card_002) while preserving .neverExplain (card_001) and card_003
        let visible = try await cardStore.loadCards(sessionId: meta.sessionId)
        #expect(visible.map(\.id) == ["card_001", "card_003"])
        #expect(visible[0].feedback == .neverExplain)
        #expect(visible[1].externalUrl == "https://chatgpt.com/c/abc")

        // includeDownvoted returns all 3 with merged feedback
        let allCards = try await cardStore.loadCards(sessionId: meta.sessionId, includeDownvoted: true)
        #expect(allCards.map(\.id) == ["card_001", "card_002", "card_003"])
        #expect(allCards[1].feedback == .down)

        // Cursor pagination works even when cursor points to a downvoted card
        let afterC2 = try await cardStore.loadCards(sessionId: meta.sessionId, sinceCardId: "card_002")
        #expect(afterC2.map(\.id) == ["card_003"])

        // Kind filter & limit
        let qaOnly = try await cardStore.loadCards(sessionId: meta.sessionId, kind: .qa, limit: 1)
        #expect(qaOnly.map(\.id) == ["card_003"])
    }

    @Test("KnownTermsStore normalizes fullwidth/punctuation/case and persists atomically across reloads")
    func knownTermsNormalizationAndPersistence() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-known-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // Normalization invariants
        #expect(KnownTermsStore.normalize("ＡＰＩ　Gateway!") == "apigateway")
        #expect(KnownTermsStore.normalize("API-Gateway") == "apigateway")
        #expect(KnownTermsStore.normalize("  Redis_Cluster（主从） ") == "rediscluster主从")
        #expect(KnownTermsStore.normalize("gRPC / HTTP2") == "grpchttp2")

        let store1 = KnownTermsStore(baseDirectory: baseDir)
        let added1 = try await store1.addTerm("API-Gateway")
        #expect(added1 == true)
        let addedDup = try await store1.addTerm("ＡＰＩ　Gateway！")
        #expect(addedDup == false) // Already present under normalized key

        try await store1.addTerm("Kafka")
        #expect(try await store1.contains("api gateway") == true)
        #expect(try await store1.contains("KAFKA") == true)
        #expect(try await store1.contains("UnknownTerm") == false)

        // Reload in a brand-new KnownTermsStore instance
        let store2 = KnownTermsStore(baseDirectory: baseDir)
        let normalized = try await store2.allNormalizedTerms()
        #expect(normalized == ["apigateway", "kafka"])
        let displays = try await store2.allDisplayTerms()
        #expect(displays.count == 2)

        // Removal persists across reload
        let removed = try await store2.removeTerm("ｋａｆｋａ")
        #expect(removed == true)
        let store3 = KnownTermsStore(baseDirectory: baseDir)
        #expect(try await store3.contains("Kafka") == false)
        #expect(try await store3.contains("API Gateway") == true)

        // Persist failure MUST NOT mutate in-memory cache
        let blockingFile = baseDir.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFile)
        let brokenStore = KnownTermsStore(fileURL: blockingFile.appendingPathComponent("known_terms.json"))
        do {
            _ = try await brokenStore.addTerm("ShouldNotCache")
            Issue.record("Expected persist failure when parent path is a regular file")
        } catch {
            // Expected write error
        }
        #expect(try await brokenStore.contains("ShouldNotCache") == false)
        #expect((try await brokenStore.allNormalizedTerms()).isEmpty)
    }
}
