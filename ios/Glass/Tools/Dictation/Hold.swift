import UIKit

/// Holding to talk: what each press and letting go means. Hold and let go: it's typed. Tap
/// twice: it stays on until the next tap. Slide away and let go: it never was.
nonisolated struct Hold: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case idle
        case held(since: Double)
        /// Let go at once: a second tap may follow.
        case tapped(at: Double)
        case locked
    }
    enum Act: Equatable, Sendable { case none, start, finish, discard, hint }

    /// Shorter than this wasn't meant to say anything.
    static let least = 0.3
    /// How soon the second tap comes.
    static let again = 0.35
    /// How far away is away.
    static let far: CGFloat = 70

    private(set) var state = State.idle
    /// The finger slid off: letting go there throws it away.
    private(set) var away = false

    var locked: Bool { state == .locked }
    var tapped: Bool { if case .tapped = state { true } else { false } }

    mutating func down(_ now: Double) -> Act {
        away = false
        switch state {
        case .held: return .none
        case .tapped(let at) where now - at <= Self.again: state = .locked
        case .idle, .tapped: state = .held(since: now)
        // The tap that ends it. Letting go of it is nothing.
        case .locked: state = .idle; return .finish
        }
        return .start
    }

    mutating func moved(_ by: CGSize) {
        guard case .held = state else { return }
        let off = hypot(by.width, by.height) > Self.far
        if off != away { away = off }
    }

    mutating func up(_ now: Double) -> Act {
        guard case .held(let since) = state else { return .none }
        defer { away = false }
        if !away, now - since < Self.least {
            state = .tapped(at: now)
            return .discard
        }
        state = .idle
        return away ? .discard : .finish
    }

    /// A whole short press at once.
    mutating func tap(_ now: Double) -> Act {
        if case .tapped(let at) = state, now - at <= Self.again { state = .locked; return .start }
        if locked { state = .idle; return .finish }
        if state == .idle || tapped { state = .tapped(at: now) }
        return .none
    }

    /// No second tap came.
    mutating func waited() -> Act {
        guard tapped else { return .none }
        state = .idle
        return .hint
    }

    /// For those who can't hold: once to start, once to stop.
    mutating func toggle() -> Act {
        switch state {
        case .idle, .tapped: state = .locked; return .start
        case .held, .locked: (state, away) = (.idle, false); return .finish
        }
    }

    mutating func cancel() -> Act {
        defer { (state, away) = (.idle, false) }
        switch state {
        case .held, .locked: return .discard
        default: return .none
        }
    }
}

/// The key of a real keyboard that's held to talk. On its own it does nothing on a computer; with
/// another key it's what it always is.
nonisolated enum TalkKey: String, CaseIterable, Identifiable, Sendable {
    case option, command, control, shift, none
    var id: String { rawValue }

    var usage: UIKeyboardHIDUsage? {
        switch self {
        case .option: .keyboardRightAlt
        case .command: .keyboardRightGUI
        case .control: .keyboardRightControl
        case .shift: .keyboardRightShift
        case .none: nil
        }
    }
    var name: String {
        switch self {
        case .option: "Right Option"
        case .command: "Right Command"
        case .control: "Right Control"
        case .shift: "Right Shift"
        case .none: "None"
        }
    }
}
