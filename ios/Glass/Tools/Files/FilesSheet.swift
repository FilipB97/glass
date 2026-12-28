import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The computer's files, like this device's own.
struct FilesSheet: View {
    @Bindable var tool: FileTools

    var body: some View {
        NavigationStack(path: $tool.path) {
            FolderScreen(tool: tool, folder: tool.folder(""))
                .navigationDestination(for: String.self) { FolderScreen(tool: tool, folder: tool.folder($0)) }
        }
        .tint(.accent)
        // As the session is.
        .preferredColorScheme(.dark)
        .background(DarkMenus())
        .presentationDetents([.large])
        .presentationSizing(.page)
        // One color throughout: a plain list's is not the sheet's own.
        .presentationBackground(Color(uiColor: .systemBackground))
        .quickLookPreview($tool.looking)
        .sheet(item: $tool.sharing) { ShareSheet(files: $0.files).presentationDetents([.medium, .large]).ignoresSafeArea() }
        .alert(tool.problem?.title ?? "", isPresented: Binding { tool.problem != nil } set: { if !$0 { tool.problem = nil } }) {
            Button("OK", role: .cancel) {}
        } message: { Text(tool.problem?.text ?? "") }
    }
}

/// One folder.
private struct FolderScreen: View {
    let tool: FileTools
    @Bindable var folder: Folder

    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var naming: Naming?
    @State private var name = ""
    @State private var trashing: [RemoteFile] = []
    @State private var fetching: RemoteFile?
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var dropping = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var still

    private enum Naming: Equatable { case folder, file(RemoteFile) }

    private var home: Bool { folder.path.isEmpty }
    private var chosen: [RemoteFile] { folder.shown.filter { selected.contains($0.id) } }

