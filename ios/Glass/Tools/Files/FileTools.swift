import SwiftUI
import UniformTypeIdentifiers

/// A folder on the computer, as last heard.
@Observable
final class Folder {
    let path: String
    /// What's shown of it: what matches the search, in order.
    private(set) var shown: [RemoteFile] = []
    private(set) var count = 0
    private(set) var loaded = false
    fileprivate(set) var error: String?
    private(set) var truncated = false
    var search = "" { didSet { if search != oldValue { arrange() } } }
    @ObservationIgnored private(set) var all: [RemoteFile] = []
    @ObservationIgnored fileprivate var order = FileOrder() { didSet { if order != oldValue { arrange() } } }
    /// The request whose answer counts.
    @ObservationIgnored fileprivate var asked = 0
    @ObservationIgnored fileprivate var reloading: Task<Void, Never>?
    @ObservationIgnored private var arranging: Task<Void, Never>?
    @ObservationIgnored private var loading: [CheckedContinuation<Void, Never>] = []

    init(_ path: String) { self.path = path }

    fileprivate func take(_ l: Listing) {
        error = l.error
        if l.error == nil { (all, truncated) = (l.entries, l.truncated) } else { (all, truncated) = ([], false) }
        arrange()
    }

    /// In order, off to the side: a folder may have thousands.
    private func arrange() {
        arranging?.cancel()
        let (all, order, search) = (all, order, search)
        arranging = Task {
            let some = await Native.off { order.apply(all, matching: search) }
            guard !Task.isCancelled else { return }
            if some != shown { shown = some }
            if count != all.count { count = all.count }
            if !loaded, asked > 0 { loaded = true }
            settle()
        }
    }

    fileprivate func settle() {
        loading.forEach { $0.resume() }
        loading = []
    }
    fileprivate func settled() async { await withCheckedContinuation { loading.append($0) } }
}

/// A file being fetched from the computer, and what's to be done with it.
@Observable
final class Fetch {
    let path: String
    let file: RemoteFile
    /// Nil: it hasn't begun.
    fileprivate(set) var fraction: Double?
    @ObservationIgnored fileprivate var number: UInt32?
    @ObservationIgnored fileprivate var asked = false
    @ObservationIgnored fileprivate var then: [(Result<URL, any Error>) -> Void] = []

    init(_ path: String, _ file: RemoteFile) { (self.path, self.file) = (path, file) }
}

/// The computer's files, and what was copied there.
@Observable
final class FileTools: SessionTool {
    private static let atOnce = 3
    /// Bigger than this isn't fetched just for a look without asking.
    static let big: Int64 = 200 << 20

    @ObservationIgnored unowned let session: SessionModel
    @ObservationIgnored private(set) lazy var clips = Clips(session)
    @ObservationIgnored private(set) lazy var thumbnails = Thumbnails { [weak self] in self?.session.control(["t": "filesThumb", "path": $0]) }

    /// The folders gone into, from the home folder on: whole paths.
    var path: [String] = []
    var icons = UserDefaults.standard.bool(forKey: "files.icons") { didSet { UserDefaults.standard.set(icons, forKey: "files.icons") } }
    private(set) var order = FileOrder(key: .init(rawValue: UserDefaults.standard.string(forKey: "files.order") ?? "") ?? .name, reversed: UserDefaults.standard.bool(forKey: "files.reversed"))
    var hidden = UserDefaults.standard.bool(forKey: "files.hidden") {
        didSet {
            UserDefaults.standard.set(hidden, forKey: "files.hidden")
            folders.values.forEach { $0.asked = 0 }
            loadTop()
        }
    }
    /// By where they are there.
    private(set) var fetches: [String: Fetch] = [:]
    /// The names of what was copied on the computer.
    private(set) var copied: [String] = []
    /// Goes up with each connection, for what's in sight to ask again.
    private(set) var connection = 0
    /// Files here, to show or share.
    var looking: URL?
    var sharing: Shared?
    var problem: Trouble?

    struct Shared: Identifiable { let id = UUID(); let files: [URL] }
    struct Trouble: Equatable { var title: String; var text: String }

