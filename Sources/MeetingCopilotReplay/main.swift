import AVFoundation
import Darwin
import Foundation
import MeetingCopilotCore

// MARK: - CLI Options

struct ReplayOptions {
    var audioPath: String?
    var referencePath: String?
    var startSeconds: Double = 0.0
    var maxSeconds: Double?
    var glossaryPath: String?
    var maxCautionsPerRound: Int = 1
    var scriptedSidebarJSONPath: String?
    var runVADBacktest: Bool = false
    var runTingwuLive: Bool = false
    var runSidebarReplay: Bool = false
    var runSummaryReplay: Bool = false
    var runStressTest2h: Bool = false
    var runLongMeetingBench: Bool = false
    var cleanupTicket: Bool = false
    var joinURLOverride: String?
    var realtimePace: Double = 1.0
    var scenario: ScenarioProfile = .techReview
    var openAIBaseURL: String?
    var openAIModel: String?
    var openAIAPIKey: String?
    var allowInsecureHTTP: Bool = false
    var localCLIAgent: TerminalAgentKind?
    var localCLIModel: String?
    var localCLITimeoutSeconds: Double = 120
    var jsonOutput: Bool = false
    var jsonOutPath: String?
    var cardsOutPath: String?
    var summaryOutPath: String?
}

func printUsage() {
    print("""
    Usage: meeting-copilot-replay [options]

    Real-audio backtest & replay CLI for MeetingCopilotCore (VAD / Tingwu Live WS / SidebarInsightEngine / PostMeetingSummarizer).

    Options:
      --audio <path>                  Local audio file (.mp3/.m4a/.wav) decoded natively via AVAudioFile -> 16kHz Mono PCM
      --reference <audio_get>         Ground-truth Qianwen/Tingwu offline audio_get.json for coverage & replay metrics
      --start-seconds <N>             Optional start offset in seconds (non-negative, default: 0.0) for time-window slicing
      --max-seconds <N>               Optional window duration cap in seconds (e.g. 60 for fast smoke runs)
      --glossary <path>               UTF-8 domain glossary / ASR homophone correction file for sidebar & summary replay
      --max-cautions-per-round <1..3> Max slow-lane caution cards emitted per round (default: 1)
      --vad-backtest                  Run real EnergyVADChunker and report chunk duration, hard-cut %, RMS & coverage stats
      --tingwu-live                   Replay decoded PCM live through TingwuRealtimeClient (opencli ticket or --join-url)
      --join-url <wss://...>          Optional explicit Tingwu WS URL (skips opencli ticket minting)
      --pace <factor>                 Realtime replay speed factor for --tingwu-live (default: 1.0; e.g. 1.0 = 1x realtime)
      --cleanup                       Auto-delete test cloud ticket after --tingwu-live finishes
      --sidebar-replay                Replay --reference paragraphs chronologically through SidebarInsightEngine
      --scripted-sidebar-json <path>  Replay recorded per-round LLM JSON responses through the real SidebarInsightEngine
      --cards-out <path>              Write standalone Markdown card-timeline report (metrics + side-by-side table)
      --summary-replay                Run real PostMeetingSummarizer on --reference paragraphs (and emitted sidebar cards)
      --summary-out <path>            Write full generated post-meeting summary Markdown to file
      --stress-test-2h                Run synthetic 2-hour meeting stability benchmark (2,400 segments, 40 bookmarks, 24 concurrent searches)
      --long-meeting-bench            Run long-meeting stability benchmark on real --reference recording (plus optional --audio VAD)
      --scenario <profile>            Scenario profile: tech_review|interview|one_on_one|offline
      --openai-base-url <url>         Optional OpenAI-compatible base URL for real LLM sidebar / summary replay
      --openai-model <model>          Optional model name for real LLM sidebar / summary replay
      --openai-api-key <key>          Optional API key (falls back to OPENAI_API_KEY env; never printed)
      --allow-insecure-http           Allow non-loopback http:// for --openai-base-url
      --local-cli <agent>             Local CLI engine for sidebar / summary replay: codex|claude|gemini|agy
      --local-cli-model <model>       Optional model override for --local-cli
      --local-cli-timeout <sec>       Optional timeout in seconds for --local-cli (positive, default: 120)
      --json                          Emit structured JSON to stdout (and human-readable Markdown to stderr)
      --json-out <path>               Write structured JSON report to file while printing Markdown to stdout
      -h, --help                      Show this help message
    """)
}

func parseArgs(_ rawArgs: [String]) -> ReplayOptions {
    var opts = ReplayOptions()
    var i = 0
    while i < rawArgs.count {
        let arg = rawArgs[i]
        func requireValue(_ flag: String) -> String {
            guard i + 1 < rawArgs.count else {
                fputs("Error: \(flag) requires a value\n", stderr)
                Darwin.exit(2)
            }
            i += 2
            return rawArgs[i - 1]
        }
        switch arg {
        case "--audio":
            opts.audioPath = requireValue(arg)
        case "--reference":
            opts.referencePath = requireValue(arg)
        case "--start-seconds":
            let v = requireValue(arg)
            guard let num = Double(v), num.isFinite, num >= 0 else {
                fputs("Error: --start-seconds must be a non-negative number\n", stderr)
                Darwin.exit(2)
            }
            opts.startSeconds = num
        case "--max-seconds":
            let v = requireValue(arg)
            guard let num = Double(v), num.isFinite, num > 0 else {
                fputs("Error: --max-seconds must be a positive number\n", stderr)
                Darwin.exit(2)
            }
            opts.maxSeconds = num
        case "--glossary":
            opts.glossaryPath = requireValue(arg)
        case "--max-cautions-per-round":
            let v = requireValue(arg)
            guard let num = Int(v), (1...3).contains(num) else {
                fputs("Error: --max-cautions-per-round must be an integer between 1 and 3\n", stderr)
                Darwin.exit(2)
            }
            opts.maxCautionsPerRound = num
        case "--scripted-sidebar-json":
            opts.scriptedSidebarJSONPath = requireValue(arg)
        case "--vad-backtest":
            opts.runVADBacktest = true
            i += 1
        case "--tingwu-live":
            opts.runTingwuLive = true
            i += 1
        case "--sidebar-replay":
            opts.runSidebarReplay = true
            i += 1
        case "--summary-replay":
            opts.runSummaryReplay = true
            i += 1
        case "--stress-test-2h":
            opts.runStressTest2h = true
            i += 1
        case "--long-meeting-bench":
            opts.runLongMeetingBench = true
            i += 1
        case "--cleanup":
            opts.cleanupTicket = true
            i += 1
        case "--join-url":
            opts.joinURLOverride = requireValue(arg)
        case "--pace":
            let v = requireValue(arg)
            guard let num = Double(v), num.isFinite, num >= 0 else {
                fputs("Error: --pace must be >= 0\n", stderr)
                Darwin.exit(2)
            }
            opts.realtimePace = num
        case "--scenario":
            let v = requireValue(arg)
            guard let profile = ScenarioProfile(rawValue: v) else {
                fputs("Error: invalid --scenario '\(v)'\n", stderr)
                Darwin.exit(2)
            }
            opts.scenario = profile
        case "--openai-base-url":
            opts.openAIBaseURL = requireValue(arg)
        case "--openai-model":
            opts.openAIModel = requireValue(arg)
        case "--openai-api-key":
            opts.openAIAPIKey = requireValue(arg)
        case "--allow-insecure-http":
            opts.allowInsecureHTTP = true
            i += 1
        case "--local-cli":
            let v = requireValue(arg).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let agent = TerminalAgentKind(rawValue: v) else {
                fputs("Error: invalid --local-cli '\(v)' (expected one of: codex, claude, gemini, agy)\n", stderr)
                Darwin.exit(2)
            }
            opts.localCLIAgent = agent
        case "--local-cli-model":
            let v = requireValue(arg).trimmingCharacters(in: .whitespacesAndNewlines)
            opts.localCLIModel = v.isEmpty ? nil : v
        case "--local-cli-timeout":
            let v = requireValue(arg)
            guard let num = Double(v), num.isFinite, num > 0 else {
                fputs("Error: --local-cli-timeout must be a positive number\n", stderr)
                Darwin.exit(2)
            }
            opts.localCLITimeoutSeconds = num
        case "--json":
            opts.jsonOutput = true
            i += 1
        case "--json-out":
            opts.jsonOutPath = requireValue(arg)
        case "--cards-out":
            opts.cardsOutPath = requireValue(arg)
        case "--summary-out":
            opts.summaryOutPath = requireValue(arg)
        case "-h", "--help":
            printUsage()
            Darwin.exit(0)
        default:
            fputs("Warning: ignoring unknown argument '\(arg)'\n", stderr)
            i += 1
        }
    }
    if opts.localCLIAgent != nil, opts.openAIBaseURL != nil {
        fputs("Error: --local-cli and --openai-base-url cannot be used together; choose only one LLM backend.\n", stderr)
        Darwin.exit(2)
    }
    if opts.runStressTest2h && opts.runLongMeetingBench {
        fputs("Error: --stress-test-2h and --long-meeting-bench cannot be used together; choose only one benchmark mode.\n", stderr)
        Darwin.exit(2)
    }
    return opts
}

// MARK: - Report Structs

struct VADBacktestReport: Codable, Sendable {
    let audioDurationSec: Double
    let chunkCount: Int
    let minChunkDurationSec: Double
    let medianChunkDurationSec: Double
    let p95ChunkDurationSec: Double
    let maxChunkDurationSec: Double
    let hardCutCount: Int
    let hardCutPercent: Double
    let overallRMS: Double
    let medianFrameRMS: Double
    let maxFrameRMS: Double
    let finalNoiseFloorRMS: Double
    let finalSpeechThresholdRMS: Double
    let referenceParagraphCount: Int?
    let referenceSpeechCoveragePercent: Double?
    let referenceParagraphHitRatePercent: Double?
}

struct TingwuLiveReplayReport: Codable, Sendable {
    let audioDurationSec: Double
    let handshakeMs: Double
    let firstIntermediateTokenMs: Double?
    let intermediateEventCount: Int
    let sentenceEndCount: Int
    let detectedSpeakers: [String]
    let totalTranscriptChars: Int
    let referenceBigramDiceSimilarity: Double?
    let referenceCharF1Similarity: Double?
    let ticketMinutesId: String?
    let ticketCleanedUp: Bool
    let errorMessage: String?
}

struct ReplayedCardRecord: Codable, Sendable {
    let round: Int
    let simOffsetSec: Double
    let simTime: String
    let lane: String
    let kind: String
    let priority: String?
    let term: String?
    let title: String
    let body: String
    let anchorSequences: [Int]
    let anchorTime: String
    let anchorExcerpt: String
    let source: String
}

struct SidebarReplayReport: Codable, Sendable {
    let backendMode: String
    let scenario: String
    let maxCautionsPerRound: Int
    let glossaryChars: Int
    let simulatedDurationSec: Double
    let paragraphCount: Int
    let fastLaneTriggers: Int
    let slowLaneTriggers: Int
    let conceptCardCount: Int
    let extensionCardCount: Int
    let cautionCardCount: Int
    let p0CautionCount: Int
    let p1CautionCount: Int
    let totalCardsEmitted: Int
    let rawDraftsProduced: Int
    let deduplicatedDraftCount: Int
    let cappedDraftCount: Int
    let quietGateRounds: Int
    let emittingRounds: Int
    let fastLatencyP50Sec: Double?
    let fastLatencyP95Sec: Double?
    let slowLatencyP50Sec: Double?
    let slowLatencyP95Sec: Double?
    let emittedCards: [ReplayedCardRecord]
}

struct SummaryReplayReport: Codable, Sendable {
    let backendMode: String
    let scenario: String
    let transcriptChars: Int
    let chunkCount: Int
    let injectedCardCount: Int
    let glossaryChars: Int
    let summaryChars: Int
    let timestampCitationCount: Int
    let summaryOutPath: String?
    let summaryPreview: String
}

struct LongMeetingBenchReport: Codable, Sendable {
    let mode: String
    let meetingDurationSec: Double
    let segmentCount: Int
    let bookmarkCount: Int
    let totalIngestMs: Double
    let appendP50Ms: Double
    let appendP95Ms: Double
    let appendMaxMs: Double
    let finalMarkdownFlushMs: Double
    let concurrentSearchCount: Int
    let searchP50Ms: Double
    let searchP95Ms: Double
    let transcriptMarkdownBytes: Int
    let verifiedSegmentCount: Int
    let peakResidentMB: Double
    let passedIntegrityCheck: Bool
    let vadAudioDurationSec: Double?
    let vadChunkCount: Int?
    let vadElapsedMs: Double?

    init(
        mode: String,
        meetingDurationSec: Double,
        segmentCount: Int,
        bookmarkCount: Int,
        totalIngestMs: Double,
        appendP50Ms: Double,
        appendP95Ms: Double,
        appendMaxMs: Double,
        finalMarkdownFlushMs: Double,
        concurrentSearchCount: Int,
        searchP50Ms: Double,
        searchP95Ms: Double,
        transcriptMarkdownBytes: Int,
        verifiedSegmentCount: Int,
        peakResidentMB: Double,
        passedIntegrityCheck: Bool,
        vadAudioDurationSec: Double? = nil,
        vadChunkCount: Int? = nil,
        vadElapsedMs: Double? = nil
    ) {
        self.mode = mode
        self.meetingDurationSec = meetingDurationSec
        self.segmentCount = segmentCount
        self.bookmarkCount = bookmarkCount
        self.totalIngestMs = totalIngestMs
        self.appendP50Ms = appendP50Ms
        self.appendP95Ms = appendP95Ms
        self.appendMaxMs = appendMaxMs
        self.finalMarkdownFlushMs = finalMarkdownFlushMs
        self.concurrentSearchCount = concurrentSearchCount
        self.searchP50Ms = searchP50Ms
        self.searchP95Ms = searchP95Ms
        self.transcriptMarkdownBytes = transcriptMarkdownBytes
        self.verifiedSegmentCount = verifiedSegmentCount
        self.peakResidentMB = peakResidentMB
        self.passedIntegrityCheck = passedIntegrityCheck
        self.vadAudioDurationSec = vadAudioDurationSec
        self.vadChunkCount = vadChunkCount
        self.vadElapsedMs = vadElapsedMs
    }
}

