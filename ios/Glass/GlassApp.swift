import SwiftUI

@main
struct GlassApp: App {
    @UIApplicationDelegateAdaptor(OutsideDelegate.self) private var outside
    @State private var home: HomeModel
    @Environment(\.scenePhase) private var phase

    init() {
        Native.start()
        Outbox.empty()
        Parcel.tidy()
        let home = HomeModel()
        _home = State(wrappedValue: home)
        LookAgain.look = { await Outside.lookAgain(home) }
        Bell.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            root
                .onOpenURL { url in
                    switch Shared.asked(url) {
                    case .open(let id): Wanted.shared.id = id
                    case .send: Mailman.shared.check(home)
                    case nil: Task { await home.open(url) }
                    }
                }
                .onChange(of: phase, initial: true) {
                    AppLock.shared.went(phase)
                    Outside.went(phase, home)
                    Bell.shared.went(phase)
                }
                .onChange(of: home.computers) { Bell.shared.know(home.computers) }
        }
        .backgroundTask(.appRefresh(Outside.look)) { await Outside.lookAgain(home) }
    }

    @ViewBuilder private var root: some View {
        #if DEBUG
        if let size = Debug.canvas {
            // The window is never smaller than its scene: a device of another size inside it.
            HomeScreen(home: home).safeAreaPadding(Debug.edges).frame(width: size.width, height: size.height).clipped().border(.gray).frame(maxWidth: .infinity, maxHeight: .infinity).background(.gray.opacity(0.3))
        } else {
            HomeScreen(home: home)
        }
        #else
        HomeScreen(home: home)
        #endif
    }
}
