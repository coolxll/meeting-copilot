import Foundation

public struct KnownTermEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { normalized }
    public let normalized: String
    public var displayTerm: String
    public var addedAt: Date

    public init(normalized: String, displayTerm: String, addedAt: Date = Date()) {
        self.normalized = normalized
        self.displayTerm = displayTerm
        self.addedAt = addedAt
    }
}

/// Global cross-meeting store for terms marked "不再解释" (`<baseDirectory>/known_terms.json`).
public actor KnownTermsStore {
    private struct PersistedFile: Codable {
        var terms: [KnownTermEntry]
    }

    nonisolated public let fileURL: URL
    private let fm = FileManager.default
    private var entriesByNormalized: [String: KnownTermEntry]?

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public init(baseDirectory: URL = SessionStore.defaultBaseDirectory()) {
        self.fileURL = baseDirectory.appendingPathComponent("known_terms.json")
    }

    /// Normalizes a term for cross-session deduplication:
    /// fullwidth → halfwidth, lowercase, stripping whitespace and punctuation.
    public static func normalize(_ raw: String) -> String {
        let halfwidth = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let lowered = halfwidth.lowercased()
        let filtered = lowered.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.punctuationCharacters.contains(scalar)
        }
        return String(String.UnicodeScalarView(filtered))
    }

    public func loadTerms() throws -> [KnownTermEntry] {
        let map = try ensureLoaded()
        return map.values.sorted { lhs, rhs in
            if lhs.addedAt != rhs.addedAt {
                return lhs.addedAt < rhs.addedAt
            }
            return lhs.normalized < rhs.normalized
        }
    }

    @discardableResult
    public func addTerm(_ rawTerm: String, now: Date = Date()) throws -> Bool {
        let display = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = Self.normalize(display)
        guard !normalized.isEmpty else { return false }

        var nextMap = try ensureLoaded()
        let isNew = nextMap[normalized] == nil
        nextMap[normalized] = KnownTermEntry(
            normalized: normalized,
            displayTerm: display,
            addedAt: nextMap[normalized]?.addedAt ?? now
        )
        try persist(nextMap)
        entriesByNormalized = nextMap
        return isNew
    }

    @discardableResult
    public func removeTerm(_ rawTerm: String) throws -> Bool {
        let normalized = Self.normalize(rawTerm)
        guard !normalized.isEmpty else { return false }

        var nextMap = try ensureLoaded()
        let removed = nextMap.removeValue(forKey: normalized) != nil
        if removed {
            try persist(nextMap)
            entriesByNormalized = nextMap
        }
        return removed
    }

    public func contains(_ rawTerm: String) throws -> Bool {
        let normalized = Self.normalize(rawTerm)
        guard !normalized.isEmpty else { return false }
        let map = try ensureLoaded()
        return map[normalized] != nil
    }

    public func allNormalizedTerms() throws -> Set<String> {
        let map = try ensureLoaded()
        return Set(map.keys)
    }

    public func allDisplayTerms() throws -> [String] {
        let entries = try loadTerms()
        return entries.map(\.displayTerm)
    }

    // MARK: - Persistence Helpers

    private func ensureLoaded() throws -> [String: KnownTermEntry] {
        if let cached = entriesByNormalized {
            return cached
        }
        guard fm.fileExists(atPath: fileURL.path) else {
            let empty: [String: KnownTermEntry] = [:]
            entriesByNormalized = empty
            return empty
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = MeetingCoding.makeDecoder()
        var map: [String: KnownTermEntry] = [:]

        if let decoded = try? decoder.decode(PersistedFile.self, from: data) {
            for entry in decoded.terms {
                let norm = Self.normalize(entry.normalized.isEmpty ? entry.displayTerm : entry.normalized)
                guard !norm.isEmpty else { continue }
                map[norm] = KnownTermEntry(
                    normalized: norm,
                    displayTerm: entry.displayTerm.isEmpty ? norm : entry.displayTerm,
                    addedAt: entry.addedAt
                )
            }
        } else if let plainList = try? decoder.decode([String].self, from: data) {
            for raw in plainList {
                let display = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let norm = Self.normalize(display)
                guard !norm.isEmpty else { continue }
                map[norm] = KnownTermEntry(normalized: norm, displayTerm: display, addedAt: Date())
            }
        }

        entriesByNormalized = map
        return map
    }

    private func persist(_ map: [String: KnownTermEntry]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let sorted = map.values.sorted { lhs, rhs in
            if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
            return lhs.normalized < rhs.normalized
        }
        let data = try MeetingCoding.makeEncoder(prettyPrinted: true).encode(PersistedFile(terms: sorted))
        let tmpURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmpURL, options: [.atomic])
        if fm.fileExists(atPath: fileURL.path) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: fileURL)
        }
    }
}
