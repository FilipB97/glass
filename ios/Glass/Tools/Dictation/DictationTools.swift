import AVFoundation
import SwiftUI

/// How someone wants their dictation, on this device.
@Observable
final class DictationSettings {
    static let shared = DictationSettings(.standard)
    @ObservationIgnored private let defaults: UserDefaults

    /// Nil: this device's.
    var language: String? { didSet { defaults.set(language, forKey: "dictationLanguage") } }
    var words: [String] { didSet { defaults.set(words, forKey: "dictationWords") } }
    var removesFillers: Bool { didSet { defaults.set(removesFillers, forKey: "dictationFillers") } }
    var pressesReturn: Bool { didSet { defaults.set(pressesReturn, forKey: "dictationReturn") } }
    var keeps: Bool { didSet { defaults.set(keeps, forKey: "dictationHistory") } }
    var key: TalkKey { didSet { defaults.set(key.rawValue, forKey: "dictationKey") } }
    /// It was used: worth having ready.
    @ObservationIgnored var used: Bool {
        get { defaults.bool(forKey: "dictationUsed") }
        set { defaults.set(newValue, forKey: "dictationUsed") }
    }

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        language = defaults.string(forKey: "dictationLanguage")
        words = defaults.stringArray(forKey: "dictationWords") ?? []
        removesFillers = defaults.object(forKey: "dictationFillers") as? Bool ?? true
        pressesReturn = defaults.bool(forKey: "dictationReturn")
        keeps = defaults.object(forKey: "dictationHistory") as? Bool ?? true
        key = defaults.string(forKey: "dictationKey").flatMap(TalkKey.init) ?? .option
    }

    static var device: String { Locale.preferredLanguages.first ?? Locale.current.identifier(.bcp47) }
    var want: SpeechWant { SpeechWant(language: language ?? Self.device, words: words) }
}

/// The microphone, as dictation uses it.
protocol DictationMicrophone: AnyObject {
    func listen(_ ear: Ear) async throws
    func stopListening()
}
extension SoundTools: DictationMicrophone {}

/// Hold, speak, let go: what was said is typed where the computer's cursor is.
@Observable
final class DictationTools: SessionTool {
    /// The open session's, for the Action button and Siri.
    @ObservationIgnored private(set) static weak var current: DictationTools?
    /// The last words have this long to settle after letting go.
    private static let patience = 2.0
    private static let undoTime = 6.0

    /// Where the words go.
    struct Place {
        /// Nil: the computer.
        var field: UUID?
        var write: (String) -> Void
    }

    /// One dictation, from pressing to being written.
    @Observable
    final class Take {
        let field: UUID?
        fileprivate(set) var heard = Heard()
        fileprivate(set) var failed = false
        @ObservationIgnored fileprivate let place: Place
        @ObservationIgnored fileprivate let want: SpeechWant
        @ObservationIgnored fileprivate let ear: Ear
        @ObservationIgnored fileprivate var reading: Task<Void, Never>?

        fileprivate init(_ place: Place, _ want: SpeechWant, _ meter: Meter) {
            (self.place, self.want, field, ear) = (place, want, place.field, Ear(meter))
        }
    }

    private(set) var hold = Hold()
    /// Being spoken.
    private(set) var take: Take?
    /// Let go of, and not written yet.
    private(set) var ending: Take?
    /// What was typed can be taken back, for a moment.
    private(set) var canUndo = false
    /// They wanted to speak, and the language isn't there yet.
    private(set) var waits = false
    /// The computer's cursor is in the lower half of what's shown.
    private(set) var caretLow = false
    private(set) var online = false

    let meter = Meter()
    let speech: Speech
    let settings: DictationSettings
    let history: DictationHistory
    @ObservationIgnored unowned let session: SessionModel
    /// Nil: the session's own.
    @ObservationIgnored var microphone: (any DictationMicrophone)?
    /// What's typed, and what's pressed; tests look here.
    @ObservationIgnored lazy var write: (String) -> Void = { [unowned self] in session.write($0) }
    /// How long the last one took from letting go to being sent.
    @ObservationIgnored private(set) var took: Duration?
    var now: Double { CACurrentMediaTime() }

