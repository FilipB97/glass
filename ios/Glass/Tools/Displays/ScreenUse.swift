import Foundation
import Observation

/// This device's screen as one of the computer's: a second display beside its own, or its
/// desktop in this screen's shape. Follows this screen as it turns or changes size, and puts
/// the computer's displays back after. (The computer does that by itself too, once the
/// connection is gone.)
@Observable
final class ScreenUse {
    enum Kind: Equatable {
        case none, second
        /// The desktop takes this share of this screen's pixels: the smaller, the larger everything looks.
        case fit(CGFloat)
    }

    /// What the computer was showing here before.
    enum Before: Equatable { case all, display(News.DisplayID), window(News.DisplayID) }

    private(set) var kind = Kind.none
    /// This screen (or window), in its own pixels, and how many of those a point has.
    @ObservationIgnored private var pixels = CGSize.zero
    @ObservationIgnored private var scale: CGFloat = 1
    @ObservationIgnored private let send: ([String: Any]) -> Void
    @ObservationIgnored private var asked: [Int]?
    @ObservationIgnored private var before: Before?
    /// The displays there were before this one was added.
    @ObservationIgnored private var others: Set<News.DisplayID> = []
    /// It answers `extend` with `extended`. (Older hosts have only their errors to go by.)
    @ObservationIgnored private var answers = false
    @ObservationIgnored private var owed = 0
    @ObservationIgnored private var asking = false
    @ObservationIgnored private var live = false

    init(_ send: @escaping ([String: Any]) -> Void) { self.send = send }

    var fits: Bool { if case .fit = kind { true } else { false } }

    // MARK: Chosen here

    /// `shown`: what's shown here now; `displays`: all there are.
    func use(_ new: Kind, before shown: Before?, displays: Set<News.DisplayID>) {
        guard new != kind else { return }
        let old = kind
        // Only one at a time: each would move the picture off the other.
        if old == .second {
            stopSecond(back: new == .none)
        } else if fits, new == .none || new == .second {
            send(["t": "fit", "size": NSNull()])
        }
        kind = new
        asked = nil
        if new == .second { (before, others) = (shown, displays) }
        ask()
    }

    private func stopSecond(back: Bool) {
        asking = false
        send(["t": "extend", "size": NSNull()])
        guard back else { return }
        switch before {
        case .all: send(["t": "showAll"])
        case .display(let id): send(["t": "selectDisplay", "id": id.value])
        case .window(let id): send(["t": "selectWindow", "id": id.value])
        case nil: break
        }
    }

    // MARK: What happens meanwhile

    /// This screen, or this app's window on it, has this size now.
    func room(_ pixels: CGSize, scale: CGFloat, showing: [News.DisplayID], displays: Set<News.DisplayID>) {
        (self.pixels, self.scale) = (pixels, scale)
        guard kind != .none else { return }
        // Another display, or a window, is being looked at: asking would move the picture off it.
        if kind == .second, let mine = showing.first, others.contains(mine) || !displays.contains(mine) || showing.count > 1 { return }
        ask()
    }

    func connected(answers: Bool) {
        self.answers = answers
        (live, asked, owed, asking) = (true, nil, 0, false)
        ask()
    }

    /// `leaving`: it can still be told.
    func disconnected(leaving: Bool) {
        if leaving, live {
            if kind == .second { stopSecond(back: true) } else if fits { send(["t": "fit", "size": NSNull()]) }
            kind = .none
        }
        live = false
    }

    /// The answer to asking for a second display. Only the one to the latest request says how it is.
    func extended(_ on: Bool) {
        owed = max(0, owed - 1)
        guard owed == 0 else { return }
        asking = false
        if !on, kind == .second { kind = .none }
    }

    func laidOut() { if !answers { asking = false } }

    /// It couldn't: not tried again with each connection.
    func failed(_ why: String) {
        if fits, ["Couldn't fit", "Can't fit", "Fitting the desktop"].contains(where: why.hasPrefix) { kind = .none }
        if kind == .second, !answers, asking { (kind, asking) = (.none, false) }
    }

    private func ask() {
        guard live, let size else { return }
        guard size != asked else { return }
        asked = size
        switch kind {
        case .none: break
        case .second:
            owed += 1
            asking = true
            send(["t": "extend", "size": size, "hidpi": scale >= 1.5])
        case .fit: send(["t": "fit", "size": size])
        }
    }

    private var size: [Int]? {
        switch kind {
        case .none: nil
        case .second: Self.size(pixels, 1)
        case .fit(let share): Self.size(pixels, share)
        }
    }

    // MARK: Sizes

    /// What a Mac can make a display of, in this shape; in whole points at two pixels each.
    static func size(_ pixels: CGSize, _ share: CGFloat) -> [Int]? {
        guard pixels.width > 0, pixels.height > 0 else { return nil }
        let (w, h) = (pixels.width * share, pixels.height * share)
        let up = max(1, 640 / w, 480 / h)
        let k = min(up, 7680 / w, 4320 / h)
        return [Int((w * k / 4).rounded()) * 4, Int((h * k / 4).rounded()) * 4]
    }

    /// The shares worth offering, as in the web viewer: a desktop needs some room.
    static func shares(_ pixels: CGSize) -> [CGFloat] {
        [1, 0.75, 0.5].filter { s in
            let (w, h) = (pixels.width * s, pixels.height * s)
            return max(w, h) >= 1024 && min(w, h) >= 640
        }
    }
}
