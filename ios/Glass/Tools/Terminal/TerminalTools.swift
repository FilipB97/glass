import SwiftUI

/// A shell on the computer, and its web ports.
@Observable
final class TerminalTools: SessionTool {
    static let usualSize = 13.0
    private static let sizes = 7.0...28.0

    enum Place: String, CaseIterable { case full, side, below }
    enum Look: String, CaseIterable { case automatic, light, dark }

    /// Beside or under the picture, where there's room for both.
    private(set) var docked = false
    var place = Place(rawValue: UserDefaults.standard.string(forKey: "terminal.place") ?? "") ?? .below {
        didSet {
            UserDefaults.standard.set(place.rawValue, forKey: "terminal.place")
            if shown { open() }
        }
    }
    /// How much of the screen it has there.
    var share = UserDefaults.standard.object(forKey: "terminal.share") as? Double ?? 0.45
    var size = UserDefaults.standard.object(forKey: "terminal.size") as? Double ?? usualSize {
        didSet {
            let ok = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, size))
            if ok != size { size = ok }
            guard size != oldValue else { return }
            UserDefaults.standard.set(size, forKey: "terminal.size")
            view?.look()
        }
    }
    var look = Look(rawValue: UserDefaults.standard.string(forKey: "terminal.look") ?? "") ?? .automatic {
        didSet {
            UserDefaults.standard.set(look.rawValue, forKey: "terminal.look")
            restyle()
        }
    }
    private(set) var style = UIUserInterfaceStyle.dark
    /// What the program there calls itself.
    private(set) var title = ""
    /// How far its keyboard comes up.
    var raised: CGFloat = 0
    /// Held for the next key, and until tapped again.
    private(set) var once: ShellCodes.Held = []
    private(set) var locked: ShellCodes.Held = []
    var held: ShellCodes.Held { once.union(locked) }
    /// (Not watched: it changes under an open menu.)
    @ObservationIgnored var hasSelection = false

    @ObservationIgnored unowned let session: SessionModel
    @ObservationIgnored private(set) var view: ShellView?
    let ports: WebPorts

    private enum Phase { case none, running, over }
    @ObservationIgnored private var phase = Phase.none
    /// Which shell is ours: an old one's last words can still be on their way.
    @ObservationIgnored private var number: UInt64 = 0
    /// Its name on the computer, to come back to it by.
    @ObservationIgnored private var secret = ""
    /// How much of its output is here.
    @ObservationIgnored private var have: UInt64 = 0
    @ObservationIgnored private var cols = 0
    @ObservationIgnored private var rows = 0
    @ObservationIgnored private var listening: Int64 = 0
    @ObservationIgnored private var resizing: Task<Void, Never>?
    /// The next shell was asked for as a new one.
    @ObservationIgnored private var starting = false
    /// The connection has our shell. Until it does, what's typed waits for it.
    @ObservationIgnored private var attached = false
    @ObservationIgnored private var typed = Data()
    /// What it said before is being said again: programs' questions in it are old ones.
    @ObservationIgnored private var replaying = Date.distantPast

    init(_ session: SessionModel) {
        self.session = session
        ports = WebPorts(session)
    }

    private var welcome: Abilities { session.tools.welcome }
    var offered: Bool { welcome.owns("terminal") }
    var shown: Bool { docked || session.tools.sheet == .terminal }

    // MARK: On the screen

    func open() {
        guard offered else { return }
        ready()
        let room = UIApplication.shared.window?.bounds.size ?? .zero
        docked = place != .full && Self.fits(room)
        session.tools.sheet = docked ? nil : .terminal
    }

    /// Made the first time it's wanted, and kept: the shell goes on while it's hidden.
    @discardableResult func ready() -> ShellView {
        restyle()
        if let view { return view }
        let made = ShellView(self)
        view = made
        return made
    }

    /// It's on the screen now.
    func appeared() {
        if phase == .none, cols > 0 { start() }
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            if shown { keyboard(true) }
        }
    }

    func hide() {
        keyboard(false)
        docked = false
        if session.tools.sheet == .terminal { session.tools.sheet = nil }
        if session.live { session.screen.becomeFirstResponder() }
    }

    func keyboard(_ up: Bool) {
        guard let keys = view?.keys else { return }
        _ = up ? keys.becomeFirstResponder() : keys.resignFirstResponder()
    }

    /// The session is dark whatever this device is set to, so that's asked of the screen.
    private func restyle() {
        let now: UIUserInterfaceStyle = switch look {
        case .light: .light
        case .dark: .dark
        case .automatic: UIApplication.shared.scene?.screen.traitCollection.userInterfaceStyle == .light ? .light : .dark
        }
        if now != style { style = now }
        view?.look()
    }

    func titled(_ t: String) { if t != title { title = t } }

    static func fits(_ room: CGSize) -> Bool { min(room.width, room.height) >= 600 }
    var fits: Bool { Self.fits(UIApplication.shared.window?.bounds.size ?? .zero) }

    /// Where it goes beside or under the picture.
    nonisolated static func dock(_ place: Place, _ share: Double, in whole: CGSize, raised: CGFloat) -> CGRect {
        func between(_ least: CGFloat, _ x: CGFloat, _ most: CGFloat) -> CGFloat { max(min(x, most), least) }
        if place == .side {
            let w = between(300, (whole.width * share).rounded(), whole.width - 300)
            return CGRect(x: whole.width - w, y: 0, width: w, height: whole.height)
        }
        // On top of the keyboard, leaving the picture some of what's left (and its controls, when they're there).
        let free = whole.height - raised
        let h = between(160, (whole.height * share).rounded(), free - (raised > 0 ? 200 : 340))
        return CGRect(x: 0, y: free - h, width: whole.width, height: h)
    }

    // MARK: The shell

    func connected(_ welcome: Abilities) {
        ports.connected()
        guard offered else {
            if shown { hide() }
            return
        }
        switch phase {
        case .running where welcome.has("terminal_keep"): attach()
        case .running:
            // An older computer ended it with the connection.
            phase = .over
            typed = Data()
            note("disconnected; press a key for a new shell")
        case .none: if shown, cols > 0 { start() }
        case .over: break
        }
    }

    /// Leaving, rather than cut off: nobody is coming back for the shell.
    func leaving() {
        if session.live, phase == .running { session.control(["t": "term", "op": "close"]) }
        phase = .none
    }

    func disconnected() {
        attached = false
        ports.disconnected()
    }

    func went(_ phase: ScenePhase) { if phase == .active, view != nil { restyle() } }

    private func start() {
        guard session.live else { return note("not connected") }
        phase = .running
        secret = UUID().uuidString + UUID().uuidString
        have = 0
        starting = true
        ask()
        (attached, typed) = (true, Data())
    }

    /// Back to the shell that was running, from where its output stopped.
    private func attach() {
        starting = false
        attached = false
        ask()
    }

    private func ask() {
        number += 1
        listen()
        var open: [String: Any] = ["t": "term", "op": "open", "cols": cols, "rows": rows, "shell": number]
        if welcome.has("terminal_keep") { (open["keep"], open["have"]) = (secret, have) }
        session.control(open)
    }

    private func listen() {
        guard listening != session.id else { return }
        listening = session.id
        let id = listening
        Task { [weak self] in
            while let said = await Native.shellNext(id) {
                guard let self, id == self.listening else { return }
                await self.heard(said)
            }
        }
    }

    private func heard(_ said: Native.Said) async {
        // (A computer from before shells had numbers says none.)
        guard said.shell == number || said.shell == 0 else { return }
        switch said.what {
        case .nothing: break
        case .output(let bytes, let skipped):
            have += UInt64(bytes.count) + skipped
            await view?.write(bytes)
        case .attached(let from, let new):
            defer { starting = false }
            guard !starting else { return }
            if from != have || have == 0 { replaying = .now + 1.5 }
            // It was meant for the shell that was here, not for whichever is now.
            let held = new ? Data() : typed
            (attached, typed) = (true, Data())
            defer { send(held) }
            if new {
                have = 0
                note("the shell had ended; this is a new one")
            } else if from != have {
                view?.reset()
                have = from
                // A program with the whole screen draws it again when its size changes.
                resize(rows: max(1, rows - 1))
                resize(rows: rows)
            }
        case .exited(let code):
            phase = .over
            note("exited\(code.map { $0 == 0 ? "" : " with \($0)" } ?? ""); press a key for a new shell")
        }
    }

    /// The page was taken from memory: with it went what the shell had said.
    func lostScreen() {
        guard phase == .running, session.live, welcome.has("terminal_keep") else { return }
        have = 0
        attach()
    }

    private func note(_ text: String) {
        Task { await view?.write(Data("\r\n\u{1b}[2m[\(text)]\u{1b}[0m\r\n".utf8)) }
    }

    func sized(_ c: Int, _ r: Int) {
        (cols, rows) = (c, r)
        guard phase != .none else {
            if shown { start() }
            return
        }
        // Once it's settled: a program draws everything again at each.
        resizing?.cancel()
        resizing = Task {
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled, phase == .running { resize(rows: rows) }
        }
    }

    private func resize(rows: Int) { session.control(["t": "term", "op": "resize", "cols": cols, "rows": rows]) }

    // MARK: To the shell

    func type(_ text: String) {
        guard !text.isEmpty else { return }
        guard phase == .running else { return start() }
        view?.unselect()
        view?.toEnd()
        send(Data(text.utf8))
    }

    /// What the terminal itself says to a program that asks.
    func answer(_ bytes: Data) { if phase == .running, attached, replaying < .now { send(bytes) } }

    private func send(_ bytes: Data) {
        guard attached, session.live else {
            if typed.count + bytes.count <= 4096 { typed += bytes }
            return
        }
        var rest = bytes[...]
        while !rest.isEmpty {
            session.control(["t": "term", "op": "input", "data": Data(rest.prefix(4096)).base64EncodedString()])
            rest = rest.dropFirst(4096)
        }
    }

    func press(_ key: ShellCodes.Special, _ with: ShellCodes.Held? = nil) {
        type(ShellCodes.code(key, with ?? takeHeld(), arrows: view?.screen.arrows ?? false))
    }

    func takeHeld() -> ShellCodes.Held {
        defer { if !once.isEmpty { once = [] } }
        return held
    }

    func hold(_ key: ShellCodes.Held) {
        if locked.contains(key) {
            locked.remove(key)
        } else if once.contains(key) {
            once.remove(key)
            locked.insert(key)
        } else {
            once.insert(key)
        }
    }

    func copy() {
        Task {
            guard let text = await view?.selected(), !text.isEmpty else { return }
            UIPasteboard.general.string = text
            view?.unselect()
        }
    }

    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        type(ShellCodes.pasted(text, brackets: view?.screen.brackets ?? false))
    }

    func selectAll() { view?.selectAll() }
    func clear() { view?.clear() }

    /// Ends the shell and whatever runs in it.
    func end() {
        if phase == .running { session.control(["t": "term", "op": "close"]) }
        phase = .none
        number += 1
        typed = Data()
        title = ""
        view?.reset()
        hide()
    }
}

// MARK: - What the native half says

extension Native {
    struct Said: Sendable {
        enum What: Sendable {
            case nothing
            case output(Data, skipped: UInt64)
            case attached(from: UInt64, new: Bool)
            case exited(Int?)
        }
        var shell: UInt64
        var what: What
    }

    /// Waits for what a session's shell says; nil once it's closed.
    static func shellNext(_ id: Int64) async -> Said? {
        await off {
            var s = GlassSaid()
            guard glass_shell_next(id, &s) else { return nil }
            let n = UInt64(max(0, s.value))
            let what: Said.What = switch s.kind {
            case 1:
                .output(s.bytes.map { bytes in
                    defer { glass_shell_free(bytes, s.len) }
                    return Data(bytes: bytes, count: s.len)
                } ?? Data(), skipped: n)
            case 2: .attached(from: n, new: s.fresh)
            case 3: .exited(s.value < 0 ? nil : Int(s.value))
            default: .nothing
            }
            return Said(shell: s.shell, what: what)
        }
    }
}
