import Foundation

/// What the app, its widgets and its share sheet all see: a folder of their own (the app group).
/// Only what's needed there is in it: the list to show, small pictures, and what waits to be
/// sent. Passes and tokens never are. (This file is in all three.)
nonisolated enum Shared {
    static let group = "group.dev.glassdesk.app"
    /// Nil in a build signed without the group: then nothing of this is there, and the app is as it was.
    static let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)

    static let sendURL = URL(string: "web+glass://outside/send")!

    static func openURL(_ id: String) -> URL {
        var c = URLComponents(string: "web+glass://outside/open")!
        c.queryItems = [URLQueryItem(name: "id", value: id)]
        return c.url!
    }

    enum Asked: Equatable { case send, open(String) }

    /// One of the two above. Nil: some other link.
    static func asked(_ url: URL) -> Asked? {
        guard url.scheme == "web+glass", url.host() == "outside" else { return nil }
        if url.path() == "/open", let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value { return .open(id) }
        return .send
    }
}

/// A computer, as the app last knew it.
nonisolated struct Card: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    /// An SF Symbol of its kind.
    var symbol: String
    /// Nil: only trying would tell.
    var online: Bool?
    /// When that was so.
    var seen: Date?
    /// When it was last opened here.
    var opened: Date?
    /// 0...1, when it said.
    var cpu: Double?
    var memory: Double?
    var diskFree: Int64?
    var battery: Double?
    var plugged: Bool?
    /// When it said so. All that's shown together is as old as the oldest of it.
    var measured: Date?

    /// How it was, and how long ago: a widget can't know how it is.
    func words(_ now: Date) -> String {
        guard let seen else { return "Not seen yet" }
        let age = now.timeIntervalSince(shown(now) ? min(seen, measured ?? seen) : seen)
        return switch online {
        case true? where fresh(now): age < 60 ? "Online" : "Online · \(agoWords(age))"
        case false?: age < 60 ? "Off" : "Off · \(agoWords(age))"
        default: "Last seen \(agoWords(age))"
        }
    }

    /// Lately enough to still call it online.
    func fresh(_ now: Date) -> Bool { online == true && seen.map { now.timeIntervalSince($0) < 15 * 60 } == true }

    /// Its numbers still say something.
    func shown(_ now: Date) -> Bool { online == true && cpu != nil && measured.map { now.timeIntervalSince($0) < 3600 } == true }
}

nonisolated func agoWords(_ seconds: TimeInterval) -> String {
    let minutes = Int(seconds / 60)
    return switch minutes {
    case ..<1: "just now"
    case ..<60: "\(minutes) min ago"
    case ..<(24 * 60): "\(minutes / 60) hr ago"
    case ..<(48 * 60): "yesterday"
    default: "\(minutes / 1440) days ago"
    }
}

/// Every computer the app knows, the one opened last first.
nonisolated struct Board: Codable, Equatable, Sendable {
    var cards: [Card] = []

    private static var file: URL? { Shared.folder?.appending(path: "board.json") }

    static func read() -> Board {
        guard let file, let data = try? Data(contentsOf: file) else { return Board() }
        return (try? JSONDecoder().decode(Board.self, from: data)) ?? Board()
    }

    func write() {
        guard let file = Self.file, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func order(_ a: Card, _ b: Card) -> Bool {
        let (x, y) = (a.opened ?? .distantPast, b.opened ?? .distantPast)
        return x != y ? x > y : (a.name.lowercased(), a.id) < (b.name.lowercased(), b.id)
    }

    /// The moments the words on these change, from now on: a timeline of them stays true by itself.
    static func moments(_ cards: [Card], from now: Date) -> [Date] {
        let minutes = [1, 2, 3, 4, 5, 7, 10, 15, 20, 30, 40, 50] + (1...23).map { $0 * 60 } + (1...6).map { $0 * 1440 }
        var all = Set<Date>()
        for at in Set(cards.flatMap { [$0.seen, $0.measured].compactMap(\.self) }) {
            for m in minutes { all.insert(at.addingTimeInterval(Double(m) * 60)) }
        }
        // (Seen seconds apart, they change together.)
        var out = [now]
        for d in all.sorted() where d.timeIntervalSince(out.last!) > 20 { out.append(d) }
        return Array(out.prefix(60))
    }
}

/// Small pictures of their screens, for the widgets. There only while the person wants previews
/// and Glass isn't behind Face ID; closed, like the app's own, while the device is locked.
nonisolated enum Snapshots {
    static var folder: URL? { Shared.folder?.appending(path: "pictures", directoryHint: .isDirectory) }

    static func file(_ id: String) -> URL? {
        folder?.appending(path: Data(id.utf8).base64EncodedString().replacing("/", with: "_").suffix(120) + ".jpg")
    }
}

/// Something shared from another app, waiting for the app to send it: a folder with the files
/// and a note. The note goes in last, so half of one is never taken for a whole.
nonisolated struct Parcel: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    /// Who it's for, by its id in the list, and what it's called.
    var computer: String
    var name: String
    var text: String?
    /// Their names in the folder.
    var files: [String] = []
    /// "3 photos".
    var what = ""
    var symbol = "doc"
    var made = Date.now

    static var outbox: URL? { Shared.folder?.appending(path: "outbox", directoryHint: .isDirectory) }
    var folder: URL? { Self.outbox?.appending(path: id.uuidString, directoryHint: .isDirectory) }
    func file(_ name: String) -> URL? { folder?.appending(path: "files", directoryHint: .isDirectory).appending(path: name) }
    private var note: URL? { folder?.appending(path: "parcel.json") }

    /// Written again as its parts go, so what went doesn't go twice.
    func write() throws {
        guard let folder, let note else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: note, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    var empty: Bool { text == nil && files.isEmpty }

    /// The ones waiting, oldest first.
    static func waiting() -> [Parcel] {
        folders.compactMap { try? JSONDecoder().decode(Parcel.self, from: Data(contentsOf: $0.appending(path: "parcel.json"))) }.sorted { $0.made < $1.made }
    }

    /// What was never finished (the share sheet was closed, or ran out of time) goes after a day.
    static func tidy(_ now: Date = .now) {
        for f in folders where !FileManager.default.fileExists(atPath: f.appending(path: "parcel.json").path) {
            let made = (try? f.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if now.timeIntervalSince(made) > 86400 { try? FileManager.default.removeItem(at: f) }
        }
    }

    private static var folders: [URL] {
        outbox.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.creationDateKey]) } ?? []
    }

    /// A name no other file in it has: "photo 2.jpg".
    static func free(_ name: String, among taken: [String]) -> String {
        let name = name.replacing("/", with: "-")
        guard taken.contains(name) else { return name }
        let (stem, ext) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
        return (2...).lazy.map { "\(stem) \($0)" + (ext.isEmpty ? "" : ".\(ext)") }.first { !taken.contains($0) }!
    }
}
