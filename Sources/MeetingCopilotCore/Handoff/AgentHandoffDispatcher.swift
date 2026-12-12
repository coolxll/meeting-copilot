import Foundation
import os
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Command Execution Abstraction (No `sh -c` Interpolation)

public struct ProcessExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var succeeded: Bool {
        exitCode == 0 && !timedOut
    }
}

public protocol CommandRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async -> ProcessExecutionResult
}

/// Safe `Foundation.Process` runner using strict argument arrays (never `sh -c`) with hard timeouts.
public struct SystemCommandRunner: CommandRunning {
    public init() {}

    public func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async -> ProcessExecutionResult {
        await withCheckedContinuation { continuation in
            let workQueue = DispatchQueue(label: "com.meetingcopilot.handoff.process", qos: .userInitiated)
            workQueue.async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = FileHandle.nullDevice

                let timeoutFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
                let finishedSemaphore = DispatchSemaphore(value: 0)

                process.terminationHandler = { _ in
                    finishedSemaphore.signal()
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: ProcessExecutionResult(
                        exitCode: -1,
                        stdout: "",
                        stderr: error.localizedDescription,
                        timedOut: false
                    ))
                    return
                }

                // Drain stdout and stderr concurrently so large outputs never deadlock on pipe buffers.
                let readGroup = DispatchGroup()
                let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())

                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    outBox.withLock { $0 = data }
                    readGroup.leave()
                }

                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    errBox.withLock { $0 = data }
                    readGroup.leave()
                }

                let clampedTimeout = max(0.1, timeoutSeconds)
                let waitResult = finishedSemaphore.wait(timeout: .now() + clampedTimeout)
                if waitResult == .timedOut {
                    timeoutFlag.withLock { $0 = true }
                    if process.isRunning {
                        process.terminate()
                        if finishedSemaphore.wait(timeout: .now() + 0.5) == .timedOut && process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                            _ = finishedSemaphore.wait(timeout: .now() + 0.2)
                        }
                    }
                }

                _ = readGroup.wait(timeout: .now() + 1.0)
                let stdoutStr = String(data: outBox.withLock { $0 }, encoding: .utf8) ?? ""
                let stderrStr = String(data: errBox.withLock { $0 }, encoding: .utf8) ?? ""
                let didTimeout = timeoutFlag.withLock { $0 }
                let code: Int32 = didTimeout ? -1 : process.terminationStatus

                continuation.resume(returning: ProcessExecutionResult(
                    exitCode: code,
                    stdout: stdoutStr,
                    stderr: stderrStr,
                    timedOut: didTimeout
                ))
            }
        }
    }
}

// MARK: - Handoff Domain Types

public struct HerdrActiveAgent: Codable, Sendable, Equatable, Identifiable {
    public var id: String { paneId }
    public let paneId: String
    public let agent: String
    public let agentStatus: String
    public let cwd: String?
    public let focused: Bool
    public let terminalTitle: String?
    public let name: String?

    public init(
        paneId: String,
        agent: String,
        agentStatus: String,
        cwd: String? = nil,
        focused: Bool = false,
        terminalTitle: String? = nil,
        name: String? = nil
    ) {
        self.paneId = paneId
        self.agent = agent
        self.agentStatus = agentStatus
        self.cwd = cwd
        self.focused = focused
        self.terminalTitle = terminalTitle
        self.name = name
    }

    /// Preferred target identifier for `herdr agent prompt <target>`: live name if present, else pane ID.
    public var targetIdentifier: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return paneId
    }

    public var displayLabel: String {
        let head = name?.isEmpty == false ? "\(name!) (\(agent))" : "\(agent) [\(paneId)]"
        if let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let folder = URL(fileURLWithPath: cwd).lastPathComponent
            return "\(head) · \(folder) · \(agentStatus)"
        }
        return "\(head) · \(agentStatus)"
    }
}

public enum HandoffDeliveryMethod: String, Codable, Sendable, Equatable {
    case herdrNewPane = "herdr_new_pane"
    case herdrExistingAgent = "herdr_existing_agent"
    case terminalCommandFile = "terminal_command_file"
    case clipboardFallback = "clipboard_fallback"
    case clipboardDirect = "clipboard_direct"
}

