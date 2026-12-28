import SwiftUI
import UIKit

/// The network addresses computers can be woken by, learned while they're on.
enum NetworkCards {
    /// What a computer in the list goes by here: its tailnet name, or its id on its own Wi-Fi.
    static func keys(_ id: String) -> [String] {
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return [] }
        return parts[0] == "key" ? [Native.nearbyID(parts[1])] : [parts[1]]
    }

    static func keep(_ macs: [String], for key: String) {
        guard !macs.isEmpty, Store.macs[key] != macs else { return }
        Store.macs[key] = macs
    }

    /// A computer's list of its tailnet says it of the others there, also of those that are off.
    static func heard(_ all: [Native.Machine]) {
        for m in all { keep(m.macs ?? [], for: m.dns.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
    }
}

/// Who can wake a computer. Only one on the same network as it, and an iPhone isn't one of
/// them: iOS keeps broadcasts, which this takes, for apps Apple has allowed them. Nobody can
/// tell from here which computers share a network, so every one that's on is asked.
enum WakePlan: Equatable {
    case ask([Computer], macs: [String])
    case no(String)

    private static let most = 6

    static func of(_ c: Computer, macs: [String], all: [Computer]) -> WakePlan {
        guard !macs.isEmpty else { return .no("Glass doesn’t know its network address yet. Open this app once while \(c.name) is on.") }
        let on = all.filter { $0.id != c.id && $0.online == true && !$0.ways.isEmpty }
        guard !on.isEmpty else { return .no("Another of your computers has to be on, on the same network, to wake it.") }
        // Over Tailscale it's asked without opening a session there.
        let first = on.filter { $0.ways[0].kind == .tailscale }
        return .ask(Array((first + on.filter { $0.ways[0].kind != .tailscale }).prefix(most)), macs: macs)
    }
}

/// A computer on its way up: asked for, waited for, and then there.
@Observable
final class Waking: Identifiable {
    enum State: Equatable {
        case asking
        /// The wake-up is sent, by these.
        case waiting(by: [String])
        case awake(Opening)
        case no(String)
    }
    struct Pace {
        var look = Duration.seconds(3)
        /// A packet that got lost is only noticed by nothing happening.
        var again = Duration.seconds(30)
        var most = Duration.seconds(180)
    }

    let computer: Computer
    /// Tried again, it's the same sheet.
    var id: String { computer.id }
    private(set) var state = State.asking
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ computer: Computer, plan: WakePlan, pace: Pace = Pace(), ask: @escaping (Computer, [String]) async throws -> Void, look: @escaping () async -> Opening?) {
        self.computer = computer
        switch plan {
        case .no(let why): state = .no(why)
        case .ask(let by, let macs):
            task = Task { [weak self] in
                let end = await Self.run(computer, by, macs, pace, ask, look) { self?.state = .waiting(by: $0) }
                if !Task.isCancelled { self?.state = end }
            }
        }
    }

    func stop() { task?.cancel() }

    private static func run(_ computer: Computer, _ by: [Computer], _ macs: [String], _ pace: Pace, _ ask: @escaping (Computer, [String]) async throws -> Void, _ look: () async -> Opening?, sent: ([String]) -> Void) async -> State {
        let (did, problem) = await send(by, macs, ask)
        guard !did.isEmpty else {
            return .no(by.count == 1 ? problem ?? "\(by[0].name) couldn’t send the wake-up." : "None of your computers that are on could send the wake-up. They only do it for their owner.")
        }
        sent(did.map(\.name))
        let started = ContinuousClock.now
        var last = started
        while !Task.isCancelled {
            // Looked at before giving up: the app may have been away for longer than that.
            if let to = await look() { return .awake(to) }
            let now = ContinuousClock.now
            if last.duration(to: now) >= pace.again {
                last = now
                _ = await send(did, macs, ask)
            }
            if started.duration(to: now) >= pace.most {
                return .no("The wake-up was sent, but \(computer.name) didn’t answer. It may be off, on another network, or not set to wake for network access.")
            }
            try? await Task.sleep(for: pace.look)
        }
        return .asking
    }

    /// All at once. Who did it, and what one that didn't said.
    private static func send(_ by: [Computer], _ macs: [String], _ ask: @escaping (Computer, [String]) async throws -> Void) async -> ([Computer], String?) {
        let asked = by.map { c in
            Task { () -> String? in
                do { try await ask(c, macs); return nil } catch { return error.localizedDescription }
            }
        }
        var did: [Computer] = [], problem: String?
        for (c, a) in zip(by, asked) {
            if let why = await a.value { problem = problem ?? why } else { did.append(c) }
        }
        return (did, problem)
    }
}

struct WakeSheet: View {
    let waking: Waking
    let again: () -> Void
    /// It's awake, or (nil) nobody waits for it any more.
    let done: (Opening?) -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    ComputerPicture(computer: waking.computer)
                        .aspectRatio(1.6, contentMode: .fit)
                        .frame(maxWidth: 150)
                        .accessibilityHidden(true)
                    VStack(spacing: 8) {
                        Text(title).font(.title3.weight(.semibold))
                        Text(text).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .accessibilityElement(children: .combine)
                    if case .no = waking.state {
                        Button("Try again", action: again).modifier(Main())
                    } else {
                        ProgressView().controlSize(.large)
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 12)
                .frame(maxWidth: 460)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(waking.computer.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .close) { done(nil) } }
            }
        }
        .tint(.accent)
        .presentationDetents(type.isAccessibilitySize ? [.large] : [.medium, .large])
        .onChange(of: waking.state) {
            if case .awake(let to) = waking.state { done(to) }
            UIAccessibility.post(notification: .announcement, argument: "\(title). \(text)")
        }
        .sensoryFeedback(trigger: waking.state) { _, now in
            switch now {
            case .awake: .success
            case .no: .error
            default: nil
            }
        }
        .onDisappear { waking.stop() }
    }

    private var title: String {
        switch waking.state {
        case .asking, .waiting: "Waking \(waking.computer.name)…"
        case .awake: "\(waking.computer.name) is awake"
        case .no: "Couldn’t wake \(waking.computer.name)"
        }
    }

    private var text: String {
        switch waking.state {
        case .asking: "Asking your other computers to wake it."
        case .waiting(let by): "\(by.formatted(.list(type: .and))) sent the wake-up. It can take a minute, and connects by itself."
        case .awake: "Connecting…"
        case .no(let why): why
        }
    }
}
