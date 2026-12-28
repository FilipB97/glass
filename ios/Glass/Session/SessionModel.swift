import AVFoundation
import LocalAuthentication
import Observation
import SwiftUI
import UIKit

/// One computer, on the whole screen.
@Observable
final class SessionModel {
    /// A text field that gets the focus this long after a tap got it from the tap.
    private static let tapTime = 3.0
    /// Away longer than this, a session starts over rather than wait to find out it was cut.
    private static let awayTime = 8.0

    let opening: Opening
    private(set) var name: String
    private(set) var status = News.Status.connecting
    private(set) var message = ""
    private(set) var needsToken = false
    /// The passkey didn't do here: the website may have another.
    private(set) var offerPage = false
    /// There's a picture to see, even if it's the last one there was.
    private(set) var picture = false
    private(set) var os = ""
    private(set) var canInput = true
    /// It takes a trackpad's gestures as they are.
    private(set) var gestures = false
    /// This device may be set up to open its lock screen.
    private(set) var canSetUpUnlock = false
    /// Its screen is locked, and this device can open it.
    private(set) var lockScreen: FaceUnlock.Ask?
    /// Asking who it is, or waiting for it to open.
    private(set) var unlocking = false
    private(set) var latency = 0
    private(set) var fps = 0
    private(set) var size = CGSize.zero
    private(set) var displays: [News.Display] = []
    /// What's shown of them, or of one window, and where on the picture.
    private(set) var desk = Desk()
    private(set) var zoom: CGFloat = 1
    /// The whole place filled, not the whole picture shown.
    private(set) var fill = false
    private(set) var keyboard = false
    /// The computer's own screen is in sight: this is only its trackpad and keyboard.
    var padOnly = false
    /// Modifier keys held for the next key or click, and ones that stay down until tapped again.
    private(set) var once: [Int32] = []
    private(set) var locked: [Int32] = []
    var shortcuts = false
    var explain = !Store.explained
    var page: URL?
    private(set) var toast: Toast?
    private(set) var transfers: [Transfer] = []
    /// Over, and the list is shown again.
    private(set) var left = false

    var trackpad: Bool { didSet { Store.trackpad = trackpad; screen.fingers.trackpad = trackpad } }
    var reverseScroll = Store.reverseScroll { didSet { Store.reverseScroll = reverseScroll; screen.reverseScroll = reverseScroll } }
    var sound = Store.sound { didSet { Store.sound = sound; if sound { hear() }; glass_sound(id, sound && !tools.sound.listening); tools.sound.soundChanged() } }
    /// Full size and full colour, for reading: more to send. Computers forget it with each
    /// connection.
    var sharp = false {
        didSet {
            if !resting { Store.sharp(target, sharp) }
            control(["t": "sharp", "on": sharp])
            if sharp { tools.displays.sharpened() } else { screen.sayAgain() }
        }
    }
    @ObservationIgnored private var resting = false
    /// Sharp text waits while little may be sent, and comes back after.
    func restSharp(_ rest: Bool) {
        guard rest == sharp, live, rest || (picture && canInput && Store.sharp(target)) else { return }
        resting = true
        sharp = !rest
        resting = false
    }
    @ObservationIgnored private var sharpAsked = false
    /// Closer while typing, and along with the text.
    var zoomToType = Store.zoomToType { didSet { Store.zoomToType = zoomToType; if !zoomToType { screen.doneTyping() } } }
    var autocorrect = Store.autocorrect { didSet { Store.autocorrect = autocorrect; keys.correct() } }

    struct Toast: Equatable {
        var text: String
        var icon: String?
        var file: URL?
        var button: Button?

        struct Button: Equatable {
            let id = UUID()
            var title: String
            var act: () -> Void
            init(_ title: String, _ act: @escaping () -> Void) { (self.title, self.act) = (title, act) }
            static func == (a: Self, b: Self) -> Bool { a.id == b.id }
        }
        /// Where to answer it.
        var reply: ToolSheet?
    }
    struct Transfer: Identifiable, Equatable {
        var id: UInt32 { number }
        /// What the native half knows it by.
        var number: UInt32
        var name: String
        var up: Bool
        var done: Double
        /// Nil: nobody knows yet.
        var total: Double?
        /// Cut off, and waiting for the connection.
        var paused = false
    }

