import AppKit
import AVFoundation
import Foundation
import Observation
import os
import UniformTypeIdentifiers
import MeetingCopilotCore

public struct ScrollJumpRequest: Equatable, Sendable {
    public let id: UUID
    public let sequenceStart: Int
    public let sequenceEnd: Int
    public let chunkId: String?

    public init(
        id: UUID = UUID(),
        sequenceStart: Int,
        sequenceEnd: Int,
        chunkId: String?
    ) {
        self.id = id
        self.sequenceStart = sequenceStart
        self.sequenceEnd = sequenceEnd
        self.chunkId = chunkId
    }
}

public struct PendingQARetryContext: Sendable {
    public let action: SelectionAction
    public let customQuestion: String?
    public let selection: TranscriptSelection?
    public let presetOverride: CopilotPreset?

    public init(
        action: SelectionAction,
        customQuestion: String?,
        selection: TranscriptSelection?,
        presetOverride: CopilotPreset? = nil
    ) {
        self.action = action
        self.customQuestion = customQuestion
        self.selection = selection
        self.presetOverride = presetOverride
    }
}

public enum ToastSeverity: Equatable, Sendable {
    case success
    case info
    case warning
    case error
}

public enum RightPaneTab: String, CaseIterable, Equatable, Sendable {
    case cards
    case summary
}

public enum FocusModeCardItem: Identifiable {
    case liveQA(CopilotCard)
    case insight(InsightCard)

    public var id: String {
        switch self {
        case .liveQA(let card): return "live_qa_\(card.id)"
        case .insight(let card): return "insight_\(card.id)"
        }
    }
}

public enum ReadinessActionKind: Equatable, Sendable {
    case requestMicrophonePermission
    case openMicrophonePrivacySettings
    case openScreenCapturePrivacySettings
    case testQianwenConnection
    case enableSlowLaneLocalCLI
    case openSettingsTab(MeetingCoordinator.SettingsTab)
}

public struct ReadinessCheckItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let targetTab: MeetingCoordinator.SettingsTab
    public let actionLabel: String
    public let actionKind: ReadinessActionKind

    public init(
        id: String,
        title: String,
        detail: String,
        targetTab: MeetingCoordinator.SettingsTab,
        actionLabel: String,
        actionKind: ReadinessActionKind
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.targetTab = targetTab
        self.actionLabel = actionLabel
        self.actionKind = actionKind
    }
}

@MainActor
@Observable
public final class MeetingClockState {
    public var elapsedSeconds: TimeInterval = 0 {
        didSet {
            let formatted = Self.formatElapsedTime(elapsedSeconds)
            if formatted != formattedElapsedTime {
                formattedElapsedTime = formatted
            }
        }
    }

    public private(set) var formattedElapsedTime: String = "00:00:00"

    public init(elapsedSeconds: TimeInterval = 0) {
        self.elapsedSeconds = elapsedSeconds
        self.formattedElapsedTime = Self.formatElapsedTime(elapsedSeconds)
    }

    private static func formatElapsedTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hrs, mins, secs)
    }
}

public enum TranscriptTimelineItem: Identifiable, Sendable, Equatable {
    case segment(TranscriptSegment)
    case bookmark(Bookmark)

    public var id: String {
        switch self {
        case .segment(let s): return "seg_\(s.chunkId)"
        case .bookmark(let b): return "bm_\(b.id)"
        }
    }

    public var offsetSec: Double {
        switch self {
        case .segment(let s): return s.startOffsetSec
        case .bookmark(let b): return b.offsetSec
        }
    }

    public var tieBreaker: Int {
        switch self {
        case .segment(let s): return s.sequence * 2
        case .bookmark: return Int.max
        }
    }
}

@MainActor
@Observable
public final class MeetingCoordinator {
    public enum WorkbenchSessionMode: Equatable, Sendable {
        case newDraft
        case live
        case archivedHistory
    }

    public enum RecordingState: String, Sendable, Equatable {
        case idle
        case starting
        case recording
        case pausing
        case paused
        case switching
        case stopping
    }

    // Core actors & services
    public let store: SessionStore
    public let keychain: KeychainStore
    public let secretsVault: KeychainSecretsVault
    let audioPipeline: AudioPipeline
    let mcpHandler: MCPProtocolHandler
    let mcpAuditStore: MCPAccessAuditStore
    var mcpServer: LocalHTTPMCPServer?
    var bridgeServer: LocalCopilotBridgeServer?
    var openAIBackend: OpenAICompatibleCopilotBackend?
    var localCLIBackend: LocalCLICopilotBackend?
    let cardStore: CardStore
    let knownTermsStore: KnownTermsStore
    let sidebarEngine: SidebarInsightEngine
    let handoffDispatcher: AgentHandoffDispatcher
    let contextPackLoader = ContextPackLoader()
    let copilotSessionManager: CopilotSessionManager
    let summarizer = PostMeetingSummarizer()
    let audioRetentionManager: AudioRetentionManager
    var transcriptionQueue: TranscriptionQueue?
    var clipboard = SmartDeltaClipboard()
    var askSessionHistory = AskSessionHistory()
    let exporter = ObsidianExporter()
    let knowledgeIndex = SessionKnowledgeIndex()
    let calendarService: any CalendarPrefillProviding
    var secondScreenServer: LocalSecondScreenServer?
    @ObservationIgnored public var screenCaptureService: any ScreenContextCapturing
    @ObservationIgnored var incomingQuestionDetector = IncomingQuestionDetector()

    // Session & Recording state
    public let clockState = MeetingClockState()
    public let settingsDraft = SettingsDraftState()
    public let audioPlayer = SessionAudioPlayer()
    @ObservationIgnored var cachedAudioManifestSessionId: String? = nil
    @ObservationIgnored var cachedAudioManifestEntries: [AudioChunkManifestEntry] = []
    public var config: AppConfig = AppConfig()
    public var currentSession: SessionMetadata?
    public var segments: [TranscriptSegment] = []
    public var bookmarks: [Bookmark] = []
    public internal(set) var transcriptRevision: Int = 0
    public internal(set) var cachedTimelineItems: [TranscriptTimelineItem] = []
    var cachedVisibleSegments: [TranscriptSegment] = []
    var cachedPendingChunksCount: Int = 0
    var cachedFailedChunksCount: Int = 0
    var cachedSessionInactiveRecoverableCount: Int = 0
    @ObservationIgnored var segmentIndexByChunkId: [String: Int] = [:]
    @ObservationIgnored var cachedTimelineSessionActive: Bool = false
    public var recordingState: RecordingState = .idle {
        didSet {
            if oldValue != recordingState {
                syncTimelineForSessionActivityChange()
                if recordingState == .idle || recordingState == .starting {
                    resetIncomingQuestionDetectorState()
                }
                notifyCollapsedNotchStateIfNeeded()
            }
        }
    }
    var pendingStopAfterTransition: Bool = false
    public var remoteLevel: Float = 0
    public var meLevel: Float = 0
    public var activeOutputRoute: AudioOutputRouteKind = .unknown

