import AVFoundation
import Foundation

// MARK: - Pure Native AVFoundation Chunk Merger (Zero FFmpeg)

public struct NativeAudioChunkMerger: Sendable {
    public enum MergeTrackSelection: Sendable, Equatable {
        case remoteOnly
        case micOnly
        case dualMixed
    }

    public struct MergedAudioResult: Sendable, Equatable {
        public let outputURL: URL
        public let baseOffsetSec: Double
        public let coveredSpan: ClosedRange<Double>
        public let includedTracks: Set<SpeakerTrack>
        public let includedChunkFilenames: Set<String>
        public let exportedDurationSec: Double
        public let hasTimelineOffsets: Bool

        public init(
            outputURL: URL,
            baseOffsetSec: Double,
            coveredSpan: ClosedRange<Double>,
            includedTracks: Set<SpeakerTrack>,
            includedChunkFilenames: Set<String>,
            exportedDurationSec: Double,
            hasTimelineOffsets: Bool
        ) {
            self.outputURL = outputURL
            self.baseOffsetSec = baseOffsetSec
            self.coveredSpan = coveredSpan
            self.includedTracks = includedTracks
            self.includedChunkFilenames = includedChunkFilenames
            self.exportedDurationSec = exportedDurationSec
            self.hasTimelineOffsets = hasTimelineOffsets
        }
    }

    internal struct ChunkFileDescriptor: Sendable {
        let url: URL
        let filename: String
        let sequence: Int
        let track: SpeakerTrack
        let knownStartOffsetSec: Double?
        let knownEndOffsetSec: Double?
    }

    public init() {}

    /// Discovers session `chunks/` audio files using `chunks_manifest.jsonl` first,
    /// supplemented by `transcript.jsonl` segment offsets for backward compatibility.
    internal static func discoverChunkDescriptors(
        session: LoadedSession,
        manifestEntries: [AudioChunkManifestEntry] = []
    ) -> [ChunkFileDescriptor] {
        let chunksDir = session.directoryURL.appendingPathComponent("chunks", isDirectory: true)
        guard FileManager.default.fileExists(atPath: chunksDir.path) else {
            return []
        }

        let resolvedManifest: [AudioChunkManifestEntry]
        if !manifestEntries.isEmpty {
            resolvedManifest = manifestEntries
        } else {
            resolvedManifest = loadManifestFromDisk(sessionDirectory: session.directoryURL)
        }

        var manifestByFilename: [String: AudioChunkManifestEntry] = [:]
        for entry in resolvedManifest {
            let name = URL(fileURLWithPath: entry.relativeAudioPath).lastPathComponent
            if !name.isEmpty {
                manifestByFilename[name] = entry
            }
        }

        var segmentBoundsByFilename: [String: (start: Double, end: Double)] = [:]
        for seg in session.segments where !seg.audioFile.isEmpty {
            let name = URL(fileURLWithPath: seg.audioFile).lastPathComponent
            guard !name.isEmpty else { continue }
            if let existing = segmentBoundsByFilename[name] {
                segmentBoundsByFilename[name] = (
                    start: min(existing.start, seg.startOffsetSec),
                    end: max(existing.end, seg.endOffsetSec)
                )
            } else {
                segmentBoundsByFilename[name] = (start: seg.startOffsetSec, end: seg.endOffsetSec)
            }
        }

        let rawNames = (try? FileManager.default.contentsOfDirectory(atPath: chunksDir.path)) ?? []
        let supportedExts: Set<String> = ["m4a", "wav", "mp3", "aac", "caf"]

        var descriptors: [ChunkFileDescriptor] = []
        for name in rawNames {
            let url = chunksDir.appendingPathComponent(name)
            let ext = url.pathExtension.lowercased()
            guard supportedExts.contains(ext) else { continue }

            let segBounds = segmentBoundsByFilename[name]
            if let manifest = manifestByFilename[name] {
                let endOffset = max(manifest.endOffsetSec, segBounds?.end ?? manifest.endOffsetSec)
                descriptors.append(ChunkFileDescriptor(
                    url: url,
                    filename: name,
                    sequence: manifest.sequence,
                    track: manifest.track,
                    knownStartOffsetSec: manifest.startOffsetSec,
                    knownEndOffsetSec: endOffset
                ))
            } else {
                let stem = url.deletingPathExtension().lastPathComponent
                let track = Self.inferTrack(fromStem: stem, fallbackMode: session.metadata.audioMode)
                let seq = Self.inferSequence(fromStem: stem)
                descriptors.append(ChunkFileDescriptor(
                    url: url,
                    filename: name,
                    sequence: seq,
                    track: track,
                    knownStartOffsetSec: segBounds?.start,
                    knownEndOffsetSec: segBounds?.end
                ))
            }
        }
        return descriptors
    }

