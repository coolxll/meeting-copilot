import Foundation

// MARK: - Core Enums

public enum SpeakerTrack: String, Codable, Sendable, CaseIterable, Hashable {
    case remote = "remote"
    case me = "me"

    public var displayName: String {
        switch self {
        case .remote: return "对方"
        case .me: return "我"
        }
    }
}

public enum RecordingMode: String, Codable, Sendable, CaseIterable, Hashable {
    case dual = "dual"
    case micOnly = "mic_only"

    public var displayName: String {
        switch self {
        case .dual: return "双轨"
        case .micOnly: return "纯麦"
        }
    }
}

public enum CaptureEngineKind: String, Codable, Sendable, CaseIterable, Hashable {
    case processTap = "process_tap"
    case screenCaptureKit = "screen_capture_kit"

    public var displayName: String {
        switch self {
        case .processTap: return "Core Audio Process Tap"
        case .screenCaptureKit: return "ScreenCaptureKit (蓝牙兜底)"
        }
    }
}

public enum AudioChunkFormat: String, Codable, Sendable, CaseIterable, Hashable {
    case aac = "m4a"
    case wav = "wav"

    public var fileExtension: String { rawValue }

    public var mimeType: String {
        switch self {
        case .aac: return "audio/mp4"
        case .wav: return "audio/wav"
        }
    }

    public var displayName: String {
        switch self {
        case .aac: return "AAC (.m4a, 32 kbps)"
        case .wav: return "PCM WAV (.wav, 16-bit)"
        }
    }
}

public enum EchoGuardMode: String, Codable, Sendable, CaseIterable, Hashable {
    case auto = "auto"
    case on = "on"
    case off = "off"

    public var displayName: String {
        switch self {
        case .auto: return "自动（外放启用）"
        case .on: return "始终开启"
        case .off: return "关闭"
        }
    }
}

public enum ScenarioProfile: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case auto = "auto"
    case techReview = "tech_review"
    case productReview = "product_review"
    case interview = "interview"
    case oneOnOne = "one_on_one"
    case offline = "offline"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "自动判断"
        case .techReview: return "技术评审"
        case .productReview: return "需求评审"
        case .interview: return "技术面试"
        case .oneOnOne: return "1v1 / 同步"
        case .offline: return "线下分享"
        }
    }

    public var shortHint: String {
        switch self {
        case .auto: return "开录后自动识别类型，无需提前挑选"
        case .techReview: return "聚焦方案权衡、边界风险与追问"
        case .productReview: return "聚焦业务目标、范围边界、异常流与验收标准"
        case .interview: return "聚焦原理深挖、反例与评估依据"
        case .oneOnOne: return "聚焦诉求对齐、承诺与 Action Items"
        case .offline: return "聚焦核心论点、数据与干货提炼"
        }
    }

    public var roleInstruction: String {
        switch self {
        case .auto:
            return "你是一名实时会议 AI 参谋。请根据对话内容自动适配会议语境（技术评审/需求评审/技术面试/1v1同步/线下分享），提炼核心风险、关键追问点与高信噪比行动建议。"
        case .techReview:
            return "你是一名资深架构师兼技术评审参谋。请聚焦方案权衡、隐藏边界风险、性能/一致性隐患与更优解，给出可直接插话追问的简洁要点。"
        case .productReview:
            return "你是一名资深产品与研发协作参谋。请聚焦业务目标与核心指标、需求范围与不做清单（Scope/Non-goals）、交互与异常分支漏项、跨团队依赖及验收标准（AC），给出可直接插话澄清的简洁要点。"
        case .interview:
            return "你是一名资深技术面试参谋。请基于候选人或面试官的实时表述，快速识别原理深挖点、边界反例与结构化评估依据，避免泛泛套话。"
        case .oneOnOne:
            return "你是一名高效沟通与项目推进参谋。请提炼隐含诉求、对齐风险、关键承诺与明确的后续 Action Items。"
        case .offline:
            return "你是一名信息提炼与知识整理助手。请抽取核心论点、关键数据与可复用的实践方法，保持高信噪比。"
        }
    }

    /// Scenario-aware default for Fast Lane (concept & extension cards): ON across all scenarios.
    public var defaultFastLaneEnabled: Bool {
        true
    }

    /// Scenario-aware default for Slow Lane (caution / proactive advisor cards):
    /// Auto, Tech Review, Product Review & 1v1 ON; Interview & Offline OFF unless user overrides.
    public var defaultSlowLaneEnabled: Bool {
        switch self {
        case .auto, .techReview, .productReview, .oneOnOne:
            return true
        case .interview, .offline:
            return false
        }
    }

    /// Alias preserved for compatibility; mirrors `defaultSlowLaneEnabled`.
    public var defaultProactiveRadarEnabled: Bool {
        defaultSlowLaneEnabled
    }
}

public enum SessionStatus: String, Codable, Sendable, Hashable {
    case recording = "recording"
    case paused = "paused"
    case ended = "ended"
}

public enum SegmentStatus: String, Codable, Sendable, Hashable {
    case pending = "pending"
    case transcribing = "transcribing"
    case done = "done"
    case failed = "failed"
    case skippedEmpty = "skipped_empty"
}

// MARK: - Domain Records

public struct MeetingChapter: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let startMs: Int
    public let endMs: Int
    public let headline: String
    public let summary: String

    private enum CodingKeys: String, CodingKey {
        case id
        case startMs
        case endMs
        case headline
        case summary
    }

    public init(
        id: String = UUID().uuidString,
        startMs: Int,
        endMs: Int,
        headline: String,
        summary: String
    ) {
        self.id = id
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs, endMs)
        self.headline = headline
        self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedStart = max(0, try container.decodeIfPresent(Int.self, forKey: .startMs) ?? 0)
        let decodedEnd = max(decodedStart, try container.decodeIfPresent(Int.self, forKey: .endMs) ?? decodedStart)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? "ch_\(decodedStart)"
        self.startMs = decodedStart
        self.endMs = decodedEnd
        self.headline = try container.decodeIfPresent(String.self, forKey: .headline) ?? ""
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
    }
}

public struct SteeringAnchor: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public var text: String
    public let createdAt: Date
    public var resolved: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case text
        case createdAt
        case resolved
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.text = try container.decode(String.self, forKey: .text)
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.resolved = try container.decodeIfPresent(Bool.self, forKey: .resolved) ?? false
    }

    public init(
        id: String = UUID().uuidString,
        text: String,
        createdAt: Date = Date(),
        resolved: Bool = false
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.resolved = resolved
    }
}

public struct SessionMetadata: Codable, Sendable, Equatable, Identifiable {
    public let sessionId: String
    public var title: String
    public var scenario: ScenarioProfile
    public var audioMode: RecordingMode
    public var captureEngine: CaptureEngineKind
    public var asrProvider: String
    public let startedAt: Date
    public var endedAt: Date?
    public var status: SessionStatus
    public var audioRetentionDays: Int
    public var audioArchivedPath: String?
    public var preMeetingContext: String?
    public var boundDirs: [String]
    public var contextFiles: [String]
    public var sidebarPaused: Bool
    public var aiEgressDisabled: Bool
    public var audioCleanedAt: Date?
    public var chapters: [MeetingChapter]
    public var offlineRefinedAt: Date?
    public var pendingRefinementMinutesId: String?
    public var steeringAnchors: [SteeringAnchor]
    public var speakerAliases: [String: String]
    public var speakerForwardAliasRules: [SpeakerForwardAliasRule]

    public var id: String { sessionId }
    public var primaryBoundDir: String? { boundDirs.first }

    private enum CodingKeys: String, CodingKey {
        case sessionId
        case title
        case scenario
        case audioMode
        case captureEngine
        case asrProvider
        case startedAt
        case endedAt
        case status
        case audioRetentionDays
        case audioArchivedPath
        case preMeetingContext
        case boundDirs
        case contextFiles
        case sidebarPaused
        case aiEgressDisabled
        case audioCleanedAt
        case chapters
        case offlineRefinedAt
        case pendingRefinementMinutesId
        case steeringAnchors
        case speakerAliases
        case speakerForwardAliasRules
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case boundRepoPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        self.sessionId = try container.decode(String.self, forKey: .sessionId)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? "Untitled Meeting"
        self.scenario = try container.decodeIfPresent(ScenarioProfile.self, forKey: .scenario) ?? .techReview
        self.audioMode = try container.decodeIfPresent(RecordingMode.self, forKey: .audioMode) ?? .dual
        self.captureEngine = try container.decodeIfPresent(CaptureEngineKind.self, forKey: .captureEngine) ?? .processTap
        self.asrProvider = try container.decodeIfPresent(String.self, forKey: .asrProvider) ?? "auto"
        self.startedAt = try container.decode(Date.self, forKey: .startedAt)
        self.endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
        self.status = try container.decodeIfPresent(SessionStatus.self, forKey: .status) ?? .ended
        self.audioRetentionDays = try container.decodeIfPresent(Int.self, forKey: .audioRetentionDays) ?? 30
        self.audioArchivedPath = try container.decodeIfPresent(String.self, forKey: .audioArchivedPath)
        self.preMeetingContext = try container.decodeIfPresent(String.self, forKey: .preMeetingContext)
        if let decodedDirs = try container.decodeIfPresent([String].self, forKey: .boundDirs) {
            self.boundDirs = Self.normalizePathList(decodedDirs)
        } else if let legacyRepo = try legacyContainer.decodeIfPresent(String.self, forKey: .boundRepoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !legacyRepo.isEmpty {
            self.boundDirs = [legacyRepo]
        } else {
            self.boundDirs = []
        }
        let decodedContextFiles = try container.decodeIfPresent([String].self, forKey: .contextFiles) ?? []
        self.contextFiles = Self.normalizePathList(decodedContextFiles)
        self.sidebarPaused = try container.decodeIfPresent(Bool.self, forKey: .sidebarPaused) ?? false
        self.aiEgressDisabled = try container.decodeIfPresent(Bool.self, forKey: .aiEgressDisabled) ?? false
        self.audioCleanedAt = try container.decodeIfPresent(Date.self, forKey: .audioCleanedAt)
        self.chapters = try container.decodeIfPresent([MeetingChapter].self, forKey: .chapters) ?? []
        self.offlineRefinedAt = try container.decodeIfPresent(Date.self, forKey: .offlineRefinedAt)
        self.pendingRefinementMinutesId = try container.decodeIfPresent(String.self, forKey: .pendingRefinementMinutesId)
        self.steeringAnchors = try container.decodeIfPresent([SteeringAnchor].self, forKey: .steeringAnchors) ?? []
        self.speakerAliases = try container.decodeIfPresent([String: String].self, forKey: .speakerAliases) ?? [:]
        self.speakerForwardAliasRules = try container.decodeIfPresent([SpeakerForwardAliasRule].self, forKey: .speakerForwardAliasRules) ?? []
    }

