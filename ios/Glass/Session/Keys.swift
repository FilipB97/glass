import UIKit

/// Keys as they go on the wire: macOS virtual keycodes, by where they are on the keyboard (`web/keymap.js`).
nonisolated enum Key {
    static let command: Int32 = 0x37, shift: Int32 = 0x38, option: Int32 = 0x3A, control: Int32 = 0x3B
    static let rightCommand: Int32 = 0x36, rightShift: Int32 = 0x3C, rightOption: Int32 = 0x3D, rightControl: Int32 = 0x3E
    static let enter: Int32 = 0x24, tab: Int32 = 0x30, space: Int32 = 0x31, backspace: Int32 = 0x33, escape: Int32 = 0x35, delete: Int32 = 0x75
    static let left: Int32 = 0x7B, right: Int32 = 0x7C, down: Int32 = 0x7D, up: Int32 = 0x7E
    static let home: Int32 = 0x73, end: Int32 = 0x77, pageUp: Int32 = 0x74, pageDown: Int32 = 0x79

    private static let letters: [Int32] = [
        0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E,
        0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06,
    ]
    private static let digits: [Int32] = [0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19]
    static let function: [Int32] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]

    static func letter(_ c: Character) -> Int32 { letters[Int(c.asciiValue! - Character("a").asciiValue!)] }
    static func digit(_ n: Int) -> Int32 { digits[n] }

    /// A hardware key's code on the wire; nil for ones that are this device's own.
    static func of(_ usage: UIKeyboardHIDUsage) -> Int32? {
        let raw = usage.rawValue
        switch raw {
        case 0x04...0x1D: return letters[raw - 0x04]
        case 0x1E...0x26: return digits[raw - 0x1D]
        case 0x27: return digits[0]
        case 0x3A...0x45: return function[raw - 0x3A]
        // The numbers at the side, 1 to 9.
        case 0x59...0x61: return [0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C][raw - 0x59]
        default: return others[raw]
        }
    }

    private static let others: [Int: Int32] = [
        0x28: enter, 0x29: escape, 0x2A: backspace, 0x2B: tab, 0x2C: space,
        0x2D: 0x1B, 0x2E: 0x18, 0x2F: 0x21, 0x30: 0x1E, 0x31: 0x2A, 0x32: 0x2A, 0x33: 0x29, 0x34: 0x27, 0x35: 0x32,
        0x36: 0x2B, 0x37: 0x2F, 0x38: 0x2C, 0x39: 0x39, 0x64: 0x0A,
        0x49: 0x72, 0x4A: home, 0x4B: pageUp, 0x4C: delete, 0x4D: end, 0x4E: pageDown,
        0x4F: right, 0x50: left, 0x51: down, 0x52: up,
        0x54: 0x4B, 0x55: 0x43, 0x56: 0x4E, 0x57: 0x45, 0x58: 0x4C, 0x62: 0x52, 0x63: 0x41, 0x67: 0x51,
        0xE0: control, 0xE1: shift, 0xE2: option, 0xE3: command, 0xE4: 0x3E, 0xE5: 0x3C, 0xE6: 0x3D, 0xE7: 0x36,
    ]
}

