import SwiftUI
import UIKit
import WebKit

/// The shell's screen: xterm.js draws it in a page that takes no touches and has no network;
/// the scrolling, selecting and typing over it are this device's own.
final class ShellView: UIView {
    /// How the page says it is.
    struct Screen: Equatable {
        var cols = 0, rows = 0
        var cell = CGSize.zero
        /// Lines above the last screenful, and the one at the top now.
        var base = 0, top = 0
        var cursor = (x: 0, y: 0)
        var alternate = false, arrows = false, brackets = false, mouse = false
        /// From and to, by column and line; empty: nothing.
        var selection: [Int] = []

        init() {}
        init(_ m: [String: Any]) {
            func int(_ k: String) -> Int { m[k] as? Int ?? 0 }
            func on(_ k: String) -> Bool { m[k] as? Bool ?? false }
            (cols, rows, base, top) = (int("cols"), int("rows"), int("base"), int("top"))
            cell = CGSize(width: m["w"] as? Double ?? 0, height: m["h"] as? Double ?? 0)
            cursor = (int("x"), int("y"))
            (alternate, arrows, brackets, mouse) = (on("alternate"), on("arrows"), on("brackets"), on("mouse"))
            selection = m["selection"] as? [Int] ?? []
        }

        static func == (a: Screen, b: Screen) -> Bool {
            (a.cols, a.rows, a.cell, a.base, a.top) == (b.cols, b.rows, b.cell, b.base, b.top) && a.cursor == b.cursor
                && (a.alternate, a.arrows, a.brackets, a.mouse) == (b.alternate, b.arrows, b.brackets, b.mouse) && a.selection == b.selection
        }
    }

