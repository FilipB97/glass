import XCTest

/// The microphone (a hum, `-GlassMic tone`), talking, the camera and what's playing, against a
/// test host.
final class SoundUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment
    @MainActor private lazy var app = XCUIApplication()
    private var host: String { environment["GLASS_HOST"] ?? "" }

    override func setUp() async throws {
        try XCTSkipIf(host.isEmpty, "No test host: run ios/e2e.sh")
        continueAfterFailure = false
        try await ask("/test/mic-missing?on=false", "POST")
    }

    @MainActor private func open(_ more: String...) {
        app.launchArguments = ["-GlassOpen", host, "-GlassToken", environment["GLASS_TOKEN"] ?? "", "-explained", "YES", "-ApplePersistenceIgnoreState", "YES", "-GlassMic", "tone"] + more
        app.launch()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        sleep(1)
    }

    @discardableResult
    private func ask(_ path: String, _ method: String = "GET") async throws -> Data {
        var r = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        r.httpMethod = method
        return try await URLSession.shared.data(for: r).0
    }

    private func records(_ kind: String) async throws -> [Any] {
        let all = try JSONSerialization.jsonObject(with: try await ask("/test/records?kind=\(kind)")) as? [String: Any]
        return all?["records"] as? [Any] ?? []
    }

    /// Until the computer wrote down more than `than`, or didn't.
    private func more(_ kind: String, than: Int) async throws -> Bool {
        for _ in 0..<20 {
            if try await records(kind).count > than { return true }
            try await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    private func quiet(_ kind: String) async throws -> Bool {
        try await Task.sleep(for: .milliseconds(700))
        let n = try await records(kind).count
        try await Task.sleep(for: .milliseconds(700))
        return try await records(kind).count == n
    }

    @MainActor private func shoot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        if let dir = environment["GLASS_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: URL(filePath: dir).appending(path: "sound-\(name).png"))
        }
        let kept = XCTAttachment(screenshot: shot)
        kept.name = name
        kept.lifetime = .keepAlways
        add(kept)
    }

    @MainActor private func sheet() {
        app.buttons["More"].firstMatch.tap()
        let line = app.buttons["Microphone and camera"]
        XCTAssert(line.waitForExistence(timeout: 5))
        sleep(1)
        line.tap()
        XCTAssert(app.navigationBars["Microphone and camera"].waitForExistence(timeout: 5))
        sleep(1)
    }

    @MainActor func testTalking() async throws {
        open()
        sheet()
        shoot("sheet")
        let (calls, sound) = (try await records("voice").count, try await records("mic").count)
        app.buttons["Talk to someone there"].tap()
        XCTAssert(app.buttons["Hang up"].waitForExistence(timeout: 5))
        let (rang, heard) = (try await more("voice", than: calls), try await more("mic", than: sound + 100))
        XCTAssert(rang && heard)
        sleep(1)
        shoot("call")
        // 240 samples and their header.
        let size = try await records("mic").last as? Int
        XCTAssertEqual(size, 496)
        app.buttons["Mute"].tap()
        XCTAssert(app.buttons["Unmute"].waitForExistence(timeout: 3))
        let muted = try await quiet("mic")
        XCTAssert(muted)
        app.buttons["Unmute"].tap()
        let again = try await more("mic", than: try await records("mic").count + 20)
        XCTAssert(again)
        // Looking something up isn't hanging up.
        XCUIDevice.shared.press(.home)
        sleep(3)
        let away = try await more("mic", than: try await records("mic").count + 100)
        XCTAssert(away)
        // Longer than a session without a call is kept, and nothing to see meanwhile.
        sleep(6)
        let unseen = try await records("video").last as? Bool
        XCTAssertEqual(unseen, false)
        let rung = try await records("voice").count
        app.activate()
        XCTAssert(app.buttons["Hang up"].waitForExistence(timeout: 5))
        sleep(1)
        let (seen, same) = (try await records("video").last as? Bool, try await records("voice").count)
        XCTAssertEqual(seen, true)
        XCTAssertEqual(same, rung)
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        shoot("call-sideways")
        XCUIDevice.shared.orientation = .portrait
        sleep(1)
        app.buttons["Hang up"].tap()
        XCTAssert(app.buttons["Hang up"].waitForNonExistence(timeout: 5))
        let over = try await quiet("mic")
        let last = try await records("voice").last as? Bool
        XCTAssert(over && last == false)
    }

    @MainActor func testTheMicrophoneStopsWhenTheAppIsLeft() async throws {
        try await ask("/test/mic-missing?on=true", "POST")
        open()
        sheet()
        app.buttons["Set up the microphone…"].tap()
        XCTAssert(app.buttons["Install"].waitForExistence(timeout: 3))
        shoot("install")
        app.buttons["Install"].tap()
        let asked = try await more("micInstall", than: 0)
        XCTAssert(asked)
        sleep(3)
        sheet()
        let before = try await records("mic").count
        app.switches.matching(NSPredicate(format: "label ENDSWITH 'microphone'")).firstMatch.switches.firstMatch.tap()
        let on = try await more("mic", than: before + 50)
        XCTAssert(on)
        app.navigationBars.buttons["Done"].tap()
        XCTAssert(app.buttons["Turn the microphone off"].waitForExistence(timeout: 3))
        shoot("microphone")
        XCUIDevice.shared.press(.home)
        // (An iPad tells the app a little later that it was left.)
        var off = false
        let left = Date.now
        while !off, Date.now.timeIntervalSince(left) < 6 { off = try await quiet("mic") }
        XCTAssert(off)
        print("glass: the microphone stopped within \(Date.now.timeIntervalSince(left)) s")
        app.activate()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Turn the microphone off"].exists)
    }

    @MainActor func testTheCameraAndWhatsPlaying() async throws {
        open("-showsPlayer", "YES", "-playerCorner", "bottomLeading", "-cameraCorner", "topTrailing")
        // It says so a few seconds in.
        let pause = app.buttons["Pause"].firstMatch
        XCTAssert(pause.waitForExistence(timeout: 10))
        shoot("playing")
        pause.tap()
        let paused = try await more("media", than: 0)
        let first = try await records("media").last as? String
        XCTAssert(paused && first == "pause")
        XCTAssert(app.buttons["Play"].firstMatch.waitForExistence(timeout: 3))
        sheet()
        app.switches["Show its camera"].switches.firstMatch.tap()
        let picture = app.images.matching(NSPredicate(format: "label ENDSWITH 'camera'")).firstMatch
        XCTAssert(picture.waitForExistence(timeout: 5))
        sleep(1)
        shoot("camera")
        let was = picture.frame
        picture.press(forDuration: 0.1, thenDragTo: app.buttons["Disconnect"].firstMatch)
        sleep(1)
        XCTAssertLessThan(picture.frame.midX, was.midX)
        app.buttons["Close the camera"].tap()
        XCTAssert(picture.waitForNonExistence(timeout: 3))
        sleep(1)
        let seen = try await records("camera").last as? Bool
        XCTAssertEqual(seen, false)
    }

    /// (That there's a window, and pixels for it. What's in it only a real device shows.)
    @MainActor func testPictureInPicture() async throws {
        // Its sound goes on away from the screen; its picture only for the small window.
        open("-soundInBackground", "YES")
        sheet()
        app.swipeUp()
        sleep(1)
        shoot("sheet-lower")
        let start = app.buttons["Picture in Picture"]
        try XCTSkipUnless(start.exists, "This simulator has no Picture in Picture")
        start.tap()
        sleep(4)
        shoot("pip-here")
        XCUIDevice.shared.press(.home)
        sleep(3)
        shoot("pip")
        let with = try await records("video").last as? Bool
        XCTAssertNotEqual(with, false)
        app.activate()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 10))
        app.terminate()
        open("-soundInBackground", "YES")
        XCUIDevice.shared.press(.home)
        sleep(3)
        let without = try await records("video").last as? Bool
        XCTAssertEqual(without, false)
    }
}
