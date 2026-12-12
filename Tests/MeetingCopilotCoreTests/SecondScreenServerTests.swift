import Darwin
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("LocalSecondScreenServer")
struct SecondScreenServerTests {
    // MARK: - Helpers

    private actor StateBox {
        var snapshot: SecondScreenStateSnapshot

        init(_ initial: SecondScreenStateSnapshot) {
            self.snapshot = initial
        }

        func get() -> SecondScreenStateSnapshot { snapshot }

        func setAIEgressDisabled(_ disabled: Bool) {
            snapshot.aiEgressDisabled = disabled
        }
    }

    private actor ActionRecorder {
        struct Entry: Sendable, Equatable {
            let action: SecondScreenAction
            let text: String?
        }

        var entries: [Entry] = []

        func record(_ action: SecondScreenAction, text: String?) -> (ok: Bool, message: String) {
            entries.append(Entry(action: action, text: text))
            return (true, "executed:\(action.rawValue)")
        }

        func snapshot() -> [Entry] { entries }
    }

    private func makeIsolatedURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }

    private func makeSampleSnapshot(aiEgressDisabled: Bool = false) -> SecondScreenStateSnapshot {
        SecondScreenStateSnapshot(
            sessionTitle: "Q4 架构评审 · 支付网关",
            isRecording: true,
            isPaused: false,
            isReplaySimulating: false,
            aiEgressDisabled: aiEgressDisabled,
            elapsedTime: "12:34",
            stanceLabel: "架构评审",
            interventionLabel: "仅 P0 阻断",
            meTalkPercent: 42,
            remoteTalkPercent: 58,
            shouldNudgeMonologue: false,
            pendingQuestion: "如果双写切流期间主库抖动，你们怎么保证不丢账？",
            isRunningTacticalAsk: false,
            steeringAnchors: ["守住灰度 10% 上限", "不承诺本周全量"],
            cards: [
                SecondScreenCardDTO(
                    id: "card-p0",
                    kind: "caution",
                    priority: "p0",
                    title: "双写幂等键缺失风险",
                    body: "切流期必须用全局唯一业务单号做幂等去重，否则重试会造成重复扣款。",
                    createdAtISO: "2026-12-12T08:15:00Z"
                ),
                SecondScreenCardDTO(
                    id: "card-concept",
                    kind: "concept",
                    priority: nil,
                    title: "Outbox 事务发件箱",
                    body: "本地事务落库与事件表同事务提交，异步投递确保最终一致。",
                    createdAtISO: "2026-12-12T08:16:10Z"
                )
            ],
            recentSegments: [
                SecondScreenSegmentDTO(
                    sequence: 1,
                    speakerLabel: "对方",
                    text: "如果双写切流期间主库抖动，你们怎么保证不丢账？",
                    timestampText: "12:28"
                ),
                SecondScreenSegmentDTO(
                    sequence: 2,
                    speakerLabel: "我",
                    text: "我们用本地 Outbox 表和幂等键兜底。",
                    timestampText: "12:33"
                )
            ]
        )
    }

    private func openIdleTCPSocket(port: Int) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "socket", code: Int(errno))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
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

    private func sendRawTCP(port: Int, request: String) throws -> String {
        let fd = try openIdleTCPSocket(port: port)
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let payload = Data(request.utf8)
        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.send(fd, base.advanced(by: sent), payload.count - sent, 0)
                guard n > 0 else { throw NSError(domain: "send", code: Int(errno)) }
                sent += n
            }
        }

        var received = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            received.append(contentsOf: buf[0..<n])
        }
        return String(data: received, encoding: .utf8) ?? ""
    }

    // MARK: - Auth, Live HTML, State JSON & Actions

    @Test("Enforces 401 on missing/invalid tokens, serves secure /live HTML with HttpOnly cookie, and returns exact state snapshot")
    func authLiveHTMLAndStateSnapshot() async throws {
        let initialSnapshot = makeSampleSnapshot(aiEgressDisabled: false)
        let stateBox = StateBox(initialSnapshot)
        let recorder = ActionRecorder()

        let server = LocalSecondScreenServer(
            port: 0,
            bindLocalhostOnly: true,
            stateProvider: { await stateBox.get() },
            actionHandler: { action, text in await recorder.record(action, text: text) }
        )

        try await server.start()
        defer { Task { await server.stop() } }

        let port = await server.actualPort
        let lanAddress = await server.lanAddress
        let token = try #require(await server.pairingToken)
        let pairingURL = await server.pairingURL

        #expect(await server.running == true)
        #expect(port > 0)
        #expect(lanAddress == "127.0.0.1")
        #expect(token.count == 64)
        #expect(pairingURL == "http://127.0.0.1:\(port)/live?t=\(token)")

        let session = makeIsolatedURLSession()
        let baseURL = "http://127.0.0.1:\(port)"

        // 1. Unauthenticated GET /live, GET /api/state, POST /api/action -> 401
        let (_, liveNoAuth) = try await session.data(from: URL(string: "\(baseURL)/live")!)
        #expect((liveNoAuth as? HTTPURLResponse)?.statusCode == 401)

        let (_, stateNoAuth) = try await session.data(from: URL(string: "\(baseURL)/api/state")!)
        let stateNoAuthHTTP = try #require(stateNoAuth as? HTTPURLResponse)
        #expect(stateNoAuthHTTP.statusCode == 401)
        #expect(stateNoAuthHTTP.value(forHTTPHeaderField: "WWW-Authenticate") == "Bearer")

        var actionNoAuthReq = URLRequest(url: URL(string: "\(baseURL)/api/action")!)
        actionNoAuthReq.httpMethod = "POST"
        actionNoAuthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        actionNoAuthReq.httpBody = Data(#"{"action":"what_to_say"}"#.utf8)
        let (_, actionNoAuth) = try await session.data(for: actionNoAuthReq)
        #expect((actionNoAuth as? HTTPURLResponse)?.statusCode == 401)

        // 2. Invalid tokens across query, Bearer, and Cookie -> 401
        let (_, liveBadQuery) = try await session.data(from: URL(string: "\(baseURL)/live?t=deadbeef")!)
        #expect((liveBadQuery as? HTTPURLResponse)?.statusCode == 401)

        var stateBadBearer = URLRequest(url: URL(string: "\(baseURL)/api/state")!)
        stateBadBearer.setValue("Bearer wrong-token-value", forHTTPHeaderField: "Authorization")
        let (_, stateBadBearerResp) = try await session.data(for: stateBadBearer)
        #expect((stateBadBearerResp as? HTTPURLResponse)?.statusCode == 401)

        var stateBadCookie = URLRequest(url: URL(string: "\(baseURL)/api/state")!)
        stateBadCookie.setValue("mc_ss_token=wrong-cookie", forHTTPHeaderField: "Cookie")
        let (_, stateBadCookieResp) = try await session.data(for: stateBadCookie)
        #expect((stateBadCookieResp as? HTTPURLResponse)?.statusCode == 401)

        var actionBadBearer = actionNoAuthReq
        actionBadBearer.setValue("Bearer wrong-token", forHTTPHeaderField: "Authorization")
        let (_, actionBadBearerResp) = try await session.data(for: actionBadBearer)
        #expect((actionBadBearerResp as? HTTPURLResponse)?.statusCode == 401)

        // 3. Valid token GET /live?t=... -> 200 OK + HttpOnly; SameSite=Strict cookie + CSP + no token leak in HTML
        let (liveData, liveResp) = try await session.data(from: URL(string: pairingURL)!)
        let liveHTTP = try #require(liveResp as? HTTPURLResponse)
        #expect(liveHTTP.statusCode == 200)
        let setCookie = try #require(liveHTTP.value(forHTTPHeaderField: "Set-Cookie"))
        #expect(setCookie.contains("mc_ss_token=\(token)"))
        #expect(setCookie.contains("HttpOnly"))
        #expect(setCookie.contains("SameSite=Strict"))
        #expect(setCookie.contains("Path=/"))

        let cacheControl = try #require(liveHTTP.value(forHTTPHeaderField: "Cache-Control"))
        #expect(cacheControl.contains("no-store"))

        let csp = try #require(liveHTTP.value(forHTTPHeaderField: "Content-Security-Policy"))
        #expect(csp.contains("default-src 'self' 'unsafe-inline'"))
        #expect(csp.contains("connect-src 'self'"))

        let html = try #require(String(data: liveData, encoding: .utf8))
        #expect(html.contains("<!doctype html>"))
        #expect(html.contains("viewport-fit=cover"))
        #expect(html.contains("💬 怎么回"))
        #expect(html.contains("❓ 犀利追问"))
        #expect(html.contains("⏪ 近2分速览"))
        #expect(html.contains("💡 找更优解"))
        #expect(html.contains("✨ 扩写论点"))
        #expect(html.contains("📌 记锚点"))
        // Security invariant: ephemeral token MUST NOT be interpolated anywhere in the HTML/JS body.
        #expect(!html.contains(token))
        // Security invariant: zero external CDN links.
        #expect(!html.contains("https://"))
        #expect(!html.contains("http://"))

        // 3b. Subsequent GET /live authenticated via Cookie (without ?t=) also returns 200
        var liveCookieReq = URLRequest(url: URL(string: "\(baseURL)/live")!)
        liveCookieReq.setValue("other=1; mc_ss_token=\(token); trailing=2", forHTTPHeaderField: "Cookie")
        let (_, liveCookieResp) = try await session.data(for: liveCookieReq)
        #expect((liveCookieResp as? HTTPURLResponse)?.statusCode == 200)

        // 4. GET /api/state via Bearer, Cookie, and ?t= all return exact SecondScreenStateSnapshot JSON
        var stateBearerReq = URLRequest(url: URL(string: "\(baseURL)/api/state")!)
        stateBearerReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (stateBearerData, stateBearerResp) = try await session.data(for: stateBearerReq)
        #expect((stateBearerResp as? HTTPURLResponse)?.statusCode == 200)
        let decodedBearer = try JSONDecoder().decode(SecondScreenStateSnapshot.self, from: stateBearerData)
        #expect(decodedBearer == initialSnapshot)

        var stateCookieReq = URLRequest(url: URL(string: "\(baseURL)/api/state")!)
        stateCookieReq.setValue("mc_ss_token=\(token)", forHTTPHeaderField: "Cookie")
        let (stateCookieData, stateCookieResp) = try await session.data(for: stateCookieReq)
        #expect((stateCookieResp as? HTTPURLResponse)?.statusCode == 200)
        let decodedCookie = try JSONDecoder().decode(SecondScreenStateSnapshot.self, from: stateCookieData)
        #expect(decodedCookie == initialSnapshot)

        let (stateQueryData, stateQueryResp) = try await session.data(from: URL(string: "\(baseURL)/api/state?t=\(token)")!)
        #expect((stateQueryResp as? HTTPURLResponse)?.statusCode == 200)
        let decodedQuery = try JSONDecoder().decode(SecondScreenStateSnapshot.self, from: stateQueryData)
        #expect(decodedQuery == initialSnapshot)
    }

    // MARK: - Action Dispatch & AI Egress Gate

    @Test("POST /api/action dispatches actions and enforces aiEgressDisabled 403 gate while allowing local anchor & bookmark")
    func actionDispatchAndAIEgressGate() async throws {
        let stateBox = StateBox(makeSampleSnapshot(aiEgressDisabled: false))
        let recorder = ActionRecorder()

        let server = LocalSecondScreenServer(
            port: 0,
            bindLocalhostOnly: true,
            stateProvider: { await stateBox.get() },
            actionHandler: { action, text in await recorder.record(action, text: text) }
        )

        try await server.start()
        defer { Task { await server.stop() } }

        let port = await server.actualPort
        let token = try #require(await server.pairingToken)
        let session = makeIsolatedURLSession()
        let actionURL = URL(string: "http://127.0.0.1:\(port)/api/action")!

        // 1. Query-only ?t= is NOT accepted for POST /api/action (must use Bearer or Cookie)
        var queryOnlyPost = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/action?t=\(token)")!)
        queryOnlyPost.httpMethod = "POST"
        queryOnlyPost.setValue("application/json", forHTTPHeaderField: "Content-Type")
        queryOnlyPost.httpBody = Data(#"{"action":"what_to_say"}"#.utf8)
        let (_, queryOnlyResp) = try await session.data(for: queryOnlyPost)
        #expect((queryOnlyResp as? HTTPURLResponse)?.statusCode == 401)

        // 2. Valid Bearer POST what_to_say -> 200 & invokes handler
        var whatToSayReq = URLRequest(url: actionURL)
        whatToSayReq.httpMethod = "POST"
        whatToSayReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        whatToSayReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        whatToSayReq.httpBody = Data(#"{"action":"what_to_say"}"#.utf8)
        let (wtsData, wtsResp) = try await session.data(for: whatToSayReq)
        #expect((wtsResp as? HTTPURLResponse)?.statusCode == 200)
        let wtsJSON = try JSONDecoder().decode([String: JSONValue].self, from: wtsData)
        #expect(wtsJSON["ok"] == .bool(true))
        #expect(wtsJSON["message"] == .string("executed:what_to_say"))

        // 3. Valid Cookie POST add_anchor with text -> 200 & invokes handler
        var anchorReq = URLRequest(url: actionURL)
        anchorReq.httpMethod = "POST"
        anchorReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        anchorReq.setValue("mc_ss_token=\(token)", forHTTPHeaderField: "Cookie")
        anchorReq.httpBody = Data(#"{"action":"add_anchor","text":"坚持下周二再切 50% 流量"}"#.utf8)
        let (anchorData, anchorResp) = try await session.data(for: anchorReq)
        #expect((anchorResp as? HTTPURLResponse)?.statusCode == 200)
        let anchorJSON = try JSONDecoder().decode([String: JSONValue].self, from: anchorData)
        #expect(anchorJSON["ok"] == .bool(true))

        let entriesBeforeGate = await recorder.snapshot()
        #expect(entriesBeforeGate == [
            ActionRecorder.Entry(action: .whatToSay, text: nil),
            ActionRecorder.Entry(action: .addAnchor, text: "坚持下周二再切 50% 流量")
        ])

        // 4. Enable aiEgressDisabled == true -> ALL AI actions return 403 without invoking actionHandler
        await stateBox.setAIEgressDisabled(true)

        let aiActions: [SecondScreenAction] = [
            .whatToSay, .sharpFollowUp, .recap2Min, .betterSolution, .expandThought
        ]
        for aiAction in aiActions {
            var req = URLRequest(url: actionURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = Data("{\"action\":\"\(aiAction.rawValue)\",\"text\":\"sample\"}".utf8)
            let (data, resp) = try await session.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 403, "Expected 403 for \(aiAction.rawValue)")
            let json = try JSONDecoder().decode([String: JSONValue].self, from: data)
            #expect(json["ok"] == .bool(false))
            #expect(json["error"] == .string("本场已关闭 AI 外发"))
        }

        // Handler MUST NOT have received any of the blocked AI actions.
        #expect(await recorder.snapshot().count == 2)

        // 5. Local-only actions (add_anchor & add_bookmark) MUST STILL succeed with 200 when aiEgressDisabled == true!
        var localAnchorReq = URLRequest(url: actionURL)
        localAnchorReq.httpMethod = "POST"
        localAnchorReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        localAnchorReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        localAnchorReq.httpBody = Data(#"{"action":"add_anchor","text":"离线本地锚点"}"#.utf8)
        let (localAnchorData, localAnchorResp) = try await session.data(for: localAnchorReq)
        #expect((localAnchorResp as? HTTPURLResponse)?.statusCode == 200)
        let localAnchorJSON = try JSONDecoder().decode([String: JSONValue].self, from: localAnchorData)
        #expect(localAnchorJSON["ok"] == .bool(true))

        var bookmarkReq = URLRequest(url: actionURL)
        bookmarkReq.httpMethod = "POST"
        bookmarkReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        bookmarkReq.setValue("Cookie: ignored", forHTTPHeaderField: "X-Dummy")
        bookmarkReq.setValue("mc_ss_token=\(token)", forHTTPHeaderField: "Cookie")
        bookmarkReq.httpBody = Data(#"{"action":"add_bookmark","text":"关键结论节点"}"#.utf8)
        let (_, bookmarkResp) = try await session.data(for: bookmarkReq)
        #expect((bookmarkResp as? HTTPURLResponse)?.statusCode == 200)

        let finalEntries = await recorder.snapshot()
        #expect(finalEntries == [
            ActionRecorder.Entry(action: .whatToSay, text: nil),
            ActionRecorder.Entry(action: .addAnchor, text: "坚持下周二再切 50% 流量"),
            ActionRecorder.Entry(action: .addAnchor, text: "离线本地锚点"),
            ActionRecorder.Entry(action: .addBookmark, text: "关键结论节点")
        ])

        // 6. Cross-origin POST is rejected with 403 Forbidden
        var evilOriginReq = URLRequest(url: actionURL)
        evilOriginReq.httpMethod = "POST"
        evilOriginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        evilOriginReq.setValue("mc_ss_token=\(token)", forHTTPHeaderField: "Cookie")
        evilOriginReq.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        evilOriginReq.httpBody = Data(#"{"action":"add_bookmark"}"#.utf8)
        let (_, evilOriginResp) = try await session.data(for: evilOriginReq)
        #expect((evilOriginResp as? HTTPURLResponse)?.statusCode == 403)
    }

    // MARK: - Token Rotation, Clean Stop & Limits

    @Test("regenerateToken() invalidates old token immediately and stop() tears down listener and clears token")
    func tokenRotationAndStopTeardown() async throws {
        let snapshot = makeSampleSnapshot()
        let server = LocalSecondScreenServer(
            port: 0,
            bindLocalhostOnly: true,
            stateProvider: { snapshot },
            actionHandler: { _, _ in (true, "ok") }
        )

        try await server.start()
        let port = await server.actualPort
        let oldToken = try #require(await server.pairingToken)
        let session = makeIsolatedURLSession()

        // Rotate token while running
        let newToken = await server.regenerateToken()
        #expect(newToken.count == 64)
        #expect(newToken != oldToken)
        #expect(await server.pairingURL == "http://127.0.0.1:\(port)/live?t=\(newToken)")

        // Old token is immediately rejected with 401
        var oldReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/state")!)
        oldReq.setValue("Bearer \(oldToken)", forHTTPHeaderField: "Authorization")
        let (_, oldResp) = try await session.data(for: oldReq)
        #expect((oldResp as? HTTPURLResponse)?.statusCode == 401)

        // New token works with 200
        var newReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/state")!)
        newReq.setValue("Bearer \(newToken)", forHTTPHeaderField: "Authorization")
        let (_, newResp) = try await session.data(for: newReq)
        #expect((newResp as? HTTPURLResponse)?.statusCode == 200)

        // Stop shuts down listener and clears all token state
        await server.stop()
        #expect(await server.running == false)
        #expect(await server.actualPort == 0)
        #expect(await server.pairingToken == nil)
        #expect(await server.pairingURL == "")

        // Give the kernel a brief moment to close the listening socket, then confirm connections fail.
        try await Task.sleep(nanoseconds: 50_000_000)
        var connectFailed = false
        do {
            let fd = try openIdleTCPSocket(port: port)
            Darwin.close(fd)
        } catch {
            connectFailed = true
        }
        #expect(connectFailed == true)
    }

    @Test("Enforces 16 KB body size cap (413) and 8 concurrent connection cap (503)")
    func payloadCapAndConnectionCap() async throws {
        let snapshot = makeSampleSnapshot()
        let server = LocalSecondScreenServer(
            port: 0,
            bindLocalhostOnly: true,
            stateProvider: { snapshot },
            actionHandler: { _, _ in (true, "ok") }
        )

        try await server.start()
        defer { Task { await server.stop() } }

        let port = await server.actualPort
        let token = try #require(await server.pairingToken)

        // 1. Body exceeding 16 KB -> 413 Payload Too Large
        let oversizedBody = String(repeating: "a", count: LocalSecondScreenServer.maxRequestBodyBytes + 128)
        let rawOversizedReq =
            "POST /api/action HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Authorization: Bearer \(token)\r\n" +
            "Content-Type: application/json\r\n" +
            "Content-Length: \(oversizedBody.utf8.count)\r\n" +
            "\r\n" +
            oversizedBody
        let oversizedResp = try sendRawTCP(port: port, request: rawOversizedReq)
        #expect(oversizedResp.contains("413 Payload Too Large"))

        // 2. 8 idle TCP sockets + 9th request -> 503 Service Unavailable
        var idleSockets: [Int32] = []
        defer {
            for fd in idleSockets { Darwin.close(fd) }
        }
        for _ in 0..<LocalSecondScreenServer.maxConcurrentConnections {
            idleSockets.append(try openIdleTCPSocket(port: port))
        }
        try await Task.sleep(nanoseconds: 80_000_000)

        let overflowResp = try sendRawTCP(
            port: port,
            request: "GET /api/state?t=\(token) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        )
        #expect(overflowResp.contains("503 Service Unavailable"))
    }

    // MARK: - LAN IPv4 Detection

    @Test("LAN IPv4 detection prefers en0/en1 RFC1918 private LAN and falls back to 127.0.0.1")
    func lanIPv4DetectionAndRanking() {
        let detected = LocalSecondScreenServer.detectPrimaryLANIPv4()
        let parts = detected.split(separator: ".")
        #expect(parts.count == 4)
        #expect(parts.allSatisfy { UInt8($0) != nil })

        // Prefers en0 RFC1918 over utun VPN & en1
        let bestEn0 = LocalSecondScreenServer.selectBestLANIPv4(from: [
            (name: "lo0", ip: "127.0.0.1", isRunning: true),
            (name: "utun4", ip: "100.64.0.12", isRunning: true),
            (name: "utun3", ip: "10.8.0.2", isRunning: true),
            (name: "en1", ip: "192.168.50.8", isRunning: true),
            (name: "en0", ip: "192.168.1.42", isRunning: true)
        ])
        #expect(bestEn0 == "192.168.1.42")

        // Skips 169.254.* APIPA link-local and picks en1 10.* RFC1918
        let bestEn1 = LocalSecondScreenServer.selectBestLANIPv4(from: [
            (name: "en0", ip: "169.254.12.34", isRunning: true),
            (name: "en1", ip: "10.0.1.25", isRunning: true),
            (name: "bridge100", ip: "192.168.64.1", isRunning: true)
        ])
        #expect(bestEn1 == "10.0.1.25")

        // Supports 172.16-31.* RFC1918 over public/CGNAT
        let best172 = LocalSecondScreenServer.selectBestLANIPv4(from: [
            (name: "en0", ip: "100.88.1.5", isRunning: true),
            (name: "en1", ip: "172.20.10.3", isRunning: true)
        ])
        #expect(best172 == "172.20.10.3")

        // Falls back to 127.0.0.1 when no usable LAN interface exists
        let fallback = LocalSecondScreenServer.selectBestLANIPv4(from: [
            (name: "lo0", ip: "127.0.0.1", isRunning: true),
            (name: "en0", ip: "169.254.1.2", isRunning: true)
        ])
        #expect(fallback == "127.0.0.1")
        #expect(LocalSecondScreenServer.selectBestLANIPv4(from: []) == "127.0.0.1")
    }
}
