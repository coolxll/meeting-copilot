import CryptoKit
import Foundation
import os

// MARK: - Domain Types & Errors

public struct TingwuSessionTicket: Codable, Sendable, Equatable, Identifiable {
    public let minutesId: String
    public let noteId: String
    public let taskId: String
    public let materialId: String
    public let meetingJoinUrl: String

    public var id: String { taskId.isEmpty ? minutesId : taskId }

    private enum CodingKeys: String, CodingKey {
        case minutesId
        case noteId
        case taskId
        case materialId
        case meetingJoinUrl
    }

    private enum SnakeCodingKeys: String, CodingKey {
        case minutesId = "minutes_id"
        case noteId = "note_id"
        case taskId = "task_id"
        case materialId = "material_id"
        case meetingJoinUrl = "meeting_join_url"
    }

    public init(
        minutesId: String,
        noteId: String,
        taskId: String,
        materialId: String,
        meetingJoinUrl: String
    ) {
        self.minutesId = minutesId
        self.noteId = noteId
        self.taskId = taskId
        self.materialId = materialId
        self.meetingJoinUrl = meetingJoinUrl
    }

    public init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeCodingKeys.self)
        self.minutesId = try camel.decodeIfPresent(String.self, forKey: .minutesId)
            ?? snake.decodeIfPresent(String.self, forKey: .minutesId)
            ?? ""
        self.noteId = try camel.decodeIfPresent(String.self, forKey: .noteId)
            ?? snake.decodeIfPresent(String.self, forKey: .noteId)
            ?? ""
        self.taskId = try camel.decodeIfPresent(String.self, forKey: .taskId)
            ?? snake.decodeIfPresent(String.self, forKey: .taskId)
            ?? ""
        self.materialId = try camel.decodeIfPresent(String.self, forKey: .materialId)
            ?? snake.decodeIfPresent(String.self, forKey: .materialId)
            ?? ""
        self.meetingJoinUrl = try camel.decodeIfPresent(String.self, forKey: .meetingJoinUrl)
            ?? snake.decodeIfPresent(String.self, forKey: .meetingJoinUrl)
            ?? ""
    }
}

public struct QianwenOfflineParagraph: Codable, Sendable, Equatable {
    public let paragraphId: String
    public let speakerId: String?
    public let startMs: Int
    public let endMs: Int
    public let text: String
    public let originalSequence: Int?
    public let speakerName: String?

    public init(
        paragraphId: String,
        speakerId: String?,
        startMs: Int,
        endMs: Int,
        text: String,
        originalSequence: Int? = nil,
        speakerName: String? = nil
    ) {
        self.paragraphId = paragraphId
        self.speakerId = speakerId
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs, endMs)
        self.text = text
        self.originalSequence = originalSequence
        self.speakerName = speakerName
    }
}

public struct QianwenOfflineTranscriptionResult: Codable, Sendable, Equatable {
    public let minutesId: String
    public let noteId: String
    public let paragraphs: [QianwenOfflineParagraph]
    public let chapters: [MeetingChapter]
    public let summaryRaw: String?

    public init(
        minutesId: String,
        noteId: String,
        paragraphs: [QianwenOfflineParagraph],
        chapters: [MeetingChapter],
        summaryRaw: String? = nil
    ) {
        self.minutesId = minutesId
        self.noteId = noteId
        self.paragraphs = paragraphs
        self.chapters = chapters
        self.summaryRaw = summaryRaw
    }
}

public enum QianwenRecordError: Error, LocalizedError, Sendable, Equatable {
    case egressDisabled
    case bridgeNotConnected
    case qianwenNotLoggedIn
    case opencliNotFound
    case commandFailed(command: String, exitCode: Int32, detail: String)
    case rpcFailed(code: String, message: String)
    case rpcTimedOut(action: String)
    case invalidResponse(String)
    case ossUploadFailed(status: Int, detail: String)
    case offlineTranscriptionFailed(status: Int, detail: String)
    case offlineTranscriptionTimedOut(seconds: Int)
    case missingAudioFile(String)
    case noAudioChunksToMerge
    case audioMergeFailed(String)
    case officialJoinURLMissing

    public var errorDescription: String? {
        switch self {
        case .egressDisabled:
            return "当前会议已开启「关闭 AI / 云端外发」，已阻止上传至千问云端精转"
        case .bridgeNotConnected:
            return "Chrome 伴侣插件未连接，无法执行千问控制面 RPC"
        case .qianwenNotLoggedIn:
            return "Chrome 中尚未检测到千问登录态，请先登录 www.qianwen.com 后重试"
        case .opencliNotFound:
            return "未在本机找到 opencli 可执行文件（请检查 PATH / nvm / Homebrew 或改用 Chrome 伴侣插件）"
        case .commandFailed(let command, let exitCode, let detail):
            return "执行 \(command) 失败 (exit=\(exitCode))：\(detail)"
        case .rpcFailed(let code, let message):
            return "千问控制面 RPC 失败 [\(code)]：\(message)"
        case .rpcTimedOut(let action):
            return "千问控制面 RPC 超时（action=\(action)）"
        case .invalidResponse(let detail):
            return "千问控制面返回格式异常：\(detail)"
        case .ossUploadFailed(let status, let detail):
            return "直传阿里云 OSS 失败 (HTTP \(status))：\(detail)"
        case .offlineTranscriptionFailed(let status, let detail):
            return "千问离线精转任务失败 (status=\(status))：\(detail)"
        case .offlineTranscriptionTimedOut(let seconds):
            return "千问离线精转等待超时（\(seconds)s）"
        case .missingAudioFile(let path):
            return "音频文件不存在：\(path)"
        case .noAudioChunksToMerge:
            return "当前会话没有可合并的本地音频切片"
        case .audioMergeFailed(let detail):
            return "合并本地音频切片失败：\(detail)"
        case .officialJoinURLMissing:
            return "请先配置有效的官方通义听悟 WebSocket Join URL（ws:// 或 wss://）"
        }
    }
}

public struct TingwuRealtimeParagraph: Codable, Sendable, Equatable {
    public let speaker: String
    public let content: String
    public let wordFirstStartMs: Int

    private enum CodingKeys: String, CodingKey {
        case speaker
        case content
        case wordFirstStartMs = "word_first_start"
    }

    public init(speaker: String, content: String, wordFirstStartMs: Int) {
        let trimmedSpeaker = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speaker = trimmedSpeaker.isEmpty ? "发言人1" : trimmedSpeaker
        self.content = content
        self.wordFirstStartMs = max(0, wordFirstStartMs)
    }
}

// MARK: - Protocols

public protocol TingwuTicketProviding: Sendable {
    func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket]
    func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws
    func finishTicket(
        _ ticket: TingwuSessionTicket,
        durationMs: Int,
        title: String?,
        realtimeParagraphs: [TingwuRealtimeParagraph]
    ) async throws
    func deleteTicket(_ ticket: TingwuSessionTicket) async throws
    func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult
}

public extension TingwuTicketProviding {
    func finishTicket(
        _ ticket: TingwuSessionTicket,
        durationMs: Int,
        title: String?,
        realtimeParagraphs: [TingwuRealtimeParagraph]
    ) async throws {
        let durationSec = max(0, Int((Double(max(0, durationMs)) / 1000.0).rounded()))
        try await finishTicket(ticket, durationSec: durationSec, title: title)
    }
}

public protocol QianwenRPCTransport: Sendable {
    func isQianwenBridgeReady() async -> Bool
    func isBridgeConnected() async -> Bool
    func sendQianwenRPC(
        action: String,
        payload: [String: JSONValue],
        timeoutSeconds: TimeInterval
    ) async throws -> JSONValue
}

public struct HTTPPUTResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let bodyText: String

    public init(statusCode: Int, headers: [String: String] = [:], bodyText: String = "") {
        self.statusCode = statusCode
        self.headers = headers
        self.bodyText = bodyText
    }
}

public protocol OSSBinaryUploading: Sendable {
    func put(
        url: URL,
        headers: [String: String],
        body: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> HTTPPUTResponse
}

/// Zero-Cookie native `URLSession` uploader for direct Aliyun OSS `PUT` transfers.
public final class URLSessionOSSUploader: OSSBinaryUploading, @unchecked Sendable {
    private let session: URLSession

    public init() {
        let config = URLSessionTingwuWebSocketTransport.makeZeroCookieSessionConfiguration()
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public func put(
        url: URL,
        headers: [String: String],
        body: Data,
        timeoutSeconds: TimeInterval = 120
    ) async throws -> HTTPPUTResponse {
        var req = URLRequest(url: url, timeoutInterval: max(10, timeoutSeconds))
        req.httpMethod = "PUT"
        req.httpShouldHandleCookies = false
        for (key, value) in headers {
            req.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.upload(for: req, from: body)
        guard let http = response as? HTTPURLResponse else {
            throw QianwenRecordError.ossUploadFailed(status: -1, detail: "Non-HTTP response")
        }
        var lowerHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            lowerHeaders[String(describing: k).lowercased()] = String(describing: v)
        }
        let bodySnippet = String(data: data.prefix(512), encoding: .utf8) ?? ""
        return HTTPPUTResponse(statusCode: http.statusCode, headers: lowerHeaders, bodyText: bodySnippet)
    }
}

// MARK: - Qianwen / Tingwu Offline Response Parser

public enum QianwenOfflineParser {
    private struct RawParsedWord {
        let startMs: Int
        let endMs: Int
        let text: String
    }