    @ObservationIgnored private var folders: [String: Folder] = [:]
    @ObservationIgnored private var requests: [Int: Folder] = [:]
    @ObservationIgnored private var lastRequest = 0
    /// It says which request a listing answers. (0.24 and newer.)
    @ObservationIgnored private var answersByNumber = false
    /// What's being changed, in words for when it can't be.
    @ObservationIgnored private var changes: [String] = []
    @ObservationIgnored private var queue: [Fetch] = []
    /// Given up on before they began.
    @ObservationIgnored private var unwanted: Set<String> = []
    @ObservationIgnored private var here: [String: (url: URL, file: RemoteFile)] = [:]
    @ObservationIgnored private var lastLook: String?
    @ObservationIgnored private var nativeSession: Int64 = 0
    @ObservationIgnored private var background = UIBackgroundTaskIdentifier.invalid
    /// Where fetched files are until they go somewhere, for this session only.
    @ObservationIgnored private let cache: URL

    init(_ session: SessionModel) {
        self.session = session
        let all = URL.temporaryDirectory.appending(path: "fetched", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: all)
        cache = all.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        // Halves from a session the app didn't live to see the end of.
        let received = URL.applicationSupportDirectory.appending(path: "glass/received")
        for f in (try? FileManager.default.contentsOfDirectory(at: received, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) }
    }
    deinit { try? FileManager.default.removeItem(at: cache) }

    var canBrowse: Bool { session.tools.welcome.owns("browse") && session.tools.welcome.perms.files }
    var canGet: Bool { session.tools.welcome.perms.files }
    var trash: String { session.windows ? "Recycle Bin" : "Trash" }
    var open: Bool { session.tools.sheet == .files }

    // MARK: The connection

    func connected(_ welcome: Abilities) {
        connection += 1
        requests = [:]
        changes = []
        answersByNumber = false
        if open {
            if canBrowse { loadTop() } else { session.tools.sheet = nil }
        }
        // A connection made from scratch knows nothing of what was on its way.
        let fresh = nativeSession != session.id
        nativeSession = session.id
        for f in fetches.values where f.asked && (fresh || f.number == nil) {
            f.number = nil
            session.control(["t": "filesFetch", "path": f.path])
        }
        pump()
    }

    func disconnected() {
        thumbnails.reset()
        clips.disconnected()
        copied = []
        folders.values.forEach { $0.settle() }
    }

    func went(_ phase: ScenePhase) {
        clips.went(phase)
        if phase == .background, !session.transfers.isEmpty || !fetches.isEmpty {
            // What's nearly here gets the time there is.
            background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackground() }
        } else if phase == .active {
            endBackground()
        }
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private nonisolated struct Names: Decodable { var names: [String] }
    private nonisolated struct Number: Decodable { var id: Int? }

    func got(_ m: ToolMessage) {
        switch m.t {
        case "files":
            Task {
                guard let l: Listing = await Native.off({ m.read() }) else { return }
                got(l)
            }
        case "filesThumb": thumbnails.got(m)
        case "fileSaved":
            if open { changed(folder(path.last ?? "")) }
        case "_clipboardImage": clips.pictureCame(m.read(Number.self)?.id)
        case "clipboardFiles":
            guard canGet, session.tools.welcome.perms.clipboard, let names = m.read(Names.self)?.names, let first = names.first else { return }
            copied = names
            session.say(names.count == 1 ? "“\(first)” was copied on \(session.name)" : "\(names.count) files were copied on \(session.name)", "doc.on.doc", button: .init("Download") { [weak self] in self?.getCopied() })
        default: break
        }
    }

    func getCopied() {
        copied = []
        session.control(["t": "downloadClipboardFiles"])
    }

    /// The computer's own file chooser, on its own screen.
    func choose() {
        session.tools.sheet = nil
        session.control(["t": "pickFiles"])
        session.say("Choose the files on \(session.name)’s screen", "macwindow")
    }

    // MARK: Folders

    func folder(_ path: String) -> Folder {
        if let f = folders[path] { return f }
        let f = Folder(path)
        f.order = order
        folders[path] = f
        return f
    }

    func pick(_ key: FileOrder.Key) {
        order.pick(key)
        UserDefaults.standard.set(order.key.rawValue, forKey: "files.order")
        UserDefaults.standard.set(order.reversed, forKey: "files.reversed")
        folders.values.forEach { $0.order = order }
    }

