import CryptoKit
import Foundation
import Testing
import UserNotifications
@testable import Glass

/// What the notification extension does with a message, and what the app tells a computer.
/// (Its code is the app's too: `Tools/Notifications/Shared`.)
@Suite(.serialized) struct NotificationsTests {
    @Test func whatAnEarlierVersionKeptStillLoads() throws {
        var c = Correspondent(host: "h", id: "i", name: "Studio")
        c.kinds.computer = false
        c.kinds.offline = true
        #expect(try JSONDecoder().decode(Correspondent.self, from: JSONEncoder().encode(c)) == c)
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        old["kinds"] = ["chat": true, "asks": true, "activity": true, "computer": false]
        let read = try JSONDecoder().decode(Correspondent.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(read.kinds.activity && !read.kinds.computer && !read.kinds.offline)
    }

    /// RFC 8291, appendix A: the same message push.rs checks its encryption against.
    @Test func opensTheStandardsExample() throws {
        var c = Correspondent(host: "h", id: "i", name: "Studio")
        c.privateKey = try #require(Data(web: "q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94"))
        c.auth = try #require(Data(web: "BTBZMqHH6r4Tts7J_aSIgg"))
        #expect(c.publicKey == Data(web: "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"))
        let message = try #require(Data(web: "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"))
        #expect(c.open(message).map { String(decoding: $0, as: UTF8.self) } == "When I grow up, I want to be a watermelon")

        // Anyone else's, or one that was changed or cut, isn't opened.
        #expect(Correspondent(host: "h", id: "i", name: "Other").open(message) == nil)
        for at in [0, 25, 90, message.count - 1] {
            var changed = message
            changed[at] ^= 1
            #expect(c.open(changed) == nil)
        }
        for n in [0, 20, 86, 100] { #expect(c.open(message.prefix(n)) == nil) }
    }

    private func letter(_ json: String) throws -> Letter { try JSONDecoder().decode(Letter.self, from: Data(json.utf8)) }

    @Test func showsWhoItIsFromAndHowToAnswer() throws {
        var c = Correspondent(host: "key", id: "i", name: "Studio")
        c.key = "k"
        let ask = try letter(#"{"web_push":8030,"notification":{"title":"Someone wants to connect","body":"Safari on iPad","navigate":"/","tag":"connect-7","silent":false,"data":{"kind":"ask","answer":{"what":"connect","id":18446744073709551615,"yes":"Allow","no":"Deny"}}},"app_badge":3}"#)
        let note = UNMutableNotificationContent()
        fill(note, c, ask)
        #expect(note.title == "Someone wants to connect" && note.subtitle == "Studio" && note.body == "Safari on iPad")
        #expect(note.categoryIdentifier == "answer.connect" && note.interruptionLevel == .timeSensitive)
        #expect(note.userInfo as? [String: String] == ["computer": "key", "tag": "connect-7", "what": "connect", "id": "18446744073709551615"])

        let chat = UNMutableNotificationContent()
        fill(chat, c, try letter(#"{"notification":{"title":"Ana","body":"hi","tag":"chat","data":{"kind":"chat"}}}"#))
        #expect(chat.categoryIdentifier == "" && chat.interruptionLevel == .active)

        // Something a newer computer lets answer: without buttons this app doesn't have.
        let newer = UNMutableNotificationContent()
        fill(newer, c, try letter(#"{"notification":{"title":"t","data":{"kind":"ask","answer":{"what":"later","id":1}}}}"#))
        #expect(newer.categoryIdentifier == "")

        c.over = .now
        let over = UNMutableNotificationContent()
        fill(over, c, ask)
        #expect(over.categoryIdentifier == "" && over.interruptionLevel == .passive && over.sound == nil)
    }

    /// In the keychain the app and the extension share: this fails if the group isn't in the app's entitlements.
    @Test func remembersEachComputer() throws {
        var c = Correspondent(host: "test-\(UUID())", id: "i", name: "Studio")
        defer { Mailbox.remove(c.host) }
        #expect(Mailbox.keep(c))
        c.kinds.activity = true
        #expect(Mailbox.keep(c))
        #expect(Mailbox.all().filter { $0.host == c.host } == [c])
        Mailbox.remove(c.host)
        #expect(!Mailbox.all().contains { $0.host == c.host })
        #expect(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Mailbox.group) != nil)
    }

    nonisolated private static let host = ProcessInfo.processInfo.environment["GLASS_HOST"] ?? ""

    private func ask(_ path: String, _ method: String = "GET", _ body: String = "") async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(Self.host)\(path)")!)
        r.httpMethod = method
        if method != "GET" { r.httpBody = Data(body.utf8) }
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }

    /// The real thing but for Apple and glassdesk.dev: a computer takes this device's keys,
    /// encrypts a request to connect, and takes the answer without a sign-in.
    @Test(.enabled(if: !host.isEmpty, "Needs a test host: ios/e2e.sh")) func opensWhatAComputerEncryptsAndAnswersIt() async throws {
        var target = try await Native.resolve(Self.host)
        target.token = ProcessInfo.processInfo.environment["GLASS_TOKEN"]
        let id = Native.open(target, sound: false)
        defer { glass_close(id) }
        var c = Correspondent(host: "test", id: "i", name: "Studio")
        let endpoint = "https://glassdesk.dev/api/push?to=unit-\(UUID())"
        func subscribe() {
            Native.control(id, ["t": "pushSubscribe", "subscription": ["endpoint": endpoint, "p256dh": c.publicKey.base64URL, "auth": c.auth.base64URL, "kinds": ["chat": false, "asks": true]] as [String: Any]])
        }
        var asked = false
        let until = Date.now.addingTimeInterval(20)
        while c.key == nil, Date.now < until, let n = await Native.next(id) {
            if n.status == .live, !asked { asked = true; subscribe() }
            struct Push: Decodable { var key: String? }
            for m in n.tools where m.t == "push" { c.key = (m.read() as Push?)?.key }
        }
        let key = try #require(c.key)

        _ = try await ask("/test/ask", "POST", "Safari on Ana’s iPad")
        struct Records: Decodable {
            struct One: Decodable { var endpoint: String, body: String }
            var records: [One]
        }
        var sent: Data?
        for _ in 0..<50 where sent == nil {
            try await Task.sleep(for: .milliseconds(100))
            sent = try JSONDecoder().decode(Records.self, from: Data(try await ask("/test/records?kind=push").utf8)).records.last { $0.endpoint == endpoint }.flatMap { Data(web: $0.body) }
        }
        let message = try #require(sent)
        let (from, letter) = try #require(Mailbox.open(message, from: [Correspondent(host: "other", id: "o", name: "Other"), c]))
        #expect(from.name == "Studio" && letter.notification.title == "Someone wants to connect" && letter.notification.body == "Safari on Ana’s iPad")
        let answer = try #require(letter.notification.data?.answer)

        // By what it proved itself with when it was opened; anything else there gets nothing.
        let proof = try #require(Native.proof(target.dns))
        func act(_ what: [String: Any]) async throws -> Bool { try await Native.act(target, JSONSerialization.data(withJSONObject: what), proof: proof) }
        await #expect(throws: Problem.self) { try await Native.act(target, Data(#"{"key":"k","what":"off"}"#.utf8), proof: "another") }
        #expect(try await ask("/test/approvals").contains("Safari on Ana’s iPad"))
        #expect(try await act(["key": "wrong", "what": answer.what, "id": answer.id, "yes": true]) == false)
        #expect(try await ask("/test/approvals").contains("Safari on Ana’s iPad"))
        #expect(try await act(["key": key, "what": answer.what, "id": answer.id, "yes": true]))
        #expect(try await !ask("/test/approvals").contains("Safari on Ana’s iPad"))
        #expect(try await act(["key": key, "what": answer.what, "id": answer.id, "yes": true]) == false, "too late")
        // Forgotten here: it stops, and no longer knows this device.
        #expect(try await act(["key": key, "what": "off"]))
        #expect(try await act(["key": key, "what": "off"]) == false)
    }
}