    private struct RawParsedParagraph {
        let arrayIndex: Int
        let paragraphId: String
        let speakerId: String?
        let startMs: Int
        let endMs: Int
        let fullText: String
        let timestampedWords: [RawParsedWord]
    }

    public static func parseAudioGet(
        data: Data,
        minStartMs: Int? = nil,
        maxEndMs: Int? = nil
    ) throws -> (paragraphs: [QianwenOfflineParagraph], chapters: [MeetingChapter]) {
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        return parseAudioGet(json: value, minStartMs: minStartMs, maxEndMs: maxEndMs)
    }

    public static func parseAudioGet(
        json: JSONValue,
        minStartMs: Int? = nil,
        maxEndMs: Int? = nil
    ) -> (paragraphs: [QianwenOfflineParagraph], chapters: [MeetingChapter]) {
        let root = unwrapDataEnvelope(json)
        let transferParagraphs = root["transfer_task"]?.objectValue?["transfer_info"]?.objectValue?["paragraphs"]
            ?? root["paragraphs"]
        let chapterArray = root["chapter_task"]?.objectValue?["chapter_info"]
            ?? root["chapters"]
        return (
            paragraphs: parseParagraphs(from: transferParagraphs, minStartMs: minStartMs, maxEndMs: maxEndMs),
            chapters: parseChapters(from: chapterArray)
        )
    }

    public static func parseParagraphs(
        from value: JSONValue?,
        minStartMs: Int? = nil,
        maxEndMs: Int? = nil
    ) -> [QianwenOfflineParagraph] {
        guard let items = value?.arrayValue else { return [] }

        // 1. Parse all valid raw paragraphs in full (with natural timestamps) first.
        var rawParagraphs: [RawParsedParagraph] = []
        rawParagraphs.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            guard let obj = item.objectValue else { continue }
            let rawWords = obj["words"]?.arrayValue ?? []

            var parsedWords: [RawParsedWord] = []
            var hasAnyWordTimestamp = false
            parsedWords.reserveCapacity(rawWords.count)
            for wordVal in rawWords {
                guard let wObj = wordVal.objectValue else { continue }
                let wText = wObj["text"]?.stringValue ?? ""
                let wsOpt = extractInt(wObj["start"]) ?? extractInt(wObj["startMs"]) ?? extractInt(wObj["start_ms"])
                let weOpt = extractInt(wObj["end"]) ?? extractInt(wObj["endMs"]) ?? extractInt(wObj["end_ms"])
                if wsOpt != nil || weOpt != nil {
                    hasAnyWordTimestamp = true
                }
                let ws = max(0, wsOpt ?? weOpt ?? 0)
                let we = max(ws, weOpt ?? ws)
                parsedWords.append(RawParsedWord(startMs: ws, endMs: we, text: wText))
            }
            let effectiveWords: [RawParsedWord] = hasAnyWordTimestamp ? parsedWords : []

            let fullJoinedWords = rawWords.compactMap { $0.objectValue?["text"]?.stringValue }.joined()
            let fallbackText = obj["text"]?.stringValue ?? ""
            let fullText = (fullJoinedWords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackText : fullJoinedWords)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fullText.isEmpty else { continue }

            let firstWordStart = effectiveWords.first?.startMs
            let lastWordEnd = effectiveWords.last?.endMs
            let naturalStartMs = max(
                0,
                extractInt(obj["word_first_start"])
                    ?? extractInt(obj["start"])
                    ?? extractInt(obj["startMs"])
                    ?? extractInt(obj["start_ms"])
                    ?? firstWordStart
                    ?? 0
            )
            let naturalEndMs = max(
                naturalStartMs,
                extractInt(obj["word_last_end"])
                    ?? extractInt(obj["end"])
                    ?? extractInt(obj["endMs"])
                    ?? extractInt(obj["end_ms"])
                    ?? lastWordEnd
                    ?? naturalStartMs
            )

            let speakerId = extractFlexibleString(obj["speaker_id"])
                ?? extractFlexibleString(obj["speakerId"])
            let paragraphId = extractFlexibleString(obj["paragraph_id"])
                ?? extractFlexibleString(obj["paragraphId"])
                ?? "p_\(idx + 1)"

            rawParagraphs.append(RawParsedParagraph(
                arrayIndex: idx,
                paragraphId: paragraphId,
                speakerId: speakerId,
                startMs: naturalStartMs,
                endMs: naturalEndMs,
                fullText: fullText,
                timestampedWords: effectiveWords
            ))
        }

        // 2. Sort in chronological order (stable by original index) and assign 1-based originalSequence (1...N).
        let sortedRaw = rawParagraphs.sorted { lhs, rhs in
            if lhs.startMs != rhs.startMs {
                return lhs.startMs < rhs.startMs
            }
            return lhs.arrayIndex < rhs.arrayIndex
        }

        // 3. Apply dual-end [minStartMs, maxEndMs] clipping while preserving originalSequence.
        let hasClipping = (minStartMs != nil || maxEndMs != nil)
        var results: [QianwenOfflineParagraph] = []
        results.reserveCapacity(sortedRaw.count)

        for (sortIdx, raw) in sortedRaw.enumerated() {
            let originalSeq = sortIdx + 1

            guard hasClipping else {
                results.append(QianwenOfflineParagraph(
                    paragraphId: raw.paragraphId,
                    speakerId: raw.speakerId,
                    startMs: raw.startMs,
                    endMs: raw.endMs,
                    text: raw.fullText,
                    originalSequence: originalSeq
                ))
                continue
            }

            if !raw.timestampedWords.isEmpty {
                let keptWords = raw.timestampedWords.filter { word in
                    if let minMs = minStartMs, word.startMs < minMs {
                        return false
                    }
                    if let maxMs = maxEndMs, word.endMs > maxMs {
                        return false
                    }
                    return true
                }
                guard !keptWords.isEmpty else { continue }

                let clippedText = keptWords.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clippedText.isEmpty else { continue }

                let clippedStartMs = max(0, keptWords.first!.startMs)
                let clippedEndMs = max(clippedStartMs, keptWords.last!.endMs)

                results.append(QianwenOfflineParagraph(
                    paragraphId: raw.paragraphId,
                    speakerId: raw.speakerId,
                    startMs: clippedStartMs,
                    endMs: clippedEndMs,
                    text: clippedText,
                    originalSequence: originalSeq
                ))
            } else {
                if let minMs = minStartMs, raw.startMs < minMs {
                    continue
                }
                if let maxMs = maxEndMs, raw.endMs > maxMs {
                    continue
                }
                results.append(QianwenOfflineParagraph(
                    paragraphId: raw.paragraphId,
                    speakerId: raw.speakerId,
                    startMs: raw.startMs,
                    endMs: raw.endMs,
                    text: raw.fullText,
                    originalSequence: originalSeq
                ))
            }
        }
        return results
    }