struct FullReplayReport: Codable, Sendable {
    let generatedAt: String
    let audioPath: String?
    let referencePath: String?
    let startSeconds: Double?
    let maxSeconds: Double?
    let glossaryPath: String?
    var vadBacktest: VADBacktestReport?
    var tingwuLive: TingwuLiveReplayReport?
    var sidebarReplay: SidebarReplayReport?
    var summaryReplay: SummaryReplayReport?
    var longMeetingBench: LongMeetingBenchReport?
}

// MARK: - Audio Decoding (Native AVAudioFile -> 16 kHz Mono Float32)

func expandTilde(_ path: String) -> String {
    (path as NSString).expandingTildeInPath
}

let replaySessionStartedAt = Date(timeIntervalSince1970: 1_765_464_600)

func decodeAudioTo16kMono(url: URL, startSeconds: Double = 0.0, maxSeconds: Double?) throws -> [Float] {
    let audioFile = try AVAudioFile(forReading: url)
    let format = audioFile.processingFormat
    let srcSampleRate = format.sampleRate
    let channels = Int(format.channelCount)
    guard srcSampleRate > 0, channels > 0 else {
        throw NSError(domain: "MeetingCopilotReplay", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
    }

    let totalLength = audioFile.length
    if startSeconds > 0 {
        let requestedFrame = AVAudioFramePosition((startSeconds * srcSampleRate).rounded())
        if totalLength > 0 {
            let clamped = min(totalLength, max(0, requestedFrame))
            if clamped >= totalLength {
                return []
            }
            audioFile.framePosition = clamped
        } else if requestedFrame > 0 {
            audioFile.framePosition = requestedFrame
        }
    }

    let targetRate = 16_000.0
    let maxTargetSamples: Int? = maxSeconds.map { max(1, Int(($0 * targetRate).rounded())) }
    var resampler = StatefulAudioResampler(targetSampleRate: targetRate)
    var result: [Float] = []
    if let cap = maxTargetSamples {
        result.reserveCapacity(cap)
    }

    let readFrames: AVAudioFrameCount = 4096
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: readFrames) else {
        throw NSError(domain: "MeetingCopilotReplay", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate AVAudioPCMBuffer"])
    }

    while true {
        if let cap = maxTargetSamples, result.count >= cap {
            break
        }
        let remaining = totalLength - audioFile.framePosition
        if totalLength > 0 && remaining <= 0 {
            break
        }
        let toRead: AVAudioFrameCount = totalLength > 0
            ? AVAudioFrameCount(min(Int64(readFrames), remaining))
            : readFrames
        guard toRead > 0 else { break }

        buffer.frameLength = 0
        do {
            try audioFile.read(into: buffer, frameCount: toRead)
        } catch {
            // CoreAudio MP3 decoders can throw kAudioFileEndOfFileError / _GenericObjCError(0) on final VBR frames.
            if !result.isEmpty {
                break
            }
            throw error
        }
        let frameCount = Int(buffer.frameLength)
        if frameCount == 0 {
            break
        }
        guard let channelData = buffer.floatChannelData else { break }

        var nonInterleaved = [Float](repeating: 0, count: frameCount * channels)
        for ch in 0..<channels {
            let ptr = channelData[ch]
            let offset = ch * frameCount
            for idx in 0..<frameCount {
                nonInterleaved[offset + idx] = ptr[idx]
            }
        }

        let chunk16k = resampler.toTargetMono(
            samples: nonInterleaved,
            sourceSampleRate: srcSampleRate,
            channelCount: channels,
            isInterleaved: false
        )
        result.append(contentsOf: chunk16k)
    }

    if let cap = maxTargetSamples, result.count > cap {
        result.removeSubrange(cap..<result.count)
    }
    return result
}

struct IndexedReferenceParagraph: Sendable {
    let originalSequence: Int
    let paragraph: QianwenOfflineParagraph
}

func loadReferenceParagraphs(
    path: String,
    startSeconds: Double = 0.0,
    maxSeconds: Double?
) throws -> [IndexedReferenceParagraph] {
    let url = URL(fileURLWithPath: expandTilde(path))
    let data = try Data(contentsOf: url)
    let clampedStartSec = max(0.0, startSeconds)
    let minStartMs: Int? = clampedStartSec > 0 ? Int((clampedStartSec * 1000.0).rounded()) : nil
    let maxEndMs: Int? = maxSeconds.map { Int(((clampedStartSec + $0) * 1000.0).rounded()) }
    let parsed = try QianwenOfflineParser.parseAudioGet(
        data: data,
        minStartMs: minStartMs,
        maxEndMs: maxEndMs
    ).paragraphs
    return parsed.enumerated().map { idx, p in
        IndexedReferenceParagraph(
            originalSequence: p.originalSequence ?? (idx + 1),
            paragraph: p
        )
    }
}

func shiftReferenceParagraphs(
    _ paragraphs: [QianwenOfflineParagraph],
    byMinusSeconds offsetSeconds: Double
) -> [QianwenOfflineParagraph] {
    let shiftMs = max(0, Int((offsetSeconds * 1000.0).rounded()))
    guard shiftMs > 0 else { return paragraphs }
    return paragraphs.compactMap { p in
        let shiftedEnd = p.endMs - shiftMs
        guard shiftedEnd > 0 else { return nil }
        let shiftedStart = max(0, p.startMs - shiftMs)
        return QianwenOfflineParagraph(
            paragraphId: p.paragraphId,
            speakerId: p.speakerId,
            startMs: shiftedStart,
            endMs: max(shiftedStart, shiftedEnd),
            text: p.text,
            originalSequence: p.originalSequence
        )
    }
}

func loadGlossary(path: String) throws -> String {
    let expanded = expandTilde(path)
    let url = URL(fileURLWithPath: expanded)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
        throw NSError(
            domain: "MeetingCopilotReplay",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Glossary file not found or is a directory: \(expanded)"]
        )
    }
    do {
        return try String(contentsOf: url, encoding: .utf8)
    } catch {
        throw NSError(
            domain: "MeetingCopilotReplay",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Failed to read UTF-8 glossary file '\(expanded)': \(error.localizedDescription)"]
        )
    }
}

// MARK: - Math & Metrics Helpers

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    if sorted.count == 1 { return sorted[0] }
    let clamped = max(0.0, min(1.0, p))
    let pos = clamped * Double(sorted.count - 1)
    let low = Int(floor(pos))
    let high = min(sorted.count - 1, low + 1)
    let frac = pos - Double(low)
    return sorted[low] * (1.0 - frac) + sorted[high] * frac
}

