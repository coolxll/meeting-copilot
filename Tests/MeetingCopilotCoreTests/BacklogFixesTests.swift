import CoreGraphics
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("Backlog Fixes (Lossless Speaker Rename, Frame Policy, Batch Relabel)")
struct BacklogFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeSegment(
        id: String,
        seq: Int,
        speaker: SpeakerTrack = .remote,
        start: Double,
        end: Double,
        text: String,
        speakerLabel: String?
    ) -> TranscriptSegment {
        TranscriptSegment(
            chunkId: id,
            sequence: seq,
            speaker: speaker,
            startOffsetSec: start,
            endOffsetSec: end,
            audioFile: "chunks/\(id).m4a",
            status: .done,
            text: text,
            provider: "tingwu",
            attempts: 1,
            echoSuppressed: false,
            errorMessage: nil,
            updatedAt: Date(timeIntervalSince1970: 1_765_800_000 + start),
            speakerLabel: speakerLabel
        )
    }

    // MARK: - P0 #1: Lossless Speaker Rename & No Cascade Collapse

    @Test("Merging two raw speakers to the same display name never cascades and can be cleanly split back apart")
    func losslessMergeAndSplitByRawSpeakerLabel() async throws {
        let baseDir = try makeTempDir("mc-backlog-lossless-split")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0.0)
        let meta = try await store.createSession(
            title: "产研双周会",
            scenario: .offline,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu",
            startedAt: Date(timeIntervalSince1970: 1_765_800_000)
        )

        let segs = [
            makeSegment(id: "s1", seq: 1, start: 0, end: 5, text: "先同步移动端进度。", speakerLabel: "发言人1"),
            makeSegment(id: "s2", seq: 2, start: 6, end: 12, text: "后台网关本周发版。", speakerLabel: "发言人2"),
            makeSegment(id: "s3", seq: 3, start: 13, end: 18, text: "前端埋点已补齐。", speakerLabel: "发言人1"),
            makeSegment(id: "s4", seq: 4, start: 19, end: 25, text: "压测指标达标。", speakerLabel: "发言人2")
        ]
        for seg in segs {
            try await store.appendSegment(seg, sessionId: meta.sessionId)
        }

        // Rename both raw speakers to "阿皮" (simulating accidental merge)
        _ = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "发言人1",
            toName: "阿皮",
            scope: .allMatchingRawSpeaker,
            rawSpeakerLabel: "发言人1"
        )
        let merged = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "发言人2",
            toName: "阿皮",
            scope: .allMatchingRawSpeaker,
            rawSpeakerLabel: "发言人2"
        )
        #expect(merged.metadata.speakerAliases == ["发言人1": "阿皮", "发言人2": "阿皮"])
        #expect(merged.metadata.speakerAliases["阿皮"] == nil)
        #expect(merged.updatedSegments.map(\.effectiveSpeakerDisplayName) == ["阿皮", "阿皮", "阿皮", "阿皮"])
        #expect(merged.updatedSegments.map(\.rawSpeakerLabel) == ["发言人1", "发言人2", "发言人1", "发言人2"])

        // Now split 发言人2 -> 王鑫 using anchor segment s2; 发言人1 MUST stay 阿皮!
        let split = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "阿皮",
            toName: "王鑫",
            scope: .allMatchingRawSpeaker,
            anchorChunkId: "s2",
            rawSpeakerLabel: "发言人2"
        )
        #expect(split.metadata.speakerAliases == ["发言人1": "阿皮", "发言人2": "王鑫"])
        #expect(split.metadata.speakerAliases["阿皮"] == nil)
        #expect(split.updatedSegments.map(\.effectiveSpeakerDisplayName) == ["阿皮", "王鑫", "阿皮", "王鑫"])
        #expect(split.updatedSegments.map(\.rawSpeakerLabel) == ["发言人1", "发言人2", "发言人1", "发言人2"])

        // Restore 发言人1 back to raw label
        let restored = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "阿皮",
            toName: "发言人1",
            scope: .allMatchingRawSpeaker,
            rawSpeakerLabel: "发言人1"
        )
        #expect(restored.metadata.speakerAliases == ["发言人2": "王鑫"])
        #expect(restored.updatedSegments.map(\.effectiveSpeakerDisplayName) == ["发言人1", "王鑫", "发言人1", "王鑫"])
    }

    @Test("Three-scope speaker rename supports singleSegment and fromSegmentForward without corrupting earlier turns")
    func threeScopeSpeakerRename() async throws {
        let baseDir = try makeTempDir("mc-backlog-3scope")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0.0)
        let meta = try await store.createSession(
            title: "轮流汇报周会",
            scenario: .offline,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu",
            startedAt: Date(timeIntervalSince1970: 1_765_810_000)
        )

        let segs = [
            makeSegment(id: "s1", seq: 1, start: 0, end: 5, text: "阿皮汇报第一部分。", speakerLabel: "发言人2"),
            makeSegment(id: "s2", seq: 2, start: 6, end: 11, text: "主持人插一句确认时间。", speakerLabel: "发言人2"),
            makeSegment(id: "s3", seq: 3, start: 12, end: 18, text: "阿皮继续补充。", speakerLabel: "发言人2"),
            makeSegment(id: "s4", seq: 4, start: 19, end: 25, text: "下面到王鑫汇报。", speakerLabel: "发言人2"),
            makeSegment(id: "s5", seq: 5, start: 26, end: 30, text: "好的收到。", speakerLabel: "发言人1"),
            makeSegment(id: "s6", seq: 6, start: 31, end: 38, text: "王鑫继续讲风险。", speakerLabel: "发言人2")
        ]
        for seg in segs {
            try await store.appendSegment(seg, sessionId: meta.sessionId)
        }

        // 1. Name all 发言人2 -> 阿皮 first
        _ = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "发言人2",
            toName: "阿皮",
            scope: .allMatchingRawSpeaker,
            rawSpeakerLabel: "发言人2"
        )

        // 2. Fix single-segment drift on s2 -> 主持人 (does NOT touch speakerAliases or siblings)
        let singleRes = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "阿皮",
            toName: "主持人",
            scope: .singleSegment,
            anchorChunkId: "s2",
            rawSpeakerLabel: "发言人2"
        )
        #expect(singleRes.metadata.speakerAliases == ["发言人2": "阿皮"])
        #expect(singleRes.updatedSegments.map(\.effectiveSpeakerDisplayName) == ["阿皮", "主持人", "阿皮", "阿皮", "发言人1", "阿皮"])

        // 3. From s4 forward, 发言人2 switched to 王鑫 -> preserves s1(阿皮), s2(主持人), s3(阿皮), updates s4 & s6, keeps s5(发言人1).
        //    Stores boundary-anchored rule instead of clobbering pre-anchor `speakerAliases["发言人2"] == "阿皮"`.
        let forwardRes = try await store.renameSpeaker(
            sessionId: meta.sessionId,
            fromLabel: "阿皮",
            toName: "王鑫",
            scope: .fromSegmentForward,
            anchorChunkId: "s4",
            rawSpeakerLabel: "发言人2"
        )
        #expect(forwardRes.metadata.speakerAliases == ["发言人2": "阿皮"])
        #expect(forwardRes.metadata.speakerForwardAliasRules.count == 1)
        #expect(forwardRes.metadata.speakerForwardAliasRules.first?.anchorChunkId == "s4")
        #expect(forwardRes.metadata.speakerForwardAliasRules.first?.targetName == "王鑫")
        #expect(forwardRes.updatedSegments.map(\.effectiveSpeakerDisplayName) == ["阿皮", "主持人", "阿皮", "王鑫", "发言人1", "王鑫"])

        // 4. Subsequent live segment AFTER anchor s4 (start=40) automatically inherits "王鑫" while keeping rawSpeakerLabel == "发言人2"
        let lateSeg = makeSegment(id: "s7", seq: 7, start: 40, end: 46, text: "王鑫补充下周计划。", speakerLabel: "发言人2")
        let persistedLate = try await store.appendSegment(lateSeg, sessionId: meta.sessionId)
        #expect(persistedLate.effectiveSpeakerDisplayName == "王鑫")
        #expect(persistedLate.rawSpeakerLabel == "发言人2")

        // 4b. Late-finishing / retried segment BEFORE anchor s4 (start=15 < 19) MUST retain pre-anchor alias "阿皮" (F3 regression)!
        let latePreAnchorSeg = makeSegment(id: "s3b", seq: 3, start: 15, end: 18.5, text: "阿皮迟到补传的一句话。", speakerLabel: "发言人2")
        let persistedPreAnchor = try await store.appendSegment(latePreAnchorSeg, sessionId: meta.sessionId)
        #expect(persistedPreAnchor.effectiveSpeakerDisplayName == "阿皮")
        #expect(persistedPreAnchor.rawSpeakerLabel == "发言人2")

        // 5. Background updateSegment on earlier manually-overridden segment s2 preserves "主持人" override
        var s2BackgroundUpdate = segs[1]
        s2BackgroundUpdate.text = "主持人插一句确认时间（重识别）。"
        let persistedS2 = try await store.updateSegment(s2BackgroundUpdate, sessionId: meta.sessionId)
        #expect(persistedS2.effectiveSpeakerDisplayName == "主持人")
        #expect(persistedS2.rawSpeakerLabel == "发言人2")
    }

    @Test("Legacy TranscriptSegment JSON without rawSpeakerLabel decodes cleanly and preserves backward compatibility")
    func legacySegmentDecodingPreservesRawSpeakerLabel() throws {
        let legacyJSON = Data(#"""
        {
          "chunkId": "legacy-1",
          "sequence": 1,
          "speaker": "remote",
          "startOffsetSec": 1.0,
          "endOffsetSec": 5.0,
          "audioFile": "chunks/legacy-1.m4a",
          "status": "done",
          "text": "旧版转写内容",
          "attempts": 1,
          "echoSuppressed": false,
          "updatedAt": "2026-12-15T06:00:00Z",
          "speakerLabel": "对方·发言人3"
        }
        """#.utf8)

        let decoded = try MeetingCoding.makeDecoder().decode(TranscriptSegment.self, from: legacyJSON)
        #expect(decoded.speakerLabel == "对方·发言人3")
        #expect(decoded.rawSpeakerLabel == "对方·发言人3")
        #expect(decoded.effectiveRawSpeakerLabel == "对方·发言人3")
        #expect(decoded.hasCustomSpeakerOverride == false)
    }

    // MARK: - P0 #2: WorkbenchFramePolicy Auto-Recentering & Screen Changes

    @Test("WorkbenchFramePolicy preserves valid same-screen drag position and auto-recenters on display or off-screen shifts")
    func workbenchFramePolicyRecentering() {
        let macbookScreen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let ultrawideScreen = CGRect(x: 0, y: 0, width: 3440, height: 1415)
        let defaultSize = CGSize(width: 900, height: 580)
        let minSize = CGSize(width: 640, height: 420)

        // 1. Fresh launch with no saved frame -> top-center
        let fresh = WorkbenchFramePolicy.resolveRestoredFrame(
            savedFrame: nil,
            savedScreenVisibleFrame: nil,
            targetVisibleFrame: macbookScreen,
            defaultSize: defaultSize,
            minSize: minSize
        )
        #expect(abs(fresh.midX - macbookScreen.midX) < 0.5)
        #expect(abs(fresh.maxY - (macbookScreen.maxY - 8.0)) < 0.5)
        #expect(fresh.size == defaultSize)

        // 2. Same screen, user dragged slightly left -> preserved
        let draggedSameScreen = CGRect(x: 120, y: 200, width: 880, height: 560)
        let restoredSame = WorkbenchFramePolicy.resolveRestoredFrame(
            savedFrame: draggedSameScreen,
            savedScreenVisibleFrame: macbookScreen,
            targetVisibleFrame: macbookScreen,
            defaultSize: defaultSize,
            minSize: minSize
        )
        #expect(restoredSame == draggedSameScreen)

        // 3. Switched from ultrawide (centered at x=1270) to MacBook (width 1440) -> auto top-centered instead of right-edge clamped!
        let savedOnUltrawide = CGRect(x: 1270, y: 800, width: 920, height: 600)
        let restoredOnMacBook = WorkbenchFramePolicy.resolveRestoredFrame(
            savedFrame: savedOnUltrawide,
            savedScreenVisibleFrame: ultrawideScreen,
            targetVisibleFrame: macbookScreen,
            defaultSize: defaultSize,
            minSize: minSize
        )
        #expect(abs(restoredOnMacBook.midX - macbookScreen.midX) < 0.5)
        #expect(restoredOnMacBook.size == CGSize(width: 920, height: 600))

        // 4. Legacy frame from disconnected display (no savedScreenVisibleFrame, far off-screen) -> auto top-centered
        let legacyOffScreen = CGRect(x: 2200, y: 400, width: 900, height: 580)
        let restoredFromLegacy = WorkbenchFramePolicy.resolveRestoredFrame(
            savedFrame: legacyOffScreen,
            savedScreenVisibleFrame: nil,
            targetVisibleFrame: macbookScreen,
            defaultSize: defaultSize,
            minSize: minSize
        )
        #expect(abs(restoredFromLegacy.midX - macbookScreen.midX) < 0.5)

        // 5. Live display switch from MacBook (x=270) to Ultrawide (width 3440) -> skewed left, auto top-centers!
        let currentOnMacBook = CGRect(x: 270, y: 280, width: 900, height: 580)
        let afterSwitchToUltrawide = WorkbenchFramePolicy.resolveScreenChangeFrame(
            currentFrame: currentOnMacBook,
            previousScreenVisibleFrame: macbookScreen,
            targetVisibleFrame: ultrawideScreen,
            minSize: minSize
        )
        #expect(abs(afterSwitchToUltrawide.midX - ultrawideScreen.midX) < 0.5)
        #expect(abs(afterSwitchToUltrawide.maxY - (ultrawideScreen.maxY - 8.0)) < 0.5)
    }

    // MARK: - P1 #4: Batch Semantic Diarization Relabeling

    @Test("SessionStore.relabelSpeakers supports dry-run preview, batch sequence/raw/chunk relabeling, and lossless rollback")
    func batchRelabelSpeakersDryRunApplyAndReset() async throws {
        let baseDir = try makeTempDir("mc-backlog-relabel")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0.0)
        let meta = try await store.createSession(
            title: "产研双周会（语义归位）",
            scenario: .offline,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu",
            startedAt: Date(timeIntervalSince1970: 1_765_820_000)
        )

        let segs = [
            makeSegment(id: "c1", seq: 1, start: 0, end: 10, text: "大家好，今天按文档顺序汇报。", speakerLabel: "发言人1"),
            makeSegment(id: "c2", seq: 2, start: 11, end: 25, text: "先由我同步订单域改动。", speakerLabel: "发言人2"),
            makeSegment(id: "c3", seq: 3, start: 26, end: 40, text: "订单域灰度已完成。", speakerLabel: "发言人2"),
            makeSegment(id: "c4", seq: 4, start: 41, end: 55, text: "下面到我汇报风控引擎。", speakerLabel: "发言人2"),
            makeSegment(id: "c5", seq: 5, start: 56, end: 65, text: "插一句，风控压测报告发群里了。", speakerLabel: "发言人2"),
            makeSegment(id: "c6", seq: 6, start: 66, end: 80, text: "好，我继续总结风控里程碑。", speakerLabel: "发言人2")
        ]
        for seg in segs {
            try await store.appendSegment(seg, sessionId: meta.sessionId)
        }

        let plan: [SpeakerRelabelOperation] = [
            SpeakerRelabelOperation(rawSpeaker: "发言人1", toName: "主持人"),
            SpeakerRelabelOperation(rawSpeaker: "发言人2", fromSequence: 2, toSequence: 3, toName: "阿皮"),
            SpeakerRelabelOperation(rawSpeaker: "发言人2", fromSequence: 4, toSequence: 6, toName: "王鑫"),
            SpeakerRelabelOperation(chunkIds: ["c5"], toName: "李四")
        ]

        // 1. Dry-run previews changes without mutating disk
        let preview = try await store.relabelSpeakers(sessionId: meta.sessionId, operations: plan, dryRun: true)
        #expect(preview.dryRun == true)
        #expect(preview.changedSegmentCount == 6)
        #expect(preview.totalSegmentCount == 6)
        #expect(preview.speakerAliases == ["发言人1": "主持人"]) // only session-wide raw rule updates alias
        let afterDryRun = try await store.loadSession(sessionId: meta.sessionId)
        #expect(afterDryRun.segments.map(\.effectiveSpeakerDisplayName) == ["发言人1", "发言人2", "发言人2", "发言人2", "发言人2", "发言人2"])

        // 2. Apply writes atomically to transcript.jsonl, meta.json, and transcript.md
        let applied = try await store.relabelSpeakers(sessionId: meta.sessionId, operations: plan, dryRun: false)
        #expect(applied.dryRun == false)
        #expect(applied.changedSegmentCount == 6)
        #expect(applied.speakerDistribution.map(\.displayName) == ["主持人", "阿皮", "王鑫", "李四"])

        let reloaded = try await SessionStore(baseDirectory: baseDir).loadSession(sessionId: meta.sessionId)
        #expect(reloaded.segments.map(\.effectiveSpeakerDisplayName) == ["主持人", "阿皮", "阿皮", "王鑫", "李四", "王鑫"])
        #expect(reloaded.segments.map(\.rawSpeakerLabel) == ["发言人1", "发言人2", "发言人2", "发言人2", "发言人2", "发言人2"])

        let md = try String(contentsOf: reloaded.directoryURL.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(md.contains("主持人"))
        #expect(md.contains("阿皮"))
        #expect(md.contains("王鑫"))
        #expect(md.contains("李四"))
        #expect(!md.contains("发言人2"))

        // 3. Lossless rollback for 发言人2 restores all its segments cleanly while keeping 发言人1 as 主持人
        let rolledBack = try await store.relabelSpeakers(
            sessionId: meta.sessionId,
            operations: [SpeakerRelabelOperation(rawSpeaker: "发言人2", resetToRaw: true)],
            dryRun: false
        )
        #expect(rolledBack.changedSegmentCount == 5)
        let afterRollback = try await SessionStore(baseDirectory: baseDir).loadSession(sessionId: meta.sessionId)
        #expect(afterRollback.segments.map(\.effectiveSpeakerDisplayName) == ["主持人", "发言人2", "发言人2", "发言人2", "发言人2", "发言人2"])
    }

    @Test("applyPolishedSegments reloads fresh on-disk speakers and never overwrites external CLI relabels (F2 regression)")
    func polishNeverOverwritesExternalRelabel() async throws {
        let baseDir = try makeTempDir("mc-backlog-polish-f2")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // App-side store with warm in-memory cache
        let appStore = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0.0)
        let meta = try await appStore.createSession(
            title: "会后润色并发回归",
            scenario: .offline,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu",
            startedAt: Date(timeIntervalSince1970: 1_765_830_000)
        )
        try await appStore.appendSegment(
            makeSegment(id: "p1", seq: 1, start: 0, end: 5, text: "那个订单接口咱们下周发。", speakerLabel: "发言人2"),
            sessionId: meta.sessionId
        )
        _ = try await appStore.endSession(sessionId: meta.sessionId)

        // Separate CLI-side store relabels on disk while appStore still holds warm cache
        let cliStore = SessionStore(baseDirectory: baseDir, markdownDebounceSeconds: 0.0)
        _ = try await cliStore.relabelSpeakers(
            sessionId: meta.sessionId,
            operations: [SpeakerRelabelOperation(rawSpeaker: "发言人2", toName: "阿皮")],
            dryRun: false
        )

        // App-side post-meeting polish runs -> MUST preserve "阿皮" instead of reverting to stale cached "发言人2"
        let polished = try await appStore.applyPolishedSegments(
            ["p1": "订单接口我们下周发布。"],
            sessionId: meta.sessionId
        )
        #expect(polished.first?.effectiveSpeakerDisplayName == "阿皮")
        #expect(polished.first?.rawSpeakerLabel == "发言人2")
        #expect(polished.first?.effectiveText == "订单接口我们下周发布。")

        let reloaded = try await SessionStore(baseDirectory: baseDir).loadSession(sessionId: meta.sessionId)
        #expect(reloaded.segments.first?.effectiveSpeakerDisplayName == "阿皮")
    }

    @Test("AppDataDirectoryLock detects live process ownership and releases cleanly (F1 lock guard)")
    func appDataDirectoryLockOwnership() throws {
        let baseDir = try makeTempDir("mc-backlog-applock")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        #expect(AppDataDirectoryLock.isHeldByAnotherProcess(baseDirectory: baseDir) == false)

        let lock = AppDataDirectoryLock(baseDirectory: baseDir)
        #expect(lock.acquire() == true)
        // A separate open file descriptor in the same process checks flock conflict on macOS BSD flock
        #expect(AppDataDirectoryLock.isHeldByAnotherProcess(baseDirectory: baseDir) == true)

        lock.release()
        #expect(AppDataDirectoryLock.isHeldByAnotherProcess(baseDirectory: baseDir) == false)
    }
}
