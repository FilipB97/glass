import XCTest

/// Drawing, their own shortcuts and keys, and keyboard settings, against a test host.
final class InputUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        for calm in ["/test/caret", "/test/locked?on=false", "/test/pause?on=false"] { try await ask(calm, "POST") }
        try await ask("/test/input", "DELETE")
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES", "-GlassFreshKeys", "YES"] + more
        app.launch()
        XCTAssert(picture.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 15))
        sleep(1)
    }

    @MainActor private var picture: XCUIElement { app.descendants(matching: .any)["The computer’s screen"].firstMatch }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil) async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        if let body {
            r.httpBody = Data(body.utf8)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }

    private func done() async throws -> String {
        try await Task.sleep(for: .milliseconds(500))
        return try await ask("/test/input")
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let name = UIDevice.current.userInterfaceIdiom == .pad ? name + "-ipad" : name
        if let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "\(name).png"))
        }
        let kept = XCTAttachment(screenshot: shot)
        (kept.name, kept.lifetime) = (name, .keepAlways)
        add(kept)
    }

    /// Everything away again, for the next test.
    @MainActor private func leaveControlsOpen() {
        if app.buttons["Show the controls"].exists { app.buttons["Show the controls"].tap() }
    }

    @MainActor func testDrawingOnTheScreen() async throws {
        open()
        leaveControlsOpen()
        app.choose("Draw on the screen")
        XCTAssert(app.buttons["Green pen"].waitForExistence(timeout: 3))
        app.buttons["Green pen"].tap()
        let at = { (x: Double, y: Double) in self.picture.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
        at(0.3, 0.4).press(forDuration: 0.05, thenDragTo: at(0.6, 0.6))
        try await ask("/test/annotate", "POST", ##"{"id":"a","stream":0,"color":"#ffd60a","points":[[0.1,0.2],[0.5,0.3],[0.9,0.2]]}"##)
        XCTAssert(app.descendants(matching: .any)["2 drawn"].firstMatch.waitForExistence(timeout: 3))
        shoot("drawing")
        let sent = try await ask("/test/records?kind=annotate")
        XCTAssert(sent.contains("#32d74b"), sent)
        // Closer: two fingers don't draw, and what's drawn stays where it was.
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("drawing-sideways")
        XCTAssert(app.buttons["Clear"].isHittable && app.buttons["Done"].isHittable)
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        at(0.5, 0.5).press(forDuration: 0.01)
        picture.pinch(withScale: 2, velocity: 2)
        shoot("drawing-closer")
        app.buttons["Clear"].tap()
        let reached = try await done()
        XCTAssert(!reached.contains("down"), reached)
        app.buttons["Done"].tap()
        XCTAssert(app.buttons["Green pen"].waitForNonExistence(timeout: 3))
    }

    @MainActor func testAShortcutOfTheirOwn() async throws {
        open()
        leaveControlsOpen()
        app.buttons["Shortcuts"].tap()
        XCTAssert(app.buttons["Spotlight"].waitForExistence(timeout: 3))
        app.scrollViews.containing(.button, identifier: "Spotlight").firstMatch.swipeUp()
        app.buttons["Edit shortcuts"].tap()
        XCTAssert(app.buttons["Remove Spotlight"].waitForExistence(timeout: 3))
        sleep(1)
        shoot("shortcuts-edit")
        app.buttons["Remove Spotlight"].tap()
        app.buttons["New shortcut"].tap()
        let name = app.textFields["Name"]
        XCTAssert(name.waitForExistence(timeout: 3))
        name.tap()
        name.typeText("Inspect\n")
        app.switches["Command"].switches.firstMatch.tap()
        app.switches["Option"].switches.firstMatch.tap()
        app.collectionViews.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Key'")).firstMatch.tap()
        XCTAssert(app.buttons["I"].waitForExistence(timeout: 3))
        app.buttons["I"].tap()
        XCTAssert(name.waitForExistence(timeout: 3))
        sleep(1)
        shoot("shortcut")
        app.buttons["Save"].tap()
        XCTAssert(app.buttons["New shortcut"].waitForExistence(timeout: 3))
        sleep(1)
        app.navigationBars["Shortcuts"].buttons.firstMatch.tap()
        sleep(1)
        shoot("keyboard-settings")
        app.buttons["Done"].tap()
        XCTAssert(app.buttons["Inspect"].waitForExistence(timeout: 3))
        XCTAssert(!app.buttons["Spotlight"].exists)
        shoot("shortcuts-own")
        _ = try await ask("/test/input", "DELETE")
        app.buttons["Inspect"].tap()
        let keys = try await done()
        XCTAssert(keys.contains(#""keycode":58},{"t":"keydown","keycode":55},{"t":"keydown","keycode":34},{"t":"keyup","keycode":34}"#), keys)
        // As it was, for the other tests.
        app.buttons["Edit shortcuts"].tap()
        XCTAssert(app.buttons["New shortcut"].waitForExistence(timeout: 3))
        for _ in 0..<4 where !app.buttons["Add Spotlight"].isHittable { app.swipeUp() }
        app.buttons["Add Spotlight"].tap()
        for _ in 0..<4 where !app.buttons["Remove Inspect"].isHittable { app.swipeDown(velocity: .slow) }
        app.buttons["Edit Inspect"].tap()
        XCTAssert(app.navigationBars["Edit shortcut"].waitForExistence(timeout: 3))
        // Below the rest, on an iPad's smaller sheet.
        if !app.buttons["Delete shortcut"].exists { app.collectionViews.firstMatch.swipeUp() }
        XCTAssert(app.buttons["Delete shortcut"].waitForExistence(timeout: 3))
        app.buttons["Delete shortcut"].tap()
        XCTAssert(app.navigationBars["Shortcuts"].waitForExistence(timeout: 3))
        XCTAssert(!app.buttons["Remove Inspect"].exists)
    }

    @MainActor func testTheKeyRowAndARealKeyboard() async throws {
        open()
        leaveControlsOpen()
        app.buttons["Keyboard"].tap()
        if app.buttons["Continue"].waitForExistence(timeout: 2) { app.buttons["Continue"].tap() }
        XCTAssert(app.buttons["Escape"].waitForExistence(timeout: 5))
        for _ in 0..<8 where !app.buttons["Edit keys"].isHittable { app.buttons["Hide the keyboard"].coordinate(withNormalizedOffset: CGVector(dx: -1, dy: 0.5)).press(forDuration: 0.02, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0)).withOffset(CGVector(dx: 0, dy: app.buttons["Hide the keyboard"].frame.midY))) }
        app.buttons["Edit keys"].tap()
        XCTAssert(app.buttons["Remove Tab"].waitForExistence(timeout: 3))
        sleep(1)
        shoot("key-row-edit")
        app.buttons["Remove Tab"].tap()
        XCTAssert(app.buttons["Remove Tab"].waitForNonExistence(timeout: 3))
        app.navigationBars["Keys above the keyboard"].buttons.firstMatch.tap()
        XCTAssert(app.buttons["PC keyboard"].waitForExistence(timeout: 3))
        app.buttons["PC keyboard"].tap()
        sleep(1)
        shoot("keyboard-pc")
        app.buttons["Done"].tap()
        sleep(1)
        // The simulator sometimes types the letter alone, with no Control ever pressed.
        var keys = ""
        for _ in 0..<5 where !keys.contains(#"{"t":"keydown","keycode":55}"#) {
            _ = try await ask("/test/input", "DELETE")
            app.typeKey("c", modifierFlags: .control)
            keys = try await done()
        }
        XCTAssert(keys.contains(#"{"t":"keydown","keycode":55}"#) && !keys.contains(#""keycode":59"#), keys)
        // On an iPad the keyboard comes back by itself.
        if app.buttons["Keyboard"].exists { app.buttons["Keyboard"].tap() }
        XCTAssert(app.buttons["Escape"].waitForExistence(timeout: 5))
        // An iPad's own keyboard has one too, by its own name.
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Tab' AND identifier != 'tab'")).count, 0)
        app.buttons["Hide the keyboard"].tap()
        sleep(1)
        app.choose("Keyboard and shortcuts…", in: "Pointer and keyboard")
        XCTAssert(app.buttons["As they are"].waitForExistence(timeout: 3))
        app.buttons["As they are"].tap()
        app.buttons["Keys above the keyboard"].tap()
        XCTAssert(app.buttons["Remove Escape"].waitForExistence(timeout: 3))
        for _ in 0..<5 where !(app.buttons["Reset"].exists && app.buttons["Reset"].isHittable) { app.swipeUp() }
        app.buttons["Reset"].tap()
        sleep(1)
    }

    @MainActor func testKeyboardSettingsWithLargeText() async throws {
        open("-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL")
        leaveControlsOpen()
        app.choose("Keyboard and shortcuts…", in: "Pointer and keyboard")
        XCTAssert(app.buttons["As they are"].waitForExistence(timeout: 3))
        sleep(1)
        shoot("keyboard-large-text")
        app.collectionViews.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Shortcuts'")).firstMatch.tap()
        XCTAssert(app.buttons["New shortcut"].waitForExistence(timeout: 3))
        sleep(1)
        shoot("shortcuts-large-text")
        XCTAssert(app.buttons["Remove Mission Control"].isHittable)
    }
}
