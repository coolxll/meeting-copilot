import EventKit
import Foundation
import os

// MARK: - Zero-Daemon Launch-Time Calendar Prefill

public struct UpcomingCalendarMeeting: Sendable, Equatable {
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let attendeeNames: [String]

    public init(
        title: String,
        startDate: Date,
        endDate: Date,
        attendeeNames: [String]
    ) {
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.attendeeNames = attendeeNames
    }
}

public enum CalendarPrefillSource: String, Codable, CaseIterable, Identifiable, Sendable, Equatable {
    case appleCalendar = "apple_calendar"
    case externalCommand = "external_command"
    case externalThenApple = "external_then_apple"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleCalendar: return "macOS 系统日历"
        case .externalCommand: return "外部命令脚本"
        case .externalThenApple: return "外部命令优先（失败回退系统日历）"
        }
    }
}

public enum CalendarAccessState: String, Sendable, Equatable {
    case notDetermined
    case authorized
    case denied
}

public protocol CalendarPrefillProviding: Sendable {
    func currentAuthorizationState() -> CalendarAccessState
    func fetchActiveOrUpcomingMeeting(
        withinMinutes: Int,
        requestPermissionIfNeeded: Bool
    ) async -> UpcomingCalendarMeeting?
}

/// On-demand EventKit reader with zero background timers or daemons.
/// Reads macOS Calendar only when explicitly invoked (silent launch check when already authorized,
/// or interactive permission prompt only when `requestPermissionIfNeeded == true`).
public struct EventKitCalendarPrefillService: CalendarPrefillProviding {
    public static let maxAttendeeNames: Int = 8
    public static let lookbackMinutes: Int = 15

    public init() {}

    public func currentAuthorizationState() -> CalendarAccessState {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied, .restricted, .writeOnly:
            return .denied
        @unknown default:
            return .denied
        }
    }

    public func fetchActiveOrUpcomingMeeting(
        withinMinutes: Int = 30,
        requestPermissionIfNeeded: Bool = false
    ) async -> UpcomingCalendarMeeting? {
        let state = currentAuthorizationState()
        switch state {
        case .denied:
            return nil
        case .notDetermined:
            guard requestPermissionIfNeeded else {
                return nil
            }
            let granted = await Self.requestFullAccess()
            guard granted else {
                return nil
            }
        case .authorized:
            break
        }

        return Self.queryBestMeetingSynchronously(
            withinMinutes: max(1, withinMinutes),
            now: Date()
        )
    }

    // MARK: - Pure Selection & Normalization Helpers (Unit-Testable Without Live EventKit)

    public static func normalizeAttendeeNames(
        _ rawAttendees: [(name: String?, isCurrentUser: Bool)],
        maxCount: Int = EventKitCalendarPrefillService.maxAttendeeNames
    ) -> [String] {
        let limit = max(0, maxCount)
        guard limit > 0 else { return [] }

        var seenLowercased: Set<String> = []
        var result: [String] = []

        for attendee in rawAttendees {
            guard !attendee.isCurrentUser else { continue }
            guard let raw = attendee.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                continue
            }
            let key = raw.lowercased()
            guard seenLowercased.insert(key).inserted else { continue }
            result.append(raw)
            if result.count >= limit {
                break
            }
        }
        return result
    }

    public static func selectBestMeeting(
        from candidates: [UpcomingCalendarMeeting],
        now: Date,
        withinMinutes: Int
    ) -> UpcomingCalendarMeeting? {
        let horizonEnd = now.addingTimeInterval(TimeInterval(max(1, withinMinutes) * 60))

        let cleaned = candidates.filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // Priority 1: Currently active meeting (most recently started wins when overlapping).
        let active = cleaned
            .filter { $0.startDate <= now && $0.endDate >= now }
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate {
                    return lhs.startDate > rhs.startDate
                }
                return lhs.endDate < rhs.endDate
            }
        if let firstActive = active.first {
            return firstActive
        }

        // Priority 2: Nearest upcoming meeting within `withinMinutes`.
        let upcoming = cleaned
            .filter { $0.startDate > now && $0.startDate <= horizonEnd }
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate {
                    return lhs.startDate < rhs.startDate
                }
                return lhs.endDate < rhs.endDate
            }
        return upcoming.first
    }

    // MARK: - Private EventKit Bridge

    private static func requestFullAccess() async -> Bool {
        let store = EKEventStore()
        do {
            return try await store.requestFullAccessToEvents()
        } catch {
            return false
        }
    }

    private static func queryBestMeetingSynchronously(
        withinMinutes: Int,
        now: Date
    ) -> UpcomingCalendarMeeting? {
        let store = EKEventStore()
        let startWindow = now.addingTimeInterval(-TimeInterval(lookbackMinutes * 60))
        let endWindow = now.addingTimeInterval(TimeInterval(withinMinutes * 60))
        let predicate = store.predicateForEvents(
            withStart: startWindow,
            end: endWindow,
            calendars: nil
        )
        let events = store.events(matching: predicate)

        var candidates: [UpcomingCalendarMeeting] = []
        candidates.reserveCapacity(events.count)

        for event in events {
            guard !event.isAllDay else { continue }
            guard let rawTitle = event.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTitle.isEmpty,
                  let startDate = event.startDate,
                  let endDate = event.endDate else {
                continue
            }

            let rawAttendees: [(name: String?, isCurrentUser: Bool)] = (event.attendees ?? [])
                .filter { $0.participantType != .room && $0.participantType != .resource }
                .map { (name: $0.name, isCurrentUser: $0.isCurrentUser) }

            let attendeeNames = normalizeAttendeeNames(rawAttendees, maxCount: maxAttendeeNames)
            candidates.append(UpcomingCalendarMeeting(
                title: rawTitle,
                startDate: startDate,
                endDate: endDate,
                attendeeNames: attendeeNames
            ))
        }

        return selectBestMeeting(from: candidates, now: now, withinMinutes: withinMinutes)
    }
}

