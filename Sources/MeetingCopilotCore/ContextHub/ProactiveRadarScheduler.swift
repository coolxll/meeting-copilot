import Foundation

// MARK: - Strict NO_INSIGHT Quiet Gate Parser & Prompt Builder

public enum ProactiveRadarParser {
    private struct RadarJSONPayload: Decodable {
        let title: String?
        let category: String?
        let bullets: [String]?
    }

    public static func buildRadarPrompt(
        sessionTitle: String,
        scenario: ScenarioProfile,
        deltaTranscript: String,
        bookmarks: [Bookmark],
        startedAt: Date
    ) -> String {
        var lines: [String] = [
            "【主动参谋雷达静默评估任务】",
            "- 会议主题：\(sessionTitle)",
            "- 场景角色：\(scenario.roleInstruction)",
            "",
            "【严格静默门控协议（必须遵守）】",
            "1. 如果新增讨论仅包含寒暄、例行进度同步、重复确认或没有高价值插话点，你**必须且只能**输出单个词：`NO_INSIGHT`（不要加任何标点、解释或客套话）。",
            "2. 只有当发现**更优方案 / 隐藏边界风险 / 前提假设冲突 / 此刻值得立即追问的高价值切入点**时，才输出严格 JSON 对象：",
            #"{"title":"不超过16字的洞察标题","category":"risk|better_solution|followup|assumption","bullets":["要点1（不超过35字）","要点2（不超过35字）"]}"#,
            "3. bullets 最多 3 条，短小精悍，方便发言人一眼扫完直接开口。"
        ]

        if !bookmarks.isEmpty {
            lines.append("")
            lines.append("【本轮新增人工微书签（高优先级）】")
            for bm in bookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("- 🔖 [\(clock)] \(note.isEmpty ? "重点标记" : note)")
            }
        }

        lines.append("")
        lines.append("【本轮新增逐字稿】")
        lines.append(deltaTranscript.trimmingCharacters(in: .whitespacesAndNewlines))
        return lines.joined(separator: "\n")
    }

    /// Parses raw model output under the strict `NO_INSIGHT` quiet gate.
    public static func parseSignal(from rawOutput: String, targetTimestampSec: Double) -> ProactiveRadarSignal {
        let stripped = stripOuterCodeFences(rawOutput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return .noOp }

        // Strict NO_INSIGHT quiet gate (handles `NO_INSIGHT`, "`NO_INSIGHT`", "NO_INSIGHT.", etc.)
        let normalizedGate = stripped
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"' "))
            .uppercased()
        if normalizedGate == "NO_INSIGHT"
            || normalizedGate.hasPrefix("NO_INSIGHT ")
            || normalizedGate.hasPrefix("NO_INSIGHT\n")
            || normalizedGate.hasPrefix("NO_INSIGHT.")
            || normalizedGate.hasPrefix("NO_INSIGHT。")
            || normalizedGate.hasPrefix("NO_INSIGHT:")
            || normalizedGate.hasPrefix("NO_INSIGHT：") {
            return .noOp
        }

        // 1. Attempt structured JSON extraction
        if let jsonObjectString = extractFirstJSONObject(from: stripped),
           let data = jsonObjectString.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(RadarJSONPayload.self, from: data) {
            let cleanTitle = decoded.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanBullets = (decoded.bullets ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(3)
            if cleanTitle.uppercased() == "NO_INSIGHT" {
                return .noOp
            }
            if !cleanTitle.isEmpty || !cleanBullets.isEmpty {
                let category = (decoded.category?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "insight"
                return .insight(
                    title: cleanTitle.isEmpty ? "参谋雷达提醒" : cleanTitle,
                    bullets: Array(cleanBullets),
                    targetTimestampSec: targetTimestampSec,
                    category: category
                )
            }
        }

        // 2. Fallback parser for concise Markdown title + bulleted output
        let nonEmptyLines = stripped
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !nonEmptyLines.isEmpty else { return .noOp }

        var title = ""
        var bullets: [String] = []
        for line in nonEmptyLines {
            if let bulletText = stripBulletPrefix(line) {
                if !bulletText.isEmpty && bullets.count < 3 {
                    bullets.append(bulletText)
                }
            } else if title.isEmpty {
                title = line
                    .trimmingCharacters(in: CharacterSet(charactersIn: "#* "))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if bullets.count < 3 {
                bullets.append(line)
            }
        }

        if title.uppercased().hasPrefix("NO_INSIGHT") {
            return .noOp
        }
        if title.isEmpty && bullets.isEmpty {
            return .noOp
        }

        return .insight(
            title: title.isEmpty ? "参谋雷达提醒" : title,
            bullets: bullets.isEmpty ? [title] : bullets,
            targetTimestampSec: targetTimestampSec,
            category: "insight"
        )
    }

    internal static func stripOuterCodeFences(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        if lines.first?.hasPrefix("```") == true {
            lines.removeFirst()
        }
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    internal static func extractFirstJSONObject(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        return String(text[start...end])
    }

    private static func stripBulletPrefix(_ line: String) -> String? {
        let prefixes = ["- ", "* ", "• ", "· "]
        for prefix in prefixes where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Match numbered bullets like "1. " or "1) "
        if let first = line.first, first.isNumber {
            let rest = line.dropFirst()
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") || rest.hasPrefix("、") {
                let dropLen = rest.hasPrefix("、") ? 1 : 2
                return String(rest.dropFirst(dropLen)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }
}