    private unowned let tool: TerminalTools
    let keys: ShellKeys
    private(set) var screen = Screen()
    private let web: WKWebView
    private let scroll = UIScrollView()
    private let start = SelectionEnd(), finish = SelectionEnd()
    private let composed = UILabel()
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private lazy var wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled))
    private var ready = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var keyboard = CGRect.null
    private var wheelRest: CGFloat = 0
    private var pinchedFrom = 0.0
    private var edging: Task<Void, Never>?
    private var finger = CGPoint.zero

    init(_ tool: TerminalTools) {
        self.tool = tool
        keys = ShellKeys(tool)
        let ears = Ears()
        let setup = WKWebViewConfiguration()
        setup.setURLSchemeHandler(ShellPage(), forURLScheme: ShellPage.scheme)
        setup.userContentController.add(ears, name: "glass")
        setup.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: .zero, configuration: setup)
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        ears.view = self

        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        web.navigationDelegate = self
        addSubview(web)
        addSubview(keys)

        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = true
        scroll.panGestureRecognizer.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        scroll.addInteraction(menu)
        scroll.isAccessibilityElement = true
        scroll.accessibilityLabel = "Terminal"
        scroll.accessibilityTraits = .updatesFrequently
        scroll.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Type") { [weak tool] _ in tool?.keyboard(true); return true },
            UIAccessibilityCustomAction(name: "Paste") { [weak tool] _ in tool?.paste(); return true },
        ]
        addSubview(scroll)

        composed.isHidden = true
        composed.isAccessibilityElement = false
        addSubview(composed)
        keys.composing = { [weak self] in self?.show(composing: $0) }

        for (end, isStart) in [(start, true), (finish, false)] {
            end.isHidden = true
            end.isStart = isStart
            let pan = UIPanGestureRecognizer(target: self, action: #selector(adjusted))
            pan.maximumNumberOfTouches = 1
            end.addGestureRecognizer(pan)
            addSubview(end)
        }
        gestures()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardGone), name: UIResponder.keyboardWillHideNotification, object: nil)
        center.addObserver(self, selector: #selector(readAloud), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        load()
    }

    required init?(coder: NSCoder) { nil }

    // MARK: The page

    private func load() {
        ready = false
        web.load(URLRequest(url: ShellPage.start))
    }

    /// What goes to the page goes as values, never as part of a script.
    private func call(_ script: StaticString, _ values: [String: Any] = [:]) {
        guard ready else { return }
        web.callAsyncJavaScript("\(script)", arguments: values, in: nil, in: .page)
    }

    private func ask(_ script: StaticString, _ values: [String: Any] = [:]) async -> Any? {
        guard ready else { return nil }
        return try? await web.callAsyncJavaScript("\(script)", arguments: values, contentWorld: .page)
    }

    /// Shows output; back once it's on the screen, so a flood of it comes in fewer, bigger pieces.
    func write(_ bytes: Data) async {
        if !ready { await withCheckedContinuation { waiting.append($0) } }
        _ = await ask("return await glass.write(data)", ["data": bytes.base64EncodedString()])
    }

    func reset() { call("glass.reset()") }
    func clear() { call("glass.clear()") }
    func toEnd() { if screen.top < screen.base { call("glass.toEnd()") } }
    func selectAll() { call("glass.selectAll()") }
    func unselect() { if !screen.selection.isEmpty { call("glass.unselect()") } }
    func selected() async -> String { await ask("return glass.selected()") as? String ?? "" }

    func look() {
        let style = tool.style
        overrideUserInterfaceStyle = style
        keys.look(style)
        call("glass.look(look)", ["look": ["size": tool.size, "theme": ShellLook.theme(style), "contrast": UIAccessibility.isDarkerSystemColorsEnabled ? 7 : style == .light ? 3 : 1]])
    }

    @objc private func readAloud() {
        var on = UIAccessibility.isVoiceOverRunning
        #if DEBUG
        // Tests read it as VoiceOver does.
        if UserDefaults.standard.bool(forKey: "GlassReadShell") { on = true }
        #endif
        call("glass.read(on)", ["on": on])
    }

    fileprivate func heard(_ m: [String: Any]) {
        switch m["kind"] as? String {
        case "ready":
            ready = true
            look()
            readAloud()
            waiting.forEach { $0.resume() }
            waiting = []
        case "state": now(Screen(m))
        case "data": if let s = m["data"] as? String { tool.answer(Data(s.utf8)) }
        case "binary": if let s = (m["data"] as? String).flatMap({ Data(base64Encoded: $0) }) { tool.answer(s) }
        case "text":
            guard let text = m["text"] as? String else { return }
            scroll.accessibilityValue = text
        case "title": tool.titled(m["title"] as? String ?? "")
        case "bell": if window != nil { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
        default: break
        }
    }

    private func now(_ s: Screen) {
        guard s != screen else { return }
        let was = screen
        screen = s
        let busy = scroll.isTracking || scroll.isDecelerating
        let atEnd = was.top >= was.base
        // A program that has the whole screen scrolls by itself.
        let own = s.alternate || s.mouse
        if scroll.panGestureRecognizer.isEnabled == own { scroll.panGestureRecognizer.isEnabled = !own }
        if wheel.isEnabled != own { wheel.isEnabled = own }
        scroll.showsVerticalScrollIndicator = !own
        let height = max(scroll.bounds.height, CGFloat(s.base) * s.cell.height + scroll.bounds.height)
        if abs(scroll.contentSize.height - height) > 0.5 { scroll.contentSize = CGSize(width: scroll.bounds.width, height: height) }
        if !busy || (atEnd && s.top >= s.base && !scroll.isTracking) {
            let y = CGFloat(s.top) * s.cell.height
            if abs(scroll.contentOffset.y - y) > s.cell.height / 2 || s.top == s.base { scroll.contentOffset = CGPoint(x: 0, y: y) }
        }
        tool.hasSelection = !s.selection.isEmpty
        placeEnds()
        if (s.cols, s.rows) != (was.cols, was.rows) { tool.sized(s.cols, s.rows) }
    }

    // MARK: Where it all is

    override func layoutSubviews() {
        super.layoutSubviews()
        let safe = safeAreaInsets
        var room = bounds.inset(by: UIEdgeInsets(top: 4, left: max(8, safe.left), bottom: max(4, safe.bottom), right: max(8, safe.right)))
        // (Under the picture it stands on the keyboard as it is.)
        if let window, !keyboard.isNull, !(tool.docked && tool.place == .below) {
            let top = convert(keyboard, from: window.screen.coordinateSpace).minY
            if top < room.maxY { room.size.height = max(0, top - 4 - room.minY) }
        }
        guard room != web.frame else { return }
        web.frame = room
        scroll.frame = room
        placeEnds()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let to = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window else { return }
        let height = max(0, window.bounds.maxY - window.convert(to, from: window.screen.coordinateSpace).minY)
        keyboard = keys.isFirstResponder && height > 0 ? to : .null
        tool.raised = keys.isFirstResponder ? height : 0
        setNeedsLayout()
    }

    @objc private func keyboardGone() {
        keyboard = .null
        tool.raised = 0
        setNeedsLayout()
    }

    private func show(composing text: String) {
        composed.isHidden = text.isEmpty
        guard !text.isEmpty else { return }
        composed.font = .monospacedSystemFont(ofSize: tool.size, weight: .regular)
        composed.attributedText = NSAttributedString(string: text, attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
        composed.textColor = .label
        composed.backgroundColor = .secondarySystemBackground
        composed.sizeToFit()
        let x = web.frame.minX + CGFloat(screen.cursor.x) * screen.cell.width
        composed.frame.origin = CGPoint(x: min(x, max(web.frame.minX, web.frame.maxX - composed.frame.width)), y: web.frame.minY + CGFloat(screen.cursor.y) * screen.cell.height)
    }

    // MARK: Fingers

    private func gestures() {
        let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
        twice.numberOfTapsRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.4
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        wheel.isEnabled = false
        wheel.allowedScrollTypesMask = .all
        wheel.maximumNumberOfTouches = 1
        // A mouse selects by dragging.
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        drag.allowedTouchTypes = [UITouch.TouchType.indirectPointer.rawValue as NSNumber]
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        for g in [tap, twice, hold, pinch, wheel, drag] { scroll.addGestureRecognizer(g) }
        wheel.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
    }

    private func place(_ g: UIGestureRecognizer) -> CGPoint {
        let p = g.location(in: web)
        return CGPoint(x: min(max(0, p.x), web.bounds.width - 1), y: min(max(0, p.y), web.bounds.height - 1))
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        if !screen.selection.isEmpty {
            unselect()
        } else {
            let p = place(g)
            if screen.mouse { call("glass.click(x, y)", ["x": p.x, "y": p.y]) }
        }
        tool.keyboard(true)
    }

    @objc private func tappedTwice(_ g: UITapGestureRecognizer) {
        guard !screen.mouse else { return tapped(g) }
        select(at: place(g), menu: true)
    }

    private func select(at p: CGPoint, menu shown: Bool) {
        Task {
            let found = await ask("return glass.selectAt(x, y, true)", ["x": p.x, "y": p.y]) as? Bool == true
            if found { UISelectionFeedbackGenerator().selectionChanged() }
            if shown { showMenu(at: p) }
        }
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            menu.dismissMenu()
            select(at: place(g), menu: false)
        case .changed: drawTo(g)
        case .ended:
            edging?.cancel()
            showMenu(at: place(g))
        default: edging?.cancel()
        }
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            let p = place(g), moved = g.translation(in: web)
            call("glass.unselect(); glass.selectAt(x, y, false)", ["x": max(0, p.x - moved.x), "y": max(0, p.y - moved.y)])
        case .changed: drawTo(g)
        default: edging?.cancel()
        }
    }

    @objc private func adjusted(_ g: UIPanGestureRecognizer) {
        guard let end = g.view as? SelectionEnd else { return }
        switch g.state {
        case .began:
            menu.dismissMenu()
            call("glass.holdEnd(start)", ["start": end.isStart])
        case .changed: drawTo(g)
        case .ended:
            edging?.cancel()
            showMenu(at: place(g))
        default: edging?.cancel()
        }
    }

    /// The selection goes as far as the finger, and on past the edge while it's held there.
    private func drawTo(_ g: UIGestureRecognizer) {
        finger = place(g)
        let y = g.location(in: web).y
        let by = y < 6 ? -1 : y > web.bounds.height - 6 ? 1 : 0
        call("glass.selectTo(x, y)", ["x": finger.x, "y": finger.y])
        edging?.cancel()
        guard by != 0, !screen.alternate else { return }
        edging = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                let to = screen.top + by
                guard !Task.isCancelled, (0...screen.base).contains(to) else { return }
                call("glass.scrollTo(line); glass.selectTo(x, y)", ["line": to, "x": finger.x, "y": finger.y])
            }
        }
    }

    private func showMenu(at p: CGPoint) {
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: scroll.convert(p, from: web)))
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchedFrom = tool.size }
        // By halves: each size is laid out anew.
        let size = (pinchedFrom * g.scale * 2).rounded() / 2
        if g.state == .changed, size != tool.size { tool.size = size }
    }

    @objc private func wheeled(_ g: UIPanGestureRecognizer) {
        if g.state == .began { wheelRest = 0 }
        guard g.state == .changed, screen.cell.height > 0 else { return }
        wheelRest -= g.translation(in: web).y / screen.cell.height
        g.setTranslation(.zero, in: web)
        let lines = Int(wheelRest)
        guard lines != 0 else { return }
        wheelRest -= CGFloat(lines)
        let p = place(g)
        call("glass.wheel(lines, x, y)", ["lines": lines, "x": p.x, "y": p.y])
    }

    private func placeEnds() {
        guard screen.selection.count == 4, screen.cell.height > 0 else {
            start.isHidden = true
            finish.isHidden = true
            return
        }
        let s = screen.selection
        func put(_ end: SelectionEnd, _ col: Int, _ line: Int) {
            let row = line - screen.top
            end.isHidden = row < 0 || row >= screen.rows
            end.line = screen.cell.height
            end.center = CGPoint(x: web.frame.minX + CGFloat(col) * screen.cell.width, y: web.frame.minY + (CGFloat(row) + 0.5) * screen.cell.height)
        }
        put(start, s[0], s[1])
        put(finish, s[2], s[3])
    }

    // MARK: Copy and paste, for the menu

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { keys.canPerformAction(action, withSender: sender) }
    override func copy(_ sender: Any?) { tool.copy() }
    override func paste(_ sender: Any?) { tool.paste() }
    override func selectAll(_ sender: Any?) { tool.selectAll() }
}

