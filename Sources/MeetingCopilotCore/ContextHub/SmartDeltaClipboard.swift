import Foundation

public struct ClipboardPackResult: Sendable, Equatable {
    public enum Mode: String, Sendable, Equatable {
        case bootstrap
        case delta
        case rollingWindow
    }

    public let text: String
    public let includedSegmentCount: Int
    public let includedBookmarkCount: Int
    public let newCursorSequence: Int
    public let mode: Mode

    public init(
        text: String,
        includedSegmentCount: Int,
        includedBookmarkCount: Int,
        newCursorSequence: Int,
        mode: Mode
    ) {
        self.text = text
        self.includedSegmentCount = includedSegmentCount
        self.includedBookmarkCount = includedBookmarkCount
        self.newCursorSequence = newCursorSequence
        self.mode = mode
    }
}

public struct SmartDeltaClipboard: Sendable {
    private var lastCopiedSequenceBySession: [String: Int] = [:]
    private var manualFloorSequenceBySession: [String: Int] = [:]
    private var copiedChunkIdsBySession: [String: Set<String>] = [:]
    private var copiedBookmarkIdsBySession: [String: Set<String>] = [:]

    public init() {}

    public func lastCopiedSequence(for sessionId: String) -> Int {
        lastCopiedSequenceBySession[sessionId] ?? 0
    }

    public mutating func setLastCopiedSequence(_ seq: Int, for sessionId: String) {
        let clamped = max(0, seq)
        lastCopiedSequenceBySession[sessionId] = clamped
        manualFloorSequenceBySession[sessionId] = clamped
    }

    public mutating func resetCursor(for sessionId: String) {
        lastCopiedSequenceBySession[sessionId] = 0
        manualFloorSequenceBySession.removeValue(forKey: sessionId)
        copiedChunkIdsBySession.removeValue(forKey: sessionId)
        copiedBookmarkIdsBySession.removeValue(forKey: sessionId)
    }

    public func pendingDeltaCount(sessionId: String, segments: [TranscriptSegment]) -> Int {
        let copiedChunks = copiedChunkIdsBySession[sessionId] ?? []
        let floorSeq = manualFloorSequenceBySession[sessionId] ?? 0
        return segments.filter { seg in
            seg.isVisibleInTranscript && !copiedChunks.contains(seg.chunkId) && seg.sequence > floorSeq
        }.count
    }

    /// Packages initial meeting context (Bootstrap) for opening a fresh AI chat thread.
    public func buildBootstrap(
        session: LoadedSession,
        extraContext: String? = nil
    ) -> ClipboardPackResult {
        let meta = session.metadata
        var lines: [String] = []
        lines.append("【会议开场背景 / Bootstrap】")
        lines.append("- 角色设定：\(meta.scenario.roleInstruction)")
        lines.append("- 会议主题：\(meta.title)")
        lines.append("- 场景模式：\(meta.scenario.displayName)")
        lines.append("- 开始时间：\(ISO8601DateFormatter().string(from: meta.startedAt))")

        let contextText = [meta.preMeetingContext, extraContext]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        if !contextText.isEmpty {
            lines.append("")
            lines.append("【会前挂载资料】")
            lines.append(contextText)
        }

        lines.append("")
        lines.append("【输出约束】")
        lines.append("1. 接下来我会分批增量发给你实时双轨逐字稿（标注「对方」与「我」）以及 🔖 人工微书签。")
        lines.append("2. 回复务必短小精悍、高信噪比，优先直击更优解、隐藏风险与可当场插话的追问，禁止冗长寒暄。")
        lines.append("3. 若本轮仅同步上下文未提问题，请简短回复「收到」即可。")

        return ClipboardPackResult(
            text: lines.joined(separator: "\n"),
            includedSegmentCount: 0,
            includedBookmarkCount: 0,
            newCursorSequence: lastCopiedSequence(for: meta.sessionId),
            mode: .bootstrap
        )
    }

