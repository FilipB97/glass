import AppIntents
import UIKit

/// For the Action button, Shortcuts and Siri: starts dictating to the computer that's open, and
/// a second time ends it. (What Siri listens for is in Outside/GlassShortcuts.swift.)
struct DictateIntent: AppIntent {
    static let title: LocalizedStringResource = "Dictate to Computer"
    static let description = IntentDescription("Starts typing what you say on the computer that’s open in Glass. Run it again to finish.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor func perform() async throws -> some IntentResult {
        // Coming to the front, unlocking and connecting again take a moment. Nothing listens until
        // the computer is there to see.
        for _ in 0..<40 {
            guard let tool = DictationTools.current else { throw Trouble.closed }
            guard tool.offered else { throw Trouble.watching }
            if tool.online, UIApplication.shared.applicationState == .active, !AppLock.shared.locked {
                tool.toggle(tool.computer)
                return .result()
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw Trouble.away
    }

    enum Trouble: Error, CustomLocalizedStringResourceConvertible {
        case closed, watching, away
        var localizedStringResource: LocalizedStringResource {
            switch self {
            case .closed: "Open a computer in Glass first."
            case .watching: "You can only watch this computer."
            case .away: "The computer isn’t connected."
            }
        }
    }
}