    private static func loadManifestFromDisk(sessionDirectory: URL) -> [AudioChunkManifestEntry] {
        let manifestURL = sessionDirectory.appendingPathComponent("chunks_manifest.jsonl")
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              let content = try? String(contentsOf: manifestURL, encoding: .utf8) else {
            return []
        }
        let decoder = MeetingCoding.makeDecoder()
        var byChunkId: [String: AudioChunkManifestEntry] = [:]
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(AudioChunkManifestEntry.self, from: data) {
                byChunkId[entry.chunkId] = entry
            }
        }
        return Array(byChunkId.values)
    }

    /// Merges session `chunks/` audio files chronologically into a single `.m4a` file using native
    /// `AVMutableComposition` + `AVAssetExportSession` (`AVAssetExportPresetAppleM4A`).
    @discardableResult
    public func mergeSessionChunks(
        session: LoadedSession,
        selection: MergeTrackSelection,
        outputURL: URL
    ) async throws -> URL {
        let result = try await mergeSessionChunksWithTimeline(
            session: session,
            manifestEntries: [],
            selection: selection,
            outputURL: outputURL
        )
        return result.outputURL
    }

    /// Merges session `chunks/` audio files at their exact session timeline offsets relative to
    /// `baseOffsetSec = firstChunk.startOffsetSec`, preserving inter-chunk silence gaps and trimming
    /// overlapping VAD carry-over prefixes without duplicating audio.
    public func mergeSessionChunksWithTimeline(
        session: LoadedSession,
        manifestEntries: [AudioChunkManifestEntry] = [],
        selection: MergeTrackSelection,
        outputURL: URL
    ) async throws -> MergedAudioResult {
        let descriptors = Self.discoverChunkDescriptors(session: session, manifestEntries: manifestEntries)
        guard !descriptors.isEmpty else {
            throw QianwenRecordError.noAudioChunksToMerge
        }

        let filtered: [ChunkFileDescriptor]
        switch selection {
        case .remoteOnly:
            filtered = descriptors.filter { $0.track == .remote }
        case .micOnly:
            filtered = descriptors.filter { $0.track == .me }
        case .dualMixed:
            filtered = descriptors
        }

        guard !filtered.isEmpty else {
            throw QianwenRecordError.noAudioChunksToMerge
        }

        let knownStarts = filtered.compactMap(\.knownStartOffsetSec).filter { $0 >= 0 }
        let hasTimelineOffsets = !knownStarts.isEmpty
        let baseOffsetSec = knownStarts.min() ?? 0.0

        let composition = AVMutableComposition()
        let groupedTracks: [SpeakerTrack] = (selection == .dualMixed) ? [.remote, .me] : [filtered[0].track]
        var insertedAny = false
        var includedTracks: Set<SpeakerTrack> = []
        var includedFilenames: Set<String> = []
        var minSessionStart: Double = .infinity
        var maxSessionEnd: Double = -.infinity

        for trackKind in groupedTracks {
            let trackItems = filtered
                .filter { $0.track == trackKind }
                .sorted { lhs, rhs in
                    let lOff = lhs.knownStartOffsetSec ?? .infinity
                    let rOff = rhs.knownStartOffsetSec ?? .infinity
                    if lOff.isFinite && rOff.isFinite && abs(lOff - rOff) > 0.001 {
                        return lOff < rOff
                    }
                    if lOff.isFinite != rOff.isFinite {
                        return lOff.isFinite
                    }
                    if lhs.sequence != rhs.sequence {
                        return lhs.sequence < rhs.sequence
                    }
                    return lhs.filename < rhs.filename
                }
            guard !trackItems.isEmpty else { continue }
            guard let compTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw QianwenRecordError.audioMergeFailed("无法创建 AVMutableComposition 音轨")
            }

            var cursor = CMTime.zero
            for item in trackItems {
                let asset = AVURLAsset(url: item.url)
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                guard let sourceTrack = audioTracks.first else { continue }
                let duration = try await asset.load(.duration)
                let durSec = CMTimeGetSeconds(duration)
                guard duration.isValid, !duration.isIndefinite, durSec > 0.01 else {
                    continue
                }

                var sourceStart = CMTime.zero
                var insertAt = cursor

                if let targetSessionStart = item.knownStartOffsetSec, targetSessionStart >= 0 {
                    let relativeTargetSec = max(0.0, targetSessionStart - baseOffsetSec)
                    let cursorSec = CMTimeGetSeconds(cursor)
                    if relativeTargetSec >= cursorSec {
                        insertAt = CMTime(seconds: relativeTargetSec, preferredTimescale: 16_000)
                    } else {
                        // Trim overlapping VAD carry-over prefix (e.g. 0.6s) without duplicating audio.
                        let overlapSec = cursorSec - relativeTargetSec
                        if overlapSec >= durSec - 0.05 {
                            includedTracks.insert(trackKind)
                            includedFilenames.insert(item.filename)
                            minSessionStart = min(minSessionStart, targetSessionStart)
                            let fallbackEnd = max(targetSessionStart + durSec, item.knownEndOffsetSec ?? 0)
                            maxSessionEnd = max(maxSessionEnd, fallbackEnd)
                            continue
                        }
                        sourceStart = CMTime(seconds: overlapSec, preferredTimescale: 16_000)
                        insertAt = cursor
                    }
                }

                let remaining = CMTimeSubtract(duration, sourceStart)
                guard CMTimeGetSeconds(remaining) > 0.01 else { continue }
                let timeRange = CMTimeRange(start: sourceStart, duration: remaining)
                try compTrack.insertTimeRange(timeRange, of: sourceTrack, at: insertAt)
                cursor = CMTimeAdd(insertAt, remaining)
                insertedAny = true
                includedTracks.insert(trackKind)
                includedFilenames.insert(item.filename)

                let actualStart = item.knownStartOffsetSec ?? (baseOffsetSec + CMTimeGetSeconds(insertAt))
                let actualEnd = max(baseOffsetSec + CMTimeGetSeconds(cursor), item.knownEndOffsetSec ?? 0)
                minSessionStart = min(minSessionStart, actualStart)
                maxSessionEnd = max(maxSessionEnd, actualEnd)
            }
        }

        guard insertedAny else {
            throw QianwenRecordError.noAudioChunksToMerge
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw QianwenRecordError.audioMergeFailed("无法初始化 AVAssetExportSession (AppleM4A)")
        }

        if #available(macOS 15.0, *) {
            do {
                try await exportSession.export(to: outputURL, as: .m4a)
            } catch {
                throw QianwenRecordError.audioMergeFailed(error.localizedDescription)
            }
        } else {
            try await exportLegacyMacOS14(exportSession: exportSession, to: outputURL)
        }

        let exportedAsset = AVURLAsset(url: outputURL)
        let exportedDuration = try? await exportedAsset.load(.duration)
        let exportedSec = (exportedDuration.map { CMTimeGetSeconds($0) } ?? CMTimeGetSeconds(composition.duration))
        let safeExportedSec = exportedSec.isFinite ? max(0.0, exportedSec) : 0.0

        let spanStart = minSessionStart.isFinite ? minSessionStart : baseOffsetSec
        let spanEnd = maxSessionEnd.isFinite ? max(spanStart, maxSessionEnd) : max(spanStart, baseOffsetSec + safeExportedSec)

        return MergedAudioResult(
            outputURL: outputURL,
            baseOffsetSec: baseOffsetSec,
            coveredSpan: spanStart...spanEnd,
            includedTracks: includedTracks,
            includedChunkFilenames: includedFilenames,
            exportedDurationSec: safeExportedSec,
            hasTimelineOffsets: hasTimelineOffsets
        )
    }

    @available(macOS, introduced: 14.0, deprecated: 15.0)
    private func exportLegacyMacOS14(exportSession: AVAssetExportSession, to outputURL: URL) async throws {
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a
        await exportSession.export()
        if exportSession.status != .completed {
            let reason = exportSession.error?.localizedDescription ?? "status=\(exportSession.status.rawValue)"
            throw QianwenRecordError.audioMergeFailed(reason)
        }
    }

    private static func inferTrack(fromStem stem: String, fallbackMode: RecordingMode) -> SpeakerTrack {
        let lower = stem.lowercased()
        if lower.hasSuffix("_remote") || lower.contains("_remote_") {
            return .remote
        }
        if lower.hasSuffix("_me") || lower.contains("_me_") {
            return .me
        }
        return (fallbackMode == .micOnly) ? .me : .remote
    }

    private static func inferSequence(fromStem stem: String) -> Int {
        if let underscore = stem.firstIndex(of: "_"),
           let seq = Int(stem[..<underscore]) {
            return seq
        }
        return Int.max
    }
}

