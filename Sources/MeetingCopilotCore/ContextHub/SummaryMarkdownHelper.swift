import Foundation

/// Pure-Swift helpers for post-meeting summary Markdown interactivity:
/// - Toggling GFM task-list checkboxes by 0-based source line index
/// - Scanning and resolving `[MM:SS]` / `[HH:mm]` / `[HH:mm:ss]` timestamp citations
public enum SummaryMarkdownHelper {
    public struct TimestampMatch: Equatable, Sendable {
        public let range: Range<String.Index>
        public let token: String

        public init(range: Range<String.Index>, token: String) {
            self.range = range
            self.token = token
        }
    }

    /// Toggles a GFM task list item (`- [ ] `, `- [x] `, `- [X] `, `* [ ] `, `+ [ ] `)
    /// on the exact 0-based `lineIndex` of `markdown`.
    /// Preserves original line endings (`\r\n` vs `\n`). Returns `nil` if out of bounds or not a task line.
    public static func toggleTaskItem(in markdown: String, atLineIndex lineIndex: Int) -> String? {
        guard lineIndex >= 0 else { return nil }
        let usesCRLF = markdown.contains("\r\n")
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lineIndex < lines.count else { return nil }

        let line = lines[lineIndex]
        var idx = line.startIndex
        while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex else { return nil }
        let marker = line[idx]
        guard marker == "-" || marker == "*" || marker == "+" else { return nil }
        idx = line.index(after: idx)

        guard idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") else { return nil }
        while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }

        // Expect `[ ]`, `[x]`, or `[X]` followed by whitespace or end-of-line.
        guard idx < line.endIndex && line[idx] == "[" else { return nil }
        let checkIdx = line.index(after: idx)
        guard checkIdx < line.endIndex else { return nil }
        let checkChar = line[checkIdx]
        guard checkChar == " " || checkChar == "x" || checkChar == "X" else { return nil }
        let closeIdx = line.index(after: checkIdx)
        guard closeIdx < line.endIndex && line[closeIdx] == "]" else { return nil }
        let afterClose = line.index(after: closeIdx)
        if afterClose < line.endIndex && line[afterClose] != " " && line[afterClose] != "\t" {
            return nil
        }

        let replacement = (checkChar == " ") ? "x" : " "
        var updatedLine = line
        updatedLine.replaceSubrange(checkIdx...checkIdx, with: replacement)
        lines[lineIndex] = updatedLine

        let separator = usesCRLF ? "\r\n" : "\n"
        return lines.joined(separator: separator)
    }

    /// Scans `text` for bracketed timestamp citations such as `[03:45]`, `[14:35]`, or `[01:05:30]`.
    public static func findTimestampMatches(in text: String) -> [TimestampMatch] {
        var matches: [TimestampMatch] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            guard text[idx] == "[" else {
                idx = text.index(after: idx)
                continue
            }
            guard let closeIdx = text[text.index(after: idx)...].firstIndex(of: "]") else {
                break
            }
            let inner = String(text[text.index(after: idx)..<closeIdx])
            if isValidTimestampBody(inner) {
                let end = text.index(after: closeIdx)
                matches.append(TimestampMatch(range: idx..<end, token: inner))
                idx = end
            } else {
                idx = text.index(after: idx)
            }
        }
        return matches
    }

    /// Resolves a timestamp token (`[MM:SS]`, `[HH:mm]`, or `[HH:mm:ss]`) into seconds relative to session start.
    ///
    /// For 2-part `AA:BB` tokens:
    /// - When `sessionStartedAt` is available and `AA:BB` interpreted as wall-clock `HH:mm` falls within the
    ///   session's time window (`[-60s, max(duration + 120s, 3600s)]`), wall-clock offset is preferred
    ///   (matching `PostMeetingSummarizer`'s `[HH:mm]` citation format).
    /// - Otherwise, falls back to relative `MM:SS` (`AA * 60 + BB`).
    public static func resolveTimestampSeconds(
        _ rawToken: String,
        sessionStartedAt: Date?,
        sessionDurationSec: Double,
        calendar: Calendar = .current
    ) -> Double? {
        var body = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("[") && body.hasSuffix("]") && body.count >= 2 {
            body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard isValidTimestampBody(body) else { return nil }

        let parts = body.split(separator: ":").compactMap { Int($0) }
        if parts.count == 3 {
            let h = parts[0], m = parts[1], s = parts[2]
            if let startedAt = sessionStartedAt, (0...23).contains(h) {
                if let clockOffset = wallClockOffset(
                    hour: h,
                    minute: m,
                    second: s,
                    sessionStartedAt: startedAt,
                    sessionDurationSec: sessionDurationSec,
                    calendar: calendar
                ) {
                    return clockOffset
                }
            }
            return Double(h * 3600 + m * 60 + s)
        }

        guard parts.count == 2 else { return nil }
        let a = parts[0], b = parts[1]
        if let startedAt = sessionStartedAt, (0...23).contains(a) {
            if let clockOffset = wallClockOffset(
                hour: a,
                minute: b,
                second: 0,
                sessionStartedAt: startedAt,
                sessionDurationSec: sessionDurationSec,
                calendar: calendar
            ) {
                return clockOffset
            }
        }
        return Double(a * 60 + b)
    }

    private static func wallClockOffset(
        hour: Int,
        minute: Int,
        second: Int,
        sessionStartedAt: Date,
        sessionDurationSec: Double,
        calendar: Calendar
    ) -> Double? {
        var comps = calendar.dateComponents([.year, .month, .day], from: sessionStartedAt)
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let sameDay = calendar.date(from: comps) else { return nil }

        let upperBound = max(sessionDurationSec + 120.0, 3600.0)
        let sameDayOffset = sameDay.timeIntervalSince(sessionStartedAt)
        if sameDayOffset >= -60.0 && sameDayOffset <= upperBound {
            return max(0.0, sameDayOffset)
        }

        // Handle meetings that cross midnight.
        if let nextDay = calendar.date(byAdding: .day, value: 1, to: sameDay) {
            let nextDayOffset = nextDay.timeIntervalSince(sessionStartedAt)
            if nextDayOffset >= -60.0 && nextDayOffset <= upperBound {
                return max(0.0, nextDayOffset)
            }
        }
        return nil
    }

    private static func isValidTimestampBody(_ body: String) -> Bool {
        let parts = body.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return false }
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
            if index == 0 {
                guard part.count == 1 || part.count == 2 else { return false }
            } else {
                guard part.count == 2 else { return false }
            }
        }
        let nums = parts.compactMap { Int($0) }
        guard nums.count == parts.count else { return false }
        if nums.count == 2 {
            return (0...99).contains(nums[0]) && (0...59).contains(nums[1])
        } else {
            return (0...99).contains(nums[0]) && (0...59).contains(nums[1]) && (0...59).contains(nums[2])
        }
    }
}
