import CoreGraphics
import Testing
@testable import Glass

@MainActor private final class Recorder: Pointer {
    var done: [String] = []
    var scrolled: CGFloat = 0
    var flung = CGVector.zero
    func move(_ to: CGPoint) { if done.last != "move" { done.append("move") } }
    func press(_ b: MouseButton) { done.append("press \(b)") }
    func release(_ b: MouseButton) { done.append("release \(b)") }
    func scroll(_ by: CGVector) { scrolled += by.dy }
    var swiped: [Swipe] = []
    func swipe(_ to: Swipe) { swiped.append(to) }
    var gestures: [PadGesture] = []
    func gesture(_ g: PadGesture) { gestures.append(g) }
    func fling(_ speed: CGVector) { flung = speed }
    func viewChanged() {}
}

@MainActor struct GestureTests {
    private final class Clock {
        var now = 1.0
        var timers: [(id: Int, at: Double, what: () -> Void)] = []
        var next = 0
        func later(_ s: Double, _ what: @escaping () -> Void) -> () -> Void {
            next += 1
            let id = next
            timers.append((id, now + s, what))
            return { [unowned self] in timers.removeAll { $0.id == id } }
        }
        func pass(_ s: Double) {
            now += s
            for t in timers.filter({ $0.at <= now }).sorted(by: { $0.at < $1.at }) where timers.contains(where: { $0.id == t.id }) {
                timers.removeAll { $0.id == t.id }
                t.what()
            }
        }
    }

    private let out = Recorder()
    private let clock = Clock()
    private let view = Viewport()
    private let g: Gestures

    init() {
        view.fit(CGSize(width: 1000, height: 2000), video: CGSize(width: 1600, height: 1000))
        g = Gestures(view, out: out, later: clock.later)
    }

    private func f(_ at: (Int, Int)...) -> [CGPoint] { at.map { CGPoint(x: $0.0, y: $0.1) } }
    private func tap(_ x: Int, _ y: Int) {
        g.down(f((x, y)), clock.now)
        clock.pass(0.05)
        g.up([], clock.now)
    }

    @Test func trackpadTapClicksWhereThePointerIs() {
        tap(10, 10)
        #expect(out.done == ["move", "press left", "release left"])
        #expect(view.pointer.x == 0.5)
    }

    @Test func trackpadSlideOnlyMoves() {
        g.down(f((100, 100)), clock.now)
        clock.pass(0.016); g.move(f((150, 100)), clock.now)
        clock.pass(0.016); g.move(f((200, 100)), clock.now)
        clock.pass(0.6); g.up([], clock.now)
        #expect(out.done == ["move"])
        #expect(view.pointer.x > 0.55)
    }

    @Test func trackpadTapThenHoldAndSlideDrags() {
        tap(100, 100)
        out.done = []
        clock.pass(0.08)
        g.down(f((100, 100)), clock.now)
        clock.pass(0.016); g.move(f((130, 100)), clock.now)
        clock.pass(0.016); g.up([], clock.now)
        #expect(out.done == ["move", "press left", "move", "release left"])
    }

    @Test(arguments: [true, false]) func twoFingerTapIsARightClick(trackpad: Bool) {
        g.trackpad = trackpad
        g.down(f((400, 1000)), clock.now)
        clock.pass(0.02)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        clock.pass(0.06)
        g.up(f((400, 1000)), clock.now)
        g.up([], clock.now)
        #expect(out.done == ["move", "press right", "release right"])
    }

