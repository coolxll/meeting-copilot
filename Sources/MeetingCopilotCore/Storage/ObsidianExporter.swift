import Foundation

public enum ObsidianExporterError: Error, LocalizedError, Sendable, Equatable {
    case invalidFilename(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFilename(let name):
            return "无效的导出文件名：\"\(name)\"（不允许路径分隔符、相对路径或控制字符）"
        }
    }
}

public struct ObsidianExporter: Sendable {
    public init() {}

    /// Renders the main meeting note Markdown.
    /// When `transcriptFilename` is provided (default behavior of `export(...)` when transcript segments exist),
    /// the note links to the companion `*_原始转写.md` file instead of inlining thousands of transcript lines.
    public func renderMarkdown(
        session: LoadedSession,
        summary: String? = nil,
        transcriptFilename: String? = nil,
        inlineRawTranscriptFallback: Bool = true,
        exportedAt: Date = Date()
    ) -> String {
        let meta = session.metadata
        let dateStr = MeetingCoding.formatDateOnly(meta.startedAt)
        let exportedDateStr = MeetingCoding.formatDateOnly(exportedAt)
        let weekInfo = Self.isoWeekInfo(for: meta.startedAt)
        let durationMin = Self.durationMinutes(for: session)
        let escapedTitle = Self.escapeYAMLDoubleQuoted(meta.title)
        let displayTitle = Self.cleanHeadingTitle(meta.title)

        var lines: [String] = [
            "---",
            "type: meeting",
            "title: \"\(escapedTitle)\"",
            "date: \(dateStr)",
            "week: \(weekInfo.yamlValue)",
            "duration_min: \(durationMin)",
            "tags:",
            "  - meeting",
            "  - \(meta.scenario.rawValue)",
            "---",
            "",
            "# \(displayTitle)",
            "",
            "- 会议日期：\(dateStr)",
            "- 整理日期：\(exportedDateStr)",
            "- 会议时长：约 \(durationMin) 分钟"
        ]

        if let transcriptFilename, !transcriptFilename.isEmpty {
            let linkTarget = Self.markdownRelativeLinkTarget(transcriptFilename)
            lines.append("- 原始转写：[原始转写](\(linkTarget))")
        }

        let normalizedSummary = Self.normalizeSummaryBody(summary ?? "")
        if !normalizedSummary.isEmpty {
            lines.append("")
            lines.append(normalizedSummary)
        } else if transcriptFilename == nil && meta.chapters.isEmpty && session.bookmarks.isEmpty {
            lines.append("")
            lines.append("_暂无终稿纪要。_")
        }

        if !meta.chapters.isEmpty {
            lines.append("")
            lines.append("## 章节速览")
            lines.append("")
            for chapter in meta.chapters.sorted(by: { $0.startMs < $1.startMs }) {
                let offsetSec = Double(chapter.startMs) / 1000.0
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: offsetSec)
                let rel = MeetingCoding.formatOffset(offsetSec)
                let headline = chapter.headline.trimmingCharacters(in: .whitespacesAndNewlines)
                let summaryText = chapter.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let titleText = headline.isEmpty ? "未命名章节" : headline
                if summaryText.isEmpty {
                    lines.append("- **[\(clock) | \(rel)] \(titleText)**")
                } else {
                    lines.append("- **[\(clock) | \(rel)] \(titleText)**：\(summaryText)")
                }
            }
        }

