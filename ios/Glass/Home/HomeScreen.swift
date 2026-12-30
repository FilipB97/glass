import SwiftUI

/// Every computer there is a way to, each as its own screen.
struct HomeScreen: View {
    @Bindable var home: HomeModel
    @State private var adding = false
    @State private var settings = false
    @State private var forgetting: Computer?
    @State private var details: Computer?
    @State private var connectAfterDetails: Computer?
    /// It woke up: opened once its sheet is gone.
    @State private var awake: Opening?
    @AppStorage("signInHidden") private var signInHidden = false
    @Namespace private var space
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        NavigationStack {
            GeometryReader { room in
                let fold = room.fold
                // Open like a book its two columns only make room for the fold: nothing moves away or starts over.
                let book = fold.flatMap { $0.height > $0.width && room.size.width >= 800 && home.computers.count > 1 ? $0 : nil }
                if let fold, book == nil {
                    let upright = fold.height > fold.width
                    let split = upright ? AnyLayout(HStackLayout(spacing: fold.width)) : AnyLayout(VStackLayout(spacing: fold.height))
                    let first = home.recent ?? home.computers.first
                    split {
                        list {
                            if let first {
                                tile(first, big: true, sideways: !upright)
                                if upright {
                                    banners
                                    invitation
                                }
                            } else { welcome }
                        }
                        .frame(width: upright ? max(0, fold.minX - room.safeAreaInsets.leading) : nil,
                               height: upright ? nil : max(0, fold.minY - room.safeAreaInsets.top))
                        list {
                            if !upright { banners }
                            grid(home.computers.filter { $0.id != first?.id })
                            if !upright && first != nil { invitation }
                        }
                    }
                } else {
                    list {
                        if home.computers.isEmpty {
                            welcome
                        } else {
                            computers(wide: room.size.width >= 800, first: book.map { $0.minX - room.safeAreaInsets.leading - 20 }, gap: book?.width)
                        }
                    }
                    .frame(maxWidth: 1140)
                    .frame(maxWidth: .infinity)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(home.looked && home.computers.isEmpty ? "" : "Computers")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add a computer", systemImage: "plus") { adding = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { settings = true }
                }
            }
        }
        .tint(.accent)
        .modifier(OpensWanted(home: home) { (adding, settings, details, home.page) = (false, false, nil, nil) })
        .task(id: phase == .active && home.session == nil) {
            if phase == .active && home.session == nil { await home.watch() }
        }
        .sheet(isPresented: $adding) { AddSheet(home: home) }
        .sheet(isPresented: $settings) { SettingsSheet(home: home) }
        .sheet(item: $details, onDismiss: {
            home.focus = nil
            if let computer = connectAfterDetails {
                connectAfterDetails = nil
                home.open(computer)
            }
        }) { selected in
            ComputerDetails(computer: home.computers.first { $0.id == selected.id } ?? selected) { computer in
                connectAfterDetails = computer
                details = nil
            }
            .onAppear { home.focus = selected.id }
        }
        .sheet(item: $home.waking, onDismiss: {
            if let to = awake {
                awake = nil
                home.session = to
            }
        }) { waking in
            WakeSheet(waking: waking, again: { home.wake(waking.computer) }) { to in
                awake = to
                home.waking = nil
            }
        }
        .sheet(item: $home.page) { WebPage(url: $0).ignoresSafeArea() }
        .fullScreenCover(item: $home.session) { opening in
            SessionScreen(opening) {
                home.reload()
                home.session = nil
            }
            .navigationTransition(.zoom(sourceID: opening.id, in: space))
            .interactiveDismissDisabled()
            .id(opening)
            #if DEBUG
            .safeAreaPadding(Debug.edges)
            .frame(maxWidth: Debug.canvas?.width, maxHeight: Debug.canvas?.height)
            #endif
        }
        .alert("Glass", isPresented: Binding { home.say != nil } set: { if !$0 { home.say = nil } }) {} message: { Text(home.say ?? "") }
        .confirmationDialog("Forget \(forgetting?.name ?? "")?", isPresented: Binding { forgetting != nil } set: { if !$0 { forgetting = nil } }, titleVisibility: .visible, presenting: forgetting) { c in
            Button("Forget", role: .destructive) { withAnimation(still ? nil : .snappy) { home.forget(c) } }
        } message: { _ in Text("This removes the saved connection and screen preview from this device.") }
        #if DEBUG
        .task {
            if let to = Debug.argument("GlassOpen") {
                guard var opening = try? await home.find(to) else { return }
                opening.target.token = Debug.argument("GlassToken")
                home.session = opening
            }
        }
        #endif
    }

    private func list(@ViewBuilder content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16, content: content)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
        }
        .refreshable { await home.refresh() }
    }

    @ViewBuilder private var welcome: some View {
        if home.looked { Welcome(home: home, add: { adding = true }) } else { Looking() }
    }

    @ViewBuilder private var banners: some View {
        if home.computers.contains(where: \.needsTailscale) {
            Button { Tailscale.open() } label: {
                Group {
                    if type.isAccessibilitySize {
                        Text("Open Tailscale").fontWeight(.semibold)
                    } else {
                        HStack {
                            Label("Tailscale is off", systemImage: "network").foregroundStyle(Color.primary)
                            Spacer(minLength: 4)
                            Text("Open").fontWeight(.semibold)
                        }
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
            }
            .accessibilityLabel("Open Tailscale")
            .accessibilityHint("Some computers need Tailscale to connect.")
        }
    }

    @ViewBuilder private var invitation: some View {
        if !home.signedIn && !signInHidden {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    Label("Connect from anywhere", systemImage: "person.badge.key")
                        .font(.headline)
                    Spacer(minLength: 0)
                    Button { withAnimation(still ? nil : .snappy) { signInHidden = true } } label: {
                        Image(systemName: "xmark").font(.footnote.bold()).frame(width: 44, height: 44).contentShape(.rect)
                    }
                    .foregroundStyle(.secondary).padding(-12).accessibilityLabel("Not now")
                }
                Text("Sign in to see computers linked to your account.").font(.subheadline).foregroundStyle(.secondary)
                Button { home.signIn() } label: {
                    Text(home.signingIn ? "Waiting…" : "Sign in with a passkey")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                }
                .disabled(home.signingIn)
            }
            .padding(20).padding(.bottom, -10)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 24))
        }
    }

    @ViewBuilder private func computers(wide: Bool, first: CGFloat? = nil, gap: CGFloat? = nil) -> some View {
        let recent = home.recent ?? (home.computers.count == 1 ? home.computers.first : nil)
        let rest = home.computers.filter { $0.id != recent?.id }
        if wide, let recent, !rest.isEmpty {
            HStack(alignment: .top, spacing: gap ?? 20) {
                VStack(spacing: 16) {
                    tile(recent, big: true)
                    banners
                    invitation
                }
                .padding(.trailing, gap == nil ? 0 : 12)
                .frame(width: first)
                .frame(maxWidth: first == nil ? .infinity : nil)
                grid(rest, minimum: gap == nil ? 190 : 150).padding(.leading, gap == nil ? 0 : 12)
            }
        } else {
            VStack(spacing: 16) {
                if let recent { tile(recent, big: true) }
                banners
                if !rest.isEmpty { grid(rest) }
                invitation
            }
            .frame(maxWidth: rest.isEmpty ? 540 : .infinity)
            .frame(maxWidth: .infinity)
        }
    }

    private func grid(_ computers: [Computer], minimum: CGFloat = 150) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: type.isAccessibilitySize ? 300 : minimum), spacing: 14, alignment: .top)], spacing: 14) {
            ForEach(computers) { tile($0) }
        }
        .frame(maxWidth: .infinity)
    }

    private func tile(_ c: Computer, big: Bool = false, sideways: Bool = false) -> some View {
        Button { home.open(c) } label: { Tile(computer: c, big: big, sideways: sideways, space: space) }
            .buttonStyle(Pressed())
            .accessibilityHint(c.asleep ? "Wakes it and connects" : "")
            .contextMenu {
                if c.asleep {
                    Button("Wake", systemImage: "power") { home.open(c) }
                } else {
                    Button("Connect", systemImage: "play") { home.open(c) }
                }
                Button("Details", systemImage: "info.circle") { details = c }
                if !c.kept.isEmpty { Button("Forget", systemImage: "trash", role: .destructive) { forgetting = c } }
            }
            .overlay(alignment: sideways ? .trailing : .bottomTrailing) {
                Button { details = c } label: {
                    Image(systemName: "info.circle").font(.title3).dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: 44, height: 44).contentShape(.rect)
                }
                .accessibilityLabel("Details for \(c.name)")
                .padding(big ? 12 : 5)
            }
    }
}