    public init(
        sessionId: String,
        title: String,
        scenario: ScenarioProfile,
        audioMode: RecordingMode,
        captureEngine: CaptureEngineKind,
        asrProvider: String,
        startedAt: Date,
        endedAt: Date? = nil,
        status: SessionStatus = .recording,
        audioRetentionDays: Int = 30,
        audioArchivedPath: String? = nil,
        preMeetingContext: String? = nil,
        boundDirs: [String] = [],
        contextFiles: [String] = [],
        sidebarPaused: Bool = false,
        aiEgressDisabled: Bool = false,
        audioCleanedAt: Date? = nil,
        chapters: [MeetingChapter] = [],
        offlineRefinedAt: Date? = nil,
        pendingRefinementMinutesId: String? = nil,
        steeringAnchors: [SteeringAnchor] = [],
        speakerAliases: [String: String] = [:],
        speakerForwardAliasRules: [SpeakerForwardAliasRule] = []
    ) {
        self.sessionId = sessionId
        self.title = title
        self.scenario = scenario
        self.audioMode = audioMode
        self.captureEngine = captureEngine
        self.asrProvider = asrProvider
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.status = status
        self.audioRetentionDays = audioRetentionDays
        self.audioArchivedPath = audioArchivedPath
        self.preMeetingContext = preMeetingContext
        self.boundDirs = Self.normalizePathList(boundDirs)
        self.contextFiles = Self.normalizePathList(contextFiles)
        self.sidebarPaused = sidebarPaused
        self.aiEgressDisabled = aiEgressDisabled
        self.audioCleanedAt = audioCleanedAt
        self.chapters = chapters
        self.offlineRefinedAt = offlineRefinedAt
        self.pendingRefinementMinutesId = pendingRefinementMinutesId
        self.steeringAnchors = steeringAnchors
        self.speakerAliases = speakerAliases
        self.speakerForwardAliasRules = speakerForwardAliasRules
    }

    /// Resolves the boundary-aware speaker alias for `segment`'s immutable `effectiveRawSpeakerLabel`.
    /// Anchored forward rules whose boundary precedes or matches `segment` take precedence (latest
    /// matching anchor wins), falling back to session-wide `speakerAliases[rawKey]`.
    public func resolvedSpeakerAlias(for segment: TranscriptSegment) -> String? {
        let rawKey = segment.effectiveRawSpeakerLabel
        var matchedRule: SpeakerForwardAliasRule?
        for rule in speakerForwardAliasRules where rule.rawSpeakerLabel == rawKey {
            guard rule.matchesAnchorOrLater(segment) else { continue }
            if let current = matchedRule {
                if !rule.anchorPrecedes(current) {
                    matchedRule = rule
                }
            } else {
                matchedRule = rule
            }
        }
        if let rule = matchedRule {
            let trimmed = rule.targetName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let alias = speakerAliases[rawKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            return alias
        }
        return nil
    }

    public static func normalizePathList(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}

public struct TranscriptSegment: Codable, Sendable, Equatable, Identifiable {
    public let chunkId: String
    public let sequence: Int
    public let speaker: SpeakerTrack
    public let startOffsetSec: Double
    public let endOffsetSec: Double
    public let audioFile: String
    public var status: SegmentStatus
    public var text: String
    public var provider: String?
    public var attempts: Int
    public var echoSuppressed: Bool
    public var errorMessage: String?
    public var updatedAt: Date
    public var speakerLabel: String?
    /// Immutable original diarization/track speaker identity (e.g. `发言人2` or `对方·发言人1`).
    /// Preserved losslessly across user renames so merged speakers can always be split or restored.
    public var rawSpeakerLabel: String?
    public var polishedText: String?
    public var polishedAt: Date?

    public var id: String { chunkId }

    public var isVisibleInTranscript: Bool {
        status == .done && !echoSuppressed && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isPolished: Bool {
        polishedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    public var effectiveText: String {
        if let polished = polishedText?.trimmingCharacters(in: .whitespacesAndNewlines), !polished.isEmpty {
            return polished
        }
        return text
    }

    public func displayText(preferPolished: Bool) -> String {
        preferPolished ? effectiveText : text
    }

    public var effectiveSpeakerDisplayName: String {
        if let label = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        return speaker.displayName
    }

    /// Original immutable speaker label before any alias or manual override.
    /// Falls back to `speakerLabel` for legacy JSONL records created before `rawSpeakerLabel` existed,
    /// or `speaker.displayName` (`对方`/`我`) when no diarization label was present.
    public var effectiveRawSpeakerLabel: String {
        if let raw = rawSpeakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        if let label = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        return speaker.displayName
    }

    /// True when the current displayed speaker name differs from the original raw speaker label.
    public var hasCustomSpeakerOverride: Bool {
        effectiveSpeakerDisplayName != effectiveRawSpeakerLabel
    }

    /// Assigns an ASR/diarization-produced speaker label, locking `rawSpeakerLabel` losslessly.
    public mutating func applyDiarizedSpeakerLabel(_ label: String?) {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = (trimmed?.isEmpty == false) ? trimmed : nil
        self.rawSpeakerLabel = clean
        self.speakerLabel = clean
    }

    /// Applies a display name override (or restores to original when `newName == effectiveRawSpeakerLabel`)
    /// while preserving `rawSpeakerLabel` losslessly.
    public mutating func applySpeakerDisplayOverride(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let rawKey = effectiveRawSpeakerLabel
        if rawSpeakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            rawSpeakerLabel = rawKey
        }
        if trimmed == rawKey {
            speakerLabel = (rawKey == speaker.displayName) ? nil : rawKey
        } else {
            speakerLabel = trimmed
        }
    }

    /// Restores the displayed speaker label back to its original immutable `rawSpeakerLabel`.
    public mutating func restoreOriginalSpeakerLabel() {
        applySpeakerDisplayOverride(effectiveRawSpeakerLabel)
    }

    public static func formatTingwuSpeakerLabel(
        rawSpeakerId: String?,
        track: SpeakerTrack,
        recordingMode: RecordingMode
    ) -> String? {
        formatDiarizedSpeakerLabel(
            rawSpeakerId: rawSpeakerId,
            speakerName: nil,
            track: track,
            recordingMode: recordingMode
        )
    }

    public static func formatDiarizedSpeakerLabel(
        rawSpeakerId: String?,
        speakerName: String? = nil,
        track: SpeakerTrack,
        recordingMode: RecordingMode
    ) -> String? {
        if recordingMode == .dual && track == .me {
            return nil
        }

        let normalized: String
        if let name = speakerName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            normalized = name
        } else {
            guard let raw = rawSpeakerId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            if raw.hasPrefix("发言人") {
                normalized = raw
            } else if raw.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) {
                if let parsed = Int(raw) {
                    normalized = "发言人\(parsed == 0 ? 1 : parsed)"
                } else {
                    normalized = "发言人\(raw)"
                }
            } else if raw.lowercased().hasPrefix("speaker_") {
                let suffix = String(raw.dropFirst("speaker_".count))
                if !suffix.isEmpty,
                   suffix.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
                   let parsed = Int(suffix) {
                    normalized = "发言人\(parsed == 0 ? 1 : parsed)"
                } else {
                    normalized = raw
                }
            } else {
                normalized = raw
            }
        }

        switch recordingMode {
        case .dual:
            return "对方·\(normalized)"
        case .micOnly:
            return normalized
        }
    }

    private enum CodingKeys: String, CodingKey {
        case chunkId
        case sequence
        case speaker
        case startOffsetSec
        case endOffsetSec
        case audioFile
        case status
        case text
        case provider
        case attempts
        case echoSuppressed
        case errorMessage
        case updatedAt
        case speakerLabel
        case rawSpeakerLabel
        case polishedText
        case polishedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.chunkId = try container.decode(String.self, forKey: .chunkId)
        self.sequence = try container.decode(Int.self, forKey: .sequence)
        self.speaker = try container.decode(SpeakerTrack.self, forKey: .speaker)
        self.startOffsetSec = try container.decode(Double.self, forKey: .startOffsetSec)
        self.endOffsetSec = try container.decode(Double.self, forKey: .endOffsetSec)
        self.audioFile = try container.decode(String.self, forKey: .audioFile)
        self.status = try container.decode(SegmentStatus.self, forKey: .status)
        self.text = try container.decode(String.self, forKey: .text)
        self.provider = try container.decodeIfPresent(String.self, forKey: .provider)
        self.attempts = try container.decode(Int.self, forKey: .attempts)
        self.echoSuppressed = try container.decode(Bool.self, forKey: .echoSuppressed)
        self.errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let decodedSpeakerLabel = try container.decodeIfPresent(String.self, forKey: .speakerLabel)
        let trimmedSpeaker = decodedSpeakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSpeaker = (trimmedSpeaker?.isEmpty == false) ? trimmedSpeaker : nil
        self.speakerLabel = cleanSpeaker

        if container.contains(.rawSpeakerLabel) {
            let decodedRaw = try container.decodeIfPresent(String.self, forKey: .rawSpeakerLabel)
            let trimmedRaw = decodedRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.rawSpeakerLabel = (trimmedRaw?.isEmpty == false) ? trimmedRaw : nil
        } else {
            // Backward compatibility with legacy JSONL written before `rawSpeakerLabel` existed.
            self.rawSpeakerLabel = cleanSpeaker
        }

        self.polishedText = try container.decodeIfPresent(String.self, forKey: .polishedText)
        self.polishedAt = try container.decodeIfPresent(Date.self, forKey: .polishedAt)
    }

    public init(
        chunkId: String,
        sequence: Int,
        speaker: SpeakerTrack,
        startOffsetSec: Double,
        endOffsetSec: Double,
        audioFile: String,
        status: SegmentStatus,
        text: String = "",
        provider: String? = nil,
        attempts: Int = 0,
        echoSuppressed: Bool = false,
        errorMessage: String? = nil,
        updatedAt: Date = Date(),
        speakerLabel: String? = nil,
        rawSpeakerLabel: String? = nil,
        polishedText: String? = nil,
        polishedAt: Date? = nil
    ) {
        self.chunkId = chunkId
        self.sequence = sequence
        self.speaker = speaker
        self.startOffsetSec = startOffsetSec
        self.endOffsetSec = endOffsetSec
        self.audioFile = audioFile
        self.status = status
        self.text = text
        self.provider = provider
        self.attempts = attempts
        self.echoSuppressed = echoSuppressed
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
        let trimmedSpeaker = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSpeaker = (trimmedSpeaker?.isEmpty == false) ? trimmedSpeaker : nil
        let trimmedRaw = rawSpeakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRaw = (trimmedRaw?.isEmpty == false) ? trimmedRaw : cleanSpeaker
        self.speakerLabel = cleanSpeaker
        self.rawSpeakerLabel = cleanRaw
        self.polishedText = polishedText
        self.polishedAt = polishedAt
    }
}

/// Boundary-anchored forward speaker alias rule created by `SpeakerRenameScope.fromSegmentForward`.
/// Only applies to segments at or after `(anchorStartOffsetSec, anchorSequence, anchorChunkId)` in
/// chronological segment order, ensuring late-finishing or retried pre-anchor segments retain their earlier alias.
public struct SpeakerForwardAliasRule: Codable, Sendable, Equatable, Hashable {
    public let rawSpeakerLabel: String
    public let anchorStartOffsetSec: Double
    public let anchorSequence: Int
    public let anchorChunkId: String
    public let targetName: String