    public static func parseChapters(from value: JSONValue?) -> [MeetingChapter] {
        guard let items = value?.arrayValue else { return [] }
        var results: [MeetingChapter] = []
        results.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            guard let obj = item.objectValue else { continue }
            let startMs = extractInt(obj["start"])
                ?? extractInt(obj["startMs"])
                ?? extractInt(obj["start_ms"])
                ?? 0
            let endMs = extractInt(obj["end"])
                ?? extractInt(obj["endMs"])
                ?? extractInt(obj["end_ms"])
                ?? startMs
            let headline = (obj["headline"]?.stringValue ?? obj["title"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (obj["summary"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !headline.isEmpty || !summary.isEmpty else { continue }
            let id = extractFlexibleString(obj["id"]) ?? "ch_\(idx + 1)_\(startMs)"
            results.append(MeetingChapter(
                id: id,
                startMs: max(0, startMs),
                endMs: max(max(0, startMs), endMs),
                headline: headline,
                summary: summary
            ))
        }
        return results
    }

    internal static func unwrapDataEnvelope(_ value: JSONValue) -> [String: JSONValue] {
        guard let obj = value.objectValue else { return [:] }
        if let inner = obj["data"]?.objectValue,
           (inner["transfer_task"] != nil || inner["chapter_task"] != nil || inner["paragraphs"] != nil) {
            return inner
        }
        return obj
    }

    internal static func extractFlexibleString(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .int(let i):
            return String(i)
        case .double(let d):
            if d.isFinite && d.rounded() == d { return String(Int(d)) }
            return d.isFinite ? String(d) : nil
        default:
            return nil
        }
    }

    internal static func extractInt(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .int(let i): return i
        case .double(let d): return d.isFinite ? Int(d.rounded()) : nil
        case .string(let s): return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }
}

// MARK: - Implementation 1: Chrome Bridge Control Plane + Direct Native OSS Upload

public struct BridgeQianwenRecordProvider: ResumableOfflineTranscriptionProviding {
    public static let defaultMultipartThresholdBytes = 10 * 1024 * 1024
    public static let defaultPartSizeBytes = 10 * 1024 * 1024
    private static let noteIdCache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    private let bridge: any QianwenRPCTransport
    private let ossUploader: any OSSBinaryUploading
    private let multipartThresholdBytes: Int
    private let partSizeBytes: Int
    private let pollIntervalSeconds: TimeInterval
    private let rpcTimeoutSeconds: TimeInterval
    private let skipChatBindProvider: @Sendable () -> Bool

    public init(
        bridge: any QianwenRPCTransport,
        ossUploader: any OSSBinaryUploading = URLSessionOSSUploader(),
        multipartThresholdBytes: Int = BridgeQianwenRecordProvider.defaultMultipartThresholdBytes,
        partSizeBytes: Int = BridgeQianwenRecordProvider.defaultPartSizeBytes,
        pollIntervalSeconds: TimeInterval = 3.0,
        rpcTimeoutSeconds: TimeInterval = 45.0,
        skipChatBindProvider: @escaping @Sendable () -> Bool = { false }
    ) {
        self.bridge = bridge
        self.ossUploader = ossUploader
        self.multipartThresholdBytes = max(1, multipartThresholdBytes)
        self.partSizeBytes = max(1, partSizeBytes)
        self.pollIntervalSeconds = max(0.01, pollIntervalSeconds)
        self.rpcTimeoutSeconds = max(1.0, rpcTimeoutSeconds)
        self.skipChatBindProvider = skipChatBindProvider
    }

    public func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] {
        try await ensureBridgeReady()
        let clamped = max(1, min(2, count))
        let result = try await bridge.sendQianwenRPC(
            action: "ticket_create",
            payload: [
                "count": .int(clamped),
                "title": .string(title)
            ],
            timeoutSeconds: rpcTimeoutSeconds
        )
        let tickets = try Self.parseTickets(from: result)
        guard tickets.count >= clamped else {
            throw QianwenRecordError.invalidResponse("ticket_create returned \(tickets.count) tickets, expected \(clamped)")
        }
        return Array(tickets.prefix(clamped))
    }

    public func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {
        try await finishTicket(
            ticket,
            durationMs: max(0, durationSec) * 1000,
            title: title,
            realtimeParagraphs: []
        )
    }

    public func finishTicket(
        _ ticket: TingwuSessionTicket,
        durationMs: Int,
        title: String?,
        realtimeParagraphs: [TingwuRealtimeParagraph]
    ) async throws {
        try await ensureBridgeReady()
        let safeDurationMs = max(0, durationMs)
        let safeDurationSec = max(0, Int((Double(safeDurationMs) / 1000.0).rounded()))
        let sanitizedParagraphs: [JSONValue] = realtimeParagraphs.compactMap { paragraph in
            let content = paragraph.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            let speaker = paragraph.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            return .object([
                "speaker": .string(speaker.isEmpty ? "发言人1" : speaker),
                "content": .string(content),
                "word_first_start": .int(max(0, paragraph.wordFirstStartMs))
            ])
        }
        var payload: [String: JSONValue] = [
            "minutes_id": .string(ticket.minutesId),
            "note_id": .string(ticket.noteId),
            "task_id": .string(ticket.taskId),
            "material_id": .string(ticket.materialId),
            "duration_ms": .int(safeDurationMs),
            "duration": .int(safeDurationSec),
            "realtime_paragraphs": .array(sanitizedParagraphs)
        ]
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            payload["title"] = .string(title)
        }
        if skipChatBindProvider() {
            payload["skip_chat_bind"] = .bool(true)
        }
        _ = try await bridge.sendQianwenRPC(
            action: "ticket_finish",
            payload: payload,
            timeoutSeconds: rpcTimeoutSeconds
        )
    }

    public func deleteTicket(_ ticket: TingwuSessionTicket) async throws {
        try await ensureBridgeReady()
        let result = try await bridge.sendQianwenRPC(
            action: "ticket_delete",
            payload: [
                "minutes_id": .string(ticket.minutesId)
            ],
            timeoutSeconds: rpcTimeoutSeconds
        )
        try Self.assertDeleteConfirmed(from: result)
    }

    internal static func assertDeleteConfirmed(from value: JSONValue) throws {
        let obj: [String: JSONValue]
        if let rootObj = value.objectValue {
            if rootObj["ok"]?.boolValue == false {
                let errMsg = rootObj["error"]?.objectValue?["message"]?.stringValue
                    ?? rootObj["message"]?.stringValue
                    ?? "ticket delete returned ok=false"
                throw QianwenRecordError.invalidResponse(errMsg)
            }
            obj = rootObj["data"]?.arrayValue?.first?.objectValue
                ?? rootObj["data"]?.objectValue
                ?? rootObj
        } else if let firstObj = value.arrayValue?.first?.objectValue {
            obj = firstObj
        } else {
            throw QianwenRecordError.invalidResponse("ticket delete returned empty or unparseable result")
        }

        let status = readString(obj, keys: ["status"])?.lowercased() ?? ""
        guard status == "deleted" else {
            throw QianwenRecordError.invalidResponse(
                "ticket delete not confirmed (status=\(status.isEmpty ? "missing" : status))"
            )
        }
    }

    public func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> QianwenOfflineTranscriptionResult {
        try await runOfflineTranscription(
            audioFileURL: audioFileURL,
            title: title,
            includeSummary: includeSummary,
            timeoutSec: timeoutSec,
            onProgress: onProgress,
            onMinutesIdSubmitted: nil
        )
    }

    public func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        try Task.checkCancellation()
        try await ensureBridgeReady()
        guard FileManager.default.fileExists(atPath: audioFileURL.path) else {
            throw QianwenRecordError.missingAudioFile(audioFileURL.path)
        }

        await onProgress?("正在读取音频并直传阿里云 OSS…")
        let audioUrl = try await uploadAudioDirectToOSS(fileURL: audioFileURL, onProgress: onProgress)

        try Task.checkCancellation()
        await onProgress?("正在创建千问离线精转任务…")
        var startPayload: [String: JSONValue] = [
            "backup_audio_url": .string(audioUrl),
            "title": .string(title)
        ]
        if skipChatBindProvider() {
            startPayload["skip_chat_bind"] = .bool(true)
        }
        let startResult = try await bridge.sendQianwenRPC(
            action: "offline_start",
            payload: startPayload,
            timeoutSeconds: rpcTimeoutSeconds
        )
        let startObj = startResult.objectValue ?? [:]
        let minutesId = Self.readString(startObj, keys: ["minutes_id", "minutesId"]) ?? ""
        let noteId = Self.readString(startObj, keys: ["note_id", "noteId"]) ?? ""
        guard !minutesId.isEmpty, !noteId.isEmpty else {
            throw QianwenRecordError.invalidResponse("offline_start missing minutes_id or note_id")
        }

        Self.rememberNoteId(noteId, forMinutesId: minutesId)

        // Notify caller immediately upon submit BEFORE polling starts so minutesId can be
        // persisted for resume-without-reupload if polling later times out or disconnects.
        if let onMinutesIdSubmitted {
            await onMinutesIdSubmitted(minutesId)
        }

        return try await pollAndFetchResult(
            minutesId: minutesId,
            noteId: noteId,
            includeSummary: includeSummary,
            timeoutSec: timeoutSec,
            delayBeforeFirstPoll: true,
            onProgress: onProgress
        )
    }

