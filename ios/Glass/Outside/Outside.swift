import AppIntents
import BackgroundTasks
import CoreSpotlight
import SwiftUI
import WidgetKit

/// Keeps what's shown outside the app true: the widgets, the share sheet's list, Siri's and
/// Spotlight's computers, the icon's menu. They're seen only while the app isn't, so it's
/// written when the app goes away.
enum Outside {
    /// iOS decides when, four times an hour at the very most: the computers are looked at again for the widgets.
    static let look = "dev.glassdesk.app.look"
    /// The computer a session is connected to.
    static var live: String?
    private static var last: Board?
    private static var named: [String: String]?
    /// The pictures that are out there, each by the one it was made from.
    private static var pictures: [String: ObjectIdentifier] = [:]

    static func went(_ phase: ScenePhase, _ home: HomeModel) {
        switch phase {
        case .active: Mailman.shared.check(home)
        case .background:
            publish(home)
            askToLook()
        default: publish(home)
        }
    }

    static func board(_ home: HomeModel, before: Board) -> Board {
        let opened = Store.opened
        let was = Dictionary(before.cards.map { ($0.id, $0) }) { a, _ in a }
        let cards = home.computers.compactMap { c -> Card? in
            // Someone else's on this Wi-Fi is no computer of theirs until it's opened.
            guard opened[c.id] != nil || !c.kept.isEmpty || c.ways.contains(where: { $0.kind == .account }) else { return nil }
            var card = Card(id: c.id, name: c.name, symbol: DeviceKind.of(model: Store.models[c.id], name: c.name, os: c.os).symbol, opened: opened[c.id])
            if home.live == c.id {
                (card.online, card.seen) = (true, .now)
            } else if let online = c.online, let checked = home.checked {
                (card.online, card.seen) = (online, checked)
            } else if let old = was[c.id] {
                (card.online, card.seen) = (old.online, old.seen)
            }
            if let (at, s) = Stats.last(c.id) {
                (card.cpu, card.memory, card.diskFree, card.battery, card.plugged, card.measured) = (s.cpu, s.memoryFraction, s.diskFree, s.battery, s.plugged, at)
            } else if let old = was[c.id] {
                (card.cpu, card.memory, card.diskFree, card.battery, card.plugged, card.measured) = (old.cpu, old.memory, old.diskFree, old.battery, old.plugged, old.measured)
            }
            return card
        }
        return Board(cards: (cards + (home.heardAccount ? [] : missing(before, cards))).sorted(by: Board.order))
    }

    /// The account's, while its website doesn't answer: not gone, only not heard of.
    static func missing(_ before: Board, _ now: [Card]) -> [Card] {
        before.cards.filter { old in old.id.hasPrefix("key:") && !now.contains { $0.id == old.id || $0.name == old.name } }
    }

    static func publish(_ home: HomeModel) {
        guard Shared.folder != nil else { return }
        let before = last ?? Board.read()
        // Not looked yet (it was only just opened): what's there is better than half a list.
        guard home.looked else { return hidePictures() }
        let board = board(home, before: before)
        last = board
        let drew = putPictures(board)
        guard board != before || drew else { return }
        board.write()
        WidgetCenter.shared.reloadAllTimelines()
        icon(board)
        let names = Dictionary(board.cards.map { ($0.id, $0.name) }) { a, _ in a }
        guard names != named else { return }
        named = names
        ControlCenter.shared.reloadAllControls()
        GlassShortcuts.updateAppShortcutParameters()
        Task {
            let all = CSSearchableIndex.default()
            try? await all.deleteAppEntities(ofType: ComputerEntity.self)
            try? await all.indexAppEntities(board.cards.map(ComputerEntity.init))
        }
    }

    // MARK: Pictures

    static var mayShowPictures: Bool { Store.previews && !AppLock.on }

    private static func hidePictures() {
        if !mayShowPictures, let folder = Snapshots.folder, FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.removeItem(at: folder)
            pictures = [:]
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// True if any changed.
    private static func putPictures(_ board: Board) -> Bool {
        guard let folder = Snapshots.folder else { return false }
        let files = FileManager.default
        guard mayShowPictures else {
            pictures = [:]
            guard files.fileExists(atPath: folder.path) else { return false }
            try? files.removeItem(at: folder)
            return true
        }
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        var changed = false
        var keep = Set<String>()
        // Those a widget could show. The rest aren't worth the time while the app goes away.
        for card in board.cards.prefix(12) {
            guard let file = Snapshots.file(card.id), let image = Previews.image(card.id) else { continue }
            keep.insert(file.lastPathComponent)
            guard pictures[card.id] != ObjectIdentifier(image) else { continue }
            let width = min(700, image.size.width)
            let size = CGSize(width: width, height: width * image.size.height / max(1, image.size.width))
            guard let jpeg = image.preparingThumbnail(of: size)?.jpegData(compressionQuality: 0.7),
                  (try? jpeg.write(to: file, options: [.atomic, .completeFileProtection])) != nil else { continue }
            pictures[card.id] = ObjectIdentifier(image)
            changed = true
        }
        for old in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !keep.contains(old.lastPathComponent) {
            try? files.removeItem(at: old)
            changed = true
        }
        return changed
    }

    // MARK: The icon's menu

    static let iconAction = "open"

    private static func icon(_ board: Board) {
        UIApplication.shared.shortcutItems = board.cards.filter { $0.opened != nil }.prefix(4).map {
            UIApplicationShortcutItem(type: iconAction, localizedTitle: $0.name, localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: $0.symbol), userInfo: ["id": $0.id as NSString])
        }
    }