    public init(
        rawSpeakerLabel: String,
        anchorStartOffsetSec: Double,
        anchorSequence: Int,
        anchorChunkId: String,
        targetName: String
    ) {
        self.rawSpeakerLabel = rawSpeakerLabel
        self.anchorStartOffsetSec = anchorStartOffsetSec
        self.anchorSequence = anchorSequence
        self.anchorChunkId = anchorChunkId
        self.targetName = targetName
    }

    public func matchesAnchorOrLater(_ segment: TranscriptSegment) -> Bool {
        if abs(segment.startOffsetSec - anchorStartOffsetSec) > 0.001 {
            return segment.startOffsetSec > anchorStartOffsetSec
        }
        if segment.sequence != anchorSequence {
            return segment.sequence > anchorSequence
        }
        return segment.chunkId >= anchorChunkId
    }

    public func anchorPrecedes(_ other: SpeakerForwardAliasRule) -> Bool {
        if abs(anchorStartOffsetSec - other.anchorStartOffsetSec) > 0.001 {
            return anchorStartOffsetSec < other.anchorStartOffsetSec
        }
        if anchorSequence != other.anchorSequence {
            return anchorSequence < other.anchorSequence
        }
        return anchorChunkId < other.anchorChunkId
    }

    public func anchorIsAtOrAfter(segment: TranscriptSegment) -> Bool {
        if abs(anchorStartOffsetSec - segment.startOffsetSec) > 0.001 {
            return anchorStartOffsetSec > segment.startOffsetSec
        }
        if anchorSequence != segment.sequence {
            return anchorSequence > segment.sequence
        }
        return anchorChunkId >= segment.chunkId
    }
}

public enum SpeakerRenameScope: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    /// Modify only the single anchored segment (fixes isolated diarization drift).
    case singleSegment = "single_segment"
    /// Modify from the anchored segment forward for segments sharing the same raw speaker label.
    case fromSegmentForward = "from_segment_forward"
    /// Modify all segments in the session sharing the same raw speaker label and persist `speakerAliases[raw]`.
    case allMatchingRawSpeaker = "all_matching_raw_speaker"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .singleSegment:
            return "仅改当前段"
        case .fromSegmentForward:
            return "从此段起往后改"
        case .allMatchingRawSpeaker:
            return "该原始声纹本场全部改"
        }
    }

    public var shortDescription: String {
        switch self {
        case .singleSegment:
            return "仅修正这一句的说话人，不影响其他段落"
        case .fromSegmentForward:
            return "保留前面已标对段落，仅从此段起往后改同一原声纹"
        case .allMatchingRawSpeaker:
            return "基于原始声纹精确替换本场全部，可随时拆分或还原"
        }
    }
}

/// Declarative rule for batch post-meeting speaker relabeling / semantic diarization.
public struct SpeakerRelabelOperation: Codable, Sendable, Equatable {
    public var rawSpeaker: String?
    public var chunkIds: [String]?
    public var fromChunkId: String?
    public var toChunkId: String?
    public var fromSequence: Int?
    public var toSequence: Int?
    public var fromOffsetSec: Double?
    public var toOffsetSec: Double?
    public var toName: String?
    public var resetToRaw: Bool?
    public var updateAlias: Bool?

    public init(
        rawSpeaker: String? = nil,
        chunkIds: [String]? = nil,
        fromChunkId: String? = nil,
        toChunkId: String? = nil,
        fromSequence: Int? = nil,
        toSequence: Int? = nil,
        fromOffsetSec: Double? = nil,
        toOffsetSec: Double? = nil,
        toName: String? = nil,
        resetToRaw: Bool? = nil,
        updateAlias: Bool? = nil
    ) {
        self.rawSpeaker = rawSpeaker
        self.chunkIds = chunkIds
        self.fromChunkId = fromChunkId
        self.toChunkId = toChunkId
        self.fromSequence = fromSequence
        self.toSequence = toSequence
        self.fromOffsetSec = fromOffsetSec
        self.toOffsetSec = toOffsetSec
        self.toName = toName
        self.resetToRaw = resetToRaw
        self.updateAlias = updateAlias
    }

    public var isSessionWideRawSpeakerRule: Bool {
        let hasRaw = rawSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasRangeOrChunk = (chunkIds?.isEmpty == false)
            || (fromChunkId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            || (toChunkId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            || fromSequence != nil
            || toSequence != nil
            || fromOffsetSec != nil
            || toOffsetSec != nil
        return hasRaw && !hasRangeOrChunk
    }
}

public struct SpeakerRelabelPlan: Codable, Sendable, Equatable {
    public var operations: [SpeakerRelabelOperation]

    public init(operations: [SpeakerRelabelOperation]) {
        self.operations = operations
    }
}

public struct SpeakerDistributionItem: Codable, Sendable, Equatable {
    public let displayName: String
    public let rawSpeakerLabels: [String]
    public let segmentCount: Int

    public init(displayName: String, rawSpeakerLabels: [String], segmentCount: Int) {
        self.displayName = displayName
        self.rawSpeakerLabels = rawSpeakerLabels
        self.segmentCount = segmentCount
    }
}

public struct SpeakerRelabelResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let sessionId: String
    public let dryRun: Bool
    public let appliedOperationCount: Int
    public let changedSegmentCount: Int
    public let totalSegmentCount: Int
    public let speakerAliases: [String: String]
    public let speakerDistribution: [SpeakerDistributionItem]

    public init(
        ok: Bool = true,
        sessionId: String,
        dryRun: Bool,
        appliedOperationCount: Int,
        changedSegmentCount: Int,
        totalSegmentCount: Int,
        speakerAliases: [String: String],
        speakerDistribution: [SpeakerDistributionItem]
    ) {
        self.ok = ok
        self.sessionId = sessionId
        self.dryRun = dryRun
        self.appliedOperationCount = appliedOperationCount
        self.changedSegmentCount = changedSegmentCount
        self.totalSegmentCount = totalSegmentCount
        self.speakerAliases = speakerAliases
        self.speakerDistribution = speakerDistribution
    }
}

public struct Bookmark: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let offsetSec: Double
    public let note: String
    public let createdAt: Date

    public init(
        id: String,
        offsetSec: Double,
        note: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.offsetSec = offsetSec
        self.note = note
        self.createdAt = createdAt
    }
}

public struct AudioChunkManifestEntry: Codable, Sendable, Equatable, Identifiable {
    public let chunkId: String
    public let sequence: Int
    public let track: SpeakerTrack
    public let relativeAudioPath: String
    public let startOffsetSec: Double
    public let endOffsetSec: Double
    public let createdAt: Date

    public var id: String { chunkId }

    public init(
        chunkId: String,
        sequence: Int,
        track: SpeakerTrack,
        relativeAudioPath: String,
        startOffsetSec: Double,
        endOffsetSec: Double,
        createdAt: Date = Date()
    ) {
        self.chunkId = chunkId
        self.sequence = sequence
        self.track = track
        self.relativeAudioPath = relativeAudioPath
        self.startOffsetSec = max(0.0, startOffsetSec)
        self.endOffsetSec = max(self.startOffsetSec, endOffsetSec)
        self.createdAt = createdAt
    }

    public init(payload: AudioChunkPayload, createdAt: Date = Date()) {
        self.init(
            chunkId: payload.chunkId,
            sequence: payload.sequence,
            track: payload.track,
            relativeAudioPath: payload.relativeAudioPath,
            startOffsetSec: payload.startOffsetSec,
            endOffsetSec: payload.endOffsetSec,
            createdAt: createdAt
        )
    }
}

public struct LoadedSession: Sendable, Equatable {
    public var metadata: SessionMetadata
    public var segments: [TranscriptSegment]
    public var bookmarks: [Bookmark]
    public var directoryURL: URL

    public init(
        metadata: SessionMetadata,
        segments: [TranscriptSegment],
        bookmarks: [Bookmark],
        directoryURL: URL
    ) {
        self.metadata = metadata
        self.segments = segments
        self.bookmarks = bookmarks
        self.directoryURL = directoryURL
    }
}

public enum TranscriptSearchHitSource: String, Codable, Sendable, Equatable {
    case transcript
    case bookmark
    case summary
}

public struct TranscriptSearchHit: Codable, Sendable, Equatable {
    public let sessionId: String
    public let sessionTitle: String
    public let chunkId: String?
    public let bookmarkId: String?
    public let speaker: SpeakerTrack?
    public let offsetSec: Double
    public let text: String
    public let isBookmark: Bool
    public let source: TranscriptSearchHitSource
    public let sequence: Int?

