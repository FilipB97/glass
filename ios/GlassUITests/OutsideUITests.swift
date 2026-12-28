import XCTest

/// What Glass does outside its own window, through iOS's own share sheet, Home Screen and links.
/// Run with `ios/e2e.sh`, like SessionUITests.
final class OutsideUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    @MainActor private lazy var home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil) async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        r.httpBody = body.map { Data($0.utf8) }
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }

    /// How many times the computer was looked at without being opened.
    private func looks() async throws -> Int {
        let all = try JSONSerialization.jsonObject(with: Data(try await ask("/test/records?kind=look").utf8)) as? [String: Any]
        return (all?["records"] as? [Any])?.count ?? 0
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] { try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "\(name).png")) }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    private struct Missing: Error {}
    /// Waits for it, and stops the test at once if it doesn't come (an async test goes on after a failure).
    @discardableResult
    @MainActor private func need(_ e: XCUIElement, _ seconds: Double = 8, in other: XCUIApplication, line: UInt = #line) throws -> XCUIElement {
        if e.waitForExistence(timeout: seconds) { return e }
        shoot("missing-\(line)")
        XCTFail("Not there: \(e)\n\(other.debugDescription)", line: line)
        throw Missing()
    }
    /// Where it is, whatever the app says about being touched there.
    @MainActor private func touch(_ e: XCUIElement) { e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }

    /// Opened once, so it's in the list with its picture; then away from the app.
    /// Real computers near this Mac are in that list too, maybe with the same name. The one opened
    /// last comes first everywhere, so the tests only ever touch the first: it has to be live here.
    @MainActor private func meetTheComputer() throws {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES"]
        app.launch()
        try need(app.otherElements["The computer’s screen"].firstMatch, 20, in: app)
        try need(app.buttons["Disconnect"].firstMatch, 20, in: app)
        sleep(2)
        app.buttons["Disconnect"].firstMatch.tap()
        try need(app.navigationBars["Computers"], 5, in: app)
        sleep(4)
        XCUIDevice.shared.press(.home)
        sleep(1)
    }

    @MainActor private func shareToGlass(from other: XCUIApplication) throws {
        let glass = other.cells["Glass"].firstMatch
        try need(glass, 10, in: other)
        // Once the sheet has come up all the way: on its way, it takes no touch.
        sleep(2)
        touch(glass)
        let row = other.buttons.matching(NSPredicate(format: "label CONTAINS 'Online' OR label CONTAINS ', Off' OR label CONTAINS 'Last seen' OR label CONTAINS 'Not seen yet'")).firstMatch
        try need(row, 10, in: other)
        // Not the next one that happens to be on: that's someone's.
        guard row.label.contains("Online") else { XCTFail("The test computer isn't first: \(row.label)"); throw Missing() }
        shoot("share")
        row.tap()
        XCTAssert(app.wait(for: .runningForeground, timeout: 10))
    }

    @MainActor func testALinkFromSafariGoesOnTheClipboard() async throws {
        try meetTheComputer()
        try await ask("/test/clipboard", "POST", "before")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        // (A page without a field: the keyboard would cover the menu.)
        safari.open(URL(string: "http://\(host)/config.json")!)
        sleep(3)
        let share = safari.buttons.matching(NSPredicate(format: "identifier == 'ShareButton' OR label == 'Share'")).firstMatch
        for _ in 0..<3 where !share.exists {
            touch(safari.buttons["MoreMenuButton"].firstMatch)
            _ = share.waitForExistence(timeout: 4)
        }
        try need(share, 1, in: safari)
        touch(share)
        try shareToGlass(from: safari)
        try need(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sent to'")).firstMatch, 20, in: app)
        shoot("sent-link")
        let there = try await ask("/test/clipboard")
        XCTAssertEqual(there, "http://\(host)/config.json")
    }

    @MainActor func testAPhotoGoesToDownloads() async throws {
        try meetTheComputer()
        let before = try await ask("/test/downloads")
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.launch()
        for skip in ["Continue", "Not Now"] where photos.buttons[skip].waitForExistence(timeout: 2) { photos.buttons[skip].tap() }
        let photo = photos.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        let share = photos.buttons["Share"].firstMatch
        // Photos comes back to the photo it last showed, if there was one.
        if photo.waitForExistence(timeout: 10) { touch(photo) }
        try need(share, 20, in: photos)
        touch(share)
        try shareToGlass(from: photos)
        try need(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sent to'")).firstMatch, 20, in: app)
        shoot("sent-photo")
        let after = try await ask("/test/downloads")
        XCTAssertNotEqual(before, after)
        XCTAssert(!after.contains(#""size":0"#), after)
    }

    /// Glass on the Home Screen, as an icon or as a widget.
    @MainActor private func onTheHomeScreen() throws -> XCUIElement {
        let all = home.icons.matching(NSPredicate(format: "label BEGINSWITH 'Glass' AND NOT label CONTAINS 'Runner'"))
        // (An iPad's Dock has it as well, once it was open. That one can't be a widget.)
        let which = all.allElementsBoundByIndex.firstIndex { $0.frame.midY < home.frame.height * 0.86 } ?? 0
        let icon = all.element(boundBy: which)
        for _ in 0..<4 where !icon.isHittable { home.swipeLeft() }
        return try need(icon, in: home)
    }

    /// The icon's menu turns it into a widget, and back.
    @MainActor private func turn(into what: String) throws {
        try onTheHomeScreen().press(forDuration: 1.2)
        let size = try need(home.buttons[what].firstMatch, in: home)
        sleep(1)
        touch(size)
        sleep(1)
        // (The menu stays, to choose another.)
        home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
        sleep(3)
    }

    @MainActor func testTheIconsMenuOpensTheComputer() async throws {
        try meetTheComputer()
        app.terminate()
        try onTheHomeScreen().press(forDuration: 1.2)
        let first = try need(home.buttons["open"].firstMatch, in: home)
        sleep(1)
        shoot("icon-menu")
        // Started anew: without the launch arguments it knows the computer by itself.
        touch(first)
        try need(app.buttons["Disconnect"].firstMatch, 25, in: app)
    }

    @MainActor private func refresh(_ button: XCUIElement) async throws {
        let before = try await looks()
        button.tap()
        var after = before
        for _ in 0..<40 where after == before {
            try await Task.sleep(for: .milliseconds(500))
            after = try await looks()
        }
        XCTAssertGreaterThan(after, before, "the computer wasn't looked at")
    }

    @MainActor func testAWidgetShowsAndOpensTheComputer() async throws {
        try meetTheComputer()
        // (One size: iOS takes a minute to settle after each.)
        try turn(into: "Medium-sized widget")
        shoot("widget")
        app.terminate()
        let widget = try onTheHomeScreen()
        XCTAssert(widget.debugDescription.contains("Online"), widget.debugDescription)
        // Looks again from there: Glass stays closed.
        let again = home.buttons["Refresh"].firstMatch
        XCTAssert(again.waitForExistence(timeout: 5), widget.debugDescription)
        try await refresh(again)
        XCTAssertNotEqual(app.state, .runningForeground)
        sleep(3)
        // (The Home Screen can miss a touch while it draws itself anew.)
        // (Found anew each time: an iPad's Dock changes with what was open, and the icons' order with it.)
        for _ in 0..<3 {
            touch(try onTheHomeScreen())
            if app.wait(for: .runningForeground, timeout: 6) { break }
        }
        let opened = app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 25)
        XCUIDevice.shared.press(.home)
        sleep(3)
        // With the computer still open in there, too.
        if opened { try await refresh(again) }
        try turn(into: "App icon")
        XCTAssert(opened)
    }

    /// Only that it's found. Opening it isn't tried: Spotlight can't tell the test computer from a
    /// real one with its name, and that one would be asked to let this device in.
    @MainActor func testSpotlightFindsTheComputer() async throws {
        try meetTheComputer()
        app.terminate()
        // Its name, from the computer itself.
        struct Config: Decodable { struct Me: Decodable { var name: String }; var `self`: Me }
        let name = try JSONDecoder().decode(Config.self, from: Data(try await ask("/config.json").utf8)).`self`.name
        home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        let spotlight = XCUIApplication(bundleIdentifier: "com.apple.Spotlight")
        let field = try need(spotlight.textFields.firstMatch, in: spotlight)
        sleep(1)
        touch(field)
        // It remembers what was looked for last.
        if spotlight.buttons["Clear text"].firstMatch.exists { touch(spotlight.buttons["Clear text"].firstMatch) }
        field.typeText(String(name.suffix(7)))
        try need(spotlight.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Open it in Glass'")).firstMatch, in: spotlight)
        sleep(2)
        shoot("spotlight")
        home.activate()
        XCUIDevice.shared.press(.home)
    }
}