    public func pollOfflineTranscription(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> QianwenOfflineTranscriptionResult {
        try Task.checkCancellation()
        let trimmedMinutesId = minutesId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMinutesId.isEmpty else {
            throw QianwenRecordError.invalidResponse("pollOfflineTranscription requires a non-empty minutesId")
        }
        try await ensureBridgeReady()

        let cachedNoteId = Self.cachedNoteId(forMinutesId: trimmedMinutesId)
        return try await pollAndFetchResult(
            minutesId: trimmedMinutesId,
            noteId: cachedNoteId,
            includeSummary: includeSummary,
            timeoutSec: timeoutSec,
            delayBeforeFirstPoll: false,
            onProgress: onProgress
        )
    }

    private func pollAndFetchResult(
        minutesId: String,
        noteId: String?,
        includeSummary: Bool,
        timeoutSec: Int,
        delayBeforeFirstPoll: Bool,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        // Cloud transcription job has already been created on Qianwen (`minutesId` exists).
        // Wrap any post-submit auth/disconnect failures so `CompositeQianwenRecordProvider(.auto)`
        // never re-uploads or creates a duplicate cloud job!
        await onProgress?("云端声纹分离与章节解析中…")
        let maxWait = max(5, timeoutSec)
        let deadline = Date().addingTimeInterval(TimeInterval(maxWait))
        var finalAudioGet: JSONValue?
        var resolvedNoteId = noteId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var isFirstAttempt = true

        while Date() < deadline {
            try Task.checkCancellation()
            if !isFirstAttempt || delayBeforeFirstPoll {
                try await Task.sleep(nanoseconds: UInt64(pollIntervalSeconds * 1_000_000_000))
                try Task.checkCancellation()
            }
            isFirstAttempt = false

            var pollPayload: [String: JSONValue] = [
                "minutes_id": .string(minutesId)
            ]
            if !resolvedNoteId.isEmpty {
                pollPayload["note_id"] = .string(resolvedNoteId)
            }

            let pollRes = try await sendPostSubmitRPC(
                action: "offline_poll",
                payload: pollPayload,
                timeoutSeconds: rpcTimeoutSeconds
            )
            let agObj = QianwenOfflineParser.unwrapDataEnvelope(pollRes)
            if resolvedNoteId.isEmpty,
               let discoveredNoteId = Self.readString(agObj, keys: ["note_id", "noteId"]) {
                resolvedNoteId = discoveredNoteId
                Self.rememberNoteId(discoveredNoteId, forMinutesId: minutesId)
            }
            let transferStatus = QianwenOfflineParser.extractInt(agObj["transfer_task"]?.objectValue?["status"])
                ?? QianwenOfflineParser.extractInt(agObj["transferStatus"])
                ?? QianwenOfflineParser.extractInt(agObj["transfer_status"])
            let chapterStatus = QianwenOfflineParser.extractInt(agObj["chapter_task"]?.objectValue?["status"])
                ?? QianwenOfflineParser.extractInt(agObj["chapterStatus"])
                ?? QianwenOfflineParser.extractInt(agObj["chapter_status"])
            if transferStatus == 2 || transferStatus == 3 {
                throw QianwenRecordError.offlineTranscriptionFailed(
                    status: transferStatus ?? -1,
                    detail: "transfer_task.status=\(transferStatus ?? -1)"
                )
            }
            if transferStatus == 0 && chapterStatus != 1 {
                finalAudioGet = .object(agObj)
                break
            }
        }

        guard let finalAudioGet else {
            throw QianwenRecordError.offlineTranscriptionTimedOut(seconds: maxWait)
        }

        let parsed = QianwenOfflineParser.parseAudioGet(json: finalAudioGet)
        var summaryRaw: String? = nil
        if includeSummary {
            try Task.checkCancellation()
            await onProgress?("正在拉取千问 AI 纪要…")
            var summaryPayload: [String: JSONValue] = [
                "minutes_id": .string(minutesId)
            ]
            if !resolvedNoteId.isEmpty {
                summaryPayload["note_id"] = .string(resolvedNoteId)
            }
            let sumRes = try await sendPostSubmitRPC(
                action: "offline_summary",
                payload: summaryPayload,
                timeoutSeconds: max(rpcTimeoutSeconds, 90)
            )
            if let direct = sumRes.stringValue, !direct.isEmpty {
                summaryRaw = direct
            } else if let obj = sumRes.objectValue {
                summaryRaw = Self.readString(obj, keys: ["summary", "text", "summaryRaw", "summary_raw"])
            }
        }

        return QianwenOfflineTranscriptionResult(
            minutesId: minutesId,
            noteId: resolvedNoteId,
            paragraphs: parsed.paragraphs,
            chapters: parsed.chapters,
            summaryRaw: summaryRaw
        )
    }

    private static func rememberNoteId(_ noteId: String, forMinutesId minutesId: String) {
        let trimmedMinutes = minutesId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNote = noteId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMinutes.isEmpty, !trimmedNote.isEmpty else { return }
        noteIdCache.withLock { cache in
            if cache.count >= 256 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[trimmedMinutes] = trimmedNote
        }
    }

    private static func cachedNoteId(forMinutesId minutesId: String) -> String? {
        noteIdCache.withLock { $0[minutesId] }
    }

    private func sendPostSubmitRPC(
        action: String,
        payload: [String: JSONValue],
        timeoutSeconds: TimeInterval
    ) async throws -> JSONValue {
        do {
            return try await bridge.sendQianwenRPC(
                action: action,
                payload: payload,
                timeoutSeconds: timeoutSeconds
            )
        } catch QianwenRecordError.qianwenNotLoggedIn {
            throw QianwenRecordError.rpcFailed(
                code: "post-submit-auth-expired",
                message: "千问离线任务已提交，但后续查询 (\(action)) 时登录态失效，已阻止重复上传"
            )
        } catch QianwenRecordError.bridgeNotConnected {
            throw QianwenRecordError.rpcFailed(
                code: "post-submit-bridge-disconnected",
                message: "千问离线任务已提交，但后续查询 (\(action)) 时伴侣插件断开，已阻止重复上传"
            )
        }
    }

    // MARK: - Direct Native OSS Upload (Zero Binary Over WS Bridge)

    private func uploadAudioDirectToOSS(
        fileURL: URL,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> String {
        let fileData = try Data(contentsOf: fileURL)
        let fileName = fileURL.lastPathComponent
        let rawExt = fileURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileType = (rawExt.isEmpty ? "M4A" : rawExt).uppercased()
        let fullMd5B64 = Self.md5Base64(fileData)

        if fileData.count < multipartThresholdBytes {
            let tokenResult = try await bridge.sendQianwenRPC(
                action: "oss_token",
                payload: [
                    "file_name": .string(fileName),
                    "content_type": .string("application/octet-stream"),
                    "content_md5": .string(fullMd5B64),
                    "size": .int(fileData.count)
                ],
                timeoutSeconds: rpcTimeoutSeconds
            )
            let cfg = tokenResult.objectValue ?? [:]
            guard let host = Self.readString(cfg, keys: ["host"]),
                  let object = Self.readString(cfg, keys: ["object"]),
                  let authorization = Self.readString(cfg, keys: ["authorization"]) else {
                throw QianwenRecordError.invalidResponse("oss_token missing host/object/authorization")
            }

            let contentType = Self.readString(cfg, keys: ["content_type", "contentType"]) ?? "application/octet-stream"
            var headers: [String: String] = [
                "Content-Type": contentType,
                "Content-MD5": fullMd5B64,
                "Authorization": authorization
            ]
            Self.mergeOSSHeaders(from: cfg["oss_headers"] ?? cfg["ossHeaders"], into: &headers)

            let putURL = try Self.makeOSSPutURL(host: host, object: object)
            let putResp = try await ossUploader.put(url: putURL, headers: headers, body: fileData, timeoutSeconds: 180)
            guard (200..<300).contains(putResp.statusCode) else {
                throw QianwenRecordError.ossUploadFailed(status: putResp.statusCode, detail: String(putResp.bodyText.prefix(200)))
            }

            var callbackPayload: [String: JSONValue] = [
                "file_name": .string(fileName),
                "file_md5": .string(fullMd5B64),
                "file_type": .string(fileType),
                "object": .string(object)
            ]
            if let endpoint = Self.readString(cfg, keys: ["endpoint"]) {
                callbackPayload["endpoint"] = .string(endpoint)
            }
            if let bucket = Self.readString(cfg, keys: ["bucket"]) {
                callbackPayload["bucket"] = .string(bucket)
            }

            let cbResult = try await bridge.sendQianwenRPC(
                action: "oss_callback",
                payload: callbackPayload,
                timeoutSeconds: rpcTimeoutSeconds
            )
            let cbObj = cbResult.objectValue ?? [:]
            guard let materialURL = Self.readString(cbObj, keys: ["material_cdn_url", "materialCdnUrl", "material_url", "materialUrl", "audioUrl", "audio_url"]) else {
                throw QianwenRecordError.invalidResponse("oss_callback returned empty material URL")
            }
            return materialURL
        }

        // >= multipartThresholdBytes: native multipart direct PUT to presigned OSS part URLs.
        let partCount = (fileData.count + partSizeBytes - 1) / partSizeBytes
        let initResult = try await bridge.sendQianwenRPC(
            action: "partupload_init",
            payload: [
                "file_name": .string(fileName),
                "file_size": .int(fileData.count),
                "content_type": .string("application/octet-stream"),
                "part_count": .int(partCount)
            ],
            timeoutSeconds: rpcTimeoutSeconds
        )
        let initObj = initResult.objectValue ?? [:]
        guard let uploadId = Self.readString(initObj, keys: ["upload_id", "uploadId"]),
              let object = Self.readString(initObj, keys: ["object"]) else {
            throw QianwenRecordError.invalidResponse("partupload_init missing upload_id or object")
        }

        var slices: [Data] = []
        var partListJSON: [JSONValue] = []
        var partMD5s: [String] = []
        slices.reserveCapacity(partCount)
        for i in 0..<partCount {
            let start = i * partSizeBytes
            let end = min(fileData.count, start + partSizeBytes)
            let slice = Data(fileData[start..<end])
            let partMD5 = Self.md5Base64(slice)
            slices.append(slice)
            partMD5s.append(partMD5)
            partListJSON.append(.object([
                "part_number": .int(i + 1),
                "content_md5": .string(partMD5),
                "size": .int(slice.count)
            ]))
        }

        let urlsResult = try await bridge.sendQianwenRPC(
            action: "partupload_urls",
            payload: [
                "upload_id": .string(uploadId),
                "object": .string(object),
                "part_list": .array(partListJSON)
            ],
            timeoutSeconds: rpcTimeoutSeconds
        )
        let urlsObj = urlsResult.objectValue ?? [:]
        let urlItems = urlsObj["upload_urls"]?.arrayValue
            ?? urlsObj["part_upload_urls"]?.arrayValue
            ?? urlsObj["uploadUrls"]?.arrayValue
            ?? urlsObj["partUploadUrls"]?.arrayValue
            ?? []
        guard urlItems.count == partCount else {
            throw QianwenRecordError.invalidResponse("partupload_urls returned \(urlItems.count) URLs, expected \(partCount)")
        }

        var etagListJSON: [JSONValue] = []
        for i in 0..<partCount {
            await onProgress?("正在直传 OSS 分片 \(i + 1)/\(partCount)…")
            let itemObj = urlItems[i].objectValue ?? [:]
            guard let rawURL = Self.readString(itemObj, keys: ["upload_url", "uploadUrl", "url"]),
                  let partURL = URL(string: rawURL) else {
                throw QianwenRecordError.invalidResponse("partupload_urls item #\(i + 1) missing upload_url")
            }
            var partHeaders: [String: String] = ["Content-MD5": partMD5s[i]]
            Self.mergeOSSHeaders(from: itemObj["headers"], into: &partHeaders)

            let resp = try await ossUploader.put(url: partURL, headers: partHeaders, body: slices[i], timeoutSeconds: 180)
            guard (200..<300).contains(resp.statusCode) else {
                throw QianwenRecordError.ossUploadFailed(status: resp.statusCode, detail: "part #\(i + 1): \(String(resp.bodyText.prefix(200)))")
            }
            let rawEtag = resp.headers["etag"] ?? ""
            let cleanEtag = rawEtag.replacingOccurrences(of: "\"", with: "")
            etagListJSON.append(.object([
                "part_number": .int(i + 1),
                "etag": .string(cleanEtag)
            ]))
        }

        let completeResult = try await bridge.sendQianwenRPC(
            action: "partupload_complete",
            payload: [
                "upload_id": .string(uploadId),
                "object": .string(object),
                "file_name": .string(fileName),
                "file_type": .string(fileType),
                "full_file_md5": .string(fullMd5B64),
                "part_etag_list": .array(etagListJSON)
            ],
            timeoutSeconds: rpcTimeoutSeconds
        )
        let compObj = completeResult.objectValue ?? [:]
        guard let materialURL = Self.readString(compObj, keys: ["material_cdn_url", "materialCdnUrl", "material_url", "materialUrl", "audioUrl", "audio_url"]) else {
            throw QianwenRecordError.invalidResponse("partupload_complete returned empty material URL")
        }
        return materialURL
    }

    private func ensureBridgeReady() async throws {
        guard await bridge.isBridgeConnected() else {
            throw QianwenRecordError.bridgeNotConnected
        }
        guard await bridge.isQianwenBridgeReady() else {
            throw QianwenRecordError.qianwenNotLoggedIn
        }
    }

    // MARK: - Helpers

    public static func md5Base64(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return Data(digest).base64EncodedString()
    }

    internal static func makeOSSPutURL(host: String, object: String) throws -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encodedObject = object.addingPercentEncoding(withAllowedCharacters: allowed) ?? object
        let cleanHost = host.hasSuffix("/") ? String(host.dropLast()) : host
        let urlString = "\(cleanHost)/\(encodedObject)"
        guard let url = URL(string: urlString) else {
            throw QianwenRecordError.invalidResponse("Invalid OSS PUT URL host")
        }
        return url
    }

    private static func mergeOSSHeaders(from value: JSONValue?, into headers: inout [String: String]) {
        guard let value else { return }
        switch value {
        case .array(let items):
            for item in items {
                if let obj = item.objectValue,
                   let key = obj["key"]?.stringValue, !key.isEmpty,
                   let val = obj["value"]?.stringValue {
                    headers[key] = val
                }
            }
        case .object(let map):
            for (k, v) in map {
                if let val = v.stringValue {
                    headers[k] = val
                }
            }
        default:
            break
        }
    }

    internal static func parseTickets(from value: JSONValue) throws -> [TingwuSessionTicket] {
        let items: [JSONValue]
        if let arr = value.arrayValue {
            items = arr
        } else if let obj = value.objectValue {
            if obj["ok"]?.boolValue == false {
                let errMsg = obj["error"]?.objectValue?["message"]?.stringValue
                    ?? obj["message"]?.stringValue
                    ?? "opencli returned ok=false"
                throw QianwenRecordError.invalidResponse(errMsg)
            }
            if let arr = obj["tickets"]?.arrayValue {
                items = arr
            } else if let arr = obj["data"]?.arrayValue {
                items = arr
            } else if let arr = obj["data"]?.objectValue?["tickets"]?.arrayValue {
                items = arr
            } else if let dataObj = obj["data"]?.objectValue,
                      dataObj["meeting_join_url"] != nil || dataObj["meetingJoinUrl"] != nil {
                items = [.object(dataObj)]
            } else if obj["meeting_join_url"] != nil || obj["meetingJoinUrl"] != nil {
                items = [.object(obj)]
            } else {
                items = []
            }
        } else {
            items = []
        }

        var tickets: [TingwuSessionTicket] = []
        for item in items {
            guard let obj = item.objectValue else { continue }
            let minutesId = readString(obj, keys: ["minutes_id", "minutesId"]) ?? ""
            let noteId = readString(obj, keys: ["note_id", "noteId"]) ?? ""
            let taskId = readString(obj, keys: ["task_id", "taskId"]) ?? ""
            let materialId = readString(obj, keys: ["material_id", "materialId"]) ?? ""
            let joinUrl = readString(obj, keys: ["meeting_join_url", "meetingJoinUrl"]) ?? ""
            guard !joinUrl.isEmpty else { continue }
            tickets.append(TingwuSessionTicket(
                minutesId: minutesId,
                noteId: noteId,
                taskId: taskId,
                materialId: materialId,
                meetingJoinUrl: joinUrl
            ))
        }
        return tickets
    }

    internal static func readString(_ obj: [String: JSONValue], keys: [String]) -> String? {
        for key in keys {
            if let val = QianwenOfflineParser.extractFlexibleString(obj[key]), !val.isEmpty {
                return val
            }
        }
        return nil
    }
}

// MARK: - Implementation 2: Local `opencli qianwen-record` Adapter

/// Process runner that augments `PATH` so `#!/usr/bin/env node` binaries (e.g. nvm/Homebrew `opencli`)
/// execute reliably even when launched from Finder / Spotlight with a minimal GUI `PATH`.
/// Supports cooperative Swift `Task` cancellation by immediately terminating the child process
/// (with 300ms `SIGKILL` escalation if still alive).
public struct PathAugmentedCommandRunner: CommandRunning {
    private struct CancellationState: @unchecked Sendable {
        var process: Process? = nil
        var cancelled: Bool = false
        var finished: Bool = false
    }

