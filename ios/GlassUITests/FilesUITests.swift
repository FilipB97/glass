import XCTest

/// The computer's files and its clipboard, against a test host with a made-up home folder.
final class FilesUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        for calm in ["/test/caret", "/test/locked?on=false", "/test/pause?on=false", "/test/slow-files?ms=0"] { try await ask(calm, "POST") }
        try await ask("/test/home", "DELETE")
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET", _ body: String? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        if let body {
            r.httpBody = Data(body.utf8)
            r.setValue(body.hasPrefix("{") || body.hasPrefix("[") ? "application/json" : "text/plain", forHTTPHeaderField: "content-type")
        }
        return try await URLSession.shared.data(for: r).0
    }

    private struct There: Decodable { var path: String }
    /// Every file and folder there, waiting a little for one to be as expected.
    private func home(has path: String, _ yes: Bool = true) async throws -> Bool {
        for _ in 0..<20 {
            if try JSONDecoder().decode([There].self, from: await ask("/test/home")).contains(where: { $0.path == path }) == yes { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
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

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES", "-files.order", "name", "-files.reversed", "NO"] + more
        app.launch()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        sleep(1)
    }

    @MainActor private func openFiles(size: String = "UICTContentSizeCategoryL") {
        open("-UIPreferredContentSizeCategoryName", size)
        app.buttons["More"].firstMatch.tap()
        XCTAssert(app.buttons["Files"].waitForExistence(timeout: 5))
        app.buttons["Files"].tap()
        XCTAssert(item("Documents").waitForExistence(timeout: 8))
    }

    /// A file or folder, by the start of what's read out for it.
    @MainActor private func item(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", name, name + ",")).firstMatch
    }
    /// The one that can be touched: the session behind the files has buttons of the same name.
    @MainActor private func tap(_ button: String) {
        XCTAssert(app.buttons[button].firstMatch.waitForExistence(timeout: 5), button)
        let all = app.buttons.matching(identifier: button).allElementsBoundByIndex + app.buttons.matching(NSPredicate(format: "label == %@", button)).allElementsBoundByIndex
        guard let b = all.last(where: \.isHittable) else { return XCTFail("\(button) is covered") }
        b.tap()
    }
    /// What swiping a row to the left offers. (Opening its menu instead has the test wait a minute.)
    @MainActor private func swipe(_ name: String, _ button: String) {
        item(name).swipeLeft()
        sleep(1)
        tap(button)
    }

    @MainActor func testBrowsingLookingAndTidying() async throws {
        openFiles()
        shoot("files-home")
        item("Pictures").tap()
        XCTAssert(item("Beach.png").waitForExistence(timeout: 5))
        sleep(2)
        shoot("files-pictures")
        // A look at one.
        item("Beach.png").tap()
        XCTAssert(item("Sunset.png").waitForNonExistence(timeout: 3) || !item("Sunset.png").isHittable)
        sleep(2)
        shoot("files-look")
        // Pulled down, it's put away. (Its buttons belong to another process.)
        app.swipeDown(velocity: .fast)
        sleep(1)
        XCTAssert(item("Sunset.png").isHittable)
        // Another name.
        XCTAssert(item("Sunset.png").waitForExistence(timeout: 5))
        item("Sunset.png").press(forDuration: 1)
        shoot("files-menu")
        tap("Rename")
        let field = app.alerts.textFields.firstMatch
        XCTAssert(field.waitForExistence(timeout: 5))
        sleep(1)
        // Only the name is selected, not what kind it is.
        field.typeText("Dusk")
        app.alerts.buttons["Rename"].tap()
        XCTAssert(item("Dusk.png").waitForExistence(timeout: 5))
        let renamed = try await home(has: "Pictures/Dusk.png")
        XCTAssert(renamed)
        // A new folder.
        tap("Add")
        tap("New Folder")
        XCTAssert(field.waitForExistence(timeout: 5))
        sleep(1)
        field.typeText("Porto")
        app.alerts.buttons["Create"].tap()
        XCTAssert(item("Porto").waitForExistence(timeout: 5))
        // A name that's taken stays whose it is.
        tap("Add")
        tap("New Folder")
        XCTAssert(field.waitForExistence(timeout: 5))
        sleep(1)
        field.typeText("lisbon")
        app.alerts.buttons["Create"].tap()
        XCTAssert(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS 'already'")).firstMatch.waitForExistence(timeout: 5))
        shoot("files-taken")
        app.alerts.buttons["OK"].tap()
        // Thrown away, once that's confirmed.
        swipe("Dusk.png", "Move to Trash")
        sleep(1)
        shoot("files-trash")
        let there = try await home(has: "Pictures/Dusk.png")
        XCTAssert(there)
        app.buttons.matching(identifier: "Move to Trash").allElementsBoundByIndex.last?.tap()
        XCTAssert(item("Dusk.png").waitForNonExistence(timeout: 5))
        let trashed = try await home(has: ".Trash/Dusk.png")
        XCTAssert(trashed)
    }

    @MainActor func testIconsSelectingAndSearching() async throws {
        openFiles()
        tap("More")
        shoot("files-more")
        tap("Icons")
        item("Pictures").tap()
        XCTAssert(item("Beach.png").waitForExistence(timeout: 5))
        sleep(2)
        shoot("files-icons")
        tap("More")
        tap("Select")
        item("Beach.png").tap()
        item("Garden.png").tap()
        XCTAssert(app.navigationBars["2 Items"].waitForExistence(timeout: 3))
        shoot("files-selected")
        tap("Share")
        sleep(3)
        shoot("files-share")
        openFiles()
        tap("More")
        tap("List")
        let search = app.searchFields.firstMatch
        if !search.exists { app.swipeDown() }
        search.tap()
        search.typeText("doc")
        XCTAssert(item("Music").waitForNonExistence(timeout: 5))
        XCTAssert(item("Documents").exists)
        shoot("files-search")
    }

    @MainActor func testADownloadThatIsStoppedAndOneThatCarriesOn() async throws {
        openFiles()
        item("Downloads").tap()
        try await ask("/test/slow-files?ms=400", "POST")
        XCTAssert(item("Backup.zip").waitForExistence(timeout: 5))
        swipe("Backup.zip", "Download")
        XCTAssert(app.buttons["Stop"].waitForExistence(timeout: 5))
        sleep(1)
        shoot("files-download")
        // (There's one behind the sheet too, over the picture.)
        tap("Stop")
        XCTAssert(app.buttons["Stop"].waitForNonExistence(timeout: 5))
        swipe("Backup.zip", "Download")
        XCTAssert(app.buttons["Stop"].waitForExistence(timeout: 5))
        sleep(2)
        try await ask("/test/kick", "POST")
        try await ask("/test/slow-files?ms=0", "POST")
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Backup.zip' AND label CONTAINS 'Files'")).firstMatch.waitForExistence(timeout: 20))
        shoot("files-downloaded")
    }

    @MainActor func testWhatWasCopiedThereIsHere() async throws {
        open()
        UIPasteboard.general.string = "before"
        let made = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 40)).pngData { c in UIColor.orange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 60, height: 40)) }
        try await ask("/test/clipboard/rich", "POST", #"{"text":"","image":"\#(made.base64EncodedString())"}"#)
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Picture copied from'")).firstMatch.waitForExistence(timeout: 10))
        shoot("clip-picture")
        XCTAssert(UIPasteboard.general.hasImages)
        try await ask("/test/clipboard/rich", "POST", #"{"text":"bold","html":"<b>bold</b>"}"#)
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Copied from'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssert(UIPasteboard.general.hasStrings && UIPasteboard.general.contains(pasteboardTypes: ["public.html"]) && !UIPasteboard.general.hasImages)
        // Files copied there are offered, not taken.
        let file = FileManager.default.temporaryDirectory.appending(path: "Plan for spring.txt")
        try Data("peas".utf8).write(to: file)
        try await ask("/test/clipboard/files", "POST", #"["\#(file.path)"]"#)
        XCTAssert(app.buttons["Download"].waitForExistence(timeout: 10))
        shoot("clip-files")
        app.buttons["Download"].tap()
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Plan for spring.txt'")).firstMatch.waitForExistence(timeout: 10))
        shoot("clip-files-here")
    }

    @MainActor func testBigTextAndSideways() async throws {
        openFiles(size: "UICTContentSizeCategoryAccessibilityXL")
        item("Pictures").tap()
        XCTAssert(item("Beach.png").waitForExistence(timeout: 5))
        sleep(2)
        shoot("files-big")
        openFiles()
        XCUIDevice.shared.orientation = .landscapeLeft
        item("Pictures").tap()
        XCTAssert(item("Beach.png").waitForExistence(timeout: 5))
        sleep(2)
        shoot("files-sideways")
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testRichTextGoesThereAsRichText() async throws {
        open()
        UIPasteboard.general.items = [["public.utf8-plain-text": "Tomatoes", "public.html": "<b>Tomatoes</b>"]]
        app.buttons["Paste"].firstMatch.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        var there = ""
        for _ in 0..<20 where !there.contains("<b>") {
            try await Task.sleep(for: .milliseconds(250))
            there = String(decoding: try await ask("/test/clipboard/rich"), as: UTF8.self)
        }
        XCTAssert(there.contains("<b>Tomatoes") && there.contains(#""text":"Tomatoes""#), there)
    }
}
