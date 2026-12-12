import Foundation
import os
import Testing
@testable import MeetingCopilotCore

final class MockASRURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlers = OSAllocatedUnfairLock(initialState: [String: Handler]())

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("ASRHubClient")
struct ASRHubClientTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockASRURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempAudioFile(ext: String = "m4a") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mc-asr-\(UUID().uuidString).\(ext)")
        try Data("FAKE_AUDIO_BYTES_12345".utf8).write(to: url)
        return url
    }

    @Test("Builds RFC-compliant multipart payload with model, response_format, and file")
    func multipartBodyStructure() {
        let payload = ASRHubClient.buildMultipartBody(
            fileData: Data("AUDIO_PAYLOAD".utf8),
            filename: "00001_remote.m4a",
            mimeType: "audio/mp4",
            model: "doubao",
            boundary: "TEST-BOUNDARY"
        )
        let str = String(data: payload, encoding: .utf8) ?? ""
        #expect(str.contains("--TEST-BOUNDARY\r\n"))
        #expect(str.contains("name=\"model\"\r\n\r\ndoubao\r\n"))
        #expect(str.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        #expect(str.contains("name=\"file\"; filename=\"00001_remote.m4a\""))
        #expect(str.contains("Content-Type: audio/mp4"))
        #expect(str.contains("AUDIO_PAYLOAD"))
        #expect(str.contains("--TEST-BOUNDARY--\r\n"))
    }

    @Test("Decodes successful transcription and attaches Bearer token")
    func transcribesSuccessfully() async throws {
        let host = "asr-ok-\(UUID().uuidString.prefix(8)).test"
        MockASRURLProtocol.register(host: host) { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/v1/audio/transcriptions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-test-token")
            let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
            #expect(contentType.hasPrefix("multipart/form-data; boundary="))

            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let json = Data("{\"text\":\"服务端接口已经灰度上线。\",\"provider\":\"doubao\"}".utf8)
            return (response, json)
        }
        defer { MockASRURLProtocol.unregister(host: host) }

        let fileURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = try ASRHubClient(
            baseURLString: "http://\(host)",
            bearerToken: "secret-test-token",
            session: makeMockSession()
        )
        let result = try await client.transcribe(fileURL: fileURL, provider: "auto")
        #expect(result == .text("服务端接口已经灰度上线。", provider: "doubao"))
    }

    @Test("Treats HTTP 502 'Empty transcription result' as skippedEmpty without error")
    func handlesEmpty502AsSkippedEmpty() async throws {
        let host = "asr-empty-\(UUID().uuidString.prefix(8)).test"
        MockASRURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!
            let body = Data("{\"detail\":\"Empty transcription result\"}".utf8)
            return (response, body)
        }
        defer { MockASRURLProtocol.unregister(host: host) }

        let fileURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = try ASRHubClient(baseURLString: "http://\(host)", session: makeMockSession())
        let result = try await client.transcribe(fileURL: fileURL, provider: "auto")
        #expect(result == .skippedEmpty)
    }

    @Test("Throws retryable error on HTTP 503 and parses /health")
    func handles503AndHealthCheck() async throws {
        let host = "asr-health-\(UUID().uuidString.prefix(8)).test"
        MockASRURLProtocol.register(host: host) { request in
            if request.url?.path == "/health" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let body = Data("{\"status\":\"ok\",\"asr_enabled\":true,\"enabled_providers\":[\"doubao\",\"qwen\"]}".utf8)
                return (response, body)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (response, Data("service overloaded".utf8))
        }
        defer { MockASRURLProtocol.unregister(host: host) }

        let fileURL = try makeTempAudioFile()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = try ASRHubClient(baseURLString: "http://\(host)", session: makeMockSession())
        let health = try await client.checkHealth()
        #expect(health.isHealthy)
        #expect(health.enabledProviders == ["doubao", "qwen"])

        do {
            _ = try await client.transcribe(fileURL: fileURL, provider: "auto")
            Issue.record("Expected HTTP 503 to throw")
        } catch let err as ASRClientError {
            #expect(err.isRetryable == true)
        }
    }
}
