import SwiftUI

/// The microphone to hold. Among the session's buttons, on the keyboard's own row, or next to a field.
struct DictateButton: View {
    enum Look { case deck, side(CGFloat), key, field }
    let tool: DictationTools
    let look: Look
    let place: DictationTools.Place
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.isEnabled) private var enabled

    init(tool: DictationTools, width: CGFloat? = nil) {
        (self.tool, look, place) = (tool, width.map(Look.side) ?? .deck, tool.computer)
    }
    init(key tool: DictationTools) { (self.tool, look, place) = (tool, .key, tool.computer) }
    init(tool: DictationTools, field: DictationTools.Place) {
        (self.tool, look, place) = (tool, .field, field)
    }

    private var on: Bool { tool.take.map { $0.field == place.field } ?? false }
    private var away: Bool { on && tool.hold.away }

    var body: some View {
        if tool.offered {
            face
                .foregroundStyle(away ? .secondary : on ? Color.accent : .primary)
                .overlay { Holding(tool: tool, place: place) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Dictate")
                .accessibilityValue(on ? "Listening" : "")
                .accessibilityHint(on ? "Stops and writes what you said" : "Starts listening. Activate again to stop.")
                .accessibilityAddTraits(on ? [.isButton, .isSelected, .startsMediaSession] : [.isButton, .startsMediaSession])
                .accessibilityAction { tool.toggle(place) }
                // (No large label on holding it, as the others have: holding is for talking.)
        }
    }

    private var icon: some View { Image(systemName: away ? "mic.slash" : on ? "mic.fill" : "mic").contentTransition(.symbolEffect(.replace)) }

    @ViewBuilder private var face: some View {
        switch look {
        case .deck:
            VStack(spacing: 4) {
                icon.font(.title3.weight(.medium)).frame(height: 26)
                if !type.isAccessibilitySize { Text("Dictate").font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8) }
            }
            .frame(maxWidth: .infinity).frame(height: 58)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        case .side(let width):
            icon.font(.system(size: 18, weight: .medium))
                .frame(minWidth: width, maxWidth: width, minHeight: 44, idealHeight: 48, maxHeight: 48)
        case .key:
            icon.font(.headline).frame(width: 48, height: 44)
                .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 11))
        case .field:
            icon.font(.body.weight(.medium)).frame(width: 40, height: 44).opacity(enabled ? 1 : 0.35).dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
    }
}

/// A finger on it, from the moment it's down to when it's let go, wherever it went meanwhile.
/// Nothing around it takes the touch over: not a sheet that's dragged, nor a list that scrolls.
private struct Holding: UIViewRepresentable {
    let tool: DictationTools
    let place: DictationTools.Place

    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) { (view.tool, view.place) = (tool, place) }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var tool: DictationTools?
        var place: DictationTools.Place?
        private var from = CGPoint.zero
        private let press = Press(), twice = Twice()

        init() {
            super.init(frame: .zero)
            isAccessibilityElement = false
            press.minimumPressDuration = 0
            press.allowableMovement = .greatestFiniteMagnitude
            press.act = { [weak self] in self?.pressed($0) }
            press.delegate = self
            addGestureRecognizer(press)
            twice.addTarget(self, action: #selector(tappedTwice))
            twice.numberOfTapsRequired = 2
            twice.delegate = self
            addGestureRecognizer(twice)
            addInteraction(UIPointerInteraction())
        }
        required init?(coder: NSCoder) { nil }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { other === press || other === twice }

        /// Everything else around it waits, and so never gets this touch: with large text iOS would
        /// show the buttons' names large after half a second, and end what's being said.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { g === press && other !== twice }

        /// A second tap right behind the first comes while that one is still being dealt with, and
        /// iOS leaves it out. It's caught up on here.
        @objc private func tappedTwice() {
            guard let tool, let place, twice.from > press.from else { return }
            tool.down(place, at: twice.from)
            tool.up(at: twice.to)
        }

        private func pressed(_ what: Press.What) {
            guard let tool, let place else { return }
            // Of the window: this one may move while it's held.
            let at = press.location(in: nil)
            switch what {
            case .down:
                from = at
                tool.down(place, at: press.from)
            case .moved: tool.moved(CGSize(width: at.x - from.x, height: at.y - from.y))
            case .up: tool.up(at: press.to)
            // Taken away by iOS, not let go. (On for good, it's no longer about the finger.)
            case .taken: if !tool.hold.locked { tool.cancel() }
            }
        }
    }
}

