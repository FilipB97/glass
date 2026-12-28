import XCTest

/// Turning notifications on in a session, against a test host that stands in for glassdesk.dev.
/// Nothing here reaches Apple: the token is made up.
final class NotificationsUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }
    private let token = String(repeating: "ab", count: 32)

    override func setUpWithError() throws {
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

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        guard let dir = environment["GLASS_SHOTS"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: URL(filePath: "\(dir)/notifications-\(name).png"))
    }

    @MainActor private func openSheet(_ more: [String] = []) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES", "-GlassPushToken", token, "-GlassPushSite", "http://\(host)"] + more
        app.launch()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        sleep(1)
        app.choose("Notifications", in: "Computer")
        XCTAssert(app.switches["Allow notifications"].waitForExistence(timeout: 5))
        sleep(1)
    }

    @MainActor private func drag(_ from: CGFloat, _ to: CGFloat, x: CGFloat = 0.65) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: from)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: to)))
        usleep(600_000)
    }

    @MainActor private var isOn: Bool { app.switches["Allow notifications"].value as? String == "1" }

    /// On, whatever a test before left; iOS asks the first time.
    @MainActor private func turnOn() {
        if !isOn { flip("Allow notifications") }
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        XCTAssert(app.staticTexts["Questions"].waitForExistence(timeout: 20))
    }

    @MainActor private lazy var springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    @MainActor private func notification(_ says: String) -> XCUIElement {
        springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", says)).firstMatch
    }

    @MainActor private func flip(_ name: String) {
        app.switches[name].firstMatch.switches.firstMatch.tap()
    }

    @MainActor func testTurningThemOnAndOff() async throws {
        openSheet()
        if isOn {
            flip("Allow notifications")
            sleep(1)
        }
        shoot("off")
        turnOn()
        sleep(1)
        app.swipeUp()
        sleep(1)
        shoot("on")

        // It knows where to send, and what this device asked for. (Room first: it says it once.)
        try await ask("/test/disk?free=900000000000&total=1000000000000", "POST")
        try await ask("/test/disk?free=2000000000&total=1000000000000", "POST")
        sleep(1)
        let sent = try await ask("/test/records?kind=push")
        XCTAssert(sent.contains("Low on disk space") && sent.contains("/api/push?to=test-\(token)"), sent)
        try await ask("/test/activity", "POST", "Before")
        app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Activity'")).firstMatch.switches.firstMatch.tap()
        sleep(1)
        try await ask("/test/activity", "POST", "After")
        sleep(1)
        let more = try await ask("/test/records?kind=push")
        XCTAssert(more.contains("After") && !more.contains("Before"), more)

        // Still on the next time, and the computer is told again.
        openSheet()
        XCTAssertEqual(app.switches["Allow notifications"].value as? String, "1")
        flip("Allow notifications")
        XCTAssert(app.staticTexts["Messages"].waitForNonExistence(timeout: 5))
        sleep(1)
        try await ask("/test/activity", "POST", "Later")
        sleep(1)
        let last = try await ask("/test/records?kind=push")
        XCTAssertFalse(last.contains("Later"), last)
    }

    /// Everything stays reachable with the largest text, and with the phone on its side.
    @MainActor func testLargeTextAndSideways() async throws {
        for (name, more) in [("sideways", []), ("large", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])] {
            openSheet(more)
            if name == "sideways" { XCUIDevice.shared.orientation = .landscapeLeft; sleep(2) }
            turnOn()
            let last = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Low disk space'")).firstMatch
            sleep(2)
            shoot(name)
            func seen() -> Bool { last.exists && last.frame.maxY <= min(app.frame.maxY, app.collectionViews.firstMatch.frame.maxY) }
            for _ in 0..<8 where !seen() { drag(0.65, 0.35) }
            XCTAssert(seen())
            shoot("\(name)-end")
            XCUIDevice.shared.orientation = .portrait
        }
    }

    /// A notification that comes with Glass out of sight: answered from its button, and tapped to
    /// get back to the computer. (As the extension leaves it: the simulator doesn't run those for
    /// a notification that isn't from Apple. NotificationsTests has the opening.)
    @MainActor func testAnsweringFromANotification() async throws {
        try XCTSkipIf(environment["GLASS_APPLE"] == nil, "Needs ios/apple.mjs in Apple's place: run ios/e2e.sh")
        openSheet()
        turnOn()
        XCUIDevice.shared.press(.home)
        sleep(2)

        try await ask("/test/ask", "POST", "Safari on Ana’s iPad")
        let banner = notification("Safari on Ana’s iPad")
        guard banner.waitForExistence(timeout: 25) else { return XCTFail("It didn't come: \(springboard.debugDescription)") }
        sleep(1)
        shoot("banner")
        // The iPad simulator puts a banner away when it's held or pulled: no buttons to try there.
        if springboard.frame.width < 700 {
            banner.press(forDuration: 1.2)
            let yes = springboard.buttons["Allow"].firstMatch
            XCTAssert(yes.waitForExistence(timeout: 5))
            sleep(1)
            shoot("answer")
            let before = try await ask("/test/approvals")
            XCTAssert(before.contains("Safari on Ana’s iPad"), before)
            yes.tap()
            var after = before
            for _ in 0..<40 where after.contains("Safari on Ana’s iPad") {
                try await Task.sleep(for: .milliseconds(250))
                after = try await ask("/test/approvals")
            }
            XCTAssertFalse(after.contains("Safari on Ana’s iPad"), after)
        }

        // Tapped with Glass closed: it opens that computer.
        app.terminate()
        app.launchArguments = []
        sleep(1)
        try await ask("/test/disk?free=900000000000&total=1000000000000", "POST")
        try await ask("/test/disk?free=2000000000&total=1000000000000", "POST")
        let disk = notification("Low on disk space")
        XCTAssert(disk.waitForExistence(timeout: 25))
        sleep(1)
        disk.tap()
        XCTAssert(app.wait(for: .runningForeground, timeout: 10))
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
    }
}
