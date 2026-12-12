import Foundation
import os

// MARK: - Local CLI Errors

public enum LocalCLIBackendError: Error, LocalizedError, Sendable, Equatable {
    case binaryNotFound(TerminalAgentKind)
    case executionFailed(TerminalAgentKind, Int32, String)
    case emptyOutput(TerminalAgentKind)
    case timedOut(TerminalAgentKind, TimeInterval)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let agent):
            return "未找到本地 CLI 可执行文件：\(agent.displayName)（\(agent.cliBinary)）"
        case .executionFailed(let agent, let exitCode, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "\(agent.displayName) 执行失败（退出码 \(exitCode)）"
            }
            let snippet = detail.count > 400 ? String(detail.prefix(400)) + "…" : detail
            return "\(agent.displayName) 执行失败（退出码 \(exitCode)）：\(snippet)"
        case .emptyOutput(let agent):
            return "\(agent.displayName) 返回了空输出"
        case .timedOut(let agent, let timeout):
            return "\(agent.displayName) 执行超时（\(Int(timeout.rounded())) 秒）"
        case .cancelled:
            return "本地 CLI 请求已取消"
        }
    }
}

public enum LocalCLIRunnerError: Error, LocalizedError, Sendable, Equatable {
    case timedOut(TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let timeout):
            return "本地命令执行超时（\(Int(timeout.rounded())) 秒）"
        }
    }
}

// MARK: - Injectable Command Runner Protocol

public struct LocalCLICommandOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol LocalCLICommandRunning: Sendable {
    func resolveExecutable(binaryName: String) -> String?
    func run(
        executablePath: String,
        arguments: [String],
        stdinText: String,
        workingDirectory: URL,
        timeoutSeconds: TimeInterval
    ) async throws -> LocalCLICommandOutput
}

// MARK: - System Process Runner (No /bin/sh -c)

public struct SystemLocalCLICommandRunner: LocalCLICommandRunning {
    private let homeDirectoryOverride: String?
    private let environmentPathOverride: String?

    public init(
        homeDirectory: String? = nil,
        environmentPath: String? = nil
    ) {
        self.homeDirectoryOverride = homeDirectory
        self.environmentPathOverride = environmentPath
    }