// MARK: - Pluggable External Command Calendar Provider

public struct ExternalCalendarCommandTestResult: Sendable, Equatable {
    public let meeting: UpcomingCalendarMeeting?
    public let parsedEventCount: Int
    public let errorMessage: String?

    public init(meeting: UpcomingCalendarMeeting?, parsedEventCount: Int, errorMessage: String?) {
        self.meeting = meeting
        self.parsedEventCount = parsedEventCount
        self.errorMessage = errorMessage
    }
}

/// Runs a user-configured shell command/script on demand (no background polling) and parses
/// standard JSON events (`[{"title","start","end","attendees"}]` or `{"events":[...]}`).
/// Keeps calendar integrations (e.g. DingTalk `dws`, Lark, Google Calendar) decoupled from the app.
public struct ExternalCommandCalendarPrefillService: CalendarPrefillProviding {
    public static let defaultTimeoutSeconds: TimeInterval = 4.0

    public let command: String
    public let timeoutSeconds: TimeInterval

    public init(command: String, timeoutSeconds: TimeInterval = Self.defaultTimeoutSeconds) {
        self.command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        self.timeoutSeconds = max(1.0, min(15.0, timeoutSeconds))
    }

    public func currentAuthorizationState() -> CalendarAccessState {
        command.isEmpty ? .notDetermined : .authorized
    }

    public func fetchActiveOrUpcomingMeeting(
        withinMinutes: Int = 30,
        requestPermissionIfNeeded: Bool = false
    ) async -> UpcomingCalendarMeeting? {
        let result = await executeAndParse(withinMinutes: withinMinutes, now: Date())
        return result.meeting
    }

    public func testCommand(withinMinutes: Int = 30, now: Date = Date()) async -> ExternalCalendarCommandTestResult {
        await executeAndParse(withinMinutes: withinMinutes, now: now)
    }

    // MARK: - Pure JSON Parser (Unit-Testable)

    private struct RawEventPayload: Decodable {
        let title: String?
        let summary: String?
        let start: String
        let end: String
        let attendees: [String]?
    }

