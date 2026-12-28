import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Glass

struct HoldTests {
    @Test func heldAndLetGoItIsTyped() {
        var h = Hold()
        #expect(h.down(10) == .start)
        #expect(h.down(10.1) == .none)
        #expect(h.up(11) == .finish)
        #expect(h.state == .idle)
    }

    @Test func aShortPressIsNothingAndSaysHow() {
        var h = Hold()
        #expect(h.down(10) == .start)
        #expect(h.up(10.1) == .discard)
        #expect(h.waited() == .hint)
        #expect(h.waited() == .none)
    }

    @Test func twoTapsKeepItOnUntilTheNext() {
        var h = Hold()
        _ = h.down(10); _ = h.up(10.1)
        #expect(h.down(10.3) == .start)
        #expect(h.locked)
        #expect(h.up(10.4) == .none)
        #expect(h.waited() == .none)
        #expect(h.locked)
        #expect(h.down(20) == .finish)
        // Letting go of the tap that ended it.
        #expect(h.up(20.1) == .none)
        #expect(h.state == .idle)
    }

    @Test func twoSlowTapsAreTwoTaps() {
        var h = Hold()
        _ = h.down(10); _ = h.up(10.1)
        #expect(h.down(10.6) == .start)
        #expect(!h.locked)
    }

    @Test func slidAwayItNeverWas() {
        var h = Hold()
        _ = h.down(10)
        h.moved(CGSize(width: 30, height: -30))
        #expect(!h.away)
        h.moved(CGSize(width: 0, height: -90))
        #expect(h.away)
        // Back again in time.
        h.moved(CGSize(width: 0, height: -20))
        #expect(!h.away)
        h.moved(CGSize(width: -90, height: 0))
        #expect(h.up(12) == .discard)
        #expect(h.state == .idle && !h.away)
        // At once, too: no second tap is waited for.
        _ = h.down(20); h.moved(CGSize(width: 90, height: 0))
        #expect(h.up(20.1) == .discard)
        #expect(!h.tapped)
    }

    @Test func thoseWhoCannotHoldActivateItTwice() {
        var h = Hold()
        #expect(h.toggle() == .start)
        #expect(h.locked)
        #expect(h.toggle() == .finish)
        #expect(h.cancel() == .none)
        _ = h.toggle()
        #expect(h.cancel() == .discard)
    }

    @Test func aKeysTaps() {
        var h = Hold()
        #expect(h.tap(1) == .none)
        #expect(h.tap(1.2) == .start)
        #expect(h.locked)
        #expect(h.tap(5) == .finish)
    }
}

struct SpokenTests {
    @Test(arguments: [
        ("Um, so I think it works.", "So I think it works."),
        ("I, uh, think so.", "I think so."),
        ("It is, um, um, good", "It is good"),
        ("First, uh think", "First, think"),
        ("I was there, um.", "I was there."),
        ("Um.", ""),
        ("Done. Uh, next one", "Done. Next one"),
        ("Done. Um. Next one", "Done. Next one"),
        ("so uhm okay", "so okay"),
        ("Uhh... okay", "Okay"),
        // Inside words, and words of their own.
        ("The umbrella and the drummer hum", "The umbrella and the drummer hum"),
        ("Uh-huh, that's Uh-oh", "Uh-huh, that's Uh-oh"),
        ("Go to um.edu or ~/um", "Go to um.edu or ~/um"),
        ("The UM campus", "The UM campus"),
        ("maximum, minimum, um", "maximum, minimum"),
        ("👩‍💻 um yes", "👩‍💻 yes"),
        ("one\num, two", "one\ntwo"),
        ("", ""),
    ]) func fillers(_ heard: String, _ written: String) {
        #expect(Spoken.without(heard, language: "en-US") == written)
    }

    @Test func otherLanguagesKeepTheirWords() {
        #expect(Spoken.without("Um acht Uhr, er kommt um neun", language: "de-DE") == "Um acht Uhr, er kommt um neun")
        #expect(Spoken.without("Das ist, äh, gut", language: "de") == "Das ist gut")
        #expect(Spoken.without("Um dia, um carro", language: "pt-BR") == "Um dia, um carro")
        #expect(Spoken.without("Eh, qué tal", language: "es-ES") == "Eh, qué tal")
        #expect(Spoken.without("Euh, je pense", language: "fr-FR") == "Je pense")
        #expect(Spoken.without("um 株式会社", language: "ja-JP") == "um 株式会社")
    }

