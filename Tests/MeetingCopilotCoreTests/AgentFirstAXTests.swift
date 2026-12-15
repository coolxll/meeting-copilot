import Foundation
import Testing
@testable import MeetingCopilotCore

private actor AXMockControlHandler: LocalSessionControlHandling {
    func startMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse {
        StartMeetingResponse(
            ok: true,
            sessionId: "20261215-220000_ax01",
            title: request.title ?? "AX Test",
            status: "recording",
            recordingMode: (request.mode ?? .dual).rawValue,
            scenario: (request.scenario ?? .techReview).rawValue,
            sidebarPaused: request.pauseBuiltinSidebar ?? false,
            aiEgressDisabled: request.aiEgressDisabled ?? false,
            transcriptMarkdownPath: "/tmp/ax/transcript.md",
            boundDirs: request.boundDirs ?? [],
            alreadyRecording: false
        )
    }

    func stopMeeting(clientName: String?) async throws -> StopMeetingResponse {
        StopMeetingResponse(ok: true, sessionId: nil, status: "idle", transcriptMarkdownPath: nil)
    }

    func pushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse {
        PushCardResponse(ok: true, cardId: "card_ax_1", sessionId: "20261215-220000_ax01")
    }
}

@Suite("AgentFirstAX")
struct AgentFirstAXTests {
    private func callJSONRPC(handler: MCPProtocolHandler, payload: String) async throws -> JSONRPCResponse? {
        guard let data = await handler.handleMessage(Data(payload.utf8)) else {
            return nil
        }
        return try JSONDecoder().decode(JSONRPCResponse.self, from: data)
    }

    private func extractToolResult(_ response: JSONRPCResponse?) -> (text: String, isError: Bool) {
        let isErr = response?.result?.objectValue?["isError"]?.boolValue ?? false
        guard case .array(let content) = response?.result?.objectValue?["content"],
              let text = content.first?.objectValue?["text"]?.stringValue else {
            return ("", isErr)
        }
        return (text, isErr)
    }

    @Test("initialize.instructions and tool annotations are exposed identically on stdio and Streamable HTTP")
    func initializeInstructionsAndToolAnnotationsParity() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ax-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let mockControl = AXMockControlHandler()
        let handler = MCPProtocolHandler(
            store: store,
            controlHandler: mockControl,
            controlEnabledProvider: { true }
        )

        func verifyInitializeAndTools(
            _ initResp: JSONRPCResponse?,
            _ listResp: JSONRPCResponse?
        ) throws {
            let instructions = try #require(initResp?.result?.objectValue?["instructions"]?.stringValue)
            #expect(instructions.contains("get_session_status"))
            #expect(instructions.contains("ai_egress_disabled"))

            let tools = try #require(listResp?.result?.objectValue?["tools"]?.arrayValue)
            #expect(tools.count == 10)

            var annotationsByName: [String: [String: JSONValue]] = [:]
            for tool in tools {
                let obj = try #require(tool.objectValue)
                let name = try #require(obj["name"]?.stringValue)
                let annotations = try #require(obj["annotations"]?.objectValue, "Missing annotations for tool \(name)")
                annotationsByName[name] = annotations
            }

            let readOnlyTools = [
                "get_live_transcript",
                "get_bookmarks",
                "get_session_status",
                "get_cards",
                "get_handoff",
                "search_transcripts",
                "list_sessions"
            ]
            for name in readOnlyTools {
                let ann = try #require(annotationsByName[name])
                #expect(ann["readOnlyHint"] == .bool(true))
                #expect(ann["destructiveHint"] == .bool(false))
                #expect(ann["idempotentHint"] == .bool(true))
                #expect(ann["openWorldHint"] == .bool(false))
            }

            let startAnn = try #require(annotationsByName["start_meeting"])
            #expect(startAnn["readOnlyHint"] == .bool(false))
            #expect(startAnn["destructiveHint"] == .bool(false))
            #expect(startAnn["idempotentHint"] == .bool(true))
            #expect(startAnn["openWorldHint"] == .bool(false))

            let stopAnn = try #require(annotationsByName["stop_meeting"])
            #expect(stopAnn["readOnlyHint"] == .bool(false))
            #expect(stopAnn["destructiveHint"] == .bool(false))
            #expect(stopAnn["idempotentHint"] == .bool(true))
            #expect(stopAnn["openWorldHint"] == .bool(false))

            let pushAnn = try #require(annotationsByName["push_card"])
            #expect(pushAnn["readOnlyHint"] == .bool(false))
            #expect(pushAnn["destructiveHint"] == .bool(false))
            #expect(pushAnn["idempotentHint"] == .bool(false))
            #expect(pushAnn["openWorldHint"] == .bool(false))
        }

