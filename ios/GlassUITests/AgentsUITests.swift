import XCTest

/// Agents at work on the computer, chats with them, and with people there. The chats want a
/// stand-in for Claude Code: `ios/e2e.sh` gives the host one (`GLASS_CLAUDE_PATH`).
final class AgentsUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
    }

    @MainActor private func open(_ more: [String] = []) {
        app.launchArguments = more + ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-followAgent", "YES", "-ApplePersistenceIgnoreState", "YES"]
        // To look at them with larger text.
        if let type = environment["GLASS_TYPE"] { app.launchArguments += ["-UIPreferredContentSizeCategoryName", type] }
        app.launch()
        XCTAssert(app.descendants(matching: .any)["The computer’s screen"].firstMatch.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 15))
        sleep(1)
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil) async throws -> String {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        r.httpBody = body.map { Data($0.utf8) }
        r.setValue("Bearer \(environment["GLASS_TOKEN"] ?? "")", forHTTPHeaderField: "Authorization")
        if body?.hasPrefix("{") == true { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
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

    private func question(_ kind: String, _ text: String, _ choices: String? = nil) async throws {
        var c = URLComponents()
        c.queryItems = [.init(name: "kind", value: kind), .init(name: "text", value: text)] + (choices.map { [.init(name: "choices", value: $0)] } ?? [])
        try await ask("/test/agent-ask?\(c.percentEncodedQuery!)", "POST")
    }

    @MainActor func testSupervisingAnAgent() async throws {
        open()
        try await ask("/agent/v1/act", "POST", #"{"action":"click","x":560,"y":60}"#)
        XCTAssert(app.buttons["Clicking"].waitForExistence(timeout: 5))
        // The picture went there.
        XCTAssert(app.buttons["Fit"].waitForExistence(timeout: 3))
        shoot("agent-working")
        app.buttons["Pause the agent"].tap()
        XCTAssert(app.buttons["Resume the agent"].waitForExistence(timeout: 5))
        app.buttons["Resume the agent"].tap()
        XCTAssert(app.buttons["Pause the agent"].waitForExistence(timeout: 5))

        try await question("confirm", "Send the email to Ana?")
        XCTAssert(app.buttons["Allow"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("agent-confirm")
        // Small, it still can't be overlooked.
        app.buttons["Make smaller"].tap()
        let line = app.buttons["The agent asks first"]
        XCTAssert(line.waitForExistence(timeout: 3))
        sleep(1)
        shoot("agent-confirm-small")
        // Nor behind another screen.
        app.buttons["More"].tap()
        app.buttons["Messages"].tap()
        XCTAssert(app.navigationBars["Messages"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("agent-behind")
        line.firstMatch.tap()
        XCTAssert(app.navigationBars["Messages"].waitForNonExistence(timeout: 5))
        line.firstMatch.tap()
        app.buttons["Allow"].tap()
        XCTAssert(app.buttons["Allow"].waitForNonExistence(timeout: 5))
        try await question("consent", "Bot (bot.example) wants to use this computer. Tap the number if its sign-in page shows it. [abc]", "12,34,56,78")
        XCTAssert(app.buttons["34"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("agent-consent")
        app.buttons["34"].tap()
        XCTAssert(app.buttons["34"].waitForNonExistence(timeout: 5))
        let answers = try await ask("/test/records?kind=agent")
        XCTAssert(answers.contains(#""note":"34""#), answers)

        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("agent-sideways")
        try await question("help", "Type the code from your authenticator, then tap Done.")
        XCTAssert(app.buttons["Done"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("agent-help-sideways")
        app.buttons["Done"].tap()
        XCUIDevice.shared.orientation = .portrait
        sleep(1)
        try await ask("/agent/v1/act", "POST", #"{"action":"move","x":100,"y":300}"#)

        XCTAssert(app.buttons["Stop the agent"].waitForExistence(timeout: 5))
        app.buttons["Stop the agent"].tap()
        XCTAssert(app.buttons["Allow again"].waitForExistence(timeout: 5))
        app.buttons["Allow again"].tap()
        XCTAssert(app.buttons["Allow again"].waitForNonExistence(timeout: 5))
    }

    @MainActor func testChattingWithClaude() async throws {
        open()
        app.buttons["More"].tap()
        app.buttons["Claude and Codex"].tap()
        XCTAssert(app.navigationBars["Chats"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["New Chat"].firstMatch.tap()
        try XCTSkipIf(app.staticTexts["No agent here yet"].waitForExistence(timeout: 3), "No stand-in for Claude Code: GLASS_CLAUDE_PATH")
        let field = app.textViews["What should Claude do?"].exists ? app.textViews["What should Claude do?"] : app.textFields["What should Claude do?"]
        XCTAssert(field.waitForExistence(timeout: 10))
        sleep(1)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap() }
        shoot("chat-new")
        field.tap()
        field.typeText("say hello")
        app.buttons["Send"].tap()
        XCTAssert(app.buttons["Allow"].waitForExistence(timeout: 10))
        sleep(1)
        shoot("chat-asks")
        app.buttons["Allow"].tap()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'All done, from'")).firstMatch.waitForExistence(timeout: 10))

        // A long one, as it's written.
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'Reply to Claude' OR label == 'Reply to Claude'")).firstMatch
        XCTAssert(reply.waitForExistence(timeout: 5))
        reply.tap()
        reply.typeText("write a guide in 4 parts")
        app.buttons["Send"].tap()
        sleep(1)
        shoot("chat-writing")
        XCTAssert(app.staticTexts["Worked for 14s"].waitForExistence(timeout: 20))
        // It went along to the end.
        XCTAssert(!app.buttons["Go to the end"].exists)
        sleep(1)
        shoot("chat-done")
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        XCTAssert(app.buttons["Go to the end"].waitForExistence(timeout: 3))
        shoot("chat-further-up")
        app.buttons["Go to the end"].tap()
        XCTAssert(app.buttons["Go to the end"].waitForNonExistence(timeout: 3))

        app.buttons["Chat options"].tap()
        XCTAssert(app.buttons["End Chat"].waitForExistence(timeout: 3))
        sleep(1)
        shoot("chat-options")
        app.buttons["End Chat"].tap()
        app.buttons["End Chat"].firstMatch.tap()
        XCTAssert(app.staticTexts["No chats yet"].waitForExistence(timeout: 5))
        shoot("chats-none")
    }

    /// A long chat starts with its latest lines, and has the rest a tap away.
    @MainActor func testEarlierLines() async throws {
        open(["-GlassChatRows", "2"])
        app.buttons["More"].tap()
        app.buttons["Claude and Codex"].tap()
        XCTAssert(app.navigationBars["Chats"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["New Chat"].firstMatch.tap()
        try XCTSkipIf(app.staticTexts["No agent here yet"].waitForExistence(timeout: 3), "No stand-in for Claude Code: GLASS_CLAUDE_PATH")
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'What should Claude do?' OR label == 'What should Claude do?'")).firstMatch
        XCTAssert(field.waitForExistence(timeout: 10))
        sleep(1)
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap() }
        field.tap()
        field.typeText("say hello")
        app.buttons["Send"].tap()
        XCTAssert(app.buttons["Allow"].waitForExistence(timeout: 10))
        app.buttons["Allow"].tap()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'All done, from'")).firstMatch.waitForExistence(timeout: 10))
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'Reply to Claude' OR label == 'Reply to Claude'")).firstMatch
        XCTAssert(reply.waitForExistence(timeout: 5))
        reply.tap()
        reply.typeText("write a guide in 4 parts")
        app.buttons["Send"].tap()
        XCTAssert(app.staticTexts["Worked for 14s"].waitForExistence(timeout: 20))
        let hello = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'You: say hello'")).firstMatch
        XCTAssertFalse(hello.exists)
        let earlier = app.buttons["Show earlier"]
        for _ in 0..<5 where !hello.exists {
            // (Under the title it counts as there to tap, but isn't.)
            let title = app.navigationBars["say hello"].frame.maxY
            for _ in 0..<8 where !(earlier.exists && earlier.frame.minY >= title) { app.swipeDown(velocity: .fast) }
            guard earlier.exists else { break }
            earlier.tap()
            sleep(1)
            shoot("chat-earlier")
        }
        XCTAssert(hello.exists)
        app.buttons["Go to the end"].tap()
        XCTAssert(app.buttons["Go to the end"].waitForNonExistence(timeout: 3))
        app.buttons["Chat options"].tap()
        app.buttons["End Chat"].tap()
        app.buttons["End Chat"].firstMatch.tap()
        XCTAssert(app.staticTexts["No chats yet"].waitForExistence(timeout: 5))
    }

    @MainActor func testTalkingWithPeople() async throws {
        open()
        try await ask("/test/chat", "POST", "Can you see this?")
        let reply = app.buttons["Reply"]
        XCTAssert(reply.waitForExistence(timeout: 5))
        shoot("talk-toast")
        reply.tap()
        XCTAssert(app.navigationBars["Messages"].waitForExistence(timeout: 5))
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "placeholderValue == 'Message' OR label == 'Message'")).firstMatch
        field.tap()
        if app.buttons["Continue"].waitForExistence(timeout: 1) { app.buttons["Continue"].tap() }
        field.typeText("Yes, clearly")
        app.buttons["Send"].tap()
        sleep(1)
        shoot("talk")
        // Once: everyone hears it, whoever sent it too.
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'You: Yes, clearly'")).allElementsBoundByIndex.filter { $0.elementType == .staticText }.count, 1)
    }
}
