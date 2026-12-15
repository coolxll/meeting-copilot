import Foundation

/// Loopback client + cold-start launcher used by `meeting-copilot-mcp` (CLI subcommands and stdio MCP tools)
/// to start/stop meetings and push cards into the running Meeting Copilot GUI app.
public struct LocalAppControlClient: LocalSessionControlHandling, Sendable {
    public typealias AppLauncher = @Sendable (URL) async throws -> Void
    public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public struct HealthProbeResult: Sendable, Equatable {
        public let isRunning: Bool
        public let port: UInt16
        public let agentControlEnabled: Bool
        public let mcpEnabled: Bool
    }

    public let baseDirectory: URL
    public let explicitAppPath: String?
    public let executablePath: String?
    public let defaultTimeoutSeconds: TimeInterval
    public let pollIntervalNanoseconds: UInt64
    private let launcher: AppLauncher
    private let httpTransport: HTTPTransport
    private let environment: [String: String]

    public init(
        baseDirectory: URL = SessionStore.defaultBaseDirectory(),
        explicitAppPath: String? = nil,
        executablePath: String? = CommandLine.arguments.first,
        defaultTimeoutSeconds: TimeInterval = 12.0,
        pollIntervalNanoseconds: UInt64 = 200_000_000,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        launcher: AppLauncher? = nil,
        httpTransport: HTTPTransport? = nil
    ) {
        self.baseDirectory = baseDirectory
        self.explicitAppPath = explicitAppPath
        self.executablePath = executablePath
        self.defaultTimeoutSeconds = max(0.5, defaultTimeoutSeconds)
        self.pollIntervalNanoseconds = max(10_000_000, pollIntervalNanoseconds)
        self.environment = environment
        self.launcher = launcher ?? Self.defaultLaunchApp
        self.httpTransport = httpTransport ?? Self.defaultHTTPTransport
    }

    // MARK: - Config & Token

    public func loadConfig() -> AppConfig {
        let configURL = baseDirectory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
              let decoded = try? MeetingCoding.makeDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return decoded
    }

    public func isAgentControlEnabled() -> Bool {
        loadConfig().agentControlEnabled
    }

