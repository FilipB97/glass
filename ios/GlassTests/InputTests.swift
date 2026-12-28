import Foundation
import Testing
import UIKit
@testable import Glass

struct PenTests {
    @Test func tiltIsTowardRightAndDown() {
        #expect(PenState.tilt(.pi / 2, 1) == (0, 0))
        #expect(PenState.tilt(.pi / 4, 0) == (45, 0))
        #expect(PenState.tilt(.pi / 4, .pi / 2) == (0, 45))
        #expect(PenState.tilt(.pi / 4, .pi) == (-45, 0))
        #expect(PenState.tilt(0, 0) == (90, 0))
    }

    @Test func rollingGoesAround() {
        let s = PenState(eraser: false, pressure: 1.4, altitude: 1, azimuth: 0, roll: -.pi / 2)
        #expect(s.pressure == 1 && abs(s.twist - 270) < 0.01)
    }

    @Test func aHandIsntAFinger() {
        var palm = Palm()
        #expect(!palm.holds(60, 1))
        palm.pen(true, 2)
        #expect(palm.holds(10, 10))
        palm.pen(false, 10)
        #expect(palm.holds(10, 10.2))
        #expect(!palm.holds(10, 11) && palm.holds(60, 11))
        #expect(!palm.holds(60, 40))
    }

    @Test func doubleTapsDoAsTheyDoElsewhere() {
        #expect(PencilAct.of(.ignore, drawing: false, eraser: true) == .nothing)
        #expect(PencilAct.of(.runSystemShortcut, drawing: true, eraser: true) == .nothing)
        #expect(PencilAct.of(.switchEraser, drawing: false, eraser: true) == .turnAround)
        // A computer that doesn't know erasers.
        #expect(PencilAct.of(.switchEraser, drawing: false, eraser: false) == .undo)
        #expect(PencilAct.of(.showContextualPalette, drawing: false, eraser: true) == .undo)
        #expect(PencilAct.of(.switchEraser, drawing: true, eraser: true) == .lastColour)
    }
}

struct KeyMapTests {
    private typealias S = KeyMap.Stroke
    private func map(_ swap: KeyProfile.Swap = .none, standsIn: Bool = false, mac: Bool = true) -> KeyMap {
        var m = KeyMap()
        (m.profile, m.mac) = (KeyProfile(swap: swap, standsIn: standsIn), mac)
        return m
    }

    @Test func asTheyAre() {
        var m = map()
        #expect(m.press(Key.control) == [S(Key.control, true)])
        #expect(m.press(Key.tab) == [S(Key.tab, true)])
        #expect(m.release(Key.tab) == [S(Key.tab, false)])
        #expect(m.releaseAll() == [S(Key.control, false)])
        #expect(m.release(Key.control) == [])
    }

    @Test func aPCKeyboard() {
        var m = map(.control)
        #expect(m.press(Key.control) == [S(Key.command, true)])
        #expect(m.press(Key.rightCommand) == [S(Key.rightControl, true)])
        // Changed while it's held: what went down is what comes up.
        m.profile = KeyProfile()
        #expect(m.release(Key.control) == [S(Key.command, false)])
    }

    @Test func optionAndCommand() {
        var m = map(.option, mac: false)
        #expect(m.press(Key.command) == [S(Key.option, true)])
        #expect(m.press(Key.option) == [S(Key.command, true)])
    }

    @Test func controlStandsInForCommand() {
        var m = map(standsIn: true)
        _ = m.press(Key.control)
        #expect(m.press(Key.tab) == [S(Key.control, false), S(Key.command, true), S(Key.tab, true)])
        #expect(m.release(Key.tab) == [S(Key.tab, false)])
        // Again, still held: through the apps.
        #expect(m.press(Key.tab) == [S(Key.tab, true)])
        _ = m.release(Key.tab)
        #expect(m.release(Key.control) == [S(Key.command, false)])
        // Not for other keys, and not where ⌘ isn't what it is on a Mac.
        _ = m.press(Key.control)
        #expect(m.press(Key.letter("c")) == [S(Key.letter("c"), true)])
        var pc = map(standsIn: true, mac: false)
        _ = pc.press(Key.control)
        #expect(pc.press(Key.tab) == [S(Key.tab, true)])
    }
}

