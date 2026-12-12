import AppKit
import SwiftUI
import MeetingCopilotCore

/// Stateless SwiftUI renderer for block + inline Markdown produced by `MarkdownBlockParser`.
public struct MarkdownContentView: View {
    public let markdown: String
    public let baseFontSize: CGFloat
    public let textOpacity: Double
    public let onToggleTaskItem: ((Int) -> Void)?
    public let onTapTimestamp: ((String) -> Void)?

    public init(
        markdown: String,
        baseFontSize: CGFloat = 11.5,
        textOpacity: Double = 0.90,
        onToggleTaskItem: ((Int) -> Void)? = nil,
        onTapTimestamp: ((String) -> Void)? = nil
    ) {
        self.markdown = markdown
        self.baseFontSize = baseFontSize
        self.textOpacity = textOpacity
        self.onToggleTaskItem = onToggleTaskItem
        self.onTapTimestamp = onTapTimestamp
    }

    public var body: some View {
        let blocks = MarkdownBlockParser.parse(markdown)

        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == "mc-ts",
               let onTapTimestamp,
               let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let token = components.queryItems?.first(where: { $0.name == "t" })?.value {
                onTapTimestamp(token)
                return .handled
            }
            return .systemAction
        })
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            headingView(level: level, text: text)

        case .paragraph(let text):
            inlineMarkdownText(text, fontSize: baseFontSize)
                .font(.system(size: baseFontSize))
                .foregroundStyle(Color.white.opacity(textOpacity))
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)

        case .unorderedList(let items):
            VStack(alignment: .leading, spacing: 3.5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    if let isChecked = item.taskChecked {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if let onToggleTaskItem, let lineIndex = item.sourceLineIndex {
                                Button {
                                    onToggleTaskItem(lineIndex)
                                } label: {
                                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                        .font(.system(size: max(baseFontSize, 11), weight: .semibold))
                                        .foregroundStyle(isChecked ? Color.mint : Color.white.opacity(0.58))
                                }
                                .buttonStyle(.plain)
                                .help(isChecked ? "标记为未完成" : "标记为已完成")
                            } else {
                                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                    .font(.system(size: max(baseFontSize, 11), weight: .semibold))
                                    .foregroundStyle(isChecked ? Color.mint : Color.white.opacity(0.58))
                            }
                            inlineMarkdownText(item.text, fontSize: baseFontSize)
                                .font(.system(size: baseFontSize))
                                .strikethrough(isChecked, color: Color.white.opacity(0.45))
                                .foregroundStyle(Color.white.opacity(isChecked ? textOpacity * 0.62 : textOpacity))
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, CGFloat(min(item.indentLevel, 3)) * 12)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(item.indentLevel == 0 ? "•" : "◦")
                                .font(.system(size: baseFontSize, weight: .semibold))
                                .foregroundStyle(
                                    item.indentLevel == 0
                                        ? Color.cyan.opacity(0.85)
                                        : Color.white.opacity(0.58)
                                )
                            inlineMarkdownText(item.text, fontSize: baseFontSize)
                                .font(.system(size: baseFontSize))
                                .foregroundStyle(Color.white.opacity(textOpacity))
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, CGFloat(min(item.indentLevel, 3)) * 12)
                    }
                }
            }

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 3.5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(item.marker)
                            .font(.system(size: max(baseFontSize - 0.5, 9.5), weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.cyan.opacity(0.85))
                        inlineMarkdownText(item.text, fontSize: baseFontSize)
                            .font(.system(size: baseFontSize))
                            .foregroundStyle(Color.white.opacity(textOpacity))
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(min(item.indentLevel, 3)) * 12)
                }
            }

        case .codeBlock(let language, let code):
            codeBlockView(language: language, code: code)

        case .blockquote(let text):
            blockquoteView(text: text)

        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)

        case .divider:
            Divider()
                .overlay(Color.white.opacity(0.14))
                .padding(.vertical, 2)
        }
    }

    private func headingView(level: Int, text: String) -> some View {
        let size: CGFloat
        let weight: Font.Weight
        let color: Color
        let topPadding: CGFloat

        switch level {
        case 1:
            size = baseFontSize + 2.5
            weight = .bold
            color = .white
            topPadding = 3
        case 2:
            size = baseFontSize + 1.5
            weight = .bold
            color = .white
            topPadding = 2.5
        case 3:
            size = baseFontSize + 0.5
            weight = .semibold
            color = Color.cyan.opacity(0.95)
            topPadding = 2
        default:
            size = baseFontSize
            weight = .semibold
            color = Color.white.opacity(0.96)
            topPadding = 1.5
        }

        return inlineMarkdownText(text, fontSize: size)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .lineSpacing(2)
            .padding(.top, topPadding)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func codeBlockView(language: String?, code: String) -> some View {
        let label = (language?.isEmpty == false ? language! : "code")
        let codeFontSize = max(baseFontSize - 0.5, 9.5)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.60))
                Spacer(minLength: 4)
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(code, forType: .string)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 8.5))
                        Text("复制")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(Color.white.opacity(0.68))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("复制代码")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.05))

            Divider().overlay(Color.white.opacity(0.10))

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: codeFontSize, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
        }
        .background(Color.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func blockquoteView(text: String) -> some View {
        inlineMarkdownText(text, fontSize: baseFontSize)
            .font(.system(size: baseFontSize))
            .foregroundStyle(Color.white.opacity(0.78))
            .lineSpacing(2.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Color.cyan.opacity(0.65))
                    .frame(width: 2.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func tableView(headers: [String], rows: [[String]]) -> some View {
        let cellFontSize = max(baseFontSize - 0.5, 9.5)

        return ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIndex, header in
                        inlineMarkdownText(header, fontSize: cellFontSize)
                            .font(.system(size: cellFontSize, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.96))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(alignment: .trailing) {
                                if colIndex < headers.count - 1 {
                                    Rectangle()
                                        .fill(Color.white.opacity(0.10))
                                        .frame(width: 0.5)
                                }
                            }
                    }
                }
                .background(Color.white.opacity(0.10))

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIndex, cell in
                            inlineMarkdownText(cell, fontSize: cellFontSize)
                                .font(.system(size: cellFontSize))
                                .foregroundStyle(Color.white.opacity(textOpacity))
                                .lineSpacing(1.5)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .overlay(alignment: .trailing) {
                                    if colIndex < row.count - 1 {
                                        Rectangle()
                                            .fill(Color.white.opacity(0.08))
                                            .frame(width: 0.5)
                                    }
                                }
                        }
                    }
                    .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color.white.opacity(0.03))
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color.white.opacity(0.10))
                            .frame(height: 0.5)
                    }
                }
            }
            .background(Color.black.opacity(0.24))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func inlineMarkdownText(_ raw: String, fontSize: CGFloat) -> Text {
        var attributed: AttributedString
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            attributed = parsed
        } else {
            attributed = AttributedString(raw)
        }

        let linkRanges = attributed.runs.compactMap { run -> Range<AttributedString.Index>? in
            run.link != nil ? run.range : nil
        }
        let codeRanges = attributed.runs.compactMap { run -> Range<AttributedString.Index>? in
            run.inlinePresentationIntent?.contains(.code) == true ? run.range : nil
        }

        for range in linkRanges {
            attributed[range].foregroundColor = Color.cyan
        }
        for range in codeRanges {
            attributed[range].font = .system(size: max(fontSize - 0.5, 9.5), design: .monospaced)
            attributed[range].foregroundColor = Color.cyan.opacity(0.95)
            attributed[range].backgroundColor = Color.white.opacity(0.08)
        }

        if onTapTimestamp != nil {
            let candidateRunRanges = attributed.runs.compactMap { run -> Range<AttributedString.Index>? in
                guard run.link == nil,
                      run.inlinePresentationIntent?.contains(.code) != true else {
                    return nil
                }
                return run.range
            }
            var timestampTargets: [(Range<AttributedString.Index>, String)] = []
            for runRange in candidateRunRanges {
                let runText = String(attributed[runRange].characters)
                let matches = SummaryMarkdownHelper.findTimestampMatches(in: runText)
                for match in matches {
                    let startOffset = runText.distance(from: runText.startIndex, to: match.range.lowerBound)
                    let endOffset = runText.distance(from: runText.startIndex, to: match.range.upperBound)
                    let attrStart = attributed.characters.index(runRange.lowerBound, offsetBy: startOffset)
                    let attrEnd = attributed.characters.index(runRange.lowerBound, offsetBy: endOffset)
                    timestampTargets.append((attrStart..<attrEnd, match.token))
                }
            }
            for (attrRange, token) in timestampTargets {
                var comps = URLComponents()
                comps.scheme = "mc-ts"
                comps.host = "jump"
                comps.queryItems = [URLQueryItem(name: "t", value: token)]
                if let url = comps.url {
                    attributed[attrRange].link = url
                    attributed[attrRange].font = .system(size: max(fontSize - 0.5, 9.5), weight: .semibold, design: .monospaced)
                    attributed[attrRange].foregroundColor = Color.mint
                    attributed[attrRange].backgroundColor = Color.mint.opacity(0.14)
                }
            }
        }

        return Text(attributed)
    }
}