    // Workbench & HUD UI State (all mutable state lives here; zero SwiftUI State macros in Views)
    public var activeNotchGeometry: NotchGeometry = NotchGeometry.detect(for: nil)
    public var isHoveringNotch: Bool = false
    public var isExpanded: Bool = false
    public var isMaximized: Bool = false
    public var isWindowPinnedOnTop: Bool = true
    public var isStandardWindowHidden: Bool = false
    @ObservationIgnored public var onToggleStandardWindowZoom: (@MainActor () -> Void)?
    public var isRightSidebarVisible: Bool = true
    public var workbenchSplitRatio: CGFloat = 0.56
    public var isHoveringSplitDivider: Bool = false
    @ObservationIgnored public var suppressNextTopTitleBlurCommit: Bool = false
    public var isAutoScrollEnabled: Bool = true
    public var isTextSelectionMode: Bool = false
    public var showRawTranscript: Bool = false
    public var isPolishingTranscript: Bool = false
    public var polishProgressCompleted: Int = 0
    public var polishProgressTotal: Int = 0
    public var renameSpeakerAnchorSegmentId: String? = nil
    public var renameSpeakerAnchorChipId: String? = nil
    public var showTranscriptSearchBar: Bool = false
    public var transcriptSearchQuery: String = ""
    public var transcriptSearchMatchIndex: Int = 0
    public var transcriptSearchFocusRequestToken: Int = 0
    public var hoveredTranscriptSegmentId: String? = nil
    public var showAdvisorControlPopover: Bool = false
    @ObservationIgnored public var suppressAutoDisableUntil: Date = .distantPast
    @ObservationIgnored public var suppressAutoResumeUntil: Date = .distantPast
    public var selectedSlashIndex: Int = 0
    public var isSlashAutocompleteDismissed: Bool = false
    public var showResetThreadsConfirm: Bool = false
    public var showSetupBoundDirsPopover: Bool = false
    public var showSetupContextFilesPopover: Bool = false
    public var confirmClearSetupBoundDirs: Bool = false
    public var confirmClearSetupContextFiles: Bool = false
    public var confirmClearBoundDirs: Bool = false
    public var confirmClearContextFiles: Bool = false
    public var showBookmarkBar: Bool = false {
        didSet {
            if oldValue != showBookmarkBar {
                notifyCollapsedNotchStateIfNeeded()
            }
        }
    }
    public var showContextFilesPopover: Bool = false
    public var showBoundDirsPopover: Bool = false
    public var readinessBannerDismissed: Bool = false
    public var selectedSettingsTab: SettingsTab = .aiSidebar
    public var bookmarkDraft: String = ""
    public var sessionTitleDraft: String = "" {
        didSet {
            if currentSession == nil && !isSessionActive && !isReplaySimulating && draftTitle != sessionTitleDraft {
                draftTitle = sessionTitleDraft
            }
        }
    }
    public var draftTitle: String = ""
    public var draftScenario: ScenarioProfile = .auto
    var hasExplicitDraftScenarioSelection: Bool = false
    public var draftRecordingMode: RecordingMode = .micOnly
    var hasExplicitDraftRecordingModeSelection: Bool = false
    public var draftASRStreamingBackend: RealtimeASRBackendKind? = nil
    public var activeSessionASRStreamingBackend: RealtimeASRBackendKind? = nil
    public var draftSteeringAnchors: [SteeringAnchor] = []
    public var draftAIEgressDisabled: Bool = false
    public var setupCalendarBannerDismissed: Bool = false
    public var showSetupAnchorComposer: Bool = false
    public var setupAnchorDraft: String = ""
    public var followUpDraft: String = ""
    public var toastMessage: String?
    public var toastSeverity: ToastSeverity = .info
    public var failedHotKeys: [String] = []
    public var failedHotKeyByActionId: [String: String] = [:]
    public var recordingHotKeyActionId: String? = nil
    @ObservationIgnored var hotKeyRecorderEventMonitor: Any?
    @ObservationIgnored weak var hotKeyRecorderWindow: NSWindow?
    public var warningBanner: AudioCaptureWarning?
    public var silenceNudgeActive: Bool = false

    // Selection & Card Jump-Back State
    public var selectedSegmentIds: Set<String> = []
    public var lastClickedSegmentId: String?
    public var dragSelectedTextSelection: TranscriptSelection?
    public var selectionClearToken: Int = 0
    public var scrollJumpRequest: ScrollJumpRequest?
    public var highlightedSequenceRange: ClosedRange<Int>?

    // ASR & MCP State (committed runtime secrets isolated from unsaved settingsDraft)
    var vaultLoadFailed: Bool = false
    var committedASRToken: String = ""
    var committedASRTokenLoadFailed: Bool = false
    public var healthCheckMessage: String?
    public var isTestingHealth: Bool = false
    public var mcpServerRunning: Bool = false
    var currentMCPAuthToken: String = ""
    public var mcpAuthTokenAvailable: Bool = false
    public var selectedMCPClientTarget: MCPClientTarget = .codex
    public var recentMCPAuditEntries: [MCPAccessAuditEntry] = []
    public var historicalRecoverableChunksCount: Int = 0

    // P1A Sidebar Insight Engine, Persisted Cards, Usage & Known Terms State
    public var insightCards: [InsightCard] = [] {
        didSet {
            rebuildInsightCardCaches()
        }
    }
    public var cardFilterKind: InsightCard.Kind? = nil {
        didSet {
            if oldValue != cardFilterKind {
                rebuildFilteredInsightCardsCache()
            }
        }
    }
    var cachedNonDownvotedInsightCards: [InsightCard] = []
    public internal(set) var cachedFilteredInsightCards: [InsightCard] = []
    var cachedCardCountsByKind: [InsightCard.Kind: Int] = [:]
    public var sidebarStatus: SidebarEngineStatus = .idle
    public var isSidebarPaused: Bool = false
    public var isSlowLaneEnabled: Bool = true
    public var aiEgressDisabled: Bool = false
    public var unreadCautionCardsCount: Int = 0 {
        didSet {
            if (oldValue > 0) != (unreadCautionCardsCount > 0) {
                notifyCollapsedNotchStateIfNeeded()
            }
        }
    }
    public var sessionUsageSummary: LLMUsageSummary = .empty
    public var knownTerms: [KnownTermEntry] = []
    public var loadedContextPack: LoadedContextPack?

    // P1A OpenAI-Compatible API Config & Testing State
    var committedOpenAIAPIKey: String = ""
    var committedOpenAIAPIKeyLoadFailed: Bool = false
    public var openAIBackendInitError: String?
    public var isTestingOpenAIAPI: Bool = false
    public var isFetchingOpenAIModels: Bool = false
    public var openAIAvailableModels: [String] = []
    public var openAIHealthCheckMessage: String?

    // Milestone A: Native Local CLI Engine State
    public var isLocalCLIAvailable: Bool = false
    public var isTestingLocalCLI: Bool = false
    public var localCLIHealthCheckMessage: String? = nil

    // P1A Agent Handoff & Herdr Discovery State
    public var herdrAvailable: Bool = false
    public var activeHerdrAgents: [HerdrActiveAgent] = []
    public var isRefreshingHerdr: Bool = false
    public var isDispatchingHandoff: Bool = false

    // P1B Chrome Companion Bridge, Live Streaming QA, Summary & Audio Retention State
    public var bridgeServerRunning: Bool = false
    public var bridgeStatus: BridgeConnectionStatus = .disconnected
    var bridgePairingToken: String = ""
    public var bridgeTokenAvailable: Bool = false
    public var lastRejectedExtensionId: String?
    public var liveQACard: CopilotCard? {
        didSet {
            if let current = liveQACard, oldValue?.id != current.id {
                if focusModeCardIndex == 0 {
                    focusModeCardIndex = 0
                }
            } else if liveQACard == nil && oldValue != nil {
                clampFocusModeCardIndex()
            }
        }
    }
    public var selectedProviderTabByCard: [String: CopilotProviderID] = [:]
    public var isCopilotRequestInFlight: Bool = false
    public var lastQARetryContext: PendingQARetryContext?
    public var isGeneratingSummary: Bool = false
    public var lastSummaryResult: PostMeetingSummaryResult?
    public var currentSummaryMarkdown: String? = nil
    @ObservationIgnored var persistedSummaryMarkdown: String? = nil
    @ObservationIgnored var summarySaveGeneration: UInt64 = 0
    @ObservationIgnored var summarySaveTask: Task<Void, Never>? = nil
    public var rightPaneTab: RightPaneTab = .cards
    public var isCardFocusMode: Bool = false
    public var focusModeCardIndex: Int = 0
    public var expiredAudioCandidates: [ExpiredAudioCandidate] = []
    public var isManagingAudioRetention: Bool = false
    public var expiredAudioBannerDismissed: Bool = false

    // P1B v1.4 Cloud Live Streaming ASR (Tingwu / Qianwen Record) & Post-Meeting Offline Refinement
    public var liveDraftCaptions: [SpeakerTrack: LiveDraftCaption] = [:]
    public var isTingwuStreamingActive: Bool = false
    public var tingwuStatusNotice: String?
    public var isRefiningOffline: Bool = false
    public var offlineRefinementProgress: String?
    public var isChaptersExpanded: Bool = false
    public var currentSessionHasLocalAudioChunks: Bool = false
    var committedTingwuOfficialJoinURL: String = ""
    var committedTingwuOfficialJoinURLLoadFailed: Bool = false
    public var openCLIBinaryPath: String? = nil
    public var isTestingQianwenConnection: Bool = false
    public var qianwenHealthCheckMessage: String? = nil
    public var qianwenHealthCheckPassed: Bool? = nil
    public var qianwenHealthCheckUsedOpenCLI: Bool = false