    /// Extracts all visible segments and bookmarks not yet copied (safe against out-of-order ASR completion).
    public mutating func buildDelta(
        session: LoadedSession,
        preset: CopilotPreset
    ) -> ClipboardPackResult {
        let sessionId = session.metadata.sessionId
        let prevCursor = lastCopiedSequence(for: sessionId)
        let floorSeq = manualFloorSequenceBySession[sessionId] ?? 0
        var copiedChunks = copiedChunkIdsBySession[sessionId] ?? []
        var copiedBookmarks = copiedBookmarkIdsBySession[sessionId] ?? []

        let visibleAll = session.segments.filter(\.isVisibleInTranscript)
        let deltaSegments = visibleAll.filter { seg in
            !copiedChunks.contains(seg.chunkId) && seg.sequence > floorSeq
        }

        let deltaBookmarks = session.bookmarks.filter { bm in
            !copiedBookmarks.contains(bm.id)
        }

        for seg in deltaSegments {
            copiedChunks.insert(seg.chunkId)
        }
        for bm in deltaBookmarks {
            copiedBookmarks.insert(bm.id)
        }
        copiedChunkIdsBySession[sessionId] = copiedChunks
        copiedBookmarkIdsBySession[sessionId] = copiedBookmarks

        let newCursor = max(prevCursor, deltaSegments.map(\.sequence).max() ?? prevCursor)
        lastCopiedSequenceBySession[sessionId] = newCursor

        let text = formatPacket(
            header: "【会议增量上下文 · \(preset.title)】(\(session.metadata.title))",
            startedAt: session.metadata.startedAt,
            segments: deltaSegments,
            bookmarks: deltaBookmarks,
            instruction: preset.instruction,
            emptyHint: "（距上次同步尚无新增逐字稿）"
        )

        return ClipboardPackResult(
            text: text,
            includedSegmentCount: deltaSegments.count,
            includedBookmarkCount: deltaBookmarks.count,
            newCursorSequence: newCursor,
            mode: .delta
        )
    }

    /// Ignores and preserves the incremental cursor; extracts the most recent `minutes` window (default 3 min).
    public func buildRollingWindow(
        session: LoadedSession,
        minutes: Double = 3.0,
        preset: CopilotPreset? = nil
    ) -> ClipboardPackResult {
        let windowSec = max(15.0, minutes * 60.0)
        let visibleAll = session.segments.filter(\.isVisibleInTranscript)

        let latestOffset = max(
            visibleAll.map(\.endOffsetSec).max() ?? 0,
            session.bookmarks.map(\.offsetSec).max() ?? 0
        )
        let cutoff = max(0.0, latestOffset - windowSec)

        let windowSegments = visibleAll.filter { $0.endOffsetSec >= cutoff }
        let windowBookmarks = session.bookmarks.filter { $0.offsetSec >= cutoff }

        let minsLabel = minutes == floor(minutes) ? "\(Int(minutes))" : String(format: "%.1f", minutes)
        let instruction = preset?.instruction ?? CopilotPreset.threeMinRecap.instruction
        let text = formatPacket(
            header: "【最近 \(minsLabel) 分钟滑窗上下文】(\(session.metadata.title))",
            startedAt: session.metadata.startedAt,
            segments: windowSegments,
            bookmarks: windowBookmarks,
            instruction: instruction,
            emptyHint: "（最近 \(minsLabel) 分钟内暂无逐字稿）"
        )

        return ClipboardPackResult(
            text: text,
            includedSegmentCount: windowSegments.count,
            includedBookmarkCount: windowBookmarks.count,
            newCursorSequence: lastCopiedSequence(for: session.metadata.sessionId),
            mode: .rollingWindow
        )
    }

    // MARK: - Formatting

    private func formatPacket(
        header: String,
        startedAt: Date,
        segments: [TranscriptSegment],
        bookmarks: [Bookmark],
        instruction: String,
        emptyHint: String
    ) -> String {
        var lines: [String] = [header, ""]

        if !bookmarks.isEmpty {
            lines.append("【人工重点微书签（请重点关注）】")
            for bm in bookmarks {
                let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: bm.offsetSec)
                let note = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("- 🔖 [\(clock)] \(note.isEmpty ? "重点标记" : note)")
            }
            lines.append("")
        }

        lines.append("【逐字稿】")
        if segments.isEmpty {
            lines.append(emptyHint)
        } else {
            for seg in segments {
                let clock = MeetingCoding.formatClockTime(startedAt: startedAt, offsetSec: seg.startOffsetSec)
                let clean = seg.effectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("[\(clock)] \(seg.effectiveSpeakerDisplayName)：\(clean)")
            }
        }

        lines.append("")
        lines.append("【指令】")
        lines.append(instruction)
        return lines.joined(separator: "\n")
    }
}
