import SwiftUI

/// The keys phones' keyboards don't have, on top of it.
struct KeyRow: View {
    static let height: CGFloat = 54
    let session: SessionModel

    var body: some View {
        GeometryReader { room in
            let fold = room.fold
            let start = fold.flatMap { $0.height > $0.width ? $0.maxX : nil } ?? 0
            keys.padding(.leading, start)
        }
        .frame(height: Self.height)
    }

    private var keys: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(session.tools.input.row) { cap($0) }
                    KeyCap(icon: "slider.horizontal.3", "Edit keys") { session.tools.input.open(.row) }
                }
                .padding(.horizontal, 10)
            }
            .scrollIndicators(.hidden)
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 18)
                }
            }
            DictateButton(key: session.tools.dictation)
            Button { session.show(keyboard: false) } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.headline)
                    .frame(width: 48, height: 44)
                    .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 11))
                    .contentShape(.rect)
            }
            .accessibilityLabel("Hide the keyboard")
            .padding(.trailing, 8)
        }
        .frame(height: Self.height)
        .tint(.primary)
        .environment(\.colorScheme, .dark)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    @ViewBuilder private func cap(_ key: RowKey) -> some View {
        let text = key.cap(session.os), name = key.name(session.os)
        switch key {
        case .escape: KeyCap(text, name) { session.tap(Key.escape) }
        case .tab: KeyCap(text, name) { session.tap(Key.tab) }
        case .control: modifier(Key.control, text, name)
        case .option: modifier(Key.option, text, name)
        case .command: modifier(Key.command, text, name)
        case .shift: modifier(Key.shift, text, name)
        case .left: KeyCap(icon: "arrow.left", name, repeats: true) { session.tap(Key.left) }
        case .up: KeyCap(icon: "arrow.up", name, repeats: true) { session.tap(Key.up) }
        case .down: KeyCap(icon: "arrow.down", name, repeats: true) { session.tap(Key.down) }
        case .right: KeyCap(icon: "arrow.right", name, repeats: true) { session.tap(Key.right) }
        case .delete: KeyCap(text, name, repeats: true) { session.tap(Key.delete) }
        case .home: KeyCap(text, name) { session.tap(Key.home) }
        case .end: KeyCap(text, name) { session.tap(Key.end) }
        case .pageUp: KeyCap(text, name, repeats: true) { session.tap(Key.pageUp) }
        case .pageDown: KeyCap(text, name, repeats: true) { session.tap(Key.pageDown) }
        case .functions:
            ForEach(Array(Key.function.enumerated()), id: \.offset) { i, key in
                KeyCap("F\(i + 1)", "F\(i + 1)") { session.tap(key) }
            }
        }
    }

    /// Once: held for the next key or click. Twice: until it's tapped again.
    private func modifier(_ key: Int32, _ text: String, _ name: String) -> some View {
        let locked = session.locked.contains(key), once = session.once.contains(key)
        return KeyCap(text, locked ? "\(name), kept down" : once ? "\(name), held" : name, on: once || locked, line: locked) { session.hold(key) }
    }
}

struct KeyCap: View {
    /// (The terminal's row can be light.)
    static let plain = Color(uiColor: UIColor { $0.userInterfaceStyle == .light ? .systemGray5 : .tertiarySystemBackground.resolvedColor(with: $0) })
    private let text: String
    private let icon: String?
    private let name: String
    private let repeats: Bool
    private let on: Bool
    private let line: Bool
    private let act: () -> Void

    init(_ text: String = "", icon: String? = nil, _ name: String, repeats: Bool = false, on: Bool = false, line: Bool = false, act: @escaping () -> Void) {
        (self.text, self.icon, self.name, self.repeats, self.on, self.line, self.act) = (text, icon, name, repeats, on, line, act)
    }

    var body: some View {
        // Held down, the ones that move or delete go on doing it.
        Button(action: { UIDevice.current.playInputClick(); act() }) {
            ZStack {
                if let icon { Image(systemName: icon).font(.subheadline.weight(.semibold)) } else { Text(text).font(.subheadline.weight(.medium)) }
            }
            .foregroundStyle(on ? Color.accentInk : .primary)
            .padding(.horizontal, 11)
            .frame(minWidth: 44, minHeight: 44)
            .background(on ? Color.accent : Self.plain, in: .rect(cornerRadius: 11))
            .overlay(alignment: .bottom) { if line { RoundedRectangle(cornerRadius: 1).fill(Color.accentInk).frame(width: 16, height: 2).padding(.bottom, 5) } }
            .contentShape(.rect)
        }
        .buttonStyle(Pressed())
        .buttonRepeatBehavior(repeats ? .enabled : .disabled)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityShowsLargeContentViewer { Text(name) }
    }
}
