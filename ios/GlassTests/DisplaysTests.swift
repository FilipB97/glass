import Foundation
import Testing
import UIKit
@testable import Glass

private func stream(_ id: Int, _ x: Double, _ y: Double, _ w: Double, _ h: Double, scale: Double = 1) -> News.Stream {
    News.Stream(id: .number(id), width: w * scale, height: h * scale, x: x, y: y, pointsWidth: w, pointsHeight: h)
}

private func close(_ a: CGPoint?, _ x: CGFloat, _ y: CGFloat) -> Bool { a.map { $0.distance(CGPoint(x: x, y: y)) < 0.0001 } ?? false }

struct DeskTests {
    @Test func oneDisplayIsAllOfIt() {
        let d = Desk([stream(7, 500, 20, 1000, 500, scale: 2)])
        #expect(d.size == CGSize(width: 2000, height: 1000) && d.points == 1000 && d.spread == 1)
        #expect(close(d.find(CGPoint(x: 0.25, y: 0.75)).at, 0.25, 0.75))
        #expect(close(d.whole(CGPoint(x: 0.25, y: 0.75), on: 0), 0.25, 0.75))
        #expect(d.whole(.zero, on: 1) == nil)
    }

    /// A Retina display and a larger plain one, as large as they look over there.
    @Test func severalStandAsOnTheDesk() {
        let d = Desk([stream(1, 0, 0, 1000, 500, scale: 2), stream(2, 1000, -500, 1000, 1000)])
        #expect(d.size == CGSize(width: 2000, height: 1000) && d.points == 2000 && d.spread == 2)
        #expect(d.places[0] == CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5))
        for (stream, p) in [(0, CGPoint(x: 0.2, y: 0.9)), (1, CGPoint(x: 0.7, y: 0.1))] {
            let back = d.find(d.whole(p, on: stream)!)
            #expect(back.stream == stream && close(back.at, p.x, p.y))
        }
    }

    @Test func thePointerStopsWhereThereIsNoDisplay() {
        let d = Desk([stream(1, 0, 0, 1000, 500), stream(2, 1000, -500, 1000, 1000)])
        let above = d.find(CGPoint(x: 0.25, y: 0.4))
        #expect(above.stream == 0 && close(above.at, 0.5, 0))
        // And goes across where they touch.
        #expect(d.find(CGPoint(x: 0.501, y: 0.75)).stream == 1)
        #expect(d.find(CGPoint(x: 3, y: 3)).stream == 1)
    }

    @Test func olderComputersDontSayWhere() {
        let d = Desk([News.Stream(id: .number(0), width: 100, height: 50), News.Stream(id: .number(1), width: 300, height: 50)])
        #expect(d.size == CGSize(width: 400, height: 50) && d.points == 0)
        #expect(d.places[1].minX == 0.25)
        #expect(Desk([]).isEmpty && Desk([News.Stream(id: .number(0), width: 0, height: 0)]).isEmpty)
    }

    @Test func namesByWhereTheyStand() {
        func d(_ id: Int, _ x: Double, _ y: Double) -> News.Display { News.Display(id: .number(id), x: x, y: y) }
        #expect(displayNames([d(1, 1000, 0), d(2, 0, 0)]) == [.number(1): "Right Display", .number(2): "Left Display"])
        #expect(displayNames([d(1, 0, 0), d(2, 100, -900)]) == [.number(1): "Bottom Display", .number(2): "Top Display"])
        #expect(displayNames([d(1, 0, 0), d(2, 100, 0), d(3, 50, 0)])[.number(3)] == "Middle Display")
        #expect(displayNames([d(1, 0, 0), d(2, 1, 0), d(3, 2, 0), d(4, 3, 0)])[.number(4)] == "Display 4")
        #expect(displayNames([d(1, 0, 0)]) == [.number(1): "Display"])
    }
}

