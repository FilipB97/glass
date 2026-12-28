import SwiftUI
import UIKit

/// The pens everyone has (`COLORS` in web/annotate.js).
nonisolated struct Ink: Identifiable, Sendable {
    var name: String
    var hex: String
    var id: String { hex }

    static let all = [
        Ink(name: "Red", hex: "#ff453a"), Ink(name: "Yellow", hex: "#ffd60a"), Ink(name: "Green", hex: "#32d74b"),
        Ink(name: "Blue", hex: "#0a84ff"), Ink(name: "White", hex: "#ffffff"),
    ]

    static func colour(_ hex: String) -> UIColor {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : hex[...]
        guard digits.count == 6, let n = UInt32(digits, radix: 16) else { return colour(all[0].hex) }
        return UIColor(red: CGFloat(n >> 16) / 255, green: CGFloat(n >> 8 & 255) / 255, blue: CGFloat(n & 255) / 255, alpha: 1)
    }
}

/// Part of a line someone draws, as it's sent: points are 0..1 of the display in that stream.
nonisolated struct StrokePart: Decodable, Sendable {
    var sender: UInt64
    var id: String
    var stream: Int
    var color: String
    var points: [CGPoint]

    private enum Outer: String, CodingKey { case sender, stroke }
    private enum Inner: String, CodingKey { case id, stream, color, points }

    init(from decoder: any Decoder) throws {
        let o = try decoder.container(keyedBy: Outer.self)
        sender = try o.decode(UInt64.self, forKey: .sender)
        let s = try o.nestedContainer(keyedBy: Inner.self, forKey: .stroke)
        // A number from some.
        if let n = try? s.decode(Int.self, forKey: .id) { id = String(n) } else { id = try s.decode(String.self, forKey: .id) }
        stream = (try? s.decode(Int.self, forKey: .stream)) ?? 0
        color = (try? s.decode(String.self, forKey: .color)) ?? Ink.all[0].hex
        points = try s.decode([[Double]].self, forKey: .points).compactMap { $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
    }
}

/// Lines over the picture, everyone's, for a few seconds each. While drawing it takes every
/// touch, so nothing reaches the computer. It lies in the picture's view and goes by the same
/// `Viewport`, so a line stays on what it was drawn on however the picture is zoomed.
final class DrawingView: UIView, UIGestureRecognizerDelegate {
    private static let width: CGFloat = 4
    private static let fadesAfter = 6.0
    private static let fades = 2.0
    /// New points go out at most this often.
    private static let sendEvery = 0.04
    /// A finger has gone this far before it's a line, and not the first of two.
    private static let slop: CGFloat = 8
    /// Nobody draws more: whatever sends it isn't a person.
    private static let most = 300
    private static let mostPoints = 6000

    private final class Line {
        let sender: UInt64
        /// It stays with its display, wherever that's shown.
        let display: News.DisplayID
        var points: [CGPoint] = []
        var at = 0.0
        let layer = CAShapeLayer()

        init(_ sender: UInt64, _ display: News.DisplayID, _ color: String) {
            (self.sender, self.display) = (sender, display)
            layer.fillColor = nil
            layer.strokeColor = Ink.colour(color).cgColor
            layer.lineWidth = DrawingView.width
            layer.lineCap = .round
            layer.lineJoin = .round
        }
    }

    unowned let screen: ScreenView
    private var lines: [String: Line] = [:]
    private var sweep: (() -> Void)?

    var drawing = false {
        didSet {
            guard drawing != oldValue else { return }
            if !drawing { end() }
            isUserInteractionEnabled = drawing
            rest()
        }
    }

    init(_ screen: ScreenView) {
        self.screen = screen
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = false
        isHidden = true
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.minimumNumberOfTouches = 2
        for g in [pinch, pan] {
            g.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
            g.delegate = self
            addGestureRecognizer(g)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    /// Nothing to show and nothing to do: not even an empty layer over the video.
    private func rest() { isHidden = !drawing && lines.isEmpty }

    // MARK: The lines

    /// The picture moved: so do they.
    func place() {
        guard !lines.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in lines.values { l.layer.path = path(l.points, l.display) }
        CATransaction.commit()
    }

    /// Nothing while its display isn't shown.
    private func path(_ points: [CGPoint], _ display: News.DisplayID) -> CGPath {
        let p = CGMutablePath(), points = points.compactMap { screen.place($0, on: display) }
        guard let first = points.first else { return p }
        p.move(to: first)
        guard points.count > 1 else {
            p.addLine(to: CGPoint(x: first.x + 0.1, y: first.y))
            return p
        }
        // Through the middles, each point pulling the line its way: no corners.
        var last = first
        for at in points.dropFirst() {
            p.addQuadCurve(to: CGPoint(x: (last.x + at.x) / 2, y: (last.y + at.y) / 2), control: last)
            last = at
        }
        p.addLine(to: last)
        return p
    }

    private func add(_ sender: UInt64, _ id: String, _ display: News.DisplayID, _ color: String, _ points: [CGPoint], ahead: [CGPoint] = []) {
        let key = "\(sender):\(id)"
        guard lines[key] != nil || lines.count < Self.most else { return }
        let line = lines[key] ?? Line(sender, display, color)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if lines[key] == nil {
            lines[key] = line
            layer.addSublayer(line.layer)
        }
        line.points += points.prefix(max(0, Self.mostPoints - line.points.count))
        line.layer.path = path(line.points + ahead, line.display)
        line.at = CACurrentMediaTime()
        let fade = CABasicAnimation(keyPath: "opacity")
        (fade.fromValue, fade.toValue) = (1, 0)
        fade.beginTime = line.layer.convertTime(line.at, from: nil) + Self.fadesAfter
        fade.duration = Self.fades
        fade.fillMode = .both
        fade.isRemovedOnCompletion = false
        line.layer.add(fade, forKey: "fade")
        rest()
        if sweep == nil { sweepLater() }
        #if DEBUG
        said()
        #endif
    }

    private func sweepLater() {
        guard let first = lines.values.map(\.at).min() else { return sweep = nil }
        sweep = ScreenView.later(max(0.05, first + Self.fadesAfter + Self.fades - CACurrentMediaTime())) { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            remove { now - $0.at >= Self.fadesAfter + Self.fades }
            sweepLater()
        }
    }

    private func remove(_ which: (Line) -> Bool) {
        for (key, l) in lines where which(l) {
            l.layer.removeFromSuperlayer()
            lines[key] = nil
        }
        rest()
        #if DEBUG
        said()
        #endif
    }

    #if DEBUG
    /// For the tests: how many lines there are.
    private func said() { screen.accessibilityIdentifier = lines.isEmpty ? nil : "\(lines.count) drawn" }
    #endif

    func got(_ s: StrokePart) {
        guard let display = screen.display(s.stream), s.sender != me || me == 0, !s.points.isEmpty else { return }
        add(s.sender, s.id, display, s.color, s.points)
    }

    func clear(from sender: UInt64) { remove { $0.sender == sender } }

    func clearMine() {
        end()
        clear(from: me)
        screen.session.control(["t": "annotateClear"])
    }

    // MARK: Drawing

    private var tool: InputTools { screen.session.tools.input }
    private var me: UInt64 { screen.session.tools.welcome.session }

    private struct Current {
        var touch: UITouch
        var id: String
        /// The one it began on: a line doesn't go on to the next.
        var display: News.DisplayID
        var color: String
        var start: CGPoint
        /// Surely a line, and not the first of two fingers.
        var sure: Bool
        var pending: [CGPoint]
        var waits: (() -> Void)?
    }
    private var current: Current?
    private var count = 0
    private var down: Set<UITouch> = []
    /// Two fingers came: neither draws until both are gone.
    private var two = false

    private func points(_ all: [UITouch], _ display: News.DisplayID) -> [CGPoint] { all.compactMap { screen.spot($0.preciseLocation(in: self), on: display) } }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let pencil = t.type == .pencil
            if pencil {
                screen.pen.wrote(true, t.timestamp)
                // The hand was there first.
                if current != nil { drop() }
            } else if t.type == .direct {
                guard !screen.pen.palm.holds(t.majorRadius, t.timestamp) else { continue }
                down.insert(t)
                if down.count > 1 {
                    two = true
                    if current?.touch.type == .direct { drop() }
                }
                if two { continue }
            }
            guard current == nil else { continue }
            let at = t.preciseLocation(in: self)
            // Beside the picture there's nothing to draw on.
            guard let display = screen.display(at: at) else { continue }
            count += 1
            let p = points([t], display)
            current = Current(touch: t, id: "\(me)-\(count)", display: display, color: tool.ink.hex, start: at, sure: t.type != .direct, pending: p)
            add(me, current!.id, display, current!.color, p)
            flush()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = current?.touch, let display = current?.display, touches.contains(t) else { return }
        let new = points(event?.coalescedTouches(for: t) ?? [t], display)
        // Where it's about to be is only drawn here, and only until it's there.
        let ahead = points(event?.predictedTouches(for: t) ?? [], display)
        if t.preciseLocation(in: self).distance(current!.start) > Self.slop { current!.sure = true }
        current!.pending += new
        add(me, current!.id, display, current!.color, new, ahead: ahead)
        if current!.waits == nil {
            current!.waits = ScreenView.later(Self.sendEvery) { [weak self] in
                self?.current?.waits = nil
                self?.flush()
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        up(touches)
        guard let t = current?.touch, touches.contains(t) else { return }
        current!.sure = true
        // Without what was drawn ahead of it.
        let last = points([t], current!.display)
        current!.pending += last
        add(me, current!.id, current!.display, current!.color, last)
        end()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        up(touches)
        if let t = current?.touch, touches.contains(t) { drop() }
    }

    private func up(_ touches: Set<UITouch>) {
        for t in touches where t.type == .pencil { screen.pen.wrote(false, t.timestamp) }
        down.subtract(touches)
        if down.isEmpty { two = false }
    }

    /// Never mind that one, if nobody has seen it.
    private func drop() {
        guard let c = current else { return }
        if c.sure { return end() }
        c.waits?()
        current = nil
        if let line = lines.removeValue(forKey: "\(me):\(c.id)") { line.layer.removeFromSuperlayer() }
        rest()
    }

    private func end() {
        flush()
        current?.waits?()
        current = nil
    }

    private func flush() {
        guard let c = current, c.sure, !c.pending.isEmpty, let stream = screen.stream(c.display) else { return }
        func short(_ v: CGFloat) -> Double { (Double(v) * 10000).rounded() / 10000 }
        screen.session.control(["t": "annotate", "stroke": ["id": c.id, "stream": stream, "color": c.color, "points": c.pending.map { [short($0.x), short($0.y)] }] as [String: Any]])
        current!.pending = []
    }

    // MARK: Two fingers: a closer look, as in any drawing app

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { other.view === self }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .changed, g.numberOfTouches > 1 {
            let at = g.location(in: self)
            screen.port.pinch(screen.port.zoom * g.scale, from: at, to: at)
            g.scale = 1
            screen.viewChanged()
        } else if g.state == .ended, screen.port.zoom < 1.05, screen.port.zoom != 1 {
            screen.port.reset()
            screen.viewChanged()
        }
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else { return }
        let by = g.translation(in: self), at = g.location(in: self)
        g.setTranslation(.zero, in: self)
        screen.port.pinch(screen.port.zoom, from: CGPoint(x: at.x - by.x, y: at.y - by.y), to: at)
        screen.viewChanged()
    }
}

/// The pens, while drawing.
struct InkPalette: View {
    @Bindable var tool: InputTools

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Ink.all) { ink in
                let on = tool.ink.id == ink.id
                Button { tool.pick(ink) } label: {
                    Circle().fill(Color(uiColor: Ink.colour(ink.hex)))
                        .frame(width: 24, height: 24)
                        .padding(4)
                        .overlay { if on { Circle().strokeBorder(.primary, lineWidth: 2) } }
                        .frame(width: 44, height: 48)
                        .contentShape(.rect)
                }
                .accessibilityLabel("\(ink.name) pen")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Divider().frame(height: 24).padding(.horizontal, 6)
            item("Clear", "trash") { tool.clear() }
            item("Done", "checkmark") { tool.draw(false) }
        }
        .buttonStyle(Pressed())
        .padding(.horizontal, 8)
        .glassEffect(.regular, in: .capsule)
        .sensoryFeedback(.selection, trigger: tool.ink.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pens")
    }

    private func item(_ name: String, _ icon: String, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 46, height: 48).contentShape(.rect)
        }
        .accessibilityLabel(name)
        .accessibilityShowsLargeContentViewer { Label(name, systemImage: icon) }
    }
}