    public init(
        sessionId: String,
        sessionTitle: String,
        chunkId: String? = nil,
        bookmarkId: String? = nil,
        speaker: SpeakerTrack? = nil,
        offsetSec: Double,
        text: String,
        isBookmark: Bool = false,
        source: TranscriptSearchHitSource? = nil,
        sequence: Int? = nil
    ) {
        self.sessionId = sessionId
        self.sessionTitle = sessionTitle
        self.chunkId = chunkId
        self.bookmarkId = bookmarkId
        self.speaker = speaker
        self.offsetSec = offsetSec
        self.text = text
        self.isBookmark = isBookmark
        self.source = source ?? (isBookmark ? .bookmark : .transcript)
        self.sequence = sequence
    }

    enum CodingKeys: String, CodingKey {
        case sessionId, sessionTitle, chunkId, bookmarkId, speaker, offsetSec, text, isBookmark, source, sequence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        sessionTitle = try container.decode(String.self, forKey: .sessionTitle)
        chunkId = try container.decodeIfPresent(String.self, forKey: .chunkId)
        bookmarkId = try container.decodeIfPresent(String.self, forKey: .bookmarkId)
        speaker = try container.decodeIfPresent(SpeakerTrack.self, forKey: .speaker)
        offsetSec = try container.decode(Double.self, forKey: .offsetSec)
        text = try container.decode(String.self, forKey: .text)
        isBookmark = try container.decodeIfPresent(Bool.self, forKey: .isBookmark) ?? false
        source = try container.decodeIfPresent(TranscriptSearchHitSource.self, forKey: .source)
            ?? (isBookmark ? .bookmark : .transcript)
        sequence = try container.decodeIfPresent(Int.self, forKey: .sequence)
    }
}

// MARK: - P1A Workbench, Sidebar Cards, Usage & Handoff Models

public struct FastLaneConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var minIntervalSeconds: TimeInterval
    public var maxIntervalSeconds: TimeInterval
    public var minNewCharacters: Int

    public init(
        enabled: Bool = true,
        minIntervalSeconds: TimeInterval = 20,
        maxIntervalSeconds: TimeInterval = 40,
        minNewCharacters: Int = 80
    ) {
        self.enabled = enabled
        self.minIntervalSeconds = max(1, minIntervalSeconds)
        self.maxIntervalSeconds = max(self.minIntervalSeconds, maxIntervalSeconds)
        self.minNewCharacters = max(1, minNewCharacters)
    }
}

public enum TerminalAgentKind: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case agy = "agy"
    case claude = "claude"
    case codex = "codex"
    case gemini = "gemini"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .agy: return "agy"
        case .claude: return "Claude Code"
        case .codex: return "Codex CLI"
        case .gemini: return "Gemini CLI"
        }
    }

    public var cliBinary: String {
        rawValue
    }

    public var herdrKind: String {
        rawValue
    }
}

public enum SidebarChannelOption: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case api = "api"
    case localCLI = "local_cli"
    case chatgptWeb = "chatgpt-web"
    case geminiWeb = "gemini-web"
    case deepseekWeb = "deepseek-web"
    case kimiWeb = "kimi-web"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .api: return "轻量 API（默认）"
        case .localCLI: return "本地 CLI 引擎"
        case .chatgptWeb: return "ChatGPT 网页"
        case .geminiWeb: return "Gemini 网页"
        case .deepseekWeb: return "DeepSeek 网页"
        case .kimiWeb: return "Kimi 网页"
        }
    }

    public var webProviderID: CopilotProviderID? {
        switch self {
        case .api, .localCLI: return nil
        case .chatgptWeb: return .chatgptWeb
        case .geminiWeb: return .geminiWeb
        case .deepseekWeb: return .deepseekWeb
        case .kimiWeb: return .kimiWeb
        }
    }

    public var isLocalCLI: Bool {
        self == .localCLI
    }
}

public enum CopilotThreadRole: String, Codable, Sendable, CaseIterable, Hashable {
    case qa = "qa"
    case sidebar = "sidebar"
}

public struct InsightCard: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
        case concept = "concept"
        case caution = "caution"
        case `extension` = "extension"
        case qa = "qa"

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .concept: return "概念"
            case .caution: return "注意"
            case .extension: return "扩展"
            case .qa: return "问答"
            }
        }
    }

    public struct Anchor: Codable, Sendable, Equatable {
        public var sequenceStart: Int
        public var sequenceEnd: Int
        public var startOffsetSec: Double

        public init(sequenceStart: Int, sequenceEnd: Int, startOffsetSec: Double) {
            let low = min(sequenceStart, sequenceEnd)
            let high = max(sequenceStart, sequenceEnd)
            self.sequenceStart = low
            self.sequenceEnd = high
            self.startOffsetSec = max(0, startOffsetSec)
        }

        public var sequenceRange: ClosedRange<Int> {
            min(sequenceStart, sequenceEnd)...max(sequenceStart, sequenceEnd)
        }
    }

    public enum Priority: String, Codable, Sendable, CaseIterable, Hashable {
        case p0 = "p0"
        case p1 = "p1"

        public var displayName: String {
            switch self {
            case .p0: return "P0 阻断"
            case .p1: return "P1 关注"
            }
        }
    }

    public enum Feedback: String, Codable, Sendable, Equatable {
        case down = "down"
        case neverExplain = "never_explain"
    }

    public let id: String
    public let kind: Kind
    public var title: String
    public var body: String
    public let term: String?
    public let anchor: Anchor
    public let source: String
    public let createdAt: Date
    public var feedback: Feedback?
    public var externalUrl: String?
    public var priority: Priority?

    public init(
        id: String = InsightCard.generateId(),
        kind: Kind,
        title: String,
        body: String,
        term: String? = nil,
        anchor: Anchor,
        source: String,
        createdAt: Date = Date(),
        feedback: Feedback? = nil,
        externalUrl: String? = nil,
        priority: Priority? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.body = body
        self.term = term
        self.anchor = anchor
        self.source = source
        self.createdAt = createdAt
        self.feedback = feedback
        self.externalUrl = externalUrl
        self.priority = priority
    }

    public static func generateId(now: Date = Date()) -> String {
        let millis = UInt64(max(0, now.timeIntervalSince1970 * 1000.0))
        let tsHex = String(format: "%012llx", millis)
        let rand = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        return "card_\(tsHex)_\(rand)"
    }
}

public struct LLMUsageRecord: Codable, Sendable, Equatable {
    public let ts: Date
    public let lane: String
    public let model: String
    public let promptTokens: Int
    public let completionTokens: Int
    public let latencyMs: Int
    public let ok: Bool

    public init(
        ts: Date = Date(),
        lane: String,
        model: String,
        promptTokens: Int,
        completionTokens: Int,
        latencyMs: Int,
        ok: Bool
    ) {
        self.ts = ts
        self.lane = lane
        self.model = model
        self.promptTokens = max(0, promptTokens)
        self.completionTokens = max(0, completionTokens)
        self.latencyMs = max(0, latencyMs)
        self.ok = ok
    }
}

public struct LLMUsageSummary: Codable, Sendable, Equatable {
    public let callCount: Int
    public let successCount: Int
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int
    public let totalLatencyMs: Int

    public init(
        callCount: Int,
        successCount: Int,
        promptTokens: Int,
        completionTokens: Int,
        totalLatencyMs: Int
    ) {
        self.callCount = callCount
        self.successCount = successCount
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = promptTokens + completionTokens
        self.totalLatencyMs = totalLatencyMs
    }

    public static let empty = LLMUsageSummary(
        callCount: 0,
        successCount: 0,
        promptTokens: 0,
        completionTokens: 0,
        totalLatencyMs: 0
    )

    public static func aggregate(_ records: [LLMUsageRecord]) -> LLMUsageSummary {
        var successCount = 0
        var promptTokens = 0
        var completionTokens = 0
        var totalLatencyMs = 0
        for rec in records {
            if rec.ok { successCount += 1 }
            promptTokens += rec.promptTokens
            completionTokens += rec.completionTokens
            totalLatencyMs += rec.latencyMs
        }
        return LLMUsageSummary(
            callCount: records.count,
            successCount: successCount,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            totalLatencyMs: totalLatencyMs
        )
    }
}

public struct TranscriptSelection: Codable, Sendable, Equatable {
    public let selectedText: String
    public let sequenceStart: Int
    public let sequenceEnd: Int
    public let startOffsetSec: Double
    public let endOffsetSec: Double
    public let speakers: [SpeakerTrack]

    public init(
        selectedText: String,
        sequenceStart: Int,
        sequenceEnd: Int,
        startOffsetSec: Double,
        endOffsetSec: Double,
        speakers: [SpeakerTrack] = []
    ) {
        self.selectedText = selectedText
        self.sequenceStart = min(sequenceStart, sequenceEnd)
        self.sequenceEnd = max(sequenceStart, sequenceEnd)
        self.startOffsetSec = max(0, min(startOffsetSec, endOffsetSec))
        self.endOffsetSec = max(self.startOffsetSec, endOffsetSec)
        self.speakers = speakers
    }

    public var sequenceRange: ClosedRange<Int> {
        sequenceStart...sequenceEnd
    }

    public static func from(
        segments: [TranscriptSegment],
        selectedText: String? = nil,
        preferPolished: Bool = true
    ) -> TranscriptSelection? {
        let visible = segments.filter(\.isVisibleInTranscript).sorted { lhs, rhs in
            if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
            return lhs.startOffsetSec < rhs.startOffsetSec
        }
        guard let first = visible.first, let last = visible.last else { return nil }
        let text: String
        if let custom = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            text = custom
        } else {
            text = visible.map {
                "\($0.effectiveSpeakerDisplayName)：\($0.displayText(preferPolished: preferPolished).trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            .joined(separator: "\n")
        }
        var seenSpeakers: Set<SpeakerTrack> = []
        var orderedSpeakers: [SpeakerTrack] = []
        for seg in visible where seenSpeakers.insert(seg.speaker).inserted {
            orderedSpeakers.append(seg.speaker)
        }
        return TranscriptSelection(
            selectedText: text,
            sequenceStart: visible.map(\.sequence).min() ?? first.sequence,
            sequenceEnd: visible.map(\.sequence).max() ?? last.sequence,
            startOffsetSec: visible.map(\.startOffsetSec).min() ?? first.startOffsetSec,
            endOffsetSec: visible.map(\.endOffsetSec).max() ?? last.endOffsetSec,
            speakers: orderedSpeakers
        )
    }
}

