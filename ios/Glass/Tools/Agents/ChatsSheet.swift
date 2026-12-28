import SwiftUI

struct AgentMark: View {
    let agent: CodingAgent
    @ScaledMetric private var size: CGFloat = 20

    var body: some View {
        Image(agent.mark).resizable().scaledToFit().frame(width: size, height: size)
            .foregroundStyle(agent == .claude ? Color(red: 0.85, green: 0.47, blue: 0.34) : .primary)
            .accessibilityHidden(true)
    }
}

/// Chats with coding agents: the list, and one of them; side by side where there's room.
struct ChatsSheet: View {
    let tool: AgentTools
    @State private var width: CGFloat = 0
    @State private var detent = PresentationDetent.large
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chats = tool.chats
        Group {
            if width > 700 {
                HStack(spacing: 0) {
                    NavigationStack { ChatList(tool: tool, beside: true).toolbar { closing } }.frame(width: 320)
                    Divider().ignoresSafeArea()
                    NavigationStack {
                        if chats.place != nil { ChatPage(tool: tool) } else {
                            ContentUnavailableView("No chat open", systemImage: "bubble.left.and.text.bubble.right", description: Text("Pick one, or start a new one."))
                        }
                    }
                }
            } else {
                NavigationStack(path: Binding { chats.place == nil ? [] : [0] } set: { if $0.isEmpty, chats.place != nil { chats.leave() } }) {
                    ChatList(tool: tool, beside: false)
                        .toolbar { closing }
                        .navigationDestination(for: Int.self) { _ in ChatPage(tool: tool) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .tint(.accent)
        .presentationSizing(.page)
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .onAppear { chats.watch(true) }
        .onDisappear { chats.watch(false) }
    }

    private var closing: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } }
    }
}

private struct ChatList: View {
    let tool: AgentTools
    /// The open chat is next to it.
    let beside: Bool
    @State private var ending: ChatSummary?