// MARK: - Post-Meeting Offline Refinement Service

public enum OfflineRefinementMergeScope: Sendable, Equatable {
    /// Replace only `.remote` segments covered by `coveredSpan` / `coveredChunkFilenames`
    /// (or all `.remote` segments when both are empty/nil), strictly preserving 100% of `.me` segments.
    case remoteTrack(coveredSpan: ClosedRange<Double>? = nil, coveredChunkFilenames: Set<String> = [])
    /// Replace only `.me` segments covered by `coveredSpan` / `coveredChunkFilenames`
    /// (or all `.me` segments when both are empty/nil), strictly preserving 100% of `.remote` segments.
    case meTrack(coveredSpan: ClosedRange<Double>? = nil, coveredChunkFilenames: Set<String> = [])
    /// Replace segments across uploaded tracks (used for explicit `.dualMixed` uploads or pure `.micOnly`
    /// sessions with ZERO existing `.remote` segments).
    case fullSession(coveredSpan: ClosedRange<Double>? = nil, coveredChunkFilenames: Set<String> = [])
}

public struct OfflineRefinementResult: Sendable, Equatable {
    public let session: LoadedSession
    public let mergedAudioURL: URL?
    public let minutesId: String
    public let noteId: String
    public let refinedSegmentCount: Int
    public let speakerLabels: [String]
    public let chapters: [MeetingChapter]
    public let summaryRaw: String?

    public init(
        session: LoadedSession,
        mergedAudioURL: URL?,
        minutesId: String,
        noteId: String,
        refinedSegmentCount: Int,
        speakerLabels: [String],
        chapters: [MeetingChapter],
        summaryRaw: String?
    ) {
        self.session = session
        self.mergedAudioURL = mergedAudioURL
        self.minutesId = minutesId
        self.noteId = noteId
        self.refinedSegmentCount = refinedSegmentCount
        self.speakerLabels = speakerLabels
        self.chapters = chapters
        self.summaryRaw = summaryRaw
    }
}

/// Optional capability protocol for `TingwuTicketProviding` implementations that support
/// reporting `minutesId` immediately upon cloud submission and resuming polling for an
/// already-submitted `minutesId` without re-uploading audio.
public protocol ResumableOfflineTranscriptionProviding: TingwuTicketProviding {
    func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult

    func pollOfflineTranscription(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult
}

/// Unified provider abstraction for post-meeting offline diarization & refinement backends
/// (e.g., Qianwen/Tingwu cloud with chapters vs. self-hosted `asr-hub` local/private diarization).
public protocol OfflineRefinementProviding: Sendable {
    var isCloudEgress: Bool { get }
    var providerTag: String { get }
    var supportsResumeByMinutesId: Bool { get }

