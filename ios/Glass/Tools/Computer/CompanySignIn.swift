import AuthenticationServices
import SwiftUI

/// Letting this device in with a company account: single sign-on, or a directory's user name
/// and password. Either way the computer answers with a pass, kept like one from a link.
@Observable
final class CompanySignIn {
    @ObservationIgnored private unowned let session: SessionModel
    private(set) var ways: Native.Company?
    private(set) var busy = false
    private(set) var problem: String?
    /// The user name and password are asked for.
    var asking = false
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var web: WebSignIn?

    init(_ session: SessionModel) { self.session = session }

    var offered: Bool { ways?.sso == true || ways?.ldap == true }

    /// Asks the computer what it takes, once someone may need it.
    func look() {
        guard ways == nil, looking == nil, session.target.remote == nil else { return }
        looking = Task {
            ways = try? await Native.company(session.target)
            looking = nil
        }
    }

    func reset() {
        looking?.cancel()
        looking = nil
        (ways, problem, asking) = (nil, nil, false)
    }

    func signOn() {
        guard !busy else { return }
        (busy, problem) = (true, nil)
        Task {
            defer { (busy, web) = (false, nil) }
            do {
                let page = try await Native.ssoStart(session.target)
                let web = WebSignIn()
                self.web = web
                guard let back = try await web.run(page.url) else { return }
                guard let code = Self.code(in: back) else { throw Problem("Sign-in didn’t work. Try again.") }
                try await Native.ssoFinish(session.target, code: code, verifier: page.verifier)
                letIn()
            } catch { problem = error.localizedDescription }
        }
    }

    /// What's wrong, if anything is.
    func signIn(user: String, password: String) async -> String? {
        do {
            try await Native.directory(session.target, user: user, password: password)
            asking = false
            letIn()
            return nil
        } catch { return error.localizedDescription }
    }

    private func letIn() { if !session.left { session.openWithPass() } }

    nonisolated static let scheme = "web+glass"

    nonisolated static func code(in url: URL) -> String? {
        guard url.scheme == scheme, url.host() == "sso" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "code" }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// The company's own page, in a browser of the system's that this app can't look into.
private final class WebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var web: ASWebAuthenticationSession?

    /// Nil: closed without signing in.
    func run(_ url: URL) async throws -> URL? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL?, any Error>) in
            let web = ASWebAuthenticationSession(url: url, callback: .customScheme(CompanySignIn.scheme)) { @Sendable back, error in
                if let back {
                    c.resume(returning: back)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    c.resume(returning: nil)
                } else {
                    c.resume(throwing: error ?? Problem("Sign-in didn’t work. Try again."))
                }
            }
            web.presentationContextProvider = self
            self.web = web
            // (When it can't, it says so to the handler above.)
            web.start()
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.window ?? ASPresentationAnchor(windowScene: UIApplication.shared.scene!)
    }
}

/// The ways in with a company account, where the computer has them.
struct CompanyButtons: View {
    @Bindable var company: CompanySignIn

    var body: some View {
        if company.ways?.sso == true {
            Button(company.busy ? "Signing in…" : "Sign in with your company account") { company.signOn() }
                .modifier(Main()).disabled(company.busy)
        }
        if company.ways?.ldap == true {
            if company.ways?.sso == true {
                Button("Use a user name and password") { company.asking = true }.modifier(Second())
            } else {
                Button("Sign in with your company account") { company.asking = true }.modifier(Main())
            }
        }
        if let problem = company.problem {
            Label(problem, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.bad)
        }
        switch company.ways?.why {
        case "old": Text("To sign in with your company account here, Glass on that computer has to be updated first.").font(.footnote).foregroundStyle(.secondary)
        case "open": Text("It takes company accounts, but not at this address: it isn’t encrypted. Connect over Tailscale to use yours.").font(.footnote).foregroundStyle(.secondary)
        default: EmptyView()
        }
    }
}

struct CompanySheet: ViewModifier {
    @Bindable var company: CompanySignIn
    func body(content: Content) -> some View { content.sheet(isPresented: $company.asking) { DirectorySheet(company: company) } }
}

private struct DirectorySheet: View {
    let company: CompanySignIn
    @State private var user = ""
    @State private var password = ""
    @State private var wrong: String?
    @State private var waiting = false
    @FocusState private var typing: Field?
    @Environment(\.dismiss) private var dismiss

    private enum Field { case user, password }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("User name", text: $user)
                        .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($typing, equals: .user).submitLabel(.next).onSubmit { typing = .password }
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($typing, equals: .password).submitLabel(.go).onSubmit(go)
                        .onChange(of: password) { if !password.isEmpty { wrong = nil } }
                } footer: {
                    if let wrong { Text(wrong).foregroundStyle(.bad) } else { Text("Your company account’s. The password isn’t kept on this device.") }
                }
                Section {
                    Button(waiting ? "Signing in…" : "Sign in", action: go).modifier(Main())
                        .disabled(!ready)
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .close) { dismiss() } } }
        }
        .tint(.accent)
        .presentationDetents([.large])
        .interactiveDismissDisabled(waiting)
        .onAppear { typing = .user }
    }

    private var ready: Bool { !waiting && !password.isEmpty && !user.trimmingCharacters(in: .whitespaces).isEmpty }

    private func go() {
        guard ready else { return }
        waiting = true
        Task {
            wrong = await company.signIn(user: user.trimmingCharacters(in: .whitespaces), password: password)
            waiting = false
            if wrong != nil { (password, typing) = ("", .password) }
        }
    }
}
