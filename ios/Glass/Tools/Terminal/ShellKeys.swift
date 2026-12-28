import SwiftUI
import UIKit

/// The terminal's keyboard. It writes in a text of its own, as `KeyInput` does, so swiping,
/// dictating and composing (Pinyin, Kana) work; what changes there is typed into the shell.
final class ShellKeys: UITextView, UITextViewDelegate {
    private unowned let tool: TerminalTools
    private var sent = ""
    private var repeating: Task<Void, Never>?
    private var repeated: UIKeyboardHIDUsage?
    private var rowHost: UIViewController?
    private lazy var row: UIView = {
        let host = UIHostingController(rootView: ShellRow(tool: tool))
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
    /// What's being composed, to show at the cursor.
    var composing: (String) -> Void = { _ in }

    init(_ tool: TerminalTools) {
        self.tool = tool
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1), textContainer: nil)
        delegate = self
        alpha = 0.01
        isAccessibilityElement = false
        isScrollEnabled = false
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        autocorrectionType = .no
        spellCheckingType = .no
        inlinePredictionType = .no
        autocapitalizationType = .none
        writingToolsBehavior = .none
        inputAccessoryView = row
    }

    required init?(coder: NSCoder) { nil }

    override var hasText: Bool { true }
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }

    /// The keyboard and its row look like the terminal, not like the session around it.
    func look(_ style: UIUserInterfaceStyle) {
        overrideUserInterfaceStyle = style
        keyboardAppearance = style == .light ? .light : .dark
        row.overrideUserInterfaceStyle = style
        if isFirstResponder { reloadInputViews() }
    }

    func textViewDidChange(_ view: UITextView) {
        // Still being composed: sent when it's settled.
        if let marked = markedTextRange { return composing(text(in: marked) ?? "") }
        composing("")
        guard text != sent else { return }
        let (back, more) = edits(sent, text)
        let held = tool.takeHeld()
        tool.type(String(repeating: ShellCodes.code(.backspace), count: back) + (more.isEmpty ? "" : ShellCodes.typed(more, held)))
        sent = text
        if !held.isEmpty || more.contains("\n") || sent.count > 2000 { forget() }
    }

    override func deleteBackward() {
        if text.isEmpty { tool.press(.backspace) } else { super.deleteBackward() }
    }

    func forget() {
        sent = ""
        if !text.isEmpty { text = "" }
    }

    // MARK: A real keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { !take($0) }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.key?.keyCode == repeated }) { still() }
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        still()
        super.pressesCancelled(presses, with: event)
    }
    override func resignFirstResponder() -> Bool {
        still()
        return super.resignFirstResponder()
    }

    /// The shell's own keys. The rest is left to write what it does on this keyboard.
    private func take(_ press: UIPress) -> Bool {
        guard let key = press.key, markedTextRange == nil, !key.modifierFlags.contains(.command) else { return false }
        var held = tool.held
        if key.modifierFlags.contains(.shift) { held.insert(.shift) }
        if key.modifierFlags.contains(.alternate) { held.insert(.option) }
        if key.modifierFlags.contains(.control) { held.insert(.control) }
        if let special = ShellCodes.special(key.keyCode) {
            forget()
            _ = tool.takeHeld()
            again(key.keyCode) { [weak tool] in tool?.press(special, held) }
            return true
        }
        guard key.modifierFlags.contains(.control), let c = key.charactersIgnoringModifiers.first, let code = ShellCodes.control(c) else { return false }
        forget()
        _ = tool.takeHeld()
        again(key.keyCode) { [weak tool] in tool?.type((held.contains(.option) ? "\u{1b}" : "") + code) }
        return true
    }

    /// Now, and over and over while it's held down.
    private func again(_ key: UIKeyboardHIDUsage, _ act: @escaping () -> Void) {
        still()
        act()
        repeated = key
        repeating = Task {
            try? await Task.sleep(for: .milliseconds(400))
            while !Task.isCancelled {
                act()
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    private func still() {
        repeating?.cancel()
        repeating = nil
        repeated = nil
    }

    override var keyCommands: [UIKeyCommand]? {
        func command(_ title: String, _ input: String, _ action: Selector) -> UIKeyCommand {
            let c = UIKeyCommand(title: title, action: action, input: input, modifierFlags: .command)
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
        return [
            command("Clear", "k", #selector(clearScreen)), command("Bigger Text", "+", #selector(bigger)), command("Bigger Text", "=", #selector(bigger)),
            command("Smaller Text", "-", #selector(smaller)), command("Actual Size", "0", #selector(actualSize)), command("Hide Terminal", "w", #selector(hideTerminal)),
        ]
    }
    @objc private func clearScreen() { tool.clear() }
    @objc private func bigger() { tool.size += 1 }
    @objc private func smaller() { tool.size -= 1 }
    @objc private func actualSize() { tool.size = TerminalTools.usualSize }
    @objc private func hideTerminal() { tool.hide() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): tool.hasSelection
        case #selector(paste(_:)): UIPasteboard.general.hasStrings
        case #selector(selectAll(_:)): true
        case #selector(clearScreen), #selector(bigger), #selector(smaller), #selector(actualSize), #selector(hideTerminal): true
        default: false
        }
    }
    override func copy(_ sender: Any?) { tool.copy() }
    override func paste(_ sender: Any?) { tool.paste() }
    override func selectAll(_ sender: Any?) { tool.selectAll() }
}

/// The keys a shell needs that phones' keyboards lack or hide.
struct ShellRow: View {
    let tool: TerminalTools

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    KeyCap("esc", "Escape") { tool.press(.escape) }
                    KeyCap("tab", "Tab") { tool.press(.tab) }
                    modifier(.control, "ctrl", "Control")
                    KeyCap(icon: "arrow.left", "Left", repeats: true) { tool.press(.left) }
                    KeyCap(icon: "arrow.up", "Up", repeats: true) { tool.press(.up) }
                    KeyCap(icon: "arrow.down", "Down", repeats: true) { tool.press(.down) }
                    KeyCap(icon: "arrow.right", "Right", repeats: true) { tool.press(.right) }
                    text("|", "Vertical bar")
                    text("/", "Slash")
                    text("~", "Tilde")
                    text("-", "Hyphen")
                    modifier(.option, "alt", "Alt")
                    KeyCap("home", "Home") { tool.press(.home) }
                    KeyCap("end", "End") { tool.press(.end) }
                    KeyCap("pg↑", "Page up", repeats: true) { tool.press(.pageUp) }
                    KeyCap("pg↓", "Page down", repeats: true) { tool.press(.pageDown) }
                    KeyCap("del", "Delete forward", repeats: true) { tool.press(.delete) }
                    ForEach(1...12, id: \.self) { n in KeyCap("F\(n)", "F\(n)") { tool.press(.function(n)) } }
                }
                .padding(.horizontal, 10)
            }
            .scrollIndicators(.hidden)
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 18)
                }
            }
            Button { tool.keyboard(false) } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.headline)
                    .frame(width: 48, height: 44)
                    .background(KeyCap.plain, in: .rect(cornerRadius: 11))
                    .contentShape(.rect)
            }
            .accessibilityLabel("Hide the keyboard")
            .padding(.trailing, 8)
        }
        .frame(height: KeyRow.height)
        .tint(.primary)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private func text(_ c: String, _ name: String) -> some View {
        KeyCap(c, name) { tool.type(ShellCodes.typed(c, tool.takeHeld())) }
    }

    /// Once: held for the next key. Twice: until it's tapped again.
    private func modifier(_ key: ShellCodes.Held, _ text: String, _ name: String) -> some View {
        let locked = tool.locked.contains(key), once = tool.once.contains(key)
        return KeyCap(text, locked ? "\(name), kept down" : once ? "\(name), held" : name, on: once || locked, line: locked) { tool.hold(key) }
    }
}