        // 1. Direct stdio handler
        let stdioInit = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#
        )
        let stdioList = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        )
        try verifyInitializeAndTools(stdioInit, stdioList)

        // 2. Streamable HTTP POST /mcp via LocalHTTPMCPServer
        let port = UInt16.random(in: 51000...55800)
        let token = "ax-http-parity-token-123456"
        let server = LocalHTTPMCPServer(
            port: port,
            handler: handler,
            authToken: token,
            controlHandler: mockControl,
            mcpEnabled: true,
            agentControlEnabled: true
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.finishTasksAndInvalidate() }

        func postMCP(_ body: String) async throws -> JSONRPCResponse {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = Data(body.utf8)
            let (data, resp) = try await urlSession.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            return try JSONDecoder().decode(JSONRPCResponse.self, from: data)
        }

        let httpInit = try await postMCP(#"{"jsonrpc":"2.0","id":10,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        let httpList = try await postMCP(#"{"jsonrpc":"2.0","id":11,"method":"tools/list"}"#)
        try verifyInitializeAndTools(httpInit, httpList)
    }

    @Test("Pagination and length limits work across get_live_transcript, get_bookmarks, get_cards, get_handoff, and HTTP snapshot")
    func paginationAndLengthLimits() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ax-bounds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Bounded Context Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )

        // 5 segments of ~220 chars each so max_chars=500 triggers segment-boundary trimming
        for seq in 1...5 {
            let filler = String(repeating: "x", count: 200)
            try await store.appendSegment(TranscriptSegment(
                chunkId: String(format: "%05d_remote", seq),
                sequence: seq,
                speaker: seq % 2 == 0 ? .me : .remote,
                startOffsetSec: Double(seq * 10),
                endOffsetSec: Double(seq * 10 + 8),
                audioFile: "chunks/\(seq).m4a",
                status: .done,
                text: "seg-\(seq)-\(filler)"
            ), sessionId: session.sessionId)
        }

        // 5 bookmarks
        for idx in 1...5 {
            try await store.appendBookmark(Bookmark(
                id: "bm_\(idx)",
                offsetSec: Double(idx * 10),
                note: "Bookmark \(idx)"
            ), sessionId: session.sessionId)
        }

        // 3 cards
        let cardStore = CardStore(store: store)
        try await cardStore.appendCards([
            InsightCard(id: "c1", kind: .concept, title: "Card 1", body: "Body 1", anchor: .init(sequenceStart: 1, sequenceEnd: 1, startOffsetSec: 10), source: "test"),
            InsightCard(id: "c2", kind: .caution, title: "Card 2", body: "Body 2", anchor: .init(sequenceStart: 2, sequenceEnd: 2, startOffsetSec: 20), source: "test"),
            InsightCard(id: "c3", kind: .extension, title: "Card 3", body: "Body 3", anchor: .init(sequenceStart: 3, sequenceEnd: 3, startOffsetSec: 30), source: "test")
        ], sessionId: session.sessionId)

        // 1200-char handoff file
        let handoffsDir = await store.handoffsDirectory(for: session.sessionId)
        try FileManager.default.createDirectory(at: handoffsDir, withIntermediateDirectories: true)
        let longHandoff = String(repeating: "H", count: 1200)
        try Data(longHandoff.utf8).write(to: handoffsDir.appendingPathComponent("long_handoff.md"))

        let handler = MCPProtocolHandler(store: store)

        // 1a. get_live_transcript window mode with limit=2 keeps LATEST 2 segments (4, 5)
        let tailRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"limit":2}}}"#
        ))
        #expect(!tailRes.isError)
        let tailObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(tailRes.text.utf8))
        #expect(tailObj["total_segments"] == .int(5))
        #expect(tailObj["truncated"] == .bool(true))
        #expect(tailObj["next_since_sequence"] == .int(5))
        let tailSeqs = (tailObj["segments"]?.arrayValue ?? []).compactMap { $0.objectValue?["sequence"]?.intValue }
        #expect(tailSeqs == [4, 5])

        // 1b. get_live_transcript forward cursor mode (since_sequence=1, limit=2) keeps EARLIEST 2 after cursor (2, 3)
        let page1Res = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"since_sequence":1,"limit":2}}}"#
        ))
        let page1Obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(page1Res.text.utf8))
        #expect(page1Obj["total_segments"] == .int(4))
        #expect(page1Obj["truncated"] == .bool(true))
        #expect(page1Obj["next_since_sequence"] == .int(3))
        let page1Seqs = (page1Obj["segments"]?.arrayValue ?? []).compactMap { $0.objectValue?["sequence"]?.intValue }
        #expect(page1Seqs == [2, 3])

        // Follow-up cursor page (since_sequence=3, limit=2) gets remaining (4, 5) with truncated=false
        let page2Res = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"since_sequence":3,"limit":2}}}"#
        ))
        let page2Obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(page2Res.text.utf8))
        #expect(page2Obj["truncated"] == .bool(false))
        let page2Seqs = (page2Obj["segments"]?.arrayValue ?? []).compactMap { $0.objectValue?["sequence"]?.intValue }
        #expect(page2Seqs == [4, 5])

        // 1c. get_live_transcript max_chars=500 trims at segment boundary
        let capRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"max_chars":500}}}"#
        ))
        let capObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(capRes.text.utf8))
        #expect(capObj["truncated"] == .bool(true))
        let cappedText = try #require(capObj["formattedText"]?.stringValue)
        #expect(cappedText.count <= 500)
        #expect((capObj["segments"]?.arrayValue?.count ?? 0) == 2)

        // 1d. HTTP GET /v1/transcript/live honors limit & max_chars
        let port = UInt16.random(in: 51100...55850)
        let server = LocalHTTPMCPServer(port: port, handler: handler)
        try await server.start()
        defer { Task { await server.stop() } }
        let (httpData, httpResp) = try await URLSession(configuration: .ephemeral).data(
            from: URL(string: "http://127.0.0.1:\(port)/v1/transcript/live?limit=2&max_chars=500")!
        )
        #expect((httpResp as? HTTPURLResponse)?.statusCode == 200)
        let httpObj = try JSONDecoder().decode([String: JSONValue].self, from: httpData)
        #expect(httpObj["truncated"] == .bool(true))
        #expect((httpObj["segments"]?.arrayValue?.count ?? 0) == 2)

        // 2. get_bookmarks pagination
        let bmPage1 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_bookmarks","arguments":{"offset":0,"limit":2}}}"#
        )).text.utf8))
        #expect(bmPage1["total_matched"] == .int(5))
        #expect(bmPage1["count"] == .int(2))
        #expect(bmPage1["has_more"] == .bool(true))

        let bmPage3 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"get_bookmarks","arguments":{"offset":4,"limit":2}}}"#
        )).text.utf8))
        #expect(bmPage3["count"] == .int(1))
        #expect(bmPage3["has_more"] == .bool(false))

        // 3. get_cards has_more + next_cursor pagination
        let cardsPage1 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"get_cards","arguments":{"limit":2}}}"#
        )).text.utf8))
        #expect(cardsPage1["count"] == .int(2))
        #expect(cardsPage1["has_more"] == .bool(true))
        #expect(cardsPage1["next_cursor"] == .string("c2"))

        let cardsPage2 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"get_cards","arguments":{"since_cursor":"c2","limit":2}}}"#
        )).text.utf8))
        #expect(cardsPage2["count"] == .int(1))
        #expect(cardsPage2["has_more"] == .bool(false))

        // 4. get_handoff max_chars truncation
        let handoffObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"get_handoff","arguments":{"handoff_id":"long_handoff.md","max_chars":500}}}"#
        )).text.utf8))
        #expect(handoffObj["total_chars"] == .int(1200))
        #expect(handoffObj["truncated"] == .bool(true))
        #expect(handoffObj["content"]?.stringValue?.count == 500)
    }

    @Test("Self-healing MCP error messages guide recovery without weakening privacy or path gates")
    func selfHealingMCPErrors() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ax-err-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let blocked = try await store.createSession(
            title: "Private Sync",
            scenario: .oneOnOne,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: true
        )
        let handler = MCPProtocolHandler(store: store)

        let unknownTool = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"nonexistent_tool","arguments":{}}}"#
        ))
        #expect(unknownTool.isError == true)
        #expect(unknownTool.text.contains("tools/list"))

        let missingSession = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_session_status","arguments":{"session_id":"20990101-000000_missing"}}}"#
        ))
        #expect(missingSession.isError == true)
        #expect(missingSession.text.contains("list_sessions"))

        let invalidMinutes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"last_minutes":-5}}}"#
        ))
        #expect(invalidMinutes.isError == true)
        #expect(invalidMinutes.text.contains("last_minutes"))

        let invalidSeq = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"since_sequence":-1}}}"#
        ))
        #expect(invalidSeq.isError == true)
        #expect(invalidSeq.text.contains("since_sequence"))

        let blockedTranscript = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"session_id":"\#(blocked.sessionId)"}}}"#
        ))
        #expect(blockedTranscript.isError == true)
        #expect(blockedTranscript.text.contains(MCPProtocolHandler.egressDisabledRefusalMessage))
        #expect(blockedTranscript.text.contains("list_sessions"))
    }

    @Test("MCPCLIContract formats version/errors cleanly and maps semantic exit codes")
    func cliContractFormattingAndSemanticExitCodes() async throws {
        // 1. Version formatting (plain text default vs pure JSON with --json)
        let plainVersion = MCPCLIContract.formatVersionOutput(jsonMode: false)
        #expect(plainVersion == "\(MCPProtocolHandler.serverName) \(MCPProtocolHandler.serverVersion)")

        let jsonVersion = MCPCLIContract.formatVersionOutput(jsonMode: true)
        let decodedVersion = try MeetingCoding.makeDecoder().decode(MCPCLIVersionPayload.self, from: Data(jsonVersion.utf8))
        #expect(decodedVersion.name == MCPProtocolHandler.serverName)
        #expect(decodedVersion.version == MCPProtocolHandler.serverVersion)
        #expect(decodedVersion.protocolVersions.contains("2025-03-26"))

        // 2. Error formatting (stderr plain text default vs single-line structured JSON)
        let plainErr = MCPCLIContract.formatErrorOutput(
            message: "Unknown option '--bogus'.",
            exitCode: .invalidUsage,
            hint: "Run --help.",
            jsonMode: false
        )
        #expect(plainErr.hasPrefix("Error: Unknown option '--bogus'."))
        #expect(plainErr.contains("Hint: Run --help."))

        let jsonErr = MCPCLIContract.formatErrorOutput(
            message: "Unknown option '--bogus'.",
            exitCode: .invalidUsage,
            hint: "Run --help.",
            jsonMode: true
        )
        #expect(!jsonErr.contains("\n"))
        let decodedErr = try MeetingCoding.makeDecoder().decode(MCPCLIErrorPayload.self, from: Data(jsonErr.utf8))
        #expect(decodedErr.ok == false)
        #expect(decodedErr.code == "invalid_usage")
        #expect(decodedErr.exitCode == 2)
        #expect(decodedErr.error == "Unknown option '--bogus'.")
        #expect(decodedErr.hint == "Run --help.")

        // 3. Semantic exit code classification
        #expect(MCPCLIContract.classifyError(MCPProtocolError.egressDisabled(sessionId: "s1")).exitCode == .policyBlocked)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.controlDisabled).exitCode == .policyBlocked)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.unauthorized("bad token")).exitCode == .policyBlocked)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.invalidInput("bad")).exitCode == .invalidUsage)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.noActiveSession("none")).exitCode == .stateConflict)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.conflict("busy")).exitCode == .stateConflict)
        #expect(MCPCLIContract.classifyError(SessionStoreError.sessionNotFound("s_missing")).exitCode == .notFound)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.operationFailed("未找到 MeetingCopilot.app")).exitCode == .notFound)
        #expect(MCPCLIContract.classifyError(LocalSessionControlError.operationFailed("timeout")).exitCode == .runtimeError)

        // 4. callToolForCLI integrates audit + exit codes directly
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ax-cli-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let store = SessionStore(baseDirectory: baseDir)
        let auditStore = MCPAccessAuditStore(baseDirectory: baseDir)
        let blocked = try await store.createSession(
            title: "Confidential CLI Check",
            scenario: .oneOnOne,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: true
        )
        let handler = MCPProtocolHandler(store: store, auditStore: auditStore, transportName: "cli", defaultClientName: "ax-test")

        let blockedCall = await handler.callToolForCLI(
            name: "get_live_transcript",
            arguments: ["session_id": .string(blocked.sessionId)]
        )
        #expect(blockedCall.isError == true)
        #expect(blockedCall.auditStatus == "blocked")
        #expect(blockedCall.exitCode == .policyBlocked)

        let notFoundCall = await handler.callToolForCLI(
            name: "get_session_status",
            arguments: ["session_id": .string("20990101-000000_nope")]
        )
        #expect(notFoundCall.isError == true)
        #expect(notFoundCall.exitCode == .notFound)

        let invalidCall = await handler.callToolForCLI(
            name: "get_live_transcript",
            arguments: ["speaker": .string("invalid")]
        )
        #expect(invalidCall.isError == true)
        #expect(invalidCall.exitCode == .invalidUsage)

        let okCall = await handler.callToolForCLI(
            name: "get_session_status",
            arguments: ["session_id": .string(blocked.sessionId)]
        )
        #expect(okCall.isError == false)
        #expect(okCall.exitCode == .ok)
    }

    @Test("Regression: dual-track out-of-order sequences paginate losslessly in since_sequence forward cursor mode")
    func dualTrackForwardCursorPaginationIsLossless() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ax-dual-cursor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Dual-Track Overlap",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )

        // Segment A starts earliest (10s) but finishes latest -> seq 3
        // Segment B starts at 12s and finishes first -> seq 1
        // Segment C starts at 15s and finishes second -> seq 2
        // SessionStore sorts by startOffsetSec: [A(seq 3), B(seq 1), C(seq 2)]
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00003_remote", sequence: 3, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 25, audioFile: "chunks/3.m4a",
            status: .done, text: "长发言 A (seq 3)"
        ), sessionId: session.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_me", sequence: 1, speaker: .me,
            startOffsetSec: 12, endOffsetSec: 14, audioFile: "chunks/1.m4a",
            status: .done, text: "短插话 B (seq 1)"
        ), sessionId: session.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 15, endOffsetSec: 17, audioFile: "chunks/2.m4a",
            status: .done, text: "短插话 C (seq 2)"
        ), sessionId: session.sessionId)

        let handler = MCPProtocolHandler(store: store)

        // Page 1: since_sequence=0, limit=2 must return lowest-sequence prefix [1, 2], next_since_sequence=2
        let p1 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"since_sequence":0,"limit":2}}}"#
        )).text.utf8))
        let p1Seqs = (p1["segments"]?.arrayValue ?? []).compactMap { $0.objectValue?["sequence"]?.intValue }
        #expect(p1Seqs == [1, 2])
        #expect(p1["truncated"] == .bool(true))
        #expect(p1["next_since_sequence"] == .int(2))

        // Page 2: since_sequence=2, limit=2 must return remaining [3] with zero dropped segments
        let p2 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"since_sequence":2,"limit":2}}}"#
        )).text.utf8))
        let p2Seqs = (p2["segments"]?.arrayValue ?? []).compactMap { $0.objectValue?["sequence"]?.intValue }
        #expect(p2Seqs == [3])
        #expect(p2["truncated"] == .bool(false))
        #expect(p2["next_since_sequence"] == .int(3))
    }

    @Test("Regression: callToolForCLI uses typed exit codes immune to echoed keywords and localized control errors")
    func callToolForCLITypedExitCodesRegression() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ax-typed-exit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        actor ConflictControlHandler: LocalSessionControlHandling {
            func startMeeting(_ request: StartMeetingRequest) async throws -> StartMeetingResponse {
                throw LocalSessionControlError.conflict("当前正在切换录制状态，请稍后重试")
            }
            func stopMeeting(clientName: String?) async throws -> StopMeetingResponse {
                throw LocalSessionControlError.conflict("当前正在切换录制状态，请稍后重试")
            }
            func pushCard(_ request: PushCardRequest, clientName: String?) async throws -> PushCardResponse {
                throw LocalSessionControlError.noActiveSession("当前没有活动会议，无法推送卡片")
            }
        }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Keyword Edge Case Session",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        let handler = MCPProtocolHandler(
            store: store,
            transportName: "cli",
            defaultClientName: "ax-regression",
            controlHandler: ConflictControlHandler(),
            controlEnabledProvider: { true }
        )

        // 1. Echoed "unauthorized" in invalid --kind MUST remain invalidUsage (2), NOT policyBlocked (3)
        let badKind = await handler.callToolForCLI(
            name: "get_cards",
            arguments: ["session_id": .string(session.sessionId), "kind": .string("unauthorized")]
        )
        #expect(badKind.isError == true)
        #expect(badKind.exitCode == .invalidUsage)

        // 2. Echoed "ai_egress_disabled" or "invalid id" in missing session_id MUST remain notFound (4)
        let missingKeywordId = await handler.callToolForCLI(
            name: "get_live_transcript",
            arguments: ["session_id": .string("ai_egress_disabled")]
        )
        #expect(missingKeywordId.isError == true)
        #expect(missingKeywordId.exitCode == .notFound)

        let missingInvalidWordId = await handler.callToolForCLI(
            name: "get_live_transcript",
            arguments: ["session_id": .string("invalid id")]
        )
        #expect(missingInvalidWordId.isError == true)
        #expect(missingInvalidWordId.exitCode == .notFound)

        // 3. Localized Chinese LocalSessionControlError.invalidInput & .conflict map accurately to 2 and 5
        let emptyTitleCard = await handler.callToolForCLI(
            name: "push_card",
            arguments: ["kind": .string("caution"), "title": .string("   "), "body": .string("body")]
        )
        #expect(emptyTitleCard.isError == true)
        #expect(emptyTitleCard.exitCode == .invalidUsage)

        let conflictStart = await handler.callToolForCLI(
            name: "start_meeting",
            arguments: [:]
        )
        #expect(conflictStart.isError == true)
        #expect(conflictStart.exitCode == .stateConflict)
    }
}
