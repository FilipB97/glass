import Network
import SwiftUI

/// Sending less: a smaller picture, for slow or capped networks. The opposite of sharp text.
enum LowData: String, CaseIterable, Identifiable {
    case off
    /// Only on a network that's in Low Data Mode.
    case auto
    case on
    var id: Self { self }
}

/// Which of its screens or windows are shown here, and how.
@Observable
final class DisplayTools: SessionTool {
    /// Low data's picture has this share of this screen's pixels each way (`LOW_DATA_SCALE` in web/main.js).
    private static let lowDataScale: CGFloat = 0.6

    /// A window that can be shown on its own.
    nonisolated struct Window: Decodable, Identifiable, Equatable, Sendable {
        var id: News.DisplayID
        var app: String
        var bundle: String?
        var title = ""
        var width: Int?
        var height: Int?

        private enum Keys: String, CodingKey { case id, app, bundle, title, width, height }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(News.DisplayID.self, forKey: .id)
            app = try c.decode(String.self, forKey: .app)
            bundle = try? c.decodeIfPresent(String.self, forKey: .bundle)
            title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
            width = try? c.decodeIfPresent(Int.self, forKey: .width)
            height = try? c.decodeIfPresent(Int.self, forKey: .height)
        }
    }

    /// An app, with what it has open: in the order its frontmost window has.
    struct App: Identifiable, Equatable {
        var id: String
        var name: String
        var windows: [Window]
    }

    /// How the connection is, in numbers.
    struct Numbers: Equatable {
        var fps = 0
        var mbps = 0.0
        var delay = 0
        var codec = ""
        var sizes: [CGSize] = []

        var speed: String { mbps < 10 ? "\(mbps.formatted(.number.precision(.fractionLength(1)))) Mbps" : "\(Int(mbps.rounded())) Mbps" }
        var resolution: String { sizes.map { "\(Int($0.width)) × \(Int($0.height))" }.joined(separator: " + ") }
        /// As people know them: "avc1.64002a" is H.264.
        var format: String {
            let c = codec.lowercased()
            return c.contains("hevc") || c.contains("hvc") || c.contains("hev1") || c.contains("265") ? "HEVC" : c.contains("av01") || c == "av1" ? "AV1" : c.isEmpty ? "" : "H.264"
        }
    }

    @ObservationIgnored unowned let session: SessionModel
    let screenUse: ScreenUse

    private(set) var previews: [News.DisplayID: UIImage] = [:]
    /// Nil: not heard yet.
    private(set) var apps: [App]?
    private(set) var icons: [String: UIImage] = [:]
    private(set) var numbers = Numbers()
    var showsNumbers = Store.numbers { didSet { Store.numbers = showsNumbers } }

    var lowData = Store.lowData {
        didSet {
            Store.lowData = lowData
            overruled = false
            watchNetwork()
            // It asks for full size.
            if lowData == .on, session.sharp { session.sharp = false }
            settle()
        }
    }
    /// This network is in Low Data Mode.
    private(set) var constrained = false
    /// Sharp text was asked for anyway, on this network.
    @ObservationIgnored private var overruled = false
    @ObservationIgnored private var wasSaving = false
    @ObservationIgnored private var network: NWPathMonitor?

    /// Little is sent now.
    var saving: Bool { lowData == .on || (lowData == .auto && constrained && !overruled) }

    @ObservationIgnored private var live = false
    @ObservationIgnored private var resized: Task<Void, Never>?
    @ObservationIgnored private var shown: [News.DisplayID] = []

    init(_ session: SessionModel) {
        self.session = session
        screenUse = ScreenUse { [unowned session] in session.control($0) }
        wasSaving = saving
    }

    // MARK: The connection

    func connected(_ welcome: Abilities) {
        live = true
        apps = nil
        measure()
        screenUse.connected(answers: welcome.has("extend_ack"))
        watchNetwork()
    }

    func disconnected() {
        live = false
        resized?.cancel()
        // Still live: it's this device that's leaving.
        screenUse.disconnected(leaving: session.live)
        network?.cancel()
        network = nil
    }

    func went(_ phase: ScenePhase) { if phase == .active { sized() } }

    func got(_ m: ToolMessage) {
        switch m.t {
        case "layout": screenUse.laidOut()
        case "extended":
            struct Extended: Decodable { var on: Bool }
            if let e: Extended = m.read() { screenUse.extended(e.on) }
        case "thumbs":
            Task {
                let new = await Native.off { () -> [(News.DisplayID, UIImage)] in
                    struct Thumbs: Decodable { struct One: Decodable { var id: News.DisplayID; var png: Data }; var thumbs: [One] }
                    return (m.read(Thumbs.self)?.thumbs ?? []).compactMap { t in UIImage(data: t.png)?.preparingForDisplay().map { (t.id, $0) } }
                }
                if !new.isEmpty { previews.merge(new) { $1 } }
            }
        case "windows":
            Task {
                let (windows, new) = await Native.off { () -> ([Window], [String: UIImage]) in
                    struct Windows: Decodable { var windows: [Window]; var icons: [String: String]? }
                    guard let w = m.read(Windows.self) else { return ([], [:]) }
                    return (w.windows, (w.icons ?? [:]).compactMapValues(Self.icon))
                }
                let now = Self.apps(windows)
                if now != apps { apps = now }
                icons.merge(new) { $1 }
            }
        default: break
        }
    }

    func failed(_ why: String) { screenUse.failed(why) }

    /// Told with each of the session's news.
    func count(_ n: News) {
        if shown != session.desk.ids {
            shown = session.desk.ids
            sized()
        }
        guard showsNumbers, n.status == .live else { return }
        let sizes = shown.indices.compactMap { session.screen.pictures.size($0) }
        let now = Numbers(fps: Int(n.stats.fps), mbps: n.stats.mbps, delay: Int(n.stats.ms), codec: n.stats.codec, sizes: sizes)
        if now != numbers { numbers = now }
    }

    /// `data:image/png;base64,…`
    nonisolated static func icon(_ url: String) -> UIImage? {
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...])).flatMap(UIImage.init)?.preparingForDisplay()
    }

    static func apps(_ windows: [Window]) -> [App] {
        var all: [App] = []
        for w in windows {
            let id = w.bundle ?? w.app
            if let at = all.firstIndex(where: { $0.id == id }) { all[at].windows.append(w) } else { all.append(App(id: id, name: w.app, windows: [w])) }
        }
        return all
    }

    // MARK: What's shown

    func askForPreviews() { if live { session.control(["t": "thumbs"]) } }
    func askForWindows() { if live, session.tools.welcome.has("windows") { session.control(["t": "listWindows"]) } }

    func show(_ id: News.DisplayID) { session.control(["t": "selectDisplay", "id": id.value]) }
    func showAll() { session.control(["t": "showAll"]) }
    func show(_ w: Window) { session.control(["t": "selectWindow", "id": w.id.value]) }

    // MARK: This screen as one of the computer's

    var canExtend: Bool { session.tools.welcome.owns("extend") }
    /// There's something to gain: its display has another shape than this screen.
    var canFit: Bool {
        guard session.tools.welcome.owns("fit") else { return false }
        if screenUse.fits { return true }
        guard !shares.isEmpty, let d = session.displays.first(where: { $0.main == true }) ?? session.displays.first,
              let w = d.width, let h = d.height, w > 0, h > 0 else { return false }
        let (mine, its) = (area.width / area.height, CGFloat(w) / CGFloat(h))
        return abs(mine - its) >= its * 0.03
    }
    var shares: [CGFloat] { ScreenUse.shares(area) }
    /// The picture is this whole tablet's: nothing of its own along the top.
    var edgeToEdge: Bool { screenUse.kind != .none && UIDevice.current.userInterfaceIdiom == .pad }

    func use(_ kind: ScreenUse.Kind) {
        measure()
        let ids = session.desk.ids
        let displays = Set(session.displays.map(\.id))
        let before: ScreenUse.Before? = ids.count > 1 ? .all : ids.first.map { displays.contains($0) ? .display($0) : .window($0) }
        screenUse.use(kind, before: before, displays: displays)
    }

    /// Where the picture can be, in this device's pixels.
    private(set) var area = CGSize.zero

    private func measure() {
        guard let window = UIApplication.shared.window else { return }
        let new = Self.area(window.bounds.size, clear: window.safeAreaInsets, whole: UIDevice.current.userInterfaceIdiom == .pad, scale: window.traitCollection.displayScale)
        if new != area { area = new }
    }

    /// A phone's camera and home bar are kept clear of, as much on the other side: the picture is in the middle.
    static func area(_ size: CGSize, clear: UIEdgeInsets, whole: Bool, scale: CGFloat) -> CGSize {
        let (x, y) = whole ? (0, 0) : (max(clear.left, clear.right), max(clear.top, clear.bottom))
        return CGSize(width: max(1, size.width - 2 * x) * scale, height: max(1, size.height - 2 * y) * scale)
    }

    /// This screen turned, or the window on it has a new size: once it stays that way. (In the
    /// background iOS tries on other sizes, for its pictures of the app.)
    func sized() {
        resized?.cancel()
        resized = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, live, UIApplication.shared.applicationState == .active else { return }
            measure()
            screenUse.room(area, scale: UIApplication.shared.window?.traitCollection.displayScale ?? 2, showing: session.desk.ids, displays: Set(session.displays.map(\.id)))
        }
    }

    // MARK: Low data

    /// How many pixels a point is worth sending, on a screen that has `scale` of them.
    func density(_ scale: CGFloat) -> CGFloat { saving ? max(1, scale * Self.lowDataScale) : scale }

    /// Sharp text was turned on: that wins.
    func sharpened() {
        if lowData == .on { lowData = .off }
        if saving { overruled = true }
        settle()
    }

    private func watchNetwork() {
        guard live, lowData == .auto else {
            network?.cancel()
            network = nil
            return
        }
        guard network == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let now = path.isConstrained
            Task { @MainActor in self?.network(constrained: now) }
        }
        monitor.start(queue: .main)
        network = monitor
    }

    func network(constrained now: Bool) {
        guard now != constrained else { return }
        constrained = now
        overruled = false
        settle()
    }

    /// Sharp text goes or comes back, and the picture gets its size.
    private func settle() {
        guard saving != wasSaving else { return }
        wasSaving = saving
        session.restSharp(saving)
        session.screen.sayAgain()
    }
}

