import AppKit
import Foundation
import UniformTypeIdentifiers
import MeetingCopilotCore

extension MeetingCoordinator {
    // MARK: - In-App Accelerated Live UI Replay Simulation (v1.4.1)

    private struct ReplaySegmentStep: Sendable {
        let sequence: Int
        let speaker: SpeakerTrack
        let speakerLabel: String?
        let startOffsetSec: Double
        let endOffsetSec: Double
        let text: String
    }

    private struct ReplayScheduledCard: Sendable {
        let triggerOffsetSec: Double
        let card: InsightCard
    }

    public func setReplaySpeed(_ speed: Double) {
        replaySpeed = min(32.0, max(1.0, speed))
    }

    public func toggleReplayPaused() {
        guard isReplaySimulating else { return }
        isReplayPaused.toggle()
        Task { await syncSidebarEngineState() }
        showToast(isReplayPaused ? "演练回放已暂停" : "演练回放已继续（\(Int(replaySpeed))x）")
    }

    public func stopReplaySimulation() async {
        await stopReplaySimulationInternal(showToastMessage: true)
    }

    func stopReplaySimulationInternal(showToastMessage: Bool) async {
        replayGeneration &+= 1
        replayTask?.cancel()
        replayTask = nil
        let wasSimulating = isReplaySimulating
        let wasUsingSidebar = isReplayUsingLiveSidebar
        if wasSimulating {
            await stopSecondScreenServerForSessionBoundary()
        }
        isReplaySimulating = false
        isReplayPaused = false
        isReplayUsingLiveSidebar = false
        replayProgressText = ""
        liveDraftCaptions = [:]
        meLevel = 0
        remoteLevel = 0
        resetIncomingQuestionDetectorState()
        clearNotchTacticalTicker()

        if wasUsingSidebar {
            await sidebarEngine.stop()
        }

        if wasSimulating {
            if let sessionId = currentSession?.sessionId,
               let ended = try? await store.endSession(sessionId: sessionId),
               currentSession?.sessionId == sessionId {
                currentSession = ended
            }
            await refreshSessionHistory()
            if showToastMessage {
                showToast("演练回放已停止")
            }
        }
    }

