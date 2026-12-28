import PhotosUI
import SafariServices
import SwiftUI
import UniformTypeIdentifiers

/// A session: the computer's screen, and what drives it, laid out for whatever this device is now.
struct SessionScreen: View {
    @State private var session: SessionModel
    let close: () -> Void
    @State private var keyboard: CGFloat = 0
    @State private var viewing: URL?
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var settingUpUnlock = false
    @State private var photos: [PhotosPickerItem] = []
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var still

    init(_ opening: Opening, close: @escaping () -> Void) {
        _session = State(wrappedValue: SessionModel(opening))
        self.close = close
    }

    var body: some View {
        GeometryReader { screen in
            let space = Room(screen, session.tools.terminal)
            let bend = space.fold
            let a = Arrangement.of(
                space.whole, edges: space.edges, aspect: session.aspect,
                fold: bend, keyboard: keyboard, fill: session.fill, padOnly: session.padOnly
            )
            let book = bend.flatMap { $0.height > $0.width ? $0 : nil }
            let right = CGRect(x: book?.maxX ?? 0, y: 0, width: space.whole.width - (book?.maxX ?? 0), height: space.whole.height)
            // With only a trackpad, keep it on the lower half of a horizontal fold.
            let base = session.padOnly ? bend.flatMap { $0.width >= $0.height ? $0.maxY : nil } ?? 0 : 0
            let lower = CGRect(x: right.minX, y: base, width: right.width, height: right.height - base)
            let pane = a.centre.intersects(lower) ? a.centre.intersection(lower) : a.centre
            ZStack(alignment: .topLeading) {
                Color.black
                Hosted(view: session.screen).at(a.picture)
                    .dropDestination(for: Outbox.self) { dropped, _ in
                        guard session.canInput else { return false }
                        session.send(dropped.map(\.file))
                        return true
                    }
                    .onChange(of: a.covered) { session.screen.covered(a.covered) }
                Hosted(view: session.keys).frame(width: 1, height: 1).accessibilityHidden(true)
                if session.picture || session.live {
                    if let header = a.header {
                        Header(session: session, menu: menu, close: leave, split: book != nil).at(header)
                    }
                    if let deck = a.deck, deck.intersects(lower) {
                        if let book, session.canInput {
                            let left = CGRect(x: deck.minX, y: deck.minY, width: max(0, book.minX - deck.minX), height: deck.height)
                            ShortcutGrid(session: session).padding(.horizontal, 12).at(left)
                        }
                        Deck(session: session, buttons: a.buttons, split: book != nil)
                            .at(deck.intersection(lower)).transition(.opacity)
                    }
                    if a.header == nil, keyboard == 0, space.dock == nil || session.tools.terminal.raised == 0, session.live, session.picture {
                        // Beside the picture if there's room there, and never on the camera's side.
                        let margin = (space.whole.width - space.whole.height * session.aspect) / 2
                        Controls(session: session, beside: margin > Controls.width + 12, leading: book == nil && cameraIsTrailing, menu: menu, close: leave)
                            .padding(.horizontal, margin > Controls.width + 12 ? max(8, (margin - Controls.width) / 2) : 10)
                            .padding(.vertical, 10)
                            .frame(width: book == nil ? space.whole.width : pane.width, height: space.whole.height, alignment: book == nil && cameraIsTrailing ? .leading : .trailing)
                            .offset(x: book == nil ? 0 : pane.minX)
                    }
                }
                ToolOverlays(session: session, picture: a.picture)
                if session.explain && session.live && session.picture {
                    Color.black.opacity(0.52).accessibilityHidden(true)
                }
                Cover(session: session, leave: leave).at(pane)
                Notices(session: session, view: { viewing = $0 }).at(CGRect(x: pane.minX, y: max(pane.minY, a.picture.minY), width: pane.width, height: max(120, pane.maxY - max(pane.minY, a.picture.minY))))
                if let dock = space.dock {
                    TerminalDock(tool: session.tools.terminal, edges: screen.edges, whole: screen.whole).at(dock)
                }
            }
            .frame(width: screen.whole.width, height: screen.whole.height, alignment: .topLeading)
            .ignoresSafeArea()
            .animation(still ? nil : .smooth(duration: 0.32), value: a)
        }
        .ignoresSafeArea(.keyboard)
        .background(.black)
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .statusBarHidden(keyboardless || session.tools.displays.edgeToEdge)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .task { session.begin() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let to = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window = UIApplication.shared.window else { return }
            let up = max(0, window.bounds.maxY - window.convert(to, from: nil).minY)
            keyboard = session.keys.isFirstResponder ? up : 0
            session.keyboard(is: keyboard > 0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboard = 0
            session.keyboard(is: false)
        }
        .onChange(of: phase) { session.went(phase) }
        .onChange(of: session.left) { if session.left { close() } }
        // Another one is asked for from outside: this one makes room.
        .onChange(of: Wanted.shared.id) { _, id in if let id, id != session.opening.id { session.leave() } }
        .sheet(item: $session.page, onDismiss: session.pageClosed) { WebPage(url: $0).ignoresSafeArea() }
        .modifier(ToolSheets(tools: session.tools))
        .sheet(isPresented: $settingUpUnlock) { UnlockSheet(session: session) }
        .sheet(item: $viewing) { Quick(file: $0).ignoresSafeArea().presentationDragIndicator(.visible) }
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, matching: .any(of: [.images, .videos]))
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { picked in
            if case .success(let files) = picked { send(files) }
        }
        .onChange(of: photos) { sendPhotos() }
    }

