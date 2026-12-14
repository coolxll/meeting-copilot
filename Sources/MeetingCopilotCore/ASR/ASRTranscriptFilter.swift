import Foundation

/// Filters non-speech ASR artifacts and classic silence hallucinations (e.g. `.`, `I.`, `The.`, `[Silence]`)
/// while preserving all real short utterances such as Chinese single-char replies (`好`, `对`, `嗯`),
/// digits (`1`, `2`), and short English confirmations (`OK`, `Yes`, `No`).
public enum ASRTranscriptFilter {
    private static let standaloneSilenceHallucinations: Set<String> = [
        "i",
        "the",
        "a",
        "an",
        "thank you for watching",
        "thanks for watching",
        "please subscribe",
        "subscribe",
        "silence",
        "blank_audio",
        "blank audio",
        "nospeech",
        "no speech",
        "music",
        "applause",
        "laughter",
        "静音",
        "音乐",
        "掌声",
        "笑声",
        "感谢观看",
        "谢谢观看",
        "请订阅",
        "字幕由",
    ]

    /// Returns trimmed text if it contains meaningful speech content, or `nil` if it should be
    /// discarded as silence / punctuation-only / non-speech hallucination.
    public static func sanitize(_ rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip known wrapper tokens like `<|nospeech|>`, `[Silence]`, `(music)` when checking content.
        let unwrapped = unwrapControlTokens(trimmed)
        guard !unwrapped.isEmpty else { return nil }

        // Must contain at least one letter or decimal digit (rejects `.`, `。`, `...`, `—`, emojis/symbols only).
        let hasMeaningfulScalar = unwrapped.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
        }
        guard hasMeaningfulScalar else { return nil }

        // Normalize outer punctuation & whitespace to catch standalone silence hallucinations like `I.`, `The.`.
        let normalized = unwrapped
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
                .union(.punctuationCharacters)
                .union(.symbols))
            .lowercased()
        guard !normalized.isEmpty else { return nil }

        if standaloneSilenceHallucinations.contains(normalized) {
            return nil
        }

        return trimmed
    }

    public static func isNoise(_ rawText: String) -> Bool {
        sanitize(rawText) == nil
    }

    private static func unwrapControlTokens(_ text: String) -> String {
        var result = text
        // SenseVoice / Whisper special tag format `<|...|>`
        if result.hasPrefix("<|") && result.hasSuffix("|>") && result.count >= 4 {
            result = String(result.dropFirst(2).dropLast(2))
        } else if (result.hasPrefix("[") && result.hasSuffix("]"))
                    || (result.hasPrefix("(") && result.hasSuffix(")"))
                    || (result.hasPrefix("（") && result.hasSuffix("）"))
                    || (result.hasPrefix("【") && result.hasSuffix("】")) {
            let inner = String(result.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if standaloneSilenceHallucinations.contains(inner.lowercased()) {
                return ""
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Deterministic ASR homophone replacer compiled from the user's `domainGlossary` lines.
///
/// Supported line formats:
/// - `东福（常被误识为 东浦、东孚）` / `东福(常被误识为: 东浦, 东孚)`
/// - `东浦 -> 东福` / `东浦 => 东福` / `东浦→东福`
///
/// Pure-ASCII wrong terms (e.g. `OTO`, `GRC`) use case-insensitive word-boundary matching so substrings
/// inside unrelated words (like `photo` or `protocol`) are never corrupted.
public struct ASRGlossaryReplacer: Sendable, Equatable {
    public struct Rule: Sendable, Equatable {
        public let wrong: String
        public let correct: String
        public let isPureASCII: Bool
    }

    public static let empty = ASRGlossaryReplacer(rules: [])

    public let rules: [Rule]

    public init(rules: [Rule]) {
        self.rules = rules
    }

    public init(glossary: String?) {
        guard let glossary, !glossary.isEmpty else {
            self.rules = []
            return
        }
        var seen: [String: Rule] = [:]
        for rawLine in glossary.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            for (wrongRaw, correctRaw) in Self.parseLine(line) {
                let wrong = wrongRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                let correct = correctRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !wrong.isEmpty, !correct.isEmpty else { continue }
                let isASCII = Self.isPureASCIIToken(wrong)
                let dedupKey = isASCII ? wrong.lowercased() : wrong
                if (isASCII ? correct.lowercased() : correct) == dedupKey { continue }
                if seen[dedupKey] == nil {
                    seen[dedupKey] = Rule(wrong: wrong, correct: correct, isPureASCII: isASCII)
                }
            }
        }
        self.rules = seen.values.sorted { lhs, rhs in
            if lhs.wrong.count != rhs.wrong.count {
                return lhs.wrong.count > rhs.wrong.count
            }
            return lhs.wrong < rhs.wrong
        }
    }

    public var isEmpty: Bool { rules.isEmpty }

    public func apply(to text: String) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }
        var result = text
        for rule in rules {
            if rule.isPureASCII {
                let escaped = NSRegularExpression.escapedPattern(for: rule.wrong)
                let pattern = "(?<![A-Za-z0-9_])\(escaped)(?![A-Za-z0-9_])"
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                    let range = NSRange(result.startIndex..<result.endIndex, in: result)
                    let template = NSRegularExpression.escapedTemplate(for: rule.correct)
                    result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
                }
            } else {
                result = result.replacingOccurrences(of: rule.wrong, with: rule.correct)
            }
        }
        return result
    }

    private static func parseLine(_ line: String) -> [(wrong: String, correct: String)] {
        // Format 1: `正确词（常被误识为 错词1、错词2）` or `正确词(误识为: 错词1, 错词2)`
        let openChars: [Character] = ["（", "("]
        let closeChars: [Character] = ["）", ")"]
        if let openIdx = line.firstIndex(where: { openChars.contains($0) }),
           let closeIdx = line.lastIndex(where: { closeChars.contains($0) }),
           openIdx < closeIdx {
            let correct = String(line[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let inner = String(line[line.index(after: openIdx)..<closeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let markers = ["常被误识为", "易被误识为", "被误识为", "误识为", "常听成", "听成"]
            for marker in markers {
                if let range = inner.range(of: marker) {
                    let tail = String(inner[range.upperBound...])
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：")))
                    let wrongs = splitWrongTerms(tail)
                    return wrongs.map { ($0, correct) }
                }
            }
        }

        // Format 2: `错词 -> 正确词` / `错词 => 正确词` / `错词 → 正确词`
        for arrow in ["->", "=>", "→"] {
            if let range = line.range(of: arrow) {
                let lhs = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rhs = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !lhs.isEmpty, !rhs.isEmpty else { return [] }
                return splitWrongTerms(lhs).map { ($0, rhs) }
            }
        }
        return []
    }

    private static func splitWrongTerms(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: "、,，/；;")
        return raw
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func isPureASCIIToken(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.isASCII }
    }
}