    public func startQuickSampleReplay() async {
        guard !isSessionActive else {
            showToast("请先停止当前录制，再启动演练回放")
            return
        }
        await stopMicrophoneTest()
        if isReplaySimulating {
            await stopReplaySimulationInternal(showToastMessage: false)
        }
        guard !isSessionActive else {
            showToast("请先停止当前录制，再启动演练回放")
            return
        }
        replayMissingAINotice = nil

        let chapters: [MeetingChapter] = [
            MeetingChapter(
                id: "sample_ch_1",
                startMs: 0,
                endMs: 120_000,
                headline: "分层令牌桶限流与突发流量整形",
                summary: "在 API 网关层统一采用本地令牌桶 + Redis 滑动窗口配额，并以签名租户上下文透传消除跨服务限流口径不一致。"
            ),
            MeetingChapter(
                id: "sample_ch_2",
                startMs: 120_000,
                endMs: 240_000,
                headline: "全链路压测隔离与降级熔断边界",
                summary: "评估线上全链路压测流量污染主库与消息队列的风险，收敛降级白名单与重试风暴的熔断边界。"
            ),
            MeetingChapter(
                id: "sample_ch_3",
                startMs: 240_000,
                endMs: 360_000,
                headline: "多活缓存一致性与热键击穿治理",
                summary: "评审双机房 Redis 集群缓存失效广播方案，防范热点 Key 过期雪崩、大 Key 扇出查询与跨租户缓存键冲突。"
            )
        ]

        let steps: [ReplaySegmentStep] = [
            ReplaySegmentStep(
                sequence: 1,
                speaker: .me,
                speakerLabel: "发言人1",
                startOffsetSec: 0,
                endOffsetSec: 24,
                text: "今天主要评审网关限流改造和多活缓存架构方案。先对齐第一块，目前大促峰值期间不同业务线的限流阈值口径不统一，边缘网关和核心服务经常互相打满连接池。"
            ),
            ReplaySegmentStep(
                sequence: 2,
                speaker: .remote,
                speakerLabel: "发言人2",
                startOffsetSec: 26,
                endOffsetSec: 52,
                text: "对，之前各服务各自维护本地计数器，缺乏全局配额视角。我们这次打算在网关层引入分层令牌桶，本地内存放行常规突发流量，再通过 Redis 滑动窗口做全局配额兜底。"
            ),
            ReplaySegmentStep(
                sequence: 3,
                speaker: .remote,
                speakerLabel: "发言人3",
                startOffsetSec: 55,
                endOffsetSec: 82,
                text: "这里要注意租户和调用方标识的透传，现在下游服务只信任客户端传来的普通 Header，缺少防篡改校验。建议在网关入口统一注入带签名的配额上下文令牌，随 gRPC Metadata 全链路透传。"
            ),
            ReplaySegmentStep(
                sequence: 4,
                speaker: .me,
                speakerLabel: "发言人1",
                startOffsetSec: 85,
                endOffsetSec: 114,
                text: "签名配额令牌随 Metadata 透传不错，还可以结合下游服务的自适应限流，在队列排队延迟超过 P99 阈值时提前拒绝低优先级请求，不用等线程池打满才触发雪崩。"
            ),
            ReplaySegmentStep(
                sequence: 5,
                speaker: .remote,
                speakerLabel: "发言人2",
                startOffsetSec: 120,
                endOffsetSec: 148,
                text: "接下来看第二块，上线前测试希望直接在生产集群跑一遍全链路压测，把网关转发、缓存写入和异步消息消费都真实走一遍，压测结束后再用定时任务把测试数据批量删掉。"
            ),
            ReplaySegmentStep(
                sequence: 6,
                speaker: .remote,
                speakerLabel: "发言人3",
                startOffsetSec: 150,
                endOffsetSec: 178,
                text: "等一下，如果压测流量直接写进生产主库和正式 Kafka Topic，即使事后清理，实时监控指标、下游消费侧状态机和冷备归档也已经被污染了，压测染色和影子表隔离怎么保证？"
            ),
            ReplaySegmentStep(
                sequence: 7,
                speaker: .me,
                speakerLabel: "发言人1",
                startOffsetSec: 182,
                endOffsetSec: 210,
                text: "这个确实是硬阻断，先记下来必须走影子隔离。再看降级开关，目前网关对下游超时默认开启了三次自动重试，而且没有做指数退避和抖动，研发建议先全局放开熔断阈值兼容旧客户端。"
            ),
            ReplaySegmentStep(
                sequence: 8,
                speaker: .remote,
                speakerLabel: "发言人2",
                startOffsetSec: 212,
                endOffsetSec: 238,
                text: "如果全局放宽熔断阈值又保留无抖动重试，一旦下游某个分区抖动，网关侧的三倍重试放大就会在几秒内演变成重试风暴，把健康节点也一起拖垮。"
            ),
            ReplaySegmentStep(
                sequence: 9,
                speaker: .remote,
                speakerLabel: "发言人3",
                startOffsetSec: 244,
                endOffsetSec: 272,
                text: "第三块是多活缓存评审。目前两地双活机房各部署一套 Redis 集群，写主库后异步发失效广播；但网络跨机房抖动时，从机房可能读到几十秒前的旧缓存，而且热点 Key 过期瞬间容易击穿回源。"
            ),
            ReplaySegmentStep(
                sequence: 10,
                speaker: .me,
                speakerLabel: "发言人1",
                startOffsetSec: 275,
                endOffsetSec: 302,
                text: "另外发现一个隐蔽问题，聚合接口里有一个批量查询逻辑，拿到单个大租户 ID 后会一次性 MGET 上千个关联子 Key，大包回传不仅阻塞单线程事件循环，还会拖高同分片所有请求的尾延迟。"
            ),
            ReplaySegmentStep(
                sequence: 11,
                speaker: .remote,
                speakerLabel: "发言人2",
                startOffsetSec: 305,
                endOffsetSec: 330,
                text: "更关键的是，目前有几类公共配置的缓存 Key 只拼了业务路径没带租户命名空间和版本号前缀，多活灰度切流时一旦配置格式变更，不仅反序列化报错，还可能出现跨租户脏读。"
            ),
            ReplaySegmentStep(
                sequence: 12,
                speaker: .remote,
                speakerLabel: "发言人3",
                startOffsetSec: 332,
                endOffsetSec: 356,
                text: "总结一下今天的阻塞项：线上压测必须强制走流量染色与影子库隔离、重试需加 SingleFlight 合并与带抖动退避且禁止全局关闭熔断、多活缓存补齐命名空间隔离与分页分批查询，会后各自出落地方案。"
            )
        ]

        let scheduledCards: [ReplayScheduledCard] = [
            ReplayScheduledCard(
                triggerOffsetSec: 52,
                card: InsightCard(
                    kind: .concept,
                    title: "分层令牌桶限流",
                    body: "结合本地内存令牌桶吸收短时突发流量，并以 Redis 滑动窗口执行跨节点全局配额控制，在低延迟与精确流控之间取得平衡，避免单机计数器口径漂移。",
                    term: "分层令牌桶",
                    anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 2, startOffsetSec: 26),
                    source: "replay-sample"
                )
            ),
            ReplayScheduledCard(
                triggerOffsetSec: 114,
                card: InsightCard(
                    kind: .extension,
                    title: "签名配额上下文与自适应限流",
                    body: "在网关入口签发带租户与优先级信息的短生命周期令牌并随 gRPC Metadata 透传，配合下游基于 P99 排队延迟的自适应过载保护，可在线程池打满前优雅丢弃低优先级流量。",
                    term: "自适应限流",
                    anchor: InsightCard.Anchor(sequenceStart: 3, sequenceEnd: 4, startOffsetSec: 85),
                    source: "replay-sample"
                )
            ),
            ReplayScheduledCard(
                triggerOffsetSec: 178,
                card: InsightCard(
                    kind: .caution,
                    title: "生产压测未走影子隔离的数据污染风险",
                    body: "压测请求直接写入生产主库与正式 Kafka Topic 后，事后清理无法撤销已触发的下游状态机变更与实时指标污染。必须强制基于全链路染色标识路由至影子库表与隔离 Topic，并在生产出口硬拦截。",
                    anchor: InsightCard.Anchor(sequenceStart: 5, sequenceEnd: 6, startOffsetSec: 120),
                    source: "replay-sample",
                    priority: .p0
                )
            ),
            ReplayScheduledCard(
                triggerOffsetSec: 330,
                card: InsightCard(
                    kind: .caution,
                    title: "多活缓存热键扇出与命名空间冲突",
                    body: "单次 MGET 上千个子 Key 易阻塞 Redis 单线程事件循环拉高尾延迟，且公共缓存 Key 缺失租户命名空间与版本号前缀会在灰度切流时引发跨租户脏读。建议拆分分页查询、引入 SingleFlight 防击穿并强制键前缀隔离。",
                    anchor: InsightCard.Anchor(sequenceStart: 9, sequenceEnd: 11, startOffsetSec: 275),
                    source: "replay-sample",
                    priority: .p1
                )
            )
        ]

