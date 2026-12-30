import SwiftUI

/// What's being said, clear of where it will be typed; and the way back after.
struct DictationOverlay: View {
    let tool: DictationTools
    let picture: CGRect
    /// The part of the picture for what lies on it, where that isn't the whole.
    var clear: CGRect?
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let shown = [tool.take, tool.ending].compactMap { $0 }.first { $0.field == nil }
        let at = place
        VStack(spacing: 8) {
            if let shown {
                DictationPanel(tool: tool, take: shown).transition(.opacity)
            } else if tool.canUndo {
                Taken(tool: tool).transition(.opacity)
            }
            if tool.session.tools.sheet == nil { Getting(tool: tool) }
        }
        .padding(.horizontal, 20)
        .frame(width: max(0, at.room.width), height: max(0, at.room.height), alignment: at.top ? .top : .bottom)
        .offset(x: at.room.minX, y: at.room.minY)
        .animation(still ? nil : .smooth(duration: 0.2), value: shown == nil)
        .animation(still ? nil : .smooth(duration: 0.2), value: tool.canUndo)
    }

    /// Under the picture where there's room for it; otherwise on it, away from the text cursor.
    private var place: (room: CGRect, top: Bool) {
        let window = UIApplication.shared.window
        let whole = window?.bounds.size ?? picture.size, edges = window?.safeAreaInsets ?? .zero
        let typing = tool.session.keyboard
        if !typing, whole.height - picture.maxY > 160 {
            return (CGRect(x: picture.minX, y: picture.maxY + 22, width: picture.width, height: whole.height - picture.maxY - 22 - edges.bottom), true)
        }
        if let clear { return (clear, tool.caretLow || typing) }
        var room = picture
        if picture.minY <= 0 {
            // Clear of the edges, and of the buttons at the side.
            let side = max(edges.left, edges.right, 12) + 56
            room = CGRect(x: side, y: max(edges.top, 12), width: picture.width - side * 2, height: picture.height - max(edges.top, 12) - max(edges.bottom, 12))
        } else {
            room = picture.insetBy(dx: 0, dy: 10)
        }
        return (room, tool.caretLow || typing)
    }
}

private extension Glass {
    /// Words on it are read over whatever the computer shows.
    static var solid: Glass { .regular.tint(Color(uiColor: .secondarySystemBackground).opacity(0.8)) }
}

/// How loud it is, the words as they come, and the buttons once nothing is held.
struct DictationPanel: View {
    let tool: DictationTools
    let take: DictationTools.Take

    private var live: Bool { tool.take === take }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Level(meter: tool.meter, on: live && !tool.hold.away).accessibilityHidden(true)
            words.frame(maxWidth: .infinity, alignment: .leading)
            if live, tool.hold.locked {
                button("Cancel dictation", "xmark", .fill.tertiary, .primary) { tool.cancel() }
                button("Finish dictation", "checkmark", Color.accent, .accentInk) { tool.finish() }
            }
        }
        .padding(.leading, 16).padding(.trailing, live && tool.hold.locked ? 8 : 16).padding(.vertical, 8)
        .frame(minHeight: 56)
        .glassEffect(.solid, in: .rect(cornerRadius: 28))
        .frame(maxWidth: 480)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    @ViewBuilder private var words: some View {
        let heard = take.heard
        if live, tool.hold.away {
            Text("Let go to cancel").font(.callout.weight(.medium)).foregroundStyle(.secondary)
        } else if heard.all.isEmpty {
            Text(live ? "Listening…" : "One moment…").font(.callout.weight(.medium)).foregroundStyle(.secondary)
        } else {
            // The newest words are the ones to see.
            Text("\(Text(heard.settled))\(Text(heard.all.dropFirst(heard.settled.count)).foregroundStyle(.secondary))")
                .font(.callout).lineLimit(3).truncationMode(.head)
                // Read while someone speaks, it would be heard too.
                .accessibilityLabel("What you said: \(heard.all)")
        }
    }

    private func button(_ name: String, _ icon: String, _ back: some ShapeStyle, _ ink: Color, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: icon).font(.body.weight(.semibold)).foregroundStyle(ink)
                .frame(width: 36, height: 36).background(back, in: .circle)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .frame(width: 44, height: 44).contentShape(.circle)
        }
        .buttonStyle(Pressed())
        .accessibilityLabel(name)
    }
}

/// Bars that move with the voice. Drawn from the level itself: nothing else is drawn again.
private struct Level: View {
    let meter: Meter
    let on: Bool
    private static let shape: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        if still {
            // How loud it is still shows, without anything moving about.
            TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                Image(systemName: "waveform", variableValue: on ? Double(max(0.2, meter.level)) : 0)
                    .font(.title3).foregroundStyle(on ? Color.accent : .secondary)
            }
            .frame(width: 30, height: 30)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !on)) { _ in
                // Read out here: a canvas is only drawn again for something it's given.
                let level = on ? CGFloat(meter.level) : 0
                Canvas { c, size in
                    let n = Self.shape.count
                    let wide = size.width / CGFloat(n * 2 - 1)
                    for (i, part) in Self.shape.enumerated() {
                        let h = max(wide, size.height * part * level)
                        let bar = CGRect(x: CGFloat(i) * wide * 2, y: (size.height - h) / 2, width: wide, height: h)
                        c.fill(Path(roundedRect: bar, cornerRadius: wide / 2), with: .color(on ? .accent : .secondary))
                    }
                }
            }
            .frame(width: 30, height: 30)
        }
    }
}

/// It's typed. Not what was meant? Back.
private struct Taken: View {
    let tool: DictationTools

    var body: some View {
        HStack(spacing: 4) {
            Label("Typed", systemImage: "checkmark").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                .accessibilityIdentifier(tool.took.map { "typed after \($0)" } ?? "typed")
            Button { tool.undo() } label: {
                Text("Undo").font(.callout.weight(.semibold)).foregroundStyle(.accent).padding(.horizontal, 12).frame(minHeight: 44).contentShape(.rect)
            }
            .buttonStyle(Pressed())
            .accessibilityLabel("Undo dictation")
        }
        .padding(.leading, 16).padding(.trailing, 6)
        .glassEffect(.solid, in: .capsule)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// The language is on its way here, and someone waits for it.
struct Getting: View {
    let tool: DictationTools

    var body: some View {
        if tool.waits {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(text).font(.callout.weight(.medium)).monospacedDigit()
            }
            .padding(.horizontal, 18).frame(minHeight: 48)
            .glassEffect(.solid, in: .capsule)
            .accessibilityElement(children: .combine)
            .onChange(of: tool.speech.state, initial: true) { tool.waited() }
        }
    }

    private var text: String {
        let name = Speech.name(tool.settings.want.language)
        guard case .getting(let done) = tool.speech.state, done > 0 else { return "Getting \(name) ready…" }
        return "Getting \(name) ready… \(done.formatted(.percent.precision(.fractionLength(0))))"
    }
}
