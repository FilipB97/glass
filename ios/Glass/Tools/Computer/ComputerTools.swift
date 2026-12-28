import SwiftUI

/// The computer itself: restart, update, privacy, recording, its console.
@Observable
final class ComputerTools: SessionTool {
    /// Asked for, and it goes away for a while because of it.
    enum Absence: Equatable {
        case glass, computer
        case update(String)
    }

    @ObservationIgnored unowned let session: SessionModel
    @ObservationIgnored private(set) lazy var company = CompanySignIn(session)

    /// Its screen is black there, and its keyboard and mouse do nothing.
    private(set) var privacy = false
    /// Since when it records this session.
    private(set) var recording: Date?
    /// A newer Glass, for the one that's there now.
    private(set) var update: (version: String, current: String)?
    private(set) var absence: Absence?

    // Asked for from here: a computer forgets both when the connection breaks.
    @ObservationIgnored private var keepPrivate = false
    @ObservationIgnored private var keepRecording = false
    /// Asked for just now, and shown as if it were so until the computer says.
    @ObservationIgnored private var wished: Bool?
    @ObservationIgnored private var wentAway = false
    @ObservationIgnored private var patience: Task<Void, Never>?
    @ObservationIgnored private var checking: Task<Void, Never>?
    /// Versions pointed out already.
    private static var offered: Set<String> = []

    init(_ session: SessionModel) { self.session = session }

    // MARK: What it says

    func connected(_ welcome: Abilities) {
        company.reset()
        (privacy, recording, update) = (false, nil, nil)
        if keepPrivate, welcome.owns("privacy") { setPrivacy(true) }
        if keepRecording, welcome.owns("record") { session.control(["t": "record", "on": true]) }
        guard let absence, wentAway else { return }
        wentAway = false
        switch absence {
        case .glass, .computer: ended("\(session.name) is back", "checkmark.circle")
        case .update(let version):
            // It says right away if there's still a newer one: then only the connection broke.
            checking = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, update == nil { ended("Updated to Glass \(version)", "checkmark.circle") }
            }
        }
    }

    func disconnected() {
        checking?.cancel()
        (privacy, recording, wished) = (false, nil, nil)
        if absence != nil { wentAway = true }
    }

    func got(_ m: ToolMessage) {
        struct Said: Decodable { var on: Bool?, path: String?, current: String?, version: String? }
        switch m.t {
        case "waiting": company.look()
        case "privacy":
            wished = nil
            privacy = m.read(Said.self)?.on ?? false
            if !privacy { keepPrivate = false }
        case "recording":
            guard let said = m.read(Said.self) else { return }
            if said.on == true {
                if recording == nil { recording = .now }
            } else {
                (recording, keepRecording) = (nil, false)
                if let path = said.path { session.say("Saved on \(session.name): \(Self.short(path))", "record.circle") }
            }
        case "updateAvailable":
            guard let said = m.read(Said.self), let version = said.version else { return }
            update = (version, said.current ?? "")
            if absence == nil, Self.offered.insert(session.opening.id + version).inserted {
                session.say("Glass \(version) is available, in the menu under Computer", "arrow.down.circle")
            }
        default: break
        }
    }

    /// It wouldn't: the session shows why.
    func refused(_ why: String) {
        if why.hasPrefix("Couldn't record") || why.hasPrefix("Recording stopped") { keepRecording = false }
        // A policy of the computer's can be against it, in words of its own.
        if let was = wished, !["Couldn't re", "Recording", "update:"].contains(where: why.hasPrefix) {
            (wished, privacy, keepPrivate) = (nil, !was, false)
        }
        if let absence, why.hasPrefix("Couldn't restart") || (why.hasPrefix("update:") && absence != .glass && absence != .computer) { ended() }
    }

    /// Where it is without the person's own name in it.
    nonisolated static func short(_ path: String) -> String { path.replacing(/^\/(Users|home)\/[^\/]+/, with: "~") }

    // MARK: What it's told

    func setPrivacy(_ on: Bool) {
        privacy = on
        keepPrivate = on
        wished = on
        session.control(["t": "privacy", "on": on])
    }

    func record(_ on: Bool) {
        keepRecording = on
        session.control(["t": "record", "on": on])
    }

    func restart(glass: Bool) {
        leave(glass ? .glass : .computer, within: glass ? 45 : 120)
        session.control(["t": "restart", "glass": glass])
    }

    func startUpdate() {
        guard let version = update?.version else { return }
        leave(.update(version), within: 600)
        session.control(["t": "update"])
    }

    private func leave(_ what: Absence, within: Double) {
        patience?.cancel()
        checking?.cancel()
        (absence, wentAway) = (what, false)
        session.tools.sheet = nil
        patience = Task {
            try? await Task.sleep(for: .seconds(within))
            // Gone, it's waited for as long as the person likes.
            guard !Task.isCancelled, session.live else { return }
            switch what {
            case .glass: ended("Glass hasn’t restarted. Try again in a moment.", "exclamationmark.triangle")
            case .computer: ended("\(session.name) hasn’t restarted. An app there may be asking about unsaved work.", "exclamationmark.triangle")
            case .update: ended("The update hasn’t finished. Try again later.", "exclamationmark.triangle")
            }
        }
    }

    private func ended(_ text: String? = nil, _ icon: String? = nil) {
        patience?.cancel()
        checking?.cancel()
        (absence, wentAway) = (nil, false)
        if let text { session.say(text, icon) }
    }

    /// What's going on, while there's nothing else to see.
    var waiting: String? {
        switch absence {
        case .glass: "Restarting Glass. It’s back in a few seconds."
        case .computer: "Restarting. It’s back once it has started and someone has logged in there."
        case .update(let version): "Updating to Glass \(version). It’s back when that’s done."
        case nil: nil
        }
    }

    // MARK: What there is

    var offers: Bool {
        let w = session.tools.welcome
        return w.perms.owner && (["privacy", "record", "restart"].contains(where: w.has) || hasConsole)
    }

    var hasConsole: Bool { session.tools.welcome.perms.owner && Self.hasConsole(session.target) }

    /// Only where a web page gets there by itself and nobody on the way can read along: over
    /// HTTPS by its own name. From anywhere there's no web server to reach, and on plain Wi-Fi
    /// its key would be there for all to see.
    nonisolated static func hasConsole(_ t: Target) -> Bool {
        guard t.remote == nil else { return false }
        if let at = t.at { return at.hasPrefix("127.") }
        return !t.dns.hasPrefix("http://")
    }
}

