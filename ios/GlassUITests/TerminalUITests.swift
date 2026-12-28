import XCTest

/// The terminal and the web ports, against a test host (its shell is a plain /bin/sh).
final class TerminalUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES", "-GlassReadShell", "YES"] + more
        // Whichever way the last test left it.
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssert(app.descendants(matching: .any)["The computer’s screen"].firstMatch.waitForExistence(timeout: 15))
        sleep(1)
    }

    @MainActor private var shell: XCUIElement { app.scrollViews["Terminal"].firstMatch }
    @MainActor private var text: String { shell.value as? String ?? "" }

    @MainActor private func says(_ what: String, _ seconds: Double = 10) -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            if text.contains(what) { return true }
            usleep(200_000)
        }
        return false
    }

    @MainActor private func openShell() {
        app.choose("Terminal")
        XCTAssert(shell.waitForExistence(timeout: 10))
        XCTAssert(says("studio:~ $", 15), "no prompt: \(text)")
        XCTAssert(app.buttons["Escape"].waitForExistence(timeout: 5))
        // The keyboard's own welcome, the first time on a new simulator.
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap() }
        sleep(1)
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

    @MainActor func testAShell() {
        open()
        openShell()
        app.typeText("echo glass-$((40+2))\n")
        XCTAssert(says("glass-42"), text)
        app.typeText("for i in 1 2 3 4 5 6; do printf \"\\033[3${i}m colour $i \\033[7m turned \\033[0m\\n\"; done; echo '漢字 かな 한글 é ✓ |'\n")
        XCTAssert(says("漢字 かな 한글 é ✓ |\n"), text)
        shoot("terminal")
        // Control from the key row, and an arrow.
        app.typeText("sleep 100\n")
        app.buttons["Control"].tap()
        app.typeText("c")
        app.typeText("echo back\n")
        XCTAssert(says("\nback"), text)
        app.buttons["Up"].tap()
        app.typeText("\n")
        XCTAssert(says("back\nstudio:~ $ echo back\nback"), text)
        // A flood of output, to its end.
        app.typeText("yes | head -100000; echo flood-$((1+1))")
        let began = Date.now
        app.typeText("\n")
        XCTAssert(says("flood-2", 20), text)
        if let dir = environment["GLASS_SHOTS"] { try? "\(Date.now.timeIntervalSince(began))".write(toFile: dir + "/flood.txt", atomically: true, encoding: .utf8) }
        // Back up through it.
        shell.swipeDown(velocity: .fast)
        sleep(1)
        XCTAssert(!text.contains("flood-2"), "scrolled")
        app.typeText("exit\n")
        XCTAssert(says("exited"), text)
        app.typeText(" ")
        XCTAssert(says("press a key for a new shell]\nstudio:~ $"), text)
        app.buttons["Terminal options"].tap()
        sleep(1)
        shoot("terminal-options")
        app.buttons["End shell"].firstMatch.tap()
        app.alerts.buttons["End shell"].tap()
        XCTAssert(shell.waitForNonExistence(timeout: 5))
    }

    @MainActor func testFullScreenProgramsAndSelecting() {
        open("-terminal.look", "dark")
        openShell()
        app.typeText("seq 1 200 > n.txt; vi -u NONE n.txt\n")
        XCTAssert(says("n.txt\""), text)
        shoot("terminal-vi")
        XCTAssert(text.contains("\n15\n"), "it has all the room there is: \(text)")
        // (Its cursor goes down to the last line first.)
        for _ in 0..<10 where text.hasPrefix("1\n") {
            shell.swipeUp()
            sleep(1)
        }
        XCTAssert(!text.hasPrefix("1\n"), "arrows for the wheel: \(text)")
        app.buttons["Escape"].tap()
        app.typeText(":q!\n")
        XCTAssert(says("studio:~ $"), text)
        app.typeText("clear; echo some-words here\n")
        sleep(1)
        XCTAssert(text.hasPrefix("some-words here"), text)
        shell.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 30, dy: 8)).press(forDuration: 0.8)
        sleep(1)
        shoot("terminal-selected")
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Copy'")).firstMatch
        XCTAssert(copy.waitForExistence(timeout: 3))
        copy.tap()
        app.typeText("echo got-")
        app.buttons["Terminal options"].tap()
        sleep(1)
        // (The session has a Paste too, under this.)
        app.collectionViews.buttons["Paste"].firstMatch.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        app.typeText("\n")
        XCTAssert(says("\ngot-some-words\n"), text)
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("terminal-sideways")
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testTheShellIsStillThereAfterAway() {
        // With big text, too.
        open("-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL")
        openShell()
        app.typeText("mine=here; (sleep 6; echo while-away-$((2+3))) &\n")
        sleep(1)
        XCUIDevice.shared.press(.home)
        // Longer than a session waits.
        sleep(12)
        app.activate()
        XCTAssert(says("while-away-5", 20), text)
        app.typeText("echo still-$mine\n")
        XCTAssert(says("\nstill-here"), text)
        shoot("terminal-back")
    }

    /// The browser's own Close, by where it is: it's in a process of its own, and only
    /// sometimes among what a test can find.
    @MainActor private func closePage() {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 38, dy: UIDevice.current.userInterfaceIdiom == .pad ? 54 : 75)).tap()
    }

    @MainActor func testAWebPort() {
        open()
        app.choose("Web ports", in: "Computer")
        let field = app.textFields["Port"]
        XCTAssert(field.waitForExistence(timeout: 5))
        sleep(1)
        field.tap()
        field.typeText("9")
        app.buttons["Open"].tap()
        XCTAssert(app.alerts["Nothing answers on port 9"].waitForExistence(timeout: 15))
        shoot("ports-nothing")
        app.alerts.buttons["OK"].tap()
        field.tap()
        // The test host's own website will do.
        let port = host.split(separator: ":").last!
        field.typeText(XCUIKeyboardKey.delete.rawValue + port + "\n")
        XCTAssert(app.webViews.firstMatch.waitForExistence(timeout: 20))
        sleep(4)
        shoot("ports-page")
        closePage()
        XCTAssert(app.buttons["Open port \(port)"].waitForExistence(timeout: 5))
        XCTAssert(app.webViews.firstMatch.waitForNonExistence(timeout: 5))
        sleep(1)
        shoot("ports")
    }

    /// On an iPad: beside or below the picture.
    @MainActor func testBesideThePicture() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Only where there's room")
        open()
        openShell()
        app.typeText("echo beside\n")
        XCTAssert(says("\nbeside"), text)
        XCTAssert(app.descendants(matching: .any)["The computer’s screen"].firstMatch.isHittable)
        shoot("terminal-below")
        app.buttons["Hide the keyboard"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        app.buttons["Terminal options"].tap()
        app.buttons["Position"].firstMatch.tap()
        app.buttons["Beside the screen"].firstMatch.tap()
        sleep(2)
        shoot("terminal-side")
        app.buttons["Terminal options"].tap()
        app.buttons["Position"].firstMatch.tap()
        app.buttons["Below the screen"].firstMatch.tap()
        sleep(1)
        app.buttons["Hide the terminal"].tap()
        XCTAssert(shell.waitForNonExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
    }
}