/// Everything about displays, behind one line.
struct DisplayMenu: View {
    let tool: DisplayTools

    var body: some View {
        Button("Displays and windows…", systemImage: "display.2") { tool.session.tools.sheet = .displays }
    }
}

struct DisplayOverlay: View {
    let tool: DisplayTools
    let picture: CGRect

    var body: some View {
        ZStack(alignment: .topLeading) {
            GeometryReader { place in
                Color.clear.onChange(of: place.size) { tool.sized() }
            }
            .allowsHitTesting(false).accessibilityHidden(true)
            if tool.showsNumbers, tool.session.live, tool.session.picture, picture.height > 60 {
                let at = tool.session.desk.fitted(in: picture)
                NumbersPanel(tool: tool).padding(8).offset(x: max(at.minX, clear.left), y: max(at.minY, clear.top))
            }
        }
    }

    private var clear: UIEdgeInsets { UIApplication.shared.window?.safeAreaInsets ?? .zero }
}

/// The connection's numbers, small and out of the way: touches go through it.
private struct NumbersPanel: View {
    let tool: DisplayTools

    var body: some View {
        let n = tool.numbers
        VStack(alignment: .leading, spacing: 1) {
            Text("\(n.fps) fps · \(n.speed) · \(n.delay) ms")
            Text([n.resolution, n.format].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
        }
        .font(.caption2.monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(.black.opacity(0.66), in: .rect(cornerRadius: 10))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection")
        .accessibilityValue("\(n.fps) frames a second, \(n.speed), \(n.delay) milliseconds behind, \(n.resolution), \(n.format)")
    }
}