/// Something the computer does at a press of a few keys.
nonisolated struct Shortcut: Identifiable, Sendable {
    var name: String
    var icon: String
    /// As the computer's own menus write them.
    var written: String
    /// Empty: Ctrl+Alt+Del, which Windows only takes from its own.
    var keys: [Int32]
    /// One they made themselves (`OwnShortcut.id`).
    var own: String?
    var id: String { own ?? name }

    /// What three fingers do. Left brings in what's to the right, as if it were pushed along.
    static func swipe(_ to: Swipe, _ os: String) -> [Int32] {
        switch (os, to) {
        case ("macos", .up): [Key.control, Key.up]
        case ("macos", .down): [Key.control, Key.down]
        case ("macos", .left): [Key.control, Key.right]
        case ("macos", .right): [Key.control, Key.left]
        case ("windows", .up): [Key.command, Key.tab]
        case ("windows", .down): [Key.command, Key.letter("d")]
        case ("windows", .left): [Key.control, Key.command, Key.right]
        case ("windows", .right): [Key.control, Key.command, Key.left]
        case (_, .up), (_, .down): [Key.command]
        case (_, .left): [Key.command, Key.pageDown]
        case (_, .right): [Key.command, Key.pageUp]
        }
    }

    static func all(_ os: String) -> [Shortcut] {
        func l(_ c: Character) -> Int32 { Key.letter(c) }
        let (cmd, opt, ctl, sft) = (Key.command, Key.option, Key.control, Key.shift)
        switch os {
        case "macos": return [
            Shortcut(name: "Mission Control", icon: "rectangle.3.group", written: "⌃↑", keys: [ctl, Key.up]),
            Shortcut(name: "Spotlight", icon: "magnifyingglass", written: "⌘Space", keys: [cmd, Key.space]),
            Shortcut(name: "Last app", icon: "arrow.left.arrow.right", written: "⌘⇥", keys: [cmd, Key.tab]),
            Shortcut(name: "Copy", icon: "doc.on.doc", written: "⌘C", keys: [cmd, l("c")]),
            Shortcut(name: "Undo", icon: "arrow.uturn.backward", written: "⌘Z", keys: [cmd, l("z")]),
            Shortcut(name: "Redo", icon: "arrow.uturn.forward", written: "⌘⇧Z", keys: [cmd, sft, l("z")]),
            Shortcut(name: "Space left", icon: "arrow.left.square", written: "⌃←", keys: [ctl, Key.left]),
            Shortcut(name: "Space right", icon: "arrow.right.square", written: "⌃→", keys: [ctl, Key.right]),
            Shortcut(name: "Close window", icon: "xmark.square", written: "⌘W", keys: [cmd, l("w")]),
            Shortcut(name: "Hide app", icon: "eye.slash", written: "⌘H", keys: [cmd, l("h")]),
            Shortcut(name: "Quit app", icon: "power", written: "⌘Q", keys: [cmd, l("q")]),
            Shortcut(name: "Screenshot", icon: "camera.viewfinder", written: "⌘⇧4", keys: [cmd, sft, Key.digit(4)]),
            Shortcut(name: "Force quit", icon: "exclamationmark.octagon", written: "⌘⌥⎋", keys: [cmd, opt, Key.escape]),
            Shortcut(name: "Lock screen", icon: "lock", written: "⌃⌘Q", keys: [ctl, cmd, l("q")]),
        ]
        case "windows": return [
            Shortcut(name: "Start", icon: "square.grid.2x2", written: "⊞", keys: [cmd]),
            Shortcut(name: "Task view", icon: "rectangle.3.group", written: "⊞ Tab", keys: [cmd, Key.tab]),
            Shortcut(name: "Last app", icon: "arrow.left.arrow.right", written: "Alt Tab", keys: [opt, Key.tab]),
            Shortcut(name: "Copy", icon: "doc.on.doc", written: "Ctrl C", keys: [ctl, l("c")]),
            Shortcut(name: "Show desktop", icon: "desktopcomputer", written: "⊞ D", keys: [cmd, l("d")]),
            Shortcut(name: "Files", icon: "folder", written: "⊞ E", keys: [cmd, l("e")]),
            Shortcut(name: "Close window", icon: "xmark.square", written: "Alt F4", keys: [opt, Key.function[3]]),
            Shortcut(name: "Undo", icon: "arrow.uturn.backward", written: "Ctrl Z", keys: [ctl, l("z")]),
            Shortcut(name: "Screenshot", icon: "camera.viewfinder", written: "⊞ ⇧ S", keys: [cmd, sft, l("s")]),
            Shortcut(name: "Task Manager", icon: "chart.bar.xaxis", written: "Ctrl ⇧ Esc", keys: [ctl, sft, Key.escape]),
            Shortcut(name: "Ctrl Alt Del", icon: "exclamationmark.shield", written: "Security", keys: []),
            Shortcut(name: "Settings", icon: "gearshape", written: "⊞ I", keys: [cmd, l("i")]),
            Shortcut(name: "Lock screen", icon: "lock", written: "⊞ L", keys: [cmd, l("l")]),
        ]
        default: return [
            Shortcut(name: "Activities", icon: "rectangle.3.group", written: "Super", keys: [cmd]),
            Shortcut(name: "Last app", icon: "arrow.left.arrow.right", written: "Alt Tab", keys: [opt, Key.tab]),
            Shortcut(name: "Terminal", icon: "terminal", written: "Ctrl Alt T", keys: [ctl, opt, l("t")]),
            Shortcut(name: "Close window", icon: "xmark.square", written: "Alt F4", keys: [opt, Key.function[3]]),
            Shortcut(name: "Undo", icon: "arrow.uturn.backward", written: "Ctrl Z", keys: [ctl, l("z")]),
            Shortcut(name: "Lock screen", icon: "lock", written: "Super L", keys: [cmd, l("l")]),
        ]
        }
    }
}
