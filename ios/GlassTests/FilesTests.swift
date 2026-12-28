import Foundation
import Testing
import UIKit
@testable import Glass

struct FilesTests {
    private func file(_ name: String, dir: Bool = false, size: Int64 = 1, modified: Double = 1, kind: String = "") -> RemoteFile {
        RemoteFile(name: name, dir: dir, size: size, modified: modified, kind: kind)
    }

    // MARK: Names

    @Test func namesThatCantBe() {
        for bad in ["", "  ", ".", "..", "a/b", "../x", "a\\b", "a\0b", String(repeating: "é", count: 128), ".secret"] {
            #expect(RemotePath.problem(with: bad, hidden: false) != nil, "\(bad)")
        }
        for good in ["a", "Taxes 2025", "a.b.c", "日本語.txt", "it’s…"] { #expect(RemotePath.problem(with: good, hidden: false) == nil, "\(good)") }
        #expect(RemotePath.problem(with: ".secret", hidden: true) == nil)
    }

    @Test func aNameThatsTakenIsNotTakenAgain() {
        #expect(RemotePath.problem(with: "NOTES.md", hidden: false, taken: ["Notes.md"])?.contains("already") == true)
        #expect(RemotePath.problem(with: "Notes.txt", hidden: false, taken: ["Notes.md"]) == nil)
    }

    @Test func placesFromHomeOn() {
        #expect(RemotePath.join("", "Documents") == "Documents")
        #expect(RemotePath.join("Documents", "Taxes") == "Documents/Taxes")
        #expect(RemotePath.name("Documents/Taxes") == "Taxes")
        #expect(RemotePath.name("") == "")
    }

    // MARK: Order

    @Test func foldersFirstAndNumbersAsPeopleCount() {
        let all = [file("b10.txt"), file("b2.txt"), file("Zoo", dir: true), file("a.txt")]
        #expect(FileOrder().apply(all).map(\.name) == ["Zoo", "a.txt", "b2.txt", "b10.txt"])
        #expect(FileOrder(key: .name, reversed: true).apply(all).map(\.name) == ["Zoo", "b10.txt", "b2.txt", "a.txt"])
    }

    @Test func newestAndBiggestFirst() {
        let all = [file("old", size: 9, modified: 1), file("new", size: 1, modified: 5), file("same", size: 1, modified: 5)]
        #expect(FileOrder(key: .date).apply(all).map(\.name) == ["new", "same", "old"])
        #expect(FileOrder(key: .size).apply(all).map(\.name) == ["old", "new", "same"])
        var order = FileOrder(key: .date)
        order.pick(.date)
        #expect(order.reversed)
        order.pick(.size)
        #expect(order == FileOrder(key: .size))
    }

    @Test func searchingLooksPastCaseAndAccents() {
        let all = [file("Résumé.pdf"), file("Letter.txt")]
        #expect(FileOrder().apply(all, matching: "resume").map(\.name) == ["Résumé.pdf"])
        #expect(FileOrder().apply(all, matching: "  ").count == 2)
    }

    // MARK: What the computer says

    @Test func aListingWithAndWithoutItsRequest() throws {
        let json = #"{"t":"files","path":"Documents","entries":[{"name":"a.png","dir":false,"size":12,"modified":1700000000,"kind":"image"}],"truncated":false"#
        let new = try JSONDecoder().decode(Listing.self, from: Data((json + #","req":4}"#).utf8))
        #expect(new.req == 4 && new.entries[0].hasThumbnail && new.entries[0].type == .png)
        #expect(try JSONDecoder().decode(Listing.self, from: Data((json + "}").utf8)).req == nil)
    }

    @Test func foldersAndAppsComeAsZips() {
        #expect(file("Taxes", dir: true).arrives == "Taxes.zip")
        #expect(file("Notes.app", kind: "app").arrives == "Notes.app.zip")
        #expect(file("a.txt").arrives == "a.txt")
    }

    @Test func errorsInPlainWords() {
        #expect(plainly("Permission denied (os error 13)", on: "Mac") == "Permission denied.")
        #expect(plainly("a file can't go there", on: "Mac") == "A file can’t go there.")
        #expect(plainly("Operation not permitted (os error 1)", on: "Mac").contains("Privacy & Security"))
        #expect(!plainly("", on: "Mac").isEmpty)
    }

    // MARK: The clipboards

    @Test func whatWasPastedFromHereIsNoNews() {
        var news = ClipNews()
        func isNew(_ c: Clip, change: Int, now: Date = .now) -> Bool { news.isNew(c, change: change, now: now) }
        let now = Date.now
        news.sent(Clip(text: "a\nb"), now: now)
        #expect(!isNew(Clip(text: "a\r\nb"), change: 1, now: now + 1))
        #expect(isNew(Clip(text: "other"), change: 1, now: now + 1))
        // Much later, it was copied there.
        #expect(isNew(Clip(text: "a\nb"), change: 2, now: now + 60))
    }

    @Test func theSameAgainIsNewsOnceSomethingElseWasCopiedHere() {
        var news = ClipNews()
        func isNew(_ c: Clip, change: Int, now: Date = .now) -> Bool { news.isNew(c, change: change, now: now) }
        news.took(Clip(text: "a"), change: 7)
        #expect(!isNew(Clip(text: "a"), change: 7))
        #expect(isNew(Clip(text: "a"), change: 8))
        #expect(!isNew(Clip(), change: 9))
        // Another picture says the same of itself.
        news.took(Clip(image: true), change: 9)
        #expect(isNew(Clip(image: true), change: 9))
    }

    @MainActor @Test func richTextGoesAsHTML() throws {
        let rich = NSAttributedString(string: "bold", attributes: [.font: UIFont.boldSystemFont(ofSize: 12)])
        let rtf = try rich.data(from: NSRange(location: 0, length: 4), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let html = try #require(Clips.html(rtf, .rtf))
        #expect(html.contains("bold") && html.contains("font"))
    }

    // MARK: On their way

    @MainActor @Test func severalFilesInOneLine() {
        typealias T = SessionModel.Transfer
        let up = T(number: 1, name: "a.txt", up: true, done: 25, total: 100), down = T(number: 2, name: "b.txt", up: false, done: 75, total: 100)
        #expect(TransferCard.title([up]) == "a.txt")
        #expect(TransferCard.title([up, up]) == "Sending 2 files")
        #expect(TransferCard.title([down, down]) == "Getting 2 files")
        #expect(TransferCard.fraction([up, down]) == 0.5)
        #expect(TransferCard.fraction([up, T(number: 3, name: "c.zip", up: false, done: 5, total: nil)]) == nil)
        #expect(TransferCard.title([T(number: 1, name: "a.txt", up: true, done: 1, total: 2, paused: true)]).contains("waits"))
    }
}

/// Files going both ways, with a real host (`ios/e2e.sh` starts one).
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["GLASS_HOST"] != nil))
final class FilesWithAHostTests {
    private let host = ProcessInfo.processInfo.environment["GLASS_HOST"] ?? ""
    private let id: Int64
    private var heard: [News.Message] = []
    private var tools: [ToolMessage] = []
    private var lives = 0
    private var status = News.Status.connecting

    init() async throws {
        let target = Target(name: "Test", dns: "http://\(host)", token: ProcessInfo.processInfo.environment["GLASS_TOKEN"])
        id = Native.open(target, sound: false)
        let id = id
        Task { [weak self] in
            while let n = await Native.next(id) {
                guard let self else { return }
                if n.status == .live, status != .live { lives += 1 }
                status = n.status
                heard += n.inbox
                tools += n.tools
            }
        }
        try await ask("/test/slow-files?ms=0", "POST")
        try await ask("/test/home", "DELETE")
        try await until("connected") { self.status == .live }
    }
    deinit { glass_close(id) }

    @discardableResult private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        if let body { r.httpBody = Data(body.utf8); r.setValue("application/json", forHTTPHeaderField: "content-type") }
        return try await URLSession.shared.data(for: r).0
    }

    private struct There: Decodable { var path: String; var dir: Bool; var size: Int }
    private func home() async throws -> [String: Int] {
        Dictionary(uniqueKeysWithValues: try JSONDecoder().decode([There].self, from: await ask("/test/home")).filter { !$0.dir }.map { ($0.path, $0.size) })
    }

    private func until(_ what: String, _ seconds: Double = 15, _ yes: () -> Bool) async throws {
        let end = Date.now + seconds
        while !yes() {
            if Date.now > end { throw Problem("Not \(what) in time. Heard: \(heard.suffix(6).map { "\($0.t) \($0.error ?? $0.msg ?? "") \($0.done ?? -1)" })") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func made(_ name: String, _ bytes: Data) throws -> URL {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: name)
        try bytes.write(to: file)
        return file
    }

    private func said(_ t: String) -> News.Message? { heard.first { $0.t == t } }

    @Test func aFileComesWhole() async throws {
        Native.control(id, ["t": "filesFetch", "path": "Documents/Letter.txt"])
        try await until("here") { self.said("_file") != nil }
        let m = try #require(said("_file"))
        #expect(m.name == "Letter.txt" && m.fetch == "Documents/Letter.txt")
        #expect(try Data(contentsOf: URL(filePath: m.path!)).count == (try await home())["Documents/Letter.txt"])
    }

    @Test func aDownloadCarriesOnAfterTheConnectionWent() async throws {
        try await ask("/test/slow-files?ms=200", "POST")
        Native.control(id, ["t": "filesFetch", "path": "Downloads/Backup.zip"])
        try await until("begun") { self.heard.contains { $0.t == "_progress" && ($0.done ?? 0) > 300_000 } }
        try await ask("/test/kick", "POST")
        try await until("waiting") { self.heard.contains { $0.t == "_progress" && $0.paused == true } }
        let at = heard.count
        try await ask("/test/slow-files?ms=0", "POST")
        try await until("here", 30) { self.said("_file") != nil }
        #expect(lives == 2)
        // From where it was, not from the start.
        let first = heard[at...].first { $0.t == "_progress" && $0.paused != true }
        #expect(first?.done ?? 0 > 200_000)
        let size = try await home()["Downloads/Backup.zip"]
        #expect(try Data(contentsOf: URL(filePath: said("_file")!.path!)).count == size)
    }

    @Test func anUploadCarriesOnAfterTheConnectionWent() async throws {
        try await ask("/test/slow-files?ms=200", "POST")
        let bytes = Data((0..<6_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        glass_send_file_to(id, try made("Film.bin", bytes).path, "Movies")
        try await until("begun") { self.heard.contains { $0.t == "_progress" && ($0.done ?? 0) > 300_000 } }
        try await ask("/test/kick", "POST")
        try await until("waiting") { self.heard.contains { $0.t == "_progress" && $0.paused == true } }
        try await ask("/test/slow-files?ms=0", "POST")
        try await until("sent", 30) { self.heard.contains { $0.t == "_progress" && $0.done == 6_000_000 } }
        try await until("saved") { self.tools.contains { $0.t == "fileSaved" } }
        #expect(lives == 2)
        // And it's the same file there: fetched back, byte for byte.
        #expect(try await home()["Movies/Film.bin"] == bytes.count)
        Native.control(id, ["t": "filesFetch", "path": "Movies/Film.bin"])
        try await until("back") { self.said("_file") != nil }
        #expect(try Data(contentsOf: URL(filePath: said("_file")!.path!)) == bytes)
    }

    @Test func aFileOfTheSameNameStays() async throws {
        let before = try #require(try await home()["Documents/Letter.txt"])
        glass_send_file_to(id, try made("Letter.txt", Data("mine".utf8)).path, "Documents")
        try await until("saved") { self.tools.contains { $0.t == "fileSaved" } }
        let now = try await home()
        #expect(now["Documents/Letter.txt"] == before)
        #expect(now["Documents/Letter (1).txt"] == 4)
    }

    @Test func aStoppedUploadLeavesNothing() async throws {
        try await ask("/test/slow-files?ms=200", "POST")
        glass_send_file_to(id, try made("Unwanted.bin", Data(count: 6_000_000)).path, "Movies")
        try await until("begun") { self.heard.contains { $0.t == "_progress" && ($0.done ?? 0) > 0 } }
        glass_stop_file(id, try #require(said("_progress")?.id))
        try await until("stopped") { self.said("_cancelled") != nil }
        try await ask("/test/slow-files?ms=0", "POST")
        try await Task.sleep(for: .seconds(1))
        #expect(try await home().keys.filter { $0.hasPrefix("Movies/") } == [])
        #expect(lives == 1)
    }

    @Test func aStoppedDownloadNeverComes() async throws {
        try await ask("/test/slow-files?ms=200", "POST")
        Native.control(id, ["t": "filesFetch", "path": "Downloads/Backup.zip"])
        try await until("begun") { self.heard.contains { $0.t == "_progress" && ($0.done ?? 0) > 0 } }
        glass_stop_file(id, try #require(said("_progress")?.id))
        try await until("stopped") { self.said("_cancelled") != nil }
        try await ask("/test/slow-files?ms=0", "POST")
        try await Task.sleep(for: .seconds(1))
        #expect(said("_file") == nil && said("error") == nil && lives == 1)
    }

    @Test func outsideTheHomeFolderNothing() async throws {
        for path in ["../../etc/hosts", "/etc/hosts", "Documents/../../../etc/hosts"] {
            heard = []
            Native.control(id, ["t": "filesFetch", "path": path])
            try await until("refused") { self.said("error") != nil }
            #expect(said("_file") == nil)
        }
    }
}