struct ArrangedTests {
    @Test func newOnesComeAtTheEnd() {
        let a = Arranged(shown: ["c", "gone", "a"], hidden: ["b"])
        let now = a.split(["a", "b", "c", "new"])
        #expect(now.shown == ["c", "a", "new"] && now.hidden == ["b"])
        #expect(Arranged().split(["a", "b"]).shown == ["a", "b"])
    }

    @Test func theirOwnAreAmongTheRest() throws {
        var set = ShortcutSet()
        set.own = [OwnShortcut(id: "1", name: "", keys: [Key.shift, Key.command, Key.digit(4)])]
        #expect(set.split("macos").shown.count == Shortcut.all("macos").count + 1)
        #expect(set.split("macos").shown.last?.name == "⇧⌘4")
        #expect(set.split("windows").shown.last?.written == "⇧ ⊞ 4")
        set.order = Arranged(shown: ["1"], hidden: ["Copy"])
        let kept = try JSONDecoder().decode(ShortcutSet.self, from: JSONEncoder().encode(set))
        #expect(kept.split("macos").shown.first?.own == "1")
        #expect(kept.split("macos").hidden.map(\.name) == ["Copy"])
    }

    @Test func modifiersComeFirst() {
        #expect(KeyNames.inOrder([Key.rightCommand, Key.control], Key.letter("q")) == [Key.control, Key.command, Key.letter("q")])
        #expect(Set(KeyNames.groups.flatMap(\.keys).map(\.key)).count == KeyNames.groups.flatMap(\.keys).count)
        #expect(RowKey.allCases.map(\.id) == Arranged().split(RowKey.allCases.map(\.id)).shown)
    }
}

struct PadTests {
    @Test func onlyChangesGo() {
        let rest = PadState()
        var a = rest
        a.buttons[0] = 1
        a.axes[1] = 0.5
        #expect(a.changes(from: rest) == [.init(kind: 0, index: 0, value: 1), .init(kind: 1, index: 1, value: 0.5)])
        #expect(a.changes(from: a).isEmpty)
        // Trembling isn't a change, going back to rest is, and slow steps count once they add up.
        var b = a
        b.axes[1] = 0.505
        #expect(b.changes(from: a).isEmpty)
        var sent = rest
        for i in 1...4 {
            var now = rest
            now.axes[0] = Float(i) * 0.005
            sent.took(now.changes(from: sent))
        }
        #expect(sent.axes[0] == 0.015)
        #expect(rest.changes(from: sent) == [.init(kind: 1, index: 0, value: 0)])
    }
}

