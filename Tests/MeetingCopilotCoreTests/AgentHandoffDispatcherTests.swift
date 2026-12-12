import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("AgentHandoffDispatcher")
struct AgentHandoffDispatcherTests {
    private actor MockCommandRunner: CommandRunning {
        struct Invocation: Sendable, Equatable {
            let executable: String
            let arguments: [String]
            let timeoutSeconds: TimeInterval
        }

        private(set) var invocations: [Invocation] = []
        private let handler: @Sendable (String, [String]) -> ProcessExecutionResult

        init(handler: @escaping @Sendable (String, [String]) -> ProcessExecutionResult) {
            self.handler = handler
        }

        func recordedInvocations() -> [Invocation] {
            invocations
        }

        func run(executable: String, arguments: [String], timeoutSeconds: TimeInterval) async -> ProcessExecutionResult {
            invocations.append(Invocation(executable: executable, arguments: arguments, timeoutSeconds: timeoutSeconds))
            return handler(executable, arguments)
        }
    }

    private actor BoxedRecorder<T: Sendable> {
        var values: [T] = []
        func append(_ v: T) { values.append(v) }
        func all() -> [T] { values }
    }

    private func makeSessionStore() async throws -> (baseDir: URL, store: SessionStore, meta: SessionMetadata) {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-handoff-\(UUID().uuidString)")
        let store = SessionStore(baseDirectory: baseDir)
        let meta = try await store.createSession(
            title: "Handoff Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        return (baseDir, store, meta)
    }

    @Test("Single-quote escaping and short instruction handle quotes, newlines, shell metacharacters, and emoji safely without double-escaping")
    func singleQuoteEscapingAndShortInstruction() {
        let trickyPath = "/Users/demo/it's a $(whoami) `dir` 🚀/handoffs/20261211_agy.md"
        let shortCmd = AgentHandoffDispatcher.makeShortInstruction(handoffPath: trickyPath)
        #expect(!shortCmd.contains("\n"))
        #expect(shortCmd.contains("请先完整阅读"))
        // Direct argv shortCmd preserves the exact path without shell backslash noise.
        #expect(shortCmd.contains(trickyPath))
        #expect(!shortCmd.contains("'\\''"))

        let cliCmd = AgentHandoffDispatcher.buildCLIInvocation(
            kind: .agy,
            shortInstruction: shortCmd,
            boundDirs: ["/Users/demo/main-repo", "/Users/demo/O'Reilly/sub-repo"]
        )
        #expect(cliCmd.hasPrefix("agy -i '"))
        // Shell invocation applies exactly one layer of POSIX single-quote escaping.
        #expect(cliCmd.contains("it'\\''s a $(whoami) `dir` 🚀"))
        #expect(cliCmd.contains("--add-dir '/Users/demo/O'\\''Reilly/sub-repo'"))
        #expect(!cliCmd.contains("\n"))
    }

    @Test("Parses real herdr agent list JSON and dispatches to agy, new terminal agent, and existing Herdr agent via mock CommandRunner")
    func herdrDispatchesAndAgentListParsing() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let agentListJSON = """
        {
          "result": {
            "agents": [
              {
                "pane_id": "w1:p2",
                "agent": "codex",
                "agent_status": "idle",
                "cwd": "/Users/demo/workspace/api-svc",
                "focused": true,
                "terminal_title": "codex",
                "name": "reviewer"
              }
            ]
          }
        }
        """
        let paneListJSON = #"{"result":{"panes":[{"pane_id":"w1:p1","focused":false},{"pane_id":"w1:p2","focused":true}]}}"#
        let paneSplitJSON = #"{"result":{"pane":{"pane_id":"w1:p9"}}}"#

        let runner = MockCommandRunner { _, args in
            if args == ["workspace", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: #"{"result":{"workspaces":[]}}"#, stderr: "")
            }
            if args == ["agent", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: agentListJSON, stderr: "")
            }
            if args == ["pane", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneListJSON, stderr: "")
            }
            if args.prefix(2) == ["pane", "split"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneSplitJSON, stderr: "")
            }
            return ProcessExecutionResult(exitCode: 0, stdout: #"{"ok":true}"#, stderr: "")
        }

        let fixedNow = Date(timeIntervalSince1970: 1_765_464_600)
        let dispatcher = AgentHandoffDispatcher(
            store: store,
            commandRunner: runner,
            fileOpener: { _ in true },
            clipboardWriter: { _ in true },
            executableFinder: { $0 == "herdr" ? "/usr/local/bin/herdr" : nil },
            nowProvider: { fixedNow }
        )

        // 1. listActiveHerdrAgents parses real JSON shape
        let activeAgents = await dispatcher.listActiveHerdrAgents()
        #expect(activeAgents.count == 1)
        #expect(activeAgents[0].paneId == "w1:p2")
        #expect(activeAgents[0].agent == "codex")
        #expect(activeAgents[0].agentStatus == "idle")
        #expect(activeAgents[0].name == "reviewer")
        #expect(activeAgents[0].focused == true)
        #expect(activeAgents[0].targetIdentifier == "reviewer")

        // 2. dispatchToAgy writes handoff .md atomically, splits focused pane w1:p2 with --cwd, runs `agy -i` with --add-dir, focuses w1:p9
        let trickyMarkdown = "# 会议上下文交接\n含单引号 '双引号' \"反引号\" `rm -rf` 换行与表情 🔥\n"
        let agyResult1 = try await dispatcher.dispatchToAgy(
            sessionId: meta.sessionId,
            markdown: trickyMarkdown,
            boundDirs: ["/Users/demo/repo-main", "/Users/demo/repo-extra"]
        )
        #expect(agyResult1.deliveryMethod == .herdrNewPane)
        #expect(agyResult1.herdrPaneId == "w1:p9")
        #expect(FileManager.default.fileExists(atPath: agyResult1.handoffFileURL.path))
        #expect((try String(contentsOf: agyResult1.handoffFileURL, encoding: .utf8)) == trickyMarkdown)

        // Same-second second handoff produces unique suffix `-2.md`!
        let agyResult2 = try await dispatcher.dispatchToAgy(
            sessionId: meta.sessionId,
            markdown: trickyMarkdown,
            boundDirs: ["/Users/demo/repo-main"]
        )
        #expect(agyResult2.handoffId != agyResult1.handoffId)
        #expect(agyResult2.handoffId.hasSuffix("-2.md"))

        let calls = await runner.recordedInvocations()
        let splitCall = calls.first { $0.arguments.prefix(2) == ["pane", "split"] }
        #expect(splitCall?.arguments == ["pane", "split", "--pane", "w1:p2", "--cwd", "/Users/demo/repo-main"])
        let paneRunCall = calls.first { $0.arguments.prefix(2) == ["pane", "run"] }
        #expect(paneRunCall?.arguments[2] == "w1:p9")
        #expect(paneRunCall?.arguments[3].contains("agy -i ") == true)
        #expect(paneRunCall?.arguments[3].contains("--add-dir '/Users/demo/repo-extra'") == true)
        // Confirm multi-line markdown was NEVER interpolated into command line!
        #expect(paneRunCall?.arguments[3].contains("rm -rf") == false)

        // 3. dispatchToNewTerminalAgent(kind: .codex) uses `agent start` + `agent prompt`
        let codexRes = try await dispatcher.dispatchToNewTerminalAgent(
            sessionId: meta.sessionId,
            kind: .codex,
            markdown: trickyMarkdown,
            boundDirs: ["/Users/demo/repo-main"]
        )
        #expect(codexRes.deliveryMethod == .herdrNewPane)
        let allCallsAfterCodex = await runner.recordedInvocations()
        let startCall = allCallsAfterCodex.first { $0.arguments.prefix(2) == ["agent", "start"] }
        #expect(startCall != nil)
        #expect(startCall?.arguments.contains("--kind") == true)
        #expect(startCall?.arguments.contains("codex") == true)
        let promptCall = allCallsAfterCodex.first { $0.arguments.prefix(2) == ["agent", "prompt"] }
        #expect(promptCall?.arguments.count == 4)
        #expect(promptCall?.arguments[3].contains(codexRes.handoffFileURL.path) == true)

        // 4. dispatchToExistingHerdrAgent sends `agent prompt reviewer <shortCmd>`
        let existingRes = try await dispatcher.dispatchToExistingHerdrAgent(
            sessionId: meta.sessionId,
            target: "reviewer",
            markdown: trickyMarkdown
        )
        #expect(existingRes.deliveryMethod == .herdrExistingAgent)
        let finalCalls = await runner.recordedInvocations()
        #expect(finalCalls.last?.arguments == ["agent", "prompt", "reviewer", existingRes.shortInstruction])
    }

    @Test("Falls back to executable .command script (chmod 0755, zero AppleScript) when Herdr is unavailable, and to clipboard if opener fails")
    func fallbackToCommandFileAndClipboard() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let openedURLs = BoxedRecorder<URL>()
        let copiedTexts = BoxedRecorder<String>()
        let offlineRunner = MockCommandRunner { _, _ in
            ProcessExecutionResult(exitCode: 1, stdout: "", stderr: "herdr server not running")
        }

        // 1. Herdr unavailable + fileOpener succeeds -> .command script created with 0755 permissions, zero AppleScript
        let dispatcher1 = AgentHandoffDispatcher(
            store: store,
            commandRunner: offlineRunner,
            fileOpener: { url in
                await openedURLs.append(url)
                return true
            },
            clipboardWriter: { text in
                await copiedTexts.append(text)
                return true
            },
            executableFinder: { _ in nil }
        )

        let resCmd = try await dispatcher1.dispatchToAgy(
            sessionId: meta.sessionId,
            markdown: "# Context\nCheck auth middleware.",
            boundDirs: ["/Users/demo/workspace/auth's-svc", "/Users/demo/workspace/shared"]
        )
        #expect(resCmd.deliveryMethod == .terminalCommandFile)
        #expect(resCmd.launchCommandFileURL != nil)
        if let launchURL = resCmd.launchCommandFileURL {
            let script = try String(contentsOf: launchURL, encoding: .utf8)
            #expect(script.hasPrefix("#!/bin/zsh\n"))
            #expect(script.contains("export PATH="))
            #expect(script.contains("cd '/Users/demo/workspace/auth'\\''s-svc'"))
            #expect(script.contains("agy -i "))
            #expect(script.contains("--add-dir '/Users/demo/workspace/shared'"))
            #expect(!script.contains("osascript"))
            #expect(!script.contains("AppleScript"))

            let attrs = try FileManager.default.attributesOfItem(atPath: launchURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            #expect((perms & 0o755) == 0o755)
            #expect((await openedURLs.all()).contains(launchURL))
        }

        // 2. Herdr unavailable + fileOpener fails -> clipboard fallback with full Markdown
        let dispatcher2 = AgentHandoffDispatcher(
            store: store,
            commandRunner: offlineRunner,
            fileOpener: { _ in false },
            clipboardWriter: { text in
                await copiedTexts.append(text)
                return true
            },
            executableFinder: { _ in nil }
        )
        let mdPayload = "# Handoff Fallback\nKeep full markdown in clipboard."
        let resClip = try await dispatcher2.dispatchToNewTerminalAgent(
            sessionId: meta.sessionId,
            kind: .claude,
            markdown: mdPayload,
            boundDirs: []
        )
        #expect(resClip.deliveryMethod == .clipboardFallback)
        #expect((await copiedTexts.all()).last == mdPayload)

        // 3. Direct copyWithContext writes .md and copies full Markdown
        let directRes = try await dispatcher2.copyWithContext(
            sessionId: meta.sessionId,
            markdown: "# Direct Copy\nHello"
        )
        #expect(directRes.deliveryMethod == .clipboardDirect)
        #expect(FileManager.default.fileExists(atPath: directRes.handoffFileURL.path))
        #expect((await copiedTexts.all()).last == "# Direct Copy\nHello")
    }

    @Test("Expands tilde (~) paths for --cwd, --add-dir, --include-directories, and .command cd, and handles herdr agent start timeout safely without injecting pane run")
    func tildeExpansionAndHerdrStartTimeoutSafety() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let home = NSHomeDirectory()
        let expectedMain = "\(home)/repo-main"
        let expectedExtra = "\(home)/repo-extra"

        // 1. CLI invocation tilde expansion for agy (--add-dir) & gemini (--include-directories)
        let agyCmd = AgentHandoffDispatcher.buildCLIInvocation(
            kind: .agy,
            shortInstruction: "check",
            boundDirs: ["~/repo-main", "~/repo-extra"]
        )
        #expect(agyCmd.contains("--add-dir '\(expectedExtra)'"))
        #expect(!agyCmd.contains("~/repo-extra"))

        let geminiCmd = AgentHandoffDispatcher.buildCLIInvocation(
            kind: .gemini,
            shortInstruction: "check",
            boundDirs: ["~/repo-main", "~/repo-extra"]
        )
        #expect(geminiCmd.contains("--include-directories '\(expectedExtra)'"))
        #expect(!geminiCmd.contains("~/repo-extra"))

        // 2. When `herdr agent start` times out: passes `--timeout 25000` with 30.0s runner timeout,
        //    does NOT call `pane run` on the timed-out pane, and falls back cleanly to `.command` with expanded `cd`!
        let paneListJSON = #"{"result":{"panes":[{"pane_id":"w1:p1","focused":true}]}}"#
        let paneSplitJSON = #"{"result":{"pane":{"pane_id":"w1:p8"}}}"#

        let timeoutRunner = MockCommandRunner { _, args in
            if args == ["workspace", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: #"{"result":{"workspaces":[]}}"#, stderr: "")
            }
            if args == ["pane", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneListJSON, stderr: "")
            }
            if args.prefix(2) == ["pane", "split"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneSplitJSON, stderr: "")
            }
            if args.prefix(2) == ["agent", "start"] {
                return ProcessExecutionResult(exitCode: -1, stdout: "", stderr: "timed out", timedOut: true)
            }
            return ProcessExecutionResult(exitCode: 0, stdout: #"{"ok":true}"#, stderr: "")
        }

        let openedURLs = BoxedRecorder<URL>()
        let dispatcherTimeout = AgentHandoffDispatcher(
            store: store,
            commandRunner: timeoutRunner,
            fileOpener: { url in
                await openedURLs.append(url)
                return true
            },
            clipboardWriter: { _ in true },
            executableFinder: { $0 == "herdr" ? "/usr/local/bin/herdr" : nil }
        )

        let timeoutResult = try await dispatcherTimeout.dispatchToNewTerminalAgent(
            sessionId: meta.sessionId,
            kind: .claude,
            markdown: "# Timeout Fallback Test",
            boundDirs: ["~/repo-main", "~/repo-extra"]
        )
        #expect(timeoutResult.deliveryMethod == .terminalCommandFile)
        #expect(timeoutResult.launchCommandFileURL != nil)

        let timeoutInvocations = await timeoutRunner.recordedInvocations()
        let splitInv = timeoutInvocations.first { $0.arguments.prefix(2) == ["pane", "split"] }
        #expect(splitInv?.arguments == ["pane", "split", "--pane", "w1:p1", "--cwd", expectedMain])

        let startInv = timeoutInvocations.first { $0.arguments.prefix(2) == ["agent", "start"] }
        #expect(startInv != nil)
        #expect(startInv?.timeoutSeconds == 30.0)
        if let startArgs = startInv?.arguments,
           let timeoutIdx = startArgs.firstIndex(of: "--timeout"),
           timeoutIdx + 1 < startArgs.count {
            #expect(startArgs[timeoutIdx + 1] == "25000")
            #expect(startArgs.contains(expectedExtra))
        } else {
            Issue.record("Expected --timeout 25000 in herdr agent start arguments")
        }

        // CRITICAL: MUST NOT call `pane run` on the timed-out pane!
        let paneRunInv = timeoutInvocations.first { $0.arguments.prefix(2) == ["pane", "run"] }
        #expect(paneRunInv == nil)

        // Verify .command script uses expanded `cd` path
        if let launchURL = timeoutResult.launchCommandFileURL {
            let script = try String(contentsOf: launchURL, encoding: .utf8)
            #expect(script.contains("cd '\(expectedMain)'"))
            #expect(script.contains("--add-dir '\(expectedExtra)'"))
            #expect(!script.contains("~/repo-"))
        }

        // 3. When `herdr agent start` fails immediately WITHOUT timing out -> DOES fall back to `pane run` on the new pane!
        let immediateFailRunner = MockCommandRunner { _, args in
            if args == ["workspace", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: #"{"result":{"workspaces":[]}}"#, stderr: "")
            }
            if args == ["pane", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneListJSON, stderr: "")
            }
            if args.prefix(2) == ["pane", "split"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneSplitJSON, stderr: "")
            }
            if args.prefix(2) == ["agent", "start"] {
                return ProcessExecutionResult(exitCode: 1, stdout: "", stderr: "unsupported kind", timedOut: false)
            }
            return ProcessExecutionResult(exitCode: 0, stdout: #"{"ok":true}"#, stderr: "")
        }
        let dispatcherFail = AgentHandoffDispatcher(
            store: store,
            commandRunner: immediateFailRunner,
            fileOpener: { _ in true },
            clipboardWriter: { _ in true },
            executableFinder: { $0 == "herdr" ? "/usr/local/bin/herdr" : nil }
        )
        let failResult = try await dispatcherFail.dispatchToNewTerminalAgent(
            sessionId: meta.sessionId,
            kind: .claude,
            markdown: "# Immediate Fail Pane Run Fallback",
            boundDirs: ["~/repo-main"]
        )
        #expect(failResult.deliveryMethod == .herdrNewPane)
        let failInvocations = await immediateFailRunner.recordedInvocations()
        #expect(failInvocations.contains { $0.arguments.prefix(2) == ["pane", "run"] })
    }

    @Test("Codex P2: Forwards --add-dir for secondary bound directories in both buildCLIInvocation and herdr agent start")
    func codexForwardsAddDirForSecondaryBoundDirectories() async throws {
        let (baseDir, store, meta) = try await makeSessionStore()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let home = NSHomeDirectory()
        let expectedMain = "\(home)/codex-main"
        let expectedExtra1 = "\(home)/codex-extra"
        let expectedExtra2 = "/Users/demo/O'Reilly/shared-lib"

        // 1. buildCLIInvocation(.codex) emits --add-dir for every secondary directory with POSIX single-quote escaping
        let codexCmd = AgentHandoffDispatcher.buildCLIInvocation(
            kind: .codex,
            shortInstruction: "请阅读交接文件",
            boundDirs: ["~/codex-main", "~/codex-extra", expectedExtra2]
        )
        #expect(codexCmd.hasPrefix("codex "))
        #expect(codexCmd.contains("--add-dir '\(expectedExtra1)'"))
        #expect(codexCmd.contains("--add-dir '/Users/demo/O'\\''Reilly/shared-lib'"))
        #expect(codexCmd.hasSuffix("'请阅读交接文件'"))
        #expect(!codexCmd.contains("~/codex-"))

        // 2. dispatchToNewTerminalAgent(kind: .codex) forwards --add-dir after `--` in `herdr agent start --kind codex`
        let paneListJSON = #"{"result":{"panes":[{"pane_id":"w1:p1","focused":true}]}}"#
        let paneSplitJSON = #"{"result":{"pane":{"pane_id":"w1:p5"}}}"#
        let runner = MockCommandRunner { _, args in
            if args == ["workspace", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: #"{"result":{"workspaces":[]}}"#, stderr: "")
            }
            if args == ["pane", "list"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneListJSON, stderr: "")
            }
            if args.prefix(2) == ["pane", "split"] {
                return ProcessExecutionResult(exitCode: 0, stdout: paneSplitJSON, stderr: "")
            }
            return ProcessExecutionResult(exitCode: 0, stdout: #"{"ok":true}"#, stderr: "")
        }

        let dispatcher = AgentHandoffDispatcher(
            store: store,
            commandRunner: runner,
            fileOpener: { _ in true },
            clipboardWriter: { _ in true },
            executableFinder: { $0 == "herdr" ? "/usr/local/bin/herdr" : nil }
        )

        let res = try await dispatcher.dispatchToNewTerminalAgent(
            sessionId: meta.sessionId,
            kind: .codex,
            markdown: "# Codex Multi-Dir Context",
            boundDirs: ["~/codex-main", "~/codex-extra", expectedExtra2]
        )
        #expect(res.deliveryMethod == .herdrNewPane)

        let invocations = await runner.recordedInvocations()
        let splitCall = invocations.first { $0.arguments.prefix(2) == ["pane", "split"] }
        #expect(splitCall?.arguments == ["pane", "split", "--pane", "w1:p1", "--cwd", expectedMain])

        let startCall = invocations.first { $0.arguments.prefix(2) == ["agent", "start"] }
        #expect(startCall != nil)
        if let args = startCall?.arguments, let sepIdx = args.firstIndex(of: "--") {
            let forwarded = Array(args[(sepIdx + 1)...])
            #expect(forwarded == ["--add-dir", expectedExtra1, "--add-dir", expectedExtra2])
        } else {
            Issue.record("Expected `-- --add-dir ...` forwarded arguments in herdr agent start for codex, got: \(String(describing: startCall?.arguments))")
        }
    }
}
