import Foundation
import Testing
@testable import MeetingCopilotCore

@Suite("ASRHubStreamingPreview")
struct ASRHubStreamingPreviewTests {
    @Test("buildWebSocketURL maps http/https schemes, normalizes slashes, preserves custom base path, and defaults blank provider")
    func buildWebSocketURLMappings() throws {
        let httpBase = try #require(URL(string: "http://127.0.0.1:8765"))
        let wsURL = try #require(
            ASRHubStreamingPreviewClient.buildWebSocketURL(baseURL: httpBase, provider: "funasr")
        )
        let wsComponents = try #require(URLComponents(url: wsURL, resolvingAgainstBaseURL: false))
        #expect(wsComponents.scheme == "ws")
        #expect(wsComponents.host == "127.0.0.1")
        #expect(wsComponents.port == 8765)
        #expect(wsComponents.path == "/ws/transcribe")
        #expect(wsComponents.queryItems == [
            URLQueryItem(name: "provider", value: "funasr"),
            URLQueryItem(name: "llm_mode", value: "off"),
            URLQueryItem(name: "sample_rate", value: "16000")
        ])

        let httpsTrailing = try #require(URL(string: "https://asr.example.com/hub/api///"))
        let wssURL = try #require(
            ASRHubStreamingPreviewClient.buildWebSocketURL(
                baseURL: httpsTrailing,
                provider: "   ",
                sampleRate: 16_000
            )
        )
        let wssComponents = try #require(URLComponents(url: wssURL, resolvingAgainstBaseURL: false))
        #expect(wssComponents.scheme == "wss")
        #expect(wssComponents.host == "asr.example.com")
        #expect(wssComponents.path == "/hub/api/ws/transcribe")
        #expect(wssComponents.queryItems == [
            URLQueryItem(name: "provider", value: "auto"),
            URLQueryItem(name: "llm_mode", value: "off"),
            URLQueryItem(name: "sample_rate", value: "16000")
        ])

        let localhostBase = try #require(URL(string: "http://localhost:9000/"))
        let customRateURL = try #require(
            ASRHubLivePreviewManager.buildWebSocketURL(
                baseURL: localhostBase,
                provider: "paraformer",
                sampleRate: 8_000
            )
        )
        let customComponents = try #require(URLComponents(url: customRateURL, resolvingAgainstBaseURL: false))
        #expect(customComponents.path == "/ws/transcribe")
        #expect(customComponents.queryItems == [
            URLQueryItem(name: "provider", value: "paraformer"),
            URLQueryItem(name: "llm_mode", value: "off"),
            URLQueryItem(name: "sample_rate", value: "8000")
        ])

        let invalidScheme = try #require(URL(string: "ftp://asr.example.com"))
        #expect(ASRHubStreamingPreviewClient.buildWebSocketURL(baseURL: invalidScheme, provider: "auto") == nil)
    }

    @Test("float32ToPCM16LE clamps out-of-range samples and emits exact little-endian Int16 bytes")
    func float32ToPCM16LEClampingAndBytes() {
        let samples: [Float] = [-1.5, -1.0, 0.0, 0.5, 1.0, 1.5]
        let pcm = ASRHubStreamingPreviewClient.float32ToPCM16LE(samples)

        // Expected signed Int16 values:
        // -1.5 -> -32767 (0x8001 -> LE: 0x01, 0x80)
        // -1.0 -> -32767 (0x8001 -> LE: 0x01, 0x80)
        //  0.0 ->      0 (0x0000 -> LE: 0x00, 0x00)
        //  0.5 ->  16384 (0x4000 -> LE: 0x00, 0x40)
        //  1.0 ->  32767 (0x7FFF -> LE: 0xFF, 0x7F)
        //  1.5 ->  32767 (0x7FFF -> LE: 0xFF, 0x7F)
        let expectedBytes: [UInt8] = [
            0x01, 0x80,
            0x01, 0x80,
            0x00, 0x00,
            0x00, 0x40,
            0xFF, 0x7F,
            0xFF, 0x7F
        ]
        #expect(Array(pcm) == expectedBytes)
        #expect(ASRHubLivePreviewManager.float32ToPCM16LE([]).isEmpty)
    }

    @Test("parseServerMessage decodes ready, partial, final with refined_text fallback, error, and ignores invalid frames")
    func parseServerMessageVariants() {
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"ready","provider":"funasr"}"#)
                == .ready(provider: "funasr")
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"partial","text":"你好世界","provider":"funasr"}"#)
                == .partial(text: "你好世界", provider: "funasr")
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"final","text":"今天讨论发布计划","provider":"paraformer"}"#)
                == .final(text: "今天讨论发布计划", provider: "paraformer")
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"final","text":"","refined_text":"今天讨论发布计划。","provider":"paraformer"}"#)
                == .final(text: "今天讨论发布计划。", provider: "paraformer")
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"final","refined_text":"仅包含润色文本"}"#)
                == .final(text: "仅包含润色文本", provider: nil)
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"error","code":"upstream_timeout","detail":"asr timeout"}"#)
                == .error(code: "upstream_timeout", detail: "asr timeout")
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage(#"{"type":"pong"}"#) == nil
        )
        #expect(
            ASRHubStreamingPreviewClient.parseServerMessage("not-valid-json") == nil
        )
    }

    @Test("ASRHealthStatus decodes streaming_ws and remains backward-compatible when omitted")
    func healthStatusStreamingWSDecoding() throws {
        let withStreamingJSON = Data(#"{"status":"ok","asr_enabled":true,"enabled_providers":["funasr"],"streaming_ws":true}"#.utf8)
        let decodedWithStreaming = try JSONDecoder().decode(ASRHealthStatus.self, from: withStreamingJSON)
        #expect(decodedWithStreaming.status == "ok")
        #expect(decodedWithStreaming.asrEnabled == true)
        #expect(decodedWithStreaming.enabledProviders == ["funasr"])
        #expect(decodedWithStreaming.streamingWS == true)
        #expect(decodedWithStreaming.isHealthy == true)

        let legacyJSON = Data(#"{"status":"ok","asr_enabled":true,"enabled_providers":["whisper"]}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(ASRHealthStatus.self, from: legacyJSON)
        #expect(decodedLegacy.streamingWS == false)
        #expect(decodedLegacy.isHealthy == true)

        let defaultInit = ASRHealthStatus(status: "ok", asrEnabled: true, enabledProviders: ["auto"])
        #expect(defaultInit.streamingWS == false)
    }
}