    /// Something of it is over the session, not next to a field.
    var shows: Bool { canUndo || [take, ending].contains { $0 != nil && $0?.field == nil } }

    /// The computer's keyboard is in a password field.
    @ObservationIgnored private var secret = false
    /// The end of what was dictated just before, if nothing was done there since.
    @ObservationIgnored private var tail: Character?
    /// Counts connections: words for one aren't typed into the next.
    @ObservationIgnored private var era = 0
    @ObservationIgnored private var last: Task<Void, Never>?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var undoing: Task<Void, Never>?
    @ObservationIgnored private var watching: (any NSObjectProtocol)?
    // The key that's held to talk.
    @ObservationIgnored private var pressing: Task<Void, Never>?
    @ObservationIgnored private var keyDown = false
    @ObservationIgnored private var keyChord = false

    init(_ session: SessionModel, speech: Speech = .shared, settings: DictationSettings = .shared, history: DictationHistory = .shared) {
        (self.session, self.speech, self.settings, self.history) = (session, speech, settings, history)
    }

    /// Only for those who may type there.
    var offered: Bool { session.canInput }
    var computer: Place { Place(field: nil) { [unowned self] in write($0) } }

    // MARK: Pressed, held, let go

    /// `at`: when the finger did it, however late that's heard of here.
    func down(_ place: Place, at: Double? = nil) {
        guard offered, online else { return }
        waiting?.cancel()
        act(hold.down(at ?? now), place)
    }
    func moved(_ by: CGSize) {
        var to = hold
        to.moved(by)
        if to != hold { hold = to }
    }
    func up(at: Double? = nil) { act(hold.up(at ?? now), nil) }
    /// Once to start and once to stop, for those who can't hold.
    func toggle(_ place: Place) {
        guard offered, online else { return }
        waiting?.cancel()
        act(hold.toggle(), place)
    }
    func finish() { if hold.locked { act(hold.toggle(), nil) } }
    func cancel() { act(hold.cancel(), nil) }

    private func act(_ act: Hold.Act, _ place: Place?) {
        switch act {
        case .none: break
        case .start: if let place { start(place) }
        case .finish: end()
        case .discard:
            discard()
            guard hold.tapped else { break }
            wait()
        case .hint: session.say("Hold to talk, or tap twice to keep it on", "mic")
        }
    }

    /// For the second tap.
    private func wait(hint: Bool = true) {
        waiting?.cancel()
        waiting = Task {
            // A little longer: a tap in time may be heard of late.
            try? await Task.sleep(for: .seconds(Hold.again + 0.15))
            guard !Task.isCancelled else { return }
            let next = hold.waited()
            if hint { act(next, nil) }
        }
    }

    private func start(_ place: Place) {
        settings.used = true
        guard allowed() else { return _ = hold.cancel() }
        let want = settings.want
        if case .failed(let why) = speech.state, speech.want == want {
            _ = hold.cancel()
            session.say(why, "mic.slash")
            // Another go, for the next time.
            return speech.again()
        }
        speech.prepare(want)
        if case .getting = speech.state {
            waits = true
            return _ = hold.cancel()
        }
        // The last one's sound is over; its words may still be on their way, and go first.
        take.map(drop)
        let take = Take(place, want, meter)
        (self.take, waits, canUndo) = (take, false, false)
        if place.field == nil {
            // The cursor may have moved since the last click or key. It says so long before
            // anything is let go of; until then what it said last holds.
            session.control(["t": "watchTextFocus", "on": true, "caret": true, "look": true])
        }
        watch()
        let heard = speech.engine.hear(want, take.ear.sound)
        take.reading = Task {
            do {
                for try await h in heard where h != take.heard { take.heard = h }
            } catch {
                take.failed = true
                print("glass: dictation: \(error)")
            }
        }
        let microphone = microphone ?? session.tools.sound
        Task {
            do {
                try await microphone.listen(take.ear)
                guard self.take === take else { return }
                Self.felt(start: true)
                // Found out only now that there's something to get first.
                if case .getting = speech.state { waits = true; cancel() }
            } catch {
                guard self.take === take else { return }
                print("glass: dictation: \(error)")
                cancel()
                session.say("Couldn’t turn the microphone on", "mic.slash")
            }
        }
    }