    public func resolveExecutable(binaryName: String) -> String? {
        let trimmed = binaryName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fm = FileManager.default
        if trimmed.contains("/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return Self.isExecutableRegularFile(atPath: expanded, fileManager: fm) ? expanded : nil
        }

        let searchPaths = Self.augmentedSearchPaths(
            environmentPath: environmentPathOverride ?? ProcessInfo.processInfo.environment["PATH"],
            homeDirectory: homeDirectoryOverride ?? NSHomeDirectory(),
            fileManager: fm
        )
        for dir in searchPaths where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(trimmed).path
            if Self.isExecutableRegularFile(atPath: candidate, fileManager: fm) {
                return candidate
            }
        }
        return nil
    }

    public static func augmentedSearchPaths(
        environmentPath: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []

        func appendUnique(_ dir: String) {
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }

        let rawEnvDirs = (environmentPath ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }

        for dir in rawEnvDirs where dir != "/usr/bin" && dir != "/bin" {
            appendUnique(dir)
        }

        appendUnique("\(homeDirectory)/.local/bin")
        appendUnique("/opt/homebrew/bin")
        appendUnique("/usr/local/bin")

        let nvmNodeRoot = "\(homeDirectory)/.nvm/versions/node"
        if let versions = try? fileManager.contentsOfDirectory(atPath: nvmNodeRoot) {
            let sortedVersions = versions.sorted(by: compareVersionDescending)
            for version in sortedVersions {
                let binPath = "\(nvmNodeRoot)/\(version)/bin"
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: binPath, isDirectory: &isDir), isDir.boolValue {
                    appendUnique(binPath)
                }
            }
        }

        appendUnique("/usr/bin")
        appendUnique("/bin")

        return result
    }

    internal static func compareVersionDescending(_ lhs: String, _ rhs: String) -> Bool {
        let lParts = semverComponents(lhs)
        let rParts = semverComponents(rhs)
        let count = max(lParts.count, rParts.count)
        for index in 0..<count {
            let lVal = index < lParts.count ? lParts[index] : 0
            let rVal = index < rParts.count ? rParts[index] : 0
            if lVal != rVal {
                return lVal > rVal
            }
        }
        return lhs.localizedStandardCompare(rhs) == .orderedDescending
    }

    private static func semverComponents(_ raw: String) -> [Int] {
        let trimmed: String
        if raw.hasPrefix("v") || raw.hasPrefix("V") {
            trimmed = String(raw.dropFirst())
        } else {
            trimmed = raw
        }
        let core = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
        return core.split(separator: ".").compactMap { Int($0) }
    }

    private static func isExecutableRegularFile(atPath path: String, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return fileManager.isExecutableFile(atPath: path)
    }

    public func run(
        executablePath: String,
        arguments: [String],
        stdinText: String,
        workingDirectory: URL,
        timeoutSeconds: TimeInterval
    ) async throws -> LocalCLICommandOutput {
        try Task.checkCancellation()

        let clampedTimeout = timeoutSeconds.isNaN ? 120 : max(0.1, timeoutSeconds)
        var environment = ProcessInfo.processInfo.environment
        let searchPaths = Self.augmentedSearchPaths(
            environmentPath: environmentPathOverride ?? environment["PATH"],
            homeDirectory: homeDirectoryOverride ?? NSHomeDirectory()
        )
        environment["PATH"] = searchPaths.joined(separator: ":")

        let control = ProcessRunControl()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                control.start(
                    continuation: continuation,
                    executablePath: executablePath,
                    arguments: arguments,
                    stdinText: stdinText,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    timeoutSeconds: clampedTimeout
                )
            }
        } onCancel: {
            control.cancel()
        }
    }
}

