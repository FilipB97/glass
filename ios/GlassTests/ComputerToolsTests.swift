import Foundation
import Testing
@testable import Glass

@MainActor
struct WakingTests {
    private func c(_ id: String, _ online: Bool?, _ kind: Way.Kind? = .tailscale) -> Computer {
        Computer(id: id, name: id, os: "macos", online: online, ways: kind.map { [Way(kind: $0, dns: id)] } ?? [], place: "")
    }
    private var asleep: Computer { c("pc", false, nil) }
    private let there = Opening(id: "pc", name: "pc", target: Target(name: "pc", dns: "pc"))
    private let quick = Waking.Pace(look: .milliseconds(5), again: .milliseconds(20), most: .milliseconds(80))

    @Test func whoIsAsked() {
        let all = [asleep, c("near", true, .nearby), c("mini", true), c("off", false, nil), c("maybe", nil)]
        #expect(WakePlan.of(asleep, macs: ["m"], all: all) == .ask([c("mini", true), c("near", true, .nearby)], macs: ["m"]))
        guard case .no = WakePlan.of(asleep, macs: [], all: all) else { Issue.record("nothing to wake it by"); return }
        guard case .no = WakePlan.of(asleep, macs: ["m"], all: [asleep, c("off", false, nil)]) else { Issue.record("nobody is on"); return }
    }

    private func end(_ w: Waking) async -> Waking.State {
        for _ in 0..<400 {
            switch w.state {
            case .awake, .no: return w.state
            default: try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return w.state
    }

    @Test func itOpensOnceItAnswers() async {
        var looks = 0, asked: [String] = []
        let w = Waking(asleep, plan: .ask([c("mini", true), c("guest", true)], macs: ["m"]), pace: quick) { by, _ in
            asked.append(by.id)
            if by.id == "guest" { throw Problem("only its owner") }
        } look: {
            looks += 1
            return looks > 2 ? there : nil
        }
        #expect(await end(w) == .awake(there))
        #expect(asked.contains("mini") && asked.contains("guest"))
    }

    @Test func itSaysWhyNot() async {
        let refused = Waking(asleep, plan: .ask([c("mini", true)], macs: ["m"]), pace: quick, ask: { _, _ in throw Problem("only its owner") }, look: { nil })
        #expect(await end(refused) == .no("only its owner"))
        var sent = 0
        let silent = Waking(asleep, plan: .ask([c("mini", true)], macs: ["m"]), pace: quick, ask: { _, _ in sent += 1 }, look: { nil })
        guard case .no = await end(silent) else { Issue.record("it gives up"); return }
        #expect(sent > 1, "a packet may get lost")
    }

    @Test func stoppedItAsksNoMore() async {
        var looks = 0
        let w = Waking(asleep, plan: .ask([c("mini", true)], macs: ["m"]), pace: quick, ask: { _, _ in }, look: { looks += 1; return nil })
        try? await Task.sleep(for: .milliseconds(15))
        w.stop()
        try? await Task.sleep(for: .milliseconds(20))
        let then = looks
        try? await Task.sleep(for: .milliseconds(40))
        #expect(looks == then)
    }

    @Test func whatEachIsRememberedBy() {
        #expect(NetworkCards.keys("tailnet:pc.tail1.ts.net") == ["pc.tail1.ts.net"])
        #expect(NetworkCards.keys("saved:abcdefgh") == ["abcdefgh"])
        #expect(NetworkCards.keys("odd").isEmpty)
    }
}

struct ComputerToolsTests {
    @Test func theConsoleOnlyOpensWhereNobodyReadsAlong() {
        func t(_ dns: String, at: String? = nil, remote: [String]? = nil) -> Bool { ComputerTools.hasConsole(Target(name: "x", dns: dns, remote: remote, at: at)) }
        #expect(t("mac.tail1.ts.net") && t("https://mac.tail1.ts.net:8080"))
        #expect(!t("http://glass-abc.local:8080", at: "192.168.1.4") && !t("https://mac.tail1.ts.net:8080", at: "192.168.1.4"))
        #expect(!t("http://192.168.1.4:8080") && !t("remote:abc", remote: ["https://glassdesk.dev", "key"]))
    }

    @Test func thePageStaysInTheConsole() throws {
        let home = try #require(URL(string: "https://mac.ts.net/admin/"))
        func inside(_ s: String) -> Bool { isConsole(URL(string: s)!, of: home) }
        #expect(inside("https://mac.ts.net/admin/") && inside("https://mac.ts.net/admin/#people"))
        #expect(!inside("https://mac.ts.net/") && !inside("https://mac.ts.net/administrator") && !inside("https://mac.ts.net:8443/admin/") && !inside("http://mac.ts.net/admin/") && !inside("https://evil.example/admin/"))
    }

    @Test func theCodeFromTheCompanysPage() {
        func code(_ s: String) -> String? { CompanySignIn.code(in: URL(string: s)!) }
        #expect(code("web+glass://sso?code=abc-_1") == "abc-_1")
        #expect(code("web+glass://sso?code=") == nil && code("web+glass://sso") == nil && code("web+glass://open?code=a") == nil && code("https://sso?code=a") == nil)
    }

    @Test func aPathWithoutTheirName() {
        #expect(ComputerTools.short("/Users/ana/Movies/a.mp4") == "~/Movies/a.mp4")
        #expect(ComputerTools.short("/srv/a.mp4") == "/srv/a.mp4")
    }
}
