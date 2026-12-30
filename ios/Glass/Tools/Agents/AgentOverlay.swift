import SwiftUI

/// Over the picture: what an agent does, where, and what it asks.
struct AgentOverlay: View {
    let tool: AgentTools
    let picture: CGRect
    /// The part of the picture for what lies on it, where that isn't the whole.
    var clear: CGRect?
    /// The question is only a line, so what it's about can be used.
    @State private var small = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { space in
            let whole = CGRect(origin: .zero, size: space.size)
            let ask = tool.asks.first
            let typing = tool.session.keyboard
            ZStack(alignment: .topLeading) {
                Color.clear.allowsHitTesting(false)
                if let spot = tool.spot, !picture.isEmpty {
                    SpotRing(spot: spot, port: tool.session.screen.port)
                        .frame(width: picture.width, height: picture.height).clipped()
                        .offset(x: picture.minX, y: picture.minY)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                if let ask, !small, !typing {
                    let place = clear.map { (rect: $0, top: (about?.y ?? 0) > $0.midY) } ?? Self.place(in: whole, picture: picture, about: about)
                    AgentAskCard(tool: tool, ask: ask, more: tool.asks.count - 1) { small = true }
                        .id(ask.id)
                        .frame(maxWidth: 420)
                        .frame(width: place.rect.width, height: place.rect.height, alignment: place.top ? .top : .bottom)
                        .offset(x: place.rect.minX, y: place.rect.minY)
                        .transition(still ? AnyTransition.opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: place.top ? .top : .bottom)))
                } else {
                    strip(ask, typing: typing)
                        .padding(.horizontal, 10).padding(.vertical, 10)
                        .frame(width: (clear ?? whole).width, height: max(64, strip(whole).height), alignment: typing || picture.height < 140 ? .top : .bottom)
                        .offset(x: clear?.minX ?? 0, y: picture.minY)
                }
            }
            .animation(still ? nil : .smooth(duration: 0.28), value: tool.asks)
            .animation(still ? nil : .smooth(duration: 0.28), value: small)
        }
        .onChange(of: tool.asks.first?.id) { small = false }
    }

    private func strip(_ whole: CGRect) -> CGRect { picture.isEmpty ? CGRect(x: 0, y: picture.minY, width: whole.width, height: 64) : picture }

    /// Where on the picture the question's about, as far as anyone knows.
    private var about: CGPoint? {
        guard let at = tool.spot?.at, tool.session.screen.port.ready else { return nil }
        let p = tool.session.screen.port.onScreen(at)
        return CGPoint(x: picture.minX + p.x, y: picture.minY + p.y)
    }

    /// Under the picture where there's room; else on the half of it that the question isn't about.
    static func place(in whole: CGRect, picture: CGRect, about: CGPoint?) -> (rect: CGRect, top: Bool) {
        let under = whole.maxY - picture.maxY
        if under > 260 {
            return (CGRect(x: 12, y: picture.maxY + 10, width: whole.width - 24, height: under - 34), true)
        }
        let top = (about?.y ?? 0) > whole.midY
        // Clear of the camera and the controls at the sides.
        let side: CGFloat = whole.width > 600 ? 76 : 12
        return (CGRect(x: side, y: 20, width: whole.width - side * 2, height: whole.height - 44), top)
    }

    @ViewBuilder private func strip(_ ask: AgentAsk?, typing: Bool) -> some View {
        VStack(spacing: 8) {
            if let ask {
                AskLine(title: ask.title, icon: ask.icon, button: "Answer") {
                    if typing { tool.session.show(keyboard: false) }
                    small = false
                }
            } else {
                if let chat = tool.chats.asking, tool.session.tools.sheet == nil {
                    AskLine(title: "\(chat.agent.short) has a question", icon: "questionmark.circle.fill", button: "Answer") {
                        tool.chats.open(chat.id)
                        tool.session.tools.sheet = .chats
                    }
                }
                if tool.working || tool.status.paused || tool.stoppedNow { AgentPill(tool: tool).transition(.opacity) }
            }
        }
        .animation(still ? nil : .smooth(duration: 0.28), value: tool.working)
        .animation(still ? nil : .smooth(duration: 0.28), value: tool.status)
        .animation(still ? nil : .smooth(duration: 0.28), value: tool.stoppedNow)
    }
}