private final class ProcessRunControl: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var continuation: CheckedContinuation<LocalCLICommandOutput, Error>?
        var process: Process?
        var timeoutTask: Task<Void, Never>?
        var didCancel: Bool = false
        var didTimeout: Bool = false
        var didFinish: Bool = false
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func start(
        continuation: CheckedContinuation<LocalCLICommandOutput, Error>,
        executablePath: String,
        arguments: [String],
        stdinText: String,
        workingDirectory: URL,
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) {
        let alreadyCancelled: Bool = lock.withLock { state in
            if state.didCancel {
                return true
            }
            state.continuation = continuation
            return false
        }
        if alreadyCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let readGroup = DispatchGroup()
        let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        readGroup.enter()
        readGroup.enter()

        process.terminationHandler = { terminatedProcess in
            let exitCode = terminatedProcess.terminationStatus
            let flags = self.markFinished()
            if flags.didCancel {
                self.resumeOnce(with: .failure(CancellationError()))
                return
            }
            if flags.didTimeout {
                self.resumeOnce(with: .failure(LocalCLIRunnerError.timedOut(timeoutSeconds)))
                return
            }
            DispatchQueue.global(qos: .utility).async {
                _ = readGroup.wait(timeout: .now() + 3.0)
                let latestFlags = self.currentFlags()
                if latestFlags.didCancel {
                    self.resumeOnce(with: .failure(CancellationError()))
                } else if latestFlags.didTimeout {
                    self.resumeOnce(with: .failure(LocalCLIRunnerError.timedOut(timeoutSeconds)))
                } else {
                    let stdout = String(data: outBox.withLock { $0 }, encoding: .utf8) ?? ""
                    let stderr = String(data: errBox.withLock { $0 }, encoding: .utf8) ?? ""
                    self.resumeOnce(with: .success(LocalCLICommandOutput(
                        exitCode: exitCode,
                        stdout: stdout,
                        stderr: stderr
                    )))
                }
            }
        }

        do {
            try process.run()
        } catch {
            readGroup.leave()
            readGroup.leave()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            _ = markFinished()
            resumeOnce(with: .failure(error))
            return
        }

        let stdoutReadHandle = stdoutPipe.fileHandleForReading
        let stderrReadHandle = stderrPipe.fileHandleForReading
        let stdinWriteHandle = stdinPipe.fileHandleForWriting

        DispatchQueue.global(qos: .utility).async {
            defer {
                try? stdoutReadHandle.close()
                readGroup.leave()
            }
            let data = (try? stdoutReadHandle.readToEnd()) ?? Data()
            outBox.withLock { $0 = data }
        }

        DispatchQueue.global(qos: .utility).async {
            defer {
                try? stderrReadHandle.close()
                readGroup.leave()
            }
            let data = (try? stderrReadHandle.readToEnd()) ?? Data()
            errBox.withLock { $0 = data }
        }

        let stdinData = Data(stdinText.utf8)
        _ = fcntl(stdinWriteHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { try? stdinWriteHandle.close() }
            if !stdinData.isEmpty {
                try? stdinWriteHandle.write(contentsOf: stdinData)
            }
        }

        let postStartStatus: (shouldKillForCancel: Bool, shouldScheduleTimeout: Bool) = lock.withLock { state in
            if state.didFinish {
                return (false, false)
            }
            state.process = process
            if state.didCancel {
                return (true, false)
            }
            return (false, true)
        }

        if postStartStatus.shouldKillForCancel {
            terminateTrackedProcess(fallbackError: CancellationError())
        } else if postStartStatus.shouldScheduleTimeout {
            let timeoutTask = Task.detached(priority: .utility) { [weak self] in
                let nanos = UInt64(min(timeoutSeconds, 86_400) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.handleTimeout(timeoutSeconds: timeoutSeconds)
            }
            let cancelNewlyCreated: Bool = lock.withLock { state in
                if state.didFinish || state.didCancel {
                    return true
                }
                state.timeoutTask = timeoutTask
                return false
            }
            if cancelNewlyCreated {
                timeoutTask.cancel()
            }
        }
    }

    func cancel() {
        let result: (hasActiveProcess: Bool, timeoutTask: Task<Void, Never>?) = lock.withLock { state in
            state.didCancel = true
            let task = state.timeoutTask
            state.timeoutTask = nil
            return (!state.didFinish && state.process != nil, task)
        }
        result.timeoutTask?.cancel()
        if result.hasActiveProcess {
            DispatchQueue.global(qos: .utility).async {
                self.terminateTrackedProcess(fallbackError: CancellationError())
            }
        }
    }

    private func handleTimeout(timeoutSeconds: TimeInterval) {
        let hasActiveProcess: Bool = lock.withLock { state in
            guard !state.didFinish && !state.didCancel else { return false }
            state.didTimeout = true
            state.timeoutTask = nil
            return state.process != nil
        }
        if hasActiveProcess {
            terminateTrackedProcess(fallbackError: LocalCLIRunnerError.timedOut(timeoutSeconds))
        }
    }

    private func terminateTrackedProcess(fallbackError: any Error & Sendable) {
        let pid: pid_t? = lock.withLock { state in
            guard !state.didFinish, let proc = state.process, proc.isRunning else {
                return nil
            }
            let pid = proc.processIdentifier
            proc.terminate()
            return pid > 0 ? pid : nil
        }

        guard let pid else {
            resumeOnce(with: .failure(fallbackError))
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            let shouldForceKill: Bool = self.lock.withLock { state in
                guard !state.didFinish, let proc = state.process, proc.isRunning else {
                    return false
                }
                return proc.processIdentifier == pid
            }
            if shouldForceKill {
                kill(pid, SIGKILL)
            }
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
            self.resumeOnce(with: .failure(fallbackError))
        }
    }

    private func markFinished() -> (didCancel: Bool, didTimeout: Bool) {
        let result: (didCancel: Bool, didTimeout: Bool, timeoutTask: Task<Void, Never>?) = lock.withLock { state in
            state.didFinish = true
            let task = state.timeoutTask
            state.timeoutTask = nil
            state.process = nil
            return (state.didCancel, state.didTimeout, task)
        }
        result.timeoutTask?.cancel()
        return (result.didCancel, result.didTimeout)
    }

    private func currentFlags() -> (didCancel: Bool, didTimeout: Bool) {
        lock.withLock { ($0.didCancel, $0.didTimeout) }
    }

    private func resumeOnce(with result: Result<LocalCLICommandOutput, Error>) {
        let continuation: CheckedContinuation<LocalCLICommandOutput, Error>? = lock.withLock { state in
            let existing = state.continuation
            state.continuation = nil
            return existing
        }
        continuation?.resume(with: result)
    }
}

