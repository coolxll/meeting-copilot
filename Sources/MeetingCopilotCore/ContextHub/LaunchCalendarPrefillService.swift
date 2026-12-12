import EventKit
import Foundation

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