    public func readAuthToken() -> String? {
        let tokenURL = baseDirectory.appendingPathComponent("mcp_token")
        guard let raw = try? String(contentsOf: tokenURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - App Bundle Resolution

    /// Resolves `MeetingCopilot.app` in strict priority order:
    /// 1. Explicit `--app` path or `MEETING_COPILOT_APP` env var
    /// 2. Enclosing `*.app` bundle if running from inside `*.app/Contents/Resources/bin/meeting-copilot-mcp`
    /// 3. `/Applications/MeetingCopilot.app` and `~/Applications/MeetingCopilot.app`
    /// 4. Nearest `dist/MeetingCopilot.app` relative to `executablePath`
    public static func resolveAppBundleURL(
        explicitAppPath: String?,
        executablePath: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let fm = FileManager.default

        func validAppBundle(at path: String) -> URL? {
            let expanded = (path as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return url
        }

        // 1a. Explicit --app path (fail closed if explicitly provided and invalid)
        if let explicit = explicitAppPath?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return validAppBundle(at: explicit)
        }

        // 1b. MEETING_COPILOT_APP environment variable
        if let envPath = environment["MEETING_COPILOT_APP"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            return validAppBundle(at: envPath)
        }

        // 2. Walk up from executablePath if running inside *.app/Contents/...
        if let rawExec = executablePath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExec.isEmpty {
            let execURL = URL(fileURLWithPath: (rawExec as NSString).expandingTildeInPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            var cursor = execURL.deletingLastPathComponent()
            for _ in 0..<8 {
                if cursor.pathExtension.lowercased() == "app" {
                    let infoPlist = cursor.appendingPathComponent("Contents/Info.plist")
                    let macOSDir = cursor.appendingPathComponent("Contents/MacOS")
                    if fm.fileExists(atPath: infoPlist.path) || fm.fileExists(atPath: macOSDir.path) {
                        return cursor
                    }
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }

        // 3. Standard Applications directories
        if let systemApp = validAppBundle(at: "/Applications/MeetingCopilot.app") {
            return systemApp
        }
        let userAppPath = homeDirectory.appendingPathComponent("Applications/MeetingCopilot.app").path
        if let userApp = validAppBundle(at: userAppPath) {
            return userApp
        }

        // 4. Nearest dist/MeetingCopilot.app relative to executablePath (e.g. .build/debug/meeting-copilot-mcp)
        if let rawExec = executablePath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExec.isEmpty {
            let execURL = URL(fileURLWithPath: (rawExec as NSString).expandingTildeInPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            var cursor = execURL.deletingLastPathComponent()
            for _ in 0..<6 {
                let candidate = cursor.appendingPathComponent("dist/MeetingCopilot.app")
                if let valid = validAppBundle(at: candidate.path) {
                    return valid
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }

        return nil
    }

    // MARK: - Health & Cold-Start Bootstrap

    public func probeHealth(port: UInt16? = nil, timeoutSeconds: TimeInterval = 1.5) async -> HealthProbeResult {
        let cfg = loadConfig()
        let effectivePort = port ?? cfg.mcpPort
        guard let url = URL(string: "http://127.0.0.1:\(effectivePort)/health") else {
            return HealthProbeResult(
                isRunning: false,
                port: effectivePort,
                agentControlEnabled: cfg.agentControlEnabled,
                mcpEnabled: cfg.mcpEnabled
            )
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = max(0.2, timeoutSeconds)

        do {
            let (data, response) = try await httpTransport(request)
            guard response.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true else {
                return HealthProbeResult(
                    isRunning: false,
                    port: effectivePort,
                    agentControlEnabled: cfg.agentControlEnabled,
                    mcpEnabled: cfg.mcpEnabled
                )
            }
            let liveAgentControl = (obj["agent_control"] as? Bool) ?? cfg.agentControlEnabled
            let liveMCPEnabled = (obj["mcp_enabled"] as? Bool) ?? cfg.mcpEnabled
            return HealthProbeResult(
                isRunning: true,
                port: effectivePort,
                agentControlEnabled: liveAgentControl,
                mcpEnabled: liveMCPEnabled
            )
        } catch {
            return HealthProbeResult(
                isRunning: false,
                port: effectivePort,
                agentControlEnabled: cfg.agentControlEnabled,
                mcpEnabled: cfg.mcpEnabled
            )
        }
    }

    public func ensureAppRunning(timeoutSeconds: TimeInterval? = nil) async throws -> (port: UInt16, launchedApp: Bool) {
        let cfg = loadConfig()
        guard cfg.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }

        let port = cfg.mcpPort
        let initialProbe = await probeHealth(port: port, timeoutSeconds: 1.5)
        if initialProbe.isRunning {
            return (port: port, launchedApp: false)
        }

        guard let appURL = Self.resolveAppBundleURL(
            explicitAppPath: explicitAppPath,
            executablePath: executablePath,
            environment: environment
        ) else {
            throw LocalSessionControlError.operationFailed(
                "未找到 MeetingCopilot.app。请先安装到 /Applications/MeetingCopilot.app，或通过 --app / MEETING_COPILOT_APP 指定应用包路径。"
            )
        }

        try await launcher(appURL)

        let effectiveTimeout = max(0.5, timeoutSeconds ?? defaultTimeoutSeconds)
        let deadline = Date().addingTimeInterval(effectiveTimeout)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
            let probe = await probeHealth(port: port, timeoutSeconds: 1.0)
            if probe.isRunning {
                return (port: port, launchedApp: true)
            }
        }

        // One final probe right at deadline
        let finalProbe = await probeHealth(port: port, timeoutSeconds: 1.0)
        if finalProbe.isRunning {
            return (port: port, launchedApp: true)
        }

        throw LocalSessionControlError.operationFailed(
            "已启动 MeetingCopilot.app，但等待本地控制服务 (127.0.0.1:\(port)) 就绪超时（\(Int(effectiveTimeout.rounded())) 秒）。"
        )
    }

    // MARK: - LocalSessionControlHandling

    public func startMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse {
        let sanitized = LocalSessionControlSanitizer.sanitize(request)
        let (port, launchedApp) = try await ensureAppRunning()
        let token = try requireAuthToken()
        let response: StartMeetingResponse = try await postJSON(
            port: port,
            path: "/v1/sessions/start",
            token: token,
            clientName: sanitized.clientName,
            payload: sanitized
        )
        return response.withLaunchedApp(launchedApp)
    }

    public func stopMeeting(clientName: String?) async throws -> StopMeetingResponse {
        let cfg = loadConfig()
        guard cfg.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }
        let probe = await probeHealth(port: cfg.mcpPort, timeoutSeconds: 1.5)
        guard probe.isRunning else {
            return StopMeetingResponse(
                ok: true,
                sessionId: nil,
                status: "not_running",
                transcriptMarkdownPath: nil
            )
        }
        let token = try requireAuthToken()
        struct StopBody: Encodable {
            let clientName: String?
        }
        return try await postJSON(
            port: cfg.mcpPort,
            path: "/v1/sessions/stop",
            token: token,
            clientName: clientName,
            payload: StopBody(clientName: LocalSessionControlSanitizer.sanitizeSingleLine(clientName, maxLength: LocalSessionControlSanitizer.maxClientNameChars))
        )
    }

    public func pushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse {
        let cfg = loadConfig()
        guard cfg.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }
        let sanitized = try LocalSessionControlSanitizer.sanitize(request, fallbackSource: clientName)
        let probe = await probeHealth(port: cfg.mcpPort, timeoutSeconds: 1.5)
        guard probe.isRunning else {
            throw LocalSessionControlError.noActiveSession("Meeting Copilot 未运行，当前没有活动会议可推送卡片。请先调用 start_meeting（或运行 meeting-copilot start）启动会议后再推卡。")
        }
        let token = try requireAuthToken()
        return try await postJSON(
            port: cfg.mcpPort,
            path: "/v1/cards",
            token: token,
            clientName: clientName,
            payload: sanitized
        )
    }

    public func relabelSpeakers(
        _ request: RelabelSpeakersRequest,
        clientName: String?
    ) async throws -> SpeakerRelabelResult {
        let cfg = loadConfig()
        guard cfg.agentControlEnabled else {
            throw LocalSessionControlError.controlDisabled
        }
        let probe = await probeHealth(port: cfg.mcpPort, timeoutSeconds: 1.5)
        guard probe.isRunning else {
            throw LocalSessionControlError.operationFailed("Meeting Copilot 当前未运行。")
        }
        let token = try requireAuthToken()
        return try await postJSON(
            port: cfg.mcpPort,
            path: "/v1/sessions/relabel-speakers",
            token: token,
            clientName: clientName,
            payload: request
        )
    }

    // MARK: - HTTP & Process Helpers

    private func requireAuthToken() throws -> String {
        guard let token = readAuthToken() else {
            throw LocalSessionControlError.unauthorized(
                "未读取到本地鉴权令牌（\(baseDirectory.appendingPathComponent("mcp_token").path)）。请确认 Meeting Copilot 已启动且已开启本机控制。"
            )
        }
        return token
    }

    private func postJSON<Body: Encodable, Response: Decodable>(
        port: UInt16,
        path: String,
        token: String,
        clientName: String?,
        payload: Body
    ) async throws -> Response {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw LocalSessionControlError.operationFailed("无法构造本地控制地址：127.0.0.1:\(port)\(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(15.0, defaultTimeoutSeconds)
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let cleanClient = LocalSessionControlSanitizer.sanitizeSingleLine(clientName, maxLength: LocalSessionControlSanitizer.maxClientNameChars) {
            request.setValue(cleanClient, forHTTPHeaderField: "X-Client-Name")
        }
        request.httpBody = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(payload)

        let (data, httpResponse) = try await httpTransport(request)
        if (200..<300).contains(httpResponse.statusCode) {
            return try MeetingCoding.makeDecoder().decode(Response.self, from: data)
        }

        let errorMessage = Self.extractErrorMessage(from: data) ?? "HTTP \(httpResponse.statusCode)"
        switch httpResponse.statusCode {
        case 401:
            throw LocalSessionControlError.unauthorized(errorMessage)
        case 403:
            if errorMessage.contains("Agent 控制未开启") {
                throw LocalSessionControlError.controlDisabled
            }
            throw LocalSessionControlError.unauthorized(errorMessage)
        case 400:
            throw LocalSessionControlError.invalidInput(errorMessage)
        case 409:
            throw LocalSessionControlError.conflict(errorMessage)
        default:
            throw LocalSessionControlError.operationFailed(errorMessage)
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["error"] as? String,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return message
    }

    private static func defaultLaunchApp(appURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-g", "-a", appURL.path]
            process.standardInput = FileHandle.nullDevice
            let stderrPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let errMsg = String(data: errData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit code \(proc.terminationStatus)"
                    continuation.resume(throwing: LocalSessionControlError.operationFailed("启动 \(appURL.lastPathComponent) 失败：\(errMsg)"))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: LocalSessionControlError.operationFailed("无法执行 /usr/bin/open：\(error.localizedDescription)"))
            }
        }
    }

    private static func defaultHTTPTransport(request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalSessionControlError.operationFailed("本地服务返回了非 HTTP 响应")
        }
        return (data, http)
    }
}
