import XCTest

/// Displays, windows and this screen as one, against a test host (`ios/e2e.sh`).
final class DisplaysUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        try await ask("/test/input", "DELETE")
        for calm in ["/test/caret", "/test/locked?on=false", "/test/pause?on=false"] { try await ask(calm, "POST") }
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES", "-lowData", "off", "-numbers", "NO"] + more
        app.launch()
        XCTAssert(picture.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["More"].firstMatch.waitForExistence(timeout: 15) || app.buttons["Show the controls"].exists)
        sleep(1)
    }

    @MainActor private var picture: XCUIElement { app.descendants(matching: .any)["The computer’s screen"].firstMatch }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET") async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let name = UIDevice.current.userInterfaceIdiom == .pad ? name + "-ipad" : name
        if let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "\(name).png"))
        }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    @MainActor private func sheet() {
        if !app.buttons["More"].firstMatch.exists { app.buttons["Show the controls"].firstMatch.tap() }
        app.buttons["More"].firstMatch.tap()
        sleep(1)
        app.buttons["Displays and windows…"].tap()
        XCTAssert(app.navigationBars["Displays"].waitForExistence(timeout: 5))
        sleep(3)
    }

    /// Scrolls to a row, and gives it. In short steps: rows that went by are gone.
    @MainActor private func row(_ e: XCUIElement) -> XCUIElement {
        for _ in 0..<12 where !(e.exists && e.isHittable) { scroll(-160) }
        // Not under the bar, where a tap doesn't reach it.
        let bar = app.navigationBars["Displays"]
        for _ in 0..<4 where bar.exists && e.exists && e.frame.minY < bar.frame.maxY + 8 { scroll(100) }
        return e
    }

    @MainActor private func scroll(_ by: CGFloat) {
        let middle = app.collectionViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: by)), withVelocity: .default, thenHoldForDuration: 0.1)
    }

    @MainActor private func flip(_ name: String) {
        let s = row(app.switches[name].firstMatch)
        let was = s.value as? String
        s.switches.firstMatch.exists ? s.switches.firstMatch.tap() : s.tap()
        sleep(1)
        XCTAssertNotEqual(app.switches[name].firstMatch.value as? String, was)
    }

    @MainActor func testAllDisplaysAtOnceAndEach() async throws {
        open()
        sheet()
        shoot("displays")
        app.buttons["All Displays"].tap()
        sleep(3)
        shoot("all-displays")
        // The left and right of the picture are different displays, each with its own 0 to 1.
        for (x, stream) in [(0.25, 0), (0.75, 1)] {
            try await ask("/test/input", "DELETE")
            picture.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
            sleep(1)
            let done = try await ask("/test/input")
            if !UserDefaults.standard.bool(forKey: "trackpad"), done.contains("\"stream\":\(stream)") { continue }
            // As a trackpad, the pointer goes there step by step.
            for _ in 0..<8 { stream == 1 ? picture.swipeRight() : picture.swipeLeft() }
            sleep(1)
            let moved = try await ask("/test/input")
            XCTAssert(moved.contains("\"stream\":\(stream)"), moved)
        }
        // Back from the edge, to be seen on the second.
        let middle = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: picture.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)))
        sleep(1)
        shoot("all-displays-right")
        sheet()
        XCTAssert(app.buttons["All Displays"].isSelected)
        app.buttons["Right Display"].tap()
        sleep(2)
        sheet()
        XCTAssert(app.buttons["Right Display"].isSelected)
        app.buttons["Left Display, Main"].tap()
    }

    /// Exact pictures on every display, and the pointer on the second.
    @MainActor func testSharpTextOnAllDisplays() async throws {
        open("-numbers", "YES")
        sheet()
        app.buttons["All Displays"].tap()
        sleep(2)
        sheet()
        if row(app.switches["Sharp text"].firstMatch).value as? String == "0" { flip("Sharp text") }
        app.buttons["Close"].firstMatch.tap()
        try await ask("/test/pause?on=true", "POST")
        let exact = app.descendants(matching: .any).matching(NSPredicate(format: "value == 'Exact'")).firstMatch
        XCTAssert(exact.waitForExistence(timeout: 12))
        shoot("all-sharp")
        try await ask("/test/pause?on=false", "POST")
        XCTAssert(exact.waitForNonExistence(timeout: 10))
        sheet()
        flip("Sharp text")
        app.buttons["Close"].firstMatch.tap()
        sleep(1)
        sheet()
        app.buttons["Left Display, Main"].tap()
    }

    @MainActor func testOneWindow() async throws {
        open()
        sheet()
        let notes = row(app.buttons.matching(NSPredicate(format: "label CONTAINS 'todo.txt'")).firstMatch)
        shoot("windows")
        notes.tap()
        sleep(2)
        shoot("one-window")
        sheet()
        XCTAssert(!app.buttons["Left Display, Main"].isSelected)
        app.buttons["Left Display, Main"].tap()
    }

    @MainActor func testThisScreenAsASecondDisplay() async throws {
        open()
        sheet()
        flip("Use as second display")
        shoot("this-screen")
        var asked = try await ask("/test/records?kind=extend")
        XCTAssert(asked.contains("\"hidpi\":true"), asked)
        flip("Use as second display")
        asked = try await ask("/test/records?kind=extend")
        XCTAssert(asked.contains("\"size\":null"), asked)
    }

    @MainActor func testFitLowDataAndNumbers() async throws {
        open()
        sheet()
        let fit = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Fit desktop'")).firstMatch
        flip(row(fit).label)
        let asked = try await ask("/test/fit")
        XCTAssert(asked.contains("[["), asked)
        flip("Connection details")
        shoot("picture-quality")
        app.buttons["Close"].firstMatch.tap()
        sleep(3)
        let numbers = app.descendants(matching: .any)["Connection"].firstMatch
        XCTAssert(numbers.exists)
        let said = numbers.value as? String ?? ""
        XCTAssert(said.contains("frames a second") && said.contains("×"), said)
        shoot("numbers")
        // Turned: asked for again, the other way round.
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(3)
        let turned = try await ask("/test/fit")
        shoot("numbers-sideways")
        XCUIDevice.shared.orientation = .portrait
        sleep(3)
        XCTAssertNotEqual(turned, asked)
        // As it was, for whoever is tested next.
        sheet()
        flip("Connection details")
        app.buttons["Close"].firstMatch.tap()
        sleep(1)
        app.buttons["Disconnect"].firstMatch.exists ? app.buttons["Disconnect"].firstMatch.tap() : app.buttons["Show the controls"].firstMatch.tap()
        if app.buttons["Disconnect"].firstMatch.exists { app.buttons["Disconnect"].firstMatch.tap() }
        XCTAssert(app.staticTexts["Computers"].waitForExistence(timeout: 5))
    }

    /// With very large text, and sideways, everything can still be reached.
    @MainActor func testLargeTextAndSideways() async throws {
        open("-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL")
        sheet()
        shoot("large-text")
        _ = row(app.switches["Connection details"].firstMatch)
        shoot("large-text-end")
        app.buttons["Close"].firstMatch.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        sheet()
        shoot("displays-sideways")
        app.buttons["All Displays"].tap()
        sleep(2)
        shoot("all-displays-sideways")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        sheet()
        app.buttons["Left Display, Main"].tap()
    }
}