    static func chose(_ item: UIApplicationShortcutItem) {
        if item.type == iconAction, let id = item.userInfo?["id"] as? String { Wanted.shared.id = id }
    }

    // MARK: While the app is away

    private static func askToLook() {
        Task {
            // Nobody has a widget: nothing to look for.
            guard let widgets = try? await WidgetCenter.shared.currentConfigurations(), !widgets.isEmpty else { return }
            let ask = BGAppRefreshTaskRequest(identifier: look)
            ask.earliestBeginDate = .now + 15 * 60
            try? BGTaskScheduler.shared.submit(ask)
        }
    }

    static func lookAgain(_ home: HomeModel) async {
        askToLook()
        // One that's open keeps its own picture, while it's on the screen.
        guard home.session == nil || UIApplication.shared.applicationState == .background else { return }
        await home.lookOnce()
        publish(home)
    }

    // MARK: Opening one

    static func unlocked() async {
        while AppLock.shared.locked, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(250)) }
    }

    /// The computer with this id, once there's a way to it; it takes a moment to find one. After
    /// that, as it is. Nil: it's not in the list.
    static func find(_ id: String, _ home: HomeModel, within: Duration = .seconds(12)) async -> Computer? {
        let end = ContinuousClock.now + within
        while ContinuousClock.now < end, !Task.isCancelled {
            if let c = known(id, home.computers), !c.ways.isEmpty || c.needsTailscale { return c }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return known(id, home.computers)
    }

    /// Only by its id. A name proves nothing: two computers can share one, and what was shared
    /// must never go to the other. (The list also comes in bit by bit, so the other can be there first.)
    static func known(_ id: String, _ list: [Computer]) -> Computer? { list.first { $0.id == id } }
}

extension DeviceKind {
    var symbol: String {
        switch self {
        case .macbook: "macbook"
        case .laptop: "laptopcomputer"
        case .imac: "desktopcomputer"
        case .mini: "macmini"
        case .studio: "macstudio"
        case .macPro: "macpro.gen3"
        case .tower: "pc"
        case .server: "server.rack"
        case .display: "desktopcomputer"
        }
    }
}

/// The home screen, opening what was asked for from outside.
struct OpensWanted: ViewModifier {
    let home: HomeModel
    /// Closes what's over the home screen: a computer can't open under a sheet.
    let clear: () -> Void
    @State private var looking: String?
    private let wanted = Wanted.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let looking {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Looking for \(looking)…").font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .glassEffect()
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .accessibilityElement(children: .combine)
                }
            }
            .task(id: wanted.id) { await open() }
    }

    private func open() async {
        guard let id = wanted.id else { return }
        await Outside.unlocked()
        guard !Task.isCancelled else { return }
        defer { if wanted.id == id { wanted.id = nil } }
        if home.session?.id == id { return }
        clear()
        // The session that's open leaves by itself (SessionScreen).
        for _ in 0..<30 where home.session != nil { try? await Task.sleep(for: .milliseconds(100)) }
        let name = Board.read().cards.first { $0.id == id }?.name
        let slow = Task {
            try await Task.sleep(for: .milliseconds(400))
            withAnimation { looking = name ?? "your computer" }
        }
        let found = await Outside.find(id, home)
        slow.cancel()
        withAnimation { looking = nil }
        guard !Task.isCancelled else { return }
        if let found { home.open(found) } else { home.say = "\(name ?? "That computer") isn’t in your list any more." }
    }
}

/// The icon's menu, and Apple's token for notifications, come to the app this way only.
final class OutsideDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { Outside.chose(item) }
        let c = UISceneConfiguration(name: nil, sessionRole: session.role)
        c.delegateClass = OutsideScene.self
        return c
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Bell.shared.registered(.success(token.map { String(format: "%02x", $0) }.joined()))
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Bell.shared.registered(.failure(Problem("This device couldn’t sign up with Apple’s notification service.")))
    }
}

final class OutsideScene: NSObject, UIWindowSceneDelegate {
    func windowScene(_ scene: UIWindowScene, performActionFor item: UIApplicationShortcutItem) async -> Bool {
        Outside.chose(item)
        return true
    }
}