    // v1.4.1 Microphone Selection & Live Mic Tester
    public var availableMicrophones: [AudioInputDeviceInfo] = []
    public var isTestingMicrophone: Bool = false
    public var micTestLevel: Float = 0
    public var micTestStatusText: String = ""
    public var micAuthorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    public var micPermissionStatusText: String = ""
    var micTestCapture: MicrophoneCapture?
    var micTestGeneration: UInt64 = 0

    // v1.4.1 History Meeting Drawer & CRUD State
    public var recentSessions: [SessionMetadata] = []
    public var showHistoryDrawer: Bool = false
    public var confirmDeleteSessionId: String? = nil
    public var historySearchQuery: String = "" {
        didSet {
            if oldValue != historySearchQuery {
                scheduleHistoryFullTextSearch()
            }
        }
    }
    public var historyFullTextMatches: [TranscriptSearchHit] = []
    public var isSearchingHistoryFullText: Bool = false
    @ObservationIgnored var historySearchDebounceTask: Task<Void, Never>?
    public var renamingSessionId: String? = nil
    public var renameSessionDraft: String = ""

    // v1.4.1 In-App Accelerated Live UI Replay Simulation
    public var isReplaySimulating: Bool = false {
        didSet {
            if oldValue != isReplaySimulating {
                notifyCollapsedNotchStateIfNeeded()
            }
        }
    }
    public var isReplayPaused: Bool = false
    public var replaySpeed: Double = 10.0
    public var replayProgressText: String = ""
    public var replayMissingAINotice: String? = nil
    var replayTask: Task<Void, Never>?
    var replayGeneration: UInt64 = 0
    var isReplayUsingLiveSidebar: Bool = false

    // v1.6 Tactical Advisor ("会中 AI 参谋")
    public var activeAdvisorStance: AdvisorStance = .architectReview
    public var activeInterventionLevel: AdvisorInterventionLevel = .p0Only
    public var tacticalInputText: String = ""
    public var pendingScreenSnapshot: ScreenContextSnapshot? = nil
    public var isCapturingScreenContext: Bool = false
    public var includeScreenImageOnNextAsk: Bool = false
    public var pendingIncomingQuestion: DetectedIncomingQuestion? = nil {
        didSet {
            if oldValue != pendingIncomingQuestion {
                notifyCollapsedNotchStateIfNeeded()
            }
        }
    }
    public var notchTacticalTickerText: String? = nil {
        didSet {
            if oldValue != notchTacticalTickerText {
                notifyCollapsedNotchStateIfNeeded()
            }
        }
    }
    public var tacticalInputFocusToken: Int = 0
    public var pendingTacticalInputFocus: Bool = false
    public var isRunningTacticalAsk: Bool = false
    @ObservationIgnored var isActiveTacticalAskAutoTriggered: Bool = false

    // v1.7 Stealth Opacity, Click-Through Teleprompter, BM25 RAG, Steering Anchors,
    // Inline Speaker Rename, Zero-Cost Talk-Ratio, Launch Calendar Prefill & Local Second Screen
    public var workbenchOpacity: Double = 1.0
    public var isClickThroughMode: Bool = false
    public var steeringAnchors: [SteeringAnchor] = []
    public var talkRatioSnapshot: TalkRatioSnapshot = .empty
    public var knowledgeIndexedChunkCount: Int = 0
    public var knowledgeIndexedFileCount: Int = 0
    public var upcomingCalendarMeeting: UpcomingCalendarMeeting? = nil
    public var isTestingCalendarCommand: Bool = false
    public var calendarCommandTestMessage: String? = nil
    @ObservationIgnored var activeCalendarAutoTitleTask: Task<Void, Never>?
    @ObservationIgnored var activeSessionCalendarAttendeeCount: Int? = nil
    public var calendarAccessState: CalendarAccessState = .notDetermined
    public var isSecondScreenRunning: Bool = false
    public var secondScreenPairingURL: String = ""
    public var showSecondScreenPopover: Bool = false
    public var showSpeakerRenamePopover: Bool = false
    public var renameSpeakerTargetLabel: String = ""
    public var renameSpeakerRawLabel: String = ""
    public var renameSpeakerDraftName: String = ""
    public var renameSpeakerScope: SpeakerRenameScope = .allMatchingRawSpeaker

    // Callbacks for AppKit panel sync
    public var onLayoutStateChanged: (@MainActor () -> Void)?
    public var onSharingTypeChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onRequestKeyWindowFocus: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onOpacityChanged: (@MainActor (Double) -> Void)?
    @ObservationIgnored public var onClickThroughChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onCenterWorkbenchAtTop: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onCollapsedToast: (@MainActor (String, ToastSeverity) -> Void)?
    @ObservationIgnored public var onReloadHotKeys: (@MainActor ([String: HotKeyBinding]?) -> Void)?
    @ObservationIgnored public var onSetHotKeySuspended: (@MainActor (Bool) -> Void)?

    var activeTingwuSession: TingwuStreamingSession?
    var activeTingwuGeneration: UInt64 = 0
    var activeASRHubPreview: ASRHubLivePreviewManager?
    var activeASRHubPreviewGeneration: UInt64 = 0
    var asrHubOnlineDiarizationAvailable: Bool = false
    @ObservationIgnored var lastTingwuFinalEndOffsetByTrack: [SpeakerTrack: Double] = [:]
    @ObservationIgnored var enqueuedBackfillChunkIds: Set<String> = []
    @ObservationIgnored var historicalRecoverableDebounceTask: Task<Void, Never>?
    let activeTingwuForwarderLock = OSAllocatedUnfairLock<TingwuStreamingSession?>(initialState: nil)
    let activeASRHubPreviewLock = OSAllocatedUnfairLock<ASRHubLivePreviewManager?>(initialState: nil)
    let tingwuTicketSourceLock = OSAllocatedUnfairLock<TingwuTicketSourceKind>(initialState: .auto)
    var activeOfflineRefinementTask: Task<Void, Never>?
    var activeOfflineRefinementGeneration: Int = 0
    @ObservationIgnored var activeTranscriptPolishTask: Task<Void, Never>?
    @ObservationIgnored var activeTranscriptPolishGeneration: UInt64 = 0
    @ObservationIgnored var livePolishDebounceTask: Task<Void, Never>?
    @ObservationIgnored var livePolishQueueFirstSeenAt: Date?
    @ObservationIgnored var livePolishSessionId: String?
    @ObservationIgnored var livePolishAttemptedChunkIds: Set<String> = []
    @ObservationIgnored var activeScenarioClassifyTask: Task<Void, Never>?
    @ObservationIgnored var llmScenarioClassifyInFlightSessionId: String?
    @ObservationIgnored var llmScenarioClassifiedSessionIds: Set<String> = []
    var elapsedTimer: Timer?
    var toastDismissTask: Task<Void, Never>?
    var highlightClearTask: Task<Void, Never>?
    var bookmarkNudgeTask: Task<Void, Never>?
    var activeLiveQATask: Task<Void, Never>?
    var activeQAGeneration: Int = 0
    var activeSummaryTask: Task<Void, Never>?
    var activeSummaryGeneration: Int = 0
    var activeExportSummaryTasks: [String: Task<Void, Never>] = [:]
    var lastSummarySessionId: String?
    enum ActiveQABackendKind {
        case webBridge
        case openAI
        case localCLI
    }
    var activeQABackend: ActiveQABackendKind?
    var activeOpenAIRequestId: String?
    var activeBridgeRequestId: String?
    var notchTickerDismissTask: Task<Void, Never>?
    var tacticalFocusRetryTask: Task<Void, Never>?
    var activeScreenCaptureTask: Task<Void, Never>?
    var activeScreenCaptureGeneration: UInt64 = 0
    @ObservationIgnored var knowledgeRebuildTask: Task<Void, Never>?
    @ObservationIgnored var knowledgeIndexGeneration: UInt64 = 0
    @ObservationIgnored var knowledgeIndexSessionId: String? = nil
    @ObservationIgnored var opacitySaveTask: Task<Void, Never>?
    @ObservationIgnored var secondScreenLifecycleGeneration: UInt64 = 0
    @ObservationIgnored var secondScreenBoundSessionId: String? = nil
    @ObservationIgnored var hasStandbyAnchorsPending: Bool = false
    @ObservationIgnored var pendingCalendarTitle: String? = nil
    var apiQASentChunkIdsBySession: [String: Set<String>] = [:]
    var apiQASentBookmarkIdsBySession: [String: Set<String>] = [:]
    var accumulatedActiveSeconds: TimeInterval = 0
    var currentSegmentStartDate: Date?

