import Foundation

// What the computer says about chats with coding agents. (`ServerChat` in chats.rs.)

/// JSON as it came: a tool's input has whatever fields the tool has.
nonisolated enum JSON: Decodable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSON]), object([String: JSON])

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSON].self)) }
    }

    subscript(_ key: String) -> JSON { if case .object(let o) = self { o[key] ?? .null } else { .null } }
    var string: String? { if case .string(let s) = self { s } else { nil } }
    var array: [JSON]? { if case .array(let a) = self { a } else { nil } }
    var bool: Bool { self == .bool(true) }
}

/// Something that happened in a chat.
nonisolated struct ChatEvent: Decodable, Sendable {
    /// Its number; a reply's pieces have none.
    var n: Int?
    var kind = ""
    var text = ""
    var tool: String?
    var name = ""
    var summary = ""
    var title: String?
    var detail: String?
    var input = JSON.null
    var request = ""
    var allow = false
    var cancelled = false
    var ok = false
    /// A step failed, or why a turn did.
    var error = JSON.null
    var ms: Double?
    var mode: String?
    var model: String?
    var next = false
    var glass: String?

    private enum Keys: String, CodingKey { case n, kind, text, tool, name, summary, title, detail, input, request, allow, cancelled, ok, error, ms, mode, model, next, glass }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func get<T: Decodable>(_ k: Keys) -> T? { try? c.decodeIfPresent(T.self, forKey: k) }
        n = get(.n); kind = get(.kind) ?? ""; text = get(.text) ?? ""; tool = get(.tool); name = get(.name) ?? ""
        guard kind != "delta" else { return }
        summary = get(.summary) ?? ""; title = get(.title); detail = get(.detail); input = get(.input) ?? .null; request = get(.request) ?? ""
        allow = get(.allow) ?? false; cancelled = get(.cancelled) ?? false; ok = get(.ok) ?? false; error = get(.error) ?? .null; ms = get(.ms)
        mode = get(.mode); model = get(.model); next = get(.next) ?? false; glass = get(.glass)
    }
}

nonisolated struct ChatSummary: Decodable, Identifiable, Equatable, Sendable {
    let id: UInt64
    let provider: String
    let title: String
    let cwd: String
    var model: String?
    let mode: String
    let state: String
    let updated: Double

    var agent: CodingAgent { CodingAgent(provider) }
    var busy: Bool { state == "working" || state == "asking" }
    var asking: Bool { state == "asking" }
    var when: Date { Date(timeIntervalSince1970: updated / 1000) }
}

nonisolated struct ChatProvider: Decodable, Identifiable, Equatable, Sendable {
    struct Model: Decodable, Equatable, Hashable, Sendable {
        let value: String
        let name: String
        var description: String?
        /// Without what the list it's from says about it.
        var short: String { name.replacing(/\ \((recommended|default)\)$/.ignoresCase(), with: "") }
    }
    struct Limit: Decodable, Equatable, Sendable {
        let name: String
        let used: Double
    }
    let id: String
    let installed: Bool
    let signedIn: Bool
    var version: String?
    var account: String?
    var plan: String?
    var error: String?
    var models: [Model]?
    var limits: [Limit]?

    var agent: CodingAgent { CodingAgent(id) }
    var ready: Bool { installed && signedIn }
}

/// The agents Glass knows.
nonisolated enum CodingAgent: String, Sendable {
    case claude, codex
    init(_ id: String) { self = id == "codex" ? .codex : .claude }

    var short: String { self == .claude ? "Claude" : "Codex" }
    var name: String { self == .claude ? "Claude Code" : "Codex" }
    var signIn: String { self == .claude ? "claude auth login" : "codex login" }
    var mark: String { self == .claude ? "ClaudeMark" : "CodexMark" }

    struct Mode: Identifiable, Sendable {
        let id: String, name: String, about: String, icon: String
    }
    /// What it may do without asking. The same choices, in what they mean to each.
    var modes: [Mode] {
        let codex = self == .codex
        return [
            Mode(id: "default", name: "Ask", about: "Asks before acting", icon: "hand.raised"),
            Mode(id: "auto", name: "Auto", about: codex ? "Codex reviews risky steps itself" : "Asks only when it’s risky", icon: "wand.and.sparkles"),
            Mode(id: "acceptEdits", name: codex ? "Work in Folder" : "Accept Edits", about: codex ? "Works in the folder, asks for the rest" : "Edits files, asks for the rest", icon: "pencil"),
            Mode(id: "plan", name: codex ? "Read Only" : "Plan", about: codex ? "Changes nothing" : "Plans first, changes nothing", icon: "list.bullet.clipboard"),
            Mode(id: "bypassPermissions", name: "Full Access", about: "Never asks", icon: "lock.open"),
        ]
    }
    func mode(_ id: String) -> Mode { modes.first { $0.id == id } ?? Mode(id: id, name: id, about: "", icon: "hand.raised") }
}

nonisolated enum ChatNews: Decodable, Sendable {
    case providers([ChatProvider])
    case list([ChatSummary])
    case started(UInt64, Int?)
    case event(UInt64, ChatEvent)
    case history(UInt64, [ChatEvent])
    case limits(String, [ChatProvider.Limit])
    case resync
    /// From a newer computer.
    case other

    private enum Keys: String, CodingKey { case op, providers, chats, id, req, event, events, provider, limits }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .op) {
        case "providers": self = .providers(try c.decode([ChatProvider].self, forKey: .providers))
        case "list": self = .list(try c.decode([ChatSummary].self, forKey: .chats))
        case "started": self = .started(try c.decode(UInt64.self, forKey: .id), try? c.decodeIfPresent(Int.self, forKey: .req))
        case "event": self = .event(try c.decode(UInt64.self, forKey: .id), try c.decode(ChatEvent.self, forKey: .event))
        case "history": self = .history(try c.decode(UInt64.self, forKey: .id), try c.decode([ChatEvent].self, forKey: .events))
        case "limits": self = .limits((try? c.decodeIfPresent(String.self, forKey: .provider)) ?? "claude", try c.decode([ChatProvider.Limit].self, forKey: .limits))
        case "resync": self = .resync
        default: self = .other
        }
    }
}
