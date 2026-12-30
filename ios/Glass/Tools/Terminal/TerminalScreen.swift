import SwiftUI

/// The terminal with the whole screen.
struct TerminalSheet: View {
    let tool: TerminalTools
    @State private var ending = false

    var body: some View {
        NavigationStack {
            ShellHost(tool: tool)
                .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
                .ignoresSafeArea(.keyboard)
                .background(Color(uiColor: ShellLook.background(tool.style)), ignoresSafeAreaEdges: .all)
                .navigationTitle(tool.session.name)
                .navigationSubtitle(TerminalState.text(tool))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Hide the terminal", systemImage: "xmark", role: .close) { tool.hide() }
                    }
                    ToolbarItem(placement: .primaryAction) { TerminalOptions(tool: tool, ending: $ending) }
                }
        }
        .modifier(Ending(tool: tool, asked: $ending))
        .environment(\.colorScheme, tool.style == .light ? .light : .dark)
        .preferredColorScheme(tool.style == .light ? .light : .dark)
        .tint(.accent)
        .onAppear { tool.appeared() }
    }
}

/// The terminal beside or under the picture.
struct TerminalDock: View {
    let tool: TerminalTools
    let edges: Arrangement.Edges
    let whole: CGSize
    let side: Bool
    @State private var ending = false
    @State private var from: Double?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Terminal").font(.headline)
                    let state = TerminalState.text(tool)
                    if !state.isEmpty { Text(state).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                TerminalOptions(tool: tool, ending: $ending).frame(width: 44, height: 44)
                Button("Hide the terminal", systemImage: "xmark") { tool.hide() }.frame(width: 44, height: 44)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.body.weight(.semibold))
            .padding(.leading, 16).padding(.trailing, 8)
            .frame(minHeight: 48)
            .padding(.top, side ? edges.top : 0)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            ShellHost(tool: tool)
        }
        // On down behind the keyboard, whose corners and keys show what's there.
        .background(alignment: .top) { Color(uiColor: ShellLook.background(tool.style)).frame(height: whole.height) }
        .overlay(alignment: side ? .leading : .top) { grip }
        .environment(\.colorScheme, tool.style == .light ? .light : .dark)
        .tint(.accent)
        .modifier(Ending(tool: tool, asked: $ending))
        .onAppear { tool.appeared() }
    }

    /// The edge to the picture, which can be moved.
    private var grip: some View {
        ZStack {
            Rectangle().fill(Color(uiColor: .separator)).frame(width: side ? 1 : nil, height: side ? nil : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: side ? .leading : .top)
            Capsule().fill(.tertiary).frame(width: side ? 5 : 36, height: side ? 36 : 5)
        }
        .frame(width: side ? 14 : nil, height: side ? nil : 14)
        .contentShape(.rect)
        .hoverEffect(.highlight)
        .gesture(
            DragGesture(coordinateSpace: .global)
                .onChanged { g in
                    if from == nil { from = tool.share }
                    let moved = side ? -g.translation.width / whole.width : -g.translation.height / whole.height
                    tool.share = min(0.75, max(0.2, (from ?? 0.45) + moved))
                }
                .onEnded { _ in settled() }
        )
        .accessibilityElement()
        .accessibilityLabel("Terminal size")
        .accessibilityValue(tool.share.formatted(.percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { way in
            tool.share = min(0.75, max(0.2, tool.share + (way == .increment ? 0.1 : -0.1)))
            settled()
        }
    }

    private func settled() {
        from = nil
        UserDefaults.standard.set(tool.share, forKey: "terminal.share")
    }
}

private enum TerminalState {
    static func text(_ tool: TerminalTools) -> String { tool.session.live ? tool.title : "Reconnecting…" }
}

private struct TerminalOptions: View {
    @Bindable var tool: TerminalTools
    @Binding var ending: Bool

    var body: some View {
        Menu {
            ControlGroup {
                Button("Smaller text", systemImage: "textformat.size.smaller") { tool.size -= 1 }
                Button("Usual size", systemImage: "textformat") { tool.size = TerminalTools.usualSize }
                Button("Larger text", systemImage: "textformat.size.larger") { tool.size += 1 }
            }
            .menuActionDismissBehavior(.disabled)
            Section {
                Button("Paste", systemImage: "doc.on.clipboard") { tool.paste() }
                Button("Select all", systemImage: "character.textbox") { tool.selectAll() }
                Button("Clear", systemImage: "clear") { tool.clear() }
            }
            Section {
                Picker("Appearance", systemImage: "circle.lefthalf.filled", selection: $tool.look) {
                    Text("Automatic").tag(TerminalTools.Look.automatic)
                    Text("Light").tag(TerminalTools.Look.light)
                    Text("Dark").tag(TerminalTools.Look.dark)
                }
                .pickerStyle(.menu)
                if tool.fits {
                    Picker("Position", systemImage: "rectangle.split.2x1", selection: $tool.place) {
                        Label("Full screen", systemImage: "rectangle.inset.filled").tag(TerminalTools.Place.full)
                        Label("Beside the screen", systemImage: "rectangle.righthalf.inset.filled").tag(TerminalTools.Place.side)
                        Label("Below the screen", systemImage: "rectangle.bottomhalf.inset.filled").tag(TerminalTools.Place.below)
                    }
                    .pickerStyle(.menu)
                }
            }
            Section { Button("End shell", systemImage: "stop.circle", role: .destructive) { ending = true } }
        } label: {
            Label("Terminal options", systemImage: "ellipsis").frame(minWidth: 32, minHeight: 32).contentShape(.rect)
        }
    }
}

private struct Ending: ViewModifier {
    let tool: TerminalTools
    @Binding var asked: Bool

    func body(content: Content) -> some View {
        content.alert("End this shell?", isPresented: $asked) {
            Button("End shell", role: .destructive) { tool.end() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anything still running in it stops.")
        }
    }
}

/// The one shell view, wherever it's shown now.
private struct ShellHost: UIViewRepresentable {
    let tool: TerminalTools

    func makeUIView(context: Context) -> UIView {
        let place = UIView(), shell = tool.ready()
        shell.frame = place.bounds
        shell.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        place.addSubview(shell)
        return place
    }
    func updateUIView(_ place: UIView, context: Context) {}
}

/// What's left for the session with the terminal beside it.
struct Room {
    var whole: CGSize
    var edges: Arrangement.Edges
    var fold: CGRect?
    var dock: CGRect?
    /// The terminal is beside the picture, not under it.
    var beside = false

    init(_ space: GeometryProxy, _ tool: TerminalTools) {
        self.init(space.whole, space.edges, space.fold, tool.docked ? tool.place : nil, tool.share, raised: tool.raised)
    }

    init(_ whole: CGSize, _ edges: Arrangement.Edges, _ fold: CGRect?, _ place: TerminalTools.Place?, _ share: Double, raised: CGFloat) {
        (self.whole, self.edges, self.fold) = (whole, edges, fold)
        guard let place else { return }
        // The strip at the side stays the controls'.
        var room = CGRect(origin: .zero, size: whole)
        if edges.strip == .trailing { room.size.width -= edges.trailing }
        if edges.strip == .leading { (room.origin.x, room.size.width) = (edges.leading, room.width - edges.leading) }
        var dock = TerminalTools.dock(place, share, in: room.size, raised: raised).offsetBy(dx: room.minX, dy: 0)
        beside = place == .side
        // Folded, each has a half of its own.
        if let fold, fold.height > fold.width, raised == 0 {
            dock = CGRect(x: fold.maxX, y: 0, width: room.maxX - fold.maxX, height: whole.height)
            beside = true
        } else if let fold, fold.width >= fold.height, whole.height - raised - fold.maxY > 160 {
            dock = CGRect(x: room.minX, y: fold.maxY, width: room.width, height: whole.height - raised - fold.maxY)
            beside = false
        }
        self.dock = dock
        self.fold = nil
        if beside {
            self.whole.width = fold.map { $0.height > $0.width && raised == 0 ? $0.minX : dock.minX } ?? dock.minX
            self.edges.trailing = 0
        } else {
            self.whole.height = fold.map { $0.width >= $0.height && dock.minY == $0.maxY ? $0.minY : dock.minY } ?? dock.minY
            self.edges.bottom = 0
        }
    }
}
