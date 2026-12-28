import SwiftUI

/// Web servers on the computer (a dev server, say), opened here through the session, so they
/// work from anywhere and nobody else can reach them.
@Observable
final class WebPorts {
    struct Page: Identifiable {
        var port: Int
        var url: URL
        /// The port on this device that leads there; 0: it's the computer's own address.
        var local: Int
        var id: Int { port }
    }
    struct Trouble {
        var port: Int
        var text: String
    }

    var page: Page?
    var trouble: Trouble?
    private(set) var opening: Int?
    /// Ones that were typed, last first.
    private(set) var recent: [Int] = []

    @ObservationIgnored private unowned let session: SessionModel

    init(_ session: SessionModel) {
        self.session = session
        recent = UserDefaults.standard.dictionary(forKey: "terminal.ports")?[session.opening.id] as? [Int] ?? []
    }

    private var welcome: Abilities { session.tools.welcome }
    /// Any port, not only the ones listed there.
    var any: Bool { welcome.owns("tunnels") }
    var offered: Bool { any || (welcome.perms.owner && !welcome.ports.isEmpty) }
    var listed: [Int] { welcome.ports }
    var typed: [Int] { any ? recent.filter { !listed.contains($0) } : [] }
    var name: String { session.name }
    var live: Bool { session.live }

    static func port(_ text: String) -> Int? {
        // The whole address is fine too: "localhost:3000".
        let end = text.trimmingCharacters(in: .whitespaces).split(separator: ":").last?.prefix { $0 != "/" } ?? ""
        return Int(end).flatMap { (1...65535).contains($0) ? $0 : nil }
    }

    func open(_ port: Int) {
        guard opening == nil else { return }
        guard session.live else { return trouble = Trouble(port: port, text: "\(session.name) isn’t connected right now.") }
        opening = port
        Task {
            defer { opening = nil }
            do {
                page = try await opened(port, local: 0)
                if !listed.contains(port) { remember([port] + recent.filter { $0 != port }) }
            } catch {
                print("glass: port \(port): \(error.localizedDescription)")
                trouble = Trouble(port: port, text: "Make sure it’s running on \(session.name), then try again.")
            }
        }
    }

    private func opened(_ port: Int, local: Int) async throws -> Page {
        let p = try await Native.openPort(session.id, port, local: local)
        return Page(port: port, url: p.url, local: p.local)
    }

    func forget(_ port: Int) { remember(recent.filter { $0 != port }) }

    private func remember(_ ports: [Int]) {
        recent = Array(ports.prefix(8))
        var all = UserDefaults.standard.dictionary(forKey: "terminal.ports") ?? [:]
        all[session.opening.id] = recent
        UserDefaults.standard.set(all, forKey: "terminal.ports")
    }

    func closed() {
        for port in listed + recent where port <= 65535 { glass_port_close(session.id, UInt16(port)) }
    }

    /// The page that's open goes on: its port here leads there again.
    func connected() {
        guard let page, page.local > 0 else { return }
        Task {
            guard let again = try? await opened(page.port, local: page.local), self.page?.port == page.port else { return }
            if again.url != page.url { self.page = again }
        }
    }

    func disconnected() {}
}

extension Native {
    struct OpenPort: Decodable, Sendable {
        var url: URL
        var local: Int
    }
    private struct OpenedPort: Decodable {
        var ok: OpenPort?
        var error: String?
    }

    static func openPort(_ id: Int64, _ port: Int, local: Int) async throws -> OpenPort {
        let data = await off { () -> Data in
            guard let s = glass_port_open(id, UInt16(port), UInt16(local)) else { return Data() }
            defer { glass_free(s) }
            return Data(bytes: s, count: strlen(s))
        }
        let a = try JSONDecoder().decode(OpenedPort.self, from: data)
        guard let ok = a.ok else { throw Problem(a.error ?? "It didn’t open.") }
        return ok
    }
}

struct PortsSheet: View {
    @Bindable var ports: WebPorts
    @State private var text = ""
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !ports.listed.isEmpty {
                    Section { ForEach(ports.listed, id: \.self, content: row) } footer: {
                        if !ports.any { Text("Ports that \(ports.name) opens to your devices.") }
                    }
                }
                if !ports.typed.isEmpty {
                    Section("Recent") {
                        ForEach(ports.typed, id: \.self) { port in
                            row(port)
                                .swipeActions { Button("Remove", systemImage: "trash", role: .destructive) { ports.forget(port) } }
                                .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { ports.forget(port) } }
                        }
                    }
                }
                if ports.any {
                    Section {
                        HStack {
                            TextField("Port, like 3000", text: $text)
                                // An iPad's number pad floats over the field, and the next tap only puts it away.
                                .keyboardType(UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .numberPad)
                                .submitLabel(.go).focused($typing).onSubmit(go)
                                .accessibilityLabel("Port")
                            if let port = WebPorts.port(text), ports.opening == port {
                                ProgressView()
                            } else {
                                Button("Open", action: go).fontWeight(.semibold).disabled(WebPorts.port(text) == nil || ports.opening != nil)
                            }
                        }
                    } header: {
                        Text(ports.listed.isEmpty && ports.typed.isEmpty ? "Port" : "Another port")
                    } footer: {
                        Text("Opens a website running on \(ports.name), such as a development server. Only this device can see it.")
                    }
                }
            }
            .navigationTitle("Web ports")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents([.medium, .large])
        .onAppear { typing = ports.any && ports.listed.isEmpty && ports.typed.isEmpty }
        .alert("Nothing answers on port \(String(ports.trouble?.port ?? 0))", isPresented: Binding { ports.trouble != nil } set: { if !$0 { ports.trouble = nil } }) {
            Button("OK") {}
        } message: {
            Text(ports.trouble?.text ?? "")
        }
        .fullScreenCover(item: $ports.page, onDismiss: ports.closed) { WebPage(url: $0.url).id($0.url).ignoresSafeArea() }
    }

    private func row(_ port: Int) -> some View {
        Button { ports.open(port) } label: {
            HStack {
                Label { Text(verbatim: "localhost:\(port)").foregroundStyle(Color.primary).monospacedDigit() } icon: { Image(systemName: "globe") }
                Spacer()
                if ports.opening == port { ProgressView() } else { Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
            }
            .contentShape(.rect)
        }
        .disabled(ports.opening != nil)
        .accessibilityLabel(Text(verbatim: "Open port \(port)"))
    }

    private func go() {
        guard let port = WebPorts.port(text) else { return }
        typing = false
        ports.open(port)
    }
}