struct ComputerMenu: View {
    let tool: ComputerTools
    var body: some View {
        if tool.offers { Button("Restart, privacy, recording…", systemImage: "power") { tool.session.tools.sheet = .computer } }
    }
}

/// That it records, for as long as it does; and that it's about to go.
struct ComputerOverlay: View {
    let tool: ComputerTools
    let picture: CGRect

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let since = tool.recording {
                Button { tool.session.tools.sheet = .computer } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "record.circle.fill").foregroundStyle(.red)
                        Text(since, style: .timer).monospacedDigit()
                    }
                    .pill()
                    // As big as a finger, the sign itself is smaller.
                    .contentShape(Capsule().inset(by: -5))
                }
                .buttonStyle(Pressed())
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityLabel("Recording on \(tool.session.name)")
                .accessibilityHint("Shows where to stop it")
            }
            if tool.session.live, let absence = tool.absence {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(absence == .glass || absence == .computer ? "Restarting…" : "Updating Glass…")
                }
                .pill()
                .glassEffect(.regular, in: .capsule)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(10)
        // Clear of the camera, and under the connection's numbers.
        .offset(x: max(picture.minX, clear.left), y: max(picture.minY, clear.top) + (tool.session.tools.displays.showsNumbers ? 44 : 0))
    }

    private var clear: UIEdgeInsets { UIApplication.shared.window?.safeAreaInsets ?? .zero }
}

private extension View {
    func pill() -> some View {
        font(.footnote.weight(.semibold))
            .padding(.horizontal, 12).frame(minHeight: 34)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

struct ComputerSheet: View {
    let tool: ComputerTools
    @State private var asking: Question?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type

    private enum Question { case glass, computer, update }

    var body: some View {
        let session = tool.session, w = session.tools.welcome
        NavigationStack {
            Form {
                if let update = tool.update {
                    Section {
                        Button("Update to Glass \(update.version)", systemImage: "arrow.down.circle") { asking = .update }
                    } footer: {
                        if !update.current.isEmpty { Text("\(session.name) has \(update.current).") }
                    }
                }
                if w.owns("privacy") {
                    Section {
                        Toggle("Privacy screen", systemImage: "eye.slash", isOn: Binding { tool.privacy } set: { tool.setPrivacy($0) })
                    } footer: { Text("Its own screen goes black, and its keyboard and mouse do nothing, while you’re connected.") }
                }
                if w.owns("record") {
                    Section {
                        if tool.recording != nil {
                            Button("Stop recording", systemImage: "stop.circle") { tool.record(false) }.foregroundStyle(.red)
                        } else {
                            Button("Record the screen", systemImage: "record.circle") {
                                tool.record(true)
                                dismiss()
                            }
                        }
                    } footer: { Text("Saved as a video on \(session.name).") }
                }
                if tool.hasConsole {
                    Section {
                        NavigationLink { ConsolePage(target: session.target) } label: { Label("Console", systemImage: "slider.horizontal.3") }
                    } footer: { Text("Links, people and settings.") }
                }
                if w.owns("restart") {
                    Section {
                        Button("Restart Glass…", systemImage: "arrow.clockwise") { asking = .glass }
                        Button("Restart computer…", systemImage: "power", role: .destructive) { asking = .computer }
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(!session.live)
            .navigationTitle(session.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents(type.isAccessibilitySize ? [.large] : [.medium, .large])
        .sensoryFeedback(.selection, trigger: tool.privacy)
        .alert(title, isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }, presenting: asking) { q in
            switch q {
            case .glass: Button("Restart") { tool.restart(glass: true) }
            case .computer: Button("Restart", role: .destructive) { tool.restart(glass: false) }
            case .update: Button("Update") { tool.startUpdate() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { q in
            switch q {
            case .glass: Text("Everyone connected is cut off. You’ll be back in a few seconds.")
            case .computer: Text("Open apps are asked to quit. You’ll reconnect once it has started and someone has logged in there.")
            case .update: Text("Glass restarts when it’s done, and you’ll reconnect by yourself.")
            }
        }
    }

    private var title: String {
        switch asking {
        case .glass: "Restart Glass on \(tool.session.name)?"
        case .computer: "Restart \(tool.session.name)?"
        case .update: "Update Glass on \(tool.session.name)?"
        case nil: ""
        }
    }
}
