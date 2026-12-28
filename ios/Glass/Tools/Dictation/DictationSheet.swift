import SwiftUI

struct DictationSheet: View {
    let computer: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            DictationForm()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents([.medium, .large])
    }
}

/// How dictation is, in a session and in the app's settings.
struct DictationForm: View {
    @Bindable var settings = DictationSettings.shared
    var history = DictationHistory.shared
    var speech = Speech.shared
    @State private var languages: [(id: String, name: String)] = []
    @State private var forgetting = false

    var body: some View {
        Form {
            Section {
                Picker("Language", selection: $settings.language) {
                    Text("This \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")’s").tag(String?.none)
                    ForEach(languages, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                    // Known already, before the list has come.
                    if let l = settings.language, !languages.contains(where: { $0.id == l }) { Text(Speech.name(l)).tag(Optional(l)) }
                }
                .pickerStyle(.navigationLink)
                NavigationLink { WordsPage(settings: settings) } label: { LabeledContent("Your words", value: settings.words.isEmpty ? "None" : settings.words.count.formatted()) }
                Toggle("Remove “um” and “uh”", isOn: $settings.removesFillers)
                Toggle("Press Return after", isOn: $settings.pressesReturn)
                if UIDevice.current.userInterfaceIdiom == .pad || HardwareKeys.attached {
                    Picker("Key to hold", selection: $settings.key) { ForEach(TalkKey.allCases) { Text($0.name).tag($0) } }
                }
                state
            } footer: {
                Text("Hold the microphone, speak, and let go: what you said is typed on the computer. Tap it twice to keep it on. Your voice stays on this device.")
            }
            Section {
                Toggle("Keep history", isOn: Binding { settings.keeps } set: { on in
                    if !on, !history.items.isEmpty { forgetting = true } else { settings.keeps = on }
                })
                .confirmationDialog("Turn off history?", isPresented: $forgetting, titleVisibility: .visible) {
                    Button("Turn Off and Clear", role: .destructive) {
                        settings.keeps = false
                        history.clear()
                    }
                } message: { Text("What you dictated is removed from this device.") }
                if settings.keeps { NavigationLink("History") { HistoryPage(history: history) } }
            } footer: { Text("The last \(DictationHistory.most) are kept on this device only.") }
        }
        .navigationTitle("Dictation")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            history.load()
            languages = await speech.engine.languages().map { ($0, Speech.name($0)) }.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
        }
        // Ready by the time it's used, for those who do.
        .task(id: settings.want) {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled, settings.used || settings.language != nil { speech.prepare(settings.want) }
        }
    }

    @ViewBuilder private var state: some View {
        switch speech.state {
        case .getting(let done):
            VStack(alignment: .leading, spacing: 8) {
                Text("Getting \(Speech.name(settings.want.language)) ready…")
                ProgressView(value: done)
            }
            .accessibilityElement(children: .combine)
        case .failed(let why):
            VStack(alignment: .leading, spacing: 8) {
                Text(why).foregroundStyle(.secondary)
                Button("Try Again") { speech.again() }
            }
        case .ready, .unknown: EmptyView()
        }
    }
}

/// Names and commands, spelled their way.
private struct WordsPage: View {
    @Bindable var settings: DictationSettings
    @State private var new = ""
    @FocusState private var typing: Bool

    private var word: String { new.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var full: Bool { settings.words.count >= AppleSpeech.mostWords }

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("Name or command", text: $new)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($typing).submitLabel(.done).onSubmit(add)
                    Button("Add", action: add).disabled(word.isEmpty || full)
                }
            } footer: {
                Text(full ? "That’s as many as it takes." : "Short ones work best, spelled as they should be written. With words of your own, dictation listens for them, and may leave out some punctuation.")
            }
            if !settings.words.isEmpty {
                Section {
                    ForEach(settings.words, id: \.self) { Text($0) }
                        .onDelete { settings.words.remove(atOffsets: $0) }
                }
            }
        }
        .navigationTitle("Your Words")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !settings.words.isEmpty { EditButton() } }
    }

    private func add() {
        guard !word.isEmpty, !full else { return }
        let word = word
        settings.words = [word] + settings.words.filter { $0.caseInsensitiveCompare(word) != .orderedSame }
        new = ""
        // Another one, most likely.
        typing = true
    }
}

private struct HistoryPage: View {
    let history: DictationHistory
    @State private var search = ""
    @State private var clearing = false
    @State private var copied: UUID?

    var body: some View {
        let found = history.found(search)
        List {
            ForEach(found) { item in
                Button { copy(item) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.text).foregroundStyle(.primary).lineLimit(6)
                        HStack(spacing: 4) {
                            if copied == item.id { Label("Copied", systemImage: "checkmark").foregroundStyle(.accent) } else {
                                Text("\(item.computer) · \(item.at.formatted(.relative(presentation: .named)))")
                            }
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Copies it")
                .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { history.remove(item.id) } }
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { copy(item) }
                    Button("Delete", systemImage: "trash", role: .destructive) { history.remove(item.id) }
                }
            }
        }
        .overlay {
            if history.items.isEmpty {
                ContentUnavailableView("No history yet", systemImage: "mic", description: Text("What you dictate shows up here, to copy or use again."))
            } else if found.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search)
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !history.items.isEmpty {
                Button("Clear") { clearing = true }
                    .confirmationDialog("Clear the history?", isPresented: $clearing, titleVisibility: .visible) {
                        Button("Clear History", role: .destructive) { history.clear() }
                    }
            }
        }
        .sensoryFeedback(.success, trigger: copied) { $1 != nil }
        .task { history.load() }
    }

    private func copy(_ item: DictationHistory.Item) {
        UIPasteboard.general.string = item.text
        copied = item.id
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copied == item.id { copied = nil }
        }
    }
}
