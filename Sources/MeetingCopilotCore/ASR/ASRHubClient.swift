import Foundation

public struct ASRDiarizedSubSegment: Sendable, Equatable {
    public let startOffsetSec: Double
    public let endOffsetSec: Double
    public let text: String
    public let speakerId: String?
    public let speakerName: String?
    public let confidence: String?

    public init(
        startOffsetSec: Double,
        endOffsetSec: Double,
        text: String,
        speakerId: String? = nil,
        speakerName: String? = nil,
        confidence: String? = nil
    ) {
        self.startOffsetSec = max(0, startOffsetSec)
        self.endOffsetSec = max(self.startOffsetSec, endOffsetSec)
        self.text = text
        self.speakerId = speakerId
        self.speakerName = speakerName
        self.confidence = confidence
    }
}

public enum ASRTranscriptionResult: Sendable, Equatable {
    case text(String, provider: String?)
    case diarized([ASRDiarizedSubSegment], provider: String?)
    case skippedEmpty
}

public struct ASRHealthStatus: Codable, Sendable, Equatable {
    public let status: String
    public let asrEnabled: Bool
    public let enabledProviders: [String]
    public let streamingWS: Bool
    public let diarizationEnabled: Bool
    public let diarizationAvailable: Bool
    public let diarizationEngine: String?
    public let diarizationOnlineSupported: Bool

    enum CodingKeys: String, CodingKey {
        case status
        case asrEnabled = "asr_enabled"
        case enabledProviders = "enabled_providers"
        case streamingWS = "streaming_ws"
        case diarizationEnabled = "diarization_enabled"
        case diarizationAvailable = "diarization_available"
        case diarizationEngine = "diarization_engine"
        case diarizationOnlineSupported = "diarization_online_supported"
    }

    public init(
        status: String,
        asrEnabled: Bool,
        enabledProviders: [String],
        streamingWS: Bool = false,
        diarizationEnabled: Bool = false,
        diarizationAvailable: Bool = false,
        diarizationEngine: String? = nil,
        diarizationOnlineSupported: Bool = false
    ) {
        self.status = status
        self.asrEnabled = asrEnabled
        self.enabledProviders = enabledProviders
        self.streamingWS = streamingWS
        self.diarizationEnabled = diarizationEnabled
        self.diarizationAvailable = diarizationAvailable
        self.diarizationEngine = diarizationEngine
        self.diarizationOnlineSupported = diarizationOnlineSupported
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.status = (try? container.decode(String.self, forKey: .status)) ?? "unknown"
        self.asrEnabled = (try? container.decode(Bool.self, forKey: .asrEnabled)) ?? false
        self.enabledProviders = (try? container.decode([String].self, forKey: .enabledProviders)) ?? []
        self.streamingWS = (try? container.decode(Bool.self, forKey: .streamingWS)) ?? false
        self.diarizationEnabled = (try? container.decode(Bool.self, forKey: .diarizationEnabled)) ?? false
        self.diarizationAvailable = (try? container.decode(Bool.self, forKey: .diarizationAvailable)) ?? false
        self.diarizationEngine = try? container.decodeIfPresent(String.self, forKey: .diarizationEngine)
        self.diarizationOnlineSupported = (try? container.decode(Bool.self, forKey: .diarizationOnlineSupported)) ?? false
    }

    public var isHealthy: Bool {
        status.lowercased() == "ok" && asrEnabled
    }
}

public struct ASRJobSubmissionResponse: Codable, Sendable, Equatable {
    public let jobId: String
    public let status: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status
    }

    public init(jobId: String, status: String) {
        self.jobId = jobId
        self.status = status
    }
}

public struct ASRJobSegment: Codable, Sendable, Equatable {
    public let index: Int?
    public let startS: Double?
    public let endS: Double?
    public let startMs: Int?
    public let endMs: Int?
    public let speakerId: String?
    public let speakerName: String?
    public let text: String
    public let provider: String?

    enum CodingKeys: String, CodingKey {
        case index
        case startS = "start_s"
        case endS = "end_s"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case speakerId = "speaker_id"
        case speakerName = "speaker_name"
        case text
        case provider
    }

