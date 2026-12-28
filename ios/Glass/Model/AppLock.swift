import LocalAuthentication
import SwiftUI
import UIKit

/// Glass itself behind Face ID, for those who want that (Settings). In a window of its own, over
/// whatever is open; it's also what the app switcher shows then.
@Observable
final class AppLock {
    static let shared = AppLock()
    static var on: Bool {
        get { UserDefaults.standard.bool(forKey: "appLock") }
        set { UserDefaults.standard.set(newValue, forKey: "appLock") }
    }

    /// Someone has to show who they are.
    private(set) var locked = on
    private(set) var asking = false
    @ObservationIgnored private var window: UIWindow?
    /// Asked by itself since it was last opened: turned down, it waits for a tap.
    @ObservationIgnored private var asked = false

    /// Turning it on or off takes the same yes.
    func turn(_ on: Bool) async -> Bool {
        guard await confirmed(on ? "Lock Glass" : "Stop locking Glass") else { return false }
        Self.on = on
        return true
    }

    func went(_ phase: ScenePhase) {
        guard Self.on || locked else { return cover(false) }
        switch phase {
        case .active:
            cover(locked)
            if locked, !asked {
                asked = true
                open()
            }
        case .background:
            (locked, asked) = (true, false)
            cover(true)
        default: cover(true)
        }
    }

    func open() {
        guard locked, !asking else { return }
        asking = true
        Task {
            let yes = await confirmed("Open Glass")
            asking = false
            if yes {
                locked = false
                cover(false)
            }
        }
    }

    private func confirmed(_ why: String) async -> Bool {
        let lock = LAContext()
        // No passcode any more: nothing to ask for, and no reason to keep them out.
        guard lock.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await lock.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why)) ?? false
    }

    private func cover(_ on: Bool) {
        guard on else {
            window?.isHidden = true
            window = nil
            return
        }
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.rootViewController = UIHostingController(rootView: LockedView(lock: self))
        w.isHidden = false
        window = w
    }
}
