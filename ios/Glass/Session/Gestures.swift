import CoreGraphics
import Foundation

enum Swipe { case up, down, left, right }

/// What a Mac's trackpad does besides pointing and scrolling.
enum PadGesture: Equatable {
    enum Phase: Int32 { case began = 1, changed = 2, ended = 4 }
    /// How much larger since the last one: 0.1 is 10%.
    case zoom(Phase, CGFloat)
    /// Degrees since the last one, counterclockwise.
    case rotate(Phase, CGFloat)
    case smartZoom, showDesktop, apps, lookUp
    /// Fingers begin or end scrolling. In between, `scroll` is theirs.
    case scroll(Phase)
}

enum MouseButton: Int32 { case left = 0, middle = 1, right = 2 }

/// Where gestures go. Positions are 0..1 of the picture.
protocol Pointer: AnyObject {
    func move(_ to: CGPoint)
    func press(_ button: MouseButton)
    func release(_ button: MouseButton)
    /// In points, as far as the fingers went.
    func scroll(_ by: CGVector)
    /// The fingers let go while scrolling, this fast (points a second).
    func fling(_ speed: CGVector)
    /// Three fingers, together, one way.
    func swipe(_ to: Swipe)
    /// Only to a computer that takes them (`Gestures.passing`).
    func gesture(_ g: PadGesture)
    /// The picture was zoomed or panned here, or the pointer drawn here moved.
    func viewChanged()
}

/// Fingers on the picture, or on the trackpad under it: the same as in the web viewer (`web/input.js`).
///
/// As a trackpad: one finger moves the pointer, a tap clicks, a second tap held (or a long
/// press) drags, two fingers tap for a right click, scroll, or pinch to zoom.
/// Three fingers swipe between spaces and windows, as on a Mac's trackpad.
/// To a Mac, the trackpad under the picture passes on what a Mac's own does: pinches, turns,
/// two fingers tapped twice, three tapped, four pinched. (On the picture, a pinch is about
/// seeing it better here.)
/// Direct: a tap clicks there, a drag drags, a long press is a right click; two fingers as
/// above, and three move the view while it's zoomed.
final class Gestures {
    private static let longPress = 0.5
    private static let tap = 0.25
    private static let doubleTap = 0.3
    /// A second finger this soon makes it a scroll, not a click.
    private static let pressDelay = 0.12
    private static let slop: CGFloat = 10
    private static let doubleTapSlop: CGFloat = 40
    private static let pinch: CGFloat = 0.08
    private static let swipe: CGFloat = 44
    private static let gain: CGFloat = 1.25
    private static let acceleration: CGFloat = 1.1
    private static let accelerationMax: CGFloat = 2.2

    /// Runs something later; the answer takes it back.
    typealias Later = @MainActor (_ seconds: Double, _ what: @escaping () -> Void) -> () -> Void

    private static let turn: CGFloat = 12

    private enum Two { case undecided, scroll, zoom, pan, swipe, magnify, rotate }

    private let view: Viewport
    private unowned let out: any Pointer
    private let later: Later
    /// Fingers aren't on the picture itself: a pinch zooms around the pointer.
    private let beside: Bool

    var trackpad = true { didSet { if trackpad != oldValue { cancel() } } }

    /// The computer takes a trackpad's gestures as they are.
    var passing = false
    /// Pinches are the computer's too.
    private var whole: Bool { passing && beside && trackpad }

    private(set) var down = false
    private var start = CGPoint.zero
    private var startT = 0.0
    private var last = CGPoint.zero
    private var lastT = 0.0
    private var moved = false
    private var pressed = false
    /// Over, though fingers are still down (a right click was made).
    private var done = false
    private var again = false
    private var two: Two?
    private var spread: CGFloat = 0
    private var fromZoom: CGFloat = 1
    private var mid = CGPoint.zero
    private var midT = 0.0
    private var speed = CGVector.zero
    private var tapT = -Double.infinity
    private var tapAt = CGPoint.zero
    private var timers: [() -> Void] = []
    private var angle: CGFloat = 0
    /// How far the fingers are from their middle.
    private var reach: CGFloat = 0
    private var most = 0
    /// A right click held back, in case two fingers tap again.
    private var waiting: (() -> Void)?
    /// This is that second tap.
    private var twice = false

    init(_ view: Viewport, out: any Pointer, beside: Bool = false, later: @escaping Later) {
        self.view = view
        self.out = out
        self.beside = beside
        self.later = later
    }

    private func after(_ s: Double, _ what: @escaping () -> Void) { timers.append(later(s, what)) }
    private func stopTimers() {
        timers.forEach { $0() }
        timers = []
    }

