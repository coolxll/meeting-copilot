import Darwin
import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("BridgeProtocolFixture & DualTrackTimelineSync")
struct BridgeProtocolFixtureTests {
    // MARK: - Fixture Loader

    private struct ProtocolFixtureDocument: Codable, Equatable {
        let protocolVersion: Int
        let frames: [String: JSONValue]
    }

    private static func loadProtocolFixture() throws -> ProtocolFixtureDocument {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/MeetingCopilotCoreTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/bridge_protocol_v2.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ProtocolFixtureDocument.self, from: data)
    }

    private static func encodeJSONString(_ value: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return try #require(String(data: data, encoding: .utf8))
    }

    // MARK: - Minimal POSIX RFC 6455 Client for Live Protocol Verification

    private final class FixtureWebSocketClient {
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

        func performUpgrade(port: UInt16, origin: String) throws -> String {
            let req =
                "GET /ws HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Origin: \(origin)\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
                "Sec-WebSocket-Version: 13\r\n" +
                "\r\n"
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

        func sendText(_ text: String) throws {
            let payload = Data(text.utf8)
            var frame = Data()
            frame.append(0x81)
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
            let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
            frame.append(contentsOf: mask)
            var masked = Data(count: len)
            for i in 0..<len {
                masked[i] = payload[payload.index(payload.startIndex, offsetBy: i)] ^ mask[i & 3]
            }
            frame.append(masked)
            try sendRaw(frame)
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

    // MARK: - 1. Shared Protocol v2 Fixture Schema & Round-Trip

    @Test("Shared bridge_protocol_v2.json fixture loads and round-trips all canonical v2 frames")
    func fixtureLoadsAndRoundTripsAllCanonicalV2Frames() throws {
        let fixture = try Self.loadProtocolFixture()
        #expect(fixture.protocolVersion == LocalCopilotBridgeServer.supportedProtocolVersion)
        #expect(LocalCopilotBridgeServer.supportedProtocolVersion == 2)

        let requiredKeys = [
            "auth",
            "auth_ok",
            "auth_error",
            "status",
            "stream_error",
            "qianwen_rpc_request",
            "qianwen_rpc_response",
            "qianwen_rpc_cancel"
        ]
        for key in requiredKeys {
            #expect(fixture.frames[key] != nil, "Missing fixture frame: \(key)")
        }

        // Round-trip entire document cleanly through JSONEncoder/JSONDecoder.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let reencoded = try encoder.encode(fixture)
        let decodedAgain = try JSONDecoder().decode(ProtocolFixtureDocument.self, from: reencoded)
        #expect(decodedAgain == fixture)

        // Validate canonical auth frame
        let auth = try #require(fixture.frames["auth"]?.objectValue)
        #expect(auth["type"]?.stringValue == "auth")
        #expect(auth["protocolVersion"]?.intValue == 2)
        #expect(auth["token"]?.stringValue?.isEmpty == false)
        let authProvidersData = try encoder.encode(try #require(auth["providers"]))
        let authProviders = try JSONDecoder().decode([BridgeProviderStatus].self, from: authProvidersData)
        #expect(authProviders.count == 3)
        #expect(authProviders.contains(where: { $0.id == "qianwen-record" && $0.loggedIn }))

        // Validate canonical auth_ok frame
        let authOk = try #require(fixture.frames["auth_ok"]?.objectValue)
        #expect(authOk["type"]?.stringValue == "auth_ok")
        #expect(authOk["protocolVersion"]?.intValue == 2)
        #expect(authOk["appVersion"]?.stringValue == LocalCopilotBridgeServer.appVersion)

        // Validate canonical status (provider_status) frame
        let status = try #require(fixture.frames["status"]?.objectValue)
        #expect(status["type"]?.stringValue == "provider_status")
        let statusProvidersData = try encoder.encode(try #require(status["providers"]))
        let statusProviders = try JSONDecoder().decode([BridgeProviderStatus].self, from: statusProvidersData)
        #expect(statusProviders.contains(where: { $0.id == "gemini-web" && !$0.loggedIn }))

        // Validate canonical stream_error frame
        let streamError = try #require(fixture.frames["stream_error"]?.objectValue)
        #expect(streamError["type"]?.stringValue == "stream_error")
        #expect(streamError["code"]?.stringValue == "auth-required")
        #expect(CopilotProviderID(rawValue: streamError["provider"]?.stringValue ?? "") == .chatgptWeb)

        // Validate canonical qianwen_rpc_request / qianwen_rpc_response / qianwen_rpc_cancel frames
        let rpcReq = try #require(fixture.frames["qianwen_rpc_request"]?.objectValue)
        #expect(rpcReq["type"]?.stringValue == "qianwen_rpc_request")
        #expect(rpcReq["action"]?.stringValue == "ticket_create")
        #expect(rpcReq["payload"]?.objectValue?["count"]?.intValue == 2)

        let rpcResp = try #require(fixture.frames["qianwen_rpc_response"]?.objectValue)
        #expect(rpcResp["type"]?.stringValue == "qianwen_rpc_response")
        #expect(rpcResp["ok"]?.boolValue == true)
        let tickets = try BridgeQianwenRecordProvider.parseTickets(from: try #require(rpcResp["result"]))
        #expect(tickets.count == 1)
        #expect(tickets[0].minutesId == "min_fixture_1")

        let rpcCancel = try #require(fixture.frames["qianwen_rpc_cancel"]?.objectValue)
        #expect(rpcCancel["type"]?.stringValue == "qianwen_rpc_cancel")
        #expect(rpcCancel["requestId"]?.stringValue == rpcReq["requestId"]?.stringValue)
    }

    // MARK: - 2. Protocol Version Negotiation & Backwards Compatibility

    @Test("Negotiates protocolVersion v1/v2, accepts legacy auth without protocolVersion, and rejects out-of-range/invalid versions")
    func protocolVersionNegotiationAcceptanceAndRejection() async throws {
        let fixture = try Self.loadProtocolFixture()
        let authFrame = try #require(fixture.frames["auth"])
        let statusFrame = try #require(fixture.frames["status"])
        let token = try #require(authFrame.objectValue?["token"]?.stringValue)

        let port = UInt16.random(in: 56000...57400)
        let extId = "protofixtureext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId
        )
        try await server.start()
        defer { Task { await server.stop() } }

        // A. Incompatible higher version (v3) -> auth_error + close 1008
        do {
            let client = try FixtureWebSocketClient(port: port)
            let upgrade = try client.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
            #expect(upgrade.contains("101 Switching Protocols"))

            try client.sendText(#"{"type":"auth","protocolVersion":3,"token":"\#(token)","extensionVersion":"0.3.0","providers":[]}"#)
            let replyText = try client.receiveText()
            let replyJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(replyText.utf8))
            #expect(replyJSON["type"]?.stringValue == "auth_error")
            #expect(replyJSON["message"]?.stringValue == "协议版本不兼容：客户端 v3，服务端支持 v1–v2")

            let (closeOp, closePayload) = try client.receiveServerFrame()
            #expect(closeOp == 0x8)
            #expect(closePayload.count >= 2)
            if closePayload.count >= 2 {
                let code = (UInt16(closePayload[0]) << 8) | UInt16(closePayload[1])
                #expect(code == 1008)
            }
            #expect(await server.status.isConnected == false)
            #expect(await server.clientProtocolVersion == nil)
        }

        // B. Incompatible lower versions (0 and -1) -> auth_error + close 1008
        for badVersion in [0, -1] {
            let client = try FixtureWebSocketClient(port: port)
            let upgrade = try client.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
            #expect(upgrade.contains("101 Switching Protocols"))

            try client.sendText(#"{"type":"auth","protocolVersion":\#(badVersion),"token":"\#(token)","extensionVersion":"0.1.0","providers":[]}"#)
            let replyText = try client.receiveText()
            let replyJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(replyText.utf8))
            #expect(replyJSON["type"]?.stringValue == "auth_error")
            #expect(replyJSON["message"]?.stringValue == "协议版本不兼容：客户端 v\(badVersion)，服务端支持 v1–v2")

            let (closeOp, closePayload) = try client.receiveServerFrame()
            #expect(closeOp == 0x8)
            if closePayload.count >= 2 {
                let code = (UInt16(closePayload[0]) << 8) | UInt16(closePayload[1])
                #expect(code == 1008)
            }
        }

        // C. Non-integer protocolVersion -> auth_error + close 1008
        do {
            let client = try FixtureWebSocketClient(port: port)
            let upgrade = try client.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
            #expect(upgrade.contains("101 Switching Protocols"))

            try client.sendText(#"{"type":"auth","protocolVersion":"2","token":"\#(token)","extensionVersion":"0.2.0","providers":[]}"#)
            let replyText = try client.receiveText()
            let replyJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(replyText.utf8))
            #expect(replyJSON["type"]?.stringValue == "auth_error")
            let (closeOp, _) = try client.receiveServerFrame()
            #expect(closeOp == 0x8)
        }

        // D. Legacy v1 auth (omitting protocolVersion) -> accepted as v1, auth_ok includes protocolVersion: 2
        do {
            let legacyClient = try FixtureWebSocketClient(port: port)
            let upgrade = try legacyClient.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
            #expect(upgrade.contains("101 Switching Protocols"))

            try legacyClient.sendText(#"{"type":"auth","token":"\#(token)","extensionVersion":"0.1.0","providers":[{"id":"chatgpt-web","loggedIn":true,"label":"ChatGPT Web"}]}"#)
            let okText = try legacyClient.receiveText()
            let okJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(okText.utf8))
            #expect(okJSON["type"]?.stringValue == "auth_ok")
            #expect(okJSON["protocolVersion"]?.intValue == 2)
            #expect(okJSON["appVersion"]?.stringValue == LocalCopilotBridgeServer.appVersion)
            #expect(await server.clientProtocolVersion == 1)
        }

        // E. Canonical v2 fixture auth + status frames -> accepted as v2, status updates live
        do {
            let v2Client = try FixtureWebSocketClient(port: port)
            let upgrade = try v2Client.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
            #expect(upgrade.contains("101 Switching Protocols"))

            try v2Client.sendText(try Self.encodeJSONString(authFrame))
            let okText = try v2Client.receiveText()
            let okJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(okText.utf8))
            #expect(okJSON["type"]?.stringValue == "auth_ok")
            #expect(okJSON["protocolVersion"]?.intValue == 2)
            #expect(okJSON["appVersion"]?.stringValue == LocalCopilotBridgeServer.appVersion)
            #expect(await server.clientProtocolVersion == 2)
            #expect(await server.status.isProviderLoggedIn(.geminiWeb) == true)

            // Apply canonical status frame from fixture -> gemini-web flips to loggedIn == false
            try v2Client.sendText(try Self.encodeJSONString(statusFrame))
            for _ in 0..<20 {
                if await server.status.isProviderLoggedIn(.geminiWeb) == false { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(await server.status.isProviderLoggedIn(.geminiWeb) == false)
            #expect(await server.status.isQianwenRecordLoggedIn == true)
        }

        await server.stop()
    }

    // MARK: - 3. stream_error.code Propagation

    @Test("stream_error preserves error code clearly in emitted CopilotStreamEvent.failed without double prefixing")
    func streamErrorPropagatesCodeInFailedEvent() async throws {
        // Direct formatter coverage across all edge cases
        #expect(
            LocalCopilotBridgeServer.formatStreamErrorMessage(code: "auth-required", message: "请重新登录")
                == "[auth-required] 请重新登录"
        )
        #expect(
            LocalCopilotBridgeServer.formatStreamErrorMessage(code: "auth-required", message: "[auth-required] 请重新登录")
                == "[auth-required] 请重新登录"
        )
        #expect(
            LocalCopilotBridgeServer.formatStreamErrorMessage(code: "invalid-attachment", message: "")
                == "[invalid-attachment]"
        )
        #expect(
            LocalCopilotBridgeServer.formatStreamErrorMessage(code: "rate-limited", message: nil)
                == "[rate-limited]"
        )
        #expect(
            LocalCopilotBridgeServer.formatStreamErrorMessage(code: nil, message: "Network error")
                == "Network error"
        )
        #expect(
            LocalCopilotBridgeServer.formatStreamErrorMessage(code: nil, message: nil)
                == "Unknown provider error"
        )

        // End-to-end live bridge verification using fixture stream_error frame
        let fixture = try Self.loadProtocolFixture()
        let authFrame = try #require(fixture.frames["auth"])
        let streamErrorFrame = try #require(fixture.frames["stream_error"])
        let token = try #require(authFrame.objectValue?["token"]?.stringValue)
        let reqId = try #require(streamErrorFrame.objectValue?["requestId"]?.stringValue)

        let port = UInt16.random(in: 57500...58900)
        let extId = "streamerrfixtureext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let client = try FixtureWebSocketClient(port: port)
        let upgrade = try client.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
        #expect(upgrade.contains("101 Switching Protocols"))

        try client.sendText(try Self.encodeJSONString(authFrame))
        _ = try client.receiveText()

        let stream = server.sendRequest(
            requestId: reqId,
            providers: [.chatgptWeb, .geminiWeb],
            prompt: "Analyze risks",
            cursors: [:],
            attachment: nil
        )
        let collectTask = Task<[CopilotStreamEvent], Error> {
            var events: [CopilotStreamEvent] = []
            for try await ev in stream {
                events.append(ev)
            }
            return events
        }

        let wireReq = try client.receiveText()
        #expect(wireReq.contains(reqId))

        // Send canonical fixture stream_error (chatgpt-web / auth-required) + second coded error (gemini-web / unsupported-provider)
        try client.sendText(try Self.encodeJSONString(streamErrorFrame))
        try client.sendText(#"{"type":"stream_error","requestId":"\#(reqId)","provider":"gemini-web","code":"unsupported-provider","message":"Provider disabled"}"#)

        let events = try await collectTask.value
        #expect(events.count == 2)

        let chatgptFailed = events.first {
            if case .failed(.chatgptWeb, _) = $0 { return true }
            return false
        }
        if case .failed(.chatgptWeb, let message) = chatgptFailed {
            #expect(message.hasPrefix("[auth-required] "))
            #expect(message.contains("ChatGPT Web 登录态已失效"))
        } else {
            Issue.record("Expected .failed for chatgpt-web")
        }

        let geminiFailed = events.first {
            if case .failed(.geminiWeb, _) = $0 { return true }
            return false
        }
        if case .failed(.geminiWeb, let message) = geminiFailed {
            #expect(message == "[unsupported-provider] Provider disabled")
        } else {
            Issue.record("Expected .failed for gemini-web")
        }
        #expect(await server.pendingRequestCount == 0)

        await server.stop()
    }

    // MARK: - 4. qianwen_rpc_cancel on Timeout & Swift Task Cancellation

    @Test("Emits qianwen_rpc_cancel to v2 client on RPC timeout and Swift Task cancellation before cleanup")
    func qianwenRPCCancelEmittedOnTimeoutAndTaskCancellation() async throws {
        let fixture = try Self.loadProtocolFixture()
        let authFrame = try #require(fixture.frames["auth"])
        let token = try #require(authFrame.objectValue?["token"]?.stringValue)

        let port = UInt16.random(in: 59000...60400)
        let extId = "rpccancelfixtureext"
        let server = LocalCopilotBridgeServer(
            port: port,
            pairingToken: token,
            allowedExtensionId: extId
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let client = try FixtureWebSocketClient(port: port)
        let upgrade = try client.performUpgrade(port: port, origin: "chrome-extension://\(extId)")
        #expect(upgrade.contains("101 Switching Protocols"))

        try client.sendText(try Self.encodeJSONString(authFrame))
        let authOkText = try client.receiveText()
        let authOkJSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(authOkText.utf8))
        #expect(authOkJSON["protocolVersion"]?.intValue == 2)

        // A. Timeout emits qianwen_rpc_cancel matching requestId and cleans up pendingQianwenRPCs
        let timeoutTask = Task {
            try await server.sendQianwenRPC(
                action: "offline_poll",
                payload: ["minutes_id": .string("min_timeout_1")],
                timeoutSeconds: 0.15
            )
        }
        let req1Text = try client.receiveText()
        let req1JSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(req1Text.utf8))
        #expect(req1JSON["type"]?.stringValue == "qianwen_rpc_request")
        let req1Id = try #require(req1JSON["requestId"]?.stringValue)

        do {
            _ = try await timeoutTask.value
            Issue.record("Expected QianwenRecordError.rpcTimedOut")
        } catch let err as QianwenRecordError {
            #expect(err == .rpcTimedOut(action: "offline_poll"))
        }
        #expect(await server.pendingQianwenRPCCount == 0)

        let cancel1Text = try client.receiveText()
        let cancel1JSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(cancel1Text.utf8))
        #expect(cancel1JSON["type"]?.stringValue == "qianwen_rpc_cancel")
        #expect(cancel1JSON["requestId"]?.stringValue == req1Id)

        // B. Swift Task cancellation emits qianwen_rpc_cancel and cleans up pendingQianwenRPCs
        let cancelTask = Task {
            try await server.sendQianwenRPC(
                action: "offline_summary",
                payload: ["minutes_id": .string("min_cancel_2")],
                timeoutSeconds: 30.0
            )
        }
        let req2Text = try client.receiveText()
        let req2JSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(req2Text.utf8))
        #expect(req2JSON["type"]?.stringValue == "qianwen_rpc_request")
        let req2Id = try #require(req2JSON["requestId"]?.stringValue)

        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(await server.pendingQianwenRPCCount == 0)

        let cancel2Text = try client.receiveText()
        let cancel2JSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(cancel2Text.utf8))
        #expect(cancel2JSON["type"]?.stringValue == "qianwen_rpc_cancel")
        #expect(cancel2JSON["requestId"]?.stringValue == req2Id)

        // C. Late response for cancelled request is safely ignored and next RPC succeeds
        try client.sendText(#"{"type":"qianwen_rpc_response","requestId":"\#(req2Id)","ok":true,"result":{"late":true}}"#)
        let followUpTask = Task {
            try await server.sendQianwenRPC(
                action: "ticket_create",
                payload: ["count": .int(1), "title": .string("After Cancel")],
                timeoutSeconds: 5.0
            )
        }
        let req3Text = try client.receiveText()
        let req3JSON = try JSONDecoder().decode([String: JSONValue].self, from: Data(req3Text.utf8))
        let req3Id = try #require(req3JSON["requestId"]?.stringValue)
        try client.sendText(#"{"type":"qianwen_rpc_response","requestId":"\#(req3Id)","ok":true,"result":{"ok":true}}"#)
        let followUpResult = try await followUpTask.value
        #expect(followUpResult.objectValue?["ok"]?.boolValue == true)
        #expect(await server.pendingQianwenRPCCount == 0)

        await server.stop()
    }

    // MARK: - 5. TingwuStreamingSession Dual-Track First-Batch Timeline Anchor & Dropped Compensation

    private actor ScriptedTingwuWSConnection: TingwuWebSocketConnection {
        let url: URL
        private var queue: [TingwuWebSocketMessage] = []
        private var waiter: CheckedContinuation<TingwuWebSocketMessage, Error>?
        private var closed = false
        private var gateBinarySend: Bool
        private var binaryGateEntered: Bool = false
        private var binaryGateWaiter: CheckedContinuation<Void, Never>?
        private var gateEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var binarySendCount: Int = 0
        private var binaryBytesSent: Int = 0
        private var binarySendWaiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
        private var binaryByteWaiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []

        init(url: URL, gateFirstBinarySend: Bool = false) {
            self.url = url
            self.gateBinarySend = gateFirstBinarySend
        }

        func push(_ text: String) {
            let msg = TingwuWebSocketMessage.text(text)
            if let w = waiter {
                waiter = nil
                w.resume(returning: msg)
            } else {
                queue.append(msg)
            }
        }

        func waitForBinaryGateEntered() async {
            if binaryGateEntered { return }
            await withCheckedContinuation { cont in
                gateEnteredWaiters.append(cont)
            }
        }

        func waitForBinarySends(atLeast target: Int) async {
            if binarySendCount >= target { return }
            await withCheckedContinuation { cont in
                binarySendWaiters.append((target: target, cont: cont))
            }
        }

        func waitForBinaryBytes(atLeast targetBytes: Int) async {
            if binaryBytesSent >= targetBytes { return }
            await withCheckedContinuation { cont in
                binaryByteWaiters.append((target: targetBytes, cont: cont))
            }
        }

        func releaseBinaryGate() {
            gateBinarySend = false
            if let g = binaryGateWaiter {
                binaryGateWaiter = nil
                g.resume()
            }
        }

        func send(_ message: TingwuWebSocketMessage) async throws {
            guard !closed else {
                throw NSError(domain: "ScriptedTingwuWS", code: -1)
            }
            switch message {
            case .text(let txt):
                if txt.contains(#""name":"StartTranscription""#) {
                    push(#"{"header":{"name":"TranscriptionStarted","status":20000000,"task_id":"\#(url.lastPathComponent)"}}"#)
                } else if txt.contains(#""name":"StopTranscription""#) {
                    push(#"{"header":{"name":"TranscriptionCompleted","status":20000000}}"#)
                }
            case .binary(let data):
                if gateBinarySend {
                    binaryGateEntered = true
                    let entered = gateEnteredWaiters
                    gateEnteredWaiters.removeAll()
                    for cont in entered {
                        cont.resume()
                    }
                    await withCheckedContinuation { cont in
                        self.binaryGateWaiter = cont
                    }
                }
                binarySendCount += 1
                binaryBytesSent += data.count
                var remaining: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
                for entry in binarySendWaiters {
                    if binarySendCount >= entry.target {
                        entry.cont.resume()
                    } else {
                        remaining.append(entry)
                    }
                }
                binarySendWaiters = remaining
                var remainingBytes: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
                for entry in binaryByteWaiters {
                    if binaryBytesSent >= entry.target {
                        entry.cont.resume()
                    } else {
                        remainingBytes.append(entry)
                    }
                }
                binaryByteWaiters = remainingBytes
            }
        }

        func receive() async throws -> TingwuWebSocketMessage {
            if !queue.isEmpty {
                return queue.removeFirst()
            }
            if closed {
                throw NSError(domain: "ScriptedTingwuWS", code: -2)
            }
            return try await withCheckedThrowingContinuation { self.waiter = $0 }
        }

        func close(code: URLSessionWebSocketTask.CloseCode, reason: Data?) async {
            closed = true
            releaseBinaryGate()
            let entered = gateEnteredWaiters
            gateEnteredWaiters.removeAll()
            for cont in entered {
                cont.resume()
            }
            let sendWaiters = binarySendWaiters
            binarySendWaiters.removeAll()
            for entry in sendWaiters {
                entry.cont.resume()
            }
            let byteWaiters = binaryByteWaiters
            binaryByteWaiters.removeAll()
            for entry in byteWaiters {
                entry.cont.resume()
            }
            if let w = waiter {
                waiter = nil
                w.resume(throwing: NSError(domain: "ScriptedTingwuWS", code: -2))
            }
        }
    }

    private actor ScriptedTingwuWSTransport: TingwuWebSocketTransport {
        private let gateFirstBinarySend: Bool
        private var connectionsByURL: [String: ScriptedTingwuWSConnection] = [:]

        init(gateFirstBinarySend: Bool = false) {
            self.gateFirstBinarySend = gateFirstBinarySend
        }

        func connect(url: URL) async throws -> any TingwuWebSocketConnection {
            let conn = ScriptedTingwuWSConnection(url: url, gateFirstBinarySend: gateFirstBinarySend)
            connectionsByURL[url.absoluteString] = conn
            return conn
        }

        func connection(for urlString: String) -> ScriptedTingwuWSConnection? {
            connectionsByURL[urlString]
        }
    }

    private actor FixtureTicketProvider: TingwuTicketProviding {
        private var counter = 0

        func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] {
            var out: [TingwuSessionTicket] = []
            for _ in 0..<count {
                counter += 1
                let idx = counter
                out.append(TingwuSessionTicket(
                    minutesId: "min_anchor_\(idx)",
                    noteId: "note_anchor_\(idx)",
                    taskId: "task_anchor_\(idx)",
                    materialId: "mat_anchor_\(idx)",
                    meetingJoinUrl: "wss://tingwu.mock.local/api/ws/v1?mc=anchor_\(idx)"
                ))
            }
            return out
        }

        func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {}
        func deleteTicket(_ ticket: TingwuSessionTicket) async throws {}

        func runOfflineTranscription(
            audioFileURL: URL,
            title: String,
            includeSummary: Bool,
            timeoutSec: Int,
            onProgress: (@Sendable (String) async -> Void)?
        ) async throws -> QianwenOfflineTranscriptionResult {
            throw QianwenRecordError.invalidResponse("unused")
        }
    }

    private actor DroppedDurationBox {
        private var dropped: [SpeakerTrack: Double] = [:]
        func set(_ track: SpeakerTrack, seconds: Double) { dropped[track] = seconds }
        func value(for track: SpeakerTrack) -> Double { dropped[track] ?? 0.0 }
    }

    @Test("TingwuStreamingSession anchors per-track first PCM batch, compensates dropped audio, and preserves rollover offset continuity")
    func tingwuDualTrackFirstBatchTimelineAnchoringDroppedCompensationAndRollover() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b33-anchor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Dual-Track Anchor Test",
            scenario: .techReview,
            audioMode: .dual,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedTingwuWSTransport()
        let ticketProvider = FixtureTicketProvider()
        let droppedBox = DroppedDurationBox()

        actor DraftBox {
            var drafts: [LiveDraftCaption] = []
            func append(_ d: LiveDraftCaption) { drafts.append(d) }
        }
        let draftBox = DraftBox()

        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            routeDetector: { .builtInSpeaker },
            droppedDurationProvider: { track in
                await droppedBox.value(for: track)
            }
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .dual,
            title: meta.title,
            initialOffsetSec: 0.0,
            echoGuardMode: .auto,
            rolloverSeconds: 5.0,
            onDraftUpdate: { draft in await draftBox.append(draft) }
        )

        guard let remoteTicket = await streaming.activeTicket(for: .remote),
              let meTicket = await streaming.activeTicket(for: .me),
              let remoteConn = await transport.connection(for: remoteTicket.meetingJoinUrl),
              let meConn = await transport.connection(for: meTicket.meetingJoinUrl) else {
            Issue.record("Missing dual-track connections")
            return
        }

        let batch100ms = [Float](repeating: 0.1, count: 1_600) // 0.10s at 16 kHz (3,200B Int16)
        let batch5s = [Float](repeating: 0.1, count: 80_000)   // 5.00s at 16 kHz (triggers audioElapsed rollover)

        // 1. Track `.me` starts at 0.20s (first batch anchor = 0.20 - 0.10 = 0.10s).
        //    Track `.remote` starts much later at 4.60s (first batch anchor = 4.60 - 0.10 = 4.50s).
        await streaming.ingestPCM(track: .me, samples: batch100ms, batchEndOffsetSec: 0.20)
        await streaming.ingestPCM(track: .remote, samples: batch100ms, batchEndOffsetSec: 4.60)

        // Subsequent contiguous batches MUST NOT shift the anchored first-batch offsets.
        await streaming.ingestPCM(track: .me, samples: batch100ms, batchEndOffsetSec: 0.30)
        await streaming.ingestPCM(track: .remote, samples: batch100ms, batchEndOffsetSec: 4.70)
        await meConn.waitForBinaryBytes(atLeast: 6_144)     // 2 × 3,200B -> 6 full 1024B frames
        await remoteConn.waitForBinaryBytes(atLeast: 6_144)

        let anchors = await streaming.trackBaseOffsets()
        #expect(abs((anchors[.me] ?? -1) - 0.10) < 0.001)
        #expect(abs((anchors[.remote] ?? -1) - 4.50) < 0.001)

        // 2. `.remote` emits SentenceEnd at Tingwu 1000..3000ms -> anchored at 4.50 + 1.00 = 5.50s .. 7.50s.
        //    `.me` emits speaker-bleed echo at Tingwu 5400..7400ms -> anchored at 0.10 + 5.40 = 5.50s .. 7.50s.
        //    Because both align at 5.50s..7.50s, EchoGuard suppresses the echoed `.me` segment!
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1000,"time":3000,"result":"我们同步一下双轨时间轴对齐方案。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 60_000_000)
        await meConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":5400,"time":7400,"result":"我们同步一下双轨时间轴对齐方案。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 60_000_000)

        // 3. Simulate 1.50s dropped audio on `.remote` followed by post-drop PCM transmission ->
        //    post-drop anchor is recorded at streamSec=0.20 -> sessionSec=4.50+0.20+1.50=6.20,
        //    so subsequent draft & final at stream 5.0s..7.0s map to 6.20 + (5.00 - 0.20) = 11.00s..13.00s.
        await droppedBox.set(.remote, seconds: 1.50)
        await streaming.ingestPCM(track: .remote, samples: batch100ms, batchEndOffsetSec: 4.80)
        await remoteConn.waitForBinaryBytes(atLeast: 9_216) // 3 × 3,200B -> 9 full 1024B frames
        await remoteConn.push(#"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":2,"time":5000,"result":"补偿丢包后的草稿","speaker_id":"1"}}"#)
        await remoteConn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":5000,"time":7000,"result":"补偿丢包后的正式转写。","speaker_id":"1"}}"#)
        for _ in 0..<40 {
            if await draftBox.drafts.count >= 1 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)

        let drafts = await draftBox.drafts
        #expect(drafts.count == 1)
        #expect(abs((drafts.first?.startOffsetSec ?? -1) - 11.00) < 0.01)

        // 4. Trigger 2h50m silent rollover deterministically via audioElapsed >= rolloverSeconds (5.0s) at 10_200.0s.
        await streaming.ingestPCM(track: .remote, samples: batch5s, batchEndOffsetSec: 10_200.0)
        for _ in 0..<40 {
            if await streaming.rolloverCount >= 1 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(await streaming.rolloverCount == 1)

        guard let remoteTicket2 = await streaming.activeTicket(for: .remote),
              remoteTicket2.minutesId != remoteTicket.minutesId,
              let remoteConn2 = await transport.connection(for: remoteTicket2.meetingJoinUrl) else {
            Issue.record("Expected remote track to roll over to second ticket")
            return
        }

        // Right after rollover (total dropped still 1.50s), pre-rollover drops MUST NOT be double-counted:
        // gen 2 Tingwu 1000..3000ms -> 10_200.0 + (1.50 - 1.50) + 1.0 = 10_201.0s!
        await remoteConn2.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1000,"time":3000,"result":"换票后不重复累加历史丢包。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 60_000_000)

        // Additional +0.50s drop during gen 2 (total dropped = 2.00s) -> delta = +0.50s -> 10_200.0 + 0.50 + 4.0 = 10_204.5s!
        await droppedBox.set(.remote, seconds: 2.00)
        await streaming.ingestPCM(track: .remote, samples: batch100ms, batchEndOffsetSec: 10_200.60)
        await remoteConn2.waitForBinaryBytes(atLeast: 3_072) // 1 × 3,200B -> 3 full 1024B frames
        await remoteConn2.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":4000,"time":6000,"result":"换票后新增丢包精准补偿。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 80_000_000)

        await streaming.stop()

        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        let segRemote1 = try #require(loaded.segments.first(where: { $0.speaker == .remote && $0.text.contains("对齐方案") }))
        #expect(abs(segRemote1.startOffsetSec - 5.50) < 0.01)
        #expect(abs(segRemote1.endOffsetSec - 7.50) < 0.01)

        let segMeEcho = try #require(loaded.segments.first(where: { $0.speaker == .me && $0.text.contains("对齐方案") }))
        #expect(abs(segMeEcho.startOffsetSec - 5.50) < 0.01)
        #expect(abs(segMeEcho.endOffsetSec - 7.50) < 0.01)
        #expect(segMeEcho.echoSuppressed == true)

        let segRemoteDropped = try #require(loaded.segments.first(where: { $0.text.contains("补偿丢包后的正式转写") }))
        #expect(abs(segRemoteDropped.startOffsetSec - 11.00) < 0.01)
        #expect(abs(segRemoteDropped.endOffsetSec - 13.00) < 0.01)

        let segPostRoll1 = try #require(loaded.segments.first(where: { $0.text.contains("换票后不重复累加历史丢包") }))
        #expect(abs(segPostRoll1.startOffsetSec - 10_201.00) < 0.01)
        #expect(abs(segPostRoll1.endOffsetSec - 10_203.00) < 0.01)

        let segPostRoll2 = try #require(loaded.segments.first(where: { $0.text.contains("换票后新增丢包精准补偿") }))
        #expect(abs(segPostRoll2.startOffsetSec - 10_204.50) < 0.01)
        #expect(abs(segPostRoll2.endOffsetSec - 10_206.50) < 0.01)
    }

    @Test("TingwuStreamingSession clamps negative first-batch anchor to 0 and compensates internal send-queue drops")
    func tingwuClampsFirstBatchAnchorAndCompensatesInternalQueueDrops() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-b33-clamp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Clamp & Internal Drop Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        let transport = ScriptedTingwuWSTransport(gateFirstBinarySend: true)
        let ticketProvider = FixtureTicketProvider()
        let streaming = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProvider,
            clientFactory: { TingwuRealtimeClient(transport: transport) },
            maxQueuedPCMBatches: 1,
            maxDroppedPCMBatches: 10,
            stallWatchdogSeconds: 0
        )

        try await streaming.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title
        )

        guard let ticket = await streaming.activeTicket(for: .me),
              let conn = await transport.connection(for: ticket.meetingJoinUrl) else {
            Issue.record("Missing mic connection")
            return
        }

        // 1600 samples = 0.10s, batchEndOffsetSec = 0.02s -> 0.02 - 0.10 = -0.08 -> clamped to 0.0!
        let batch100ms = [Float](repeating: 0.05, count: 1_600)
        await streaming.ingestPCM(track: .me, samples: batch100ms, batchEndOffsetSec: 0.02)
        #expect(await streaming.trackBaseOffsets()[.me] == 0.0)

        // Let sendTask dequeue batch #1 and pause on the binary gate, then push 2 more batches into buffer size 1
        // so exactly 1 batch (0.10s) is dropped internally by AsyncStream(.bufferingNewest(1)).
        await conn.waitForBinaryGateEntered()
        await streaming.ingestPCM(track: .me, samples: batch100ms, batchEndOffsetSec: 0.12)
        await streaming.ingestPCM(track: .me, samples: batch100ms, batchEndOffsetSec: 0.22)
        await conn.releaseBinaryGate()
        await conn.waitForBinaryBytes(atLeast: 6_144) // 2 transmitted 100ms batches (6 × 1024B)

        let droppedSec = await streaming.cumulativeDroppedDurations()[.me] ?? 0.0
        #expect(abs(droppedSec - 0.10) < 0.001)

        // Emitted SentenceEnd(begin_time: 1000, time: 2000) must shift by 0.0 + 0.10 = 0.10 -> 1.10 .. 2.10!
        await conn.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":1000,"time":2000,"result":"内部丢包补偿验证。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 80_000_000)

        await streaming.stop()

        let loaded = try await store.loadSession(sessionId: meta.sessionId)
        let seg = try #require(loaded.segments.first)
        #expect(abs(seg.startOffsetSec - 1.10) < 0.01)
        #expect(abs(seg.endOffsetSec - 2.10) < 0.01)
    }

    @Test("F3: Piecewise timeline anchors keep late pre-drop SentenceEnd unshifted while accurately shifting post-drop events")
    func tingwuPiecewiseAnchorsPreventRetroactiveShiftOfPreDropLateSentenceEnd() async throws {
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-f3-piecewise-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let store = SessionStore(baseDirectory: tmpBase)
        let meta = try await store.createSession(
            title: "Piecewise Anchor F3 Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )

        // Part A: Internal send-queue drop of 2.0s between Batch 1 (0s..1s) and Batch 2 (3s..4s).
        let transportInternal = ScriptedTingwuWSTransport(gateFirstBinarySend: true)
        let ticketProviderInternal = FixtureTicketProvider()
        actor DraftCollector {
            var drafts: [LiveDraftCaption] = []
            func append(_ d: LiveDraftCaption) { drafts.append(d) }
        }
        let draftCollector = DraftCollector()

        let streamingInternal = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProviderInternal,
            clientFactory: { TingwuRealtimeClient(transport: transportInternal) },
            maxQueuedPCMBatches: 1,
            maxDroppedPCMBatches: 10,
            stallWatchdogSeconds: 0
        )

        try await streamingInternal.start(
            sessionId: meta.sessionId,
            recordingMode: .micOnly,
            title: meta.title,
            onDraftUpdate: { draft in await draftCollector.append(draft) }
        )

        guard let ticketA = await streamingInternal.activeTicket(for: .me),
              let connA = await transportInternal.connection(for: ticketA.meetingJoinUrl) else {
            Issue.record("Missing internal-drop connection")
            return
        }

        let batch1s = [Float](repeating: 0.1, count: 16_000)   // 1.0s at 16 kHz
        let batch2s = [Float](repeating: 0.1, count: 32_000)   // 2.0s at 16 kHz

        // Feed Batch 1 (session 0s..1s -> transmitted on stream 0s..1s) and pause on the WS binary gate.
        await streamingInternal.ingestPCM(track: .me, samples: batch1s, batchEndOffsetSec: 1.0)
        await connA.waitForBinaryGateEntered()

        // Enqueue a 2.0s batch (session 1s..3s), then immediately enqueue Batch 2 (session 3s..4s)
        // so `.bufferingNewest(1)` drops the entire 2.0s batch internally before transmitting Batch 2 on stream 1s..2s.
        await streamingInternal.ingestPCM(track: .me, samples: batch2s, batchEndOffsetSec: 3.0)
        await streamingInternal.ingestPCM(track: .me, samples: batch1s, batchEndOffsetSec: 4.0)
        await connA.releaseBinaryGate()
        await connA.waitForBinaryBytes(atLeast: 63_488) // 2 transmitted 1.0s batches (62 × 1024B)

        let internalDropped = await streamingInternal.cumulativeDroppedDurations()[.me] ?? 0.0
        #expect(abs(internalDropped - 2.0) < 0.001)

        // Deliver a LATE pre-drop SentenceEnd (stream 0.2s..0.8s) AND a post-drop SentenceEnd (stream 1.1s..1.9s),
        // plus pre-drop & post-drop intermediate drafts, AFTER the 2.0s drop has already occurred.
        await connA.push(#"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":1,"time":500,"result":"丢包前迟到草稿","speaker_id":"1"}}"#)
        await connA.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":200,"time":800,"result":"丢包前迟到终稿。","speaker_id":"1"}}"#)
        await connA.push(#"{"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"index":2,"time":1500,"result":"丢包后草稿","speaker_id":"1"}}"#)
        await connA.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":1100,"time":1900,"result":"丢包后正式终稿。","speaker_id":"1"}}"#)
        for _ in 0..<40 {
            if await draftCollector.drafts.count >= 2 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)

        await streamingInternal.stop()

        let draftsA = await draftCollector.drafts
        #expect(draftsA.count == 2)
        #expect(abs((draftsA.first(where: { $0.text == "丢包前迟到草稿" })?.startOffsetSec ?? -1) - 0.50) < 0.01)
        #expect(abs((draftsA.first(where: { $0.text == "丢包后草稿" })?.startOffsetSec ?? -1) - 3.50) < 0.01)

        let loadedA = try await store.loadSession(sessionId: meta.sessionId)
        let preDropSegA = try #require(loadedA.segments.first(where: { $0.text == "丢包前迟到终稿。" }))
        #expect(abs(preDropSegA.startOffsetSec - 0.20) < 0.01)
        #expect(abs(preDropSegA.endOffsetSec - 0.80) < 0.01)

        let postDropSegA = try #require(loadedA.segments.first(where: { $0.text == "丢包后正式终稿。" }))
        #expect(abs(postDropSegA.startOffsetSec - 3.10) < 0.01)
        #expect(abs(postDropSegA.endOffsetSec - 3.90) < 0.01)

        // Part B: External droppedDurationProvider drop of 2.0s with real wall-clock Batch 2 (3s..4s) —
        // MUST NOT shift pre-drop late SentenceEnd AND MUST NOT double-count wall-clock gap + external drop.
        let metaB = try await store.createSession(
            title: "Piecewise Anchor External Drop Test",
            scenario: .techReview,
            audioMode: .micOnly,
            captureEngine: .processTap,
            asrProvider: "tingwu_qianwen"
        )
        let transportExt = ScriptedTingwuWSTransport()
        let ticketProviderExt = FixtureTicketProvider()
        let droppedBoxExt = DroppedDurationBox()
        let streamingExt = TingwuStreamingSession(
            store: store,
            ticketProvider: ticketProviderExt,
            clientFactory: { TingwuRealtimeClient(transport: transportExt) },
            stallWatchdogSeconds: 0,
            droppedDurationProvider: { track in await droppedBoxExt.value(for: track) }
        )

        try await streamingExt.start(
            sessionId: metaB.sessionId,
            recordingMode: .micOnly,
            title: metaB.title
        )

        guard let ticketB = await streamingExt.activeTicket(for: .me),
              let connB = await transportExt.connection(for: ticketB.meetingJoinUrl) else {
            Issue.record("Missing external-drop connection")
            return
        }

        // Batch 1: session 0s..1s -> transmitted on stream 0s..1s.
        await streamingExt.ingestPCM(track: .me, samples: batch1s, batchEndOffsetSec: 1.0)
        await connB.waitForBinaryBytes(atLeast: 31_744) // 1 transmitted 1.0s batch (31 × 1024B)

        // External upstream drops 2.0s AND wall clock advances to Batch 2 at session 3s..4s -> stream 1s..2s.
        await droppedBoxExt.set(.me, seconds: 2.0)
        await streamingExt.ingestPCM(track: .me, samples: batch1s, batchEndOffsetSec: 4.0)
        await connB.waitForBinaryBytes(atLeast: 63_488) // 2 transmitted 1.0s batches (62 × 1024B)

        await connB.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":1,"begin_time":200,"time":800,"result":"外部丢包前迟到终稿。","speaker_id":"1"}}"#)
        await connB.push(#"{"header":{"name":"SentenceEnd","status":20000000},"payload":{"index":2,"begin_time":1100,"time":1900,"result":"外部丢包后不双倍累加终稿。","speaker_id":"1"}}"#)
        try await Task.sleep(nanoseconds: 80_000_000)

        await streamingExt.stop()

        let loadedB = try await store.loadSession(sessionId: metaB.sessionId)
        let preDropSegB = try #require(loadedB.segments.first(where: { $0.text == "外部丢包前迟到终稿。" }))
        #expect(abs(preDropSegB.startOffsetSec - 0.20) < 0.01)
        #expect(abs(preDropSegB.endOffsetSec - 0.80) < 0.01)

        let postDropSegB = try #require(loadedB.segments.first(where: { $0.text == "外部丢包后不双倍累加终稿。" }))
        #expect(abs(postDropSegB.startOffsetSec - 3.10) < 0.01)
        #expect(abs(postDropSegB.endOffsetSec - 3.90) < 0.01)
    }
}
