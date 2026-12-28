import XCTest

extension XCUIApplication {
    /// Something in the session's menu, or one step further in it. With large text the menu is
    /// longer than the screen, and is scrolled.
    @MainActor func choose(_ item: String, in more: String? = nil) {
        if !buttons["More"].firstMatch.exists { buttons["Show the controls"].tap() }
        buttons["More"].firstMatch.tap()
        for name in [more, item].compactMap({ $0 }) {
            let line = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            _ = line.waitForExistence(timeout: 5)
            sleep(1)
            for _ in 0..<8 where !(line.exists && line.isHittable) {
                // (At the right on an iPad and sideways, where the menu is.)
                let x = frame.width > 600 ? 0.85 : 0.6
                // From well inside it: it can end above the middle, and a touch outside closes it.
                coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.33)).press(forDuration: 0.05, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.1)))
                sleep(1)
            }
            XCTAssert(line.exists, "\(name) isn't in the menu")
            line.tap()
        }
    }
}
