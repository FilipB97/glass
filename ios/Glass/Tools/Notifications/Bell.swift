import SwiftUI
import UIKit
import UserNotifications

/// Notifications on this device, from every computer that may send them: Apple's permission and
/// token, where each computer sends to, and what a tap or an answer does. (A session's own part,
/// telling the computer, is `NotificationTools`.)
@Observable
final class Bell: NSObject {
    static let shared = Bell()

    enum Permission { case unknown, notAsked, allowed, denied }
    private(set) var permission = Permission.unknown
    /// By their key. Those forgotten here are in it until they've heard.
    private(set) var all: [String: Correspondent] = [:]

    /// The session on the screen.
    @ObservationIgnored weak var session: SessionModel?
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var waiting: [CheckedContinuation<String, any Error>] = []
    @ObservationIgnored private var tidying = false
    private var center: UNUserNotificationCenter { .current() }

    /// The ones that may send, by name.
    var computers: [Correspondent] { all.values.filter { $0.over == nil }.sorted { ($0.name.lowercased(), $0.host) < ($1.name.lowercased(), $1.host) } }

    /// At launch. Asks nobody for anything.
    func start() {
        all = Dictionary(Mailbox.all().map { ($0.host, $0) }) { a, _ in a }
        center.delegate = self
        // Letting someone in takes an unlocked device.
        let yes = UNNotificationAction(identifier: "yes", title: "Allow", options: .authenticationRequired, icon: UNNotificationActionIcon(systemImageName: "checkmark"))
        func no(_ title: String) -> UNNotificationAction { UNNotificationAction(identifier: "no", title: title, options: .destructive, icon: UNNotificationActionIcon(systemImageName: "xmark")) }
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Slip.category("connect")!, actions: [yes, no("Deny")], intentIdentifiers: []),
            UNNotificationCategory(identifier: Slip.category("agent")!, actions: [yes, no("Don’t Allow")], intentIdentifiers: []),
        ])
        // Apple may change the token: known by the time a computer is asked to use it.
        if !computers.isEmpty { register() }
    }

    func went(_ phase: ScenePhase) {
        guard phase == .active else { return }
        Mailbox.unread = 0
        center.setBadgeCount(0)
        Task {
            await look()
            await tidy()
        }
    }

    private func look() async {
        let now: Permission = switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
        if now != permission { permission = now }
    }

    /// Apple's question, the first time. False: turned down, now or before.
    func ask() async throws -> Bool {
        _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        await look()
        return permission == .allowed
    }

    func allowed() async -> Bool {
        await look()
        return permission == .allowed
    }

    // MARK: Who may send

    private func keep(_ c: Correspondent) throws {
        guard all[c.host] != c else { return }
        guard Mailbox.keep(c) else { throw Problem("This device couldn’t keep a key.") }
        all[c.host] = c
    }

    func change(_ host: String, _ change: (inout Correspondent) -> Void) throws {
        guard var c = all[host] else { return }
        change(&c)
        try keep(c)
    }

    /// The computer, with an address that's good for this device now.
    func ready(_ host: String, id: String, name: String, target: Target) async throws -> Correspondent {
        let token = try await deviceToken()
        var c = all[host] ?? Correspondent(host: host, id: id, name: name)
        if c.over != nil { c = Correspondent(host: host, id: id, name: name) }
        if c.endpoint == nil || c.token != token { (c.endpoint, c.token) = (try await address(token, host), token) }
        (c.id, c.name) = (id, name)
        let way = Self.plain(target)
        c.ways = [way] + c.ways.filter { $0 != way }.prefix(4)
        if let proof = Native.proof(target.dns) { c.proofs[target.dns] = proof }
        try keep(c)
        return c
    }

    func remove(_ host: String) {
        all[host] = nil
        Mailbox.remove(host)
        clear(host)
        if all.isEmpty { UIApplication.shared.unregisterForRemoteNotifications() }
    }

    /// Everything it said is seen.
    func clear(_ host: String) {
        center.getDeliveredNotifications { shown in
            let ids = shown.map(\.request).filter { $0.content.userInfo[Slip.computer] as? String == host }.map(\.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// The list's ways to each: an answer may go another way than the session did.
    func know(_ computers: [Computer]) {
        for c in computers where !c.ways.isEmpty {
            for known in all.values where known.id == c.id && known.over == nil {
                let now = c.ways.map { Self.plain($0.target(c.name)) }
                let ways = Array((now + known.ways.filter { !now.contains($0) }).prefix(5))
                guard ways != known.ways else { continue }
                let proofs = c.ways.filter { $0.remote == nil }.compactMap { way in Native.proof(way.dns).map { (way.dns, $0) } }
                try? change(known.host) { $0.ways = ways; $0.proofs.merge(proofs) { $1 } }
            }
        }
    }

    /// A way there and no more: what lets this device in isn't needed to answer.
    private static func plain(_ t: Target) -> Data {
        let coder = JSONEncoder()
        coder.outputFormatting = .sortedKeys
        return (try? coder.encode(Target(name: t.name, dns: t.dns, remote: t.remote, at: t.at))) ?? Data()
    }

    /// Forgotten in the list: it's told to stop, now or as soon as it can be reached.
    func forget(_ id: String) {
        for c in all.values where c.id == id && c.over == nil { stop(c.host) }
    }

    func stop(_ host: String) {
        clear(host)
        guard all[host]?.key != nil else { return remove(host) }
        try? change(host) { $0.over = .now }
        Task { await tidy() }
    }

    private func tidy() async {
        guard !tidying else { return }
        tidying = true
        defer { tidying = false }
        for c in all.values {
            guard let since = c.over else { continue }
            // (An answer of any kind will do: it may have forgotten this device by itself.)
            if since.timeIntervalSinceNow < -30 * 86_400 { remove(c.host) } else if await act(c, ["what": "off"]) != nil, all[c.host]?.over != nil { remove(c.host) }
        }
        // Nobody left who should: whoever still tries is told this device is gone.
        if computers.isEmpty, !all.isEmpty { UIApplication.shared.unregisterForRemoteNotifications() }
    }

    // MARK: Apple's token, and glassdesk.dev's address for it

    private func register() {
        #if DEBUG
        if Debug.argument("GlassPushToken") != nil { return }
        #endif
        UIApplication.shared.registerForRemoteNotifications()
    }

    private func deviceToken() async throws -> String {
        #if DEBUG
        if let token = Debug.argument("GlassPushToken") { return token }
        #endif
        if let token { return token }
        return try await withCheckedThrowingContinuation { c in
            waiting.append(c)
            register()
            guard waiting.count == 1 else { return }
            Task {
                try? await Task.sleep(for: .seconds(20))
                registered(.failure(Problem("Apple’s notification service didn’t answer. Try again in a moment.")))
            }
        }
    }

    func registered(_ r: Result<String, any Error>) {
        if case .success(let token) = r { self.token = token }
        let all = waiting
        waiting = []
        for w in all { w.resume(with: r) }
    }

    /// Where a computer sends what's for this device: the site seals the token into it, for that
    /// computer's key alone, and keeps nothing (site/src/push.js).
    private func address(_ token: String, _ host: String) async throws -> String {
        var base = Native.base
        #if DEBUG
        base = Debug.argument("GlassPushSite") ?? base
        #endif
        struct Answer: Decodable { var to: String }
        var r = URLRequest(url: URL(string: base + "/api/push/address")!, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["token": token, "sandbox": Self.sandbox, "key": host])
        guard let (data, response) = try? await URLSession.shared.data(for: r) else { throw Problem("Couldn’t reach glassdesk.dev. Check this device’s connection.") }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let a = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw Problem("glassdesk.dev can’t send notifications right now. Try again later.")
        }
        return "\(Native.base)/api/push?to=\(a.to)"
    }

    /// Apple has two services: builds from Xcode are known to the one for testing.
    private static let sandbox: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url) else { return false }
        // A property list inside a signed envelope.
        let text = String(decoding: data, as: Unicode.ASCII.self)
        return text.firstMatch(of: /<key>aps-environment<\/key>\s*<string>development<\/string>/) != nil
        #endif
    }()

    // MARK: From a notification

    /// Nil: it couldn't be reached. False: too late.
    private func act(_ c: Correspondent, _ what: [String: Any]) async -> Bool? {
        var what = what
        what["key"] = c.key ?? ""
        guard let data = try? JSONSerialization.data(withJSONObject: what) else { return nil }
        let ways = c.ways.compactMap { try? JSONDecoder().decode(Target.self, from: $0) }
        // Every way at once: someone is waiting, and one that's no good from here takes its time.
        return await withTaskGroup(of: Bool?.self) { group in
            for way in ways { group.addTask { try? await Native.act(way, data, proof: c.proofs[way.dns]) } }
            var heard: Bool?
            for await r in group {
                if r == true { return true }
                heard = heard ?? r
            }
            return heard
        }
    }

    private func answer(_ host: String, _ what: String, _ id: UInt64, _ yes: Bool) async {
        guard let c = all[host], c.over == nil else { return }
        let done = await act(c, ["what": what, "id": id, "yes": yes])
        guard done != true else { return }
        let note = UNMutableNotificationContent()
        note.title = done == nil ? "Couldn’t reach \(c.name)" : "Too late to answer"
        note.body = done == nil ? "Open Glass to answer there." : "It was answered already, or nobody did in time."
        note.sound = .default
        note.threadIdentifier = host
        note.userInfo = [Slip.computer: host]
        try? await center.add(UNNotificationRequest(identifier: "late-\(what)-\(id)", content: note, trigger: nil))
    }

    /// A notification was tapped: its computer.
    private func open(_ host: String) {
        guard let c = all[host] else { return }
        // Here already.
        if let session, !session.left, session.opening.id == c.id || session.tools.welcome.push == host { return }
        Wanted.shared.id = c.id
    }

    fileprivate func tapped(_ slip: [String: String], _ action: String) async {
        guard let host = slip[Slip.computer] else { return }
        switch action {
        case "yes", "no":
            guard let what = slip[Slip.what], let id = slip[Slip.id].flatMap(UInt64.init) else { return }
            await answer(host, what, id, action == "yes")
        case UNNotificationDefaultActionIdentifier: open(host)
        default: break
        }
    }

    /// Looking at that computer: it shows what it has to say itself.
    fileprivate func seeing(_ host: String?) -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        Mailbox.unread = 0
        center.setBadgeCount(0)
        return session.map { $0.live && $0.tools.welcome.push == host } ?? false
    }
}

extension Bell: @preconcurrency UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        // (Apple's own part may be in there too, which isn't text.)
        let slip = Dictionary(response.notification.request.content.userInfo.compactMap { k, v in (k as? String).flatMap { k in (v as? String).map { (k, $0) } } }) { a, _ in a }
        let action = response.actionIdentifier
        // The app has until this is called, open or not.
        Task {
            await tapped(slip, action)
            done()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done(seeing(notification.request.content.userInfo[Slip.computer] as? String) ? [] : [.banner, .list, .sound])
    }
}