    func runOfflineRefinement(
        audioFileURL: URL,
        title: String,
        sessionId: String?,
        track: String?,
        localOnly: Bool,
        includeSummary: Bool,
        timeoutSec: Int,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult

    func pollOfflineRefinement(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult
}

public struct QianwenOfflineRefinementProvider: OfflineRefinementProviding, Sendable {
    private let ticketProvider: any TingwuTicketProviding

    public init(ticketProvider: any TingwuTicketProviding) {
        self.ticketProvider = ticketProvider
    }

    public var isCloudEgress: Bool { true }
    public var providerTag: String { "qianwen_offline" }
    public var supportsResumeByMinutesId: Bool {
        ticketProvider is any ResumableOfflineTranscriptionProviding
    }

    public func runOfflineRefinement(
        audioFileURL: URL,
        title: String,
        sessionId: String?,
        track: String?,
        localOnly: Bool,
        includeSummary: Bool,
        timeoutSec: Int,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        await onProgress?("正在提交云端离线精转（多人声纹 + 自动章节）…")
        if let resumable = ticketProvider as? any ResumableOfflineTranscriptionProviding {
            return try await resumable.runOfflineTranscription(
                audioFileURL: audioFileURL,
                title: title,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress,
                onMinutesIdSubmitted: onMinutesIdSubmitted
            )
        } else {
            let result = try await ticketProvider.runOfflineTranscription(
                audioFileURL: audioFileURL,
                title: title,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress
            )
            if !result.minutesId.isEmpty {
                await onMinutesIdSubmitted?(result.minutesId)
            }
            return result
        }
    }

    public func pollOfflineRefinement(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        guard let resumable = ticketProvider as? any ResumableOfflineTranscriptionProviding else {
            throw QianwenRecordError.invalidResponse(
                "当前离线精转通道不支持按 minutesId (\(minutesId)) 断点恢复查询"
            )
        }
        await onProgress?("正在恢复查询云端离线精转任务（\(minutesId)）…")
        return try await resumable.pollOfflineTranscription(
            minutesId: minutesId,
            includeSummary: includeSummary,
            timeoutSec: timeoutSec,
            onProgress: onProgress
        )
    }
}

public struct ASRHubOfflineRefinementProvider: OfflineRefinementProviding, Sendable {
    private let client: ASRHubClient
    private let asrProvider: String
    private let pollIntervalSeconds: TimeInterval

    public init(
        client: ASRHubClient,
        asrProvider: String = "auto",
        pollIntervalSeconds: TimeInterval = 1.5
    ) {
        self.client = client
        let cleaned = asrProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        self.asrProvider = cleaned.isEmpty ? "auto" : cleaned
        self.pollIntervalSeconds = pollIntervalSeconds
    }

    public var isCloudEgress: Bool { false }
    public var providerTag: String { "asr_hub_offline" }
    public var supportsResumeByMinutesId: Bool { false }

    public func runOfflineRefinement(
        audioFileURL: URL,
        title: String,
        sessionId: String?,
        track: String?,
        localOnly: Bool,
        includeSummary: Bool,
        timeoutSec: Int,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)?,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        await onProgress?(
            localOnly
                ? "正在提交自控 asr-hub 本地声纹离线精转（local_only）…"
                : "正在提交自控 asr-hub 声纹离线精转…"
        )
        let submission = try await client.submitDiarizationJob(
            audioFileURL: audioFileURL,
            provider: asrProvider,
            sessionId: sessionId,
            track: track,
            localOnly: localOnly,
            force: false
        )
        let status = try await client.pollDiarizationJob(
            jobId: submission.jobId,
            timeoutSeconds: TimeInterval(max(30, timeoutSec)),
            pollIntervalSeconds: pollIntervalSeconds,
            onProgress: onProgress
        )

        let rawSegments = status.segments ?? []
        let paragraphs: [QianwenOfflineParagraph] = rawSegments.enumerated().compactMap { idx, seg in
            let cleanedText = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedText.isEmpty else { return nil }
            let startMs: Int
            if let ms = seg.startMs {
                startMs = max(0, ms)
            } else if let s = seg.startS {
                startMs = max(0, Int((s * 1000.0).rounded()))
            } else {
                startMs = 0
            }
            let endMs: Int
            if let ms = seg.endMs {
                endMs = max(startMs, ms)
            } else if let s = seg.endS {
                endMs = max(startMs, Int((s * 1000.0).rounded()))
            } else {
                endMs = startMs
            }
            return QianwenOfflineParagraph(
                paragraphId: "asr_hub_\(seg.index ?? idx)",
                speakerId: seg.speakerId,
                startMs: startMs,
                endMs: endMs,
                text: cleanedText,
                originalSequence: seg.index ?? idx,
                speakerName: seg.speakerName
            )
        }

        return QianwenOfflineTranscriptionResult(
            minutesId: "",
            noteId: submission.jobId,
            paragraphs: paragraphs,
            chapters: [],
            summaryRaw: nil
        )
    }

    public func pollOfflineRefinement(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        throw QianwenRecordError.invalidResponse(
            "自控 asr-hub 离线精转不支持按千问 minutesId (\(minutesId)) 断点恢复查询"
        )
    }
}

public struct OfflineRefinementService: Sendable {
    private let store: SessionStore
    private let refinementProvider: any OfflineRefinementProviding
    private let merger: NativeAudioChunkMerger

    public init(
        store: SessionStore,
        ticketProvider: any TingwuTicketProviding,
        merger: NativeAudioChunkMerger = NativeAudioChunkMerger()
    ) {
        self.store = store
        self.refinementProvider = QianwenOfflineRefinementProvider(ticketProvider: ticketProvider)
        self.merger = merger
    }

    public init(
        store: SessionStore,
        provider: any OfflineRefinementProviding,
        merger: NativeAudioChunkMerger = NativeAudioChunkMerger()
    ) {
        self.store = store
        self.refinementProvider = provider
        self.merger = merger
    }

