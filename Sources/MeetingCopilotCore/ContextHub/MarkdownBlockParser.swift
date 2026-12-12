import Foundation

/// A single item inside a parsed Markdown ordered or unordered list.
public struct MarkdownListItem: Equatable, Sendable {
    public let indentLevel: Int
    public let marker: String
    public let text: String
    public let taskChecked: Bool?
    public let sourceLineIndex: Int?

    public init(
        indentLevel: Int,
        marker: String,
        text: String,
        taskChecked: Bool? = nil,
        sourceLineIndex: Int? = nil
    ) {
        self.indentLevel = indentLevel
        self.marker = marker
        self.text = text
        self.taskChecked = taskChecked
        self.sourceLineIndex = sourceLineIndex
    }
}

/// Block-level AST nodes produced by `MarkdownBlockParser`.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case unorderedList(items: [MarkdownListItem])
    case orderedList(items: [MarkdownListItem])
    case codeBlock(language: String?, code: String)
    case blockquote(text: String)
    case table(headers: [String], rows: [[String]])
    case divider
}

/// Pure-Swift, zero-dependency, streaming-safe block Markdown parser.
public enum MarkdownBlockParser {
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        guard !markdown.isEmpty else { return [] }

        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var blocks: [MarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]

            if isBlank(line) {
                index += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~), streaming-safe if unclosed.
            if let fence = parseFenceOpening(line) {
                index += 1
                var codeLines: [String] = []
                while index < lines.count {
                    if isFenceClosing(lines[index], marker: fence.char, minCount: fence.count) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. ATX heading (#..###### + space, stripping optional trailing #s).
            if let heading = parseHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // 3. Horizontal rule (---, ***, ___ with optional spaces, 3+ chars).
            // Checked before unordered lists so `- - -` and `* * *` are recognized as dividers.
            if isHorizontalRule(line) {
                blocks.append(.divider)
                index += 1
                continue
            }

            // 4. Blockquote (> or > ...), merging consecutive quote lines.
            if let firstQuoteLine = parseBlockquoteLine(line) {
                var quoteLines = [firstQuoteLine]
                index += 1
                while index < lines.count, let nextQuote = parseBlockquoteLine(lines[index]) {
                    quoteLines.append(nextQuote)
                    index += 1
                }
                blocks.append(.blockquote(text: quoteLines.joined(separator: "\n")))
                continue
            }

            // 5. GFM Table (header with | + valid separator row + 0+ body rows with |).
            if let table = parseTable(lines: lines, startIndex: index) {
                blocks.append(.table(headers: table.headers, rows: table.rows))
                index = table.nextIndex
                continue
            }

            // 6. Unordered list (- , * , + ), including GFM task items (- [ ] / - [x]).
            if let firstItem = parseUnorderedListItem(line, lineIndex: index) {
                var items = [firstItem]
                index += 1
                while index < lines.count,
                      !isHorizontalRule(lines[index]),
                      let nextItem = parseUnorderedListItem(lines[index], lineIndex: index) {
                    items.append(nextItem)
                    index += 1
                }
                blocks.append(.unorderedList(items: items))
                continue
            }

            // 7. Ordered list (1. , 2) , etc.).
            if let firstItem = parseOrderedListItem(line) {
                var items = [firstItem]
                index += 1
                while index < lines.count,
                      let nextItem = parseOrderedListItem(lines[index]) {
                    items.append(nextItem)
                    index += 1
                }
                blocks.append(.orderedList(items: items))
                continue
            }

            // 8. Paragraph: merge consecutive non-blank, non-block lines with \n.
            var paragraphLines = [line]
            index += 1
            while index < lines.count {
                let candidate = lines[index]
                if isBlank(candidate) || startsNonParagraphBlock(lines: lines, at: index) {
                    break
                }
                paragraphLines.append(candidate)
                index += 1
            }
            blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
        }

        return blocks
    }

    // MARK: - Block Detectors

    private static func isBlank(_ line: String) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func startsNonParagraphBlock(lines: [String], at index: Int) -> Bool {
        let line = lines[index]
        if parseFenceOpening(line) != nil { return true }
        if parseHeading(line) != nil { return true }
        if isHorizontalRule(line) { return true }
        if parseBlockquoteLine(line) != nil { return true }
        if isTableStart(lines: lines, at: index) { return true }
        if parseUnorderedListItem(line) != nil { return true }
        if parseOrderedListItem(line) != nil { return true }
        return false
    }

    // MARK: - Fenced Code Blocks

    private struct FenceOpening {
        let char: Character
        let count: Int
        let language: String?
    }

    private static func parseFenceOpening(_ line: String) -> FenceOpening? {
        let trimmed = trimLeadingSpaces(line, maxSpaces: nil)
        guard let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }

        var count = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == first {
            count += 1
            idx = trimmed.index(after: idx)
        }
        guard count >= 3 else { return nil }

        let remainder = String(trimmed[idx...])
        // Backtick info strings cannot contain backticks (prevents inline ```code``` from opening a fence).
        if first == "`" && remainder.contains("`") {
            return nil
        }

        let trimmedInfo = remainder.trimmingCharacters(in: .whitespaces)
        let language = trimmedInfo.isEmpty ? nil : trimmedInfo
        return FenceOpening(char: first, count: count, language: language)
    }

