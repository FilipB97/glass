import Foundation

/// A line of an open chat.
nonisolated struct ChatRow: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case you(String)
        case reply([MarkdownBlock], String)
        /// What it did between two things it said.
        case steps([ChatStep])
        case ask(ChatAsk)
        case note(String)
        case problem(String)
    }
    let id: Int
    var kind: Kind
}

/// What an agent does or wants to do, a part of it.
nonisolated struct ChatPart: Equatable, Sendable {
    var title = ""
    var text = ""
    /// Put in or taken out; nil: neither.
    var added: Bool?
}

nonisolated struct ChatStep: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable { case running, done, failed }
    let id: Int
    let tool: String
    let name: String
    let summary: String
    let parts: [ChatPart]
    var state = State.running
    var output = ""

    var icon: String {
        switch name {
        case "Bash", "Shell": "terminal"
        case "Read": "doc.text"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "WebFetch", "WebSearch", "Web search": "globe"
        case "Task", "Agent": "arrow.triangle.branch"
        case "TodoWrite": "checklist"
        default: name.localizedStandardContains("glass") ? "display" : "wrench.and.screwdriver"
        }
    }
    /// `mcp__glass__click` is "glass: click".
    var title: String { Self.title(name) }
    static func title(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        let parts = name.dropFirst(5).components(separatedBy: "__")
        guard parts.count > 1 else { return name }
        return "\(parts[0]): \(parts.dropFirst().joined(separator: " ").replacing("_", with: " "))"
    }
}

nonisolated struct ChatAsk: Equatable, Sendable {
    struct Question: Equatable, Sendable {
        let text: String
        let options: [(label: String, about: String)]
        let several: Bool
        static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.several == b.several && a.options.map(\.label) == b.options.map(\.label) }
    }
    let request: String
    let name: String
    let title: String
    let parts: [ChatPart]
    /// Not something to allow, but to answer.
    let questions: [Question]
    /// A plan to agree to.
    let plan: [MarkdownBlock]
    /// Nil: still open.
    var verdict: String?
}

/// An open chat, made of its events as they come.
nonisolated struct ChatLog: Sendable {
    private(set) var rows: [ChatRow] = []
    /// The reply being written.
    private(set) var live = ""
    /// Rows changed since they were last taken.
    var changed = true
    /// The last kept event in here.
    private(set) var last = 0
    var reader = MarkdownReader()

    /// Adds an event, unless it's in here already: one can come with the history too. True: added.
    @discardableResult
    mutating func add(_ e: ChatEvent, _ agent: CodingAgent) -> Bool {
        if let n = e.n {
            guard n > last else { return false }
            last = n
            changed = true
        }
        switch e.kind {
        case "user": put(.you(e.text))
        case "delta": live += e.text
        case "text":
            live = ""
            put(.reply(reader.blocks(e.text), e.text))
        case "tool":
            live = ""
            let step = ChatStep(id: last, tool: e.tool ?? "", name: e.name, summary: e.summary, parts: Self.describe(e))
            if case .steps(let before)? = rows.last?.kind {
                rows[rows.count - 1].kind = .steps(before + [step])
            } else {
                put(.steps([step]))
            }
        case "toolResult":
            change({ $0.tool == e.tool }) { s in
                s.state = e.error.bool ? .failed : .done
                s.output = e.text
            }
        case "ask":
            let questions = (e.input["questions"].array ?? []).map { q in
                ChatAsk.Question(
                    text: q["question"].string ?? "",
                    options: (q["options"].array ?? []).compactMap { o in o["label"].string.map { ($0, o["description"].string ?? "") } },
                    several: q["multiSelect"].bool
                )
            }
            let plan = e.name == "ExitPlanMode" ? e.input["plan"].string : nil
            put(.ask(ChatAsk(request: e.request, name: e.name, title: e.title ?? "", parts: Self.describe(e), questions: questions, plan: plan.map { reader.blocks($0) } ?? [])))
        case "answered":
            settle(e.cancelled ? "Withdrawn" : e.allow ? "Allowed" : "Denied") { $0 == e.request }
        case "result":
            live = ""
            change({ $0.state == .running }) { $0.state = .done }
            settle("Withdrawn") { _ in true }
            if !e.ok {
                let why = e.error.string ?? ""
                put(why.isEmpty || why == "Interrupted" ? .note("Stopped") : .problem(why))
            } else if let ms = e.ms, ms >= 10_000 {
                put(.note("Worked for \(Duration.seconds((ms / 1000).rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))"))
            }
        case "config":
            let what = e.mode.map { "Permissions: \(agent.mode($0).name)" } ?? "Model: \(e.model ?? "")"
            put(.note(e.next ? "\(what), from your next message" : what))
        case "init":
            if e.glass == "off" { put(.problem("\(agent.short) can’t see or use this computer’s screen in this chat: Glass’s tools didn’t start.")) }
        case "note": put(.note(e.text))
        case "error":
            live = ""
            change({ $0.state == .running }) { $0.state = .failed }
            settle("Withdrawn") { _ in true }
            put(.problem(e.text))
        default: break
        }
        return true
    }

    private mutating func put(_ kind: ChatRow.Kind) { rows.append(ChatRow(id: last, kind: kind)) }

    private mutating func change(_ which: (ChatStep) -> Bool, _ how: (inout ChatStep) -> Void) {
        for i in rows.indices {
            guard case .steps(var steps) = rows[i].kind, steps.contains(where: which) else { continue }
            for j in steps.indices where which(steps[j]) { how(&steps[j]) }
            rows[i].kind = .steps(steps)
        }
    }

    private mutating func settle(_ verdict: String, _ which: (String) -> Bool) {
        for i in rows.indices {
            guard case .ask(var a) = rows[i].kind, a.verdict == nil, which(a.request) else { continue }
            a.verdict = verdict
            rows[i].kind = .ask(a)
        }
    }

    /// What an agent does or wants to do, in full: the command, or the edit.
    static func describe(_ e: ChatEvent) -> [ChatPart] {
        let i = e.input
        if let changes = i["changes"].array {
            guard !changes.isEmpty else { return e.summary.isEmpty ? [] : [ChatPart(title: e.summary)] }
            return changes.map { c in
                let kind = c["kind"]["type"].string
                let path = c["path"].string ?? ""
                return ChatPart(title: kind == "add" ? "New: \(path)" : kind == "delete" ? "Delete: \(path)" : path, text: c["diff"].string ?? "", added: kind == "add" ? true : kind == "delete" ? false : nil)
            }
        }
        if let detail = e.detail, !detail.isEmpty { return [ChatPart(text: detail)] }
        switch e.name {
        case "Bash", "Shell": if let c = i["command"].string { return [ChatPart(title: "Command", text: c)] }
        case "Edit", "MultiEdit":
            guard i["file_path"].string != nil else { break }
            var out: [ChatPart] = []
            for edit in (i["edits"].array ?? [i]).prefix(5) {
                if let old = edit["old_string"].string, !old.isEmpty { out.append(ChatPart(title: "Take out", text: old, added: false)) }
                if let new = edit["new_string"].string, !new.isEmpty { out.append(ChatPart(title: "Put in", text: new, added: true)) }
            }
            return [ChatPart(title: e.summary)] + out
        case "Write": if i["file_path"].string != nil { return [ChatPart(title: e.summary, text: i["content"].string ?? "", added: true)] }
        case "ExitPlanMode", "AskUserQuestion": return []
        default: break
        }
        return e.summary.isEmpty ? [] : [ChatPart(title: e.summary)]
    }
}