    func load(_ f: Folder) {
        guard session.live else { return }
        lastRequest += 1
        f.asked = lastRequest
        requests[lastRequest] = f
        session.control(["t": "filesList", "path": f.path, "hidden": hidden, "req": lastRequest])
    }

    /// For someone who pulled it down: until it's here.
    func reload(_ f: Folder) async {
        guard session.live else { return }
        load(f)
        await f.settled()
    }

    private func loadTop() { load(folder(path.last ?? "")) }

    /// Something in it isn't as it was; several at once are one change.
    private func changed(_ f: Folder) {
        f.reloading?.cancel()
        f.reloading = Task {
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { load(f) }
        }
    }

    private func got(_ l: Listing) {
        if let req = l.req {
            answersByNumber = true
            guard let f = requests.removeValue(forKey: req), f.asked == req else { return }
            return f.take(l)
        }
        if answersByNumber {
            // After a change there. It leaves out hidden files whatever was asked for before.
            if !changes.isEmpty { changes.removeFirst() }
            if let f = folders[l.path] { changed(f) } else { loadTop() }
            return
        }
        // An older computer: by its path, or, if it has another name for that, the one it was asked for.
        guard let f = folders[l.path] ?? (requests.count == 1 ? requests.values.first : nil) else { return }
        if !changes.isEmpty { changes.removeFirst() }
        requests = requests.filter { $0.value !== f }
        f.take(l)
    }

    // MARK: Changing things

    private func change(_ failed: String, _ message: [String: Any]) {
        guard session.live else { return problem = Trouble(title: failed, text: "\(session.name) isn’t connected right now.") }
        changes.append(failed)
        session.control(message)
    }