    private static func isFenceClosing(_ line: String, marker: Character, minCount: Int) -> Bool {
        let trimmed = trimLeadingSpaces(line, maxSpaces: nil)
        var count = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == marker {
            count += 1
            idx = trimmed.index(after: idx)
        }
        guard count >= minCount else { return false }
        return trimmed[idx...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    // MARK: - ATX Headings

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        let trimmed = trimLeadingSpaces(line, maxSpaces: 3)
        guard trimmed.first == "#" else { return nil }

        var level = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == "#" {
            level += 1
            idx = trimmed.index(after: idx)
        }
        guard (1...6).contains(level) else { return nil }

        // Require whitespace after leading `#`s so `#hashtag` stays a paragraph.
        guard idx < trimmed.endIndex && (trimmed[idx] == " " || trimmed[idx] == "\t") else {
            return nil
        }

        var content = trimmed[idx...].trimmingCharacters(in: .whitespaces)
        content = stripOptionalClosingHashes(content)
        return (level: level, text: content)
    }

    private static func stripOptionalClosingHashes(_ text: String) -> String {
        guard text.hasSuffix("#") else { return text }
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == "#" {
                end = prev
            } else {
                break
            }
        }
        // Only strip trailing hashes if they cover the whole text or are preceded by whitespace
        // (keeps headings like "### C#" intact).
        if end == text.startIndex {
            return ""
        }
        let beforeHashes = text[text.index(before: end)]
        guard beforeHashes == " " || beforeHashes == "\t" else {
            return text
        }
        return text[..<end].trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Horizontal Rules

    private static func isHorizontalRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let marker = trimmed.first, marker == "-" || marker == "*" || marker == "_" else {
            return false
        }
        var markerCount = 0
        for ch in trimmed {
            if ch == marker {
                markerCount += 1
            } else if ch == " " || ch == "\t" {
                continue
            } else {
                return false
            }
        }
        return markerCount >= 3
    }

    // MARK: - Blockquotes

    private static func parseBlockquoteLine(_ line: String) -> String? {
        let trimmed = trimLeadingSpaces(line, maxSpaces: 3)
        guard trimmed.first == ">" else { return nil }
        var idx = trimmed.index(after: trimmed.startIndex)
        if idx < trimmed.endIndex && trimmed[idx] == " " {
            idx = trimmed.index(after: idx)
        }
        return String(trimmed[idx...])
    }

    // MARK: - GFM Tables

    private struct ParsedTable {
        let headers: [String]
        let rows: [[String]]
        let nextIndex: Int
    }

    private static func isTableStart(lines: [String], at index: Int) -> Bool {
        guard index + 1 < lines.count else { return false }
        let headerLine = lines[index]
        let separatorLine = lines[index + 1]
        guard headerLine.contains("|") else { return false }

        let headers = splitTableCells(headerLine)
        guard !headers.isEmpty else { return false }

        guard let separatorCount = parseTableSeparatorCellCount(separatorLine) else {
            return false
        }
        // Guard against `foo | bar\n---` being misparsed as a table when the separator has no pipe.
        if !separatorLine.contains("|") && separatorCount != headers.count {
            return false
        }
        return true
    }

    private static func parseTable(lines: [String], startIndex: Int) -> ParsedTable? {
        guard isTableStart(lines: lines, at: startIndex) else { return nil }

        let headers = splitTableCells(lines[startIndex])
        let columnCount = headers.count
        var rows: [[String]] = []
        var index = startIndex + 2

        while index < lines.count {
            let line = lines[index]
            if isBlank(line) || !line.contains("|") {
                break
            }
            // Stop if a clear non-table block starts (unless the line explicitly begins with `|`).
            let leadingTrimmed = trimLeadingSpaces(line, maxSpaces: nil)
            if !leadingTrimmed.hasPrefix("|") {
                if parseFenceOpening(line) != nil
                    || parseHeading(line) != nil
                    || isHorizontalRule(line)
                    || parseBlockquoteLine(line) != nil
                    || parseUnorderedListItem(line) != nil
                    || parseOrderedListItem(line) != nil {
                    break
                }
            }

            var cells = splitTableCells(line)
            if cells.count < columnCount {
                cells.append(contentsOf: Array(repeating: "", count: columnCount - cells.count))
            } else if cells.count > columnCount {
                cells = Array(cells.prefix(columnCount))
            }
            rows.append(cells)
            index += 1
        }

        return ParsedTable(headers: headers, rows: rows, nextIndex: index)
    }

