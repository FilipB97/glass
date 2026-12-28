import XCTest

/// Hold, speak, let go: with a hum for the microphone (`-GlassMic tone`) and set words for the
/// voice (`-GlassSpeech`), against a test host.
final class DictationUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        try await ask("/test/input", "DELETE")
        for calm in ["/test/caret", "/test/locked?on=false", "/test/pause?on=false"] { try await ask(calm, "POST") }
    }

    override func tearDown() async throws { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }

    @MainActor private func open(_ said: String, _ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES",
                               "-GlassMic", "tone", "-GlassSpeech", said, "-dictationLanguage", "en-US", "-dictationReturn", "NO", "-dictationWords", "()"] + more
        if let type = environment["GLASS_TYPE"] { app.launchArguments += ["-UIPreferredContentSizeCategoryName", type] }
        app.launch()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        sleep(1)
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET") async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }

    /// What was typed there, in order.
    private func typed(_ wait: Double = 0.6) async throws -> [[String: Any]] {
        try await Task.sleep(for: .seconds(wait))
        let all = try JSONSerialization.jsonObject(with: Data(try await ask("/test/input").utf8)) as? [String: Any]
        XCTAssertEqual(all?["pastes"] as? Int, 0)
        return all?["events"] as? [[String: Any]] ?? []
    }
    private func text(_ events: [[String: Any]]) -> String { events.compactMap { $0["text"] as? String }.joined() }

    private func expect(_ said: String, after wait: Double = 0.6, line: UInt = #line) async throws {
        let got = text(try await typed(wait))
        XCTAssertEqual(got, said, line: line)
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "dictation-\(name).png"))
        }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    /// A picture from the middle of a press, which the test itself waits out.
    @MainActor private func hold(_ e: XCUIElement, _ seconds: Double, shoot name: String? = nil) {
        if let name, let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds * 0.85) {
                try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(filePath: dir).appending(path: "dictation-\(name).png"))
            }
        }
        e.press(forDuration: seconds)
    }

    @MainActor private var button: XCUIElement { app.buttons["Dictate"].firstMatch }

    @MainActor func testHoldSpeakLetGoAndUndo() async throws {
        open("Um, grüße from the phone 👩‍💻, it works.|And a second one.")
        shoot("ready")
        hold(button, 2.5, shoot: "held")
        let undo = app.buttons["Undo dictation"]
        XCTAssert(undo.waitForExistence(timeout: 3))
        shoot("typed")
        if let t = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'typed after'")).allElementsBoundByIndex.first { print("LATENCY", t.identifier) }
        let first = try await typed()
        XCTAssertEqual(text(first), "Grüße from the phone 👩‍💻, it works.")
        // (A game controller at this Mac says hello by itself.)
        XCTAssert(first.allSatisfy { ["text", "gamepad"].contains($0["t"] as? String) }, "\(first)")
        // Another, behind it.
        hold(button, 1)
        try await expect("Grüße from the phone 👩‍💻, it works. And a second one.")
        try await ask("/test/input", "DELETE")
        XCTAssert(undo.waitForExistence(timeout: 2))
        undo.tap()
        let keys = try await typed().compactMap { e in (e["keycode"] as? Int).map { "\(e["t"]!)\($0)" } }
        XCTAssertEqual(keys, ["keydown55", "keydown6", "keyup6", "keyup55"])
        XCTAssertFalse(undo.exists)
        // Somewhere else, after a click: no space before it, and the click ends the undo.
        try await ask("/test/input", "DELETE")
        hold(button, 1)
        XCTAssert(undo.waitForExistence(timeout: 2))
        app.descendants(matching: .any)["Trackpad"].firstMatch.tap()
        XCTAssert(undo.waitForNonExistence(timeout: 2))
        try await expect("Grüße from the phone 👩‍💻, it works.")
        // The computer's microphone heard none of it.
        let mic = try await ask("/test/records?kind=mic")
        XCTAssertFalse(mic.contains(#""on":true"#), mic)
    }

    /// On the keyboard's own row, left of the one that hides it. The keyboard stays.
    @MainActor func testFromTheKeyboardsRow() async throws {
        // (The first of two taps takes a line with it.)
        open("Said while typing.|Tapped.|And more.")
        app.buttons["Keyboard"].firstMatch.tap()
        let hide = app.buttons["Hide the keyboard"]
        XCTAssert(hide.waitForExistence(timeout: 5))
        sleep(1)
        // (iOS's own keyboard has one too, further down.)
        let mic = try XCTUnwrap(app.buttons.matching(identifier: "Dictate").allElementsBoundByIndex.first { abs($0.frame.midY - hide.frame.midY) < 4 })
        XCTAssertLessThan(mic.frame.maxX, hide.frame.minX + 1)
        XCTAssertGreaterThan(mic.frame.maxX, hide.frame.minX - 20)
        hold(mic, 2.5, shoot: "row")
        try await expect("Said while typing.")
        XCTAssert(hide.exists)
        shoot("row-after")
        mic.doubleTap()
        let done = app.buttons["Finish dictation"]
        XCTAssert(done.waitForExistence(timeout: 3))
        XCTAssert(done.isHittable)
        sleep(1)
        done.tap()
        try await expect("Said while typing. And more.")
        hide.tap()
        XCTAssert(hide.waitForNonExistence(timeout: 3))
    }

    @MainActor func testTapsKeepingItOnAndCancelling() async throws {
        open("Kept on until the end.|Never mind.|Slid away.")
        button.tap()
        XCTAssert(app.staticTexts["Hold to talk, or tap twice to keep it on"].waitForExistence(timeout: 3))
        button.doubleTap()
        let done = app.buttons["Finish dictation"], cancel = app.buttons["Cancel dictation"]
        XCTAssert(done.waitForExistence(timeout: 3))
        sleep(2)
        shoot("locked")
        try await expect("")
        // (The first tap's line went with it, and so did the second's.)
        done.tap()
        XCTAssert(app.buttons["Undo dictation"].waitForExistence(timeout: 3))
        let one = text(try await typed())
        XCTAssertFalse(one.isEmpty)
        button.doubleTap()
        XCTAssert(cancel.waitForExistence(timeout: 3))
        cancel.tap()
        XCTAssert(cancel.waitForNonExistence(timeout: 3))
        // Held and slid away.
        let from = button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.8, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -220)), withVelocity: .default, thenHoldForDuration: 0.4)
        try await expect(one, after: 1)
    }

    @MainActor func testAPasswordFieldGetsNothing() async throws {
        try await ask("/test/caret?x=0.3&y=0.3&secret=true", "POST")
        open("hunter two")
        hold(button, 1.2)
        XCTAssert(app.staticTexts["That’s a password field: dictation doesn’t type there"].waitForExistence(timeout: 3))
        shoot("password")
        try await expect("")
        try await ask("/test/caret?x=0.3&y=0.3", "POST")
        hold(button, 1)
        try await expect("hunter two")
    }

    @MainActor func testSidewaysAndSettings() async throws {
        open("Sideways it is typed as well, wherever the cursor is.", "-dictationReturn", "YES")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        if !button.exists { app.buttons["Show the controls"].tap() }
        XCTAssert(button.waitForExistence(timeout: 3))
        hold(button, 2.5, shoot: "sideways")
        let events = try await typed()
        XCTAssertEqual(text(events), "Sideways it is typed as well, wherever the cursor is.")
        XCTAssertEqual(events.last?["keycode"] as? Int, 36)
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        app.choose("Dictation", in: "Pointer and keyboard")
        XCTAssert(app.navigationBars["Dictation"].waitForExistence(timeout: 5))
        // The sheet opens halfway: all of it.
        app.navigationBars["Dictation"].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.05)))
        sleep(1)
        shoot("settings")
        if !app.buttons["History"].exists { app.swipeUp() }
        app.buttons["History"].tap()
        XCTAssert(app.staticTexts["Sideways it is typed as well, wherever the cursor is."].waitForExistence(timeout: 3))
        sleep(1)
        shoot("history")
    }

    @MainActor func testSpeakingIntoAChat() async throws {
        open("a brand new")
        app.buttons["More"].tap()
        app.buttons["Claude and Codex"].tap()
        XCTAssert(app.navigationBars["Chats"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["New Chat"].firstMatch.tap()
        try XCTSkipIf(app.staticTexts["No agent here yet"].waitForExistence(timeout: 3), "No stand-in for Claude Code: GLASS_CLAUDE_PATH")
        let field = app.textViews["What should Claude do?"].exists ? app.textViews["What should Claude do?"] : app.textFields["What should Claude do?"]
        XCTAssert(field.waitForExistence(timeout: 10))
        sleep(1)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap() }
        field.tap()
        field.typeText("Make")
        // The one next to Send: the session's own is behind this, and iOS's keyboard has one too.
        let line = app.buttons["Send"].frame
        let mic = try XCTUnwrap(app.buttons.matching(identifier: "Dictate").allElementsBoundByIndex.first { $0.frame.minY < line.maxY && $0.frame.maxY > line.minY })
        hold(mic, 1.5, shoot: "chat")
        sleep(1)
        shoot("chat-draft")
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "value == 'Make a brand new'")).firstMatch.exists)
        XCTAssert(app.buttons["Send"].isEnabled)
        try await expect("")
    }
}