    @Test func theirOwnWordsAreSpelledTheirWay() {
        let words = ["GlassDesk", "kubectl", "gh-cli", "Zoë", "C"]
        #expect(Spoken.own("Restart glass desk, then Kubectl get pods", words) == "Restart GlassDesk, then kubectl get pods")
        #expect(Spoken.own("use GH CLI and zoe's glassdesk.", words) == "use gh-cli and Zoë's GlassDesk.")
        #expect(Spoken.own("glasses on the desk, c and C", words) == "glasses on the desk, c and C")
        #expect(Spoken.own("glass, desk", words) == "glass, desk")
        #expect(Spoken.own("nothing to do", []) == "nothing to do")
    }

    @Test func oneAfterAnother() {
        #expect(Spoken.after("d", "Next") == " Next")
        #expect(Spoken.after(".", "Next") == " Next")
        #expect(Spoken.after(nil, "Next") == "Next")
        #expect(Spoken.after("\n", "Next") == "Next")
        #expect(Spoken.after(" ", "Next") == "Next")
        #expect(Spoken.after("d", ", and") == ", and")
        #expect(Spoken.after("(", "Next") == "Next")
        #expect(Spoken.after("。", "次") == "次")
        #expect(Spoken.after("😀", "Next") == " Next")
    }
}

/// Says what the test tells it to, when it's told.
private final class Script: SpeechEngine, @unchecked Sendable {
    /// The settled words of each dictation, once its sound ends.
    var lines: [String]
    var live = "", slow = Duration.zero, failure: String?, wants: [SpeechWant] = []
    init(_ lines: [String]) { self.lines = lines }

    func languages() async -> [String] { ["en-US"] }
    func prepare(_ want: SpeechWant, progress: @escaping @Sendable (Double) -> Void) async throws { if let failure { throw Problem(failure) } }
    func hear(_ want: SpeechWant, _ sound: AsyncStream<Sound>) -> AsyncThrowingStream<Heard, any Error> {
        wants.append(want)
        let line = lines.isEmpty ? "" : lines.removeFirst(), live = live, slow = slow
        let (out, say) = AsyncThrowingStream.makeStream(of: Heard.self, throwing: (any Error).self)
        if !live.isEmpty { say.yield(Heard(tentative: live)) }
        let work = Task {
            for await _ in sound {}
            try? await Task.sleep(for: slow)
            if !line.isEmpty { say.yield(Heard(settled: line)) }
            say.finish()
        }
        say.onTermination = { _ in work.cancel() }
        return out
    }
}

private final class Mic: DictationMicrophone {
    var on = false, starts = 0
    var broken = false
    func listen(_ ear: Ear) async throws {
        if broken { throw Problem("no") }
        (on, starts) = (true, starts + 1)
        let loud = [Int16](repeating: 9000, count: 480)
        loud.withUnsafeBufferPointer { ear.take($0.baseAddress!, $0.count) }
    }
    func stopListening() { on = false }
}

@MainActor struct DictationToolTests {
    private let session: SessionModel
    private let tool: DictationTools
    private let mic = Mic()
    private let engine: Script
    private let settings: DictationSettings
    private let history: DictationHistory
    private final class Got { var typed: [String] = [] }
    private let got = Got()