// MARK: - In-Flight Request Cancellation Tracker

private final class LocalCLIRequestTracker: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var inFlight: [String: Task<Void, Never>] = [:]
        var cancelledIds: Set<String> = []
        var completedIds: Set<String> = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func register(_ requestId: String, task: Task<Void, Never>) {
        let shouldCancelImmediately: Bool = lock.withLock { state in
            if state.cancelledIds.remove(requestId) != nil {
                return true
            }
            if state.completedIds.remove(requestId) != nil {
                return false
            }
            state.inFlight[requestId] = task
            return false
        }
        if shouldCancelImmediately {
            task.cancel()
        }
    }

    func finish(_ requestId: String) {
        lock.withLock { state in
            if state.inFlight.removeValue(forKey: requestId) == nil {
                state.completedIds.insert(requestId)
                if state.completedIds.count > 256, let evicted = state.completedIds.first {
                    state.completedIds.remove(evicted)
                }
            }
        }
    }

    func cancel(_ requestId: String) {
        let task: Task<Void, Never>? = lock.withLock { state in
            if let existing = state.inFlight.removeValue(forKey: requestId) {
                return existing
            }
            state.cancelledIds.insert(requestId)
            if state.cancelledIds.count > 256, let evicted = state.cancelledIds.first {
                state.cancelledIds.remove(evicted)
            }
            return nil
        }
        task?.cancel()
    }

    func isCancelled(_ requestId: String) -> Bool {
        lock.withLock { $0.cancelledIds.contains(requestId) }
    }
}

// MARK: - Native Local CLI Copilot Backend

public struct LocalCLICopilotBackend: SidebarInsightBackend, CopilotBackend, Sendable {
    public let agent: TerminalAgentKind
    public let model: String?
    public let timeoutSeconds: TimeInterval
    private let runner: any LocalCLICommandRunning
    private let tracker: LocalCLIRequestTracker

