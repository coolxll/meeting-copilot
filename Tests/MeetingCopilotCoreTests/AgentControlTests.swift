import Foundation
import Testing
@testable import MeetingCopilotCore

private actor MockSessionControlHandler: LocalSessionControlHandling {
    var startedRequests: [StartMeetingRequest] = []
    var stopCount: Int = 0
    var lastStopClient: String?
    var pushedCards: [(PushCardRequest, String?)] = []
    var activeSessionId: String? = nil
    var nextStartAlreadyRecording: Bool = false

    func startMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse {
        startedRequests.append(request)
        let sid = activeSessionId ?? "20261215-050000_mock01"
        activeSessionId = sid
        return StartMeetingResponse(
            ok: true,
            sessionId: sid,
            title: request.title ?? "Untitled",
            status: "recording",
            recordingMode: (request.mode ?? .dual).rawValue,
            scenario: (request.scenario ?? .techReview).rawValue,
            sidebarPaused: request.pauseBuiltinSidebar ?? false,
            aiEgressDisabled: request.aiEgressDisabled ?? false,
            transcriptMarkdownPath: "/tmp/\(sid)/transcript.md",
            boundDirs: request.boundDirs ?? [],
            alreadyRecording: nextStartAlreadyRecording,
            launchedApp: nil
        )
    }

    func stopMeeting(clientName: String?) async throws -> StopMeetingResponse {
        stopCount += 1
        lastStopClient = clientName
        let sid = activeSessionId
        activeSessionId = nil
        return StopMeetingResponse(
            ok: true,
            sessionId: sid,
            status: "ended",
            transcriptMarkdownPath: sid.map { "/tmp/\($0)/transcript.md" }
        )
    }

    func pushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse {
        guard let sid = activeSessionId else {
            throw LocalSessionControlError.noActiveSession("当前没有活动会议，无法推送卡片")
        }
        pushedCards.append((request, clientName))
        return PushCardResponse(ok: true, cardId: "card_mock_\(pushedCards.count)", sessionId: sid)
    }

    func setActiveSession(_ sid: String?) {
        activeSessionId = sid
    }

    func snapshot() -> (starts: [StartMeetingRequest], stops: Int, lastStopClient: String?, cards: [(PushCardRequest, String?)]) {
        (startedRequests, stopCount, lastStopClient, pushedCards)
    }
}

@Suite("AgentControl")
struct AgentControlTests {
    private func callJSONRPC(handler: MCPProtocolHandler, payload: String) async throws -> JSONRPCResponse? {
        guard let data = await handler.handleMessage(Data(payload.utf8)) else {
            return nil
        }
        return try JSONDecoder().decode(JSONRPCResponse.self, from: data)
    }

    // MARK: - 1. AppConfig Backwards-Compatible Default & Round-Trip

    @Test("AppConfig defaults agentControlEnabled to false and round-trips cleanly")
    func appConfigAgentControlDefaultAndCodable() throws {
        let defaults = AppConfig()
        #expect(defaults.agentControlEnabled == false)

        // Legacy JSON missing agentControlEnabled must decode fail-closed as false
        let legacyJSON = #"{"mcpPort":47821,"mcpEnabled":true}"#
        let decodedLegacy = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.agentControlEnabled == false)
        #expect(decodedLegacy.mcpEnabled == true)

