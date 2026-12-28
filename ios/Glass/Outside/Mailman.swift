import SwiftUI
import UIKit

/// Sends what was shared from other apps to the computer it's for, over a connection of its own
/// without a picture. What's sent is what the computer said it has; the rest waits.
@Observable
final class Mailman {
    static let shared = Mailman()
    /// A computer that says nothing for this long, with something on its way to it, isn't taking it.
    private static let patience = 30.0

    enum State: Equatable {
        case looking, sending
        case sent
        /// `connect`: opening it would help (it asks who this is).
        case failed(String, connect: Bool)
    }

    private(set) var parcel: Parcel?
    private(set) var state = State.looking
    /// 0...1 of all of it.
    private(set) var done = 0.0

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private weak var home: HomeModel?
    @ObservationIgnored private var window: UIWindow?
    /// Put off by the person: not asked about again until the app is started anew, or it's opened.
    @ObservationIgnored private var later: Set<UUID> = []
    /// Time to finish when the app is left meanwhile.
    @ObservationIgnored private var leave = UIBackgroundTaskIdentifier.invalid

    /// Anything waiting goes now. Called each time the app comes to the screen.
    func check(_ home: HomeModel) {
        self.home = home
        guard work == nil, parcel == nil, let next = Parcel.waiting().first(where: { !later.contains($0.id) }) else { return }
        start(next)
    }

    /// A computer was opened: what waited for that can go.
    func opened(_ id: String) {
        later.subtract(Parcel.waiting().filter { $0.computer == id }.map(\.id))
        if let home { check(home) }
    }

    /// (What's left of it: some may have gone already.)
    func again() { if let parcel { start(Parcel.waiting().first { $0.id == parcel.id } ?? parcel) } }

    /// Opens the computer itself, where it can ask what it asks.
    func connect() {
        guard let parcel else { return }
        putOff()
        Wanted.shared.id = parcel.computer
    }

    func putOff() {
        guard let parcel else { return }
        if state != .sent { later.insert(parcel.id) }
        close()
    }

    func throwAway() {
        parcel?.remove()
        close()
    }

    private func close() {
        work?.cancel()
        work = nil
        parcel = nil
        window?.isHidden = true
        window = nil
        rest()
        if let home { check(home) }
    }

