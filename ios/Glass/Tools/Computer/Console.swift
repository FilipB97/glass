import SwiftUI
import WebKit

/// The owner's console, as the computer serves it, signed in with a cookie that's gone with
/// the page. The access token itself never gets to it.
struct ConsolePage: View {
    let target: Target
    @State private var console: Native.Console?
    @State private var problem: String?

    var body: some View {
        Group {
            if let console {
                ConsoleWeb(console: console, failed: { problem = $0; self.console = nil }).ignoresSafeArea(edges: .bottom)
            } else if let problem {
                ContentUnavailableView {
                    Label("Couldn’t open the console", systemImage: "slider.horizontal.3")
                } description: { Text(problem) } actions: { Button("Try again") { self.problem = nil } }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task {
                        do { console = try await Native.console(target) } catch { problem = error.localizedDescription }
                    }
            }
        }
        .navigationTitle("Console")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ConsoleWeb: UIViewRepresentable {
    let console: Native.Console
    let failed: (String) -> Void

    func makeCoordinator() -> Guide { Guide(console.url, failed) }

    func makeUIView(context: Context) -> WKWebView {
        let how = WKWebViewConfiguration()
        how.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: how)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        let url = console.url
        Task {
            if let c = console.cookie, let host = url.host() {
                var about: [HTTPCookiePropertyKey: Any] = [.name: c.name, .value: c.value, .domain: host, .path: "/admin", .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict]
                if url.scheme == "https" { about[.secure] = "TRUE" }
                if let cookie = HTTPCookie(properties: about) { await how.websiteDataStore.httpCookieStore.setCookie(cookie) }
            }
            web.load(URLRequest(url: url))
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    /// Keeps the page to the console: anything else opens in the browser.
    final class Guide: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let home: URL
        private let failed: (String) -> Void
        init(_ home: URL, _ failed: @escaping (String) -> Void) { (self.home, self.failed) = (home, failed) }

        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if isConsole(url, of: home) || url.scheme == "about" { return .allow }
            if action.navigationType == .linkActivated { out(url) }
            return .cancel
        }

        func webView(_ web: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url { out(url) }
            return nil
        }

        func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if (error as? URLError)?.code != .cancelled { failed(error.localizedDescription) }
        }

        private func out(_ url: URL) { if ["http", "https"].contains(url.scheme) { UIApplication.shared.open(url) } }
    }
}

/// A page of the console at this address, and not some other page.
nonisolated func isConsole(_ url: URL, of home: URL) -> Bool {
    (url.scheme, url.host(), url.port) == (home.scheme, home.host(), home.port) && (url.path() == "/admin" || url.path().hasPrefix("/admin/"))
}
