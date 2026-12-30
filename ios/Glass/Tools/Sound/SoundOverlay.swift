import SwiftUI

/// Over the picture: that the microphone is on, the camera, and what's playing.
struct SoundOverlay: View {
    let tool: SoundTools
    let picture: CGRect
    /// The part of the picture for what lies on it, where that isn't the whole.
    var clear: CGRect?
    @Environment(\.accessibilityReduceMotion) private var still

    /// The picture has the whole screen: clear of its edges and of the buttons at its side.
    private var whole: Bool { picture.minY <= 0 }
    private var room: CGRect {
        if let clear { return clear }
        guard whole else { return picture.insetBy(dx: 10, dy: 10) }
        let e = UIApplication.shared.window?.safeAreaInsets ?? .zero
        return CGRect(x: max(e.left, 12) + 56, y: max(e.top, 12), width: picture.width - max(e.left, 12) - max(e.right, 12) - 112, height: picture.height - max(e.top, 12) - max(e.bottom, 12))
    }

    /// What's dictated shows down there, and what plays is quiet meanwhile.
    private var spoken: Bool { (whole || tool.session.keyboard) && tool.session.tools.dictation.shows }

    var body: some View {
        let live = tool.use != .off || tool.starting != nil
        ZStack(alignment: .topLeading) {
            if picture.height > 80 {
                // Not while it's off: a call has that place.
                if tool.showsPlayer, !live, tool.session.canInput, tool.player.now != nil, !spoken {
                    Movable(room: room, key: "playerCorner", first: .bottomLeading) { PlayerPill(tool: tool) }.transition(.opacity)
                }
                if tool.camera.on {
                    Movable(room: room, key: "cameraCorner", first: .topTrailing) { CameraPicture(tool: tool, most: room.size) }.transition(.opacity)
                }
            }
            if live {
                MicPanel(tool: tool)
                    // Where the keyboard doesn't come, and under a message.
                    .padding(.top, whole && tool.session.toast != nil ? 64 : 0)
                    .frame(width: max(0, room.width), height: max(56, room.height), alignment: whole ? .top : .bottom)
                    .offset(x: room.minX, y: room.minY)
                    .transition(.opacity)
            }
        }
        .animation(still ? nil : .smooth(duration: 0.25), value: live)
        .animation(still ? nil : .smooth(duration: 0.25), value: tool.camera.on)
        .animation(still ? nil : .smooth(duration: 0.25), value: tool.player.now == nil)
        .animation(still ? nil : .smooth(duration: 0.2), value: spoken)
        .sensoryFeedback(trigger: tool.use) { was, now in now == .off ? .stop : was == .off ? .start : nil }
    }
}

/// The microphone is on: who hears it, and the way to stop that.
private struct MicPanel: View {
    let tool: SoundTools