public enum SelectionAction: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case explain = "explain"
    case findRisks = "find_risks"
    case askAI = "ask_ai"
    case handoffAgy = "handoff_agy"
    case handoffTerminalAgent = "handoff_terminal_agent"
    case copyWithContext = "copy_with_context"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .explain: return "解释"
        case .findRisks: return "找坑"
        case .askAI: return "问 AI"
        case .handoffAgy: return "丢给 agy"
        case .handoffTerminalAgent: return "丢给终端 Agent"
        case .copyWithContext: return "复制带上下文"
        }
    }

    public var defaultInstruction: String {
        switch self {
        case .explain:
            return "请结合当前会议上下文，用 2–4 句通俗白话解释【焦点选句】涉及的概念、背景逻辑与实际含义，并说明它和当前讨论的关系。"
        case .findRisks:
            return "请针对【焦点选句】扮演严格技术评审者，指出潜在风险、遗漏边界条件、一致性/性能隐患或前提假设冲突，给出 1–3 个可当场发问的犀利追问。"
        case .askAI:
            return "请结合当前会议上下文，针对【焦点选句】给出精炼、高信噪比的分析与可行建议。"
        case .handoffAgy, .handoffTerminalAgent:
            return "请结合【用户选中的焦点原话】与绑定本地代码仓库，核查相关实现细节、验证讨论中的技术论断或风险，给出带文件路径和行号的简明结论与可当场追问的要点。"
        case .copyWithContext:
            return "请结合上述会议背景与【用户选中的焦点原话】协助分析并给出简洁结论。"
        }
    }
}

public struct OpenAIChatMessage: Codable, Sendable, Equatable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }

    public static func system(_ content: String) -> OpenAIChatMessage {
        OpenAIChatMessage(role: "system", content: content)
    }

    public static func user(_ content: String) -> OpenAIChatMessage {
        OpenAIChatMessage(role: "user", content: content)
    }

    public static func assistant(_ content: String) -> OpenAIChatMessage {
        OpenAIChatMessage(role: "assistant", content: content)
    }
}

// MARK: - Realtime Cloud ASR Backend & Live Draft Models

public enum RealtimeASRBackendKind: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case asrHub = "asr_hub"
    case tingwuQianwen = "tingwu_qianwen"
    case tingwuOpenAPI = "tingwu_openapi"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .asrHub: return "远端 asr-hub（VAD 切片 · 私密默认）"
        case .tingwuQianwen: return "千问听悟云上流式（600ms + 多人声纹）"
        case .tingwuOpenAPI: return "官方通义听悟 OpenAPI（直连 WS）"
        }
    }

    public var shortSetupLabel: String {
        switch self {
        case .asrHub: return "asr-hub"
        case .tingwuQianwen: return "千问听悟"
        case .tingwuOpenAPI: return "听悟 OpenAPI"
        }
    }
}

public enum TingwuTicketSourceKind: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case auto = "auto"
    case companionExtension = "companion_extension"
    case opencli = "opencli"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "自动（优先伴侣插件，回落 opencli）"
        case .companionExtension: return "仅 Chrome 伴侣插件"
        case .opencli: return "仅本机 opencli"
        }
    }
}

public struct LiveDraftCaption: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let track: SpeakerTrack
    public let speakerLabel: String?
    public let text: String
    public let startOffsetSec: Double
    public let updatedAt: Date

    public var effectiveSpeakerDisplayName: String {
        if let label = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        return track.displayName
    }

    public init(
        id: String,
        track: SpeakerTrack,
        speakerLabel: String? = nil,
        text: String,
        startOffsetSec: Double,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.track = track
        self.speakerLabel = speakerLabel
        self.text = text
        self.startOffsetSec = max(0, startOffsetSec)
        self.updatedAt = updatedAt
    }
}

// MARK: - App Config

public struct HotKeyBinding: Codable, Sendable, Equatable {
    public var keyCode: UInt32
    /// Carbon modifier mask (`cmdKey=256`, `shiftKey=512`, `optionKey=2048`, `controlKey=4096`).
    public var modifiers: UInt32
    public var isEnabled: Bool

    public static let cmdKeyMask: UInt32 = 256
    public static let shiftKeyMask: UInt32 = 512
    public static let optionKeyMask: UInt32 = 2048
    public static let controlKeyMask: UInt32 = 4096
    public static let allSupportedModifierMasks: UInt32 = cmdKeyMask | shiftKeyMask | optionKeyMask | controlKeyMask

    public init(keyCode: UInt32, modifiers: UInt32, isEnabled: Bool = true) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isEnabled = isEnabled
    }

    public var displayString: String {
        var result = ""
        if (modifiers & Self.controlKeyMask) != 0 { result += "⌃" }
        if (modifiers & Self.optionKeyMask) != 0 { result += "⌥" }
        if (modifiers & Self.shiftKeyMask) != 0 { result += "⇧" }
        if (modifiers & Self.cmdKeyMask) != 0 { result += "⌘" }
        result += Self.keyName(for: keyCode)
        return result
    }

    public static func keyName(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0x00: return "A"
        case 0x01: return "S"
        case 0x02: return "D"
        case 0x03: return "F"
        case 0x04: return "H"
        case 0x05: return "G"
        case 0x06: return "Z"
        case 0x07: return "X"
        case 0x08: return "C"
        case 0x09: return "V"
        case 0x0B: return "B"
        case 0x0C: return "Q"
        case 0x0D: return "W"
        case 0x0E: return "E"
        case 0x0F: return "R"
        case 0x10: return "Y"
        case 0x11: return "T"
        case 0x12: return "1"
        case 0x13: return "2"
        case 0x14: return "3"
        case 0x15: return "4"
        case 0x16: return "6"
        case 0x17: return "5"
        case 0x18: return "="
        case 0x19: return "9"
        case 0x1A: return "7"
        case 0x1B: return "-"
        case 0x1C: return "8"
        case 0x1D: return "0"
        case 0x1E: return "]"
        case 0x1F: return "O"
        case 0x20: return "U"
        case 0x21: return "["
        case 0x22: return "I"
        case 0x23: return "P"
        case 0x24: return "↩"
        case 0x25: return "L"
        case 0x26: return "J"
        case 0x27: return "'"
        case 0x28: return "K"
        case 0x29: return ";"
        case 0x2A: return "\\"
        case 0x2B: return ","
        case 0x2C: return "/"
        case 0x2D: return "N"
        case 0x2E: return "M"
        case 0x2F: return "."
        case 0x30: return "⇥"
        case 0x31: return "Space"
        case 0x32: return "`"
        case 0x33: return "⌫"
        case 0x35: return "⎋"
        case 0x4C: return "⌤"
        case 0x60: return "F5"
        case 0x61: return "F6"
        case 0x62: return "F7"
        case 0x63: return "F3"
        case 0x64: return "F8"
        case 0x65: return "F9"
        case 0x67: return "F11"
        case 0x6D: return "F10"
        case 0x6F: return "F12"
        case 0x73: return "↖"
        case 0x74: return "⇞"
        case 0x75: return "⌦"
        case 0x76: return "F4"
        case 0x77: return "↘"
        case 0x78: return "F2"
        case 0x79: return "⇟"
        case 0x7A: return "F1"
        case 0x7B: return "←"
        case 0x7C: return "→"
        case 0x7D: return "↓"
        case 0x7E: return "↑"
        default:
            return "Key(\(keyCode))"
        }
    }
}

