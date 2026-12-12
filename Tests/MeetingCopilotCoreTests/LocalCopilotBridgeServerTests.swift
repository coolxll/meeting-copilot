import CryptoKit
import Darwin
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("LocalCopilotBridgeServer")
struct LocalCopilotBridgeServerTests {
    // MARK: - Raw POSIX RFC 6455 Test Client

    private final class RawWebSocketTestClient {
        let fd: Int32
        private var readBuffer = Data()

        init(port: UInt16) throws {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else {
                throw NSError(domain: "socket", code: Int(errno))
            }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else {
                let err = Int(errno)
                Darwin.close(sock)
                throw NSError(domain: "connect", code: err)
            }
            self.fd = sock
        }

        deinit {
            Darwin.close(fd)
        }

        func sendRaw(_ data: Data) throws {
            try data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var sent = 0
                while sent < data.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                    guard n > 0 else { throw NSError(domain: "send", code: Int(errno)) }
                    sent += n
                }
            }
        }

        func performUpgrade(
            host: String,
            path: String = "/ws",
            origin: String? = "chrome-extension://abcdefghijklmnop",
            secKey: String = "dGhlIHNhbXBsZSBub25jZQ=="
        ) throws -> String {
            var req = "GET \(path) HTTP/1.1\r\n"
            req += "Host: \(host)\r\n"
            if let origin {
                req += "Origin: \(origin)\r\n"
            }
            req += "Upgrade: websocket\r\n"
            req += "Connection: Upgrade\r\n"
            req += "Sec-WebSocket-Key: \(secKey)\r\n"
            req += "Sec-WebSocket-Version: 13\r\n"
            req += "\r\n"
            try sendRaw(Data(req.utf8))

            let sep = Data("\r\n\r\n".utf8)
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                if let range = readBuffer.range(of: sep) {
                    let headerData = Data(readBuffer[..<range.upperBound])
                    readBuffer.removeFirst(range.upperBound)
                    return String(data: headerData, encoding: .utf8) ?? ""
                }
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 {
                    let text = String(data: readBuffer, encoding: .utf8) ?? ""
                    readBuffer.removeAll()
                    return text
                }
                readBuffer.append(contentsOf: buf[0..<n])
            }
        }

        func sendMaskedFrame(opcode: UInt8, payload: Data, fin: Bool = true) throws {
            var frame = Data()
            frame.append((fin ? 0x80 : 0x00) | (opcode & 0x0F))

            let len = payload.count
            if len < 126 {
                frame.append(0x80 | UInt8(len))
            } else if len <= Int(UInt16.max) {
                frame.append(0x80 | 126)
                frame.append(UInt8((len >> 8) & 0xFF))
                frame.append(UInt8(len & 0xFF))
            } else {
                frame.append(0x80 | 127)
                let u64 = UInt64(len)
                for shift in stride(from: 56, through: 0, by: -8) {
                    frame.append(UInt8((u64 >> shift) & 0xFF))
                }
            }

            let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
            frame.append(contentsOf: mask)
            var masked = Data(count: len)
            for i in 0..<len {
                masked[i] = payload[payload.index(payload.startIndex, offsetBy: i)] ^ mask[i & 3]
            }
            frame.append(masked)
            try sendRaw(frame)
        }

        func sendText(_ text: String) throws {
            try sendMaskedFrame(opcode: 0x1, payload: Data(text.utf8), fin: true)
        }

        func receiveServerFrame() throws -> (opcode: UInt8, payload: Data) {
            var tmp = [UInt8](repeating: 0, count: 4096)
            while true {
                if let parsed = tryDecodeUnmaskedFrame() {
                    return parsed
                }
                let n = Darwin.recv(fd, &tmp, tmp.count, 0)
                guard n > 0 else {
                    throw NSError(domain: "eof", code: Int(errno))
                }
                readBuffer.append(contentsOf: tmp[0..<n])
            }
        }

        func receiveText() throws -> String {
            while true {
                let (opcode, payload) = try receiveServerFrame()
                if opcode == 0x1 {
                    return String(data: payload, encoding: .utf8) ?? ""
                }
                if opcode == 0x8 {
                    throw NSError(domain: "ws_closed", code: 1000)
                }
            }
        }

        private func tryDecodeUnmaskedFrame() -> (opcode: UInt8, payload: Data)? {
            guard readBuffer.count >= 2 else { return nil }
            let base = readBuffer.startIndex
            let b0 = readBuffer[base]
            let b1 = readBuffer[readBuffer.index(base, offsetBy: 1)]
            let opcode = b0 & 0x0F
            let len7 = UInt64(b1 & 0x7F)
            var offset = 2
            let payloadLen: Int
            if len7 < 126 {
                payloadLen = Int(len7)
            } else if len7 == 126 {
                guard readBuffer.count >= offset + 2 else { return nil }
                let hi = UInt16(readBuffer[readBuffer.index(base, offsetBy: offset)])
                let lo = UInt16(readBuffer[readBuffer.index(base, offsetBy: offset + 1)])
                payloadLen = Int((hi << 8) | lo)
                offset += 2
            } else {
                guard readBuffer.count >= offset + 8 else { return nil }
                var val: UInt64 = 0
                for i in 0..<8 {
                    val = (val << 8) | UInt64(readBuffer[readBuffer.index(base, offsetBy: offset + i)])
                }
                payloadLen = Int(val)
                offset += 8
            }
            guard readBuffer.count >= offset + payloadLen else { return nil }
            let start = readBuffer.index(base, offsetBy: offset)
            let end = readBuffer.index(start, offsetBy: payloadLen)
            let payload = Data(readBuffer[start..<end])
            readBuffer.removeFirst(offset + payloadLen)
            return (opcode, payload)
        }
    }

    // MARK: - Tests

    @Test("Rejects evil/unpaired Origin and evil Host with 403 Forbidden, allows paired extension ID and loopback, and enforces first-frame auth")
    func securityOriginHostAndAuthGates() async throws {
        let port = UInt16.random(in: 49100...55500)
        let secretToken = "pair-secret-\(UUID().uuidString)"
        let pairedExtId = "abcdefghijklmnop"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: secretToken,
            allowedExtensionId: pairedExtId
        )

        actor UnpairedRecorder {
            var ids: [String] = []
            func append(_ id: String) { ids.append(id) }
            func snapshot() -> [String] { ids }
        }
        let unpairedRecorder = UnpairedRecorder()
        await server.setUnpairedOriginHandler { extId in
            await unpairedRecorder.append(extId)
        }

        // Compile-time / runtime invariant: Bridge MUST NOT conform to SidebarInsightBackend (API-only sidebar)
        #expect(!((server as Any) is any SidebarInsightBackend))

        try await server.start()
        defer { Task { await server.stop() } }

        // 1. Evil web Origin -> 403 Forbidden
        do {
            let evilClient = try RawWebSocketTestClient(port: port)
            let resp = try evilClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "https://evil.example"
            )
            #expect(resp.contains("403 Forbidden"))
        }

        // 2. Unpaired chrome-extension Origin -> 403 Forbidden + triggers unpaired hint callback
        do {
            let rogueExtClient = try RawWebSocketTestClient(port: port)
            let resp = try rogueExtClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "chrome-extension://rogueextensionid999"
            )
            #expect(resp.contains("403 Forbidden"))
            try await Task.sleep(nanoseconds: 50_000_000)
            let rejected = await unpairedRecorder.snapshot()
            #expect(rejected.contains("rogueextensionid999"))
        }

        // 3. When allowedExtensionId is nil/empty, ANY chrome-extension:// Origin is rejected with 403!
        #expect(!LocalCopilotBridgeServer.isAllowedBridgeOrigin("chrome-extension://abcdefghijklmnop", allowedExtensionId: nil))
        #expect(!LocalCopilotBridgeServer.isAllowedBridgeOrigin("chrome-extension://abcdefghijklmnop", allowedExtensionId: ""))
        #expect(LocalCopilotBridgeServer.isAllowedBridgeOrigin("chrome-extension://ABCDEFGHIJKLMNOP", allowedExtensionId: pairedExtId))
        #expect(LocalCopilotBridgeServer.isAllowedBridgeOrigin("http://127.0.0.1:3000", allowedExtensionId: nil))

        // 4. Evil Host -> 403 Forbidden
        do {
            let evilHostClient = try RawWebSocketTestClient(port: port)
            let resp = try evilHostClient.performUpgrade(
                host: "evil.example:\(port)",
                origin: "chrome-extension://\(pairedExtId)"
            )
            #expect(resp.contains("403 Forbidden"))
        }

        // 5. Paired chrome-extension Origin + wrong pairing token -> auth_error + close frame (1008)
        do {
            let badAuthClient = try RawWebSocketTestClient(port: port)
            let resp = try badAuthClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "chrome-extension://\(pairedExtId)"
            )
            #expect(resp.contains("101 Switching Protocols"))
            #expect(resp.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))

            try badAuthClient.sendText(#"{"type":"auth","token":"wrong-token","extensionVersion":"0.1.0","providers":[]}"#)
            let reply = try badAuthClient.receiveText()
            #expect(reply.contains("\"type\":\"auth_error\""))
            let (closeOp, closePayload) = try badAuthClient.receiveServerFrame()
            #expect(closeOp == 0x8)
            #expect(closePayload.count >= 2)
            if closePayload.count >= 2 {
                let code = (UInt16(closePayload[0]) << 8) | UInt16(closePayload[1])
                #expect(code == 1008)
            }
            let status = await server.status
            #expect(!status.isConnected)
        }

        // 6. Paired chrome-extension Origin + correct pairing token -> auth_ok + provider_status + ping/pong
        do {
            let goodClient = try RawWebSocketTestClient(port: port)
            let resp = try goodClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "chrome-extension://\(pairedExtId)"
            )
            #expect(resp.contains("101 Switching Protocols"))

            // Send auth split across two RFC 6455 fragmented frames to verify fragmentation reassembly too!
            let authPayload = #"{"type":"auth","token":"\#(secretToken)","extensionVersion":"0.1.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT Web"},{"id":"gemini-web","loggedIn":true,"label":"Gemini Web"}]}"#
            let rawBytes = Data(authPayload.utf8)
            let mid = rawBytes.count / 2
            try goodClient.sendMaskedFrame(opcode: 0x1, payload: Data(rawBytes[..<mid]), fin: false)
            try goodClient.sendMaskedFrame(opcode: 0x0, payload: Data(rawBytes[mid...]), fin: true)

            let authReply = try goodClient.receiveText()
            #expect(authReply.contains("\"type\":\"auth_ok\""))
            #expect(authReply.contains("\"appVersion\""))

            let status = await server.status
            #expect(status.isConnected)
            #expect(status.isProviderLoggedIn(.chatgptWeb))
            #expect(status.isProviderLoggedIn(.geminiWeb))
            #expect(!status.isProviderLoggedIn(.kimiWeb))

            // JSON heartbeat ping -> pong preserving ts
            try goodClient.sendText(#"{"type":"ping","ts":1765468000}"#)
            let pongReply = try goodClient.receiveText()
            #expect(pongReply.contains("\"type\":\"pong\""))
            #expect(pongReply.contains("1765468000"))

            // RFC 6455 control ping -> control pong
            try goodClient.sendMaskedFrame(opcode: 0x9, payload: Data("hb".utf8), fin: true)
            let (op, pongPayload) = try goodClient.receiveServerFrame()
            #expect(op == 0xA)
            #expect(String(data: pongPayload, encoding: .utf8) == "hb")
        }

        await server.stop()
    }

    @Test("Streams parallel multi-provider copilot_request with cursors/attachment and supports copilot_cancel")
    func multiProviderStreamingAndCancel() async throws {
        let port = UInt16.random(in: 49600...55800)
        let token = "bridge-test-\(UUID().uuidString)"
        let pairedExtId = "testextensionid"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: pairedExtId
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let client = try RawWebSocketTestClient(port: port)
        let upgrade = try client.performUpgrade(
            host: "127.0.0.1:\(port)",
            origin: "chrome-extension://\(pairedExtId)"
        )
        #expect(upgrade.contains("101 Switching Protocols"))

        try client.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.1.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT Web"},{"id":"gemini-web","loggedIn":true,"label":"Gemini Web"}]}"#)
        let authOK = try client.receiveText()
        #expect(authOK.contains("auth_ok"))

        // 1. Parallel multi-provider copilot_request with existing cursor & attachment
        let existingCursor = CopilotThreadCursor(
            provider: .chatgptWeb,
            conversationId: "conv-abc",
            parentMessageId: "msg-1"
        )
        let attachment = CopilotAttachment(name: "session_transcript.md", mimeType: "text/markdown", utf8Text: "# Transcript\nHello")

        let stream = server.sendRequest(
            requestId: "req_multi_1",
            providers: [.chatgptWeb, .geminiWeb],
            prompt: "请找出风险",
            cursors: [.chatgptWeb: existingCursor],
            attachment: attachment
        )

        let collectTask = Task<[CopilotStreamEvent], Error> {
            var events: [CopilotStreamEvent] = []
            for try await ev in stream {
                events.append(ev)
            }
            return events
        }

        // Mock extension reads exact JSON wire request
        let wireReqText = try client.receiveText()
        let wireObj = try JSONDecoder().decode([String: JSONValue].self, from: Data(wireReqText.utf8))
        #expect(wireObj["type"]?.stringValue == "copilot_request")
        #expect(wireObj["requestId"]?.stringValue == "req_multi_1")
        #expect(wireObj["prompt"]?.stringValue == "请找出风险")
        // Verify cursors is a JSON object keyed by provider string ("chatgpt-web")!
        #expect(wireObj["cursors"]?.objectValue?["chatgpt-web"]?.objectValue?["conversationId"]?.stringValue == "conv-abc")
        #expect(wireObj["attachment"]?.objectValue?["name"]?.stringValue == "session_transcript.md")

        // Extension streams interleaved events for both providers
        try client.sendText(#"{"type":"stream_started","requestId":"req_multi_1","provider":"chatgpt-web"}"#)
        try client.sendText(#"{"type":"stream_started","requestId":"req_multi_1","provider":"gemini-web"}"#)
        try client.sendText(#"{"type":"stream_snapshot","requestId":"req_multi_1","provider":"chatgpt-web","text":"风险1"}"#)
        try client.sendText(#"{"type":"stream_snapshot","requestId":"req_multi_1","provider":"gemini-web","text":"Gemini 观点"}"#)
        try client.sendText(#"{"type":"stream_done","requestId":"req_multi_1","provider":"chatgpt-web","fullText":"风险1：锁竞争","externalUrl":"https://chatgpt.com/c/conv-abc","cursor":{"provider":"chatgpt-web","conversationId":"conv-abc","parentMessageId":"msg-2","externalUrl":"https://chatgpt.com/c/conv-abc"}}"#)
        try client.sendText(#"{"type":"stream_done","requestId":"req_multi_1","provider":"gemini-web","fullText":"Gemini 观点：建议异步化","externalUrl":"https://gemini.google.com/app/c123","cursor":{"provider":"gemini-web","conversationId":"c_123","responseId":"r_456","choiceId":"rc_789","externalUrl":"https://gemini.google.com/app/c123"}}"#)

        let events = try await collectTask.value
        #expect(events.count == 6)

        let chatgptDone = events.compactMap { ev -> (String, CopilotThreadCursor, String?)? in
            if case .completed(.chatgptWeb, let text, let cursor, let url) = ev {
                return (text, cursor, url)
            }
            return nil
        }.first
        #expect(chatgptDone?.0 == "风险1：锁竞争")
        #expect(chatgptDone?.1.parentMessageId == "msg-2")
        #expect(chatgptDone?.2 == "https://chatgpt.com/c/conv-abc")

        let geminiDone = events.compactMap { ev -> (String, CopilotThreadCursor, String?)? in
            if case .completed(.geminiWeb, let text, let cursor, let url) = ev {
                return (text, cursor, url)
            }
            return nil
        }.first
        #expect(geminiDone?.0 == "Gemini 观点：建议异步化")
        #expect(geminiDone?.1.choiceId == "rc_789")

        // 2. Verify copilot_cancel wire frame
        let cancelStream = server.sendRequest(
            requestId: "req_cancel_2",
            providers: [.chatgptWeb],
            prompt: "Cancel me",
            cursors: [:],
            attachment: nil
        )
        let req2Text = try client.receiveText()
        #expect(req2Text.contains("\"requestId\":\"req_cancel_2\""))

        await server.cancelRequest("req_cancel_2")
        let cancelText = try client.receiveText()
        #expect(cancelText.contains("\"type\":\"copilot_cancel\""))
        #expect(cancelText.contains("\"requestId\":\"req_cancel_2\""))

        var drained = 0
        for try await _ in cancelStream {
            drained += 1
        }
        #expect(drained == 0)

        await server.stop()
    }

    @Test("Request timeout yields failed event, cleans up pendingRequests, sends copilot_cancel, and snapshots reset watchdog")
    func requestTimeoutAndWatchdogReset() async throws {
        let port = UInt16.random(in: 50100...55900)
        let token = "timeout-test-\(UUID().uuidString)"
        let extId = "timeoutext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId,
            requestTimeoutSeconds: 0.25
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let client = try RawWebSocketTestClient(port: port)
        _ = try client.performUpgrade(host: "127.0.0.1:\(port)", origin: "chrome-extension://\(extId)")
        try client.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.1.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT"}]}"#)
        _ = try client.receiveText()

        // 1. Silent extension -> triggers 0.25s inactivity timeout
        let timeoutStream = server.sendRequest(
            requestId: "req_hang_1",
            providers: [.chatgptWeb],
            prompt: "Hello",
            cursors: [:],
            attachment: nil
        )
        let reqWire = try client.receiveText()
        #expect(reqWire.contains("req_hang_1"))

        var timeoutEvents: [CopilotStreamEvent] = []
        for try await ev in timeoutStream {
            timeoutEvents.append(ev)
        }
        #expect(timeoutEvents.count == 1)
        if case .failed(let provider, let message) = timeoutEvents[0] {
            #expect(provider == .chatgptWeb)
            #expect(message.contains("超时"))
        } else {
            Issue.record("Expected timeout .failed event")
        }
        #expect(await server.pendingRequestCount == 0)

        let cancelWire = try client.receiveText()
        #expect(cancelWire.contains("\"type\":\"copilot_cancel\""))
        #expect(cancelWire.contains("req_hang_1"))

        // 2. Active snapshots reset watchdog so a 0.36s stream completes without timing out at 0.25s
        let aliveStream = server.sendRequest(
            requestId: "req_alive_2",
            providers: [.chatgptWeb],
            prompt: "Keep alive",
            cursors: [:],
            attachment: nil
        )
        _ = try client.receiveText()

        let consumer = Task<[CopilotStreamEvent], Error> {
            var evs: [CopilotStreamEvent] = []
            for try await ev in aliveStream { evs.append(ev) }
            return evs
        }

        try await Task.sleep(nanoseconds: 140_000_000)
        try client.sendText(#"{"type":"stream_snapshot","requestId":"req_alive_2","provider":"chatgpt-web","text":"part 1"}"#)
        try await Task.sleep(nanoseconds: 140_000_000)
        try client.sendText(#"{"type":"stream_snapshot","requestId":"req_alive_2","provider":"chatgpt-web","text":"part 1+2"}"#)
        try await Task.sleep(nanoseconds: 100_000_000)
        try client.sendText(#"{"type":"stream_done","requestId":"req_alive_2","provider":"chatgpt-web","fullText":"done!"}"#)

        let aliveEvents = try await consumer.value
        let hasCompleted = aliveEvents.contains {
            if case .completed(.chatgptWeb, "done!", _, _) = $0 { return true }
            return false
        }
        #expect(hasCompleted)
        #expect(await server.pendingRequestCount == 0)

        await server.stop()
    }

    @Test("Pre-dispatch cancel race drops request cleanly, pre-auth >64KB frame closes with 1009, close frame flushes on token rotation, and status callbacks preserve FIFO order")
    func cancelRacePreAuthCapCloseFlushAndStatusOrdering() async throws {
        let port = UInt16.random(in: 50600...55950)
        let token = "p2-test-\(UUID().uuidString)"
        let extId = "p2ext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId
        )

        actor StatusLog {
            var statuses: [BridgeConnectionStatus] = []
            func record(_ s: BridgeConnectionStatus) async {
                // Deliberately slow down the FIRST callback so an unserialized Task{} would reorder!
                if statuses.isEmpty {
                    try? await Task.sleep(nanoseconds: 90_000_000)
                }
                statuses.append(s)
            }
            func snapshot() -> [BridgeConnectionStatus] { statuses }
        }
        let statusLog = StatusLog()
        await server.setStatusChangeHandler { status in
            await statusLog.record(status)
        }

        try await server.start()
        defer { Task { await server.stop() } }

        // 1. Pre-auth oversized frame (> 64KB) MUST be rejected with WS Close code 1009
        do {
            let bigPreAuthClient = try RawWebSocketTestClient(port: port)
            let up = try bigPreAuthClient.performUpgrade(host: "127.0.0.1:\(port)", origin: "chrome-extension://\(extId)")
            #expect(up.contains("101 Switching Protocols"))

            let oversized = Data(repeating: 0x41, count: 65 * 1024)
            try bigPreAuthClient.sendMaskedFrame(opcode: 0x1, payload: oversized, fin: true)
            let (op, payload) = try bigPreAuthClient.receiveServerFrame()
            #expect(op == 0x8)
            #expect(payload.count >= 2)
            if payload.count >= 2 {
                let code = (UInt16(payload[0]) << 8) | UInt16(payload[1])
                #expect(code == 1009)
            }
        }

        // 2. Authenticate valid client and verify cancel race + close frame flush + strict status ordering
        let client = try RawWebSocketTestClient(port: port)
        let up = try client.performUpgrade(host: "127.0.0.1:\(port)", origin: "chrome-extension://\(extId)")
        #expect(up.contains("101 Switching Protocols"))
        try client.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.1.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT"}]}"#)
        let authOK = try client.receiveText()
        #expect(authOK.contains("auth_ok"))

        // Pre-cancel request ID before sendRequest dispatches -> stream completes empty, 0 pendingRequests, NO frame sent
        await server.cancelRequest("req_early_cancel")
        let racedStream = server.sendRequest(
            requestId: "req_early_cancel",
            providers: [.chatgptWeb],
            prompt: "Should never reach wire",
            cursors: [:],
            attachment: nil
        )
        var racedCount = 0
        for try await _ in racedStream { racedCount += 1 }
        #expect(racedCount == 0)
        #expect(await server.pendingRequestCount == 0)

        // Emit provider_status update immediately, then rotate pairing token (triggers close frame 1008 + .disconnected)
        try client.sendText(#"{"type":"provider_status","providers":[{"id":"chatgpt-web","loggedIn":false,"label":"ChatGPT"}]}"#)
        try await Task.sleep(nanoseconds: 40_000_000)

        await server.updatePairingToken("rotated-token-2")
        let (closeOp, closePayload) = try client.receiveServerFrame()
        #expect(closeOp == 0x8)
        #expect(closePayload.count >= 2)
        if closePayload.count >= 2 {
            let code = (UInt16(closePayload[0]) << 8) | UInt16(closePayload[1])
            #expect(code == 1008)
        }

        // Wait for serialized status consumer to drain all 3 transitions in strict FIFO order
        try await Task.sleep(nanoseconds: 180_000_000)
        let recorded = await statusLog.snapshot()
        #expect(recorded.count >= 3)
        if recorded.count >= 3 {
            #expect(recorded[0].isProviderLoggedIn(.chatgptWeb) == true)
            #expect(recorded[1].isConnected == true && recorded[1].isProviderLoggedIn(.chatgptWeb) == false)
            #expect(recorded[2] == .disconnected)
        }

        await server.stop()
    }

    @Test("Replacing active connection immediately fails old in-flight pendingRequests without waiting for 120s timeout")
    func replacingActiveConnectionImmediatelyFailsPendingRequests() async throws {
        let port = UInt16.random(in: 51200...55980)
        let token = "replace-test-\(UUID().uuidString)"
        let extId = "replaceext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId,
            requestTimeoutSeconds: 120
        )
        try await server.start()
        defer { Task { await server.stop() } }

        // 1. Authenticate client1
        let client1 = try RawWebSocketTestClient(port: port)
        let up1 = try client1.performUpgrade(host: "127.0.0.1:\(port)", origin: "chrome-extension://\(extId)")
        #expect(up1.contains("101 Switching Protocols"))
        try client1.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.1.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT"}]}"#)
        let authOk1 = try client1.receiveText()
        #expect(authOk1.contains("auth_ok"))

        // 2. Start an in-flight request on client1 (client1 never answers)
        let inFlightStream = server.sendRequest(
            requestId: "req_replaced_1",
            providers: [.chatgptWeb],
            prompt: "Stuck on old connection",
            cursors: [:],
            attachment: nil
        )
        let wireReq = try client1.receiveText()
        #expect(wireReq.contains("req_replaced_1"))
        #expect(await server.pendingRequestCount == 1)

        let consumerTask = Task<Error?, Never> {
            do {
                for try await _ in inFlightStream {}
                return nil
            } catch {
                return error
            }
        }

        // 3. Connect & authenticate client2 -> replaces client1 and MUST fail old in-flight request immediately!
        let client2 = try RawWebSocketTestClient(port: port)
        let up2 = try client2.performUpgrade(host: "127.0.0.1:\(port)", origin: "chrome-extension://\(extId)")
        #expect(up2.contains("101 Switching Protocols"))
        let replaceStartedAt = Date()
        try client2.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.1.1","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT"}]}"#)
        let authOk2 = try client2.receiveText()
        #expect(authOk2.contains("auth_ok"))

        let caughtError = await consumerTask.value
        let elapsed = Date().timeIntervalSince(replaceStartedAt)
        #expect(elapsed < 5.0)
        #expect((caughtError as? LocalCopilotBridgeError) == .disconnectedDuringRequest)
        #expect(await server.pendingRequestCount == 0)

        await server.stop()
    }

    @Test("Handles qianwen_rpc_request / qianwen_rpc_response success, error, timeout cleanup, and isQianwenRecordLoggedIn")
    func qianwenRPCSuccessErrorAndTimeoutCleanup() async throws {
        let port = UInt16.random(in: 51600...55990)
        let token = "qw-rpc-\(UUID().uuidString)"
        let extId = "qwenbridgeext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let client = try RawWebSocketTestClient(port: port)
        let upgrade = try client.performUpgrade(
            host: "127.0.0.1:\(port)",
            origin: "chrome-extension://\(extId)"
        )
        #expect(upgrade.contains("101 Switching Protocols"))

        try client.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.2.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT Web"},{"id":"qianwen-record","loggedIn":true,"label":"Qianwen Record"}]}"#)
        let authOk = try client.receiveText()
        #expect(authOk.contains("auth_ok"))

        let status = await server.status
        #expect(status.isQianwenRecordLoggedIn == true)
        #expect(await server.isQianwenBridgeReady() == true)

        // 1. Success RPC round-trip
        let rpcSuccessTask = Task {
            try await server.sendQianwenRPC(
                action: "ticket_create",
                payload: ["count": .int(2), "title": .string("Tech Review")],
                timeoutSeconds: 5.0
            )
        }
        let reqText = try client.receiveText()
        let reqJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(reqText.utf8))
        #expect(reqJSON["type"]?.stringValue == "qianwen_rpc_request")
        #expect(reqJSON["action"]?.stringValue == "ticket_create")
        let reqId1 = try #require(reqJSON["requestId"]?.stringValue)
        #expect(reqId1.hasPrefix("qw_"))

        try client.sendText(#"{"type":"qianwen_rpc_response","requestId":"\#(reqId1)","ok":true,"result":{"tickets":[{"minutes_id":"m1","note_id":"n1","task_id":"t1","material_id":"mat1","meeting_join_url":"wss://tingwu.example/ws?mc=1"}]}}"#)
        let rpcResult = try await rpcSuccessTask.value
        let tickets = try BridgeQianwenRecordProvider.parseTickets(from: rpcResult)
        #expect(tickets.count == 1)
        #expect(tickets[0].minutesId == "m1")
        #expect(await server.pendingQianwenRPCCount == 0)

        // 2. Error RPC round-trip (ok: false)
        let rpcErrorTask = Task {
            try await server.sendQianwenRPC(
                action: "ticket_finish",
                payload: ["minutes_id": .string("m1")],
                timeoutSeconds: 5.0
            )
        }
        let reqText2 = try client.receiveText()
        let reqJSON2 = try JSONDecoder().decode([String: JSONValue].self, from: Data(reqText2.utf8))
        let reqId2 = try #require(reqJSON2["requestId"]?.stringValue)
        try client.sendText(#"{"type":"qianwen_rpc_response","requestId":"\#(reqId2)","ok":false,"code":"AUTH_EXPIRED","message":"Qianwen login expired"}"#)

        do {
            _ = try await rpcErrorTask.value
            Issue.record("Expected QianwenRecordError.rpcFailed")
        } catch let err as QianwenRecordError {
            #expect(err == .rpcFailed(code: "AUTH_EXPIRED", message: "Qianwen login expired"))
        }
        #expect(await server.pendingQianwenRPCCount == 0)

        // 3. Timeout cleanup when client never responds
        let rpcTimeoutTask = Task {
            try await server.sendQianwenRPC(
                action: "offline_poll",
                payload: ["minutes_id": .string("m1")],
                timeoutSeconds: 0.15
            )
        }
        let reqText3 = try client.receiveText()
        #expect(reqText3.contains("offline_poll"))

        do {
            _ = try await rpcTimeoutTask.value
            Issue.record("Expected QianwenRecordError.rpcTimedOut")
        } catch let err as QianwenRecordError {
            #expect(err == .rpcTimedOut(action: "offline_poll"))
        }
        #expect(await server.pendingQianwenRPCCount == 0)

        // 4. BridgeQianwenRecordProvider over live LocalCopilotBridgeServer + direct OSS PUT mock
        let provider = BridgeQianwenRecordProvider(bridge: server)
        let mintTask = Task {
            try await provider.mintTickets(count: 1, title: "Live Bridge Mint")
        }
        let reqText4 = try client.receiveText()
        let reqJSON4 = try JSONDecoder().decode([String: JSONValue].self, from: Data(reqText4.utf8))
        let reqId4 = try #require(reqJSON4["requestId"]?.stringValue)
        try client.sendText(#"{"type":"qianwen_rpc_response","requestId":"\#(reqId4)","ok":true,"result":{"tickets":[{"minutes_id":"m_live","note_id":"n_live","task_id":"t_live","material_id":"mat_live","meeting_join_url":"wss://tingwu.example/ws?mc=live"}]}}"#)
        let minted = try await mintTask.value
        #expect(minted.count == 1)
        #expect(minted[0].minutesId == "m_live")

        await server.stop()
        #expect(await server.status.isQianwenRecordLoggedIn == false)
    }

    @Test("F6: Maps qianwen_rpc_response code auth-required / auth_required to QianwenRecordError.qianwenNotLoggedIn")
    func f6MapsAuthRequiredToQianwenNotLoggedIn() async throws {
        let port = UInt16.random(in: 51600...55990)
        let token = "qw-auth-\(UUID().uuidString)"
        let extId = "qwenauthext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let client = try RawWebSocketTestClient(port: port)
        let upgrade = try client.performUpgrade(
            host: "127.0.0.1:\(port)",
            origin: "chrome-extension://\(extId)"
        )
        #expect(upgrade.contains("101 Switching Protocols"))

        try client.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.2.0","providers":[{"id":"qianwen-record","loggedIn":true,"label":"Qianwen Record"}]}"#)
        let authOk = try client.receiveText()
        #expect(authOk.contains("auth_ok"))

        for code in ["auth-required", "AUTH_REQUIRED"] {
            let rpcTask = Task {
                try await server.sendQianwenRPC(
                    action: "oss_token",
                    payload: [:],
                    timeoutSeconds: 5.0
                )
            }
            let reqText = try client.receiveText()
            let reqJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(reqText.utf8))
            let reqId = try #require(reqJSON["requestId"]?.stringValue)

            try client.sendText(#"{"type":"qianwen_rpc_response","requestId":"\#(reqId)","ok":false,"code":"\#(code)","message":"Please login to qianwen"}"#)

            do {
                _ = try await rpcTask.value
                Issue.record("Expected QianwenRecordError.qianwenNotLoggedIn for code=\(code)")
            } catch let err as QianwenRecordError {
                #expect(err == .qianwenNotLoggedIn)
            }
        }

        await server.stop()
    }

    @Test("Batch 1: Paired allowedExtensionId strictly rejects missing Origin and http://localhost, accepts chrome-extension://<id>, and enforces maxUnauthenticatedConnections")
    func batch1StrictExtensionOriginAndUnauthenticatedCap() async throws {
        let port = UInt16.random(in: 52000...55900)
        let token = "strict-origin-\(UUID().uuidString)"
        let pairedExtId = "pairedext123456"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: pairedExtId,
            maxUnauthenticatedConnections: 2
        )
        try await server.start()
        defer { Task { await server.stop() } }

        // Direct validation checks
        #expect(LocalCopilotBridgeServer.isAllowedBridgeOrigin("chrome-extension://\(pairedExtId)", allowedExtensionId: pairedExtId))
        #expect(LocalCopilotBridgeServer.isAllowedBridgeOrigin("CHROME-EXTENSION://\(pairedExtId.uppercased())", allowedExtensionId: pairedExtId))
        #expect(!LocalCopilotBridgeServer.isAllowedBridgeOrigin("http://localhost", allowedExtensionId: pairedExtId))
        #expect(!LocalCopilotBridgeServer.isAllowedBridgeOrigin("http://localhost:3000", allowedExtensionId: pairedExtId))
        #expect(!LocalCopilotBridgeServer.isAllowedBridgeOrigin("http://127.0.0.1:3000", allowedExtensionId: pairedExtId))
        #expect(!LocalCopilotBridgeServer.isAllowedBridgeOrigin("moz-extension://\(pairedExtId)", allowedExtensionId: pairedExtId))
        #expect(LocalCopilotBridgeServer.validateUpgradeHostAndOrigin(
            httpVersion: "HTTP/1.1",
            headers: ["host": "127.0.0.1:\(port)"],
            allowedExtensionId: pairedExtId
        ) != nil)

        // 1. Missing Origin -> 403 Forbidden
        do {
            let noOriginClient = try RawWebSocketTestClient(port: port)
            let resp = try noOriginClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: nil
            )
            #expect(resp.contains("403 Forbidden"))
        }

        // 2. http://localhost Origin -> 403 Forbidden
        do {
            let localhostClient = try RawWebSocketTestClient(port: port)
            let resp = try localhostClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "http://localhost"
            )
            #expect(resp.contains("403 Forbidden"))
        }

        // 3. http://127.0.0.1:3000 Origin -> 403 Forbidden
        do {
            let loopbackClient = try RawWebSocketTestClient(port: port)
            let resp = try loopbackClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "http://127.0.0.1:3000"
            )
            #expect(resp.contains("403 Forbidden"))
        }

        // 4. Exact chrome-extension://<id> Origin -> 101 Switching Protocols
        do {
            let pairedClient = try RawWebSocketTestClient(port: port)
            let resp = try pairedClient.performUpgrade(
                host: "127.0.0.1:\(port)",
                origin: "chrome-extension://\(pairedExtId)"
            )
            #expect(resp.contains("101 Switching Protocols"))
        }

        // Give server a moment to clean up closed sockets before cap check
        try await Task.sleep(nanoseconds: 50_000_000)

        // 5. Unauthenticated connection cap (maxUnauthenticatedConnections = 2): 3rd unauthenticated socket gets 503
        let hold1 = try RawWebSocketTestClient(port: port)
        let hold2 = try RawWebSocketTestClient(port: port)
        try await Task.sleep(nanoseconds: 60_000_000)

        let overflowClient = try RawWebSocketTestClient(port: port)
        let overflowResp = try overflowClient.performUpgrade(
            host: "127.0.0.1:\(port)",
            origin: "chrome-extension://\(pairedExtId)"
        )
        #expect(overflowResp.contains("503 Service Unavailable"))
        _ = (hold1, hold2)

        await server.stop()
    }
}
