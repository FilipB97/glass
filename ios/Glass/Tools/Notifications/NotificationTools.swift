import SwiftUI

/// What the computer tells this device when Glass is closed.
@Observable
final class NotificationTools: SessionTool {
    @ObservationIgnored unowned let session: SessionModel
    /// The computer's key, if it can send to this app. (Computers before 0.28 only know browsers.)
    private(set) var host: String?
    private(set) var owner = false
    /// It can have this device told when it's gone.
    private(set) var tellsOffline = false
    /// Being turned on.
    private(set) var working = false
    /// Why it didn't work.
    var problem: String?
    @ObservationIgnored private var answered: CheckedContinuation<String?, Never>?
    @ObservationIgnored private var asked = 0

    init(_ session: SessionModel) {
        self.session = session
        Bell.shared.session = session
    }

    var correspondent: Correspondent? { host.flatMap { Bell.shared.all[$0] }.flatMap { $0.over == nil && $0.key != nil ? $0 : nil } }
    var on: Bool { correspondent != nil && Bell.shared.permission != .denied }
    var name: String { session.name }

    func connected(_ welcome: Abilities) {
        host = welcome.has("push_app") ? welcome.push : nil
        owner = welcome.perms.owner
        tellsOffline = welcome.has("push_offline")
        // It may not know this device any more, or by another address.
        guard let host, correspondent != nil else { return }
        seen()
        Task {
            guard await Bell.shared.allowed() else { return }
            _ = try? await subscribe(host)
            seen()
        }
    }

    func disconnected() { heard(nil) }

    func went(_ phase: ScenePhase) { if phase == .active { seen() } }

    func got(_ m: ToolMessage) {
        guard m.t == "push" else { return }
        struct Push: Decodable { var key: String? }
        heard((m.read() as Push?)?.key)
    }

    private func heard(_ key: String?) {
        answered?.resume(returning: key)
        answered = nil
    }

    /// Looking at it now: nothing from it is news.
    private func seen() {
        guard session.live, let host, let c = correspondent else { return }
        Bell.shared.clear(host)
        if let to = c.endpoint { session.control(["t": "pushSeen", "endpoint": to]) }
    }

    /// Tells the computer where to send, and waits for it to say yes.
    private func subscribe(_ host: String) async throws {
        let c = try await Bell.shared.ready(host, id: session.opening.id, name: session.name, target: session.opening.target)
        guard session.live, answered == nil else { throw Problem("\(name) isn’t connected right now.") }
        asked += 1
        let turn = asked
        let key = await withCheckedContinuation { k in
            answered = k
            send(c)
            Task {
                try? await Task.sleep(for: .seconds(15))
                if turn == asked { heard(nil) }
            }
        }
        guard let key else { throw Problem("\(name) didn’t take it. Try again in a moment.") }
        try Bell.shared.change(host) { $0.key = key }
    }

    private func send(_ c: Correspondent) {
        guard let to = c.endpoint else { return }
        session.control(["t": "pushSubscribe", "subscription": [
            "endpoint": to, "p256dh": c.publicKey.base64URL, "auth": c.auth.base64URL, "url": "",
            "kinds": ["chat": c.kinds.chat, "asks": c.kinds.asks, "activity": c.kinds.activity, "computer": c.kinds.computer, "offline": c.kinds.offline],
        ] as [String: Any]])
    }

    /// Someone tapped for it: the moment to ask.
    func turn(on: Bool) {
        guard let host, !working else { return }
        problem = nil
        guard on else {
            if let to = correspondent?.endpoint { session.control(["t": "pushUnsubscribe", "endpoint": to]) }
            return Bell.shared.remove(host)
        }
        working = true
        Task {
            defer { working = false }
            do {
                // Turned down: the sheet says where to change it.
                guard try await Bell.shared.ask() else { return }
                try await subscribe(host)
            } catch {
                problem = error.localizedDescription
                if correspondent == nil { Bell.shared.remove(host) }
            }
        }
    }

    func hear(_ kind: WritableKeyPath<Correspondent.Kinds, Bool>, _ on: Bool) {
        guard let host else { return }
        try? Bell.shared.change(host) { $0.kinds[keyPath: kind] = on }
        if let c = correspondent { send(c) }
    }
}

struct NotificationMenu: View {
    let tool: NotificationTools

    var body: some View {
        if tool.host != nil {
            Button("Notifications", systemImage: "bell") { tool.session.tools.sheet = .notifications }
        }
    }
}

struct NotificationsSheet: View {
    let tool: NotificationTools
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let on = tool.on
        NavigationStack {
            Form {
                if Bell.shared.permission == .denied {
                    Section {
                        Label("Notifications are off for Glass", systemImage: "bell.slash")
                        Button("Open Settings") { URL(string: UIApplication.openNotificationSettingsURLString).map { openURL($0) } }
                    } footer: { Text("Allow them in Settings to hear from \(tool.name).") }
                } else {
                    Section {
                        Toggle(isOn: Binding { on || tool.working } set: { tool.turn(on: $0) }) {
                            HStack {
                                Text("Allow notifications")
                                if tool.working { ProgressView().accessibilityLabel("Turning on") }
                            }
                        }
                        .disabled(tool.working)
                    } footer: {
                        if let problem = tool.problem {
                            Text(problem).foregroundStyle(.bad)
                        } else {
                            Text(tool.owner ? "Hear when an agent needs you, someone asks to connect, or a message comes, even with Glass closed." : "Hear when a message comes, even with Glass closed.")
                        }
                    }
                }
                if on, let kinds = tool.correspondent?.kinds {
                    Section {
                        if tool.owner { choice("Questions", "Agents, and people asking to connect", "questionmark.bubble", \.asks, kinds) }
                        choice("Messages", "What people write in the chat", "bubble.left", \.chat, kinds)
                        if tool.owner {
                            choice("Activity", "Who joined, agents done, updates", "clock", \.activity, kinds)
                            choice("Low disk space", "When its disk is almost full", "internaldrive", \.computer, kinds)
                            if tool.tellsOffline { choice("Goes offline", "When it sleeps, shuts down or loses its connection", "powersleep", \.offline, kinds) }
                        }
                    } header: { Text("From \(tool.name)") } footer: {
                        Text("Only this device can read them. They pass through glassdesk.dev and Apple encrypted.")
                    }
                }
            }
            .animation(still ? nil : .default, value: on)
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents(type.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: on) { !$0 && $1 }
    }

    private func choice(_ title: String, _ about: String, _ icon: String, _ kind: WritableKeyPath<Correspondent.Kinds, Bool>, _ kinds: Correspondent.Kinds) -> some View {
        Toggle(isOn: Binding { kinds[keyPath: kind] } set: { tool.hear(kind, $0) }) {
            let text = VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(about).font(.footnote).foregroundStyle(.secondary)
            }
            // The largest text needs the width, and would wrap under the picture.
            if type.isAccessibilitySize { text } else { Label { text } icon: { Image(systemName: icon) } }
        }
    }
}

/// In Glass's settings: the computers this device hears from, also ones that aren't in the list now.
struct NotificationSettings: View {
    var body: some View {
        let all = Bell.shared.computers.filter { $0.key != nil }
        if !all.isEmpty {
            Section {
                ForEach(all, id: \.host) { c in
                    LabeledContent {
                        Button("Turn Off") { Bell.shared.stop(c.host) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Turn off notifications from \(c.name)")
                    } label: { Label(c.name, systemImage: "bell") }
                }
            } header: { Text("Notifications") } footer: { Text("Choose what to hear about in each computer’s menu while you’re connected.") }
        }
    }
}
