import Foundation
import MeetingCopilotCore

public enum URLSchemeAction: Sendable, Equatable {
    case start(mode: RecordingMode?, title: String?, scenario: ScenarioProfile?)
    case stop
    case bookmark(note: String?)
    case toggle
}

public enum URLSchemeRouter {
    public static func parse(_ url: URL) -> URLSchemeAction? {
        guard url.scheme?.lowercased() == "meetingcopilot" else {
            return nil
        }

        let hostAction = url.host?.lowercased() ?? ""
        let pathAction = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let actionName = hostAction.isEmpty ? pathAction : hostAction

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        func queryValue(_ name: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == name.lowercased() })?.value
        }

        switch actionName {
        case "start":
            let mode = queryValue("mode").flatMap { raw -> RecordingMode? in
                switch raw.lowercased() {
                case "dual": return .dual
                case "mic", "mic_only", "miconly": return .micOnly
                default: return nil
                }
            }
            let scenario = queryValue("scenario").flatMap { ScenarioProfile(rawValue: $0.lowercased()) }
            let title = sanitizeText(queryValue("title"), maxLength: 120)
            return .start(mode: mode, title: title, scenario: scenario)

        case "stop":
            return .stop

        case "bookmark":
            let note = sanitizeText(queryValue("note"), maxLength: 300)
            return .bookmark(note: note)

        case "toggle":
            return .toggle

        default:
            return nil
        }
    }

    private static func sanitizeText(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let stripped = String(
            raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        )
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxLength {
            let capped = String(trimmed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
            return capped.isEmpty ? nil : capped
        }
        return trimmed
    }
}
