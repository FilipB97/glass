import AVFoundation
import UIKit
import VideoToolbox

/// The computer's screen, and everything done to it with fingers, a mouse, a pen or keys.
final class ScreenView: UIView, Pointer, UIPointerInteractionDelegate {
    /// How far one notch of a mouse wheel scrolls, in the computer's points.
    private static let shownAfter = 0.3

    unowned let session: SessionModel
    let port = Viewport()
    private(set) lazy var fingers = Gestures(port, out: self, later: Self.later)
    /// The trackpad under the picture: the same pointer, moved from beside it.
    private(set) lazy var pad = PadView(self)
    private(set) lazy var pen = PenInput(self)
    /// What anyone draws on the screen.
    private(set) lazy var ink = DrawingView(self)

    /// One for each display that can be shown at once (`MAX_STREAMS` in crates/glass-proto).
    private let panes = (0..<4).map { _ in Pane() }
    /// The first display's, for picture in picture.
    var video: AVSampleBufferDisplayLayer { panes[0].video }
    private let arrow = CALayer()
    private(set) lazy var pictures = Pictures(panes.map(\.video.sampleBufferRenderer))
    private var desk = Desk()
    /// How wide the computer's screen is in its own points, to scroll as far as the fingers go.
    private var pointsWidth: CGFloat { desk.points }
    /// Fingers and wheels scroll the other way.
    var reverseScroll = false
    /// When the picture was last clicked.
    private(set) var tappedAt = 0.0

    private var touching: [UITouch] = []
    private var link: CADisplayLink?
    private var shapes: [UInt32: Shape] = [:]
    private var shape: UInt32?
    private var pointed = 0.0
    private var rolling = CGVector.zero
    private var rolled = 0.0
    private var sayShown: DispatchWorkItem?
    private var said: [[Int]] = []
    private let tap = UIImpactFeedbackGenerator(style: .light)
    private let thud = UIImpactFeedbackGenerator(style: .rigid)

    private struct Shape {
        var image: CGImage
        var size: CGSize
        var hot: CGPoint
    }