    public init(
        index: Int? = nil,
        startS: Double? = nil,
        endS: Double? = nil,
        startMs: Int? = nil,
        endMs: Int? = nil,
        speakerId: String? = nil,
        speakerName: String? = nil,
        text: String,
        provider: String? = nil
    ) {
        self.index = index
        self.startS = startS
        self.endS = endS
        self.startMs = startMs
        self.endMs = endMs
        self.speakerId = speakerId
        self.speakerName = speakerName
        self.text = text
        self.provider = provider
    }
}

public struct ASRJobStatusResponse: Codable, Sendable, Equatable {
    public let jobId: String?
    public let status: String
    public let error: String?
    public let text: String?
    public let provider: String?
    public let segments: [ASRJobSegment]?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status
        case error
        case text
        case provider
        case segments
    }

    public init(
        jobId: String? = nil,
        status: String,
        error: String? = nil,
        text: String? = nil,
        provider: String? = nil,
        segments: [ASRJobSegment]? = nil
    ) {
        self.jobId = jobId
        self.status = status
        self.error = error
        self.text = text
        self.provider = provider
        self.segments = segments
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
    func transcribe(
        fileURL: URL,
        provider: String,
        diarize: Bool,
        sessionId: String?,
        track: SpeakerTrack?,
        localOnly: Bool
    ) async throws -> ASRTranscriptionResult
    func checkHealth() async throws -> ASRHealthStatus
}