public struct AgentHandoffResult: Sendable, Equatable {
    public let handoffId: String
    public let handoffFileURL: URL
    public let shortInstruction: String
    public let deliveryMethod: HandoffDeliveryMethod
    public let launchCommandFileURL: URL?
    public let herdrPaneId: String?
    public let userMessage: String

    public init(
        handoffId: String,
        handoffFileURL: URL,
        shortInstruction: String,
        deliveryMethod: HandoffDeliveryMethod,
        launchCommandFileURL: URL? = nil,
        herdrPaneId: String? = nil,
        userMessage: String
    ) {
        self.handoffId = handoffId
        self.handoffFileURL = handoffFileURL
        self.shortInstruction = shortInstruction
        self.deliveryMethod = deliveryMethod
        self.launchCommandFileURL = launchCommandFileURL
        self.herdrPaneId = herdrPaneId
        self.userMessage = userMessage
    }
}

// MARK: - Agent Handoff Dispatcher (Herdr → .command → Clipboard)

/// Writes self-contained Markdown handoff packets atomically under `sessions/<id>/handoffs/`
/// and delivers a single-line short instruction referencing that file via Herdr, `.command`
/// (zero AppleScript / zero TCC Automation prompt), or clipboard fallback.
public actor AgentHandoffDispatcher {
    public static let defaultProbeTimeoutSeconds: TimeInterval = 2.0
    public static let defaultCommandTimeoutSeconds: TimeInterval = 10.0
    public static let defaultAgentStartTimeoutSeconds: TimeInterval = 30.0
    public static let defaultProbeCacheTTL: TimeInterval = 30.0

    private let store: SessionStore
    private let commandRunner: any CommandRunning
    private let fileOpener: @Sendable (URL) async -> Bool
    private let clipboardWriter: @Sendable (String) async -> Bool
    private let executableFinder: @Sendable (String) -> String?
    private let nowProvider: @Sendable () -> Date
    private let probeCacheTTL: TimeInterval

    private var cachedHerdrProbe: (checkedAt: Date, binaryPath: String?)?

    public init(
        store: SessionStore,
        commandRunner: any CommandRunning = SystemCommandRunner(),
        fileOpener: (@Sendable (URL) async -> Bool)? = nil,
        clipboardWriter: (@Sendable (String) async -> Bool)? = nil,
        executableFinder: (@Sendable (String) -> String?)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        probeCacheTTL: TimeInterval = AgentHandoffDispatcher.defaultProbeCacheTTL
    ) {
        self.store = store
        self.commandRunner = commandRunner
        self.fileOpener = fileOpener ?? Self.defaultFileOpener
        self.clipboardWriter = clipboardWriter ?? Self.defaultClipboardWriter
        self.executableFinder = executableFinder ?? Self.defaultFindExecutable
        self.nowProvider = nowProvider
        self.probeCacheTTL = max(0, probeCacheTTL)
    }

    // MARK: - Pure Escaping & Instruction Helpers

    /// Expands leading tilde (`~` / `~/...`) paths after trimming whitespace.
    public static func expandPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func normalizedExpandedDirs(_ dirs: [String]) -> [String] {
        SessionMetadata.normalizePathList(dirs.map { expandPath($0) })
    }

    /// Wraps `value` in POSIX/zsh single quotes with embedded `'` escaped as `'\''`.
    public static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds the strictly single-line short instruction referencing the persisted handoff file path.
    /// Does NOT apply shell escaping here so direct argv calls (e.g. `herdr agent prompt`) receive the
    /// exact path and shell invocations apply a single layer of `shellSingleQuote(...)`.
    public static func makeShortInstruction(handoffPath: String) -> String {
        let singleLinePath = handoffPath
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        return "请先完整阅读 '\(singleLinePath)'，按其中【任务】执行。"
    }

    /// Builds a zsh command line for launching a CLI agent with the single-line short instruction.
    public static func buildCLIInvocation(
        kind: TerminalAgentKind,
        shortInstruction: String,
        boundDirs: [String] = [],
        extraArgs: [String] = []
    ) -> String {
        let quotedCmd = shellSingleQuote(shortInstruction)
        let extraDirs = Array(Self.normalizedExpandedDirs(boundDirs).dropFirst())
        var parts: [String] = []

        switch kind {
        case .agy:
            parts.append("agy")
            parts.append("-i")
            parts.append(quotedCmd)
            for dir in extraDirs {
                parts.append("--add-dir")
                parts.append(shellSingleQuote(dir))
            }
        case .claude:
            parts.append("claude")
            for dir in extraDirs {
                parts.append("--add-dir")
                parts.append(shellSingleQuote(dir))
            }
            parts.append(quotedCmd)
        case .codex:
            parts.append("codex")
            for dir in extraDirs {
                parts.append("--add-dir")
                parts.append(shellSingleQuote(dir))
            }
            parts.append(quotedCmd)
        case .gemini:
            parts.append("gemini")
            for dir in extraDirs {
                parts.append("--include-directories")
                parts.append(shellSingleQuote(dir))
            }
            parts.append("-i")
            parts.append(quotedCmd)
        }

        for arg in extraArgs {
            let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            parts.append(shellSingleQuote(trimmed))
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Herdr Discovery

    /// Probes whether `herdr` is installed and has an active server (`herdr workspace list`, 2s timeout, cached 30s).
    public func probeHerdr(forceRefresh: Bool = false) async -> String? {
        let now = nowProvider()
        if !forceRefresh, let cached = cachedHerdrProbe, now.timeIntervalSince(cached.checkedAt) < probeCacheTTL {
            return cached.binaryPath
        }
        guard let binary = executableFinder("herdr") else {
            cachedHerdrProbe = (now, nil)
            return nil
        }
        let res = await commandRunner.run(
            executable: binary,
            arguments: ["workspace", "list"],
            timeoutSeconds: Self.defaultProbeTimeoutSeconds
        )
        let available: String? = res.succeeded ? binary : nil
        cachedHerdrProbe = (now, available)
        return available
    }

    public func isHerdrAvailable(forceRefresh: Bool = false) async -> Bool {
        await probeHerdr(forceRefresh: forceRefresh) != nil
    }

    /// Queries `herdr agent list` and parses active agents from `result.agents[]`.
    public func listActiveHerdrAgents() async -> [HerdrActiveAgent] {
        guard let herdrBin = await probeHerdr() else { return [] }
        let res = await commandRunner.run(
            executable: herdrBin,
            arguments: ["agent", "list"],
            timeoutSeconds: Self.defaultProbeTimeoutSeconds
        )
        guard res.succeeded, !res.stdout.isEmpty else { return [] }
        return Self.parseHerdrAgentListJSON(res.stdout)
    }

    // MARK: - Dispatch Paths

    /// Primary `丢给 agy` flow: Herdr new pane (`agy -i ... [--add-dir ...]`) → `.command` Terminal fallback → Clipboard fallback.
    public func dispatchToAgy(
        sessionId: String,
        markdown: String,
        boundDirs: [String] = []
    ) async throws -> AgentHandoffResult {
        let normalizedDirs = Self.normalizedExpandedDirs(boundDirs)
        let (handoffId, handoffURL) = try await writeHandoffMarkdown(
            sessionId: sessionId,
            target: "agy",
            markdown: markdown
        )
        let shortCmd = Self.makeShortInstruction(handoffPath: handoffURL.path)
        let agyShellCmd = Self.buildCLIInvocation(
            kind: .agy,
            shortInstruction: shortCmd,
            boundDirs: normalizedDirs
        )

        if let herdrBin = await probeHerdr(),
           let newPaneId = await splitFocusedHerdrPane(herdrBin: herdrBin, primaryDir: normalizedDirs.first) {
            let runRes = await commandRunner.run(
                executable: herdrBin,
                arguments: ["pane", "run", newPaneId, agyShellCmd],
                timeoutSeconds: Self.defaultCommandTimeoutSeconds
            )
            if runRes.succeeded {
                _ = await commandRunner.run(
                    executable: herdrBin,
                    arguments: ["agent", "focus", newPaneId],
                    timeoutSeconds: Self.defaultProbeTimeoutSeconds
                )
                return AgentHandoffResult(
                    handoffId: handoffId,
                    handoffFileURL: handoffURL,
                    shortInstruction: shortCmd,
                    deliveryMethod: .herdrNewPane,
                    launchCommandFileURL: nil,
                    herdrPaneId: newPaneId,
                    userMessage: "已在 Herdr 新窗格（\(newPaneId)）启动 agy 并投递上下文"
                )
            }
        }

        return await fallbackToCommandScriptOrClipboard(
            sessionId: sessionId,
            handoffId: handoffId,
            handoffURL: handoffURL,
            shortInstruction: shortCmd,
            shellCommand: agyShellCmd,
            primaryDir: normalizedDirs.first,
            markdown: markdown,
            targetLabel: "agy"
        )
    }

    /// `丢给终端 Agent` (default new pane) flow:
    /// Herdr `pane split` → `agent start` + `agent prompt` (or fallback `pane run`) → `.command` → Clipboard.
    public func dispatchToNewTerminalAgent(
        sessionId: String,
        kind: TerminalAgentKind,
        markdown: String,
        boundDirs: [String] = [],
        extraArgs: [String] = []
    ) async throws -> AgentHandoffResult {
        let normalizedDirs = Self.normalizedExpandedDirs(boundDirs)
        let (handoffId, handoffURL) = try await writeHandoffMarkdown(
            sessionId: sessionId,
            target: kind.rawValue,
            markdown: markdown
        )
        let shortCmd = Self.makeShortInstruction(handoffPath: handoffURL.path)
        let cliShellCmd = Self.buildCLIInvocation(
            kind: kind,
            shortInstruction: shortCmd,
            boundDirs: normalizedDirs,
            extraArgs: extraArgs
        )

        if let herdrBin = await probeHerdr(),
           let newPaneId = await splitFocusedHerdrPane(herdrBin: herdrBin, primaryDir: normalizedDirs.first) {
            let agentName = Self.makeHerdrAgentName(kind: kind)
            var startArgs = [
                "agent", "start", agentName,
                "--kind", kind.herdrKind,
                "--pane", newPaneId,
                "--timeout", "25000"
            ]
            var effectiveExtra = extraArgs.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if kind == .agy || kind == .claude || kind == .codex {
                for extraDir in normalizedDirs.dropFirst() {
                    effectiveExtra.append("--add-dir")
                    effectiveExtra.append(extraDir)
                }
            } else if kind == .gemini {
                for extraDir in normalizedDirs.dropFirst() {
                    effectiveExtra.append("--include-directories")
                    effectiveExtra.append(extraDir)
                }
            }
            if !effectiveExtra.isEmpty {
                startArgs.append("--")
                startArgs.append(contentsOf: effectiveExtra)
            }

            let startRes = await commandRunner.run(
                executable: herdrBin,
                arguments: startArgs,
                timeoutSeconds: Self.defaultAgentStartTimeoutSeconds
            )
            if startRes.succeeded {
                let promptRes = await commandRunner.run(
                    executable: herdrBin,
                    arguments: ["agent", "prompt", agentName, shortCmd],
                    timeoutSeconds: Self.defaultCommandTimeoutSeconds
                )
                if promptRes.succeeded {
                    _ = await commandRunner.run(
                        executable: herdrBin,
                        arguments: ["agent", "focus", newPaneId],
                        timeoutSeconds: Self.defaultProbeTimeoutSeconds
                    )
                    return AgentHandoffResult(
                        handoffId: handoffId,
                        handoffFileURL: handoffURL,
                        shortInstruction: shortCmd,
                        deliveryMethod: .herdrNewPane,
                        launchCommandFileURL: nil,
                        herdrPaneId: newPaneId,
                        userMessage: "已在 Herdr 新窗格（\(newPaneId)）启动 \(kind.displayName) 并投递上下文"
                    )
                }
            } else if !startRes.timedOut {
                // Only fall back to `pane run` on the same pane if `agent start` failed immediately without timing out
                // (e.g. unsupported `--kind`). If `agent start` timed out, the agent may already be booting in `newPaneId`.
                let runRes = await commandRunner.run(
                    executable: herdrBin,
                    arguments: ["pane", "run", newPaneId, cliShellCmd],
                    timeoutSeconds: Self.defaultCommandTimeoutSeconds
                )
                if runRes.succeeded {
                    _ = await commandRunner.run(
                        executable: herdrBin,
                        arguments: ["agent", "focus", newPaneId],
                        timeoutSeconds: Self.defaultProbeTimeoutSeconds
                    )
                    return AgentHandoffResult(
                        handoffId: handoffId,
                        handoffFileURL: handoffURL,
                        shortInstruction: shortCmd,
                        deliveryMethod: .herdrNewPane,
                        launchCommandFileURL: nil,
                        herdrPaneId: newPaneId,
                        userMessage: "已在 Herdr 新窗格（\(newPaneId)）运行 \(kind.displayName) 并投递上下文"
                    )
                }
            }
        }

        return await fallbackToCommandScriptOrClipboard(
            sessionId: sessionId,
            handoffId: handoffId,
            handoffURL: handoffURL,
            shortInstruction: shortCmd,
            shellCommand: cliShellCmd,
            primaryDir: normalizedDirs.first,
            markdown: markdown,
            targetLabel: kind.displayName
        )
    }

    /// Sends the short handoff instruction to an already running Herdr agent (`name` or `pane_id`),
    /// falling back to clipboard if Herdr is unavailable or rejects the prompt.
    public func dispatchToExistingHerdrAgent(
        sessionId: String,
        target: String,
        markdown: String
    ) async throws -> AgentHandoffResult {
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let (handoffId, handoffURL) = try await writeHandoffMarkdown(
            sessionId: sessionId,
            target: "herdr_\(cleanTarget)",
            markdown: markdown
        )
        let shortCmd = Self.makeShortInstruction(handoffPath: handoffURL.path)

        if !cleanTarget.isEmpty, let herdrBin = await probeHerdr() {
            let promptRes = await commandRunner.run(
                executable: herdrBin,
                arguments: ["agent", "prompt", cleanTarget, shortCmd],
                timeoutSeconds: Self.defaultCommandTimeoutSeconds
            )
            if promptRes.succeeded {
                return AgentHandoffResult(
                    handoffId: handoffId,
                    handoffFileURL: handoffURL,
                    shortInstruction: shortCmd,
                    deliveryMethod: .herdrExistingAgent,
                    launchCommandFileURL: nil,
                    herdrPaneId: cleanTarget,
                    userMessage: "已将交接上下文投递给活跃 Herdr Agent（\(cleanTarget)）"
                )
            }
        }

        _ = await clipboardWriter(markdown)
        return AgentHandoffResult(
            handoffId: handoffId,
            handoffFileURL: handoffURL,
            shortInstruction: shortCmd,
            deliveryMethod: .clipboardFallback,
            launchCommandFileURL: nil,
            herdrPaneId: nil,
            userMessage: "Herdr 投递失败，已自动复制完整上下文到剪贴板并归档 \(handoffId)"
        )
    }

    /// `复制带上下文`: writes the handoff Markdown file atomically and copies full Markdown to clipboard.
    public func copyWithContext(
        sessionId: String,
        markdown: String,
        target: String = "clipboard"
    ) async throws -> AgentHandoffResult {
        let (handoffId, handoffURL) = try await writeHandoffMarkdown(
            sessionId: sessionId,
            target: target,
            markdown: markdown
        )
        let shortCmd = Self.makeShortInstruction(handoffPath: handoffURL.path)
        _ = await clipboardWriter(markdown)
        return AgentHandoffResult(
            handoffId: handoffId,
            handoffFileURL: handoffURL,
            shortInstruction: shortCmd,
            deliveryMethod: .clipboardDirect,
            launchCommandFileURL: nil,
            herdrPaneId: nil,
            userMessage: "已复制带上下文的交接内容到剪贴板（归档：\(handoffId)）"
        )
    }

    // MARK: - Atomic Handoff & `.command` File Writing

    private func writeHandoffMarkdown(
        sessionId: String,
        target: String,
        markdown: String
    ) async throws -> (id: String, url: URL) {
        guard SessionStore.isValidSessionId(sessionId) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }
        let sessionDir = await store.sessionDirectory(for: sessionId)
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionDir.path) else {
            throw SessionStoreError.sessionNotFound(sessionId)
        }

        let handoffsDir = await store.handoffsDirectory(for: sessionId)
        try fm.createDirectory(at: handoffsDir, withIntermediateDirectories: true)

        let ts = MeetingCoding.formatSessionPrefix(nowProvider())
        let safeTarget = Self.sanitizeTargetSlug(target)
        var candidateName = "\(ts)_\(safeTarget).md"
        var suffix = 2
        while fm.fileExists(atPath: handoffsDir.appendingPathComponent(candidateName).path) {
            candidateName = "\(ts)_\(safeTarget)-\(suffix).md"
            suffix += 1
        }

        let targetURL = handoffsDir.appendingPathComponent(candidateName)
        let tmpURL = handoffsDir.appendingPathComponent(".\(candidateName).\(UUID().uuidString).tmp")
        do {
            try Data(markdown.utf8).write(to: tmpURL, options: [.atomic])
            try fm.moveItem(at: tmpURL, to: targetURL)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
        return (candidateName, targetURL)
    }

    private func fallbackToCommandScriptOrClipboard(
        sessionId: String,
        handoffId: String,
        handoffURL: URL,
        shortInstruction: String,
        shellCommand: String,
        primaryDir: String?,
        markdown: String,
        targetLabel: String
    ) async -> AgentHandoffResult {
        if let launchURL = try? await writeLaunchCommandScript(
            sessionId: sessionId,
            primaryDir: primaryDir,
            shellCommand: shellCommand
        ) {
            let opened = await fileOpener(launchURL)
            if opened {
                return AgentHandoffResult(
                    handoffId: handoffId,
                    handoffFileURL: handoffURL,
                    shortInstruction: shortInstruction,
                    deliveryMethod: .terminalCommandFile,
                    launchCommandFileURL: launchURL,
                    herdrPaneId: nil,
                    userMessage: "Herdr 未运行，已通过 Terminal 启动 \(targetLabel)（\(launchURL.lastPathComponent)）"
                )
            }
        }

        _ = await clipboardWriter(markdown)
        return AgentHandoffResult(
            handoffId: handoffId,
            handoffFileURL: handoffURL,
            shortInstruction: shortInstruction,
            deliveryMethod: .clipboardFallback,
            launchCommandFileURL: nil,
            herdrPaneId: nil,
            userMessage: "已降级复制完整上下文到剪贴板并归档 \(handoffId)"
        )
    }

    private func writeLaunchCommandScript(
        sessionId: String,
        primaryDir: String?,
        shellCommand: String
    ) async throws -> URL {
        let handoffsDir = await store.handoffsDirectory(for: sessionId)
        let fm = FileManager.default
        try fm.createDirectory(at: handoffsDir, withIntermediateDirectories: true)

        let ts = MeetingCoding.formatSessionPrefix(nowProvider())
        var filename = "\(ts)_launch.command"
        var suffix = 2
        while fm.fileExists(atPath: handoffsDir.appendingPathComponent(filename).path) {
            filename = "\(ts)_launch-\(suffix).command"
            suffix += 1
        }

        var scriptLines: [String] = [
            "#!/bin/zsh",
            #"export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH""#
        ]
        if let rawDir = primaryDir {
            let dir = Self.expandPath(rawDir)
            if !dir.isEmpty {
                scriptLines.append("cd \(Self.shellSingleQuote(dir))")
            }
        }
        scriptLines.append(shellCommand)
        scriptLines.append("")
        let scriptText = scriptLines.joined(separator: "\n")

        let targetURL = handoffsDir.appendingPathComponent(filename)
        let tmpURL = handoffsDir.appendingPathComponent(".\(filename).\(UUID().uuidString).tmp")
        do {
            try Data(scriptText.utf8).write(to: tmpURL, options: [.atomic])
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpURL.path)
            try fm.moveItem(at: tmpURL, to: targetURL)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
        return targetURL
    }

    // MARK: - Herdr Pane Helpers & JSON Parsers

    private func splitFocusedHerdrPane(herdrBin: String, primaryDir: String?) async -> String? {
        let paneListRes = await commandRunner.run(
            executable: herdrBin,
            arguments: ["pane", "list"],
            timeoutSeconds: Self.defaultProbeTimeoutSeconds
        )
        guard paneListRes.succeeded,
              let targetPaneId = Self.parseFocusedOrFirstPaneId(from: paneListRes.stdout) else {
            return nil
        }

        var splitArgs = ["pane", "split", "--pane", targetPaneId]
        if let rawDir = primaryDir {
            let dir = Self.expandPath(rawDir)
            if !dir.isEmpty {
                splitArgs.append("--cwd")
                splitArgs.append(dir)
            }
        }

        let splitRes = await commandRunner.run(
            executable: herdrBin,
            arguments: splitArgs,
            timeoutSeconds: Self.defaultCommandTimeoutSeconds
        )
        guard splitRes.succeeded else { return nil }
        return Self.parseSplitPaneId(from: splitRes.stdout)
    }

    internal static func parseFocusedOrFirstPaneId(from jsonText: String) -> String? {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return nil
        }
        let panesArray: [JSONValue]
        if case .array(let arr) = root.objectValue?["result"]?.objectValue?["panes"] {
            panesArray = arr
        } else if case .array(let arr) = root.objectValue?["panes"] {
            panesArray = arr
        } else if case .array(let arr) = root {
            panesArray = arr
        } else {
            return nil
        }

        var firstId: String?
        for item in panesArray {
            guard let obj = item.objectValue,
                  let paneId = obj["pane_id"]?.stringValue ?? obj["id"]?.stringValue,
                  !paneId.isEmpty else {
                continue
            }
            if firstId == nil {
                firstId = paneId
            }
            if case .bool(true) = obj["focused"] {
                return paneId
            }
        }
        return firstId
    }

    internal static func parseSplitPaneId(from jsonText: String) -> String? {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = root.objectValue else {
            return nil
        }
        let candidates: [String?] = [
            obj["result"]?.objectValue?["pane"]?.objectValue?["pane_id"]?.stringValue,
            obj["result"]?.objectValue?["pane_id"]?.stringValue,
            obj["pane"]?.objectValue?["pane_id"]?.stringValue,
            obj["pane_id"]?.stringValue
        ]
        for candidate in candidates {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    internal static func parseHerdrAgentListJSON(_ jsonText: String) -> [HerdrActiveAgent] {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return []
        }

        let agentsArray: [JSONValue]
        if case .array(let arr) = root.objectValue?["result"]?.objectValue?["agents"] {
            agentsArray = arr
        } else if case .array(let arr) = root.objectValue?["agents"] {
            agentsArray = arr
        } else if case .array(let arr) = root {
            agentsArray = arr
        } else {
            return []
        }

        var out: [HerdrActiveAgent] = []
        for item in agentsArray {
            guard let obj = item.objectValue,
                  let paneId = obj["pane_id"]?.stringValue, !paneId.isEmpty else {
                continue
            }
            let agent = obj["agent"]?.stringValue ?? "agent"
            let status = obj["agent_status"]?.stringValue ?? "unknown"
            let cwd = obj["cwd"]?.stringValue
            let focused: Bool
            if case .bool(let b) = obj["focused"] {
                focused = b
            } else {
                focused = false
            }
            let title = obj["terminal_title"]?.stringValue
            let name = obj["name"]?.stringValue
            out.append(HerdrActiveAgent(
                paneId: paneId,
                agent: agent,
                agentStatus: status,
                cwd: cwd,
                focused: focused,
                terminalTitle: title,
                name: name
            ))
        }
        return out
    }

    private static func makeHerdrAgentName(kind: TerminalAgentKind) -> String {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6).lowercased()
        return "mc_\(kind.rawValue)_\(suffix)"
    }

    private static func sanitizeTargetSlug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        var out = ""
        for scalar in lowered.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty && !out.hasSuffix("_") {
                out.append("_")
            }
            if out.count >= 32 { break }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return trimmed.isEmpty ? "agent" : trimmed
    }

    // MARK: - Default Host Integrations

    public static func defaultFindExecutable(_ name: String) -> String? {
        let fm = FileManager.default
        if name.contains("/") {
            return fm.isExecutableFile(atPath: name) ? name : nil
        }

        var searchDirs: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            searchDirs.append(contentsOf: envPath.split(separator: ":").map(String.init))
        }
        let home = NSHomeDirectory()
        let standardDirs = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin"
        ]
        for dir in standardDirs where !searchDirs.contains(dir) {
            searchDirs.append(dir)
        }

        for dir in searchDirs where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static let defaultFileOpener: @Sendable (URL) async -> Bool = { url in
        #if canImport(AppKit)
        return await MainActor.run {
            NSWorkspace.shared.open(url)
        }
        #else
        return false
        #endif
    }

    private static let defaultClipboardWriter: @Sendable (String) async -> Bool = { text in
        #if canImport(AppKit)
        return await MainActor.run {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        #else
        return false
        #endif
    }
}