func mergeIntervals(_ raw: [(Double, Double)]) -> [(Double, Double)] {
    let valid = raw
        .filter { $0.1 > $0.0 }
        .sorted { lhs, rhs in
            if abs(lhs.0 - rhs.0) > 1e-6 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
    guard var current = valid.first else { return [] }
    var merged: [(Double, Double)] = []
    for next in valid.dropFirst() {
        if next.0 <= current.1 {
            current.1 = max(current.1, next.1)
        } else {
            merged.append(current)
            current = next
        }
    }
    merged.append(current)
    return merged
}

func totalDuration(_ intervals: [(Double, Double)]) -> Double {
    intervals.reduce(0.0) { $0 + max(0.0, $1.1 - $1.0) }
}

func intersectionDuration(_ a: [(Double, Double)], _ b: [(Double, Double)]) -> Double {
    var i = 0
    var j = 0
    var sum = 0.0
    while i < a.count && j < b.count {
        let start = max(a[i].0, b[j].0)
        let end = min(a[i].1, b[j].1)
        if end > start {
            sum += (end - start)
        }
        if a[i].1 < b[j].1 {
            i += 1
        } else {
            j += 1
        }
    }
    return sum
}

func characterOverlapF1(_ a: String, _ b: String) -> Double {
    let normA = EchoGuard.normalize(a)
    let normB = EchoGuard.normalize(b)
    guard !normA.isEmpty, !normB.isEmpty else { return 0.0 }
    var countsA: [Character: Int] = [:]
    for ch in normA { countsA[ch, default: 0] += 1 }
    var countsB: [Character: Int] = [:]
    for ch in normB { countsB[ch, default: 0] += 1 }

    var overlap = 0
    for (ch, cA) in countsA {
        if let cB = countsB[ch] {
            overlap += min(cA, cB)
        }
    }
    return (2.0 * Double(overlap)) / Double(normA.count + normB.count)
}

func round2(_ v: Double) -> Double {
    (v * 100.0).rounded() / 100.0
}

// MARK: - Mode 1: Real EnergyVADChunker Backtest

func runVADBacktest(samples: [Float], referenceParagraphs: [QianwenOfflineParagraph]?) -> VADBacktestReport {
    let config = EnergyVADConfiguration()
    var chunker = EnergyVADChunker(track: .remote, config: config)
    let frameSize = config.frameSampleCount
    var chunks: [VADChunkOutput] = []
    var frameRMSValues: [Double] = []
    frameRMSValues.reserveCapacity(samples.count / max(1, frameSize))

    var idx = 0
    while idx < samples.count {
        let end = min(samples.count, idx + frameSize)
        let slice = Array(samples[idx..<end])
        frameRMSValues.append(Double(AudioResampler.computeRMS(slice)))
        chunks.append(contentsOf: chunker.append(samples: slice))
        idx = end
    }
    if let tail = chunker.flush() {
        chunks.append(tail)
    }

    let audioDurationSec = Double(samples.count) / config.sampleRate
    let durations = chunks.map(\.durationSec).sorted()
    let hardCutCount = chunks.filter { $0.durationSec >= config.maxChunkDurationSec - 0.05 }.count
    let hardCutPercent = chunks.isEmpty ? 0.0 : (Double(hardCutCount) * 100.0 / Double(chunks.count))

    let overallRMS = Double(AudioResampler.computeRMS(samples))
    let sortedRMS = frameRMSValues.sorted()

    var refCount: Int? = nil
    var coveragePct: Double? = nil
    var hitRatePct: Double? = nil

    if let ref = referenceParagraphs, !ref.isEmpty {
        refCount = ref.count
        let vadIntervals = mergeIntervals(chunks.map { ($0.startOffsetSec, $0.endOffsetSec) })
        let refIntervals = mergeIntervals(ref.map { (Double($0.startMs) / 1000.0, Double($0.endMs) / 1000.0) })
        let refTotal = totalDuration(refIntervals)
        if refTotal > 0 {
            let covered = intersectionDuration(vadIntervals, refIntervals)
            coveragePct = round2((covered / refTotal) * 100.0)
        } else {
            coveragePct = 0.0
        }

        var hitCount = 0
        for p in ref {
            let s = Double(p.startMs) / 1000.0
            let e = max(s + 0.1, Double(p.endMs) / 1000.0)
            let pDur = e - s
            let inter = intersectionDuration(vadIntervals, [(s, e)])
            if inter / pDur >= 0.5 {
                hitCount += 1
            }
        }
        hitRatePct = round2(Double(hitCount) * 100.0 / Double(ref.count))
    }

    return VADBacktestReport(
        audioDurationSec: round2(audioDurationSec),
        chunkCount: chunks.count,
        minChunkDurationSec: round2(durations.first ?? 0),
        medianChunkDurationSec: round2(percentile(durations, 0.50)),
        p95ChunkDurationSec: round2(percentile(durations, 0.95)),
        maxChunkDurationSec: round2(durations.last ?? 0),
        hardCutCount: hardCutCount,
        hardCutPercent: round2(hardCutPercent),
        overallRMS: (overallRMS * 100_000).rounded() / 100_000,
        medianFrameRMS: (percentile(sortedRMS, 0.50) * 100_000).rounded() / 100_000,
        maxFrameRMS: ((sortedRMS.last ?? 0) * 100_000).rounded() / 100_000,
        finalNoiseFloorRMS: (Double(chunker.currentNoiseFloor) * 100_000).rounded() / 100_000,
        finalSpeechThresholdRMS: (Double(chunker.currentSpeechThreshold) * 100_000).rounded() / 100_000,
        referenceParagraphCount: refCount,
        referenceSpeechCoveragePercent: coveragePct,
        referenceParagraphHitRatePercent: hitRatePct
    )
}

// MARK: - Mode 2: Real TingwuRealtimeClient Live Replay

actor TingwuReplayCollector {
    var firstAudioSentUptime: TimeInterval?
    var firstIntermediateMs: Double?
    var intermediateCount: Int = 0
    var finalSentences: [(text: String, speakerId: String?)] = []
    var speakers: [String] = []
    var seenSpeakers: Set<String> = []
    var failureMessage: String?

    func markFirstAudioSent() {
        if firstAudioSentUptime == nil {
            firstAudioSentUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    func record(_ event: TingwuRealtimeEvent) {
        switch event {
        case .intermediateResult(_, let text, _, let speakerId):
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            intermediateCount += 1
            if firstIntermediateMs == nil, let t0 = firstAudioSentUptime {
                firstIntermediateMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            }
            if let spk = TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: speakerId, track: .me, recordingMode: .micOnly),
               seenSpeakers.insert(spk).inserted {
                speakers.append(spk)
            }
        case .sentenceEnd(_, let text, _, _, let speakerId, _):
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            finalSentences.append((clean, speakerId))
            if let spk = TranscriptSegment.formatTingwuSpeakerLabel(rawSpeakerId: speakerId, track: .me, recordingMode: .micOnly),
               seenSpeakers.insert(spk).inserted {
                speakers.append(spk)
            }
        case .failed(let status, let message):
            failureMessage = "status=\(status): \(message)"
        case .started, .sentenceBegin, .completed:
            break
        }
    }
}

func runTingwuLiveReplay(
    samples: [Float],
    options: ReplayOptions,
    referenceParagraphs: [QianwenOfflineParagraph]?
) async throws -> TingwuLiveReplayReport {
    let audioDurationSec = Double(samples.count) / 16_000.0
    let provider = OpenCLIQianwenRecordProvider()
    var mintedTicket: TingwuSessionTicket?
    let joinURL: URL

    if let rawOverride = options.joinURLOverride, !rawOverride.isEmpty {
        guard let u = URL(string: rawOverride) else {
            throw TingwuRealtimeError.invalidJoinURL(rawOverride)
        }
        joinURL = u
    } else {
        let tickets = try await provider.mintTickets(count: 1, title: "meeting-copilot-replay")
        guard let first = tickets.first else {
            throw QianwenRecordError.invalidResponse("Failed to mint valid Tingwu ticket")
        }
        guard let u = URL(string: first.meetingJoinUrl) else {
            if options.cleanupTicket {
                try? await provider.deleteTicket(first)
            }
            throw QianwenRecordError.invalidResponse("Failed to mint valid Tingwu ticket")
        }
        mintedTicket = first
        joinURL = u
    }

    let collector = TingwuReplayCollector()
    let client = TingwuRealtimeClient()

    let outcome = try await TingwuLiveReplayLifecycle.runWithGuaranteedCleanup(
        ticket: mintedTicket,
        provider: provider,
        cleanupTicket: options.cleanupTicket,
        durationSec: max(1, Int(audioDurationSec.rounded())),
        title: "meeting-copilot-replay",
        stopClient: {
            await client.stop(drainTimeoutSeconds: 4.0)
        },
        onCleanupError: { error in
            fputs("[warn] ticket cleanup failed: \(error.localizedDescription)\n", stderr)
        },
        body: {
            let tConnect = ProcessInfo.processInfo.systemUptime
            try await client.connectAndStart(joinURL: joinURL, timeoutSeconds: 15.0) { event in
                await collector.record(event)
            }
            let handshakeMs = (ProcessInfo.processInfo.systemUptime - tConnect) * 1000.0

            // Stream in 160ms bursts (2560 Float32 samples = 5120B Int16 PCM = 5 × 1024B WS binary frames).
            let burstSamples = 2560
            let pace = options.realtimePace
            var offset = 0
            while offset < samples.count {
                let end = min(samples.count, offset + burstSamples)
                let burst = Array(samples[offset..<end])
                await collector.markFirstAudioSent()
                try await client.sendAudio(samples: burst)
                offset = end
                if pace > 0 && offset < samples.count {
                    let sleepSec = (Double(burst.count) / 16_000.0) / pace
                    if sleepSec > 0.001 {
                        try await Task.sleep(nanoseconds: UInt64(sleepSec * 1_000_000_000))
                    }
                }
            }
            return handshakeMs
        }
    )

    let handshakeMs = outcome.value
    let cleanedUp = outcome.ticketCleanedUp

    let fullTranscript = await collector.finalSentences.map(\.text).joined(separator: "")
    let firstTokenMs = await collector.firstIntermediateMs
    let interCount = await collector.intermediateCount
    let sentCount = await collector.finalSentences.count
    let speakers = await collector.speakers
    let failureMsg = await collector.failureMessage

    var diceSim: Double? = nil
    var charF1: Double? = nil
    if let ref = referenceParagraphs, !ref.isEmpty {
        let refText = ref.map(\.text).joined(separator: "")
        diceSim = round2(EchoGuard.bigramDiceSimilarity(fullTranscript, refText) * 100.0)
        charF1 = round2(characterOverlapF1(fullTranscript, refText) * 100.0)
    }

    return TingwuLiveReplayReport(
        audioDurationSec: round2(audioDurationSec),
        handshakeMs: round2(handshakeMs),
        firstIntermediateTokenMs: firstTokenMs.map(round2),
        intermediateEventCount: interCount,
        sentenceEndCount: sentCount,
        detectedSpeakers: speakers,
        totalTranscriptChars: fullTranscript.count,
        referenceBigramDiceSimilarity: diceSim,
        referenceCharF1Similarity: charF1,
        ticketMinutesId: mintedTicket?.minutesId,
        ticketCleanedUp: cleanedUp,
        errorMessage: failureMsg
    )
}

// MARK: - Mode 3: SidebarInsightEngine Chronological Replay

struct ScriptedRoundEntry: Sendable {
    let round: Int?
    let lane: SidebarInsightLane?
    let rawOutput: String?
    let cardsJSON: String?

    var effectiveOutput: String {
        if let raw = rawOutput?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        if let cardsJSON, !cardsJSON.isEmpty {
            return cardsJSON
        }
        return "NO_INSIGHT"
    }
}

actor ScriptedSidebarBackend: SidebarInsightBackend {
    private struct RoundKey: Hashable, Sendable {
        let round: Int
        let lane: SidebarInsightLane?
    }

    private let numberedEntries: [RoundKey: String]
    private let unnumberedFastQueue: [String]
    private let unnumberedSlowQueue: [String]
    private let unnumberedAnyQueue: [String]
    private var currentRound: Int = 0
    private var fastCursor: Int = 0
    private var slowCursor: Int = 0
    private var anyCursor: Int = 0

    private init(
        numberedEntries: [RoundKey: String],
        unnumberedFastQueue: [String],
        unnumberedSlowQueue: [String],
        unnumberedAnyQueue: [String]
    ) {
        self.numberedEntries = numberedEntries
        self.unnumberedFastQueue = unnumberedFastQueue
        self.unnumberedSlowQueue = unnumberedSlowQueue
        self.unnumberedAnyQueue = unnumberedAnyQueue
    }

    static func load(fromPath path: String) throws -> (backend: ScriptedSidebarBackend, filename: String) {
        let expanded = expandTilde(path)
        let url = URL(fileURLWithPath: expanded)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw NSError(
                domain: "MeetingCopilotReplay",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Failed to read scripted sidebar JSON '\(expanded)': \(error.localizedDescription)"]
            )
        }

        let jsonObj: Any
        do {
            jsonObj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw NSError(
                domain: "MeetingCopilotReplay",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Failed to parse scripted sidebar JSON '\(expanded)': \(error.localizedDescription)"]
            )
        }

        let rawRounds: [[String: Any]]
        if let rootDict = jsonObj as? [String: Any],
           let arr = rootDict["rounds"] as? [[String: Any]] {
            rawRounds = arr
        } else if let arr = jsonObj as? [[String: Any]] {
            rawRounds = arr
        } else {
            throw NSError(
                domain: "MeetingCopilotReplay",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Invalid scripted sidebar JSON '\(expanded)': expected object with 'rounds' array or top-level array"]
            )
        }

        var numberedEntries: [RoundKey: String] = [:]
        var unnumberedFastQueue: [String] = []
        var unnumberedSlowQueue: [String] = []
        var unnumberedAnyQueue: [String] = []

        for dict in rawRounds {
            let roundNum: Int?
            if let n = dict["round"] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                roundNum = nil
            } else if let r = dict["round"] as? Int {
                roundNum = r
            } else if let n = dict["round"] as? NSNumber {
                roundNum = n.intValue
            } else if let s = dict["round"] as? String {
                roundNum = Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                roundNum = nil
            }

            let laneRaw = (dict["lane"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let lane: SidebarInsightLane?
            switch laneRaw {
            case "fast": lane = .fast
            case "slow": lane = .slow
            default: lane = nil
            }

            let rawOutput = (dict["rawOutput"] as? String)
                ?? (dict["raw_output"] as? String)
                ?? (dict["response"] as? String)

            var cardsJSON: String? = nil
            if let rawCards = dict["cards"] as? [Any] {
                let normalizedCards: [Any] = rawCards.map { item in
                    guard var cardDict = item as? [String: Any] else { return item }
                    if cardDict["anchorSequences"] == nil, let snake = cardDict["anchor_sequences"] {
                        cardDict["anchorSequences"] = snake
                    }
                    return cardDict
                }
                let envelope: [String: Any] = ["cards": normalizedCards]
                if let encoded = try? JSONSerialization.data(withJSONObject: envelope),
                   let str = String(data: encoded, encoding: .utf8) {
                    cardsJSON = str
                }
            }

            let entry = ScriptedRoundEntry(
                round: roundNum,
                lane: lane,
                rawOutput: rawOutput,
                cardsJSON: cardsJSON
            )
            if let round = entry.round {
                numberedEntries[RoundKey(round: round, lane: entry.lane)] = entry.effectiveOutput
            } else {
                switch entry.lane {
                case .fast:
                    unnumberedFastQueue.append(entry.effectiveOutput)
                case .slow:
                    unnumberedSlowQueue.append(entry.effectiveOutput)
                case nil:
                    unnumberedAnyQueue.append(entry.effectiveOutput)
                }
            }
        }

        let backend = ScriptedSidebarBackend(
            numberedEntries: numberedEntries,
            unnumberedFastQueue: unnumberedFastQueue,
            unnumberedSlowQueue: unnumberedSlowQueue,
            unnumberedAnyQueue: unnumberedAnyQueue
        )
        return (backend: backend, filename: url.lastPathComponent)
    }

    func evaluateInsights(
        lane: SidebarInsightLane,
        prompt: String,
        systemPrompt: String?,
        modelOverride: String?,
        sessionId: String?
    ) async throws -> String {
        currentRound += 1

        if !numberedEntries.isEmpty {
            if let exact = numberedEntries[RoundKey(round: currentRound, lane: lane)] {
                return exact
            }
            if let anyLane = numberedEntries[RoundKey(round: currentRound, lane: nil)] {
                return anyLane
            }
            return "NO_INSIGHT"
        }

        switch lane {
        case .fast:
            if fastCursor < unnumberedFastQueue.count {
                let raw = unnumberedFastQueue[fastCursor]
                fastCursor += 1
                return raw
            }
        case .slow:
            if slowCursor < unnumberedSlowQueue.count {
                let raw = unnumberedSlowQueue[slowCursor]
                slowCursor += 1
                return raw
            }
        }
        if anyCursor < unnumberedAnyQueue.count {
            let raw = unnumberedAnyQueue[anyCursor]
            anyCursor += 1
            return raw
        }
        return "NO_INSIGHT"
    }
}

actor ReplayInstrumentingSidebarBackend: SidebarInsightBackend {
    private let underlying: (any SidebarInsightBackend)?
    private(set) var totalTriggers: Int = 0
    private(set) var fastTriggers: Int = 0
    private(set) var slowTriggers: Int = 0
    private(set) var rawDraftsProduced: Int = 0
    private(set) var quietRounds: Int = 0
    private(set) var emittingRounds: Int = 0
    private var lastRoundParsedDrafts: [InsightCardDraft] = []

    init(underlying: (any SidebarInsightBackend)? = nil) {
        self.underlying = underlying
    }

    func consumeLastRoundParsedDrafts() -> [InsightCardDraft] {
        let drafts = lastRoundParsedDrafts
        lastRoundParsedDrafts = []
        return drafts
    }

    func evaluateInsights(
        lane: SidebarInsightLane,
        prompt: String,
        systemPrompt: String?,
        modelOverride: String?,
        sessionId: String?
    ) async throws -> String {
        lastRoundParsedDrafts = []
        totalTriggers += 1
        switch lane {
        case .fast: fastTriggers += 1
        case .slow: slowTriggers += 1
        }

        let raw: String
        if let underlying {
            raw = try await underlying.evaluateInsights(
                lane: lane,
                prompt: prompt,
                systemPrompt: systemPrompt,
                modelOverride: modelOverride,
                sessionId: sessionId
            )
        } else {
            raw = Self.deterministicMockEvaluate(lane: lane, prompt: prompt)
        }

        let allowed: Set<InsightCard.Kind> = (lane == .fast) ? [.concept, .extension] : [.caution]
        let parsed = SidebarInsightParser.parseCards(from: raw, allowedKinds: allowed)
        lastRoundParsedDrafts = parsed
        rawDraftsProduced += parsed.count
        if parsed.isEmpty {
            quietRounds += 1
        } else {
            emittingRounds += 1
        }
        return raw
    }

    private static func deterministicMockEvaluate(lane: SidebarInsightLane, prompt: String) -> String {
        // Extract sequence numbers present in the prompt so anchors always bind to real segments.
        let seqs = extractSequences(from: prompt)
        let anchorSeqs = Array(seqs.suffix(2))

        switch lane {
        case .fast:
            let focusSection: String
            if let range = prompt.range(of: "【本轮新增逐字稿】") {
                focusSection = String(prompt[range.upperBound...])
            } else {
                focusSection = prompt
            }
            let candidates = extractCandidateTerms(from: focusSection)
            guard !candidates.isEmpty else {
                return "NO_INSIGHT"
            }
            let selected = Array(candidates.prefix(2))
            let items: [[String: Any]] = selected.map { term in
                [
                    "kind": "concept",
                    "term": term,
                    "title": term,
                    "body": "在当前讨论语境中涉及的关键术语或技术组件「\(term)」。",
                    "anchorSequences": anchorSeqs
                ]
            }
            return encodeCardsJSON(items)

        case .slow:
            let p0Keywords = ["丢失", "越权", "宕机", "数据污染", "崩溃", "资损", "雪崩"]
            let p1Keywords = [
                "风险", "隐患", "冲突", "瓶颈", "穿透", "超时",
                "一致性", "双写", "并发", "延迟", "成本", "故障", "回滚", "兼容", "边界"
            ]
            let matched: String
            let priority: String
            if let critical = p0Keywords.first(where: { prompt.contains($0) }) {
                matched = critical
                priority = "p0"
            } else if let normal = p1Keywords.first(where: { prompt.contains($0) }) {
                matched = normal
                priority = "p1"
            } else {
                return "NO_INSIGHT"
            }
            let items: [[String: Any]] = [[
                "kind": "caution",
                "priority": priority,
                "title": "关注\(matched)边界与降级策略",
                "body": "讨论提及「\(matched)」，建议确认压测阈值、故障降级路径及监控告警覆盖。",
                "anchorSequences": anchorSeqs
            ]]
            return encodeCardsJSON(items)
        }
    }

    private static func extractSequences(from text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"\[seq\s+(\d+)\s*\|"#) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { match in
            guard match.numberOfRanges >= 2 else { return nil }
            return Int(ns.substring(with: match.range(at: 1)))
        }
    }

    private static func extractCandidateTerms(from text: String) -> [String] {
        var terms: [String] = []
        var seen: Set<String> = []
        let cjkTerms = [
            "布隆过滤器", "缓存穿透", "双写一致性", "幂等性", "分布式锁", "消息队列",
            "分库分表", "熔断降级", "最终一致性", "灰度发布", "读写分离", "连接池",
            "声纹分离", "模型蒸馏", "向量检索", "负载均衡", "事务隔离", "链路追踪"
        ]
        for term in cjkTerms where text.contains(term) {
            if seen.insert(term.lowercased()).inserted {
                terms.append(term)
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"\b[A-Z][A-Za-z0-9_-]{2,15}\b"#) {
            let stop: Set<String> = ["HTTP", "JSON", "UTC", "GMT", "SEQ"]
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let word = ns.substring(with: match.range)
                if !stop.contains(word.uppercased()) && seen.insert(word.lowercased()).inserted {
                    terms.append(word)
                }
            }
        }
        return terms
    }

    private static func encodeCardsJSON(_ cards: [[String: Any]]) -> String {
        let obj: [String: Any] = ["cards": cards]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return #"{"cards":[]}"#
        }
        return str
    }
}

