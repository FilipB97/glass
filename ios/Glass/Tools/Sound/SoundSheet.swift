import SwiftUI

/// Talking, the microphone, the camera, and what's playing: all of it in one place.
struct SoundSheet: View {
    @Bindable var tool: SoundTools
    @State private var installing = false
    /// Opened from what's playing, that's what is wanted.
    @State private var playerFirst: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(tool: SoundTools) {
        self.tool = tool
        _playerFirst = State(initialValue: tool.playerFirst)
    }

    private var name: String { tool.session.name }
    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    var body: some View {
        NavigationStack {
            Form {
                if playerFirst { player }
                if tool.canTalk || tool.micReady || tool.canInstall || tool.canSee { talking }
                if !playerFirst { player }
                if PictureInPicture.supported {
                    Section {
                        Button("Picture in Picture", systemImage: "pip.enter") {
                            tool.startPicture()
                            dismiss()
                        }
                        Toggle("Start when you leave Glass", systemImage: "arrow.up.forward.app", isOn: $tool.pictureAway)
                    } footer: { Text("Keep \(name)’s screen in a small window over other apps.") }
                }
                Section {
                    Toggle("Play in the background", systemImage: "speaker.wave.2", isOn: $tool.background)
                    if tool.session.canInput { Toggle("Playback controls on the screen", systemImage: "playpause", isOn: $tool.showsPlayer) }
                } footer: {
                    Text("In the background, \(name)’s sound goes on when you leave Glass or lock this \(device). What it plays is on the Lock Screen, and other audio here stops.")
                }
            }
            .navigationTitle(tool.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() } } }
            .alert("Set up the microphone?", isPresented: $installing) {
                Button("Install") {
                    tool.install()
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(name) needs a small audio driver. Installing it asks for that computer’s password, on its screen.")
            }
        }
        .tint(.accent)
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var player: some View {
        if tool.player.now != nil { Section("Playing on \(name)") { PlayerRow(tool: tool) } }
    }

    private var talking: some View {
        Section {
            if tool.canTalk {
                if tool.use.isCall {
                    Button("Hang up", systemImage: "phone.down.fill", role: .destructive) { tool.turn(.off) }.foregroundStyle(.red)
                } else {
                    Button("Talk to someone there", systemImage: "phone") {
                        tool.turn(.call(since: .now))
                        dismiss()
                    }
                    .disabled(!tool.connected)
                }
            }
            if tool.micReady {
                Toggle("Use this \(device)’s microphone", systemImage: "mic", isOn: Binding { tool.use == .apps || tool.starting == .apps } set: { tool.turn($0 ? .apps : .off) })
                    .disabled(tool.use.isCall || !tool.connected)
            } else if tool.canInstall {
                Button(tool.installing ? "Waiting for the password…" : "Set up the microphone…", systemImage: "mic.badge.plus") { installing = true }
                    .disabled(tool.installing)
            }
            if tool.denied {
                Button("Allow the microphone in Settings", systemImage: "gear") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
            }
            if tool.canSee {
                Toggle("Show its camera", systemImage: "web.camera", isOn: Binding { tool.camera.on } set: { on in
                    tool.see(on)
                    if on { dismiss() }
                })
            }
        } footer: { Text(about) }
    }

    private var about: String {
        [
            tool.canTalk ? "On a call, they hear you on \(name)’s speakers and its microphone is on." : nil,
            tool.micReady ? "Apps there can use this \(device)’s microphone until you leave Glass." : nil,
            tool.canTalk || tool.canSee ? "\(name) says when you call or watch." : nil,
        ].compactMap { $0 }.joined(separator: " ")
    }
}

/// The track, how far it is, and its buttons.
private struct PlayerRow: View {
    let tool: SoundTools

    var body: some View {
        if let now = tool.player.now {
            VStack(spacing: 14) {
                HStack(spacing: 14) {
                    Artwork(picture: tool.player.picture).frame(width: 60, height: 60)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(now.name).font(.headline).lineLimit(2)
                        if let by = now.by { Text(by).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                if let d = now.duration, d > 0, now.elapsed != nil { Progress(tool: tool, now: now, duration: d) }
                if tool.session.canInput {
                    HStack(spacing: 28) {
                        button("Previous", "backward.fill", .title3) { tool.media("previous") }
                        button(now.isPlaying ? "Pause" : "Play", now.isPlaying ? "pause.fill" : "play.fill", .title) { tool.media("toggle") }
                        button("Next", "forward.fill", .title3) { tool.media("next") }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func button(_ name: String, _ icon: String, _ font: Font, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: icon).font(font).contentTransition(.symbolEffect(.replace)).frame(width: 52, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}

private struct Progress: View {
    let tool: SoundTools
    let now: NowPlaying
    let duration: Double
    /// Where the finger has it.
    @State private var dragged: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: now.isPlaying ? 1 : 3600)) { t in
            let at = dragged ?? now.position(t.date) ?? 0
            VStack(spacing: 4) {
                Slider(value: Binding { min(at, duration) } set: { dragged = $0 }, in: 0...duration) { editing in
                    guard !editing, let to = dragged else { return }
                    tool.media("seek", to)
                    dragged = nil
                }
                .disabled(!tool.session.canInput)
                .accessibilityLabel("Position")
                .accessibilityValue(Self.time(at))
                HStack {
                    Text(Self.time(at))
                    Spacer()
                    Text("-" + Self.time(max(0, duration - at)))
                }
                .font(.caption).monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }

    static func time(_ s: Double) -> String {
        Duration.seconds(s.rounded(.down)).formatted(.time(pattern: s >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

struct Artwork: View {
    let picture: UIImage?

    var body: some View {
        ZStack {
            Color(uiColor: .tertiarySystemFill)
            if let picture { Image(uiImage: picture).resizable().scaledToFill() } else { Image(systemName: "music.note").foregroundStyle(.secondary) }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}
