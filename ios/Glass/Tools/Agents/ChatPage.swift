import SwiftUI

/// One chat, or a new one until it's started: the field under it stays where it is.
struct ChatPage: View {
    let tool: AgentTools
    @FocusState private var typing: Bool
    @State private var ending = false

    var body: some View {
        let chats = tool.chats
        let chat = chats.current
        Group {
            if chats.place == .new && chats.pending.isEmpty { NewChat(tool: tool) } else { ChatLines(chats: chats) }
        }
        .safeAreaBar(edge: .bottom) {
            if chats.place != .new || chats.chosen != nil { ChatComposer(chats: chats, typing: $typing) }
        }
        .navigationTitle(chat?.title ?? (chats.place == .new ? "New Chat" : "Chat"))
        .navigationSubtitle(!chats.online ? "Reconnecting…" : chat.map { "\($0.agent.short) · \($0.cwd == "~" ? "Home folder" : $0.cwd)" } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let chat {
                ToolbarItem(placement: .primaryAction) {
                    ChatMenu(id: chat.id, agent: chat.agent, mode: chat.mode, model: chat.model, models: chats.provider(chat.provider)?.models ?? [], chats: chats) { ending = true }
                        .equatable()
                        .confirmationDialog("End this chat?", isPresented: $ending, titleVisibility: .visible) {
                            Button("End Chat", role: .destructive) { chats.end(chat.id) }
                        } message: { Text("It’s removed from \(tool.session.name) too.") }
                }
            }
        }
        .task(id: chats.place == .new) {
            guard chats.place == .new else { return }
            // Once it's slid in.
            try? await Task.sleep(for: .milliseconds(450))
            if !UIAccessibility.isVoiceOverRunning { typing = true }
        }
    }
}

/// Changes only when what's in it does: an open menu that's made anew misses taps.
private struct ChatMenu: View, Equatable {
    let id: UInt64
    let agent: CodingAgent
    let mode: String
    let model: String?
    let models: [ChatProvider.Model]
    let chats: Chats
    let end: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.agent == b.agent && a.mode == b.mode && a.model == b.model && a.models == b.models }

    var body: some View {
        Menu {
            Picker("Permissions", systemImage: agent.mode(mode).icon, selection: Binding { mode } set: { chats.configure(id, mode: $0) }) {
                ForEach(agent.modes) { m in
                    Button {} label: {
                        Label(m.name, systemImage: m.icon)
                        Text(m.about)
                    }
                    .tag(m.id)
                }
            }
            .pickerStyle(.menu)
            if all.count > 1 {
                Picker("Model", systemImage: "cpu", selection: Binding { model ?? "default" } set: { chats.configure(id, model: $0) }) {
                    ForEach(all, id: \.self) { Text($0.short).tag($0.value) }
                }
                .pickerStyle(.menu)
            }
            Section { Button("End Chat", systemImage: "trash", role: .destructive, action: end) }
        } label: { Label("Chat options", systemImage: "ellipsis") }
    }

    /// Its model by its full name too, when that isn't one of the choices.
    private var all: [ChatProvider.Model] {
        guard let model, !models.contains(where: { $0.value == model }) else { return models }
        return [ChatProvider.Model(value: model, name: String(model.trimmingPrefix("claude-")))] + models
    }
}

private struct ChatComposer: View {
    @Bindable var chats: Chats
    var typing: FocusState<Bool>.Binding

    var body: some View {
        let chat = chats.current
        let name = chat?.agent.short ?? chats.chosen?.agent.short ?? "the agent"
        VStack(spacing: 4) {
            if let problem = chats.problem {
                Label(problem, systemImage: "exclamationmark.circle.fill").font(.footnote.weight(.medium)).foregroundStyle(.bad)
                    .frame(maxWidth: 720, alignment: .leading).padding(.horizontal, 24)
            }
            Composer(
                text: $chats.draft,
                prompt: chat == nil ? "What should \(name) do?" : chat!.busy ? "Add to what \(name) is doing" : "Reply to \(name)",
                canSend: chats.canSend, stop: chat?.busy == true && chats.online ? { chats.stop(chat!.id) } : nil, typing: typing
            ) { chats.submit() }
        }
    }
}

