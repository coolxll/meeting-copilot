import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("MarkdownBlockParser")
struct MarkdownBlockParserTests {
    @Test("Empty and whitespace-only input produces no blocks")
    func emptyAndWhitespace() {
        #expect(MarkdownBlockParser.parse("") == [])
        #expect(MarkdownBlockParser.parse("   \n\t\r\n  ") == [])
    }

    @Test("Parses ATX headings levels 1 through 6 and strips optional trailing hashes")
    func headingsAndTrailingHashes() {
        let md = """
        # Title One
        ## Title Two ##
        ### **重点结论** ###
        #### Level 4
        ##### Level 5 #
        ###### Level 6
        ### C#
        #not-a-heading
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .heading(level: 1, text: "Title One"),
            .heading(level: 2, text: "Title Two"),
            .heading(level: 3, text: "**重点结论**"),
            .heading(level: 4, text: "Level 4"),
            .heading(level: 5, text: "Level 5"),
            .heading(level: 6, text: "Level 6"),
            .heading(level: 3, text: "C#"),
            .paragraph(text: "#not-a-heading")
        ])
    }

    @Test("Merges consecutive paragraph lines and normalizes CRLF/CR newlines")
    func paragraphsAndNewlineNormalization() {
        let md = "第一行说明\r\n第二行补充\r\n\r\nThird line\rFourth line"
        let blocks = MarkdownBlockParser.parse(md)

        #expect(blocks == [
            .paragraph(text: "第一行说明\n第二行补充"),
            .paragraph(text: "Third line\nFourth line")
        ])
    }

    @Test("Parses unordered lists with markers -, *, + and nested indentation")
    func unorderedLists() {
        let md = """
        - 顶层条目 A
          * 二级缩进 B
            + 三级缩进 C
        * 顶层条目 D
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .unorderedList(items: [
                MarkdownListItem(indentLevel: 0, marker: "-", text: "顶层条目 A"),
                MarkdownListItem(indentLevel: 1, marker: "*", text: "二级缩进 B"),
                MarkdownListItem(indentLevel: 2, marker: "+", text: "三级缩进 C"),
                MarkdownListItem(indentLevel: 0, marker: "*", text: "顶层条目 D")
            ])
        ])
    }

    @Test("Parses ordered lists with dot and parenthesis markers plus indentation")
    func orderedLists() {
        let md = """
        1. 第一步确认接口幂等
        2) 第二步补充压测数据
          1. 子步骤记录 P99 延迟
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .orderedList(items: [
                MarkdownListItem(indentLevel: 0, marker: "1.", text: "第一步确认接口幂等"),
                MarkdownListItem(indentLevel: 0, marker: "2)", text: "第二步补充压测数据"),
                MarkdownListItem(indentLevel: 1, marker: "1.", text: "子步骤记录 P99 延迟")
            ])
        ])
    }

    @Test("Parses closed fenced code blocks (backticks and tildes) and ignores inline triple backticks")
    func closedFencedCodeBlocks() {
        let md = """
        Here is inline ```code``` in a paragraph.

        ```swift
        struct Demo {
            let value = 42
        }
        ```

        ~~~
        plain block
        ~~~
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .paragraph(text: "Here is inline ```code``` in a paragraph."),
            .codeBlock(language: "swift", code: "struct Demo {\n    let value = 42\n}"),
            .codeBlock(language: nil, code: "plain block")
        ])
    }

    @Test("Streaming-safe: unclosed fenced code block emits codeBlock with accumulated lines")
    func unclosedStreamingCodeBlock() {
        let md = """
        ### 接口返回示例
        ```json
        {"a": 1,
         "status": "streaming"
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .heading(level: 3, text: "接口返回示例"),
            .codeBlock(language: "json", code: "{\"a\": 1,\n \"status\": \"streaming\"")
        ])
    }

    @Test("Parses blockquotes and horizontal dividers without confusing spaced dividers for lists")
    func blockquotesAndDividers() {
        let md = """
        > 第一行引用
        > 第二行引用
        >

        ---

        * * *

        ___
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .blockquote(text: "第一行引用\n第二行引用\n"),
            .divider,
            .divider,
            .divider
        ])
    }

    @Test("Parses GFM tables with alignment markers, escaped pipes, and ragged column normalization")
    func gfmTables() {
        let md = """
        | 方案 | 延迟 | 备注 |
        | :--- | :---: | ---: |
        | 方案 A | `12ms` | 支持 A\\|B 切换 |
        | 方案 B | `25ms` |
        | 方案 C | `8ms` | 推荐 | 多余列会被裁剪 |
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .table(
                headers: ["方案", "延迟", "备注"],
                rows: [
                    ["方案 A", "`12ms`", "支持 A|B 切换"],
                    ["方案 B", "`25ms`", ""],
                    ["方案 C", "`8ms`", "推荐"]
                ]
            )
        ])
    }

    @Test("Malformed table without separator stays paragraph and pipe line followed by divider is not a table")
    func malformedTables() {
        let md = """
        foo | bar
        ---

        a | b
        not a separator
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .paragraph(text: "foo | bar"),
            .divider,
            .paragraph(text: "a | b\nnot a separator")
        ])
    }

    @Test("Parses realistic bilingual Meeting Copilot tactical advisor output")
    func realisticTacticalAdvisorOutput() {
        let md = """
        ### 核心回答要点
        建议先明确 **SLA 边界**，再给出分阶段灰度计划。

        - **短期止血**：在网关层开启 `rate_limit`，避免上游雪崩
          - 建议先按 20% 流量验证
        - **中期根治**：拆分异步写队列并补齐幂等键

        | 指标 | 当前值 | 目标值 |
        | --- | --- | --- |
        | P99 延迟 | 480ms | < 150ms |
        | 错误率 | 1.2% | < 0.1% |

        > 提示：如果对方追问回滚耗时，可强调可在 2 分钟内通过开关切回旧链路。

        ---

        ```sql
        SELECT service, count(*) FROM retries GROUP BY service;
        ```
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks.count == 7)
        #expect(blocks[0] == .heading(level: 3, text: "核心回答要点"))
        #expect(blocks[1] == .paragraph(text: "建议先明确 **SLA 边界**，再给出分阶段灰度计划。"))
        #expect(blocks[2] == .unorderedList(items: [
            MarkdownListItem(indentLevel: 0, marker: "-", text: "**短期止血**：在网关层开启 `rate_limit`，避免上游雪崩"),
            MarkdownListItem(indentLevel: 1, marker: "-", text: "建议先按 20% 流量验证"),
            MarkdownListItem(indentLevel: 0, marker: "-", text: "**中期根治**：拆分异步写队列并补齐幂等键")
        ]))
        #expect(blocks[3] == .table(
            headers: ["指标", "当前值", "目标值"],
            rows: [
                ["P99 延迟", "480ms", "< 150ms"],
                ["错误率", "1.2%", "< 0.1%"]
            ]
        ))
        #expect(blocks[4] == .blockquote(text: "提示：如果对方追问回滚耗时，可强调可在 2 分钟内通过开关切回旧链路。"))
        #expect(blocks[5] == .divider)
        #expect(blocks[6] == .codeBlock(language: "sql", code: "SELECT service, count(*) FROM retries GROUP BY service;"))
    }
}
