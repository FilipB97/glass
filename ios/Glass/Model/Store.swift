import Foundation
import Observation
import UIKit

/// What the app remembers between visits. (Passes and tokens are the native side's, in its own files.)
enum Store {
    private static let defaults = UserDefaults.standard

    static var tailnet: [TailnetComputer] {
        get { read("tailnet") }
        set { write("tailnet", newValue) }
    }
    static var linked: [LinkedComputer] {
        get { read("linked") }
        set { write("linked", newValue) }
    }
    /// When each computer was last opened, by its id in the list.
    static var opened: [String: Date] {
        get { defaults.dictionary(forKey: "opened") as? [String: Date] ?? [:] }
        set { defaults.set(newValue, forKey: "opened") }
    }

    /// What each says it is ("Mac mini"), to draw it by.
    static var models: [String: String] {
        get { defaults.dictionary(forKey: "models") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "models") }
    }

    /// What each can be woken by, by its name on the tailnet or on its Wi-Fi (`NetworkCards`).
    static var macs: [String: [String]] {
        get { defaults.dictionary(forKey: "macs") as? [String: [String]] ?? [:] }
        set { defaults.set(newValue, forKey: "macs") }
    }

    /// One finger moves the pointer like a laptop's trackpad; nil: never chosen.
    static var trackpad: Bool? {
        get { defaults.object(forKey: "trackpad") as? Bool }
        set { defaults.set(newValue, forKey: "trackpad") }
    }
    static var reverseScroll: Bool {
        get { defaults.bool(forKey: "reverseScroll") }
        set { defaults.set(newValue, forKey: "reverseScroll") }
    }
    static var sound: Bool {
        get { defaults.object(forKey: "sound") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "sound") }
    }
    /// Computers shown with sharp text.
    static func sharp(_ t: Target) -> Bool { defaults.stringArray(forKey: "sharp")?.contains(t.dns) == true }
    static func sharp(_ t: Target, _ on: Bool) {
        let others = (defaults.stringArray(forKey: "sharp") ?? []).filter { $0 != t.dns }
        defaults.set(on ? others + [t.dns] : others, forKey: "sharp")
    }
    static var zoomToType: Bool {
        get { defaults.object(forKey: "zoomToType") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "zoomToType") }
    }
    static var autocorrect: Bool {
        get { defaults.bool(forKey: "autocorrect") }
        set { defaults.set(newValue, forKey: "autocorrect") }
    }
    /// A smaller picture, for slow networks.
    static var lowData: LowData {
        get { defaults.string(forKey: "lowData").flatMap(LowData.init) ?? .off }
        set { defaults.set(newValue.rawValue, forKey: "lowData") }
    }
    /// The connection's numbers, over the picture.
    static var numbers: Bool {
        get { defaults.bool(forKey: "numbers") }
        set { defaults.set(newValue, forKey: "numbers") }
    }
    /// The gestures were explained once.
    static var explained: Bool {
        get { defaults.bool(forKey: "explained") }
        set { defaults.set(newValue, forKey: "explained") }
    }
    /// The list shows each computer's screen as it was last.
    static var previews: Bool {
        get { defaults.object(forKey: "previews") as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: "previews")
            if !newValue { Previews.removeAll() }
        }
    }

    /// A computer let this device in: listed from now on. (Ones at an address the native side keeps.)
    static func opened(_ target: Target, name: String, os: String) {
        if let remote = target.remote, remote.count == 2 {
            linked = linked.filter { $0.key != remote[1] } + [LinkedComputer(key: remote[1], base: remote[0], name: name, os: os)]
        } else if target.at == nil {
            let host = String((target.dns.components(separatedBy: "://").last ?? "").prefix { $0 != "/" && $0 != ":" })
            if host.hasSuffix(".ts.net") {
                tailnet = tailnet.filter { $0.dns != host } + [TailnetComputer(dns: host, name: name, os: os)]
            }
        }
    }

    static func forget(_ computer: Computer) {
        Bell.shared.forget(computer.id)
        for kept in computer.kept {
            FaceUnlock.forget(kept)
            switch kept {
            case .address(let id, let dns): Native.forget(id: id, dns: dns)
            case .tailnet(let dns):
                tailnet = tailnet.filter { $0.dns != dns }
                Native.forget(id: "", dns: dns)
            case .link(let key):
                linked = linked.filter { $0.key != key }
                Native.forget(id: "", dns: "remote:\(key.prefix(12))")
            }
        }
        for key in NetworkCards.keys(computer.id) { macs[key] = nil }
        opened[computer.id] = nil
        models[computer.id] = nil
        Previews.remove(computer.id)
        Portraits.remove(computer.id)
        Stats.forget(computer.id)
    }

    private static func read<T: Decodable>(_ key: String) -> [T] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([T].self, from: $0) } ?? []
    }
    private static func write<T: Encodable>(_ key: String, _ items: [T]) { defaults.set(try? JSONEncoder().encode(items), forKey: key) }
}

/// Each computer's screen as it was last: small, only on this device, and closed whenever the
/// device is locked. A view that shows one is drawn again when it changes.
enum Previews {
    private static let dir = URL.cachesDirectory.appending(path: "previews", directoryHint: .isDirectory)
    private static let held = NSCache<NSString, UIImage>()
    /// Which picture each computer sent, by its own name for it.
    private static var hashes: [String: String] = [:]
    private static let news = News()

    @Observable final class News { var changes = 0 }

    private static func file(_ id: String) -> URL {
        dir.appending(path: Data(id.utf8).base64EncodedString().replacing("/", with: "_").suffix(120) + ".jpg")
    }

    static func image(_ id: String) -> UIImage? {
        _ = news.changes
        guard Store.previews else { return nil }
        if let image = held.object(forKey: id as NSString) { return image }
        guard let image = UIImage(contentsOfFile: file(id).path) else { return nil }
        held.setObject(image, forKey: id as NSString)
        return image
    }

    static func keep(_ image: UIImage, for id: String) {
        guard Store.previews else { return }
        let width = min(1000, image.size.width)
        let size = CGSize(width: width, height: width * image.size.height / max(1, image.size.width))
        guard let small = image.preparingThumbnail(of: size) else { return }
        hashes[id] = nil
        put(small, small.jpegData(compressionQuality: 0.75), for: id)
    }

    /// The one a computer sent, if this device has it still.
    static func hash(_ id: String) -> String { hashes[id] ?? "" }

    /// One a computer sent, small already.
    static func keep(_ jpeg: Data, hash: String, for id: String) async {
        guard jpeg.count < 2_000_000, let image = await UIImage(data: jpeg)?.byPreparingForDisplay(), Store.previews else { return }
        hashes[id] = hash
        put(image, jpeg, for: id)
    }

    private static func put(_ image: UIImage, _ jpeg: Data?, for id: String) {
        held.setObject(image, forKey: id as NSString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? jpeg?.write(to: file(id), options: [.atomic, .completeFileProtection])
        news.changes += 1
    }

    static func remove(_ id: String) {
        hashes[id] = nil
        news.changes += 1
        held.removeObject(forKey: id as NSString)
        try? FileManager.default.removeItem(at: file(id))
    }

    static func removeAll() {
        hashes = [:]
        news.changes += 1
        held.removeAllObjects()
        try? FileManager.default.removeItem(at: dir)
    }
}
