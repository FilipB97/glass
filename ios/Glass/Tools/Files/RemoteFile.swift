import Foundation
import UniformTypeIdentifiers

/// Something in a folder on the computer. (`Entry` in browse.rs.)
nonisolated struct RemoteFile: Decodable, Hashable, Identifiable, Sendable {
    var name: String
    var dir: Bool
    var size: Int64
    /// Unix seconds; 0: not known.
    var modified: Double
    /// "image", "pdf", "video", "audio", "text", "archive", "app" or "".
    var kind: String

    var id: String { name }
    var app: Bool { kind == "app" }
    /// It comes as a zip: a folder, or a Mac app, which is one.
    var zipped: Bool { dir || app }
    /// What it's called once it's here.
    var arrives: String { zipped ? name + ".zip" : name }
    var hasThumbnail: Bool { !dir && ["image", "pdf", "video"].contains(kind) }
    var date: Date? { modified > 0 ? Date(timeIntervalSince1970: modified) : nil }
    var type: UTType { zipped ? .zip : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data }

    var icon: String {
        if dir { return "folder.fill" }
        return switch kind {
        case "image": "photo"
        case "pdf": "doc.richtext"
        case "video": "film"
        case "audio": "waveform"
        case "text": "doc.text"
        case "archive": "zipper.page"
        case "app": "app.dashed"
        default: "document"
        }
    }

    /// For people who hear it.
    var kindName: String {
        if dir { return "Folder" }
        return switch kind {
        case "image": "Picture"
        case "pdf": "PDF"
        case "video": "Video"
        case "audio": "Sound"
        case "text": "Text"
        case "archive": "Archive"
        case "app": "App"
        default: (name as NSString).pathExtension.isEmpty ? "File" : (name as NSString).pathExtension.uppercased()
        }
    }
}

/// A folder's contents, as the computer sends them.
nonisolated struct Listing: Decodable, Sendable {
    var path: String
    var entries: [RemoteFile]
    var truncated: Bool
    var error: String?
    /// The request it answers. None: something changed in the folder, or the computer is too
    /// old to say.
    var req: Int?
}

/// A place on the computer, from its home folder on ("Documents/Taxes"; "" is home itself).
nonisolated enum RemotePath {
    static func join(_ dir: String, _ name: String) -> String { dir.isEmpty ? name : "\(dir)/\(name)" }
    static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }

    /// Why something can't be called that; nil: it can. (The computer checks again.)
    static func problem(with name: String, hidden: Bool, taken: [String] = []) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Enter a name." }
        if name == "." || name == ".." || name.contains(where: { "/\\\0".contains($0) }) { return "A name can’t have / or \\ in it." }
        if name.utf8.count > 255 { return "That name is too long." }
        if name.hasPrefix(".") && !hidden { return "Names that start with a dot are hidden. Turn on Show Hidden Files first." }
        if taken.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return "“\(name)” is already in this folder. Choose another name." }
        return nil
    }
}

/// How a folder is put in order: folders first, always.
nonisolated struct FileOrder: Equatable, Sendable {
    enum Key: String, CaseIterable, Sendable {
        case name, kind, date, size
        var title: String { rawValue.capitalized }
    }
    var key = Key.name
    var reversed = false

    /// Picked again, it turns around. Newest and biggest come first.
    mutating func pick(_ k: Key) {
        if k == key { reversed.toggle() } else { (key, reversed) = (k, false) }
    }

    func apply(_ files: [RemoteFile], matching search: String = "") -> [RemoteFile] {
        let search = search.trimmingCharacters(in: .whitespaces)
        let some = search.isEmpty ? files : files.filter { $0.name.localizedStandardContains(search) }
        return some.sorted { a, b in
            if a.dir != b.dir { return a.dir }
            let byName = a.name.localizedStandardCompare(b.name)
            var order: ComparisonResult = switch key {
            case .name: byName
            case .kind: a.kindName.localizedStandardCompare(b.kindName)
            case .date: a.modified == b.modified ? .orderedSame : a.modified > b.modified ? .orderedAscending : .orderedDescending
            case .size: a.size == b.size ? .orderedSame : a.size > b.size ? .orderedAscending : .orderedDescending
            }
            if order == .orderedSame { return byName == .orderedAscending }
            if reversed { order = order == .orderedAscending ? .orderedDescending : .orderedAscending }
            return order == .orderedAscending
        }
    }
}

/// What the computer said went wrong, without what only a programmer wants.
nonisolated func plainly(_ error: String, on computer: String) -> String {
    if error.contains("Operation not permitted") {
        return "\(computer) doesn’t let Glass in here. On it, open System Settings › Privacy & Security › Files & Folders, and allow Glass."
    }
    let text = error.replacing(/\ \(os error \d+\)/, with: "").replacing("'", with: "’")
    guard let first = text.first else { return "It didn’t work." }
    let sentence = first.uppercased() + text.dropFirst()
    return sentence.hasSuffix(".") ? sentence : sentence + "."
}