extension Computer {
    /// Off or asleep, as far as anyone can tell.
    var asleep: Bool { online == false && !needsTailscale && ways.isEmpty }

    var state: String {
        needsTailscale ? "Needs Tailscale" : online == false ? "Off or asleep" : place
    }
}

/// A computer, as its screen was last.
private struct Tile: View {
    let computer: Computer
    let big: Bool
    let sideways: Bool
    let space: Namespace.ID

    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: big ? 28 : 22)
        let stats = computer.online == true ? Stats.now(computer.id) : nil
        let layout = sideways ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
        layout {
            ComputerPicture(computer: computer, space: space)
                .aspectRatio(1.6, contentMode: .fit)
                .frame(maxWidth: sideways ? 360 : .infinity)
            VStack(alignment: .leading, spacing: 3) {
                Text(computer.name)
                    .font(big ? .title3.weight(.semibold) : .subheadline.weight(.semibold))
                    .lineLimit(type.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    if computer.online == false {
                        Image(systemName: "moon.fill")
                    } else if computer.needsTailscale {
                        Image(systemName: "network.slash").foregroundStyle(.warn)
                    } else if computer.online == true {
                        Circle().fill(.good).frame(width: 7, height: 7)
                    }
                    if let summary = stats?.summary, !type.isAccessibilitySize {
                        ViewThatFits(in: .horizontal) {
                            Text(summary).monospacedDigit().fixedSize()
                            if let cpu = stats?.cpu { Text("CPU \(cpu, format: .percent.precision(.fractionLength(0)))").monospacedDigit().fixedSize() }
                            Text(computer.state)
                        }
                    } else {
                        Text(computer.state)
                    }
                }
                .font(big ? .subheadline : .caption)
                .foregroundStyle(contrast == .increased ? Color.primary : Color.dim)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 34)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, big ? 20 : 14)
            .padding(.top, sideways ? 18 : 0)
            .padding(.bottom, big ? 18 : 14)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
        .overlay { if contrast == .increased { shape.strokeBorder(.secondary) } }
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(computer.name)
        .accessibilityValue([computer.online == true ? "Online" : nil, computer.state, stats?.summary].compactMap { $0 }.joined(separator: ", "))
    }
}

