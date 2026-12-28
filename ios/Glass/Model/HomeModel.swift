import Foundation
import Network
import Observation
import UIKit

/// What a session is opened with.
struct Opening: Identifiable, Hashable {
    /// The computer's, in the list: what its card and its preview go by.
    var id: String
    var name: String
    var target: Target
}

@Observable
final class HomeModel {
    private(set) var tailscale = Tailscale.now()
    private(set) var signedIn = Native.signedIn
    /// Waiting for the passkey.
    private(set) var signingIn = false
    /// The first look at everything is done.
    private(set) var looked = false
    /// When everything was last looked at.
    @ObservationIgnored private(set) var checked: Date?
    /// The website said which computers are on the account (or that nobody is signed in).
    @ObservationIgnored private(set) var heardAccount = false
    private(set) var computers: [Computer] = []
    /// The website, over the app, to sign in or say yes.
    var page: URL?
    /// Said once.
    var say: String?
    var session: Opening?
    /// One that's asleep, on its way up.
    var waking: Waking?

    // Each kind of computer as last heard; the list is made of them all.
    private var tailnet = Store.tailnet
    private var account: [AccountComputer] = []
    private var saved: [SavedComputer] = []
    private var near: [NearbyComputer] = []
    /// Tailnet names heard on this Wi-Fi that were asked at once; after that, with the rest.
    @ObservationIgnored private var hinted: Set<String> = []
    private var signing: Task<Void, Never>?
    private var afterTailscale: String?
    /// The one whose details are open: asked every few seconds.
    var focus: String?
    /// When each computer was last looked at, and which are being looked at now.
    @ObservationIgnored private var looks: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var looking: Set<String> = []
    @ObservationIgnored private let network = NWPathMonitor()

    init() { network.start(queue: .global(qos: .utility)) }

    /// The one opened last, if it can be opened now.
    var recent: Computer? {
        #if DEBUG
        if let demo = Debug.demo { return demo[0] }
        #endif
        let opened = Store.opened
        return computers.filter { $0.online != false && opened[$0.id] != nil }.max { opened[$0.id]! < opened[$1.id]! }
    }

    /// While the list is on the screen.
    func watch() async {
        #if DEBUG
        // Those found before it was alone.
        if Debug.alone, !tailnet.isEmpty { Store.tailnet = []; tailnet = []; show() }
        #endif
        async let a: Void = hearNearby()
        async let b: Void = every(15) { await self.refresh() }
        async let c: Void = every(2) { await self.lookAtTailscale() }
        async let d: Void = lookAtScreens()
        _ = await (a, b, c, d)
    }

    private func hearNearby() async {
        #if DEBUG
        if Debug.alone { return }
        #endif
        for await found in nearby() {
            near = found
            show()
            for n in found { learnMacs(n.id, Target(name: n.name, dns: n.dns, at: n.at)) }
            // Known by its tailnet name right away: there it knows whose device this is, and doesn't ask.
            let hints = Set(found.compactMap(tailnetHint)).subtracting(tailnet.filter(\.online).map(\.dns)).subtracting(hinted)
            if tailscale == .on, !hints.isEmpty {
                hinted.formUnion(hints)
                Task { await lookOnTailnet() }
            }
        }
    }

