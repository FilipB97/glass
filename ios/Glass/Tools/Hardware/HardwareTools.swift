import SwiftUI

/// What the computer is made of, what's plugged into it, and what's wrong, in its own words.
/// (`Report` in the host's hardware/mod.rs.)
nonisolated struct Hardware: Decodable, Equatable, Sendable {
    struct Section: Decodable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var items: [Item]
    }

    struct Item: Decodable, Equatable, Identifiable, Sendable {
        var id: String
        var kind: String
        var name: String
        var detail: String?
        var speed: Speed?
        /// How full it is, 0...1.
        var level: Double?
        var facts: [Fact]?
        /// What's plugged into it, or part of it.
        var items: [Item]?
    }

    /// Now, and how fast it could be: only when that's more, and certain.
    struct Speed: Decodable, Equatable, Sendable {
        var now: String
        var best: String?
    }

    struct Fact: Decodable, Equatable, Sendable {
        var name: String
        var value: String
    }

    struct Problem: Decodable, Equatable, Identifiable, Sendable {
        var id: String
        var item: String?
        var bad: Bool
        var text: String
        var `try`: String
    }

    struct Change: Decodable, Equatable, Sendable {
        var name: String
        var kind: String
        var on: Bool
        var text: String { "\(name) \(on ? "connected" : "disconnected")" }
    }

    /// An item and how deep in others it is.
    struct Row: Equatable, Identifiable, Sendable {
        var item: Item
        var depth: Int
        var id: String { item.id }
    }

    var problems: [Problem]
    var sections: [Section]

    static func rows(_ items: [Item], depth: Int = 0) -> [Row] {
        items.flatMap { [Row(item: $0, depth: depth)] + rows($0.items ?? [], depth: depth + 1) }
    }

    func item(_ id: String) -> Item? {
        func find(_ items: [Item]) -> Item? {
            for i in items {
                if i.id == id { return i }
                if let below = find(i.items ?? []) { return below }
            }
            return nil
        }
        return sections.lazy.compactMap { find($0.items) }.first
    }

    func problems(of id: String) -> [Problem] { problems.filter { $0.item == id } }

    /// What it's drawn as. Newer computers may know kinds this doesn't.
    static func symbol(_ kind: String) -> String {
        switch kind {
        case "computer": "desktopcomputer"
        case "laptop": "laptopcomputer"
        case "chip": "cpu"
        case "memory": "memorychip"
        case "graphics": "square.stack.3d.up"
        case "battery": "battery.75percent"
        case "adapter": "powerplug"
        case "heat": "thermometer.medium"
        case "fan": "fan"
        case "drive": "internaldrive"
        case "external": "externaldrive"
        case "volume": "square.stack.3d.down.right"
        case "display": "display"
        case "thunderbolt": "bolt.horizontal"
        case "port": "cable.connector.horizontal"
        case "keyboard", "input": "keyboard"
        case "mouse": "computermouse"
        case "printer": "printer"
        case "headphones": "headphones"
        case "gamepad": "gamecontroller"
        case "bluetooth": "wave.3.right"
        case "ethernet": "network"
        case "wifi": "wifi"
        case "sound": "speaker.wave.2"
        case "microphone": "microphone"
        case "camera": "web.camera"
        case "card": "rectangle.connected.to.line.below"
        default: "cable.connector"
        }
    }
}

/// The computer's hardware, for its owner. It's only read there while the sheet is open here.
@Observable
final class HardwareTools: SessionTool {
    @ObservationIgnored unowned let session: SessionModel
    private(set) var report: Hardware?
    /// What was plugged in or pulled out just now.
    private(set) var news: String?

    @ObservationIgnored private var watching = false
    @ObservationIgnored private var heard: Task<Void, Never>?
    @ObservationIgnored private var forget: Task<Void, Never>?

    init(_ session: SessionModel) { self.session = session }

    var available: Bool { session.tools.welcome.owns("hardware") }

    func watch(_ on: Bool) {
        guard on != watching else { return }
        watching = on
        ask(on)
    }

    /// Everything again, from the start.
    func again() { ask(true) }

    private func ask(_ on: Bool) { session.control(["t": "hardware", "on": on]) }

    /// The sheet closed: what it said is old by the next time.
    func closed() {
        watch(false)
        heard?.cancel()
        forget?.cancel()
        (heard, report, news) = (nil, nil, nil)
    }

    /// It knows nothing of the connection before.
    func connected(_ welcome: Abilities) {
        if watching, welcome.owns("hardware") { ask(true) }
    }

    private nonisolated struct Said: Decodable, Sendable {
        var report: Hardware
        var changes: [Hardware.Change]?
    }

    func got(_ m: ToolMessage) {
        guard m.t == "hardware", watching else { return }
        let before = heard
        // In the order they came.
        heard = Task { [weak self] in
            let said = await Task.detached { m.read(Said.self) }.value
            await before?.value
            guard let self, !Task.isCancelled, watching, let said else { return }
            if said.report != report { report = said.report }
            if let changes = said.changes, !changes.isEmpty { tell(changes) }
        }
    }

    private func tell(_ changes: [Hardware.Change]) {
        let text = changes.map(\.text).formatted(.list(type: .and, width: .narrow))
        news = text
        AccessibilityNotification.Announcement(text).post()
        forget?.cancel()
        forget = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.news = nil }
        }
    }
}

struct HardwareMenu: View {
    let tool: HardwareTools

    var body: some View {
        if tool.available {
            Button("Hardware", systemImage: "cpu") { tool.session.tools.sheet = .hardware }
        }
    }
}