    /// A finger came down; `fingers` has all of them.
    func down(_ fingers: [CGPoint], _ t: Double) {
        guard view.ready else { return }
        if fingers.count == 1 {
            cancel()
            let f = fingers[0]
            down = true
            (start, startT, last, lastT) = (f, t, f, t)
            if trackpad {
                again = t - tapT < Self.doubleTap && f.distance(tapAt) < Self.doubleTapSlop
                after(Self.longPress) { [unowned self] in if !moved && two == nil { press() } }
            } else {
                view.pointer = view.inPicture(f)
                out.move(view.pointer)
                after(Self.pressDelay) { [unowned self] in if two == nil && !done { press() } }
                after(Self.longPress) { [unowned self] in
                    guard two == nil, !moved, !done else { return }
                    if pressed { lift() }
                    click(.right)
                    done = true
                }
            }
            return
        }
        guard down, !done else { return }
        stopTimers()
        most = max(most, fingers.count)
        if fingers.count == 2, waiting != nil {
            waiting?()
            waiting = nil
            twice = true
        }
        if fingers.count > 2 { finish() }
        // The third finger is late: what two began isn't what was meant.
        if fingers.count == 3, two == .undecided || t - startT < 0.15 { two = nil }
        // What one finger had pressed isn't dragged on by two.
        if pressed { lift() }
        two = fingers.count > 2 && (trackpad || view.zoom <= 1) ? .swipe : two ?? .undecided
        speed = .zero
        begin(fingers, t)
    }

    private func begin(_ fingers: [CGPoint], _ t: Double) {
        spread = fingers[0].distance(fingers[1])
        angle = Self.angle(fingers)
        fromZoom = view.zoom
        mid = Self.middle(fingers)
        midT = t
        reach = Self.reach(fingers, mid)
    }

    /// What two fingers began on the computer ends there.
    private func finish() {
        switch two {
        case .magnify: out.gesture(.zoom(.ended, 0))
        case .rotate: out.gesture(.rotate(.ended, 0))
        case .scroll where passing: out.gesture(.scroll(.ended))
        default: return
        }
        two = nil
    }

    func move(_ fingers: [CGPoint], _ t: Double) {
        guard down, !done, let f = fingers.first else { return }
        if two != nil {
            if fingers.count >= 2 { moveTwo(fingers, t) }
            return
        }
        if !moved && f.distance(start) > Self.slop {
            moved = true
            if trackpad {
                stopTimers()
                if again { press() }
            } else if !pressed {
                stopTimers()
                press()
            }
        }
        if !trackpad {
            view.pointer = view.inPicture(f)
            if moved { out.move(view.pointer) }
            return
        }
        guard moved || pressed else { return }
        let dx = f.x - last.x, dy = f.y - last.y
        // Slow is precise; a flick goes far.
        let speed = hypot(dx, dy) / max(1, (t - lastT) * 1000)
        let gain = Self.gain * (1 + min(Self.accelerationMax, speed * Self.acceleration))
        (last, lastT) = (f, t)
        view.pointer = CGPoint(x: view.pointer.x + dx * gain / view.shown.width, y: view.pointer.y + dy * gain / view.shown.height).clamped
        out.move(view.pointer)
        view.follow()
        out.viewChanged()
    }

