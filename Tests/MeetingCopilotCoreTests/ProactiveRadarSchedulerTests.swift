import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("ProactiveRadarParser")
struct ProactiveRadarSchedulerTests {
    @Test("NO_INSIGHT quiet gate stays strictly silent while valid JSON and bullets parse into insights")
    func strictQuietGateAndStructuredParsing() {
        let silentVariants = [
            "NO_INSIGHT",
            "  NO_INSIGHT  \n",
            "`NO_INSIGHT`",
            "no_insight.",
            "NO_INSIGHT：暂无高价值洞察",
            ""
        ]
        for raw in silentVariants {
            let parsed = ProactiveRadarParser.parseSignal(from: raw, targetTimestampSec: 42)
            #expect(parsed == .noOp)
        }

        let jsonFenced = """
        ```json
        {"title":"分库键存在热点倾斜风险","category":"risk","bullets":["按 tenant_id 分库会导致大客户单分片打满","建议追问是否支持二级路由或独立库"]}
        ```
        """
        let signal = ProactiveRadarParser.parseSignal(from: jsonFenced, targetTimestampSec: 125)
        #expect(signal == .insight(
            title: "分库键存在热点倾斜风险",
            bullets: [
                "按 tenant_id 分库会导致大客户单分片打满",
                "建议追问是否支持二级路由或独立库"
            ],
            targetTimestampSec: 125,
            category: "risk"
        ))

        let markdownFallback = """
        **一致性边界追问**
        - 异步双写失败时如何补偿？
        - 是否有对账延迟 SLA 监控？
        """
        let fallbackSignal = ProactiveRadarParser.parseSignal(from: markdownFallback, targetTimestampSec: 210)
        if case .insight(let title, let bullets, let ts, _) = fallbackSignal {
            #expect(title == "一致性边界追问")
            #expect(bullets.count == 2)
            #expect(ts == 210)
        } else {
            Issue.record("Expected insight from bulleted markdown fallback")
        }
    }
}
