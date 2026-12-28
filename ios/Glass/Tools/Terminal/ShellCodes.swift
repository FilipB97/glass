import UIKit

/// What a terminal's keys send, as xterm does.
nonisolated enum ShellCodes {
    enum Special: Equatable, Sendable {
        case up, down, right, left, home, end, pageUp, pageDown, insert, delete
        case escape, tab, enter, backspace
        case function(Int)
    }

    struct Held: OptionSet, Sendable {
        let rawValue: Int
        static let shift = Held(rawValue: 1), option = Held(rawValue: 2), control = Held(rawValue: 4)
    }

    /// `arrows`: the program asked for them the other way (vim and other full-screen ones do).
    static func code(_ key: Special, _ held: Held = [], arrows: Bool = false) -> String {
        let with = held.rawValue + 1
        func letter(_ c: String) -> String { with > 1 ? "\u{1b}[1;\(with)\(c)" : arrows ? "\u{1b}O\(c)" : "\u{1b}[\(c)" }
        func number(_ n: Int) -> String { with > 1 ? "\u{1b}[\(n);\(with)~" : "\u{1b}[\(n)~" }
        let meta = held.contains(.option) ? "\u{1b}" : ""
        switch key {
        case .up: return letter("A")
        case .down: return letter("B")
        // A word at a time, as Mac terminals do.
        case .right: return held == .option ? "\u{1b}f" : letter("C")
        case .left: return held == .option ? "\u{1b}b" : letter("D")
        case .home: return letter("H")
        case .end: return letter("F")
        case .insert: return number(2)
        case .delete: return number(3)
        case .pageUp: return number(5)
        case .pageDown: return number(6)
        case .escape: return meta + "\u{1b}"
        case .tab: return held.contains(.shift) ? "\u{1b}[Z" : meta + "\t"
        case .enter: return meta + "\r"
        case .backspace: return meta + (held.contains(.control) ? "\u{8}" : "\u{7f}")
        case .function(let n):
            guard (1...12).contains(n) else { return "" }
            if n <= 4 {
                let c = ["P", "Q", "R", "S"][n - 1]
                return with > 1 ? "\u{1b}[1;\(with)\(c)" : "\u{1b}O\(c)"
            }
            return number([15, 17, 18, 19, 20, 21, 23, 24][n - 5])
        }
    }

    /// A character with Control held; nil: there's no such thing.
    static func control(_ c: Character) -> String? {
        guard let a = c.lowercased().first?.asciiValue else { return nil }
        let code: UInt8? = switch a {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): a - 0x60
        case UInt8(ascii: " "), UInt8(ascii: "@"), UInt8(ascii: "2"): 0
        case UInt8(ascii: "["), UInt8(ascii: "3"): 0x1b
        case UInt8(ascii: "\\"), UInt8(ascii: "4"), UInt8(ascii: "|"): 0x1c
        case UInt8(ascii: "]"), UInt8(ascii: "5"): 0x1d
        case UInt8(ascii: "^"), UInt8(ascii: "6"): 0x1e
        case UInt8(ascii: "_"), UInt8(ascii: "7"), UInt8(ascii: "/"), UInt8(ascii: "-"): 0x1f
        case UInt8(ascii: "?"), UInt8(ascii: "8"): 0x7f
        default: nil
        }
        return code.map { String(UnicodeScalar($0)) }
    }

    /// Text that was typed, with what's held in the key row.
    static func typed(_ text: String, _ held: Held = []) -> String {
        let text = text.replacing("\r\n", with: "\r").replacing("\n", with: "\r")
        guard let first = text.first, !held.isEmpty else { return text }
        let start = held.contains(.control) ? control(first) ?? String(first) : String(first)
        return (held.contains(.option) ? "\u{1b}" : "") + start + text.dropFirst()
    }

    /// Pasted text. A program that asked (`brackets`) is told where it starts and ends, so a
    /// shell doesn't run its lines; nothing in the text can pretend to be that end.
    static func pasted(_ text: String, brackets: Bool) -> String {
        let text = text.replacing("\r\n", with: "\r").replacing("\n", with: "\r")
        return brackets ? "\u{1b}[200~" + text.replacing("\u{1b}", with: "") + "\u{1b}[201~" : text
    }

    /// A hardware key that writes nothing.
    static func special(_ usage: UIKeyboardHIDUsage) -> Special? {
        switch usage {
        case .keyboardUpArrow: .up
        case .keyboardDownArrow: .down
        case .keyboardLeftArrow: .left
        case .keyboardRightArrow: .right
        case .keyboardHome: .home
        case .keyboardEnd: .end
        case .keyboardPageUp: .pageUp
        case .keyboardPageDown: .pageDown
        case .keyboardInsert: .insert
        case .keyboardDeleteForward: .delete
        case .keyboardEscape: .escape
        case .keyboardTab: .tab
        case .keyboardReturnOrEnter, .keypadEnter: .enter
        case .keyboardDeleteOrBackspace: .backspace
        default: (0x3A...0x45).contains(usage.rawValue) ? .function(usage.rawValue - 0x39) : nil
        }
    }
}
