import SwiftUI

/// The button for everything that isn't needed every minute, and the panel it opens: from the
/// bottom on an upright iPhone, next to the button where there's room beside it.
struct MoreButton<Face: View>: View {
    let menu: SessionMenu
    @ViewBuilder let face: Face
    @State private var open = false
    /// What was chosen: it waits for the panel to be gone, since it may open one of its own.
    @State private var next: (() -> Void)?
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        let sheet = width == .compact && height != .compact
        Button { open = true } label: { face }
            .accessibilityLabel("More")
            .popover(isPresented: $open) {
                MorePanel(menu: menu, sheet: sheet, low: height == .compact, turns: !(width == .regular && height == .regular)) { act in
                    next = act
                    open = false
                }
                .frame(idealWidth: sheet ? nil : 390, idealHeight: sheet ? nil : 1000)
                .presentationCompactAdaptation(sheet ? .sheet : .popover)
                .presentationDetents(menu.type.isAccessibilitySize ? [.large] : [.fraction(0.62), .large])
                .modifier(Backing(sheet: sheet))
                .presentationDragIndicator(.visible)
                // The button's own limits aren't the panel's.
                .dynamicTypeSize(menu.type)
                .tint(.accent)
                .environment(\.colorScheme, .dark)
                .onDisappear {
                    let act = next
                    next = nil
                    act?()
                }
            }
    }
}

/// What the panel needs of the session's screen.
struct SessionMenu {
    let session: SessionModel
    let type: DynamicTypeSize
    let photos: () -> Void
    let files: () -> Void
    let unlock: () -> Void
}

/// The tools as tiles, then what's switched on and off, then the settings.
private struct MorePanel: View {
    let menu: SessionMenu
    let sheet: Bool
    /// Little height: the tools and switches still fit without scrolling.
    let low: Bool
    /// An open iPhone Duo is turned by hand: its inner display doesn't do it for an app.
    let turns: Bool
    /// Closes the panel, then does it.
    let choose: (@escaping () -> Void) -> Void
    @Environment(\.dynamicTypeSize) private var type

    private var session: SessionModel { menu.session }
    private var tools: Tools { menu.session.tools }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: low ? 14 : 22) {
                if tools.agents.owner && tools.agents.status.stopped {
                    Rows { row("Let agents work again", "play.fill", leads: false) { tools.agents.steer("allow") } }
                }
                tiles
                switches
                if session.canInput { pointer }
                computer
                Rows { row("How it works", "questionmark.circle", leads: false) { session.explain = true } }
            }
            .padding(.horizontal, 16)
            .padding(.top, sheet ? 28 : low ? 12 : 16)
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // MARK: Tools

    private var tiles: some View {
        let columns = type.isAccessibilitySize ? 1 : type >= .xxLarge ? 2 : 3
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: low ? 8 : 10), count: columns), spacing: low ? 8 : 10) {
            tile("Displays", "display.2") { tools.sheet = .displays }
            if tools.files.canBrowse {
                tile("Files", "folder") { tools.sheet = .files }
            } else if tools.files.canGet {
                tile("Get files", "arrow.down.document") { tools.files.choose() }
            }
            if tools.terminal.offered {
                tile(tools.terminal.docked ? "Hide terminal" : "Terminal", "apple.terminal") {
                    if tools.terminal.docked { tools.terminal.hide() } else { tools.terminal.open() }
                }
            }
            if tools.welcome.owns("chats") { tile("Claude and Codex", "sparkles") { tools.sheet = .chats } }
            tile("Messages", "bubble.left.and.bubble.right") { tools.sheet = .talk }
            if tools.hardware.available { tile("Hardware", "cpu") { tools.sheet = .hardware } }
            tile(tools.sound.title, tools.sound.canSee || tools.sound.canTalk ? "person.wave.2" : "waveform") { tools.sound.open() }
            tile(tools.input.drawing ? "Stop drawing" : "Draw", "pencil.tip.crop.circle") { tools.input.draw(!tools.input.drawing) }
            if session.canInput && tools.files.canGet {
                Menu {
                    Button("Send photos", systemImage: "photo.on.rectangle") { choose(menu.photos) }
                    Button("Send files", systemImage: "doc.badge.arrow.up") { choose(menu.files) }
                } label: { Tile(name: "Send", symbol: "square.and.arrow.up", wide: type.isAccessibilitySize, low: low) }
                .buttonStyle(Pressed())
            }
        }
    }

    private func tile(_ name: String, _ symbol: String, act: @escaping () -> Void) -> some View {
        Button { choose(act) } label: { Tile(name: name, symbol: symbol, wide: type.isAccessibilitySize, low: low) }.buttonStyle(Pressed())
    }

    // MARK: On and off

    private var switches: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        return layout {
            Switch(name: "Sound", symbol: session.sound ? "speaker.wave.2.fill" : "speaker.slash.fill", on: session.sound) { session.sound.toggle() }
            if session.canInput {
                Switch(name: "Sharp text", symbol: "textformat.size", on: session.sharp) { session.sharp.toggle() }
                // (It moves the button this hangs on.)
                Switch(name: "Trackpad only", symbol: "rectangle.and.hand.point.up.left.fill", on: session.padOnly) { choose { session.padOnly.toggle() } }
            }
            if turns, UIDevice.current.userInterfaceIdiom == .phone {
                let sideways = UIApplication.shared.scene?.effectiveGeometry.interfaceOrientation.isLandscape == true
                Switch(name: "Rotate", symbol: sideways ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate", on: nil) { choose { session.turn(sideways: !sideways) } }
            }
        }
    }

    // MARK: Settings

    private var pointer: some View {
        @Bindable var session = session
        return Rows("Pointer and keyboard") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Touching the screen")
                Picker("Touching the screen", selection: $session.trackpad) {
                    Text("Moves the pointer").tag(true)
                    Text("Taps directly").tag(false)
                }
                .pickerStyle(.segmented)
            }
            .padding(.vertical, 13)
            Line()
            Toggle("Reverse scrolling", isOn: $session.reverseScroll).padding(.vertical, 10)
            Line()
            row("Keyboard and shortcuts", "keyboard") { tools.input.open(nil) }
            if tools.dictation.offered {
                Line()
                row("Dictation", "mic") { tools.sheet = .dictation }
            }
            if MouseCapture.possible {
                Line()
                row("Capture mouse", "cursorarrow.motionlines", leads: false) { tools.input.capture(true) }
            }
        }
    }

    @ViewBuilder private var computer: some View {
        let (bell, ports, power) = (tools.notifications.host != nil, tools.terminal.ports.offered, tools.computer.offers)
        if bell || ports || power || session.canSetUpUnlock {
            Rows(session.name) {
                if bell { row("Notifications", "bell") { tools.sheet = .notifications } }
                if session.canSetUpUnlock {
                    if bell { Line() }
                    row("Unlock with \(FaceUnlock.kind)", FaceUnlock.icon, act: menu.unlock)
                }
                if ports {
                    if bell || session.canSetUpUnlock { Line() }
                    row("Web ports", "network") { tools.sheet = .ports }
                }
                if power {
                    if bell || session.canSetUpUnlock || ports { Line() }
                    row("Restart, privacy, recording", "power") { tools.sheet = .computer }
                }
            }
        }
    }

    /// `leads`: to a screen of its own.
    private func row(_ name: String, _ symbol: String, leads: Bool = true, act: @escaping () -> Void) -> some View {
        Button { choose(act) } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).foregroundStyle(.accent).frame(minWidth: 26).accessibilityHidden(true)
                Text(name).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                if leads { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
            }
            .padding(.vertical, 13)
            .contentShape(.rect)
        }
        .buttonStyle(Pressed())
    }
}