    var body: some View {
        contents
            .overlay { empty }
            .overlay {
                if dropping {
                    RoundedRectangle(cornerRadius: 24).strokeBorder(.accent, lineWidth: 3).padding(6).allowsHitTesting(false)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { SheetNotices(tool: tool) }
            .containerBackground(Color(uiColor: .systemBackground), for: .navigation)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(selecting)
            .toolbar { toolbar }
            .searchable(text: $folder.search, prompt: "Search this folder")
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .refreshable { await tool.reload(folder) }
            .onAppear { tool.load(folder) }
            .onDrop(of: [.item], delegate: Drop(tool: tool, path: folder.path, over: $dropping))
            .onChange(of: folder.shown) { selected.formIntersection(folder.shown.map(\.id)) }
            .alert(naming == .folder ? "New Folder" : "Rename", isPresented: Binding { naming != nil } set: { if !$0 { naming = nil } }, presenting: naming) { what in
                TextField("Name", text: $name)
                    .autocorrectionDisabled()
                    .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { Self.selectStem($0, what != .folder) }
                Button("Cancel", role: .cancel) {}
                Button(what == .folder ? "Create" : "Rename") {
                    switch what {
                    case .folder: tool.makeFolder(name, in: folder)
                    case .file(let file): tool.rename(file, to: name, in: folder)
                    }
                }
            }
            .alert(trashing.count == 1 ? "Move “\(trashing[0].name)” to the \(tool.trash)?" : "Move \(trashing.count) items to the \(tool.trash)?", isPresented: Binding { !trashing.isEmpty } set: { if !$0 { trashing = [] } }) {
                Button("Move to \(tool.trash)", role: .destructive) { [trashing] in
                    tool.throwAway(trashing, in: folder)
                    stopSelecting()
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("It stays in the \(tool.trash) on \(tool.session.name) until that’s emptied.") }
            .alert(fetching.map { $0.app ? "Download “\($0.name)” as a zip?" : "Download “\($0.name)”?" } ?? "", isPresented: Binding { fetching != nil } set: { if !$0 { fetching = nil } }, presenting: fetching) { file in
                Button(file.app ? "Download" : "Download (\(file.size.formatted(.byteCount(style: .file))))") {
                    if file.app { tool.keep([file], in: folder.path) } else { tool.look(file, in: folder.path) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .photosPicker(isPresented: $choosingPhotos, selection: $photos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { picked in
                if case .success(let files) = picked { upload(files) }
            }
            .onChange(of: photos) { uploadPhotos() }
    }

    private var title: String {
        if selecting { return selected.isEmpty ? "Select Items" : selected.count == 1 ? "1 Item" : "\(selected.count) Items" }
        return home ? tool.session.name : RemotePath.name(folder.path)
    }

    // MARK: What's in it

    @ViewBuilder private var contents: some View {
        if tool.icons { grid } else { list }
    }

    private var list: some View {
        List(selection: $selected) {
            Section {
                ForEach(folder.shown) { file in
                    Group {
                        if selecting {
                            FileRow(tool: tool, file: file, path: path(file))
                        } else {
                            Button { open(file) } label: { FileRow(tool: tool, file: file, path: path(file)) }
                                .contextMenu { menu(file) }
                                .onDrag { DragOut.provider(tool, file, folder.path) }
                        }
                    }
                    .modifier(FolderDrop(tool: tool, path: file.dir ? path(file) : nil))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // (Not the destructive role: the row stays until it's confirmed.)
                        Button("Move to \(tool.trash)", systemImage: "trash") { trashing = [file] }.tint(.red)
                        Button("Download", systemImage: "arrow.down.circle") { tool.keep([file], in: folder.path) }.tint(.blue)
                    }
                }
                footer.listRowSeparator(.hidden)
            }
            .listSectionSeparator(.hidden, edges: .top)
        }
        .listStyle(.plain)
        .environment(\.editMode, .constant(selecting ? .active : .inactive))
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 150), spacing: 14, alignment: .top)], spacing: 22) {
                ForEach(folder.shown) { file in
                    let on = selected.contains(file.id)
                    Button { if selecting { toggle(file) } else { open(file) } } label: {
                        FileTile(tool: tool, file: file, path: path(file), mark: selecting ? on : nil)
                    }
                    .buttonStyle(Pressed())
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .contextMenu { if !selecting { menu(file) } }
                    .onDrag { DragOut.provider(tool, file, folder.path) }
                    .modifier(FolderDrop(tool: tool, path: file.dir ? path(file) : nil))
                }
            }
            .padding(.horizontal, 16).padding(.top, 12)
            footer.padding(.vertical, 20)
        }
    }

    @ViewBuilder private var footer: some View {
        if !folder.shown.isEmpty {
            VStack(spacing: 2) {
                Text(folder.shown.count == 1 ? "1 item" : "\(folder.shown.count.formatted()) items")
                if folder.truncated { Text("There’s more in this folder than can be shown.") }
            }
            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var empty: some View {
        if let error = folder.error {
            ContentUnavailableView {
                Label("Can’t Open This Folder", systemImage: "folder.badge.questionmark")
            } description: { Text(plainly(error, on: tool.session.name)) } actions: {
                Button("Try Again") { tool.load(folder) }
            }
        } else if !folder.loaded {
            ProgressView().controlSize(.large)
        } else if folder.shown.isEmpty {
            if folder.search.isEmpty {
                ContentUnavailableView("Folder Is Empty", systemImage: "folder", description: Text("What you upload here goes to \(tool.session.name)."))
            } else {
                ContentUnavailableView.search(text: folder.search)
            }
        }
    }

    // MARK: What can be done

    @ViewBuilder private func menu(_ file: RemoteFile) -> some View {
        Section {
            if file.dir {
                Button("Open", systemImage: "folder") { open(file) }
            } else if !file.app {
                Button("Quick Look", systemImage: "eye") { open(file) }
            }
            Button(file.zipped ? "Download as Zip" : "Download", systemImage: "arrow.down.circle") { tool.keep([file], in: folder.path) }
            Button("Share…", systemImage: "square.and.arrow.up") { tool.share([file], in: folder.path) }
        }
        Section {
            Button("Rename", systemImage: "pencil") { ask(.file(file), file.name) }
            Button("Select", systemImage: "checkmark.circle") {
                selected = [file.id]
                select(true)
            }
        }
        Button("Move to \(tool.trash)", systemImage: "trash", role: .destructive) { trashing = [file] }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                let all = selected.count == folder.shown.count
                Button(all ? "Deselect All" : "Select All") { selected = all ? [] : Set(folder.shown.map(\.id)) }
            }
            ToolbarItem(placement: .topBarTrailing) { Button("Done", systemImage: "checkmark", role: .confirm) { stopSelecting() } }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Share", systemImage: "square.and.arrow.up") { act { tool.share($0, in: folder.path) } }.disabled(selected.isEmpty)
                Button("Download", systemImage: "arrow.down.circle") { act { tool.keep($0, in: folder.path) } }.disabled(selected.isEmpty)
                Spacer()
                Button("Move to \(tool.trash)", systemImage: "trash") { trashing = chosen }.disabled(selected.isEmpty)
            }
        } else {
            if home { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu("Add", systemImage: "plus") {
                    Button("New Folder", systemImage: "folder.badge.plus") { ask(.folder, "New Folder") }
                    Section {
                        Button("Upload Photos", systemImage: "photo.on.rectangle") { choosingPhotos = true }
                        Button("Upload Files", systemImage: "arrow.up.document") { choosingFiles = true }
                    }
                }
                Menu("More", systemImage: "ellipsis") { more }
            }
        }
    }

