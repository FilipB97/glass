import GameController
import SwiftUI
import UIKit

/// What turns `old` into `new` at the end of what's typed: how many backspaces, then what text.
nonisolated func edits(_ old: String, _ new: String) -> (back: Int, text: String) {
    let same = zip(old, new).prefix { $0 == $1 }.count
    return (old.dropFirst(same).count, String(new.dropFirst(same)))
}

/// Takes what the on-screen keyboard writes. Keyboards write in a text of their own, going back
/// to change words (swiping, correcting, dictating); whatever they change is made to happen at
/// the other end with backspaces and typing.
final class KeyInput: UITextView, UITextViewDelegate, UIScribbleInteractionDelegate {
    private unowned let session: SessionModel
    private var sent = ""
    /// The keys phones' keyboards don't have, on top of it.
    private lazy var row: UIView = {
        let host = UIHostingController(rootView: KeyRow(session: session))
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 320, height: KeyRow.height), inputViewStyle: .default)
        bar.allowsSelfSizing = false
        bar.backgroundColor = .clear
        host.view.frame = bar.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bar.addSubview(host.view)
        rowHost = host
        return bar
    }()
    private var rowHost: UIViewController?

    init(_ session: SessionModel) {
        self.session = session
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1), textContainer: nil)
        delegate = self
        alpha = 0.01
        isAccessibilityElement = false
        isScrollEnabled = false
        keyboardAppearance = .dark
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inputAccessoryView = row
        // A pencil near it is for the computer: iPadOS would wait to see if it's handwriting.
        addInteraction(UIScribbleInteraction(delegate: self))
        correct()
    }

    required init?(coder: NSCoder) { nil }

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool { false }

    /// Words are corrected, or go as they're typed: commands, names and passwords want the latter.
    func correct() {
        let on = Store.autocorrect
        autocorrectionType = on ? .yes : .no
        spellCheckingType = on ? .yes : .no
        inlinePredictionType = on ? .default : .no
        autocapitalizationType = on ? .sentences : .none
        if isFirstResponder { reloadInputViews() }
    }

    /// There's always something to delete at the other end, so the key repeats when it's held.
    override var hasText: Bool { true }
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    func textViewDidChange(_ view: UITextView) {
        // Still being composed (Pinyin, say): sent when it's settled.
        guard markedTextRange == nil, text != sent else { return }
        let (back, more) = edits(sent, text)
        for _ in 0..<back { session.tap(Key.backspace) }
        let chord = !session.held.isEmpty
        if !more.isEmpty { session.type(more) }
        sent = text
        // A line is done with once it's entered, and nobody goes back a whole page.
        if chord || more.contains("\n") || sent.count > 2000 { forget() }
    }

    override func deleteBackward() {
        if text.isEmpty { session.tap(Key.backspace) } else { super.deleteBackward() }
    }

    /// Whatever is typed next has nothing to do with what was: the focus may be elsewhere.
    func forget() {
        sent = ""
        if !text.isEmpty { text = "" }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = session.hardware.began(presses)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = session.hardware.ended(presses)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = session.hardware.ended(presses)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }
}

/// A real keyboard's keys, which go as they are.
final class HardwareKeys {
    private unowned let session: SessionModel
    private var map = KeyMap()

    /// What's down here, as it is.
    private var pressed: Set<Int32> = []

    init(_ session: SessionModel) { self.session = session }

    /// How its keys go to this computer.
    func use(_ profile: KeyProfile, mac: Bool) {
        guard profile != map.profile || mac != map.mac else { return }
        letGo()
        (map.profile, map.mac) = (profile, mac)
    }

    static var attached: Bool { GCKeyboard.coalesced != nil }

    /// The ones that aren't the computer's.
    func began(_ presses: Set<UIPress>) -> Set<UIPress> {
        session.tools.dictation.keys(presses, down: true).filter { press in
            guard let key = press.key.flatMap({ Key.of($0.keyCode) }) else { return true }
            session.keys.forget()
            self.press(key)
            return false
        }
    }

    func press(_ key: Int32) {
        // Out of a captured mouse, on any keyboard and whatever its keys are for this computer.
        pressed.insert(key)
        if session.tools.input.capturing, key == Key.escape, [Key.control, Key.rightControl].contains(where: pressed.contains), [Key.option, Key.rightOption].contains(where: pressed.contains) {
            letGo()
            return session.tools.input.capture(false)
        }
        session.with(session.takeHeld()) {
            for s in map.press(key) { session.key(s.key, s.down) }
        }
    }

    func release(_ key: Int32) {
        pressed.remove(key)
        for s in map.release(key) { session.key(s.key, s.down) }
    }

    func ended(_ presses: Set<UIPress>) -> Set<UIPress> {
        session.tools.dictation.keys(presses, down: false).filter { press in
            guard let key = press.key.flatMap({ Key.of($0.keyCode) }) else { return true }
            release(key)
            return false
        }
    }

    /// Whatever is let go of elsewhere is never heard of here.
    func letGo() {
        for s in map.releaseAll() { session.key(s.key, s.down) }
        pressed = []
    }
}