    public init() {}

    public func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async -> ProcessExecutionResult {
        let cancelState = OSAllocatedUnfairLock<CancellationState>(initialState: CancellationState())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let workQueue = DispatchQueue(label: "com.meetingcopilot.opencli.process", qos: .userInitiated)
                workQueue.async {
                    if cancelState.withLock({ $0.cancelled }) {
                        continuation.resume(returning: ProcessExecutionResult(
                            exitCode: -1,
                            stdout: "",
                            stderr: "cancelled",
                            timedOut: false
                        ))
                        return
                    }

                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments

                    var env = ProcessInfo.processInfo.environment
                    let exeDir = URL(fileURLWithPath: executable).deletingLastPathComponent().path
                    let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                    let extraDirs = [exeDir, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
                    var ordered: [String] = []
                    for part in extraDirs + existingPath.split(separator: ":").map(String.init) {
                        if !part.isEmpty && !ordered.contains(part) {
                            ordered.append(part)
                        }
                    }
                    env["PATH"] = ordered.joined(separator: ":")
                    process.environment = env

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe
                    process.standardInput = FileHandle.nullDevice

                    let timeoutFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
                    let finishedSemaphore = DispatchSemaphore(value: 0)
                    process.terminationHandler = { _ in
                        cancelState.withLock { state in
                            state.finished = true
                            state.process = nil
                        }
                        finishedSemaphore.signal()
                    }

                    let shouldSpawn = cancelState.withLock { state -> Bool in
                        if state.cancelled { return false }
                        state.process = process
                        return true
                    }
                    guard shouldSpawn else {
                        continuation.resume(returning: ProcessExecutionResult(
                            exitCode: -1,
                            stdout: "",
                            stderr: "cancelled",
                            timedOut: false
                        ))
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        cancelState.withLock { state in
                            state.finished = true
                            state.process = nil
                        }
                        continuation.resume(returning: ProcessExecutionResult(
                            exitCode: -1,
                            stdout: "",
                            stderr: error.localizedDescription,
                            timedOut: false
                        ))
                        return
                    }

                    // Close race window if Task was cancelled between publishing `process` and `process.run()`.
                    if cancelState.withLock({ $0.cancelled }) {
                        Self.terminateWithEscalation(process: process, cancelState: cancelState)
                    }

                    let readGroup = DispatchGroup()
                    let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                    let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())

                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                        outBox.withLock { $0 = data }
                        readGroup.leave()
                    }

                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        errBox.withLock { $0 = data }
                        readGroup.leave()
                    }

