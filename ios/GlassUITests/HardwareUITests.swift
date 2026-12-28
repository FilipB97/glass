import XCTest

/// The computer's hardware, against a test host's made-up one.
final class HardwareUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        try await ask("/test/hardware?unplug=stick", "POST")
        // The app of the test before may not have left yet.
        for _ in 0..<40 {
            if try await watched().last != true { break }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET") async throws -> Data {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        return try await URLSession.shared.data(for: r).0
    }

    private func watched() async throws -> [Bool] {
        let all = try JSONSerialization.jsonObject(with: try await ask("/test/records?kind=hardware")) as? [String: Any]
        return all?["records"] as? [Bool] ?? []
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "hardware-\(name).png"))
        }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    /// Something in the list whose label has this in it, scrolled to.
    @MainActor private func find(_ text: String) -> XCUIElement {
        let it = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        for _ in 0..<40 where !shows(it) { scroll() }
        return it
    }

    /// Its middle is on screen, below the title. (`isHittable` fails the test for a row that's half in.)
    @MainActor private func shows(_ it: XCUIElement) -> Bool {
        guard it.exists else { return false }
        if UIDevice.current.userInterfaceIdiom == .pad { return it.isHittable }
        let y = it.frame.midY
        return y > app.navigationBars["Hardware"].frame.maxY + 10 && y < app.frame.maxY - 40
    }

    /// Drags the list up, by less than a half-height sheet shows, so nothing is passed over. It's at the left, beside
    /// another, on an iPad and on a large phone on its side.
    @MainActor private func scroll() {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: pad ? 0.15 : 0.25, dy: 0.86))
        let high = low.withOffset(CGVector(dx: 0, dy: pad ? -300 : -170))
        low.press(forDuration: 0.05, thenDragTo: high, withVelocity: .default, thenHoldForDuration: 0.1)
    }

    /// Back to the list, where that's another page.
    @MainActor private func back() {
        let x = app.buttons["Close"].firstMatch
        if !x.waitForExistence(timeout: 2) { app.buttons["BackButton"].firstMatch.tap() }
        XCTAssert(x.waitForExistence(timeout: 5))
    }

    @MainActor private func close() {
        back()
        app.buttons["Close"].firstMatch.tap()
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES"] + more
        app.launch()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        sleep(1)
        app.choose("Hardware", in: "Computer")
        XCTAssert(app.navigationBars["Hardware"].waitForExistence(timeout: 10))
    }

    /// Big text, and a phone on its side: everything can still be read and reached.
    @MainActor func testBigTextAndSideways() async throws {
        open("-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL")
        defer { XCUIDevice.shared.orientation = .portrait }
        let drive = find("Samsung T7, ")
        XCTAssert(drive.waitForExistence(timeout: 5))
        sleep(1)
        shoot("big")
        drive.tap()
        XCTAssert(app.navigationBars["Samsung T7"].waitForExistence(timeout: 5))

        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("sideways-page")
        // Its name and value are one to VoiceOver when the text is big.
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '480 Mbit/s'")).firstMatch.exists)
        back()
        // The last there is: turned, the list may be further down than it was.
        find("FaceTime HD Camera").tap()
        XCTAssert(app.navigationBars["FaceTime HD Camera"].waitForExistence(timeout: 5))
        shoot("sideways")
        close()
    }

    @MainActor func testHardware() async throws {
        let before = try await watched()
        open()
        let slow = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Samsung T7 runs at 480'")).firstMatch
        XCTAssert(slow.waitForExistence(timeout: 10))
        sleep(1)
        shoot("sheet")
        slow.tap()
        XCTAssert(app.staticTexts["Could be"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("page")

        back()
        // Plugged in while it's open, and pulled out with its page open.
        try await ask("/test/hardware?plug=stick", "POST")
        let stick = find("SanDisk Ultra")
        XCTAssert(stick.waitForExistence(timeout: 5))
        sleep(1)
        shoot("list")
        stick.tap()
        XCTAssert(app.navigationBars["SanDisk Ultra"].waitForExistence(timeout: 5))
        try await ask("/test/hardware?unplug=stick", "POST")
        XCTAssert(app.navigationBars["Hardware"].waitForExistence(timeout: 5))
        XCTAssert(app.navigationBars["SanDisk Ultra"].waitForNonExistence(timeout: 5))

        // Closed, the computer stops reading.
        close()
        var after = before
        for _ in 0..<20 where after.count < before.count + 2 {
            try await Task.sleep(for: .milliseconds(250))
            after = try await watched()
        }
        XCTAssertEqual(Array(after.dropFirst(before.count)), [true, false])
    }
}