/// These know when the finger came down and went up. Two quick taps are told apart by that, not by
/// when a busy app gets round to them.
/// The first says so at once: as a recogniser it only keeps the others off, and with large text iOS
/// holds back what it recognises until the finger is up again.
private final class Press: UILongPressGestureRecognizer {
    enum What { case down, moved, up, taken }
    var act: (What) -> Void = { _ in }
    private(set) var from = 0.0, to = 0.0
    private var finger: UITouch?

    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard finger == nil, let touch = touches.first else { return }
        (finger, from) = (touch, touch.timestamp)
        act(.down)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if let finger, touches.contains(finger) { act(.moved) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let touch = finger, touches.contains(touch) else { return }
        (finger, to) = (nil, touch.timestamp)
        act(.up)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        lost()
    }
    /// It won't hear of that finger again.
    override func reset() {
        super.reset()
        lost()
    }
    private func lost() {
        guard finger != nil else { return }
        finger = nil
        act(.taken)
    }
}

private final class Twice: UITapGestureRecognizer {
    private(set) var from = 0.0, to = 0.0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        from = touches.first?.timestamp ?? event.timestamp
        super.touchesBegan(touches, with: event)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        to = touches.first?.timestamp ?? event.timestamp
        super.touchesEnded(touches, with: event)
    }
}

/// A text field whose words can be spoken: they land at its cursor, and aren't sent.
struct Dictated<Content: View>: View {
    @Binding var text: String
    var typing: FocusState<Bool>.Binding
    @ViewBuilder let content: (DictateButton?) -> Content
    @Environment(DictationTools.self) private var tool: DictationTools?
    @State private var id = UUID()
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 6) {
            if let tool {
                let shown = [tool.take, tool.ending].compactMap { $0 }.first { $0.field == id }
                if let shown { DictationPanel(tool: tool, take: shown).transition(.opacity) }
                Getting(tool: tool)
            }
            content(tool.map { DictateButton(tool: $0, field: place) })
        }
        .animation(still ? nil : .smooth(duration: 0.2), value: tool?.take?.field == id)
        .onDisappear { if let tool, tool.take?.field == id { tool.cancel() } }
    }

    private var place: DictationTools.Place {
        DictationTools.Place(field: id) { [$text, typing] said in Self.insert(said, $text, focused: typing.wrappedValue) }
    }

    /// At the cursor, as if typed; at the end if it has none.
    private static func insert(_ said: String, _ text: Binding<String>, focused: Bool) {
        if focused, let field = UIResponder.first as? UIView & UITextInput, let at = field.selectedTextRange {
            field.write(said, at: at)
        } else {
            text.wrappedValue += Spoken.after(text.wrappedValue.last, said)
        }
    }
}

extension UITextInput {
    /// With the spaces it needs from what's on either side.
    func write(_ said: String, at: UITextRange) {
        func beside(_ p: UITextPosition, _ by: Int) -> Character? {
            guard let q = position(from: p, offset: by), let r = textRange(from: by < 0 ? q : p, to: by < 0 ? p : q) else { return nil }
            return text(in: r)?.first
        }
        let after = beside(at.end, 1)
        insertText(Spoken.after(beside(at.start, -1), said) + (Spoken.spaced(said.last, after) ? " " : ""))
    }
}

extension UIResponder {
    private weak static var found: UIResponder?
    /// Whatever has the keyboard here.
    static var first: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(here), to: nil, from: nil, for: nil)
        return found
    }
    @objc private func here() { Self.found = self }
}
