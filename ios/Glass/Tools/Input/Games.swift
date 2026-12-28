import GameController
import UIKit

/// A controller in the web's standard layout (`web/gamepad.js`): A, B, X, Y, LB, RB, LT, RT,
/// back, start, LS, RS, up, down, left, right, home; the sticks' x and y, down being more.
nonisolated struct PadState: Equatable, Sendable {
    var buttons = [Float](repeating: 0, count: 17)
    var axes = [Float](repeating: 0, count: 4)

    struct Change: Equatable, Sendable {
        /// 0 a button, 1 a stick, 2 here or gone.
        var kind: Int32
        var index: Int32
        var value: Float
    }

    /// Bigger than a resting stick's trembling; back at rest always counts.
    func changes(from last: PadState) -> [Change] {
        func differ(_ a: Float, _ b: Float, _ by: Float) -> Bool { a != b && (abs(a - b) > by || a == 0 || abs(a) == 1) }
        var out: [Change] = []
        for (i, v) in buttons.enumerated() where differ(v, last.buttons[i], 0.01) { out.append(Change(kind: 0, index: Int32(i), value: v)) }
        for (i, v) in axes.enumerated() where differ(v, last.axes[i], 0.012) { out.append(Change(kind: 1, index: Int32(i), value: v)) }
        return out
    }

    /// Takes over the ones that were sent: small steps add up until they count.
    mutating func took(_ all: [Change]) {
        for c in all where c.kind == 0 { buttons[Int(c.index)] = c.value }
        for c in all where c.kind == 1 { axes[Int(c.index)] = c.value }
    }
}

extension PadState {
    init(_ g: GCExtendedGamepad) {
        self.init()
        func v(_ b: GCControllerButtonInput?) -> Float { b?.value ?? 0 }
        buttons = [
            v(g.buttonA), v(g.buttonB), v(g.buttonX), v(g.buttonY), v(g.leftShoulder), v(g.rightShoulder), v(g.leftTrigger), v(g.rightTrigger),
            v(g.buttonOptions), v(g.buttonMenu), v(g.leftThumbstickButton), v(g.rightThumbstickButton),
            v(g.dpad.up), v(g.dpad.down), v(g.dpad.left), v(g.dpad.right), v(g.buttonHome),
        ]
        // GameController's y points up.
        axes = [g.leftThumbstick.xAxis.value, 0 - g.leftThumbstick.yAxis.value, g.rightThumbstick.xAxis.value, 0 - g.rightThumbstick.yAxis.value]
    }
}

/// This device's game controllers, for a computer that takes them. Nothing is asked for over and
/// over: each says when something on it changed.
final class Pads {
    private static let most = 4

    private let send: (_ pad: Int32, PadState.Change) -> Void
    private let met: (String) -> Void
    private var slots = [(pad: GCController, last: PadState)?](repeating: nil, count: most)
    private var greeted: Set<ObjectIdentifier> = []
    private(set) var on = false
    private var watching: [any NSObjectProtocol] = []

    /// `met`: one is used here for the first time.
    init(send: @escaping (Int32, PadState.Change) -> Void, met: @escaping (String) -> Void) {
        (self.send, self.met) = (send, met)
    }

    /// Connected to a computer, perhaps again: it knows of none.
    func start() {
        stop()
        on = true
        let center = NotificationCenter.default
        watching = [
            center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.look() } },
            center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.look() } },
        ]
        look()
    }

    /// `told`: the computer is still there to hear that they're gone.
    func stop(telling told: Bool = false) {
        on = false
        watching.forEach(NotificationCenter.default.removeObserver)
        watching = []
        for i in slots.indices { free(i, told) }
    }

    /// The app is away: what's held mustn't stay held over there.
    func rest() {
        for i in slots.indices { change(i, PadState()) }
    }

    /// And back: whatever is held now.
    func wake() {
        for i in slots.indices { if let g = slots[i]?.pad.extendedGamepad { change(i, PadState(g)) } }
    }

    private func look() {
        guard on else { return }
        let all = GCController.controllers().filter { $0.extendedGamepad != nil }
        for i in slots.indices { if let had = slots[i], !all.contains(where: { $0 === had.pad }) { free(i, true) } }
        for c in all where !slots.contains(where: { $0?.pad === c }) {
            guard let i = slots.firstIndex(where: { $0 == nil }), let g = c.extendedGamepad else { continue }
            slots[i] = (c, PadState())
            send(Int32(i), .init(kind: 2, index: 0, value: 1))
            system(g, waits: false)
            g.valueChangedHandler = { [weak self] g, _ in self?.change(i, PadState(g)) }
            change(i, PadState(g))
            if greeted.insert(ObjectIdentifier(c)).inserted { met(c.vendorName ?? "Controller") }
        }
    }

    private func free(_ i: Int, _ told: Bool) {
        guard let had = slots[i] else { return }
        slots[i] = nil
        if let g = had.pad.extendedGamepad {
            g.valueChangedHandler = nil
            system(g, waits: true)
        }
        if told { send(Int32(i), .init(kind: 2, index: 0, value: 0)) }
    }

    /// Menu and options are the game's, without waiting to see if iOS wants them. (Home stays iOS's.)
    private func system(_ g: GCExtendedGamepad, waits: Bool) {
        g.buttonMenu.preferredSystemGestureState = waits ? .enabled : .disabled
        g.buttonOptions?.preferredSystemGestureState = waits ? .enabled : .disabled
    }

    private func change(_ i: Int, _ now: PadState) {
        guard let last = slots[i]?.last else { return }
        let changes = now.changes(from: last)
        guard !changes.isEmpty else { return }
        slots[i]?.last.took(changes)
        for c in changes { send(Int32(i), c) }
    }
}

