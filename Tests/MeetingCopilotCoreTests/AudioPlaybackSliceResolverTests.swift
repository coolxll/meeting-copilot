import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("AudioPlaybackSliceResolver")
struct AudioPlaybackSliceResolverTests {
    private let sessionDir = URL(fileURLWithPath: "/tmp/mc-slice-test/session_001", isDirectory: true)

    @Test("Direct VAD audioFile resolves with bare filename and chunks/ prefix")
    func directVADAudioFile() {
        let bareSeg = TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 12.0,
            endOffsetSec: 18.5,
            audioFile: "00001_remote.m4a",
            status: .done,
            text: "测试原音直连"
        )
        let expectedBareURL = sessionDir.appendingPathComponent("chunks/00001_remote.m4a")
        let bareSlice = AudioPlaybackSliceResolver.resolve(
            for: bareSeg,
            sessionDirectory: sessionDir,
            manifest: [],
            fileExists: { $0.path == expectedBareURL.path }
        )

        #expect(bareSlice == ResolvedAudioPlaybackSlice(
            fileURL: expectedBareURL,
            startOffsetInFileSec: 0,
            stopAtInFileSec: nil,
            chunkStartOffsetSec: 12.0,
            chunkEndOffsetSec: 18.5
        ))

        let prefixedSeg = TranscriptSegment(
            chunkId: "00002_me",
            sequence: 2,
            speaker: .me,
            startOffsetSec: 20.0,
            endOffsetSec: 25.0,
            audioFile: "chunks/00002_me.m4a",
            status: .done,
            text: "带 chunks 前缀"
        )
        let expectedPrefixedURL = sessionDir.appendingPathComponent("chunks/00002_me.m4a")
        let prefixedSlice = AudioPlaybackSliceResolver.resolve(
            for: prefixedSeg,
            sessionDirectory: sessionDir,
            manifest: [],
            fileExists: { $0.path == expectedPrefixedURL.path }
        )

        #expect(prefixedSlice == ResolvedAudioPlaybackSlice(
            fileURL: expectedPrefixedURL,
            startOffsetInFileSec: 0,
            stopAtInFileSec: nil,
            chunkStartOffsetSec: 20.0,
            chunkEndOffsetSec: 25.0
        ))
    }

    @Test("Manifest resolution prefers same-track maximum overlap and computes exact offset and stop margin")
    func manifestSameTrackMaxOverlapAndOffset() {
        let manifest = [
            AudioChunkManifestEntry(
                chunkId: "c1",
                sequence: 1,
                track: .remote,
                relativeAudioPath: "chunks/00001_remote.m4a",
                startOffsetSec: 0.0,
                endOffsetSec: 30.0
            ),
            AudioChunkManifestEntry(
                chunkId: "c2",
                sequence: 2,
                track: .remote,
                relativeAudioPath: "chunks/00002_remote.m4a",
                startOffsetSec: 30.0,
                endOffsetSec: 60.0
            ),
            AudioChunkManifestEntry(
                chunkId: "c3",
                sequence: 3,
                track: .me,
                relativeAudioPath: "chunks/00003_me.m4a",
                startOffsetSec: 25.0,
                endOffsetSec: 55.0
            )
        ]

        // Segment [28.0, 42.0] overlaps c1 by 2s, c2 by 12s (same track .remote), and c3 by 14s (different track .me).
        // Must prefer same track (.remote) -> c2!
        let seg = TranscriptSegment(
            chunkId: "tingwu_001",
            sequence: 10,
            speaker: .remote,
            startOffsetSec: 28.0,
            endOffsetSec: 42.0,
            audioFile: "",
            status: .done,
            text: "流式合成片段"
        )

        let slice = AudioPlaybackSliceResolver.resolve(
            for: seg,
            sessionDirectory: sessionDir,
            manifest: manifest,
            fileExists: { _ in true }
        )

        #expect(slice?.fileURL.path == sessionDir.appendingPathComponent("chunks/00002_remote.m4a").path)
        #expect(slice?.startOffsetInFileSec == 0.0)
        // segEnd (42.0) - entry.start (30.0) + 0.5 = 12.5
        #expect(slice?.stopAtInFileSec == 12.5)
        #expect(slice?.chunkStartOffsetSec == 30.0)
        #expect(slice?.chunkEndOffsetSec == 60.0)

        // Segment strictly inside c2: [35.2, 38.7] -> start = 5.2, stop = 8.7 + 0.5 = 9.2
        let innerSeg = TranscriptSegment(
            chunkId: "tingwu_002",
            sequence: 11,
            speaker: .remote,
            startOffsetSec: 35.2,
            endOffsetSec: 38.7,
            audioFile: "",
            status: .done,
            text: "切片中间片段"
        )
        let innerSlice = AudioPlaybackSliceResolver.resolve(
            for: innerSeg,
            sessionDirectory: sessionDir,
            manifest: manifest,
            fileExists: { _ in true }
        )
        #expect(innerSlice != nil)
        #expect(abs((innerSlice?.startOffsetInFileSec ?? -1) - 5.2) < 1e-6)
        #expect(abs((innerSlice?.stopAtInFileSec ?? -1) - 9.2) < 1e-6)
    }

    @Test("Manifest resolution falls back to cross-track when same-track chunk is missing or absent")
    func manifestCrossTrackFallback() {
        let manifest = [
            AudioChunkManifestEntry(
                chunkId: "c1",
                sequence: 1,
                track: .remote,
                relativeAudioPath: "chunks/00001_remote.m4a",
                startOffsetSec: 10.0,
                endOffsetSec: 40.0
            ),
            AudioChunkManifestEntry(
                chunkId: "c2",
                sequence: 2,
                track: .me,
                relativeAudioPath: "chunks/00002_me.m4a",
                startOffsetSec: 10.0,
                endOffsetSec: 40.0
            )
        ]

        let seg = TranscriptSegment(
            chunkId: "refined_001",
            sequence: 5,
            speaker: .remote,
            startOffsetSec: 15.0,
            endOffsetSec: 15.2,
            audioFile: "",
            status: .done,
            text: "精修短句"
        )

        // Only .me audio exists on disk
        let meURL = sessionDir.appendingPathComponent("chunks/00002_me.m4a")
        let slice = AudioPlaybackSliceResolver.resolve(
            for: seg,
            sessionDirectory: sessionDir,
            manifest: manifest,
            fileExists: { $0.path == meURL.path }
        )

        #expect(slice?.fileURL.path == meURL.path)
        // start = 5.0; rawEnd = 5.2 + 0.5 = 5.7 > start + 0.5 (5.5)
        #expect(abs((slice?.startOffsetInFileSec ?? -1) - 5.0) < 1e-6)
        #expect(abs((slice?.stopAtInFileSec ?? -1) - 5.7) < 1e-6)
    }

    @Test("Short/zero-duration segment enforces minimum 0.5s playback window")
    func zeroDurationSegmentMinimumMargin() {
        let manifest = [
            AudioChunkManifestEntry(
                chunkId: "c1",
                sequence: 1,
                track: .remote,
                relativeAudioPath: "chunks/00001_remote.m4a",
                startOffsetSec: 0.0,
                endOffsetSec: 20.0
            )
        ]

        let pointSeg = TranscriptSegment(
            chunkId: "point_001",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 8.0,
            endOffsetSec: 8.0,
            audioFile: "",
            status: .done,
            text: "嗯"
        )

        let slice = AudioPlaybackSliceResolver.resolve(
            for: pointSeg,
            sessionDirectory: sessionDir,
            manifest: manifest,
            fileExists: { _ in true }
        )

        #expect(slice?.startOffsetInFileSec == 8.0)
        #expect(slice?.stopAtInFileSec == 8.5)
    }

    @Test("Missing or purged audio files return nil")
    func missingOrPurgedReturnsNil() {
        let manifest = [
            AudioChunkManifestEntry(
                chunkId: "c1",
                sequence: 1,
                track: .remote,
                relativeAudioPath: "chunks/00001_remote.m4a",
                startOffsetSec: 0.0,
                endOffsetSec: 30.0
            )
        ]
        let seg = TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 5.0,
            endOffsetSec: 10.0,
            audioFile: "00001_remote.m4a",
            status: .done,
            text: "原音已被清理"
        )

        let slice = AudioPlaybackSliceResolver.resolve(
            for: seg,
            sessionDirectory: sessionDir,
            manifest: manifest,
            fileExists: { _ in false }
        )

        #expect(slice == nil)
    }
}
