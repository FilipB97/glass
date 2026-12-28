import Observation
import UIKit

/// A picture of a computer, as its own system has it.
nonisolated struct Portrait: Sendable {
    /// Trimmed to what's drawn. Its display, if it has one, is cut out: what it showed last goes behind.
    var image: UIImage
    /// Where that is, 0..1.
    var display: CGRect?
}

/// Macs send a picture of the very model they are. Kept here, one for each.
enum Portraits {
    @Observable final class Held { fileprivate(set) var all: [String: Portrait] = [:] }
    private static let held = Held()
    /// Read already, or being read: each is once.
    private static var asked: [String: Int] = [:]
    private static var count = 0

    private nonisolated static let dir = URL.applicationSupportDirectory.appending(path: "portraits", directoryHint: .isDirectory)
    private nonisolated static func file(_ id: String) -> URL { dir.appending(path: Data(id.utf8).base64URL.suffix(120) + ".png") }

    /// Nil until it has been read, which isn't waited for: every dot of it is looked at.
    static func portrait(_ id: String) -> Portrait? {
        if let p = held.all[id] { return p }
        if asked[id] == nil { take(id) { try? Data(contentsOf: file(id)) } }
        return nil
    }

    static func keep(_ png: Data, for id: String) {
        guard png.count < 2_000_000 else { return }
        take(id, kept: { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); try? png.write(to: file(id), options: .atomic) }) { png }
    }

    static func remove(_ id: String) {
        (held.all[id], asked[id]) = (nil, nil)
        try? FileManager.default.removeItem(at: file(id))
    }

    /// Only the latest for a computer counts, and none once it's removed.
    private static func take(_ id: String, kept: (@Sendable () -> Void)? = nil, _ png: @escaping @Sendable () -> Data?) {
        count += 1
        let mine = count
        asked[id] = mine
        Task {
            let p = await Task.detached(priority: .userInitiated) { png().flatMap(read) }.value
            guard let p, asked[id] == mine else { return }
            held.all[id] = p
            kept?()
        }
    }

    nonisolated static func read(_ png: Data) -> Portrait? {
        guard let image = UIImage(data: png)?.cgImage, image.width <= 1024, image.height <= 1024 else { return nil }
        let (w, h) = (image.width, image.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return px.withUnsafeMutableBytes { raw -> Portrait? in
            guard let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return nil }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let p = raw.bindMemory(to: UInt8.self)
            // Without the empty margins (a shadow is no part of it).
            var (x0, y0, x1, y1) = (w, h, -1, -1)
            for y in 0..<h { for x in 0..<w where p[(y * w + x) * 4 + 3] > 200 { (x0, x1, y0, y1) = (min(x0, x), max(x1, x), min(y0, y), max(y1, y)) } }
            guard x1 - x0 > 16, y1 - y0 > 8 else { return nil }
            // Its display is blue, whatever Mac it is, with black around it.
            func blue(_ x: Int, _ y: Int) -> Bool {
                let i = (y * w + x) * 4
                return Int(p[i + 2]) > Int(p[i]) + 28 && p[i + 2] > 60
            }
            var display: CGRect?
            // (Not through the middle: there's a notch at the top of some.)
            let (mx, my) = (x0 + (x1 - x0) * 3 / 10, y0 + (y1 - y0) * 2 / 5)
            if blue(mx, my) {
                var (l, r, t, b) = (mx, mx, my, my)
                while l > x0, blue(l - 1, my) { l -= 1 }
                while r < x1, blue(r + 1, my) { r += 1 }
                while t > y0, blue(mx, t - 1) { t -= 1 }
                while b < y1, blue(mx, b + 1) { b += 1 }
                if r - l > (x1 - x0) / 2, b - t > (y1 - y0) / 3 {
                    for y in t...b { for x in l...r where blue(x, y) { for k in 0..<4 { p[(y * w + x) * 4 + k] = 0 } } }
                    let (fw, fh) = (CGFloat(x1 - x0 + 1), CGFloat(y1 - y0 + 1))
                    display = CGRect(x: CGFloat(l - x0) / fw, y: CGFloat(t - y0) / fh, width: CGFloat(r - l + 1) / fw, height: CGFloat(b - t + 1) / fh)
                }
            }
            guard let cut = c.makeImage()?.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)) else { return nil }
            return Portrait(image: UIImage(cgImage: cut), display: display)
        }
    }
}