struct StrokePartTests {
    @Test func asTheyCome() throws {
        let one = try JSONDecoder().decode(StrokePart.self, from: Data(##"{"t":"annotate","sender":7,"stroke":{"id":3,"stream":1,"color":"#ffffff","points":[[0.5,0.25],[1]]}}"##.utf8))
        #expect(one.sender == 7 && one.id == "3" && one.stream == 1 && one.points == [CGPoint(x: 0.5, y: 0.25)])
        #expect(throws: (any Error).self) { try JSONDecoder().decode(StrokePart.self, from: Data(#"{"sender":7,"stroke":null}"#.utf8)) }
    }
}

// MARK: - Against a real host (`ios/e2e.sh` starts one)

private final class Tip: UITouch {
    var at = CGPoint.zero
    var pushed: CGFloat = 0
    var kind = UITouch.TouchType.pencil
    var when = CACurrentMediaTime()
    override var type: UITouch.TouchType { kind }
    override var force: CGFloat { pushed }
    override var maximumPossibleForce: CGFloat { 4 }
    override var altitudeAngle: CGFloat { .pi / 4 }
    override var rollAngle: CGFloat { .pi / 2 }
    override var timestamp: TimeInterval { when }
    override var majorRadius: CGFloat { 10 }
    override func azimuthAngle(in view: UIView?) -> CGFloat { 0 }
    override func location(in view: UIView?) -> CGPoint { at }
    override func preciseLocation(in view: UIView?) -> CGPoint { at }

    init(_ x: CGFloat, _ y: CGFloat, _ pushed: CGFloat = 0, kind: UITouch.TouchType = .pencil) {
        super.init()
        (at, self.pushed, self.kind) = (CGPoint(x: x, y: y), pushed, kind)
    }
}

private final class Samples: UIEvent {
    var between: [UITouch] = []
    override func coalescedTouches(for touch: UITouch) -> [UITouch]? { between }
    override func predictedTouches(for touch: UITouch) -> [UITouch]? { [Tip(390, 190, 4)] }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["GLASS_HOST"] != nil), .serialized)
@MainActor struct PencilOnAComputerTests {
    private static let host = ProcessInfo.processInfo.environment["GLASS_HOST"] ?? ""

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET") async throws -> [[String: Any]] {
        var r = URLRequest(url: URL(string: "http://\(Self.host)\(path)")!)
        r.httpMethod = method
        let all = try? JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: r).0) as? [String: Any]
        return (all?["events"] ?? all?["records"]) as? [[String: Any]] ?? []
    }

    private func opened() async throws -> SessionModel {
        let target = Target(name: "Test", dns: "http://\(Self.host)", token: ProcessInfo.processInfo.environment["GLASS_TOKEN"])
        let session = SessionModel(Opening(id: "test", name: "Test", target: target))
        session.screen.frame = CGRect(x: 0, y: 0, width: 400, height: 250)
        session.screen.layoutIfNeeded()
        session.begin()
        for _ in 0..<100 where !(session.live && session.picture && session.screen.port.ready) { try await Task.sleep(for: .milliseconds(100)) }
        try #require(session.live && session.screen.port.ready)
        try await ask("/test/input", "DELETE")
        return session
    }

    @Test func aLineHasEverySampleAndNoneThatWasGuessed() async throws {
        let session = try await opened()
        defer { session.leave() }
        let screen = session.screen
        let palm = Tip(300, 200, kind: .direct)
        screen.touchesBegan([palm], with: nil)
        let tip = Tip(100, 100, 1)
        screen.touchesBegan([tip], with: nil)
        // The hand moves along, and does nothing.
        palm.at = CGPoint(x: 340, y: 220)
        screen.touchesMoved([palm], with: nil)
        let more = Samples()
        more.between = [Tip(110, 100, 2), Tip(120, 100, 3), Tip(130, 100, 4)]
        tip.at = CGPoint(x: 130, y: 100)
        screen.touchesMoved([tip], with: more)
        screen.touchesEnded([tip], with: nil)
        screen.touchesEnded([palm], with: nil)
        try await Task.sleep(for: .seconds(1))
        let done = try await ask("/test/input")
        let kinds = done.compactMap { $0["t"] as? String }
        #expect(kinds == ["pen", "move", "down", "pen", "move", "pen", "move", "pen", "move", "move", "pen", "up", "pen"])
        let pens = done.filter { $0["t"] as? String == "pen" }
        #expect(pens.compactMap { $0["pressure"] as? Double } == [0.25, 0.5, 0.75, 1, 0, 0])
        #expect(pens.first?["tiltX"] as? Int == 45 && pens.first?["twist"] as? Double == 90)
        #expect(pens.compactMap { $0["near"] as? Bool } == [true, true, true, true, true, false])
    }

    @Test func theEraser() async throws {
        let session = try await opened()
        defer { session.leave() }
        #expect(session.tools.welcome.has("pen_eraser"))
        session.tools.input.pencil(.switchEraser)
        #expect(session.tools.input.erasing)
        let tip = Tip(100, 100, 1)
        session.screen.touchesBegan([tip], with: nil)
        // Turned back in the middle of a line: from the next one on.
        session.tools.input.pencil(.switchEraser)
        session.screen.touchesEnded([tip], with: nil)
        session.tools.input.pencil(.showContextualPalette)
        try await Task.sleep(for: .seconds(1))
        let done = try await ask("/test/input")
        #expect(done.filter { $0["t"] as? String == "pen" && $0["near"] as? Bool == true }.allSatisfy { $0["eraser"] as? Bool == true })
        #expect(done.compactMap { $0["keycode"] as? Int } == [55, 6, 6, 55])
    }

    @Test func drawingOnIt() async throws {
        let session = try await opened()
        defer { session.leave() }
        session.tools.input.draw(true)
        let ink = session.screen.ink
        let tip = Tip(100, 100, 1)
        ink.touchesBegan([tip], with: nil)
        let more = Samples()
        more.between = [Tip(150, 100, 1), Tip(200, 125, 1)]
        tip.at = CGPoint(x: 200, y: 125)
        ink.touchesMoved([tip], with: more)
        ink.touchesEnded([tip], with: nil)
        try await Task.sleep(for: .seconds(1))
        let sent = try await ask("/test/records?kind=annotate").filter { ($0["id"] as? String)?.hasPrefix("\(session.tools.welcome.session)-") == true }
        let points = sent.flatMap { $0["points"] as? [[Double]] ?? [] }
        #expect(points.count == 4 && points.allSatisfy { $0[0] < 0.6 })
        #expect(try await ask("/test/input").isEmpty)
        #expect(ink.layer.sublayers?.count == 1)
        session.tools.input.clear()
        #expect(ink.layer.sublayers?.isEmpty != false)
    }

    @Test func eachDisplayHasItsOwnLines() async throws {
        let session = try await opened()
        defer { session.leave() }
        let screen = session.screen, ink = screen.ink
        func display(_ id: Int, _ x: Double) -> News.Stream { News.Stream(id: .number(id), width: 800, height: 500, x: x, y: 0, pointsWidth: 800, pointsHeight: 500) }
        // Two beside each other: 400 by 125 in the middle of the view.
        screen.show(Desk([display(71, 0), display(72, 800)]))
        session.tools.input.draw(true)
        let tip = Tip(300, 125, 1)
        ink.touchesBegan([tip], with: nil)
        // Off to the first one: the line stops at the edge of the second, where it began.
        tip.at = CGPoint(x: 100, y: 125)
        ink.touchesMoved([tip], with: nil)
        ink.touchesEnded([tip], with: nil)
        try await Task.sleep(for: .seconds(1))
        let sent = try await ask("/test/records?kind=annotate").filter { ($0["id"] as? String)?.hasPrefix("\(session.tools.welcome.session)-") == true }
        #expect(!sent.isEmpty && sent.allSatisfy { $0["stream"] as? Int == 1 })
        let points = sent.flatMap { $0["points"] as? [[Double]] ?? [] }
        #expect(points.first == [0.5, 0.5] && points.last == [0, 0.5])
        // Theirs, on the second. It's nowhere while only the first is shown, and comes back with it.
        let theirs = try JSONDecoder().decode(StrokePart.self, from: Data(##"{"sender":5,"stroke":{"id":"a","stream":1,"color":"#ffffff","points":[[0,0.5],[1,0.5]]}}"##.utf8))
        session.tools.input.clear()
        ink.got(theirs)
        let line = try #require(ink.layer.sublayers?.first as? CAShapeLayer)
        let second = try #require(line.path).boundingBox
        #expect(abs(second.minX - 200) < 1 && second.width > 199)
        screen.show(Desk([display(71, 0)]))
        #expect(line.path?.isEmpty != false)
        screen.show(Desk([display(72, 0)]))
        let alone = try #require(line.path).boundingBox
        #expect(abs(alone.width - 400) < 1)
        // And a pencil points at the display it's over.
        session.tools.input.draw(false)
        screen.show(Desk([display(71, 0), display(72, 800)]))
        try await ask("/test/input", "DELETE")
        let point = Tip(300, 125, 1)
        screen.touchesBegan([point], with: nil)
        screen.touchesEnded([point], with: nil)
        try await Task.sleep(for: .seconds(1))
        let moves = try await ask("/test/input").filter { $0["t"] as? String == "move" }
        #expect(!moves.isEmpty && moves.allSatisfy { $0["stream"] as? Int == 1 && $0["x"] as? Double == 0.5 })
    }

    @Test func controllersAndACapturedMouse() async throws {
        let session = try await opened()
        defer { session.leave() }
        session.pad(1, .init(kind: 2, index: 0, value: 1))
        session.pad(1, .init(kind: 0, index: 3, value: 1))
        session.pointer(4, 0, 12, -3)
        try await Task.sleep(for: .seconds(1))
        let done = try await ask("/test/input")
        let pads = done.filter { $0["t"] as? String == "gamepad" }
        #expect(pads.compactMap { $0["kind"] as? Int } == [2, 0] && pads.allSatisfy { $0["pad"] as? Int == 1 })
        #expect(done.contains { $0["t"] as? String == "moveBy" && $0["dx"] as? Double == 12 && $0["dy"] as? Double == -3 })
    }
}