func buildAnchorExcerpt(
    anchor: InsightCard.Anchor,
    segmentBySeq: [Int: TranscriptSegment],
    maxChars: Int = 110
) -> String {
    var pieces: [String] = []
    if anchor.sequenceStart > 0 {
        let low = min(anchor.sequenceStart, anchor.sequenceEnd)
        let high = max(anchor.sequenceStart, anchor.sequenceEnd)
        for seq in low...high {
            if let seg = segmentBySeq[seq] {
                let cleaned = seg.text
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    pieces.append(cleaned)
                }
            }
        }
    }
    if pieces.isEmpty, let nearest = segmentBySeq.values.min(by: {
        abs($0.startOffsetSec - anchor.startOffsetSec) < abs($1.startOffsetSec - anchor.startOffsetSec)
    }) {
        let cleaned = nearest.text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            pieces.append(cleaned)
        }
    }
    let joined = pieces.joined(separator: " / ")
    guard joined.count > maxChars else { return joined }
    let keep = max(1, maxChars - 1)
    return String(joined.prefix(keep)) + "…"
}

func makeReplayedCardRecord(
    card: InsightCard,
    round: Int,
    simOffsetSec: Double,
    lane: SidebarInsightLane,
    segmentBySeq: [Int: TranscriptSegment]
) -> ReplayedCardRecord {
    let seqs: [Int]
    if card.anchor.sequenceStart > 0 && card.anchor.sequenceEnd >= card.anchor.sequenceStart {
        let matched = Array(card.anchor.sequenceStart...card.anchor.sequenceEnd).filter { segmentBySeq[$0] != nil }
        seqs = matched.isEmpty ? Array(card.anchor.sequenceStart...card.anchor.sequenceEnd) : matched
    } else {
        seqs = []
    }
    return ReplayedCardRecord(
        round: round,
        simOffsetSec: round2(simOffsetSec),
        simTime: MeetingCoding.formatOffset(simOffsetSec),
        lane: lane.rawValue,
        kind: card.kind.rawValue,
        priority: card.priority?.rawValue,
        term: card.term,
        title: card.title,
        body: card.body,
        anchorSequences: seqs,
        anchorTime: MeetingCoding.formatOffset(card.anchor.startOffsetSec),
        anchorExcerpt: buildAnchorExcerpt(anchor: card.anchor, segmentBySeq: segmentBySeq, maxChars: 110),
        source: card.source
    )
}

func makeLocalCLIBackend(
    agent: TerminalAgentKind,
    options: ReplayOptions
) throws -> (backend: LocalCLICopilotBackend, backendMode: String) {
    let cliBackend = LocalCLICopilotBackend(
        agent: agent,
        model: options.localCLIModel,
        timeoutSeconds: options.localCLITimeoutSeconds
    )
    guard cliBackend.isAvailable() else {
        throw LocalCLIBackendError.binaryNotFound(agent)
    }
    let modelSuffix = cliBackend.model.map { ":\($0)" } ?? ""
    let backendMode = "local-cli (\(agent.rawValue)\(modelSuffix))"
    return (backend: cliBackend, backendMode: backendMode)
}

func runSidebarReplay(
    paragraphs: [IndexedReferenceParagraph],
    options: ReplayOptions,
    glossary: String?
) async throws -> (report: SidebarReplayReport, emittedCards: [InsightCard]) {
    let startedAt = replaySessionStartedAt
    let sessionId = "replay_sidebar_session"
    let meta = SessionMetadata(
        sessionId: sessionId,
        title: "Sidebar Replay Backtest",
        scenario: options.scenario,
        audioMode: .micOnly,
        captureEngine: .processTap,
        asrProvider: "qianwen_offline",
        startedAt: startedAt,
        status: .recording
    )

    let liveBackend: (any SidebarInsightBackend)?
    let backendMode: String
    if let scriptedPath = options.scriptedSidebarJSONPath, !scriptedPath.isEmpty {
        let loaded = try ScriptedSidebarBackend.load(fromPath: scriptedPath)
        liveBackend = loaded.backend
        backendMode = "scripted-json (\(loaded.filename))"
    } else if let agent = options.localCLIAgent {
        let cli = try makeLocalCLIBackend(agent: agent, options: options)
        liveBackend = cli.backend
        backendMode = cli.backendMode
    } else if let baseURL = options.openAIBaseURL, !baseURL.isEmpty,
              let model = options.openAIModel, !model.isEmpty {
        let apiKey = options.openAIAPIKey
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            ?? ""
        liveBackend = try OpenAICompatibleCopilotBackend(
            baseURLString: baseURL,
            apiKey: apiKey,
            model: model,
            allowInsecureHTTP: options.allowInsecureHTTP
        )
        backendMode = "openai-compatible (\(model))"
    } else {
        liveBackend = nil
        backendMode = "deterministic-mock"
    }

    let backend = ReplayInstrumentingSidebarBackend(underlying: liveBackend)
    let fastCfg = FastLaneConfig()
    let slowCfg = ProactiveRadarConfig(
        enabled: true,
        intervalSeconds: 150,
        minNewCharacters: 180,
        scenario: options.scenario,
        maxCardsPerRound: options.maxCautionsPerRound
    )
    let engine = SidebarInsightEngine(
        fastConfig: fastCfg,
        slowConfig: slowCfg,
        fastChannel: .api,
        slowChannel: .api,
        sourcePrefix: backendMode
    )

    let sortedParagraphs = paragraphs.sorted { lhs, rhs in
        if lhs.paragraph.startMs != rhs.paragraph.startMs {
            return lhs.paragraph.startMs < rhs.paragraph.startMs
        }
        return lhs.originalSequence < rhs.originalSequence
    }
    var segmentsSoFar: [TranscriptSegment] = []
    var segmentBySeq: [Int: TranscriptSegment] = [:]
    var allEmittedCards: [InsightCard] = []
    var emittedRecords: [ReplayedCardRecord] = []
    var fastLatencies: [Double] = []
    var slowLatencies: [Double] = []
    var deduplicatedDraftCount = 0
    var cappedDraftCount = 0
    var existingCautionTitles: [String] = []
    let effectiveMaxCautions = max(1, min(3, slowCfg.maxCardsPerRound))

    func cautionPriorityRank(_ priority: InsightCard.Priority?) -> Int {
        switch priority {
        case .p0: return 0
        case .p1: return 1
        case nil: return 2
        }
    }

    let tmpDir = FileManager.default.temporaryDirectory
    let firstStartSec = sortedParagraphs.first.map { Double($0.paragraph.startMs) / 1000.0 } ?? options.startSeconds
    var lastTickSec: Double = options.startSeconds > 0 ? min(options.startSeconds, firstStartSec) : 0.0

    func evaluateAt(simOffsetSec: Double) async {
        let now = startedAt.addingTimeInterval(simOffsetSec)
        let session = LoadedSession(
            metadata: meta,
            segments: segmentsSoFar,
            bookmarks: [],
            directoryURL: tmpDir
        )
        let fastCards = await engine.evaluateFastLaneIfEligible(
            session: session,
            backend: backend,
            glossary: glossary,
            now: now
        )
        let fastDrafts = await backend.consumeLastRoundParsedDrafts()
        if !fastDrafts.isEmpty {
            deduplicatedDraftCount += max(0, fastDrafts.count - fastCards.count)
        }
        if !fastCards.isEmpty {
            let roundNum = await backend.totalTriggers
            for card in fastCards {
                allEmittedCards.append(card)
                let anchorEnd = segmentBySeq[card.anchor.sequenceEnd]?.endOffsetSec ?? card.anchor.startOffsetSec
                fastLatencies.append(max(0.0, simOffsetSec - anchorEnd))
                emittedRecords.append(makeReplayedCardRecord(
                    card: card,
                    round: roundNum,
                    simOffsetSec: simOffsetSec,
                    lane: .fast,
                    segmentBySeq: segmentBySeq
                ))
            }
        }
        let slowCards = await engine.evaluateSlowLaneIfEligible(
            session: session,
            backend: backend,
            glossary: glossary,
            now: now
        )
        let slowDrafts = await backend.consumeLastRoundParsedDrafts()
        if !slowDrafts.isEmpty {
            let prioritized = slowDrafts.enumerated()
                .sorted { lhs, rhs in
                    let lhsRank = cautionPriorityRank(lhs.element.priority)
                    let rhsRank = cautionPriorityRank(rhs.element.priority)
                    if lhsRank != rhsRank {
                        return lhsRank < rhsRank
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)

            var acceptedTitlesThisRound: [String] = []
            var roundCapped = 0
            for draft in prioritized {
                let isDuplicateOfPrevious = existingCautionTitles.contains { existing in
                    SidebarInsightParser.bigramJaccardSimilarity(draft.title, existing) >= SidebarInsightEngine.defaultCautionDedupThreshold
                }
                let isDuplicateInRound = acceptedTitlesThisRound.contains { accepted in
                    SidebarInsightParser.bigramJaccardSimilarity(draft.title, accepted) >= SidebarInsightEngine.defaultCautionDedupThreshold
                }
                if isDuplicateOfPrevious || isDuplicateInRound {
                    continue
                }
                if acceptedTitlesThisRound.count >= effectiveMaxCautions {
                    roundCapped += 1
                    continue
                }
                acceptedTitlesThisRound.append(draft.title)
            }
            if !slowCards.isEmpty {
                existingCautionTitles.append(contentsOf: slowCards.map(\.title))
            }
            let totalSuppressed = max(0, slowDrafts.count - slowCards.count)
            let actualCapped = min(roundCapped, totalSuppressed)
            let actualDedup = totalSuppressed - actualCapped
            cappedDraftCount += actualCapped
            deduplicatedDraftCount += actualDedup
        }
        if !slowCards.isEmpty {
            let roundNum = await backend.totalTriggers
            for card in slowCards {
                allEmittedCards.append(card)
                let anchorEnd = segmentBySeq[card.anchor.sequenceEnd]?.endOffsetSec ?? card.anchor.startOffsetSec
                slowLatencies.append(max(0.0, simOffsetSec - anchorEnd))
                emittedRecords.append(makeReplayedCardRecord(
                    card: card,
                    round: roundNum,
                    simOffsetSec: simOffsetSec,
                    lane: .slow,
                    segmentBySeq: segmentBySeq
                ))
            }
        }
    }

    for item in sortedParagraphs {
        let p = item.paragraph
        let startSec = Double(p.startMs) / 1000.0
        let endSec = max(startSec, Double(p.endMs) / 1000.0)

        // Advance intermediate 5-second ticks before paragraph arrives to simulate real timer polling.
        while lastTickSec + 5.0 < endSec {
            lastTickSec += 5.0
            await evaluateAt(simOffsetSec: lastTickSec)
        }

        let seq = item.originalSequence
        let label = TranscriptSegment.formatTingwuSpeakerLabel(
            rawSpeakerId: p.speakerId,
            track: .me,
            recordingMode: .micOnly
        )
        let seg = TranscriptSegment(
            chunkId: String(format: "ref_%05d", seq),
            sequence: seq,
            speaker: .me,
            startOffsetSec: startSec,
            endOffsetSec: endSec,
            audioFile: "",
            status: .done,
            text: p.text,
            provider: "qianwen_offline",
            attempts: 1,
            updatedAt: startedAt.addingTimeInterval(endSec),
            speakerLabel: label
        )
        segmentsSoFar.append(seg)
        segmentBySeq[seq] = seg
        lastTickSec = max(lastTickSec, endSec)
        await evaluateAt(simOffsetSec: lastTickSec)
    }

    // Final trailing flush tick (+45s) so pending fast-lane tail can fire under maxInterval.
    if !sortedParagraphs.isEmpty {
        await evaluateAt(simOffsetSec: lastTickSec + 45.0)
    }

    let simulatedDuration: Double
    if sortedParagraphs.isEmpty {
        simulatedDuration = 0.0
    } else {
        let maxEndSec = sortedParagraphs.map { Double($0.paragraph.endMs) / 1000.0 }.max() ?? 0.0
        let windowBaseSec = options.startSeconds > 0
            ? min(options.startSeconds, sortedParagraphs.map { Double($0.paragraph.startMs) / 1000.0 }.min() ?? options.startSeconds)
            : 0.0
        simulatedDuration = max(0.0, maxEndSec - windowBaseSec)
    }
    let fastTriggers = await backend.fastTriggers
    let slowTriggers = await backend.slowTriggers
    let rawDrafts = await backend.rawDraftsProduced
    let quietRounds = await backend.quietRounds
    let emittingRounds = await backend.emittingRounds

    let conceptCount = allEmittedCards.filter { $0.kind == .concept }.count
    let extensionCount = allEmittedCards.filter { $0.kind == .extension }.count
    let cautionCount = allEmittedCards.filter { $0.kind == .caution }.count
    let p0Count = allEmittedCards.filter { $0.kind == .caution && $0.priority == .p0 }.count
    let p1Count = allEmittedCards.filter { $0.kind == .caution && $0.priority == .p1 }.count
    let sortedFastLat = fastLatencies.sorted()
    let sortedSlowLat = slowLatencies.sorted()
    let glossaryChars = glossary?.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0

    let report = SidebarReplayReport(
        backendMode: backendMode,
        scenario: options.scenario.rawValue,
        maxCautionsPerRound: slowCfg.maxCardsPerRound,
        glossaryChars: glossaryChars,
        simulatedDurationSec: round2(simulatedDuration),
        paragraphCount: sortedParagraphs.count,
        fastLaneTriggers: fastTriggers,
        slowLaneTriggers: slowTriggers,
        conceptCardCount: conceptCount,
        extensionCardCount: extensionCount,
        cautionCardCount: cautionCount,
        p0CautionCount: p0Count,
        p1CautionCount: p1Count,
        totalCardsEmitted: allEmittedCards.count,
        rawDraftsProduced: rawDrafts,
        deduplicatedDraftCount: deduplicatedDraftCount,
        cappedDraftCount: cappedDraftCount,
        quietGateRounds: quietRounds,
        emittingRounds: emittingRounds,
        fastLatencyP50Sec: sortedFastLat.isEmpty ? nil : round2(percentile(sortedFastLat, 0.50)),
        fastLatencyP95Sec: sortedFastLat.isEmpty ? nil : round2(percentile(sortedFastLat, 0.95)),
        slowLatencyP50Sec: sortedSlowLat.isEmpty ? nil : round2(percentile(sortedSlowLat, 0.50)),
        slowLatencyP95Sec: sortedSlowLat.isEmpty ? nil : round2(percentile(sortedSlowLat, 0.95)),
        emittedCards: emittedRecords
    )
    return (report: report, emittedCards: allEmittedCards)
}

// MARK: - Mode 4: PostMeetingSummarizer Replay

func countTimestampCitations(in text: String) -> Int {
    guard let regex = try? NSRegularExpression(
        pattern: #"\[\d{1,2}:\d{2}(?::\d{2})?(?:\s*\|\s*\d{1,2}:\d{2}(?::\d{2})?)?\]"#
    ) else {
        return 0
    }
    let ns = text as NSString
    return regex.numberOfMatches(in: text, range: NSRange(location: 0, length: ns.length))
}

func extractUniqueTimestamps(from text: String) -> [String] {
    guard let regex = try? NSRegularExpression(
        pattern: #"\[(\d{1,2}:\d{2}(?::\d{2})?)(?:\s*\|\s*\d{1,2}:\d{2}(?::\d{2})?)?\]"#
    ) else {
        return []
    }
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    var out: [String] = []
    var seen: Set<String> = []
    for match in matches where match.numberOfRanges >= 2 {
        let token = "[\(ns.substring(with: match.range(at: 1)))]"
        if seen.insert(token).inserted {
            out.append(token)
        }
    }
    return out
}

func makePreview(_ text: String, maxChars: Int = 600) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > maxChars else { return trimmed }
    return String(trimmed.prefix(maxChars)) + "…"
}

