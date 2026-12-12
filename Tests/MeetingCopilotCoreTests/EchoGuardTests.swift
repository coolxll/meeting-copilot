import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("EchoGuard")
struct EchoGuardTests {
    private func makeSegment(
        id: String,
        speaker: SpeakerTrack,
        start: Double,
        end: Double,
        text: String
    ) -> TranscriptSegment {
        TranscriptSegment(
            chunkId: id,
            sequence: 1,
            speaker: speaker,
            startOffsetSec: start,
            endOffsetSec: end,
            audioFile: "chunks/\(id).m4a",
            status: .done,
            text: text
        )
    }

    @Test("Suppresses CJK speaker bleed within ±2.5s time overlap")
    func suppressesCJKSpeakerBleed() {
        let guardEngine = EchoGuard(toleranceSec: 2.5, similarityThreshold: 0.72)
        let remote = makeSegment(
            id: "00001_remote",
            speaker: .remote,
            start: 10.0,
            end: 16.0,
            text: "这里缓存穿透如果走布隆过滤器，重建成本怎么控制？"
        )
        let meBleed = makeSegment(
            id: "00002_me",
            speaker: .me,
            start: 10.6,
            end: 16.2,
            text: "这里缓存穿透如果走布隆过滤器 重建成本怎么控制"
        )

        #expect(EchoGuard.bigramDiceSimilarity(remote.text, meBleed.text) >= 0.95)
        #expect(guardEngine.isEchoOfRemote(candidate: meBleed, remoteSegments: [remote]) == true)
    }

    @Test("Suppresses English speaker bleed ignoring case and punctuation")
    func suppressesEnglishSpeakerBleed() {
        let guardEngine = EchoGuard(toleranceSec: 2.5, similarityThreshold: 0.72)
        let remote = makeSegment(
            id: "00003_remote",
            speaker: .remote,
            start: 30.0,
            end: 35.0,
            text: "We should add an idempotency key to the webhook handler before Friday."
        )
        let meBleed = makeSegment(
            id: "00004_me",
            speaker: .me,
            start: 30.4,
            end: 35.5,
            text: "we should add an idempotency key to the webhook handler before friday"
        )

        #expect(guardEngine.isEchoOfRemote(candidate: meBleed, remoteSegments: [remote]) == true)
    }

    @Test("Preserves genuine overlapping speech with different content")
    func preservesGenuineOverlappingSpeech() {
        let guardEngine = EchoGuard(toleranceSec: 2.5, similarityThreshold: 0.72)
        let remote = makeSegment(
            id: "00005_remote",
            speaker: .remote,
            start: 50.0,
            end: 56.0,
            text: "我觉得这个版本先灰度百分之十的流量看看指标。"
        )
        let meGenuine = makeSegment(
            id: "00006_me",
            speaker: .me,
            start: 52.0,
            end: 56.5,
            text: "同意，但是回滚开关和监控告警必须先验收。"
        )

        #expect(EchoGuard.bigramDiceSimilarity(remote.text, meGenuine.text) < 0.25)
        #expect(guardEngine.isEchoOfRemote(candidate: meGenuine, remoteSegments: [remote]) == false)
    }

    @Test("Does not suppress similar text outside time overlap tolerance")
    func ignoresOutOfWindowSimilarity() {
        let guardEngine = EchoGuard(toleranceSec: 2.5, similarityThreshold: 0.72)
        let remote = makeSegment(
            id: "00007_remote",
            speaker: .remote,
            start: 10.0,
            end: 15.0,
            text: "确认一下下周三发版窗口。"
        )
        let meLater = makeSegment(
            id: "00008_me",
            speaker: .me,
            start: 25.0,
            end: 30.0,
            text: "确认一下下周三发版窗口。"
        )

        #expect(guardEngine.isEchoOfRemote(candidate: meLater, remoteSegments: [remote]) == false)
    }

    @Test("Auto mode enables suppression on built-in speakers and disables on headphones")
    func hardwareRoutePolicy() {
        #expect(EchoGuard.shouldApplyEchoSuppression(mode: .auto, route: .builtInSpeaker) == true)
        #expect(EchoGuard.shouldApplyEchoSuppression(mode: .auto, route: .headphonesOrExternal) == false)
        #expect(EchoGuard.shouldApplyEchoSuppression(mode: .on, route: .headphonesOrExternal) == true)
        #expect(EchoGuard.shouldApplyEchoSuppression(mode: .off, route: .builtInSpeaker) == false)
    }
}