/// What it's doing, and holding it back.
private struct AgentPill: View {
    @Bindable var tool: AgentTools
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 8) {
            if open, !tool.steps.isEmpty { steps.transition(.opacity) }
            HStack(spacing: 0) {
                Button { open.toggle() } label: { label }
                    .accessibilityHint(open ? "Hides its last steps" : "Shows its last steps")
                if tool.owner && !tool.status.stopped {
                    let paused = tool.status.paused
                    item(paused ? "Resume the agent" : "Pause the agent", paused ? "play.fill" : "pause.fill") { tool.steer(paused ? "resume" : "pause") }
                    item("Stop the agent", "stop.fill") { tool.steer("stop") }
                }
                if tool.status.stopped {
                    if tool.owner { Button("Allow again") { tool.steer("allow") }.font(.subheadline.weight(.semibold)).foregroundStyle(.accent).padding(.horizontal, 14).frame(minHeight: 44) }
                } else {
                    item("Follow the agent", "dot.viewfinder", on: tool.follow) { tool.follow.toggle() }
                }
            }
            .buttonStyle(Pressed())
            .padding(.trailing, 4)
            .glassEffect(.regular, in: .capsule)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        .frame(maxWidth: 440)
        .animation(still ? nil : .smooth(duration: 0.22), value: open)
        .sensoryFeedback(.selection, trigger: tool.follow)
    }

    private var label: some View {
        HStack(spacing: 8) {
            Image(systemName: tool.status.stopped ? "stop.circle" : tool.status.paused ? "pause.circle" : tool.steps.first?.icon ?? "sparkles")
                .font(.body.weight(.medium)).foregroundStyle(tool.status.paused || tool.status.stopped ? Color.warn : .accent)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24)
            Text(words).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.tail)
        }
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(minHeight: 44)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(words)
    }

    private var words: String {
        if tool.status.stopped { return "Agents are stopped" }
        guard let last = tool.steps.first else { return tool.status.paused ? "Agent paused" : "Agent working" }
        return tool.status.paused ? "\(last.who) paused" : last.who == "Agent" ? last.what : "\(last.who): \(last.what)"
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(tool.steps) { s in
                Label { Text(s.what).lineLimit(1) } icon: { Image(systemName: s.icon).foregroundStyle(.secondary).frame(width: 24) }
                    .font(.footnote)
            }
        }
        .padding(16)
        .frame(maxWidth: 300, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private func item(_ name: String, _ symbol: String, on: Bool = false, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: symbol).font(.body.weight(.medium)).foregroundStyle(on ? Color.accent : .primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// An open question, in one line that can't be overlooked.
struct AskLine: View {
    let title: String
    let icon: String
    let button: String
    let act: () -> Void

    var body: some View {
        Button(action: act) {
            HStack(spacing: 10) {
                Image(systemName: icon).symbolEffect(.pulse)
                Text(title).lineLimit(2).multilineTextAlignment(.leading)
                Text(button).fontWeight(.bold).padding(.horizontal, 12).padding(.vertical, 5).background(.accentInk.opacity(0.14), in: .capsule)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.accentInk)
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            .frame(minHeight: 48)
            .background(.accent, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(Pressed())
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityHint(button).accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, act)
    }
}

/// An agent's question, in full.
struct AgentAskCard: View {
    let tool: AgentTools
    let ask: AgentAsk
    let more: Int
    let hide: () -> Void
    @State private var noting = false
    @State private var note = ""

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 30))
        .overlay { RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(.accent, lineWidth: 1.5) }
        .clipShape(.rect(cornerRadius: 30))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        .accessibilityElement(children: .contain)
        .alert("Note for the agent", isPresented: $noting) {
            TextField("Note", text: $note)
            Button(ask.yes) { tool.answer(ask, true, note) }
            Button(ask.no) { tool.answer(ask, false, note) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(ask.words) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: ask.icon).font(.title3).foregroundStyle(.accent)
                Text(ask.title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Make smaller", systemImage: "chevron.down", action: hide)
                    .labelStyle(.iconOnly).font(.body.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 44, height: 44).contentShape(.rect).buttonStyle(.plain)
                    .padding(-8)
            }
            Text(ask.words).font(.body).fixedSize(horizontal: false, vertical: true)
            if !tool.owner {
                Label("Waiting for the computer’s owner to answer", systemImage: "hourglass").font(.subheadline).foregroundStyle(.secondary)
            } else if ask.kind == "consent" {
                HStack(spacing: 8) {
                    ForEach(ask.choices ?? [], id: \.self) { n in
                        Button { tool.answer(ask, true, n) } label: { Text(n).font(.title3.weight(.semibold)).monospacedDigit().fixedSize().frame(maxWidth: .infinity) }
                            .buttonStyle(.bordered).controlSize(.large).tint(.accent)
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                Button("Don’t Allow") { tool.answer(ask, false) }.buttonStyle(.bordered).controlSize(.large).buttonSizing(.flexible)
            } else {
                HStack(spacing: 10) {
                    Button(ask.no) { tool.answer(ask, false) }.buttonStyle(.bordered)
                    Button { tool.answer(ask, true) } label: { Text(ask.yes).fontWeight(.semibold).foregroundStyle(.accentInk) }.buttonStyle(.borderedProminent).tint(.accent)
                }
                .controlSize(.large).buttonSizing(.flexible).lineLimit(1).minimumScaleFactor(0.6)
                Button("Answer with a note…") { noting = true }.font(.subheadline).buttonStyle(.plain).foregroundStyle(.accent)
                    .frame(maxWidth: .infinity, minHeight: 32).contentShape(.rect)
            }
            if more > 0 { Text(more == 1 ? "One more question after this" : "\(more) more questions after this").font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(20)
    }
}

/// An agent's question while one of the tools' screens is up: it leads back to the computer's.
struct AgentAskOnTop: ViewModifier {
    let tools: Tools

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if let ask = tools.agents.asks.first {
                AskLine(title: ask.title, icon: ask.icon, button: "Show") { tools.sheet = nil }
                    .padding(.top, 20).padding(.horizontal, 12)
            }
            content
        }
    }
}

/// Where the agent just pointed.
private struct SpotRing: View {
    let spot: AgentTools.Spot
    let port: Viewport
    @State private var phase = 0
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        // Once the picture is there.
        Circle().strokeBorder(.accent, lineWidth: 3)
            .frame(width: 44, height: 44)
            .scaleEffect(still || phase == 1 ? 1 : phase == 0 ? 0.4 : 1.5)
            .opacity(phase == 1 ? 1 : 0)
            .position(phase == 0 ? .zero : port.onScreen(spot.at))
            .task(id: spot.id) {
                phase = 0
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { phase = 1 }
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.5)) { phase = 2 }
            }
    }
}