actor ReplaySummaryDryRunBackend: CopilotBackend {
    struct RecordedCall: Sendable {
        let requestId: String
        let promptChars: Int
        let attachmentChars: Int
        let hasGlossaryBlock: Bool
        let hasASRTolerance: Bool
        let isChunkPass: Bool
        let isMergePass: Bool
        let injectedCardLines: Int
    }

    private(set) var calls: [RecordedCall] = []

    private static func countInjectedCardLines(in prompt: String) -> Int {
        let marker = "【会中侧边栏洞察与问答卡片"
        guard let markerRange = prompt.range(of: marker) else { return 0 }
        let suffix = prompt[markerRange.upperBound...]
        let lines = suffix.components(separatedBy: "\n").dropFirst()
        var count = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { break }
            if trimmed.hasPrefix("- [") {
                count += 1
            }
        }
        return count
    }

    private func recordAndBuildResponse(
        requestId: String,
        prompt: String,
        attachment: CopilotAttachment?
    ) -> String {
        let attachmentText = attachment?.decodedUTF8Text ?? ""
        let combined = prompt + "\n" + attachmentText
        let hasGlossary = prompt.contains("【专有词表与常见 ASR 谐音纠偏】")
        let hasASR = prompt.contains("语音转写（ASR）容错")
        let isMerge = prompt.contains("【各分段摘要（共")
        let isChunk = !isMerge && prompt.hasPrefix("【会后长逐字稿分段摘要")
        let cardLines = Self.countInjectedCardLines(in: prompt)

        calls.append(RecordedCall(
            requestId: requestId,
            promptChars: prompt.count,
            attachmentChars: attachmentText.count,
            hasGlossaryBlock: hasGlossary,
            hasASRTolerance: hasASR,
            isChunkPass: isChunk,
            isMergePass: isMerge,
            injectedCardLines: cardLines
        ))

        let timestamps = extractUniqueTimestamps(from: combined)
        let firstTs = timestamps.first ?? "[00:00]"
        let lastTs = timestamps.last ?? firstTs
        var sampleTimestamps = Array(timestamps.prefix(6))
        if let tail = timestamps.last, !sampleTimestamps.contains(tail) {
            sampleTimestamps.append(tail)
        }

        if isChunk {
            let header = prompt
                .components(separatedBy: "\n")
                .first(where: { $0.contains("【会后长逐字稿分段摘要") }) ?? "分段摘要"
            return """
            - \(header)（dry-run 校验通过：prompt=\(prompt.count) 字，glossary=\(hasGlossary)，ASR容错=\(hasASR)）
            - 时间跨度：\(firstTs) – \(lastTs)（提取时间戳样本：\(sampleTimestamps.joined(separator: "、"))）
            """
        }

        let chunkCount = calls.filter(\.isChunkPass).count
        let modeDesc = isMerge
            ? "长文分段合并（\(chunkCount) 段 + 1 次 Merge）"
            : "单轮直出（附带 transcript.md 附件，\(attachmentText.count) 字）"
        let glossaryStatus = hasGlossary ? "已注入专有词表与 ASR 纠偏块" : "未配置外部专有词表"

        var md: [String] = [
            "### 1. 核心架构结论（Dry-Run 管道校验）",
            "- 本次为 `deterministic-dry-run` 端到端管道校验（真实执行 `PostMeetingSummarizer.generateAndArchive`），覆盖时间范围 \(firstTs) – \(lastTs)。",
            "- 管道校验状态：模式=\(modeDesc)；ASR 容错指令=\(hasASR ? "已注入" : "缺失")；词表状态=\(glossaryStatus)；注入会中侧边栏卡片=\(cardLines) 张。",
            "",
            "### 2. 方案权衡与更优解对比",
            "- 完整逐字稿与提示词均按生产路径组装并归档至临时 `SessionStore/summary.md`，时间戳锚点样本：\(sampleTimestamps.joined(separator: "、"))。",
            "",
            "### 3. 关键风险、边界条件与待澄清分歧",
            "- 当前为离线 dry-run 模式，仅验证提示词组装、分段合并、词表/卡片注入与本地归档；如需真实语义纪要请配置 `--openai-base-url` 与 `--openai-model`。",
            "",
            "### 4. Action Items",
            "| Owner | 事项 | 依赖/截止时间 |",
            "| :--- | :--- | :--- |",
            "| Replay CLI | 使用真实 LLM 端点复跑终稿回放评估内容质量 | 附加 `--openai-base-url` 与 `--openai-model` |",
            "",
            "### 5. 原话时间戳证据索引"
        ]
        if sampleTimestamps.isEmpty {
            md.append("- [00:00] 逐字稿中未匹配到 `[HH:mm]` 时间戳。")
        } else {
            for ts in sampleTimestamps {
                md.append("- \(ts) 已从逐字稿/分段摘要中验证到有效原话时间锚点。")
            }
        }
        return md.joined(separator: "\n")
    }

    nonisolated func sendRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment?
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        let provider = providers.first ?? .openaiCompatible
        return AsyncThrowingStream { continuation in
            Task {
                let response = await self.recordAndBuildResponse(
                    requestId: requestId,
                    prompt: prompt,
                    attachment: attachment
                )
                continuation.yield(.started(provider: provider, externalUrl: nil))
                continuation.yield(.completed(
                    provider: provider,
                    fullText: response,
                    cursor: CopilotThreadCursor(provider: provider),
                    externalUrl: nil
                ))
                continuation.finish()
            }
        }
    }
}

func runSummaryReplay(
    paragraphs: [IndexedReferenceParagraph],
    options: ReplayOptions,
    emittedSidebarCards: [InsightCard],
    glossary: String?
) async throws -> (report: SummaryReplayReport, summaryMarkdown: String) {
    let tempBaseDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mc-replay-summary-\(UUID().uuidString)", isDirectory: true)
    defer {
        try? FileManager.default.removeItem(at: tempBaseDir)
    }

    let store = SessionStore(baseDirectory: tempBaseDir)
    let startedAt = replaySessionStartedAt
    let meta = try await store.createSession(
        title: "Post-Meeting Summary Replay",
        scenario: options.scenario,
        audioMode: .micOnly,
        captureEngine: .processTap,
        asrProvider: "qianwen_offline",
        startedAt: startedAt
    )

    let sortedParagraphs = paragraphs.sorted { lhs, rhs in
        if lhs.paragraph.startMs != rhs.paragraph.startMs {
            return lhs.paragraph.startMs < rhs.paragraph.startMs
        }
        return lhs.originalSequence < rhs.originalSequence
    }
    var segments: [TranscriptSegment] = []
    segments.reserveCapacity(sortedParagraphs.count)
    for item in sortedParagraphs {
        let p = item.paragraph
        let startSec = Double(p.startMs) / 1000.0
        let endSec = max(startSec, Double(p.endMs) / 1000.0)
        let seq = item.originalSequence
        let label = TranscriptSegment.formatTingwuSpeakerLabel(
            rawSpeakerId: p.speakerId,
            track: .me,
            recordingMode: .micOnly
        )
        segments.append(TranscriptSegment(
            chunkId: String(format: "ref_%05d", seq),
            sequence: seq,
            speaker: .me,
            startOffsetSec: startSec,
            endOffsetSec: endSec,
            audioFile: "",
            status: .done,
            text: p.text,
            provider: "qianwen_offline",
            attempts: 1,
            updatedAt: startedAt.addingTimeInterval(endSec),
            speakerLabel: label
        ))
    }

    let loadedSession = try await store.replaceSessionTranscript(
        sessionId: meta.sessionId,
        segments: segments,
        metadata: meta
    )

    let transcriptMD = SessionStore.renderTranscriptMarkdown(
        metadata: loadedSession.metadata,
        segments: loadedSession.segments,
        bookmarks: loadedSession.bookmarks
    )
    let summarizer = PostMeetingSummarizer()

    let backend: any CopilotBackend
    let backendMode: String
    let provider: CopilotProviderID
    if let agent = options.localCLIAgent {
        let cli = try makeLocalCLIBackend(agent: agent, options: options)
        backend = cli.backend
        backendMode = cli.backendMode
        provider = .localCLI
    } else if let baseURL = options.openAIBaseURL, !baseURL.isEmpty,
              let model = options.openAIModel, !model.isEmpty {
        let apiKey = options.openAIAPIKey
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            ?? ""
        backend = try OpenAICompatibleCopilotBackend(
            baseURLString: baseURL,
            apiKey: apiKey,
            model: model,
            allowInsecureHTTP: options.allowInsecureHTTP,
            timeoutSeconds: 180
        )
        backendMode = "openai-compatible (\(model))"
        provider = .openaiCompatible
    } else {
        backend = ReplaySummaryDryRunBackend()
        backendMode = "deterministic-dry-run"
        provider = .openaiCompatible
    }

    let chunkCount = (provider == .openaiCompatible && transcriptMD.count > summarizer.chunkingThresholdChars)
        ? PostMeetingSummarizer.splitTranscriptIntoChunks(
            transcriptMD,
            chunkSizeChars: summarizer.chunkSizeChars,
            overlapChars: summarizer.chunkOverlapChars
        ).count
        : 1

    let result = try await summarizer.generateAndArchive(
        session: loadedSession,
        provider: provider,
        backend: backend,
        store: store,
        obsidianVaultPath: nil,
        cards: emittedSidebarCards,
        glossary: glossary,
        isEgressAllowed: { true }
    )

    let injectedCardCount = emittedSidebarCards.filter { $0.feedback != .down }.count
    let glossaryChars = glossary?.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0
    let citationCount = countTimestampCitations(in: result.summaryMarkdown)

    let report = SummaryReplayReport(
        backendMode: backendMode,
        scenario: options.scenario.rawValue,
        transcriptChars: transcriptMD.count,
        chunkCount: chunkCount,
        injectedCardCount: injectedCardCount,
        glossaryChars: glossaryChars,
        summaryChars: result.summaryMarkdown.count,
        timestampCitationCount: citationCount,
        summaryOutPath: options.summaryOutPath,
        summaryPreview: makePreview(result.summaryMarkdown, maxChars: 600)
    )
    return (report: report, summaryMarkdown: result.summaryMarkdown)
}

// MARK: - Mode 5: Long-Meeting Stability & Performance Benchmark

func round3(_ v: Double) -> Double {
    (v * 1000.0).rounded() / 1000.0
}

func durationToMs(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
}

func readProcessPeakResidentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
        MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
    )
    let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
        infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(
                mach_task_self_,
                task_flavor_t(MACH_TASK_BASIC_INFO),
                intPtr,
                &count
            )
        }
    }
    guard kerr == KERN_SUCCESS else { return 0.0 }
    let peakBytes = max(info.resident_size, info.resident_size_max)
    return Double(peakBytes) / (1024.0 * 1024.0)
}

struct VADStreamBenchResult: Sendable {
    let audioDurationSec: Double
    let chunkCount: Int
    let elapsedMs: Double
}

func runVADOnDecodedSamples(_ samples: [Float]) -> VADStreamBenchResult {
    let clock = ContinuousClock()
    let start = clock.now
    let config = EnergyVADConfiguration()
    var chunker = EnergyVADChunker(track: .remote, config: config)
    let frameSize = config.frameSampleCount
    var chunkCount = 0
    var idx = 0
    while idx < samples.count {
        let end = min(samples.count, idx + frameSize)
        let slice = Array(samples[idx..<end])
        chunkCount += chunker.append(samples: slice).count
        idx = end
    }
    if chunker.flush() != nil {
        chunkCount += 1
    }
    let elapsedMs = durationToMs(clock.now - start)
    let audioDurationSec = Double(samples.count) / config.sampleRate
    return VADStreamBenchResult(
        audioDurationSec: audioDurationSec,
        chunkCount: chunkCount,
        elapsedMs: elapsedMs
    )
}

