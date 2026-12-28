import AppIntents
import CoreSpotlight
import Observation

/// The computer to open next, asked for from outside: Siri, Shortcuts, a widget, the icon's menu.
/// The home screen opens it as soon as it can. (This file is in the app and its widgets; an
/// intent that opens the app runs in the app.)
@Observable
final class Wanted {
    static let shared = Wanted()
    var id: String?
}

nonisolated struct ComputerEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Computer", numericFormat: "\(placeholder: .int) computers")
    static let defaultQuery = ComputerQuery()

    var id: String
    var name: String
    var symbol: String

    init(_ card: Card) { (id, name, symbol) = (card.id, card.name, card.symbol) }
    /// None: Glass just opens.
    init() { (id, name, symbol) = ("", "Glass", "desktopcomputer") }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", image: .init(systemName: symbol)) }

    var attributeSet: CSSearchableItemAttributeSet {
        let a = CSSearchableItemAttributeSet(contentType: .item)
        a.displayName = name
        a.contentDescription = "Open it in Glass"
        a.keywords = ["Glass", "remote desktop", "computer"]
        return a
    }
}

nonisolated struct ComputerQuery: EntityStringQuery {
    func entities(for ids: [String]) async throws -> [ComputerEntity] {
        let cards = Board.read().cards
        return ids.compactMap { id in cards.first { $0.id == id }.map(ComputerEntity.init) }
    }
    func entities(matching text: String) async throws -> [ComputerEntity] {
        Board.read().cards.filter { $0.name.localizedStandardContains(text) }.map(ComputerEntity.init)
    }
    func suggestedEntities() async throws -> [ComputerEntity] { Board.read().cards.map(ComputerEntity.init) }
}

struct OpenComputer: OpenIntent {
    static let title: LocalizedStringResource = "Open Computer"
    static let description = IntentDescription("Opens a computer’s screen in Glass.", searchKeywords: ["remote", "connect", "control", "screen"])
    static let supportedModes: IntentModes = .foreground(.immediate)
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }

    @Parameter(title: "Computer") var target: ComputerEntity

    init() {}
    init(_ target: ComputerEntity) { self.target = target }

    @MainActor func perform() async throws -> some IntentResult {
        if !target.id.isEmpty { Wanted.shared.id = target.id }
        return .result()
    }
}

/// The button on a widget: the computers are looked at again, now, without opening Glass. (A
/// "live activity" intent only because iOS runs those in the app, which is what knows the way to them.)
struct LookAgain: LiveActivityIntent {
    static let title: LocalizedStringResource = "Refresh Computers"
    static let description = IntentDescription("Gets each computer’s screen and how it’s doing, for the widgets.")

    /// Set by the app. Nil in the widgets' own process.
    @MainActor static var look: (() async -> Void)?

    @MainActor func perform() async throws -> some IntentResult {
        await Self.look?()
        return .result()
    }
}