                    let waitResult = finishedSemaphore.wait(timeout: .now() + max(0.5, timeoutSeconds))
                    let wasCancelledBeforeTimeout = cancelState.withLock { $0.cancelled }
                    if waitResult == .timedOut && !wasCancelledBeforeTimeout {
                        timeoutFlag.withLock { $0 = true }
                        if process.isRunning {
                            process.terminate()
                            if finishedSemaphore.wait(timeout: .now() + 0.5) == .timedOut && process.isRunning {
                                kill(process.processIdentifier, SIGKILL)
                                _ = finishedSemaphore.wait(timeout: .now() + 0.2)
                            }
                        }
                    }

                    let didCancel = cancelState.withLock { $0.cancelled }
                    _ = readGroup.wait(timeout: .now() + (didCancel ? 0.2 : 1.0))
                    let stdoutStr = String(data: outBox.withLock { $0 }, encoding: .utf8) ?? ""
                    let rawStderrStr = String(data: errBox.withLock { $0 }, encoding: .utf8) ?? ""
                    let stderrStr = (didCancel && rawStderrStr.isEmpty) ? "cancelled" : rawStderrStr
                    let didTimeout = timeoutFlag.withLock { $0 } && !didCancel
                    let code: Int32 = (didTimeout || didCancel) ? -1 : process.terminationStatus

                    continuation.resume(returning: ProcessExecutionResult(
                        exitCode: code,
                        stdout: stdoutStr,
                        stderr: stderrStr,
                        timedOut: didTimeout
                    ))
                }
            }
        } onCancel: {
            let procToTerminate: Process? = cancelState.withLock { state in
                state.cancelled = true
                guard !state.finished else { return nil }
                return state.process
            }
            if let procToTerminate {
                Self.terminateWithEscalation(process: procToTerminate, cancelState: cancelState)
            }
        }
    }

    private static func terminateWithEscalation(
        process: Process,
        cancelState: OSAllocatedUnfairLock<CancellationState>
    ) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) {
            let stillActive = cancelState.withLock { !$0.finished }
            if stillActive && pid > 0 {
                _ = kill(pid, SIGKILL)
            }
        }
    }
}

public struct OpenCLIQianwenRecordProvider: TingwuTicketProviding {
    private let commandRunner: any CommandRunning
    private let explicitBinaryPath: String?
    private let binaryResolver: (@Sendable () -> String?)?

    public init(
        commandRunner: (any CommandRunning)? = nil,
        opencliPath: String? = nil,
        binaryResolver: (@Sendable () -> String?)? = nil
    ) {
        self.commandRunner = commandRunner ?? PathAugmentedCommandRunner()
        let trimmed = opencliPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.explicitBinaryPath = (trimmed?.isEmpty == false) ? trimmed : nil
        self.binaryResolver = binaryResolver
    }

