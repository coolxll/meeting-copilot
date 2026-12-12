import Foundation

public struct SilenceMonitor: Sendable {
    public var thresholdSeconds: TimeInterval
    public var activityThresholdRMS: Float

    private var lastActivityAt: Date?
    private var hasTriggeredForCurrentSilence: Bool = false

    public init(
        thresholdSeconds: TimeInterval = 240,
        activityThresholdRMS: Float = 0.012
    ) {
        self.thresholdSeconds = max(10, thresholdSeconds)
        self.activityThresholdRMS = activityThresholdRMS
    }

    public mutating func start(at now: Date = Date()) {
        lastActivityAt = now
        hasTriggeredForCurrentSilence = false
    }

    public mutating func reset(at now: Date = Date()) {
        lastActivityAt = now
        hasTriggeredForCurrentSilence = false
    }

    /// Snoozes current silence alert (e.g., user chose "继续录制").
    public mutating func snooze(at now: Date = Date()) {
        lastActivityAt = now
        hasTriggeredForCurrentSilence = false
    }

    /// Records latest dual-track RMS values. Returns elapsed silence seconds once when crossing threshold.
    public mutating func recordActivity(
        remoteRMS: Float,
        meRMS: Float,
        now: Date = Date()
    ) -> TimeInterval? {
        if lastActivityAt == nil {
            lastActivityAt = now
        }

        if max(remoteRMS, meRMS) >= activityThresholdRMS {
            lastActivityAt = now
            hasTriggeredForCurrentSilence = false
            return nil
        }

        guard !hasTriggeredForCurrentSilence, let last = lastActivityAt else {
            return nil
        }

        let elapsed = now.timeIntervalSince(last)
        if elapsed >= thresholdSeconds {
            hasTriggeredForCurrentSilence = true
            return elapsed
        }
        return nil
    }
}