    /// The status bar has room over the picture only where there's a header.
    private var keyboardless: Bool { UIDevice.current.userInterfaceIdiom == .phone && UIApplication.shared.scene?.effectiveGeometry.interfaceOrientation.isLandscape == true }

    private var cameraIsTrailing: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && UIApplication.shared.scene?.effectiveGeometry.interfaceOrientation == .landscapeLeft
    }

    private func leave() { session.leave() }

    private var menu: SessionMenu {
        SessionMenu(session: session, photos: { choosingPhotos = true }, files: { choosingFiles = true }, unlock: { settingUpUnlock = true })
    }

    // MARK: Files to send: copied first, since the originals are only lent.

    private func send(_ files: [URL]) {
        Task {
            let copies = await Native.off {
                files.compactMap { file -> URL? in
                    let lent = file.startAccessingSecurityScopedResource()
                    defer { if lent { file.stopAccessingSecurityScopedResource() } }
                    return try? Outbox.copy(file)
                }
            }
            if copies.count < files.count { session.say("Some files couldn’t be read", "exclamationmark.triangle") }
            session.send(copies)
        }
    }

    private func sendPhotos() {
        let picked = photos
        guard !picked.isEmpty else { return }
        photos = []
        Task {
            for item in picked {
                if let sent = try? await item.loadTransferable(type: Outbox.self) {
                    session.send([sent.file])
                } else {
                    session.say("A photo couldn’t be read", "exclamationmark.triangle")
                }
            }
        }
    }
}

/// A file on its way to a computer.
nonisolated struct Outbox: Transferable {
    var file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { Outbox(file: try copy($0.file)) }
        FileRepresentation(importedContentType: .image) { Outbox(file: try copy($0.file)) }
        FileRepresentation(importedContentType: .data) { Outbox(file: try copy($0.file)) }
    }

    static func copy(_ from: URL) throws -> URL {
        let dir = URL.temporaryDirectory.appending(path: "outbox/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let to = dir.appending(path: from.lastPathComponent)
        try FileManager.default.copyItem(at: from, to: to)
        return to
    }

    /// Whatever was sent last time.
    static func empty() { try? FileManager.default.removeItem(at: URL.temporaryDirectory.appending(path: "outbox")) }
}

// MARK: - Over the picture

/// The computer's name, how the connection is, and everything that isn't needed every minute.
private struct Header: View {
    let session: SessionModel
    let menu: SessionMenu
    let close: () -> Void
    let split: Bool

