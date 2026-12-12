import Foundation

// MARK: - Zero-Cost Live Talk-Ratio Calculator

public struct TalkRatioSnapshot: Sendable, Equatable {
    public let meSeconds: Double
    public let remoteSeconds: Double
    public let mePercent: Int
    public let remotePercent: Int
    public let consecutiveMeMonologueSec: Double
    public let shouldNudgeMonologue: Bool
    public let hasSpeech: Bool

    public static let empty = TalkRatioSnapshot(
        meSeconds: 0,
        remoteSeconds: 0,
        mePercent: 0,
        remotePercent: 0,
        consecutiveMeMonologueSec: 0,
        shouldNudgeMonologue: false,
        hasSpeech: false
    )

    public init(
        meSeconds: Double,
        remoteSeconds: Double,
        mePercent: Int,
        remotePercent: Int,
        consecutiveMeMonologueSec: Double,
        shouldNudgeMonologue: Bool,
        hasSpeech: Bool
    ) {
        self.meSeconds = meSeconds
        self.remoteSeconds = remoteSeconds
        self.mePercent = mePercent
        self.remotePercent = remotePercent
        self.consecutiveMeMonologueSec = consecutiveMeMonologueSec
        self.shouldNudgeMonologue = shouldNudgeMonologue
        self.hasSpeech = hasSpeech
    }
}

public enum TalkRatioCalculator: Sendable {
    public static let defaultMonologueThresholdSec: Double = 90.0

    /// Computes live `.me` vs `.remote` talk ratio and trailing `.me` monologue duration
    /// from non-echo-suppressed `.done` transcript segments at zero LLM cost.
    public static func compute(
        segments: [TranscriptSegment],
        monologueThresholdSec: Double = TalkRatioCalculator.defaultMonologueThresholdSec
    ) -> TalkRatioSnapshot {
        let eligible = segments
            .filter { $0.isVisibleInTranscript }
            .sorted { lhs, rhs in
                if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
                    return lhs.startOffsetSec < rhs.startOffsetSec
                }
                return lhs.sequence < rhs.sequence
            }

        guard !eligible.isEmpty else {
            return .empty
        }

        var meSeconds = 0.0
        var remoteSeconds = 0.0

        for seg in eligible {
            let duration = segmentDuration(seg)
            switch seg.speaker {
            case .me:
                meSeconds += duration
            case .remote:
                remoteSeconds += duration
            }
        }

        let totalSeconds = meSeconds + remoteSeconds
        guard totalSeconds > 0 else {
            return .empty
        }

        let mePercent = min(100, max(0, Int((meSeconds / totalSeconds * 100.0).rounded())))
        let remotePercent = 100 - mePercent

        var consecutiveMe = 0.0
        for seg in eligible.reversed() {
            if seg.speaker == .me {
                consecutiveMe += segmentDuration(seg)
            } else {
                break
            }
        }

        let threshold = max(0.0, monologueThresholdSec)
        let shouldNudge = consecutiveMe > 0 && consecutiveMe >= threshold

        return TalkRatioSnapshot(
            meSeconds: meSeconds,
            remoteSeconds: remoteSeconds,
            mePercent: mePercent,
            remotePercent: remotePercent,
            consecutiveMeMonologueSec: consecutiveMe,
            shouldNudgeMonologue: shouldNudge,
            hasSpeech: true
        )
    }

    private static func segmentDuration(_ segment: TranscriptSegment) -> Double {
        let delta = segment.endOffsetSec - segment.startOffsetSec
        if delta > 0.001 {
            return max(0.5, delta)
        }
        let charCount = segment.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        return max(0.5, Double(charCount) / 4.5)
    }
}