    private struct RawEnvelopePayload: Decodable {
        let events: [RawEventPayload]
    }

    public static func parseEventsJSON(
        _ data: Data,
        now: Date,
        withinMinutes: Int
    ) throws -> (meeting: UpcomingCalendarMeeting?, totalParsed: Int) {
        let trimmed = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return (nil, 0)
        }
        guard let cleanData = trimmed.data(using: .utf8) else {
            return (nil, 0)
        }

        let decoder = JSONDecoder()
        let rawEvents: [RawEventPayload]
        if let array = try? decoder.decode([RawEventPayload].self, from: cleanData) {
            rawEvents = array
        } else if let envelope = try? decoder.decode(RawEnvelopePayload.self, from: cleanData) {
            rawEvents = envelope.events
        } else {
            let single = try decoder.decode(RawEventPayload.self, from: cleanData)
            rawEvents = [single]
        }

        var candidates: [UpcomingCalendarMeeting] = []
        candidates.reserveCapacity(rawEvents.count)
        for item in rawEvents {
            let rawTitle = (item.title ?? item.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawTitle.isEmpty,
                  let startDate = parseISO8601Date(item.start),
                  let endDate = parseISO8601Date(item.end),
                  endDate >= startDate else {
                continue
            }
            let normalizedAttendees = EventKitCalendarPrefillService.normalizeAttendeeNames(
                (item.attendees ?? []).map { (name: $0, isCurrentUser: false) },
                maxCount: EventKitCalendarPrefillService.maxAttendeeNames
            )
            candidates.append(UpcomingCalendarMeeting(
                title: rawTitle,
                startDate: startDate,
                endDate: endDate,
                attendeeNames: normalizedAttendees
            ))
        }

        let best = EventKitCalendarPrefillService.selectBestMeeting(
            from: candidates,
            now: now,
            withinMinutes: max(1, withinMinutes)
        )
        return (best, candidates.count)
    }

    public static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: trimmed) {
            return d
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    // MARK: - Subprocess Execution

    private func executeAndParse(
        withinMinutes: Int,
        now: Date
    ) async -> ExternalCalendarCommandTestResult {
        guard !command.isEmpty else {
            return ExternalCalendarCommandTestResult(
                meeting: nil,
                parsedEventCount: 0,
                errorMessage: "未配置外部日程命令"
            )
        }

        let startWindow = now.addingTimeInterval(-TimeInterval(EventKitCalendarPrefillService.lookbackMinutes * 60))
        let endWindow = now.addingTimeInterval(TimeInterval(max(1, withinMinutes) * 60))
        let iso = ISO8601DateFormatter()
        iso.timeZone = TimeZone.current
        iso.formatOptions = [.withInternetDateTime]
        let startStr = iso.string(from: startWindow)
        let endStr = iso.string(from: endWindow)

        let cmd = command
        let timeout = timeoutSeconds

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                proc.arguments = ["-lc", cmd]

                var env = ProcessInfo.processInfo.environment
                env["MEETING_COPILOT_START"] = startStr
                env["MEETING_COPILOT_END"] = endStr
                let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin"]
                let currentPath = env["PATH"] ?? "/usr/bin:/bin"
                let missing = extraPaths.filter { !currentPath.split(separator: ":").contains(Substring($0)) }
                if !missing.isEmpty {
                    env["PATH"] = (missing + [currentPath]).joined(separator: ":")
                }
                proc.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe
                proc.standardInput = FileHandle.nullDevice

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: ExternalCalendarCommandTestResult(
                        meeting: nil,
                        parsedEventCount: 0,
                        errorMessage: "启动命令失败：\(error.localizedDescription)"
                    ))
                    return
                }

                let deadline = DispatchTime.now() + timeout
                let waiter = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in waiter.signal() }

                let stdoutBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                let stderrBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                let readGroup = DispatchGroup()
                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    stdoutBox.withLock { $0 = data }
                    readGroup.leave()
                }
                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    stderrBox.withLock { $0 = data }
                    readGroup.leave()
                }

                if waiter.wait(timeout: deadline) == .timedOut {
                    proc.terminate()
                    _ = waiter.wait(timeout: .now() + 0.5)
                    continuation.resume(returning: ExternalCalendarCommandTestResult(
                        meeting: nil,
                        parsedEventCount: 0,
                        errorMessage: "命令执行超时（>\(Int(timeout))s）"
                    ))
                    return
                }

                _ = readGroup.wait(timeout: .now() + 1.0)
                let stdoutData = stdoutBox.withLock { $0 }
                let stderrData = stderrBox.withLock { $0 }

                guard proc.terminationStatus == 0 else {
                    let errText = String(data: stderrData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let detail = errText.isEmpty ? "exit \(proc.terminationStatus)" : String(errText.prefix(200))
                    continuation.resume(returning: ExternalCalendarCommandTestResult(
                        meeting: nil,
                        parsedEventCount: 0,
                        errorMessage: "命令返回失败：\(detail)"
                    ))
                    return
                }

                do {
                    let parsed = try Self.parseEventsJSON(stdoutData, now: now, withinMinutes: withinMinutes)
                    continuation.resume(returning: ExternalCalendarCommandTestResult(
                        meeting: parsed.meeting,
                        parsedEventCount: parsed.totalParsed,
                        errorMessage: nil
                    ))
                } catch {
                    continuation.resume(returning: ExternalCalendarCommandTestResult(
                        meeting: nil,
                        parsedEventCount: 0,
                        errorMessage: "JSON 解析失败：\(error.localizedDescription)"
                    ))
                }
            }
        }
    }
}