    var body: some View {
        HStack(spacing: 12) {
            Button(action: close) { icon("xmark") }.accessibilityLabel("Disconnect")
            VStack(alignment: split ? .leading : .center, spacing: 1) {
                Text(session.name).font(.headline).lineLimit(1)
                Quality(session: session)
            }
            .frame(maxWidth: .infinity, alignment: split ? .leading : .center)
            if split { Spacer().frame(maxWidth: .infinity) }
            Menu { menu } label: { icon("ellipsis") }.accessibilityLabel("More")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.body.weight(.semibold))
            .frame(width: 44, height: 44)
            .background(Color(uiColor: .secondarySystemBackground), in: .circle)
            .contentShape(.circle)
    }
}

/// How quick the connection is, in a word's worth of space.
private struct Quality: View {
    let session: SessionModel

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption).foregroundStyle(.secondary).monospacedDigit().contentTransition(.numericText())
        }
        .accessibilityElement(children: .combine)
    }

    private var text: String {
        guard session.live else { return "Reconnecting…" }
        return session.latency > 0 ? "\(session.latency) ms" : "Connected"
    }
    private var color: Color {
        guard session.live else { return .warn }
        return session.latency < 60 ? .good : session.latency < 150 ? .warn : .bad
    }
}

// MARK: - Beside or under the picture

/// The trackpad with its buttons, within reach of the thumbs.
private struct Deck: View {
    @Bindable var session: SessionModel
    let buttons: Bool
    let split: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                if session.shortcuts && !split {
                    ShortcutGrid(session: session).transition(.opacity)
                } else if session.canInput {
                    Trackpad(session: session).transition(.opacity)
                } else {
                    Label("View only", systemImage: "eye")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if buttons, session.canInput {
                HStack(spacing: 4) {
                    DeckButton(name: "Keyboard", icon: "keyboard") { session.show(keyboard: true) }
                    if !split {
                        DeckButton(name: "Shortcuts", icon: session.shortcuts ? "command.square.fill" : "command", on: session.shortcuts) { session.shortcuts.toggle() }
                    }
                    DictateButton(tool: session.tools.dictation)
                    DeckButton(name: "Paste", icon: "doc.on.clipboard") { session.paste() }
                    if session.padOnly {
                        DeckButton(name: "Show screen", icon: "display") { session.padOnly = false }
                    } else {
                        DeckButton(name: session.zoom > 1.01 ? "Fit" : "Fill", icon: session.zoom > 1.01 ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", on: session.zoom > 1.01) { session.toggleFill() }
                    }
                }
                .frame(maxWidth: 560)
            }
        }
        .padding(.horizontal, 12)
        .animation(still ? nil : .snappy(duration: 0.24), value: session.shortcuts)
        .sensoryFeedback(.selection, trigger: session.shortcuts)
    }
}

private struct DeckButton: View {
    let name: String
    let icon: String
    var on = false
    let act: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Button(action: act) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3.weight(.medium)).frame(height: 26)
                if !type.isAccessibilitySize { Text(name).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8) }
            }
            .foregroundStyle(on ? Color.accent : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .contentShape(.rect)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        .buttonStyle(Pressed())
        .accessibilityLabel(name)
        .accessibilityShowsLargeContentViewer { Label(name, systemImage: icon) }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct Trackpad: View {
    let session: SessionModel
    @State private var hint = true
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
                .strokeBorder(.white.opacity(contrast == .increased ? 0.6 : 0.14), lineWidth: 1)
            if hint {
                Label("Trackpad", systemImage: "hand.draw").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    .transition(.opacity).accessibilityHidden(true)
            }
            Hosted(view: session.screen.pad)
        }
        .task {
            try? await Task.sleep(for: .seconds(6))
            withAnimation(still ? nil : .easeOut(duration: 0.6)) { hint = false }
        }
    }
}

