import CoreGraphics
import Testing
@testable import Glass

nonisolated struct ArrangementTests {
    nonisolated struct Device: CustomTestStringConvertible, Sendable {
        var name: String
        var size: CGSize
        var edges: Arrangement.Edges
        var testDescription: String { name }
        init(_ name: String, _ w: CGFloat, _ h: CGFloat, _ top: CGFloat, _ leading: CGFloat, _ bottom: CGFloat, _ trailing: CGFloat) {
            self.name = name
            size = CGSize(width: w, height: h)
            edges = .init(top: top, leading: leading, bottom: bottom, trailing: trailing)
        }
    }
    static let upright = [
        Device("iPhone 14", 390, 844, 47, 0, 34, 0), Device("iPhone 17 Pro", 402, 874, 62, 0, 34, 0), Device("iPhone 17 Pro Max", 440, 956, 62, 0, 34, 0),
        Device("iPhone Duo, closed", 466, 678, 50, 0, 24, 0), Device("iPhone Duo, open", 669, 951, 40, 0, 24, 0), Device("iPad", 834, 1194, 24, 0, 20, 0),
    ]
    static let sideways = [Device("iPhone 14", 844, 390, 0, 47, 21, 47), Device("iPhone 17 Pro Max", 956, 440, 0, 62, 20, 62), Device("iPhone Duo, open", 951, 669, 24, 0, 24, 60)]

    @Test(arguments: upright) func uprightThereIsATrackpadUnderAWholePicture(d: Device) throws {
        let a = Arrangement.of(d.size, edges: d.edges, aspect: 1.6)
        let deck = try #require(a.deck)
        #expect(abs(a.picture.width / a.picture.height - 1.6) < 0.01)
        #expect(a.picture.minY >= d.edges.top)
        #expect(deck.minY > a.picture.maxY)
        #expect(deck.maxY <= d.size.height - d.edges.bottom + 0.01)
        #expect(deck.height >= Arrangement.leastDeck)
    }

    @Test(arguments: upright) func nothingIsUnderTheKeyboard(d: Device) {
        let keyboard = d.size.height * 0.42
        let a = Arrangement.of(d.size, edges: d.edges, aspect: 1.6, keyboard: keyboard)
        #expect(a.picture.maxY <= d.size.height - keyboard)
        #expect(a.picture.height > 100)
        if let deck = a.deck { #expect(deck.maxY <= d.size.height - keyboard && deck.height >= Arrangement.leastPad) }
        #expect(!a.buttons)
    }

    @Test(arguments: upright) func filledThePictureIsLargerAndTheTrackpadStays(d: Device) {
        let fit = Arrangement.of(d.size, edges: d.edges, aspect: 1.6), fill = Arrangement.of(d.size, edges: d.edges, aspect: 1.6, fill: true)
        #expect(fill.picture.height >= fit.picture.height)
        #expect((fill.deck?.height ?? 0) >= Arrangement.leastDeck - 0.01)
    }

    @Test(arguments: sideways) func sidewaysThePictureHasItAll(d: Device) {
        let a = Arrangement.of(d.size, edges: d.edges, aspect: 1.6)
        #expect(a.picture == CGRect(origin: .zero, size: d.size))
        #expect(a.deck == nil && a.header == nil)
    }

    @Test(arguments: upright + sideways) func onlyTheTrackpad(d: Device) throws {
        let deck = try #require(Arrangement.of(d.size, edges: d.edges, aspect: 1.6, padOnly: true).deck)
        #expect(deck.height > 200 && deck.maxY <= d.size.height - d.edges.bottom + 0.01)
    }

    @Test func bentLikeALaptopNothingLiesAcrossTheFold() throws {
        let fold = CGRect(x: 0, y: 322, width: 951, height: 24)
        let a = Arrangement.of(CGSize(width: 951, height: 669), edges: .init(top: 24, bottom: 24), aspect: 1.6, fold: fold)
        #expect(a.picture.maxY <= fold.minY)
        #expect(try #require(a.deck).minY >= fold.maxY)
        #expect(a.centre.maxY <= fold.minY)
    }

    @Test func bentLikeABookMessagesKeepToOneSide() {
        let fold = CGRect(x: 463, y: 0, width: 24, height: 669)
        let a = Arrangement.of(CGSize(width: 951, height: 669), edges: .init(top: 24, bottom: 24), aspect: 1.6, fold: fold)
        #expect(a.picture.width == 951)
        #expect(a.centre.minX >= fold.maxX)
    }
}