    public var dataDirectoryURL: URL {
        store.baseDirectory
    }

    public init(
        store: SessionStore = SessionStore(),
        keychain: KeychainStore = KeychainStore(),
        screenCaptureService: any ScreenContextCapturing = NativeScreenContextCaptureService(),
        calendarService: any CalendarPrefillProviding = EventKitCalendarPrefillService()
    ) {
        self.store = store
        self.keychain = keychain
        self.screenCaptureService = screenCaptureService
        self.calendarService = calendarService
        self.secretsVault = KeychainSecretsVault(
            service: keychain.service,
            localFallbackFileURL: store.baseDirectory.appendingPathComponent("secrets_vault.json")
        )
        self.audioPipeline = AudioPipeline()
        self.mcpHandler = MCPProtocolHandler(store: store)
        self.mcpAuditStore = MCPAccessAuditStore(baseDirectory: store.baseDirectory)
        self.cardStore = CardStore(store: store)
        self.knownTermsStore = KnownTermsStore(baseDirectory: store.baseDirectory)
        self.sidebarEngine = SidebarInsightEngine(
            knownTermsStore: self.knownTermsStore,
            cardStore: self.cardStore
        )
        self.handoffDispatcher = AgentHandoffDispatcher(store: store)
        self.copilotSessionManager = CopilotSessionManager(
            store: store,
            contextPackLoader: self.contextPackLoader
        )
        self.audioRetentionManager = AudioRetentionManager(store: store)
    }

    // MARK: - Bootstrap & Teardown

    public func bootstrap() async {
        do {
            config = try await store.loadConfig()
        } catch {
            config = AppConfig()
        }
        let ticketSource = config.tingwuTicketSource
        tingwuTicketSourceLock.withLock { $0 = ticketSource }

        isRightSidebarVisible = config.sidebarVisibleByDefault
        isWindowPinnedOnTop = config.workbenchAlwaysOnTop
        workbenchOpacity = AppConfig.clampWorkbenchOpacity(config.workbenchOpacity)
        activeAdvisorStance = config.defaultAdvisorStance
        activeInterventionLevel = config.advisorInterventionLevel
        draftRecordingMode = config.recordingMode
        hasExplicitDraftRecordingModeSelection = false
        draftASRStreamingBackend = nil
        activeSessionASRStreamingBackend = nil

        let legacyPlaintextJoinURL = config.tingwuOfficialJoinURL.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let vaultResult = try secretsVault.loadOrMigrateAll()
            let secrets = vaultResult.secrets
            let partialFailures = Set(vaultResult.partialLegacyFailures)
            let allLegacyReadsFailed = secrets.isEmpty && !partialFailures.isEmpty

            vaultLoadFailed = allLegacyReadsFailed

            committedASRTokenLoadFailed = partialFailures.contains(KeychainStore.asrTokenAccount)
            committedASRToken = committedASRTokenLoadFailed ? "" : (secrets[KeychainStore.asrTokenAccount] ?? "")

            committedOpenAIAPIKeyLoadFailed = partialFailures.contains(KeychainStore.openAICompatAPIKeyAccount)
                || partialFailures.contains(KeychainStore.legacyOpenAICompatAPIKeyAccount)
            committedOpenAIAPIKey = committedOpenAIAPIKeyLoadFailed
                ? ""
                : (secrets[KeychainStore.openAICompatAPIKeyAccount] ?? "")

            var pendingVaultUpdates: [String: String] = [:]

            let bridgeTokenLoadFailed = partialFailures.contains(KeychainStore.bridgePairingTokenAccount)
            if let existingBridgeToken = secrets[KeychainStore.bridgePairingTokenAccount], !existingBridgeToken.isEmpty {
                bridgePairingToken = existingBridgeToken
                bridgeTokenAvailable = true
            } else if bridgeTokenLoadFailed || allLegacyReadsFailed {
                // Fallback ephemeral session token; never overwrite a failed legacy item or create a premature vault marker.
                bridgePairingToken = KeychainStore.generateSecureHexToken(byteCount: 32)
                bridgeTokenAvailable = true
            } else {
                let generated = KeychainStore.generateSecureHexToken(byteCount: 32)
                bridgePairingToken = generated
                bridgeTokenAvailable = true
                pendingVaultUpdates[KeychainStore.bridgePairingTokenAccount] = generated
            }

            let mcpTokenLoadFailed = partialFailures.contains(KeychainStore.mcpAuthTokenAccount)
            if let existingMCPToken = secrets[KeychainStore.mcpAuthTokenAccount], !existingMCPToken.isEmpty {
                currentMCPAuthToken = existingMCPToken
                mcpAuthTokenAvailable = true
            } else if mcpTokenLoadFailed || allLegacyReadsFailed {
                // Fallback ephemeral session token; never overwrite a failed legacy item or create a premature vault marker.
                currentMCPAuthToken = KeychainStore.generateSecureHexToken(byteCount: 32)
                mcpAuthTokenAvailable = true
            } else {
                let generated = KeychainStore.generateSecureHexToken(byteCount: 32)
                currentMCPAuthToken = generated
                mcpAuthTokenAvailable = true
                pendingVaultUpdates[KeychainStore.mcpAuthTokenAccount] = generated
            }

            let tingwuPartialFailed = partialFailures.contains(KeychainStore.tingwuOfficialJoinURLAccount)
            var shouldScrubLegacyPlaintextJoinURL = false
            var migratingLegacyPlaintextJoinURL = false
            if tingwuPartialFailed {
                committedTingwuOfficialJoinURL = ""
                committedTingwuOfficialJoinURLLoadFailed = true
            } else if let storedJoinURL = secrets[KeychainStore.tingwuOfficialJoinURLAccount], !storedJoinURL.isEmpty {
                committedTingwuOfficialJoinURL = storedJoinURL
                committedTingwuOfficialJoinURLLoadFailed = false
                shouldScrubLegacyPlaintextJoinURL = !config.tingwuOfficialJoinURL.isEmpty
            } else if !legacyPlaintextJoinURL.isEmpty {
                if allLegacyReadsFailed {
                    // Defer migration while all legacy Keychain reads failed; preserve plaintext in config.json.
                    committedTingwuOfficialJoinURL = ""
                    committedTingwuOfficialJoinURLLoadFailed = true
                } else {
                    committedTingwuOfficialJoinURL = legacyPlaintextJoinURL
                    committedTingwuOfficialJoinURLLoadFailed = false
                    pendingVaultUpdates[KeychainStore.tingwuOfficialJoinURLAccount] = legacyPlaintextJoinURL
                    migratingLegacyPlaintextJoinURL = true
                }
            } else {
                committedTingwuOfficialJoinURL = ""
                committedTingwuOfficialJoinURLLoadFailed = false
                shouldScrubLegacyPlaintextJoinURL = !config.tingwuOfficialJoinURL.isEmpty
            }

            if !pendingVaultUpdates.isEmpty {
                do {
                    try secretsVault.update { vault in
                        for (accountKey, secretValue) in pendingVaultUpdates {
                            vault[accountKey] = secretValue
                        }
                    }
                    if migratingLegacyPlaintextJoinURL {
                        shouldScrubLegacyPlaintextJoinURL = true
                    }
                } catch {
                    // Newly generated bridge/MCP tokens remain active as ephemeral in-memory session tokens.
                    if migratingLegacyPlaintextJoinURL {
                        // Preserve un-migrated plaintext in config.json if Keychain write failed.
                        committedTingwuOfficialJoinURL = ""
                        committedTingwuOfficialJoinURLLoadFailed = true
                    }
                }
            }

            if shouldScrubLegacyPlaintextJoinURL {
                config.tingwuOfficialJoinURL = ""
                try? await store.saveConfig(config)
            }
        } catch {
            vaultLoadFailed = true
            committedASRToken = ""
            committedASRTokenLoadFailed = true
            committedOpenAIAPIKey = ""
            committedOpenAIAPIKeyLoadFailed = true
            committedTingwuOfficialJoinURL = ""
            committedTingwuOfficialJoinURLLoadFailed = true
            // Fallback ephemeral session tokens if Keychain is temporarily locked; never log raw values.
            bridgePairingToken = KeychainStore.generateSecureHexToken(byteCount: 32)
            bridgeTokenAvailable = true
            currentMCPAuthToken = KeychainStore.generateSecureHexToken(byteCount: 32)
            mcpAuthTokenAvailable = true
        }

