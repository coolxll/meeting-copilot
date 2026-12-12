import AVFoundation
import Foundation
import Observation
import MeetingCopilotCore

/// Native AVFoundation audio player for click-to-play local session audio chunks.
/// All mutable UI state is `@Observable` on `@MainActor`; zero FFmpeg or SwiftUI view-local state macros.
@MainActor
@Observable
public final class SessionAudioPlayer: NSObject, AVAudioPlayerDelegate {
    public private(set) var isActive: Bool = false
    public private(set) var isPlaying: Bool = false
    public private(set) var playingSegmentId: String? = nil
    public private(set) var speakerDisplayName: String = ""
    public private(set) var segmentTimestampLabel: String = ""
    public private(set) var currentTimeSec: TimeInterval = 0
    public private(set) var durationSec: TimeInterval = 0
    public private(set) var playbackRate: Float = 1.0
    public private(set) var statusNotice: String? = nil

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var activeSlice: ResolvedAudioPlaybackSlice?
    @ObservationIgnored private var effectiveStopAtSec: TimeInterval?

    public override init() {
        super.init()
    }

    public func play(
        slice: ResolvedAudioPlaybackSlice,
        segmentId: String,
        speakerDisplayName: String,
        timestampLabel: String
    ) throws {
        let preservedRate = playbackRate
        stop()
        playbackRate = preservedRate

        let audioPlayer = try AVAudioPlayer(contentsOf: slice.fileURL)
        audioPlayer.delegate = self
        audioPlayer.enableRate = true
        audioPlayer.rate = playbackRate
        audioPlayer.prepareToPlay()

        let fileDuration = max(0.0, audioPlayer.duration)
        let clampedStart = min(max(0.0, slice.startOffsetInFileSec), fileDuration)
        audioPlayer.currentTime = clampedStart

        if let requestedStop = slice.stopAtInFileSec {
            effectiveStopAtSec = min(fileDuration, max(clampedStart, requestedStop))
        } else {
            effectiveStopAtSec = nil
        }

        self.player = audioPlayer
        self.activeSlice = slice
        self.playingSegmentId = segmentId
        self.speakerDisplayName = speakerDisplayName
        self.segmentTimestampLabel = timestampLabel
        self.durationSec = fileDuration
        self.currentTimeSec = clampedStart
        self.isActive = true
        self.statusNotice = nil

        let started = audioPlayer.play()
        self.isPlaying = started
        if started {
            startPollTimer()
        } else {
            statusNotice = "无法启动音频播放"
        }
    }

    public func togglePlayPause() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopPollTimer()
            currentTimeSec = player.currentTime
        } else {
            let stopLimit = effectiveStopAtSec ?? durationSec
            if durationSec > 0 && player.currentTime >= max(0.0, stopLimit - 0.05) {
                let restartAt = min(max(0.0, activeSlice?.startOffsetInFileSec ?? 0.0), durationSec)
                player.currentTime = restartAt
                currentTimeSec = restartAt
            }
            player.rate = playbackRate
            let started = player.play()
            isPlaying = started
            if started {
                statusNotice = nil
                startPollTimer()
            }
        }
    }

    public func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(0.0, time), durationSec)
        player.currentTime = clamped
        currentTimeSec = clamped
        // If the user explicitly scrubs past the segment auto-stop boundary,
        // let them freely listen to the rest of the chunk.
        if let stopAt = effectiveStopAtSec, clamped > stopAt {
            effectiveStopAtSec = nil
        }
    }

    public func skip(by delta: TimeInterval) {
        seek(to: currentTimeSec + delta)
    }

    public func cyclePlaybackRate() {
        if playbackRate < 1.25 {
            playbackRate = 1.5
        } else if playbackRate < 1.75 {
            playbackRate = 2.0
        } else {
            playbackRate = 1.0
        }
        if let player {
            player.rate = playbackRate
        }
    }

    public func stop() {
        stopPollTimer()
        player?.delegate = nil
        player?.stop()
        player = nil
        activeSlice = nil
        effectiveStopAtSec = nil
        isActive = false
        isPlaying = false
        playingSegmentId = nil
        speakerDisplayName = ""
        segmentTimestampLabel = ""
        currentTimeSec = 0
        durationSec = 0
        statusNotice = nil
    }

    public var playbackRateLabel: String {
        if abs(playbackRate - 1.5) < 0.05 {
            return "1.5x"
        } else if abs(playbackRate - 2.0) < 0.05 {
            return "2.0x"
        }
        return "1.0x"
    }

    public static func formatShortTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func startPollTimer() {
        stopPollTimer()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePollTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func handlePollTick() {
        guard let player else {
            stopPollTimer()
            return
        }
        currentTimeSec = player.currentTime
        if !player.isPlaying {
            isPlaying = false
            stopPollTimer()
            return
        }
        if let stopAt = effectiveStopAtSec, player.currentTime >= stopAt {
            player.pause()
            player.currentTime = stopAt
            currentTimeSec = stopAt
            isPlaying = false
            stopPollTimer()
        }
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedPlayerID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.player.map(ObjectIdentifier.init) == finishedPlayerID else { return }
            self.isPlaying = false
            self.currentTimeSec = self.durationSec
            self.stopPollTimer()
        }
    }

    nonisolated public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let failedPlayerID = ObjectIdentifier(player)
        let message = error?.localizedDescription ?? "音频解码失败"
        Task { @MainActor [weak self] in
            guard let self, self.player.map(ObjectIdentifier.init) == failedPlayerID else { return }
            self.isPlaying = false
            self.statusNotice = message
            self.stopPollTimer()
        }
    }
}