    /// Computes dynamic offline polling timeout from merged audio duration:
    /// `min(1800, max(240, Int(mergedDurationSec * 0.6) + 180))`.
    public static func dynamicTimeoutSeconds(forAudioDurationSec mergedDurationSec: Double) -> Int {
        let safeDuration = mergedDurationSec.isFinite ? min(86_400.0, max(0.0, mergedDurationSec)) : 0.0
        return min(1800, max(240, Int(safeDuration * 0.6) + 180))
    }

    /// Merges session local chunks natively (zero ffmpeg), uploads to Qianwen/Tingwu offline pipeline,
    /// merges diarized speakers + chapters back into `SessionStore` (preserving non-uploaded tracks,
    /// earlier dual-track `.remote` segments across mode switches, & all bookmarks),
    /// and commits atomically via `commitOfflineRefinementIfEgressAllowed`.
    /// When `resumeMinutesId` is non-empty, skips local merge/upload and directly polls that existing job.
    public func refineSession(
        sessionId: String,
        includeMeTrack: Bool = false,
        includeSummary: Bool = false,
        timeoutSec: Int? = nil,
        keepMergedAudio: Bool = false,
        audioFileOverrideURL: URL? = nil,
        resumeMinutesId: String? = nil,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)? = nil,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> OfflineRefinementResult {
        try Task.checkCancellation()
        let session = try await store.loadSession(sessionId: sessionId)

        // Hard privacy gate before merge/upload/poll (cloud egress blocked; local self-hosted asr-hub allowed with local_only=true).
        if session.metadata.aiEgressDisabled && refinementProvider.isCloudEgress {
            throw QianwenRecordError.egressDisabled
        }

        let manifestEntries = (try? await store.loadAudioChunkManifest(sessionId: sessionId)) ?? []
        let allDescriptors = NativeAudioChunkMerger.discoverChunkDescriptors(
            session: session,
            manifestEntries: manifestEntries
        )
        let hasRemoteChunks = allDescriptors.contains { $0.track == .remote }
        let hasMeChunks = allDescriptors.contains { $0.track == .me }
        let hasRemoteSegments = session.segments.contains { $0.speaker == .remote }

        let trimmedResumeId = resumeMinutesId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveResumeMinutesId = (trimmedResumeId?.isEmpty == false) ? trimmedResumeId : nil

        let resolvedSelection: NativeAudioChunkMerger.MergeTrackSelection
        if !includeMeTrack && hasRemoteChunks {
            // Covers both `.dual` and mixed-mode sessions (started `.dual`, later switched to `.micOnly`).
            resolvedSelection = .remoteOnly
        } else if includeMeTrack && hasRemoteChunks && hasMeChunks {
            resolvedSelection = .dualMixed
        } else if session.metadata.audioMode == .dual {
            resolvedSelection = includeMeTrack ? .dualMixed : .remoteOnly
        } else {
            resolvedSelection = hasMeChunks ? .micOnly : (hasRemoteChunks ? .remoteOnly : .micOnly)
        }

        var audioToUpload: URL? = nil
        var tempMergedURL: URL? = nil
        let baseOffsetSec: Double
        let mergeScope: OfflineRefinementMergeScope
        let mergedDurationSec: Double

        if effectiveResumeMinutesId != nil {
            // Resuming an existing cloud job: skip local audio merge & upload while preserving exact scope/offset.
            if let overrideURL = audioFileOverrideURL {
                baseOffsetSec = 0.0
                mergeScope = Self.fallbackMergeScope(
                    audioMode: session.metadata.audioMode,
                    includeMeTrack: includeMeTrack,
                    hasRemoteSegments: hasRemoteSegments
                )
                mergedDurationSec = await Self.probeAudioDurationSeconds(url: overrideURL)
            } else {
                let filtered: [NativeAudioChunkMerger.ChunkFileDescriptor]
                switch resolvedSelection {
                case .remoteOnly:
                    filtered = allDescriptors.filter { $0.track == .remote }
                case .micOnly:
                    filtered = allDescriptors.filter { $0.track == .me }
                case .dualMixed:
                    filtered = allDescriptors
                }

                if !filtered.isEmpty {
                    let knownStarts = filtered.compactMap(\.knownStartOffsetSec).filter { $0 >= 0 }
                    let knownEnds = filtered.compactMap(\.knownEndOffsetSec).filter { $0 >= 0 }
                    let hasTimelineOffsets = !knownStarts.isEmpty
                    let minStart = knownStarts.min()
                    let maxEnd = knownEnds.max()
                    baseOffsetSec = minStart ?? 0.0

                    let effectiveSpan: ClosedRange<Double>?
                    if hasTimelineOffsets, let minStart, let maxEnd, maxEnd >= minStart {
                        effectiveSpan = minStart...maxEnd
                    } else {
                        effectiveSpan = nil
                    }

                    let includedTracks = Set(filtered.map(\.track))
                    let includedFilenames = Set(filtered.map(\.filename))
                    mergeScope = Self.resolveMergeScope(
                        includedTracks: includedTracks,
                        hasRemoteSegments: hasRemoteSegments,
                        effectiveSpan: effectiveSpan,
                        includedChunkFilenames: includedFilenames
                    )

                    if let effectiveSpan {
                        mergedDurationSec = max(0.0, effectiveSpan.upperBound - effectiveSpan.lowerBound)
                    } else {
                        var sumDuration = 0.0
                        for item in filtered {
                            sumDuration += await Self.probeAudioDurationSeconds(url: item.url)
                        }
                        mergedDurationSec = sumDuration
                    }
                } else {
                    baseOffsetSec = 0.0
                    mergeScope = Self.fallbackMergeScope(
                        audioMode: session.metadata.audioMode,
                        includeMeTrack: includeMeTrack,
                        hasRemoteSegments: hasRemoteSegments
                    )
                    if !session.segments.isEmpty {
                        let minSeg = session.segments.map(\.startOffsetSec).min() ?? 0.0
                        let maxSeg = session.segments.map(\.endOffsetSec).max() ?? minSeg
                        mergedDurationSec = max(0.0, maxSeg - minSeg)
                    } else if let endedAt = session.metadata.endedAt {
                        mergedDurationSec = max(0.0, endedAt.timeIntervalSince(session.metadata.startedAt))
                    } else {
                        mergedDurationSec = 0.0
                    }
                }
            }
        } else if let overrideURL = audioFileOverrideURL {
            guard FileManager.default.fileExists(atPath: overrideURL.path) else {
                throw QianwenRecordError.missingAudioFile(overrideURL.path)
            }
            audioToUpload = overrideURL
            baseOffsetSec = 0.0
            mergeScope = Self.fallbackMergeScope(
                audioMode: session.metadata.audioMode,
                includeMeTrack: includeMeTrack,
                hasRemoteSegments: hasRemoteSegments
            )
            mergedDurationSec = await Self.probeAudioDurationSeconds(url: overrideURL)
        } else {
            await onProgress?("正在使用原生 AVFoundation 合并本地音频切片…")

            let targetURL: URL
            if keepMergedAudio {
                targetURL = session.directoryURL.appendingPathComponent("merged_refine.m4a")
            } else {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("mc-merge-\(sessionId)-\(UUID().uuidString).m4a")
                tempMergedURL = tmp
                targetURL = tmp
            }

            let merged = try await merger.mergeSessionChunksWithTimeline(
                session: session,
                manifestEntries: manifestEntries,
                selection: resolvedSelection,
                outputURL: targetURL
            )
            audioToUpload = merged.outputURL
            baseOffsetSec = merged.baseOffsetSec
            mergedDurationSec = merged.exportedDurationSec

            let effectiveSpan: ClosedRange<Double>? = merged.hasTimelineOffsets ? merged.coveredSpan : nil
            mergeScope = Self.resolveMergeScope(
                includedTracks: merged.includedTracks,
                hasRemoteSegments: hasRemoteSegments,
                effectiveSpan: effectiveSpan,
                includedChunkFilenames: merged.includedChunkFilenames
            )
        }

        defer {
            if let tempMergedURL {
                try? FileManager.default.removeItem(at: tempMergedURL)
            }
        }

        let dynamicTimeoutSec = Self.dynamicTimeoutSeconds(forAudioDurationSec: mergedDurationSec)
        let effectiveTimeoutSec = timeoutSec ?? dynamicTimeoutSec

        // Re-check cancellation and latest on-disk privacy flag immediately BEFORE uploading/polling.
        try Task.checkCancellation()
        let latestBeforeUpload = try await store.loadSession(sessionId: sessionId)
        if latestBeforeUpload.metadata.aiEgressDisabled && refinementProvider.isCloudEgress {
            throw QianwenRecordError.egressDisabled
        }
        let effectiveLocalOnly = latestBeforeUpload.metadata.aiEgressDisabled

        let trackHint: String
        switch resolvedSelection {
        case .remoteOnly:
            trackHint = "remote"
        case .micOnly:
            trackHint = "mic"
        case .dualMixed:
            trackHint = "default"
        }

        let offline: QianwenOfflineTranscriptionResult
        if let resumeId = effectiveResumeMinutesId {
            offline = try await refinementProvider.pollOfflineRefinement(
                minutesId: resumeId,
                includeSummary: includeSummary,
                timeoutSec: effectiveTimeoutSec,
                onProgress: onProgress
            )
        } else {
            guard let uploadURL = audioToUpload else {
                throw QianwenRecordError.noAudioChunksToMerge
            }
            offline = try await refinementProvider.runOfflineRefinement(
                audioFileURL: uploadURL,
                title: latestBeforeUpload.metadata.title,
                sessionId: sessionId,
                track: trackHint,
                localOnly: effectiveLocalOnly,
                includeSummary: includeSummary,
                timeoutSec: effectiveTimeoutSec,
                onMinutesIdSubmitted: onMinutesIdSubmitted,
                onProgress: onProgress
            )
        }

        try Task.checkCancellation()

        // Shift returned paragraph & chapter timestamps back into session coordinates via `baseOffsetSec`.
        let baseOffsetMs = max(0, Int((baseOffsetSec * 1000.0).rounded()))
        let shiftedParagraphs: [QianwenOfflineParagraph] = offline.paragraphs.map { p in
            QianwenOfflineParagraph(
                paragraphId: p.paragraphId,
                speakerId: p.speakerId,
                startMs: p.startMs + baseOffsetMs,
                endMs: p.endMs + baseOffsetMs,
                text: p.text,
                originalSequence: p.originalSequence,
                speakerName: p.speakerName
            )
        }
        let shiftedChapters: [MeetingChapter] = offline.chapters.map { ch in
            MeetingChapter(
                id: ch.id,
                startMs: ch.startMs + baseOffsetMs,
                endMs: ch.endMs + baseOffsetMs,
                headline: ch.headline,
                summary: ch.summary
            )
        }

        let latestBeforeCommit = try await store.loadSession(sessionId: sessionId)
        let now = Date()
        let mergedSegments = Self.mergeOfflineParagraphs(
            shiftedParagraphs,
            existingSegments: latestBeforeCommit.segments,
            recordingMode: latestBeforeCommit.metadata.audioMode,
            includeMeTrack: includeMeTrack,
            scope: mergeScope,
            refinedAt: now,
            providerTag: refinementProvider.providerTag
        )

        // Atomic privacy-guarded commit: reloads latest meta.json inside SessionStore actor,
        // rejects cloud egress (or non-local_only jobs) if aiEgressDisabled is ON, and allows
        // self-hosted local_only asr-hub refinement to commit cleanly under privacy mode.
        let allowWhenEgressDisabled = !refinementProvider.isCloudEgress && effectiveLocalOnly
        var savedSession = try await store.commitOfflineRefinementIfEgressAllowed(
            sessionId: sessionId,
            segments: mergedSegments,
            chapters: shiftedChapters,
            refinedAt: now,
            allowWhenEgressDisabled: allowWhenEgressDisabled
        )
        if savedSession.metadata.pendingRefinementMinutesId != nil {
            var latestMeta = (try? await store.loadSession(sessionId: sessionId).metadata) ?? savedSession.metadata
            if latestMeta.pendingRefinementMinutesId != nil {
                latestMeta.pendingRefinementMinutesId = nil
                try? await store.updateSessionMetadata(latestMeta)
            }
            var updatedMeta = savedSession.metadata
            updatedMeta.pendingRefinementMinutesId = nil
            savedSession = LoadedSession(
                metadata: updatedMeta,
                segments: savedSession.segments,
                bookmarks: savedSession.bookmarks,
                directoryURL: savedSession.directoryURL
            )
        }

        var distinctLabels: [String] = []
        var seenLabels: Set<String> = []
        for seg in mergedSegments where seg.isVisibleInTranscript {
            let name = seg.effectiveSpeakerDisplayName
            if seenLabels.insert(name).inserted {
                distinctLabels.append(name)
            }
        }

        return OfflineRefinementResult(
            session: savedSession,
            mergedAudioURL: keepMergedAudio ? audioToUpload : nil,
            minutesId: offline.minutesId,
            noteId: offline.noteId,
            refinedSegmentCount: shiftedParagraphs.count,
            speakerLabels: distinctLabels,
            chapters: shiftedChapters,
            summaryRaw: offline.summaryRaw
        )
    }