// MARK: - Pieces

/// Over the computer's picture, a popover's glass lets too much of it through.
private struct Backing: ViewModifier {
    let sheet: Bool
    func body(content: Content) -> some View {
        if sheet { content } else { content.presentationBackground(.regularMaterial) }
    }
}

private struct Tile: View {
    let name: String
    let symbol: String
    let wide: Bool
    let low: Bool
    /// The widest of the pictures, so the names line up.
    @ScaledMetric(relativeTo: .title2) private var picture: CGFloat = 38

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: low ? 2 : 6))
        layout {
            Image(systemName: symbol).font(.title2).foregroundStyle(.accent).frame(minWidth: wide ? picture : 34, minHeight: 28).accessibilityHidden(true)
            Text(name)
                .font(wide ? .body : .footnote.weight(.medium))
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(wide ? .leading : .center)
                // As high as its neighbours, so the pictures are in line.
                .lineLimit(wide ? 8 : 2, reservesSpace: !wide)
                .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
        }
        .padding(.horizontal, wide ? 16 : 6)
        .padding(.vertical, wide ? 16 : low ? 4 : 8)
        .frame(maxWidth: .infinity, minHeight: wide ? nil : low ? 72 : 88)
        .frame(maxHeight: .infinity)
        .background(.fill.tertiary, in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
    }
}

/// On or off, as in Control Center. `on` is nil for one that's only done once.
private struct Switch: View {
    let name: String
    let symbol: String
    let on: Bool?
    let act: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let wide = type.isAccessibilitySize
        let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 7))
        Button(action: act) {
            layout {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(on == true ? Color.black : .primary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 54, height: 54)
                    .background {
                        // Only what can be on is round.
                        switch on {
                        case true?: Circle().fill(Color.accent)
                        case false?: Circle().fill(.fill.tertiary)
                        case nil: RoundedRectangle(cornerRadius: 16).fill(.fill.tertiary)
                        }
                    }
                    .accessibilityHidden(true)
                Text(name)
                    .font(wide ? .body : .caption)
                    .foregroundStyle(Color.primary)
                    .multilineTextAlignment(wide ? .leading : .center)
            }
            .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
            .contentShape(.rect)
        }
        .buttonStyle(Pressed())
        .animation(.snappy(duration: 0.2), value: on)
        .accessibilityAddTraits(on == true ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: on)
    }
}

private struct Line: View {
    var body: some View { Divider() }
}

/// Rows that belong together, under a name.
private struct Rows<Content: View>: View {
    let title: String?
    let rows: Content

    init(_ title: String? = nil, @ViewBuilder rows: () -> Content) {
        self.title = title
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 16).accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) { rows }
                .padding(.horizontal, 16)
                .background(.fill.tertiary, in: .rect(cornerRadius: 22))
        }
    }
}
