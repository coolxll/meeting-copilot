import Foundation

/// Append-only persistence store for sidebar insight & Q&A cards (`sessions/<id>/cards.jsonl`).
/// Card feedback updates are written as append-only patch lines (`{"op":"feedback",...}`)
/// and folded in chronological order on load without rewriting the file.
public actor CardStore {
    public static let cardsFilename = "cards.jsonl"

    private struct AddRecord: Codable {
        let op: String
        let card: InsightCard
        let ts: Date

        init(card: InsightCard, ts: Date = Date()) {
            self.op = "add"
            self.card = card
            self.ts = ts
        }
    }

    private struct FeedbackPatchRecord: Codable {
        let op: String
        let id: String
        let feedback: InsightCard.Feedback?
        let ts: Date

        init(id: String, feedback: InsightCard.Feedback?, ts: Date = Date()) {
            self.op = "feedback"
            self.id = id
            self.feedback = feedback
            self.ts = ts
        }
    }

    private struct OpHeader: Decodable {
        let op: String
    }

    private let store: SessionStore
    private let fm = FileManager.default

    public init(store: SessionStore) {
        self.store = store
    }

    public func appendCard(_ card: InsightCard, sessionId: String, now: Date = Date()) async throws {
        let record = AddRecord(card: card, ts: now)
        let data = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(record)
        try await store.appendJSONLineToSessionFile(data, filename: Self.cardsFilename, sessionId: sessionId)
    }

    public func appendCards(_ cards: [InsightCard], sessionId: String, now: Date = Date()) async throws {
        for card in cards {
            try await appendCard(card, sessionId: sessionId, now: now)
        }
    }

    public func setFeedback(
        _ feedback: InsightCard.Feedback?,
        forCardId cardId: String,
        sessionId: String,
        now: Date = Date()
    ) async throws {
        let trimmedId = cardId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return }
        let patch = FeedbackPatchRecord(id: trimmedId, feedback: feedback, ts: now)
        let data = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(patch)
        try await store.appendJSONLineToSessionFile(data, filename: Self.cardsFilename, sessionId: sessionId)
    }

    public func loadCards(
        sessionId: String,
        kind: InsightCard.Kind? = nil,
        sinceCardId: String? = nil,
        includeDownvoted: Bool = false,
        limit: Int? = nil
    ) async throws -> [InsightCard] {
        guard SessionStore.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let sessionDir = await store.sessionDirectory(for: sessionId)
        guard fm.fileExists(atPath: sessionDir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        let fileURL = await store.cardsFileURL(for: sessionId)
        guard fm.fileExists(atPath: fileURL.path) else { return [] }

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = MeetingCoding.makeDecoder()

        var orderedIds: [String] = []
        var cardsById: [String: InsightCard] = [:]

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            guard let header = try? decoder.decode(OpHeader.self, from: data) else {
                // Backward tolerance: raw InsightCard line without op envelope
                if let legacyCard = try? decoder.decode(InsightCard.self, from: data) {
                    if cardsById[legacyCard.id] == nil {
                        orderedIds.append(legacyCard.id)
                    }
                    cardsById[legacyCard.id] = legacyCard
                }
                continue
            }

            switch header.op {
            case "add":
                if let addRec = try? decoder.decode(AddRecord.self, from: data) {
                    if cardsById[addRec.card.id] == nil {
                        orderedIds.append(addRec.card.id)
                    }
                    cardsById[addRec.card.id] = addRec.card
                }
            case "feedback":
                if let patch = try? decoder.decode(FeedbackPatchRecord.self, from: data),
                   var existing = cardsById[patch.id] {
                    existing.feedback = patch.feedback
                    cardsById[patch.id] = existing
                }
            default:
                continue
            }
        }

        var orderedCards = orderedIds.compactMap { cardsById[$0] }

        if let since = sinceCardId?.trimmingCharacters(in: .whitespacesAndNewlines), !since.isEmpty {
            if let idx = orderedCards.firstIndex(where: { $0.id == since }) {
                orderedCards = Array(orderedCards[(idx + 1)...])
            } else {
                orderedCards = []
            }
        }

        var filtered = orderedCards.filter { card in
            if !includeDownvoted && card.feedback == .down {
                return false
            }
            if let kind, card.kind != kind {
                return false
            }
            return true
        }

        if let limit, limit > 0, filtered.count > limit {
            filtered = Array(filtered.prefix(limit))
        }
        return filtered
    }
}
