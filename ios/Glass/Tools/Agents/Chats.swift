import SwiftUI

/// Chats with Claude Code and Codex on the computer. They belong to it: they go on when this
/// device leaves, and every device of its owner's sees them.
@Observable
final class Chats {
    /// What new chats start with, on this computer.
    struct Choices: Codable, Equatable {
        var agent: String?
        var folder = ""
        var mode: [String: String] = [:]
        var model: [String: String] = [:]
    }
    enum Place: Equatable { case new, chat(UInt64) }
    struct Pending: Identifiable, Equatable {
        let id = UUID()
        let text: String
    }

    @ObservationIgnored private unowned let session: SessionModel
    let folders: Folders

    private(set) var online = false
    /// Nil: not asked yet.
    private(set) var providers: [ChatProvider]?
    private(set) var checking = false
    /// Nil: the computer hasn't said yet.
    private(set) var list: [ChatSummary]?
    private(set) var place: Place?
    /// The open chat; nil while it's on its way.
    private(set) var rows: [ChatRow]?
    /// The reply being written.
    private(set) var live: [MarkdownBlock] = []
    /// Said here, and not heard back yet.
    private(set) var pending: [Pending] = []
    private(set) var problem: String?
    var draft = "" { didSet { if problem != nil, !draft.isEmpty, draft != oldValue { problem = nil } } }
    var choices: Choices { didSet { if choices != oldValue { save() } } }

    @ObservationIgnored private var reader: ChatReader!
    /// What was being written in the other ones.
    @ObservationIgnored private var drafts: [UInt64: String] = [:]
    @ObservationIgnored private var openTitle: String?
    @ObservationIgnored private var starting: Int?
    @ObservationIgnored private var asked = 0
    /// Connected again: is the open chat still that one?
    @ObservationIgnored private var returning = false
    @ObservationIgnored private var watched = false

    init(_ session: SessionModel) {
        self.session = session
        folders = Folders(session)
        choices = Self.saved[session.opening.id] ?? Choices()
        reader = ChatReader { [weak self] in self?.heard($0) }
    }