// MARK: - What was said

private struct ChatLines: View {
    let chats: Chats
    /// At the end, where what's new comes in.
    @State private var following = true
    /// Someone's scrolling: only they stop it from following, never what comes in.
    @State private var moving = false
    @State private var position = ScrollPosition(edge: .bottom)
    /// The first line shown: a long chat starts with its latest ones.
    @State private var first: Int?
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        if chats.rows == nil && chats.pending.isEmpty {
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                // (Not a lazy one: it guesses how tall the lines further up are, and scrolling
                // through long replies it could go on correcting itself without end.)
                VStack(alignment: .leading, spacing: 16) {
                    if start > 0 {
                        Button("Show earlier", systemImage: "chevron.up", action: earlier)
                            .font(.subheadline.weight(.medium)).buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach((chats.rows ?? [])[start...]) { ChatRowView(row: $0, chats: chats).equatable() }
                    LiveReply(chats: chats)
                    ForEach(chats.pending) { Bubble(text: $0.text, mine: true).opacity(0.6) }
                    Working(chats: chats)
                }
                .frame(maxWidth: 760)
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            // (Further to leave the end than to be back at it, so it doesn't go back and forth.)
            .onScrollGeometryChange(for: Bool?.self, of: Self.atEnd) { _, end in if moving, let end, end != following { following = end } }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.bottom } action: { _, _ in
                if following, !moving { position.scrollTo(edge: .bottom) }
            }
            .onScrollPhaseChange { _, now, context in
                switch now {
                case .tracking, .interacting, .decelerating: moving = true
                case .idle:
                    if moving, let end = Self.atEnd(context.geometry) { following = end }
                    moving = false
                default: break
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment: .bottom) {
                if !following {
                    Button("Go to the end", systemImage: "arrow.down") {
                        following = true
                        withAnimation(still ? nil : .smooth(duration: 0.3)) { position.scrollTo(edge: .bottom) }
                    }
                        .labelStyle(.iconOnly).font(.body.weight(.semibold))
                        .frame(width: 44, height: 44).contentShape(.circle)
                        .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
                        .padding(.bottom, 10).transition(.opacity)
                }
            }
            .animation(still ? nil : .smooth(duration: 0.2), value: following)
            .onChange(of: chats.pending.count) { old, new in
                guard new > old else { return }
                following = true
                position.scrollTo(edge: .bottom)
            }
            .onChange(of: chats.rows?.last?.id, initial: true) { trim() }
            .onDisappear { first = nil }
        }
    }

    private static var page: Int {
        #if DEBUG
        if let n = Debug.argument("GlassChatRows").flatMap(Int.init) { return max(1, n) }
        #endif
        return 40
    }

    /// Where in the lines the ones shown start.
    private var start: Int {
        let rows = chats.rows ?? []
        return first.flatMap { id in rows.firstIndex { $0.id == id } } ?? max(0, rows.count - Self.page)
    }

    /// Stays with the line it starts at, so nothing moves while someone reads; at the end, it lets go of the oldest.
    private func trim() {
        guard let rows = chats.rows, !rows.isEmpty else { return }
        if first == nil || following && !moving && rows.count - start > Self.page * 2 { first = rows[max(0, rows.count - Self.page)].id }
    }

    private func earlier() {
        guard let rows = chats.rows, start > 0 else { return }
        let top = rows[start].id
        following = false
        first = rows[max(0, start - Self.page)].id
        // What was at the top stays there, with the earlier ones above it.
        position.scrollTo(id: top, anchor: .top)
    }

    /// Nil: in between, where it stays as it was.
    private nonisolated static func atEnd(_ g: ScrollGeometry) -> Bool? {
        let left = g.contentSize.height - (g.contentOffset.y + g.containerSize.height - g.contentInsets.bottom)
        return left <= 30 ? true : left >= 120 ? false : nil
    }
}

/// Apart from the rest, so only this is drawn again as it's written.
private struct LiveReply: View {
    let chats: Chats
    var body: some View {
        if !chats.live.isEmpty { MarkdownView(blocks: chats.live).equatable().accessibilityHidden(true) }
    }
}

private struct Working: View {
    let chats: Chats