    static func later(_ s: Double, _ what: @escaping () -> Void) -> () -> Void {
        let item = DispatchWorkItem(block: what)
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: item)
        return { item.cancel() }
    }

    init(_ session: SessionModel) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true
        isMultipleTouchEnabled = true
        for pane in panes { layer.addSublayer(pane.layer) }
        arrow.zPosition = 1
        arrow.isHidden = true
        arrow.magnificationFilter = .linear
        arrow.minificationFilter = .trilinear
        layer.addSublayer(arrow)

        isAccessibilityElement = true
        accessibilityLabel = "The computer’s screen"
        accessibilityTraits = .allowsDirectInteraction

        addInteraction(UIPointerInteraction(delegate: self))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
        addSubview(ink)
        _ = pen
    }

    required init?(coder: NSCoder) { nil }

    // MARK: The picture

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        rolling = .zero
        letGo()
    }

    func show(_ new: Desk) {
        guard new != desk else { return }
        let old = desk
        desk = new
        for (i, pane) in panes.enumerated() {
            pane.layer.isHidden = i >= new.places.count
            // A hairline between displays.
            pane.layer.borderWidth = new.places.count > 1 ? 1 / traitCollection.displayScale : 0
        }
        port.most = Viewport.maxZoom * new.spread
        if !old.isEmpty, old.ids != new.ids {
            // The pointer stays on its display. A closer look was at what isn't there now.
            let at = old.find(port.pointer)
            if let i = new.ids.firstIndex(of: old.ids[at.stream]), let p = new.whole(at.at, on: i) { port.pointer = p }
            settle()
            typing = nil
            port.reset()
        }
        arrange()
    }

    /// Where a place on one of the computer's displays is in this view, if that display is shown.
    func place(_ p: CGPoint, on display: News.DisplayID) -> CGPoint? {
        guard port.ready, let i = desk.ids.firstIndex(of: display) else { return nil }
        return desk.whole(p, on: i).map(port.onScreen)
    }

    /// The display in one of the streams, and the stream a display is in.
    func display(_ stream: Int) -> News.DisplayID? { desk.ids.indices.contains(stream) ? desk.ids[stream] : nil }
    func stream(_ display: News.DisplayID) -> Int? { desk.ids.firstIndex(of: display) }

    /// The display under a place in this view; nil beside them.
    func display(at p: CGPoint) -> News.DisplayID? {
        guard port.ready else { return nil }
        let whole = port.inPicture(p)
        return desk.places.firstIndex { $0.contains(whole) }.flatMap(display)
    }

    /// Where a place in this view is on one display, or its nearest edge.
    func spot(_ p: CGPoint, on display: News.DisplayID) -> CGPoint? { stream(display).flatMap { desk.part(port.inPicture(p), of: $0) } }

    override func layoutSubviews() {
        super.layoutSubviews()
        ink.frame = bounds
        if bounds.size != port.size { arrange() }
    }

    private func arrange() {
        fingers.cancel()
        settle()
        let filled = port.ready && port.zoom > 1 && abs(port.zoom - port.filling) < 0.01
        port.fit(bounds.size, video: desk.size)
        if filled || session.fill { fill(true) } else { viewChanged() }
    }

    /// Up to all four edges, or all of it at once.
    func fill(_ on: Bool) {
        guard port.ready else { return }
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        if on {
            let at = port.onScreen(port.pointer)
            port.pinch(port.filling, from: at, to: at)
            port.follow()
        } else {
            port.pinch(1, from: middle, to: middle)
        }
        viewChanged()
    }

    // MARK: Sharp text: the exact picture of a still screen, over its video

    fileprivate nonisolated struct Part: Decodable, Sendable {
        var at: UInt64
        var x: Double, y: Double, w: Double, h: Double, fw: Double, fh: Double
        var png: Data?
        /// 0..1 of the picture.
        var place: CGRect { CGRect(x: x / fw, y: y / fh, width: w / fw, height: h / fh) }
        var id: String { "\(at) \(x) \(y)" }
    }

    private func showExact() {
        var changed = false
        for i in desk.places.indices where i < panes.count { changed = showExact(panes[i], Int32(i)) || changed }
        #if DEBUG
        if changed { accessibilityValue = panes.prefix(desk.places.count).contains { $0.exact.isHidden } ? nil : "Exact" } // For the tests.
        #endif
    }

    /// Whether it came or went.
    private func showExact(_ pane: Pane, _ stream: Int32) -> Bool {
        let now = glass_sharp_now(session.id, stream)
        let hidden = now == 0 || now != pane.exactAt
        let changed = pane.exact.isHidden != hidden
        if changed { pane.exact.isHidden = hidden }
        guard now != 0, now != pane.exactAt, now != pane.exactComing else { return changed }
        pane.exactComing = now
        let have = pane.parts.map(\.part.at).max() ?? 0
        Task { [id = session.id, held = pane.parts] in
            let got = await Native.off { () -> [(part: Part, image: CGImage)]? in
                guard let raw = glass_sharp(id, stream, have) else { return nil }
                defer { glass_free(raw) }
                guard let all = try? JSONDecoder().decode([Part].self, from: Data(String(cString: raw).utf8)) else { return nil }
                var out: [(part: Part, image: CGImage)] = []
                for p in all {
                    if let png = p.png {
                        guard let source = CGDataProvider(data: png as CFData), let image = CGImage(pngDataProviderSource: source, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
                        var bare = p
                        bare.png = nil
                        out.append((bare, image))
                    } else if let had = held.first(where: { $0.part.id == p.id }) {
                        out.append(had)
                    } else {
                        return nil
                    }
                }
                return out
            }
            pane.exactComing = 0
            guard let got, let newest = got.map(\.part.at).max() else {
                (pane.parts, pane.exactAt) = ([], 0)
                return
            }
            (pane.parts, pane.exactAt) = (got, newest)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pane.exact.sublayers = got.map { _, image in
                let l = CALayer()
                l.contents = image
                l.minificationFilter = .trilinear
                return l
            }
            pane.placeParts()
            CATransaction.commit()
        }
        return changed
    }

    // MARK: Zooming in to type

    /// How large things are while typing, of how large they are over there.
    private static let readable: CGFloat = 0.85
    private static let glide = 0.3
    private var gliding: (from: (zoom: CGFloat, offset: CGPoint), to: (zoom: CGFloat, offset: CGPoint), since: Double)?
    /// The zoom before typing, and the one made for it: any other since is the person's own.
    private var typing: (before: CGFloat, zoom: CGFloat)?

    /// Close enough to read what's typed, at the text cursor (or the pointer: it just clicked there).
    func zoomToType(_ caret: CGPoint?) {
        guard port.ready, pointsWidth > 0, !fingers.down else { return }
        let k = port.shown.width / pointsWidth
        let mine = typing == nil && k < Self.readable * 0.9
        guard mine || typing != nil || port.zoom > 1.01 else { return }
        settle()
        glide {
            if mine {
                let before = port.zoom, at = port.onScreen(caret ?? port.pointer)
                port.pinch(before * Self.readable / k, from: at, to: at)
                typing = (before, port.zoom)
            }
            port.follow(caret)
        }
    }

    func doneTyping() {
        guard let t = typing else { return }
        typing = nil
        settle()
        guard abs(port.zoom - t.zoom) < 0.01 else { return }
        glide {
            let at = port.onScreen(port.pointer)
            port.pinch(t.before, from: at, to: at)
        }
    }

    // MARK: Following an agent

    /// Whoever moves about in the picture themselves isn't pulled away from it for this long.
    private static let handsOff = 8.0
    private var touched = -Double.infinity
    /// The zoom before following, and the one made for it: any other since is the person's own.
    private var looking: (before: CGFloat, zoom: CGFloat)?

    /// An agent works at `at` (0..1 of the picture): closer, with that in the middle.
    func look(at: CGPoint) {
        guard port.ready, typing == nil, !session.keyboard, !ink.drawing, CACurrentMediaTime() - touched > Self.handsOff else { return }
        settle()
        glide {
            if let l = looking, abs(port.zoom - l.zoom) < 0.01 { return port.follow(at) }
            let before = looking == nil ? port.zoom : 1
            // Closer on a small screen, where all of it at once is tiny.
            port.pinch(max(port.zoom, min(bounds.width, bounds.height) < 500 ? 2.6 : 2), from: port.onScreen(at), to: CGPoint(x: bounds.midX, y: bounds.midY))
            looking = (before, port.zoom)
        }
    }

    /// As it was, unless someone zoomed since.
    func lookBack() {
        guard let l = looking else { return }
        looking = nil
        settle()
        guard abs(port.zoom - l.zoom) < 0.01 else { return }
        glide {
            let at = port.onScreen(port.pointer)
            port.pinch(l.before, from: at, to: at)
        }
    }

    /// They asked to be taken there.
    func handsFree() { touched = -.infinity }

    /// Goes where `change` puts the picture, in a moment.
    private func glide(_ change: () -> Void) {
        let from = (zoom: port.zoom, offset: port.offset)
        change()
        let to = (zoom: port.zoom, offset: port.offset)
        guard from != to else { return }
        if UIAccessibility.isReduceMotionEnabled { return viewChanged() }
        port.between(from, to, 0)
        gliding = (from, to, CACurrentMediaTime())
    }

    /// There already: fingers don't wait for it.
    private func settle() {
        guard let g = gliding else { return }
        gliding = nil
        port.between(g.from, g.to, 1)
        viewChanged()
    }

    private func glideOn() {
        guard let g = gliding else { return }
        let t = min(1, (CACurrentMediaTime() - g.since) / Self.glide)
        if t >= 1 { return settle() }
        port.between(g.from, g.to, 1 - pow(1 - t, 3))
        viewChanged()
    }

    func passing(_ on: Bool) {
        fingers.passing = on
        pad.fingers.passing = on
    }

    /// What the keyboard and the keys above it cover.
    func covered(_ height: CGFloat) {
        settle()
        port.keyboard(covers: height)
        viewChanged()
    }

    func viewChanged() {
        guard port.ready else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let shown = port.shown
        for (pane, r) in zip(panes, desk.places) {
            pane.place(CGRect(origin: port.onScreen(r.origin), size: CGSize(width: r.width * shown.width, height: r.height * shown.height)))
        }
        placeArrow()
        CATransaction.commit()
        ink.place()
        session.zoomed(port.zoom)

        // More than what's shown needn't be sent.
        let scale = session.tools.displays.density(traitCollection.displayScale)
        let sizes = desk.places.map { [Int(($0.width * shown.width * scale).rounded()), Int(($0.height * shown.height * scale).rounded())] }
        guard sizes != said else { return }
        sayShown?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.said = sizes
            self?.session.control(["t": "viewport", "streams": sizes])
        }
        sayShown = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.shownAfter, execute: item)
    }

    /// Each connection is told anew.
    func sayAgain() {
        said = []
        viewChanged()
    }

    // MARK: The pointer, drawn here: it moves with the finger, not a network's trip later

    func pointer(_ m: News.Message) {
        guard let id = m.id, let w = m.w, let h = m.h, w > 0, h > 0, w <= 512, h <= 512,
              let data = m.rgba.flatMap({ Data(base64Encoded: $0) }), data.count == w * h * 4,
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        let scale = max(0.5, m.scale ?? 1)
        if shapes.count > 64 { shapes = [:] }
        shapes[id] = Shape(image: image, size: CGSize(width: Double(w) / scale, height: Double(h) / scale), hot: CGPoint(x: (m.hx ?? 0) / Double(w), y: (m.hy ?? 0) / Double(h)))
        shape = nil
    }

    /// An arrow like a computer's own, until it sends its own.
    private static let arrowShape: Shape = {
        let size = CGSize(width: 16, height: 23)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let p = UIBezierPath()
            for (i, at) in [(0, 0), (0, 17), (4.2, 13.2), (7, 19.6), (9.8, 18.4), (7, 12.2), (12.4, 12)].enumerated() {
                let at = CGPoint(x: at.0 + 1.5, y: at.1 + 1.5)
                i == 0 ? p.move(to: at) : p.addLine(to: at)
            }
            p.close()
            p.lineJoinStyle = .round
            p.lineWidth = 2.4
            UIColor.white.setStroke()
            p.stroke()
            UIColor.black.setFill()
            p.fill()
        }
        return Shape(image: image.cgImage!, size: size, hot: CGPoint(x: 1.5 / 16, y: 1.5 / 23))
    }()

    @objc private func tick(_ link: CADisplayLink) {
        if fingers.down || pad.fingers.down || pen.down {
            settle()
            touched = CACurrentMediaTime()
        }
        glideOn()
        roll(link.targetTimestamp - link.timestamp)
        guard port.ready, session.live else {
            arrow.isHidden = true
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        showExact()
        CATransaction.commit()
        var c = GlassCursor()
        let known = glass_cursor(session.id, &c)
        let baked = !known || c.flags & 4 != 0
        let mine = CACurrentMediaTime() - pointed < 0.7 || fingers.down || pad.fingers.down
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if baked {
            // It's in the picture, a moment behind; on a trackpad the one here leads.
            wear(Self.arrowShape, 0)
            arrow.isHidden = !session.trackpad || !session.canInput || session.tools.input.captured
        } else {
            if let own = shapes[c.shape] { wear(own, c.shape) } else { wear(Self.arrowShape, 0) }
            arrow.isHidden = !(mine || c.flags & 1 != 0)
            // Moved by someone over there, or by what's running.
            if !mine, c.flags & 1 != 0, let at = desk.whole(CGPoint(x: CGFloat(c.x), y: CGFloat(c.y)), on: Int(c.stream)), at.distance(port.pointer) > 0.0005 { port.pointer = at.clamped }
        }
        placeArrow()
    }

    private func wear(_ s: Shape, _ id: UInt32) {
        guard shape != id else { return }
        shape = id
        arrow.contents = s.image
        arrow.anchorPoint = s.hot
        arrow.bounds.size = s.size
    }

    private func placeArrow() {
        arrow.position = port.onScreen(port.pointer)
        // As large as over there, but never too small to find.
        let k = pointsWidth > 0 ? port.shown.width / pointsWidth : 1
        let size = min(max(k, 0.72), 1.6)
        arrow.setAffineTransform(CGAffineTransform(scaleX: size, y: size))
    }

    // MARK: From the gestures

    func move(_ to: CGPoint) {
        pointed = CACurrentMediaTime()
        let (stream, at) = desk.find(to)
        session.move(at, on: stream)
        // Not off a display, where there's none beside it.
        if desk.places.count > 1, let p = desk.whole(at, on: stream) { port.pointer = p }
        if !fingers.trackpad || !fingers.down { placeArrowNow() }
    }

    private func placeArrowNow() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeArrow()
        CATransaction.commit()
    }

    /// Keys held in the key row, for this click.
    private var held: [Int32] = []

    func press(_ button: MouseButton) {
        session.keys.forget()
        held = session.takeHeld()
        held.forEach { session.key($0, true) }
        session.pointer(1, button.rawValue, 0, 0)
        (button == .right ? thud : tap).impactOccurred()
    }

    func release(_ button: MouseButton) {
        session.pointer(2, button.rawValue, 0, 0)
        held.reversed().forEach { session.key($0, false) }
        held = []
        pointed = CACurrentMediaTime()
        tappedAt = pointed
    }

    func scroll(_ by: CGVector) {
        pointed = CACurrentMediaTime()
        let points = pointsWidth > 0 ? pointsWidth / port.shown.width : 1
        // Beside the picture, fingers go as far as on a laptop's trackpad.
        let k = pad.fingers.down || padRolling ? 1.6 : points
        scrollPoints(by.dx * k, by.dy * k)
    }

    func scrollPoints(_ dx: CGFloat, _ dy: CGFloat) {
        let s: CGFloat = reverseScroll ? -1 : 1
        session.pointer(3, 0, Float(dx * s), Float(dy * s))
    }

    private var padRolling = false

    func fling(_ speed: CGVector) {
        guard hypot(speed.dx, speed.dy) > 120 else { return }
        session.gesture(4, .began)
        padRolling = pad.fingers.down
        // Along the way it was going, not a little aside too.
        rolling = abs(speed.dy) > abs(speed.dx) * 2 ? CGVector(dx: 0, dy: speed.dy) : abs(speed.dx) > abs(speed.dy) * 2 ? CGVector(dx: speed.dx, dy: 0) : speed
    }

    func stopRolling() {
        if rolling != .zero { session.gesture(4, .ended) }
        rolling = .zero
        padRolling = false
    }

    /// Slows down as everything that scrolls on this device does.
    private func roll(_ dt: Double) {
        guard rolling != .zero else { return }
        scroll(CGVector(dx: rolling.dx * dt, dy: rolling.dy * dt))
        let slower = pow(0.998, dt * 1000)
        rolling = CGVector(dx: rolling.dx * slower, dy: rolling.dy * slower)
        if hypot(rolling.dx, rolling.dy) < 12 { stopRolling() }
    }

    func swipe(_ to: Swipe) {
        guard session.canInput else { return }
        thud.impactOccurred()
        session.with(Shortcut.swipe(to, session.os)) {}
    }

    /// (`GESTURE_*` in crates/glass-proto.)
    func gesture(_ g: PadGesture) {
        pointed = CACurrentMediaTime()
        switch g {
        case .zoom(let phase, let by): session.gesture(0, phase, by)
        case .rotate(let phase, let by): session.gesture(1, phase, by)
        case .smartZoom: session.gesture(2, .ended)
        case .scroll(let phase): session.gesture(3, phase)
        case .showDesktop, .apps:
            thud.impactOccurred()
            session.gesture(g == .apps ? 6 : 5, .ended)
        case .lookUp:
            tap.impactOccurred()
            session.with([Key.control, Key.command, Key.letter("d")]) {}
        }
    }

    // Three fingers are the computer's, not this device's undo.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    func letGo() {
        fingers.cancel()
        pad.fingers.cancel()
        pen.gone()
        pressing.forEach(release)
        pressing = []
        touching = []
    }

    // MARK: Fingers

    override var canBecomeFirstResponder: Bool { true }

    private func points() -> [CGPoint] { touching.map { $0.location(in: self) } }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopRolling()
        if !session.keys.isFirstResponder { becomeFirstResponder() }
        for t in touches {
            if t.type == .indirectPointer { return pressed(t, event) }
            if t.type == .pencil {
                // The hand that holds it was there first.
                fingers.cancel()
                pad.fingers.cancel()
                touching = []
                pen.began(t)
                continue
            }
            if pen.palm.holds(t.majorRadius, t.timestamp) { continue }
            pen.gone()
            touching.append(t)
            fingers.down(points(), t.timestamp)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type == .pencil { pen.moved(t, event) }
        guard let t = touches.first(where: { $0.type != .pencil }) else { return }
        if t.type == .indirectPointer { return pointed(t.location(in: self)) }
        if touches.contains(where: touching.contains) { fingers.move(points(), t.timestamp) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            if t.type == .indirectPointer { return unpressed() }
            if t.type == .pencil {
                pen.ended(t)
                continue
            }
            guard touching.contains(t) else { continue }
            touching.removeAll { $0 === t }
            fingers.up(points(), t.timestamp)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.contains(where: { $0.type == .pencil }) { pen.gone() }
        touching = []
        fingers.cancel()
        unpressed()
    }

    // MARK: A real mouse or trackpad: where it points is where it is

    private var pressing: [MouseButton] = []

    private func pointed(_ at: CGPoint) {
        // Captured, it says itself how far it went (`MouseCapture`).
        guard port.ready, !session.tools.input.captured else { return }
        pen.gone()
        port.pointer = port.inPicture(at).clamped
        move(port.pointer)
        placeArrowNow()
    }

    private func pressed(_ t: UITouch, _ event: UIEvent?) {
        pointed(t.location(in: self))
        let mask = event?.buttonMask ?? .primary
        if session.tools.input.captured { return }
        button(mask.contains(.secondary) ? .right : mask.contains(.button(3)) ? .middle : .left, true)
    }

    func button(_ b: MouseButton, _ down: Bool) {
        guard pressing.contains(b) != down else { return }
        if down {
            pressing.append(b)
            press(b)
        } else {
            pressing.removeAll { $0 == b }
            release(b)
        }
    }

    private func unpressed() {
        if session.tools.input.captured { return }
        pressing.forEach(release)
        pressing = []
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard !ink.drawing, !pen.hovered(g) else { return }
        if g.state == .began || g.state == .changed { pointed(g.location(in: self)) }
    }

    @objc private func wheeled(_ g: UIPanGestureRecognizer) {
        let by = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        if ink.drawing || session.tools.input.captured { return }
        pointed = CACurrentMediaTime()
        scrollPoints(-by.x, -by.y)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        // The computer's own is drawn where it is.
        session.canInput ? .hidden() : nil
    }

    // MARK: Keys

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = session.hardware.began(presses)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = session.hardware.ended(presses)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = session.hardware.ended(presses)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }
}

