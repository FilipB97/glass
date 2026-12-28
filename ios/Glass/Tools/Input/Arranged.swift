import Foundation

/// What someone made of a list that comes with the app: its order, and what they don't want.
/// Things a later version adds come at the end.
nonisolated struct Arranged: Codable, Equatable, Sendable {
    var shown: [String] = []
    var hidden: [String] = []

    /// All there is now, as they arranged it.
    func split(_ all: [String]) -> (shown: [String], hidden: [String]) {
        let known = Set(shown + hidden)
        return (shown.filter(all.contains) + all.filter { !known.contains($0) }, hidden.filter(all.contains))
    }
}

/// A shortcut someone made themselves.
nonisolated struct OwnShortcut: Codable, Equatable, Identifiable, Sendable {
    var id = UUID().uuidString
    var name = ""
    /// Modifiers first.
    var keys: [Int32] = []

    static let most = 24

    func shortcut(_ os: String) -> Shortcut {
        let written = KeyNames.written(keys, os)
        return Shortcut(name: name.isEmpty ? written : name, icon: "keyboard", written: written, keys: keys, own: id)
    }
}

/// Shortcuts are about a kind of computer: a Mac's do nothing on a PC.
nonisolated struct ShortcutSet: Codable, Equatable, Sendable {
    var order = Arranged()
    var own: [OwnShortcut] = []

    func split(_ os: String) -> (shown: [Shortcut], hidden: [Shortcut]) {
        let all = Shortcut.all(os) + own.map { $0.shortcut(os) }
        let by = Dictionary(all.map { ($0.id, $0) }) { a, _ in a }
        let ids = order.split(all.map(\.id))
        return (ids.shown.compactMap { by[$0] }, ids.hidden.compactMap { by[$0] })
    }
}

/// The keys there can be above the on-screen keyboard.
nonisolated enum RowKey: String, CaseIterable, Identifiable, Sendable {
    case escape, tab, control, option, command, shift, left, up, down, right, delete, home, end, pageUp, pageDown, functions
    var id: String { rawValue }

    func name(_ os: String) -> String {
        switch self {
        case .escape: "Escape"
        case .tab: "Tab"
        case .control: "Control"
        case .option: os == "macos" ? "Option" : "Alt"
        case .command: os == "macos" ? "Command" : os == "windows" ? "Windows key" : "Super"
        case .shift: "Shift"
        case .left: "Left"
        case .up: "Up"
        case .down: "Down"
        case .right: "Right"
        case .delete: "Delete forward"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        case .functions: "F1 to F12"
        }
    }

    /// What's on the key.
    func cap(_ os: String) -> String {
        switch self {
        case .escape: "esc"
        case .tab: "tab"
        case .control: os == "macos" ? "⌃" : "ctrl"
        case .option: os == "macos" ? "⌥" : "alt"
        case .command: os == "macos" ? "⌘" : os == "windows" ? "⊞" : "super"
        case .shift: "⇧"
        case .left: "←"
        case .up: "↑"
        case .down: "↓"
        case .right: "→"
        case .delete: "del"
        case .home: "home"
        case .end: "end"
        case .pageUp: "pg↑"
        case .pageDown: "pg↓"
        case .functions: "F1"
        }
    }
}

/// Keys by name, to pick from and to write shortcuts with.
nonisolated enum KeyNames {
    struct Group: Identifiable, Sendable {
        var name: String
        var keys: [(name: String, key: Int32)]
        var id: String { name }
    }

    static let modifiers = [Key.control, Key.option, Key.shift, Key.command]
    private static let rightOnes: [Int32: Int32] = [Key.rightControl: Key.control, Key.rightOption: Key.option, Key.rightShift: Key.shift, Key.rightCommand: Key.command]
    /// The left one of a pair: a shortcut doesn't care which.
    static func left(_ key: Int32) -> Int32 { rightOnes[key] ?? key }

    static let groups: [Group] = [
        Group(name: "Letters", keys: "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { (String($0), Key.letter(Character($0.lowercased()))) }),
        Group(name: "Numbers", keys: (0...9).map { (String($0), Key.digit($0)) }),
        Group(name: "Editing and moving", keys: [
            ("Space", Key.space), ("Return", Key.enter), ("Tab", Key.tab), ("Escape", Key.escape), ("Backspace", Key.backspace), ("Delete forward", Key.delete),
            ("Left", Key.left), ("Right", Key.right), ("Up", Key.up), ("Down", Key.down), ("Home", Key.home), ("End", Key.end), ("Page up", Key.pageUp), ("Page down", Key.pageDown),
        ]),
        Group(name: "Function keys", keys: Key.function.enumerated().map { ("F\($0 + 1)", $1) }),
        Group(name: "Symbols", keys: [
            ("-", 0x1B), ("=", 0x18), ("[", 0x21), ("]", 0x1E), ("\\", 0x2A), (";", 0x29), ("'", 0x27), (",", 0x2B), (".", 0x2F), ("/", 0x2C), ("`", 0x32),
        ]),
    ]
    private static let names = Dictionary(groups.flatMap(\.keys).map { ($0.key, $0.name) }) { a, _ in a }
    private static let signs: [Int32: String] = [
        Key.tab: "⇥", Key.enter: "↩", Key.escape: "⎋", Key.backspace: "⌫", Key.delete: "⌦", Key.left: "←", Key.right: "→", Key.up: "↑", Key.down: "↓",
        Key.home: "↖", Key.end: "↘", Key.pageUp: "⇞", Key.pageDown: "⇟",
    ]
    private static let plain: [Int32: String] = [Key.escape: "Esc", Key.enter: "Enter", Key.delete: "Del", Key.left: "←", Key.right: "→", Key.up: "↑", Key.down: "↓"]

    /// Nil: no name to show, so it can't be in a shortcut.
    static func name(_ key: Int32) -> String? { names[key] }

    static func cap(_ key: Int32, _ os: String) -> String {
        switch key {
        case Key.control: os == "macos" ? "⌃" : "Ctrl"
        case Key.option: os == "macos" ? "⌥" : "Alt"
        case Key.shift: "⇧"
        case Key.command: os == "macos" ? "⌘" : os == "windows" ? "⊞" : "Super"
        default: (os == "macos" ? signs[key] : plain[key]) ?? names[key] ?? "?"
        }
    }

    /// As the computer's own menus write it.
    static func written(_ keys: [Int32], _ os: String) -> String {
        keys.map { cap($0, os) }.joined(separator: os == "macos" ? "" : " ")
    }

    /// Modifiers as menus have them, then the key.
    static func inOrder(_ held: some Collection<Int32>, _ key: Int32?) -> [Int32] {
        let left = Set(held.map(left))
        return modifiers.filter(left.contains) + (key.map { [$0] } ?? [])
    }
}