public enum OfflineRefinementBackendKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto = "auto"
    case qianwenCloud = "qianwen"
    case asrHubLocal = "asr_hub"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto:
            return "自动（常规千问 / 本地隐私走 asr-hub）"
        case .qianwenCloud:
            return "千问听悟云端精转（含章节）"
        case .asrHubLocal:
            return "自控 asr-hub 声纹精转"
        }
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    public var asrBaseURL: String
    public var asrProvider: String
    public var captureEngine: CaptureEngineKind
    public var recordingMode: RecordingMode
    public var audioFormat: AudioChunkFormat
    public var echoGuardMode: EchoGuardMode
    public var defaultScenario: ScenarioProfile
    public var silenceNudgeSeconds: TimeInterval
    public var mcpPort: UInt16
    public var mcpEnabled: Bool
    public var agentControlEnabled: Bool
    public var obsidianVaultPath: String
    public var obsidianSubdirectory: String
    public var obsidianIncludeRawTranscript: Bool
    public var audioRetentionDays: Int
    public var hideFromScreenSharing: Bool
    public var stealthNotchWhenIdle: Bool
    public var launchToRecordURLSchemeEnabled: Bool
    public var preMeetingContext: String

    // P1 Companion Bridge, Sidebar Fast/Slow Lanes, Context Pack & Independent Cloud Archive
    public var bridgePort: UInt16
    public var bridgeEnabled: Bool
    public var pairedExtensionId: String
    public var selectedCopilotProviders: [CopilotProviderID]
    public var fastLaneConfig: FastLaneConfig
    public var fastLaneChannel: SidebarChannelOption
    public var slowLaneChannel: SidebarChannelOption
    public var proactiveRadarEnabled: Bool
    public var proactiveRadarIntervalSeconds: TimeInterval
    public var proactiveRadarMinNewChars: Int
    public var proactiveRadarMaxCardsPerRound: Int
    public var domainGlossary: String
    public var attachedContextFiles: [String]
    public var boundDirs: [String]
    public var cloudAudioArchivePath: String
    public var openAICompatBaseURL: String
    public var openAICompatModel: String
    public var openAICompatFastModel: String
    public var openAICompatSlowModel: String
    public var openAICompatSummaryModel: String
    public var openAICompatPolishModel: String
    public var autoPolishTranscriptEnabled: Bool
    public var customSummaryPrompt: String
    public var chatGPTSummaryThinkingEffort: ChatGPTThinkingEffort
    public var allowInsecureOpenAIHTTP: Bool
    public var defaultTerminalAgent: TerminalAgentKind
    public var sidebarVisibleByDefault: Bool

    // P1B Cloud Streaming ASR (Qianwen Record / Tingwu OpenAPI)
    public var asrStreamingBackend: RealtimeASRBackendKind
    public var tingwuTicketSource: TingwuTicketSourceKind
    public var tingwuAutoRolloverSeconds: TimeInterval
    public var tingwuOfficialJoinURL: String
    public var tingwuAutoCleanupCloudRecords: Bool
    public var offlineRefinementBackend: OfflineRefinementBackendKind
    public var asrHubOnlineDiarizationEnabled: Bool
    public var preferredMicrophoneUID: String
    public var workbenchAlwaysOnTop: Bool

    // Native Local CLI Engine (Codex / Claude / Gemini / agy)
    public var localCLIAgent: TerminalAgentKind
    public var localCLIModel: String
    public var localCLITimeoutSeconds: TimeInterval

    // v1.6 Tactical Advisor ("会中 AI 参谋")
    public var defaultAdvisorStance: AdvisorStance
    public var advisorInterventionLevel: AdvisorInterventionLevel
    public var incomingQuestionKeywords: String
    public var customTacticalRecipes: [TacticalRecipe]

    // v1.7 Stealth Opacity & Second-Screen LAN Mirror
    public var workbenchOpacity: Double
    public var secondScreenEnabled: Bool
    public var secondScreenPort: Int

    // Phase 4 Custom Global HotKeys (nil = all defaults)
    public var hotKeyBindings: [String: HotKeyBinding]?

    // Optional Calendar Prefill Source & Auto-Naming
    public var calendarPrefillSource: CalendarPrefillSource
    public var externalCalendarCommand: String
    public var autoApplyCalendarTitleOnStart: Bool

    public static let `default` = AppConfig()

    public static let localCLITimeoutRange: ClosedRange<TimeInterval> = 15...600
    public static let workbenchOpacityRange: ClosedRange<Double> = 0.45...1.0

    public static let availableASRProviders: [String] = [
        "auto", "doubao", "wetype", "qwen", "local_whisper"
    ]

    private static func clampLocalCLITimeout(_ value: TimeInterval) -> TimeInterval {
        guard !value.isNaN else { return 120 }
        return min(localCLITimeoutRange.upperBound, max(localCLITimeoutRange.lowerBound, value))
    }

    public static func clampWorkbenchOpacity(_ value: Double) -> Double {
        guard !value.isNaN, value.isFinite else { return 1.0 }
        return min(workbenchOpacityRange.upperBound, max(workbenchOpacityRange.lowerBound, value))
    }

    private enum CodingKeys: String, CodingKey {
        case asrBaseURL
        case asrProvider
        case captureEngine
        case recordingMode
        case audioFormat
        case echoGuardMode
        case defaultScenario
        case silenceNudgeSeconds
        case mcpPort
        case mcpEnabled
        case agentControlEnabled
        case obsidianVaultPath
        case obsidianSubdirectory
        case obsidianIncludeRawTranscript
        case audioRetentionDays
        case hideFromScreenSharing
        case stealthNotchWhenIdle
        case launchToRecordURLSchemeEnabled
        case preMeetingContext
        case bridgePort
        case bridgeEnabled
        case pairedExtensionId
        case selectedCopilotProviders
        case fastLaneConfig
        case fastLaneChannel
        case slowLaneChannel
        case proactiveRadarEnabled
        case proactiveRadarIntervalSeconds
        case proactiveRadarMinNewChars
        case proactiveRadarMaxCardsPerRound
        case domainGlossary
        case attachedContextFiles
        case boundDirs
        case cloudAudioArchivePath
        case openAICompatBaseURL
        case openAICompatModel
        case openAICompatFastModel
        case openAICompatSlowModel
        case openAICompatSummaryModel
        case openAICompatPolishModel
        case autoPolishTranscriptEnabled
        case customSummaryPrompt
        case chatGPTSummaryThinkingEffort
        case allowInsecureOpenAIHTTP
        case defaultTerminalAgent
        case sidebarVisibleByDefault
        case asrStreamingBackend
        case tingwuTicketSource
        case tingwuAutoRolloverSeconds
        case tingwuOfficialJoinURL
        case tingwuAutoCleanupCloudRecords
        case offlineRefinementBackend
        case asrHubOnlineDiarizationEnabled
        case preferredMicrophoneUID
        case workbenchAlwaysOnTop
        case localCLIAgent
        case localCLIModel
        case localCLITimeoutSeconds
        case defaultAdvisorStance
        case advisorInterventionLevel
        case incomingQuestionKeywords
        case customTacticalRecipes
        case workbenchOpacity
        case secondScreenEnabled
        case secondScreenPort
        case hotKeyBindings
        case calendarPrefillSource
        case externalCalendarCommand
        case autoApplyCalendarTitleOnStart
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case boundRepoPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let defaults = AppConfig()
        self.asrBaseURL = try container.decodeIfPresent(String.self, forKey: .asrBaseURL) ?? defaults.asrBaseURL
        self.asrProvider = try container.decodeIfPresent(String.self, forKey: .asrProvider) ?? defaults.asrProvider
        self.captureEngine = try container.decodeIfPresent(CaptureEngineKind.self, forKey: .captureEngine) ?? defaults.captureEngine
        self.recordingMode = try container.decodeIfPresent(RecordingMode.self, forKey: .recordingMode) ?? defaults.recordingMode
        self.audioFormat = try container.decodeIfPresent(AudioChunkFormat.self, forKey: .audioFormat) ?? defaults.audioFormat
        self.echoGuardMode = try container.decodeIfPresent(EchoGuardMode.self, forKey: .echoGuardMode) ?? defaults.echoGuardMode
        self.defaultScenario = try container.decodeIfPresent(ScenarioProfile.self, forKey: .defaultScenario) ?? defaults.defaultScenario
        self.silenceNudgeSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .silenceNudgeSeconds) ?? defaults.silenceNudgeSeconds
        self.mcpPort = try container.decodeIfPresent(UInt16.self, forKey: .mcpPort) ?? defaults.mcpPort
        self.mcpEnabled = try container.decodeIfPresent(Bool.self, forKey: .mcpEnabled) ?? defaults.mcpEnabled
        self.agentControlEnabled = try container.decodeIfPresent(Bool.self, forKey: .agentControlEnabled) ?? defaults.agentControlEnabled
        self.obsidianVaultPath = try container.decodeIfPresent(String.self, forKey: .obsidianVaultPath) ?? defaults.obsidianVaultPath
        self.obsidianSubdirectory = try container.decodeIfPresent(String.self, forKey: .obsidianSubdirectory) ?? defaults.obsidianSubdirectory
        self.obsidianIncludeRawTranscript = try container.decodeIfPresent(Bool.self, forKey: .obsidianIncludeRawTranscript) ?? defaults.obsidianIncludeRawTranscript
        self.audioRetentionDays = try container.decodeIfPresent(Int.self, forKey: .audioRetentionDays) ?? defaults.audioRetentionDays
        self.hideFromScreenSharing = try container.decodeIfPresent(Bool.self, forKey: .hideFromScreenSharing) ?? defaults.hideFromScreenSharing
        self.stealthNotchWhenIdle = try container.decodeIfPresent(Bool.self, forKey: .stealthNotchWhenIdle) ?? defaults.stealthNotchWhenIdle
        self.launchToRecordURLSchemeEnabled = try container.decodeIfPresent(Bool.self, forKey: .launchToRecordURLSchemeEnabled) ?? defaults.launchToRecordURLSchemeEnabled
        self.preMeetingContext = try container.decodeIfPresent(String.self, forKey: .preMeetingContext) ?? defaults.preMeetingContext
        self.bridgePort = try container.decodeIfPresent(UInt16.self, forKey: .bridgePort) ?? defaults.bridgePort
        self.bridgeEnabled = try container.decodeIfPresent(Bool.self, forKey: .bridgeEnabled) ?? defaults.bridgeEnabled
        self.pairedExtensionId = try container.decodeIfPresent(String.self, forKey: .pairedExtensionId) ?? defaults.pairedExtensionId
        let decodedProviders = try container.decodeIfPresent([CopilotProviderID].self, forKey: .selectedCopilotProviders) ?? defaults.selectedCopilotProviders
        self.selectedCopilotProviders = decodedProviders.isEmpty ? defaults.selectedCopilotProviders : decodedProviders
        self.fastLaneConfig = try container.decodeIfPresent(FastLaneConfig.self, forKey: .fastLaneConfig) ?? defaults.fastLaneConfig
        self.fastLaneChannel = try container.decodeIfPresent(SidebarChannelOption.self, forKey: .fastLaneChannel) ?? defaults.fastLaneChannel
        self.slowLaneChannel = try container.decodeIfPresent(SidebarChannelOption.self, forKey: .slowLaneChannel) ?? defaults.slowLaneChannel
        self.proactiveRadarEnabled = try container.decodeIfPresent(Bool.self, forKey: .proactiveRadarEnabled) ?? defaults.proactiveRadarEnabled
        self.proactiveRadarIntervalSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .proactiveRadarIntervalSeconds) ?? defaults.proactiveRadarIntervalSeconds
        self.proactiveRadarMinNewChars = try container.decodeIfPresent(Int.self, forKey: .proactiveRadarMinNewChars) ?? defaults.proactiveRadarMinNewChars
        let decodedMaxCards = try container.decodeIfPresent(Int.self, forKey: .proactiveRadarMaxCardsPerRound) ?? defaults.proactiveRadarMaxCardsPerRound
        self.proactiveRadarMaxCardsPerRound = max(1, min(3, decodedMaxCards))
        self.domainGlossary = try container.decodeIfPresent(String.self, forKey: .domainGlossary) ?? defaults.domainGlossary
        let decodedContextFiles = try container.decodeIfPresent([String].self, forKey: .attachedContextFiles) ?? defaults.attachedContextFiles
        self.attachedContextFiles = SessionMetadata.normalizePathList(decodedContextFiles)
        if let decodedDirs = try container.decodeIfPresent([String].self, forKey: .boundDirs) {
            self.boundDirs = SessionMetadata.normalizePathList(decodedDirs)
        } else if let legacyRepo = try legacyContainer.decodeIfPresent(String.self, forKey: .boundRepoPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !legacyRepo.isEmpty {
            self.boundDirs = [legacyRepo]
        } else {
            self.boundDirs = defaults.boundDirs
        }
        self.cloudAudioArchivePath = try container.decodeIfPresent(String.self, forKey: .cloudAudioArchivePath) ?? defaults.cloudAudioArchivePath
        self.openAICompatBaseURL = try container.decodeIfPresent(String.self, forKey: .openAICompatBaseURL) ?? defaults.openAICompatBaseURL
        self.openAICompatModel = try container.decodeIfPresent(String.self, forKey: .openAICompatModel) ?? defaults.openAICompatModel
        self.openAICompatFastModel = try container.decodeIfPresent(String.self, forKey: .openAICompatFastModel) ?? defaults.openAICompatFastModel
        self.openAICompatSlowModel = try container.decodeIfPresent(String.self, forKey: .openAICompatSlowModel) ?? defaults.openAICompatSlowModel
        self.openAICompatSummaryModel = try container.decodeIfPresent(String.self, forKey: .openAICompatSummaryModel) ?? defaults.openAICompatSummaryModel
        self.openAICompatPolishModel = try container.decodeIfPresent(String.self, forKey: .openAICompatPolishModel) ?? defaults.openAICompatPolishModel
        self.autoPolishTranscriptEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoPolishTranscriptEnabled) ?? defaults.autoPolishTranscriptEnabled
        self.customSummaryPrompt = try container.decodeIfPresent(String.self, forKey: .customSummaryPrompt) ?? defaults.customSummaryPrompt
        self.chatGPTSummaryThinkingEffort = try container.decodeIfPresent(ChatGPTThinkingEffort.self, forKey: .chatGPTSummaryThinkingEffort) ?? defaults.chatGPTSummaryThinkingEffort
        self.allowInsecureOpenAIHTTP = try container.decodeIfPresent(Bool.self, forKey: .allowInsecureOpenAIHTTP) ?? defaults.allowInsecureOpenAIHTTP
        self.defaultTerminalAgent = try container.decodeIfPresent(TerminalAgentKind.self, forKey: .defaultTerminalAgent) ?? defaults.defaultTerminalAgent
        self.sidebarVisibleByDefault = try container.decodeIfPresent(Bool.self, forKey: .sidebarVisibleByDefault) ?? defaults.sidebarVisibleByDefault
        self.asrStreamingBackend = try container.decodeIfPresent(RealtimeASRBackendKind.self, forKey: .asrStreamingBackend) ?? defaults.asrStreamingBackend
        self.tingwuTicketSource = try container.decodeIfPresent(TingwuTicketSourceKind.self, forKey: .tingwuTicketSource) ?? defaults.tingwuTicketSource
        self.tingwuAutoRolloverSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .tingwuAutoRolloverSeconds) ?? defaults.tingwuAutoRolloverSeconds
        self.tingwuOfficialJoinURL = try container.decodeIfPresent(String.self, forKey: .tingwuOfficialJoinURL) ?? defaults.tingwuOfficialJoinURL
        self.tingwuAutoCleanupCloudRecords = try container.decodeIfPresent(Bool.self, forKey: .tingwuAutoCleanupCloudRecords) ?? defaults.tingwuAutoCleanupCloudRecords
        self.offlineRefinementBackend = try container.decodeIfPresent(OfflineRefinementBackendKind.self, forKey: .offlineRefinementBackend) ?? defaults.offlineRefinementBackend
        self.asrHubOnlineDiarizationEnabled = try container.decodeIfPresent(Bool.self, forKey: .asrHubOnlineDiarizationEnabled) ?? defaults.asrHubOnlineDiarizationEnabled
        self.preferredMicrophoneUID = try container.decodeIfPresent(String.self, forKey: .preferredMicrophoneUID) ?? defaults.preferredMicrophoneUID
        self.workbenchAlwaysOnTop = try container.decodeIfPresent(Bool.self, forKey: .workbenchAlwaysOnTop) ?? defaults.workbenchAlwaysOnTop
        self.localCLIAgent = try container.decodeIfPresent(TerminalAgentKind.self, forKey: .localCLIAgent) ?? defaults.localCLIAgent
        self.localCLIModel = try container.decodeIfPresent(String.self, forKey: .localCLIModel) ?? defaults.localCLIModel
        let decodedLocalCLITimeout = try container.decodeIfPresent(TimeInterval.self, forKey: .localCLITimeoutSeconds) ?? defaults.localCLITimeoutSeconds
        self.localCLITimeoutSeconds = Self.clampLocalCLITimeout(decodedLocalCLITimeout)
        self.defaultAdvisorStance = try container.decodeIfPresent(AdvisorStance.self, forKey: .defaultAdvisorStance) ?? defaults.defaultAdvisorStance
        self.advisorInterventionLevel = try container.decodeIfPresent(AdvisorInterventionLevel.self, forKey: .advisorInterventionLevel) ?? defaults.advisorInterventionLevel
        self.incomingQuestionKeywords = try container.decodeIfPresent(String.self, forKey: .incomingQuestionKeywords) ?? defaults.incomingQuestionKeywords
        self.customTacticalRecipes = try container.decodeIfPresent([TacticalRecipe].self, forKey: .customTacticalRecipes) ?? defaults.customTacticalRecipes
        let decodedOpacity = try container.decodeIfPresent(Double.self, forKey: .workbenchOpacity) ?? defaults.workbenchOpacity
        self.workbenchOpacity = Self.clampWorkbenchOpacity(decodedOpacity)
        self.secondScreenEnabled = try container.decodeIfPresent(Bool.self, forKey: .secondScreenEnabled) ?? defaults.secondScreenEnabled
        self.secondScreenPort = try container.decodeIfPresent(Int.self, forKey: .secondScreenPort) ?? defaults.secondScreenPort
        self.hotKeyBindings = try container.decodeIfPresent([String: HotKeyBinding].self, forKey: .hotKeyBindings)
        self.calendarPrefillSource = try container.decodeIfPresent(CalendarPrefillSource.self, forKey: .calendarPrefillSource) ?? defaults.calendarPrefillSource
        self.externalCalendarCommand = try container.decodeIfPresent(String.self, forKey: .externalCalendarCommand) ?? defaults.externalCalendarCommand
        self.autoApplyCalendarTitleOnStart = try container.decodeIfPresent(Bool.self, forKey: .autoApplyCalendarTitleOnStart) ?? defaults.autoApplyCalendarTitleOnStart
    }

    public init(
        asrBaseURL: String = "http://127.0.0.1:8765",
        asrProvider: String = "auto",
        captureEngine: CaptureEngineKind = .processTap,
        recordingMode: RecordingMode = .micOnly,
        audioFormat: AudioChunkFormat = .aac,
        echoGuardMode: EchoGuardMode = .auto,
        defaultScenario: ScenarioProfile = .auto,
        silenceNudgeSeconds: TimeInterval = 240,
        mcpPort: UInt16 = 47821,
        mcpEnabled: Bool = true,
        obsidianVaultPath: String = "",
        obsidianSubdirectory: String = "Meetings",
        obsidianIncludeRawTranscript: Bool = false,
        audioRetentionDays: Int = 30,
        hideFromScreenSharing: Bool = false,
        launchToRecordURLSchemeEnabled: Bool = false,
        preMeetingContext: String = "",
        bridgePort: UInt16 = 47822,
        bridgeEnabled: Bool = true,
        pairedExtensionId: String = "",
        selectedCopilotProviders: [CopilotProviderID] = [.chatgptWeb],
        fastLaneConfig: FastLaneConfig = FastLaneConfig(),
        fastLaneChannel: SidebarChannelOption = .api,
        slowLaneChannel: SidebarChannelOption = .api,
        proactiveRadarEnabled: Bool = true,
        proactiveRadarIntervalSeconds: TimeInterval = 150,
        proactiveRadarMinNewChars: Int = 180,
        attachedContextFiles: [String] = [],
        boundDirs: [String] = [],
        cloudAudioArchivePath: String = "",
        openAICompatBaseURL: String = "",
        openAICompatModel: String = "",
        openAICompatFastModel: String = "",
        openAICompatSlowModel: String = "",
        openAICompatSummaryModel: String = "",
        customSummaryPrompt: String = "",
        chatGPTSummaryThinkingEffort: ChatGPTThinkingEffort = .high,
        allowInsecureOpenAIHTTP: Bool = false,
        defaultTerminalAgent: TerminalAgentKind = .agy,
        sidebarVisibleByDefault: Bool = true,
        asrStreamingBackend: RealtimeASRBackendKind = .asrHub,
        tingwuTicketSource: TingwuTicketSourceKind = .auto,
        tingwuAutoRolloverSeconds: TimeInterval = 10_200,
        tingwuOfficialJoinURL: String = "",
        proactiveRadarMaxCardsPerRound: Int = 1,
        domainGlossary: String = "",
        preferredMicrophoneUID: String = "",
        workbenchAlwaysOnTop: Bool = true,
        localCLIAgent: TerminalAgentKind = .codex,
        localCLIModel: String = "",
        localCLITimeoutSeconds: TimeInterval = 120,
        defaultAdvisorStance: AdvisorStance = .architectReview,
        advisorInterventionLevel: AdvisorInterventionLevel = .p0Only,
        incomingQuestionKeywords: String = "",
        customTacticalRecipes: [TacticalRecipe] = [],
        workbenchOpacity: Double = 1.0,
        secondScreenEnabled: Bool = false,
        secondScreenPort: Int = 47823,
        stealthNotchWhenIdle: Bool = false,
        hotKeyBindings: [String: HotKeyBinding]? = nil,
        tingwuAutoCleanupCloudRecords: Bool = false,
        offlineRefinementBackend: OfflineRefinementBackendKind = .auto,
        asrHubOnlineDiarizationEnabled: Bool = true,
        openAICompatPolishModel: String = "",
        autoPolishTranscriptEnabled: Bool = true,
        calendarPrefillSource: CalendarPrefillSource = .appleCalendar,
        externalCalendarCommand: String = "",
        autoApplyCalendarTitleOnStart: Bool = true,
        agentControlEnabled: Bool = false
    ) {
        self.asrBaseURL = asrBaseURL
        self.asrProvider = asrProvider
        self.captureEngine = captureEngine
        self.recordingMode = recordingMode
        self.audioFormat = audioFormat
        self.echoGuardMode = echoGuardMode
        self.defaultScenario = defaultScenario
        self.silenceNudgeSeconds = silenceNudgeSeconds
        self.mcpPort = mcpPort
        self.mcpEnabled = mcpEnabled
        self.agentControlEnabled = agentControlEnabled
        self.obsidianVaultPath = obsidianVaultPath
        self.obsidianSubdirectory = obsidianSubdirectory
        self.obsidianIncludeRawTranscript = obsidianIncludeRawTranscript
        self.audioRetentionDays = audioRetentionDays
        self.hideFromScreenSharing = hideFromScreenSharing
        self.launchToRecordURLSchemeEnabled = launchToRecordURLSchemeEnabled
        self.preMeetingContext = preMeetingContext
        self.bridgePort = bridgePort
        self.bridgeEnabled = bridgeEnabled
        self.pairedExtensionId = pairedExtensionId
        self.selectedCopilotProviders = selectedCopilotProviders.isEmpty ? [.chatgptWeb] : selectedCopilotProviders
        self.fastLaneConfig = fastLaneConfig
        self.fastLaneChannel = fastLaneChannel
        self.slowLaneChannel = slowLaneChannel
        self.proactiveRadarEnabled = proactiveRadarEnabled
        self.proactiveRadarIntervalSeconds = proactiveRadarIntervalSeconds
        self.proactiveRadarMinNewChars = proactiveRadarMinNewChars
        self.proactiveRadarMaxCardsPerRound = max(1, min(3, proactiveRadarMaxCardsPerRound))
        self.domainGlossary = domainGlossary
        self.attachedContextFiles = SessionMetadata.normalizePathList(attachedContextFiles)
        self.boundDirs = SessionMetadata.normalizePathList(boundDirs)
        self.cloudAudioArchivePath = cloudAudioArchivePath
        self.openAICompatBaseURL = openAICompatBaseURL
        self.openAICompatModel = openAICompatModel
        self.openAICompatFastModel = openAICompatFastModel
        self.openAICompatSlowModel = openAICompatSlowModel
        self.openAICompatSummaryModel = openAICompatSummaryModel
        self.customSummaryPrompt = customSummaryPrompt
        self.chatGPTSummaryThinkingEffort = chatGPTSummaryThinkingEffort
        self.allowInsecureOpenAIHTTP = allowInsecureOpenAIHTTP
        self.defaultTerminalAgent = defaultTerminalAgent
        self.sidebarVisibleByDefault = sidebarVisibleByDefault
        self.asrStreamingBackend = asrStreamingBackend
        self.tingwuTicketSource = tingwuTicketSource
        self.tingwuAutoRolloverSeconds = tingwuAutoRolloverSeconds
        self.tingwuOfficialJoinURL = tingwuOfficialJoinURL
        self.preferredMicrophoneUID = preferredMicrophoneUID
        self.workbenchAlwaysOnTop = workbenchAlwaysOnTop
        self.localCLIAgent = localCLIAgent
        self.localCLIModel = localCLIModel
        self.localCLITimeoutSeconds = Self.clampLocalCLITimeout(localCLITimeoutSeconds)
        self.defaultAdvisorStance = defaultAdvisorStance
        self.advisorInterventionLevel = advisorInterventionLevel
        self.incomingQuestionKeywords = incomingQuestionKeywords
        self.customTacticalRecipes = customTacticalRecipes
        self.workbenchOpacity = Self.clampWorkbenchOpacity(workbenchOpacity)
        self.secondScreenEnabled = secondScreenEnabled
        self.secondScreenPort = secondScreenPort
        self.stealthNotchWhenIdle = stealthNotchWhenIdle
        self.hotKeyBindings = hotKeyBindings
        self.tingwuAutoCleanupCloudRecords = tingwuAutoCleanupCloudRecords
        self.offlineRefinementBackend = offlineRefinementBackend
        self.asrHubOnlineDiarizationEnabled = asrHubOnlineDiarizationEnabled
        self.openAICompatPolishModel = openAICompatPolishModel
        self.autoPolishTranscriptEnabled = autoPolishTranscriptEnabled
        self.calendarPrefillSource = calendarPrefillSource
        self.externalCalendarCommand = externalCalendarCommand
        self.autoApplyCalendarTitleOnStart = autoApplyCalendarTitleOnStart
    }

    /// Merges built-in recipes with user custom recipes, deduplicated by normalized slash command
    /// (custom recipes override built-in recipes with the same command).
    public var allTacticalRecipes: [TacticalRecipe] {
        var result: [TacticalRecipe] = []
        var indexByCommand: [String: Int] = [:]

        for recipe in TacticalRecipe.builtInRecipes {
            let normalized = TacticalRecipe.normalizeSlashCommand(recipe.slashCommand)
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            var canonical = recipe
            canonical.slashCommand = normalized
            indexByCommand[key] = result.count
            result.append(canonical)
        }

        for recipe in customTacticalRecipes {
            let normalized = TacticalRecipe.normalizeSlashCommand(recipe.slashCommand)
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            var canonical = recipe
            canonical.slashCommand = normalized
            if let existingIndex = indexByCommand[key] {
                result[existingIndex] = canonical
            } else {
                indexByCommand[key] = result.count
                result.append(canonical)
            }
        }

        return result
    }

    public var effectiveFastModel: String {
        let trimmed = openAICompatFastModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    public var effectiveSlowModel: String {
        let trimmed = openAICompatSlowModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? openAICompatModel.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    public var effectiveSummaryModel: String {
        let summaryTrimmed = openAICompatSummaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summaryTrimmed.isEmpty { return summaryTrimmed }
        return effectiveSlowModel
    }

    public var effectivePolishModel: String {
        let trimmed = openAICompatPolishModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return effectiveFastModel
    }

    public func effectiveFastLaneEnabled(for scenario: ScenarioProfile) -> Bool {
        guard fastLaneConfig.enabled else { return false }
        return scenario.defaultFastLaneEnabled
    }

    public func effectiveSlowLaneEnabled(for scenario: ScenarioProfile) -> Bool {
        guard proactiveRadarEnabled else { return false }
        return scenario.defaultSlowLaneEnabled
    }

    public func effectiveProactiveRadarEnabled(for scenario: ScenarioProfile) -> Bool {
        effectiveSlowLaneEnabled(for: scenario)
    }
}

public enum ChatGPTThinkingEffort: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto = "auto"
    case low = "low"
    case medium = "medium"
    case high = "high"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "自动（不指定）"
        case .low: return "轻度思考 (Low)"
        case .medium: return "标准思考 (Medium)"
        case .high: return "深度思考 (High)"
        }
    }

    public var wireValue: String? {
        switch self {
        case .auto: return nil
        case .low, .medium, .high: return rawValue
        }
    }
}