struct ShortcutGrid: View {
    let session: SessionModel
    @ScaledMetric(relativeTo: .caption) private var minimum: CGFloat = 100

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 8)], spacing: 8) {
                ForEach(session.tools.input.shortcuts) { s in
                    Button { session.run(s) } label: {
                        VStack(spacing: 5) {
                            Image(systemName: s.icon).font(.headline).foregroundStyle(.accent)
                            Text(s.name).font(.caption.weight(.semibold)).multilineTextAlignment(.center)
                            if s.written != s.name { Text(s.written).font(.caption).foregroundStyle(.secondary) }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, minHeight: 78)
                        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 18))
                        .contentShape(.rect(cornerRadius: 18))
                    }
                    .buttonStyle(Pressed())
                    .accessibilityLabel(s.name)
                    .contextMenu {
                        if let own = s.own { Button("Edit", systemImage: "pencil") { session.tools.input.open(.shortcut(own)) } }
                        Button("Remove", systemImage: "minus.circle") { session.tools.input.hide(s) }
                    }
                }
                Button { session.tools.input.open(.shortcuts) } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3").font(.headline)
                        Text("Edit").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .frame(maxWidth: .infinity, minHeight: 78)
                    .contentShape(.rect(cornerRadius: 18))
                }
                .buttonStyle(Pressed())
                .accessibilityLabel("Edit shortcuts")
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 22))
    }
}

struct Pressed: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var still

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !still ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(still ? nil : .snappy(duration: 0.18), value: configuration.isPressed)
    }
}

// MARK: - On the picture, where it has the whole screen

private struct Controls: View {
    @Bindable var session: SessionModel
    static let width: CGFloat = 50
    /// They have a place of their own, off the picture.
    let beside: Bool
    let leading: Bool
    let menu: SessionMenu
    let close: () -> Void
    @State private var open: Bool?
    @Environment(\.accessibilityReduceMotion) private var still

    /// Out of the way until it's asked for, unless it isn't in the way.
    private var isOpen: Bool { open ?? beside }

    var body: some View {
        HStack(spacing: 10) {
            if leading { bar }
            if session.shortcuts { shortcuts }
            if !leading { bar }
        }
        .animation(still ? nil : .smooth(duration: 0.26), value: isOpen)
        .animation(still ? nil : .smooth(duration: 0.22), value: session.shortcuts)
    }

    private var shortcuts: some View {
        ShortcutGrid(session: session)
            .padding(10)
            .frame(maxWidth: 364, maxHeight: 440)
            .background(Color(uiColor: .systemBackground), in: .rect(cornerRadius: 28))
            .transition(.opacity)
    }

    private var bar: some View {
        VStack(spacing: 0) {
            if isOpen {
                item("Disconnect", "xmark", act: close)
                if session.canInput {
                    item("Keyboard", "keyboard") { session.show(keyboard: true) }
                    item("Shortcuts", "command", on: session.shortcuts) { session.shortcuts.toggle() }
                    DictateButton(tool: session.tools.dictation, width: Self.width)
                    item("Paste", "doc.on.clipboard") { session.paste() }
                }
                item(session.zoom > 1.01 ? "Fit" : "Fill", session.zoom > 1.01 ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", on: session.zoom > 1.01) { session.toggleFill() }
                Menu { menu } label: { icon("ellipsis") }.accessibilityLabel("More")
                item("Hide the controls", leading ? "chevron.left" : "chevron.right") {
                    session.shortcuts = false
                    open = false
                }
            } else {
                item("Show the controls", leading ? "chevron.right" : "chevron.left") { open = true }
            }
        }
        .buttonStyle(Pressed())
        .tint(.primary)
        .padding(.vertical, 3)
        .glassEffect(.regular, in: .capsule)
    }

    private func item(_ name: String, _ symbol: String, on: Bool = false, act: @escaping () -> Void) -> some View {
        Button(action: act) { icon(symbol, on: on) }.accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
    }

    private func icon(_ symbol: String, on: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(on ? Color.accent : .primary)
            .contentTransition(.symbolEffect(.replace))
            .frame(minWidth: Self.width, maxWidth: Self.width, minHeight: 44, idealHeight: 48, maxHeight: 48)
            .contentShape(.rect)
    }
}

/// Everything that isn't needed every minute.
struct SessionMenu: View {
    @Bindable var session: SessionModel
    let photos: () -> Void
    let files: () -> Void
    let unlock: () -> Void

