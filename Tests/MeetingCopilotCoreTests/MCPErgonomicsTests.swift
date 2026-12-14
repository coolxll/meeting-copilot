import Darwin
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("MCPErgonomics")
struct MCPErgonomicsTests {
    private func callJSONRPC(handler: MCPProtocolHandler, payload: String) async throws -> JSONRPCResponse? {
        guard let out = await handler.handleMessage(Data(payload.utf8)) else {
            return nil
        }
        return try JSONDecoder().decode(JSONRPCResponse.self, from: out)
    }

    private func extractToolResult(_ response: JSONRPCResponse?) -> (text: String, isError: Bool) {
        let isErr = response?.result?.objectValue?["isError"]?.boolValue ?? false
        guard case .array(let content) = response?.result?.objectValue?["content"],
              let text = content.first?.objectValue?["text"]?.stringValue else {
            return ("", isErr)
        }
        return (text, isErr)
    }

    private func makeLocalDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let comps = DateComponents(
            calendar: cal,
            timeZone: .current,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return cal.date(from: comps)!
    }

    // MARK: - 1. list_sessions: Date Range, Scenario, Pagination, Validation

    @Test("list_sessions supports cross-day from_date/to_date, scenario filter, pagination, and rejects invalid dates")
    func listSessionsDateRangeScenarioAndPagination() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ergo-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)

        // Create 5 sessions across 4 local calendar days with distinct scenarios
        let s1 = try await store.createSession(
            title: "Day 1 Tech Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            preMeetingContext: "PRIVATE_CONTEXT_SHOULD_NOT_LEAK",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 1, hour: 23, minute: 59, second: 0)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 1, endOffsetSec: 5, audioFile: "chunks/1.m4a",
            status: .done, text: "TRANSCRIPT_BODY_SHOULD_NOT_APPEAR_IN_LIST"
        ), sessionId: s1.sessionId)

        let s2 = try await store.createSession(
            title: "Day 2 Morning Tech Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 2, hour: 0, minute: 0, second: 0)
        )
        let s3 = try await store.createSession(
            title: "Day 2 Interview",
            scenario: .interview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 2, hour: 15, minute: 30, second: 0)
        )
        let s4 = try await store.createSession(
            title: "Day 3 Late Night Tech Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 3, hour: 23, minute: 59, second: 59)
        )
        let s5 = try await store.createSession(
            title: "Day 4 1v1 Sync",
            scenario: .oneOnOne,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 4, hour: 0, minute: 0, second: 1)
        )

        let handler = MCPProtocolHandler(store: store)

        // Verify tools/list advertises the new parameters on both list_sessions and search_transcripts
        let toolsListResp = try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        )
        let tools = try #require(toolsListResp?.result?.objectValue?["tools"]?.arrayValue)
        let listTool = try #require(tools.first { $0.objectValue?["name"] == .string("list_sessions") })
        let listProps = try #require(listTool.objectValue?["inputSchema"]?.objectValue?["properties"]?.objectValue)
        #expect(listProps["from_date"] != nil)
        #expect(listProps["to_date"] != nil)
        #expect(listProps["scenario"] != nil)
        #expect(listProps["offset"] != nil)
        #expect(listProps["limit"] != nil)

        let searchTool = try #require(tools.first { $0.objectValue?["name"] == .string("search_transcripts") })
        let searchProps = try #require(searchTool.objectValue?["inputSchema"]?.objectValue?["properties"]?.objectValue)
        #expect(searchProps["from_date"] != nil)
        #expect(searchProps["to_date"] != nil)
        #expect(searchProps["scenario"] != nil)
        #expect(searchProps["offset"] != nil)

        // 1. YYYY-MM-DD inclusive range: 2026-12-02 .. 2026-12-03 -> matches s4, s3, s2 (newest-first)
        let rangeRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":"2026-12-02","to_date":"2026-12-03"}}}"#
        ))
        #expect(rangeRes.isError == false)
        #expect(!rangeRes.text.contains("TRANSCRIPT_BODY_SHOULD_NOT_APPEAR_IN_LIST"))
        #expect(!rangeRes.text.contains("PRIVATE_CONTEXT_SHOULD_NOT_LEAK"))
        let rangeObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(rangeRes.text.utf8))
        #expect(rangeObj["total_matched"] == .int(3))
        #expect(rangeObj["count"] == .int(3))
        #expect(rangeObj["offset"] == .int(0))
        #expect(rangeObj["has_more"] == .bool(false))
        let rangeIDs = (rangeObj["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["sessionId"]?.stringValue }
        #expect(rangeIDs == [s4.sessionId, s3.sessionId, s2.sessionId])

        // 2. Scenario filter + date range: only tech_review in 2026-12-02 .. 2026-12-03 -> s4, s2
        let scenarioRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":"2026-12-02","to_date":"2026-12-03","scenario":"tech_review"}}}"#
        ))
        #expect(scenarioRes.isError == false)
        let scenarioObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(scenarioRes.text.utf8))
        #expect(scenarioObj["total_matched"] == .int(2))
        let scenarioIDs = (scenarioObj["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["sessionId"]?.stringValue }
        #expect(scenarioIDs == [s4.sessionId, s2.sessionId])

        // 3. ISO-8601 exact timestamp boundaries
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFrom = isoFormatter.string(from: s3.startedAt)
        let isoTo = isoFormatter.string(from: s4.startedAt)
        let isoRes = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":"\#(isoFrom)","to_date":"\#(isoTo)"}}}"#
        ))
        #expect(isoRes.isError == false)
        let isoObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(isoRes.text.utf8))
        let isoIDs = (isoObj["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["sessionId"]?.stringValue }
        #expect(isoIDs == [s4.sessionId, s3.sessionId])

        // 4. Pagination across all 5 sessions with limit=2: offsets 0, 2, 4, 6
        let page1 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":2,"offset":0}}}"#
        )).text.utf8))
        #expect(page1["total_matched"] == .int(5))
        #expect(page1["offset"] == .int(0))
        #expect(page1["count"] == .int(2))
        #expect(page1["has_more"] == .bool(true))

        let page2 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":2,"offset":2}}}"#
        )).text.utf8))
        #expect(page2["total_matched"] == .int(5))
        #expect(page2["offset"] == .int(2))
        #expect(page2["count"] == .int(2))
        #expect(page2["has_more"] == .bool(true))

        let page3 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":2,"offset":4}}}"#
        )).text.utf8))
        #expect(page3["total_matched"] == .int(5))
        #expect(page3["offset"] == .int(4))
        #expect(page3["count"] == .int(1))
        #expect(page3["has_more"] == .bool(false))

        let page4 = try JSONDecoder().decode([String: JSONValue].self, from: Data(extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":2,"offset":6}}}"#
        )).text.utf8))
        #expect(page4["total_matched"] == .int(5))
        #expect(page4["offset"] == .int(6))
        #expect(page4["count"] == .int(0))
        #expect(page4["has_more"] == .bool(false))

        let allPagedIDs = [page1, page2, page3].flatMap { page in
            (page["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["sessionId"]?.stringValue }
        }
        #expect(allPagedIDs == [s5.sessionId, s4.sessionId, s3.sessionId, s2.sessionId, s1.sessionId])

        // 5. Invalid date strings & invalid scenario MUST return clear MCP tool errors
        for invalidPayload in [
            #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":"not-a-date"}}}"#,
            #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":"2026-02-30"}}}"#,
            #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"list_sessions","arguments":{"to_date":"2026-13-01"}}}"#,
            #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"list_sessions","arguments":{"to_date":""}}}"#,
            #"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":20261201}}}"#,
            #"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"list_sessions","arguments":{"scenario":"nonexistent_scenario"}}}"#
        ] {
            let errRes = extractToolResult(try await callJSONRPC(handler: handler, payload: invalidPayload))
            #expect(errRes.isError == true, "Expected MCP tool error for payload: \(invalidPayload)")
            #expect(!errRes.text.isEmpty)
        }
    }

    // MARK: - 2. search_transcripts: Pre-filtered Date Range, Scenario & Pagination

    @Test("search_transcripts filters sessions by date range and scenario before reading transcripts and paginates stably")
    func searchTranscriptsDateRangeScenarioAndPagination() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ergo-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)

        // Session A: 2026-12-01 (excluded by from_date=2026-12-05)
        let sOld = try await store.createSession(
            title: "Old Sprint",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 1, hour: 10, minute: 0)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 10, audioFile: "chunks/1.m4a",
            status: .done, text: "回眸关键词 old-hit-0"
        ), sessionId: sOld.sessionId)

        // Session B: 2026-12-05 tech_review (3 hits: 1 bookmark + 2 segments)
        let sMatch1 = try await store.createSession(
            title: "Dec 5 Tech Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 5, hour: 11, minute: 0)
        )
        try await store.appendBookmark(Bookmark(id: "bm_1", offsetSec: 12, note: "回眸关键词 bm-hit-1"), sessionId: sMatch1.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 10, endOffsetSec: 20, audioFile: "chunks/1.m4a",
            status: .done, text: "回眸关键词 seg-hit-2"
        ), sessionId: sMatch1.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 25, endOffsetSec: 35, audioFile: "chunks/2.m4a",
            status: .done, text: "回眸关键词 seg-hit-3"
        ), sessionId: sMatch1.sessionId)

        // Session C: 2026-12-06 interview (excluded when scenario=tech_review)
        let sOtherScenario = try await store.createSession(
            title: "Dec 6 Interview",
            scenario: .interview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 6, hour: 14, minute: 0)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 5, endOffsetSec: 10, audioFile: "chunks/1.m4a",
            status: .done, text: "回眸关键词 interview-hit"
        ), sessionId: sOtherScenario.sessionId)

        // Session D: 2026-12-07 tech_review (2 hits)
        let sMatch2 = try await store.createSession(
            title: "Dec 7 Tech Review",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: makeLocalDate(year: 2026, month: 12, day: 7, hour: 16, minute: 0)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 8, endOffsetSec: 15, audioFile: "chunks/1.m4a",
            status: .done, text: "回眸关键词 latest-hit-1"
        ), sessionId: sMatch2.sessionId)
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00002_me", sequence: 2, speaker: .me,
            startOffsetSec: 20, endOffsetSec: 30, audioFile: "chunks/2.m4a",
            status: .done, text: "回眸关键词 latest-hit-2"
        ), sessionId: sMatch2.sessionId)

        let handler = MCPProtocolHandler(store: store)

        // Filter: from_date=2026-12-05, to_date=2026-12-07, scenario=tech_review -> 5 total hits (2 from Dec 7 + 3 from Dec 5)
        let p1Res = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"回眸关键词","from_date":"2026-12-05","to_date":"2026-12-07","scenario":"tech_review","limit":2,"offset":0}}}"#
        ))
        #expect(p1Res.isError == false)
        let p1Obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(p1Res.text.utf8))
        #expect(p1Obj["total_matched"] == .int(5))
        #expect(p1Obj["count"] == .int(2))
        #expect(p1Obj["offset"] == .int(0))
        #expect(p1Obj["has_more"] == .bool(true))

        let p2Res = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"回眸关键词","from_date":"2026-12-05","to_date":"2026-12-07","scenario":"tech_review","limit":2,"offset":2}}}"#
        ))
        let p2Obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(p2Res.text.utf8))
        #expect(p2Obj["total_matched"] == .int(5))
        #expect(p2Obj["count"] == .int(2))
        #expect(p2Obj["offset"] == .int(2))
        #expect(p2Obj["has_more"] == .bool(true))

        let p3Res = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"回眸关键词","from_date":"2026-12-05","to_date":"2026-12-07","scenario":"tech_review","limit":2,"offset":4}}}"#
        ))
        let p3Obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(p3Res.text.utf8))
        #expect(p3Obj["total_matched"] == .int(5))
        #expect(p3Obj["count"] == .int(1))
        #expect(p3Obj["offset"] == .int(4))
        #expect(p3Obj["has_more"] == .bool(false))

        let collectedTexts = [p1Obj, p2Obj, p3Obj].flatMap { obj in
            (obj["hits"]?.arrayValue ?? []).compactMap { $0.objectValue?["text"]?.stringValue }
        }
        #expect(collectedTexts == [
            "回眸关键词 latest-hit-1",
            "回眸关键词 latest-hit-2",
            "回眸关键词 bm-hit-1",
            "回眸关键词 seg-hit-2",
            "回眸关键词 seg-hit-3"
        ])
        #expect(!collectedTexts.contains { $0.contains("old-hit-0") || $0.contains("interview-hit") })

        // Scoped session_id outside date filter returns 0 hits without reading transcript
        let scopedMiss = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"回眸关键词","session_id":"\#(sOld.sessionId)","from_date":"2026-12-05"}}}"#
        ))
        #expect(scopedMiss.isError == false)
        let scopedMissObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(scopedMiss.text.utf8))
        #expect(scopedMissObj["total_matched"] == .int(0))
        #expect(scopedMissObj["count"] == .int(0))
        #expect(scopedMissObj["has_more"] == .bool(false))

        // Invalid date string on search_transcripts returns MCP tool error
        let invalidDate = extractToolResult(try await callJSONRPC(
            handler: handler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"回眸关键词","to_date":"2026-99-99"}}}"#
        ))
        #expect(invalidDate.isError == true)
    }

    // MARK: - 3. MCPAccessAuditStore: Privacy, Ring Cap, 0600, stdio + http

    @Test("MCPAccessAuditStore records ok/blocked/error, enforces 100-entry ring cap, sets 0600 permissions, and leaks zero private content")
    func auditStorePrivacyRingCapAndPermissions() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ergo-audit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = SessionStore(baseDirectory: baseDir)
        let secretTitle = "UltraConfidentialMerger2026"
        let secretTranscript = "SECRET_TRANSCRIPT_PAYLOAD_DO_NOT_AUDIT_777"
        let secretQuery = "SECRET_QUERY_STRING_DO_NOT_AUDIT_888"
        let secretBearerToken = "SECRET_HTTP_BEARER_TOKEN_DO_NOT_AUDIT_999"

        let normalSession = try await store.createSession(
            title: secretTitle,
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            startedAt: Date(timeIntervalSince1970: 1_765_460_000)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 1, endOffsetSec: 5, audioFile: "chunks/1.m4a",
            status: .done, text: "\(secretTranscript) \(secretQuery)"
        ), sessionId: normalSession.sessionId)

        let blockedSession = try await store.createSession(
            title: "Blocked HR Session",
            scenario: .oneOnOne,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "auto",
            aiEgressDisabled: true,
            startedAt: Date(timeIntervalSince1970: 1_765_470_000)
        )
        try await store.appendSegment(TranscriptSegment(
            chunkId: "00001_remote", sequence: 1, speaker: .remote,
            startOffsetSec: 1, endOffsetSec: 5, audioFile: "chunks/1.m4a",
            status: .done, text: "Blocked body content"
        ), sessionId: blockedSession.sessionId)

        let auditStore = MCPAccessAuditStore(baseDirectory: baseDir)
        let stdioHandler = MCPProtocolHandler(
            store: store,
            auditStore: auditStore,
            transportName: "stdio"
        )

        // Non-tools/call RPCs must NOT be logged
        _ = try await callJSONRPC(handler: stdioHandler, payload: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        _ = try await callJSONRPC(handler: stdioHandler, payload: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        #expect(await auditStore.recent(limit: 20).isEmpty)

        // 0. Initialize stdio handler with clientInfo so subsequent calls record source client
        _ = try await callJSONRPC(
            handler: stdioHandler,
            payload: #"{"jsonrpc":"2.0","id":10,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"claude-code","version":"1.2.3"}}}"#
        )
        #expect(await auditStore.recent(limit: 20).isEmpty)

        // 1. OK call: search_transcripts with secret query
        let searchResp = extractToolResult(try await callJSONRPC(
            handler: stdioHandler,
            payload: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"\#(secretQuery)"}}}"#
        ))
        #expect(searchResp.isError == false)

        // 2. BLOCKED call: get_live_transcript on egress-disabled session
        let blockedResp = extractToolResult(try await callJSONRPC(
            handler: stdioHandler,
            payload: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_live_transcript","arguments":{"session_id":"\#(blockedSession.sessionId)"}}}"#
        ))
        #expect(blockedResp.isError == true)

        // 3. ERROR call: invalid date on list_sessions
        let errorResp = extractToolResult(try await callJSONRPC(
            handler: stdioHandler,
            payload: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_sessions","arguments":{"from_date":"bad-date"}}}"#
        ))
        #expect(errorResp.isError == true)

        // 4. HTTP transport call via LocalHTTPMCPServer with Bearer token & User-Agent
        let httpHandler = MCPProtocolHandler(store: store) // no explicit auditStore; server wires baseDir audit store with transport="http"
        let testPort = UInt16.random(in: 49200...54700)
        let server = LocalHTTPMCPServer(
            port: testPort,
            handler: httpHandler,
            authToken: secretBearerToken
        )
        try await server.start()
        defer { Task { await server.stop() } }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(testPort)/mcp")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(secretBearerToken)", forHTTPHeaderField: "Authorization")
        req.setValue("CodexCLI/0.9 (macOS)", forHTTPHeaderField: "User-Agent")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"list_sessions","arguments":{"limit":10}}}"#.utf8)
        let (_, httpResp) = try await URLSession(configuration: .ephemeral).data(for: req)
        #expect((httpResp as? HTTPURLResponse)?.statusCode == 200)
        await server.stop()

        // Verify recorded entries (newest-first)
        let recent = await auditStore.recent(limit: 20)
        #expect(recent.count == 4)
        #expect(recent[0].transport == "http")
        #expect(recent[0].toolName == "list_sessions")
        #expect(recent[0].status == "ok")
        #expect(recent[0].resultCount == 2)
        #expect(recent[0].clientName == "CodexCLI/0.9")

        #expect(recent[1].transport == "stdio")
        #expect(recent[1].toolName == "list_sessions")
        #expect(recent[1].status == "error")
        #expect(recent[1].resultCount == nil)
        #expect(recent[1].clientName == "claude-code/1.2.3")

        #expect(recent[2].transport == "stdio")
        #expect(recent[2].toolName == "get_live_transcript")
        #expect(recent[2].status == "blocked")
        #expect(recent[2].resultCount == nil)

        #expect(recent[3].transport == "stdio")
        #expect(recent[3].toolName == "search_transcripts")
        #expect(recent[3].status == "ok")
        #expect(recent[3].resultCount == 1)

        // Verify POSIX 0600 permissions & HARD PRIVACY INVARIANT on raw JSONL disk file
        let auditURL = baseDir.appendingPathComponent("mcp_access_audit.jsonl")
        let attrs = try FileManager.default.attributesOfItem(atPath: auditURL.path)
        let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPerms == 0o600)

        let rawAuditContent = try String(contentsOf: auditURL, encoding: .utf8)
        #expect(!rawAuditContent.contains(secretQuery))
        #expect(!rawAuditContent.contains(secretTranscript))
        #expect(!rawAuditContent.contains(secretTitle))
        #expect(!rawAuditContent.contains(secretBearerToken))
        #expect(!rawAuditContent.contains(baseDir.path))
        #expect(!rawAuditContent.contains(normalSession.sessionId))
        #expect(!rawAuditContent.contains(blockedSession.sessionId))

        // Verify 100-entry ring buffer cap & clear()
        await auditStore.clear()
        #expect(await auditStore.recent(limit: 20).isEmpty)

        for i in 1...125 {
            await auditStore.record(MCPAccessAuditEntry(
                timestamp: Date(timeIntervalSince1970: 1_765_500_000 + Double(i)),
                transport: i % 2 == 0 ? "http" : "stdio",
                toolName: "list_sessions",
                status: "ok",
                resultCount: i
            ))
        }

        let cappedRaw = try String(contentsOf: auditURL, encoding: .utf8)
        let lineCount = cappedRaw.split(whereSeparator: \.isNewline).count
        #expect(lineCount == 100)

        let allRetained = await auditStore.recent(limit: 200)
        #expect(allRetained.count == 100)
        #expect(allRetained.first?.resultCount == 125)
        #expect(allRetained.last?.resultCount == 26)

        let top5 = await auditStore.recent(limit: 5)
        #expect(top5.map(\.resultCount) == [125, 124, 123, 122, 121])

        let cappedPerms = (try FileManager.default.attributesOfItem(atPath: auditURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(cappedPerms == 0o600)

        await auditStore.clear()
        #expect(await auditStore.recent(limit: 20).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: auditURL.path))
    }

    // MARK: - 4. MCPConfigSnippetGenerator: JSON, Escaped TOML, CLI & Path Resolution

    @Test("MCPConfigSnippetGenerator produces valid JSON and escaped TOML for paths with spaces and quotes")
    func configSnippetGeneratorJSONTOMLAndBinaryResolution() throws {
        #expect(MCPClientTarget.allCases == [.codex, .claudeCode, .cursor, .genericJSON])

        let trickyPath = #"/Users/demo/My Apps/Meeting "Copilot"\Beta $1/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp"#

        // 1. JSON targets (.claudeCode, .cursor, .genericJSON) MUST parse strictly and preserve exact binary path
        for target in [MCPClientTarget.claudeCode, .cursor, .genericJSON] {
            let snippet = MCPConfigSnippetGenerator.snippet(for: target, binaryPath: trickyPath)
            #expect(!snippet.contains("http://"))
            #expect(!snippet.contains("47821"))

            let parsed = try JSONDecoder().decode(JSONValue.self, from: Data(snippet.utf8))
            let servers = try #require(parsed.objectValue?["mcpServers"]?.objectValue)
            let server = try #require(servers["meeting-copilot"]?.objectValue)
            #expect(server["command"] == .string(trickyPath))
            #expect(server["args"] == .array([]))
        }

        // 2. Codex TOML target MUST contain valid section header and properly escaped TOML basic string
        let codexSnippet = MCPConfigSnippetGenerator.snippet(for: .codex, binaryPath: trickyPath)
        #expect(codexSnippet.contains("[mcp_servers.meeting_copilot]"))
        #expect(codexSnippet.contains("args = []"))
        #expect(!codexSnippet.contains("http://"))

        let commandLine = try #require(
            codexSnippet.split(whereSeparator: \.isNewline).first { $0.hasPrefix("command = ") }
        )
        let quotedValue = String(commandLine.dropFirst("command = ".count))
        #expect(quotedValue.hasPrefix("\"") && quotedValue.hasSuffix("\""))
        // A valid TOML basic string with only standard JSON-compatible escapes (\\, \", \n, \t, etc.) decodes cleanly as a JSON string
        let decodedCommand = try JSONDecoder().decode(String.self, from: Data(quotedValue.utf8))
        #expect(decodedCommand == trickyPath)

        // Control characters in TOML basic string escaping
        let escapedControl = MCPConfigSnippetGenerator.escapeTOMLBasicString("a\"b\\c\nd\te\u{0007}")
        #expect(escapedControl == #"a\"b\\c\nd\te\u0007"#)

        // 3. Claude Code one-line CLI helper
        let cliSimple = MCPConfigSnippetGenerator.claudeCodeCLICommand(
            binaryPath: "/Applications/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp"
        )
        #expect(cliSimple == #"claude mcp add --transport stdio meeting-copilot -- "/Applications/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp""#)

        let cliTricky = MCPConfigSnippetGenerator.claudeCodeCLICommand(binaryPath: trickyPath)
        #expect(cliTricky.hasPrefix("claude mcp add --transport stdio meeting-copilot -- \""))
        #expect(cliTricky.contains(#"\"Copilot\""#))
        #expect(cliTricky.contains(#"\\Beta"#))
        #expect(cliTricky.contains(#"\$1"#))

        // 4. resolveHelperBinaryPath inside .app bundle vs dev build vs fallback
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mc-ergo-bin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 4a. Real executable inside .app bundle
        let appBundle = tempRoot.appendingPathComponent("MeetingCopilot.app", isDirectory: true)
        let bundledBinDir = appBundle.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bundledBinDir, withIntermediateDirectories: true)
        let bundledBin = bundledBinDir.appendingPathComponent("meeting-copilot-mcp")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bundledBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledBin.path)

        let resolvedBundled = MCPConfigSnippetGenerator.resolveHelperBinaryPath(bundlePath: appBundle.path)
        #expect(resolvedBundled == bundledBin.path)

        // 4b. Synthetic .app path without fallback resolves to <bundle>/Contents/Resources/bin/meeting-copilot-mcp
        let syntheticApp = "/Users/demo/My Apps/MeetingCopilot.app"
        #expect(
            MCPConfigSnippetGenerator.resolveHelperBinaryPath(bundlePath: syntheticApp, fallbackRepoDistPath: nil)
            == "/Users/demo/My Apps/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp"
        )

        // 4c. Non-.app directory with sibling executable (e.g. .build/debug)
        let devBuildDir = tempRoot.appendingPathComponent("debug", isDirectory: true)
        try FileManager.default.createDirectory(at: devBuildDir, withIntermediateDirectories: true)
        let siblingBin = devBuildDir.appendingPathComponent("meeting-copilot-mcp")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: siblingBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: siblingBin.path)
        #expect(
            MCPConfigSnippetGenerator.resolveHelperBinaryPath(bundlePath: devBuildDir.path, fallbackRepoDistPath: nil)
            == siblingBin.path
        )

        // 4d. Fallback path when running outside .app with no sibling executable
        let emptyDir = tempRoot.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        #expect(
            MCPConfigSnippetGenerator.resolveHelperBinaryPath(
                bundlePath: emptyDir.path,
                fallbackRepoDistPath: "/repo/dist/MeetingCopilot.app"
            )
            == "/repo/dist/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp"
        )

        // 4e. Ultimate default fallback
        #expect(
            MCPConfigSnippetGenerator.resolveHelperBinaryPath(bundlePath: nil, fallbackRepoDistPath: nil)
            == "/Applications/MeetingCopilot.app/Contents/Resources/bin/meeting-copilot-mcp"
        )
    }
}