/// The trackpad under the picture. A light follows the finger.
final class PadView: UIView {
    private unowned let screen: ScreenView
    private(set) lazy var fingers = Gestures(screen.port, out: screen, beside: true, later: ScreenView.later)
    private var touching: [UITouch] = []
    private var lights: [UITouch: CALayer] = [:]

    init(_ screen: ScreenView) {
        self.screen = screen
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = 28
        isAccessibilityElement = true
        accessibilityLabel = "Trackpad"
        accessibilityHint = "Slide to move the pointer, tap to click"
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { nil }

    private func points() -> [CGPoint] { touching.map { $0.location(in: self) } }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        screen.stopRolling()
        for t in touches {
            // The hand that holds a pencil over the picture lies here.
            if t.type == .direct, screen.pen.palm.holds(t.majorRadius, t.timestamp) { continue }
            touching.append(t)
            fingers.down(points(), t.timestamp)
            light(t)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        fingers.move(points(), t.timestamp)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for t in touches { lights[t]?.position = t.location(in: self) }
        CATransaction.commit()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where touching.contains(t) {
            touching.removeAll { $0 === t }
            fingers.up(points(), t.timestamp)
            fade(t)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touching.forEach(fade)
        touching = []
        fingers.cancel()
    }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    private func light(_ t: UITouch) {
        let glow = CAGradientLayer()
        glow.type = .radial
        let color = UIColor(resource: .accent)
        glow.colors = [color.withAlphaComponent(0.34).cgColor, color.withAlphaComponent(0).cgColor]
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        glow.bounds.size = CGSize(width: 170, height: 170)
        glow.position = t.location(in: self)
        layer.addSublayer(glow)
        lights[t] = glow
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.5
        grow.duration = 0.18
        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
        glow.add(grow, forKey: nil)
    }

    private func fade(_ t: UITouch) {
        guard let glow = lights.removeValue(forKey: t) else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.35)
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { glow.removeFromSuperlayer() } }
        glow.opacity = 0
        CATransaction.commit()
    }
}