extension ShellView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ s: UIScrollView) {
        guard s.isTracking || s.isDecelerating, screen.cell.height > 0 else { return }
        let line = min(screen.base, max(0, Int((s.contentOffset.y / screen.cell.height).rounded())))
        guard line != screen.top else { return }
        call("glass.scrollTo(line)", ["line": line])
    }
    func scrollViewShouldScrollToTop(_ s: UIScrollView) -> Bool {
        call("glass.scrollTo(line)", ["line": 0])
        return false
    }
}

extension ShellView: UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        // The system's own Paste doesn't have to ask first.
        if !suggestedActions.isEmpty { return UIMenu(children: suggestedActions) }
        var all: [UIMenuElement] = []
        if tool.hasSelection { all.append(UIAction(title: "Copy") { [weak tool] _ in tool?.copy() }) }
        if UIPasteboard.general.hasStrings { all.append(UIAction(title: "Paste") { [weak tool] _ in tool?.paste() }) }
        all.append(UIAction(title: "Select All") { [weak tool] _ in tool?.selectAll() })
        return UIMenu(children: all)
    }
}

extension ShellView: WKNavigationDelegate {
    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url == ShellPage.start ? .allow : .cancel
    }

    /// iOS takes a page's memory when it needs it: the computer says again what was on it.
    func webViewWebContentProcessDidTerminate(_ web: WKWebView) {
        screen = Screen()
        load()
        tool.lostScreen()
    }
}