    @ViewBuilder private var more: some View {
        @Bindable var tool = tool
        Section { Button("Select", systemImage: "checkmark.circle") { select(true) }.disabled(folder.shown.isEmpty) }
        Picker("View", selection: $tool.icons) {
            Label("Icons", systemImage: "square.grid.2x2").tag(true)
            Label("List", systemImage: "list.bullet").tag(false)
        }
        .pickerStyle(.inline).labelsHidden()
        Section("Sort By") {
            ForEach(FileOrder.Key.allCases, id: \.self) { key in
                let on = tool.order.key == key
                Toggle(isOn: Binding { on } set: { _ in tool.pick(key) }) {
                    if on { Label(key.title, systemImage: tool.order.reversed ? "chevron.up" : "chevron.down") } else { Text(key.title) }
                }
            }
        }
        Section { Toggle("Show Hidden Files", systemImage: "eye", isOn: $tool.hidden) }
        Section {
            if !tool.copied.isEmpty { Button("Download What Was Copied", systemImage: "doc.on.doc") { tool.getCopied() } }
            Button("Choose on \(tool.session.name)…", systemImage: "macwindow") { tool.choose() }
        }
    }

    private func path(_ file: RemoteFile) -> String { RemotePath.join(folder.path, file.name) }

    private func open(_ file: RemoteFile) {
        if let f = tool.fetches[path(file)] { return tool.stop(f) }
        if file.dir { tool.path.append(path(file)) } else if file.app || file.size > FileTools.big { fetching = file } else { tool.look(file, in: folder.path) }
    }

    private func toggle(_ file: RemoteFile) { if selected.remove(file.id) == nil { selected.insert(file.id) } }
    private func select(_ on: Bool) { withAnimation(still ? nil : .default) { selecting = on } }
    private func stopSelecting() {
        select(false)
        selected = []
    }
    private func act(_ what: ([RemoteFile]) -> Void) {
        what(chosen)
        stopSelecting()
    }
    private func ask(_ what: Naming, _ start: String) { (name, naming) = (start, what) }