    var body: some View {
        let chats = tool.chats
        Group {
            if let list = chats.list, !list.isEmpty {
                List {
                    ForEach(list) { c in
                        Button { chats.open(c.id) } label: { ChatListRow(chat: c) }
                            .listRowBackground(beside && chats.place == .chat(c.id) ? Color.accent.opacity(0.18) : nil)
                            .swipeActions { Button("End", systemImage: "trash", role: .destructive) { end(c) } }
                            .contextMenu {
                                if c.busy { Button("Stop", systemImage: "stop") { chats.stop(c.id) } }
                                Button("End Chat", systemImage: "trash", role: .destructive) { end(c) }
                            }
                    }
                }
                .listStyle(.plain)
            } else if chats.list == nil || chats.providers == nil && chats.checking {
                ProgressView().controlSize(.large)
            } else if chats.ready.isEmpty {
                NoAgents(tool: tool)
            } else {
                ContentUnavailableView {
                    Label("No chats yet", systemImage: "bubble.left.and.text.bubble.right")
                } description: {
                    Text("Ask \(chats.ready.map(\.agent.short).joined(separator: " or ")) to do something on \(tool.session.name).")
                } actions: {
                    if !beside || chats.place != .new {
                        Button { chats.new() } label: { Text("New Chat").foregroundStyle(.accentInk) }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Chats")
        .navigationSubtitle(chats.online ? tool.session.name : "Reconnecting…")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("New Chat", systemImage: "square.and.pencil") { chats.new() } }
        }
        .confirmationDialog("End this chat?", isPresented: Binding { ending != nil } set: { if !$0 { ending = nil } }, titleVisibility: .visible, presenting: ending) { c in
            Button("End Chat", role: .destructive) { chats.end(c.id) }
        } message: { c in Text("\(c.agent.short) is still working on it.") }
    }

    private func end(_ c: ChatSummary) { if c.busy { ending = c } else { withAnimation { tool.chats.end(c.id) } } }
}

private struct ChatListRow: View {
    let chat: ChatSummary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            AgentMark(agent: chat.agent).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(chat.title).font(.headline).lineLimit(1)
                    Spacer(minLength: 8)
                    TimelineView(.everyMinute) { _ in
                        Text(Date.now.timeIntervalSince(chat.when) < 60 ? "Now" : chat.when.formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    switch chat.state {
                    case "asking": Label("Needs an answer", systemImage: "questionmark.circle.fill").foregroundStyle(.warn).fontWeight(.medium)
                    case "working":
                        ProgressView().controlSize(.mini)
                        Text("Working")
                    default: Text(chat.cwd == "~" ? "Home folder" : chat.cwd).lineLimit(1).truncationMode(.head)
                    }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(chat.title), \(chat.agent.short)")
        .accessibilityValue(chat.state == "asking" ? "Needs an answer" : chat.state == "working" ? "Working" : "")
    }
}

/// What's in the way of a chat, and what to do about it.
struct NoAgents: View {
    let tool: AgentTools

    var body: some View {
        let chats = tool.chats
        let here = (chats.providers ?? []).filter(\.installed)
        ContentUnavailableView {
            Label(here.isEmpty ? "No agent here yet" : "\(here[0].agent.name) isn’t signed in", systemImage: here.isEmpty ? "sparkles" : "person.crop.circle.badge.exclamationmark")
        } description: {
            Text(here.isEmpty
                ? "Install \((chats.providers ?? []).map(\.agent.name).formatted(.list(type: .or))) on \(tool.session.name) and sign in, then check again."
                : here[0].error ?? "Run \(here[0].agent.signIn) in its terminal, then check again.")
        } actions: {
            Button { chats.check(again: true) } label: { Text(chats.checking ? "Checking…" : "Check Again").foregroundStyle(.accentInk) }
                .buttonStyle(.borderedProminent).disabled(chats.checking || !chats.online)
            if !here.isEmpty, tool.session.tools.welcome.has("terminal") {
                Button("Open Terminal") { tool.session.tools.sheet = .terminal }.buttonStyle(.bordered)
            }
        }
    }
}

// MARK: - A new one

/// Whom it goes to, where, and with what it may do.
struct NewChat: View {
    let tool: AgentTools
    @State private var picking = false

    var body: some View {
        let chats = tool.chats
        if let p = chats.chosen {
            Form {
                if chats.ready.count > 1 {
                    Picker("Agent", selection: Binding { p.id } set: { chats.choices.agent = $0 }) {
                        ForEach(chats.ready) { Text($0.agent.short).tag($0.id) }
                    }
                    .pickerStyle(.segmented).controlSize(.large)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
                Section {
                    Button { picking = true } label: {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(chats.choices.folder.isEmpty ? "Home" : chats.choices.folder).lineLimit(1).truncationMode(.head)
                                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                        } label: { Label { Text("Folder").foregroundStyle(Color.primary) } icon: { Image(systemName: "folder").foregroundStyle(.accent) } }
                    }
                    Picker(selection: Binding { chats.mode(p) } set: { chats.choices.mode[p.id] = $0 }) {
                        ForEach(p.agent.modes) { Text($0.name).tag($0.id) }
                    } label: { Label("Permissions", systemImage: p.agent.mode(chats.mode(p)).icon) }
                    if let models = p.models, models.count > 1 {
                        Picker(selection: Binding { chats.model(p) } set: { chats.choices.model[p.id] = $0 }) {
                            ForEach(models, id: \.self) { Text($0.short).tag($0.value) }
                        } label: { Label("Model", systemImage: "cpu") }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(p.agent.mode(chats.mode(p)).about).")
                        if let limits = p.limits, !limits.isEmpty {
                            Text(limits.map { "\($0.name) \(Int($0.used.rounded()))%" }.joined(separator: " · ") + " used")
                                .foregroundStyle(limits.contains { $0.used >= 90 } ? Color.warn : .secondary)
                        }
                    }
                }
                .tint(.secondary)
            }
            .scrollDismissesKeyboard(.interactively)
            .sheet(isPresented: $picking) { FolderPicker(tool: tool).tint(.accent) }
        } else if chats.checking || chats.providers == nil {
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            NoAgents(tool: tool)
        }
    }
}

private struct FolderPicker: View {
    let tool: AgentTools
    @State private var written = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chats = tool.chats
        NavigationStack {
            List {
                Section {
                    row("Home", "house", "")
                    ForEach(chats.recent, id: \.self) { row($0, "clock", $0) }
                }
                if chats.folders.can {
                    Section { NavigationLink { FolderPage(tool: tool, path: "", done: pick) } label: { Label("Browse", systemImage: "folder") } }
                }
                Section {
                    TextField("~/code/project", text: $written)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
                        .onSubmit { if !written.trimmingCharacters(in: .whitespaces).isEmpty { pick(written.trimmingCharacters(in: .whitespaces)) } }
                        .accessibilityLabel("Folder’s path")
                } header: { Text("Or its path") }
            }
            .navigationTitle("Folder").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ name: String, _ icon: String, _ path: String) -> some View {
        Button { pick(path) } label: {
            HStack {
                Label(name, systemImage: icon).lineLimit(1).truncationMode(.head).foregroundStyle(Color.primary)
                Spacer()
                if tool.chats.choices.folder == path { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.accent) }
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(tool.chats.choices.folder == path ? .isSelected : [])
    }

    private func pick(_ path: String) {
        tool.chats.choices.folder = path
        dismiss()
    }
}

/// A folder on the computer, and the ones in it.
private struct FolderPage: View {
    let tool: AgentTools
    let path: String
    let done: (String) -> Void

    var body: some View {
        let folders = tool.chats.folders
        Group {
            if let inside = folders.inside[path] {
                if inside.isEmpty {
                    ContentUnavailableView("No folders in here", systemImage: "folder")
                } else {
                    List(inside, id: \.self) { name in
                        NavigationLink { FolderPage(tool: tool, path: path.isEmpty ? name : "\(path)/\(name)", done: done) } label: { Label(name, systemImage: "folder") }
                    }
                }
            } else if let problem = folders.problems[path] {
                ContentUnavailableView("Couldn’t open it", systemImage: "folder.badge.questionmark", description: Text(problem))
            } else {
                ProgressView()
            }
        }
        .navigationTitle(path.isEmpty ? "Home" : path.components(separatedBy: "/").last ?? path)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Choose") { done(path.isEmpty ? "" : "~/\(path)") } } }
        .onAppear { folders.look(path) }
    }
}
