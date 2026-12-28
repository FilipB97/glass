import AppIntents
import SwiftUI
import WidgetKit

@main
struct GlassWidgets: WidgetBundle {
    var body: some Widget {
        ComputerWidget()
        ComputersWidget()
        OpenControl()
    }
}

/// The computers as they were at one moment. Nothing in it changes by itself but how long ago that was.
struct Moment: TimelineEntry {
    var date: Date
    var cards: [Card]
    /// Their screens, by id: only those that may be shown.
    var pictures: [String: UIImage] = [:]
}

enum Moments {
    static func now(_ cards: [Card], width: Int) -> Moment {
        Moment(date: .now, cards: cards, pictures: Dictionary(cards.compactMap { c in picture(c.id, width).map { (c.id, $0) } }) { a, _ in a })
    }

    static func timeline(_ cards: [Card], width: Int) -> Timeline<Moment> {
        let first = now(cards, width: width)
        let entries = Board.moments(cards, from: first.date).map { Moment(date: $0, cards: cards, pictures: first.pictures) }
        // The pictures are closed while the device is locked: once more in a while. Otherwise the app says when there's more.
        let closed = cards.contains { first.pictures[$0.id] == nil && Snapshots.file($0.id).map { FileManager.default.fileExists(atPath: $0.path) } == true }
        return Timeline(entries: entries, policy: closed ? .after(.now + 15 * 60) : .atEnd)
    }

    /// No bigger than it's shown: a widget has little memory.
    private static func picture(_ id: String, _ width: Int) -> UIImage? {
        guard let file = Snapshots.file(id), let data = try? Data(contentsOf: file), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let how: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: width]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, how as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// For the gallery, before there's a computer.
    static let sample: [Card] = [
        Card(id: "", name: "Mac Studio", symbol: "macstudio", online: true, seen: .now, cpu: 0.23, memory: 0.57, diskFree: 318_000_000_000, measured: .now),
        Card(id: "", name: "MacBook Pro", symbol: "macbook", online: true, seen: .now, cpu: 0.08, memory: 0.41, diskFree: 122_000_000_000, battery: 0.86, measured: .now),
        Card(id: "", name: "Gaming PC", symbol: "pc", online: false, seen: .now),
    ].enumerated().map { i, c in var c = c; c.id = "sample \(i)"; return c }
}

// MARK: One computer

struct ShowComputer: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Computer"
    static let description = IntentDescription("Which computer to show.")
    @Parameter(title: "Computer", description: "The one opened last, unless you choose one.") var computer: ComputerEntity?
}

struct ComputerSource: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> Moment { Moment(date: .now, cards: [Moments.sample[0]]) }
    func snapshot(for chosen: ShowComputer, in context: Context) async -> Moment {
        let cards = cards(chosen)
        return cards.isEmpty && context.isPreview ? placeholder(in: context) : Moments.now(cards, width: width(context))
    }
    func timeline(for chosen: ShowComputer, in context: Context) async -> Timeline<Moment> { Moments.timeline(cards(chosen), width: width(context)) }

    /// One that was forgotten isn't quietly another one.
    private func cards(_ chosen: ShowComputer) -> [Card] {
        let all = Board.read().cards
        return Array((chosen.computer.map { c in all.filter { $0.id == c.id } } ?? all).prefix(1))
    }
    private func width(_ context: Context) -> Int { context.family == .systemLarge ? 700 : 420 }
}

struct ComputerWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "computer", intent: ShowComputer.self, provider: ComputerSource()) { entry in
            ComputerFace(moment: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(entry.cards.first.map { Shared.openURL($0.id) })
        }
        .configurationDisplayName("Computer")
        .description("See how a computer was last, and open it.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

// MARK: Several

struct ComputersSource: TimelineProvider {
    func placeholder(in context: Context) -> Moment { Moment(date: .now, cards: Moments.sample) }
    func getSnapshot(in context: Context, completion: @escaping (Moment) -> Void) {
        let cards = Array(Board.read().cards.prefix(ComputersFace.most(context.family)))
        completion(cards.isEmpty && context.isPreview ? placeholder(in: context) : Moments.now(cards, width: 260))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Moment>) -> Void) {
        completion(Moments.timeline(Array(Board.read().cards.prefix(ComputersFace.most(context.family))), width: 260))
    }
}

struct ComputersWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "computers", provider: ComputersSource()) { entry in
            ComputersFace(moment: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Computers")
        .description("The computers you opened last.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

// MARK: In Control Centre, on the Lock Screen and the Action button

struct ChooseComputer: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Open Computer"
    @Parameter(title: "Computer", description: "The one opened last, unless you choose one.") var computer: ComputerEntity?
}

struct ControlSource: AppIntentControlValueProvider {
    func previewValue(configuration: ChooseComputer) -> ComputerEntity { configuration.computer ?? ComputerEntity() }
    func currentValue(configuration: ChooseComputer) async throws -> ComputerEntity {
        configuration.computer ?? Board.read().cards.first.map(ComputerEntity.init) ?? ComputerEntity()
    }
}

struct OpenControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "open", provider: ControlSource()) { computer in
            ControlWidgetButton(action: OpenComputer(computer)) {
                Label(computer.name, systemImage: computer.symbol)
                Text("Open")
            }
        }
        .displayName("Open Computer")
        .description("Opens a computer in Glass.")
    }
}