    var live: Bool { status == .live }
    var mac: Bool { os == "macos" }
    var windows: Bool { os == "windows" }
    var held: [Int32] { locked + once }
    /// The one shown, or the first of several. (A window has a number of its own.)
    var display: News.DisplayID? { desk.ids.first }
    var aspect: CGFloat { size.height > 0 ? size.width / size.height : 1.6 }

    @ObservationIgnored private(set) var id: Int64 = 0
    @ObservationIgnored private(set) var target: Target
    @ObservationIgnored private(set) lazy var screen = ScreenView(self)
    /// Everything beyond its screen, keyboard and pointer.
    @ObservationIgnored private(set) lazy var tools = Tools(self)
    @ObservationIgnored private(set) lazy var keys = KeyInput(self)
    @ObservationIgnored private(set) lazy var hardware = HardwareKeys(self)
    @ObservationIgnored private var news: Task<Void, Never>?
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var saying: Task<Void, Never>?
    @ObservationIgnored private var askOnPage = false
    @ObservationIgnored private var wasLive = false
    /// Files on their way that were stopped here: late news of them is no news.
    @ObservationIgnored private var stopped: Set<UInt32> = []
    /// The keyboard came up by itself, so it goes by itself.
    @ObservationIgnored private var autoKeyboard = false
    @ObservationIgnored private var away = Away()
    @ObservationIgnored private var videoOff = false
    var inFront: Bool { away.since == nil }

    init(_ opening: Opening) {
        self.opening = opening
        name = opening.name
        target = opening.target
        trackpad = Store.trackpad ?? true
    }

    // MARK: The session

    func begin() {
        guard id == 0, !left else { return }
        screen.fingers.trackpad = trackpad
        screen.reverseScroll = reverseScroll
        UIApplication.shared.isIdleTimerDisabled = true
        start()
    }

    private func start() {
        end()
        (transfers, stopped) = ([], [])
        wasLive = false
        status = .connecting
        // The next can be live before anything else is heard of it.
        tools.dropped()
        message = ""
        needsToken = false
        offerPage = false
        once = []
        locked = []
        videoOff = false
        if sound { hear() }
        glass_screen_hz(Float(UIApplication.shared.scene?.screen.maximumFramesPerSecond ?? 60))
        id = Native.open(target, sound: sound)
        guard id != 0 else {
            status = .refused
            message = "This computer’s address couldn’t be used."
            return
        }
        glass_show(id, Pictures.take, Unmanaged.passUnretained(screen.pictures).toOpaque())
        screen.start()
        news = Task { [id] in
            while let n = await Native.next(id) {
                guard !Task.isCancelled, id == self.id else { return }
                on(n)
            }
        }
    }

    private func end() {
        news?.cancel()
        asking?.cancel()
        guard id != 0 else { return }
        screen.stop()
        hardware.letGo()
        glass_show(id, nil, nil)
        glass_close(id)
        id = 0
    }

    func retry() { start() }

    /// Signed in another way: the pass it got lets it in now.
    func openWithPass() {
        target.token = nil
        start()
    }

    func open(token: String) {
        target.token = token
        start()
    }

    func leave() {
        guard !left else { return }
        keepPicture()
        show(keyboard: false)
        tools.leaving()
        end()
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        left = true
    }

    /// What it shows now, for the home screen and the widgets.
    private func keepPicture() {
        if picture, wasLive, let last = screen.pictures.image() { Previews.keep(last, for: opening.id) }
    }