/// One display's place: its video, and the exact picture of it on top.
private final class Pane {
    let layer = CALayer()
    let video = AVSampleBufferDisplayLayer()
    let exact = CALayer()
    var parts: [(part: ScreenView.Part, image: CGImage)] = []
    /// The picture held, and the one on its way.
    var exactAt: UInt64 = 0
    var exactComing: UInt64 = 0

    init() {
        video.videoGravity = .resize
        exact.isHidden = true
        layer.borderColor = UIColor.black.cgColor
        layer.addSublayer(video)
        layer.addSublayer(exact)
    }

    func place(_ r: CGRect) {
        guard layer.frame != r else { return }
        layer.frame = r
        guard video.frame != layer.bounds else { return }
        video.frame = layer.bounds
        exact.frame = layer.bounds
        placeParts()
    }

    func placeParts() {
        let size = layer.bounds.size
        for (l, p) in zip(exact.sublayers ?? [], parts) {
            let r = p.part.place
            l.frame = CGRect(x: r.minX * size.width, y: r.minY * size.height, width: r.width * size.width, height: r.height * size.height)
        }
    }
}

/// Decoded pictures on their way to the screen, from the network's thread: each display's to
/// its own place.
nonisolated final class Pictures: Sendable {
    private let reels: [Reel]

    init(_ renderers: [AVSampleBufferVideoRenderer]) { reels = renderers.map(Reel.init) }

    /// Called with each picture, borrowed.
    static let take: GlassOnPicture = { context, stream, picture in
        guard let context else { return }
        let to = Unmanaged<Pictures>.fromOpaque(context).takeUnretainedValue()
        guard to.reels.indices.contains(Int(stream)) else { return }
        to.reels[Int(stream)].show(Unmanaged<CVPixelBuffer>.fromOpaque(picture).takeUnretainedValue())
    }

    /// The last one, to remember the computer by.
    func image() -> UIImage? { reels[0].image() }
    /// How large a display's pictures come, in pixels.
    func size(_ stream: Int) -> CGSize? { reels.indices.contains(stream) ? reels[stream].size : nil }
}

private nonisolated final class Reel: @unchecked Sendable {
    // Both are only used by one thread at a time: `glass_show` calls no two at once.
    private let renderer: AVSampleBufferVideoRenderer
    private var format: CMVideoFormatDescription?
    private let lock = NSLock()
    private var last: CVPixelBuffer?

    init(_ renderer: AVSampleBufferVideoRenderer) { self.renderer = renderer }

    func show(_ picture: CVPixelBuffer) {
        lock.withLock { last = picture }
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: picture) }) != true {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: picture, formatDescriptionOut: &format)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: picture, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let first = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary])?.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        // The app was away: iOS took the layer's pictures back.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    var size: CGSize? {
        lock.withLock { last }.map { CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
    }

    func image() -> UIImage? {
        guard let picture = lock.withLock({ last }) else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(picture, options: nil, imageOut: &image)
        return image.map { UIImage(cgImage: $0) }
    }
}