// MARK: - Copilot Presets & MCP Query

public enum CopilotPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case betterSolution = "better_solution"
    case findRisks = "find_risks"
    case threeMinRecap = "three_min_recap"
    case actionItems = "action_items"
    case answerPoints = "answer_points"
    case copyDelta = "copy_delta"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .betterSolution: return "找更优解"
        case .findRisks: return "找坑追问"
        case .threeMinRecap: return "3分钟速览"
        case .actionItems: return "提炼待办"
        case .answerPoints: return "回答要点"
        case .copyDelta: return "复制增量"
        }
    }

    public var instruction: String {
        switch self {
        case .betterSolution:
            return "基于以上最新讨论，请判断是否存在更简洁、低成本或更高可靠性的更优解：给出 1 句核心建议 + 最多 3 条可立即在会中提出的对比要点。"
        case .findRisks:
            return "请扮演挑刺评审者，针对以上最新讨论找出被忽略的边界条件、一致性/性能隐患或前提假设冲突，输出最多 3 个可直接发问的犀利追问。"
        case .threeMinRecap:
            return "请用极简要点总结刚刚这段讨论的核心议题、已形成共识与尚未收敛的分歧（控制在 5 行内）。"
        case .actionItems:
            return "请从以上讨论中提炼明确的待办事项（Owner、事项、依赖/截止时间，如未明确请标注待确认）。"
        case .answerPoints:
            return "针对对方刚刚的问题，给我 1 句自然开场白 + 3 条极短核心抓手（每条不超过 18 字），方便我立刻口头回答。"
        case .copyDelta:
            return "以上为会议最新增量逐字稿，请先记住上下文，等待我的进一步指令。"
        }
    }
}