    private func moveTwo(_ fingers: [CGPoint], _ t: Double) {
        let c = Self.middle(fingers)
        let now = fingers[0].distance(fingers[1])
        let apart = abs(now - spread)
        if two == .undecided {
            // A pinch or a swipe: whichever they did more, since no swipe keeps fingers exactly as far apart.
            let along = c.distance(mid)
            let turned = Self.turned(from: angle, to: Self.angle(fingers))
            if whole, abs(turned) > Self.turn, abs(turned) * .pi / 180 * spread / 2 > max(along, apart) {
                two = .rotate
                angle = Self.angle(fingers)
                out.move(view.pointer)
                out.gesture(.rotate(.began, 0))
            } else if apart > along && apart > max(Self.slop, spread * Self.pinch) {
                two = whole ? .magnify : .zoom
                if whole {
                    spread = now
                    out.move(view.pointer)
                    out.gesture(.zoom(.began, 0))
                }
            } else if along >= apart && along > Self.slop {
                two = .scroll
            }
            // With a pointer to follow, the view moves by itself.
            if !trackpad && two != .undecided && fingers.count > 2 && view.zoom > 1 { two = .pan }
            // What scrolls is what's under the pointer, and the computer's own may be elsewhere.
            if two == .scroll {
                out.move(view.pointer)
                if passing { out.gesture(.scroll(.began)) }
            }
        }
        switch two {
        case .magnify:
            guard spread > 0, now != spread else { return }
            out.gesture(.zoom(.changed, now / spread - 1))
            spread = now
        case .rotate:
            // Down is up here: clockwise adds to the angle, and takes from the computer's.
            let to = Self.angle(fingers)
            guard to != angle else { return }
            out.gesture(.rotate(.changed, -Self.turned(from: angle, to: to)))
            angle = to
        case .zoom:
            let at = beside ? view.onScreen(view.pointer) : mid
            view.pinch(fromZoom * (spread > 0 ? now / spread : 1), from: at, to: beside ? at : c)
            out.viewChanged()
        case .pan:
            view.pinch(view.zoom, from: mid, to: c)
            out.viewChanged()
        case .swipe:
            // Once, as soon as it's clear which way.
            let dx = c.x - mid.x, dy = c.y - mid.y
            if whole, fingers.count > 3 {
                let to = Self.reach(fingers, c)
                if abs(to - reach) > max(24, reach * 0.25), abs(to - reach) > hypot(dx, dy) {
                    done = true
                    return out.gesture(to < reach ? .apps : .showDesktop)
                }
            }
            guard max(abs(dx), abs(dy)) > Self.swipe else { return }
            done = true
            return out.swipe(abs(dx) > abs(dy) ? (dx < 0 ? .left : .right) : (dy < 0 ? .up : .down))
        case .scroll:
            let by = CGVector(dx: mid.x - c.x, dy: mid.y - c.y)
            out.scroll(by)
            let dt = max(0.001, t - midT)
            speed = CGVector(dx: speed.dx * 0.3 + by.dx / dt * 0.7, dy: speed.dy * 0.3 + by.dy / dt * 0.7)
        default: return
        }
        mid = c
        midT = t
    }

    /// A finger went up; `left` are still down.
    func up(_ left: [CGPoint], _ t: Double) {
        guard down else { return }
        guard left.isEmpty else {
            if left.count >= 2 { begin(left, t) }
            return
        }
        stopTimers()
        let quick = t - startT
        if done {
        } else if pressed {
            lift()
        } else if two == .undecided {
            if quick < Self.tap * 1.5 { tappedWithTwo() }
        } else if two == .swipe && most == 3 && whole && quick < Self.tap * 1.5 {
            out.move(view.pointer)
            out.gesture(.lookUp)
        } else if two != nil {
            if view.zoom < 1.05 && view.zoom != 1 {
                view.reset()
                out.viewChanged()
            }
            // Still moving when let go of: it rolls on.
            let rolls = two == .scroll && t - midT < 0.06
            finish()
            if rolls { out.fling(speed) }
        } else if !trackpad {
            click(.left)
        } else if !moved && quick < Self.tap {
            out.move(view.pointer)
            click(.left)
            (tapT, tapAt) = (t, start)
        }
        clear()
    }

    /// Ends a gesture cut short: nothing stays pressed on the computer.
    func cancel() {
        stopTimers()
        if pressed { lift() }
        finish()
        clear()
    }

    private func tappedWithTwo() {
        if trackpad { out.move(view.pointer) }
        guard whole else { return click(.right) }
        if twice { return out.gesture(.smartZoom) }
        waiting = later(Self.doubleTap) { [unowned self] in
            waiting = nil
            click(.right)
        }
    }

    private func clear() {
        (most, twice) = (0, false)
        (down, moved, done, again, two) = (false, false, false, false, nil)
    }

    private func press() {
        guard !pressed else { return }
        pressed = true
        out.move(view.pointer)
        out.press(.left)
    }

    private func lift() {
        pressed = false
        out.release(.left)
    }

    private func click(_ button: MouseButton) {
        out.press(button)
        out.release(button)
    }

    private static func angle(_ f: [CGPoint]) -> CGFloat { atan2(f[1].y - f[0].y, f[1].x - f[0].x) * 180 / .pi }
    private static func turned(from: CGFloat, to: CGFloat) -> CGFloat { (to - from).remainder(dividingBy: 360) }
    private static func reach(_ f: [CGPoint], _ c: CGPoint) -> CGFloat { f.reduce(0) { $0 + $1.distance(c) } / CGFloat(f.count) }

    private static func middle(_ f: [CGPoint]) -> CGPoint {
        let n = CGFloat(f.count)
        return CGPoint(x: f.reduce(0) { $0 + $1.x } / n, y: f.reduce(0) { $0 + $1.y } / n)
    }
}

nonisolated extension CGPoint {
    func distance(_ o: CGPoint) -> CGFloat { hypot(x - o.x, y - o.y) }
    var clamped: CGPoint { CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1)) }
}