/// A mouse that's captured moves things rather than a pointer: games turn around with it. iPadOS
/// hides and holds the pointer (it only does in full screen), and the mouse says how far it went.
final class MouseCapture {
    private let moved: (CGFloat, CGFloat) -> Void
    private let button: (MouseButton, Bool) -> Void
    private let scrolled: (CGFloat, CGFloat) -> Void
    /// iPadOS took the pointer, or gave it back.
    private let changed: (Bool) -> Void
    private(set) var locked = false
    private var watching: [any NSObjectProtocol] = []

    /// How far one step of a wheel goes, in the computer's points.
    private static let step: CGFloat = 10

    static var possible: Bool { UIDevice.current.userInterfaceIdiom == .pad && GCMouse.current != nil }

    init(moved: @escaping (CGFloat, CGFloat) -> Void, button: @escaping (MouseButton, Bool) -> Void, scrolled: @escaping (CGFloat, CGFloat) -> Void, changed: @escaping (Bool) -> Void) {
        (self.moved, self.button, self.scrolled, self.changed) = (moved, button, scrolled, changed)
    }

    func want(_ on: Bool) {
        guard on != PointerLock.wanted else { return }
        PointerLock.wanted = on
        PointerLock.ask()
        if on {
            let center = NotificationCenter.default
            watching = [
                center.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.look() } },
                center.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.listen(true) } },
            ]
            listen(true)
            look()
        } else {
            watching.forEach(NotificationCenter.default.removeObserver)
            watching = []
            listen(false)
            set(false)
        }
    }

    private func look() { set(PointerLock.wanted && UIApplication.shared.scene?.pointerLockState?.isLocked == true) }

    private func set(_ on: Bool) {
        guard on != locked else { return }
        locked = on
        changed(on)
    }

    private func listen(_ on: Bool) {
        for m in GCMouse.mice() {
            guard let i = m.mouseInput else { continue }
            guard on else {
                i.mouseMovedHandler = nil
                i.scroll.valueChangedHandler = nil
                for b in [i.leftButton, i.rightButton, i.middleButton] { b?.pressedChangedHandler = nil }
                continue
            }
            // Its y points up.
            i.mouseMovedHandler = { [weak self] _, x, y in if let self, locked { moved(CGFloat(x), -CGFloat(y)) } }
            i.scroll.valueChangedHandler = { [weak self] _, x, y in if let self, locked { scrolled(CGFloat(x) * Self.step, -CGFloat(y) * Self.step) } }
            for (b, which) in [(i.leftButton, MouseButton.left), (i.rightButton, .right), (i.middleButton, .middle)] {
                b?.pressedChangedHandler = { [weak self] _, _, down in if let self, locked { button(which, down) } }
            }
        }
    }
}

/// iPadOS asks the view controller in front whether it wants the pointer held. SwiftUI's own
/// doesn't let an app answer, so the answer is put in its class.
enum PointerLock {
    static var wanted = false
    private static var taught: Set<ObjectIdentifier> = []

    static func ask() {
        guard var front = UIApplication.shared.window?.rootViewController else { return }
        teach(front)
        while let next = front.presentedViewController {
            front = next
            teach(front)
        }
    }

    private static func teach(_ c: UIViewController) {
        guard let kind = object_getClass(c) else { return }
        if taught.insert(ObjectIdentifier(kind)).inserted {
            let wants: @convention(block) (AnyObject) -> Bool = { _ in MainActor.assumeIsolated { wanted } }
            let child: @convention(block) (AnyObject) -> UIViewController? = { _ in nil }
            class_replaceMethod(kind, #selector(getter: UIViewController.prefersPointerLocked), imp_implementationWithBlock(wants), "B@:")
            class_replaceMethod(kind, #selector(getter: UIViewController.childViewControllerForPointerLock), imp_implementationWithBlock(child), "@@:")
        }
        c.setNeedsUpdateOfPrefersPointerLocked()
    }
}

extension SessionModel {
    func pad(_ pad: Int32, _ c: PadState.Change) { if canInput { glass_gamepad(id, pad, c.kind, c.index, c.value) } }
}
