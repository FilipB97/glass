import CoreGraphics

/// Fits the computer's screen into its place on this one, and zooms and pans it here. In points.
final class Viewport {
    static let maxZoom: CGFloat = 8

    private(set) var size = CGSize.zero
    /// The picture at zoom 1: as big as fits, in the middle.
    private(set) var fitted = CGRect.zero
    private(set) var zoom: CGFloat = 1
    /// How far in it goes: further with several displays, each a part of the picture.
    var most = maxZoom
    private(set) var offset = CGPoint.zero
    /// What the on-screen keyboard leaves of the height.
    private var visible: CGFloat = 0

    /// The pointer, 0..1 of the picture.
    var pointer = CGPoint(x: 0.5, y: 0.5)

    var ready: Bool { fitted.width > 0 }
    /// The picture's size as it's shown.
    var shown: CGSize { CGSize(width: fitted.width * zoom, height: fitted.height * zoom) }
    /// The zoom at which the picture leaves no edge empty.
    var filling: CGFloat { ready ? min(most, max(size.width / fitted.width, size.height / fitted.height)) : 1 }

    func fit(_ size: CGSize, video: CGSize) {
        self.size = size
        guard video.width > 0, video.height > 0, size.width > 0, size.height > 0 else { return }
        let scale = min(size.width / video.width, size.height / video.height)
        let (w, h) = (video.width * scale, video.height * scale)
        fitted = CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
        if visible <= 0 || visible > size.height || covered == 0 { visible = size.height }
        place(zoom, offset)
    }

    private var covered: CGFloat = 0

    /// Makes room for the keyboard, keeping the pointer in sight.
    func keyboard(covers: CGFloat) {
        covered = covers
        visible = size.height - covers
        let at = onScreen(pointer).y
        let hidden = covers > 0 && at > visible * 0.8
        place(zoom, CGPoint(x: offset.x, y: hidden ? offset.y - (at - visible * 0.6) : offset.y))
    }

    func onScreen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: offset.x + (fitted.minX + p.x * fitted.width) * zoom, y: offset.y + (fitted.minY + p.y * fitted.height) * zoom)
    }
    /// 0..1 of the picture, wherever on the screen.
    func inPicture(_ p: CGPoint) -> CGPoint {
        CGPoint(x: ((p.x - offset.x) / zoom - fitted.minX) / fitted.width, y: ((p.y - offset.y) / zoom - fitted.minY) / fitted.height)
    }

    /// Zooms so that what was under the fingers at `from` is under them at `to`.
    func pinch(_ newZoom: CGFloat, from: CGPoint, to: CGPoint) {
        let z = min(max(newZoom, 1), most)
        place(z, CGPoint(x: to.x - (from.x - offset.x) / zoom * z, y: to.y - (from.y - offset.y) / zoom * z))
    }

    func reset() { place(1, .zero) }

    /// A zoom and a place part of the way to another.
    func between(_ from: (zoom: CGFloat, offset: CGPoint), _ to: (zoom: CGFloat, offset: CGPoint), _ t: CGFloat) {
        place(from.zoom + (to.zoom - from.zoom) * t, CGPoint(x: from.offset.x + (to.offset.x - from.offset.x) * t, y: from.offset.y + (to.offset.y - from.offset.y) * t))
    }

    /// Pans just enough to keep the pointer (or something else) comfortably in sight.
    func follow(_ what: CGPoint? = nil) {
        let mx = size.width * 0.18, my = visible * 0.18
        let at = onScreen(what ?? pointer)
        place(zoom, CGPoint(
            x: offset.x + max(0, mx - at.x) - max(0, at.x - (size.width - mx)),
            y: offset.y + max(0, my - at.y) - max(0, at.y - (visible - my))
        ))
    }

    /// No panning past the picture's edges; where it's smaller than its place, it's in the middle.
    private func place(_ zoom: CGFloat, _ at: CGPoint) {
        self.zoom = zoom
        offset = CGPoint(
            x: axis(at.x, fitted.minX, fitted.width, size.width, size.width, zoom),
            y: axis(at.y, fitted.minY, fitted.height, size.height, visible, zoom)
        )
    }

    private func axis(_ at: CGFloat, _ start: CGFloat, _ size: CGFloat, _ whole: CGFloat, _ seen: CGFloat, _ zoom: CGFloat) -> CGFloat {
        let shown = size * zoom
        // Up out of the keyboard's way, if it's in it.
        if shown <= seen { return min((whole - shown) / 2 - start * zoom, seen - shown - start * zoom) }
        return min(max(at, seen - shown - start * zoom), -start * zoom)
    }
}
