import Foundation
import Observation

/// What was dictated, on this device only: not in backups, and closed whenever it's locked.
@Observable
final class DictationHistory {
    static let shared = DictationHistory(URL.applicationSupportDirectory.appending(path: "dictation", directoryHint: .isDirectory))
    static let most = 50

    nonisolated struct Item: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        var text: String
        var at = Date.now
        /// Where it was for.
        var computer: String
    }
    private(set) var items: [Item] = []
    @ObservationIgnored private let dir: URL
    @ObservationIgnored private var read = false
    @ObservationIgnored private var writing: Task<Void, Never>?
    private var file: URL { dir.appending(path: "history.json") }

    init(_ dir: URL) { self.dir = dir }

    func load() {
        guard !read, let data = try? Data(contentsOf: file) else { return }
        read = true
        items = (try? JSONDecoder().decode([Item].self, from: data)) ?? []
    }

    func add(_ text: String, computer: String) {
        load()
        items.insert(Item(text: text, computer: computer), at: 0)
        if items.count > Self.most { items.removeLast(items.count - Self.most) }
        write()
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        write()
    }

    func clear() {
        items = []
        write()
    }

    func found(_ words: String) -> [Item] {
        let words = words.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? items : items.filter { $0.text.localizedStandardContains(words) }
    }

    private func write() {
        read = true
        writing = Task { [items, dir, file, before = writing] in
            await before?.value
            await Native.off {
                let files = FileManager.default
                guard !items.isEmpty else { try? files.removeItem(at: file); return }
                try? files.createDirectory(at: dir, withIntermediateDirectories: true)
                var kept = dir, values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? kept.setResourceValues(values)
                try? JSONEncoder().encode(items).write(to: file, options: [.atomic, .completeFileProtection])
            }
        }
    }
    /// Once it's on the disk.
    func written() async { await writing?.value }
}
