import SwiftUI
import UIKit

/// The share sheet's part of Glass: pick a computer, and what's shared is left for the app,
/// which sends it. (Connecting from here would be cut off whenever iOS wants the memory back,
/// or the person goes on; a file half sent and nobody told.)
@objc(ShareController)
final class ShareController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let share = Share(providers, openApp: { [weak self] in await self?.openApp() ?? false }, close: { [weak self] sent in
            if sent { self?.extensionContext?.completeRequest(returningItems: nil) } else { self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) }
        })
        let screen = UIHostingController(rootView: ShareScreen(share: share))
        addChild(screen)
        screen.view.frame = view.bounds
        screen.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(screen.view)
        screen.didMove(toParent: self)
    }

    /// iOS has no promised way from a share sheet to its app; this one works where it does, and
    /// where it doesn't the person is told to open Glass.
    private func openApp() async -> Bool {
        var next: UIResponder? = self
        while let r = next {
            if let app = r as? UIApplication { return await app.open(Shared.sendURL, options: [:]) }
            next = r.next
        }
        return false
    }
}

@Observable
final class Share {
    enum State: Equatable {
        case choosing
        /// For this computer, by its id.
        case packing(String)
        /// It's with the app, which couldn't be opened from here.
        case left(String)
        case failed(String)
    }

    let cards = Board.read().cards
    let what: String
    let symbol: String
    private(set) var state = State.choosing

    @ObservationIgnored private let parts: [Part]
    @ObservationIgnored private let openApp: () async -> Bool
    @ObservationIgnored let close: (Bool) -> Void
    @ObservationIgnored private var work: Task<Void, Never>?

    init(_ providers: [NSItemProvider], openApp: @escaping () async -> Bool, close: @escaping (Bool) -> Void) {
        parts = providers.compactMap(Part.init)
        (what, symbol) = Part.words(parts.map(\.kind))
        self.openApp = openApp
        self.close = close
    }

    var nothing: Bool { parts.isEmpty }
    /// Nothing left to cancel.
    var over: Bool { if case .left = state { true } else { false } }

    func send(to card: Card) {
        guard state == .choosing else { return }
        state = .packing(card.id)
        work = Task {
            var parcel = Parcel(computer: card.id, name: card.name, what: what, symbol: symbol)
            do {
                var texts: [String] = []
                for part in parts {
                    try Task.checkCancellation()
                    switch part.kind {
                    case .link, .text: if let t = await part.text(), !t.isEmpty, !texts.contains(t) { texts.append(t) }
                    default: parcel.files.append(try await part.file(into: parcel))
                    }
                }
                if !texts.isEmpty { parcel.text = texts.joined(separator: "\n") }
                guard !parcel.empty else { throw CocoaError(.fileReadUnknown) }
                try Task.checkCancellation()
                try parcel.write()
            } catch {
                parcel.remove()
                if !Task.isCancelled { state = .failed((error as? CocoaError)?.code == .fileWriteOutOfSpace ? "There isn’t enough space on this device." : "It couldn’t be read from the other app.") }
                return
            }
            if await openApp() { close(true) } else { state = .left(card.name) }
        }
    }

    func cancel() {
        work?.cancel()
        close(false)
    }
}