    public static func resolveOpenCLIBinary(
        explicitPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        let fm = FileManager.default
        if let explicitPath, !explicitPath.isEmpty, fm.isExecutableFile(atPath: explicitPath) {
            return explicitPath
        }

        var candidates: [String] = []
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":").map(String.init) where !dir.isEmpty {
                candidates.append(URL(fileURLWithPath: dir).appendingPathComponent("opencli").path)
            }
        }
        candidates.append("/opt/homebrew/bin/opencli")
        candidates.append("/usr/local/bin/opencli")
        candidates.append("\(homeDirectory)/.volta/bin/opencli")
        candidates.append("\(homeDirectory)/.npm-global/bin/opencli")
        candidates.append("\(homeDirectory)/.local/bin/opencli")

        // Search ~/.nvm/versions/node/*/bin/opencli sorted by version descending so newest Node wins.
        let nvmRoot = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(atPath: nvmRoot.path) {
            let sorted = versions.sorted { lhs, rhs in
                lhs.compare(rhs, options: .numeric) == .orderedDescending
            }
            for ver in sorted {
                candidates.append(nvmRoot.appendingPathComponent("\(ver)/bin/opencli").path)
            }
        }

        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    public func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] {
        try Task.checkCancellation()
        let bin = try requireBinary()
        let clamped = max(1, min(2, count))
        var args = ["qianwen-record", "ticket", "--action", "create", "--count", String(clamped)]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty {
            args.append(contentsOf: ["--title", cleanTitle])
        }
        args.append(contentsOf: ["-f", "json"])

        let res = await commandRunner.run(executable: bin, arguments: args, timeoutSeconds: 60)
        try Task.checkCancellation()
        guard res.succeeded else {
            throw QianwenRecordError.commandFailed(
                command: "opencli qianwen-record ticket --action create",
                exitCode: res.exitCode,
                detail: Self.sanitizedFailureDetail(stdout: res.stdout, stderr: res.stderr, timedOut: res.timedOut)
            )
        }

        let json = try Self.extractJSONValue(from: res.stdout)
        let tickets = try BridgeQianwenRecordProvider.parseTickets(from: json)
        guard tickets.count >= clamped else {
            throw QianwenRecordError.invalidResponse("opencli ticket create returned \(tickets.count) tickets, expected \(clamped)")
        }
        return Array(tickets.prefix(clamped))
    }

    public func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {
        try await finishTicket(
            ticket,
            durationMs: max(0, durationSec) * 1000,
            title: title,
            realtimeParagraphs: []
        )
    }

    public func finishTicket(
        _ ticket: TingwuSessionTicket,
        durationMs: Int,
        title: String?,
        realtimeParagraphs: [TingwuRealtimeParagraph]
    ) async throws {
        try Task.checkCancellation()
        let bin = try requireBinary()
        let safeDurationMs = max(0, durationMs)
        let safeDurationSec = max(0, Int((Double(safeDurationMs) / 1000.0).rounded()))
        var args = [
            "qianwen-record", "ticket",
            "--action", "finish",
            "--minutes-id", ticket.minutesId,
            "--note-id", ticket.noteId,
            "--task-id", ticket.taskId,
            "--material-id", ticket.materialId,
            "--duration-ms", String(safeDurationMs),
            "--duration", String(safeDurationSec)
        ]
        if let paragraphsJSON = Self.encodeBoundedRealtimeParagraphsJSON(realtimeParagraphs) {
            args.append(contentsOf: ["--realtime-paragraphs-json", paragraphsJSON])
        }
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            args.append(contentsOf: ["--title", title])
        }
        args.append(contentsOf: ["-f", "json"])

        let res = await commandRunner.run(executable: bin, arguments: args, timeoutSeconds: 45)
        try Task.checkCancellation()
        guard res.succeeded else {
            throw QianwenRecordError.commandFailed(
                command: "opencli qianwen-record ticket --action finish",
                exitCode: res.exitCode,
                detail: Self.sanitizedFailureDetail(stdout: res.stdout, stderr: res.stderr, timedOut: res.timedOut)
            )
        }
    }

    internal static func encodeBoundedRealtimeParagraphsJSON(
        _ paragraphs: [TingwuRealtimeParagraph],
        maxBytes: Int = 60_000
    ) -> String? {
        let sanitized: [TingwuRealtimeParagraph] = paragraphs.compactMap { item in
            let content = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            return TingwuRealtimeParagraph(
                speaker: item.speaker,
                content: content,
                wordFirstStartMs: item.wordFirstStartMs
            )
        }
        guard !sanitized.isEmpty else { return nil }

        let encoder = JSONEncoder()
        if let fullData = try? encoder.encode(sanitized), fullData.count <= maxBytes {
            return String(data: fullData, encoding: .utf8)
        }

        // Keep the latest paragraphs that fit within maxBytes to stay well below macOS ARG_MAX.
        var keptReversed: [TingwuRealtimeParagraph] = []
        for item in sanitized.reversed() {
            var candidate = keptReversed
            candidate.append(item)
            if let data = try? encoder.encode(Array(candidate.reversed())), data.count <= maxBytes {
                keptReversed = candidate
            } else if keptReversed.isEmpty {
                // Single paragraph exceeds maxBytes: truncate its content so it still fits.
                let prefixLimit = max(32, maxBytes / 4)
                let truncated = TingwuRealtimeParagraph(
                    speaker: item.speaker,
                    content: String(item.content.prefix(prefixLimit)),
                    wordFirstStartMs: item.wordFirstStartMs
                )
                if let data = try? encoder.encode([truncated]), data.count <= maxBytes {
                    return String(data: data, encoding: .utf8)
                }
                return nil
            } else {
                break
            }
        }
        guard !keptReversed.isEmpty,
              let finalData = try? encoder.encode(Array(keptReversed.reversed())) else {
            return nil
        }
        return String(data: finalData, encoding: .utf8)
    }

    public func deleteTicket(_ ticket: TingwuSessionTicket) async throws {
        try Task.checkCancellation()
        let bin = try requireBinary()
        let args = [
            "qianwen-record", "ticket",
            "--action", "delete",
            "--minutes-id", ticket.minutesId,
            "-f", "json"
        ]
        let res = await commandRunner.run(executable: bin, arguments: args, timeoutSeconds: 45)
        try Task.checkCancellation()
        guard res.succeeded else {
            throw QianwenRecordError.commandFailed(
                command: "opencli qianwen-record ticket --action delete",
                exitCode: res.exitCode,
                detail: Self.sanitizedFailureDetail(stdout: res.stdout, stderr: res.stderr, timedOut: res.timedOut)
            )
        }
        let json = try Self.extractJSONValue(from: res.stdout)
        try BridgeQianwenRecordProvider.assertDeleteConfirmed(from: json)
    }

    public func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> QianwenOfflineTranscriptionResult {
        try Task.checkCancellation()
        let bin = try requireBinary()
        guard FileManager.default.fileExists(atPath: audioFileURL.path) else {
            throw QianwenRecordError.missingAudioFile(audioFileURL.path)
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-qianwen-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let safeTimeout = max(30, timeoutSec)
        var args = [
            "qianwen-record", "transcribe",
            audioFileURL.path,
            "--out-dir", tmpDir.path,
            "--timeout", String(safeTimeout)
        ]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty {
            args.append(contentsOf: ["--title", cleanTitle])
        }
        if includeSummary {
            args.append("--summary")
        }
        args.append(contentsOf: ["-f", "json"])

        try Task.checkCancellation()
        await onProgress?("正在通过 opencli 上传并执行千问离线精转…")
        let res = await commandRunner.run(
            executable: bin,
            arguments: args,
            timeoutSeconds: TimeInterval(safeTimeout + 60)
        )
        try Task.checkCancellation()
        guard res.succeeded else {
            throw QianwenRecordError.commandFailed(
                command: "opencli qianwen-record transcribe",
                exitCode: res.exitCode,
                detail: Self.sanitizedFailureDetail(stdout: res.stdout, stderr: res.stderr, timedOut: res.timedOut)
            )
        }

        var minutesId = ""
        var noteId = ""
        if let json = try? Self.extractJSONValue(from: res.stdout) {
            let firstObj = json.objectValue?["data"]?.arrayValue?.first?.objectValue
                ?? json.objectValue?["data"]?.objectValue
                ?? json.arrayValue?.first?.objectValue
                ?? json.objectValue
                ?? [:]
            minutesId = BridgeQianwenRecordProvider.readString(firstObj, keys: ["minutes_id", "minutesId"]) ?? ""
            noteId = BridgeQianwenRecordProvider.readString(firstObj, keys: ["note_id", "noteId"]) ?? ""
        }

        let audioGetURL = tmpDir.appendingPathComponent("audio_get.json")
        guard FileManager.default.fileExists(atPath: audioGetURL.path) else {
            throw QianwenRecordError.invalidResponse("opencli transcribe did not produce audio_get.json")
        }
        let audioGetData = try Data(contentsOf: audioGetURL)
        var parsed = try QianwenOfflineParser.parseAudioGet(data: audioGetData)

        let chaptersURL = tmpDir.appendingPathComponent("chapters.json")
        if parsed.chapters.isEmpty,
           FileManager.default.fileExists(atPath: chaptersURL.path),
           let chaptersData = try? Data(contentsOf: chaptersURL),
           let chaptersJSON = try? JSONDecoder().decode(JSONValue.self, from: chaptersData) {
            parsed.chapters = QianwenOfflineParser.parseChapters(from: chaptersJSON)
        }

        let summaryURL = tmpDir.appendingPathComponent("summary.sse.txt")
        let summaryRaw: String?
        if FileManager.default.fileExists(atPath: summaryURL.path) {
            let text = try? String(contentsOf: summaryURL, encoding: .utf8)
            summaryRaw = (text?.isEmpty == false) ? text : nil
        } else {
            summaryRaw = nil
        }

        return QianwenOfflineTranscriptionResult(
            minutesId: minutesId,
            noteId: noteId,
            paragraphs: parsed.paragraphs,
            chapters: parsed.chapters,
            summaryRaw: summaryRaw
        )
    }

    public func checkConnection() async throws -> String {
        try Task.checkCancellation()
        let bin = try requireBinary()
        let args = ["qianwen-record", "list", "--limit", "1", "-f", "json"]
        let res = await commandRunner.run(executable: bin, arguments: args, timeoutSeconds: 25)
        try Task.checkCancellation()
        guard res.succeeded else {
            throw QianwenRecordError.commandFailed(
                command: "opencli qianwen-record list",
                exitCode: res.exitCode,
                detail: Self.sanitizedFailureDetail(stdout: res.stdout, stderr: res.stderr, timedOut: res.timedOut)
            )
        }
        let json = try Self.extractJSONValue(from: res.stdout)
        switch json {
        case .array:
            break
        case .object(let dict):
            if dict["ok"]?.boolValue == false || dict["success"]?.boolValue == false {
                let errDetail = BridgeQianwenRecordProvider.readString(dict, keys: ["error", "message", "msg"])
                    ?? "opencli returned ok=false"
                throw QianwenRecordError.commandFailed(
                    command: "opencli qianwen-record list",
                    exitCode: 1,
                    detail: errDetail
                )
            }
            if let errorValue = dict["error"], errorValue != .null {
                let errDetail = errorValue.stringValue
                    ?? BridgeQianwenRecordProvider.readString(errorValue.objectValue ?? [:], keys: ["message", "msg", "code"])
                    ?? "opencli returned error payload"
                if !errDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw QianwenRecordError.commandFailed(
                        command: "opencli qianwen-record list",
                        exitCode: 1,
                        detail: errDetail
                    )
                }
            }
        default:
            throw QianwenRecordError.invalidResponse("opencli qianwen-record list returned unexpected JSON primitive")
        }
        return "opencli 通道正常（\(bin)）"
    }

    private func requireBinary() throws -> String {
        if let explicitBinaryPath {
            return explicitBinaryPath
        }
        let resolved: String?
        if let binaryResolver {
            resolved = binaryResolver()
        } else {
            resolved = Self.resolveOpenCLIBinary()
        }
        guard let resolved, !resolved.isEmpty else {
            throw QianwenRecordError.opencliNotFound
        }
        return resolved
    }

    internal static func extractJSONValue(from stdout: String) throws -> JSONValue {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QianwenRecordError.invalidResponse("empty stdout")
        }
        let decoder = JSONDecoder()
        if let directData = trimmed.data(using: .utf8),
           let decoded = try? decoder.decode(JSONValue.self, from: directData) {
            return decoded
        }
        // Try each standalone JSON line (handles trailing CLI update notices such as `Update available: ...`).
        for rawLine in trimmed.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("{") || line.hasPrefix("[") else { continue }
            if let data = line.data(using: .utf8),
               let decoded = try? decoder.decode(JSONValue.self, from: data) {
                return decoded
            }
        }
        // Fallback: slice between outermost `{...}` or `[...]` when leading and/or trailing log text exists.
        let pairs: [(Character, Character)] = [("{", "}"), ("[", "]")]
        for (openCh, closeCh) in pairs {
            if let start = trimmed.firstIndex(of: openCh),
               let end = trimmed.lastIndex(of: closeCh),
               start < end {
                let slice = String(trimmed[start...end])
                if let data = slice.data(using: .utf8),
                   let decoded = try? decoder.decode(JSONValue.self, from: data) {
                    return decoded
                }
            }
        }
        throw QianwenRecordError.invalidResponse("unable to decode JSON output")
    }

    private static func sanitizedFailureDetail(stdout: String, stderr: String, timedOut: Bool) -> String {
        if timedOut {
            return "command timed out"
        }
        let raw = stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? "unknown error"
        return String(firstLine.prefix(240))
    }
}

// MARK: - Implementation 3: Composite Router (Auto / Companion Extension / OpenCLI)

public struct CompositeQianwenRecordProvider: ResumableOfflineTranscriptionProviding {
    private let sourceProvider: @Sendable () -> TingwuTicketSourceKind
    private let bridgeProvider: (any TingwuTicketProviding)?
    private let opencliProvider: any TingwuTicketProviding
    private let isBridgeReadyCheck: @Sendable () async -> Bool
    private let isBridgeConnectedCheck: @Sendable () async -> Bool