    private static func parseTableSeparatorCellCount(_ line: String) -> Int? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("-") else { return nil }

        let cells = splitTableCells(trimmed)
        guard !cells.isEmpty else { return nil }

        for cell in cells {
            guard isTableSeparatorCell(cell) else { return nil }
        }
        return cells.count
    }

    private static func isTableSeparatorCell(_ rawCell: String) -> Bool {
        let cell = rawCell.trimmingCharacters(in: .whitespaces)
        guard cell.count >= 2 else { return false }

        var slice = cell[...]
        if slice.first == ":" {
            slice = slice.dropFirst()
        }
        if slice.last == ":" {
            slice = slice.dropLast()
        }
        guard slice.count >= 2 else { return false }
        return slice.allSatisfy { $0 == "-" }
    }

    private static func splitTableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var escaped = false

        for ch in trimmed {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    // MARK: - Lists

    private static func parseUnorderedListItem(_ line: String, lineIndex: Int? = nil) -> MarkdownListItem? {
        let (indentSpaces, remainder) = splitLeadingIndent(line)
        guard let markerChar = remainder.first,
              markerChar == "-" || markerChar == "*" || markerChar == "+" else {
            return nil
        }
        let afterMarker = remainder.index(after: remainder.startIndex)
        guard afterMarker < remainder.endIndex,
              remainder[afterMarker] == " " || remainder[afterMarker] == "\t" else {
            return nil
        }

        let textStart = remainder.index(after: afterMarker)
        let rawText = String(remainder[textStart...]).trimmingCharacters(in: .whitespaces)
        if let parsedTask = parseTaskPrefix(rawText) {
            return MarkdownListItem(
                indentLevel: indentSpaces / 2,
                marker: String(markerChar),
                text: parsedTask.text,
                taskChecked: parsedTask.checked,
                sourceLineIndex: lineIndex
            )
        }
        return MarkdownListItem(
            indentLevel: indentSpaces / 2,
            marker: String(markerChar),
            text: rawText
        )
    }

    private static func parseTaskPrefix(_ rawText: String) -> (checked: Bool, text: String)? {
        guard rawText.count >= 3, rawText.first == "[" else { return nil }
        let checkIdx = rawText.index(after: rawText.startIndex)
        let checkChar = rawText[checkIdx]
        guard checkChar == " " || checkChar == "x" || checkChar == "X" else { return nil }
        let closeIdx = rawText.index(after: checkIdx)
        guard closeIdx < rawText.endIndex && rawText[closeIdx] == "]" else { return nil }
        let afterClose = rawText.index(after: closeIdx)
        if afterClose < rawText.endIndex {
            guard rawText[afterClose] == " " || rawText[afterClose] == "\t" else { return nil }
            let body = String(rawText[rawText.index(after: afterClose)...]).trimmingCharacters(in: .whitespaces)
            return (checked: checkChar != " ", text: body)
        }
        return (checked: checkChar != " ", text: "")
    }

    private static func parseOrderedListItem(_ line: String) -> MarkdownListItem? {
        let (indentSpaces, remainder) = splitLeadingIndent(line)
        var idx = remainder.startIndex
        while idx < remainder.endIndex && remainder[idx].isASCII && remainder[idx].isNumber {
            idx = remainder.index(after: idx)
        }
        // Require at least one digit followed by `.` or `)`.
        guard idx > remainder.startIndex, idx < remainder.endIndex else {
            return nil
        }
        let delimiter = remainder[idx]
        guard delimiter == "." || delimiter == ")" else {
            return nil
        }

        let afterDelimiter = remainder.index(after: idx)
        guard afterDelimiter < remainder.endIndex,
              remainder[afterDelimiter] == " " || remainder[afterDelimiter] == "\t" else {
            return nil
        }

        let marker = String(remainder[..<afterDelimiter])
        let textStart = remainder.index(after: afterDelimiter)
        let text = String(remainder[textStart...]).trimmingCharacters(in: .whitespaces)
        return MarkdownListItem(
            indentLevel: indentSpaces / 2,
            marker: marker,
            text: text
        )
    }

    // MARK: - Whitespace Utilities

    private static func splitLeadingIndent(_ line: String) -> (spaces: Int, remainder: Substring) {
        var spaces = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " {
                spaces += 1
                idx = line.index(after: idx)
            } else if ch == "\t" {
                spaces += 2
                idx = line.index(after: idx)
            } else {
                break
            }
        }
        return (spaces, line[idx...])
    }

    private static func trimLeadingSpaces(_ line: String, maxSpaces: Int?) -> Substring {
        var removed = 0
        var idx = line.startIndex
        while idx < line.endIndex && line[idx] == " " {
            if let limit = maxSpaces, removed >= limit {
                break
            }
            removed += 1
            idx = line.index(after: idx)
        }
        return line[idx...]
    }
}
