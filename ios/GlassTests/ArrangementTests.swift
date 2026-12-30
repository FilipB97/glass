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
    static let sideways = [Device("iPhone 14", 844, 390, 0, 47, 21, 47), Device("iPhone 17 Pro Max", 956, 440, 0, 62, 20, 62), Device("iPhone Duo, open", 951, 669, 12, 0, 20, 60)]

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

    /// The Duo's hinge crosses its long side: upright it bends like a laptop, on its side like a book.
    static let laptop = CGRect(x: 0, y: 463, width: 669, height: 24), book = CGRect(x: 463, y: 0, width: 24, height: 669)

    @Test func bentLikeALaptopNothingLiesAcrossTheFold() throws {
        let a = Arrangement.of(CGSize(width: 669, height: 951), edges: .init(top: 40, bottom: 24), aspect: 1.6, fold: Self.laptop)
        #expect(a.picture.maxY <= Self.laptop.minY)
        #expect(try #require(a.deck).minY >= Self.laptop.maxY)
        #expect(a.centre.maxY <= Self.laptop.minY)
    }

    @Test func bentLikeABookMessagesKeepToOneSide() {
        let a = Arrangement.of(CGSize(width: 951, height: 669), edges: .init(top: 12, bottom: 20, trailing: 60), aspect: 1.6, fold: Self.book, aside: true)
        #expect(a.picture == CGRect(x: 0, y: 0, width: 891, height: 669))
        #expect(a.centre.minX >= Self.book.maxX && a.centre.maxX <= 891)
    }

    // MARK: The strip at the Duo's side

    @Test(arguments: upright + sideways.dropLast()) func otherDevicesHaveNoStrip(d: Device) { #expect(d.edges.strip == nil) }

    @Test func closedTheControlsAreAsideAndTheTrackpadGetsTheirRoom() throws {
        let size = CGSize(width: 466, height: 678), edges = Arrangement.Edges(top: 12, bottom: 24, trailing: 60)
        #expect(edges.strip == .trailing)
        let a = Arrangement.of(size, edges: edges, aspect: 1.6, aside: true), deck = try #require(a.deck)
        #expect(a.header == nil && !a.buttons)
        #expect(a.picture.maxX <= 406 && deck.maxX <= 406)
        #expect(deck.height > 300)
    }

    @Test(arguments: [Arrangement.Edges.Side.leading, .trailing]) func thePictureIsClearOfTheStripUntilItsControlsAreAway(side: Arrangement.Edges.Side) {
        let size = CGSize(width: 951, height: 669)
        let edges = side == .leading ? Arrangement.Edges(leading: 60) : Arrangement.Edges(trailing: 60)
        #expect(edges.strip == side)
        #expect(Arrangement.of(size, edges: edges, aspect: 1.6, aside: true).picture == CGRect(x: side == .leading ? 60 : 0, y: 0, width: 891, height: 669))
        #expect(Arrangement.of(size, edges: edges, aspect: 1.6, aside: true, bare: true).picture == CGRect(origin: .zero, size: size))
    }

    @Test(arguments: [TerminalTools.Place.side, .below]) @MainActor func foldedTheTerminalHasAHalfOfItsOwn(place: TerminalTools.Place) throws {
        let open = Room(CGSize(width: 951, height: 669), .init(top: 12, bottom: 20, trailing: 60), Self.book, place, 0.3, raised: 0)
        #expect(open.beside && open.whole.width == Self.book.minX)
        #expect(try #require(open.dock) == CGRect(x: Self.book.maxX, y: 0, width: 891 - Self.book.maxX, height: 669))
        let stood = Room(CGSize(width: 669, height: 951), .init(top: 40, bottom: 24), Self.laptop, place, 0.3, raised: 0)
        #expect(!stood.beside && stood.whole.height == Self.laptop.minY)
        #expect(try #require(stood.dock) == CGRect(x: 0, y: Self.laptop.maxY, width: 669, height: 951 - Self.laptop.maxY))
    }

    @Test @MainActor func theTerminalLeavesTheStripToTheControls() throws {
        let trailing = Room(CGSize(width: 951, height: 669), .init(trailing: 60), nil, .side, 0.5, raised: 0)
        #expect(try #require(trailing.dock).maxX == 891 && trailing.whole.width == trailing.dock?.minX)
        let leading = Room(CGSize(width: 951, height: 669), .init(leading: 60), nil, .side, 0.5, raised: 0)
        #expect(try #require(leading.dock).maxX == 951 && leading.whole.width == leading.dock?.minX && leading.edges.leading == 60)
    }
}