    public init(
        source: TingwuTicketSourceKind,
        bridge: (any QianwenRPCTransport)? = nil,
        ossUploader: any OSSBinaryUploading = URLSessionOSSUploader(),
        opencliProvider: any TingwuTicketProviding = OpenCLIQianwenRecordProvider(),
        skipChatBindProvider: @escaping @Sendable () -> Bool = { false }
    ) {
        self.sourceProvider = { source }
        if let bridge {
            self.bridgeProvider = BridgeQianwenRecordProvider(
                bridge: bridge,
                ossUploader: ossUploader,
                skipChatBindProvider: skipChatBindProvider
            )
            self.isBridgeReadyCheck = { await bridge.isQianwenBridgeReady() }
            self.isBridgeConnectedCheck = { await bridge.isBridgeConnected() }
        } else {
            self.bridgeProvider = nil
            self.isBridgeReadyCheck = { false }
            self.isBridgeConnectedCheck = { false }
        }
        self.opencliProvider = opencliProvider
    }

    public init(
        sourceProvider: @escaping @Sendable () -> TingwuTicketSourceKind,
        bridgeProvider: (any TingwuTicketProviding)?,
        opencliProvider: any TingwuTicketProviding,
        isBridgeReady: @escaping @Sendable () async -> Bool,
        isBridgeConnected: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.sourceProvider = sourceProvider
        self.bridgeProvider = bridgeProvider
        self.opencliProvider = opencliProvider
        self.isBridgeReadyCheck = isBridgeReady
        self.isBridgeConnectedCheck = isBridgeConnected
    }

    public func mintTickets(count: Int, title: String) async throws -> [TingwuSessionTicket] {
        try await route { provider in
            try await provider.mintTickets(count: count, title: title)
        }
    }

    public func finishTicket(_ ticket: TingwuSessionTicket, durationSec: Int, title: String?) async throws {
        try await route { provider in
            try await provider.finishTicket(ticket, durationSec: durationSec, title: title)
        }
    }

    public func finishTicket(
        _ ticket: TingwuSessionTicket,
        durationMs: Int,
        title: String?,
        realtimeParagraphs: [TingwuRealtimeParagraph]
    ) async throws {
        try await route { provider in
            try await provider.finishTicket(
                ticket,
                durationMs: durationMs,
                title: title,
                realtimeParagraphs: realtimeParagraphs
            )
        }
    }

    public func deleteTicket(_ ticket: TingwuSessionTicket) async throws {
        try await route { provider in
            try await provider.deleteTicket(ticket)
        }
    }

    public func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> QianwenOfflineTranscriptionResult {
        try await runOfflineTranscription(
            audioFileURL: audioFileURL,
            title: title,
            includeSummary: includeSummary,
            timeoutSec: timeoutSec,
            onProgress: onProgress,
            onMinutesIdSubmitted: nil
        )
    }

    public func runOfflineTranscription(
        audioFileURL: URL,
        title: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil,
        onMinutesIdSubmitted: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        try await route { provider in
            if let resumable = provider as? any ResumableOfflineTranscriptionProviding {
                return try await resumable.runOfflineTranscription(
                    audioFileURL: audioFileURL,
                    title: title,
                    includeSummary: includeSummary,
                    timeoutSec: timeoutSec,
                    onProgress: onProgress,
                    onMinutesIdSubmitted: onMinutesIdSubmitted
                )
            }
            let result = try await provider.runOfflineTranscription(
                audioFileURL: audioFileURL,
                title: title,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress
            )
            if !result.minutesId.isEmpty {
                await onMinutesIdSubmitted?(result.minutesId)
            }
            return result
        }
    }

    public func pollOfflineTranscription(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> QianwenOfflineTranscriptionResult {
        switch sourceProvider() {
        case .opencli:
            return try await pollWithOpenCLI(
                minutesId: minutesId,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress
            )

        case .companionExtension:
            guard let bridgeProvider else {
                throw QianwenRecordError.bridgeNotConnected
            }
            guard await isBridgeConnectedCheck() else {
                throw QianwenRecordError.bridgeNotConnected
            }
            guard await isBridgeReadyCheck() else {
                throw QianwenRecordError.qianwenNotLoggedIn
            }
            guard let resumableBridge = bridgeProvider as? any ResumableOfflineTranscriptionProviding else {
                throw QianwenRecordError.invalidResponse(
                    "当前伴侣插件通道不支持按 minutesId (\(minutesId)) 断点恢复查询"
                )
            }
            return try await resumableBridge.pollOfflineTranscription(
                minutesId: minutesId,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress
            )

        case .auto:
            if let resumableBridge = bridgeProvider as? any ResumableOfflineTranscriptionProviding,
               await isBridgeReadyCheck() {
                do {
                    return try await resumableBridge.pollOfflineTranscription(
                        minutesId: minutesId,
                        includeSummary: includeSummary,
                        timeoutSec: timeoutSec,
                        onProgress: onProgress
                    )
                } catch let err as QianwenRecordError {
                    switch err {
                    case .bridgeNotConnected, .qianwenNotLoggedIn:
                        return try await pollWithOpenCLI(
                            minutesId: minutesId,
                            includeSummary: includeSummary,
                            timeoutSec: timeoutSec,
                            onProgress: onProgress
                        )
                    default:
                        throw err
                    }
                }
            }
            return try await pollWithOpenCLI(
                minutesId: minutesId,
                includeSummary: includeSummary,
                timeoutSec: timeoutSec,
                onProgress: onProgress
            )
        }
    }

    private func pollWithOpenCLI(
        minutesId: String,
        includeSummary: Bool,
        timeoutSec: Int,
        onProgress: (@Sendable (String) async -> Void)?
    ) async throws -> QianwenOfflineTranscriptionResult {
        guard let resumableOpenCLI = opencliProvider as? any ResumableOfflineTranscriptionProviding else {
            throw QianwenRecordError.invalidResponse(
                "opencli 通道暂不支持按 minutesId (\(minutesId)) 单独轮询恢复，请连接并登录 Chrome 伴侣插件后重试"
            )
        }
        return try await resumableOpenCLI.pollOfflineTranscription(
            minutesId: minutesId,
            includeSummary: includeSummary,
            timeoutSec: timeoutSec,
            onProgress: onProgress
        )
    }

    private func route<T: Sendable>(
        _ operation: @Sendable (any TingwuTicketProviding) async throws -> T
    ) async throws -> T {
        switch sourceProvider() {
        case .opencli:
            return try await operation(opencliProvider)

        case .companionExtension:
            guard let bridgeProvider else {
                throw QianwenRecordError.bridgeNotConnected
            }
            guard await isBridgeConnectedCheck() else {
                throw QianwenRecordError.bridgeNotConnected
            }
            guard await isBridgeReadyCheck() else {
                throw QianwenRecordError.qianwenNotLoggedIn
            }
            return try await operation(bridgeProvider)

        case .auto:
            if let bridgeProvider, await isBridgeReadyCheck() {
                do {
                    return try await operation(bridgeProvider)
                } catch let err as QianwenRecordError {
                    switch err {
                    case .bridgeNotConnected, .qianwenNotLoggedIn:
                        return try await operation(opencliProvider)
                    default:
                        throw err
                    }
                }
            }
            return try await operation(opencliProvider)
        }
    }
}

// MARK: - Guaranteed Cleanup Helper for Replay & Ephemeral Ticket Sessions (F7)

public enum TingwuLiveReplayLifecycle {
    public struct ExecutionOutcome<Value: Sendable>: Sendable {
        public let value: Value
        public let ticketCleanedUp: Bool

        public init(value: Value, ticketCleanedUp: Bool) {
            self.value = value
            self.ticketCleanedUp = ticketCleanedUp
        }
    }

    /// Executes `body` and guarantees `stopClient` plus ticket cleanup (`deleteTicket` or `finishTicket`)
    /// run on BOTH normal exit and thrown errors. `ticketCleanedUp` is `true` ONLY when `cleanupTicket`
    /// is enabled and `deleteTicket` actually completes without throwing.
    public static func runWithGuaranteedCleanup<Value: Sendable>(
        ticket: TingwuSessionTicket?,
        provider: any TingwuTicketProviding,
        cleanupTicket: Bool,
        durationSec: Int,
        title: String,
        stopClient: @Sendable () async -> Void,
        onCleanupError: (@Sendable (Error) async -> Void)? = nil,
        body: @Sendable () async throws -> Value
    ) async throws -> ExecutionOutcome<Value> {
        let runResult: Result<Value, Error>
        do {
            let value = try await body()
            runResult = .success(value)
        } catch {
            runResult = .failure(error)
        }

        await stopClient()

        var didCleanup = false
        if let ticket {
            if cleanupTicket {
                do {
                    try await provider.deleteTicket(ticket)
                    didCleanup = true
                } catch {
                    didCleanup = false
                    await onCleanupError?(error)
                }
            } else {
                do {
                    try await provider.finishTicket(
                        ticket,
                        durationSec: max(1, durationSec),
                        title: title
                    )
                } catch {
                    await onCleanupError?(error)
                }
            }
        }

        switch runResult {
        case .success(let value):
            return ExecutionOutcome(value: value, ticketCleanedUp: didCleanup)
        case .failure(let error):
            throw error
        }
    }
}
