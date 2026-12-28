import SwiftUI

/// Small pictures of what's in files, asked for as they come into sight, a few at a time.
final class Thumbnails {
    private static let atOnce = 4
    private final class Ask {
        let path: String, key: String
        var answer: CheckedContinuation<UIImage?, Never>?
        init(_ path: String, _ key: String, _ answer: CheckedContinuation<UIImage?, Never>) { (self.path, self.key, self.answer) = (path, key, answer) }
        func say(_ image: UIImage?) { answer?.resume(returning: image); answer = nil }
    }
    private let kept = NSCache<NSString, UIImage>()
    /// The computer has none of these.
    private var none: Set<String> = []
    private var waiting: [Ask] = []
    private var asked: [String: [Ask]] = [:]
    private let send: (String) -> Void

    init(send: @escaping (String) -> Void) {
        self.send = send
        kept.countLimit = 600
    }

    /// Changed since, it's another picture.
    private static func key(_ path: String, _ file: RemoteFile) -> String { "\(path)\n\(file.modified)" }

    func now(_ path: String, _ file: RemoteFile) -> UIImage? { kept.object(forKey: Self.key(path, file) as NSString) }

    /// Nil: there is none, or it scrolled away before its turn.
    func image(_ path: String, _ file: RemoteFile) async -> UIImage? {
        let key = Self.key(path, file)
        if let image = kept.object(forKey: key as NSString) { return image }
        if none.contains(key) || Task.isCancelled { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                waiting.append(Ask(path, key, c))
                pump()
            }
        } onCancel: {
            Task { @MainActor in self.leave(key) }
        }
    }

    private func leave(_ key: String) {
        guard let at = waiting.firstIndex(where: { $0.key == key }) else { return }
        waiting.remove(at: at).say(nil)
    }

    private func pump() {
        while asked.count < Self.atOnce, !waiting.isEmpty {
            // What came into sight last is what's being looked at.
            let next = waiting.removeLast()
            if asked[next.path] != nil {
                asked[next.path]?.append(next)
                continue
            }
            asked[next.path] = [next]
            send(next.path)
            Task { [weak self, weak next] in
                // One it's stuck on doesn't hold up the others.
                try? await Task.sleep(for: .seconds(20))
                if let self, let next, asked[next.path]?.first === next { answer(next.path, nil) }
            }
        }
    }

    private nonisolated struct Answer: Decodable { var path: String; var data: String? }

    func got(_ m: ToolMessage) {
        Task {
            let (path, image) = await Native.off { () -> (String?, UIImage?) in
                guard let a: Answer = m.read() else { return (nil, nil) }
                let png = a.data?.split(separator: ",").last.flatMap { Data(base64Encoded: String($0)) }
                return (a.path, png.flatMap(UIImage.init(data:))?.preparingForDisplay())
            }
            guard let path else { return }
            if image == nil, let key = asked[path]?.first?.key { none.insert(key) }
            answer(path, image)
        }
    }

    private func answer(_ path: String, _ image: UIImage?) {
        guard let asks = asked.removeValue(forKey: path) else { return }
        if let image, let key = asks.first?.key { kept.setObject(image, forKey: key as NSString) }
        for a in asks { a.say(image) }
        pump()
    }

    /// The connection those were asked on is gone.
    func reset() {
        let all = waiting + asked.values.joined()
        waiting = []
        asked = [:]
        for a in all { a.say(nil) }
    }
}