    /// The name without what kind of file it is, as in Files.
    private static func selectStem(_ note: Notification, _ file: Bool) {
        guard let field = note.object as? UITextField, let text = field.text else { return }
        let stem = (text as NSString).deletingPathExtension
        let end = file && !stem.isEmpty ? (stem as NSString).length : (text as NSString).length
        DispatchQueue.main.async {
            guard let to = field.position(from: field.beginningOfDocument, offset: end) else { return }
            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: to)
        }
    }

    // MARK: Uploading: copied first, since the originals are only lent.

    private func upload(_ files: [URL]) {
        let to = folder.path
        Task {
            let copies = await Native.off {
                files.compactMap { file -> URL? in
                    let lent = file.startAccessingSecurityScopedResource()
                    defer { if lent { file.stopAccessingSecurityScopedResource() } }
                    return try? Outbox.copy(file)
                }
            }
            if copies.count < files.count { tool.session.say("Some files couldn’t be read", "exclamationmark.triangle") }
            tool.send(copies, to: to)
        }
    }

    private func uploadPhotos() {
        let picked = photos, to = folder.path
        guard !picked.isEmpty else { return }
        photos = []
        Task {
            for item in picked {
                if let sent = try? await item.loadTransferable(type: Outbox.self) {
                    tool.send([sent.file], to: to)
                } else {
                    tool.session.say("A photo couldn’t be read", "exclamationmark.triangle")
                }
            }
        }
    }
}

// MARK: - A file

private struct FileRow: View {
    let tool: FileTools
    let file: RemoteFile
    let path: String
    @ScaledMetric private var side: CGFloat = 40