    init() {
        let suite = "dictation-\(UUID())"
        settings = DictationSettings(UserDefaults(suiteName: suite)!)
        settings.language = "en-US"
        history = DictationHistory(URL.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory))
        engine = Script(["Hello there.", "And again."])
        session = SessionModel(Opening(id: "t", name: "Studio", target: Target(name: "Studio", dns: "test")))
        tool = DictationTools(session, speech: Speech(engine), settings: settings, history: history)
        tool.microphone = mic
        let got = got
        tool.write = { got.typed.append($0) }
        tool.connected(Abilities())
    }

    private func until(_ what: () -> Bool) async -> Bool {
        for _ in 0..<400 { if what() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return what()
    }
    private func hold(_ place: DictationTools.Place? = nil, _ ms: Int = 350) async {
        tool.down(place ?? tool.computer)
        try? await Task.sleep(for: .milliseconds(ms))
        tool.up()
    }

    @Test func holdSpeakLetGo() async {
        await hold()
        #expect(!mic.on)
        #expect(await until { got.typed == ["Hello there."] })
        #expect(tool.canUndo)
        #expect(history.items.map(\.text) == ["Hello there."])
        // The next one, right behind it.
        await hold()
        #expect(await until { got.typed == ["Hello there.", " And again."] })
        #expect(await until { tool.took != nil })
        print("fake engine, letting go to sending:", tool.took ?? .zero)
        #expect(tool.took! < .milliseconds(300))
    }

    @Test func elsewhereSinceThenNoSpace() async {
        await hold()
        #expect(await until { !got.typed.isEmpty })
        tool.touched()
        #expect(!tool.canUndo)
        await hold()
        #expect(await until { got.typed == ["Hello there.", "And again."] })
    }

    @Test func aTapTypesNothing() async {
        await hold(nil, 50)
        #expect(await until { session.toast?.text.hasPrefix("Hold to talk") == true })
        #expect(got.typed.isEmpty && history.items.isEmpty && !mic.on)
    }

    @Test func slidAwayTypesNothing() async {
        tool.down(tool.computer)
        try? await Task.sleep(for: .milliseconds(350))
        tool.moved(CGSize(width: 0, height: -100))
        tool.up()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(got.typed.isEmpty && history.items.isEmpty && !mic.on && tool.take == nil)
    }

    @Test func keptOnAndEnded() async {
        tool.toggle(tool.computer)
        #expect(await until { mic.on })
        #expect(tool.hold.locked)
        tool.finish()
        #expect(await until { got.typed == ["Hello there."] })
        #expect(!mic.on)
        tool.toggle(tool.computer)
        tool.cancel()
        #expect(tool.take == nil)
        #expect(got.typed.count == 1)
    }

    @Test func slowWordsStayInOrder() async {
        engine.slow = .milliseconds(300)
        await hold()
        engine.slow = .zero
        await hold()
        #expect(await until { got.typed == ["Hello there.", " And again."] })
    }

    @Test func wordsThatNeverSettleAreTypedAsTheyWere() async {
        (engine.live, engine.slow) = ("Hello the", .seconds(60))
        await hold()
        #expect(tool.ending != nil)
        #expect(await until { !got.typed.isEmpty })
        #expect(got.typed == ["Hello the"])
    }

    @Test func aPasswordFieldGetsNothingAndNothingIsKept() async {
        // Found out while speaking.
        tool.down(tool.computer)
        #expect(await until { mic.on })
        tool.focus(secret: true)
        #expect(tool.take == nil && !mic.on)
        // Found out while the last words settle.
        tool.focus(secret: false)
        engine.slow = .milliseconds(100)
        await hold()
        tool.focus(secret: true)
        try? await Task.sleep(for: .milliseconds(300))
        // Known before.
        await hold()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(got.typed.isEmpty && history.items.isEmpty)
        #expect(session.toast?.icon == "lock")
        // A field of this device's own is another matter.
        engine.lines = ["Mine"]
        var mine = ""
        await hold(DictationTools.Place(field: UUID()) { mine = $0 })
        #expect(await until { mine == "Mine" })
    }

    @Test func aLostConnectionKeepsTheWordsAndTypesNothing() async {
        engine.live = "Half a sen"
        tool.down(tool.computer)
        #expect(await until { tool.take?.heard.all == "Half a sen" })
        tool.disconnected()
        #expect(!mic.on && tool.take == nil)
        #expect(history.items.map(\.text) == ["Half a sen"])
        tool.up()
        // Let go of in time, but the computer went before the words had settled.
        tool.connected(Abilities())
        engine.slow = .milliseconds(150)
        await hold()
        tool.disconnected()
        tool.connected(Abilities())
        #expect(await until { history.items.count == 2 })
        #expect(got.typed.isEmpty)
    }

    @Test func leavingTheAppStopsIt() async {
        engine.live = "So far"
        tool.toggle(tool.computer)
        #expect(await until { mic.on && tool.take?.heard.all == "So far" })
        tool.went(.inactive)
        #expect(!mic.on && tool.take == nil && !tool.hold.locked)
        #expect(got.typed.isEmpty && history.items.map(\.text) == ["So far"])
    }

    @Test func notConnectedNothingListens() async {
        tool.disconnected()
        await hold()
        #expect(mic.starts == 0 && got.typed.isEmpty)
    }

    @Test func aBrokenMicrophoneSaysSo() async {
        mic.broken = true
        await hold()
        #expect(await until { session.toast?.icon == "mic.slash" })
        #expect(got.typed.isEmpty && tool.hold.state == .idle)
    }

    @Test func aLanguageThatDidNotComeSaysSo() async {
        engine.failure = "No connection."
        tool.speech.prepare(settings.want)
        #expect(await until { tool.speech.state == .failed("No connection.") })
        tool.down(tool.computer)
        #expect(tool.take == nil && session.toast?.text == "No connection.")
        // And tries again by itself.
        engine.failure = nil
        #expect(await until { tool.speech.state == .ready || { tool.speech.again(); return false }() })
    }

    @Test func ownWordsAndFillersAndNoHistory() async {
        engine.lines = ["Um, open glass desk"]
        settings.words = ["GlassDesk"]
        settings.keeps = false
        await hold()
        #expect(await until { got.typed == ["Open GlassDesk"] })
        #expect(engine.wants.last?.words == ["GlassDesk"])
        #expect(history.items.isEmpty)
    }

    @Test func returnAfterLeavesNothingToUndo() async {
        settings.pressesReturn = true
        await hold()
        #expect(await until { got.typed.count == 1 })
        #expect(!tool.canUndo)
        await hold()
        // A new line: no space.
        #expect(await until { got.typed == ["Hello there.", "And again."] })
    }

    @Test func theKeyTalksAloneAndIsItselfWithAnother() async {
        #expect(tool.key(.keyboardRightAlt, true))
        #expect(!tool.key(.keyboardRightGUI, true))
        try? await Task.sleep(for: .milliseconds(200))
        // With another key at once: only a modifier.
        #expect(mic.starts == 0)
        #expect(tool.key(.keyboardRightAlt, false))
        // Held.
        _ = tool.key(.keyboardRightAlt, true)
        #expect(await until { mic.on })
        try? await Task.sleep(for: .milliseconds(350))
        _ = tool.key(.keyboardRightAlt, false)
        #expect(await until { got.typed == ["Hello there."] })
        // Tapped twice.
        for _ in 0..<2 { _ = tool.key(.keyboardRightAlt, true); _ = tool.key(.keyboardRightAlt, false) }
        #expect(await until { tool.hold.locked && mic.on })
        settings.key = .none
        #expect(!tool.key(.keyboardRightAlt, true))
        tool.cancel()
    }

    @Test func theHistoryHoldsFiftyAndStaysOutOfBackups() async throws {
        for n in 1...60 { history.add("Line \(n)", computer: "Studio") }
        #expect(history.items.count == 50 && history.items.first?.text == "Line 60")
        #expect(history.found("line 59").count == 1)
        await history.written()
        let dir = URL.temporaryDirectory
        let mine = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isExcludedFromBackupKey]).filter { $0.lastPathComponent.hasPrefix("dictation-") && FileManager.default.fileExists(atPath: $0.appending(path: "history.json").path) }
        #expect(!mine.isEmpty)
        for d in mine { #expect(try d.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true) }
        history.clear()
        await history.written()
        #expect(history.items.isEmpty)
    }

    @Test func theMeterFollowsTheVoice() {
        let m = Meter()
        func hear(_ v: Int16) { [Int16](repeating: v, count: 240).withUnsafeBufferPointer { m.add($0) } }
        hear(20)
        #expect(m.level < 0.05)
        hear(8000)
        #expect(m.level > 0.8)
        hear(0)
        #expect(m.level > 0.5)
        for _ in 0..<400 { hear(0) }
        #expect(m.level < 0.05)
    }

    @Test func oneAudioSessionForAll() {
        let dictating = SoundUse(playing: true, dictation: true)
        #expect(dictating.category == .playAndRecord && dictating.mode == .default)
        #expect(!dictating.options.contains(.allowBluetoothHFP) && dictating.options.contains(.duckOthers))
        // In a call it stays the call's.
        #expect(SoundUse(playing: true, microphone: true, dictation: true).mode == .voiceChat)
    }
}

