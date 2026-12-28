import AppIntents
import SwiftUI
import WidgetKit

/// One computer, in every size.
struct ComputerFace: View {
    let moment: Moment
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let card = moment.cards.first {
            switch family {
            case .accessoryInline: Label("\(card.name) · \(card.words(moment.date))", systemImage: card.symbol)
            case .accessoryCircular: circle(card)
            case .accessoryRectangular: rectangle(card)
            case .systemMedium: medium(card)
            case .systemLarge: large(card)
            default: small(card)
            }
        } else {
            Nobody()
        }
    }

    private func small(_ c: Card) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Screen(card: c, picture: moment.pictures[c.id]).overlay(alignment: .topTrailing) { Again() }
            NameAndState(card: c, now: moment.date)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func medium(_ c: Card) -> some View {
        HStack(spacing: 16) {
            Screen(card: c, picture: moment.pictures[c.id]).overlay(alignment: .topTrailing) { Again() }.aspectRatio(1.35, contentMode: .fit)
            VStack(alignment: .leading, spacing: 0) {
                NameAndState(card: c, now: moment.date)
                Spacer(minLength: 6)
                Numbers(card: c, now: moment.date)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func large(_ c: Card) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Screen(card: c, picture: moment.pictures[c.id]).overlay(alignment: .topTrailing) { Again() }
            NameAndState(card: c, now: moment.date, big: true)
            if c.shown(moment.date) { Numbers(card: c, now: moment.date) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder private func circle(_ c: Card) -> some View {
        if c.shown(moment.date), let cpu = c.cpu {
            Gauge(value: min(1, max(0, cpu))) { Text("CPU") } currentValueLabel: { Image(systemName: c.symbol) }
                .gaugeStyle(.accessoryCircular)
                .privacySensitive()
                .accessibilityLabel(c.name).accessibilityValue("CPU \(cpu.formatted(.percent.precision(.fractionLength(0)))), \(c.words(moment.date))")
        } else {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: c.symbol).font(.title2).opacity(c.online == false ? 0.5 : 1)
            }
            .accessibilityElement().accessibilityLabel(c.name).accessibilityValue(c.words(moment.date))
        }
    }

    private func rectangle(_ c: Card) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(c.name, systemImage: c.symbol).font(.headline).lineLimit(1).widgetAccentable()
            Text(c.words(moment.date)).lineLimit(1)
            if c.shown(moment.date), let line = c.line { Text(line).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).privacySensitive() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Several: side by side, or one under the other.
struct ComputersFace: View {
    let moment: Moment
    @Environment(\.widgetFamily) private var family

    static func most(_ family: WidgetFamily) -> Int { family == .systemMedium ? 3 : 5 }

    var body: some View {
        if moment.cards.isEmpty {
            Nobody()
        } else if family == .systemMedium {
            HStack(alignment: .top, spacing: 12) {
                ForEach(moment.cards) { c in
                    Link(destination: Shared.openURL(c.id)) {
                        VStack(alignment: .leading, spacing: 8) {
                            Screen(card: c, picture: moment.pictures[c.id])
                            NameAndState(card: c, now: moment.date)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                ForEach(moment.cards) { c in
                    Link(destination: Shared.openURL(c.id)) {
                        HStack(spacing: 14) {
                            Screen(card: c, picture: moment.pictures[c.id]).aspectRatio(1.6, contentMode: .fit)
                            VStack(alignment: .leading, spacing: 2) {
                                NameAndState(card: c, now: moment.date)
                                if c.shown(moment.date), let line = c.line { Text(line).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 64)
                    }
                }
                if moment.cards.count < 5 { Spacer(minLength: 0) }
            }
        }
    }
}

extension Card {
    /// "CPU 23%  RAM 57%".
    var line: String? {
        let all = [("CPU", cpu), ("RAM", memory)].compactMap { name, v in v.map { "\(name) \($0.formatted(.percent.precision(.fractionLength(0))))" } }
        return all.isEmpty ? nil : all.joined(separator: "  ")
    }
}

/// What was on its screen, or what kind of computer it is.
private struct Screen: View {
    let card: Card
    let picture: UIImage?
    @Environment(\.redactionReasons) private var hidden

    var body: some View {
        let off = card.online == false
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Color.clear
            .overlay {
                // On a locked device a screen is nobody's business.
                if let picture, !hidden.contains(.privacy) {
                    Image(uiImage: picture).resizable().widgetAccentedRenderingMode(.desaturated).scaledToFill()
                        .saturation(off ? 0.25 : 1).opacity(off ? 0.5 : 1)
                } else {
                    ZStack {
                        Rectangle().fill(.fill.secondary)
                        Image(systemName: card.symbol).font(.system(size: 30)).foregroundStyle(off ? .tertiary : .secondary).widgetAccentable()
                    }
                }
            }
            .clipShape(shape)
            .privacySensitive()
            .invalidatableContent()
            .accessibilityHidden(true)
    }
}

private struct NameAndState: View {
    let card: Card
    let now: Date
    var big = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(card.name).font(big ? .title3.weight(.semibold) : .subheadline.weight(.semibold)).lineLimit(1)
            HStack(spacing: 4) {
                if card.fresh(now) {
                    Circle().fill(.good).frame(width: 6, height: 6).widgetAccentable()
                } else if card.online == false {
                    Image(systemName: "moon.fill").imageScale(.small)
                }
                Text(card.words(now)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(big ? .subheadline : .caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// How busy it was. Gone once that's too long ago to mean anything.
private struct Numbers: View {
    let card: Card
    let now: Date

    var body: some View {
        if card.shown(now) {
            VStack(alignment: .leading, spacing: 6) {
                if let cpu = card.cpu { bar("CPU", cpu) }
                if let memory = card.memory { bar("Memory", memory) }
                if let free = card.diskFree { row("Disk", "\((free >= 1_000_000_000 ? free / 1_000_000_000 * 1_000_000_000 : free).formatted(.byteCount(style: .file))) free") }
            }
            .privacySensitive()
            .invalidatableContent()
        }
    }

    private func bar(_ name: String, _ v: Double) -> some View {
        VStack(spacing: 3) {
            row(name, v.formatted(.percent.precision(.fractionLength(0))))
            ProgressView(value: min(1, max(0, v))).tint(.accent).widgetAccentable().accessibilityHidden(true)
        }
    }
    private func row(_ name: String, _ v: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(v).monospacedDigit()
        }
        .font(.caption).lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// Looks again now. By itself iOS lets a widget do that only every so often.
private struct Again: View {
    var body: some View {
        Button(intent: LookAgain()) {
            Image(systemName: "arrow.clockwise").font(.caption.weight(.semibold)).foregroundStyle(.primary)
                .frame(width: 28, height: 28).background(.regularMaterial, in: .circle)
                .padding(6).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Refresh")
    }
}

/// None yet, or the one chosen was forgotten.
private struct Nobody: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryInline: Label("Open Glass", systemImage: "desktopcomputer")
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "desktopcomputer").font(.title2)
            }
            .accessibilityElement().accessibilityLabel("Open Glass")
        default:
            VStack(spacing: 6) {
                if family != .accessoryRectangular { Image(systemName: "desktopcomputer").font(.title).foregroundStyle(.secondary).widgetAccentable() }
                Text("No computer").font(.subheadline.weight(.semibold))
                Text("Open one in Glass first.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