    var body: some View {
        // Steps and words being written show for themselves.
        if chats.live.isEmpty, !stepping, chats.current?.state == "working" || chats.current == nil && !chats.pending.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Thinking…").foregroundStyle(.secondary)
            }
            .font(.subheadline)
        }
    }

    private var stepping: Bool {
        if case .steps(let steps)? = chats.rows?.last?.kind { steps.last?.state == .running } else { false }
    }
}

private struct ChatRowView: View, Equatable {
    let row: ChatRow
    let chats: Chats

    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row }

    var body: some View {
        switch row.kind {
        case .you(let text): Bubble(text: text, mine: true).accessibilityLabel("You: \(text)")
        case .reply(let blocks, let text):
            MarkdownView(blocks: blocks).equatable()
                .contentShape(.rect)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                    ShareLink(item: text)
                }
        case .steps(let steps): StepsView(steps: steps)
        case .ask(let ask): if ask.verdict == nil { AskCard(ask: ask, chats: chats) } else { AnsweredLine(ask: ask) }
        case .note(let text): Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity)
        case .problem(let text): Label(text, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.bad)
        }
    }
}

// MARK: - What it did

private struct StepsView: View {
    let steps: [ChatStep]
    @State private var open = false
    @State private var looking: ChatStep?
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if steps.count == 1 {
                Button { looking = steps[0] } label: { line(steps[0]) }
            } else {
                Button { withAnimation(still ? nil : .smooth(duration: 0.25)) { open.toggle() } } label: { head }
                    .accessibilityHint(open ? "Hides the steps" : "Shows the steps")
                if open {
                    ForEach(steps) { s in Button { looking = s } label: { line(s) }.padding(.leading, 12) }
                }
            }
        }
        .buttonStyle(.plain)
        .sheet(item: $looking) { s in StepDetail(step: steps.first { $0.id == s.id } ?? s) }
    }

    private var head: some View {
        let running = steps.last { $0.state == .running }
        let failed = steps.count { $0.state == .failed }
        return HStack(spacing: 8) {
            if let running {
                ProgressView().controlSize(.mini).frame(width: 22)
                Text("\(running.title) \(running.summary)").lineLimit(1)
            } else {
                Image(systemName: "checklist").frame(width: 22)
                Text("\(steps.count) steps" + (failed > 0 ? ", \(failed) failed" : ""))
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(open ? 90 : 0))
        }
        .font(.subheadline).foregroundStyle(.secondary)
        .frame(minHeight: 32).contentShape(.rect)
    }

    private func line(_ s: ChatStep) -> some View {
        HStack(spacing: 8) {
            Group {
                switch s.state {
                case .running: ProgressView().controlSize(.mini)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.bad)
                case .done: Image(systemName: s.icon)
                }
            }
            .frame(width: 22)
            Text(s.title).fontWeight(.medium).layoutPriority(1)
            Text(s.summary).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .lineLimit(1)
        .font(.subheadline).foregroundStyle(.secondary)
        .frame(minHeight: 32).contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(s.state == .running ? "Running" : s.state == .failed ? "Failed" : "")
    }
}

