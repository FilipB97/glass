import SwiftUI

/// What was said with the person at the computer, and anyone else connected.
@Observable
final class Talk {
    private static let most = 200

    struct Line: Identifiable, Equatable {
        let id: Int
        /// Nil: from here.
        let from: String?
        let text: String
        let at: Date
    }
    private(set) var lines: [Line] = []
    var draft = ""
    @ObservationIgnored private var count = 0

    func add(from: String?, _ text: String) {
        count += 1
        lines.append(Line(id: count, from: from, text: text, at: .now))
        if lines.count > Self.most { lines.removeFirst(lines.count - Self.most) }
    }
}

struct TalkSheet: View {
    let tool: AgentTools
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Group {
                if tool.talk.lines.isEmpty {
                    ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right", description: Text("Messages go to the person at \(tool.session.name) and anyone else connected to it."))
                } else {
                    TalkLines(talk: tool.talk)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaBar(edge: .bottom) {
                Composer(text: Bindable(tool.talk).draft, prompt: "Message", canSend: tool.session.live, typing: $typing) {
                    tool.say(tool.talk.draft.trimmingCharacters(in: .whitespacesAndNewlines))
                    tool.talk.draft = ""
                }
            }
            .navigationTitle("Messages")
            .navigationSubtitle(tool.session.live ? tool.session.name : "Reconnecting…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct TalkLines: View {
    let talk: Talk

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(Array(zip(talk.lines, [nil] + talk.lines.map(Optional.some))), id: \.0.id) { line, before in
                    let first = before == nil || before!.from != line.from
                    if first, let from = line.from {
                        Text(from).font(.caption).foregroundStyle(.secondary).padding(.leading, 14).padding(.top, 10).accessibilityHidden(true)
                    }
                    Bubble(text: line.text, mine: line.from == nil)
                        .padding(.top, first && line.from == nil ? 10 : 0)
                        .accessibilityLabel("\(line.from ?? "You"): \(line.text)")
                        .accessibilityValue(line.at.formatted(date: .omitted, time: .shortened))
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 10)
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
    }
}

/// What someone said.
struct Bubble: View {
    let text: String
    let mine: Bool

    var body: some View {
        Text(text)
            .foregroundStyle(mine ? Color.accentInk : .primary)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(mine ? Color.accent : Color(uiColor: .secondarySystemFill), in: .rect(cornerRadius: 20))
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 20))
            .contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text } }
            .frame(maxWidth: 560, alignment: mine ? .trailing : .leading)
            .padding(mine ? .leading : .trailing, 44)
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}

/// Where messages are written, as in Messages.
struct Composer: View {
    @Binding var text: String
    let prompt: String
    let canSend: Bool
    /// Something's at work: with nothing written, the button stops it.
    var stop: (() -> Void)?
    var typing: FocusState<Bool>.Binding
    let send: () -> Void

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Dictated(text: $text, typing: typing) { microphone in HStack(alignment: .bottom, spacing: 6) {
            TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(1...7)
                .focused(typing)
                .padding(.leading, 16).padding(.vertical, 11)
                .frame(minHeight: 44)
                // With a keyboard attached, Return sends and Shift-Return is a new line.
                .onKeyPress(keys: [.return], phases: .down) { key in
                    guard !key.modifiers.contains(.shift), !empty, canSend else { return .ignored }
                    send()
                    return .handled
                }
            microphone
            if empty, let stop {
                button("Stop", "stop.fill", act: stop)
            } else {
                button("Send", "arrow.up") { if !empty { send() } }.disabled(empty || !canSend)
            }
        }
        .glassEffect(.regular.tint(Color(uiColor: .secondarySystemBackground).opacity(0.8)).interactive(), in: .rect(cornerRadius: 22))
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    private func button(_ name: String, _ icon: String, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: icon).font(.body.weight(.bold)).foregroundStyle(.accentInk)
                .frame(width: 34, height: 34).background(.accent, in: .circle)
                .contentTransition(.symbolEffect(.replace))
                .padding(5).contentShape(.circle)
        }
        .buttonStyle(Dimmed())
        .accessibilityLabel(name)
    }
}

private struct Dimmed: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(!enabled ? 0.35 : configuration.isPressed ? 0.7 : 1)
    }
}
