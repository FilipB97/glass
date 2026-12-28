import UIKit
import UniformTypeIdentifiers

/// One thing shared. (The share sheet's; it's in the app too, for its tests.)
struct Part {
    enum Kind: Equatable { case photo, video, file(String?), link, text }
    let kind: Kind
    private let from: NSItemProvider
    private let type: String

    init?(_ p: NSItemProvider) {
        guard let (kind, type) = Self.pick(p.registeredTypeIdentifiers, named: p.suggestedName) else { return nil }
        (self.kind, self.type, from) = (kind, type, p)
    }

    /// What it is, and which of its forms to take. A text file is a file; a web page is its link.
    static func pick(_ types: [String], named: String? = nil) -> (Kind, String)? {
        let all = types.compactMap { UTType($0) }
        func first(_ of: UTType) -> UTType? { all.first { $0.conforms(to: of) } }
        if let t = first(.image) { return (.photo, t.identifier) }
        if let t = first(.movie) { return (.video, t.identifier) }
        if first(.fileURL) != nil {
            // Its own type: that one gives the file itself.
            let own = all.first { !$0.conforms(to: .url) && ($0.conforms(to: .data) || $0.conforms(to: .package)) } ?? .fileURL
            return (.file(named), own.identifier)
        }
        if let t = first(.url) { return (.link, t.identifier) }
        if let t = first(.plainText) { return (.text, t.identifier) }
        if let t = first(.data) { return (.file(named), t.identifier) }
        return nil
    }

    /// "3 photos", and a symbol for it.
    static func words(_ kinds: [Kind]) -> (String, String) {
        let n = kinds.count
        func all(_ yes: (Kind) -> Bool) -> Bool { !kinds.isEmpty && kinds.allSatisfy(yes) }
        if all({ $0 == .photo }) { return (n == 1 ? "the photo" : "\(n) photos", n == 1 ? "photo" : "photo.on.rectangle") }
        if all({ $0 == .video }) { return (n == 1 ? "the video" : "\(n) videos", "video") }
        if all({ $0 == .photo || $0 == .video }) { return ("\(n) photos and videos", "photo.on.rectangle") }
        // A page often comes with its title.
        if all({ $0 == .link || $0 == .text }) { return kinds.contains(.link) ? ("the link", "link") : ("the text", "text.alignleft") }
        if n == 1, case .file(let name?) = kinds[0] { return ("“\(name)”", "doc") }
        return (n == 1 ? "the file" : "\(n) items", n == 1 ? "doc" : "doc.on.doc")
    }

    func text() async -> String? {
        let item = try? await from.loadItem(forTypeIdentifier: type)
        return switch item {
        case let url as URL: url.absoluteString
        case let s as String: s
        case let s as NSAttributedString: s.string
        case let d as Data: kind == .link ? URL(dataRepresentation: d, relativeTo: nil)?.absoluteString : String(data: d, encoding: .utf8)
        default: nil
        }
    }

    /// Copies it into the parcel, never through memory: a video is bigger than this may use.
    func file(into parcel: Parcel) async throws -> String {
        guard let folder = parcel.folder?.appending(path: "files", directoryHint: .isDirectory) else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let taken = parcel.files
        do {
            return try await withCheckedThrowingContinuation { c in
                // The file is only lent, until this returns.
                _ = from.loadFileRepresentation(forTypeIdentifier: type) { @Sendable url, error in
                    c.resume(with: Result {
                        guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                        let name = Parcel.free(url.lastPathComponent, among: taken)
                        try FileManager.default.copyItem(at: url, to: folder.appending(path: name))
                        return name
                    })
                }
            }
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            throw error
        } catch {
            // Some apps give no file: a picture as it is (a screenshot just taken), or where it is.
            let item = try await from.loadItem(forTypeIdentifier: type)
            if let url = item as? URL, url.isFileURL {
                let lent = url.startAccessingSecurityScopedResource()
                defer { if lent { url.stopAccessingSecurityScopedResource() } }
                let name = Parcel.free(url.lastPathComponent, among: taken)
                try FileManager.default.copyItem(at: url, to: folder.appending(path: name))
                return name
            }
            guard let png = (item as? UIImage)?.pngData() else { throw error }
            let name = Parcel.free((from.suggestedName ?? "Image") + ".png", among: taken)
            try png.write(to: folder.appending(path: name))
            return name
        }
    }
}