    @Test func twoFingersScrollAsFarAsTheyGo() {
        g.down(f((400, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        g.move(f((400, 980), (500, 980)), clock.now)
        g.move(f((400, 900), (500, 900)), clock.now)
        #expect(abs(out.scrolled - 100) < 0.01)
        clock.pass(0.2)
        g.up([], clock.now)
        #expect(out.done == ["move"])
        // They had stopped before they left.
        #expect(out.flung == .zero)
    }

    @Test func lettingGoWhileScrollingRollsOn() {
        g.down(f((400, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        for y in [980, 960, 940, 920] {
            clock.pass(0.01)
            g.move(f((400, y), (500, y)), clock.now)
        }
        g.up(f((400, 920)), clock.now)
        g.up([], clock.now)
        #expect(out.flung.dy > 1500 && out.flung.dy < 2100)
    }

    @Test func threeFingersSwipeOnceAndDoNothingElse() {
        g.down(f((400, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        clock.pass(0.03)
        g.down(f((400, 1000), (500, 1000), (600, 1000)), clock.now)
        for y in [980, 940, 900, 800] { g.move(f((400, y), (500, y), (600, y)), clock.now) }
        g.up(f((400, 800), (500, 800)), clock.now)
        g.up([], clock.now)
        #expect(out.swiped == [.up])
        #expect(out.done.isEmpty && out.scrolled == 0 && out.flung == .zero)
    }

    @Test func pinchZoomsAndBackSnaps() {
        g.down(f((450, 1000)), clock.now)
        g.down(f((450, 1000), (550, 1000)), clock.now)
        g.move(f((400, 1000), (600, 1000)), clock.now)
        #expect(abs(view.zoom - 2) < 0.01)
        g.move(f((449, 1000), (551, 1000)), clock.now)
        g.up([], clock.now)
        #expect(view.zoom == 1)
    }

    @Test func pinchingBesideThePictureZoomsAroundThePointer() {
        let pad = Gestures(view, out: out, beside: true, later: clock.later)
        view.pointer = CGPoint(x: 0.3, y: 0.4)
        let before = view.onScreen(view.pointer)
        pad.down(f((50, 50)), clock.now)
        pad.down(f((50, 50), (150, 50)), clock.now)
        pad.move(f((0, 50), (300, 50)), clock.now)
        #expect(view.zoom == 3)
        #expect(abs(view.onScreen(view.pointer).x - before.x) < 0.01)
    }

    // MARK: The trackpad under the picture, to a Mac

    private func pad() -> Gestures {
        let pad = Gestures(view, out: out, beside: true, later: clock.later)
        pad.passing = true
        return pad
    }
    private func tap(_ pad: Gestures, _ fingers: [CGPoint]) {
        for n in 1...fingers.count { pad.down(Array(fingers.prefix(n)), clock.now) }
        clock.pass(0.06)
        for n in (0..<fingers.count).reversed() { pad.up(Array(fingers.prefix(n)), clock.now) }
    }

    @Test func aPinchIsTheMacs() {
        let pad = pad()
        pad.down(f((100, 50)), clock.now)
        pad.down(f((100, 50), (200, 50)), clock.now)
        pad.move(f((90, 50), (210, 50)), clock.now)
        pad.move(f((60, 50), (240, 50)), clock.now)
        pad.up(f((60, 50)), clock.now)
        pad.up([], clock.now)
        #expect(view.zoom == 1)
        #expect(out.gestures == [.zoom(.began, 0), .zoom(.changed, 0.5), .zoom(.ended, 0)])
        #expect(out.done == ["move"])
    }

    @Test func turningTwoFingersTurns() {
        let pad = pad()
        pad.down(f((100, 100)), clock.now)
        pad.down(f((100, 100), (200, 100)), clock.now)
        // A quarter clockwise, around their middle.
        pad.move(f((107, 75), (193, 125)), clock.now)
        pad.move(f((150, 50), (150, 150)), clock.now)
        pad.up([], clock.now)
        #expect(out.gestures.first == .rotate(.began, 0) && out.gestures.last == .rotate(.ended, 0))
        guard case .rotate(.changed, let by) = out.gestures[1] else { return #expect(Bool(false)) }
        #expect(abs(by + 60) < 1)
    }

    @Test func twoFingersTapOnceForARightClickAndTwiceForSmartZoom() {
        let pad = pad()
        tap(pad, f((100, 50), (200, 50)))
        #expect(!out.done.contains("press right"))
        clock.pass(0.35)
        #expect(out.done == ["move", "press right", "release right"])
        out.done = []
        tap(pad, f((100, 50), (200, 50)))
        clock.pass(0.1)
        tap(pad, f((100, 50), (200, 50)))
        clock.pass(0.5)
        #expect(out.gestures == [.smartZoom])
        #expect(!out.done.contains("press right"))
    }

    @Test func threeFingersTapToLookUp() {
        let pad = pad()
        tap(pad, f((100, 50), (200, 50), (300, 50)))
        #expect(out.gestures == [.lookUp] && out.swiped.isEmpty)
    }

    @Test(arguments: [(true, PadGesture.apps), (false, .showDesktop)]) func fourFingersPinch(closing: Bool, means: PadGesture) {
        let pad = pad()
        let wide = f((50, 50), (350, 50), (50, 350), (350, 350)), close = f((150, 150), (250, 150), (150, 250), (250, 250))
        let (from, to) = closing ? (wide, close) : (close, wide)
        for n in 1...4 { pad.down(Array(from.prefix(n)), clock.now) }
        pad.move(to, clock.now)
        pad.up([], clock.now)
        #expect(out.gestures == [means] && out.swiped.isEmpty)
    }

    @Test func scrollingBeginsAndEndsAsOnATrackpad() {
        let pad = pad()
        pad.down(f((100, 300)), clock.now)
        pad.down(f((100, 300), (200, 300)), clock.now)
        pad.move(f((100, 250), (200, 250)), clock.now)
        clock.pass(0.2)
        pad.up([], clock.now)
        #expect(out.gestures == [.scroll(.began), .scroll(.ended)])
        #expect(abs(out.scrolled - 50) < 0.01)
        // Cut short, it ends too.
        pad.down(f((100, 300)), clock.now)
        pad.down(f((100, 300), (200, 300)), clock.now)
        pad.move(f((100, 250), (200, 250)), clock.now)
        pad.cancel()
        #expect(out.gestures.last == .scroll(.ended) && out.gestures.count == 4)
    }

    @Test func zoomedInTwoFingersScrollAndThreeMoveTheView() {
        g.trackpad = false
        let c = CGPoint(x: 500, y: 1000)
        view.pinch(3, from: c, to: c)
        let x = view.offset.x
        g.down(f((400, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        g.move(f((400, 900), (500, 900)), clock.now)
        #expect(abs(out.scrolled - 100) < 0.01)
        #expect(view.offset.x == x)
        g.up([], clock.now)
        g.down(f((400, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000), (600, 1000)), clock.now)
        g.move(f((460, 1000), (560, 1000), (660, 1000)), clock.now)
        #expect(abs(view.offset.x - x - 60) < 0.01)
        #expect(view.zoom == 3)
    }

    @Test func aSwipeWithUnsteadyFingersIsNoPinch() {
        g.down(f((400, 1000)), clock.now)
        g.down(f((400, 1000), (500, 1000)), clock.now)
        g.move(f((385, 900), (500, 900)), clock.now)
        #expect(abs(out.scrolled - 100) < 0.01)
        #expect(view.zoom == 1)
    }

    @Test func directTapClicksThereAndALongOneRightClicks() {
        g.trackpad = false
        tap(250, 1000)
        #expect(out.done == ["move", "press left", "release left"])
        #expect(abs(view.pointer.x - 0.25) < 0.001)
        out.done = []
        g.down(f((250, 1000)), clock.now)
        clock.pass(0.13); clock.pass(0.4)
        g.up([], clock.now)
        #expect(out.done == ["move", "press left", "release left", "press right", "release right"])
    }

    @Test func nothingStaysPressedWhenItsCutShort() {
        g.trackpad = false
        g.down(f((250, 1000)), clock.now)
        clock.pass(0.13)
        g.cancel()
        #expect(out.done.last == "release left")
    }
}

@MainActor struct ViewportTests {
    private let v = Viewport()

    @Test func followsTheTypingAboveTheKeyboard() {
        v.fit(CGSize(width: 400, height: 800), video: CGSize(width: 1600, height: 900))
        v.keyboard(covers: 400)
        v.pinch(4, from: .zero, to: .zero)
        for caret in [CGPoint(x: 0.95, y: 0.95), CGPoint(x: 0.05, y: 0.05), CGPoint(x: 0.5, y: 0.5)] {
            v.follow(caret)
            let at = v.onScreen(caret)
            #expect((0...400).contains(at.x) && (0...400).contains(at.y))
        }
    }
    init() { v.fit(CGSize(width: 1000, height: 2000), video: CGSize(width: 1600, height: 1000)) }

    @Test func fitsInTheMiddle() {
        #expect(v.fitted == CGRect(x: 0, y: 687.5, width: 1000, height: 625))
        #expect(abs(v.inPicture(CGPoint(x: 0, y: 1000)).y - 0.5) < 0.001)
    }

    @Test func zoomKeepsWhatsUnderTheFingers() {
        let p = CGPoint(x: 300, y: 1000)
        let at = v.inPicture(p)
        v.pinch(3, from: p, to: p)
        #expect(abs(v.inPicture(p).x - at.x) < 0.001)
        // And never shows past the edges.
        v.pinch(3, from: p, to: CGPoint(x: 5000, y: 1000))
        #expect(abs(v.onScreen(.zero).x) < 0.01)
    }

    @Test func movesUpForTheKeyboardAndBack() {
        v.pointer.y = 0.9
        v.keyboard(covers: 900)
        #expect(v.onScreen(CGPoint(x: 0, y: 1)).y <= 1100.5)
        v.keyboard(covers: 0)
        #expect(abs(v.onScreen(.zero).y - 687.5) < 0.01)
    }
}

struct EditTests {
    @Test func onlyWhatChanged() {
        #expect(edits("hel", "hello") == (0, "lo"))
        #expect(edits("teh", "the ") == (2, "he "))
        #expect(edits("a😀", "a") == (1, ""))
        #expect(edits("😀", "😁") == (1, "😁"))
        // Computers, too, take a family away at one press.
        #expect(edits("👨‍👩‍👧", "") == (1, ""))
    }
}