/// What the page says (the page's controller would hold on to the view itself).
private final class Ears: NSObject, WKScriptMessageHandler {
    weak var view: ShellView?
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        if let m = m.body as? [String: Any] { view?.heard(m) }
    }
}

/// The page, from the app itself: four files, and nothing else is reachable from it.
final class ShellPage: NSObject, WKURLSchemeHandler {
    static let scheme = "glass-shell"
    static let start = URL(string: "\(scheme)://page/shell.html")!
    static let policy = "default-src 'none'; script-src \(scheme):; style-src \(scheme): 'unsafe-inline'; base-uri 'none'; form-action 'none'"
    private static let files = ["shell.html": "text/html", "shell.js": "text/javascript", "xterm.mjs": "text/javascript", "xterm.css": "text/css"]

    func webView(_ web: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let type = Self.files[url.lastPathComponent],
              let file = Bundle.main.url(forResource: url.lastPathComponent, withExtension: nil), let data = try? Data(contentsOf: file),
              let answer = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "\(type); charset=utf-8", "Content-Security-Policy": Self.policy])
        else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        task.didReceive(answer)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ web: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// One end of a selection, to drag.
private final class SelectionEnd: UIView {
    var isStart = false
    var line: CGFloat = 16 { didSet { if line != oldValue { bounds.size = CGSize(width: 44, height: line + 28); setNeedsDisplay() } } }

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        UIColor(.accent).setFill()
        UIRectFill(CGRect(x: bounds.midX - 1, y: bounds.midY - line / 2, width: 2, height: line))
        UIBezierPath(ovalIn: CGRect(x: bounds.midX - 5, y: isStart ? bounds.midY - line / 2 - 8 : bounds.midY + line / 2 - 2, width: 10, height: 10)).fill()
    }
}

