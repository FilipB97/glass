import UIKit

/// The pen, as it goes on the wire ahead of each move and click (`InputEvent::Pen`).
nonisolated struct PenState: Equatable, Sendable {
    var near = true
    var eraser = false
    /// 0..1, and 0 while it only hovers.
    var pressure: Float = 0
    /// Degrees toward the right and down.
    var tiltX: Int8 = 0, tiltY: Int8 = 0
    /// How far it's rolled, 0..<360.
    var twist: Float = 0

    static let gone = PenState(near: false)

    init(near: Bool) { self.near = near }
    /// Angles in radians, as a touch has them.
    init(eraser: Bool, pressure: CGFloat, altitude: CGFloat, azimuth: CGFloat, roll: CGFloat) {
        self.eraser = eraser
        self.pressure = Float(min(max(pressure, 0), 1))
        (tiltX, tiltY) = Self.tilt(altitude, azimuth)
        let turned = (roll * 180 / .pi).truncatingRemainder(dividingBy: 360)
        twist = Float(turned < 0 ? turned + 360 : turned)
    }

    /// The same as the web viewer's `tiltOf`: upright is no tilt at all.
    static func tilt(_ altitude: CGFloat, _ azimuth: CGFloat) -> (Int8, Int8) {
        guard altitude < .pi / 2 - 0.001 else { return (0, 0) }
        let t = tan(max(altitude, 0.001))
        func degrees(_ part: CGFloat) -> Int8 { Int8(min(max((atan(part / t) * 180 / .pi).rounded(), -90), 90)) }
        return (degrees(cos(azimuth)), degrees(sin(azimuth)))
    }
}

/// Which touches are the hand that holds the pen.
nonisolated struct Palm: Sendable {
    /// Fingers this soon after the pen are the hand coming off.
    private static let after = 0.4
    /// This long after the pen, a wide touch is still a hand.
    private static let lately = 20.0
    private static let wide: CGFloat = 30

    private var down = false
    private var last = -Double.infinity

    mutating func pen(_ down: Bool, _ t: Double) { (self.down, last) = (down, t) }

    func holds(_ radius: CGFloat, _ t: Double) -> Bool {
        down || t - last < Self.after || (t - last < Self.lately && radius > Self.wide)
    }
}

/// A pencil on the picture: where it points is where it is, at once, and with everything it feels.
final class PenInput: NSObject, UIPencilInteractionDelegate {
    /// Lifted, it may only be on its way to the next stroke.
    private static let leaves = 0.15

    private unowned let screen: ScreenView
    private var tool: InputTools { screen.session.tools.input }
    private(set) var palm = Palm()
    private var touch: UITouch?
    var down: Bool { touch != nil }
    private var said = PenState.gone
    private var leaving: (() -> Void)?
    private var link: UIUpdateLink?

    init(_ screen: ScreenView) {
        self.screen = screen
        super.init()
        screen.addInteraction(UIPencilInteraction(delegate: self))
        // Its touches come as late in each frame as they still can, so they're as new as can be.
        let link = UIUpdateLink(view: screen) { _, _ in }
        link.wantsLowLatencyEventDispatch = true
        link.requiresContinuousUpdates = true
        self.link = link
    }

    /// Drawn with, or on the picture: either way the hand rests there.
    func wrote(_ down: Bool, _ t: Double) { palm.pen(down, t) }

    private func say(_ s: PenState) {
        guard s != said else { return }
        said = s
        link?.isEnabled = s.near
        screen.session.pen(s)
    }

    private func at(_ t: UITouch) {
        screen.port.pointer = screen.port.inPicture(t.preciseLocation(in: screen)).clamped
        screen.move(screen.port.pointer)
    }

    private func state(_ t: UITouch, down: Bool) -> PenState {
        // The end it began with, until it's lifted.
        PenState(eraser: said.near && down && touch != nil ? said.eraser : tool.erasing, pressure: down && t.maximumPossibleForce > 0 ? t.force / t.maximumPossibleForce : 0,
                 altitude: t.altitudeAngle, azimuth: t.azimuthAngle(in: screen), roll: t.rollAngle)
    }

    func began(_ t: UITouch) {
        guard touch == nil, screen.port.ready else { return }
        leaving?()
        palm.pen(true, t.timestamp)
        say(state(t, down: true))
        touch = t
        at(t)
        screen.press(.left)
    }

    func moved(_ t: UITouch, _ event: UIEvent?) {
        guard t === touch else { return }
        // Every sample since the last time, for smooth lines. Never the predicted ones: they
        // can't be taken back over there.
        for c in event?.coalescedTouches(for: t) ?? [t] {
            say(state(c, down: true))
            at(c)
        }
    }

    func ended(_ t: UITouch) {
        guard t === touch else { return }
        palm.pen(false, t.timestamp)
        at(t)
        lift()
        leaving?()
        leaving = ScreenView.later(Self.leaves) { [weak self] in self?.gone() }
    }

    private func lift() {
        touch = nil
        var up = said
        up.pressure = 0
        say(up)
        screen.release(.left)
    }

    /// Something else points now, or it went away.
    func gone() {
        leaving?()
        leaving = nil
        if touch != nil {
            palm.pen(false, CACurrentMediaTime())
            lift()
        }
        say(.gone)
    }

    /// Near the glass, on the iPads that can tell. False: it isn't a pencil.
    func hovered(_ g: UIHoverGestureRecognizer) -> Bool {
        // Only a pencil has an altitude.
        guard g.altitudeAngle > 0 || (said.near && g.state != .began && g.state != .changed) else { return false }
        guard touch == nil else { return true }
        leaving?()
        switch g.state {
        case .began, .changed:
            say(PenState(eraser: tool.erasing, pressure: 0, altitude: g.altitudeAngle, azimuth: g.azimuthAngle(in: screen), roll: g.rollAngle))
            screen.port.pointer = screen.port.inPicture(g.location(in: screen)).clamped
            screen.move(screen.port.pointer)
        default:
            // It goes when the tip touches, too.
            leaving = ScreenView.later(Self.leaves) { [weak self] in self?.gone() }
        }
        return true
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        tool.pencil(UIPencilInteraction.preferredTapAction)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        if squeeze.phase == .ended { tool.pencil(UIPencilInteraction.preferredSqueezeAction) }
    }
}

/// What a double tap or a squeeze does, going by what they do elsewhere on this iPad.
nonisolated enum PencilAct: Equatable {
    case nothing, turnAround, undo, lastColour

    static func of(_ wanted: UIPencilPreferredAction, drawing: Bool, eraser: Bool) -> PencilAct {
        switch wanted {
        // Shortcuts are run by iPadOS itself.
        case .ignore, .runSystemShortcut: .nothing
        case _ where drawing: .lastColour
        case .switchEraser, .switchPrevious: eraser ? .turnAround : .undo
        default: .undo
        }
    }
}

extension SessionModel {
    func pen(_ s: PenState) {
        if canInput { glass_pen(id, s.near, s.eraser, s.pressure, s.tiltX, s.tiltY, s.twist) }
    }
}
