import XCTest

/// Waking, restarting, updating and signing in, all against the test host: it only writes down
/// what it would have done.
final class ComputerUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }
    private var token: String { environment["GLASS_TOKEN"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        for calm in ["/test/latest", "/test/sso", "/test/directory", "/test/locked?on=false"] { try await ask(calm, "POST") }
        // Let in once, this device would be let in again.
        try await ask("/admin/api/revoke", "POST", "{}", ["authorization": "Bearer \(token)", "content-type": "application/json"])
    }

    @MainActor private func launch(_ arguments: String...) {
        // (Alone: the real computers around must never be in reach of these.)
        app.launchArguments = ["-GlassAlone", "YES", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES"] + arguments
        app.launch()
    }

    @MainActor private func connected() -> Bool { app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20) }

    @MainActor private func openSheet() {
        launch("-GlassOpen", host, "-GlassToken", token)
        XCTAssert(connected())
        sleep(1)
        showSheet()
    }

    @MainActor private func showSheet() {
        app.choose("Restart, privacy", in: "Computer")
        XCTAssert(app.switches["Privacy screen"].waitForExistence(timeout: 5))
        sleep(1)
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil, _ headers: [String: String] = [:]) async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        r.httpBody = body.map { Data($0.utf8) }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }

    private func records(_ kind: String) async throws -> String {
        try await Task.sleep(for: .seconds(1))
        return try await ask("/test/records?kind=\(kind)")
    }

    @MainActor private func says(_ text: String, within: Double = 10) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: within)
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "\(name).png"))
        }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    @MainActor func testWakingAComputer() async throws {
        launch("-GlassAsleep", host, "-GlassToken", token)
        let card = app.buttons["Office PC"].firstMatch
        XCTAssert(card.waitForExistence(timeout: 15))
        app.buttons["Details for Office PC"].tap()
        XCTAssert(app.buttons["Wake"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("asleep-details")
        app.buttons["Close"].tap()
        sleep(1)
        card.tap()
        XCTAssert(says("Mac mini sent the wake-up"))
        shoot("waking")
        XCTAssert(connected())
        let woken = try await records("wake")
        XCTAssert(woken.contains("02:00:00:00:00:02"), woken)
    }

    @MainActor func testWhyItCantBeWoken() async throws {
        launch("-GlassAsleep", host, "-GlassNoMacs", "YES")
        let card = app.buttons["Office PC"].firstMatch
        XCTAssert(card.waitForExistence(timeout: 15))
        card.tap()
        XCTAssert(says("doesn’t know its network address"))
        sleep(1)
        shoot("cant-wake")
        app.buttons["Cancel"].tap()
        XCTAssert(card.waitForExistence(timeout: 5))
    }

    @MainActor func testRestarting() async throws {
        openSheet()
        app.swipeUp()
        app.buttons["Restart computer…"].tap()
        XCTAssert(app.alerts.buttons["Cancel"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("restart-asks")
        app.alerts.buttons["Cancel"].tap()
        let none = try await records("restart")
        XCTAssertFalse(none.contains("computer"), none)
        app.buttons["Restart Glass…"].tap()
        app.alerts.buttons["Restart"].tap()
        let restarted = try await records("restart")
        XCTAssert(restarted.contains("glass") && !restarted.contains("computer"), restarted)
        try await ask("/test/disconnect", "POST")
        XCTAssert(says("is back"))
    }

    @MainActor func testPrivacyAndRecording() async throws {
        openSheet()
        shoot("computer")
        app.switches["Privacy screen"].switches.firstMatch.tap()
        let on = try await records("privacy")
        XCTAssert(on.contains("true"), on)
        app.buttons["Record the screen"].tap()
        let sign = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Recording on'")).firstMatch
        XCTAssert(sign.waitForExistence(timeout: 10))
        sleep(2)
        shoot("recording")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("recording-sideways")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        // Both go on after a break: the computer forgets them with the connection.
        try await ask("/test/disconnect", "POST")
        var again = ""
        for _ in 0..<20 where again.components(separatedBy: "true").count <= on.components(separatedBy: "true").count { again = try await records("privacy") }
        XCTAssert(again.components(separatedBy: "true").count > on.components(separatedBy: "true").count, again)
        XCTAssert(connected())
        XCTAssert(sign.waitForExistence(timeout: 20))
        // ("Connecting…" fades away over it.)
        sleep(2)
        sign.tap()
        let privacy = app.switches["Privacy screen"]
        XCTAssert(privacy.waitForExistence(timeout: 5))
        XCTAssertEqual(privacy.value as? String, "1")
        app.buttons["Stop recording"].tap()
        XCTAssert(sign.waitForNonExistence(timeout: 10))
    }

    @MainActor func testUpdating() async throws {
        try await ask("/test/latest?version=99.0.0", "POST")
        openSheet()
        shoot("update")
        app.buttons["Update to Glass 99.0.0"].tap()
        app.alerts.buttons["Update"].tap()
        XCTAssert(says("Updating Glass"))
        shoot("updating")
        let asked = try await ask("/test/updates")
        XCTAssertFalse(asked.contains(#""count":0"#), asked)
        try await ask("/test/latest", "POST")
        try await ask("/test/disconnect", "POST")
        XCTAssert(says("Updated to Glass 99.0.0", within: 20))
    }

    @MainActor func testTheConsoleOpensSignedIn() async throws {
        openSheet()
        app.swipeUp()
        app.buttons["Console"].tap()
        // Its page says who's connected only to the owner.
        XCTAssert(app.webViews.staticTexts["Right now"].firstMatch.waitForExistence(timeout: 15))
        sleep(2)
        shoot("console")
    }

    @MainActor func testSigningInWithADirectory() async throws {
        try await ask("/admin/api/settings", "PUT", #"{"key":"oidc-allow","value":"ana@example.com"}"#, ["authorization": "Bearer \(token)", "content-type": "application/json"])
        try await ask("/test/directory?user=ana@example.com&password=secret", "POST")
        // (A token that's wrong also forgets the one from a test before.)
        launch("-GlassOpen", host, "-GlassToken", "wrong")
        let start = app.buttons["Sign in with your company account"]
        XCTAssert(start.waitForExistence(timeout: 20))
        sleep(1)
        shoot("company")
        start.tap()
        let user = app.textFields["User name"], password = app.secureTextFields["Password"]
        XCTAssert(user.waitForExistence(timeout: 5))
        user.typeText("ana@example.com\n")
        password.typeText("wrong\n")
        XCTAssert(says("didn't work"))
        shoot("directory")
        password.typeText("secret\n")
        XCTAssert(connected())
    }

    @MainActor func testSingleSignOn() async throws {
        try await ask("/admin/api/settings", "PUT", #"{"key":"oidc-allow","value":"ana@example.com"}"#, ["authorization": "Bearer \(token)", "content-type": "application/json"])
        try await ask("/test/sso?email=ana@example.com", "POST")
        launch("-GlassOpen", host, "-GlassToken", "wrong")
        let start = app.buttons["Sign in with your company account"]
        XCTAssert(start.waitForExistence(timeout: 20))
        start.tap()
        // iOS asks whether the app may.
        let may = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Continue"]
        XCTAssert(may.waitForExistence(timeout: 10))
        may.tap()
        XCTAssert(connected())
        // As a guest: nothing that's only the owner's.
        sleep(1)
        app.buttons["More"].tap()
        sleep(1)
        // (Its notifications are for a guest too.)
        let computer = app.buttons["Computer"]
        if computer.exists {
            computer.tap()
            XCTAssert(app.buttons["Notifications"].waitForExistence(timeout: 5))
        }
        for owners in ["Hardware", "Web ports", "Restart", "Unlock with"] {
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", owners)).firstMatch.exists, owners)
        }
    }
}