func streamAudioThroughVAD(
    url: URL,
    startSeconds: Double = 0.0,
    maxSeconds: Double?
) throws -> VADStreamBenchResult {
    let clock = ContinuousClock()
    let start = clock.now
    let audioFile = try AVAudioFile(forReading: url)
    let format = audioFile.processingFormat
    let srcSampleRate = format.sampleRate
    let channels = Int(format.channelCount)
    guard srcSampleRate > 0, channels > 0 else {
        throw NSError(
            domain: "MeetingCopilotReplay",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"]
        )
    }

    let totalLength = audioFile.length
    if startSeconds > 0 {
        let requestedFrame = AVAudioFramePosition((startSeconds * srcSampleRate).rounded())
        if totalLength > 0 {
            let clamped = min(totalLength, max(0, requestedFrame))
            if clamped >= totalLength {
                return VADStreamBenchResult(audioDurationSec: 0, chunkCount: 0, elapsedMs: durationToMs(clock.now - start))
            }
            audioFile.framePosition = clamped
        } else if requestedFrame > 0 {
            audioFile.framePosition = requestedFrame
        }
    }

    let config = EnergyVADConfiguration()
    let targetRate = config.sampleRate
    let maxTargetSamples: Int? = maxSeconds.map { max(1, Int(($0 * targetRate).rounded())) }
    var resampler = StatefulAudioResampler(targetSampleRate: targetRate)
    var chunker = EnergyVADChunker(track: .remote, config: config)
    var processedTargetSamples = 0
    var chunkCount = 0

    let readFrames: AVAudioFrameCount = 4096
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: readFrames) else {
        throw NSError(
            domain: "MeetingCopilotReplay",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Failed to allocate AVAudioPCMBuffer"]
        )
    }

    while true {
        if let cap = maxTargetSamples, processedTargetSamples >= cap {
            break
        }
        let remaining = totalLength - audioFile.framePosition
        if totalLength > 0 && remaining <= 0 {
            break
        }
        let toRead: AVAudioFrameCount = totalLength > 0
            ? AVAudioFrameCount(min(Int64(readFrames), remaining))
            : readFrames
        guard toRead > 0 else { break }

        buffer.frameLength = 0
        do {
            try audioFile.read(into: buffer, frameCount: toRead)
        } catch {
            if processedTargetSamples > 0 {
                break
            }
            throw error
        }
        let frameCount = Int(buffer.frameLength)
        if frameCount == 0 {
            break
        }
        guard let channelData = buffer.floatChannelData else { break }

        var nonInterleaved = [Float](repeating: 0, count: frameCount * channels)
        for ch in 0..<channels {
            let ptr = channelData[ch]
            let offset = ch * frameCount
            for i in 0..<frameCount {
                nonInterleaved[offset + i] = ptr[i]
            }
        }

        var chunk16k = resampler.toTargetMono(
            samples: nonInterleaved,
            sourceSampleRate: srcSampleRate,
            channelCount: channels,
            isInterleaved: false
        )
        if let cap = maxTargetSamples, processedTargetSamples + chunk16k.count > cap {
            let keep = max(0, cap - processedTargetSamples)
            chunk16k.removeSubrange(keep..<chunk16k.count)
        }
        if !chunk16k.isEmpty {
            processedTargetSamples += chunk16k.count
            chunkCount += chunker.append(samples: chunk16k).count
        }
    }

    if chunker.flush() != nil {
        chunkCount += 1
    }

    let elapsedMs = durationToMs(clock.now - start)
    let audioDurationSec = Double(processedTargetSamples) / targetRate
    return VADStreamBenchResult(
        audioDurationSec: audioDurationSec,
        chunkCount: chunkCount,
        elapsedMs: elapsedMs
    )
}

struct LongMeetingBenchWorkload: Sendable {
    let mode: String
    let sessionTitle: String
    let asrProvider: String
    let audioMode: RecordingMode
    let scenario: ScenarioProfile
    let meetingDurationSec: Double
    let segments: [TranscriptSegment]
    let bookmarks: [Bookmark]
    let searchQueries: [String]
    let exerciseMCPHandler: Bool
    let audioURL: URL?
    let audioStartSeconds: Double
    let audioMaxSeconds: Double?
    let predecodedAudioSamples: [Float]?
}

func buildSynthetic2HourWorkload(scenario: ScenarioProfile) -> LongMeetingBenchWorkload {
    let segmentCount = 2_400
    let bookmarkCount = 40
    let segmentDurationSec = 3.0
    let totalDurationSec = Double(segmentCount) * segmentDurationSec
    let startedAt = replaySessionStartedAt

    let templates: [(keyword: String, zhTerm: String, template: String)] = [
        ("Kubernetes", "架构", "我们刚才评审了 Kubernetes 集群的弹性扩容架构，确保高峰期节点调度抖动不超过预期。"),
        ("PostgreSQL", "索引", "关于 PostgreSQL 历史会话表的联合索引优化，建议先在预发环境压测写入吞吐再灰度上线。"),
        ("Tingwu", "容错", "实时语音链路切换至 Tingwu 双轨流式通道后，需要保留断线重连与本地切片容错兜底。"),
        ("Latency", "延迟", "目前端到端首字 Latency 稳定在 450 毫秒以内，后续需要持续监控长会场景 P95 尾延迟。"),
        ("SLA", "可用性", "核心会议转写服务的 SLA 目标是 99.95%，任何单点依赖故障都不能阻塞本地录音落盘。"),
        ("Architecture", "方案", "针对双小时长会场景，整体 Architecture 方案采用追加写入 JSONL 与延迟节流渲染 Markdown。"),
        ("MCP", "检索", "本地只读 MCP 检索接口必须直接非阻塞读取磁盘快照，避免占用 SessionStore 写入执行器。"),
        ("Budget", "预算", "本季度云端算力与存储 Budget 预算需要按活跃会议时长做分摊，重点控制高峰并发成本。"),
        ("Rollout", "发布", "下周灰度 Rollout 发布先覆盖内部研发评审组，收集稳定性指标后再推进全员升级。"),
        ("Security", "安全", "涉及隐私会议时必须严格执行 Security 安全隔离策略，禁止 AI 外发会话正文内容。"),
        ("Benchmark", "吞吐", "本次长会稳定性 Benchmark 重点验证持续写入吞吐、并发查询响应以及常驻内存水位。"),
        ("Checkpoint", "检查点", "每间隔三分钟同步一次业务 Checkpoint 检查点，便于会后快速定位决策结论与待办项。")
    ]

    let speakerCycle: [(SpeakerTrack, String?)] = [
        (.me, nil),
        (.remote, "对方·发言人1"),
        (.remote, "对方·发言人2"),
        (.remote, "对方·发言人3")
    ]

    var segments: [TranscriptSegment] = []
    segments.reserveCapacity(segmentCount)
    for i in 0..<segmentCount {
        let seq = i + 1
        let startSec = Double(i) * segmentDurationSec
        let endSec = startSec + segmentDurationSec
        let tmpl = templates[i % templates.count]
        let (track, label) = speakerCycle[i % speakerCycle.count]
        let text = "[\(MeetingCoding.formatOffset(startSec))] 第\(seq)段：\(tmpl.template)（阶段 #\(seq / 60 + 1)）"
        segments.append(TranscriptSegment(
            chunkId: String(format: "syn_%05d", seq),
            sequence: seq,
            speaker: track,
            startOffsetSec: startSec,
            endOffsetSec: endSec,
            audioFile: String(format: "chunks/%05d_%@.m4a", seq, track.rawValue),
            status: .done,
            text: text,
            provider: "tingwu_realtime",
            attempts: 1,
            updatedAt: startedAt.addingTimeInterval(endSec),
            speakerLabel: label
        ))
    }

    var bookmarks: [Bookmark] = []
    bookmarks.reserveCapacity(bookmarkCount)
    for b in 0..<bookmarkCount {
        let offsetSec = Double(b + 1) * (totalDurationSec / Double(bookmarkCount))
        let tmpl = templates[b % templates.count]
        bookmarks.append(Bookmark(
            id: String(format: "bm_%03d", b + 1),
            offsetSec: offsetSec,
            note: "Milestone #\(b + 1) [\(MeetingCoding.formatOffset(offsetSec))]: \(tmpl.keyword) \(tmpl.zhTerm)检查点",
            createdAt: startedAt.addingTimeInterval(offsetSec)
        ))
    }

    let searchQueries: [String] = templates.map(\.keyword) + templates.map(\.zhTerm)

    return LongMeetingBenchWorkload(
        mode: "synthetic-2h",
        sessionTitle: "Synthetic 2-Hour Stability Benchmark",
        asrProvider: "tingwu_realtime",
        audioMode: .dual,
        scenario: scenario,
        meetingDurationSec: totalDurationSec,
        segments: segments,
        bookmarks: bookmarks,
        searchQueries: searchQueries,
        exerciseMCPHandler: false,
        audioURL: nil,
        audioStartSeconds: 0.0,
        audioMaxSeconds: nil,
        predecodedAudioSamples: nil
    )
}

func extractSearchToken(from text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let cleaned = String(trimmed.unicodeScalars.filter { scalar in
        CharacterSet.alphanumerics.contains(scalar)
    })
    guard !cleaned.isEmpty else { return nil }
    let chars = Array(cleaned)
    if chars.count <= 4 {
        return String(chars)
    }
    let midStart = max(0, min(chars.count - 3, chars.count / 3))
    let sliceLen = min(3, chars.count - midStart)
    return String(chars[midStart..<(midStart + sliceLen)])
}

func extractRealSearchQueries(
    from paragraphs: [IndexedReferenceParagraph],
    count: Int = 24
) -> [String] {
    let fallbacks = [
        "我们", "问题", "系统", "方案", "时间", "数据",
        "服务", "接口", "流程", "需求", "测试", "上线",
        "项目", "架构", "模型", "性能", "结果", "确认",
        "安排", "计划", "优化", "模块", "状态", "记录"
    ]
    guard !paragraphs.isEmpty else {
        return Array(fallbacks.prefix(count))
    }

    var queries: [String] = []
    queries.reserveCapacity(count)
    for i in 0..<count {
        let idx = min(paragraphs.count - 1, (i * paragraphs.count) / max(1, count))
        if let token = extractSearchToken(from: paragraphs[idx].paragraph.text) {
            queries.append(token)
        } else {
            queries.append(fallbacks[i % fallbacks.count])
        }
    }
    return queries
}

func buildRealRecordingWorkload(
    paragraphs: [IndexedReferenceParagraph],
    options: ReplayOptions,
    predecodedSamples: [Float]?
) -> LongMeetingBenchWorkload {
    let startedAt = replaySessionStartedAt
    let sortedParagraphs = paragraphs.sorted { lhs, rhs in
        if lhs.paragraph.startMs != rhs.paragraph.startMs {
            return lhs.paragraph.startMs < rhs.paragraph.startMs
        }
        return lhs.originalSequence < rhs.originalSequence
    }

    var segments: [TranscriptSegment] = []
    segments.reserveCapacity(sortedParagraphs.count)
    var maxEndSec = 0.0
    for (idx, item) in sortedParagraphs.enumerated() {
        let p = item.paragraph
        let startSec = Double(p.startMs) / 1000.0
        let endSec = max(startSec, Double(p.endMs) / 1000.0)
        maxEndSec = max(maxEndSec, endSec)
        let label = TranscriptSegment.formatTingwuSpeakerLabel(
            rawSpeakerId: p.speakerId,
            track: .me,
            recordingMode: .micOnly
        )
        segments.append(TranscriptSegment(
            chunkId: String(format: "real_%05d", idx + 1),
            sequence: item.originalSequence,
            speaker: .me,
            startOffsetSec: startSec,
            endOffsetSec: endSec,
            audioFile: "",
            status: .done,
            text: p.text,
            provider: "qianwen_offline",
            attempts: 1,
            updatedAt: startedAt.addingTimeInterval(endSec),
            speakerLabel: label
        ))
    }

    let meetingDurationSec = max(0.0, maxEndSec - options.startSeconds)
    let bookmarkCount: Int
    if segments.isEmpty {
        bookmarkCount = 0
    } else {
        let target = max(1, Int((meetingDurationSec / 180.0).rounded()))
        bookmarkCount = min(60, min(segments.count, target))
    }

    var bookmarks: [Bookmark] = []
    bookmarks.reserveCapacity(bookmarkCount)
    for b in 0..<bookmarkCount {
        let segIdx = min(
            segments.count - 1,
            max(0, Int((Double(b + 1) * Double(segments.count) / Double(bookmarkCount)).rounded(.down)) - 1)
        )
        let offsetSec = segments[segIdx].endOffsetSec
        bookmarks.append(Bookmark(
            id: String(format: "bm_%03d", b + 1),
            offsetSec: offsetSec,
            note: "Real-Recording Checkpoint #\(b + 1) [\(MeetingCoding.formatOffset(offsetSec))]",
            createdAt: startedAt.addingTimeInterval(offsetSec)
        ))
    }

    let audioURL: URL? = options.audioPath.flatMap { path in
        path.isEmpty ? nil : URL(fileURLWithPath: expandTilde(path))
    }

    return LongMeetingBenchWorkload(
        mode: "real-recording",
        sessionTitle: "Real Long-Meeting Stability Benchmark",
        asrProvider: "qianwen_offline",
        audioMode: .micOnly,
        scenario: options.scenario,
        meetingDurationSec: meetingDurationSec,
        segments: segments,
        bookmarks: bookmarks,
        searchQueries: extractRealSearchQueries(from: sortedParagraphs, count: 24),
        exerciseMCPHandler: true,
        audioURL: audioURL,
        audioStartSeconds: options.startSeconds,
        audioMaxSeconds: options.maxSeconds,
        predecodedAudioSamples: predecodedSamples
    )
}

struct BenchSearchSample: Sendable {
    let latencyMs: Double
    let succeeded: Bool
    let hitCount: Int
}

enum BenchTaskOutcome: Sendable {
    case search(BenchSearchSample)
    case vad(VADStreamBenchResult, Double)
}

func executeBenchSearch(
    query: String,
    queryIndex: Int,
    useMCP: Bool,
    store: SessionStore,
    mcpHandler: MCPProtocolHandler?,
    sessionId: String
) async -> BenchSearchSample {
    let clock = ContinuousClock()
    let start = clock.now
    if useMCP, let mcpHandler {
        do {
            let requestPayload: JSONValue = .object([
                "jsonrpc": .string("2.0"),
                "id": .int(queryIndex + 1),
                "method": .string("tools/call"),
                "params": .object([
                    "name": .string("search_transcripts"),
                    "arguments": .object([
                        "query": .string(query),
                        "session_id": .string(sessionId),
                        "limit": .int(20)
                    ])
                ])
            ])
            let reqData = try JSONEncoder().encode(requestPayload)
            guard let respData = await mcpHandler.handleMessage(reqData) else {
                return BenchSearchSample(
                    latencyMs: durationToMs(clock.now - start),
                    succeeded: false,
                    hitCount: 0
                )
            }
            let rpcResponse = try JSONDecoder().decode(JSONRPCResponse.self, from: respData)
            let isToolError = rpcResponse.result?.objectValue?["isError"]?.boolValue ?? false
            let ok = (rpcResponse.error == nil && rpcResponse.result != nil && !isToolError)
            var hitCount = 0
            if let text = rpcResponse.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue,
               let payloadData = text.data(using: .utf8),
               let payloadObj = try? JSONDecoder().decode(JSONValue.self, from: payloadData),
               let count = payloadObj.objectValue?["count"]?.intValue {
                hitCount = count
            }
            return BenchSearchSample(
                latencyMs: durationToMs(clock.now - start),
                succeeded: ok,
                hitCount: hitCount
            )
        } catch {
            return BenchSearchSample(
                latencyMs: durationToMs(clock.now - start),
                succeeded: false,
                hitCount: 0
            )
        }
    } else {
        do {
            let result = try await store.searchTranscriptsFiltered(
                query: query,
                sessionId: sessionId,
                limit: 20,
                excludeEgressDisabled: true
            )
            return BenchSearchSample(
                latencyMs: durationToMs(clock.now - start),
                succeeded: true,
                hitCount: result.hits.count
            )
        } catch {
            return BenchSearchSample(
                latencyMs: durationToMs(clock.now - start),
                succeeded: false,
                hitCount: 0
            )
        }
    }
}

