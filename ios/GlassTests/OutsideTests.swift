import Foundation
import Testing
@testable import Glass

struct OutsideTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    // MARK: What a widget says

    @Test func itSaysHowOldItIs() {
        #expect(agoWords(20) == "just now")
        #expect(agoWords(5 * 60 + 59) == "5 min ago")
        #expect(agoWords(3 * 3600) == "3 hr ago")
        #expect(agoWords(25 * 3600) == "yesterday")
        #expect(agoWords(72 * 3600) == "3 days ago")
    }

    @Test func onlineIsOnlySaidWhileItMayBeTrue() {
        var c = Card(id: "a", name: "Mac", symbol: "macmini", online: true, seen: ago(5))
        #expect(c.words(now) == "Online · 5 min ago" && c.fresh(now))
        c.seen = ago(0.5)
        #expect(c.words(now) == "Online")
        c.seen = ago(120)
        #expect(c.words(now) == "Last seen 2 hr ago" && !c.fresh(now))
        c.online = false
        #expect(c.words(now) == "Off · 2 hr ago")
        #expect(Card(id: "a", name: "Mac", symbol: "macmini").words(now) == "Not seen yet")
    }

    @Test func itsNumbersCountForTheAgeAndGoWhenTheyreOld() {
        var c = Card(id: "a", name: "Mac", symbol: "macmini", online: true, seen: ago(2), cpu: 0.2, measured: ago(9))
        #expect(c.shown(now) && c.words(now) == "Online · 9 min ago")
        c.measured = ago(90)
        #expect(!c.shown(now) && c.words(now) == "Online · 2 min ago")
        (c.online, c.measured) = (false, ago(2))
        #expect(!c.shown(now))
    }

    @Test func aTimelineChangesWhenItsWordsDo() {
        let c = Card(id: "a", name: "Mac", symbol: "macmini", online: true, seen: ago(4.5))
        let moments = Board.moments([c], from: now)
        #expect(moments[0] == now && moments[1] == now.addingTimeInterval(30) && moments == moments.sorted() && moments.count <= 60)
        #expect(Set(moments.map(c.words)).isSuperset(of: ["Online · 4 min ago", "Online · 5 min ago", "Last seen 15 min ago", "Last seen 1 hr ago", "Last seen 23 hr ago", "Last seen yesterday"]))
        #expect(Board.moments([], from: now) == [now])
    }

    @Test func theOneOpenedLastComesFirst() {
        let a = Card(id: "a", name: "A", symbol: ""), b = Card(id: "b", name: "B", symbol: "", opened: ago(50)), c = Card(id: "c", name: "C", symbol: "", opened: ago(5))
        #expect([a, b, c].sorted(by: Board.order).map(\.id) == ["c", "b", "a"])
    }

    @Test func theAccountsComputersStayWhileItCantBeAsked() {
        func card(_ id: String, _ name: String) -> Card { Card(id: id, name: name, symbol: "") }
        let before = Board(cards: [card("key:1", "Mac"), card("key:2", "PC"), card("saved:3", "Old")])
        // The PC is known another way now, and what was kept here and is gone was forgotten.
        #expect(Outside.missing(before, [card("tailnet:pc", "PC")]).map(\.id) == ["key:1"])
    }

    // MARK: Opening one

    @Test func aNamesakeIsNeverTakenForIt() {
        let other = Computer(id: "tailnet:mac.example.ts.net", name: "Mac", os: "macos", online: true, ways: [Way(kind: .tailscale, dns: "mac.example.ts.net")], place: "Tailscale")
        let it = Computer(id: "saved:1", name: "Mac", os: "macos", online: true, ways: [Way(kind: .saved, dns: "http://mac.local", at: "10.0.0.2")], place: "")
        // At the start the other one can be the only one listed yet.
        #expect(Outside.known("saved:1", [other]) == nil)
        #expect(Outside.known("saved:1", [other, it]) == it)
    }

    @MainActor @Test func theIntentAsksForItsComputer() async throws {
        defer { Wanted.shared.id = nil }
        _ = try await OpenComputer(ComputerEntity(Card(id: "saved:nobody", name: "Mac", symbol: "macbook"))).perform()
        #expect(Wanted.shared.id == "saved:nobody")
    }

    // MARK: Links

    @Test func itsOwnLinksAreToldFromComputers() {
        let id = "tailnet:mac & cheese?.ts.net#1+2"
        #expect(Shared.asked(Shared.openURL(id)) == .open(id))
        #expect(Shared.asked(Shared.sendURL) == .send)
        #expect(Shared.asked(URL(string: "web+glass://mac.tail1.ts.net")!) == nil)
        #expect(Shared.asked(URL(string: "https://glassdesk.dev/app/#r=x")!) == nil)
    }

    // MARK: What's shared

    @Test func eachThingIsTakenAsWhatItIs() {
        #expect(Part.pick(["public.heic", "public.jpeg"])?.0 == .photo)
        #expect(Part.pick(["com.apple.quicktime-movie"])?.0 == .video)
        #expect(Part.pick(["public.url"])?.0 == .link)
        #expect(Part.pick(["public.plain-text"])?.0 == .text)
        // A text file from Files is a file, by its own type.
        let note = Part.pick(["public.plain-text", "public.file-url"], named: "note.txt")
        #expect(note?.0 == .file("note.txt") && note?.1 == "public.plain-text")
        #expect(Part.pick(["com.adobe.pdf"], named: "a.pdf")?.0 == .file("a.pdf"))
        #expect(Part.pick([]) == nil)
    }

    @Test func itsCalledWhatAPersonWouldCallIt() {
        #expect(Part.words([.photo, .photo, .photo]).0 == "3 photos")
        #expect(Part.words([.photo, .video]).0 == "2 photos and videos")
        #expect(Part.words([.link, .text]).0 == "the link")
        #expect(Part.words([.file("a.pdf")]).0 == "“a.pdf”")
        #expect(Part.words([.file("a.pdf"), .link]).0 == "2 items")
    }

    @Test func twoFilesWithOneNameStayTwo() {
        #expect(Parcel.free("a.jpg", among: []) == "a.jpg")
        #expect(Parcel.free("a.jpg", among: ["a.jpg", "a 2.jpg"]) == "a 3.jpg")
        #expect(Parcel.free("a", among: ["a"]) == "a 2")
    }

    @Test func aParcelWaitsUntilItsTaken() throws {
        try #require(Shared.folder != nil, "The app group isn't there")
        var p = Parcel(computer: "none", name: "Mac", text: "hello")
        defer { p.remove() }
        #expect(!Parcel.waiting().contains { $0.id == p.id })
        try p.write()
        #expect(Parcel.waiting().contains(p))
        p.text = nil
        try p.write()
        #expect(Parcel.waiting().first { $0.id == p.id }?.empty == true)
        p.remove()
        #expect(!Parcel.waiting().contains { $0.id == p.id })
    }

    // MARK: Sending

    private func perms(_ json: String = #"{"clipboard":true,"files":true}"#) -> Abilities.Perms { try! JSONDecoder().decode(Abilities.Perms.self, from: Data(json.utf8)) }
    private func message(_ json: String) -> News.Message { try! JSONDecoder().decode(News.Message.self, from: Data(json.utf8)) }
    private let saved = ToolMessage(t: "fileSaved", json: #"{"t":"fileSaved","name":"a (1).jpg","path":"/x"}"#)

    @Test func oneAtATimeAndSentOnlyWhenTheComputerHasIt() throws {
        var s = Sending(Parcel(computer: "c", name: "Mac", files: ["a.jpg", "b.jpg"])) { _ in 100 }
        #expect(try s.heard(live: false, may: perms(), inbox: [], tools: []) == [])
        #expect(try s.heard(live: true, may: perms(), inbox: [], tools: []) == [.file("a.jpg")])
        // All of it left this device: that isn't there yet.
        #expect(try s.heard(live: true, may: perms(), inbox: [message(#"{"t":"_progress","dir":"up","name":"a.jpg","done":100,"total":100}"#)], tools: []) == [.moved])
        #expect(s.done == 0.5 && s.left.files.count == 2)
        #expect(try s.heard(live: true, may: perms(), inbox: [], tools: [saved]) == [.arrived(s.left), .file("b.jpg")])
        #expect(s.left.files == ["b.jpg"])
        #expect(try s.heard(live: true, may: perms(), inbox: [], tools: [saved]).last == .finished)
        #expect(s.done == 1)
    }

    @Test func aBrokenConnectionSendsAgainWhatWasOnItsWay() throws {
        var s = Sending(Parcel(computer: "c", name: "Mac", files: ["a.jpg", "b.jpg"])) { _ in 100 }
        _ = try s.heard(live: true, may: perms(), inbox: [], tools: [])
        _ = try s.heard(live: true, may: perms(), inbox: [], tools: [saved])
        _ = try s.heard(live: false, may: perms(), inbox: [], tools: [])
        #expect(try s.heard(live: true, may: perms(), inbox: [], tools: []) == [.file("b.jpg")])
    }

    @Test func textIsThereOnceItAnswers() throws {
        var s = Sending(Parcel(computer: "c", name: "Mac", text: "hi")) { _ in 0 }
        #expect(try s.heard(live: true, may: perms(), inbox: [], tools: []) == [.text("hi")])
        #expect(s.waitsForText)
        let answer = ToolMessage(t: "uploadStatus", json: #"{"t":"uploadStatus","key":"\#(Sending.asked)","have":0}"#)
        #expect(try s.heard(live: true, may: perms(), inbox: [], tools: [answer]).last == .finished)
    }

    @Test func whatThisDeviceMayNotIsSaid() {
        var files = Sending(Parcel(computer: "c", name: "Mac", files: ["a"])) { _ in 1 }
        #expect(throws: Mailman.Trouble.self) { try files.heard(live: true, may: perms(#"{"clipboard":true}"#), inbox: [], tools: []) }
        var text = Sending(Parcel(computer: "c", name: "Mac", text: "hi")) { _ in 1 }
        #expect(throws: Mailman.Trouble.self) { try text.heard(live: true, may: perms(#"{"files":true}"#), inbox: [], tools: []) }
    }

    @Test func aFileThatKeepsFailingIsGivenUp() throws {
        var s = Sending(Parcel(computer: "c", name: "Mac", files: ["a"])) { _ in 1 }
        _ = try s.heard(live: true, may: perms(), inbox: [], tools: [])
        let failed = message(#"{"t":"_uploadFailed","name":"a","error":"x"}"#)
        for _ in 0..<3 { #expect(try s.heard(live: true, may: perms(), inbox: [failed], tools: []) == [.file("a")]) }
        #expect(throws: Mailman.Trouble.self) { try s.heard(live: true, may: perms(), inbox: [failed], tools: []) }
    }
}
