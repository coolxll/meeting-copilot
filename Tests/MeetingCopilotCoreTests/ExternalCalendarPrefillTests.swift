import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("External Calendar Prefill & Composite Provider")
struct ExternalCalendarPrefillTests {
    private struct StubCalendarProvider: CalendarPrefillProviding {
        let state: CalendarAccessState
        let meeting: UpcomingCalendarMeeting?

        func currentAuthorizationState() -> CalendarAccessState { state }
        func fetchActiveOrUpcomingMeeting(withinMinutes: Int, requestPermissionIfNeeded: Bool) async -> UpcomingCalendarMeeting? {
            meeting
        }
    }

    @Test("parseEventsJSON parses array, envelope, and single-object payloads and selects active meeting first")
    func parseEventsJSONFormatsAndSelection() throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let now = try #require(iso.date(from: "2026-12-14T16:10:00+08:00"))

        let arrayJSON = Data("""
        [
          {
            "title": "即将开始的架构评审",
            "start": "2026-12-14T16:25:00+08:00",
            "end": "2026-12-14T17:25:00+08:00",
            "attendees": ["张三", "李四"]
          },
          {
            "title": "分润制毛利率调整需求评审",
            "start": "2026-12-14T16:00:00+08:00",
            "end": "2026-12-14T17:00:00+08:00",
            "attendees": ["王五", "赵六", "王五"]
          },
          {
            "title": "",
            "start": "2026-12-14T16:05:00+08:00",
            "end": "2026-12-14T16:30:00+08:00"
          }
        ]
        """.utf8)

        let parsedArray = try ExternalCommandCalendarPrefillService.parseEventsJSON(
            arrayJSON,
            now: now,
            withinMinutes: 30
        )
        #expect(parsedArray.totalParsed == 2)
        #expect(parsedArray.meeting?.title == "分润制毛利率调整需求评审")
        #expect(parsedArray.meeting?.attendeeNames == ["王五", "赵六"])