/// A step in full, and what came of it.
private struct StepDetail: View {
    let step: ChatStep
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PartsView(parts: step.parts)
                    if step.state != .running { CodeBlock(title: step.state == .failed ? "Failed" : "Result", code: step.output.isEmpty ? "(nothing)" : step.output) }
                }
                .padding(16)
            }
            .navigationTitle(step.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct PartsView: View {
    let parts: [ChatPart]

    var body: some View {
        ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
            if p.text.isEmpty {
                Text(p.title).font(.subheadline.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                CodeBlock(title: p.title, code: p.text, added: p.added)
            }
        }
    }
}

// MARK: - What it asks

private struct AnsweredLine: View {
    let ask: ChatAsk

    var body: some View {
        let yes = ask.verdict == "Allowed"
        let what = !ask.questions.isEmpty ? (yes ? "Answered" : "Skipped") : "\(ask.verdict ?? ""): \(ask.plan.isEmpty ? ChatStep.title(ask.name) : "the plan")"
        Label(what, systemImage: yes ? "checkmark.circle" : "xmark.circle")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

/// May it do this? Or: which of these?
private struct AskCard: View {
    let ask: ChatAsk
    let chats: Chats
    @State private var picked: [String: [String]] = [:]
    @State private var own: [String: String] = [:]
    @State private var note = ""
    @State private var noting = false
    /// Answered here, and the computer hasn't said so yet.
    @State private var sent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: ask.questions.isEmpty ? "hand.raised.fill" : "questionmark.circle.fill")
                .font(.headline).labelStyle(Tinted()).accessibilityAddTraits(.isHeader)
            if !ask.title.isEmpty, ask.questions.isEmpty { Text(ask.title) }
            if ask.questions.isEmpty {
                if ask.plan.isEmpty { PartsView(parts: ask.parts) } else { MarkdownView(blocks: ask.plan) }
                HStack(spacing: 10) {
                    Button("Deny") { answer(false) }.buttonStyle(.bordered)
                    Button { answer(true) } label: { Text(ask.plan.isEmpty ? "Allow" : "Go Ahead").fontWeight(.semibold).foregroundStyle(.accentInk) }.buttonStyle(.borderedProminent)
                }
                .controlSize(.large).buttonSizing(.flexible)
                Button("Say what to do instead…") { noting = true }.font(.subheadline).buttonStyle(.plain).foregroundStyle(.accent)
                    .frame(maxWidth: .infinity, minHeight: 32).contentShape(.rect)
            } else {
                ForEach(Array(ask.questions.enumerated()), id: \.offset) { _, q in question(q) }
                HStack(spacing: 10) {
                    Button("Skip") { answer(false) }.buttonStyle(.bordered)
                    Button { answer(true) } label: { Text("Answer").fontWeight(.semibold).foregroundStyle(complete ? Color.accentInk : .secondary) }.buttonStyle(.borderedProminent).disabled(!complete)
                }
                .controlSize(.large).buttonSizing(.flexible)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemFill).opacity(0.5), in: .rect(cornerRadius: 24))
        .overlay { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.accent.opacity(0.7), lineWidth: 1) }
        .disabled(sent || !chats.online).opacity(sent ? 0.6 : 1)
        .alert("What should it do instead?", isPresented: $noting) {
            TextField("Instead…", text: $note)
            Button("Send") { answer(false) }
            Button("Cancel", role: .cancel) { note = "" }
        }
        // It may have been lost with the connection.
        .onChange(of: chats.online) { sent = false }
    }

    private var title: String {
        let who = chats.current?.agent.short ?? "It"
        return !ask.questions.isEmpty ? "\(who) has a question" : !ask.plan.isEmpty ? "\(who) has a plan" : "Allow \(ChatStep.title(ask.name))?"
    }

    private func said(_ q: ChatAsk.Question) -> String {
        let mine = (own[q.text] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ((picked[q.text] ?? []) + (mine.isEmpty ? [] : [mine])).joined(separator: ", ")
    }
    private var complete: Bool { ask.questions.allSatisfy { !said($0).isEmpty } }

    private func answer(_ yes: Bool) {
        sent = true
        chats.answer(ask, yes, answers: yes && !ask.questions.isEmpty ? Dictionary(ask.questions.map { ($0.text, said($0)) }) { a, _ in a } : nil, note: yes ? nil : note)
    }

    private func question(_ q: ChatAsk.Question) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(q.text).fontWeight(.medium)
            ForEach(q.options, id: \.label) { o in
                let on = picked[q.text]?.contains(o.label) == true
                Button {
                    if q.several {
                        if on { picked[q.text]?.removeAll { $0 == o.label } } else { picked[q.text, default: []].append(o.label) }
                    } else {
                        picked[q.text] = [o.label]
                        own[q.text] = ""
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.accent : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(o.label)
                            if !o.about.isEmpty { Text(o.about).font(.footnote).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 14))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            TextField(q.options.isEmpty ? "Your answer" : "Something else", text: Binding { own[q.text] ?? "" } set: {
                own[q.text] = $0
                if !q.several, !$0.isEmpty { picked[q.text] = [] }
            }, axis: .vertical)
                .padding(12).background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 14))
        }
        .sensoryFeedback(.selection, trigger: picked)
    }
}

private struct Tinted: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.foregroundStyle(.accent)
            configuration.title
        }
    }
}