        if !currentMCPAuthToken.isEmpty {
            try? await store.writeMCPTokenFile(currentMCPAuthToken)
        }

        await copilotSessionManager.setEgressAllowedProvider { [weak self] in
            await MainActor.run {
                !(self?.aiEgressDisabled ?? true)
            }
        }

        await sidebarEngine.setStatusChangeHandler { [weak self] status in
            await MainActor.run {
                self?.sidebarStatus = status
            }
        }
        await sidebarEngine.setAdvisorStance(activeAdvisorStance)
        await sidebarEngine.setInterventionLevel(activeInterventionLevel)

        draftScenario = config.defaultScenario
        isSlowLaneEnabled = config.proactiveRadarEnabled && draftScenario.defaultSlowLaneEnabled
        isSidebarPaused = !config.effectiveFastLaneEnabled(for: draftScenario)
            && !isSlowLaneEnabled
        rebuildOpenAIBackend()
        rebuildLocalCLIBackend()
        settingsDraft.snapshot(
            config: config,
            asrToken: committedASRToken,
            asrTokenLoadFailed: committedASRTokenLoadFailed,
            openAIAPIKey: committedOpenAIAPIKey,
            openAIAPIKeyLoadFailed: committedOpenAIAPIKeyLoadFailed,
            tingwuOfficialJoinURL: committedTingwuOfficialJoinURL,
            tingwuOfficialJoinURLLoadFailed: committedTingwuOfficialJoinURLLoadFailed,
            isLocalCLIAvailable: isLocalCLIAvailable
        )

        activeOutputRoute = EchoGuard.detectDefaultOutputRoute()
        refreshAvailableMicrophones()
        refreshOpenCLIAvailability()
        settingsDraft.refreshScreenCaptureAccess()
        onSharingTypeChanged?(config.hideFromScreenSharing)
        onOpacityChanged?(workbenchOpacity)
        onClickThroughChanged?(isClickThroughMode)
        onLayoutStateChanged?()

        // Normalize any crash-leftover `.recording` sessions on disk before loading latest session / history.
        await normalizeCrashLeftoverRecordingSessions()

        // Start cleanly in `.newDraft` mode so launching the app is immediately ready for a new meeting,
        // while keeping full session history 1 click away in the session drawer.
        currentSession = nil
        showBookmarkBar = false
        pendingTacticalInputFocus = false
        tacticalFocusRetryTask?.cancel()
        tacticalFocusRetryTask = nil
        draftTitle = ""
        sessionTitleDraft = ""
        draftScenario = config.defaultScenario
        draftSteeringAnchors = []
        draftAIEgressDisabled = false
        hasStandbyAnchorsPending = false
        setupCalendarBannerDismissed = false
        showSetupAnchorComposer = false
        setupAnchorDraft = ""
        replaceTranscriptState(segments: [], bookmarks: [])
        insightCards = []
        sessionUsageSummary = .empty
        let defaultSlowEnabled = config.proactiveRadarEnabled && draftScenario.defaultSlowLaneEnabled
        let defaultPaused = !config.effectiveFastLaneEnabled(for: draftScenario) && !defaultSlowEnabled
        isSlowLaneEnabled = defaultSlowEnabled
        isSidebarPaused = defaultPaused
        aiEgressDisabled = false
        isChaptersExpanded = false
        currentSessionHasLocalAudioChunks = false
        elapsedSeconds = 0
        accumulatedActiveSeconds = 0
        talkRatioSnapshot = .empty
        await refreshSessionHistory()

        reloadContextPack()
        await syncSessionAnchorsAndKnowledge(for: nil)
        await loadKnownTerms()
        await configureTranscriptionQueue()
        await recoverIncompleteChunksAcrossSessions()
        await restartLocalMCPServerIfNeeded()
        await restartLocalBridgeServerIfNeeded()