/// Reads what comes about chats, in order and off the main thread: a long one is megabytes,
/// and a reply comes in hundreds of pieces.
nonisolated final class ChatReader: Sendable {
    enum In: Sendable {
        case message(String)
        case open(UInt64?, CodingAgent)
        /// Someone's looking at it.
        case watched(Bool)
        case show
    }
    enum Out: Sendable {
        case news(ChatNews)
        /// The open chat; without its rows if they're as they were.
        case shown(UInt64, rows: [ChatRow]?, live: [MarkdownBlock])
        case said(UInt64, [String])
        case asked(UInt64)
    }
    /// As often as a reply is shown growing.
    private static let every = Duration.milliseconds(60)

    private let input: AsyncStream<In>.Continuation

    init(_ out: @escaping @MainActor @Sendable (Out) -> Void) {
        let (stream, input) = AsyncStream.makeStream(of: In.self)
        self.input = input
        Task.detached(priority: .userInitiated) {
            var log = ChatLog(), open: UInt64?, agent = CodingAgent.claude
            /// What came while its history was on its way.
            var waiting: [ChatEvent]?
            var watched = false, coming = false
            func show() {
                guard watched, !coming, waiting == nil else { return }
                coming = true
                Task {
                    try? await Task.sleep(for: Self.every)
                    input.yield(.show)
                }
            }
            for await m in stream {
                switch m {
                case .open(let id, let whose):
                    (log, open, agent, waiting) = (ChatLog(), id, whose, [])
                case .watched(let on):
                    watched = on
                    show()
                case .show:
                    coming = false
                    guard let open, waiting == nil else { continue }
                    let rows = log.changed ? log.rows : nil
                    log.changed = false
                    await out(.shown(open, rows: rows, live: log.live.isEmpty ? [] : log.reader.blocks(log.live)))
                case .message(let json):
                    guard let news = try? JSONDecoder().decode(ChatNews.self, from: Data(json.utf8)) else { continue }
                    switch news {
                    case .event(let id, let e):
                        if e.kind == "ask" { await out(.asked(id)) }
                        guard id == open else { continue }
                        if waiting != nil { waiting?.append(e); continue }
                        if log.add(e, agent), e.kind == "user" { await out(.said(id, [e.text])) }
                        show()
                    case .history(let id, let events):
                        guard id == open else { continue }
                        var fresh = ChatLog()
                        for e in events + (waiting ?? []) { fresh.add(e, agent) }
                        (log, waiting) = (fresh, nil)
                        await out(.said(id, (events).filter { $0.kind == "user" }.map(\.text)))
                        // At once: someone's waiting for it.
                        if watched {
                            log.changed = false
                            await out(.shown(id, rows: log.rows, live: log.live.isEmpty ? [] : log.reader.blocks(log.live)))
                        }
                    default: await out(.news(news))
                    }
                }
            }
        }
    }

    deinit { input.finish() }

    func say(_ m: In) { input.yield(m) }
}