struct ComputerPicture: View {
    let computer: Computer
    var space: Namespace.ID?
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let kind = DeviceKind.of(model: Store.models[computer.id], name: computer.name, os: computer.os)
        DeviceArt(kind: kind, portrait: Portraits.portrait(computer.id)) {
            if let space {
                picture.matchedTransitionSource(id: computer.id, in: space) { $0.clipShape(.rect(cornerRadius: 4)) }
            } else {
                picture
            }
        }
    }

    private var picture: some View {
        let image = Previews.image(computer.id)
        let asleep = computer.online == false
        return Color.black.overlay {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .saturation(asleep ? 0.25 : 1).opacity(asleep ? 0.45 : 1)
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            } else {
                Color(red: 0.12, green: 0.15, blue: 0.18)
                    .overlay {
                        GeometryReader { room in
                            Path { p in
                                p.move(to: .zero)
                                p.addLine(to: CGPoint(x: room.size.width * 0.76, y: 0))
                                p.addLine(to: CGPoint(x: room.size.width * 0.42, y: room.size.height))
                                p.addLine(to: CGPoint(x: 0, y: room.size.height))
                                p.closeSubpath()
                            }
                            .fill(.white.opacity(0.06))
                        }
                    }
                    .opacity(asleep ? 0.4 : 1)
            }
        }
        .clipped()
        .animation(still || image == nil ? nil : .easeInOut(duration: 0.35), value: image.map(ObjectIdentifier.init))
    }
}

private struct Looking: View {
    var body: some View {
        ProgressView("Looking for computers…")
            .frame(maxWidth: .infinity).padding(.top, 160)
    }
}

private struct Welcome: View {
    let home: HomeModel
    let add: () -> Void
    @State private var copied = false
    private let command = "curl -fsSL glassdesk.dev | sh"

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "macbook.and.iphone")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.accent).accessibilityHidden(true)
            VStack(spacing: 10) {
                Text("Connect to a computer").font(.title.bold())
                Text("Computers running Glass appear here when they’re on the same Wi-Fi.")
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            VStack(spacing: 12) {
                Button("Scan a code or enter a link", systemImage: "qrcode.viewfinder", action: add).modifier(Main())
                Button(home.signingIn ? "Waiting for your passkey…" : "Sign in with a passkey", systemImage: "person.badge.key") { home.signIn() }
                    .modifier(Second()).disabled(home.signingIn)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Install Glass").font(.headline)
                Text("Visit **glassdesk.dev** on your Mac, Windows PC or Linux computer. On Mac or Linux, you can also run this in Terminal.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    UIPasteboard.general.string = command
                    copied = true
                } label: {
                    HStack {
                        Text(command).font(.system(.footnote, design: .monospaced)).multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .padding(12).frame(minHeight: 44)
                    .background(Color(uiColor: .tertiarySystemGroupedBackground), in: .rect(cornerRadius: 12))
                }
                .sensoryFeedback(.success, trigger: copied)
                .accessibilityLabel(copied ? "Copied" : "Copy the install command")
                .accessibilityValue(command)
            }
            .padding(18)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 26))
            HStack {
                ProgressView()
                Text("Looking on this Wi-Fi…").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 24)
        .frame(maxWidth: 500)
        .frame(maxWidth: .infinity)
    }
}