    private static func fallbackMergeScope(
        audioMode: RecordingMode,
        includeMeTrack: Bool,
        hasRemoteSegments: Bool
    ) -> OfflineRefinementMergeScope {
        switch audioMode {
        case .dual:
            return includeMeTrack ? .fullSession() : .remoteTrack()
        case .micOnly:
            // Never wipe earlier `.remote` segments in mixed-mode sessions.
            return hasRemoteSegments ? .meTrack() : .fullSession()
        }
    }

    private static func resolveMergeScope(
        includedTracks: Set<SpeakerTrack>,
        hasRemoteSegments: Bool,
        effectiveSpan: ClosedRange<Double>?,
        includedChunkFilenames: Set<String>
    ) -> OfflineRefinementMergeScope {
        if includedTracks == [.remote] {
            return .remoteTrack(
                coveredSpan: effectiveSpan,
                coveredChunkFilenames: includedChunkFilenames
            )
        } else if includedTracks == [.me] {
            if hasRemoteSegments {
                return .meTrack(
                    coveredSpan: effectiveSpan,
                    coveredChunkFilenames: includedChunkFilenames
                )
            } else {
                return .fullSession(
                    coveredSpan: effectiveSpan,
                    coveredChunkFilenames: includedChunkFilenames
                )
            }
        } else {
            return .fullSession(
                coveredSpan: effectiveSpan,
                coveredChunkFilenames: includedChunkFilenames
            )
        }
    }

