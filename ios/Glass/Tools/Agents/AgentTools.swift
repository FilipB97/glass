import SwiftUI

/// What coding agents do on the computer, chats with them, and with the people there.
@Observable
final class AgentTools: SessionTool {
    /// It counts as working this long after its last step.
    private static let idleAfter = 30.0
    /// Quiet this long, and the whole picture is shown again.
    private static let lookBackAfter = 6.0
    /// That agents are stopped is only news for a while; the menu has it after that.
    private static let stoppedShown = 10.0
    private static let kept = 8

    struct Status: Decodable, Equatable {
        var paused = false, stopped = false
    }
    struct Spot: Equatable {
        var id: Int
        /// 0..1 of the picture.
        var at: CGPoint
    }

    @ObservationIgnored unowned let session: SessionModel
    let chats: Chats
    let talk = Talk()

    private(set) var status = Status()
    /// What it did last, newest first.
    private(set) var steps: [AgentStep] = []
    private(set) var working = false
    private(set) var stoppedNow = false
    private(set) var asks: [AgentAsk] = []
    /// Where it just pointed.
    private(set) var spot: Spot?
    /// The zoomed picture goes where it works.
    var follow = UserDefaults.standard.object(forKey: "followAgent") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(follow, forKey: "followAgent")
            if follow {
                session.screen.handsFree()
                if let last { see(last) }
            } else {
                session.screen.lookBack()
            }
        }
    }
    var owner: Bool { session.tools.welcome.perms.owner }

    @ObservationIgnored private var last: AgentAction?
    @ObservationIgnored private var count = 0
    @ObservationIgnored private var resting: Task<Void, Never>?
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var hiding: Task<Void, Never>?
    /// Questions that were announced: a new connection brings the open ones again.
    @ObservationIgnored private var announced: Set<UInt64> = []

    init(_ session: SessionModel) {
        self.session = session
        chats = Chats(session)
    }

    // MARK: What the computer says

    func connected(_ welcome: Abilities) { chats.connected(welcome) }

    func disconnected() {
        // The computer says again what's open, once it's back.
        (status, asks, steps) = (Status(), [], [])
        (working, stoppedNow, spot, last) = (false, false, nil, nil)
        for t in [resting, looking, hiding] { t?.cancel() }
        chats.disconnected()
    }

    func got(_ m: ToolMessage) {
        switch m.t {
        case "chats": chats.got(m.json)
        case "files": chats.folders.got(m)
        case "agentStatus":
            struct Said: Decodable { var status: Status }
            guard let s = m.read(Said.self)?.status, s != status else { return }
            status = s
            stoppedNow = s.stopped
            hiding?.cancel()
            if s.stopped {
                hiding = Task {
                    try? await Task.sleep(for: .seconds(Self.stoppedShown))
                    if !Task.isCancelled { stoppedNow = false }
                }
            }
        case "agentAction": if let a = m.read(AgentAction.self) { acted(a) }
        case "agentAsk":
            guard let ask = m.read(AgentAsk.self), !asks.contains(where: { $0.id == ask.id }) else { return }
            asks.append(ask)
            guard announced.insert(ask.id).inserted else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            UIAccessibility.post(notification: .announcement, argument: "\(ask.title). \(ask.words)")
        case "agentAnswered":
            struct Said: Decodable { var id: UInt64 }
            if let id = m.read(Said.self)?.id { asks.removeAll { $0.id == id } }
        default: break
        }
    }

    private func acted(_ a: AgentAction) {
        count += 1
        steps = [AgentStep(id: count, a)] + steps.prefix(Self.kept - 1)
        if !working { working = true }
        resting?.cancel()
        resting = Task {
            try? await Task.sleep(for: .seconds(Self.idleAfter))
            if !Task.isCancelled { working = false }
        }
        if a.x != nil { last = a }
        see(a)
    }

    // MARK: Where it works

    private func see(_ a: AgentAction) {
        // Steps without a place (typing, keys) keep the picture where it is, for longer.
        looking?.cancel()
        looking = Task {
            var there = true
            if let at = a.at, let display = a.display {
                // Already in sight when several are shown side by side.
                if !session.desk.ids.contains(.number(display)) { there = await show(display) }
                guard there, !Task.isCancelled, let i = session.desk.ids.firstIndex(of: .number(display)),
                      let at = session.desk.whole(at, on: i) else { return }
                if follow { session.screen.look(at: at) }
                spot = Spot(id: count, at: at)
            }
            try? await Task.sleep(for: .seconds(Self.lookBackAfter))
            // What it asks about stays in sight.
            if !Task.isCancelled, asks.isEmpty { session.screen.lookBack() }
        }
    }

    /// Puts the display it works on in sight. Everyone sees the same one, so only the owner does.
    private func show(_ display: Int) async -> Bool {
        guard follow, owner, let d = session.displays.first(where: { $0.id == .number(display) }) else { return false }
        session.tools.displays.show(d.id)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return false }
            if session.display == d.id {
                // Its picture, too.
                try? await Task.sleep(for: .milliseconds(300))
                return !Task.isCancelled
            }
        }
        return false
    }

    // MARK: What the person says

    func steer(_ op: String) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        session.control(["t": "agent", "op": op])
    }

    func answer(_ ask: AgentAsk, _ ok: Bool, _ note: String? = nil) {
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        session.control(["t": "agentAnswer", "id": ask.id, "ok": ok, "note": note.flatMap { $0.isEmpty ? nil : $0 } as Any? ?? NSNull()])
        asks.removeAll { $0.id == ask.id }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: People

    func heard(from: String, _ text: String, sender: UInt64?) {
        // Everyone hears every message, whoever sent it too.
        if let sender, sender != 0, sender == session.tools.welcome.session { return }
        talk.add(from: from, text)
        if session.tools.sheet != .talk { session.say("\(from): \(text)", "bubble.left", reply: .talk) }
    }

    func say(_ text: String) {
        session.control(["t": "chat", "text": text])
        talk.add(from: nil, text)
    }
}