func runLongMeetingStabilityBench(
    _ workload: LongMeetingBenchWorkload
) async throws -> LongMeetingBenchReport {
    let tempBaseDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mc-replay-longbench-\(UUID().uuidString)", isDirectory: true)
    defer {
        try? FileManager.default.removeItem(at: tempBaseDir)
    }

    let store = SessionStore(baseDirectory: tempBaseDir, markdownDebounceSeconds: 2.0)
    let mcpHandler: MCPProtocolHandler? = workload.exerciseMCPHandler
        ? MCPProtocolHandler(store: store)
        : nil

    let startedAt = replaySessionStartedAt
    let meta = try await store.createSession(
        title: workload.sessionTitle,
        scenario: workload.scenario,
        audioMode: workload.audioMode,
        captureEngine: .processTap,
        asrProvider: workload.asrProvider,
        startedAt: startedAt
    )
    let sessionId = meta.sessionId

    let totalSegments = workload.segments.count
    let totalBookmarks = workload.bookmarks.count
    let queries = workload.searchQueries
    let waveCount = 6
    let queriesPerWave = max(1, (queries.count + waveCount - 1) / waveCount)

    var bookmarkTriggers: [Int] = []
    bookmarkTriggers.reserveCapacity(totalBookmarks)
    if totalSegments > 0 && totalBookmarks > 0 {
        for b in 0..<totalBookmarks {
            let triggerIdx = min(
                totalSegments - 1,
                max(0, Int((Double(b + 1) * Double(totalSegments) / Double(totalBookmarks)).rounded(.down)) - 1)
            )
            bookmarkTriggers.append(triggerIdx)
        }
    }

    var waveTriggers: [Int] = []
    waveTriggers.reserveCapacity(waveCount)
    if totalSegments > 0 {
        for w in 0..<waveCount {
            let triggerIdx = min(
                totalSegments - 1,
                max(0, Int((Double(totalSegments) * Double(w + 1) / (Double(waveCount) + 0.5)).rounded(.down)) - 1)
            )
            waveTriggers.append(triggerIdx)
        }
    } else {
        waveTriggers = Array(repeating: -1, count: waveCount)
    }

    let clock = ContinuousClock()
    var peakResidentMB = readProcessPeakResidentMB()
    var appendLatenciesMs: [Double] = []
    appendLatenciesMs.reserveCapacity(totalSegments)
    var searchSamples: [BenchSearchSample] = []
    searchSamples.reserveCapacity(queries.count)
    var vadResult: VADStreamBenchResult? = nil
    var totalIngestMs = 0.0
    var finalMarkdownFlushMs = 0.0

    try await withThrowingTaskGroup(of: BenchTaskOutcome.self) { group in
        if let audioURL = workload.audioURL {
            let startSec = workload.audioStartSeconds
            let maxSec = workload.audioMaxSeconds
            let predecoded = workload.predecodedAudioSamples
            group.addTask {
                let res: VADStreamBenchResult
                if let samples = predecoded {
                    res = runVADOnDecodedSamples(samples)
                } else {
                    res = try streamAudioThroughVAD(
                        url: audioURL,
                        startSeconds: startSec,
                        maxSeconds: maxSec
                    )
                }
                return .vad(res, readProcessPeakResidentMB())
            }
        }

        func enqueueWave(_ waveIndex: Int) {
            let startIdx = waveIndex * queriesPerWave
            guard startIdx < queries.count else { return }
            let endIdx = min(queries.count, startIdx + queriesPerWave)
            for qIdx in startIdx..<endIdx {
                let query = queries[qIdx]
                let useMCP = workload.exerciseMCPHandler && (qIdx % 2 == 1)
                group.addTask {
                    let sample = await executeBenchSearch(
                        query: query,
                        queryIndex: qIdx,
                        useMCP: useMCP,
                        store: store,
                        mcpHandler: mcpHandler,
                        sessionId: sessionId
                    )
                    return .search(sample)
                }
            }
        }

        var nextBookmarkIdx = 0
        var nextWaveIdx = 0
        let ingestStart = clock.now

        for (idx, seg) in workload.segments.enumerated() {
            let appendStart = clock.now
            try await store.appendSegment(seg, sessionId: sessionId)
            appendLatenciesMs.append(durationToMs(clock.now - appendStart))

            while nextBookmarkIdx < bookmarkTriggers.count && bookmarkTriggers[nextBookmarkIdx] == idx {
                try await store.appendBookmark(workload.bookmarks[nextBookmarkIdx], sessionId: sessionId)
                nextBookmarkIdx += 1
            }

            while nextWaveIdx < waveTriggers.count && waveTriggers[nextWaveIdx] == idx {
                enqueueWave(nextWaveIdx)
                nextWaveIdx += 1
            }

            if (idx + 1) % 200 == 0 {
                peakResidentMB = max(peakResidentMB, readProcessPeakResidentMB())
            }
        }

        while nextBookmarkIdx < totalBookmarks {
            try await store.appendBookmark(workload.bookmarks[nextBookmarkIdx], sessionId: sessionId)
            nextBookmarkIdx += 1
        }
        totalIngestMs = durationToMs(clock.now - ingestStart)

        while nextWaveIdx < waveCount {
            enqueueWave(nextWaveIdx)
            nextWaveIdx += 1
        }

        // Measure final full transcript.md flush immediately after ingestion finishes
        // (before the 2.0s debounce timer can auto-flush while waiting for slow search tasks).
        let flushStart = clock.now
        try await store.flushTranscriptMarkdown(sessionId: sessionId)
        finalMarkdownFlushMs = durationToMs(clock.now - flushStart)

        for try await outcome in group {
            switch outcome {
            case .search(let sample):
                searchSamples.append(sample)
            case .vad(let res, let vadPeakMB):
                vadResult = res
                peakResidentMB = max(peakResidentMB, vadPeakMB)
            }
        }
    }

    let effectiveDurationSec = workload.meetingDurationSec > 0
        ? workload.meetingDurationSec
        : (vadResult?.audioDurationSec ?? 0.0)
    let endedMeta = try await store.endSession(
        sessionId: sessionId,
        endedAt: startedAt.addingTimeInterval(effectiveDurationSec)
    )

    let loaded = try await store.loadSession(sessionId: sessionId)
    let sessionDir = await store.sessionDirectory(for: sessionId)
    let transcriptMDURL = sessionDir.appendingPathComponent("transcript.md")
    let transcriptMDBytes = (try? FileManager.default.attributesOfItem(atPath: transcriptMDURL.path)[.size] as? NSNumber)?.intValue ?? 0

    // Post-ingest verification search confirms final persisted index returns matches.
    let verifyQuery = queries.first ?? "Kubernetes"
    let postSearchHits = try await store.searchTranscriptsFiltered(
        query: verifyQuery,
        sessionId: sessionId,
        limit: 20,
        excludeEgressDisabled: true
    ).hits.count

    peakResidentMB = max(peakResidentMB, readProcessPeakResidentMB())

    let sortedAppendMs = appendLatenciesMs.sorted()
    let sortedSearchMs = searchSamples.map(\.latencyMs).sorted()
    let allSearchesSucceeded = searchSamples.count == queries.count && searchSamples.allSatisfy(\.succeeded)
    let postSearchOK = totalSegments == 0 || postSearchHits > 0
    let passedIntegrityCheck =
        loaded.segments.count == totalSegments
        && loaded.bookmarks.count == totalBookmarks
        && endedMeta.status == .ended
        && loaded.metadata.status == .ended
        && transcriptMDBytes > 0
        && allSearchesSucceeded
        && postSearchOK

    return LongMeetingBenchReport(
        mode: workload.mode,
        meetingDurationSec: round2(effectiveDurationSec),
        segmentCount: totalSegments,
        bookmarkCount: totalBookmarks,
        totalIngestMs: round2(totalIngestMs),
        appendP50Ms: round3(percentile(sortedAppendMs, 0.50)),
        appendP95Ms: round3(percentile(sortedAppendMs, 0.95)),
        appendMaxMs: round3(sortedAppendMs.last ?? 0.0),
        finalMarkdownFlushMs: round2(finalMarkdownFlushMs),
        concurrentSearchCount: searchSamples.count,
        searchP50Ms: round3(percentile(sortedSearchMs, 0.50)),
        searchP95Ms: round3(percentile(sortedSearchMs, 0.95)),
        transcriptMarkdownBytes: transcriptMDBytes,
        verifiedSegmentCount: loaded.segments.count,
        peakResidentMB: round2(peakResidentMB),
        passedIntegrityCheck: passedIntegrityCheck,
        vadAudioDurationSec: vadResult.map { round2($0.audioDurationSec) },
        vadChunkCount: vadResult?.chunkCount,
        vadElapsedMs: vadResult.map { round2($0.elapsedMs) }
    )
}

// MARK: - Markdown Formatting