    public init(
        agent: TerminalAgentKind = .codex,
        model: String? = nil,
        timeoutSeconds: TimeInterval = 120,
        runner: any LocalCLICommandRunning = SystemLocalCLICommandRunner()
    ) {
        self.agent = agent
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmedModel?.isEmpty == false) ? trimmedModel : nil
        let safeTimeout = timeoutSeconds.isNaN ? 120 : timeoutSeconds
        self.timeoutSeconds = min(600, max(1, safeTimeout))
        self.runner = runner
        self.tracker = LocalCLIRequestTracker()
    }

    public static func buildCommand(
        agent: TerminalAgentKind,
        model: String?,
        outputFilePath: String?
    ) -> [String] {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel: String? = (trimmedModel?.isEmpty == false) ? trimmedModel : nil
        let trimmedOutput = outputFilePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOutputPath: String? = (trimmedOutput?.isEmpty == false) ? trimmedOutput : nil

        switch agent {
        case .codex:
            var args = ["exec", "-s", "read-only", "--ephemeral", "--color", "never", "--skip-git-repo-check"]
            if let cleanOutputPath {
                args += ["-o", cleanOutputPath]
            }
            if let cleanModel {
                args += ["-m", cleanModel]
            }
            args.append("-")
            return args

        case .claude:
            var args = [
                "-p",
                "--tools", "",
                "--no-session-persistence",
                "--output-format", "text",
                "--permission-mode", "plan",
                "--disable-slash-commands"
            ]
            if let cleanModel {
                args += ["--model", cleanModel]
            }
            return args

        case .gemini:
            var args = [
                "-p", "请严格按标准输入中的指令与素材回答，不要修改任何文件。",
                "--approval-mode", "plan"
            ]
            if let cleanModel {
                args += ["-m", cleanModel]
            }
            return args

        case .agy:
            var args = [
                "-p",
                "--mode", "plan",
                "--disable-slash-commands",
                "--output-format", "text"
            ]
            if let cleanModel {
                args += ["--model", cleanModel]
            }
            return args
        }
    }

    public func isAvailable() -> Bool {
        runner.resolveExecutable(binaryName: agent.cliBinary) != nil
    }

    public func checkVersion() async throws -> String {
        if Task.isCancelled {
            throw LocalCLIBackendError.cancelled
        }
        guard let executablePath = runner.resolveExecutable(binaryName: agent.cliBinary) else {
            throw LocalCLIBackendError.binaryNotFound(agent)
        }

        let output = try await runCLI(
            executablePath: executablePath,
            arguments: ["--version"],
            stdinText: "",
            workingDirectory: FileManager.default.temporaryDirectory,
            timeoutSeconds: 10
        )

        guard output.exitCode == 0 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? output.stdout
                : output.stderr
            throw LocalCLIBackendError.executionFailed(agent, output.exitCode, detail)
        }

        let primary = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? output.stderr
            : output.stdout
        let firstLine = primary
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard !firstLine.isEmpty else {
            throw LocalCLIBackendError.emptyOutput(agent)
        }
        return "\(firstLine) (\(executablePath))"
    }

    public func executePrompt(
        systemPrompt: String?,
        userPrompt: String,
        modelOverride: String? = nil
    ) async throws -> String {
        if Task.isCancelled {
            throw LocalCLIBackendError.cancelled
        }
        guard let executablePath = runner.resolveExecutable(binaryName: agent.cliBinary) else {
            throw LocalCLIBackendError.binaryNotFound(agent)
        }

        let effectiveModel: String? = {
            if let override = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
                return override
            }
            return model
        }()

        let workingDirectory = FileManager.default.temporaryDirectory
        let codexOutputURL: URL? = agent == .codex
            ? workingDirectory.appendingPathComponent("mc-codex-out-\(UUID().uuidString).txt")
            : nil
        defer {
            if let codexOutputURL {
                try? FileManager.default.removeItem(at: codexOutputURL)
            }
        }

        let arguments = Self.buildCommand(
            agent: agent,
            model: effectiveModel,
            outputFilePath: codexOutputURL?.path
        )

        let trimmedSystem = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let combinedPrompt: String
        if !trimmedSystem.isEmpty {
            combinedPrompt = "【系统指令】\n\(trimmedSystem)\n\n【输入内容】\n\(userPrompt)"
        } else {
            combinedPrompt = userPrompt
        }

        let output = try await runCLI(
            executablePath: executablePath,
            arguments: arguments,
            stdinText: combinedPrompt,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )

        guard output.exitCode == 0 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? output.stdout
                : output.stderr
            throw LocalCLIBackendError.executionFailed(agent, output.exitCode, detail)
        }

        var rawText = output.stdout
        if let codexOutputURL,
           let fileContent = try? String(contentsOf: codexOutputURL, encoding: .utf8) {
            let trimmedFile = fileContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFile.isEmpty {
                rawText = trimmedFile
            }
        }

        let finalText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalText.isEmpty else {
            throw LocalCLIBackendError.emptyOutput(agent)
        }
        return finalText
    }

    // MARK: - SidebarInsightBackend Conformance

    public func evaluateInsights(
        lane: SidebarInsightLane,
        prompt: String,
        systemPrompt: String?,
        modelOverride: String?,
        sessionId: String?
    ) async throws -> String {
        try await executePrompt(
            systemPrompt: systemPrompt,
            userPrompt: prompt,
            modelOverride: modelOverride
        )
    }

    // MARK: - CopilotBackend Conformance

    public func sendDelta(
        sessionId: String,
        threadCursor: CopilotThreadCursor?,
        prompt: String,
        providers: [CopilotProviderID]
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        var cursors: [CopilotProviderID: CopilotThreadCursor] = [:]
        if let threadCursor {
            cursors[threadCursor.provider] = threadCursor
        }
        let effectiveProviders = providers.isEmpty ? [CopilotProviderID.localCLI] : providers
        return sendRequest(
            requestId: "cli_\(sessionId)_\(UUID().uuidString.prefix(8))",
            providers: effectiveProviders,
            prompt: prompt,
            cursors: cursors,
            attachment: nil
        )
    }

    public func sendRequest(
        requestId: String,
        providers: [CopilotProviderID],
        prompt: String,
        cursors: [CopilotProviderID: CopilotThreadCursor],
        attachment: CopilotAttachment?
    ) -> AsyncThrowingStream<CopilotStreamEvent, Error> {
        let reqId = requestId.isEmpty ? "cli_\(UUID().uuidString.prefix(8))" : requestId
        let targetProviders = providers.isEmpty ? [CopilotProviderID.localCLI] : providers

        let userContent: String
        if let attachment, let attachmentText = attachment.decodedUTF8Text, !attachmentText.isEmpty {
            userContent = prompt + "\n\n【附件：\(attachment.name)】\n\(attachmentText)"
        } else {
            userContent = prompt
        }

        let backend = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                defer { backend.tracker.finish(reqId) }
                if backend.tracker.isCancelled(reqId) || Task.isCancelled {
                    continuation.finish()
                    return
                }
                for provider in targetProviders {
                    continuation.yield(.started(provider: provider, externalUrl: nil))
                }
                do {
                    let response = try await backend.executePrompt(
                        systemPrompt: nil,
                        userPrompt: userContent,
                        modelOverride: nil
                    )
                    guard !Task.isCancelled else {
                        continuation.finish()
                        return
                    }
                    for provider in targetProviders {
                        let existing = cursors[provider]
                        let cursor = CopilotThreadCursor(
                            provider: provider,
                            conversationId: existing?.conversationId
                                ?? "local-cli-\(backend.agent.rawValue)-\(UUID().uuidString.prefix(8))",
                            parentMessageId: existing?.parentMessageId,
                            responseId: reqId,
                            choiceId: existing?.choiceId,
                            externalUrl: nil
                        )
                        continuation.yield(.completed(
                            provider: provider,
                            fullText: response,
                            cursor: cursor,
                            externalUrl: nil
                        ))
                    }
                    continuation.finish()
                } catch {
                    if error is CancellationError
                        || Task.isCancelled
                        || (error as? LocalCLIBackendError) == .cancelled {
                        continuation.finish()
                    } else {
                        let message = error.localizedDescription
                        for provider in targetProviders {
                            continuation.yield(.failed(provider: provider, message: message))
                        }
                        continuation.finish()
                    }
                }
            }

            backend.tracker.register(reqId, task: task)
            continuation.onTermination = { @Sendable termination in
                if case .cancelled = termination {
                    task.cancel()
                    backend.tracker.cancel(reqId)
                }
            }
        }
    }

    public func cancelRequest(_ requestId: String) async {
        tracker.cancel(requestId)
    }

    // MARK: - Internal Helpers

    private func runCLI(
        executablePath: String,
        arguments: [String],
        stdinText: String,
        workingDirectory: URL,
        timeoutSeconds: TimeInterval
    ) async throws -> LocalCLICommandOutput {
        do {
            return try await runner.run(
                executablePath: executablePath,
                arguments: arguments,
                stdinText: stdinText,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds
            )
        } catch let err as LocalCLIBackendError {
            throw err
        } catch is CancellationError {
            throw LocalCLIBackendError.cancelled
        } catch LocalCLIRunnerError.timedOut(let seconds) {
            throw LocalCLIBackendError.timedOut(agent, seconds)
        } catch {
            throw LocalCLIBackendError.executionFailed(agent, -1, error.localizedDescription)
        }
    }
}
