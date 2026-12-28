import XCTest

extension XCUIApplication {
    /// The session's panel, all of it: it opens partway on an upright iPhone.
    @MainActor func more() {
        if !buttons["More"].firstMatch.exists { buttons["Show the controls"].tap() }
        buttons["More"].firstMatch.tap()
        XCTAssert(buttons["Displays"].waitForExistence(timeout: 5))
        sleep(1)
    }

    /// Something in it, scrolled to if need be.
    @MainActor func choose(_ item: String) {
        more()
        let line = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        // (At the right on an iPad and sideways.)
        let x = frame.width > 600 ? 0.8 : 0.5
        for _ in 0..<10 where !(line.exists && line.isHittable) {
            coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.7)).press(forDuration: 0.05, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.35)))
            sleep(1)
        }
        XCTAssert(line.exists, "\(item) isn't in the panel")
        line.tap()
    }
}
