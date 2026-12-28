import Network
import SwiftUI
import UniformTypeIdentifiers

/// What was copied, there or here.
nonisolated struct Clip: Equatable, Sendable {
    var text = ""
    var html: String?
    var image = false
    var isEmpty: Bool { text.isEmpty && html == nil && !image }
}

/// Which news of the computer's clipboard is news.
nonisolated struct ClipNews {
    /// What's pasted from here is heard of again within this long.
    static let echo: TimeInterval = 4
    private var sent: (clip: Clip, at: Date)?
    private var last: (clip: Clip, change: Int)?

    mutating func sent(_ clip: Clip, now: Date = .now) { sent = (clip, now) }
    /// It's on this device's clipboard, which has changed this many times.
    mutating func took(_ clip: Clip, change: Int) { last = (clip, change) }

    /// Whether it belongs on this device's clipboard. `change`: how often that has changed.
    mutating func isNew(_ clip: Clip, change: Int, now: Date = .now) -> Bool {
        if clip.isEmpty { return false }
        if let sent, now.timeIntervalSince(sent.at) < Self.echo, sent.clip.image ? clip.image : same(sent.clip.text, clip.text) {
            last = (clip, change)
            return false
        }
        // Said again, with nothing copied here since. (Two pictures look the same from here.)
        if let last, last.clip == clip, last.change == change, !clip.image { return false }
        return true
    }

    private func same(_ a: String, _ b: String) -> Bool { a.replacing("\r\n", with: "\n") == b.replacing("\r\n", with: "\n") }
}

/// The two clipboards: copied there, it can be pasted here, and the other way round.
final class Clips {
    /// The computer takes no bigger ones. (`MAX_IMAGE`, `MAX_HTML` in clip.rs.)
    nonisolated static let biggestPicture = 8 << 20, mostHTML = 512 << 10

    private unowned let session: SessionModel
    private var news = ClipNews()
    /// The picture asked for last: only its answer counts.
    private var asked = 0
    private var waiting: Clip?
    private var asking: Task<Void, Never>?
    /// Copied while this app wasn't the one in front, which may not use the clipboard then.
    private var later: Clip?
    private var away = false
    private let network = NWPathMonitor()

    init(_ session: SessionModel) {
        self.session = session
        network.start(queue: .global(qos: .utility))
    }
    deinit { network.cancel() }

    // MARK: From the computer

    func heard(_ clip: Clip) {
        if away { later = clip; return }
        let board = UIPasteboard.general
        guard news.isNew(clip, change: board.changeCount) else { return }
        asking?.cancel()
        waiting = nil
        asked += 1
        if !clip.text.isEmpty || clip.html != nil {
            put(clip, picture: nil)
            session.say("Copied from \(session.name)", "doc.on.clipboard")
        }
        guard clip.image else { return }
        if network.currentPath.isExpensive || network.currentPath.isConstrained {
            // It may be several megabytes: theirs to spend.
            session.say("A picture was copied on \(session.name)", "photo", button: .init("Copy here") { [weak self] in self?.fetch(clip) })
        } else {
            asking = Task { [weak self] in
                // Some apps copy several times in a row.
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { self?.fetch(clip) }
            }
        }
    }

    private func fetch(_ clip: Clip) {
        asked += 1
        waiting = clip
        session.control(["t": "clipboardImage", "id": asked])
    }

    /// Its picture came (`_clipboardImage`). Computers before 0.20 don't say which request it answers.
    func pictureCame(_ id: Int?) {
        guard let png = Native.clipboardImage(session.id), let clip = waiting, id == nil || id == asked else { return }
        waiting = nil
        put(clip, picture: png)
        session.say("Picture copied from \(session.name)", "photo")
    }

    /// It said why there's no picture. True: it was about that.
    func failed(_ why: String) -> Bool {
        guard waiting != nil, why.contains("on the clipboard") else { return false }
        waiting = nil
        // One that's gone was replaced by something else, which is news of its own.
        if why.contains("too big") { session.say("The picture copied on \(session.name) is too big to bring here", "photo") }
        return true
    }

    private func put(_ clip: Clip, picture: Data?) {
        var item: [String: Any] = [:]
        if !clip.text.isEmpty { item[UTType.utf8PlainText.identifier] = clip.text }
        if let html = clip.html { item[UTType.html.identifier] = html }
        if let picture { item[UTType.png.identifier] = picture }
        UIPasteboard.general.items = [item]
        news.took(clip, change: UIPasteboard.general.changeCount)
    }

    func disconnected() {
        asking?.cancel()
        waiting = nil
    }

    func went(_ phase: ScenePhase) {
        away = phase == .background
        if phase == .active, let clip = later {
            later = nil
            heard(clip)
        }
    }

    // MARK: To the computer

    func paste() {
        let board = UIPasteboard.general
        if board.hasStrings, let text = board.string, !text.isEmpty {
            paste(text, html: Self.html(board))
        } else if board.hasImages {
            paste(picture: board)
        } else if !board.hasStrings {
            session.say("Nothing to paste: copy something first", "doc.on.clipboard")
        }
    }

    func paste(_ text: String, html: String? = nil) {
        var message: [String: Any] = ["t": "clipboard", "text": text, "paste": true]
        if let html, html.utf8.count <= Self.mostHTML { message["html"] = html }
        news.sent(Clip(text: text))
        session.control(message)
    }

    private func paste(picture board: UIPasteboard) {
        // As it is, if the computer can read it: nothing lost, and the right way up.
        for type in [UTType.png, .jpeg] {
            if let data = board.data(forPasteboardType: type.identifier), data.count <= Self.biggestPicture {
                return paste(image: data, type.preferredMIMEType ?? "image/png")
            }
        }
        guard let image = board.image else { return }
        Task {
            let made = await Native.off { () -> (Data, String)? in
                let upright = UIGraphicsImageRenderer(size: image.size, format: .init(for: .init(displayScale: image.scale))).image { _ in image.draw(at: .zero) }
                if let png = upright.pngData(), png.count <= Self.biggestPicture { return (png, "image/png") }
                if let jpeg = upright.jpegData(compressionQuality: 0.85), jpeg.count <= Self.biggestPicture { return (jpeg, "image/jpeg") }
                return nil
            }
            if let (data, mime) = made { paste(image: data, mime) } else { session.say("That picture is too big to paste. Send it as a file instead.", "photo") }
        }
    }

    private func paste(image: Data, _ mime: String) {
        news.sent(Clip(image: true))
        session.paste(image: image, mime)
    }

    /// The rich text on a clipboard, as HTML; apps here mostly copy RTF.
    static func html(_ board: UIPasteboard) -> String? {
        if board.contains(pasteboardTypes: [UTType.html.identifier]) {
            switch board.value(forPasteboardType: UTType.html.identifier) {
            case let s as String: return s
            case let d as Data: return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .utf16)
            default: break
            }
        }
        for (type, kind) in [(UTType.rtf, NSAttributedString.DocumentType.rtf), (.flatRTFD, .rtfd)] {
            if let data = board.data(forPasteboardType: type.identifier), let html = html(data, kind) { return html }
        }
        return nil
    }

    static func html(_ data: Data, _ kind: NSAttributedString.DocumentType) -> String? {
        guard data.count < 2 << 20,
              let rich = try? NSAttributedString(data: data, options: [.documentType: kind], documentAttributes: nil),
              let html = try? rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue])
        else { return nil }
        return String(data: html, encoding: .utf8)
    }
}