    private func every(_ seconds: Double, _ look: () async -> Void) async {
        while !Task.isCancelled {
            await look()
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    private func lookAtTailscale() async {
        let now = Tailscale.now()
        guard now != tailscale else { return }
        tailscale = now
        show()
        guard now == .on else { return }
        await lookOnTailnet()
        // Tapped while Tailscale was off: on with it.
        if let wanted = afterTailscale {
            afterTailscale = nil
            if let c = computers.first(where: { $0.id == wanted }) { open(c) }
        }
    }

    func refresh() async {
        // Side by side, each shown as it comes in: a slow one holds nothing up.
        async let a: Void = lookAtAccount()
        async let b: Void = lookAtSaved()
        async let c: Void = lookOnTailnet()
        _ = await (a, b, c)
        looked = true
        checked = .now
    }

    /// Everything once, for the widgets, while the app is away. iOS gives it half a minute.
    func lookOnce() async {
        await refresh()
        await withDiscardingTaskGroup { group in
            for c in computers where c.online != false && !looking.contains(c.id) {
                guard let way = c.ways.first else { continue }
                looking.insert(c.id)
                group.addTask { await self.look(c, way) }
            }
        }
    }

    /// The computer that's open and connected right now.
    var live: String? { session.flatMap { $0.id == Outside.live ? $0.id : nil } }

    /// Their screens as they are now, a small picture each when it has changed, and how they're doing.
    private func lookAtScreens() async {
        await withDiscardingTaskGroup { group in
            while !Task.isCancelled {
                for c in computers where looking.count < 3 {
                    guard let way = c.ways.first, c.online != false, !looking.contains(c.id), let every = pause(c, way) else { continue }
                    if let last = looks[c.id], last.duration(to: .now) < every { continue }
                    looking.insert(c.id)
                    group.addTask { await self.look(c, way) }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func look(_ c: Computer, _ way: Way) async {
        if way.remote == nil, let key = NetworkCards.keys(c.id).first { learnMacs(key, way.target(c.name)) }
        // (One that doesn't answer keeps the picture it had.)
        if let seen = try? await Native.peek(way.target(c.name), have: Store.previews ? Previews.hash(c.id) : nil), session == nil || UIApplication.shared.applicationState == .background {
            if let stats = seen.stats { Stats.heard(stats, from: c.id) }
            if let jpeg = seen.jpeg, let hash = seen.hash { await Previews.keep(jpeg, hash: hash, for: c.id) }
        }
        looks[c.id] = .now
        looking.remove(c.id)
    }

    /// How long between two looks at a computer. Finding a way to one far off costs more than the
    /// picture; mobile data costs the person. In Low Data Mode, none.
    private func pause(_ c: Computer, _ way: Way) -> Duration? {
        let path = network.currentPath
        if focus == c.id { return .seconds(way.remote != nil ? 10 : 3) }
        if path.isConstrained { return nil }
        return .seconds(path.isExpensive ? 300 : way.remote != nil ? 90 : 20)
    }

    private func lookAtAccount() async {
        #if DEBUG
        if Debug.alone { return }
        #endif
        // The website not answering changes nothing here.
        let rows: [Native.AccountRow]?
        do { rows = try await Native.accountComputers() } catch { return }
        heardAccount = true
        signedIn = rows != nil
        account = (rows ?? []).map { AccountComputer(key: $0.key, name: $0.name, online: $0.online, nearbyID: Native.nearbyID($0.key)) }
        show()
    }

    private func lookAtSaved() async {
        saved = await Native.saved()
        show()
    }

    /// Any Glass on the tailnet knows the others there, so one is enough: one opened before,
    /// one from the account, which Tailscale has under a name made from its own, or one on this
    /// Wi-Fi that says its name there.
    private func lookOnTailnet() async {
        #if DEBUG
        if Debug.alone { return }
        #endif
        guard tailscale == .on else { return }
        let hints = near.compactMap(tailnetHint)
        let domain = domain ?? hints.first?.split(separator: ".", maxSplits: 1).last.map(String.init)
        let guesses = domain.map { d in account.map { "\(tailnetName($0.name)).\(d)" } } ?? []
        let known = tailnet.sorted { $0.online && !$1.online }.map(\.dns)
        let trusted = Set(known)
        var seen = Set<String>()
        let ask = (known.prefix(6) + hints + guesses).filter { seen.insert($0).inserted }.prefix(12)
        guard !ask.isEmpty else { return }
        let found = await withTaskGroup(of: [TailnetComputer]?.self) { group in
            for dns in ask {
                group.addTask {
                    guard trusted.contains(dns) || isOnTailnet(dns), let all = try? await Native.machines(dns) else { return nil }
                    await NetworkCards.heard(all)
                    let list = all.filter { $0.glass == true }.map {
                        TailnetComputer(dns: $0.dns.trimmingCharacters(in: CharacterSet(charactersIn: ".")), name: $0.name, os: $0.os ?? "", online: $0.online ?? false)
                    }
                    // It answered, even if its own Tailscale couldn't list anyone.
                    return list.isEmpty ? [TailnetComputer(dns: dns, name: String(dns.prefix { $0 != "." }), os: "", online: true)] : list
                }
            }
            for await list in group {
                if let list {
                    group.cancelAll()
                    return list
                }
            }
            return []
        }
        let here = Set(found.map(\.dns))
        // One that's off now stays in the list; so do names it was given here.
        tailnet = found + tailnet.filter { !here.contains($0.dns) }.map { TailnetComputer(dns: $0.dns, name: $0.name, os: $0.os) }
        Store.tailnet = tailnet
        show()
    }

    /// The tailnet's own, as the computers opened there have it.
    private var domain: String? {
        tailnet.lazy.compactMap { t in t.dns.hasSuffix(".ts.net") ? t.dns.split(separator: ".", maxSplits: 1).last.map(String.init) : nil }.first
    }

    private func show() {
        let list = merge(base: Native.base, tailscaleOn: tailscale == .on, tailnet: tailnet, account: account, saved: saved, nearby: near, linked: Store.linked)
        #if DEBUG
        if let demo = Debug.demo { return computers = demo }
        if let asleep = Debug.asleep { return computers = [asleep] }
        #endif
        if list != computers { computers = list }
    }

    /// Back on the screen after a session: what it was let in to is remembered now.
    func reload() {
        let online = Dictionary(tailnet.map { ($0.dns, $0.online) }) { a, _ in a }
        tailnet = Store.tailnet.map { TailnetComputer(dns: $0.dns, name: $0.name, os: $0.os, online: online[$0.dns] ?? (tailscale == .on)) }
        show()
    }

    // MARK: Opening

    func open(_ computer: Computer) {
        if let way = computer.ways.first {
            session = Opening(id: computer.id, name: computer.name, target: way.target(computer.name))
        } else if computer.needsTailscale {
            afterTailscale = computer.id
            Tailscale.open()
        } else {
            wake(computer)
        }
    }

    // MARK: Waking

    /// Has the computers that are on wake it, and opens it once it answers.
    func wake(_ computer: Computer) {
        waking?.stop()
        waking = Waking(
            computer, plan: .of(computer, macs: macs(computer), all: helpers),
            ask: { by, macs in
                guard let way = by.ways.first else { return }
                var to = way.target(by.name)
                #if DEBUG
                if Debug.asleep != nil { to.token = Debug.argument("GlassToken") }
                #endif
                try await Native.wake(by: to, macs: macs)
            },
            look: { [weak self] in await self?.awake(computer) })
    }

    private var helpers: [Computer] {
        #if DEBUG
        if Debug.asleep != nil { return Debug.helpers }
        #endif
        return computers
    }

    private func macs(_ c: Computer) -> [String] {
        let known = Store.macs
        var keys = NetworkCards.keys(c.id)
        // The same computer on the account goes by another name on the Wi-Fi.
        if c.id.hasPrefix("tailnet:"), let label = keys.first?.prefix(while: { $0 != "." }) {
            keys += account.filter { tailnetName($0.name) == label }.map(\.nearbyID)
        }
        return keys.lazy.compactMap { known[$0] }.first ?? []
    }

    /// The way to it, if it answers now.
    private func awake(_ c: Computer) async -> Opening? {
        #if DEBUG
        if Debug.asleep != nil { return await Debug.awake() }
        #endif
        if tailscale == .on, c.id.hasPrefix("tailnet:") {
            let dns = String(c.id.dropFirst(8))
            if await Native.isGlass(dns) { return Opening(id: c.id, name: c.name, target: Way(kind: .tailscale, dns: dns).target(c.name)) }
        }
        async let a: Void = lookAtAccount()
        async let b: Void = lookAtSaved()
        _ = await (a, b)
        guard let now = computers.first(where: { $0.id == c.id }), now.online == true, let way = now.ways.first else { return nil }
        return Opening(id: c.id, name: now.name, target: way.target(now.name))
    }

    @ObservationIgnored private var learned: Set<String> = []

    /// Asks a computer that's on what it can be woken by, once a visit.
    private func learnMacs(_ key: String, _ target: Target) {
        guard learned.insert(key).inserted else { return }
        Task { if let macs = try? await Native.macs(target), !macs.isEmpty { NetworkCards.keep(macs, for: key) } }
    }

    func open(_ what: String) async throws { session = try await find(what) }

    /// A link opened from somewhere else on this device.
    func open(_ url: URL) async {
        do { try await open(url.absoluteString) } catch { say = error.localizedDescription }
    }

    /// A link, or a name or address someone typed.
    func find(_ what: String) async throws -> Opening {
        let what = what.trimmingCharacters(in: .whitespacesAndNewlines)
        var asked = what
        // A bare name: on the tailnet first, where it has a certificate.
        if tailscale == .on, let domain, what.wholeMatch(of: /[A-Za-z0-9-]+/) != nil {
            let full = "\(what.lowercased()).\(domain)"
            if await Native.isGlass(full) { asked = full }
        }
        let target = try await Native.resolve(asked)
        return Opening(id: Self.id(target), name: target.name, target: target)
    }

    /// The id it has in the list, once it's there.
    static func id(_ t: Target) -> String {
        if let remote = t.remote, remote.count == 2 { return "key:\(remote[1])" }
        let host = String((t.dns.components(separatedBy: "://").last ?? "").prefix { $0 != "/" && $0 != ":" })
        if host.hasPrefix("glass-"), host.hasSuffix(".local") { return "saved:\(host.dropFirst(6).dropLast(6))" }
        return "tailnet:\(host)"
    }

    func forget(_ computer: Computer) {
        Store.forget(computer)
        tailnet = Store.tailnet.map { t in tailnet.first { $0.dns == t.dns } ?? t }
        show()
        Task { await lookAtSaved() }
    }

    // MARK: The account

    /// `page`: on the website, which also makes new accounts.
    func signIn(onPage: Bool = false) {
        signing?.cancel()
        signing = Task {
            signingIn = true
            defer { signingIn = false }
            do {
                if !onPage, let options = try? await Native.passkeyOptions() {
                    switch await PasskeyRequest.ask(options) {
                    case .signed(let answer): try await Native.passkeySignIn(answer)
                    case .cancelled: return
                    case .usePage: try await signInOnPage()
                    }
                } else {
                    try await signInOnPage()
                }
                guard !Task.isCancelled else { return }
                signedIn = true
                await lookAtAccount()
                await lookOnTailnet()
            } catch is CancellationError {
            } catch {
                say = error.localizedDescription
            }
        }
    }

    private func signInOnPage() async throws {
        page = try await Native.signIn().url
        while try await !Native.signInDone() {
            try await Task.sleep(for: .seconds(1))
            // Closed without signing in.
            if page == nil { throw CancellationError() }
        }
        page = nil
    }

    func signOut() {
        account = []
        signedIn = false
        show()
        Task { await Native.signOut() }
    }

    /// The account and everything in it, once its passkey agrees.
    func deleteAccount() {
        signing?.cancel()
        signing = Task {
            do {
                switch await PasskeyRequest.ask(try await Native.passkeyOptions()) {
                case .signed(let answer): try await Native.deleteAccount(answer)
                case .cancelled: return
                // The website has a button for it too.
                case .usePage: return page = URL(string: Native.base)?.appending(path: "computers")
                }
                account = []
                signedIn = false
                show()
                say = "Your account was deleted."
            } catch {
                say = error.localizedDescription
            }
        }
    }
}