/// Something an agent did. (`AgentAction` in control.rs.)
nonisolated struct AgentAction: Decodable {
    var agent: String?
    var kind: String
    var detail: String
    var display: Int?
    var x: Double?
    var y: Double?

    var at: CGPoint? { if let x, let y { CGPoint(x: x, y: y) } else { nil } }
}

nonisolated struct AgentStep: Identifiable, Equatable {
    let id: Int
    let who: String
    let what: String
    let icon: String

    init(id: Int, _ a: AgentAction) {
        self.id = id
        who = a.agent ?? "Agent"
        (what, icon) = Self.words(a.kind, a.detail)
    }

    /// In plain words: where exactly it clicked is on the picture.
    static func words(_ kind: String, _ detail: String) -> (String, String) {
        switch kind {
        case "waiting": ("Waiting \(detail)", "hourglass")
        case "screenshot": ("Looking at the screen", "eye")
        case "snapshot": (detail.hasPrefix("of ") ? "Reading \(detail.dropFirst(3))" : "Reading the window", "eye")
        case "click": ("Clicking", "cursorarrow.click")
        case "double-click", "double_click": ("Double-clicking", "cursorarrow.click.2")
        case "right-click", "right_click": ("Right-clicking", "cursorarrow.click")
        case "move": ("Moving the pointer", "cursorarrow")
        case "drag": ("Dragging", "hand.draw")
        case "scroll": ("Scrolling", "arrow.up.and.down")
        case "type": ("Typing", "keyboard")
        case "key": (detail.isEmpty ? "Pressing keys" : "Pressing \(detail)", "command")
        case "press": (detail.isEmpty ? "Pressing a button" : "Pressing \(detail)", "cursorarrow.click")
        case "set_value": ("Filling in a field", "character.cursor.ibeam")
        case "open": (detail.isEmpty ? "Opening an app" : "Opening \(detail)", "arrow.up.forward.app")
        case "run_command": ("Running a command", "terminal")
        case "record": (detail.isEmpty ? "Recording" : detail.prefix(1).uppercased() + detail.dropFirst(), "record.circle")
        default: ("\(kind.replacing("_", with: " ").capitalized) \(detail)".trimmingCharacters(in: .whitespaces), "sparkles")
        }
    }
}

/// An agent's question. (`AgentAsk` in control.rs.)
nonisolated struct AgentAsk: Decodable, Identifiable, Equatable {
    let id: UInt64
    let kind: String
    let text: String
    var choices: [String]?

    var title: String {
        switch kind {
        case "help": "The agent needs your help"
        case "consent": "An agent wants in"
        default: "The agent asks first"
        }
    }
    /// A consent's text ends with its request's id, which isn't for people.
    var words: String { kind == "consent" ? text.replacing(/\ \[[^\]]+\]$/, with: "") : text }
    var icon: String {
        switch kind {
        case "help": "hand.raised.fill"
        case "consent": "person.badge.key.fill"
        default: "questionmark.circle.fill"
        }
    }
    var yes: String { kind == "help" ? "Done" : "Allow" }
    var no: String { kind == "help" ? "Can’t" : "Don’t Allow" }
}

struct AgentMenu: View {
    let tool: AgentTools

    var body: some View {
        let tools = tool.session.tools
        if tools.welcome.owns("chats") {
            Button("Claude and Codex", systemImage: "sparkles") { tools.sheet = .chats }
        }
        Button("Messages", systemImage: "bubble.left.and.bubble.right") { tools.sheet = .talk }
        if tool.owner && tool.status.stopped {
            Button("Let agents work again", systemImage: "play") { tool.steer("allow") }
        }
    }
}