func escapeMarkdownTableCell(_ raw: String) -> String {
    raw
        .replacingOccurrences(of: "|", with: "\\|")
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func formatCardLaneBadge(_ card: ReplayedCardRecord) -> String {
    let laneLabel = (card.lane == "fast") ? "快" : "慢"
    let kindLabel: String
    switch card.kind {
    case "concept": kindLabel = "概念"
    case "extension": kindLabel = "扩展"
    case "caution": kindLabel = "注意"
    default: kindLabel = card.kind
    }
    if let pri = card.priority?.uppercased(), !pri.isEmpty {
        return "\(laneLabel) · \(kindLabel) (\(pri))"
    }
    return "\(laneLabel) · \(kindLabel)"
}

func formatAnchorSequencesLabel(_ seqs: [Int]) -> String {
    guard let first = seqs.first else { return "" }
    if seqs.count == 1 {
        return "seq \(first)"
    }
    let last = seqs.last ?? first
    return "seq \(first)-\(last)"
}

func renderCardsTimelineLines(_ cards: [ReplayedCardRecord]) -> [String] {
    var lines: [String] = []
    lines.append("### 过程卡片时间线（原话锚点对照）")
    lines.append("")
    lines.append("| 弹出时刻 | 通道/级别 | 原话锚点 | 卡片标题与正文 |")
    lines.append("| :--- | :--- | :--- | :--- |")
    for card in cards {
        let timeCell = "\(card.simTime) (R\(card.round))"
        let laneCell = escapeMarkdownTableCell(formatCardLaneBadge(card))
        let seqLabel = formatAnchorSequencesLabel(card.anchorSequences)
        let anchorHeader = seqLabel.isEmpty ? "[\(card.anchorTime)]" : "[\(card.anchorTime) · \(seqLabel)]"
        let excerpt = escapeMarkdownTableCell(card.anchorExcerpt)
        let anchorCell = excerpt.isEmpty ? anchorHeader : "\(anchorHeader) \(excerpt)"
        let titleEsc = escapeMarkdownTableCell(card.title)
        let bodyEsc = escapeMarkdownTableCell(card.body)
        let titlePrefix: String
        if let term = card.term?.trimmingCharacters(in: .whitespacesAndNewlines),
           !term.isEmpty,
           term.caseInsensitiveCompare(card.title) != .orderedSame {
            titlePrefix = "**\(titleEsc)** (`\(escapeMarkdownTableCell(term))`)"
        } else {
            titlePrefix = "**\(titleEsc)**"
        }
        let cardCell = "\(titlePrefix)<br>\(bodyEsc)"
        lines.append("| \(timeCell) | \(laneCell) | \(anchorCell) | \(cardCell) |")
    }
    lines.append("")
    return lines
}

func renderStandaloneCardsMarkdown(report: FullReplayReport, sidebar: SidebarReplayReport) -> String {
    var lines: [String] = []
    lines.append("# Meeting Copilot 过程卡片时间线")
    lines.append("")
    lines.append("- **Generated At**: \(report.generatedAt)")
    if let ref = report.referencePath { lines.append("- **Reference**: `\(ref)`") }
    if let start = report.startSeconds {
        lines.append("- **Start Seconds**: \(start)s (\(MeetingCoding.formatOffset(start)))")
    }
    if let cap = report.maxSeconds { lines.append("- **Max Seconds**: \(cap)s") }
    if let glossaryPath = report.glossaryPath { lines.append("- **Glossary**: `\(glossaryPath)`") }
    lines.append("")
    lines.append("## 指标汇总")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("| :--- | ---: |")
    lines.append("| Backend / Scenario | \(sidebar.backendMode) / \(sidebar.scenario) |")
    lines.append("| Max Cautions / Round | \(sidebar.maxCautionsPerRound) |")
    lines.append("| Glossary Chars | \(sidebar.glossaryChars) |")
    lines.append("| Simulated Duration / Paragraphs | \(sidebar.simulatedDurationSec)s / \(sidebar.paragraphCount) |")
    lines.append("| Fast / Slow Lane Triggers | \(sidebar.fastLaneTriggers) / \(sidebar.slowLaneTriggers) |")
    lines.append("| Cards Emitted (Concept / Extension / Caution) | \(sidebar.totalCardsEmitted) (\(sidebar.conceptCardCount) / \(sidebar.extensionCardCount) / \(sidebar.cautionCardCount)) |")
    lines.append("| Caution Priority (P0 / P1) | \(sidebar.p0CautionCount) / \(sidebar.p1CautionCount) |")
    lines.append("| Suppression (Raw Drafts → Dedup / Cap) | \(sidebar.rawDraftsProduced) → \(sidebar.deduplicatedDraftCount) dedup / \(sidebar.cappedDraftCount) capped |")
    lines.append("| Quiet Gate (NO_INSIGHT / Emitting Rounds) | \(sidebar.quietGateRounds) / \(sidebar.emittingRounds) |")
    lines.append("| Fast Latency P50 / P95 | \(sidebar.fastLatencyP50Sec.map { "\($0)s" } ?? "N/A") / \(sidebar.fastLatencyP95Sec.map { "\($0)s" } ?? "N/A") |")
    lines.append("| Slow Latency P50 / P95 | \(sidebar.slowLatencyP50Sec.map { "\($0)s" } ?? "N/A") / \(sidebar.slowLatencyP95Sec.map { "\($0)s" } ?? "N/A") |")
    lines.append("")

    if sidebar.emittedCards.isEmpty {
        lines.append("### 过程卡片时间线（原话锚点对照）")
        lines.append("")
        lines.append("_本轮回放未触发任何过程卡片（全静默）。_")
        lines.append("")
    } else {
        lines.append(contentsOf: renderCardsTimelineLines(sidebar.emittedCards))
    }
    return lines.joined(separator: "\n")
}

func renderMarkdownReport(_ report: FullReplayReport) -> String {
    var lines: [String] = []
    lines.append("# Meeting Copilot Replay Backtest Report")
    lines.append("")
    lines.append("- **Generated At**: \(report.generatedAt)")
    if let audio = report.audioPath { lines.append("- **Audio**: `\(audio)`") }
    if let ref = report.referencePath { lines.append("- **Reference**: `\(ref)`") }
    if let start = report.startSeconds {
        lines.append("- **Start Seconds**: \(start)s (\(MeetingCoding.formatOffset(start)))")
    }
    if let cap = report.maxSeconds { lines.append("- **Max Seconds**: \(cap)s") }
    if let glossaryPath = report.glossaryPath { lines.append("- **Glossary**: `\(glossaryPath)`") }
    lines.append("")

    if let vad = report.vadBacktest {
        lines.append("## 1. EnergyVADChunker Backtest")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| :--- | ---: |")
        lines.append("| Audio Duration | \(vad.audioDurationSec)s |")
        lines.append("| Chunks Emitted | \(vad.chunkCount) |")
        lines.append("| Duration Min / Median / P95 / Max | \(vad.minChunkDurationSec)s / \(vad.medianChunkDurationSec)s / \(vad.p95ChunkDurationSec)s / \(vad.maxChunkDurationSec)s |")
        lines.append("| Hard-Cut Count (%) | \(vad.hardCutCount) (\(vad.hardCutPercent)%) |")
        lines.append("| Overall / Median / Max Frame RMS | \(vad.overallRMS) / \(vad.medianFrameRMS) / \(vad.maxFrameRMS) |")
        lines.append("| Final Noise Floor / Speech Threshold | \(vad.finalNoiseFloorRMS) / \(vad.finalSpeechThresholdRMS) |")
        if let cov = vad.referenceSpeechCoveragePercent, let hit = vad.referenceParagraphHitRatePercent {
            lines.append("| Speech Coverage vs Reference | \(cov)% (Paragraph ≥50% hit: \(hit)%) |")
        }
        lines.append("")
    }

    if let tw = report.tingwuLive {
        lines.append("## 2. TingwuRealtimeClient Live Replay")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| :--- | ---: |")
        lines.append("| Audio Replayed | \(tw.audioDurationSec)s |")
        lines.append("| Handshake Latency | \(tw.handshakeMs) ms |")
        lines.append("| First Intermediate Token | \(tw.firstIntermediateTokenMs.map { "\($0) ms" } ?? "N/A") |")
        lines.append("| Intermediate / SentenceEnd Events | \(tw.intermediateEventCount) / \(tw.sentenceEndCount) |")
        lines.append("| Speakers Detected | \(tw.detectedSpeakers.isEmpty ? "None" : tw.detectedSpeakers.joined(separator: ", ")) |")
        lines.append("| Total Transcript Chars | \(tw.totalTranscriptChars) |")
        if let dice = tw.referenceBigramDiceSimilarity, let f1 = tw.referenceCharF1Similarity {
            lines.append("| Similarity vs Reference (Dice / Char F1) | \(dice)% / \(f1)% |")
        }
        if let mid = tw.ticketMinutesId {
            lines.append("| Cloud Ticket | `\(mid)` (cleanedUp=\(tw.ticketCleanedUp)) |")
        }
        if let err = tw.errorMessage {
            lines.append("| Error | \(err) |")
        }
        lines.append("")
    }

    if let sb = report.sidebarReplay {
        lines.append("## 3. SidebarInsightEngine Replay")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| :--- | ---: |")
        lines.append("| Backend / Scenario | \(sb.backendMode) / \(sb.scenario) |")
        lines.append("| Max Cautions / Round | \(sb.maxCautionsPerRound) |")
        lines.append("| Glossary Chars | \(sb.glossaryChars) |")
        lines.append("| Simulated Duration / Paragraphs | \(sb.simulatedDurationSec)s / \(sb.paragraphCount) |")
        lines.append("| Fast / Slow Lane Triggers | \(sb.fastLaneTriggers) / \(sb.slowLaneTriggers) |")
        lines.append("| Cards Emitted (Concept / Extension / Caution) | \(sb.totalCardsEmitted) (\(sb.conceptCardCount) / \(sb.extensionCardCount) / \(sb.cautionCardCount)) |")
        lines.append("| Caution Priority (P0 / P1) | \(sb.p0CautionCount) / \(sb.p1CautionCount) |")
        lines.append("| Suppression (Raw Drafts → Dedup / Cap) | \(sb.rawDraftsProduced) → \(sb.deduplicatedDraftCount) dedup / \(sb.cappedDraftCount) capped |")
        lines.append("| Quiet Gate (NO_INSIGHT / Emitting Rounds) | \(sb.quietGateRounds) / \(sb.emittingRounds) |")
        lines.append("| Fast Latency P50 / P95 | \(sb.fastLatencyP50Sec.map { "\($0)s" } ?? "N/A") / \(sb.fastLatencyP95Sec.map { "\($0)s" } ?? "N/A") |")
        lines.append("| Slow Latency P50 / P95 | \(sb.slowLatencyP50Sec.map { "\($0)s" } ?? "N/A") / \(sb.slowLatencyP95Sec.map { "\($0)s" } ?? "N/A") |")
        lines.append("")

        if !sb.emittedCards.isEmpty {
            lines.append(contentsOf: renderCardsTimelineLines(sb.emittedCards))
        }
    }

    if let sum = report.summaryReplay {
        lines.append("## 4. PostMeetingSummarizer Replay")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| :--- | ---: |")
        lines.append("| Backend / Scenario | \(sum.backendMode) / \(sum.scenario) |")
        lines.append("| Transcript Chars / Chunks | \(sum.transcriptChars) / \(sum.chunkCount) |")
        lines.append("| Injected Sidebar Cards | \(sum.injectedCardCount) |")
        lines.append("| Glossary Chars | \(sum.glossaryChars) |")
        lines.append("| Summary Chars | \(sum.summaryChars) |")
        lines.append("| Timestamp Citations | \(sum.timestampCitationCount) |")
        if let outPath = sum.summaryOutPath {
            lines.append("| Summary Output | `\(outPath)` |")
        }
        lines.append("")
        if !sum.summaryPreview.isEmpty {
            lines.append("### 终稿纪要预览")
            lines.append("")
            lines.append("```markdown")
            lines.append(sum.summaryPreview)
            lines.append("```")
            lines.append("")
        }
    }

    if let bench = report.longMeetingBench {
        lines.append("## 5. Long-Meeting Stability & Performance Benchmark")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| :--- | ---: |")
        lines.append("| Benchmark Mode | \(bench.mode) |")
        lines.append("| Meeting Duration | \(bench.meetingDurationSec)s (\(MeetingCoding.formatOffset(bench.meetingDurationSec))) |")
        lines.append("| Segments / Bookmarks Ingested | \(bench.segmentCount) / \(bench.bookmarkCount) |")
        lines.append("| Total Ingest Wall Time | \(bench.totalIngestMs) ms |")
        lines.append("| Append Latency (P50 / P95 / Max) | \(bench.appendP50Ms) ms / \(bench.appendP95Ms) ms / \(bench.appendMaxMs) ms |")
        lines.append("| Final Markdown Flush Latency | \(bench.finalMarkdownFlushMs) ms |")
        lines.append("| Concurrent Searches | \(bench.concurrentSearchCount) |")
        lines.append("| Concurrent Search Latency (P50 / P95) | \(bench.searchP50Ms) ms / \(bench.searchP95Ms) ms |")
        lines.append("| Transcript Markdown Size | \(bench.transcriptMarkdownBytes) bytes |")
        lines.append("| Verified Segments (Post-Reload) | \(bench.verifiedSegmentCount) / \(bench.segmentCount) |")
        lines.append("| Peak Resident Memory (RSS) | \(bench.peakResidentMB) MB |")
        if let vadChunks = bench.vadChunkCount,
           let vadDur = bench.vadAudioDurationSec,
           let vadMs = bench.vadElapsedMs {
            lines.append("| Concurrent VAD Backtest | \(vadChunks) chunks (\(vadDur)s in \(vadMs) ms) |")
        }
        lines.append("| Integrity Check | \(bench.passedIntegrityCheck ? "PASS" : "FAIL") |")
        lines.append("")
    }

    return lines.joined(separator: "\n")
}

func writeFileAtomically(data: Data, toPath rawPath: String) throws {
    let outURL = URL(fileURLWithPath: expandTilde(rawPath))
    try FileManager.default.createDirectory(
        at: outURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try data.write(to: outURL, options: [.atomic])
}

// MARK: - Main Entry Point

let options = parseArgs(Array(CommandLine.arguments.dropFirst()))

if !options.runVADBacktest
    && !options.runTingwuLive
    && !options.runSidebarReplay
    && !options.runSummaryReplay
    && !options.runStressTest2h
    && !options.runLongMeetingBench {
    fputs("Error: specify at least one mode (--vad-backtest, --tingwu-live, --sidebar-replay, --summary-replay, --stress-test-2h, or --long-meeting-bench).\n\n", stderr)
    printUsage()
    Darwin.exit(2)
}

do {
    let loadedGlossary: String?
    if let glossaryPath = options.glossaryPath {
        loadedGlossary = try loadGlossary(path: glossaryPath)
    } else {
        loadedGlossary = nil
    }

    let referenceParagraphs: [IndexedReferenceParagraph]?
    if let refPath = options.referencePath {
        referenceParagraphs = try loadReferenceParagraphs(
            path: refPath,
            startSeconds: options.startSeconds,
            maxSeconds: options.maxSeconds
        )
    } else {
        referenceParagraphs = nil
    }

    let audioAlignedReferenceParagraphs = referenceParagraphs.map {
        shiftReferenceParagraphs($0.map(\.paragraph), byMinusSeconds: options.startSeconds)
    }

    var decodedSamples: [Float]? = nil
    if options.runVADBacktest || options.runTingwuLive {
        guard let audioPath = options.audioPath, !audioPath.isEmpty else {
            fputs("Error: --audio <path> is required for --vad-backtest / --tingwu-live\n", stderr)
            Darwin.exit(2)
        }
        let audioURL = URL(fileURLWithPath: expandTilde(audioPath))
        decodedSamples = try decodeAudioTo16kMono(
            url: audioURL,
            startSeconds: options.startSeconds,
            maxSeconds: options.maxSeconds
        )
    }

    var report = FullReplayReport(
        generatedAt: ISO8601DateFormatter().string(from: Date()),
        audioPath: options.audioPath,
        referencePath: options.referencePath,
        startSeconds: options.startSeconds > 0 ? options.startSeconds : nil,
        maxSeconds: options.maxSeconds,
        glossaryPath: options.glossaryPath
    )

    if options.runVADBacktest, let samples = decodedSamples {
        report.vadBacktest = runVADBacktest(
            samples: samples,
            referenceParagraphs: audioAlignedReferenceParagraphs
        )
    }

    if options.runTingwuLive, let samples = decodedSamples {
        report.tingwuLive = try await runTingwuLiveReplay(
            samples: samples,
            options: options,
            referenceParagraphs: audioAlignedReferenceParagraphs
        )
    }

    var emittedSidebarCards: [InsightCard] = []
    if options.runSidebarReplay {
        guard let ref = referenceParagraphs else {
            fputs("Error: --reference <audio_get.json> is required for --sidebar-replay\n", stderr)
            Darwin.exit(2)
        }
        let sidebarOutcome = try await runSidebarReplay(
            paragraphs: ref,
            options: options,
            glossary: loadedGlossary
        )
        report.sidebarReplay = sidebarOutcome.report
        emittedSidebarCards = sidebarOutcome.emittedCards

        if let cardsOutPath = options.cardsOutPath {
            let cardsMD = renderStandaloneCardsMarkdown(report: report, sidebar: sidebarOutcome.report)
            try writeFileAtomically(data: Data((cardsMD + "\n").utf8), toPath: cardsOutPath)
        }
    } else if options.cardsOutPath != nil {
        fputs("Warning: --cards-out ignored because --sidebar-replay was not enabled.\n", stderr)
    }

    if options.runSummaryReplay {
        guard let ref = referenceParagraphs else {
            fputs("Error: --reference <audio_get.json> is required for --summary-replay\n", stderr)
            Darwin.exit(2)
        }
        let summaryOutcome = try await runSummaryReplay(
            paragraphs: ref,
            options: options,
            emittedSidebarCards: emittedSidebarCards,
            glossary: loadedGlossary
        )
        report.summaryReplay = summaryOutcome.report

        if let summaryOutPath = options.summaryOutPath {
            try writeFileAtomically(
                data: Data((summaryOutcome.summaryMarkdown + "\n").utf8),
                toPath: summaryOutPath
            )
        }
    } else if options.summaryOutPath != nil {
        fputs("Warning: --summary-out ignored because --summary-replay was not enabled.\n", stderr)
    }

    if options.runStressTest2h {
        let workload = buildSynthetic2HourWorkload(scenario: options.scenario)
        report.longMeetingBench = try await runLongMeetingStabilityBench(workload)
    } else if options.runLongMeetingBench {
        guard let ref = referenceParagraphs else {
            fputs("Error: --reference <audio_get.json> is required for --long-meeting-bench\n", stderr)
            Darwin.exit(2)
        }
        let workload = buildRealRecordingWorkload(
            paragraphs: ref,
            options: options,
            predecodedSamples: decodedSamples
        )
        report.longMeetingBench = try await runLongMeetingStabilityBench(workload)
    }

    let markdown = renderMarkdownReport(report)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let jsonData = try encoder.encode(report)
    let jsonString = String(data: jsonData, encoding: .utf8) ?? "{}"

    if let jsonOutPath = options.jsonOutPath {
        try writeFileAtomically(data: jsonData, toPath: jsonOutPath)
    }

    if options.jsonOutput {
        fputs(markdown + "\n", stderr)
        print(jsonString)
    } else {
        print(markdown)
    }
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    Darwin.exit(1)
}
