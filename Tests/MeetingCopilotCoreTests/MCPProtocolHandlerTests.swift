import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("MCPProtocolHandler")
struct MCPProtocolHandlerTests {
    private func callJSONRPC(handler: MCPProtocolHandler, payload: String) async throws -> JSONRPCResponse? {
        guard let out = await handler.handleMessage(Data(payload.utf8)) else {
            return nil
        }
        return try JSONDecoder().decode(JSONRPCResponse.self, from: out)
    }

    @Test("Handles initialize, notifications/initialized, ping, tools/list, and all 5 read-only tools")
    func fullReadOnlyMCPContract() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "MCP Integration Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 10,
            endOffsetSec: 20,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "网关限流阈值目前设的是 500 QPS。"
        ), sessionId: session.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me",
            sequence: 2,
            speaker: .me,
            startOffsetSec: 260,
            endOffsetSec: 270,
            audioFile: "chunks/00002_me.m4a",
            status: .done,
            text: "我建议加一个本地令牌桶兜底。"
        ), sessionId: session.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_01",
            offsetSec: 265,
            note: "核对网关限流代码"
        ), sessionId: session.sessionId)

        let handler = MCPProtocolHandler(store: store)

        // 1. initialize
        let initResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#
        )
        #expect(initResp?.error == nil)
        #expect(initResp?.result?.objectValue?["protocolVersion"]?.stringValue == "2024-11-05")
        #expect(initResp?.result?.objectValue?["serverInfo"]?.objectValue?["name"]?.stringValue == "meeting-copilot")

        // 2. notifications/initialized -> no response
        let notifResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        )
        #expect(notifResp == nil)

        // 3. ping
        let pingResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        )
        #expect(pingResp?.error == nil)

        // 4. tools/list -> all 7 read-only tools (P0 5 + P1A get_cards & get_handoff)
        let listResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#
        )
        let toolsArray: [JSONValue]
        if case .array(let arr) = listResp?.result?.objectValue?["tools"] {
            toolsArray = arr
        } else {
            toolsArray = []
        }
        let toolNames = Set(toolsArray.compactMap { $0.objectValue?["name"]?.stringValue })
        #expect(toolNames == [
            "get_live_transcript",
            "get_bookmarks",
            "get_session_status",
            "get_cards",
            "get_handoff",
            "search_transcripts",
            "list_sessions"
        ])

        func extractToolText(_ response: JSONRPCResponse?) -> String {
            guard case .array(let content) = response?.result?.objectValue?["content"],
                  let first = content.first?.objectValue,
                  let text = first["text"]?.stringValue else {
                return ""
            }
            return text
        }

        // 5a. get_live_transcript (filtered by since_sequence=1)
        let liveResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"since_sequence":1}}}"#
        )
        let liveText = extractToolText(liveResp)
        #expect(liveText.contains("令牌桶兜底"))
        #expect(!liveText.contains("500 QPS"))

        // 5b. get_bookmarks
        let bmResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_bookmarks","arguments":{}}}"#
        )
        #expect(extractToolText(bmResp).contains("核对网关限流代码"))

        // 5c. get_session_status
        let statusResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"get_session_status","arguments":{}}}"#
        )
        let statusText = extractToolText(statusResp)
        #expect(statusText.contains(session.sessionId))
        #expect(statusText.contains("\"visibleSegmentCount\":2"))
        #expect(statusText.contains("transcript.md"))

        // 5d. search_transcripts
        let searchResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"500 QPS"}}}"#
        )
        let searchText = extractToolText(searchResp)
        #expect(searchText.contains("\"count\":1"))
        #expect(searchText.contains("500 QPS"))

        // 5e. list_sessions
        let sessionsResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":5}}}"#
        )
        let sessionsText = extractToolText(sessionsResp)
        #expect(sessionsText.contains("MCP Integration Review"))
    }

    @Test("LocalHTTPMCPServer serves /health, /mcp, and /v1/transcript/live strictly on 127.0.0.1")
    func localHTTPServerLoopbackRoundTrip() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-http-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "HTTP MCP Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote",
            sequence: 1,
            speaker: .remote,
            startOffsetSec: 5,
            endOffsetSec: 12,
            audioFile: "chunks/00001_remote.m4a",
            status: .done,
            text: "HTTP 回环端点验证通过。"
        ), sessionId: session.sessionId)

        let handler = MCPProtocolHandler(store: store)
        let testPort = UInt16.random(in: 48100...54900)
        let server = LocalHTTPMCPServer(port: testPort, handler: handler)
        try await server.start()
        defer {
            Task { await server.stop() }
        }

        let config = URLSessionConfiguration.ephemeral
        let urlSession = URLSession(configuration: config)

        // GET /health
        let (healthData, healthResp) = try await urlSession.data(from: URL(string: "http://127.0.0.1:\(testPort)/health")!)
        #expect((healthResp as? HTTPURLResponse)?.statusCode == 200)
        let healthBody = String(data: healthData, encoding: .utf8) ?? ""
        #expect(healthBody.contains("\"readonly\":true"))

        // GET /v1/transcript/live
        let (liveData, liveResp) = try await urlSession.data(from: URL(string: "http://127.0.0.1:\(testPort)/v1/transcript/live")!)
        #expect((liveResp as? HTTPURLResponse)?.statusCode == 200)
        let liveBody = String(data: liveData, encoding: .utf8) ?? ""
        #expect(liveBody.contains("HTTP 回环端点验证通过"))

        // POST /mcp
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/mcp")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#.utf8)
        let (mcpData, mcpResp) = try await urlSession.data(for: req)
        #expect((mcpResp as? HTTPURLResponse)?.statusCode == 200)
        let mcpBody = String(data: mcpData, encoding: .utf8) ?? ""
        #expect(mcpBody.contains("\"id\":9"))

        // POST /mcp with Transfer-Encoding: chunked over raw TCP
        let bodyJSON = #"{"jsonrpc":"2.0","id":10,"method":"ping"}"#
        let part1 = String(bodyJSON.prefix(16))
        let part2 = String(bodyJSON.dropFirst(16))
        let rawChunkedRequest =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(testPort)\r\n" +
            "Content-Type: application/json\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "\r\n" +
            "\(String(part1.utf8.count, radix: 16))\r\n\(part1)\r\n" +
            "\(String(part2.utf8.count, radix: 16))\r\n\(part2)\r\n" +
            "0\r\n\r\n"
        let chunkedResp = try await sendRawTCP(port: testPort, request: rawChunkedRequest)
        #expect(chunkedResp.contains("200 OK"))
        #expect(chunkedResp.contains("\"id\":10"))

        // Malformed negative Content-Length returns 400 Bad Request
        let badRequest = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: -5\r\n\r\n"
        let badResp = try await sendRawTCP(port: testPort, request: badRequest)
        #expect(badResp.contains("400 Bad Request"))

        // Chunked Int.max size (7fffffffffffffff) returns 413 Payload Too Large without integer overflow crash
        let overflowChunked =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(testPort)\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "\r\n" +
            "7fffffffffffffff\r\n"
        let overflowResp = try await sendRawTCP(port: testPort, request: overflowChunked)
        #expect(overflowResp.contains("413 Payload Too Large"))

        // DNS rebinding protection: evil Host returns 403 Forbidden
        let evilHostReq = "GET /health HTTP/1.1\r\nHost: evil.example\r\n\r\n"
        let evilHostResp = try await sendRawTCP(port: testPort, request: evilHostReq)
        #expect(evilHostResp.contains("403 Forbidden"))

        // DNS rebinding / CSRF protection: evil Origin returns 403 Forbidden
        let evilOriginReq =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(testPort)\r\n" +
            "Origin: https://evil.example\r\n" +
            "Content-Length: 39\r\n\r\n" +
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let evilOriginResp = try await sendRawTCP(port: testPort, request: evilOriginReq)
        #expect(evilOriginResp.contains("403 Forbidden"))

        // Loopback Host + Origin succeeds with 200 OK
        let loopbackOriginBody = #"{"jsonrpc":"2.0","id":12,"method":"ping"}"#
        let loopbackOriginReq =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(testPort)\r\n" +
            "Origin: http://127.0.0.1:3000\r\n" +
            "Content-Length: \(loopbackOriginBody.utf8.count)\r\n\r\n" +
            loopbackOriginBody
        let loopbackOriginResp = try await sendRawTCP(port: testPort, request: loopbackOriginReq)
        #expect(loopbackOriginResp.contains("200 OK"))
        #expect(loopbackOriginResp.contains("\"id\":12"))

        await server.stop()
    }

    @Test("Handles huge floats without trapping, enforces JSON-RPC 2.0 id/notification spec, and computes contiguous latestSequence")
    func jsonRPCSpecEdgeCasesAndContiguousSequence() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-mcp-r2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Cursor & Spec Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        // Seq 1: done, Seq 2: transcribing (in-flight), Seq 3: done
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 1, endOffsetSec: 5, audioFile: "chunks/1.m4a",
            status: .done, text: "第一句已完成"
        ), sessionId: session.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 6, endOffsetSec: 10, audioFile: "chunks/2.m4a",
            status: .transcribing, text: ""
        ), sessionId: session.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00003_remote", sequence: 3, speaker: .remote,
            startOffsetSec: 11, endOffsetSec: 15, audioFile: "chunks/3.m4a",
            status: .done, text: "第三句先完成了"
        ), sessionId: session.sessionId)

        let handler = MCPProtocolHandler(store: store)

        // 1. Huge float in integer argument does NOT crash
        let hugeFloatResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":1e30}}}"#
        )
        #expect(hugeFloatResp?.error == nil)
        #expect(hugeFloatResp?.id == .int(20))

        // 2. Parse error emits explicit "id": null
        let parseErrRaw = await handler.handleMessage(Data("{not valid json".utf8))
        #expect(parseErrRaw != nil)
        if let parseErrRaw {
            let rawStr = String(data: parseErrRaw, encoding: .utf8) ?? ""
            #expect(rawStr.contains("\"id\":null"))
            let decoded = try JSONDecoder().decode(JSONRPCResponse.self, from: parseErrRaw)
            #expect(decoded.error?.code == -32700)
            #expect(decoded.id == .null)
        }

        // 3. Notification without "id" (even for "ping") returns nil
        let pingNotif = await handler.handleMessage(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
        #expect(pingNotif == nil)

        // 4. Explicit "id": null request MUST return a response with "id": null
        let nullIdRaw = await handler.handleMessage(Data(#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#.utf8))
        #expect(nullIdRaw != nil)
        if let nullIdRaw {
            let rawStr = String(data: nullIdRaw, encoding: .utf8) ?? ""
            #expect(rawStr.contains("\"id\":null"))
            let decoded = try JSONDecoder().decode(JSONRPCResponse.self, from: nullIdRaw)
            #expect(decoded.id == .null)
            #expect(decoded.error == nil)
        }

        // 5. latestSequence in get_live_transcript stops at contiguous finalized watermark (1, NOT 3!)
        let snap1 = try await handler.liveTranscriptSnapshotJSON(query: MCPTranscriptQuery())
        let snap1Str = String(data: snap1, encoding: .utf8) ?? ""
        #expect(snap1Str.contains("\"latestSequence\":1"))

        // Once seq 2 finishes, latestSequence advances to 3
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 6, endOffsetSec: 10, audioFile: "chunks/2.m4a",
            status: .done, text: "第二句也完成了"
        ), sessionId: session.sessionId)
        let snap2 = try await handler.liveTranscriptSnapshotJSON(query: MCPTranscriptQuery())
        let snap2Str = String(data: snap2, encoding: .utf8) ?? ""
        #expect(snap2Str.contains("\"latestSequence\":3"))
    }

    @Test("get_session_status exposes bound_dirs, context_files, sidebar_paused, and ai_egress_disabled; get_cards & get_handoff enforce filtering and path traversal protection")
    func p1MCPToolsAndSecurityGates() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-mcp-p1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "P1 MCP Extensions",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            boundDirs: ["/Users/demo/workspace/projects/meeting-copilot", "/Users/demo/workspace/shared"],
            contextFiles: ["/docs/rfc.md"],
            sidebarPaused: true,
            aiEgressDisabled: true
        )

        // Populate cards.jsonl with 3 cards + 1 downvote patch
        let cardStore = CardStore(store: store)
        let c1 = InsightCard(
            id: "card_01",
            kind: .concept,
            title: "SingleFlight",
            body: "合并并发回源请求避免击穿。",
            term: "SingleFlight",
            anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 1, startOffsetSec: 12),
            source: "openai-compatible:deepseek-chat"
        )
        let c2 = InsightCard(
            id: "card_02",
            kind: .caution,
            title: "重试风暴风险",
            body: "无抖动指数退避可能引发雪崩。",
            anchor: InsightCard.Anchor(sequenceStart: 2, sequenceEnd: 3, startOffsetSec: 45),
            source: "openai-compatible:deepseek-chat"
        )
        let c3 = InsightCard(
            id: "card_03",
            kind: .qa,
            title: "追问缓存一致性",
            body: "建议先更新库再删缓存配合延迟双删。",
            anchor: InsightCard.Anchor(sequenceStart: 4, sequenceEnd: 4, startOffsetSec: 80),
            source: "openai-compatible:deepseek-chat"
        )
        try await cardStore.appendCards([c1, c2, c3], sessionId: session.sessionId)
        try await cardStore.setFeedback(.down, forCardId: "card_01", sessionId: session.sessionId)

        // Write a real handoff file + a sneaky symlink escaping handoffs/
        let handoffsDir = await store.handoffsDirectory(for: session.sessionId)
        try FileManager.default.createDirectory(at: handoffsDir, withIntermediateDirectories: true)
        let handoffURL = handoffsDir.appendingPathComponent("20261211-225000_agy.md")
        try Data("# 会议上下文交接\n检查 SingleFlight 实现。".utf8).write(to: handoffURL)
        let sessionDir = await store.sessionDirectory(for: session.sessionId)
        let escapeSymlink = handoffsDir.appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: sessionDir.appendingPathComponent("meta.json"))

        let handler = MCPProtocolHandler(store: store, allowEgressDisabledReads: true)

        func extractToolResult(_ response: JSONRPCResponse?) -> (text: String, isError: Bool) {
            let isErr: Bool
            if case .bool(let b) = response?.result?.objectValue?["isError"] {
                isErr = b
            } else {
                isErr = false
            }
            guard case .array(let content) = response?.result?.objectValue?["content"],
                  let text = content.first?.objectValue?["text"]?.stringValue else {
                return ("", isErr)
            }
            return (text, isErr)
        }

        // 1. get_session_status exposes v1.3 fields
        let statusResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"get_session_status","arguments":{"session_id":"\#(session.sessionId)"}}}"#
        )
        let status = extractToolResult(statusResp)
        #expect(!status.isError)
        let statusObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(status.text.utf8))
        #expect(statusObj["bound_dirs"] == .array([
            .string("/Users/demo/workspace/projects/meeting-copilot"),
            .string("/Users/demo/workspace/shared")
        ]))
        #expect(statusObj["context_files"] == .array([.string("/docs/rfc.md")]))
        #expect(statusObj["sidebar_paused"] == .bool(true))
        #expect(statusObj["ai_egress_disabled"] == .bool(true))

        // 2. get_cards excludes downvoted card_01 by default & supports since_cursor + kind
        let cardsDefault = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":43,"method":"tools/call","params":{"name":"get_cards","arguments":{"session_id":"\#(session.sessionId)"}}}"#
        ))
        #expect(!cardsDefault.isError)
        #expect(!cardsDefault.text.contains("card_01"))
        #expect(cardsDefault.text.contains("card_02"))
        #expect(cardsDefault.text.contains("card_03"))
        #expect(cardsDefault.text.contains("\"count\":2"))

        let cardsSince = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":44,"method":"tools/call","params":{"name":"get_cards","arguments":{"session_id":"\#(session.sessionId)","since_cursor":"card_02"}}}"#
        ))
        #expect(!cardsSince.isError)
        #expect(cardsSince.text.contains("\"count\":1"))
        #expect(cardsSince.text.contains("card_03"))

        let cardsAll = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":45,"method":"tools/call","params":{"name":"get_cards","arguments":{"session_id":"\#(session.sessionId)","include_downvoted":true,"kind":"concept"}}}"#
        ))
        #expect(!cardsAll.isError)
        #expect(cardsAll.text.contains("card_01"))
        #expect(!cardsAll.text.contains("card_02"))

        // 3. get_handoff succeeds for valid handoff_id
        let validHandoff = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":46,"method":"tools/call","params":{"name":"get_handoff","arguments":{"session_id":"\#(session.sessionId)","handoff_id":"20261211-225000_agy.md"}}}"#
        ))
        #expect(!validHandoff.isError)
        #expect(validHandoff.text.contains("检查 SingleFlight 实现"))

        // 4. get_handoff REJECTS path traversal & symlink escape!
        let badIds = ["../meta.json", "../../etc/passwd", "sub/20261211-225000_agy.md", "..", "a\\b.md", "escape.md"]
        for (idx, bad) in badIds.enumerated() {
            let escapedArg = bad.replacingOccurrences(of: "\\", with: "\\\\")
            let badResp = extractToolResult(try await callJSONRPC(
                handler: handler,
                payload: #"{"jsonrpc":"2.0","id":\#(50 + idx),"method":"tools/call","params":{"name":"get_handoff","arguments":{"session_id":"\#(session.sessionId)","handoff_id":"\#(escapedArg)"}}}"#
            ))
            #expect(badResp.isError == true)
        }

        // 5. get_session_status MUST NOT bleed global config boundDirs/attachedContextFiles into an existing session with empty arrays;
        //    only fall back to global config when session == nil!
        var globalCfg = AppConfig()
        globalCfg.boundDirs = ["/global/repo-a"]
        globalCfg.attachedContextFiles = ["/global/doc.md"]
        try await store.saveConfig(globalCfg)

        let emptySession = try await store.createSession(
            title: "Session Without Bound Dirs",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            boundDirs: [],
            contextFiles: []
        )
        let emptyStatus = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":70,"method":"tools/call","params":{"name":"get_session_status","arguments":{"session_id":"\#(emptySession.sessionId)"}}}"#
        ))
        #expect(!emptyStatus.isError)
        let emptyStatusObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(emptyStatus.text.utf8))
        #expect(emptyStatusObj["bound_dirs"] == .array([]))
        #expect(emptyStatusObj["context_files"] == .array([]))

        // Verify fallback when NO sessions exist at all
        let noSessionDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-mcp-nosess-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: noSessionDir) }
        let noSessionStore = SessionStore(baseDirectory: noSessionDir)
        try await noSessionStore.saveConfig(globalCfg)
        let noSessionHandler = MCPProtocolHandler(store: noSessionStore)
        let noSessStatus = extractToolResult(try await callJSONRPC(
            handler: noSessionHandler,
            payload: #"{"jsonrpc":"2.0","id":71,"method":"tools/call","params":{"name":"get_session_status","arguments":{}}}"#
        ))
        #expect(!noSessStatus.isError)
        let noSessObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(noSessStatus.text.utf8))
        #expect(noSessObj["hasSession"] == .bool(false))
        #expect(noSessObj["bound_dirs"] == .array([.string("/global/repo-a")]))
        #expect(noSessObj["context_files"] == .array([.string("/global/doc.md")]))
    }

    @Test("Batch 1: LocalHTTPMCPServer enforces Bearer auth on /mcp and /v1/transcript/live, exposes minimal /health, supports live token rotation, and caps concurrent connections")
    func batch1HTTPBearerAuthHealthMetadataAndConnectionCap() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-http-auth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let session = try await store.createSession(
            title: "Confidential Board Sync",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto"
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 12, audioFile: "chunks/1.m4a",
            status: .done, text: "绝密会议正文内容不应出现在 health 接口中。"
        ), sessionId: session.sessionId)

        let handler = MCPProtocolHandler(store: store)
        let testPort = UInt16.random(in: 48150...54850)
        let initialToken = "secret-mcp-token-v1"
        let server = LocalHTTPMCPServer(
            port: testPort,
            handler: handler,
            authToken: initialToken,
            maxConcurrentConnections: 2
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let urlSession = URLSession(configuration: .ephemeral)

        // 1. /health works unauthenticated, returns ok/service/port/auth_required, zero meeting content
        let (healthData, healthResp) = try await urlSession.data(from: URL(string: "http://127.0.0.1:\(testPort)/health")!)
        let healthHTTP = try #require(healthResp as? HTTPURLResponse)
        #expect(healthHTTP.statusCode == 200)
        let healthBody = String(data: healthData, encoding: .utf8) ?? ""
        let healthObj = try JSONDecoder().decode([String: JSONValue].self, from: healthData)
        #expect(healthObj["ok"] == .bool(true))
        #expect(healthObj["service"] == .string("meeting-copilot-mcp"))
        #expect(healthObj["port"] == .int(Int(testPort)))
        #expect(healthObj["auth_required"] == .bool(true))
        #expect(!healthBody.contains("Confidential Board Sync"))
        #expect(!healthBody.contains("绝密会议正文"))
        #expect(!healthBody.contains(session.sessionId))
        #expect(!healthBody.contains(initialToken))

        // 2. /v1/transcript/live without token -> 401 + WWW-Authenticate: Bearer
        let (_, liveNoAuthResp) = try await urlSession.data(from: URL(string: "http://127.0.0.1:\(testPort)/v1/transcript/live")!)
        let liveNoAuthHTTP = try #require(liveNoAuthResp as? HTTPURLResponse)
        #expect(liveNoAuthHTTP.statusCode == 401)
        #expect(liveNoAuthHTTP.value(forHTTPHeaderField: "WWW-Authenticate") == "Bearer")

        // 3. /v1/transcript/live with wrong token -> 401
        var liveWrongReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/v1/transcript/live")!)
        liveWrongReq.setValue("Bearer wrong-token", forHTTPHeaderField: "Authorization")
        let (_, liveWrongResp) = try await urlSession.data(for: liveWrongReq)
        #expect((liveWrongResp as? HTTPURLResponse)?.statusCode == 401)

        // 4. /v1/transcript/live with valid Bearer token -> 200 OK
        var liveGoodReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/v1/transcript/live")!)
        liveGoodReq.setValue("Bearer \(initialToken)", forHTTPHeaderField: "Authorization")
        let (liveGoodData, liveGoodResp) = try await urlSession.data(for: liveGoodReq)
        #expect((liveGoodResp as? HTTPURLResponse)?.statusCode == 200)
        #expect((String(data: liveGoodData, encoding: .utf8) ?? "").contains("绝密会议正文"))

        // 5. POST /mcp without token and with wrong token -> 401 + WWW-Authenticate: Bearer
        var mcpNoAuthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/mcp")!)
        mcpNoAuthReq.httpMethod = "POST"
        mcpNoAuthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mcpNoAuthReq.httpBody = Data(#"{"jsonrpc":"2.0","id":101,"method":"ping"}"#.utf8)
        let (_, mcpNoAuthResp) = try await urlSession.data(for: mcpNoAuthReq)
        let mcpNoAuthHTTP = try #require(mcpNoAuthResp as? HTTPURLResponse)
        #expect(mcpNoAuthHTTP.statusCode == 401)
        #expect(mcpNoAuthHTTP.value(forHTTPHeaderField: "WWW-Authenticate") == "Bearer")

        var mcpWrongReq = mcpNoAuthReq
        mcpWrongReq.setValue("Bearer invalid-secret", forHTTPHeaderField: "Authorization")
        let (_, mcpWrongResp) = try await urlSession.data(for: mcpWrongReq)
        #expect((mcpWrongResp as? HTTPURLResponse)?.statusCode == 401)

        // 6. POST /mcp with valid Bearer token -> 200 OK
        var mcpGoodReq = mcpNoAuthReq
        mcpGoodReq.setValue("Bearer \(initialToken)", forHTTPHeaderField: "Authorization")
        let (mcpGoodData, mcpGoodResp) = try await urlSession.data(for: mcpGoodReq)
        #expect((mcpGoodResp as? HTTPURLResponse)?.statusCode == 200)
        #expect((String(data: mcpGoodData, encoding: .utf8) ?? "").contains("\"id\":101"))

        // 7. Live token rotation via updateAuthToken immediately invalidates old token and accepts new token
        let rotatedToken = "secret-mcp-token-v2"
        await server.updateAuthToken(rotatedToken)
        let (_, mcpOldAfterRotateResp) = try await urlSession.data(for: mcpGoodReq)
        #expect((mcpOldAfterRotateResp as? HTTPURLResponse)?.statusCode == 401)

        var mcpRotatedReq = mcpNoAuthReq
        mcpRotatedReq.setValue("Bearer \(rotatedToken)", forHTTPHeaderField: "Authorization")
        let (_, mcpRotatedResp) = try await urlSession.data(for: mcpRotatedReq)
        #expect((mcpRotatedResp as? HTTPURLResponse)?.statusCode == 200)

        // 8. Concurrent connection cap (maxConcurrentConnections = 2): 2 idle sockets + 3rd request -> 503 Service Unavailable
        let idleFd1 = try openIdleTCPSocket(port: testPort)
        let idleFd2 = try openIdleTCPSocket(port: testPort)
        defer {
            Darwin.close(idleFd1)
            Darwin.close(idleFd2)
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        let overflowResp = try await sendRawTCP(
            port: testPort,
            request: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(testPort)\r\n\r\n"
        )
        #expect(overflowResp.contains("503 Service Unavailable"))

        await server.stop()
    }

    @Test("Batch 1: MCPProtocolHandler blocks egress-disabled session reads, filters search_transcripts, and exposes ai_egress_disabled metadata only")
    func batch1MCPEgressDisabledEnforcement() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-mcp-egress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)

        // Session 1: aiEgressDisabled = true
        let blocked = try await store.createSession(
            title: "HR Compensation Review",
            scenario: .oneOnOne,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            preMeetingContext: "机密薪酬调整方案",
            aiEgressDisabled: true,
            startedAt: Date(timeIntervalSince1970: 1_765_460_000)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 12, audioFile: "chunks/1.m4a",
            status: .done, text: "关键词ALPHA：仅本地留存的敏感对话内容。"
        ), sessionId: blocked.sessionId)
        try await store.appendBookmark(Bookmark(
            id: "bm_secret", offsetSec: 8, note: "关键词ALPHA 敏感书签"
        ), sessionId: blocked.sessionId)
        let cardStore = CardStore(store: store)
        try await cardStore.appendCards([
            InsightCard(
                id: "card_secret", kind: .caution, title: "敏感卡片",
                body: "不应通过 MCP 暴露。",
                anchor: InsightCard.Anchor(sequenceStart: 1, sequenceEnd: 1, startOffsetSec: 5),
                source: "local"
            )
        ], sessionId: blocked.sessionId)
        let handoffsDir = await store.handoffsDirectory(for: blocked.sessionId)
        try FileManager.default.createDirectory(at: handoffsDir, withIntermediateDirectories: true)
        try Data("# Secret Handoff\n机密内容".utf8).write(to: handoffsDir.appendingPathComponent("secret_handoff.md"))

        // Session 2: aiEgressDisabled = false
        let allowed = try await store.createSession(
            title: "Public Tech Sync",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: false,
            startedAt: Date(timeIntervalSince1970: 1_765_470_000)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 12, audioFile: "chunks/1.m4a",
            status: .done, text: "关键词ALPHA：允许外发的技术讨论内容。"
        ), sessionId: allowed.sessionId)

        let handler = MCPProtocolHandler(store: store) // default allowEgressDisabledReads == false
        #expect(handler.allowEgressDisabledReads == false)

        func extractToolResult(_ response: JSONRPCResponse?) -> (text: String, isError: Bool) {
            let isErr = response?.result?.objectValue?["isError"]?.boolValue ?? false
            guard case .array(let content) = response?.result?.objectValue?["content"],
                  let text = content.first?.objectValue?["text"]?.stringValue else {
                return ("", isErr)
            }
            return (text, isErr)
        }

        // 1. All 4 content-reading tools MUST refuse the egress-disabled session
        let expectedMsg = MCPProtocolHandler.egressDisabledRefusalMessage
        for (idx, callPayload) in [
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"session_id":"\#(blocked.sessionId)"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_bookmarks","arguments":{"session_id":"\#(blocked.sessionId)"}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_cards","arguments":{"session_id":"\#(blocked.sessionId)"}}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_handoff","arguments":{"session_id":"\#(blocked.sessionId)","handoff_id":"secret_handoff.md"}}}"#
        ].enumerated() {
            let res = extractToolResult(try await callJSONRPC(handler: handler, payload: callPayload))
            #expect(res.isError == true, "Tool index \(idx) must refuse egress-disabled session")
            #expect(res.text.contains(expectedMsg))
            #expect(!res.text.contains("敏感对话内容"))
            #expect(!res.text.contains("敏感书签"))
            #expect(!res.text.contains("敏感卡片"))
            #expect(!res.text.contains("Secret Handoff"))
        }

        // 2. search_transcripts skips egress-disabled session and reports filtered_egress_disabled_sessions == 1
        let searchAll = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"关键词ALPHA"}}}"#
        ))
        #expect(searchAll.isError == false)
        let searchAllObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(searchAll.text.utf8))
        #expect(searchAllObj["count"] == .int(1))
        #expect(searchAllObj["filtered_egress_disabled_sessions"] == .int(1))
        #expect(searchAll.text.contains("允许外发的技术讨论内容"))
        #expect(!searchAll.text.contains("敏感对话内容"))
        #expect(!searchAll.text.contains("敏感书签"))

        // Scoped search on blocked session returns 0 hits and filtered_egress_disabled_sessions == 1
        let searchBlocked = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"关键词ALPHA","session_id":"\#(blocked.sessionId)"}}}"#
        ))
        #expect(searchBlocked.isError == false)
        let searchBlockedObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(searchBlocked.text.utf8))
        #expect(searchBlockedObj["count"] == .int(0))
        #expect(searchBlockedObj["filtered_egress_disabled_sessions"] == .int(1))

        // 3. list_sessions & get_session_status return metadata ONLY with explicit ai_egress_disabled and zero transcript leak
        let listRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":10}}}"#
        ))
        #expect(listRes.isError == false)
        #expect(!listRes.text.contains("敏感对话内容"))
        #expect(!listRes.text.contains("机密薪酬调整方案"))
        let listObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(listRes.text.utf8))
        let listedSessions = try #require(listObj["sessions"]?.arrayValue)
        let listedBlocked = try #require(listedSessions.first { $0.objectValue?["sessionId"] == .string(blocked.sessionId) })
        let listedAllowed = try #require(listedSessions.first { $0.objectValue?["sessionId"] == .string(allowed.sessionId) })
        #expect(listedBlocked.objectValue?["ai_egress_disabled"] == .bool(true))
        #expect(listedAllowed.objectValue?["ai_egress_disabled"] == .bool(false))

        let statusRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"get_session_status","arguments":{"session_id":"\#(blocked.sessionId)"}}}"#
        ))
        #expect(statusRes.isError == false)
        #expect(!statusRes.text.contains("敏感对话内容"))
        #expect(!statusRes.text.contains("机密薪酬调整方案"))
        let statusObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(statusRes.text.utf8))
        #expect(statusObj["ai_egress_disabled"] == .bool(true))
    }

    private func openIdleTCPSocket(port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: "connect", code: err)
        }
        return fd
    }

    private func sendRawTCP(port: UInt16, request: String) async throws -> String {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else { throw NSError(domain: "connect", code: Int(errno)) }

        let reqBytes = Array(request.utf8)
        _ = reqBytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            response.append(contentsOf: buffer[0..<n])
        }
        return String(data: response, encoding: .utf8) ?? ""
    }
}