    private func start(_ p: Parcel) {
        work?.cancel()
        (parcel, state, done) = (p, .looking, 0)
        show()
        if leave == .invalid { leave = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { self.rest() } } }
        work = Task {
            await Outside.unlocked()
            var end: State
            do {
                try await send(p)
                end = .sent
            } catch let trouble as Trouble {
                end = .failed(trouble.text, connect: trouble.connect)
            } catch {
                end = .failed(error.localizedDescription, connect: false)
            }
            guard !Task.isCancelled else { return }
            state = end
            rest()
            work = nil
            if end == .sent {
                parcel?.remove()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                UIAccessibility.post(notification: .announcement, argument: "Sent to \(p.name)")
                guard !UIAccessibility.isVoiceOverRunning else { return }
                try? await Task.sleep(for: .seconds(2.5))
                if parcel?.id == p.id, state == .sent { close() }
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func rest() {
        guard leave != .invalid else { return }
        UIApplication.shared.endBackgroundTask(leave)
        leave = .invalid
    }

    // MARK: Sending

    struct Trouble: Error { var text: String; var connect = false }

    private func send(_ p: Parcel) async throws {
        guard let home, let c = await Outside.find(p.computer, home) else { throw Trouble(text: "\(p.name) isn’t in your list any more.") }
        guard let way = c.ways.first else {
            throw Trouble(text: c.needsTailscale ? "Turn on Tailscale to reach \(c.name)." : "\(c.name) is off or asleep, or not connected to the internet.")
        }
        let id = Native.open(way.target(c.name), sound: false)
        guard id != 0 else { throw Trouble(text: "\(c.name)’s address couldn’t be used.") }
        defer { glass_close(id) }
        // Nobody looks at its screen now.
        glass_show(id, nil, nil)
        var sending = Sending(p, size: { name in p.file(name).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.map(Double.init) ?? 0 })
        var heard = ContinuousClock.now
        while let n = await Native.next(id) {
            try Task.checkCancellation()
            if n.confirm != nil {
                glass_confirmed(false)
                throw Trouble(text: "\(c.name) wants to know it’s you first.", connect: true)
            }
            if n.passkey != nil || n.status == .refused {
                throw Trouble(text: n.status == .refused && !n.msg.isEmpty ? n.msg : "\(c.name) asks for your passkey first.", connect: true)
            }
            for act in try sending.heard(n) {
                heard = .now
                switch act {
                case .text(let text):
                    state = .sending
                    Native.control(id, ["t": "clipboard", "text": text])
                    // Answered in turn: its answer means the text got there.
                    Native.control(id, ["t": "uploadStatus", "key": Sending.asked, "name": "glass"])
                case .file(let name):
                    state = .sending
                    guard let file = p.file(name), FileManager.default.isReadableFile(atPath: file.path) else { throw Trouble(text: "\(name) can’t be read any more.") }
                    glass_send_file(id, file.path)
                case .arrived(let left): try? left.write()
                case .moved: break
                case .finished: return
                }
            }
            if sending.done > done { done = sending.done }
            // An older computer doesn't answer about text, but it takes it.
            let silent = heard.duration(to: .now)
            if sending.waitsForText, n.status == .live, silent > .seconds(3) { sending.textTaken(); heard = .now }
            if silent > .seconds(Self.patience) { throw Trouble(text: n.status == .live ? "\(c.name) stopped answering." : "\(c.name) isn’t answering.") }
        }
        throw Trouble(text: "The connection to \(c.name) ended.")
    }

    // MARK: On the screen

    /// In a window of its own: over whatever is open, a session too.
    private func show() {
        guard window == nil, let scene = UIApplication.shared.scene else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .normal + 1
        w.backgroundColor = .clear
        w.rootViewController = UIHostingController(rootView: MailSheet(mail: self))
        w.rootViewController?.view.backgroundColor = .clear
        w.isHidden = false
        window = w
    }
}

/// What to send next, from what the computer says. One thing at a time: it says that a file came,
/// under the name it gave it there, so only the order tells which.
nonisolated struct Sending {
    static let asked = "glass-shared-text"

    enum Act: Equatable {
        case text(String), file(String)
        /// Something is there; what's left to send.
        case arrived(Parcel)
        case moved
        case finished
    }
    private enum Way { case idle, text, file(String) }

    private(set) var left: Parcel
    private var now = Way.idle
    private var live = false
    private var tries = 0
    private let sizes: [String: Double]
    private let whole: Double
    private var part = 0.0

    init(_ p: Parcel, size: (String) -> Double) {
        left = p
        sizes = Dictionary(p.files.map { ($0, max(1, size($0))) }) { a, _ in a }
        whole = max(1, sizes.values.reduce(0, +))
    }

    var waitsForText: Bool { if case .text = now { true } else { false } }
    var done: Double {
        guard !sizes.isEmpty else { return left.text == nil ? 1 : 0 }
        return min(1, (whole - left.files.reduce(0) { $0 + (sizes[$1] ?? 0) } + part) / whole)
    }

    /// Taken by a computer too old to say so.
    mutating func textTaken() {
        guard waitsForText else { return }
        left.text = nil
        now = .idle
    }

    mutating func heard(_ n: News) throws -> [Act] {
        let may = (try? JSONDecoder().decode(Abilities.self, from: Data(n.welcome.utf8))) ?? Abilities()
        return try heard(live: n.status == .live, may: may.perms, inbox: n.inbox, tools: n.tools)
    }

    mutating func heard(live: Bool, may: Abilities.Perms, inbox: [News.Message], tools: [ToolMessage]) throws -> [Act] {
        var acts: [Act] = []
        // It broke: what was on its way starts again.
        if self.live, !live { (now, part) = (.idle, 0) }
        self.live = live
        for m in tools {
            switch (m.t, now) {
            case ("fileSaved", .file(let name)):
                left.files.removeAll { $0 == name }
                (now, part, tries) = (.idle, 0, 0)
                acts.append(.arrived(left))
            case ("uploadStatus", .text) where m.json.contains(Self.asked):
                left.text = nil
                now = .idle
                acts.append(.arrived(left))
            default: break
            }
        }
        for m in inbox {
            switch (m.t, now) {
            case ("_progress", .file(let name)) where m.dir == "up" && m.name == name:
                part = min(m.done ?? 0, sizes[name] ?? 0)
                acts.append(.moved)
            case ("_uploadFailed", .file(let name)) where m.name == name:
                (now, part, tries) = (.idle, 0, tries + 1)
                if tries > 3 { throw Mailman.Trouble(text: "\(name) couldn’t be sent.") }
            case ("error", .file): throw Mailman.Trouble(text: m.msg ?? "It couldn’t take the file.")
            // It took the text; what this device may not is ask about files.
            case ("error", .text):
                guard m.msg?.hasPrefix("Files") == true else { throw Mailman.Trouble(text: m.msg ?? "It couldn’t take the text.") }
                left.text = nil
                now = .idle
                acts.append(.arrived(left))
            default: break
            }
        }
        guard live, case .idle = now else { return acts }
        if let text = left.text {
            guard may.clipboard else { throw Mailman.Trouble(text: "\(left.name) doesn’t share its clipboard with this device.") }
            now = .text
            acts.append(.text(text))
        } else if let file = left.files.first {
            guard may.files else { throw Mailman.Trouble(text: "\(left.name) doesn’t take files from this device.") }
            now = .file(file)
            acts.append(.file(file))
        } else {
            acts.append(.finished)
        }
        return acts
    }
}

private struct MailSheet: View {
    let mail: Mailman
    @State private var up = false

    var body: some View {
        Color.clear
            .sheet(isPresented: $up, onDismiss: { mail.putOff() }) { MailCard(mail: mail) }
            .onAppear { up = true }
    }
}

private struct MailCard: View {
    let mail: Mailman
    @State private var height: CGFloat = 260
    /// As it was when it opened: the parcel is gone before the sheet is.
    @State private var parcel: Parcel?

    var body: some View {
        let p = mail.parcel ?? parcel
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: icon(p)).font(.system(size: 44)).foregroundStyle(tint)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(height: 56)
                    .accessibilityHidden(true)
                VStack(spacing: 6) {
                    Text(title(p)).font(.title3.weight(.semibold))
                    Text(detail(p)).font(.subheadline).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                controls(p)
            }
            .padding(.horizontal, 24).padding(.top, 32).padding(.bottom, 16)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(height)])
        .interactiveDismissDisabled(mail.state == .looking || mail.state == .sending)
        .onAppear { parcel = mail.parcel }
        .animation(.default, value: mail.state)
    }

    @ViewBuilder private func controls(_ p: Parcel?) -> some View {
        switch mail.state {
        case .looking:
            ProgressView().controlSize(.large)
            Button("Cancel", role: .cancel) { mail.throwAway() }.modifier(Second())
        case .sending:
            ProgressView(value: mail.done).tint(.accent).accessibilityLabel("Sending")
                .animation(.linear(duration: 0.25), value: mail.done)
            Button("Cancel", role: .cancel) { mail.throwAway() }.modifier(Second())
        case .sent:
            Button("Done") { mail.putOff() }.modifier(Main())
        case .failed(_, let connect):
            VStack(spacing: 10) {
                if connect {
                    Button("Connect") { mail.connect() }.modifier(Main())
                } else {
                    Button("Try Again") { mail.again() }.modifier(Main())
                }
                Button("Don’t Send", role: .destructive) { mail.throwAway() }.modifier(Second())
            }
        }
    }

    private var tint: Color {
        switch mail.state {
        case .looking, .sending: .accent
        case .sent: .good
        case .failed: .warn
        }
    }
    private func icon(_ p: Parcel?) -> String {
        switch mail.state {
        case .looking, .sending: p?.symbol ?? "doc"
        case .sent: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
    private func title(_ p: Parcel?) -> String {
        guard let p else { return "" }
        return switch mail.state {
        case .looking, .sending: "Sending \(p.what)"
        case .sent: "Sent to \(p.name)"
        case .failed: "Couldn’t send \(p.what)"
        }
    }
    private func detail(_ p: Parcel?) -> String {
        guard let p else { return "" }
        return switch mail.state {
        case .looking: "Connecting to \(p.name)…"
        case .sending: "To \(p.name)"
        case .sent: p.text == nil ? "In its Downloads folder." : p.files.isEmpty ? "On its clipboard, ready to paste." : "Files are in Downloads, the text on its clipboard."
        case .failed(let why, _): why
        }
    }
}