struct PictureOnScreenTests {
    @Test func inTheMiddleOfItsPlace() throws {
        let stream = try JSONDecoder().decode(News.Stream.self, from: Data(#"{"id":0,"width":640,"height":360,"x":0,"y":0,"pointsWidth":640,"pointsHeight":360}"#.utf8))
        #expect(Desk([stream]).fitted(in: CGRect(x: 0, y: 10, width: 1280, height: 1000)) == CGRect(x: 0, y: 150, width: 1280, height: 720))
        #expect(Desk().fitted(in: CGRect(x: 0, y: 0, width: 5, height: 5)).width == 5)
    }
}

@MainActor struct ScreenUseTests {
    final class Sent { var all: [String] = [] }
    private let sent = Sent()
    private let use: ScreenUse
    private let ids: Set<News.DisplayID> = [.number(1), .number(2)]
    private let ipad = CGSize(width: 2752, height: 2064)

    init() {
        use = ScreenUse { [sent] m in
            let data = try! JSONSerialization.data(withJSONObject: m, options: .sortedKeys)
            sent.all.append(String(decoding: data, as: UTF8.self))
        }
        use.room(ipad, scale: 2, showing: [.number(1)], displays: ids.union([.number(9)]))
        use.connected(answers: true)
    }

    @Test func aSecondDisplayFollowsThisScreenAndGoes() {
        use.use(.second, before: .display(.number(2)), displays: ids)
        #expect(sent.all == [#"{"hidpi":true,"size":[2752,2064],"t":"extend"}"#])
        use.extended(true)
        // The same size, or a look at another display: nothing to ask.
        use.room(ipad, scale: 2, showing: [.number(9)], displays: ids.union([.number(9)]))
        use.room(CGSize(width: 2064, height: 2752), scale: 2, showing: [.number(1)], displays: ids.union([.number(9)]))
        // Nor while it's one window that's shown.
        use.room(CGSize(width: 2064, height: 2752), scale: 2, showing: [.number(100)], displays: ids.union([.number(9)]))
        #expect(sent.all.count == 1)
        use.room(CGSize(width: 2064, height: 2752), scale: 2, showing: [.number(9)], displays: ids.union([.number(9)]))
        #expect(sent.all.last == #"{"hidpi":true,"size":[2064,2752],"t":"extend"}"#)
        use.use(.none, before: nil, displays: ids)
        #expect(sent.all.suffix(2) == [#"{"size":null,"t":"extend"}"#, #"{"id":2,"t":"selectDisplay"}"#])
    }

    @Test func onlyTheLatestAnswerCounts() {
        use.use(.second, before: .all, displays: ids)
        use.room(CGSize(width: 2064, height: 2752), scale: 2, showing: [.number(9)], displays: ids.union([.number(9)]))
        use.extended(false)
        #expect(use.kind == .second)
        use.extended(false)
        #expect(use.kind == .none)
    }

    @Test func askedAgainAfterABreakAndPutBackOnLeaving() {
        use.use(.fit(0.5), before: nil, displays: ids)
        #expect(sent.all == [#"{"size":[1376,1032],"t":"fit"}"#])
        use.disconnected(leaving: false)
        use.connected(answers: true)
        #expect(sent.all.count == 2 && sent.all[1] == sent.all[0])
        use.disconnected(leaving: true)
        #expect(sent.all.last == #"{"size":null,"t":"fit"}"# && use.kind == .none)
    }

    @Test func oneAtATime() {
        use.use(.fit(1), before: nil, displays: ids)
        use.use(.second, before: .window(.number(100)), displays: ids)
        use.use(.fit(1), before: nil, displays: ids)
        #expect(sent.all.map { $0.contains("null") } == [false, true, false, true, false])
    }

    @Test func whatFailedIsNotTriedAgain() {
        use.use(.fit(1), before: nil, displays: ids)
        use.failed("Something else")
        #expect(use.fits)
        use.failed("Couldn't fit this device: no")
        #expect(use.kind == .none)
        // An older host only has errors to say it with.
        use.connected(answers: false)
        use.use(.second, before: nil, displays: ids)
        use.failed("Couldn't add a display: no")
        #expect(use.kind == .none)
    }

    @Test func sizesAComputerCanMake() {
        #expect(ScreenUse.size(CGSize(width: 500, height: 1000), 1) == [640, 1280])
        #expect(ScreenUse.size(CGSize(width: 1206, height: 2268), 1) == [1208, 2268])
        #expect(ScreenUse.shares(ipad) == [1, 0.75, 0.5])
        #expect(ScreenUse.shares(CGSize(width: 1206, height: 2268)) == [1, 0.75])
        // Clear of a phone's camera, on both sides alike; all of a tablet.
        let clear = UIEdgeInsets(top: 60, left: 0, bottom: 30, right: 0)
        #expect(DisplayTools.area(CGSize(width: 400, height: 800), clear: clear, whole: false, scale: 3) == CGSize(width: 1200, height: 2040))
        #expect(DisplayTools.area(CGSize(width: 400, height: 800), clear: clear, whole: true, scale: 2) == CGSize(width: 800, height: 1600))
    }
}

/// Leaves what's remembered as it was.
@MainActor @Suite(.serialized) struct LowDataTests {
    private func with(_ run: (SessionModel, DisplayTools) -> Void) {
        let was = Store.lowData
        defer { Store.lowData = was }
        Store.lowData = .off
        let s = SessionModel(Opening(id: "low-data-test", name: "Test", target: Target(name: "Test", dns: "http://127.0.0.1:1")))
        run(s, s.tools.displays)
        Store.sharp(Target(name: "Test", dns: "http://127.0.0.1:1"), false)
    }

    @Test func sharpTextAndLowDataExcludeEachOther() {
        with { s, d in
            s.sharp = true
            d.lowData = .on
            #expect(!s.sharp && d.saving && d.density(3) == 3 * 0.6 && d.density(1) == 1)
            s.sharp = true
            #expect(d.lowData == .off && !d.saving && s.sharp && d.density(3) == 3)
        }
    }

    @Test func onlyOnANetworkThatAsksForIt() {
        with { s, d in
            d.lowData = .auto
            #expect(!d.saving)
            d.network(constrained: true)
            #expect(d.saving)
            // Asked for anyway: on this network only.
            s.sharp = true
            #expect(!d.saving && d.lowData == .auto)
            d.network(constrained: false)
            d.network(constrained: true)
            #expect(d.saving)
        }
    }
}

@MainActor struct WindowTests {
    @Test func byAppInFrontmostOrder() throws {
        let json = #"[{"id":1,"app":"Notes","bundle":"n","title":"A"},{"id":2,"app":"Mail","title":"B"},{"id":3,"app":"Notes","bundle":"n","title":"C","width":10,"height":20}]"#
        let apps = DisplayTools.apps(try JSONDecoder().decode([DisplayTools.Window].self, from: Data(json.utf8)))
        #expect(apps.map(\.name) == ["Notes", "Mail"] && apps[0].windows.map(\.title) == ["A", "C"])
    }

    @Test func iconsAndNumbers() {
        let dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        #expect(DisplayTools.icon("data:image/png;base64," + dot) != nil && DisplayTools.icon("nothing") == nil)
        #expect(DisplayTools.Numbers(codec: "avc1.64002a").format == "H.264" && DisplayTools.Numbers(codec: "hevc").format == "HEVC")
    }
}
