import AVFoundation
import SwiftUI

/// The microphone, talking, the camera, and what's playing.
@Observable
final class SoundTools: SessionTool {
    /// What the microphone is on for. One at a time: in a call it's the person who hears it, not
    /// the apps.
    enum Use: Equatable {
        case off, apps
        case call(since: Date)

        var isCall: Bool { if case .call = self { true } else { false } }
        /// What the computer calls it.
        fileprivate var word: String? { self == .off ? nil : isCall ? "voice" : "mic" }
    }
    /// A call whose connection hasn't come back by now is over.
    private static let patience = 30.0

    private(set) var use = Use.off
    /// On its way to that: asking for the microphone, or starting it.
    private(set) var starting: Use?
    private(set) var muted = false
    /// A phone call or Siri has the microphone.
    private(set) var paused = false
    /// The person said no to the microphone: only the Settings app changes that.
    private(set) var denied = false
    private(set) var connected = false

    private(set) var micReady = false
    /// It needs a driver first, and this device may put one there.
    private(set) var canInstall = false
    private(set) var installing = false
    private(set) var canTalk = false
    private(set) var canSee = false

    let camera = Camera()
    let player = Player()
    let pip = PictureInPicture()

    /// Its sound goes on while this device does something else.
    var background = UserDefaults.standard.bool(forKey: "soundInBackground") {
        didSet { UserDefaults.standard.set(background, forKey: "soundInBackground"); playerChanged() }
    }
    /// Its screen comes along, in a small window.
    var pictureAway = UserDefaults.standard.bool(forKey: "pictureAway") {
        didSet { UserDefaults.standard.set(pictureAway, forKey: "pictureAway"); pip.ready(session.screen.video, itself: pictureAway) }
    }
    /// The control for what's playing, over the picture.
    var showsPlayer = UserDefaults.standard.object(forKey: "showsPlayer") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsPlayer, forKey: "showsPlayer") }
    }

    @ObservationIgnored unowned let session: SessionModel
    @ObservationIgnored private let mic = Microphone()
    @ObservationIgnored private lazy var lockScreen = LockScreen { [weak self] in self?.media($0, $1) }
    /// Counts what was asked for: only the last of it happens.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var givingUp: Task<Void, Never>?
    @ObservationIgnored private var restarting: Task<Void, Never>?
    @ObservationIgnored private var watching: [any NSObjectProtocol] = []
    @ObservationIgnored private var lastAudio: SoundUse?

    init(_ session: SessionModel) {
        self.session = session
        player.changed = { [weak self] in self?.playerChanged() }
        pip.changed = { [weak self] in self?.pipChanged() }
        pip.sized = { [weak self] size in
            guard let self else { return }
            // No more is sent than the small window shows; and all of it again after.
            if let size { self.session.control(["t": "viewport", "streams": [[Int(size.width), Int(size.height)]]]) } else { self.session.screen.sayAgain() }
        }
        pip.held = { [weak self] in self?.session.say("Picture in Picture starts when you leave Glass", "pip") }
        pip.failed = { [weak self] in self?.session.say("Couldn’t start Picture in Picture", "pip") }
    }

    /// What the menu and the sheet call it all: what this computer has of it.
    var title: String { canSee ? "Microphone and camera" : micReady || canInstall ? "Microphone and media" : "Media" }

    @ObservationIgnored private(set) var playerFirst = false

    func open(player: Bool = false) {
        playerFirst = player
        session.tools.sheet = .sound
    }

    // MARK: What this device's sound is for

    var audio: SoundUse {
        SoundUse(playing: session.sound || pip.showing, microphone: use != .off || starting != nil, alone: background && session.sound && player.now != nil, dictation: listening)
    }

    /// It's heard though it isn't on the screen.
    var goesOn: Bool { use.isCall || pip.showing || (background && session.sound) }

    /// Tells iOS, if it's something else than before.
    private func settleAudio() {
        guard use == .off, starting == nil, !listening, audio != lastAudio else { return }
        lastAudio = audio
        try? audio.apply()
    }

    /// The speakers start over: what they play through changed under them.
    private func soundAgain() {
        guard session.sound, !listening, session.id != 0, session.inFront || goesOn else { return }
        glass_sound(session.id, false)
        glass_sound(session.id, true)
    }

    // MARK: The microphone

    func turn(_ to: Use) {
        guard to != use || starting != nil else { return }
        asked += 1
        starting = nil
        guard to != .off else { return stop() }
        guard connected else { return }
        let mine = asked
        starting = to
        if to.isCall, !session.sound { session.sound = true }
        Task {
            let yes = await Microphone.allowed()
            guard mine == asked else { return }
            denied = !yes
            guard yes else {
                starting = nil
                return session.say("Allow the microphone for Glass in Settings first", "mic.slash")
            }
            do {
                try await mic.start(audio)
                // Turned off again meanwhile: whatever turned it off stops it, or did.
                guard mine == asked else { return }
                let was = use
                (use, starting, paused) = (to.isCall ? .call(since: .now) : to, nil, false)
                mute(false)
                tell(was, use)
                UIAccessibility.post(notification: .announcement, argument: to.isCall ? "Call started" : "Microphone on")
                soundAgain()
            } catch {
                guard mine == asked else { return }
                starting = nil
                print("glass: microphone: \(error)")
                session.say("Couldn’t turn the microphone on", "mic.slash")
                stop()
            }
        }
    }

    private func stop() {
        let was = use
        (use, starting, paused) = (.off, nil, false)
        mute(false)
        tell(was, .off)
        givingUp?.cancel()
        restarting?.cancel()
        let (mine, audio) = (asked, audio)
        lastAudio = audio
        Task {
            // Someone's dictating: that goes on without the rest.
            if listening { try? await mic.start(audio) } else { await mic.stop(then: audio) }
            if mine == asked { soundAgain() }
        }
        if was != .off { UIAccessibility.post(notification: .announcement, argument: was.isCall ? "Call ended" : "Microphone off") }
        // A call kept it going while it wasn't on the screen.
        session.settle()
    }

    /// What the computer is told, in order. It listens for one at a time.
    static func words(_ from: Use, _ to: Use) -> [(t: String, on: Bool)] {
        guard from.word != to.word else { return [] }
        return [from.word.map { ($0, false) }, to.word.map { ($0, true) }].compactMap { $0 }
    }

    private func tell(_ from: Use, _ to: Use) {
        for w in Self.words(from, to) { session.control(["t": w.t, "on": w.on]) }
    }

    func mute(_ on: Bool) {
        if muted != on { muted = on }
        // So AirPods know which way their own button goes.
        #if DEBUG
        if !Microphone.fake { try? AVAudioApplication.shared.setInputMuted(on) }
        #else
        try? AVAudioApplication.shared.setInputMuted(on)
        #endif
        openGate()
    }

    private func openGate() {
        mic.gate.to.store(use != .off && !muted && !paused && !listening && connected ? session.id : 0, ordering: .relaxed)
    }

    /// After a phone call, another microphone, or iOS's sound starting over.
    private func again() {
        restarting?.cancel()
        guard use != .off || listening else {
            lastAudio = nil
            settleAudio()
            return soundAgain()
        }
        let mine = asked
        restarting = Task {
            do {
                try await mic.start(audio)
                guard mine == asked else { return }
                paused = false
            } catch {
                guard mine == asked else { return }
                // It's taken still: tried again when the app is next in front.
                paused = true
            }
            openGate()
            soundAgain()
        }
    }

    // MARK: Dictation

    /// The microphone is lent for words written here. They don't go to the computer as sound, and
    /// it's quiet meanwhile.
    @ObservationIgnored private(set) var listening = false

    func listen(_ ear: Ear) async throws {
        listening = true
        mic.ear.set(ear)
        openGate()
        if session.sound, session.id != 0 { glass_sound(session.id, false) }
        // On already: it's listened to as it is.
        guard use == .off, starting == nil else { return }
        try await mic.start(audio)
    }

    /// As it was before.
    func stopListening() {
        guard listening else { return }
        listening = false
        mic.ear.set(nil)
        openGate()
        guard use == .off, starting == nil else { return soundAgain() }
        let audio = audio
        lastAudio = audio
        Task {
            // The next one began meanwhile, or the microphone was turned on.
            guard !listening, use == .off, starting == nil else { return }
            await mic.stop(then: audio)
            soundAgain()
        }
    }

    func install() {
        installing = true
        session.control(["t": "micInstall"])
        session.say("Type the password on \(session.name)’s screen", "lock")
    }

    // MARK: What iOS says

    private func watch() {
        guard watching.isEmpty else { return }
        func on(_ name: Notification.Name, _ act: @escaping @MainActor (_ began: Bool) -> Void) {
            watching.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                MainActor.assumeIsolated { act(began) }
            })
        }
        on(AVAudioSession.interruptionNotification) { [weak self] began in
            guard let self else { return }
            guard began else { return again() }
            guard use != .off else { return }
            paused = true
            openGate()
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in self?.again() }
        on(.AVAudioEngineConfigurationChange) { [weak self] _ in
            guard let self, use != .off || listening, !paused else { return }
            restarting?.cancel()
            restarting = Task {
                // AirPods come in several steps.
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled, use != .off || listening, await mic.stopped { again() }
            }
        }
        on(AVAudioApplication.inputMuteStateChangeNotification) { [weak self] _ in
            guard let self, use != .off, muted != AVAudioApplication.shared.isInputMuted else { return }
            muted.toggle()
            openGate()
        }
    }

    // MARK: The session

    func connected(_ welcome: Abilities) {
        connected = true
        givingUp?.cancel()
        watch()
        let input = session.canInput
        micReady = welcome.has("mic") && input
        canInstall = !micReady && welcome.has("mic_install") && input
        installing = installing && canInstall
        canTalk = welcome.has("voice") && input
        canSee = welcome.owns("camera")
        // What was on goes on, where it still can.
        if use.isCall ? !canTalk : use == .apps && !micReady {
            turn(.off)
        } else {
            tell(.off, use)
        }
        openGate()
        if camera.on { canSee ? session.control(["t": "camera", "on": session.inFront]) : camera.stop() }
        player.connected()
        if pictureAway { pip.ready(session.screen.video, itself: true) }
    }

    func disconnected() {
        connected = false
        openGate()
        if starting != nil { turn(.off) }
        guard use != .off || pip.showing else { return }
        givingUp?.cancel()
        if session.status == .refused { return giveUp() }
        givingUp = Task {
            try? await Task.sleep(for: .seconds(Self.patience))
            if !Task.isCancelled { giveUp() }
        }
    }

    private func giveUp() {
        let was = use
        if was != .off { turn(.off) }
        pip.stop()
        if was != .off { session.say(was.isCall ? "The call ended: the connection was lost" : "The microphone is off: the connection was lost", "mic.slash") }
    }

    /// The session is over, connected or not. Nothing here asks it for anything after this.
    func leaving() {
        asked += 1
        tell(use, .off)
        if camera.on { see(false) }
        (use, starting, connected) = (.off, nil, false)
        mic.gate.to.store(0, ordering: .relaxed)
        givingUp?.cancel()
        restarting?.cancel()
        watching.forEach(NotificationCenter.default.removeObserver)
        watching = []
        player.changed = {}
        player.clear()
        lockScreen.show(nil, nil, computer: "", controls: false)
        pip.changed = {}
        pip.sized = { _ in }
        pip.held = {}
        pip.failed = {}
        pip.leave()
        Task { [mic] in await mic.stop(then: SoundUse()) }
    }

    func got(_ m: ToolMessage) {
        switch m.t {
        case "nowPlaying": player.got(m)
        case "camera": camera.got(m)
        case "micReady":
            (micReady, canInstall, installing) = (session.canInput, false, false)
            session.say("The microphone works on \(session.name) now", "mic")
        default: break
        }
    }

    /// Something didn't work there; maybe this.
    func failed(_ why: String) {
        let why = why.lowercased()
        if camera.on, why.contains("camera") { camera.stop() }
        if why.hasPrefix("couldn't set up the microphone") { installing = false }
        else if use.isCall, !why.hasPrefix("they can hear you"), ["talking with", "voice unit", "microphone", "speakers"].contains(where: why.contains) { turn(.off) }
    }

    func went(_ phase: ScenePhase) {
        switch phase {
        case .background:
            // Apps there don't listen in on a device that's in a pocket. A call is another
            // matter: nobody hangs up by looking something up.
            if use == .apps || starting != nil { turn(.off) }
            if camera.on { session.control(["t": "camera", "on": false]) }
        case .active:
            if paused { again() }
            if camera.on, connected { session.control(["t": "camera", "on": true]) }
        default: break
        }
    }

    // MARK: The camera

    func see(_ on: Bool) {
        guard on != camera.on else { return }
        if on { camera.start() } else { camera.stop() }
        session.control(["t": "camera", "on": on])
    }

    // MARK: What's playing

    /// `play`, `pause`, `toggle`, `next`, `previous`, `seek`.
    func media(_ action: String, _ to: Double? = nil) {
        guard session.canInput, let now = player.now else { return }
        let action = action == "toggle" ? now.isPlaying ? "pause" : "play" : action
        var m: [String: Any] = ["t": "media", "action": action]
        if let to { m["position"] = to }
        session.control(m)
        player.did(action, to)
    }

    private func playerChanged() {
        settleAudio()
        // Only the app that has the sound to itself is shown there; see `SoundUse.alone`.
        lockScreen.show(audio.alone ? player.now : nil, player.picture, computer: session.name, controls: session.canInput)
    }

    /// Its sound was turned on or off here.
    func soundChanged() { playerChanged() }

    // MARK: Picture in Picture

    func startPicture() {
        lastAudio = nil
        // iOS takes only a playing app's picture.
        var a = audio
        a.playing = true
        try? a.apply()
        pip.start(session.screen.video)
    }

    private func pipChanged() {
        settleAudio()
        session.settle()
    }
}

/// The computer's camera, a few pictures a second.
@Observable
final class Camera {
    private(set) var on = false
    private(set) var picture: UIImage?
    @ObservationIgnored private var drawing = false
    @ObservationIgnored private var next: ToolMessage?

    private nonisolated struct Picture: Decodable { var jpeg: Data }

    func start() { on = true }
    func stop() { (on, picture, next) = (false, nil, nil) }

    /// Only the newest is worth drawing.
    func got(_ m: ToolMessage) {
        guard on else { return }
        next = m
        guard !drawing else { return }
        drawing = true
        Task {
            while let m = next {
                next = nil
                let image = await Native.off { m.read(Picture.self).flatMap { UIImage(data: $0.jpeg)?.preparingForDisplay() } }
                if on, let image { picture = image }
            }
            drawing = false
        }
    }
}

struct SoundMenu: View {
    let tool: SoundTools

    var body: some View {
        Button(tool.title, systemImage: tool.canSee || tool.canTalk ? "person.wave.2" : "waveform") { tool.open() }
    }
}
