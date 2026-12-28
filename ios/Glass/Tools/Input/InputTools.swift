import GameController
import SwiftUI

/// Pencil, drawing, shortcuts of their own, and games.
@Observable
final class InputTools: SessionTool {
    /// Where the keyboard's sheet opens.
    enum Page: Hashable { case shortcuts, shortcut(String?), row }

    @ObservationIgnored unowned let session: SessionModel
    @ObservationIgnored private lazy var pads = Pads { [unowned self] pad, change in session.pad(pad, change) } met: { [unowned self] name in
        session.say("\(name) connected", "gamecontroller")
    }
    @ObservationIgnored private lazy var mouse = MouseCapture { [unowned self] x, y in
        session.pointer(4, 0, Float(x), Float(y))
    } button: { [unowned self] button, down in
        session.screen.button(button, down)
    } scrolled: { [unowned self] x, y in
        session.screen.scrollPoints(x, y)
    } changed: { [unowned self] locked in
        captured = locked
        session.screen.letGo()
    }

    init(_ session: SessionModel) {
        self.session = session
        #if DEBUG
        // Tests start with nothing arranged, whatever the last one left.
        if UserDefaults.standard.bool(forKey: "GlassFreshKeys") {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key == "keyRow" || key.hasPrefix("shortcuts.") || key.hasPrefix("keyboard") {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        #endif
        rowOrder = Self.read("keyRow") ?? Arranged()
        for os in ["macos", "windows", "linux"] { shortcutSets[os] = Self.read("shortcuts.\(os)") }
    }

    func connected(_ welcome: Abilities) {
        profile = KeyProfile.of(computer, session.os)
        tellKeys()
        if welcome.has("gamepad"), welcome.perms.input { pads.start() } else { pads.stop() }
    }

    func disconnected() { pads.stop() }

    func got(_ m: ToolMessage) {
        switch m.t {
        case "annotate": if let s: StrokePart = m.read() { session.screen.ink.got(s) }
        case "annotateClear":
            struct Clear: Decodable { var sender: UInt64 }
            if let c: Clear = m.read() { session.screen.ink.clear(from: c.sender) }
        default: break
        }
    }

    func went(_ phase: ScenePhase) {
        if phase == .active { pads.wake() } else { pads.rest() }
    }

    // MARK: Pencil

    /// The pencil is turned around, for a computer that knows what that means.
    private(set) var erasing = false

    func pencil(_ wanted: UIPencilPreferredAction) {
        guard session.live else { return }
        switch PencilAct.of(wanted, drawing: drawing, eraser: session.tools.welcome.has("pen_eraser")) {
        case .nothing: break
        case .lastColour: pick(lastInk)
        case .undo:
            guard session.canInput else { return }
            session.with([session.mac ? Key.command : Key.control, Key.letter("z")]) {}
            session.say("Undo", "arrow.uturn.backward")
        case .turnAround:
            guard session.canInput else { return }
            erasing.toggle()
            session.say(erasing ? "Eraser" : "Pencil", erasing ? "eraser" : "pencil.tip")
        }
    }

    // MARK: Drawing

    private(set) var drawing = false
    private(set) var ink = Ink.all[0]
    @ObservationIgnored private var lastInk = Ink.all[3]

    func pick(_ i: Ink) {
        guard i.id != ink.id else { return }
        (ink, lastInk) = (i, ink)
    }

    func draw(_ on: Bool) {
        guard on != drawing else { return }
        if on {
            capture(false)
            session.show(keyboard: false)
            session.screen.letGo()
        }
        drawing = on
        session.screen.ink.drawing = on
    }

    func clear() { session.screen.ink.clearMine() }

    // MARK: A captured mouse

    /// Asked for; `captured` once iPadOS did it.
    private(set) var capturing = false
    private(set) var captured = false
    @ObservationIgnored private var giveUp: Task<Void, Never>?

    /// Nothing is captured while there's something here to click on.
    var wantsMouse: Bool { capturing && session.live && session.picture && session.canInput && session.tools.sheet == nil && session.page == nil }

    func capture(_ on: Bool) {
        guard on != capturing else { return }
        giveUp?.cancel()
        capturing = on
        if on { draw(false) }
        followMouse()
        guard on else { return }
        giveUp = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, capturing, wantsMouse, !captured else { return }
            capture(false)
            session.say("Make Glass full screen to capture the mouse", "arrow.up.left.and.arrow.down.right")
        }
    }

    func followMouse() { mouse.want(wantsMouse) }

    // MARK: Real keyboards

    private var computer: String { session.opening.target.dns }
    var profile = KeyProfile() {
        didSet {
            guard profile != oldValue else { return }
            tellKeys()
        }
    }
    func keepProfile() { profile.keep(computer, session.os) }
    private func tellKeys() { session.hardware.use(profile, mac: session.mac) }

    // MARK: Their own shortcuts and keys

    private var shortcutSets: [String: ShortcutSet] = [:]
    private var kind: String { session.mac ? "macos" : session.windows ? "windows" : "linux" }
    var shortcutSet: ShortcutSet {
        get { shortcutSets[kind] ?? ShortcutSet() }
        set {
            shortcutSets[kind] = newValue
            Self.write("shortcuts.\(kind)", newValue)
        }
    }
    var shortcuts: [Shortcut] { shortcutSet.split(session.os).shown }

    func save(_ s: OwnShortcut) {
        if let at = shortcutSet.own.firstIndex(where: { $0.id == s.id }) {
            shortcutSet.own[at] = s
        } else if shortcutSet.own.count < OwnShortcut.most {
            shortcutSet.own.append(s)
        }
    }

    func delete(_ own: String) {
        var set = shortcutSet
        set.own.removeAll { $0.id == own }
        set.order.shown.removeAll { $0 == own }
        set.order.hidden.removeAll { $0 == own }
        shortcutSet = set
    }

    /// Taken out of the grid; it can be put back.
    func hide(_ s: Shortcut) {
        let now = shortcutSet.split(session.os)
        shortcutSet.order = Arranged(shown: now.shown.map(\.id).filter { $0 != s.id }, hidden: now.hidden.map(\.id) + [s.id])
    }

    var rowOrder: Arranged { didSet { Self.write("keyRow", rowOrder) } }
    var row: [RowKey] { rowOrder.split(RowKey.allCases.map(\.id)).shown.compactMap(RowKey.init) }

    @ObservationIgnored private(set) var page: Page?
    func open(_ page: Page?) {
        self.page = page
        session.tools.sheet = .keyboard
    }

    private static func read<T: Decodable>(_ key: String) -> T? { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    private static func write(_ key: String, _ v: some Encodable) { UserDefaults.standard.set(try? JSONEncoder().encode(v), forKey: key) }
}

struct InputMenu: View {
    let tool: InputTools

    var body: some View {
        Button(tool.drawing ? "Stop drawing" : "Draw on the screen", systemImage: "pencil.tip.crop.circle") { tool.draw(!tool.drawing) }
        if tool.session.canInput, MouseCapture.possible {
            Button("Capture mouse", systemImage: "cursorarrow.motionlines") { tool.capture(true) }
        }
    }
}

struct InputOverlay: View {
    let tool: InputTools
    let picture: CGRect
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { room in
            // Under the picture where there's something under it, not over what's drawn on.
            let under = room.size.height - picture.maxY > 120
            ZStack {
                if tool.drawing, tool.session.live {
                    InkPalette(tool: tool)
                        .position(x: picture.midX, y: under ? picture.maxY + 42 : picture.maxY - 58)
                        .transition(.opacity)
                }
                if tool.captured {
                    Captured(release: { tool.capture(false) })
                        .position(x: picture.midX, y: picture.minY + 52)
                        .transition(.opacity)
                }
            }
            .animation(still ? nil : .smooth(duration: 0.22), value: tool.drawing)
            .animation(still ? nil : .smooth(duration: 0.22), value: tool.captured)
        }
        .onChange(of: tool.wantsMouse) { tool.followMouse() }
        .onDisappear { tool.capture(false) }
    }
}

/// The way out, always there: the pointer is gone, so it's for a finger, and says the keys.
private struct Captured: View {
    let release: () -> Void
    @State private var quiet = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Button(action: release) {
            HStack(spacing: 10) {
                Label("Release mouse", systemImage: "cursorarrow").font(.subheadline.weight(.semibold))
                Text("⌃⌥⎋").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .contentShape(.capsule)
        }
        .buttonStyle(Pressed())
        .glassEffect(.regular.interactive(), in: .capsule)
        .opacity(quiet ? 0.45 : 1)
        .accessibilityLabel("Release mouse")
        .accessibilityHint("Or press Control, Option and Escape")
        .task {
            try? await Task.sleep(for: .seconds(4))
            withAnimation(still ? nil : .easeOut(duration: 0.6)) { quiet = true }
        }
    }
}
