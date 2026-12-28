import SwiftUI

/// What a computer said that's for one of the tools, as it came.
nonisolated struct ToolMessage: Decodable, Sendable {
    var t: String
    var json: String

    func read<T: Decodable>(_ type: T.Type = T.self) -> T? { try? JSONDecoder().decode(type, from: Data(json.utf8)) }
}

/// What the computer can do, and what this device may do there. (`Welcome` in control.rs.)
nonisolated struct Abilities: Decodable, Equatable, Sendable {
    struct Perms: Decodable, Equatable, Sendable {
        var input = false, clipboard = false, files = false, owner = false
        init() {}
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Name.self)
            func get(_ k: String) -> Bool { (try? c.decodeIfPresent(Bool.self, forKey: Name(k))) ?? false }
            (input, clipboard, files, owner) = (get("input"), get("clipboard"), get("files"), get("owner"))
        }
    }
    var session: UInt64 = 0
    var guest = false
    var perms = Perms()
    /// The ones that are simply on.
    private var on: Set<String> = []
    /// Web ports the owner opened there.
    var ports: [Int] = []
    /// The key it takes notifications' subscriptions with.
    var push: String?

    /// By the name it has in `Features`: `has("terminal")`. Older computers don't say.
    func has(_ feature: String) -> Bool { on.contains(feature) }
    /// The owner is here, and the computer can.
    func owns(_ feature: String) -> Bool { perms.owner && has(feature) }

    init() {}
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Name.self)
        session = (try? c.decodeIfPresent(UInt64.self, forKey: Name("session"))) ?? 0
        guest = (try? c.decodeIfPresent(Bool.self, forKey: Name("guest"))) ?? false
        perms = (try? c.decodeIfPresent(Perms.self, forKey: Name("perms"))) ?? Perms()
        guard let f = try? c.nestedContainer(keyedBy: Name.self, forKey: Name("features")) else { return }
        on = Set(f.allKeys.filter { (try? f.decode(Bool.self, forKey: $0)) == true }.map(\.stringValue))
        ports = (try? f.decodeIfPresent([Int].self, forKey: Name("forward_ports"))) ?? []
        push = (try? f.decodeIfPresent(String.self, forKey: Name("push"))) ?? nil
    }

    private struct Name: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// One thing a session can do beyond the screen: its state, and what it hears.
protocol SessionTool: AnyObject {
    /// Connected, and again after each break: a computer remembers nothing of the connection before.
    func connected(_ welcome: Abilities)
    /// The connection broke, or it's over.
    func disconnected()
    /// A message of a kind no other part of the app takes. Every tool hears them all.
    func got(_ m: ToolMessage)
    func went(_ phase: ScenePhase)
}
extension SessionTool {
    func connected(_ welcome: Abilities) {}
    func disconnected() {}
    func got(_ m: ToolMessage) {}
    func went(_ phase: ScenePhase) {}
}

/// The tools' screens. One at a time, over the session.
enum ToolSheet: String, Identifiable {
    case chats, talk, files, displays, computer, terminal, ports, keyboard, notifications, sound, dictation, hardware
    var id: String { rawValue }
}

/// A session's tools: each in a folder of its own, all plugged in here.
@Observable
final class Tools {
    private(set) var welcome = Abilities()
    var sheet: ToolSheet?

    let agents: AgentTools
    let files: FileTools
    let displays: DisplayTools
    let computer: ComputerTools
    let terminal: TerminalTools
    let sound: SoundTools
    let input: InputTools
    let notifications: NotificationTools
    let hardware: HardwareTools
    let dictation: DictationTools

    @ObservationIgnored private var all: [any SessionTool] = []
    @ObservationIgnored private var live = false
    @ObservationIgnored private var said = ""

    init(_ session: SessionModel) {
        agents = AgentTools(session)
        files = FileTools(session)
        displays = DisplayTools(session)
        computer = ComputerTools(session)
        terminal = TerminalTools(session)
        sound = SoundTools(session)
        input = InputTools(session)
        notifications = NotificationTools(session)
        hardware = HardwareTools(session)
        dictation = DictationTools(session)
        all = [agents, files, displays, computer, terminal, sound, input, notifications, dictation, hardware]
    }