    /// iOS asks once. A press that made it ask isn't one to speak into: the question took it.
    private func allowed() -> Bool {
        #if DEBUG
        if Microphone.fake || microphone != nil { return true }
        #endif
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied:
            session.say("Allow the microphone for Glass in Settings first", "mic.slash")
        default:
            Task {
                guard await Microphone.allowed() else { return session.say("Dictation needs the microphone", "mic.slash") }
                speech.prepare(settings.want)
                session.say("Now hold the microphone and speak", "mic")
            }
        }
        return false
    }

    /// The language came, or didn't.
    func waited() {
        guard waits else { return }
        switch speech.state {
        case .ready: session.say("Dictation is ready: hold to talk", "mic")
        case .failed(let why): session.say(why, "mic.slash")
        case .getting, .unknown: return
        }
        waits = false
    }

    private func quiet(_ take: Take) {
        take.ear.finish()
        (microphone ?? session.tools.sound).stopListening()
    }

    /// As if it never was.
    private func discard() {
        guard let take else { return }
        self.take = nil
        quiet(take)
        take.reading?.cancel()
        if !hold.tapped { Self.felt(start: false) }
    }

    /// Let go: what's left settles, and it's written.
    private func end() {
        guard let take else { return }
        let released = ContinuousClock.now, era = era
        self.take = nil
        ending = take
        quiet(take)
        Self.felt(start: false)
        last = Task { [before = last] in
            await before?.value
            let limit = Task {
                try? await Task.sleep(for: .seconds(Self.patience))
                if !Task.isCancelled { take.reading?.cancel() }
            }
            await take.reading?.value
            limit.cancel()
            if ending === take { ending = nil }
            deliver(take, era)
            took = .now - released
            #if DEBUG
            print("glass: dictation: \(took!) from letting go to sending it")
            #endif
        }
    }

    private func said(_ take: Take) -> String {
        Spoken.written(take.heard.all, language: take.want.language, fillers: settings.removesFillers, words: take.want.words)
    }

    private func deliver(_ take: Take, _ era: Int) {
        let text = said(take)
        guard !text.isEmpty else {
            if take.failed { session.say("Dictation didn’t work this time. Try again.", "mic.slash") }
            return
        }
        guard take.field == nil else {
            keep(text)
            return take.place.write(text)
        }
        if secret { return session.say(Self.secretText, "lock") }
        guard era == self.era, online, session.canInput else {
            keep(text)
            return session.say(stopped(online ? "Glass was left" : "The connection was lost"), "mic.slash")
        }
        keep(text)
        take.place.write(Spoken.after(tail, text))
        tail = text.last
        if settings.pressesReturn {
            // Sent, most likely: there's nothing to take back.
            session.enter()
            tail = nil
        } else {
            offerUndo()
        }
    }

    private func keep(_ text: String) { if settings.keeps { history.add(text, computer: session.name) } }

    private static let secretText = "That’s a password field: dictation doesn’t type there"

    private func refuse() {
        cancel()
        session.say(Self.secretText, "lock")
    }

    private static func felt(start: Bool) {
        UIImpactFeedbackGenerator(style: start ? .medium : .light).impactOccurred()
    }

    // MARK: Taking it back

    private func offerUndo() {
        canUndo = true
        undoing?.cancel()
        undoing = Task {
            // Those who look for it with VoiceOver have longer.
            try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 20 : Self.undoTime))
            if !Task.isCancelled { canUndo = false }
        }
    }

    func undo() {
        guard canUndo, online else { return }
        canUndo = false
        session.with([session.mac ? Key.command : Key.control, Key.letter("z")]) {}
        UIAccessibility.post(notification: .announcement, argument: "Undone")
    }

    /// Something else was done there: the cursor may be anywhere, and undoing would undo that.
    func touched() {
        tail = nil
        if canUndo { canUndo = false }
    }

    // MARK: What the computer says

    func focus(secret: Bool) {
        self.secret = secret
        if secret, let take, take.field == nil { refuse() }
    }

    func caret(at y: CGFloat) {
        // Not back and forth for a line.
        let low = caretLow ? y > 0.45 : y > 0.55
        if low != caretLow { caretLow = low }
    }

    func connected(_ welcome: Abilities) {
        era += 1
        (online, secret, tail) = (true, false, nil)
        Self.current = self
        // Whoever dictates finds it ready.
        if offered, settings.used { speech.prepare(settings.want) }
    }

    func disconnected() {
        era += 1
        online = false
        touched()
        stop("The connection was lost")
    }

    func leaving() {
        era += 1
        online = false
        stop(nil)
        if Self.current === self { Self.current = nil }
        [waiting, undoing, pressing].forEach { $0?.cancel() }
        watching.map(NotificationCenter.default.removeObserver)
        watching = nil
    }

    func went(_ phase: ScenePhase) {
        guard phase != .active else { return }
        // Nothing listens on a device that's put away, and nothing is typed by it.
        if phase == .background { era += 1 }
        (keyDown, keyChord) = (false, false)
        stop("Glass was left")
    }

    // MARK: Stopped by something else

    /// What was understood so far is kept, not typed: by now that may be somewhere else.
    private func stop(_ why: String?) {
        pressing?.cancel()
        _ = hold.cancel()
        guard let take else { return }
        self.take = nil
        let text = said(take)
        drop(take)
        guard !text.isEmpty, take.field != nil || !secret else { return }
        keep(text)
        if let why { session.say(stopped(why), "mic.slash") }
    }

    private func drop(_ take: Take) {
        quiet(take)
        take.reading?.cancel()
    }

    private func stopped(_ why: String) -> String {
        why + (settings.keeps ? ". What you said is in Dictation’s history" : ": what you said wasn’t typed")
    }

    /// A phone call, or Siri.
    private func watch() {
        guard watching == nil else { return }
        watching = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.stop("Something else needed the microphone") }
        }
    }

    // MARK: A real keyboard

    /// The ones that aren't for talking.
    func keys(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        guard settings.key != .none else { return presses }
        return presses.filter { !key($0.key?.keyCode, down) }
    }

    /// True: it was the one for talking, and doesn't go to the computer.
    func key(_ usage: UIKeyboardHIDUsage?, _ down: Bool) -> Bool {
        guard let usage, let mine = settings.key.usage, let code = Key.of(mine), offered else { return false }
        if usage == mine {
            if down { keyPressed() } else { keyReleased(code) }
            return true
        }
        // With another key it's only a modifier, as an @ needs on many keyboards.
        guard down, keyDown, !keyChord else { return false }
        if pressing != nil {
            pressing?.cancel()
            pressing = nil
        } else if case .held(let since) = hold.state, now - since < 1 {
            cancel()
        } else {
            return false
        }
        keyChord = true
        session.hardware.press(code)
        return false
    }

    private func keyPressed() {
        guard !keyDown else { return }
        keyDown = true
        // The tap that ends it, or the second one that keeps it on.
        if hold.locked || hold.tapped { return self.down(computer) }
        pressing = Task {
            // Long enough to see whether another key follows, and shorter than taking a breath.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            pressing = nil
            self.down(computer)
        }
    }

    private func keyReleased(_ code: Int32) {
        keyDown = false
        if keyChord {
            keyChord = false
            return session.hardware.release(code)
        }
        guard pressing == nil else {
            pressing?.cancel()
            pressing = nil
            _ = hold.tap(now)
            // A stray press of a key says nothing.
            return wait(hint: false)
        }
        up()
    }
}

extension SessionModel {
    /// Words that were spoken: as they are, whatever keys are held here, and past the clipboard.
    func write(_ text: String) {
        guard canInput, id != 0 else { return }
        hardware.letGo()
        // The on-screen keyboard doesn't know of them, and can't go back over them.
        keys.forget()
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { enter() }
            if !line.isEmpty { glass_text(id, String(line)) }
        }
    }

    /// Return, without the keys held in the key row.
    func enter() { with([Key.enter]) {} }
}

struct DictationMenu: View {
    let tool: DictationTools

    var body: some View {
        if tool.offered { Button("Dictation", systemImage: "mic") { tool.session.tools.sheet = .dictation } }
    }
}