    private static func probeAudioDurationSeconds(url: URL) async -> Double {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0.0 }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0.0 }
        let secs = CMTimeGetSeconds(duration)
        return (secs.isFinite && secs > 0) ? secs : 0.0
    }

    // MARK: - Deterministic Timeline Merge

    public static func mergeOfflineParagraphs(
        _ paragraphs: [QianwenOfflineParagraph],
        existingSegments: [TranscriptSegment],
        recordingMode: RecordingMode,
        includeMeTrack: Bool = false,
        scope: OfflineRefinementMergeScope? = nil,
        refinedAt: Date = Date(),
        providerTag: String = "qianwen_offline"
    ) -> [TranscriptSegment] {
        let resolvedScope: OfflineRefinementMergeScope
        if let scope {
            resolvedScope = scope
        } else if recordingMode == .dual && !includeMeTrack {
            resolvedScope = .remoteTrack()
        } else if recordingMode == .micOnly && existingSegments.contains(where: { $0.speaker == .remote }) {
            // Safe fallback for mixed-mode sessions: never wipe existing `.remote` segments.
            resolvedScope = .meTrack()
        } else {
            resolvedScope = .fullSession()
        }

        var combined: [TranscriptSegment] = []

        switch resolvedScope {
        case .remoteTrack(let coveredSpan, let coveredFilenames):
            // Preserve 100% of `.me` segments and any `.remote` segments outside the uploaded span.
            for seg in existingSegments {
                if seg.speaker != .remote {
                    combined.append(seg)
                } else if !isSegmentCovered(seg, coveredSpan: coveredSpan, coveredFilenames: coveredFilenames) {
                    combined.append(seg)
                }
            }

            // Insert globally diarized `对方·发言人N` segments for the refined `.remote` track.
            for (idx, p) in paragraphs.enumerated() {
                let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let startSec = Double(p.startMs) / 1000.0
                let endSec = max(startSec, Double(p.endMs) / 1000.0)
                let label = TranscriptSegment.formatDiarizedSpeakerLabel(
                    rawSpeakerId: p.speakerId,
                    speakerName: p.speakerName,
                    track: .remote,
                    recordingMode: .dual
                )
                combined.append(TranscriptSegment(
                    chunkId: String(format: "offline_%05d_remote", idx + 1),
                    sequence: idx + 1,
                    speaker: .remote,
                    startOffsetSec: startSec,
                    endOffsetSec: endSec,
                    audioFile: "",
                    status: .done,
                    text: text,
                    provider: providerTag,
                    attempts: 1,
                    echoSuppressed: false,
                    errorMessage: nil,
                    updatedAt: refinedAt,
                    speakerLabel: label
                ))
            }

        case .meTrack(let coveredSpan, let coveredFilenames):
            // Strictly preserve 100% of existing `.remote` segments and any non-covered `.me` segments.
            for seg in existingSegments {
                if seg.speaker != .me {
                    combined.append(seg)
                } else if !isSegmentCovered(seg, coveredSpan: coveredSpan, coveredFilenames: coveredFilenames) {
                    combined.append(seg)
                }
            }

            for (idx, p) in paragraphs.enumerated() {
                let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let startSec = Double(p.startMs) / 1000.0
                let endSec = max(startSec, Double(p.endMs) / 1000.0)
                let label = TranscriptSegment.formatDiarizedSpeakerLabel(
                    rawSpeakerId: p.speakerId,
                    speakerName: p.speakerName,
                    track: .me,
                    recordingMode: .micOnly
                )
                combined.append(TranscriptSegment(
                    chunkId: String(format: "offline_%05d_mic", idx + 1),
                    sequence: idx + 1,
                    speaker: .me,
                    startOffsetSec: startSec,
                    endOffsetSec: endSec,
                    audioFile: "",
                    status: .done,
                    text: text,
                    provider: providerTag,
                    attempts: 1,
                    echoSuppressed: false,
                    errorMessage: nil,
                    updatedAt: refinedAt,
                    speakerLabel: label
                ))
            }

        case .fullSession(let coveredSpan, let coveredFilenames):
            // Preserve any segments outside `coveredSpan` when partial timeline coverage is known.
            if coveredSpan != nil || !coveredFilenames.isEmpty {
                for seg in existingSegments {
                    if !isSegmentCovered(seg, coveredSpan: coveredSpan, coveredFilenames: coveredFilenames) {
                        combined.append(seg)
                    }
                }
            }

            let trackForMode: SpeakerTrack = (recordingMode == .micOnly) ? .me : .remote
            let suffix = (recordingMode == .micOnly) ? "mic" : "mixed"
            for (idx, p) in paragraphs.enumerated() {
                let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let startSec = Double(p.startMs) / 1000.0
                let endSec = max(startSec, Double(p.endMs) / 1000.0)
                let label = TranscriptSegment.formatDiarizedSpeakerLabel(
                    rawSpeakerId: p.speakerId,
                    speakerName: p.speakerName,
                    track: trackForMode,
                    recordingMode: .micOnly
                )
                combined.append(TranscriptSegment(
                    chunkId: String(format: "offline_%05d_%@", idx + 1, suffix),
                    sequence: idx + 1,
                    speaker: trackForMode,
                    startOffsetSec: startSec,
                    endOffsetSec: endSec,
                    audioFile: "",
                    status: .done,
                    text: text,
                    provider: providerTag,
                    attempts: 1,
                    echoSuppressed: false,
                    errorMessage: nil,
                    updatedAt: refinedAt,
                    speakerLabel: label
                ))
            }
        }

        combined.sort { lhs, rhs in
            if abs(lhs.startOffsetSec - rhs.startOffsetSec) > 0.001 {
                return lhs.startOffsetSec < rhs.startOffsetSec
            }
            if abs(lhs.endOffsetSec - rhs.endOffsetSec) > 0.001 {
                return lhs.endOffsetSec < rhs.endOffsetSec
            }
            return lhs.chunkId < rhs.chunkId
        }

        // Re-assign monotonic chronological sequence numbers while preserving chunkIds & speaker labels.
        return combined.enumerated().map { idx, seg in
            TranscriptSegment(
                chunkId: seg.chunkId,
                sequence: idx + 1,
                speaker: seg.speaker,
                startOffsetSec: seg.startOffsetSec,
                endOffsetSec: seg.endOffsetSec,
                audioFile: seg.audioFile,
                status: seg.status,
                text: seg.text,
                provider: seg.provider,
                attempts: seg.attempts,
                echoSuppressed: seg.echoSuppressed,
                errorMessage: seg.errorMessage,
                updatedAt: seg.updatedAt,
                speakerLabel: seg.speakerLabel
            )
        }
    }

    private static func isSegmentCovered(
        _ segment: TranscriptSegment,
        coveredSpan: ClosedRange<Double>?,
        coveredFilenames: Set<String>
    ) -> Bool {
        if coveredSpan == nil && coveredFilenames.isEmpty {
            return true
        }
        if !segment.audioFile.isEmpty {
            let name = URL(fileURLWithPath: segment.audioFile).lastPathComponent
            if coveredFilenames.contains(name) {
                return true
            }
        }
        if let span = coveredSpan {
            let tolerance = 0.5
            let expandedLower = span.lowerBound - tolerance
            let expandedUpper = span.upperBound + tolerance
            return segment.endOffsetSec >= expandedLower && segment.startOffsetSec <= expandedUpper
        }
        return false
    }
}
