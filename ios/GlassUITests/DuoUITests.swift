import XCTest

/// An iPhone Duo's sizes, edges and fold, on whichever simulator there is (see `Debug`).
final class DuoUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()

    override func setUp() async throws {
        try XCTSkipIf((environment["GLASS_HOST"] ?? "").isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", environment["GLASS_HOST"] ?? "", "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES"] + more
        app.launch()
        XCTAssert(app.descendants(matching: .any)["The computer’s screen"].firstMatch.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 15))
        sleep(1)
    }

    /// Sizes larger than this device's own can't be shown on it.
    @MainActor private func needsRoom() throws {
        app.launch()
        try XCTSkipIf(min(app.frame.width, app.frame.height) < 960, "Needs a 13-inch iPad's screen")
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] { try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "duo-\(name).png")) }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    @MainActor func testTheControlsInTheStrip() throws {
        open("-GlassEdges", "0,0,0,60")
        try XCTSkipIf(app.frame.width > 500, "Upright phones")
        let pad = app.descendants(matching: .any)["Trackpad"].firstMatch
        for name in ["Keyboard", "Shortcuts", "Paste", "Fill", "More"] {
            XCTAssertEqual(app.buttons.matching(identifier: name).count, 1, name)
            XCTAssert(app.buttons[name].isHittable, name)
            XCTAssertGreaterThanOrEqual(app.buttons[name].frame.minX, pad.frame.maxX, name)
        }
        app.buttons["Shortcuts"].tap()
        XCTAssert(app.buttons["Edit shortcuts"].waitForExistence(timeout: 3))
        shoot("strip-shortcuts")
        app.buttons["Shortcuts"].tap()
        app.buttons["Keyboard"].tap()
        XCTAssert(app.buttons["Escape"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("strip-keyboard")
        XCTAssert(app.buttons["More"].isHittable && app.buttons["Disconnect"].isHittable)
        app.buttons["Hide the keyboard"].tap()
        sleep(1)
        app.choose("Trackpad only")
        XCTAssert(app.buttons["Show screen"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("strip-trackpad")
        app.buttons["Show screen"].tap()
        XCTAssert(app.buttons["Fill"].waitForExistence(timeout: 5))
    }

    @MainActor func testOpenAndFolded() throws {
        try needsRoom()
        let whole = ["-GlassCanvas", "951x669", "-GlassEdges", "12,0,20,60"]
        open(whole[0], whole[1], whole[2], whole[3])
        app.buttons["Shortcuts"].tap()
        XCTAssert(app.buttons["Edit shortcuts"].waitForExistence(timeout: 3))
        shoot("open-shortcuts")
        app.buttons["Hide the controls"].tap()
        XCTAssert(app.buttons["Show the controls"].waitForExistence(timeout: 3))
        shoot("open-bare")
        app.buttons["Show the controls"].tap()
        app.more()
        shoot("open-more")
        open(whole[0], whole[1], whole[2], whole[3], "-GlassFold", "vertical", "-terminal.place", "side")
        app.choose("Terminal")
        XCTAssert(app.buttons["Hide the terminal"].waitForExistence(timeout: 8))
        sleep(2)
        shoot("book-terminal")
        XCTAssert(app.buttons["More"].isHittable)
        app.buttons["Hide the terminal"].tap()
        open("-GlassCanvas", "669x951", "-GlassEdges", "40,0,24,0", "-GlassFold", "horizontal", "-terminal.place", "side")
        app.choose("Terminal")
        XCTAssert(app.buttons["Hide the terminal"].waitForExistence(timeout: 8))
        sleep(2)
        shoot("laptop-terminal")
        app.buttons["Hide the terminal"].tap()
    }
}
