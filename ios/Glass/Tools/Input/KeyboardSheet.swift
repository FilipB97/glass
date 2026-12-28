import SwiftUI
import UIKit

/// Everything about keys: a real keyboard's, the ones above the on-screen one, and shortcuts.
struct KeyboardSheet: View {
    let tool: InputTools
    @State private var path: [InputTools.Page]
    @Environment(\.dismiss) private var dismiss

    init(tool: InputTools) {
        self.tool = tool
        _path = State(wrappedValue: tool.page.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            KeyboardForm(tool: tool, session: tool.session)
                .navigationTitle("Keyboard")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() } } }
                .navigationDestination(for: InputTools.Page.self) { page in
                    switch page {
                    case .shortcuts: ShortcutsPage(tool: tool) { path.append(.shortcut($0)) }
                    case .shortcut(let own): ShortcutEditor(tool: tool, was: tool.shortcutSet.own.first { $0.id == own })
                    case .row: RowPage(tool: tool)
                    }
                }
        }
        .tint(.accent)
        .presentationDetents([.large])
    }
}

private struct KeyboardForm: View {
    @Bindable var tool: InputTools
    @Bindable var session: SessionModel

    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    var body: some View {
        Form {
            Section {
                NavigationLink(value: InputTools.Page.shortcuts) {
                    LabeledContent { Text("\(tool.shortcuts.count)") } label: { Label("Shortcuts", systemImage: "command") }
                }
                NavigationLink(value: InputTools.Page.row) { Label("Keys above the keyboard", systemImage: "keyboard.badge.ellipsis") }
            }
            Section("On-screen keyboard") {
                Toggle("Zoom while typing", systemImage: "text.magnifyingglass", isOn: $session.zoomToType)
                Toggle("Auto-Correction", systemImage: "textformat.abc", isOn: $session.autocorrect)
            }
            Section {
                Picker("Modifier keys", selection: $tool.profile.swap) {
                    Text("As they are").tag(KeyProfile.Swap.none)
                    Text(session.mac ? "PC keyboard" : "Swap ⌘ and Control").tag(KeyProfile.Swap.control)
                    Text("Swap ⌘ and ⌥").tag(KeyProfile.Swap.option)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: { Text("Connected keyboard") } footer: { Text(explained) }
            if session.mac, tool.profile.swap != .control {
                Section {
                    Toggle("Control for ⌘ shortcuts", isOn: $tool.profile.standsIn)
                } footer: { Text("\(device) keeps ⌘Tab, ⌘Space and ⌘H for itself. Press Control instead, and \(session.name) gets ⌘.") }
            }
        }
        .onChange(of: tool.profile) { tool.keepProfile() }
    }

    private var explained: String {
        let whose = "For keyboards connected to this \(device), when they control \(session.name)."
        return switch tool.profile.swap {
        case .none: whose
        case .control where session.mac: "Ctrl works as ⌘, and the Windows key as Control. \(whose)"
        case .control: "⌘C copies there as Ctrl C does. \(whose)"
        case .option: "The keys beside the space bar trade places. \(whose)"
        }
    }
}

// MARK: - Lists to arrange

/// A list with what's shown, in order, and the rest to add.
private struct Arranging<Item: Identifiable, Row: View>: View where Item.ID == String {
    let shown: [Item]
    let hidden: [Item]
    let title: String
    let name: (Item) -> String
    let change: (Arranged) -> Void
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        Section(title) {
            ForEach(shown) { item in
                HStack(spacing: 14) {
                    button("Remove \(name(item))", "minus.circle.fill", .red) {
                        change(Arranged(shown: shown.map(\.id).filter { $0 != item.id }, hidden: hidden.map(\.id) + [item.id]))
                    }
                    row(item)
                }
            }
            .onMove { from, to in
                var ids = shown.map(\.id)
                ids.move(fromOffsets: from, toOffset: to)
                change(Arranged(shown: ids, hidden: hidden.map(\.id)))
            }
        }
        if !hidden.isEmpty {
            Section("Not shown") {
                ForEach(hidden) { item in
                    HStack(spacing: 14) {
                        button("Add \(name(item))", "plus.circle.fill", .green) {
                            change(Arranged(shown: shown.map(\.id) + [item.id], hidden: hidden.map(\.id).filter { $0 != item.id }))
                        }
                        row(item)
                    }
                }
            }
        }
    }

    private func button(_ name: String, _ icon: String, _ colour: Color, act: @escaping () -> Void) -> some View {
        Button { withAnimation { act() } } label: { Image(systemName: icon).font(.title3).symbolRenderingMode(.multicolor).foregroundStyle(colour) }
            .buttonStyle(.borderless)
            .accessibilityLabel(name)
    }
}

private struct ShortcutsPage: View {
    let tool: InputTools
    /// Links don't work in a list that's being arranged; buttons do.
    let open: (String?) -> Void