    func went(_ phase: ScenePhase) {
        tools.went(phase)
        switch phase {
        // On the way out: the widgets are written next.
        case .inactive: if inFront { keepPicture() }
        case .background:
            away.went()
            // Nothing is heard from a computer that isn't on the screen (unless that was asked
            // for), and nothing stays pressed on it.
            settle()
            screen.letGo()
            hardware.letGo()
        case .active:
            guard !inFront else { return }
            let cut = away.back(limit: Self.awayTime)
            guard id != 0 else { return }
            if cut && wasLive && transfers.isEmpty { start() } else {
                // Starting over would leave behind what's on its way.
                if cut && wasLive { glass_again(id) }
                glass_sound(id, sound)
                video(true)
            }
        default: break
        }
    }

    /// While it isn't on the screen: what of it goes on, by itself or in a small window.
    func settle() {
        guard !inFront, id != 0 else { return }
        let (hears, shows) = (tools.sound.goesOn, tools.sound.pip.showing)
        if hears || shows { away.stayed = true }
        glass_sound(id, sound && hears)
        if away.stayed { video(shows && !tools.sound.pip.paused) }
    }

    private func video(_ on: Bool) {
        guard on == videoOff else { return }
        videoOff = !on
        control(["t": "video", "on": on])
    }

    private func hear() { try? tools.sound.audio.apply() }

    private func on(_ n: News) {
        away.news()
        let back = n.status == .live && status != .live
        status = n.status
        Outside.live = live ? opening.id : nil
        message = n.msg
        needsToken = n.status == .refused && n.needsToken
        if let os = n.os { self.os = os }
        canInput = n.input
        if n.status == .live, n.gestures != gestures {
            gestures = n.gestures
            screen.passing(gestures)
        }
        canSetUpUnlock = n.status == .live && n.unlock
        if n.status != .live { (lockScreen, unlocking) = (nil, false) }
        // The last picture stays while it finds its way back.
        if n.picture { picture = true }
        let rtt = n.status == .live ? Int(n.stats.rtt.rounded()) : 0
        if rtt != latency { latency = rtt }
        fps = Int(n.stats.fps.rounded())
        if n.displays != displays { displays = n.displays }
        let shown = Desk(n.streams)
        if !shown.isEmpty, shown != desk {
            desk = shown
            if shown.size != size { size = shown.size }
            screen.show(shown)
        }

        // Let in, or it stopped waiting: nothing left to say yes to.
        if n.status != .connecting { asking?.cancel() }
        if let passkey = n.passkey, n.status == .connecting {
            if askOnPage { page = passkey.url } else { openWithPasskey(id, passkey.url) }
        }
        if let why = n.confirm { confirm(why) }
        if back { sharpAsked = false }
        // After the first picture: it starts the computer's encoder over.
        if n.status == .live, n.picture, !sharpAsked {
            sharpAsked = true
            if Store.sharp(target), !tools.displays.saving { sharp = true }
        }
        if back {
            // Each connection is asked anew.
            control(["t": "watchTextFocus", "on": true, "caret": true])
            screen.sayAgain()
        }
        if n.status == .live && !wasLive { opened(n.computer) }
        for m in n.inbox { got(m) }
        tools.heard(n)
        tools.displays.count(n)
    }

    private func opened(_ computer: String?) {
        wasLive = true
        page = nil
        if let computer, !computer.isEmpty { name = computer }
        Store.opened(target, name: name, os: os)
        Store.opened[opening.id] = .now
        Mailman.shared.opened(opening.id)
        UIAccessibility.post(notification: .announcement, argument: "Connected to \(name)")
    }

    /// The passkey says yes to opening this computer, and it lets this device in by itself.
    private func openWithPasskey(_ id: Int64, _ url: URL) {
        asking?.cancel()
        asking = Task {
            do {
                let o = try await Native.openOptions(id)
                switch await PasskeyRequest.ask(o.options) {
                case .signed(let answer): try await Native.openWith(id, cmd: o.cmd, passkey: answer)
                case .usePage: if !Task.isCancelled { page = url }
                case .cancelled: if !Task.isCancelled { notHere("It opens with your passkey, or its access token.") }
                }
            } catch {
                if !Task.isCancelled { notHere(error.localizedDescription) }
            }
        }
    }