    private static var saved: [String: Choices] {
        UserDefaults.standard.data(forKey: "chats").flatMap { try? JSONDecoder().decode([String: Choices].self, from: $0) } ?? [:]
    }
    private func save() {
        var all = Self.saved
        all[session.opening.id] = choices
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: "chats")
    }

    // MARK: What there is

    var ready: [ChatProvider] { providers?.filter(\.ready) ?? [] }
    /// Whom a new chat goes to: the one chosen here if it can be used, else one that can.
    var chosen: ChatProvider? { ready.first { $0.id == choices.agent } ?? ready.first }
    var current: ChatSummary? { if case .chat(let id) = place { list?.first { $0.id == id } } else { nil } }
    /// One that waits for an answer.
    var asking: ChatSummary? { list?.first(where: \.asking) }
    func provider(_ id: String) -> ChatProvider? { providers?.first { $0.id == id } }

    func mode(_ p: ChatProvider) -> String { choices.mode[p.id] ?? "default" }
    func model(_ p: ChatProvider) -> String { choices.model[p.id].flatMap { m in p.models?.contains { $0.value == m } == true ? m : nil } ?? p.models?.first?.value ?? "default" }
    /// Folders used here lately, for the next chat.
    var recent: [String] {
        var seen = Set<String>()
        return Array((list ?? []).sorted { $0.updated > $1.updated }.map(\.cwd).filter { $0 != "~" && seen.insert($0).inserted }.prefix(5))
    }

    // MARK: What the computer says

    func connected(_ welcome: Abilities) {
        guard welcome.owns("chats") else { return }
        online = true
        returning = true
        // (The list comes by itself.)
        checking = false
        if providers == nil && session.tools.sheet == .chats { check() }
    }

    func disconnected() {
        online = false
        checking = false
        starting = nil
        giveBack()
    }

    func got(_ json: String) { reader.say(.message(json)) }

    /// Something asked of the computer didn't work, and it says why.
    func failed(_ why: String) {
        guard !pending.isEmpty || starting != nil else { return }
        starting = nil
        giveBack()
        problem = why
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    /// What wasn't taken goes back to where it was written.
    private func giveBack() {
        guard !pending.isEmpty else { return }
        draft = (pending.map(\.text) + (draft.isEmpty ? [] : [draft])).joined(separator: "\n")
        pending = []
    }

    private func heard(_ m: ChatReader.Out) {
        switch m {
        case .shown(let id, let rows, let live):
            guard place == .chat(id) else { return }
            if let rows { self.rows = rows }
            if live != self.live { self.live = live }
        case .said(let id, let texts):
            guard place == .chat(id) else { return }
            for t in texts { if let at = pending.firstIndex(where: { $0.text == t }) { pending.remove(at: at) } }
        case .asked(let id):
            guard session.tools.sheet == .chats && place == .chat(id) else {
                let c = list?.first { $0.id == id }
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                UIAccessibility.post(notification: .announcement, argument: "\(c?.agent.short ?? "The agent") has a question: \(c?.title ?? "")")
                return
            }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .news(let news): on(news)
        }
    }

    private func on(_ news: ChatNews) {
        switch news {
        case .providers(let p):
            checking = false
            if p != providers { providers = p }
        case .list(let all):
            let before = current
            if all != list { list = all }
            guard case .chat(let id) = place else { returning = false; return }
            let now = current
            // The same chat still: their numbers start over when Glass does.
            if now == nil || (returning && openTitle != nil && now?.title != openTitle) {
                leave()
            } else if returning {
                open(id)
            } else {
                openTitle = now?.title
                if watched, before?.busy == true, now?.busy == false { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            }
            returning = false
        case .started(let id, let req):
            guard req != nil, req == starting else { return }
            starting = nil
            if place == .new { open(id) }
        case .limits(let id, let limits):
            if let at = providers?.firstIndex(where: { $0.id == id }) { providers?[at].limits = limits }
        case .resync:
            if case .chat(let id) = place { open(id) }
            send(["op": "list"])
        case .event, .history, .other: break
        }
    }

    // MARK: Around

    func check(again: Bool = false) {
        guard online, !checking else { return }
        checking = true
        send(["op": "providers", "refresh": again])
    }

    /// Its screen is up, or gone.
    func watch(_ on: Bool) {
        watched = on
        reader.say(.watched(on))
        if on, providers == nil { check() }
    }

    func open(_ id: UInt64) {
        if place != .chat(id) {
            keepDraft()
            (rows, live) = (nil, [])
            if place != .new { (pending, draft) = ([], drafts[id] ?? "") }
            problem = nil
            place = .chat(id)
        }
        let c = list?.first { $0.id == id }
        openTitle = c?.title
        reader.say(.open(id, c?.agent ?? chosen?.agent ?? .claude))
        if online { send(["op": "history", "id": id]) }
    }

    func new() {
        keepDraft()
        (rows, live, pending, draft, problem) = (nil, [], [], "", nil)
        reader.say(.open(nil, .claude))
        place = .new
        if chosen == nil { check() }
    }

    /// Back to the list.
    func leave() {
        keepDraft()
        (rows, live, pending, draft, problem, starting) = (nil, [], [], "", nil, nil)
        reader.say(.open(nil, .claude))
        place = nil
    }

    private func keepDraft() { if case .chat(let id) = place { drafts[id] = draft.isEmpty ? nil : draft } }

    // MARK: What the person says

    var canSend: Bool { online && starting == nil && (place == .new ? chosen != nil : current != nil) }

    func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !text.isEmpty else { return }
        problem = nil
        draft = ""
        pending.append(Pending(text: text))
        if case .chat(let id) = place {
            send(["op": "send", "id": id, "text": text])
        } else if let p = chosen {
            asked += 1
            starting = asked
            var m: [String: Any] = ["op": "start", "provider": p.id, "cwd": choices.folder, "mode": mode(p), "text": text, "req": asked]
            if p.models?.isEmpty == false { m["model"] = model(p) }
            send(m)
        }
    }

    func stop(_ id: UInt64) { send(["op": "interrupt", "id": id]) }
    func end(_ id: UInt64) {
        if place == .chat(id) { leave() }
        drafts[id] = nil
        list?.removeAll { $0.id == id }
        send(["op": "close", "id": id])
    }
    func configure(_ id: UInt64, mode: String? = nil, model: String? = nil) {
        var m: [String: Any] = ["op": "configure", "id": id]
        if let mode { m["mode"] = mode }
        if let model { m["model"] = model }
        send(m)
    }
    func answer(_ ask: ChatAsk, _ allow: Bool, answers: [String: String]? = nil, note: String? = nil) {
        guard case .chat(let id) = place else { return }
        var m: [String: Any] = ["op": "answer", "id": id, "request": ask.request, "allow": allow]
        if let answers { m["answers"] = answers }
        if let note, !note.isEmpty { m["note"] = note }
        send(m)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func send(_ m: [String: Any]) { session.control(m.merging(["t": "chats"]) { a, _ in a }) }
}

/// The computer's folders, to pick one a chat works in. (Its file browser's.)
@Observable
final class Folders {
    @ObservationIgnored private unowned let session: SessionModel
    /// By their path from the home folder.
    private(set) var inside: [String: [String]] = [:]
    private(set) var problems: [String: String] = [:]
    /// Numbers of its own, so the file browser's answers aren't taken for these.
    @ObservationIgnored private var asked = 700_000
    @ObservationIgnored private var asking: [Int: String] = [:]

    init(_ session: SessionModel) { self.session = session }

    var can: Bool { session.tools.welcome.owns("browse") }

    func look(_ path: String) {
        asked += 1
        asking[asked] = path
        problems[path] = nil
        session.control(["t": "filesList", "path": path, "req": asked])
    }

    func got(_ m: ToolMessage) {
        struct Listing: Decodable {
            struct Entry: Decodable { var name: String; var dir: Bool }
            var entries: [Entry]
            var error: String?
            var req: Int?
        }
        guard !asking.isEmpty, let l = m.read(Listing.self), let req = l.req, let path = asking.removeValue(forKey: req) else { return }
        if let error = l.error { problems[path] = error } else { inside[path] = l.entries.filter(\.dir).map(\.name) }
    }
}
