import CoreGraphics

/// The displays being shown, as they stand on the desk over there: one picture made of several.
/// Everything here (fingers, zoom, the pointer) is about 0..1 of all of it; only what's sent
/// to the computer is about one display.
nonisolated struct Desk: Equatable, Sendable {
    /// What's shown in each stream, by its number over there.
    private(set) var ids: [News.DisplayID] = []
    /// Where each is, 0..1 of the whole.
    private(set) var places: [CGRect] = []
    /// The whole's: in pixels for one display, in the computer's points for several.
    private(set) var size = CGSize.zero
    /// How wide the whole is in the computer's points; 0: it doesn't say.
    private(set) var points: CGFloat = 0

    init() {}

    init(_ streams: [News.Stream]) {
        guard let first = streams.first, first.width > 0, first.height > 0 else { return }
        ids = streams.map(\.id)
        guard streams.count > 1 else {
            places = [CGRect(x: 0, y: 0, width: 1, height: 1)]
            size = CGSize(width: first.width, height: first.height)
            points = first.pointsWidth
            return
        }
        // Where they stand, or one beside the other if it doesn't say (older computers).
        let known = streams.allSatisfy { $0.pointsWidth > 0 && $0.pointsHeight > 0 }
        var x = 0.0
        let rects = streams.map { s in
            let r = known ? CGRect(x: s.x, y: s.y, width: s.pointsWidth, height: s.pointsHeight) : CGRect(x: x, y: 0, width: max(1, s.width), height: max(1, s.height))
            x += max(1, s.width)
            return r
        }
        let all = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
        places = rects.map { CGRect(x: ($0.minX - all.minX) / all.width, y: ($0.minY - all.minY) / all.height, width: $0.width / all.width, height: $0.height / all.height) }
        size = all.size
        points = known ? all.width : 0
    }

    /// The picture in its place on this screen, before any zoom: as big as fits, in the middle.
    func fitted(in place: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return place }
        let k = min(place.width / size.width, place.height / size.height)
        return CGRect(x: place.midX - size.width * k / 2, y: place.midY - size.height * k / 2, width: size.width * k, height: size.height * k)
    }

    var isEmpty: Bool { places.isEmpty }
    /// How many times wider the whole is than the widest display on it.
    var spread: CGFloat { places.map(\.width).max().map { 1 / $0 } ?? 1 }

    /// A place on one display, on the whole.
    func whole(_ p: CGPoint, on stream: Int) -> CGPoint? {
        guard places.indices.contains(stream) else { return nil }
        let r = places[stream]
        return CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)
    }

    /// The other way around: a place on the whole, on one display or its nearest edge.
    func part(_ p: CGPoint, of stream: Int) -> CGPoint? {
        guard places.indices.contains(stream) else { return nil }
        let r = places[stream]
        return CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height).clamped
    }

    /// The display at a place on the whole, and where on it. Between displays, the nearest edge,
    /// as a pointer stops there over there too.
    func find(_ p: CGPoint) -> (stream: Int, at: CGPoint) {
        var best = (stream: 0, at: p.clamped, off: CGFloat.infinity)
        for (i, r) in places.enumerated() {
            let near = CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
            // As far as it looks: the whole isn't square.
            let off = hypot((near.x - p.x) * size.width, (near.y - p.y) * size.height)
            if off < best.off { best = (i, CGPoint(x: (near.x - r.minX) / r.width, y: (near.y - r.minY) / r.height).clamped, off) }
        }
        return (best.stream, best.at)
    }
}

/// Displays named by where they stand, as in the web viewer: "Left Display", "Bottom Display".
nonisolated func displayNames(_ displays: [News.Display]) -> [News.DisplayID: String] {
    func reach(_ k: (News.Display) -> Double) -> Double { (displays.map(k).max() ?? 0) - (displays.map(k).min() ?? 0) }
    let across = reach { $0.x ?? 0 } >= reach { $0.y ?? 0 }
    let ordered = displays.enumerated().sorted {
        let (a, b) = across ? ($0.element.x ?? 0, $1.element.x ?? 0) : ($0.element.y ?? 0, $1.element.y ?? 0)
        return a == b ? $0.offset < $1.offset : a < b
    }.map(\.element)
    let words = across ? ["Left", "Middle", "Right"] : ["Top", "Middle", "Bottom"]
    var names: [News.DisplayID: String] = [:]
    for (i, d) in ordered.enumerated() {
        names[d.id] = switch ordered.count {
        case 1: d.builtin == true ? "Built-in Display" : "Display"
        case 2: "\(words[i == 0 ? 0 : 2]) Display"
        case 3: "\(words[i]) Display"
        default: "Display \(i + 1)"
        }
    }
    return names
}
