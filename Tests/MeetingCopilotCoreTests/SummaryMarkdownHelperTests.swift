import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("SummaryMarkdownHelper & GFM Tasks")
struct SummaryMarkdownHelperTests {
    @Test("MarkdownBlockParser parses GFM task list items with exact 0-based sourceLineIndex")
    func parsesTaskListItemsWithLineIndices() {
        let md = """
        ## Action Items

        - [ ] 完成压测报告 [14:35]
        - [x] 对齐灰度发布窗口
          * [X] 通知值班同学
        - 普通列表项
        """

        let blocks = MarkdownBlockParser.parse(md)
        #expect(blocks == [
            .heading(level: 2, text: "Action Items"),
            .unorderedList(items: [
                MarkdownListItem(indentLevel: 0, marker: "-", text: "完成压测报告 [14:35]", taskChecked: false, sourceLineIndex: 2),
                MarkdownListItem(indentLevel: 0, marker: "-", text: "对齐灰度发布窗口", taskChecked: true, sourceLineIndex: 3),
                MarkdownListItem(indentLevel: 1, marker: "*", text: "通知值班同学", taskChecked: true, sourceLineIndex: 4),
                MarkdownListItem(indentLevel: 0, marker: "-", text: "普通列表项", taskChecked: nil, sourceLineIndex: nil)
            ])
        ])
    }

    @Test("toggleTaskItem toggles unchecked, lowercase x, and uppercase X while preserving CRLF")
    func toggleTaskItemBehavior() {
        let md = "# 纪要\r\n- [ ] 第一项\r\n  * [X] 第二项\r\n- 普通项"

        let toggled1 = SummaryMarkdownHelper.toggleTaskItem(in: md, atLineIndex: 1)
        #expect(toggled1 == "# 纪要\r\n- [x] 第一项\r\n  * [X] 第二项\r\n- 普通项")

        let toggled2 = SummaryMarkdownHelper.toggleTaskItem(in: toggled1 ?? "", atLineIndex: 2)
        #expect(toggled2 == "# 纪要\r\n- [x] 第一项\r\n  * [ ] 第二项\r\n- 普通项")

        // Non-task line and out-of-bounds return nil
        #expect(SummaryMarkdownHelper.toggleTaskItem(in: md, atLineIndex: 0) == nil)
        #expect(SummaryMarkdownHelper.toggleTaskItem(in: md, atLineIndex: 3) == nil)
        #expect(SummaryMarkdownHelper.toggleTaskItem(in: md, atLineIndex: -1) == nil)
        #expect(SummaryMarkdownHelper.toggleTaskItem(in: md, atLineIndex: 99) == nil)
    }

    @Test("findTimestampMatches locates valid bracketed timestamps and skips invalid ones")
    func findTimestampMatches() {
        let line = "架构结论 [14:35]，补充压测 [03:45] 与长会记录 [01:05:30]，忽略 [99:99] 和 [abc]"
        let matches = SummaryMarkdownHelper.findTimestampMatches(in: line)
        #expect(matches.map(\.token) == ["14:35", "03:45", "01:05:30"])
    }

    @Test("resolveTimestampSeconds handles wall-clock [HH:mm], relative [MM:SS], and [HH:mm:ss]")
    func resolveTimestampSeconds() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let startedAt = calendar.date(from: DateComponents(year: 2026, month: 6, day: 1, hour: 14, minute: 30, second: 0))!

        // Wall-clock [14:35] -> 300s after 14:30 start
        let wallSec = SummaryMarkdownHelper.resolveTimestampSeconds(
            "[14:35]",
            sessionStartedAt: startedAt,
            sessionDurationSec: 1800,
            calendar: calendar
        )
        #expect(wallSec == 300)

        // Relative [03:45] outside 14:30..15:00 wall-clock window -> 225s
        let relSec = SummaryMarkdownHelper.resolveTimestampSeconds(
            "[03:45]",
            sessionStartedAt: startedAt,
            sessionDurationSec: 1800,
            calendar: calendar
        )
        #expect(relSec == 225)

        // No sessionStartedAt -> pure relative MM:SS
        let noStartSec = SummaryMarkdownHelper.resolveTimestampSeconds(
            "12:10",
            sessionStartedAt: nil,
            sessionDurationSec: 1800,
            calendar: calendar
        )
        #expect(noStartSec == 730)

        // Relative 3-part [01:05:30] -> 3930s
        let threePartSec = SummaryMarkdownHelper.resolveTimestampSeconds(
            "[01:05:30]",
            sessionStartedAt: startedAt,
            sessionDurationSec: 5400,
            calendar: calendar
        )
        #expect(threePartSec == 3930)
    }
}