public struct MCPTranscriptQuery: Codable, Sendable, Equatable {
    public var sessionId: String?
    public var lastMinutes: Double?
    public var sinceSequence: Int?
    public var speaker: SpeakerTrack?
    public var includeEchoSuppressed: Bool
    public var limit: Int?
    public var maxChars: Int?

    public init(
        sessionId: String? = nil,
        lastMinutes: Double? = nil,
        sinceSequence: Int? = nil,
        speaker: SpeakerTrack? = nil,
        includeEchoSuppressed: Bool = false,
        limit: Int? = nil,
        maxChars: Int? = nil
    ) {
        self.sessionId = sessionId
        self.lastMinutes = lastMinutes
        self.sinceSequence = sinceSequence
        self.speaker = speaker
        self.includeEchoSuppressed = includeEchoSuppressed
        self.limit = limit
        self.maxChars = maxChars
    }
}

// MARK: - Date & Formatting Utilities

public enum MeetingCoding {
    public static func makeEncoder(prettyPrinted: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func formatOffset(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%02d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    public static func formatClockTime(startedAt: Date, offsetSec: Double) -> String {
        let target = startedAt.addingTimeInterval(max(0, offsetSec))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: target)
    }

    public static func formatSessionPrefix(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    public static func formatDateOnly(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public static func formatHourMinuteCompact(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HHmm"
        return formatter.string(from: date)
    }

    public static func slugify(_ raw: String) -> String {
        let normalized = raw.precomposedStringWithCanonicalMapping
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.letters.union(.decimalDigits)
        var out = ""
        var count = 0
        var lastWasDash = false

        for ch in normalized {
            let isAllowed = !ch.unicodeScalars.isEmpty && ch.unicodeScalars.allSatisfy { allowed.contains($0) }
            if isAllowed {
                out.append(ch)
                count += 1
                lastWasDash = false
            } else if !lastWasDash && !out.isEmpty {
                out.append("-")
                count += 1
                lastWasDash = true
            }
            if count >= 40 { break }
        }

        let result = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return result.isEmpty ? "meeting" : result
    }
}