    var body: some View {
        ToolMenus(session: session)
        // (Short enough to show whole on a small iPhone: what's rarely changed is one step further.)
        Section {
            if session.canInput {
                if session.tools.files.canGet {
                    Menu("Send", systemImage: "square.and.arrow.up") {
                        Button("Send photos", systemImage: "photo.on.rectangle", action: photos)
                        Button("Send files", systemImage: "doc.badge.arrow.up", action: files)
                    }
                }
                Menu("Pointer and keyboard", systemImage: "cursorarrow.and.square.on.square.dashed") {
                    Picker("Touch", systemImage: "hand.point.up.left", selection: $session.trackpad) {
                        Label("Move the pointer", systemImage: "cursorarrow").tag(true)
                        Label("Tap directly", systemImage: "hand.tap").tag(false)
                    }
                    .pickerStyle(.inline)
                    Section {
                        Toggle("Trackpad only", systemImage: "rectangle.and.hand.point.up.left", isOn: $session.padOnly)
                        Toggle("Reverse scrolling", systemImage: "arrow.up.arrow.down", isOn: $session.reverseScroll)
                    }
                    Section {
                        Button("Keyboard and shortcuts…", systemImage: "keyboard") { session.tools.input.open(nil) }
                        DictationMenu(tool: session.tools.dictation)
                        Button("How it works", systemImage: "questionmark.circle") { session.explain = true }
                    }
                }
            }
            ComputerMenus(session: session, has: session.canSetUpUnlock) {
                if session.canSetUpUnlock { Button("Unlock with \(FaceUnlock.kind)…", systemImage: FaceUnlock.icon, action: unlock) }
            }
        }
        // (Nothing here that changes by itself: the open menu would miss taps.)
        Section {
            if session.canInput { Toggle("Sharp text", systemImage: "textformat.size", isOn: $session.sharp) }
            Toggle("Sound", systemImage: "speaker.wave.2", isOn: $session.sound)
            if UIDevice.current.userInterfaceIdiom == .phone {
                let sideways = UIApplication.shared.scene?.effectiveGeometry.interfaceOrientation.isLandscape == true
                Button(sideways ? "Turn upright" : "Turn sideways", systemImage: sideways ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate") { session.turn(sideways: !sideways) }
            }
            if !session.canInput { Button("How it works", systemImage: "questionmark.circle") { session.explain = true } }
        }
    }
}

// MARK: - Before there's a picture, and when there's something to say

private struct Cover: View {
    let session: SessionModel
    let leave: () -> Void
    @State private var token = ""
    @Environment(\.accessibilityReduceMotion) private var still
    @FocusState private var typing: Bool

    private var company: CompanySignIn { session.tools.computer.company }