    var body: some View {
        HStack(spacing: 14) {
            Picture(tool: tool, file: file, path: path, side: side)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(2).truncationMode(.middle)
                if !details.isEmpty { Text(details).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if let f = tool.fetches[path] {
                Ring(fetch: f)
            } else if file.dir {
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .foregroundStyle(.primary)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(file.kindName)
    }

    private var details: String {
        [file.date.map(when), file.zipped ? nil : file.size.formatted(.byteCount(style: .file))].compactMap(\.self).joined(separator: " · ")
    }
}

private func when(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .omitted)
}

private struct FileTile: View {
    let tool: FileTools
    let file: RemoteFile
    let path: String
    /// Nil: nothing's being selected.
    let mark: Bool?

    var body: some View {
        VStack(spacing: 6) {
            Picture(tool: tool, file: file, path: path, side: 76)
                .overlay(alignment: .bottomTrailing) {
                    if let f = tool.fetches[path] {
                        Ring(fetch: f).padding(4).background(.regularMaterial, in: .circle)
                    } else if let mark {
                        Image(systemName: mark ? "checkmark.circle.fill" : "circle")
                            .font(.title2).symbolRenderingMode(.palette)
                            .foregroundStyle(mark ? AnyShapeStyle(Color.accentInk) : AnyShapeStyle(.secondary), Color.accent)
                    }
                }
            VStack(spacing: 1) {
                Text(file.name).font(.footnote).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                if let date = file.date { Text(when(date)).font(.caption2).foregroundStyle(.secondary) }
                if !file.zipped { Text(file.size.formatted(.byteCount(style: .file))).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .top)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(file.kindName)
    }
}

/// What's in it, or what it is.
private struct Picture: View {
    let tool: FileTools
    let file: RemoteFile
    let path: String
    let side: CGFloat
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image = image ?? tool.thumbnails.now(path, file) {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(.rect(cornerRadius: side > 50 ? 6 : 4))
                    .overlay { RoundedRectangle(cornerRadius: side > 50 ? 6 : 4).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
            } else {
                Image(systemName: file.icon)
                    .font(.system(size: side * (file.dir ? 0.74 : 0.62), weight: file.dir ? .regular : .light))
                    .foregroundStyle(file.dir ? AnyShapeStyle(.accent) : AnyShapeStyle(.secondary))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
        .task(id: Asked(connection: tool.connection, modified: file.modified, name: file.name)) {
            guard file.hasThumbnail, tool.session.live else { return }
            if let new = await tool.thumbnails.image(path, file) { image = new }
        }
    }

    private struct Asked: Equatable { var connection: Int; var modified: Double; var name: String }
}

/// How much of it is here. (Tapping the file stops it.)
private struct Ring: View {
    let fetch: Fetch

    var body: some View {
        ZStack {
            if let done = fetch.fraction {
                Circle().stroke(.tertiary, lineWidth: 2.5)
                Circle().trim(from: 0, to: max(0.02, done)).stroke(.accent, style: .init(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
                Image(systemName: "stop.fill").font(.system(size: 7)).foregroundStyle(.accent)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityElement()
        .accessibilityLabel("Downloading")
        .accessibilityValue(fetch.fraction?.formatted(.percent.precision(.fractionLength(0))) ?? "")
        .accessibilityHint("Tap to stop")
    }
}

// MARK: - Dragging

/// A file dragged out comes once it's dropped somewhere.
nonisolated private enum DragOut {
    /// Marks what came from here, for it not to be uploaded to where it already is.
    static let mark = "dev.glassdesk.remote-file"

    @MainActor static func provider(_ tool: FileTools, _ file: RemoteFile, _ dir: String) -> NSItemProvider {
        make(file) { [weak tool] done in
            guard let tool else { return done(.failure(CancellationError())) }
            tool.get(file, in: dir, then: done)
        }
    }

    private static func make(_ file: RemoteFile, _ get: @escaping @MainActor @Sendable (@escaping @MainActor (Result<URL, any Error>) -> Void) -> Void) -> NSItemProvider {
        let p = NSItemProvider()
        p.suggestedName = file.arrives
        p.registerFileRepresentation(forTypeIdentifier: file.type.identifier, fileOptions: [], visibility: .all) { completion in
            let progress = Progress(totalUnitCount: 1)
            Task { @MainActor in
                get { r in
                    progress.completedUnitCount = 1
                    switch r {
                    case .success(let url): completion(url, false, nil)
                    case .failure(let e): completion(nil, false, e)
                    }
                }
            }
            return progress
        }
        p.registerDataRepresentation(forTypeIdentifier: mark, visibility: .ownProcess) { done in
            done(Data(), nil)
            return nil
        }
        return p
    }
}

/// Files dropped on a folder go into it.
private struct Drop: DropDelegate {
    let tool: FileTools
    let path: String
    @Binding var over: Bool

    func validateDrop(info: DropInfo) -> Bool {
        tool.session.live && !info.itemProviders(for: [.item]).contains { $0.hasItemConformingToTypeIdentifier(DragOut.mark) }
    }
    func dropEntered(info: DropInfo) { over = validateDrop(info: info) }
    func dropExited(info: DropInfo) { over = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        over = false
        let (tool, path) = (tool, path)
        for p in info.itemProviders(for: [.item]) {
            Self.load(p) { file in
                if let file { tool.send([file], to: path) } else { tool.session.say("Something dropped here couldn’t be read", "exclamationmark.triangle") }
            }
        }
        return true
    }

    nonisolated private static func load(_ p: NSItemProvider, _ done: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard let type = p.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .item) == true }) else {
            Task { @MainActor in done(nil) }
            return
        }
        _ = p.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
            // Lent for as long as this takes.
            let copy = url.flatMap { try? Outbox.copy($0) }
            Task { @MainActor in done(copy) }
        }
    }
}

private struct FolderDrop: ViewModifier {
    let tool: FileTools
    /// Nil: it isn't a folder.
    let path: String?
    @State private var over = false

    func body(content: Content) -> some View {
        if let path {
            content
                .background { if over { RoundedRectangle(cornerRadius: 12).fill(.accent.opacity(0.25)).padding(-6) } }
                .onDrop(of: [.item], delegate: Drop(tool: tool, path: path, over: $over))
        } else {
            content
        }
    }
}

/// The menu of something held down looks as the window does, not as what it's on: the window
/// is dark while this is in it.
private struct DarkMenus: UIViewRepresentable {
    final class Marker: UIView {
        private weak var darkened: UIWindow?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            darkened?.overrideUserInterfaceStyle = .unspecified
            darkened = window
            window?.overrideUserInterfaceStyle = .dark
        }
    }
    func makeUIView(context: Context) -> Marker {
        let v = Marker()
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: Marker, context: Context) {}
}

private struct ShareSheet: UIViewControllerRepresentable {
    let files: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: files, applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}