        let envelopeJSON = Data("""
        {
          "events": [
            {
              "summary": "Envelope 会议",
              "start": "2026-12-14T16:20:00.000+08:00",
              "end": "2026-12-14T17:00:00.000+08:00",
              "attendees": ["Alice"]
            }
          ]
        }
        """.utf8)
        let parsedEnvelope = try ExternalCommandCalendarPrefillService.parseEventsJSON(
            envelopeJSON,
            now: now,
            withinMinutes: 30
        )
        #expect(parsedEnvelope.totalParsed == 1)
        #expect(parsedEnvelope.meeting?.title == "Envelope 会议")
        #expect(parsedEnvelope.meeting?.attendeeNames == ["Alice"])
    }

    @Test("ExternalCommandCalendarPrefillService executes command, handles errors, and enforces timeout")
    func externalCommandExecutionAndErrorHandling() async {
        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let startStr = iso.string(from: now.addingTimeInterval(-300))
        let endStr = iso.string(from: now.addingTimeInterval(1800))

        let successCmd = """
        printf '[{"title":"CLI 实测会议","start":"\(startStr)","end":"\(endStr)","attendees":["A","B","C"]}]'
        """
        let okService = ExternalCommandCalendarPrefillService(command: successCmd, timeoutSeconds: 3)
        let okResult = await okService.testCommand(withinMinutes: 30, now: now)
        #expect(okResult.errorMessage == nil)
        #expect(okResult.parsedEventCount == 1)
        #expect(okResult.meeting?.title == "CLI 实测会议")
        #expect(okResult.meeting?.attendeeNames == ["A", "B", "C"])

        let failService = ExternalCommandCalendarPrefillService(command: "echo 'boom' >&2; exit 2", timeoutSeconds: 3)
        let failResult = await failService.testCommand(withinMinutes: 30, now: now)
        #expect(failResult.meeting == nil)
        #expect(failResult.errorMessage?.contains("boom") == true)

        let timeoutService = ExternalCommandCalendarPrefillService(command: "sleep 3", timeoutSeconds: 1)
        let timeoutResult = await timeoutService.testCommand(withinMinutes: 30, now: now)
        #expect(timeoutResult.meeting == nil)
        #expect(timeoutResult.errorMessage?.contains("超时") == true)
    }

    @Test("CompositeCalendarPrefillService routes apple, external, and fallback modes")
    func compositeRouting() async {
        let now = Date()
        let appleMeeting = UpcomingCalendarMeeting(
            title: "Apple 日历会议",
            startDate: now.addingTimeInterval(-60),
            endDate: now.addingTimeInterval(1200),
            attendeeNames: ["A"]
        )
        let externalMeeting = UpcomingCalendarMeeting(
            title: "外部命令会议",
            startDate: now.addingTimeInterval(-60),
            endDate: now.addingTimeInterval(1200),
            attendeeNames: ["B", "C"]
        )

        let appleOnly = CompositeCalendarPrefillService(
            source: .appleCalendar,
            appleProvider: StubCalendarProvider(state: .authorized, meeting: appleMeeting),
            externalProvider: StubCalendarProvider(state: .authorized, meeting: externalMeeting)
        )
        #expect(await appleOnly.fetchActiveOrUpcomingMeeting()?.title == "Apple 日历会议")

        let externalOnly = CompositeCalendarPrefillService(
            source: .externalCommand,
            appleProvider: StubCalendarProvider(state: .authorized, meeting: appleMeeting),
            externalProvider: StubCalendarProvider(state: .authorized, meeting: externalMeeting)
        )
        #expect(await externalOnly.fetchActiveOrUpcomingMeeting()?.title == "外部命令会议")

        let fallback = CompositeCalendarPrefillService(
            source: .externalThenApple,
            appleProvider: StubCalendarProvider(state: .authorized, meeting: appleMeeting),
            externalProvider: StubCalendarProvider(state: .authorized, meeting: nil)
        )
        #expect(await fallback.fetchActiveOrUpcomingMeeting()?.title == "Apple 日历会议")
    }

    @Test("AppConfig backward-compatible decoding defaults new calendar fields safely")
    func appConfigCalendarDefaults() throws {
        let legacyJSON = Data(#"{"asrBaseURL": "http://127.0.0.1:8765"}"#.utf8)
        let decoded = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: legacyJSON)
        #expect(decoded.calendarPrefillSource == .appleCalendar)
        #expect(decoded.externalCalendarCommand == "")
        #expect(decoded.autoApplyCalendarTitleOnStart == true)
    }

    @Test("ScenarioAutoClassifier.classifyWithLLM injects calendarAttendeeCount as a weak reference")
    func llmPromptIncludesWeakCalendarAttendeeHint() async {
        final class CapturingCompleter: ScenarioClassificationCompleting, @unchecked Sendable {
            var lastUserPrompt: String = ""
            func completeText(
                messages: [OpenAIChatMessage],
                lane: String,
                modelOverride: String?,
                sessionId: String?,
                maxTokens: Int?,
                temperature: Double?
            ) async throws -> String {
                lastUserPrompt = messages.last?.content ?? ""
                return #"{"scenario":"product_review","confidence":0.85,"reason":"讨论需求评审"}"#
            }
        }

        let completer = CapturingCompleter()
        let seg = TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 0,
            endOffsetSec: 8,
            audioFile: "chunks/1.m4a",
            status: .done,
            text: "今天我们过一下需求范围、交互稿和一期上线排期。"
        )
        let result = await ScenarioAutoClassifier.classifyWithLLM(
            title: "需求评审",
            segments: [seg],
            recordingMode: .dual,
            sessionId: "sess-cal",
            calendarAttendeeCount: 6,
            completer: completer
        )
        #expect(result?.scenario == .productReview)
        #expect(completer.lastUserPrompt.contains("弱参考"))
        #expect(completer.lastUserPrompt.contains("6 人"))
    }
}