    var body: some View {
        ZStack {
            if session.needsToken {
                panel(session.name, company.offered ? "Sign in to connect." : session.message.isEmpty ? "Enter the access token for this computer." : session.message) {
                    CompanyButtons(company: company)
                    SecureField("Access token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(14).background(.white.opacity(0.08), in: .rect(cornerRadius: 14))
                        .focused($typing).submitLabel(.go).onSubmit(go)
                    Text("Run `glass token` on that computer to find it.").font(.footnote).foregroundStyle(.secondary)
                    let empty = token.trimmingCharacters(in: .whitespaces).isEmpty
                    if company.offered {
                        Button("Connect with the token", action: go).modifier(Second()).disabled(empty)
                    } else {
                        Button("Connect", action: go).modifier(Main()).disabled(empty)
                    }
                    if session.offerPage { Button("Use a passkey on the website") { session.retry() }.modifier(Second()) }
                    Button("Cancel", action: leave).modifier(Second())
                }
            } else if session.status == .refused {
                panel(session.name, session.message.isEmpty ? "This computer declined the connection." : session.message) {
                    CompanyButtons(company: company)
                    if company.offered {
                        Button("Try again") { session.retry() }.modifier(Second())
                    } else {
                        Button("Try again") { session.retry() }.modifier(Main())
                    }
                    Button("Back", action: leave).modifier(Second())
                }
            } else if !session.live || !session.picture {
                ViewThatFits(in: .vertical) {
                    connecting
                    ScrollView { connecting }
                }
            } else if session.explain {
                panel("How it works", nil) {
                    Lesson(trackpad: session.trackpad, gestures: session.gestures)
                    Button("Got it") { session.explained() }.modifier(Main())
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(still ? nil : .smooth(duration: 0.25), value: session.status)
        .animation(still ? nil : .smooth(duration: 0.25), value: session.explain)
        .modifier(CompanySheet(company: company))
        .onChange(of: session.status, initial: true) { if session.status == .refused { company.look() } }
    }

    private func go() {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { session.open(token: t) }
    }

    private var connecting: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large)
            VStack(spacing: 6) {
                Text(session.name).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                Text(session.tools.computer.waiting ?? (session.message.isEmpty ? (session.live ? "Waiting for the screen…" : "Connecting…") : session.message))
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            CompanyButtons(company: company)
            Button("Cancel", action: leave).buttonStyle(.bordered).controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: 420)
        .background { if session.picture { RoundedRectangle(cornerRadius: 32).fill(Color(uiColor: .secondarySystemBackground)) } }
        .padding(20)
        .transition(.opacity)
    }

    private func panel(_ title: String, _ text: String?, @ViewBuilder content: () -> some View) -> some View {
        let contents = VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if let text { Text(text).foregroundStyle(.secondary) }
            content()
        }
        .padding(24)
        return ViewThatFits(in: .vertical) {
            contents
            ScrollView { contents }
        }
        .clipShape(.rect(cornerRadius: 34))
        .frame(maxWidth: 400)
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 34))
        .accessibilityAddTraits(.isModal)
        .padding(16)
        .transition(.opacity)
    }
}

struct Main: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.fontWeight(.semibold).foregroundStyle(enabled ? Color.accentInk : .secondary).buttonStyle(.borderedProminent).tint(.accent).controlSize(.extraLarge).buttonSizing(.flexible)
    }
}
struct Second: ViewModifier {
    func body(content: Content) -> some View { content.buttonStyle(.bordered).controlSize(.extraLarge).buttonSizing(.flexible) }
}

