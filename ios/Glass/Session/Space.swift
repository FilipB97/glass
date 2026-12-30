import SwiftUI

extension GeometryProxy {
    /// The whole screen or window, with what the device's edges need kept clear.
    var whole: CGSize { CGSize(width: size.width + safeAreaInsets.leading + safeAreaInsets.trailing, height: size.height + safeAreaInsets.top + safeAreaInsets.bottom) }
    var edges: Arrangement.Edges { .init(top: safeAreaInsets.top, leading: safeAreaInsets.leading, bottom: safeAreaInsets.bottom, trailing: safeAreaInsets.trailing) }

    /// Where the device is bent right now, in the whole screen's coordinates.
    var fold: CGRect? {
        #if DEBUG
        if let fold = Debug.fold(whole) { return fold }
        #endif
        // The fold's own API came with Xcode 27.1.
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            guard let bend = reservedRegions(kind: .division).first(where: \.isActive) else { return nil }
            return bend.frame.offsetBy(dx: safeAreaInsets.leading, dy: safeAreaInsets.top)
        }
        #endif
        return nil
    }
}

#if DEBUG
/// To see layouts without the device: `-GlassFold horizontal`, `-GlassCanvas 669x951`,
/// `-GlassEdges 12,0,20,60` (top, leading, bottom, trailing), `-GlassOpen 127.0.0.1:21777`.
enum Debug {
    static func argument(_ name: String) -> String? { UserDefaults.standard.string(forKey: name) }

    static func fold(_ size: CGSize) -> CGRect? {
        switch argument("GlassFold") {
        case "horizontal": CGRect(x: 0, y: size.height / 2 - 12, width: size.width, height: 24)
        case "vertical": CGRect(x: size.width / 2 - 12, y: 0, width: 24, height: size.height)
        default: nil
        }
    }

    /// Tests on a simulator only ever meet their own test computer. (It shares this Mac's
    /// network, so the real ones around would be listed, looked at and even opened.) From the
    /// first `-GlassOpen 127.0.0.1:…` on, for launches without it too; `-GlassAlone NO` undoes it.
    static let alone: Bool = {
        #if targetEnvironment(simulator)
        if argument("GlassAlone") == nil, argument("GlassOpen")?.hasPrefix("127.0.0.1") == true { UserDefaults.standard.set(true, forKey: "GlassAlone") }
        return UserDefaults.standard.bool(forKey: "GlassAlone")
        #else
        return false
        #endif
    }()

    /// `-GlassDemo YES`: a few computers to look at.
    static var demo: [Computer]? {
        guard UserDefaults.standard.bool(forKey: "GlassDemo") else { return nil }
        func c(_ name: String, _ os: String, _ online: Bool?, _ place: String) -> Computer {
            Computer(id: name, name: name, os: os, online: online, ways: online == true ? [Way(kind: .saved, dns: name)] : [], place: place, needsTailscale: online == nil, kept: [.link(key: name)])
        }
        return [c("Studio", "macos", true, "This Wi-Fi"), c("MacBook Pro", "macos", true, "Your account"), c("Mac mini", "macos", true, "Tailscale"), c("Gaming PC", "windows", nil, ""), c("Home server", "linux", true, "Tailscale"), c("Office PC", "windows", false, ""), c("iMac", "macos", true, "Your account"), c("ThinkPad X1", "linux", true, "Tailscale")]
    }

    /// `-GlassAsleep <host>`: one computer, asleep, that the test host at that address wakes
    /// (with `-GlassToken`), and then stands in for.
    static var asleep: Computer? {
        guard argument("GlassAsleep") != nil else { return nil }
        let known = UserDefaults.standard.bool(forKey: "GlassNoMacs") ? "stranger" : "office-pc"
        Store.macs["office-pc"] = ["02:00:00:00:00:02"]
        return Computer(id: "saved:\(known)", name: "Office PC", os: "windows", online: false, ways: [], place: "This Wi-Fi", kept: [.address(id: known, dns: known)])
    }
    static var helpers: [Computer] {
        [Computer(id: "helper", name: "Mac mini", os: "macos", online: true, ways: [Way(kind: .saved, dns: "http://\(argument("GlassAsleep") ?? "")")], place: "")]
    }
    private static var looks = 0
    static func awake() async -> Opening? {
        looks += 1
        guard looks > 3, var target = try? await Native.resolve(argument("GlassAsleep") ?? "") else { return nil }
        target.token = argument("GlassToken")
        return Opening(id: "saved:office-pc", name: "Office PC", target: target)
    }

    static var edges: EdgeInsets {
        let e = argument("GlassEdges")?.split(separator: ",").compactMap { Double($0) } ?? []
        return e.count == 4 ? EdgeInsets(top: e[0], leading: e[1], bottom: e[2], trailing: e[3]) : EdgeInsets()
    }

    static var canvas: CGSize? {
        guard let parts = argument("GlassCanvas")?.split(separator: "x").compactMap({ Double($0) }), parts.count == 2 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }
}
#endif
