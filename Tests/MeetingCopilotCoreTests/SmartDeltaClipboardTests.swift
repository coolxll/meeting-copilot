import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("SmartDeltaClipboard")
struct SmartDeltaClipboardTests {
    private func makeSession() -> LoadedSession {
        let start = Date(timeIntervalSince1970: 1_765_464_600)
        let meta = SessionMetadata(
            sessionId: "20261211-225000_design",
            title: "Payment Gateway Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: start,
            preMeetingContext: "RFC-42: 支付回调幂等重构方案"
        )
        let segments = [
            TranscriptSegment(chunkId: "00001_remote", sequence: 1, speaker: .remote, startOffsetSec: 10, endOffsetSec: 20, audioFile: "chunks/1.m4a", status: .done, text: "第一段：目前回调直接写主库。"),
            TranscriptSegment(chunkId: "00002_me", sequence: 2, speaker: .me, startOffsetSec: 30, endOffsetSec: 40, audioFile: "chunks/2.m4a", status: .done, text: "第二段：高并发下会有锁竞争。"),
            TranscriptSegment(chunkId: "00003_remote", sequence: 3, speaker: .remote, startOffsetSec: 300, endOffsetSec: 315, audioFile: "chunks/3.m4a", status: .done, text: "第三段：改为 Redis 分布式锁加异步落库。")
        ]
        let bookmarks = [
            Bookmark(id: "bm_1", offsetSec: 35, note: "主库锁竞争"),
            Bookmark(id: "bm_2", offsetSec: 310, note: "Redis 锁丢锁风险")
        ]
        return LoadedSession(metadata: meta, segments: segments, bookmarks: bookmarks, directoryURL: URL(fileURLWithPath: "/tmp"))
    }

    @Test("Bootstrap packages role instruction, title, and pre-meeting context")
    func bootstrapPacket() {
        let clipboard = SmartDeltaClipboard()
        let session = makeSession()
        let result = clipboard.buildBootstrap(session: session)

        #expect(result.mode == .bootstrap)
        #expect(result.text.contains("Payment Gateway Review"))
        #expect(result.text.contains("RFC-42"))
        #expect(result.text.contains(ScenarioProfile.techReview.roleInstruction))
        #expect(result.newCursorSequence == 0)
    }

    @Test("Delta advances cursor monotonically and includes only new segments and bookmarks")
    func deltaAdvancesCursor() {
        var clipboard = SmartDeltaClipboard()
        var session = makeSession()
        // Initially only segments 1 and 2 and bookmark 1 exist
        let allSegments = session.segments
        let allBookmarks = session.bookmarks
        session.segments = Array(allSegments.prefix(2))
        session.bookmarks = Array(allBookmarks.prefix(1))

        #expect(clipboard.pendingDeltaCount(sessionId: session.metadata.sessionId, segments: session.segments) == 2)

        let pack1 = clipboard.buildDelta(session: session, preset: .findRisks)
        #expect(pack1.mode == .delta)
        #expect(pack1.includedSegmentCount == 2)
        #expect(pack1.includedBookmarkCount == 1)
        #expect(pack1.newCursorSequence == 2)
        #expect(pack1.text.contains("第一段"))
        #expect(pack1.text.contains("第二段"))
        #expect(pack1.text.contains("主库锁竞争"))
        #expect(pack1.text.contains(CopilotPreset.findRisks.instruction))
        #expect(clipboard.lastCopiedSequence(for: session.metadata.sessionId) == 2)

        // Calling again with no new segments yields 0 segments and 0 bookmarks
        let packEmpty = clipboard.buildDelta(session: session, preset: .copyDelta)
        #expect(packEmpty.includedSegmentCount == 0)
        #expect(packEmpty.includedBookmarkCount == 0)
        #expect(packEmpty.newCursorSequence == 2)

        // Segment 3 and bookmark 2 arrive
        session.segments = allSegments
        session.bookmarks = allBookmarks
        #expect(clipboard.pendingDeltaCount(sessionId: session.metadata.sessionId, segments: session.segments) == 1)

        let pack2 = clipboard.buildDelta(session: session, preset: .betterSolution)
        #expect(pack2.includedSegmentCount == 1)
        #expect(pack2.includedBookmarkCount == 1)
        #expect(pack2.newCursorSequence == 3)
        #expect(!pack2.text.contains("第一段"))
        #expect(!pack2.text.contains("主库锁竞争"))
        #expect(pack2.text.contains("第三段"))
        #expect(pack2.text.contains("Redis 锁丢锁风险"))
    }

    @Test("Out-of-order ASR completion does not skip earlier segment after a later segment was already copied")
    func outOfOrderCompletionDoesNotSkipEarlierSegment() {
        var clipboard = SmartDeltaClipboard()
        var session = makeSession()

        // Initially seq 1 is still transcribing while seq 2 finishes first
        var seg1Pending = session.segments[0]
        seg1Pending.status = .transcribing
        seg1Pending.text = ""
        let seg2Done = session.segments[1]
        session.segments = [seg1Pending, seg2Done]
        session.bookmarks = []

        #expect(clipboard.pendingDeltaCount(sessionId: session.metadata.sessionId, segments: session.segments) == 1)
        let pack1 = clipboard.buildDelta(session: session, preset: .copyDelta)
        #expect(pack1.includedSegmentCount == 1)
        #expect(pack1.text.contains("第二段"))
        #expect(!pack1.text.contains("第一段"))
        #expect(clipboard.lastCopiedSequence(for: session.metadata.sessionId) == 2)

        // Now seq 1 finishes transcribing AFTER seq 2 was already copied
        let seg1Done = makeSession().segments[0]
        session.segments = [seg1Done, seg2Done]

        #expect(clipboard.pendingDeltaCount(sessionId: session.metadata.sessionId, segments: session.segments) == 1)
        let pack2 = clipboard.buildDelta(session: session, preset: .findRisks)
        #expect(pack2.includedSegmentCount == 1)
        #expect(pack2.text.contains("第一段"))
        #expect(!pack2.text.contains("第二段"))

        // Next call should be empty
        #expect(clipboard.pendingDeltaCount(sessionId: session.metadata.sessionId, segments: session.segments) == 0)
    }

    @Test("Rolling 3-minute window ignores and preserves incremental cursor")
    func rollingWindowPreservesCursor() {
        var clipboard = SmartDeltaClipboard()
        let session = makeSession()
        clipboard.setLastCopiedSequence(2, for: session.metadata.sessionId)

        let rolling = clipboard.buildRollingWindow(session: session, minutes: 3.0)
        #expect(rolling.mode == .rollingWindow)
        // Latest offset is 315s -> 3 min window starts at 135s -> includes segment 3 (300-315s) only, not segments 1-2 (10-40s)
        #expect(rolling.includedSegmentCount == 1)
        #expect(rolling.text.contains("第三段"))
        #expect(!rolling.text.contains("第一段"))
        // Cursor remains untouched at 2
        #expect(clipboard.lastCopiedSequence(for: session.metadata.sessionId) == 2)
    }
}