    func heard(_ n: News) {
        let now = n.status == .live
        if now, n.welcome != said, let w = try? JSONDecoder().decode(Abilities.self, from: Data(n.welcome.utf8)) {
            said = n.welcome
            // Lost and found again between two looks.
            if w.session != welcome.session { dropped() }
            if w != welcome { welcome = w }
        }
        if now != live {
            live = now
            for t in all { if now { t.connected(welcome) } else { t.disconnected() } }
        }
        for m in n.tools { for t in all { t.got(m) } }
    }

    func leaving() {
        sheet = nil
        dictation.leaving()
        sound.leaving()
        terminal.leaving()
        dropped()
    }

    /// The connection they had is gone.
    func dropped() {
        guard live else { return }
        live = false
        for t in all { t.disconnected() }
    }

    func went(_ phase: ScenePhase) { for t in all { t.went(phase) } }
}

/// The tools' part of the session's menu, most wanted first. (Nothing here that changes by
/// itself while it's open: the menu would miss taps.)
struct ToolMenus: View {
    let session: SessionModel

    var body: some View {
        let t = session.tools
        DisplayMenu(tool: t.displays)
        Section {
            AgentMenu(tool: t.agents)
            FileMenu(tool: t.files)
            TerminalMenu(tool: t.terminal)
        }
        Section {
            SoundMenu(tool: t.sound)
            InputMenu(tool: t.input)
        }
    }
}

/// What's about the computer itself, one step further in the session's menu.
struct ComputerMenus<More: View>: View {
    let session: SessionModel
    /// There's something in `more`.
    let has: Bool
    @ViewBuilder let more: More

    var body: some View {
        let t = session.tools
        if has || t.hardware.available || t.terminal.ports.offered || t.notifications.host != nil || t.computer.offers {
            Menu("Computer", systemImage: "desktopcomputer") {
                HardwareMenu(tool: t.hardware)
                PortsMenu(ports: t.terminal.ports, tools: t)
                NotificationMenu(tool: t.notifications)
                more
                ComputerMenu(tool: t.computer)
            }
        }
    }
}

/// What the tools show over the session. `picture`: where the computer's screen is.
struct ToolOverlays: View {
    let session: SessionModel
    let picture: CGRect

    var body: some View {
        let t = session.tools
        ZStack(alignment: .topLeading) {
            DisplayOverlay(tool: t.displays, picture: picture)
            InputOverlay(tool: t.input, picture: picture)
            SoundOverlay(tool: t.sound, picture: picture)
            AgentOverlay(tool: t.agents, picture: picture)
            DictationOverlay(tool: t.dictation, picture: picture)
            ComputerOverlay(tool: t.computer, picture: picture)
        }
    }
}

struct ToolSheets: ViewModifier {
    @Bindable var tools: Tools

    /// The terminal has the whole screen; the others are sheets.
    private func shown(whole: Bool) -> Binding<ToolSheet?> {
        Binding { tools.sheet.flatMap { ($0 == .terminal) == whole ? $0 : nil } } set: { new in
            if new != nil || tools.sheet.map({ ($0 == .terminal) == whole }) == true { tools.sheet = new }
        }
    }

    func body(content: Content) -> some View {
        content.fullScreenCover(item: shown(whole: true)) { _ in
            TerminalSheet(tool: tools.terminal).modifier(AgentAskOnTop(tools: tools))
        }.sheet(item: shown(whole: false)) { sheet in
            Group { switch sheet {
            case .chats: ChatsSheet(tool: tools.agents)
            case .talk: TalkSheet(tool: tools.agents)
            case .files: FilesSheet(tool: tools.files)
            case .displays: DisplaysSheet(tool: tools.displays)
            case .computer: ComputerSheet(tool: tools.computer)
            case .terminal: EmptyView()
            case .ports: PortsSheet(ports: tools.terminal.ports)
            case .keyboard: KeyboardSheet(tool: tools.input)
            case .notifications: NotificationsSheet(tool: tools.notifications)
            case .sound: SoundSheet(tool: tools.sound)
            case .hardware: HardwareSheet(tool: tools.hardware)
            case .dictation: DictationSheet(computer: tools.dictation.session.name)
            } }
            // Whatever is written in there can be spoken.
            .environment(tools.dictation)
            // What an agent asks isn't missed behind it.
            .modifier(AgentAskOnTop(tools: tools))
        }
    }
}
