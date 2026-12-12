import Foundation

public struct ResolvedAudioPlaybackSlice: Equatable, Sendable {
    public let fileURL: URL
    public let startOffsetInFileSec: TimeInterval
    public let stopAtInFileSec: TimeInterval?
    public let chunkStartOffsetSec: Double
    public let chunkEndOffsetSec: Double

    public init(
        fileURL: URL,
        startOffsetInFileSec: TimeInterval,
        stopAtInFileSec: TimeInterval?,
        chunkStartOffsetSec: Double,
        chunkEndOffsetSec: Double
    ) {
        self.fileURL = fileURL
        self.startOffsetInFileSec = startOffsetInFileSec
        self.stopAtInFileSec = stopAtInFileSec
        self.chunkStartOffsetSec = chunkStartOffsetSec
        self.chunkEndOffsetSec = chunkEndOffsetSec
    }
}

public enum AudioPlaybackSliceResolver {
    public static func resolve(
        for segment: TranscriptSegment,
        sessionDirectory: URL,
        manifest: [AudioChunkManifestEntry],
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> ResolvedAudioPlaybackSlice? {
        // 1. Direct VAD audioFile path on the segment
        let trimmedAudioFile = segment.audioFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAudioFile.isEmpty {
            let directURL: URL
            if trimmedAudioFile.hasPrefix("chunks/") {
                directURL = sessionDirectory.appendingPathComponent(trimmedAudioFile)
            } else {
                directURL = sessionDirectory
                    .appendingPathComponent("chunks", isDirectory: true)
                    .appendingPathComponent(trimmedAudioFile)
            }
            if fileExists(directURL) {
                return ResolvedAudioPlaybackSlice(
                    fileURL: directURL,
                    startOffsetInFileSec: 0,
                    stopAtInFileSec: nil,
                    chunkStartOffsetSec: segment.startOffsetSec,
                    chunkEndOffsetSec: segment.endOffsetSec
                )
            }
        }

        // 2. Manifest overlap fallback (Tingwu streaming / offline refined synthetic segments)
        guard !manifest.isEmpty else {
            return nil
        }

        let segStart = max(0.0, segment.startOffsetSec)
        let segEnd = max(segStart, segment.endOffsetSec)

        let sameTrackEntries = manifest.filter { $0.track == segment.speaker }
        let matched = bestMatchingEntry(
            in: sameTrackEntries,
            segStart: segStart,
            segEnd: segEnd,
            sessionDirectory: sessionDirectory,
            fileExists: fileExists
        ) ?? bestMatchingEntry(
            in: manifest,
            segStart: segStart,
            segEnd: segEnd,
            sessionDirectory: sessionDirectory,
            fileExists: fileExists
        )

        guard let (entry, fileURL) = matched else {
            return nil
        }

        let startOffsetInFileSec = max(0.0, segStart - entry.startOffsetSec)
        let stopAtInFileSec = max(startOffsetInFileSec + 0.5, (segEnd - entry.startOffsetSec) + 0.5)

        return ResolvedAudioPlaybackSlice(
            fileURL: fileURL,
            startOffsetInFileSec: startOffsetInFileSec,
            stopAtInFileSec: stopAtInFileSec,
            chunkStartOffsetSec: entry.startOffsetSec,
            chunkEndOffsetSec: entry.endOffsetSec
        )
    }

    private static func bestMatchingEntry(
        in entries: [AudioChunkManifestEntry],
        segStart: Double,
        segEnd: Double,
        sessionDirectory: URL,
        fileExists: (URL) -> Bool
    ) -> (AudioChunkManifestEntry, URL)? {
        var best: (entry: AudioChunkManifestEntry, url: URL, overlap: Double)?

        for entry in entries {
            let relPath = entry.relativeAudioPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !relPath.isEmpty else { continue }

            let overlapStart = max(segStart, entry.startOffsetSec)
            let overlapEnd = min(segEnd, entry.endOffsetSec)
            let overlap = overlapEnd - overlapStart

            let isOverlapMatch: Bool
            if segEnd > segStart {
                isOverlapMatch = overlap > 0
            } else {
                isOverlapMatch = segStart >= entry.startOffsetSec && segStart <= entry.endOffsetSec
            }
            guard isOverlapMatch else { continue }

            let fileURL = sessionDirectory.appendingPathComponent(relPath)
            guard fileExists(fileURL) else { continue }

            if let currentBest = best {
                if overlap > currentBest.overlap + 1e-6 {
                    best = (entry, fileURL, overlap)
                } else if abs(overlap - currentBest.overlap) <= 1e-6 && entry.sequence < currentBest.entry.sequence {
                    best = (entry, fileURL, overlap)
                }
            } else {
                best = (entry, fileURL, overlap)
            }
        }

        guard let best else { return nil }
        return (best.entry, best.url)
    }
}
