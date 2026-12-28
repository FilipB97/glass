import Foundation
import Testing
@testable import Glass

struct ComputerTests {
    private let mini = TailnetComputer(dns: "mac-mini.tail1.ts.net", name: "mac-mini", os: "macos", online: true)
    private let account = AccountComputer(key: "key-key-key-key", name: "Mac mini", online: true, nearbyID: "abc")

    private func merged(on: Bool = true, tailnet: [TailnetComputer] = [], account: [AccountComputer] = [], nearby: [NearbyComputer] = []) -> [Computer] {
        merge(base: "https://glassdesk.dev", tailscaleOn: on, tailnet: tailnet, account: account, nearby: nearby)
    }

    @Test func namesAsTailscaleMakesThem() {
        #expect(tailnetName("Ana's Mac mini") == "anas-mac-mini")
        #expect(tailnetName("Ana’s Mac mini") == "anas-mac-mini")
        #expect(tailnetName(" DESKTOP_7 ") == "desktop-7")
    }

    @Test func oneComputerFoundTwoWaysIsOneRow() {
        let all = merged(tailnet: [mini], account: [account])
        #expect(all.map(\.name) == ["Mac mini"])
        #expect(all.first?.ways.map(\.kind) == [.tailscale, .account])
        #expect(all.first?.place == "Tailscale")
    }

    @Test func withTailscaleOffItGoesThroughTheAccount() {
        let c = merged(on: false, tailnet: [mini], account: [account])[0]
        #expect(c.ways.map(\.kind) == [.account])
        #expect(!c.needsTailscale)
    }

    @Test func withTailscaleOffAndNoOtherWayItAsksForIt() {
        let c = merged(on: false, tailnet: [mini])[0]
        #expect(c.needsTailscale)
        #expect(c.online == nil)
    }

    @Test func aNameOnTheWifiIsNoProof() {
        let fake = NearbyComputer(id: "evil", name: "mac-mini", os: "macos", dns: "http://mac-mini.local:8080", at: "192.168.1.66")
        let all = merged(tailnet: [mini], account: [account], nearby: [fake])
        #expect(all.count == 2)
        #expect(!all.contains { c in c.ways.contains { $0.kind == .account } && c.ways.contains { $0.at != nil } })
    }

    @Test func onTheWifiAndTheTailnetItGoesThroughTailscale() {
        let heard = NearbyComputer(id: "abc", name: "Mac mini", os: "macos", dns: "https://mac-mini.tail1.ts.net:8080", at: "192.168.1.5")
        #expect(merged(tailnet: [mini], nearby: [heard]).map { $0.ways.map(\.kind) } == [[.tailscale, .nearby]])
        // Tailscale off: the account knows whose device this is, the Wi-Fi doesn't.
        #expect(merged(on: false, tailnet: [mini], account: [account], nearby: [heard]).map { $0.ways.map(\.kind) } == [[.account, .nearby]])
    }

    @Test func aTailnetNameHeardOnTheWifi() {
        func hint(_ dns: String) -> String? { tailnetHint(NearbyComputer(id: "abc", name: "x", os: "macos", dns: dns, at: "10.0.0.2")) }
        #expect(hint("https://Mac.tail1.ts.net:8080") == "mac.tail1.ts.net")
        #expect(hint("https://mac.example.com:8080") == nil)
        #expect(hint("http://glass-abc.local:8080") == nil)
        #expect(!isOnTailnet("localhost"))
    }

    @Test func theSameKeyOnTheWifiIsTheSameComputer() {
        let heard = NearbyComputer(id: "abc", name: "Mac mini", os: "macos", dns: "http://mac-mini.local:8080", at: "192.168.1.5")
        #expect(merged(account: [account], nearby: [heard]).count == 1)
    }

    @Test func offOnesComeLast() {
        let off = TailnetComputer(dns: "a.tail1.ts.net", name: "a", os: "linux", online: false)
        #expect(merged(tailnet: [off, mini]).map(\.name) == ["mac-mini", "a"])
    }

    @Test func announcements() {
        let txt = ["id": "abcdefgh1234", "name": "Ana's\u{7} Mac", "os": "macos"]
        let near = parseNearby(txt, port: 8080, address: [192, 168, 1, 5])
        #expect(near == NearbyComputer(id: "abcdefgh1234", name: "Ana's Mac", os: "macos", dns: "http://glass-abcdefgh1234.local:8080", at: "192.168.1.5"))
        #expect(parseNearby(txt.merging(["tls": "mac.tail1.ts.net"]) { $1 }, port: 443, address: [10, 0, 0, 2])?.dns == "https://mac.tail1.ts.net:443")
        // Somewhere out on the internet is no neighbour.
        #expect(parseNearby(txt, port: 8080, address: [8, 8, 8, 8]) == nil)
        #expect(parseNearby(txt.merging(["id": "../x"]) { $1 }, port: 8080, address: [192, 168, 1, 5]) == nil)
        #expect(parseNearby(txt.merging(["tls": "a/b"]) { $1 }, port: 8080, address: [192, 168, 1, 5]) == nil)
    }

    @Test func tailscalesOwnAddresses() {
        #expect(isTailscale(("utun4", [100, 101, 1, 2])))
        #expect(!isTailscale(("pdp_ip0", [100, 101, 1, 2])))
        #expect(!isTailscale(("utun4", [10, 8, 0, 2])))
        #expect(isTailscale(("utun4", [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])))
    }
}

struct WelcomeTests {
    @Test func whatAComputerCanDo() throws {
        let json = #"{"session":18446744073709551615,"guest":false,"perms":{"input":true,"clipboard":true,"files":true,"owner":true},"features":{"terminal":true,"mic":false,"forward_ports":[3000],"push":"key"}}"#
        let w = try JSONDecoder().decode(Abilities.self, from: Data(json.utf8))
        #expect(w.owns("terminal") && !w.has("mic") && !w.has("forward_ports") && !w.has("later"))
        #expect(w.ports == [3000] && w.push == "key" && w.session == .max)
        // An older computer says less.
        let old = try JSONDecoder().decode(Abilities.self, from: Data(#"{"session":null,"guest":null,"perms":null,"features":null}"#.utf8))
        #expect(old == Abilities())
    }
}

struct DeviceKindTests {
    @Test(arguments: [
        ("MacBook Pro", "Work", "macos", DeviceKind.macbook), (nil, "Ana’s MacBook Air", "macos", .macbook), ("Mac mini", "MacBook", "macos", .mini), (nil, "MacBook Pro (2)", "macOS", .macbook),
        (nil, "studio", "macos", .studio), ("Mac Pro", "x", "macos", .macPro), ("iMac", "x", "macos", .imac), (nil, "Ana", "macos", .display),
        ("ThinkPad X1 Carbon Gen 9", "PC", "windows", .laptop), ("", "DESKTOP-7", "windows", .tower), (nil, "PC", "windows", .tower),
        ("PowerEdge R640", "x", "linux", .server), (nil, "homeserver", "linux", .server), (nil, "box", "", .display),
    ] as [(String?, String, String, DeviceKind)]) func eachIsDrawnAsItself(c: (String?, String, String, DeviceKind)) {
        #expect(DeviceKind.of(model: c.0, name: c.1, os: c.2) == c.3)
    }
}