    var body: some View {
        HStack(spacing: 6) {
            if tool.use == .off {
                ProgressView().controlSize(.small).frame(width: 44, height: 44)
                Text(tool.starting?.isCall == true ? "Calling…" : "Turning on…").font(.subheadline.weight(.medium)).padding(.trailing, 6)
            } else {
                Button { tool.mute(!tool.muted) } label: {
                    Image(systemName: tool.muted || tool.paused ? "mic.slash.fill" : "mic.fill")
                        .foregroundStyle(tool.muted || tool.paused ? .primary : Color.orange)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44).contentShape(.circle)
                }
                .disabled(tool.paused)
                .accessibilityLabel(tool.muted ? "Unmute" : "Mute")
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if case .call(let since) = tool.use {
                        Text(since, style: .timer).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: 84, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            Button { tool.turn(.off) } label: {
                Image(systemName: call ? "phone.down.fill" : "xmark").font(.body.weight(.semibold))
                    .foregroundStyle(call ? .white : .primary)
                    .frame(width: 40, height: 40)
                    .background(call ? AnyShapeStyle(.red) : AnyShapeStyle(.fill.tertiary), in: .circle)
                    .frame(width: 44, height: 44).contentShape(.circle)
            }
            .accessibilityLabel(call ? "Hang up" : "Turn the microphone off")
        }
        .buttonStyle(Pressed())
        .padding(.horizontal, 6).padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var call: Bool { tool.use.isCall || tool.starting?.isCall == true }
    private var title: String {
        if !tool.connected { return "Reconnecting…" }
        if tool.paused { return "On hold" }
        if tool.muted { return "Muted" }
        return call ? "On a call" : "Microphone on"
    }
}

/// Small enough to leave there; the rest is in the sheet.
private struct PlayerPill: View {
    let tool: SoundTools

    var body: some View {
        if let now = tool.player.now {
            HStack(spacing: 4) {
                Button { tool.open(player: true) } label: {
                    HStack(spacing: 8) {
                        Artwork(picture: tool.player.picture).frame(width: 30, height: 30)
                        Text(now.name).font(.footnote.weight(.medium)).lineLimit(1).frame(maxWidth: 110, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(height: 44).contentShape(.rect)
                }
                .accessibilityLabel([now.name, now.by].compactMap { $0 }.joined(separator: ", "))
                .accessibilityHint("Shows what’s playing")
                Button { tool.media("toggle") } label: {
                    Image(systemName: now.isPlaying ? "pause.fill" : "play.fill").contentTransition(.symbolEffect(.replace)).frame(width: 40, height: 44).contentShape(.rect)
                }
                .accessibilityLabel(now.isPlaying ? "Pause" : "Play")
            }
            .buttonStyle(Pressed())
            .padding(.leading, 10).padding(.trailing, 4)
            .glassEffect(.regular, in: .capsule)
            .contextMenu {
                Button("Next", systemImage: "forward.fill") { tool.media("next") }
                Button("Previous", systemImage: "backward.fill") { tool.media("previous") }
                Button("Hide the controls", systemImage: "eye.slash") { tool.showsPlayer = false }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }
}

private struct CameraPicture: View {
    let tool: SoundTools
    let most: CGSize
    @State private var large = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let picture = tool.camera.picture
        let shape = picture.map { $0.size.width / max(1, $0.size.height) } ?? 4 / 3
        let base: CGFloat = min(most.width, most.height) >= 540 ? 220 : 136
        let width = min(base * (large ? 1.7 : 1), most.width, most.height * shape)
        ZStack {
            Color(uiColor: .secondarySystemBackground)
            if let picture { Image(uiImage: picture).resizable().scaledToFill() } else { ProgressView() }
        }
        .frame(width: max(0, width), height: max(0, width / shape))
        .clipShape(.rect(cornerRadius: 16))
        .contentShape(.rect(cornerRadius: 16))
        .onTapGesture { withAnimation(still ? nil : .snappy) { large.toggle() } }
        .accessibilityElement()
        .accessibilityLabel("\(tool.session.name)’s camera")
        .accessibilityAddTraits(.isImage)
        .accessibilityAction(named: large ? "Make smaller" : "Make larger") { large.toggle() }
        .overlay(alignment: .topTrailing) {
            Button { tool.see(false) } label: {
                Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 28, height: 28).glassEffect(.regular, in: .circle)
                    .frame(width: 44, height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close the camera")
        }
        .shadow(color: .black.opacity(0.3), radius: 10, y: 3)
    }
}

/// Goes to whichever corner it's thrown at, and is there again next time.
private struct Movable<Content: View>: View {
    let room: CGRect
    let first: Corner
    @ViewBuilder let content: Content
    @AppStorage private var kept: Corner
    @GestureState private var by = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var still

    init(room: CGRect, key: String, first: Corner, @ViewBuilder content: () -> Content) {
        self.room = room
        self.first = first
        self.content = content()
        _kept = AppStorage(wrappedValue: first, key)
    }

    var body: some View {
        content
            .offset(by)
            .simultaneousGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .updating($by) { g, by, _ in by = g.translation }
                .onEnded { g in kept = kept.thrown(g.predictedEndTranslation, in: room.size) })
            .accessibilityAction(named: "Move to the next corner") { kept = kept.next }
            .frame(width: max(0, room.width), height: max(0, room.height), alignment: kept.alignment)
            .offset(x: room.minX, y: room.minY)
            .animation(still ? nil : .snappy(duration: 0.3), value: kept)
            .animation(still ? nil : .snappy(duration: 0.3), value: by == .zero)
    }
}

nonisolated enum Corner: String, CaseIterable, Sendable {
    case topLeading, topTrailing, bottomTrailing, bottomLeading

    var alignment: Alignment {
        switch self {
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        }
    }
    var next: Corner { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % 4] }

    /// Where it ends up, let go of on its way `by` far. A third of the way across is enough.
    func thrown(_ by: CGSize, in room: CGSize) -> Corner {
        var (right, down) = (self == .topTrailing || self == .bottomTrailing, self == .bottomLeading || self == .bottomTrailing)
        if right ? by.width < -room.width / 3 : by.width > room.width / 3 { right.toggle() }
        if down ? by.height < -room.height / 3 : by.height > room.height / 3 { down.toggle() }
        return down ? right ? .bottomTrailing : .bottomLeading : right ? .topTrailing : .topLeading
    }
}
