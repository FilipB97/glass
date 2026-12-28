import Foundation

/// A way to a computer.
nonisolated struct Way: Hashable, Sendable {
    enum Kind: Sendable { case tailscale, nearby, saved, account }
    var kind: Kind
    var dns: String
    var at: String?
    var remote: [String]?

    static func remote(_ base: String, _ key: String) -> Way { Way(kind: .account, dns: "remote:\(key.prefix(12))", remote: [base, key]) }

    func target(_ name: String) -> Target { Target(name: name, dns: dns, remote: remote, at: at) }
}

/// What this device remembers a computer by.
nonisolated enum Kept: Hashable, Sendable {
    case address(id: String, dns: String)
    case tailnet(dns: String)
    case link(key: String)
}

/// A computer in the list.
nonisolated struct Computer: Identifiable, Hashable, Sendable {
    /// The same however it's reached today.
    var id: String
    var name: String
    var os: String
    /// Nil: only trying would tell.
    var online: Bool?
    /// Best first. Empty: no way there right now.
    var ways: [Way]
    /// Where to find it, in a few words.
    var place: String
    /// It would open if Tailscale were on.
    var needsTailscale = false
    /// Kept on this device: it can be forgotten.
    var kept: [Kept] = []
}

nonisolated struct TailnetComputer: Codable, Hashable, Sendable {
    var dns: String
    var name: String
    var os: String
    var online = false
    private enum CodingKeys: String, CodingKey { case dns, name, os }
}
nonisolated extension TailnetComputer {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(dns: try c.decode(String.self, forKey: .dns), name: try c.decode(String.self, forKey: .name), os: try c.decode(String.self, forKey: .os))
    }
}
nonisolated struct AccountComputer: Hashable, Sendable {
    var key: String
    var name: String
    var online: Bool
    var nearbyID: String
}
nonisolated struct SavedComputer: Decodable, Hashable, Sendable {
    var id: String
    var name: String
    var os: String
    var dns: String
    var at: String?
}
/// One opened through a link from anywhere, by its public key.
nonisolated struct LinkedComputer: Codable, Hashable, Sendable {
    var key: String
    var base: String
    var name: String
    var os: String
}
/// One heard on this Wi-Fi.
nonisolated struct NearbyComputer: Hashable, Sendable {
    var id: String
    var name: String
    var os: String
    var dns: String
    var at: String
}

/// Tailscale's name for a computer called this ("Ana's Mac mini" is `anas-mac-mini`).
nonisolated func tailnetName(_ name: String) -> String {
    name.lowercased().replacing(/['’]/, with: "").replacing(/[^a-z0-9]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
}

/// The tailnet name one on this Wi-Fi says it has, if it does. Only a hint of where to ask.
nonisolated func tailnetHint(_ n: NearbyComputer) -> String? {
    guard let host = URL(string: n.dns)?.host(), n.dns.hasPrefix("https://"), host.hasSuffix(".ts.net") else { return nil }
    return host.lowercased()
}

/// Every computer once, however many ways there are to it. The same one is known by its key
/// (the account, a link, this Wi-Fi), or by its name on a tailnet, where names are taken once
/// and its certificate proves it. A name heard on the Wi-Fi proves nothing, so it only ever
/// makes a row of its own. (As the Android app's `Computers.kt`.)
nonisolated func merge(
    base: String,
    tailscaleOn: Bool,
    tailnet: [TailnetComputer] = [],
    account: [AccountComputer] = [],
    saved: [SavedComputer] = [],
    nearby: [NearbyComputer] = [],
    linked: [LinkedComputer] = []
) -> [Computer] {
    var accountLeft = account
    var linkedLeft = linked.filter { l in !account.contains { $0.key == l.key } }
    var nearbyLeft = nearby
    var out: [Computer] = []

    for t in tailnet {
        let label = String(t.dns.prefix { $0 != "." })
        let onAccount = accountLeft.take { tailnetName($0.name) == label }
        let byLink = linkedLeft.take { tailnetName($0.name) == label }
        let direct = tailscaleOn && t.online
        // Here under its tailnet name: its certificate has to be for that name, so it's no guess.
        let heard = nearbyLeft.take { $0.dns.hasPrefix("https://\(t.dns):") }
        var ways: [Way] = []
        if direct { ways.append(Way(kind: .tailscale, dns: t.dns)) }
        // By the account before the bare Wi-Fi: there it can't tell whose device this is, and asks.
        if let onAccount, onAccount.online { ways.append(.remote(base, onAccount.key)) }
        if let heard { ways.append(Way(kind: .nearby, dns: heard.dns, at: heard.at)) }
        if let byLink { ways.append(.remote(byLink.base, byLink.key)) }
        if let onAccount { nearbyLeft.removeAll { $0.id == onAccount.nearbyID } }
        out.append(Computer(
            id: "tailnet:\(t.dns)",
            name: onAccount?.name ?? t.name,
            os: t.os,
            online: !tailscaleOn && ways.isEmpty ? nil : !ways.isEmpty,
            ways: ways,
            place: direct ? "Tailscale" : heard != nil ? "This Wi-Fi" : onAccount != nil ? "Your account" : "Tailscale",
            needsTailscale: !tailscaleOn && ways.isEmpty,
            kept: [.tailnet(dns: t.dns)] + (byLink.map { [.link(key: $0.key)] } ?? [])
        ))
    }
    for s in saved {
        // Over HTTPS it's the tailnet's own name: that one's listed.
        if tailnet.contains(where: { s.dns.contains("://\($0.dns):") || s.dns.hasSuffix("://\($0.dns)") }) {
            nearbyLeft.removeAll { $0.id == s.id }
            continue
        }
        let heard = nearbyLeft.take { $0.id == s.id }
        let onAccount = accountLeft.take { $0.nearbyID == s.id }
        let at = s.at ?? heard?.at
        var ways: [Way] = []
        if let at { ways.append(Way(kind: .saved, dns: s.dns, at: at)) }
        if let onAccount, onAccount.online { ways.append(.remote(base, onAccount.key)) }
        out.append(Computer(
            id: "saved:\(s.id)",
            name: s.name, os: s.os, online: !ways.isEmpty, ways: ways,
            place: heard != nil ? "This Wi-Fi" : at ?? (onAccount != nil ? "Your account" : "Not answering from here"),
            kept: [.address(id: s.id, dns: s.dns)]
        ))
    }
    for a in accountLeft {
        // On this Wi-Fi too: still opened by its key, which finds the short way there by itself.
        let heard = nearbyLeft.take { $0.id == a.nearbyID }
        out.append(Computer(id: "key:\(a.key)", name: a.name, os: heard?.os ?? "", online: a.online, ways: a.online ? [.remote(base, a.key)] : [], place: "Your account"))
    }
    for l in linkedLeft {
        out.append(Computer(id: "key:\(l.key)", name: l.name, os: l.os, online: nil, ways: [.remote(l.base, l.key)], place: "From a link", kept: [.link(key: l.key)]))
    }
    for n in nearbyLeft {
        out.append(Computer(id: "saved:\(n.id)", name: n.name, os: n.os, online: true, ways: [Way(kind: .nearby, dns: n.dns, at: n.at)], place: "This Wi-Fi"))
    }
    return out.sorted { a, b in
        let (offA, offB) = (a.online == false, b.online == false)
        return offA != offB ? offB : (a.name.lowercased(), a.id) < (b.name.lowercased(), b.id)
    }
}

nonisolated private extension Array {
    /// Takes the first that fits out of the array.
    mutating func take(_ fits: (Element) -> Bool) -> Element? { firstIndex(where: fits).map { remove(at: $0) } }
}