    func makeFolder(_ name: String, in f: Folder) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let why = RemotePath.problem(with: name, hidden: hidden, taken: f.all.map(\.name)) { return problem = Trouble(title: "Couldn’t make the folder", text: why) }
        change("Couldn’t make “\(name)”", ["t": "filesMkdir", "path": f.path, "name": name])
    }

    func rename(_ file: RemoteFile, to name: String, in f: Folder) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != file.name else { return }
        if let why = RemotePath.problem(with: name, hidden: hidden, taken: f.all.map(\.name).filter { $0 != file.name }) { return problem = Trouble(title: "Couldn’t rename “\(file.name)”", text: why) }
        change("Couldn’t rename “\(file.name)”", ["t": "filesRename", "path": RemotePath.join(f.path, file.name), "name": name])
    }

    func throwAway(_ files: [RemoteFile], in f: Folder) {
        for file in files { change("Couldn’t move “\(file.name)” to the \(trash)", ["t": "filesTrash", "path": RemotePath.join(f.path, file.name)]) }
    }

    /// Into a folder there. One of the same name stays, and the new one gets another.
    func send(_ files: [URL], to path: String) {
        for file in files { glass_send_file_to(session.id, file.path, path) }
    }

    /// The computer said something didn't work. True: it was about this, and has been said.
    func took(error: String) -> Bool {
        if clips.failed(error) { return true }
        if let title = changes.first {
            problem = Trouble(title: title, text: plainly(error, on: session.name))
            return true
        }
        // What was asked for and hasn't begun won't.
        let begun = fetches.values.filter { $0.asked && $0.number == nil }
        if let f = begun.first(where: { error.contains($0.path) }) ?? (begun.count == 1 ? begun.first : nil) {
            end(f, .failure(Problem(error)))
            let trouble = Trouble(title: "Couldn’t get “\(f.file.name)”", text: plainly(error, on: session.name))
            if open { problem = trouble } else { session.say("\(trouble.title): \(trouble.text)", "exclamationmark.triangle") }
            return true
        }
        return false
    }

    // MARK: Fetching

    /// Has a file here, then does something with it. A folder comes as a zip.
    func get(_ file: RemoteFile, in dir: String, then: @escaping (Result<URL, any Error>) -> Void) {
        let path = RemotePath.join(dir, file.name)
        // Here already, if it's still the same.
        if let h = here[path], h.file == file, !file.zipped, FileManager.default.fileExists(atPath: h.url.path) { return then(.success(h.url)) }
        if let f = fetches[path] { return f.then.append(then) }
        let f = Fetch(path, file)
        f.then = [then]
        fetches[path] = f
        queue.append(f)
        pump()
    }

    private func pump() {
        while session.live, !queue.isEmpty, fetches.values.count(where: \.asked) < Self.atOnce {
            let f = queue.removeFirst()
            f.asked = true
            unwanted.remove(f.path)
            session.control(["t": "filesFetch", "path": f.path])
        }
    }

    func look(_ file: RemoteFile, in dir: String) {
        let path = RemotePath.join(dir, file.name)
        lastLook = path
        get(file, in: dir) { [weak self] r in
            // Something else was tapped since, or nobody's there to look.
            guard let self, case .success(let url) = r, lastLook == path, open else { return }
            looking = url
        }
    }

    /// Into this app's folder, where the Files app shows it.
    func keep(_ files: [RemoteFile], in dir: String) {
        for file in files {
            get(file, in: dir) { [weak self] r in
                if case .success(let url) = r { self?.session.received(url, file.arrives, copy: true) }
            }
        }
    }

    func share(_ files: [RemoteFile], in dir: String) {
        var (urls, left) = ([URL](), files.count)
        for file in files {
            get(file, in: dir) { [weak self] r in
                if case .success(let url) = r { urls.append(url) }
                left -= 1
                if left == 0, !urls.isEmpty, self?.open == true { self?.sharing = Shared(files: urls) }
            }
        }
    }

    func stop(_ f: Fetch) {
        if let n = f.number { session.stop(file: n) } else if f.asked { unwanted.insert(f.path) }
        end(f, .failure(CancellationError()))
    }

    /// Everything on its way, and what waits.
    func stopAll() {
        for f in Array(fetches.values) { stop(f) }
        for t in session.transfers { session.stop(file: t.number) }
    }

    private func end(_ f: Fetch, _ r: Result<URL, any Error>) {
        if fetches[f.path] === f { fetches[f.path] = nil }
        queue.removeAll { $0 === f }
        let then = f.then
        f.then = []
        then.forEach { $0(r) }
        pump()
    }

    /// Which fetch a file on its way is for. (Older computers don't say where a folder's zip came from.)
    private func fetch(_ m: News.Message) -> Fetch? {
        if let id = m.id, let f = fetches.values.first(where: { $0.number == id }) { return f }
        if let path = m.fetch, !path.isEmpty { return fetches[path] }
        return fetches.values.first { $0.asked && $0.number == nil && $0.file.zipped && $0.file.arrives == m.name }
    }

    /// News of a file coming. False: it isn't wanted any more.
    func coming(_ m: News.Message) -> Bool {
        guard m.dir == "down", let id = m.id else { return true }
        if let f = fetch(m) {
            f.number = id
            if let done = m.done, let total = m.total, total > 0 { f.fraction = done / total }
            return true
        }
        if let path = m.fetch, unwanted.remove(path) != nil {
            session.stop(file: id)
            return false
        }
        return true
    }

    /// A file is here. True: it was fetched for something, which is seen to.
    func arrived(_ m: News.Message) -> Bool {
        guard let from = m.path, let f = fetch(m) else { return false }
        let dir = cache.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let from2 = URL(filePath: from)
        let to = dir.appending(path: from2.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: from2, to: to)
            here[f.path] = (to, f.file)
            end(f, .success(to))
        } catch {
            end(f, .failure(error))
            session.say("Couldn’t save \(f.file.name)", "exclamationmark.triangle")
        }
        return true
    }

    /// It won't come.
    func lost(_ number: UInt32?) {
        guard let number, let f = fetches.values.first(where: { $0.number == number }) else { return }
        end(f, .failure(CancellationError()))
    }
}

/// The one line in the session's menu.
struct FileMenu: View {
    let tool: FileTools

    var body: some View {
        if tool.canBrowse {
            Button("Files", systemImage: "folder") { tool.session.tools.sheet = .files }
        } else if tool.canGet {
            Button("Get files…", systemImage: "arrow.down.document") { tool.choose() }
        }
    }
}
