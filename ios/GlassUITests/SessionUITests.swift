import XCTest

/// Drives the app against a test host (`glass --test`), and asks the host what reached it.
/// Run with `ios/e2e.sh`, which starts one.

final class SessionUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        _ = try await ask("/test/input", "DELETE")
        // No text field, no lock, moving: whatever a test before this one left.
        for calm in ["/test/caret", "/test/locked?on=false", "/test/pause?on=false"] { try await ask(calm, "POST") }
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES"] + more
        app.launch()
        XCTAssert(picture.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 15))
        sleep(1)
    }

    @MainActor private var picture: XCUIElement { app.descendants(matching: .any)["The computer’s screen"].firstMatch }
    @MainActor private var pad: XCUIElement { app.descendants(matching: .any)["Trackpad"].firstMatch }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        r.httpBody = body.map { Data($0.utf8) }
        return try await URLSession.shared.data(for: r).0
    }

    /// Everything done to the computer, as the host wrote it down.
    private func done() async throws -> String {
        try await Task.sleep(for: .milliseconds(500))
        return String(decoding: try await ask("/test/input"), as: UTF8.self)
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] { try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "\(name).png")) }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    @MainActor func testTheTrackpadClicksScrollsAndZooms() async throws {
        open()
        shoot("session")
        pad.tap()
        let clicked = try await done()
        XCTAssert(clicked.contains(#""t":"down","button":0"#) && clicked.contains(#""t":"up","button":0"#), clicked)
        pad.tap(withNumberOfTaps: 1, numberOfTouches: 2)
        let right = try await done()
        XCTAssert(right.contains(#""t":"down","button":2"#), right)
        _ = try await ask("/test/input", "DELETE")
        pad.swipeLeft(velocity: .slow)
        let moved = try await done()
        XCTAssert(moved.contains(#""t":"move""#) && !moved.contains("down"), moved)
        _ = try await ask("/test/input", "DELETE")
        pad.pinch(withScale: 2.5, velocity: 3)
        let pinched = try await done()
        // To a Mac, the trackpad's pinches are its own.
        XCTAssert(pinched.contains(#""t":"gesture""#), pinched)
        XCTAssert(!app.buttons["Fit"].exists)
        pad.rotate(1, withVelocity: 1)
        let turned = try await done()
        XCTAssert(turned.contains(#""kind":1"#), turned)
        picture.pinch(withScale: 2.5, velocity: 3)
        shoot("zoomed")
        XCTAssert(app.buttons["Fit"].waitForExistence(timeout: 2))
        app.buttons["Fit"].tap()
        XCTAssert(app.buttons["Fill"].waitForExistence(timeout: 2))
        app.buttons["Fill"].tap()
        sleep(1)
        shoot("filled")
    }

    @MainActor func testTyping() async throws {
        open()
        app.buttons["Keyboard"].tap()
        XCTAssert(app.buttons["Escape"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("keyboard")
        app.typeText("hello")
        app.buttons["Escape"].tap()
        app.buttons["Command"].tap()
        shoot("held")
        app.typeText("c")
        let typed = try await done()
        for letter in "hello" { XCTAssert(typed.contains(#""text":"\#(letter)""#), typed) }
        // Escape, then the C with Command held around it.
        XCTAssert(typed.contains(#""keycode":53"#), typed)
        XCTAssert(typed.contains(#"{"t":"keydown","keycode":55},{"t":"keydown","keycode":8},{"t":"keyup","keycode":8},{"t":"keyup","keycode":55}"#), typed)
        app.buttons["Hide the keyboard"].tap()
        XCTAssert(pad.waitForExistence(timeout: 3))
    }

    @MainActor private func exact(_ yes: Bool) -> Bool {
        let shown = app.descendants(matching: .any).matching(NSPredicate(format: "value == 'Exact'")).firstMatch
        return yes ? shown.waitForExistence(timeout: 10) : shown.waitForNonExistence(timeout: 10)
    }

    @MainActor func testSharpText() async throws {
        open()
        app.buttons["More"].tap()
        sleep(1)
        // (On already, if a test before this one stopped halfway.)
        if !app.buttons["Sharp text"].isSelected { app.buttons["Sharp text"].tap() }
        XCTAssert(app.buttons["Sharp text"].isSelected)
        shoot("menu-sharp")
        // Away with it, by the picture that's left above it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.15)).tap()
        sleep(2)
        let on = String(decoding: try await ask("/test/records?kind=sharp"), as: UTF8.self)
        XCTAssert(on.contains(#""on":true"#), on)
        // A still screen's exact picture, until it moves.
        try await ask("/test/pause?on=true", "POST")
        XCTAssert(exact(true))
        shoot("sharp")
        try await ask("/test/pause?on=false", "POST")
        XCTAssert(exact(false))
        // Remembered.
        open()
        app.buttons["More"].tap()
        sleep(1)
        XCTAssertEqual(app.buttons["Sharp text"].isSelected, true)
        app.buttons["Sharp text"].tap()
    }

    @MainActor func testThePictureFollowsTheTyping() async throws {
        try await ask("/test/caret?x=0.9&y=0.9", "POST")
        open()
        app.buttons["Keyboard"].tap()
        XCTAssert(app.buttons["Escape"].waitForExistence(timeout: 5))
        sleep(1)
        app.typeText("a")
        sleep(1)
        shoot("typing-corner")
        try await ask("/test/caret?x=0.1&y=0.1", "POST")
        app.typeText("b")
        sleep(1)
        shoot("typing-other-corner")
        // The keyboard's own welcome, the first time on a new simulator.
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap() }
        app.buttons["Hide the keyboard"].tap()
        XCTAssert(app.buttons["Fill"].waitForExistence(timeout: 3))
    }

    @MainActor func testShortcutsMenuAndLeaving() async throws {
        open()
        app.buttons["Shortcuts"].tap()
        XCTAssert(app.buttons["Spotlight"].waitForExistence(timeout: 3))
        shoot("shortcuts")
        app.buttons["Spotlight"].tap()
        let keys = try await done()
        XCTAssert(keys.contains("49"), keys)
        app.buttons["More"].tap()
        sleep(1)
        shoot("menu")
        app.buttons["Messages"].swipeUp()
        sleep(1)
        shoot("menu-all")
        let how = app.buttons["How it works"]
        for _ in 0..<3 where !how.isHittable {
            app.buttons["Sound"].swipeUp()
            sleep(1)
        }
        how.tap()
        XCTAssert(app.buttons["Got it"].waitForExistence(timeout: 3))
        shoot("lesson")
        app.buttons["Got it"].tap()
        try await ask("/test/clipboard", "POST", "from over there")
        sleep(1)
        shoot("toast")
        app.buttons["Disconnect"].firstMatch.tap()
        XCTAssert(app.staticTexts["Computers"].waitForExistence(timeout: 5))
        sleep(2)
        shoot("home")
    }

    @MainActor func testMoreWithLargeTextAndSideways() async throws {
        open("-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL")
        app.more()
        shoot("more-large")
        app.buttons["Messages"].swipeUp()
        sleep(1)
        shoot("more-large-further")
        open()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        sleep(2)
        app.more()
        shoot("more-sideways")
        app.buttons["Messages"].tap()
        XCTAssert(app.navigationBars["Messages"].waitForExistence(timeout: 5))
    }

    @MainActor func testUnlockingWithThisDevice() async throws {
        try await ask("/test/password?is=secret", "POST")
        try await ask("/test/locked?on=false", "POST")
        open("-GlassTrusting", "YES")
        app.choose("Unlock with")
        let field = app.secureTextFields["Mac password"]
        XCTAssert(field.waitForExistence(timeout: 5))
        sleep(1)
        shoot("unlock-setup")
        field.typeText("wrong\n")
        XCTAssert(app.staticTexts["That isn’t its password."].waitForExistence(timeout: 5))
        field.typeText("secret\n")
        XCTAssert(field.waitForNonExistence(timeout: 10))
        try await ask("/test/locked?on=true", "POST")
        let unlock = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Unlock with'")).firstMatch
        XCTAssert(unlock.waitForExistence(timeout: 10))
        shoot("locked")
        unlock.tap()
        XCTAssert(unlock.waitForNonExistence(timeout: 10))
        let opened = String(decoding: try await ask("/test/records?kind=unlock"), as: UTF8.self)
        XCTAssert(opened.contains("password"), opened)
    }

    @MainActor func testSideways() async throws {
        open()
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("sideways")
        // Out of the way at first where they'd cover the picture, as on an iPad.
        if app.buttons["Show the controls"].exists { app.buttons["Show the controls"].tap() }
        app.buttons["Keyboard"].tap()
        // The keyboard's own welcome, the first time on a new simulator.
        if app.buttons["Continue"].waitForExistence(timeout: 2) { app.buttons["Continue"].tap() }
        sleep(1)
        shoot("sideways-keyboard")
        app.buttons["Hide the keyboard"].tap()
        sleep(1)
        if app.buttons["Show the controls"].exists { app.buttons["Show the controls"].tap() }
        app.buttons["Shortcuts"].tap()
        sleep(1)
        shoot("sideways-shortcuts")
        XCUIDevice.shared.orientation = .portrait
    }
}
