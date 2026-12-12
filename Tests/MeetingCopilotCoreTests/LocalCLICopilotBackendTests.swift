import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("LocalCLICopilotBackend")
struct LocalCLICopilotBackendTests {
    // MARK: - Injectable Mock Runner (Never Invokes Live LLM CLIs)

    private actor MockLocalCLIRunner: LocalCLICommandRunning {
        struct Invocation: Sendable {
            let executablePath: String
            let arguments: [String]
            let stdinText: String
            let workingDirectory: URL
            let timeoutSeconds: TimeInterval
        }

        enum Step: Sendable {
            case output(exitCode: Int32, stdout: String, stderr: String, writeOutputFileText: String? = nil)
            case delayedOutput(nanos: UInt64, exitCode: Int32, stdout: String, stderr: String)
            case throwError(any Error & Sendable)
        }

        private let resolvedBinaries: [String: String]
        private var steps: [Step]
        private(set) var invocations: [Invocation] = []

        init(resolvedBinaries: [String: String] = [:], steps: [Step] = []) {
            self.resolvedBinaries = resolvedBinaries
            self.steps = steps
        }

        nonisolated func resolveExecutable(binaryName: String) -> String? {
            resolvedBinaries[binaryName]
        }

        func recordedInvocations() -> [Invocation] {
            invocations
        }

        func run(
            executablePath: String,
            arguments: [String],
            stdinText: String,
            workingDirectory: URL,
            timeoutSeconds: TimeInterval
        ) async throws -> LocalCLICommandOutput {
            invocations.append(Invocation(
                executablePath: executablePath,
                arguments: arguments,
                stdinText: stdinText,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds
            ))

            guard !steps.isEmpty else {
                return LocalCLICommandOutput(exitCode: 0, stdout: "", stderr: "")
            }
            let step = steps.removeFirst()

            switch step {
            case .output(let exitCode, let stdout, let stderr, let writeOutputFileText):
                if let fileText = writeOutputFileText,
                   let flagIndex = arguments.firstIndex(of: "-o"),
                   flagIndex + 1 < arguments.count {
                    let outputPath = arguments[flagIndex + 1]
                    try fileText.write(toFile: outputPath, atomically: true, encoding: .utf8)
                }
                return LocalCLICommandOutput(exitCode: exitCode, stdout: stdout, stderr: stderr)

            case .delayedOutput(let nanos, let exitCode, let stdout, let stderr):
                try await Task.sleep(nanoseconds: nanos)
                return LocalCLICommandOutput(exitCode: exitCode, stdout: stdout, stderr: stderr)

            case .throwError(let error):
                throw error
            }
        }
    }

    private actor StubAPIBackend: SidebarInsightBackend {
        private var replies: [String]
        private(set) var callCount: Int = 0

        init(replies: [String]) {
            self.replies = replies
        }

        func recordedCallCount() -> Int {
            callCount
        }

        func evaluateInsights(
            lane: SidebarInsightLane,
            prompt: String,
            systemPrompt: String?,
            modelOverride: String?,
            sessionId: String?
        ) async throws -> String {
            callCount += 1
            return replies.isEmpty ? "NO_INSIGHT" : replies.removeFirst()
        }
    }