        if !session.bookmarks.isEmpty {
            lines.append("")
            lines.append("## 关键微书签")
            lines.append("")
            for bm in session.bookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: bm.offsetSec)
                let rel = MeetingCoding.formatOffset(bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("- **[\(clock) | \(rel)]** \(note.isEmpty ? "重点标记" : note)")
            }
        }

        // Single-file fallback (when caller invokes renderMarkdown directly without a companion transcript file)
        if transcriptFilename == nil && (inlineRawTranscriptFallback || normalizedSummary.isEmpty) {
            let visibleSegments = session.segments.filter(\.isVisibleInTranscript)
            if !visibleSegments.isEmpty {
                lines.append("")
                lines.append("## 原始转写")
                lines.append("")
                for seg in visibleSegments {
                    let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                    let rel = MeetingCoding.formatOffset(seg.startOffsetSec)
                    let sanitized = seg.effectiveText
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: " ")
                    lines.append("- **[\(clock) | \(rel)] \(seg.effectiveSpeakerDisplayName)**：\(sanitized)")
                }
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Renders the companion `*_原始转写.md` Markdown file.
    public func renderTranscriptMarkdown(
        session: LoadedSession,
        summaryFilename: String? = nil
    ) -> String {
        let meta = session.metadata
        let dateStr = MeetingCoding.formatDateOnly(meta.startedAt)
        let durationMin = Self.durationMinutes(for: session)
        let displayTitle = Self.cleanHeadingTitle(meta.title)

        var lines: [String] = [
            "# \(displayTitle) · 原始转写",
            "",
            "- 会议日期：\(dateStr)",
            "- 会议时长：约 \(durationMin) 分钟"
        ]
        if let summaryFilename, !summaryFilename.isEmpty {
            let linkTarget = Self.markdownRelativeLinkTarget(summaryFilename)
            lines.append("- 关联纪要：[会议纪要](\(linkTarget))")
        }
        lines.append("")
        lines.append("---")
        lines.append("")

        let visibleSegments = session.segments.filter(\.isVisibleInTranscript)
        if visibleSegments.isEmpty {
            lines.append("_暂无逐字稿内容。_")
        } else {
            for seg in visibleSegments {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                let rel = MeetingCoding.formatOffset(seg.startOffsetSec)
                let sanitized = seg.effectiveText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                lines.append("- **[\(clock) | \(rel)] \(seg.effectiveSpeakerDisplayName)**：\(sanitized)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Resolves the weekly archive directory `{vault}/{YYYY}/W{WW}_{MMDD}-{MMDD}` for `date`,
    /// avoiding duplicate year/week segments if `targetDirectory` already points at a year or week folder.
    public static func weeklyArchiveDirectory(for date: Date, under targetDirectory: URL) -> URL {
        let weekInfo = isoWeekInfo(for: date)
        let lastComponent = targetDirectory.lastPathComponent
        if lastComponent == weekInfo.folderName || isWeekFolderName(lastComponent) {
            return targetDirectory
        }
        if lastComponent == String(weekInfo.year) || isFourDigitYear(lastComponent) {
            return targetDirectory.appendingPathComponent(weekInfo.folderName, isDirectory: true)
        }
        return targetDirectory
            .appendingPathComponent(String(weekInfo.year), isDirectory: true)
            .appendingPathComponent(weekInfo.folderName, isDirectory: true)
    }

    @discardableResult
    public func export(
        session: LoadedSession,
        summary: String? = nil,
        toDirectory targetDirectory: URL,
        filename: String? = nil,
        overwriteExisting: Bool = false,
        includeRawTranscript: Bool = true
    ) throws -> URL {
        let fm = FileManager.default
        let archiveDir = Self.weeklyArchiveDirectory(for: session.metadata.startedAt, under: targetDirectory)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let baseName: String
        if let filename {
            baseName = try Self.validateCustomFilename(filename)
        } else {
            baseName = "\(Self.defaultSummaryFilenameStem(for: session.metadata)).md"
        }

        let targetURL = try Self.resolveTargetURL(
            baseFilename: baseName,
            in: archiveDir,
            overwriteExisting: overwriteExisting,
            fileManager: fm
        )
        let resolvedSummaryName = targetURL.lastPathComponent

        let hasSummaryBody = !Self.normalizeSummaryBody(summary ?? "").isEmpty
        let shouldWriteCompanionTranscript = includeRawTranscript || !hasSummaryBody

        let visibleSegments = session.segments.filter(\.isVisibleInTranscript)
        var transcriptFilename: String?
        if shouldWriteCompanionTranscript && !visibleSegments.isEmpty {
            let candidateTranscriptName = Self.companionTranscriptFilename(forSummaryFilename: resolvedSummaryName)
            let transcriptURL = try Self.resolveTargetURL(
                baseFilename: candidateTranscriptName,
                in: archiveDir,
                overwriteExisting: overwriteExisting,
                fileManager: fm
            )
            let transcriptMarkdown = renderTranscriptMarkdown(
                session: session,
                summaryFilename: resolvedSummaryName
            )
            try Self.atomicWrite(transcriptMarkdown, to: transcriptURL, overwriteExisting: overwriteExisting, fileManager: fm)
            transcriptFilename = transcriptURL.lastPathComponent
        }

        let markdown = renderMarkdown(
            session: session,
            summary: summary,
            transcriptFilename: transcriptFilename,
            inlineRawTranscriptFallback: shouldWriteCompanionTranscript
        )
        try Self.atomicWrite(markdown, to: targetURL, overwriteExisting: overwriteExisting, fileManager: fm)
        return targetURL
    }

    // MARK: - Helpers

    struct ISOWeekInfo: Equatable {
        let year: Int
        let weekOfYear: Int
        let folderName: String
        let yamlValue: String
    }

    static func isoWeekInfo(for date: Date, timeZone: TimeZone = .current) -> ISOWeekInfo {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        let year = calendar.component(.yearForWeekOfYear, from: date)
        let week = calendar.component(.weekOfYear, from: date)

        var startComps = DateComponents()
        startComps.yearForWeekOfYear = year
        startComps.weekOfYear = week
        startComps.weekday = 2 // Monday in ISO-8601
        let monday = calendar.date(from: startComps) ?? date
        let sunday = calendar.date(byAdding: .day, value: 6, to: monday) ?? date

        let mmdd = DateFormatter()
        mmdd.calendar = calendar
        mmdd.locale = Locale(identifier: "en_US_POSIX")
        mmdd.timeZone = timeZone
        mmdd.dateFormat = "MMdd"

        let startMMDD = mmdd.string(from: monday)
        let endMMDD = mmdd.string(from: sunday)
        let weekTwoDigits = String(format: "%02d", week)
        return ISOWeekInfo(
            year: year,
            weekOfYear: week,
            folderName: "W\(weekTwoDigits)_\(startMMDD)-\(endMMDD)",
            yamlValue: "\(year)-W\(weekTwoDigits)"
        )
    }

    private static func isFourDigitYear(_ value: String) -> Bool {
        value.count == 4 && value.allSatisfy(\.isASCII) && value.allSatisfy(\.isNumber)
    }

    private static func isWeekFolderName(_ value: String) -> Bool {
        // Matches W01_1229-0104 .. W53_...
        guard value.hasPrefix("W"), let underscoreIdx = value.firstIndex(of: "_") else { return false }
        let weekPart = value[value.index(after: value.startIndex)..<underscoreIdx]
        return (1...2).contains(weekPart.count) && weekPart.allSatisfy(\.isNumber)
    }

    private static func durationMinutes(for session: LoadedSession) -> Int {
        let meta = session.metadata
        let durationSec: Double
        if let endedAt = meta.endedAt {
            durationSec = max(0, endedAt.timeIntervalSince(meta.startedAt))
        } else if let lastEnd = session.segments.map(\.endOffsetSec).max() {
            durationSec = max(0, lastEnd)
        } else {
            durationSec = 0
        }
        return max(1, Int((durationSec / 60.0).rounded()))
    }

    private static func cleanHeadingTitle(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? "未命名会议" : collapsed
    }

    private static func defaultSummaryFilenameStem(for metadata: SessionMetadata) -> String {
        let compactDate = MeetingCoding.formatDateOnly(metadata.startedAt).replacingOccurrences(of: "-", with: "")
        var title = sanitizeFilenameTitle(metadata.title)
        for suffix in ["_会议纪要", "-会议纪要", " 会议纪要", "会议纪要"] {
            if title.hasSuffix(suffix) && title.count > suffix.count {
                title = String(title.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
                break
            }
        }
        if title.isEmpty {
            title = "未命名会议"
        }
        return "\(compactDate)_\(title)_会议纪要"
    }

    private static func companionTranscriptFilename(forSummaryFilename summaryFilename: String) -> String {
        let stem = summaryFilename.hasSuffix(".md")
            ? String(summaryFilename.dropLast(3))
            : summaryFilename
        if stem.hasSuffix("_会议纪要") {
            return "\(stem.dropLast(5))_原始转写.md"
        }
        // Handle collision suffix like `20261212_会议_会议纪要-2` -> `20261212_会议_原始转写-2.md`
        if let range = stem.range(of: "_会议纪要-", options: .backwards) {
            let prefix = stem[..<range.lowerBound]
            let suffix = stem[range.upperBound...]
            return "\(prefix)_原始转写-\(suffix).md"
        }
        return "\(stem)_原始转写.md"
    }

    private static func sanitizeFilenameTitle(_ raw: String) -> String {
        var cleaned = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        cleaned = cleaned.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }.joined()
        let parts = cleaned.split(whereSeparator: { $0.isWhitespace })
        cleaned = parts.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ". _-"))
        if cleaned.count > 80 {
            cleaned = String(cleaned.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". _-"))
        }
        return cleaned
    }

    /// Strips redundant leading H1 title / `# 会议纪要` from AI-generated summaries so heading levels stay clean.
    private static func normalizeSummaryBody(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var lines = trimmed.components(separatedBy: "\n")
        while let first = lines.first?.trimmingCharacters(in: .whitespaces), first.isEmpty {
            lines.removeFirst()
        }
        if let first = lines.first?.trimmingCharacters(in: .whitespaces), first.hasPrefix("# ") {
            lines.removeFirst()
            while let next = lines.first?.trimmingCharacters(in: .whitespaces), next.isEmpty {
                lines.removeFirst()
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func markdownRelativeLinkTarget(_ filename: String) -> String {
        filename.replacingOccurrences(of: " ", with: "%20")
    }

    private static func atomicWrite(
        _ content: String,
        to targetURL: URL,
        overwriteExisting: Bool,
        fileManager fm: FileManager
    ) throws {
        let dir = targetURL.deletingLastPathComponent()
        let tmpURL = dir.appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
        try Data(content.utf8).write(to: tmpURL, options: [.atomic])
        if overwriteExisting && fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: targetURL)
        }
    }

    private static func resolveTargetURL(
        baseFilename: String,
        in targetDirectory: URL,
        overwriteExisting: Bool,
        fileManager fm: FileManager
    ) throws -> URL {
        let standardizedDir = targetDirectory.standardizedFileURL
        let initialURL = targetDirectory.appendingPathComponent(baseFilename)
        guard initialURL.standardizedFileURL.deletingLastPathComponent() == standardizedDir else {
            throw ObsidianExporterError.invalidFilename(baseFilename)
        }
        if overwriteExisting || !fm.fileExists(atPath: initialURL.path) {
            return initialURL
        }
        let stem = baseFilename.hasSuffix(".md") ? String(baseFilename.dropLast(3)) : baseFilename
        var suffix = 2
        while true {
            let candidateName = "\(stem)-\(suffix).md"
            let candidateURL = targetDirectory.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            suffix += 1
        }
    }

    private static func escapeYAMLDoubleQuoted(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\":
                out.append("\\\\")
            case "\"":
                out.append("\\\"")
            case "\n":
                out.append("\\n")
            case "\r":
                out.append("\\r")
            case "\t":
                out.append("\\t")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func validateCustomFilename(_ raw: String) throws -> String {
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ObsidianExporterError.invalidFilename(raw)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              trimmed != ".md",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            throw ObsidianExporterError.invalidFilename(raw)
        }
        return trimmed.hasSuffix(".md") ? trimmed : "\(trimmed).md"
    }
}