        // Silent launch-time calendar prefill (zero permission dialog & zero background daemon).
        let activeCalService = effectiveCalendarService
        calendarAccessState = activeCalService.currentAuthorizationState()
        if calendarAccessState == .authorized {
            upcomingCalendarMeeting = await activeCalService.fetchActiveOrUpcomingMeeting(
                withinMinutes: 30,
                requestPermissionIfNeeded: false
            )
        } else {
            upcomingCalendarMeeting = nil
        }
        // NOTE (v1.3): Audio retention scan is intentionally NOT run in bootstrap()
        // so 1-second cold-launch-to-record never prompts or blocks.
    }

    public func shutdown() async {
        disableClickThroughMode()
        if let pendingOpacitySave = opacitySaveTask {
            pendingOpacitySave.cancel()
            opacitySaveTask = nil
            let pendingOpacity = workbenchOpacity
            _ = try? await store.updateConfig { $0.workbenchOpacity = pendingOpacity }
        }
        stopElapsedTimer()
        historicalRecoverableDebounceTask?.cancel()
        historicalRecoverableDebounceTask = nil
        historySearchDebounceTask?.cancel()
        historySearchDebounceTask = nil
        knowledgeIndexGeneration &+= 1
        knowledgeIndexSessionId = nil
        knowledgeRebuildTask?.cancel()
        knowledgeRebuildTask = nil
        await knowledgeIndex.clear()
        knowledgeIndexedChunkCount = 0
        knowledgeIndexedFileCount = 0
        stopAudioPlaybackAndClearManifestCache()
        await stopMicrophoneTest()
        await stopReplaySimulationInternal(showToastMessage: false)
        cancelInFlightSessionTasks()
        activeScreenCaptureGeneration &+= 1
        activeScreenCaptureTask?.cancel()
        activeScreenCaptureTask = nil
        isCapturingScreenContext = false
        clearNotchTacticalTicker()
        resetIncomingQuestionDetectorState()
        highlightClearTask?.cancel()
        highlightClearTask = nil
        await sidebarEngine.stop()
        if isSessionActive {
            pendingStopAfterTransition = false
            recordingState = .stopping
            await stopSessionInternal(triggerRetentionScan: false, triggerAutoPolishFlush: false)
        } else {
            await audioPipeline.stop()
            await stopTingwuStreaming(drainTimeoutSeconds: 3.0)
        }
        if let queue = transcriptionQueue {
            await queue.stop()
        }
        try? await store.flushAllPendingTranscriptMarkdown()
        if let server = mcpServer {
            await server.stop()
            mcpServer = nil
            mcpServerRunning = false
        }
        if let bridge = bridgeServer {
            await bridge.stop()
            bridgeServer = nil
            bridgeServerRunning = false
            bridgeStatus = .disconnected
        }
        await stopSecondScreenServerForSessionBoundary()
    }


    // MARK: - Derived Properties

    var effectiveCalendarService: any CalendarPrefillProviding {
        CompositeCalendarPrefillService(
            source: config.calendarPrefillSource,
            appleProvider: calendarService,
            externalCommand: config.externalCalendarCommand
        )
    }

    public var activeUpcomingCalendarMeeting: UpcomingCalendarMeeting? {
        guard let meeting = upcomingCalendarMeeting, meeting.endDate > Date() else {
            return nil
        }
        return meeting
    }

    public var elapsedSeconds: TimeInterval {
        get { clockState.elapsedSeconds }
        set { clockState.elapsedSeconds = newValue }
    }

    public var formattedElapsedTime: String {
        clockState.formattedElapsedTime
    }

    public var isRecording: Bool {
        recordingState == .recording
    }

    public var isPaused: Bool {
        recordingState == .paused
    }

    public var isTransitioningSession: Bool {
        switch recordingState {
        case .starting, .pausing, .switching, .stopping:
            return true
        case .idle, .recording, .paused:
            return false
        }
    }

    public var isSessionActive: Bool {
        recordingState != .idle
    }

    public var shouldShowActiveNotchEars: Bool {
        isRecording
            || isPaused
            || recordingState == .starting
            || recordingState == .pausing
            || recordingState == .switching
            || isReplaySimulating
            || unreadCautionCardsCount > 0
            || showBookmarkBar
            || notchTacticalTickerText != nil
            || pendingIncomingQuestion != nil
    }

    public var matchedSlashRecipes: [TacticalRecipe] {
        let trimmed = tacticalInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return [] }
        guard !trimmed.contains(where: \.isWhitespace) else { return [] }
        let recipes = config.allTacticalRecipes
        if trimmed == "/" {
            return recipes
        }
        let queryWithSlash = trimmed.lowercased()
        let queryWithoutSlash = String(trimmed.dropFirst()).lowercased()
        return recipes.filter { recipe in
            let cmd = TacticalRecipe.normalizeSlashCommand(recipe.slashCommand).lowercased()
            let cmdBody = cmd.hasPrefix("/") ? String(cmd.dropFirst()) : cmd
            let titleLower = recipe.title.lowercased()
            return cmd.hasPrefix(queryWithSlash)
                || cmdBody.hasPrefix(queryWithoutSlash)
                || titleLower.hasPrefix(queryWithoutSlash)
        }
    }

    private func notifyCollapsedNotchStateIfNeeded() {
        guard !isExpanded else { return }
        onLayoutStateChanged?()
    }

    public var workbenchSessionMode: WorkbenchSessionMode {
        if isSessionActive || isReplaySimulating {
            return .live
        }
        if currentSession != nil {
            return .archivedHistory
        }
        return .newDraft
    }

    public var filteredRecentSessions: [SessionMetadata] {
        let query = historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return recentSessions }
        return recentSessions.filter { session in
            session.title.localizedCaseInsensitiveContains(query)
                || session.scenario.displayName.localizedCaseInsensitiveContains(query)
        }
    }

    public var activeRecordingMode: RecordingMode {
        if isSessionActive {
            return currentSession?.audioMode ?? config.recordingMode
        }
        if workbenchSessionMode == .newDraft {
            return draftRecordingMode
        }
        return currentSession?.audioMode ?? config.recordingMode
    }

    public var effectiveDraftASRStreamingBackend: RealtimeASRBackendKind {
        draftASRStreamingBackend ?? config.asrStreamingBackend
    }

    public var effectiveASRStreamingBackend: RealtimeASRBackendKind {
        activeSessionASRStreamingBackend ?? effectiveDraftASRStreamingBackend
    }

    public var activeScenario: ScenarioProfile {
        currentSession?.scenario ?? draftScenario
    }

    public var isEchoGuardEffective: Bool {
        EchoGuard.shouldApplyEchoSuppression(mode: config.echoGuardMode, route: activeOutputRoute)
    }

    public var hasActiveAlert: Bool {
        silenceNudgeActive || warningBanner != nil || recoverableChunksCount > 0
    }

    public var isAnyAIEngineReady: Bool {
        isSidebarChannelAvailable || activeLocalCLIBackend != nil
    }

    public var pendingReadinessItems: [ReadinessCheckItem] {
        var items: [ReadinessCheckItem] = []

        // 1. Microphone permission / virtual microphone (always checked, even when aiEgressDisabled)
        if !isMicrophoneReady {
            if micAuthorizationStatus == .notDetermined {
                items.append(ReadinessCheckItem(
                    id: "mic_permission",
                    title: "麦克风未授权",
                    detail: "录制本机人声需要授予麦克风访问权限",
                    targetTab: .audioAndASR,
                    actionLabel: "请求授权",
                    actionKind: .requestMicrophonePermission
                ))
            } else {
                items.append(ReadinessCheckItem(
                    id: "mic_permission",
                    title: "麦克风权限被拒",
                    detail: "请在系统「隐私与安全性 → 麦克风」中勾选 Meeting Copilot",
                    targetTab: .audioAndASR,
                    actionLabel: "打开隐私设置",
                    actionKind: .openMicrophonePrivacySettings
                ))
            }
        } else if isActiveMicrophoneLikelyVirtualOrRemote {
            items.append(ReadinessCheckItem(
                id: "mic_virtual",
                title: "当前为虚拟/iPhone 麦克风",
                detail: "“\(activeMicrophoneDisplayName)”可能导致无声或回声，建议切换为本机物理麦",
                targetTab: .audioAndASR,
                actionLabel: "切换麦克风",
                actionKind: .openSettingsTab(.audioAndASR)
            ))
        }

        // 2. System audio / ScreenCapture permission (always checked for dual-track recording)
        if activeRecordingMode == .dual && !settingsDraft.isScreenCaptureAuthorized {
            items.append(ReadinessCheckItem(
                id: "screen_capture",
                title: "缺少系统录屏与音频权限",
                detail: "双轨录制（捕获远端参会人声音）需开启系统「录屏与系统录音」权限",
                targetTab: .audioAndASR,
                actionLabel: "打开录屏权限",
                actionKind: .openScreenCapturePrivacySettings
            ))
        }

        // 3. Realtime ASR engine (skipped when aiEgressDisabled)
        if !aiEgressDisabled && !isRealtimeASRConfigured {
            switch effectiveASRStreamingBackend {
            case .tingwuQianwen:
                let canProbeDirectly = (openCLIBinaryPath != nil) || bridgeStatus.isConnected
                let detail: String
                if qianwenHealthCheckPassed == false {
                    detail = "千问连接实测未通过，请确认已在浏览器登录千问后重测，或切换鉴权方式"
                } else if bridgeStatus.isConnected && !bridgeStatus.isQianwenRecordLoggedIn {
                    detail = "Chrome 伴侣插件已连接但未检测到千问登录态，请在浏览器登录 www.qianwen.com 后测试"
                } else if config.tingwuTicketSource == .opencli {
                    detail = "未检测到本机 opencli，请先安装 opencli 或切换为伴侣插件 / asr-hub"
                } else if config.tingwuTicketSource == .companionExtension {
                    detail = "当前限定仅 Chrome 伴侣插件，请先在「AI 引擎与卡片」配对插件并登录千问"
                } else {
                    detail = "Chrome 伴侣插件未连接且未检测到本机 opencli，请配对插件或安装 opencli"
                }
                items.append(ReadinessCheckItem(
                    id: "realtime_asr",
                    title: "实时转写未就绪（\(realtimeASRReadinessLabel)）",
                    detail: detail,
                    targetTab: .audioAndASR,
                    actionLabel: canProbeDirectly ? "测试千问连接" : "配置转写",
                    actionKind: canProbeDirectly ? .testQianwenConnection : .openSettingsTab(.audioAndASR)
                ))
            case .tingwuOpenAPI:
                items.append(ReadinessCheckItem(
                    id: "realtime_asr",
                    title: "听悟 OpenAPI 未配置",
                    detail: "尚未填写官方通义听悟实时转写 Join URL",
                    targetTab: .audioAndASR,
                    actionLabel: "去配置",
                    actionKind: .openSettingsTab(.audioAndASR)
                ))
            case .asrHub:
                items.append(ReadinessCheckItem(
                    id: "realtime_asr",
                    title: "asr-hub 地址未配置",
                    detail: "请填写自控 asr-hub 服务地址以启用实时转写",
                    targetTab: .audioAndASR,
                    actionLabel: "去配置",
                    actionKind: .openSettingsTab(.audioAndASR)
                ))
            }
        }

        // 4. AI Advisor engine (skipped when aiEgressDisabled)
        if !aiEgressDisabled && !isAnyAIEngineReady {
            items.append(ReadinessCheckItem(
                id: "ai_engine",
                title: "AI 参谋引擎未配置",
                detail: "配置轻量 API、本机 CLI（Codex / Claude / Gemini / agy）或配对 Chrome 插件以启用实时卡片与问答",
                targetTab: .aiSidebar,
                actionLabel: "去配置 AI",
                actionKind: .openSettingsTab(.aiSidebar)
            ))
        }

        // 5. Global hotkey conflicts
        if !failedHotKeys.isEmpty {
            items.append(ReadinessCheckItem(
                id: "hotkey_conflict",
                title: "全局热键存在冲突",
                detail: "以下快捷键被其他应用占用：\(failedHotKeys.joined(separator: "、"))",
                targetTab: .storageAndPrivacy,
                actionLabel: "查看冲突",
                actionKind: .openSettingsTab(.storageAndPrivacy)
            ))
        }

        return items
    }

    public func performReadinessAction(
        _ item: ReadinessCheckItem,
        openSettings: @escaping () -> Void
    ) {
        switch item.actionKind {
        case .requestMicrophonePermission:
            Task { await requestMicrophonePermissionDirectly() }
        case .openMicrophonePrivacySettings:
            openMicrophonePrivacySystemSettings()
        case .openScreenCapturePrivacySettings:
            openScreenRecordingPrivacySystemSettings()
        case .testQianwenConnection:
            Task { await testQianwenConnection() }
        case .enableSlowLaneLocalCLI:
            switchSlowLaneToLocalCLI()
        case .openSettingsTab(let tab):
            selectedSettingsTab = tab
            openSettings()
        }
    }

    public func switchSlowLaneToLocalCLI() {
        config.slowLaneChannel = .localCLI
        settingsDraft.syncLiveConfigField(\.slowLaneChannel, newValue: .localCLI, forceUpdateDraft: true)
        rebuildLocalCLIBackend()
        if isSidebarChannelAvailable {
            replayMissingAINotice = nil
        }
        let snapshot = config
        Task {
            try? await store.saveConfig(snapshot)
            await syncSidebarEngineState()
        }
        showToast("已将慢通道切换为本地 CLI", severity: .success)
    }

    public var shouldShowReadinessGuide: Bool {
        !readinessBannerDismissed && !pendingReadinessItems.isEmpty
    }

    public func dismissReadinessGuide() {
        readinessBannerDismissed = true
    }

    // MARK: - HUD Layout, Sidebar Controls & Micro-Bookmarks

    public func toggleExpanded() {
        if isExpanded && !isWindowPinnedOnTop && isStandardWindowHidden {
            isStandardWindowHidden = false
            clearNotchTacticalTicker()
            if unreadCautionCardsCount > 0 {
                unreadCautionCardsCount = 0
            }
            onLayoutStateChanged?()
            return
        }
        if isExpanded {
            collapseToPill()
        } else {
            isExpanded = true
            isStandardWindowHidden = false
            clearNotchTacticalTicker()
            if unreadCautionCardsCount > 0 {
                unreadCautionCardsCount = 0
            }
            onLayoutStateChanged?()
        }
    }

    public func collapseToPill() {
        guard isExpanded || isMaximized || isStandardWindowHidden else { return }
        disableClickThroughMode()
        isExpanded = false
        isMaximized = false
        isStandardWindowHidden = false
        showBookmarkBar = false
        showContextFilesPopover = false
        showBoundDirsPopover = false
        showSecondScreenPopover = false
        showAdvisorControlPopover = false
        showSpeakerRenamePopover = false
        renameSpeakerAnchorSegmentId = nil
        renameSpeakerAnchorChipId = nil
        renameSpeakerRawLabel = ""
        renameSpeakerScope = .allMatchingRawSpeaker
        onLayoutStateChanged?()
    }

    public var isEffectivelyPinnedOnTop: Bool {
        !isExpanded || (isWindowPinnedOnTop && !isMaximized)
    }

    public var isHiddenFromScreenSharing: Bool {
        config.hideFromScreenSharing
    }

    public func toggleHideFromScreenSharing() {
        setHideFromScreenSharing(!config.hideFromScreenSharing)
    }

    public func setHideFromScreenSharing(_ enabled: Bool) {
        guard config.hideFromScreenSharing != enabled else { return }
        config.hideFromScreenSharing = enabled
        settingsDraft.syncLiveConfigField(\.hideFromScreenSharing, newValue: enabled, forceUpdateDraft: true)
        onSharingTypeChanged?(enabled)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.hideFromScreenSharing = enabled }
            } catch {
                self.showToast("保存屏幕共享隐身设置失败：\(error.localizedDescription)", severity: .error)
            }
        }
        showToast(
            enabled ? "已开启屏幕共享隐身" : "已关闭屏幕共享隐身",
            severity: enabled ? .success : .info
        )
    }

    public func previewWorkbenchOpacity(_ opacity: Double) {
        let clamped = AppConfig.clampWorkbenchOpacity(opacity)
        opacitySaveTask?.cancel()
        opacitySaveTask = nil
        workbenchOpacity = clamped
        onOpacityChanged?(clamped)
    }

    public func restoreCommittedWorkbenchOpacity() {
        let committed = AppConfig.clampWorkbenchOpacity(config.workbenchOpacity)
        opacitySaveTask?.cancel()
        opacitySaveTask = nil
        workbenchOpacity = committed
        onOpacityChanged?(committed)
    }

    public func flushPendingWorkbenchOpacitySave() async {
        guard let pending = opacitySaveTask else { return }
        pending.cancel()
        opacitySaveTask = nil
        let committed = AppConfig.clampWorkbenchOpacity(config.workbenchOpacity)
        do {
            _ = try await store.updateConfig { $0.workbenchOpacity = committed }
        } catch {
            showToast("保存窗口不透明度失败：\(error.localizedDescription)", severity: .error)
        }
    }

    public func setWorkbenchOpacity(_ value: Double) {
        let clamped = AppConfig.clampWorkbenchOpacity(value)
        let changed = abs(workbenchOpacity - clamped) > 0.0001 || abs(config.workbenchOpacity - clamped) > 0.0001
        workbenchOpacity = clamped
        config.workbenchOpacity = clamped
        settingsDraft.syncLiveConfigField(\.workbenchOpacity, newValue: clamped, forceUpdateDraft: true)
        onOpacityChanged?(clamped)
        guard changed else { return }
        opacitySaveTask?.cancel()
        opacitySaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.workbenchOpacity = clamped }
            } catch {
                self.showToast("保存窗口不透明度失败：\(error.localizedDescription)", severity: .error)
            }
            self.opacitySaveTask = nil
        }
    }

    public func toggleClickThroughMode() {
        if isClickThroughMode {
            disableClickThroughMode()
            showToast("已退出鼠标穿透提词模式", severity: .info)
            return
        }
        guard isExpanded && isWindowPinnedOnTop && !isMaximized else {
            isClickThroughMode = false
            onClickThroughChanged?(false)
            showToast("鼠标穿透提词仅在置顶浮窗工作台可用", severity: .warning)
            return
        }
        isClickThroughMode = true
        showBookmarkBar = false
        showContextFilesPopover = false
        showBoundDirsPopover = false
        showSecondScreenPopover = false
        showAdvisorControlPopover = false
        showSpeakerRenamePopover = false
        renameSpeakerAnchorSegmentId = nil
        renameSpeakerAnchorChipId = nil
        renameSpeakerRawLabel = ""
        renameSpeakerScope = .allMatchingRawSpeaker
        onClickThroughChanged?(true)
        let exitKeyHint = hotKeyDisplayHint(for: HotKeyManager.Action.toggleClickThrough.rawValue)
        let exitInstruction = exitKeyHint.isEmpty ? "从菜单栏图标退出" : "按 \(exitKeyHint) 或点击菜单栏图标退出"
        showToast("已开启鼠标穿透提词模式（\(exitInstruction)）", severity: .success)
    }

    public func disableClickThroughMode() {
        guard isClickThroughMode else { return }
        isClickThroughMode = false
        onClickThroughChanged?(false)
    }

    public func toggleWindowPinnedOnTop() {
        if !isExpanded {
            isExpanded = true
            isMaximized = false
            isStandardWindowHidden = false
            isWindowPinnedOnTop.toggle()
            clearNotchTacticalTicker()
            if unreadCautionCardsCount > 0 {
                unreadCautionCardsCount = 0
            }
        } else {
            isMaximized = false
            isStandardWindowHidden = false
            isWindowPinnedOnTop.toggle()
        }
        if !isWindowPinnedOnTop {
            disableClickThroughMode()
        }
        let pinned = isWindowPinnedOnTop
        config.workbenchAlwaysOnTop = pinned
        settingsDraft.syncLiveConfigField(\.workbenchAlwaysOnTop, newValue: pinned, forceUpdateDraft: true)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.workbenchAlwaysOnTop = pinned }
            } catch {
                self.showToast("保存窗口置顶偏好失败：\(error.localizedDescription)", severity: .error)
            }
        }
        onLayoutStateChanged?()
        showToast(
            isWindowPinnedOnTop
                ? "已切换为置顶浮窗模式（刘海胶囊 + 始终浮于最前）"
                : "已切换为普通窗口模式（带原生红黄绿最小化/最大化栏，支持 ⌘Tab）",
            severity: .info
        )
    }

    public func setWorkbenchAlwaysOnTop(_ pinned: Bool) {
        guard config.workbenchAlwaysOnTop != pinned || isWindowPinnedOnTop != pinned else { return }
        isWindowPinnedOnTop = pinned
        if !pinned {
            disableClickThroughMode()
        } else {
            isStandardWindowHidden = false
        }
        config.workbenchAlwaysOnTop = pinned
        settingsDraft.syncLiveConfigField(\.workbenchAlwaysOnTop, newValue: pinned, forceUpdateDraft: true)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.workbenchAlwaysOnTop = pinned }
            } catch {
                self.showToast("保存窗口置顶偏好失败：\(error.localizedDescription)", severity: .error)
            }
        }
        onLayoutStateChanged?()
        showToast(
            pinned
                ? "已切换为置顶浮窗模式（刘海胶囊 + 始终浮于最前）"
                : "已切换为普通窗口模式（带原生红黄绿最小化/最大化栏，支持 ⌘Tab）",
            severity: .info
        )
    }

    public func toggleStealthNotchWhenIdle() {
        setStealthNotchWhenIdle(!config.stealthNotchWhenIdle)
    }

    public func setStealthNotchWhenIdle(_ enabled: Bool) {
        guard config.stealthNotchWhenIdle != enabled else { return }
        config.stealthNotchWhenIdle = enabled
        settingsDraft.syncLiveConfigField(\.stealthNotchWhenIdle, newValue: enabled, forceUpdateDraft: true)
        onLayoutStateChanged?()
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.stealthNotchWhenIdle = enabled }
            } catch {
                self.showToast("保存刘海隐匿设置失败：\(error.localizedDescription)", severity: .error)
            }
        }
        let toggleHint = hotKeyDisplayHint(for: HotKeyManager.Action.toggleHUD.rawValue)
        let expandTip = toggleHint.isEmpty ? "点刘海展开" : "点刘海或 \(toggleHint) 展开"
        showToast(
            enabled
                ? "已开启待命完全隐匿刘海（\(expandTip)）"
                : "已恢复待命刘海状态微耳",
            severity: .info
        )
    }

    public func toggleMaximized() {
        if !isWindowPinnedOnTop {
            disableClickThroughMode()
            // Standard macOS Window Mode: delegate ⌘⇧F to native NSWindow zoom / exit fullscreen.
            let wasCollapsedOrHidden = !isExpanded || isStandardWindowHidden
            isExpanded = true
            isMaximized = false
            isStandardWindowHidden = false
            clearNotchTacticalTicker()
            if unreadCautionCardsCount > 0 {
                unreadCautionCardsCount = 0
            }
            if wasCollapsedOrHidden {
                onLayoutStateChanged?()
            }
            onToggleStandardWindowZoom?()
            return
        }
        isStandardWindowHidden = false
        if !isExpanded {
            isExpanded = true
            isMaximized = true
            clearNotchTacticalTicker()
            if unreadCautionCardsCount > 0 {
                unreadCautionCardsCount = 0
            }
        } else {
            isMaximized.toggle()
        }
        if isMaximized {
            disableClickThroughMode()
        }
        onLayoutStateChanged?()
    }

    /// Expands (if collapsed), exits maximized mode (if floating maximized), and snaps the
    /// active Workbench / Floating HUD to top-center of the current display.
    public func centerWorkbenchAtTop(resetSize: Bool = false) {
        let needsPresentationChange = !isExpanded
            || (isWindowPinnedOnTop && isMaximized)
            || (!isWindowPinnedOnTop && isStandardWindowHidden)

        if !isExpanded {
            isExpanded = true
            clearNotchTacticalTicker()
            if unreadCautionCardsCount > 0 {
                unreadCautionCardsCount = 0
            }
        }
        if isWindowPinnedOnTop && isMaximized {
            isMaximized = false
        }
        isStandardWindowHidden = false

        if needsPresentationChange {
            onLayoutStateChanged?()
            DispatchQueue.main.async { [weak self] in
                self?.onCenterWorkbenchAtTop?(resetSize)
            }
        } else {
            onCenterWorkbenchAtTop?(resetSize)
        }
        showToast(resetSize ? "已重置默认尺寸并顶部居中" : "已将工作台顶部居中", severity: .info)
    }

    public func toggleRightSidebarVisible() {
        setSidebarVisibleByDefault(!isRightSidebarVisible)
    }

    public func setSidebarVisibleByDefault(_ visible: Bool) {
        guard config.sidebarVisibleByDefault != visible || isRightSidebarVisible != visible else { return }
        isRightSidebarVisible = visible
        config.sidebarVisibleByDefault = visible
        settingsDraft.syncLiveConfigField(\.sidebarVisibleByDefault, newValue: visible, forceUpdateDraft: true)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.updateConfig { $0.sidebarVisibleByDefault = visible }
            } catch {
                self.showToast("保存侧边栏显示偏好失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    func buildCurrentLoadedSession() -> LoadedSession? {
        guard let meta = currentSession else { return nil }
        let dir = store.baseDirectory
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(meta.sessionId, isDirectory: true)
        return LoadedSession(
            metadata: meta,
            segments: segments,
            bookmarks: bookmarks,
            directoryURL: dir
        )
    }

    func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    public static func inferToastSeverity(for message: String) -> ToastSeverity {
        let errorKeywords = ["失败", "拦截", "拒绝", "错误", "无法", "无效", "中断", "异常", "未找到"]
        if errorKeywords.contains(where: { message.contains($0) }) || message.hasPrefix("❌") {
            return .error
        }
        let warningKeywords = ["请先", "未授予", "冲突", "注意：", "不能为空", "重复", "未配置", "不能", "暂不可用", "没有", "暂无", "仅在", "已在", "正在进行中", "进行中，请稍候"]
        if warningKeywords.contains(where: { message.contains($0) }) || message.hasPrefix("⚠️") {
            return .warning
        }
        let successKeywords = ["已保存", "已导出", "已完成", "完成：", "已创建", "已复制", "已开启", "已切换", "已更新", "已绑定", "已挂载", "已重命名", "已恢复", "已归档", "已云归档", "已清理", "已打微书签", "已钉为", "已暂存", "开始录制", "✅"]
        if successKeywords.contains(where: { message.contains($0) }) {
            return .success
        }
        return .info
    }

    public func showToast(
        _ message: String,
        severity: ToastSeverity? = nil,
        durationSeconds: TimeInterval = 3.0
    ) {
        let resolvedSeverity = severity ?? Self.inferToastSeverity(for: message)
        toastSeverity = resolvedSeverity
        toastMessage = message
        toastDismissTask?.cancel()
        let sleepNanoseconds = UInt64(max(0.5, durationSeconds) * 1_000_000_000)
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: sleepNanoseconds)
            guard !Task.isCancelled else { return }
            if self.toastMessage == message {
                self.toastMessage = nil
            }
        }

        if !isExpanded {
            if let onCollapsedToast {
                onCollapsedToast(message, resolvedSeverity)
            } else {
                let prefix: String
                switch resolvedSeverity {
                case .error: prefix = "❌ "
                case .warning: prefix = "⚠️ "
                case .success, .info: prefix = ""
                }
                let tickerText: String
                if !prefix.isEmpty && !message.hasPrefix("⚠️") && !message.hasPrefix("❌") && !message.hasPrefix("🔴") {
                    tickerText = prefix + message
                } else {
                    tickerText = message
                }
                flashNotchTacticalTicker(tickerText)
            }
        }
    }

}
