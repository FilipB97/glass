import Foundation

/// How a real keyboard's keys go to one computer (`web/keyboard-profile.js`).
nonisolated struct KeyProfile: Codable, Equatable, Sendable {
    enum Swap: String, Codable, Sendable {
        case none
        /// ⌘ and Control trade places: a PC keyboard on a Mac, a Mac keyboard on a PC.
        case control
        /// ⌘ and ⌥ do: a Mac's and a PC's have them the other way around.
        case option
    }
    var swap = Swap.none
    /// On a Mac: Control and one of the keys iPadOS keeps for itself (⌘Tab, ⌘Space, ⌘H) go as ⌘.
    var standsIn = false

    private static var saved: UserDefaults { .standard }

    /// The one for a computer, or the last one chosen for its kind.
    static func of(_ computer: String, _ os: String) -> KeyProfile { read("keyboard.\(computer)") ?? read("keyboards.\(os)") ?? KeyProfile() }
    func keep(_ computer: String, _ os: String) {
        for key in ["keyboard.\(computer)", "keyboards.\(os)"] { Self.saved.set(try? JSONEncoder().encode(self), forKey: key) }
    }
    private static func read(_ key: String) -> KeyProfile? { saved.data(forKey: key).flatMap { try? JSONDecoder().decode(KeyProfile.self, from: $0) } }
}

/// Turns the keys that go down and up here into the ones that do over there.
nonisolated struct KeyMap: Sendable {
    struct Stroke: Equatable, Sendable {
        var key: Int32
        var down: Bool
        init(_ key: Int32, _ down: Bool) { (self.key, self.down) = (key, down) }
    }

    var profile = KeyProfile()
    var mac = false
    /// What's down here, and as what over there; nil: a Control that ⌘ stands in for.
    private var held: [(raw: Int32, sent: Int32?)] = []

    private static let swaps: [KeyProfile.Swap: [Int32: Int32]] = [
        .control: [Key.command: Key.control, Key.rightCommand: Key.rightControl, Key.control: Key.command, Key.rightControl: Key.rightCommand],
        .option: [Key.command: Key.option, Key.rightCommand: Key.rightOption, Key.option: Key.command, Key.rightOption: Key.rightCommand],
    ]

    /// The keys down over there, in the order they were pressed.
    var down: [Int32] { held.compactMap(\.sent) + (standing ? [Key.command] : []) }
    private var standing: Bool { held.contains { $0.sent == nil } }
    private func holds(_ keys: [Int32]) -> Bool { down.contains(where: keys.contains) }

    private func keptByIPad(_ key: Int32) -> Bool {
        let shift = holds([Key.shift, Key.rightShift])
        return key == Key.tab || key == Key.space || (key == Key.letter("h") && !shift) || (shift && [3, 4, 5].map(Key.digit).contains(key))
    }

    mutating func press(_ raw: Int32) -> [Stroke] {
        let key = Self.swaps[profile.swap]?[raw] ?? raw
        var out: [Stroke] = []
        if mac, profile.standsIn, !standing, holds([Key.control, Key.rightControl]), !holds([Key.command, Key.rightCommand]), keptByIPad(key) {
            for i in held.indices { if let sent = held[i].sent, sent == Key.control || sent == Key.rightControl {
                out.append(Stroke(sent, false))
                held[i].sent = nil
            } }
            out.append(Stroke(Key.command, true))
        }
        held.append((raw, key))
        out.append(Stroke(key, true))
        return out
    }

    mutating func release(_ raw: Int32) -> [Stroke] {
        guard let i = held.firstIndex(where: { $0.raw == raw }) else { return [] }
        if let sent = held.remove(at: i).sent { return [Stroke(sent, false)] }
        // The other Control may still be down.
        return standing ? [] : [Stroke(Key.command, false)]
    }

    mutating func releaseAll() -> [Stroke] {
        defer { held = [] }
        return down.map { Stroke($0, false) }
    }
}
