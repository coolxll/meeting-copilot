import Foundation

public enum ASRTranscriptionResult: Sendable, Equatable {
    case text(String, provider: String?)
    case skippedEmpty
}

public struct ASRHealthStatus: Codable, Sendable, Equatable {
    public let status: String
    public let asrEnabled: Bool
    public let enabledProviders: [String]
    public let streamingWS: Bool

    enum CodingKeys: String, CodingKey {
        case status
        case asrEnabled = "asr_enabled"
        case enabledProviders = "enabled_providers"
        case streamingWS = "streaming_ws"
    }

    public init(
        status: String,
        asrEnabled: Bool,
        enabledProviders: [String],
        streamingWS: Bool = false
    ) {
        self.status = status
        self.asrEnabled = asrEnabled
        self.enabledProviders = enabledProviders
        self.streamingWS = streamingWS
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.status = (try? container.decode(String.self, forKey: .status)) ?? "unknown"
        self.asrEnabled = (try? container.decode(Bool.self, forKey: .asrEnabled)) ?? false
        self.enabledProviders = (try? container.decode([String].self, forKey: .enabledProviders)) ?? []
        self.streamingWS = (try? container.decode(Bool.self, forKey: .streamingWS)) ?? false
    }

    public var isHealthy: Bool {
        status.lowercased() == "ok" && asrEnabled
    }
}

public enum ASRClientError: Error, LocalizedError, Sendable, Equatable {
    case invalidBaseURL(String)
    case missingAudioFile(String)
    case httpError(statusCode: Int, message: String, retryable: Bool)
    case invalidResponse(String)
    case networkError(String)

    public var isRetryable: Bool {
        switch self {
        case .httpError(_, _, let retryable):
            return retryable
        case .networkError:
            return true
        case .invalidBaseURL, .missingAudioFile, .invalidResponse:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let url):
            return "无效的 ASR 服务地址: \(url)"
        case .missingAudioFile(let path):
            return "音频切片文件不存在: \(path)"
        case .httpError(let code, let msg, _):
            return "ASR HTTP \(code): \(msg)"
        case .invalidResponse(let msg):
            return "ASR 响应解析失败: \(msg)"
        case .networkError(let msg):
            return "ASR 网络错误: \(msg)"
        }
    }
}

public protocol ASRTranscribing: Sendable {
    func transcribe(fileURL: URL, provider: String) async throws -> ASRTranscriptionResult
    func checkHealth() async throws -> ASRHealthStatus
}

public struct ASRHubClient: ASRTranscribing, Sendable {
    public let baseURL: URL
    public let bearerToken: String?
    public let timeoutSeconds: TimeInterval
    private let session: URLSession

    public init(
        baseURLString: String,
        bearerToken: String? = nil,
        timeoutSeconds: TimeInterval = 45.0,
        session: URLSession = .shared
    ) throws {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            throw ASRClientError.invalidBaseURL(baseURLString)
        }
        self.baseURL = url
        let cleanToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bearerToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        self.timeoutSeconds = timeoutSeconds
        self.session = session
    }

    public init(
        baseURL: URL,
        bearerToken: String? = nil,
        timeoutSeconds: TimeInterval = 45.0,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        let cleanToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bearerToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        self.timeoutSeconds = timeoutSeconds
        self.session = session
    }

    public func checkHealth() async throws -> ASRHealthStatus {
        let endpoint = endpointURL(path: "health")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = min(15.0, timeoutSeconds)
        applyAuthHeader(to: &request)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ASRClientError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ASRClientError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw ASRClientError.httpError(
                statusCode: http.statusCode,
                message: String(bodyText.prefix(240)),
                retryable: http.statusCode >= 500 || http.statusCode == 429
            )
        }

        do {
            return try JSONDecoder().decode(ASRHealthStatus.self, from: data)
        } catch {
            throw ASRClientError.invalidResponse(error.localizedDescription)
        }
    }

    public func transcribe(fileURL: URL, provider: String) async throws -> ASRTranscriptionResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ASRClientError.missingAudioFile(fileURL.path)
        }
        let fileData = try Data(contentsOf: fileURL)
        let ext = fileURL.pathExtension.lowercased()
        let mimeType = (ext == "wav") ? "audio/wav" : "audio/mp4"
        let boundary = "Boundary-MeetingCopilot-\(UUID().uuidString)"
        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = cleanProvider.isEmpty ? "auto" : cleanProvider

        let body = Self.buildMultipartBody(
            fileData: fileData,
            filename: fileURL.lastPathComponent,
            mimeType: mimeType,
            model: effectiveModel,
            boundary: boundary
        )

        let endpoint = endpointURL(path: "v1/audio/transcriptions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("\(body.count)", forHTTPHeaderField: "Content-Length")
        applyAuthHeader(to: &request)
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ASRClientError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ASRClientError.invalidResponse("非 HTTP 响应")
        }

        let bodyString = String(data: data, encoding: .utf8) ?? ""

        // asr-hub convention: HTTP 502 with "Empty transcription result" indicates silence / no recognizable speech.
        if http.statusCode == 502 && bodyString.localizedCaseInsensitiveContains("Empty transcription result") {
            return .skippedEmpty
        }

        guard (200...299).contains(http.statusCode) else {
            let retryable = http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500
            throw ASRClientError.httpError(
                statusCode: http.statusCode,
                message: String(bodyString.prefix(300)),
                retryable: retryable
            )
        }

        struct TranscriptionResponsePayload: Decodable {
            let text: String?
            let provider: String?
            let engine: String?
        }

        do {
            let decoded = try JSONDecoder().decode(TranscriptionResponsePayload.self, from: data)
            let cleaned = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                return .skippedEmpty
            }
            return .text(cleaned, provider: decoded.provider ?? decoded.engine ?? effectiveModel)
        } catch {
            throw ASRClientError.invalidResponse(error.localizedDescription)
        }
    }

    public static func buildMultipartBody(
        fileData: Data,
        filename: String,
        mimeType: String,
        model: String,
        responseFormat: String = "json",
        boundary: String
    ) -> Data {
        var body = Data()
        let lineBreak = "\r\n"

        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\(lineBreak)".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\(lineBreak)\(lineBreak)".utf8))
            body.append(Data("\(value)\(lineBreak)".utf8))
        }

        appendField(name: "model", value: model)
        appendField(name: "response_format", value: responseFormat)

        body.append(Data("--\(boundary)\(lineBreak)".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\(lineBreak)".utf8))
        body.append(Data("Content-Type: \(mimeType)\(lineBreak)\(lineBreak)".utf8))
        body.append(fileData)
        body.append(Data(lineBreak.utf8))
        body.append(Data("--\(boundary)--\(lineBreak)".utf8))

        return body
    }

    private func endpointURL(path: String) -> URL {
        var cleaned = baseURL.absoluteString
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return URL(string: "\(cleaned)/\(path)") ?? baseURL.appendingPathComponent(path)
    }

    private func applyAuthHeader(to request: inout URLRequest) {
        if let token = bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}