    var body: some View {
        let now = tool.shortcutSet.split(tool.session.os)
        List {
            Section {
                Button { open(nil) } label: {
                    Label("New shortcut", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .disabled(tool.shortcutSet.own.count >= OwnShortcut.most)
            } footer: { Text("Shortcuts are kept for each kind of computer. These are for \(tool.session.mac ? "Macs" : tool.session.windows ? "Windows PCs" : "Linux computers").") }
            Arranging(shown: now.shown, hidden: now.hidden, title: "Shown", name: \.name) { tool.shortcutSet.order = $0 } row: { s in
                label(s)
                if let own = s.own {
                    Button("Edit \(s.name)", systemImage: "info.circle") { open(own) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
        }
        // For the handles to drag by.
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Shortcuts")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func label(_ s: Shortcut) -> some View {
        LabeledContent { if s.written != s.name { Text(s.written) } } label: { Label(s.name, systemImage: s.icon) }
    }
}

private struct RowPage: View {
    let tool: InputTools

    var body: some View {
        let os = tool.session.os
        let now = tool.rowOrder.split(RowKey.allCases.map(\.id))
        List {
            Arranging(shown: now.shown.compactMap(RowKey.init), hidden: now.hidden.compactMap(RowKey.init), title: "Shown", name: { $0.name(os) }) { tool.rowOrder = $0 } row: { key in
                LabeledContent(key.name(os)) { Text(key.cap(os)) }
            }
            if tool.rowOrder != Arranged() {
                Section { Button("Reset") { withAnimation { tool.rowOrder = Arranged() } } }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Keys above the keyboard")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - One shortcut

private struct ShortcutEditor: View {
    let tool: InputTools
    let was: OwnShortcut?
    @State private var name: String
    @State private var held: Set<Int32>
    @State private var key: Int32?
    @State private var recording = false
    @FocusState private var naming: Bool
    @Environment(\.dismiss) private var dismiss

    init(tool: InputTools, was: OwnShortcut?) {
        (self.tool, self.was) = (tool, was)
        _name = State(wrappedValue: was?.name ?? "")
        _held = State(wrappedValue: Set((was?.keys ?? []).filter(KeyNames.modifiers.contains)))
        _key = State(wrappedValue: was?.keys.first { !KeyNames.modifiers.contains($0) })
    }

    private var os: String { tool.session.os }
    private var keys: [Int32] { KeyNames.inOrder(held, key) }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 14) {
                    if keys.isEmpty {
                        Text(recording ? "Press the keys" : "No keys yet").font(.title3).foregroundStyle(.secondary).frame(minHeight: 48)
                    } else {
                        HStack(spacing: 8) { ForEach(keys, id: \.self) { cap($0) } }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(KeyNames.written(keys, os))
                    }
                    if HardwareKeys.attached {
                        Button {
                            naming = false
                            recording.toggle()
                        } label: {
                            // A label in a form leaves room for a column of icons.
                            HStack(spacing: 6) {
                                Image(systemName: recording ? "stop.circle" : "record.circle").accessibilityHidden(true)
                                Text(recording ? "Stop recording" : "Record from keyboard")
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background { if recording { KeyCatcher(profile: tool.profile, mac: tool.session.mac, caught: caught, over: { recording = false }).accessibilityHidden(true) } }
            }
            Section { TextField("Name", text: $name, prompt: Text(keys.isEmpty ? "Name" : KeyNames.written(keys, os))).focused($naming).submitLabel(.done).accessibilityLabel("Name") }
            Section("Keys") {
                ForEach(KeyNames.modifiers, id: \.self) { m in
                    Toggle(isOn: Binding { held.contains(m) } set: { on in if on { held.insert(m) } else { held.remove(m) } }) {
                        LabeledContent(title(m)) { if KeyNames.cap(m, os) != title(m) { Text(KeyNames.cap(m, os)) } }
                    }
                    .accessibilityLabel(title(m))
                }
                Picker("Key", selection: $key) {
                    Text("None").tag(Int32?.none)
                    ForEach(KeyNames.groups) { g in
                        Section(g.name) { ForEach(g.keys, id: \.key) { k in Text(k.name).tag(Optional(k.key)) } }
                    }
                }
                .pickerStyle(.navigationLink)
            }
            if let was {
                Section {
                    Button("Delete shortcut", role: .destructive) {
                        tool.delete(was.id)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(was == nil ? "New shortcut" : "Edit shortcut")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", systemImage: "checkmark", role: .confirm, action: save).disabled(keys.isEmpty)
            }
        }
        .onChange(of: naming) { if naming { recording = false } }
    }

    private func title(_ m: Int32) -> String {
        let row: RowKey = m == Key.control ? .control : m == Key.option ? .option : m == Key.shift ? .shift : .command
        return row.name(os)
    }

    private func cap(_ k: Int32) -> some View {
        Text(KeyNames.cap(k, os))
            .font(.title2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.5)
            .padding(.horizontal, 12)
            .frame(minWidth: 48, minHeight: 48)
            .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 12))
    }

    private func caught(_ keys: [Int32]) {
        held = Set(keys.dropLast())
        key = keys.last
        recording = false
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func save() {
        var s = was ?? OwnShortcut()
        (s.name, s.keys) = (String(name.trimmingCharacters(in: .whitespaces).prefix(40)), keys)
        tool.save(s)
        dismiss()
    }
}

/// Hears the next keys pressed on a real keyboard: modifiers wait for the key they go with.
private struct KeyCatcher: UIViewRepresentable {
    let profile: KeyProfile
    let mac: Bool
    let caught: ([Int32]) -> Void
    let over: () -> Void

    func makeUIView(context: Context) -> Ear {
        let ear = Ear()
        ear.map.profile = profile
        ear.map.mac = mac
        (ear.caught, ear.over) = (caught, over)
        return ear
    }
    func updateUIView(_ ear: Ear, context: Context) { (ear.caught, ear.over) = (caught, over) }

    final class Ear: UIView {
        var map = KeyMap()
        var caught: ([Int32]) -> Void = { _ in }
        var over: () -> Void = {}

        override var canBecomeFirstResponder: Bool { true }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() } }
        }
        override func resignFirstResponder() -> Bool {
            defer { DispatchQueue.main.async { [over] in over() } }
            return super.resignFirstResponder()
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses {
                guard let raw = press.key.flatMap({ Key.of($0.keyCode) }) else { continue }
                // As it would go to the computer.
                guard let key = map.press(raw).last?.key, KeyNames.name(key) != nil else { continue }
                return caught(KeyNames.inOrder(map.down, key))
            }
        }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { if let raw = press.key.flatMap({ Key.of($0.keyCode) }) { _ = map.release(raw) } }
        }
        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { pressesEnded(presses, with: event) }
    }
}