public extension ASRTranscribing {
    func transcribe(
        fileURL: URL,
        provider: String,
        diarize: Bool,
        sessionId: String?,
        track: SpeakerTrack?,
        localOnly: Bool
    ) async throws -> ASRTranscriptionResult {
        try await transcribe(fileURL: fileURL, provider: provider)
    }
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
        try await transcribe(
            fileURL: fileURL,
            provider: provider,
            diarize: false,
            sessionId: nil,
            track: nil,
            localOnly: false
        )
    }

    public func transcribe(
        fileURL: URL,
        provider: String,
        diarize: Bool,
        sessionId: String?,
        track: SpeakerTrack?,
        localOnly: Bool
    ) async throws -> ASRTranscriptionResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ASRClientError.missingAudioFile(fileURL.path)
        }
        let fileData = try Data(contentsOf: fileURL)
        let ext = fileURL.pathExtension.lowercased()
        let mimeType = (ext == "wav") ? "audio/wav" : "audio/mp4"
        let boundary = "Boundary-MeetingCopilot-\(UUID().uuidString)"
        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = cleanProvider.isEmpty ? "auto" : cleanProvider

        var extraFields: [(String, String)] = []
        let responseFormat: String
        if diarize {
            responseFormat = "verbose_json"
            extraFields.append(("diarize", "true"))
            if let cleanSession = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanSession.isEmpty {
                extraFields.append(("session_id", cleanSession))
            }
            let trackWire: String
            switch track {
            case .me:
                trackWire = "mic"
            case .remote:
                trackWire = "remote"
            case .none:
                trackWire = "default"
            }
            extraFields.append(("track", trackWire))
            extraFields.append(("local_only", localOnly ? "true" : "false"))
        } else {
            responseFormat = "json"
            if localOnly {
                extraFields.append(("local_only", "true"))
            }
        }

        let body = Self.buildMultipartBody(
            fileData: fileData,
            filename: fileURL.lastPathComponent,
            mimeType: mimeType,
            model: effectiveModel,
            responseFormat: responseFormat,
            extraFields: extraFields,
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

        struct VerboseSegmentPayload: Decodable {
            let id: Int?
            let start: Double?
            let end: Double?
            let text: String?
            let speakerId: String?
            let speakerName: String?
            let speakerConfidence: String?
            let provider: String?

            enum CodingKeys: String, CodingKey {
                case id, start, end, text, provider
                case speakerId = "speaker_id"
                case speakerName = "speaker_name"
                case speakerConfidence = "speaker_confidence"
            }
        }

        struct TranscriptionResponsePayload: Decodable {
            let text: String?
            let provider: String?
            let engine: String?
            let diarized: Bool?
            let speakerId: String?
            let segments: [VerboseSegmentPayload]?

            enum CodingKeys: String, CodingKey {
                case text, provider, engine, diarized, segments
                case speakerId = "speaker_id"
            }
        }

        do {
            let decoded = try JSONDecoder().decode(TranscriptionResponsePayload.self, from: data)
            let resolvedProvider = decoded.provider ?? decoded.engine ?? effectiveModel

            if diarize {
                if let rawSegments = decoded.segments, !rawSegments.isEmpty {
                    let mapped: [ASRDiarizedSubSegment] = rawSegments.compactMap { seg in
                        let cleanedText = (seg.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanedText.isEmpty else { return nil }
                        let start = max(0, seg.start ?? 0)
                        let end = max(start, seg.end ?? start)
                        let effectiveSpeakerId = seg.speakerId ?? decoded.speakerId
                        return ASRDiarizedSubSegment(
                            startOffsetSec: start,
                            endOffsetSec: end,
                            text: cleanedText,
                            speakerId: effectiveSpeakerId,
                            speakerName: seg.speakerName,
                            confidence: seg.speakerConfidence
                        )
                    }
                    let hasSpeakerMetadata = (decoded.diarized == true)
                        || mapped.count > 1
                        || mapped.contains(where: {
                            ($0.speakerId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                                || ($0.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        })
                    if !mapped.isEmpty && hasSpeakerMetadata {
                        let segProvider = rawSegments.first?.provider ?? resolvedProvider
                        return .diarized(mapped, provider: segProvider)
                    }
                }
                let cleaned = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty {
                    return .skippedEmpty
                }
                if decoded.diarized == true,
                   let topSpeaker = decoded.speakerId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !topSpeaker.isEmpty {
                    return .diarized([
                        ASRDiarizedSubSegment(
                            startOffsetSec: 0,
                            endOffsetSec: 0,
                            text: cleaned,
                            speakerId: topSpeaker
                        )
                    ], provider: resolvedProvider)
                }
                return .text(cleaned, provider: resolvedProvider)
            }

            let cleaned = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                return .skippedEmpty
            }
            return .text(cleaned, provider: resolvedProvider)
        } catch {
            throw ASRClientError.invalidResponse(error.localizedDescription)
        }
    }

    public func submitDiarizationJob(
        audioFileURL: URL,
        provider: String = "auto",
        sessionId: String? = nil,
        track: String? = nil,
        localOnly: Bool = false,
        force: Bool = false
    ) async throws -> ASRJobSubmissionResponse {
        guard FileManager.default.fileExists(atPath: audioFileURL.path) else {
            throw ASRClientError.missingAudioFile(audioFileURL.path)
        }
        let fileData = try Data(contentsOf: audioFileURL)
        let ext = audioFileURL.pathExtension.lowercased()
        let mimeType = (ext == "wav") ? "audio/wav" : "audio/mp4"
        let boundary = "Boundary-MeetingCopilot-Job-\(UUID().uuidString)"
        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProvider = cleanProvider.isEmpty ? "auto" : cleanProvider

        var fields: [(String, String)] = [
            ("provider", effectiveProvider),
            ("diarize", "true"),
            ("local_only", localOnly ? "true" : "false"),
            ("force", force ? "true" : "false")
        ]
        if let cleanSession = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanSession.isEmpty {
            fields.append(("session_id", cleanSession))
        }
        if let cleanTrack = track?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanTrack.isEmpty {
            fields.append(("track", cleanTrack))
        }

        let body = Self.buildGenericMultipartBody(
            fields: fields,
            fileFieldName: "file",
            fileData: fileData,
            filename: audioFileURL.lastPathComponent,
            mimeType: mimeType,
            boundary: boundary
        )

        let endpoint = endpointURL(path: "api/jobs")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = max(60.0, timeoutSeconds)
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
        guard (200...299).contains(http.statusCode) else {
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            let retryable = http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500
            throw ASRClientError.httpError(
                statusCode: http.statusCode,
                message: String(bodyText.prefix(300)),
                retryable: retryable
            )
        }

        do {
            return try JSONDecoder().decode(ASRJobSubmissionResponse.self, from: data)
        } catch {
            throw ASRClientError.invalidResponse(error.localizedDescription)
        }
    }

    public func pollDiarizationJob(
        jobId: String,
        timeoutSeconds: TimeInterval = 300.0,
        pollIntervalSeconds: TimeInterval = 1.5,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> ASRJobStatusResponse {
        let deadline = Date().addingTimeInterval(max(5.0, timeoutSeconds))
        let encodedId = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let endpoint = endpointURL(path: "api/jobs/\(encodedId)")
        var lastReportedStatus: String? = nil

        while true {
            try Task.checkCancellation()

            var request = URLRequest(url: endpoint)
            request.httpMethod = "GET"
            request.timeoutInterval = min(30.0, self.timeoutSeconds)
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
                let retryable = http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500
                throw ASRClientError.httpError(
                    statusCode: http.statusCode,
                    message: String(bodyText.prefix(300)),
                    retryable: retryable
                )
            }

            let statusResp: ASRJobStatusResponse
            do {
                statusResp = try JSONDecoder().decode(ASRJobStatusResponse.self, from: data)
            } catch {
                throw ASRClientError.invalidResponse(error.localizedDescription)
            }

            let normalized = statusResp.status.lowercased()
            if normalized != lastReportedStatus {
                lastReportedStatus = normalized
                switch normalized {
                case "queued":
                    await onProgress?("排队等待 asr-hub 离线声纹精转…")
                case "running":
                    await onProgress?("asr-hub 正在解码并转写音频…")
                case "diarizing":
                    await onProgress?("asr-hub 正在执行全局声纹分离与聚类…")
                case "refining":
                    await onProgress?("asr-hub 正在精修转写段落…")
                default:
                    break
                }
            }

            if normalized == "done" {
                return statusResp
            }
            if normalized == "failed" {
                let detail = statusResp.error?.trimmingCharacters(in: .whitespacesAndNewlines)
                throw ASRClientError.invalidResponse(
                    (detail?.isEmpty == false) ? detail! : "asr-hub 离线声纹精转任务失败"
                )
            }

            if Date() >= deadline {
                throw ASRClientError.networkError("asr-hub 离线声纹精转等待超时（\(Int(timeoutSeconds))s）")
            }

            let sleepNanos = UInt64(max(0.05, pollIntervalSeconds) * 1_000_000_000)
            try await Task.sleep(nanoseconds: sleepNanos)
        }
    }

    public func deleteDiarizationSession(sessionId: String) async {
        let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        let endpoint = endpointURL(path: "api/diarization/sessions/\(encoded)")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "DELETE"
        request.timeoutInterval = min(10.0, timeoutSeconds)
        applyAuthHeader(to: &request)
        _ = try? await session.data(for: request)
    }

    public static func buildMultipartBody(
        fileData: Data,
        filename: String,
        mimeType: String,
        model: String,
        responseFormat: String = "json",
        extraFields: [(String, String)] = [],
        boundary: String
    ) -> Data {
        var fields: [(String, String)] = [
            ("model", model),
            ("response_format", responseFormat)
        ]
        fields.append(contentsOf: extraFields)
        return buildGenericMultipartBody(
            fields: fields,
            fileFieldName: "file",
            fileData: fileData,
            filename: filename,
            mimeType: mimeType,
            boundary: boundary
        )
    }

    private static func buildGenericMultipartBody(
        fields: [(String, String)],
        fileFieldName: String,
        fileData: Data,
        filename: String,
        mimeType: String,
        boundary: String
    ) -> Data {
        var body = Data()
        let lineBreak = "\r\n"

        for (name, value) in fields {
            body.append(Data("--\(boundary)\(lineBreak)".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\(lineBreak)\(lineBreak)".utf8))
            body.append(Data("\(value)\(lineBreak)".utf8))
        }

        body.append(Data("--\(boundary)\(lineBreak)".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(filename)\"\(lineBreak)".utf8))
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