/// What fingers do, once.
private struct Lesson: View {
    let trackpad: Bool
    let gestures: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if trackpad {
                row("hand.point.up.left", "Move and click", "Slide one finger to move. Tap to click.")
                row("hand.tap", "Right-click", "Tap with two fingers.")
                if gestures {
                    row("arrow.up.and.down", "Scroll", "Slide two fingers.")
                    row("arrow.up.left.and.arrow.down.right", "Zoom and rotate", "Pinch or turn two fingers on the trackpad. Pinch the picture for a closer look.")
                } else {
                    row("arrow.up.and.down", "Scroll and zoom", "Slide two fingers to scroll. Pinch to zoom.")
                }
                row("hand.draw", "Drag or select text", "Tap twice and hold the second tap, then slide.")
                row("rectangle.3.group", "Switch windows", "Swipe up with three fingers to see windows, or sideways to switch desktops.")
            } else {
                row("hand.tap", "Tap to click", "Hold for a right-click.")
                row("hand.draw", "Slide to drag", "Or to select text.")
                row("arrow.up.and.down", "Slide two fingers to scroll", "Pinch to zoom, and three fingers move the zoomed picture.")
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundStyle(.accent).frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Its lock screen is up, and this device opens it.
private struct LockBanner: View {
    let session: SessionModel

    var body: some View {
        HStack(spacing: 14) {
            Label("\(session.name) is locked", systemImage: "lock.fill")
                .font(.subheadline.weight(.medium)).lineLimit(2)
                .labelStyle(.titleAndIcon)
            Button { session.unlock() } label: {
                if session.unlocking { ProgressView().controlSize(.small) } else { Label("Unlock", systemImage: FaceUnlock.icon) }
            }
            .fontWeight(.semibold).foregroundStyle(.accentInk)
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.accent)
            .disabled(session.unlocking)
            .accessibilityLabel("Unlock with \(FaceUnlock.kind)")
        }
        .padding(.leading, 18).padding(.trailing, 10).padding(.vertical, 10)
        .background(Color(uiColor: .secondarySystemBackground), in: .capsule)
    }
}

/// The Mac's password, this once.
private struct UnlockSheet: View {
    let session: SessionModel
    @State private var password = ""
    @State private var wrong: String?
    @State private var waiting = false
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: FaceUnlock.icon).font(.system(size: 52, weight: .light)).foregroundStyle(.accent)
                        Text("Unlock \(session.name) with \(FaceUnlock.kind)").font(.title2.bold()).multilineTextAlignment(.center)
                        Text("Enter the password you use to sign in to it. Next time it’s locked, \(FaceUnlock.kind) is enough.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section {
                    SecureField("Mac password", text: $password)
                        .textContentType(.password).focused($typing).submitLabel(.go).onSubmit(go)
                        .onChange(of: password) { if !password.isEmpty { wrong = nil } }
                } footer: {
                    if let wrong { Text(wrong).foregroundStyle(.bad) } else { Text("The password is kept encrypted on the Mac, not on this device.") }
                }
                Section {
                    Button(waiting ? "Turning on…" : "Turn on", action: go).modifier(Main())
                        .disabled(password.isEmpty || waiting)
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents([.large])
        .interactiveDismissDisabled(waiting)
        .onAppear { typing = true }
    }

    private func go() {
        guard !password.isEmpty, !waiting else { return }
        waiting = true
        Task {
            defer { waiting = false }
            do {
                if try await session.setUpUnlock(password: password) {
                    session.say("\(FaceUnlock.kind) unlocks \(session.name) now", FaceUnlock.icon)
                    dismiss()
                } else {
                    (password, wrong, typing) = ("", "That isn’t its password.", true)
                }
            } catch is CancellationError {
            } catch { wrong = error.localizedDescription }
        }
    }
}

private struct Notices: View {
    let session: SessionModel
    let view: (URL) -> Void
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 8) {
            if session.lockScreen != nil { LockBanner(session: session).transition(.opacity) }
            TransferCard(session: session)
            if let toast = session.toast {
                HStack(spacing: 10) {
                    if let icon = toast.icon { Image(systemName: icon).foregroundStyle(.accent) }
                    Text(toast.text).font(.subheadline.weight(.medium)).lineLimit(3)
                    if let file = toast.file { Button("Show") { view(file) }.buttonStyle(.bordered).controlSize(.large).tint(.accent) }
                    if let button = toast.button { Button(button.title) { session.press(button) }.buttonStyle(.bordered).controlSize(.large).tint(.accent) }
                    if let reply = toast.reply { Button("Reply") { session.tools.sheet = reply }.buttonStyle(.bordered).controlSize(.large).tint(.accent) }
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 22))
                .transition(.opacity)
                .id(toast.text)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .animation(still ? nil : .smooth(duration: 0.3), value: session.toast)
        .animation(still ? nil : .smooth(duration: 0.3), value: session.transfers.map(\.id))
    }
}

// MARK: - Bits

/// A UIKit view that's made once and kept.
private struct Hosted: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ view: UIView, context: Context) {}
}

struct WebPage: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ page: SFSafariViewController, context: Context) {}
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

extension View {
    func at(_ r: CGRect) -> some View { frame(width: max(0, r.width), height: max(0, r.height)).offset(x: r.minX, y: r.minY) }
}