        var enabled = AppConfig()
        enabled.agentControlEnabled = true
        let encoded = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(enabled)
        let roundTripped = try MeetingCoding.makeDecoder().decode(AppConfig.self, from: encoded)
        #expect(roundTripped.agentControlEnabled == true)
    }

    // MARK: - 2. LocalHTTPMCPServer Auth, Fail-Closed Gate, Validation & Audit

    @Test("LocalHTTPMCPServer enforces auth, fail-closed 403, input validation, and privacy-safe audit")
    func httpControlEndpointsAuthValidationAndAudit() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ctrl-http-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let auditStore = MCPAccessAuditStore(baseDirectory: baseDir)
        let mcpHandler = MCPProtocolHandler(store: store, auditStore: auditStore)
        let mockControl = MockSessionControlHandler()
        let token = "secret-agent-control-token-0123456789"
        let port = UInt16.random(in: 49200...55900)

        let server = LocalHTTPMCPServer(
            port: port,
            handler: mcpHandler,
            authToken: token,
            auditStore: auditStore,
            controlHandler: mockControl,
            mcpEnabled: true,
            agentControlEnabled: false
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.finishTasksAndInvalidate() }

        // 1. /health when disabled reports readonly:true
        let (healthDisabledData, healthDisabledResp) = try await urlSession.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        #expect((healthDisabledResp as? HTTPURLResponse)?.statusCode == 200)
        let healthDisabledStr = String(data: healthDisabledData, encoding: .utf8) ?? ""
        #expect(healthDisabledStr.contains("\"readonly\":true"))
        #expect(!healthDisabledStr.contains("\"agent_control\":true"))

        // 2. Missing bearer token on /v1/sessions/start -> 401
        var unauthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/sessions/start")!)
        unauthReq.httpMethod = "POST"
        unauthReq.httpBody = Data("{}".utf8)
        let (_, unauthResp) = try await urlSession.data(for: unauthReq)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        // 3. Valid token but agentControlEnabled == false -> 403 fail-closed
        var disabledReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/sessions/start")!)
        disabledReq.httpMethod = "POST"
        disabledReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        disabledReq.setValue("agy-test", forHTTPHeaderField: "X-Client-Name")
        disabledReq.httpBody = Data(#"{"title":"Should Be Blocked"}"#.utf8)
        let (disabledData, disabledResp) = try await urlSession.data(for: disabledReq)
        #expect((disabledResp as? HTTPURLResponse)?.statusCode == 403)
        let disabledBody = String(data: disabledData, encoding: .utf8) ?? ""
        #expect(disabledBody.contains("工作区与 Agent"))

        // 4. Enable agentControlEnabled dynamically (and disable /mcp to test independent gating!)
        await server.updateCapabilities(mcpEnabled: false, agentControlEnabled: true)

        let (healthEnabledData, _) = try await urlSession.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        let healthEnabledStr = String(data: healthEnabledData, encoding: .utf8) ?? ""
        #expect(healthEnabledStr.contains("\"agent_control\":true"))
        #expect(healthEnabledStr.contains("\"readonly\":false"))
        #expect(healthEnabledStr.contains("\"mcp_enabled\":false"))

        // /mcp must now be 403 when mcpEnabled == false
        var mcpReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        mcpReq.httpMethod = "POST"
        mcpReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        mcpReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let (_, mcpResp) = try await urlSession.data(for: mcpReq)
        #expect((mcpResp as? HTTPURLResponse)?.statusCode == 403)

        // 5. POST /v1/sessions/start succeeds and sanitizes long title + control chars
        let longTitle = String(repeating: "A", count: 160) + "\u{0007}\nExtra"
        var startReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/sessions/start")!)
        startReq.httpMethod = "POST"
        startReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        startReq.setValue("agy-cli", forHTTPHeaderField: "X-Client-Name")
        startReq.httpBody = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(
            StartMeetingRequest(
                title: longTitle,
                mode: .dual,
                scenario: .techReview,
                boundDirs: ["/tmp/repo-a"],
                steeringAnchors: ["检查事务锁"],
                pauseBuiltinSidebar: true,
                aiEgressDisabled: false,
                background: true
            )
        )
        let (startData, startResp) = try await urlSession.data(for: startReq)
        #expect((startResp as? HTTPURLResponse)?.statusCode == 200)
        let started = try MeetingCoding.makeDecoder().decode(StartMeetingResponse.self, from: startData)
        #expect(started.ok == true)
        #expect(started.title.count == LocalSessionControlSanitizer.maxTitleChars)
        #expect(!started.title.contains("\n"))
        #expect(started.sidebarPaused == true)

        // 6. POST /v1/cards rejects invalid URL scheme (javascript:) with 400
        var badURLCardReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/cards")!)
        badURLCardReq.httpMethod = "POST"
        badURLCardReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        badURLCardReq.httpBody = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(
            PushCardRequest(
                kind: .caution,
                title: "XSS Test",
                body: "Body text",
                externalUrl: "javascript:alert(1)"
            )
        )
        let (_, badURLResp) = try await urlSession.data(for: badURLCardReq)
        #expect((badURLResp as? HTTPURLResponse)?.statusCode == 400)

        // 7. POST /v1/cards succeeds with valid obsidian:// URL and caps body <= 4000 chars
        let secretBodyMarker = "SUPER_SECRET_CARD_BODY_NEVER_IN_AUDIT_998877"
        let hugeBody = secretBodyMarker + "\n" + String(repeating: "B", count: 4500)
        var cardReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/cards")!)
        cardReq.httpMethod = "POST"
        cardReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        cardReq.setValue("claude-agent", forHTTPHeaderField: "X-Client-Name")
        cardReq.httpBody = try MeetingCoding.makeEncoder(prettyPrinted: false).encode(
            PushCardRequest(
                kind: .caution,
                title: "并发写锁\u{0000}风险",
                body: hugeBody,
                priority: .p0,
                externalUrl: "obsidian://open?vault=Notes&file=Arch",
                source: "claude",
                flashNotch: true
            )
        )
        let (cardData, cardResp) = try await urlSession.data(for: cardReq)
        #expect((cardResp as? HTTPURLResponse)?.statusCode == 200)
        let cardResult = try MeetingCoding.makeDecoder().decode(PushCardResponse.self, from: cardData)
        #expect(cardResult.ok == true)
        #expect(cardResult.sessionId == started.sessionId)

        let snapAfterCard = await mockControl.snapshot()
        #expect(snapAfterCard.cards.count == 1)
        #expect(snapAfterCard.cards[0].0.body.count == LocalSessionControlSanitizer.maxCardBodyChars)
        #expect(!snapAfterCard.cards[0].0.title.contains("\u{0000}"))
        #expect(snapAfterCard.cards[0].0.externalUrl == "obsidian://open?vault=Notes&file=Arch")

        // 8. POST /v1/sessions/stop succeeds
        var stopReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/sessions/stop")!)
        stopReq.httpMethod = "POST"
        stopReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        stopReq.setValue("agy-cli", forHTTPHeaderField: "X-Client-Name")
        let (stopData, stopResp) = try await urlSession.data(for: stopReq)
        #expect((stopResp as? HTTPURLResponse)?.statusCode == 200)
        let stopped = try MeetingCoding.makeDecoder().decode(StopMeetingResponse.self, from: stopData)
        #expect(stopped.ok == true)
        #expect(stopped.status == "ended")
        #expect(stopped.sessionId == started.sessionId)

        // 9. Audit log contains start_meeting (blocked + ok), push_card (error + ok), stop_meeting (ok)
        //    and leaks ZERO card body or title content!
        let entries = await auditStore.recent(limit: 20)
        let hasStartBlocked = entries.contains { entry in
            entry.toolName == "start_meeting" && entry.status == "blocked"
        }
        let hasStartOK = entries.contains { entry in
            entry.toolName == "start_meeting" && entry.status == "ok" && entry.sessionId == started.sessionId
        }
        let hasPushOK = entries.contains { entry in
            entry.toolName == "push_card" && entry.status == "ok" && entry.sessionId == started.sessionId
        }
        let hasStopOK = entries.contains { entry in
            entry.toolName == "stop_meeting" && entry.status == "ok" && entry.sessionId == started.sessionId
        }
        #expect(hasStartBlocked)
        #expect(hasStartOK)
        #expect(hasPushOK)
        #expect(hasStopOK)

        let rawAuditFile = try String(contentsOf: auditStore.fileURL, encoding: .utf8)
        #expect(!rawAuditFile.contains(secretBodyMarker))
        #expect(!rawAuditFile.contains("并发写锁"))
        #expect(!rawAuditFile.contains(token))
    }

    @Test("LocalHTTPMCPServer rejects control endpoints with 401 when authToken is nil")
    func httpControlEndpointsRequireConfiguredToken() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ctrl-notoken-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let handler = MCPProtocolHandler(store: store)
        let mockControl = MockSessionControlHandler()
        let port = UInt16.random(in: 49200...55900)

        let server = LocalHTTPMCPServer(
            port: port,
            handler: handler,
            authToken: nil,
            controlHandler: mockControl,
            mcpEnabled: true,
            agentControlEnabled: true
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.finishTasksAndInvalidate() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/sessions/start")!)
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        let (_, resp) = try await urlSession.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 401)
    }

    // MARK: - 3. MCPProtocolHandler Read-Only (7 tools) vs Control Mode (10 tools)

    @Test("MCPProtocolHandler exposes 7 read-only tools by default and 10 tools when control is enabled")
    func mcpProtocolHandlerToolListAndControlDispatch() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ctrl-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let auditStore = MCPAccessAuditStore(baseDirectory: baseDir)

        // Default read-only handler
        let readonlyHandler = MCPProtocolHandler(store: store, auditStore: auditStore)
        let listRO = try await callJSONRPC(handler: readonlyHandler, payload: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let roTools = listRO?.result?.objectValue?["tools"]?.arrayValue ?? []
        #expect(roTools.count == 7)

        // Calling start_meeting when disabled returns isError=true and audits blocked
        let blockedCall = try await callJSONRPC(
            handler: readonlyHandler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"start_meeting","arguments":{"title":"Nope"}}}"#
        )
        #expect(blockedCall?.result?.objectValue?["isError"]?.boolValue == true)

        // Handler with control enabled
        let mockControl = MockSessionControlHandler()
        let controlHandler = MCPProtocolHandler(
            store: store,
            auditStore: auditStore,
            transportName: "stdio",
            defaultClientName: "codex-test",
            controlHandler: mockControl,
            controlEnabledProvider: { true }
        )

        let listEnabled = try await callJSONRPC(handler: controlHandler, payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        let enabledTools = listEnabled?.result?.objectValue?["tools"]?.arrayValue ?? []
        #expect(enabledTools.count == 10)
        let toolNames = Set(enabledTools.compactMap { $0.objectValue?["name"]?.stringValue })
        #expect(toolNames.contains("start_meeting"))
        #expect(toolNames.contains("stop_meeting"))
        #expect(toolNames.contains("push_card"))

        // Dispatch start_meeting -> push_card -> stop_meeting
        let startCall = try await callJSONRPC(
            handler: controlHandler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"start_meeting","arguments":{"title":"Agent Arch Review","mode":"mic","scenario":"tech_review","bound_dirs":["/tmp/ws"],"steering_anchors":["验证幂等性"],"pause_builtin_sidebar":true,"background":true}}}"#
        )
        #expect(startCall?.result?.objectValue?["isError"]?.boolValue == false)
        let startText = startCall?.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(startText.contains("\"alreadyRecording\":false"))
        #expect(startText.contains("\"recordingMode\":\"mic_only\""))

        let pushCall = try await callJSONRPC(
            handler: controlHandler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"push_card","arguments":{"kind":"extension","title":"补充背景","body":"PRIVATE_MCP_CARD_BODY_12345","priority":"p1","external_url":"file:///tmp/ws/README.md","flash_notch":true}}}"#
        )
        #expect(pushCall?.result?.objectValue?["isError"]?.boolValue == false)

        let stopCall = try await callJSONRPC(
            handler: controlHandler,
            payload: #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"stop_meeting","arguments":{}}}"#
        )
        #expect(stopCall?.result?.objectValue?["isError"]?.boolValue == false)

        let rawAudit = try String(contentsOf: auditStore.fileURL, encoding: .utf8)
        #expect(!rawAudit.contains("PRIVATE_MCP_CARD_BODY_12345"))
        let entries = await auditStore.recent(limit: 10)
        let hasMCPStart = entries.contains { entry in
            entry.toolName == "start_meeting" && entry.status == "ok" && entry.sessionId == "20261215-050000_mock01"
        }
        let hasMCPPush = entries.contains { entry in
            entry.toolName == "push_card" && entry.status == "ok" && entry.sessionId == "20261215-050000_mock01"
        }
        let hasMCPStop = entries.contains { entry in
            entry.toolName == "stop_meeting" && entry.status == "ok" && entry.sessionId == "20261215-050000_mock01"
        }
        #expect(hasMCPStart)
        #expect(hasMCPPush)
        #expect(hasMCPStop)
    }

    // MARK: - 4. LocalAppControlClient Bundle Resolution & Cold-Start Flow

    @Test("LocalAppControlClient resolves app bundle URLs in priority order")
    func appBundleResolutionPriority() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mc-resolve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let explicitApp = root.appendingPathComponent("Explicit/MeetingCopilot.app")
        let envApp = root.appendingPathComponent("Env/MeetingCopilot.app")
        let embeddedApp = root.appendingPathComponent("Embedded/MeetingCopilot.app")
        let embeddedBin = embeddedApp.appendingPathComponent("Contents/Resources/bin/meeting-copilot-mcp")
        let repoRoot = root.appendingPathComponent("Repo")
        let distApp = repoRoot.appendingPathComponent("dist/MeetingCopilot.app")
        let devBin = repoRoot.appendingPathComponent(".build/debug/meeting-copilot-mcp")
        let fakeHome = root.appendingPathComponent("FakeHome")

        try fm.createDirectory(at: explicitApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: envApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: embeddedApp.appendingPathComponent("Contents/Resources/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: embeddedApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: distApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: devBin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        // 1. Explicit --app wins over env and embedded
        let resolved1 = LocalAppControlClient.resolveAppBundleURL(
            explicitAppPath: explicitApp.path,
            executablePath: embeddedBin.path,
            environment: ["MEETING_COPILOT_APP": envApp.path],
            homeDirectory: fakeHome
        )
        #expect(resolved1?.standardizedFileURL == explicitApp.standardizedFileURL)

        // Invalid explicit path fails closed (returns nil rather than silently launching another bundle)
        let resolvedBadExplicit = LocalAppControlClient.resolveAppBundleURL(
            explicitAppPath: root.appendingPathComponent("DoesNotExist.app").path,
            executablePath: embeddedBin.path,
            environment: ["MEETING_COPILOT_APP": envApp.path],
            homeDirectory: fakeHome
        )
        #expect(resolvedBadExplicit == nil)

        // 2. MEETING_COPILOT_APP env var wins over embedded
        let resolved2 = LocalAppControlClient.resolveAppBundleURL(
            explicitAppPath: nil,
            executablePath: embeddedBin.path,
            environment: ["MEETING_COPILOT_APP": envApp.path],
            homeDirectory: fakeHome
        )
        #expect(resolved2?.standardizedFileURL == envApp.standardizedFileURL)

        // 3. Embedded *.app/Contents/Resources/bin/meeting-copilot-mcp
        let resolved3 = LocalAppControlClient.resolveAppBundleURL(
            explicitAppPath: nil,
            executablePath: embeddedBin.path,
            environment: [:],
            homeDirectory: fakeHome
        )
        #expect(resolved3?.standardizedFileURL == embeddedApp.standardizedFileURL)

        // 4. Relative dist/MeetingCopilot.app from .build/debug/meeting-copilot-mcp
        //    (only if /Applications/MeetingCopilot.app doesn't exist on host; if it does, step 3 takes precedence as designed)
        let resolved4 = LocalAppControlClient.resolveAppBundleURL(
            explicitAppPath: nil,
            executablePath: devBin.path,
            environment: [:],
            homeDirectory: fakeHome
        )
        if fm.fileExists(atPath: "/Applications/MeetingCopilot.app") {
            #expect(resolved4?.path == "/Applications/MeetingCopilot.app")
        } else {
            #expect(resolved4?.standardizedFileURL == distApp.standardizedFileURL)
        }
    }

    @Test("LocalAppControlClient cold-starts app via injected launcher and completes start/push/stop against loopback server")
    func clientColdStartBootstrapEndToEnd() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-coldstart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let fakeApp = baseDir.appendingPathComponent("MeetingCopilot.app")
        try FileManager.default.createDirectory(at: fakeApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)

        let store = SessionStore(baseDirectory: baseDir)
        let port = UInt16.random(in: 50100...55900)
        let token = "coldstart-token-abcdef123456"

        // Start with agentControlEnabled == false -> must fail closed WITHOUT invoking launcher
        var cfg = AppConfig()
        cfg.mcpPort = port
        cfg.mcpEnabled = false
        cfg.agentControlEnabled = false
        try await store.saveConfig(cfg)
        try await store.writeMCPTokenFile(token)

        actor LaunchTracker {
            var launchCount: Int = 0
            var launchedURLs: [URL] = []
            func record(_ url: URL) {
                launchCount += 1
                launchedURLs.append(url)
            }
        }
        let tracker = LaunchTracker()
        let mockControl = MockSessionControlHandler()
        let mcpHandler = MCPProtocolHandler(store: store)
        let server = LocalHTTPMCPServer(
            port: port,
            handler: mcpHandler,
            authToken: token,
            controlHandler: mockControl,
            mcpEnabled: false,
            agentControlEnabled: true
        )
        defer { Task { await server.stop() } }

        let client = LocalAppControlClient(
            baseDirectory: baseDir,
            explicitAppPath: fakeApp.path,
            defaultTimeoutSeconds: 5.0,
            pollIntervalNanoseconds: 50_000_000,
            launcher: { url in
                await tracker.record(url)
                // Simulate app cold-starting its loopback HTTP server asynchronously
                Task {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    try? await server.start()
                }
            }
        )

        // 1. Disabled config fails closed before launching
        do {
            _ = try await client.startMeeting(StartMeetingRequest(title: "Blocked Cold Start"))
            Issue.record("Expected controlDisabled error when agentControlEnabled is false")
        } catch let err as LocalSessionControlError {
            #expect(err == .controlDisabled)
        }
        #expect(await tracker.launchCount == 0)

        // 2. Enable agentControlEnabled -> cold-start launches app, waits for /health, starts meeting
        cfg.agentControlEnabled = true
        try await store.saveConfig(cfg)

        let started = try await client.startMeeting(StartMeetingRequest(
            title: "Cold Start Review",
            mode: .dual,
            scenario: .techReview,
            pauseBuiltinSidebar: true,
            background: true,
            clientName: "agy"
        ))
        #expect(started.ok == true)
        #expect(started.launchedApp == true)
        #expect(started.title == "Cold Start Review")
        #expect(await tracker.launchCount == 1)
        #expect(await tracker.launchedURLs.first?.standardizedFileURL == fakeApp.standardizedFileURL)

        // 3. Push card while running
        let pushed = try await client.pushCard(
            PushCardRequest(
                kind: .concept,
                title: "幂等键设计",
                body: "建议在订单表加 unique(biz_id, req_id)",
                priority: .p1,
                externalUrl: "https://example.com/rfc",
                source: "agy",
                flashNotch: false
            ),
            clientName: "agy"
        )
        #expect(pushed.ok == true)
        #expect(pushed.sessionId == started.sessionId)

        // 4. Second startMeeting while app is already running does NOT relaunch app
        let secondStart = try await client.startMeeting(StartMeetingRequest(title: "Already Up"))
        #expect(secondStart.launchedApp == false)
        #expect(await tracker.launchCount == 1)

        // 5. Stop meeting cleanly
        let stopped = try await client.stopMeeting(clientName: "agy")
        #expect(stopped.ok == true)
        #expect(stopped.status == "ended")
        #expect(stopped.sessionId == started.sessionId)
    }
}