/// Routes calendar prefill queries according to `CalendarPrefillSource`.
public struct CompositeCalendarPrefillService: CalendarPrefillProviding {
    public let source: CalendarPrefillSource
    public let appleProvider: any CalendarPrefillProviding
    public let externalProvider: (any CalendarPrefillProviding)?

    public init(
        source: CalendarPrefillSource,
        appleProvider: any CalendarPrefillProviding = EventKitCalendarPrefillService(),
        externalCommand: String = ""
    ) {
        self.source = source
        self.appleProvider = appleProvider
        let trimmed = externalCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        self.externalProvider = trimmed.isEmpty ? nil : ExternalCommandCalendarPrefillService(command: trimmed)
    }

    public init(
        source: CalendarPrefillSource,
        appleProvider: any CalendarPrefillProviding,
        externalProvider: (any CalendarPrefillProviding)?
    ) {
        self.source = source
        self.appleProvider = appleProvider
        self.externalProvider = externalProvider
    }

    public func currentAuthorizationState() -> CalendarAccessState {
        switch source {
        case .appleCalendar:
            return appleProvider.currentAuthorizationState()
        case .externalCommand:
            return externalProvider?.currentAuthorizationState() ?? .notDetermined
        case .externalThenApple:
            if externalProvider?.currentAuthorizationState() == .authorized {
                return .authorized
            }
            return appleProvider.currentAuthorizationState()
        }
    }

    public func fetchActiveOrUpcomingMeeting(
        withinMinutes: Int = 30,
        requestPermissionIfNeeded: Bool = false
    ) async -> UpcomingCalendarMeeting? {
        switch source {
        case .appleCalendar:
            return await appleProvider.fetchActiveOrUpcomingMeeting(
                withinMinutes: withinMinutes,
                requestPermissionIfNeeded: requestPermissionIfNeeded
            )
        case .externalCommand:
            return await externalProvider?.fetchActiveOrUpcomingMeeting(
                withinMinutes: withinMinutes,
                requestPermissionIfNeeded: requestPermissionIfNeeded
            )
        case .externalThenApple:
            if let ext = externalProvider,
               let hit = await ext.fetchActiveOrUpcomingMeeting(
                   withinMinutes: withinMinutes,
                   requestPermissionIfNeeded: false
               ) {
                return hit
            }
            return await appleProvider.fetchActiveOrUpcomingMeeting(
                withinMinutes: withinMinutes,
                requestPermissionIfNeeded: requestPermissionIfNeeded
            )
        }
    }
}