/// The terminal's colours: the system's own, light and dark.
nonisolated enum ShellLook {
    static func background(_ style: UIUserInterfaceStyle) -> UIColor { style == .light ? .white : .black }

    static func theme(_ style: UIUserInterfaceStyle) -> [String: String] {
        let names = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white", "brightBlack", "brightRed", "brightGreen", "brightYellow", "brightBlue", "brightMagenta", "brightCyan", "brightWhite"]
        let light = ["#000000", "#d70015", "#248a3d", "#9a6700", "#0040dd", "#8944ab", "#0071a4", "#c7c7cc", "#6c6c70", "#ff3b30", "#2a9d47", "#b25000", "#007aff", "#af52de", "#0a84a8", "#f2f2f7"]
        let dark = ["#2c2c2e", "#ff5c52", "#32d74b", "#ffd60a", "#409cff", "#da8fff", "#70d7ff", "#e5e5ea", "#8e8e93", "#ff8a80", "#6be585", "#ffe680", "#7ab8ff", "#e6b3ff", "#a5e8ff", "#ffffff"]
        var theme = Dictionary(uniqueKeysWithValues: zip(names, style == .light ? light : dark))
        // The view behind the page has the background.
        theme["background"] = style == .light ? "#ffffff" : "#000000"
        theme["foreground"] = style == .light ? "#1c1c1e" : "#f2f2f7"
        theme["cursor"] = style == .light ? "#0b6b57" : "#84dfc2"
        theme["cursorAccent"] = theme["background"]
        theme["selectionBackground"] = style == .light ? "#0b6b5733" : "#84dfc24d"
        theme["selectionInactiveBackground"] = theme["selectionBackground"]
        return theme
    }
}
