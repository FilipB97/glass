import Foundation
import Network
import UIKit

/// Tailscale on this device.
enum Tailscale: Equatable {
    case notInstalled, off, on

    static func now() -> Tailscale {
        if addresses().contains(where: isTailscale) { return .on }
        return UIApplication.shared.canOpenURL(URL(string: "tailscale://")!) ? .off : .notInstalled
    }

    /// Opens Tailscale, or its page in the App Store. (iOS lets no other app turn it on.)
    static func open() {
        UIApplication.shared.open(URL(string: "tailscale://")!) { opened in
            if !opened { UIApplication.shared.open(URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!) }
        }
    }
}

/// An address only Tailscale gives out: its own IPv6 range, or a shared one (100.64.0.0/10) on a tunnel.
nonisolated func isTailscale(_ at: (interface: String, bytes: [UInt8])) -> Bool {
    if at.bytes.count == 16 { return at.bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) }
    return at.interface.hasPrefix("utun") && at.bytes.count == 4 && at.bytes[0] == 100 && at.bytes[1] & 0xc0 == 0x40
}

/// Whether a name leads into this device's own tailnet. Anyone can have a `.ts.net` name with a
/// certificate, but only Tailscale's own DNS gives an address of its kind for it. Blocking.
nonisolated func isOnTailnet(_ dns: String) -> Bool {
    var first: UnsafeMutablePointer<addrinfo>?
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    guard getaddrinfo(dns, nil, &hints, &first) == 0 else { return false }
    defer { freeaddrinfo(first) }
    let all = sequence(first: first) { $0?.pointee.ai_next }.compactMap { p -> [UInt8]? in
        guard let p, let sa = p.pointee.ai_addr else { return nil }
        switch p.pointee.ai_family {
        case AF_INET: return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
        case AF_INET6: return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
        default: return nil
        }
    }
    return !all.isEmpty && all.allSatisfy { isTailscale(("utun", $0)) }
}

nonisolated private func addresses() -> [(interface: String, bytes: [UInt8])] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return [] }
    defer { freeifaddrs(first) }
    return sequence(first: first) { $0?.pointee.ifa_next }.compactMap { p in
        guard let p, let sa = p.pointee.ifa_addr, p.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { return nil }
        let name = String(cString: p.pointee.ifa_name)
        switch Int32(sa.pointee.sa_family) {
        case AF_INET: return (name, sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } })
        case AF_INET6: return (name, sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } })
        default: return nil
        }
    }
}

/// The Glass computers announcing themselves on this network, as they come and go.
func nearby() -> AsyncStream<[NearbyComputer]> {
    AsyncStream { out in
        let finder = Finder { out.yield($0) }
        finder.start()
        out.onTermination = { _ in Task { @MainActor in finder.stop() } }
    }
}

private final class Finder {
    private let tell: ([NearbyComputer]) -> Void
    private let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_glass._tcp", domain: nil), using: NWParameters())
    private var found: [NWEndpoint: NearbyComputer] = [:]
    private var asking: [NWEndpoint: NWConnection] = [:]
    private var going: [NWEndpoint: Task<Void, Never>] = [:]

    init(tell: @escaping ([NearbyComputer]) -> Void) { self.tell = tell }

    func start() {
        browser.browseResultsChangedHandler = { results, _ in MainActor.assumeIsolated { self.changed(results) } }
        browser.start(queue: .main)
    }

    func stop() {
        browser.cancel()
        asking.values.forEach { $0.cancel() }
        going.values.forEach { $0.cancel() }
    }

    private func changed(_ results: Set<NWBrowser.Result>) {
        let here = Set(results.map(\.endpoint))
        for r in results {
            going.removeValue(forKey: r.endpoint)?.cancel()
            guard asking[r.endpoint] == nil, case .bonjour(let txt) = r.metadata else { continue }
            ask(r.endpoint, txt.dictionary)
        }
        // A computer that says goodbye is often back in a moment: its row waits a while to go.
        for gone in found.keys where !here.contains(gone) && going[gone] == nil {
            going[gone] = Task {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                going[gone] = nil
                found[gone] = nil
                share()
            }
        }
    }

    /// Where it is: found out by a connection that sends nothing.
    private func ask(_ endpoint: NWEndpoint, _ txt: [String: String]) {
        let how = NWParameters.udp
        (how.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: how)
        asking[endpoint] = connection
        connection.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready:
                    if case .hostPort(.ipv4(let ip), let port) = connection.currentPath?.remoteEndpoint {
                        self.found[endpoint] = parseNearby(txt, port: Int(port.rawValue), address: [UInt8](ip.rawValue))
                        self.share()
                    }
                    connection.cancel()
                case .failed, .cancelled: self.asking[endpoint] = nil
                case .waiting: connection.cancel()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func share() {
        var seen = Set<String>()
        tell(found.values.filter { seen.insert($0.id).inserted }.sorted { $0.name.lowercased() < $1.name.lowercased() })
    }
}

/// What an announcement says, as somewhere to connect; nil when it's malformed. The same rules as `nearby::parse`.
nonisolated func parseNearby(_ txt: [String: String], port: Int, address: [UInt8]) -> NearbyComputer? {
    let id = txt["id"] ?? "", tls = txt["tls"] ?? ""
    guard id.wholeMatch(of: /[A-Za-z0-9_-]{8,32}/) != nil, tls.wholeMatch(of: /[A-Za-z0-9.-]{0,253}/) != nil, 1...65535 ~= port, address.count == 4 else { return nil }
    // Home and office addresses only.
    let (a, b) = (address[0], address[1])
    guard a == 10 || (a == 172 && 16...31 ~= b) || (a == 192 && b == 168) || (a == 169 && b == 254) else { return nil }
    let name = String((txt["name"] ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init).prefix(64)).trimmingCharacters(in: .whitespaces)
    return NearbyComputer(
        id: id,
        name: name.isEmpty ? "Glass computer" : name,
        os: String((txt["os"] ?? "").filter { $0.isLetter || $0.isNumber }.prefix(16)),
        // By a name that stays when its address changes: what it's remembered by.
        dns: tls.isEmpty ? "http://glass-\(id).local:\(port)" : "https://\(tls):\(port)",
        at: address.map(String.init).joined(separator: ".")
    )
}