/// Into a draft, where its cursor is.
@MainActor struct DraftTests {
    @Test func atTheCursor() {
        let field = UITextView()
        func said(_ s: String, _ draft: String, _ at: Int, _ selected: Int = 0) -> String {
            field.text = draft
            field.selectedRange = NSRange(location: at, length: selected)
            field.write(s, at: field.selectedTextRange!)
            return field.text
        }
        #expect(said("a brand new", "Make test", 4) == "Make a brand new test")
        #expect(said("a brand new", "Make test", 5) == "Make a brand new test")
        #expect(said("Hello", "", 0) == "Hello")
        #expect(said("again", "Once more", 9) == "Once more again")
        #expect(said("all of it", "Make this now", 5, 4) == "Make all of it now")
        #expect(said("yes", "Well, .", 6) == "Well, yes.")
    }
}

/// Apple's own engine on a made-up voice: only where its language is there already (never in most
/// simulators). `TEST_RUNNER_GLASS_SPEECH=<48 kHz mono WAV>`.
struct RealSpeechTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GLASS_SPEECH"] != nil)) func theRealEngineHears() async throws {
        let file = try AVAudioFile(forReading: URL(filePath: ProcessInfo.processInfo.environment["GLASS_SPEECH"]!), commonFormat: .pcmFormatInt16, interleaved: true)
        let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: b)
        let engine = AppleSpeech(), want = SpeechWant(language: "en-US"), ear = Ear(Meter())
        try await engine.prepare(want) { _ in }
        ear.take(b.int16ChannelData![0], Int(b.frameLength))
        ear.finish()
        var heard = Heard()
        for try await h in engine.hear(want, ear.sound) { heard = h }
        print("heard:", heard.all)
        #expect(heard.all.localizedCaseInsensitiveContains("open the file"))
    }
}
