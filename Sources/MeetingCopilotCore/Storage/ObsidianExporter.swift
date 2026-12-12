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

    public func renderMarkdown(
        session: LoadedSession,
        summary: String? = nil
    ) -> String {
        let meta = session.metadata
        let dateStr = MeetingCoding.formatDateOnly(meta.startedAt)
        let isoStarted = ISO8601DateFormatter().string(from: meta.startedAt)
        let durationSec: Double
        if let endedAt = meta.endedAt {
            durationSec = max(0, endedAt.timeIntervalSince(meta.startedAt))
        } else if let lastEnd = session.segments.map(\.endOffsetSec).max() {
            durationSec = max(0, lastEnd)
        } else {
            durationSec = 0
        }
        let durationMin = max(1, Int((durationSec / 60.0).rounded()))
        let escapedSessionId = Self.escapeYAMLDoubleQuoted(meta.sessionId)
        let escapedTitle = Self.escapeYAMLDoubleQuoted(meta.title)

        var lines: [String] = [
            "---",
            "type: meeting",
            "session_id: \"\(escapedSessionId)\"",
            "title: \"\(escapedTitle)\"",
            "scenario: \(meta.scenario.rawValue)",
            "audio_mode: \(meta.audioMode.rawValue)",
            "date: \(dateStr)",
            "started_at: \"\(isoStarted)\"",
            "duration_min: \(durationMin)",
            "tags:",
            "  - meeting",
            "  - \(meta.scenario.rawValue)",
            "---",
            "",
            "# \(meta.title)",
            "",
            "## 会议纪要",
            ""
        ]

        let cleanSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanSummary.isEmpty {
            lines.append(cleanSummary)
        } else {
            lines.append("_暂无结构化终稿纪要（可通过本地 MCP / 增量剪贴板或 P1 伴侣插件生成）。_")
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

        lines.append("")
        lines.append("## 关键微书签")
        lines.append("")
        if session.bookmarks.isEmpty {
            lines.append("_本次会议未添加微书签。_")
        } else {
            for bm in session.bookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: bm.offsetSec)
                let rel = MeetingCoding.formatOffset(bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("- **[\(clock) | \(rel)]** \(note.isEmpty ? "重点标记" : note)")
            }
        }

        lines.append("")
        lines.append("> [!quote]- 完整逐字稿（点击展开）")

        let visibleSegments = session.segments.filter(\.isVisibleInTranscript)
        if visibleSegments.isEmpty {
            lines.append("> _暂无逐字稿内容_")
        } else {
            for seg in visibleSegments {
                let clock = MeetingCoding.formatClockTime(startedAt: meta.startedAt, offsetSec: seg.startOffsetSec)
                let rel = MeetingCoding.formatOffset(seg.startOffsetSec)
                let sanitized = seg.text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                lines.append("> **[\(clock) | \(rel)] \(seg.effectiveSpeakerDisplayName)**：\(sanitized)")
            }
        }
        lines.append("")

        return lines.joined(separator: "\n")
    }

    @discardableResult
    public func export(
        session: LoadedSession,
        summary: String? = nil,
        toDirectory targetDirectory: URL,
        filename: String? = nil,
        overwriteExisting: Bool = false
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: targetDirectory, withIntermediateDirectories: true)

        let baseName: String
        if let filename {
            baseName = try Self.validateCustomFilename(filename)
        } else {
            let safeId = Self.defaultFilenameBase(for: session.metadata)
            baseName = "\(safeId).md"
        }

        let targetURL = try Self.resolveTargetURL(
            baseFilename: baseName,
            in: targetDirectory,
            overwriteExisting: overwriteExisting,
            fileManager: fm
        )
        let resolvedName = targetURL.lastPathComponent
        let tmpURL = targetDirectory.appendingPathComponent(".\(resolvedName).\(UUID().uuidString).tmp")
        let markdown = renderMarkdown(session: session, summary: summary)

        try Data(markdown.utf8).write(to: tmpURL, options: [.atomic])
        if overwriteExisting && fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: targetURL)
        }
        return targetURL
    }

    // MARK: - Helpers

    private static func defaultFilenameBase(for metadata: SessionMetadata) -> String {
        let candidate = metadata.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if SessionStore.isValidSessionId(candidate) && !candidate.isEmpty {
            return candidate
        }
        let dateStr = MeetingCoding.formatDateOnly(metadata.startedAt)
        let timeStr = MeetingCoding.formatHourMinuteCompact(metadata.startedAt)
        let slug = MeetingCoding.slugify(metadata.title)
        return "\(dateStr)_\(timeStr)_\(slug)"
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