    private func makeSessionStore() async throws -> (baseDir: URL, store: SessionStore, meta: SessionMetadata) {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-local-cli-\(UUID().uuidString)")
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Local CLI Test Session",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: false,
            startedAt: Date(timeIntervalSince1970: 1_765_464_600)
        )
        return (baseDir, store, meta)
    }

    // MARK: - 1. buildCommand argv tests

    @Test("buildCommand produces exact argv for codex, claude, gemini, and agy with and without model override")
    func buildCommandArgvForAllAgents() {
        // codex
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .codex, model: nil, outputFilePath: nil)
                == ["exec", "-s", "read-only", "--ephemeral", "--color", "never", "--skip-git-repo-check", "-"]
        )
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .codex, model: "  ", outputFilePath: "/tmp/out.txt")
                == ["exec", "-s", "read-only", "--ephemeral", "--color", "never", "--skip-git-repo-check", "-o", "/tmp/out.txt", "-"]
        )
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .codex, model: "o4-mini", outputFilePath: "/tmp/out.txt")
                == ["exec", "-s", "read-only", "--ephemeral", "--color", "never", "--skip-git-repo-check", "-o", "/tmp/out.txt", "-m", "o4-mini", "-"]
        )

        // claude
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .claude, model: nil, outputFilePath: "/ignored.txt")
                == ["-p", "--tools", "", "--no-session-persistence", "--output-format", "text", "--permission-mode", "plan", "--disable-slash-commands"]
        )
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .claude, model: "claude-sonnet-4-5", outputFilePath: nil)
                == ["-p", "--tools", "", "--no-session-persistence", "--output-format", "text", "--permission-mode", "plan", "--disable-slash-commands", "--model", "claude-sonnet-4-5"]
        )

        // gemini
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .gemini, model: nil, outputFilePath: nil)
                == ["-p", "请严格按标准输入中的指令与素材回答，不要修改任何文件。", "--approval-mode", "plan"]
        )
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .gemini, model: "gemini-2.5-pro", outputFilePath: nil)
                == ["-p", "请严格按标准输入中的指令与素材回答，不要修改任何文件。", "--approval-mode", "plan", "-m", "gemini-2.5-pro"]
        )

        // agy
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .agy, model: nil, outputFilePath: nil)
                == ["-p", "--mode", "plan", "--disable-slash-commands", "--output-format", "text"]
        )
        #expect(
            LocalCLICopilotBackend.buildCommand(agent: .agy, model: "gemini-2.5-flash", outputFilePath: nil)
                == ["-p", "--mode", "plan", "--disable-slash-commands", "--output-format", "text", "--model", "gemini-2.5-flash"]
        )
    }

    // MARK: - 2. Codex -o temp file extraction & guaranteed deletion

    @Test("Codex extracts clean output from -o temp file, falls back to stdout when empty, and always deletes temp file")
    func codexOutputFileExtractionAndCleanup() async throws {
        // Case A: -o file written -> prefers -o file over noisy stdout, and deletes temp file afterwards
        let runnerA = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [
                .output(
                    exitCode: 0,
                    stdout: "banner log noise\nThinking...\n",
                    stderr: "",
                    writeOutputFileText: "  Clean final codex answer  \n"
                )
            ]
        )
        let backendA = LocalCLICopilotBackend(agent: .codex, model: "gpt-5", timeoutSeconds: 60, runner: runnerA)
        #expect(backendA.isAvailable())

        let resultA = try await backendA.executePrompt(
            systemPrompt: "你是架构评审助手",
            userPrompt: "请解释 SingleFlight"
        )
        #expect(resultA == "Clean final codex answer")

        let callsA = await runnerA.recordedInvocations()
        #expect(callsA.count == 1)
        let argsA = callsA[0].arguments
        let outFlagIdxA = try #require(argsA.firstIndex(of: "-o"))
        let tempPathA = argsA[outFlagIdxA + 1]
        #expect(!FileManager.default.fileExists(atPath: tempPathA))
        #expect(callsA[0].stdinText == "【系统指令】\n你是架构评审助手\n\n【输入内容】\n请解释 SingleFlight")
        #expect(callsA[0].workingDirectory == FileManager.default.temporaryDirectory)

        // Case B: -o file empty/not written -> falls back to stdout
        let runnerB = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [
                .output(exitCode: 0, stdout: "  stdout fallback reply  ", stderr: "", writeOutputFileText: "   \n")
            ]
        )
        let backendB = LocalCLICopilotBackend(agent: .codex, runner: runnerB)
        let resultB = try await backendB.executePrompt(systemPrompt: nil, userPrompt: "hello")
        #expect(resultB == "stdout fallback reply")
        let argsB = await runnerB.recordedInvocations()[0].arguments
        let outFlagIdxB = try #require(argsB.firstIndex(of: "-o"))
        #expect(!FileManager.default.fileExists(atPath: argsB[outFlagIdxB + 1]))

        // Case C: Non-zero exit AFTER writing -o file -> throws executionFailed AND still deletes temp file
        let runnerC = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [
                .output(exitCode: 2, stdout: "", stderr: "rate limit exceeded", writeOutputFileText: "partial")
            ]
        )
        let backendC = LocalCLICopilotBackend(agent: .codex, runner: runnerC)
        await #expect(throws: LocalCLIBackendError.executionFailed(.codex, 2, "rate limit exceeded")) {
            _ = try await backendC.executePrompt(systemPrompt: nil, userPrompt: "trigger failure")
        }
        let argsC = await runnerC.recordedInvocations()[0].arguments
        let outFlagIdxC = try #require(argsC.firstIndex(of: "-o"))
        #expect(!FileManager.default.fileExists(atPath: argsC[outFlagIdxC + 1]))
    }

    // MARK: - 3. Error handling & version check

    @Test("Handles binaryNotFound, executionFailed, emptyOutput, timedOut, cancelled, and checkVersion")
    func errorHandlingAndCheckVersion() async throws {
        // binaryNotFound
        let missingRunner = MockLocalCLIRunner(resolvedBinaries: [:])
        let missingBackend = LocalCLICopilotBackend(agent: .claude, runner: missingRunner)
        #expect(!missingBackend.isAvailable())
        await #expect(throws: LocalCLIBackendError.binaryNotFound(.claude)) {
            _ = try await missingBackend.executePrompt(systemPrompt: nil, userPrompt: "hi")
        }

        // executionFailed
        let failRunner = MockLocalCLIRunner(
            resolvedBinaries: ["gemini": "/usr/local/bin/gemini"],
            steps: [.output(exitCode: 1, stdout: "", stderr: "auth token expired")]
        )
        let failBackend = LocalCLICopilotBackend(agent: .gemini, runner: failRunner)
        await #expect(throws: LocalCLIBackendError.executionFailed(.gemini, 1, "auth token expired")) {
            _ = try await failBackend.executePrompt(systemPrompt: nil, userPrompt: "hi")
        }

        // emptyOutput
        let emptyRunner = MockLocalCLIRunner(
            resolvedBinaries: ["agy": "/Users/test/.local/bin/agy"],
            steps: [.output(exitCode: 0, stdout: "   \n\t  ", stderr: "")]
        )
        let emptyBackend = LocalCLICopilotBackend(agent: .agy, runner: emptyRunner)
        await #expect(throws: LocalCLIBackendError.emptyOutput(.agy)) {
            _ = try await emptyBackend.executePrompt(systemPrompt: nil, userPrompt: "hi")
        }

        // timedOut
        let timeoutRunner = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [.throwError(LocalCLIRunnerError.timedOut(45))]
        )
        let timeoutBackend = LocalCLICopilotBackend(agent: .codex, timeoutSeconds: 45, runner: timeoutRunner)
        await #expect(throws: LocalCLIBackendError.timedOut(.codex, 45)) {
            _ = try await timeoutBackend.executePrompt(systemPrompt: nil, userPrompt: "slow")
        }

        // cancelled
        let cancelRunner = MockLocalCLIRunner(
            resolvedBinaries: ["claude": "/opt/homebrew/bin/claude"],
            steps: [.throwError(CancellationError())]
        )
        let cancelBackend = LocalCLICopilotBackend(agent: .claude, runner: cancelRunner)
        await #expect(throws: LocalCLIBackendError.cancelled) {
            _ = try await cancelBackend.executePrompt(systemPrompt: nil, userPrompt: "cancel me")
        }

        // checkVersion
        let versionRunner = MockLocalCLIRunner(
            resolvedBinaries: ["claude": "/opt/homebrew/bin/claude"],
            steps: [.output(exitCode: 0, stdout: "2.1.7 (Claude Code)\nextra details\n", stderr: "")]
        )
        let versionBackend = LocalCLICopilotBackend(agent: .claude, runner: versionRunner)
        let versionText = try await versionBackend.checkVersion()
        #expect(versionText == "2.1.7 (Claude Code) (/opt/homebrew/bin/claude)")
        let versionCalls = await versionRunner.recordedInvocations()
        #expect(versionCalls.count == 1)
        #expect(versionCalls[0].arguments == ["--version"])
        #expect(versionCalls[0].timeoutSeconds == 10)
    }

    // MARK: - 4. SystemLocalCLICommandRunner PATH augmentation & semver NVM sorting

    @Test("SystemLocalCLICommandRunner augments PATH with newest NVM versions first")
    func systemRunnerAugmentedSearchPathsSortsNvmNewestFirst() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("mc-nvm-home-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: fakeHome) }

        for ver in ["v9.11.2", "v18.20.4", "v22.2.0", "v20.11.0", "v22.14.1"] {
            try fm.createDirectory(
                at: fakeHome.appendingPathComponent(".nvm/versions/node/\(ver)/bin"),
                withIntermediateDirectories: true
            )
        }

        let paths = SystemLocalCLICommandRunner.augmentedSearchPaths(
            environmentPath: "/usr/bin:/bin",
            homeDirectory: fakeHome.path,
            fileManager: fm
        )

        #expect(paths.contains("\(fakeHome.path)/.local/bin"))
        #expect(paths.contains("/opt/homebrew/bin"))
        #expect(paths.contains("/usr/local/bin"))
        #expect(paths.contains("/usr/bin"))
        #expect(paths.contains("/bin"))

        let nvmBins = paths.filter { $0.contains("/.nvm/versions/node/") }
        #expect(nvmBins == [
            "\(fakeHome.path)/.nvm/versions/node/v22.14.1/bin",
            "\(fakeHome.path)/.nvm/versions/node/v22.2.0/bin",
            "\(fakeHome.path)/.nvm/versions/node/v20.11.0/bin",
            "\(fakeHome.path)/.nvm/versions/node/v18.20.4/bin",
            "\(fakeHome.path)/.nvm/versions/node/v9.11.2/bin"
        ])
    }

    // MARK: - 5. SidebarInsightEngine .localCLI routing, fallback, and egress cancellation

    @Test("SidebarInsightEngine supports standalone .localCLI routing, fallback to API on CLI failure, and egress cancellation")
    func sidebarInsightEngineLocalCLIRoutingFallbackAndEgressCancellation() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let t0 = Date(timeIntervalSince1970: 1_765_465_000)
        let fastText = String(repeating: "我们在服务治理中引入了 Envoy 侧车代理与熔断限流能力，准备下周完成全量灰度发布。", count: 2)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 20, audioFile: "chunks/1.m4a",
            status: .done, text: fastText
        ), sessionId: meta.sessionId)
        let session1 = try await store.loadSession(sessionId: meta.sessionId)

        let cliCardJSON = """
        ```json
        {
          "cards": [
            {"kind":"concept","term":"Envoy","title":"Envoy 代理","body":"云原生服务网格边车代理，负责熔断、限流和可观测性。","anchorSequences":[1]}
          ]
        }
        ```
        """

        // 5a. Standalone .localCLI mode (apiBackend == nil)
        let standaloneRunner = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [.output(exitCode: 0, stdout: "", stderr: "", writeOutputFileText: cliCardJSON)]
        )
        let cliBackend = LocalCLICopilotBackend(agent: .codex, runner: standaloneRunner)

        let standaloneEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 60),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 120, scenario: .techReview),
            fastChannel: .localCLI,
            slowChannel: .localCLI
        )

        let cliCards = await standaloneEngine.evaluateFastLaneIfEligible(
            session: session1,
            backend: nil,
            localCLIBackend: cliBackend,
            now: t0
        )
        #expect(cliCards.count == 1)
        #expect(cliCards[0].title == "Envoy 代理")
        #expect(cliCards[0].source == "local-cli:codex")

        // 5b. Fallback to apiBackend when Local CLI fails for that round
        let failingRunner = MockLocalCLIRunner(
            resolvedBinaries: ["claude": "/opt/homebrew/bin/claude"],
            steps: [.output(exitCode: 1, stdout: "", stderr: "claude CLI auth missing")]
        )
        let failingCLIBackend = LocalCLICopilotBackend(agent: .claude, runner: failingRunner)
        let apiFallbackJSON = """
        {"cards":[{"kind":"concept","term":"熔断限流","title":"熔断限流","body":"防止上游故障扩散的保护机制。","anchorSequences":[1]}]}
        """
        let apiBackend = StubAPIBackend(replies: [apiFallbackJSON])

        let fallbackEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 60),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 120, scenario: .techReview),
            fastChannel: .localCLI,
            slowChannel: .localCLI,
            sourcePrefix: "openai-compatible"
        )

        let fallbackCards = await fallbackEngine.evaluateFastLaneIfEligible(
            session: session1,
            backend: apiBackend,
            localCLIBackend: failingCLIBackend,
            now: t0
        )
        #expect(fallbackCards.count == 1)
        #expect(fallbackCards[0].title == "熔断限流")
        #expect(fallbackCards[0].source == "openai-compatible")
        #expect(await apiBackend.recordedCallCount() == 1)

        // 5c. setEgressDisabled(true) cancels in-flight Local CLI evaluation immediately without API fallback
        let delayedRunner = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [.delayedOutput(nanos: 3_000_000_000, exitCode: 0, stdout: cliCardJSON, stderr: "")]
        )
        let delayedCLIBackend = LocalCLICopilotBackend(agent: .codex, runner: delayedRunner)
        let guardAPIBackend = StubAPIBackend(replies: [apiFallbackJSON])
        let cancelEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 60),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 120, scenario: .techReview),
            fastChannel: .localCLI,
            slowChannel: .localCLI
        )

        let evalTask = Task {
            await cancelEngine.evaluateFastLaneIfEligible(
                session: session1,
                backend: guardAPIBackend,
                localCLIBackend: delayedCLIBackend,
                now: t0
            )
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        await cancelEngine.setEgressDisabled(true)

        let cancelledCards = await evalTask.value
        #expect(cancelledCards.isEmpty)
        #expect(await guardAPIBackend.recordedCallCount() == 0)
        #expect(await cancelEngine.currentConsecutiveErrors == 0)
        #expect(await cancelEngine.egressDisabled)
    }

    // MARK: - 6. PostMeetingSummarizer end-to-end with LocalCLICopilotBackend

    @Test("PostMeetingSummarizer.generateAndArchive succeeds end-to-end through LocalCLICopilotBackend with .localCLI provider")
    func postMeetingSummarizerEndToEndWithLocalCLI() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 18, audioFile: "chunks/1.m4a",
            status: .done, text: "本周核心决策：将本地 CLI 引擎接入会议纪要归档，优先保证零 API 费用与隐私可控。"
        ), sessionId: meta.sessionId)
        let session = try await store.loadSession(sessionId: meta.sessionId)

        let summaryMarkdown = """
        # 会议纪要

        ## 核心结论
        - 接入本地 CLI 引擎完成会后纪要归档。
        """
        let runner = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [.output(exitCode: 0, stdout: "", stderr: "", writeOutputFileText: summaryMarkdown)]
        )
        let cliBackend = LocalCLICopilotBackend(agent: .codex, model: "gpt-5", timeoutSeconds: 120, runner: runner)
        let summarizer = PostMeetingSummarizer()

        let result = try await summarizer.generateAndArchive(
            session: session,
            provider: .localCLI,
            backend: cliBackend,
            store: store,
            obsidianVaultPath: nil,
            isEgressAllowed: { true }
        )

        #expect(result.provider == .localCLI)
        #expect(result.summaryMarkdown.contains("接入本地 CLI 引擎完成会后纪要归档"))
        #expect(FileManager.default.fileExists(atPath: result.summaryFileURL.path))
        let persisted = try String(contentsOf: result.summaryFileURL, encoding: .utf8)
        #expect(persisted.contains("核心结论"))

        let calls = await runner.recordedInvocations()
        #expect(calls.count == 1)
        #expect(calls[0].stdinText.contains("【附件：\(meta.sessionId)_transcript.md】"))
        #expect(calls[0].stdinText.contains("优先保证零 API 费用与隐私可控"))
    }

    // MARK: - 7. AppConfig backwards-compatible decoding & enum invariants

    @Test("AppConfig decodes legacy JSON without localCLI fields, clamps timeout 15...600, and preserves enum invariants")
    func appConfigBackwardsCompatibilityAndEnumInvariants() throws {
        // Legacy JSON missing localCLIAgent / localCLIModel / localCLITimeoutSeconds
        let legacyJSON = """
        {
          "asrBaseURL": "http://127.0.0.1:8765",
          "fastLaneChannel": "api",
          "slowLaneChannel": "chatgpt-web"
        }
        """
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.localCLIAgent == .codex)
        #expect(decoded.localCLIModel == "")
        #expect(decoded.localCLITimeoutSeconds == 120)

        // Clamping via JSON decoding
        let lowTimeoutJSON = """
        {"localCLIAgent":"claude","localCLIModel":"sonnet","localCLITimeoutSeconds":5}
        """
        let decodedLow = try JSONDecoder().decode(AppConfig.self, from: Data(lowTimeoutJSON.utf8))
        #expect(decodedLow.localCLIAgent == .claude)
        #expect(decodedLow.localCLIModel == "sonnet")
        #expect(decodedLow.localCLITimeoutSeconds == 15)

        let highTimeoutJSON = """
        {"localCLITimeoutSeconds":9999}
        """
        let decodedHigh = try JSONDecoder().decode(AppConfig.self, from: Data(highTimeoutJSON.utf8))
        #expect(decodedHigh.localCLITimeoutSeconds == 600)

        // Clamping via memberwise init
        #expect(AppConfig(localCLITimeoutSeconds: 1).localCLITimeoutSeconds == 15)
        #expect(AppConfig(localCLITimeoutSeconds: 1200).localCLITimeoutSeconds == 600)

        // Enum invariants
        #expect(CopilotProviderID.localCLI.rawValue == "local_cli")
        #expect(CopilotProviderID.localCLI.displayName == "本地 CLI")
        #expect(!CopilotProviderID.localCLI.isWebBridgeProvider)
        #expect(CopilotProviderID.webBridgeProviders == [.chatgptWeb, .geminiWeb, .deepseekWeb, .kimiWeb])
        #expect(!CopilotProviderID.webBridgeProviders.contains(.localCLI))

        #expect(SidebarChannelOption.localCLI.rawValue == "local_cli")
        #expect(SidebarChannelOption.localCLI.displayName == "本地 CLI 引擎")
        #expect(SidebarChannelOption.localCLI.webProviderID == nil)
        #expect(SidebarChannelOption.localCLI.isLocalCLI)
        #expect(!SidebarChannelOption.api.isLocalCLI)
        #expect(!SidebarChannelOption.chatgptWeb.isLocalCLI)
    }

    // MARK: - 8. CopilotBackend streaming events & stream cancellation

    @Test("CopilotBackend sendDelta/sendRequest emits started->completed, failed on error, and cancels child task on consumer cancel")
    func copilotBackendStreamLifecycleAndCancellation() async throws {
        // 8a. sendDelta emits .started -> .completed
        let okRunner = MockLocalCLIRunner(
            resolvedBinaries: ["claude": "/opt/homebrew/bin/claude"],
            steps: [.output(exitCode: 0, stdout: "Delta reply from claude", stderr: "")]
        )
        let okBackend = LocalCLICopilotBackend(agent: .claude, runner: okRunner)
        var okEvents: [CopilotStreamEvent] = []
        for try await event in okBackend.sendDelta(
            sessionId: "sess-1",
            threadCursor: nil,
            prompt: "Explain delta",
            providers: [.localCLI]
        ) {
            okEvents.append(event)
        }
        #expect(okEvents.count == 2)
        if case .started(let p, _) = okEvents[0] {
            #expect(p == .localCLI)
        } else {
            Issue.record("Expected .started event first")
        }
        if case .completed(let p, let fullText, let cursor, _) = okEvents[1] {
            #expect(p == .localCLI)
            #expect(fullText == "Delta reply from claude")
            #expect(cursor.provider == .localCLI)
        } else {
            Issue.record("Expected .completed event second")
        }

        // 8b. Non-zero exit emits .started -> .failed
        let failRunner = MockLocalCLIRunner(
            resolvedBinaries: ["gemini": "/opt/homebrew/bin/gemini"],
            steps: [.output(exitCode: 1, stdout: "", stderr: "quota exceeded")]
        )
        let failBackend = LocalCLICopilotBackend(agent: .gemini, runner: failRunner)
        var failEvents: [CopilotStreamEvent] = []
        for try await event in failBackend.sendRequest(
            requestId: "req-fail",
            providers: [.localCLI],
            prompt: "test error",
            cursors: [:],
            attachment: nil
        ) {
            failEvents.append(event)
        }
        #expect(failEvents.count == 2)
        if case .failed(let p, let msg) = failEvents[1] {
            #expect(p == .localCLI)
            #expect(msg.contains("quota exceeded"))
        } else {
            Issue.record("Expected .failed event")
        }

        // 8c. Cancelling stream consumer cancels in-flight task quickly
        let slowRunner = MockLocalCLIRunner(
            resolvedBinaries: ["agy": "/Users/test/.local/bin/agy"],
            steps: [.delayedOutput(nanos: 5_000_000_000, exitCode: 0, stdout: "too late", stderr: "")]
        )
        let slowBackend = LocalCLICopilotBackend(agent: .agy, runner: slowRunner)
        let startTime = Date()
        let consumerTask = Task {
            for try await event in slowBackend.sendRequest(
                requestId: "req-cancel",
                providers: [.localCLI],
                prompt: "slow",
                cursors: [:],
                attachment: nil
            ) {
                if case .started = event {
                    break
                }
            }
        }
        try await consumerTask.value
        #expect(Date().timeIntervalSince(startTime) < 1.5)
    }

    // MARK: - 9. SidebarInsightEngine slow lane standalone, nil CLI fallback, and circuit breaker

    @Test("SidebarInsightEngine handles slow lane standalone .localCLI, nil CLI fallback to API, and standalone failure cooldown")
    func sidebarSlowLaneStandaloneNilFallbackAndCooldown() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let t0 = Date(timeIntervalSince1970: 1_765_466_000)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 25, audioFile: "chunks/1.m4a",
            status: .done, text: "上线前未做回滚演练，且数据库主从切换脚本还没有在预发环境验证过。"
        ), sessionId: meta.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm-1",
            offsetSec: 22,
            note: "回滚风险"
        ), sessionId: meta.sessionId)
        let session = try await store.loadSession(sessionId: meta.sessionId)

        let cautionJSON = """
        {"cards":[{"kind":"caution","priority":"P0","title":"缺少回滚演练与主从切换验证","body":"建议先在预发验证回滚脚本。","anchorSequences":[1]}]}
        """

        // 9a. Slow lane via nudgeForNewBookmark in standalone Local CLI mode (backend == nil)
        let slowRunner = MockLocalCLIRunner(
            resolvedBinaries: ["gemini": "/opt/homebrew/bin/gemini"],
            steps: [.output(exitCode: 0, stdout: cautionJSON, stderr: "")]
        )
        let slowCLIBackend = LocalCLICopilotBackend(agent: .gemini, runner: slowRunner)
        let slowEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 40),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 200, scenario: .techReview),
            fastChannel: .localCLI,
            slowChannel: .localCLI
        )
        let slowCards = await slowEngine.nudgeForNewBookmark(
            session: session,
            backend: nil,
            localCLIBackend: slowCLIBackend,
            now: t0
        )
        #expect(slowCards.count == 1)
        #expect(slowCards[0].kind == .caution)
        #expect(slowCards[0].source == "local-cli:gemini")

        // 9b. localCLIBackend == nil with apiBackend != nil falls back to apiBackend
        let apiBackend = StubAPIBackend(replies: [cautionJSON])
        let nilCLIEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 40),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 200, scenario: .techReview),
            fastChannel: .localCLI,
            slowChannel: .localCLI,
            sourcePrefix: "openai-compatible"
        )
        let nilFallbackCards = await nilCLIEngine.nudgeForNewBookmark(
            session: session,
            backend: apiBackend,
            localCLIBackend: nil,
            now: t0
        )
        #expect(nilFallbackCards.count == 1)
        #expect(nilFallbackCards[0].source == "openai-compatible")
        #expect(await apiBackend.recordedCallCount() == 1)

        // 9c. Standalone CLI failure increments consecutiveErrors and enters cooldown
        let brokenRunner = MockLocalCLIRunner(
            resolvedBinaries: ["codex": "/opt/homebrew/bin/codex"],
            steps: [
                .output(exitCode: 1, stdout: "", stderr: "fail 1"),
                .output(exitCode: 1, stdout: "", stderr: "fail 2")
            ]
        )
        let brokenCLI = LocalCLICopilotBackend(agent: .codex, runner: brokenRunner)
        let breakerEngine = SidebarInsightEngine(
            fastConfig: FastLaneConfig(enabled: true, minIntervalSeconds: 20, maxIntervalSeconds: 40, minNewCharacters: 20),
            slowConfig: ProactiveRadarConfig(enabled: true, intervalSeconds: 150, minNewCharacters: 200, scenario: .techReview),
            fastChannel: .localCLI,
            slowChannel: .localCLI,
            maxConsecutiveErrors: 2,
            cooldownSeconds: 60
        )
        _ = await breakerEngine.nudgeForNewBookmark(session: session, backend: nil, localCLIBackend: brokenCLI, now: t0)
        #expect(await breakerEngine.currentConsecutiveErrors == 1)
        _ = await breakerEngine.nudgeForNewBookmark(session: session, backend: nil, localCLIBackend: brokenCLI, now: t0.addingTimeInterval(1))
        #expect(await breakerEngine.currentConsecutiveErrors == 2)
        #expect(await breakerEngine.currentCooldownUntil != nil)
    }

    // MARK: - 10. SystemLocalCLICommandRunner POSIX stdin EOF, timeout, and cancellation

    @Test("SystemLocalCLICommandRunner writes stdin with clean EOF and enforces timeout and cancellation on POSIX tools")
    func systemRunnerStdinTimeoutAndCancellation() async throws {
        let runner = SystemLocalCLICommandRunner()

        // 10a. /bin/cat echoes multi-line UTF-8 stdin and terminates cleanly on EOF
        let catPath = try #require(runner.resolveExecutable(binaryName: "cat"))
        let payload = "第一行测试\nSecond line with emoji 🚀\n"
        let catOutput = try await runner.run(
            executablePath: catPath,
            arguments: [],
            stdinText: payload,
            workingDirectory: FileManager.default.temporaryDirectory,
            timeoutSeconds: 5
        )
        #expect(catOutput.exitCode == 0)
        #expect(catOutput.stdout == payload)

        // 10b. /bin/sleep enforces timeout watchdog
        let sleepPath = try #require(runner.resolveExecutable(binaryName: "sleep"))
        await #expect(throws: LocalCLIRunnerError.timedOut(0.25)) {
            _ = try await runner.run(
                executablePath: sleepPath,
                arguments: ["10"],
                stdinText: "",
                workingDirectory: FileManager.default.temporaryDirectory,
                timeoutSeconds: 0.25
            )
        }

        // 10c. Task cancellation terminates child cleanly via SIGTERM
        let start = Date()
        let sleepTask = Task {
            try await runner.run(
                executablePath: sleepPath,
                arguments: ["10"],
                stdinText: "",
                workingDirectory: FileManager.default.temporaryDirectory,
                timeoutSeconds: 30
            )
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        sleepTask.cancel()
        do {
            _ = try await sleepTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(start) < 2.0)
        }
    }
}