    /// The page was closed before the computer let this device in.
    func pageClosed() {
        if status == .connecting { notHere("It opens with your passkey, or its access token.") }
    }

    private func notHere(_ why: String) {
        end()
        askOnPage = true
        status = .refused
        message = why
        needsToken = true
        offerPage = true
    }

    /// That it's them: this device's own lock, for a computer that asks for it.
    private func confirm(_ why: String) {
        let lock = LAContext()
        guard lock.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            glass_confirmed(false)
            return say("Set a passcode on this device first: \(name) asks for it.", "lock")
        }
        Task {
            glass_confirmed((try? await lock.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why)) ?? false)
        }
    }

    // MARK: Its lock screen

    /// Face ID, and its lock screen opens.
    func unlock() {
        guard let ask = lockScreen, !unlocking else { return }
        unlocking = true
        Task {
            do {
                control(try await FaceUnlock.answer(ask, target, name))
                // It says so if it didn't work; a wrong turn doesn't leave this waiting.
                try? await Task.sleep(for: .seconds(8))
                unlocking = false
            } catch {
                unlocking = false
                if !(error is CancellationError) { say(error.localizedDescription, "lock") }
            }
        }
    }

    @ObservationIgnored private var settingUp: CheckedContinuation<Bool, any Error>?

    /// Lets this device open its lock screen, with the computer's own password this once. False:
    /// that isn't its password. Throws CancellationError if Face ID was turned down.
    func setUpUnlock(password: String) async throws -> Bool {
        guard live, settingUp == nil else { throw Problem("\(name) isn’t connected right now.") }
        let made = try await FaceUnlock.make(target, name)
        var message = made.message
        message["password"] = password
        let on = try await withCheckedThrowingContinuation { c in
            settingUp = c
            control(message)
            Task {
                try? await Task.sleep(for: .seconds(20))
                settingUp?.resume(throwing: Problem("\(name) didn’t answer."))
                settingUp = nil
            }
        }
        if on { try made.keep() }
        return on
    }

    private func got(_ m: News.Message) {
        switch m.t {
        case "cursor": screen.pointer(m)
        case "device":
            if let model = m.model, !model.isEmpty { Store.models[opening.id] = model }
            if let png = m.picture.flatMap({ Data(base64Encoded: $0) }) { Portraits.keep(png, for: opening.id) }
        case "clipboard":
            tools.files.clips.heard(Clip(text: m.text ?? "", html: m.html, image: m.image ?? false))
        case "lock":
            lockScreen = m.ask.flatMap { FaceUnlock.key(for: $0, target) == nil ? nil : $0 }
            if m.ask == nil { unlocking = false }
        case "unlockSetup": settingUp?.resume(returning: m.on ?? false); settingUp = nil
        case "caret":
            if let y = m.y { tools.dictation.caret(at: desk.whole(CGPoint(x: m.x ?? 0, y: y), on: 0)?.y ?? CGFloat(y)) }
            guard keyboard, zoomToType, let x = m.x, let y = m.y else { return }
            // (It's about the first display shown.)
            screen.zoomToType(desk.whole(CGPoint(x: x, y: y + (m.caretHeight ?? 0) / 2).clamped, on: 0))
        case "textFocus":
            tools.dictation.focus(secret: m.secret ?? false)
            textFocus(m.on ?? false)
        case "notice", "error", "_error":
            if m.t == "error" { tools.agents.chats.failed(m.msg ?? "") }
            if m.t == "error", let msg = m.msg { tools.computer.refused(msg) }
            unlocking = false
            if m.t == "error", let msg = m.msg { tools.sound.failed(msg) }
            if m.t == "error", let msg = m.msg { tools.displays.failed(msg) }
            if let settingUp {
                settingUp.resume(throwing: Problem(m.msg ?? "It didn’t work."))
                self.settingUp = nil
            } else if let msg = m.msg, m.t != "error" || !tools.files.took(error: msg) {
                say(msg)
            }
        case "chat": tools.agents.heard(from: m.from ?? name, m.text ?? "", sender: m.sender)
        case "_progress": progress(m)
        case "_uploadFailed":
            transfers.removeAll { $0.number == m.id }
            say("Couldn’t send \(m.name ?? "it"): \(m.error ?? "it stopped")", "exclamationmark.triangle")
        case "_downloadFailed":
            transfers.removeAll { $0.number == m.id }
            tools.files.lost(m.id)
            say("Couldn’t get \(m.name ?? "it"): \(m.error ?? "it stopped")", "exclamationmark.triangle")
        case "_cancelled":
            transfers.removeAll { $0.number == m.id }
            tools.files.lost(m.id)
            if let id = m.id { stopped.remove(id) }
        case "_file":
            guard let path = m.path, let name = m.name else { return }
            transfers.removeAll { $0.number == m.id }
            // Stopped just as the last of it came.
            if let id = m.id, stopped.remove(id) != nil { try? FileManager.default.removeItem(atPath: path); return }
            if tools.files.arrived(m) { return }
            received(URL(filePath: path), name)
        default: break
        }
    }

    func say(_ text: String, _ icon: String? = nil, file: URL? = nil, button: Toast.Button? = nil, reply: ToolSheet? = nil) {
        saying?.cancel()
        toast = Toast(text: text, icon: icon, file: file, button: button, reply: reply)
        UIAccessibility.post(notification: .announcement, argument: text)
        saying = Task {
            try? await Task.sleep(for: .seconds(button != nil ? 10 : file == nil && reply == nil ? 3.5 : 7))
            if !Task.isCancelled { toast = nil }
        }
    }

    func press(_ button: Toast.Button) {
        saying?.cancel()
        toast = nil
        button.act()
    }

    // MARK: Files

    func stop(file number: UInt32) {
        stopped.insert(number)
        transfers.removeAll { $0.number == number }
        glass_stop_file(id, number)
        tools.files.lost(number)
    }

    private func progress(_ m: News.Message) {
        guard let name = m.name, let number = m.id, !stopped.contains(number), tools.files.coming(m) else { return }
        let done = m.done ?? transfers.first { $0.number == number }?.done ?? 0
        let t = Transfer(number: number, name: name, up: m.dir == "up", done: done, total: m.total, paused: m.paused ?? false)
        // (Even an empty file: its end is said once more than its beginning.)
        if let total = t.total, done >= total, total > 0 || transfers.contains(where: { $0.id == t.id }) || !t.up {
            if !t.up { return }
            transfers.removeAll { $0.id == t.id }
            if t.up { say("Sent \(name) to \(self.name)", "checkmark.circle") }
        } else if let at = transfers.firstIndex(where: { $0.id == t.id }) {
            transfers[at] = t
        } else {
            transfers.append(t)
        }
    }

    /// A file from the computer goes where the Files app shows it.
    func received(_ file: URL, _ name: String, copy: Bool = false) {
        let (stem, ext) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
        var to = URL.documentsDirectory.appending(path: file.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: to.path) {
            to = URL.documentsDirectory.appending(path: "\(stem) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        do {
            if copy { try FileManager.default.copyItem(at: file, to: to) } else { try FileManager.default.moveItem(at: file, to: to) }
            say("\(name) is in Files", "arrow.down.circle", file: to)
        } catch {
            say("Couldn’t save \(name)", "exclamationmark.triangle")
        }
    }

    func send(_ files: [URL]) {
        for file in files { glass_send_file(id, file.path) }
    }

    // MARK: To the computer

    func control(_ message: [String: Any]) { if id != 0 { Native.control(id, message) } }
    func pointer(_ kind: Int32, _ button: Int32, _ a: Float, _ b: Float) {
        guard canInput else { return }
        if kind == 1 { tools.dictation.touched() }
        glass_pointer(id, kind, button, a, b)
    }
    func move(_ to: CGPoint, on stream: Int) { if canInput { glass_move(id, Int32(stream), Float(to.x), Float(to.y)) } }
    func gesture(_ kind: Int32, _ phase: PadGesture.Phase, _ value: CGFloat = 0) { if canInput && gestures { glass_gesture(id, kind, phase.rawValue, Float(value)) } }
    func key(_ keycode: Int32, _ down: Bool) {
        guard canInput || !down else { return }
        if down { tools.dictation.touched() }
        glass_key(id, keycode, down)
    }

    /// The keys held in the key row, for one key or click.
    func takeHeld() -> [Int32] {
        defer { if !once.isEmpty { once = [] } }
        return held
    }

    func with(_ held: [Int32], _ act: () -> Void) {
        held.forEach { key($0, true) }
        act()
        held.reversed().forEach { key($0, false) }
    }

    /// Presses a key with the ones held in the key row.
    func tap(_ keycode: Int32) {
        with(takeHeld()) {
            key(keycode, true)
            key(keycode, false)
        }
    }

    func type(_ text: String) {
        guard canInput else { return }
        tools.dictation.touched()
        let held = takeHeld()
        with(held) {
            // A shortcut is about the key, not the capital a keyboard may start with.
            glass_type(id, held.isEmpty ? text : text.lowercased(), !held.isEmpty)
        }
    }

    /// Once: held for the next key. Twice: until it's tapped again.
    func hold(_ key: Int32) {
        if locked.contains(key) {
            locked.removeAll { $0 == key }
        } else if once.contains(key) {
            once.removeAll { $0 == key }
            locked.append(key)
        } else {
            once.append(key)
        }
    }

    func run(_ s: Shortcut) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        guard !s.keys.isEmpty else { return control(["t": "sas"]) }
        with(s.keys) {}
    }

    func paste(_ text: String) {
        tools.dictation.touched()
        tools.files.clips.paste(text)
    }

    func paste(image: Data, _ mime: String) {
        image.withUnsafeBytes { glass_paste_image(id, mime, $0.bindMemory(to: UInt8.self).baseAddress!, image.count) }
    }

    func paste() { tools.files.clips.paste() }

    // MARK: What's on the screen

    func show(keyboard on: Bool) {
        autoKeyboard = false
        shortcuts = false
        if on { keys.forget(); keys.becomeFirstResponder() } else { keys.resignFirstResponder() }
    }

    /// It came up or went, whoever asked.
    func keyboard(is up: Bool) {
        guard up != keyboard else { return }
        keyboard = up
        // Once the keyboard has its place, so it's known what's left.
        if up, zoomToType { Task { try? await Task.sleep(for: .milliseconds(350)); if keyboard { screen.zoomToType(nil) } } }
        if !up {
            screen.doneTyping()
            autoKeyboard = false
            once = []
            locked = []
            if live { screen.becomeFirstResponder() }
        }
    }

    /// A text field over there got or lost the keyboard.
    private func textFocus(_ on: Bool) {
        guard !HardwareKeys.attached || keyboard else { return }
        if on && !keyboard && CACurrentMediaTime() - screen.tappedAt < Self.tapTime {
            show(keyboard: true)
            autoKeyboard = true
        } else if !on && autoKeyboard {
            show(keyboard: false)
        }
    }

    func toggleFill() {
        fill = zoom <= 1.01
        screen.fill(fill)
    }

    func zoomed(_ z: CGFloat) {
        guard abs(z - zoom) > 0.001 else { return }
        zoom = z
        if z <= 1.01 { fill = false }
    }

    func explained() {
        explain = false
        Store.explained = true
    }

    /// Turns a phone on its side, or back, without turning the phone.
    func turn(sideways: Bool) {
        UIApplication.shared.scene?.requestGeometryUpdate(.iOS(interfaceOrientations: sideways ? .landscape : .portrait)) { _ in }
        guard sideways, let root = UIApplication.shared.window?.rootViewController else { return }
        root.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}
