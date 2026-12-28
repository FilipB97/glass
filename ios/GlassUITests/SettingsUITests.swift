import XCTest

/// Settings, from the list of computers.
final class SettingsUITests: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()

    override func setUp() async throws { continueAfterFailure = false }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = ProcessInfo.processInfo.environment["GLASS_SHOTS"] { try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "\(name).png")) }
    }

    /// What the App Store asks to be there.
    @MainActor func testHelpAndPrivacy() {
        app.launch()
        app.buttons["Settings"].firstMatch.tap()
        XCTAssert(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("settings")
        // Signed in: asked before anything is deleted. (Signed out, there's nothing to delete.)
        if app.buttons["Delete account…"].exists {
            app.buttons["Delete account…"].tap()
            XCTAssert(app.staticTexts["Delete your account?"].waitForExistence(timeout: 5))
            sleep(1)
            shoot("settings-delete")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.9)).tap()
        }
        let privacy = app.descendants(matching: .any)["Privacy policy"].firstMatch
        for _ in 0..<6 where !(privacy.exists && privacy.isHittable) { app.swipeUp() }
        XCTAssert(privacy.isHittable)
        XCTAssert(app.descendants(matching: .any)["Help and support"].firstMatch.exists)
        shoot("settings-about")
    }
}