        await runReplaySimulation(
            title: "[演练] 网关限流与多活缓存架构评审",
            scenario: .techReview,
            steps: steps,
            chapters: chapters,
            scheduledCards: scheduledCards,
            useLiveSidebarEngine: false,
            clearForIsolatedReplay: true,
            startNotice: "已启动快速演练（\(Int(replaySpeed))x），可收起至 Pill 体验 💡 提醒",
            completionToast: "演练回放完成，可体验点击卡片回跳、划句问 AI、导出或删除"
        )
    }

    public func startReplayFromJSONFilePicker() async {
        guard !isSessionActive else {
            showToast("请先停止当前录制，再导入演练文件")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "选择千问/听悟 audio_get.json 进行倍速演练"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }

        guard !isSessionActive else {
            showToast("请先停止当前录制，再导入演练文件")
            return
        }

        let parsed: (paragraphs: [QianwenOfflineParagraph], chapters: [MeetingChapter])
        do {
            let data = try Data(contentsOf: fileURL)
            parsed = try QianwenOfflineParser.parseAudioGet(data: data)
        } catch {
            showToast("解析 audio_get.json 失败：\(error.localizedDescription)")
            return
        }

        guard !parsed.paragraphs.isEmpty else {
            showToast("未在该 JSON 中解析到有效转写段落")
            return
        }

        await stopMicrophoneTest()
        if isReplaySimulating {
            await stopReplaySimulationInternal(showToastMessage: false)
        }
        guard !isSessionActive else {
            showToast("请先停止当前录制，再导入演练文件")
            return
        }

        let totalCount = parsed.paragraphs.count
        let maxSegments = 120
        let clippedParagraphs = totalCount > maxSegments
            ? Array(parsed.paragraphs.prefix(maxSegments))
            : parsed.paragraphs

        let steps: [ReplaySegmentStep] = clippedParagraphs.enumerated().map { idx, p in
            let seq = p.originalSequence ?? (idx + 1)
            let label = TranscriptSegment.formatTingwuSpeakerLabel(
                rawSpeakerId: p.speakerId,
                track: .me,
                recordingMode: .micOnly
            )
            let startSec = Double(p.startMs) / 1000.0
            let endSec = max(startSec + 0.5, Double(p.endMs) / 1000.0)
            return ReplaySegmentStep(
                sequence: seq,
                speaker: .me,
                speakerLabel: label,
                startOffsetSec: startSec,
                endOffsetSec: endSec,
                text: p.text
            )
        }

        let parentDir = fileURL.deletingLastPathComponent()
        var chapters = parsed.chapters
        if chapters.isEmpty {
            chapters = Self.loadSiblingChaptersIfPresent(in: parentDir)
        }

        let scheduledCards = Self.loadSiblingEvalCardsIfPresent(
            for: fileURL,
            in: parentDir,
            steps: steps
        )
        let useLiveSidebar = scheduledCards.isEmpty && isSidebarChannelAvailable && !aiEgressDisabled
        let missingAIForReplay = scheduledCards.isEmpty && !isSidebarChannelAvailable
        if missingAIForReplay {
            replayMissingAINotice = "当前未配置轻量 API、未启用本地 CLI 通道且 Chrome 伴侣插件未连接，且未找到配套卡片脚本：本次回放仅滚动逐字稿，不会实时生成右侧过程卡片。"
        } else {
            replayMissingAINotice = nil
        }

        let stem = fileURL.deletingPathExtension().lastPathComponent
        let title = "[演练] \(stem)"

        var startNotice = "已导入 \(steps.count) 段"
        if totalCount > maxSegments {
            startNotice += "（共 \(totalCount) 段，已截取前 \(maxSegments) 段）"
        }
        if !scheduledCards.isEmpty {
            startNotice += " · 载入 \(scheduledCards.count) 张评测卡片"
        } else if useLiveSidebar {
            startNotice += " · 实时 AI 侧栏已接入"
        } else if missingAIForReplay {
            startNotice = "未配置 AI 引擎：本次回放仅展示逐字稿，点右栏「去配置」或改用「内建演练」体验卡片"
        }

        await runReplaySimulation(
            title: title,
            scenario: config.defaultScenario,
            steps: steps,
            chapters: chapters,
            scheduledCards: scheduledCards,
            useLiveSidebarEngine: useLiveSidebar,
            startNotice: startNotice,
            completionToast: "演练回放完成，可体验点击卡片回跳、划句问 AI、导出或删除"
        )
    }

    private func runReplaySimulation(
        title: String,
        scenario: ScenarioProfile,
        steps: [ReplaySegmentStep],
        chapters: [MeetingChapter],
        scheduledCards: [ReplayScheduledCard],
        useLiveSidebarEngine: Bool,
        clearForIsolatedReplay: Bool = false,
        startNotice: String,
        completionToast: String
    ) async {
        guard !isSessionActive else { return }
        await stopSecondScreenServerForSessionBoundary()
        guard !isSessionActive else { return }
        cancelInFlightSessionTasks()
        highlightClearTask?.cancel()
        highlightClearTask = nil
        highlightedSequenceRange = nil
        scrollJumpRequest = nil
        clearSelection()

        let defaultSlowEnabled = config.proactiveRadarEnabled && scenario.defaultSlowLaneEnabled
        let defaultPaused = !config.effectiveFastLaneEnabled(for: scenario) && !defaultSlowEnabled

        let meta: SessionMetadata
        do {
            meta = try await store.createSession(
                title: title,
                scenario: scenario,
                audioMode: .micOnly,
                captureEngine: config.captureEngine,
                asrProvider: "replay-sim",
                audioRetentionDays: config.audioRetentionDays,
                preMeetingContext: clearForIsolatedReplay ? nil : config.preMeetingContext,
                boundDirs: clearForIsolatedReplay ? [] : config.boundDirs,
                contextFiles: clearForIsolatedReplay ? [] : config.attachedContextFiles,
                sidebarPaused: useLiveSidebarEngine ? defaultPaused : false,
                aiEgressDisabled: false
            )
        } catch {
            showToast("创建演练会话失败：\(error.localizedDescription)")
            return
        }

        guard !isSessionActive else {
            try? await store.deleteSession(sessionId: meta.sessionId, moveToTrash: false)
            return
        }

        currentSession = meta
        sessionTitleDraft = meta.title
        replaceTranscriptState(segments: [], bookmarks: [])
        resetIncomingQuestionDetectorState()
        clearNotchTacticalTicker()
        insightCards = []
        lastTingwuFinalEndOffsetByTrack = [:]
        enqueuedBackfillChunkIds = []
        liveQACard = nil
        lastQARetryContext = nil
        selectedProviderTabByCard = [:]
        unreadCautionCardsCount = 0
        sessionUsageSummary = .empty
        lastSummaryResult = nil
        lastSummarySessionId = nil
        stopAudioPlaybackAndClearManifestCache()
        closeTranscriptSearchBar()
        showSpeakerRenamePopover = false
        renameSpeakerAnchorSegmentId = nil
        renameSpeakerAnchorChipId = nil
        focusModeCardIndex = 0
        currentSummaryMarkdown = nil
        rightPaneTab = .cards
        isSlowLaneEnabled = defaultSlowEnabled
        isSidebarPaused = useLiveSidebarEngine ? defaultPaused : false
        aiEgressDisabled = false
        liveDraftCaptions = [:]
        isTingwuStreamingActive = false
        tingwuStatusNotice = nil
        isChaptersExpanded = false
        currentSessionHasLocalAudioChunks = false
        isAutoScrollEnabled = true
        accumulatedActiveSeconds = 0
        elapsedSeconds = steps.first?.startOffsetSec ?? 0
        warningBanner = nil
        silenceNudgeActive = false
        confirmDeleteSessionId = nil
        renamingSessionId = nil
        renameSessionDraft = ""
        askSessionHistory.reset(sessionId: meta.sessionId)
        apiQASentChunkIdsBySession[meta.sessionId] = []
        apiQASentBookmarkIdsBySession[meta.sessionId] = []
        clipboard.resetCursor(for: meta.sessionId)
        reloadContextPack()
        await syncSessionAnchorsAndKnowledge(
            for: meta,
            clearForIsolatedReplay: clearForIsolatedReplay
        )

        replayGeneration &+= 1
        let generation = replayGeneration
        isReplaySimulating = true
        isReplayPaused = false
        isReplayUsingLiveSidebar = useLiveSidebarEngine
        replayProgressText = "0/\(steps.count)"

        await refreshSessionHistory()
        if useLiveSidebarEngine {
            await startSidebarEngineForCurrentSession()
        }
        showToast(startNotice)

        let sortedCards = scheduledCards.sorted { $0.triggerOffsetSec < $1.triggerOffsetSec }
        let sessionId = meta.sessionId

        replayTask = Task { @MainActor [weak self] in
            guard let self else { return }

            var nextCardIdx = 0

            for (idx, step) in steps.enumerated() {
                if Task.isCancelled || self.replayGeneration != generation { return }

                // Breathing live draft phase (~600ms at 10x, scaled gently with speed)
                let speed = max(1.0, self.replaySpeed)
                let draftTotalSec = min(0.75, max(0.22, 6.0 / speed))
                let splitOffset = min(step.text.count, max(0, step.text.count * 3 / 5))
                let halfIndex = step.text.index(step.text.startIndex, offsetBy: splitOffset)
                let partialText = splitOffset > 0 ? (String(step.text[..<halfIndex]) + "…") : step.text

                if step.speaker == .remote {
                    self.remoteLevel = Float.random(in: 0.42...0.75)
                } else {
                    self.meLevel = Float.random(in: 0.42...0.75)
                }
                self.liveDraftCaptions[step.speaker] = LiveDraftCaption(
                    id: "replay_draft_\(step.sequence)",
                    track: step.speaker,
                    speakerLabel: step.speakerLabel,
                    text: partialText,
                    startOffsetSec: step.startOffsetSec
                )
                guard await self.waitReplay(seconds: draftTotalSec * 0.55, generation: generation) else { return }

                if step.speaker == .remote {
                    self.remoteLevel = Float.random(in: 0.35...0.72)
                } else {
                    self.meLevel = Float.random(in: 0.35...0.72)
                }
                self.liveDraftCaptions[step.speaker] = LiveDraftCaption(
                    id: "replay_draft_\(step.sequence)",
                    track: step.speaker,
                    speakerLabel: step.speakerLabel,
                    text: step.text,
                    startOffsetSec: step.startOffsetSec
                )
                guard await self.waitReplay(seconds: draftTotalSec * 0.45, generation: generation) else { return }

                // Commit finalized segment (upsertSegment also runs IncomingQuestionDetector for live `.remote` steps)
                self.liveDraftCaptions.removeValue(forKey: step.speaker)
                let seg = TranscriptSegment(
                    chunkId: String(format: "replay_%04d", step.sequence),
                    sequence: step.sequence,
                    speaker: step.speaker,
                    startOffsetSec: step.startOffsetSec,
                    endOffsetSec: step.endOffsetSec,
                    audioFile: "",
                    status: .done,
                    text: step.text,
                    provider: "replay-sim",
                    attempts: 1,
                    echoSuppressed: false,
                    speakerLabel: step.speakerLabel
                )
                let persistedSeg = (try? await self.store.appendSegment(seg, sessionId: sessionId)) ?? seg
                self.upsertSegment(persistedSeg, sessionId: sessionId)
                self.elapsedSeconds = max(self.elapsedSeconds, step.endOffsetSec)
                self.accumulatedActiveSeconds = self.elapsedSeconds
                self.replayProgressText = "\(idx + 1)/\(steps.count)"
                if step.speaker == .remote {
                    self.remoteLevel = Float.random(in: 0.16...0.36)
                } else {
                    self.meLevel = Float.random(in: 0.16...0.36)
                }

                // Emit due scheduled sidebar cards
                while nextCardIdx < sortedCards.count,
                      sortedCards[nextCardIdx].triggerOffsetSec <= step.endOffsetSec + 0.01 {
                    let due = sortedCards[nextCardIdx].card
                    nextCardIdx += 1
                    try? await self.cardStore.appendCard(due, sessionId: sessionId)
                    self.handleEmittedSidebarCards([due], sessionId: sessionId)
                }

                // Inter-segment wait scaled by live replaySpeed (clamped 0.25s...4.5s)
                if idx + 1 < steps.count {
                    let deltaSec = max(2.5, steps[idx + 1].startOffsetSec - step.startOffsetSec)
                    let currentSpeed = max(1.0, self.replaySpeed)
                    let totalStepWait = min(4.5, max(0.25, deltaSec / currentSpeed))
                    let postWait = max(0.25, totalStepWait - draftTotalSec)
                    guard await self.waitReplay(seconds: postWait, generation: generation, animateDecay: true) else { return }
                }
            }

            // Flush any trailing scheduled cards
            while nextCardIdx < sortedCards.count {
                let due = sortedCards[nextCardIdx].card
                nextCardIdx += 1
                try? await self.cardStore.appendCard(due, sessionId: sessionId)
                self.handleEmittedSidebarCards([due], sessionId: sessionId)
            }

            guard !Task.isCancelled, self.replayGeneration == generation else { return }

            if !chapters.isEmpty, var activeMeta = self.currentSession, activeMeta.sessionId == sessionId {
                activeMeta.chapters = chapters
                self.currentSession = activeMeta
                self.isChaptersExpanded = true
                try? await self.store.updateSessionMetadata(activeMeta)
            }

            if self.isReplayUsingLiveSidebar {
                await self.sidebarEngine.stop()
            }

            if let ended = try? await self.store.endSession(sessionId: sessionId),
               self.currentSession?.sessionId == sessionId {
                self.currentSession = ended
            }
            await self.stopSecondScreenServerForSessionBoundary()

            self.isReplaySimulating = false
            self.isReplayPaused = false
            self.isReplayUsingLiveSidebar = false
            self.replayProgressText = ""
            self.liveDraftCaptions = [:]
            self.meLevel = 0
            self.remoteLevel = 0
            self.incomingQuestionDetector.reset()
            self.replayTask = nil

            await self.refreshSessionHistory()
            self.showToast(completionToast)
        }
    }

    private func waitReplay(
        seconds targetSeconds: Double,
        generation: UInt64,
        animateDecay: Bool = false
    ) async -> Bool {
        var remaining = max(0, targetSeconds)
        while remaining > 0 {
            if Task.isCancelled || replayGeneration != generation { return false }
            while isReplayPaused {
                if Task.isCancelled || replayGeneration != generation { return false }
                meLevel = 0
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let slice = min(0.08, remaining)
            if animateDecay {
                meLevel = max(0.04, meLevel * 0.72)
            }
            try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            remaining -= slice
        }
        return !Task.isCancelled && replayGeneration == generation
    }

    private static func loadSiblingChaptersIfPresent(in directory: URL) -> [MeetingChapter] {
        let chaptersURL = directory.appendingPathComponent("chapters.json")
        guard FileManager.default.fileExists(atPath: chaptersURL.path),
              let data = try? Data(contentsOf: chaptersURL),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return []
        }
        let chapterArray: JSONValue?
        if json.arrayValue != nil {
            chapterArray = json
        } else if let obj = json.objectValue {
            let dataObj = obj["data"]?.objectValue ?? obj
            chapterArray = dataObj["chapter_task"]?.objectValue?["chapter_info"]
                ?? dataObj["chapters"]
                ?? dataObj["chapter_info"]
                ?? obj["chapters"]
        } else {
            chapterArray = nil
        }
        return QianwenOfflineParser.parseChapters(from: chapterArray)
    }

    private static func loadSiblingEvalCardsIfPresent(
        for audioGetURL: URL,
        in directory: URL,
        steps: [ReplaySegmentStep]
    ) -> [ReplayScheduledCard] {
        guard !steps.isEmpty,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let evalFiles = entries
            .filter { $0.lastPathComponent.lowercased().hasSuffix("_eval.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !evalFiles.isEmpty else { return [] }

        let stem = audioGetURL.deletingPathExtension().lastPathComponent.lowercased()
        let chosenURL = evalFiles.first {
            let evalStem = $0.deletingPathExtension().lastPathComponent.lowercased()
            return evalStem.hasPrefix(stem) || stem.hasPrefix(evalStem.replacingOccurrences(of: "_eval", with: ""))
        } ?? evalFiles[0]

        guard let data = try? Data(contentsOf: chosenURL),
              let jsonObj = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        let rawRounds: [[String: Any]]
        if let rootDict = jsonObj as? [String: Any],
           let arr = rootDict["rounds"] as? [[String: Any]] {
            rawRounds = arr
        } else if let arr = jsonObj as? [[String: Any]] {
            rawRounds = arr
        } else {
            return []
        }

        let bySequence: [Int: ReplaySegmentStep] = Dictionary(
            steps.map { ($0.sequence, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let firstOffset = steps.first?.startOffsetSec ?? 0
        let lastOffset = steps.last?.endOffsetSec ?? firstOffset
        let allowedKinds: Set<InsightCard.Kind> = [.concept, .extension, .caution]

        var scheduled: [ReplayScheduledCard] = []
        for (roundIdx, roundDict) in rawRounds.enumerated() {
            let rawOutput: String
            if let rawCards = roundDict["cards"] as? [Any] {
                let normalizedCards: [Any] = rawCards.map { item in
                    guard var cardDict = item as? [String: Any] else { return item }
                    if cardDict["anchorSequences"] == nil, let snake = cardDict["anchor_sequences"] {
                        cardDict["anchorSequences"] = snake
                    }
                    return cardDict
                }
                let envelope: [String: Any] = ["cards": normalizedCards]
                guard let encoded = try? JSONSerialization.data(withJSONObject: envelope),
                      let str = String(data: encoded, encoding: .utf8) else {
                    continue
                }
                rawOutput = str
            } else if let text = (roundDict["rawOutput"] as? String)
                        ?? (roundDict["raw_output"] as? String)
                        ?? (roundDict["response"] as? String) {
                rawOutput = text
            } else {
                continue
            }

            let drafts = SidebarInsightParser.parseCards(from: rawOutput, allowedKinds: allowedKinds)
            guard !drafts.isEmpty else { continue }

            let explicitOffset: Double? = (roundDict["simOffsetSec"] as? NSNumber)?.doubleValue
                ?? (roundDict["sim_offset_sec"] as? NSNumber)?.doubleValue
                ?? (roundDict["offsetSec"] as? NSNumber)?.doubleValue
                ?? (roundDict["offset_sec"] as? NSNumber)?.doubleValue
                ?? (roundDict["endOffsetSec"] as? NSNumber)?.doubleValue
                ?? (roundDict["end_offset_sec"] as? NSNumber)?.doubleValue

            let fallbackFraction = Double(roundIdx + 1) / Double(max(1, rawRounds.count + 1))
            let fallbackOffset = firstOffset + (lastOffset - firstOffset) * fallbackFraction

            for draft in drafts {
                let matchedSteps = draft.anchorSequences.compactMap { bySequence[$0] }
                let anchor: InsightCard.Anchor
                let triggerOffset: Double

                if let firstMatch = matchedSteps.min(by: { $0.sequence < $1.sequence }),
                   let lastMatch = matchedSteps.max(by: { $0.sequence < $1.sequence }) {
                    anchor = InsightCard.Anchor(
                        sequenceStart: firstMatch.sequence,
                        sequenceEnd: lastMatch.sequence,
                        startOffsetSec: firstMatch.startOffsetSec
                    )
                    triggerOffset = explicitOffset ?? lastMatch.endOffsetSec
                } else {
                    let targetOffset = explicitOffset ?? fallbackOffset
                    let nearest = steps.min(by: { abs($0.endOffsetSec - targetOffset) < abs($1.endOffsetSec - targetOffset) }) ?? steps[0]
                    anchor = InsightCard.Anchor(
                        sequenceStart: nearest.sequence,
                        sequenceEnd: nearest.sequence,
                        startOffsetSec: nearest.startOffsetSec
                    )
                    triggerOffset = targetOffset
                }

                let card = InsightCard(
                    kind: draft.kind,
                    title: draft.title,
                    body: draft.body,
                    term: draft.term,
                    anchor: anchor,
                    source: "replay-eval",
                    priority: draft.priority
                )
                scheduled.append(ReplayScheduledCard(triggerOffsetSec: triggerOffset, card: card))
            }
        }
        return scheduled
    }
}
