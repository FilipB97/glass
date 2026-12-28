import Foundation
import UIKit

/// The native half (`crates/glass-ios`). What blocks is `async` here, on a queue of its own.
nonisolated enum Native {
    static let base = Bundle.main.object(forInfoDictionaryKey: "GlassBase") as? String ?? "https://glassdesk.dev"

    @MainActor static func start() {
        let dir = URL.applicationSupportDirectory.appending(path: "glass", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Passes and tokens are in here: this device's, not a backup's, and closed until it's first unlocked.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var kept = dir
        try? kept.setResourceValues(values)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: dir.path)
        glass_init(dir.path, UIDevice.current.name, base)
    }

    private static let queue = DispatchQueue(label: "glass.native", qos: .userInitiated, attributes: .concurrent)

    static func off<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: work()) } }
    }

    private static func take(_ s: UnsafeMutablePointer<CChar>?) -> Data? {
        guard let s else { return nil }
        defer { glass_free(s) }
        return Data(bytes: s, count: strlen(s))
    }

    private struct Answered<T: Decodable>: Decodable {
        var ok: T?
        var error: String?
    }

    /// `{"ok": …}`, or what went wrong thrown.
    private static func answer<T: Decodable & Sendable>(_ work: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?) async throws -> T? {
        let data = await off { take(work()) } ?? Data()
        let a = try JSONDecoder().decode(Answered<T>.self, from: data)
        if let error = a.error { throw Problem(error) }
        return a.ok
    }

    private static func must<T: Decodable & Sendable>(_ work: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?) async throws -> T {
        guard let v: T = try await answer(work) else { throw Problem("The answer was empty.") }
        return v
    }

    // MARK: Computers

    static func resolve(_ what: String) async throws -> Target { try await must { glass_resolve(what) } }

    struct Machine: Decodable, Sendable {
        var dns: String
        var name: String
        var os: String?
        var online: Bool?
        var glass: Bool?
        /// What it can be woken by.
        var macs: [String]?
    }
    static func machines(_ dns: String) async throws -> [Machine] { try await answer { glass_machines(dns) } ?? [] }
    static func isGlass(_ dns: String) async -> Bool { await off { glass_is_glass(dns) } }
    static func saved() async -> [SavedComputer] {
        let data = await off { take(glass_saved()) } ?? Data()
        return (try? JSONDecoder().decode([SavedComputer].self, from: data)) ?? []
    }
    struct Look: Decodable, Equatable, Sendable {
        var hash: String?
        var jpeg: Data?
        var stats: ComputerStats?
    }
    /// Its screen now and how it's doing, without opening it. `have`: the picture that's here
    /// already; nil: only the numbers. Nil: nothing for this device.
    static func peek(_ target: Target, have: String?) async throws -> Look? {
        let json = String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
        return try await answer { glass_peek(json, have) }
    }
    static func forget(id: String, dns: String) { glass_forget(id, dns) }
    static func nearbyID(_ key: String) -> String { take(glass_nearby_id(key)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    /// The key a computer opened at an address proves itself with there.
    static func proof(_ dns: String) -> String? { take(glass_proof(dns)).map { String(decoding: $0, as: UTF8.self) } }
    /// Answers a notification without opening the computer. False: too late.
    static func act(_ target: Target, _ act: Data, proof: String?) async throws -> Bool {
        let (to, what) = (String(decoding: try JSONEncoder().encode(target), as: UTF8.self), String(decoding: act, as: UTF8.self))
        return try await must { glass_act(to, what, proof) }
    }

    // MARK: The account

    struct Page: Decodable, Sendable { var url: URL }
    static var signedIn: Bool { glass_signed_in() }
    static func signIn() async throws -> Page { try await must { glass_sign_in() } }
    static func signInDone() async throws -> Bool { try await must { glass_sign_in_done() } }
    static func passkeyOptions() async throws -> PasskeyOptions { try await must { glass_passkey_options() } }
    static func passkeySignIn(_ passkey: String) async throws { let _: Bool? = try await answer { glass_passkey_sign_in(passkey) } }
    static func deleteAccount(_ passkey: String) async throws { let _: Bool? = try await answer { glass_delete_account(passkey) } }
    static func signOut() async { await off { glass_sign_out() } }

    struct AccountRow: Decodable, Sendable {
        var key: String
        var name: String
        var online: Bool
    }
    /// Nil: not signed in.
    static func accountComputers() async throws -> [AccountRow]? { try await answer { glass_account_computers() } }

    struct Opening: Decodable, Sendable {
        var cmd: String
        var options: PasskeyOptions
    }
    static func openOptions(_ id: Int64) async throws -> Opening { try await must { glass_open_options(id) } }
    static func openWith(_ id: Int64, cmd: String, passkey: String) async throws { let _: Bool? = try await answer { glass_open_with(id, cmd, passkey) } }

    // MARK: A session

    static func open(_ target: Target, sound: Bool) -> Int64 {
        guard let json = try? JSONEncoder().encode(target) else { return 0 }
        return glass_open(String(decoding: json, as: UTF8.self), sound)
    }

    /// Waits for news of a session; nil once it's closed.
    static func next(_ id: Int64) async -> News? {
        while true {
            // Read there too: a long chat comes as one big piece.
            let news = await off { take(glass_next(id)).map { data in Result { try JSONDecoder().decode(News.self, from: data) } } }
            switch news {
            case nil: return nil
            case .success(let n): return n
            case .failure(let error): print("glass: news not understood: \(error)")
            }
        }
    }

    /// The picture that came from the computer's clipboard.
    static func clipboardImage(_ id: Int64) -> Data? {
        var data = Data()
        let there = withUnsafeMutablePointer(to: &data) { to in
            glass_clipboard_image(id, { context, bytes, count in context?.assumingMemoryBound(to: Data.self).pointee = Data(bytes: bytes, count: count) }, to)
        }
        return there && !data.isEmpty ? data : nil
    }

    static func control(_ id: Int64, _ message: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: message) else { return }
        glass_control(id, String(decoding: json, as: UTF8.self))
    }

    // MARK: The computer: waking one, a company account, its console

    private static func json(_ target: Target) throws -> String { String(decoding: try JSONEncoder().encode(target), as: UTF8.self) }

    static func macs(_ target: Target) async throws -> [String] {
        let t = try json(target)
        return try await answer { glass_macs(t) } ?? []
    }
    static func wake(by target: Target, macs: [String]) async throws {
        let t = try json(target)
        let _: Bool? = try await answer { glass_wake(t, macs.joined(separator: ",")) }
    }

    struct Company: Decodable, Equatable, Sendable {
        var sso: Bool
        var ldap: Bool
        /// It has one that doesn't work from here: its Glass is "old", or the address is "open".
        var why: String?
    }
    static func company(_ target: Target) async throws -> Company {
        let t = try json(target)
        return try await must { glass_company(t) }
    }
    struct SignInPage: Decodable, Sendable {
        var url: URL
        var verifier: String
    }
    static func ssoStart(_ target: Target) async throws -> SignInPage {
        let t = try json(target)
        return try await must { glass_sso_start(t) }
    }
    static func ssoFinish(_ target: Target, code: String, verifier: String) async throws {
        let t = try json(target)
        let _: Bool? = try await answer { glass_sso_finish(t, code, verifier) }
    }
    static func directory(_ target: Target, user: String, password: String) async throws {
        let t = try json(target)
        let _: Bool? = try await answer { glass_directory(t, user, password) }
    }

    struct Console: Decodable, Sendable {
        struct Cookie: Decodable, Sendable { var name: String, value: String }
        var url: URL
        var cookie: Cookie?
    }
    static func console(_ target: Target) async throws -> Console {
        let t = try json(target)
        return try await must { glass_console(t) }
    }
}

/// What went wrong, in words for the person.
nonisolated struct Problem: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

/// What to ask the passkey (WebAuthn's request options).
nonisolated struct PasskeyOptions: Decodable, Sendable {
    var challenge: String
    var rpId: String?
}

/// Where a computer is and how to get in, as the native half has it.
nonisolated struct Target: Codable, Hashable, Sendable {
    var name: String
    var dns: String
    var token: String?
    var link: String?
    /// The introducer's address and the computer's public key.
    var remote: [String]?
    var at: String?
    var typed: String?
}

/// How a session is.
nonisolated struct News: Decodable, Sendable {
    enum Status: String, Decodable, Sendable { case connecting, live, refused }
    struct Passkey: Decodable, Sendable { var url: URL }
    struct Stats: Decodable, Sendable {
        var fps: Double
        var ms: Double
        var rtt: Double
        var mbps = 0.0
        var codec = ""
    }
    struct Display: Decodable, Sendable, Identifiable, Equatable {
        var id: DisplayID
        var name: String?
        var width: Int?
        var height: Int?
        // Where it stands on the desk, in points.
        var x: Double?
        var y: Double?
        var main: Bool?
        var builtin: Bool?
    }
    /// A display (or a window) that's being shown.
    struct Stream: Decodable, Sendable, Equatable {
        var id: DisplayID
        var width: Double, height: Double
        var x = 0.0, y = 0.0
        var pointsWidth = 0.0, pointsHeight = 0.0
    }
    /// A number on some computers, a name on others: given back as it came.
    enum DisplayID: Decodable, Hashable, Sendable {
        case number(Int), name(String)
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let n = try? c.decode(Int.self) { self = .number(n) } else { self = .name(try c.decode(String.self)) }
        }
        var value: Any {
            switch self {
            case .number(let n): n
            case .name(let s): s
            }
        }
    }
    struct Message: Decodable, Sendable {
        var t: String
        var text: String?
        var msg: String?
        var from: String?
        /// Whose session a chat message came from.
        var sender: UInt64?
        var on: Bool?
        /// The text field is a password's.
        var secret: Bool?
        var name: String?
        var path: String?
        var error: String?
        var done: Double?
        var total: Double?
        var dir: String?
        // A file on its way: where in the file browser it came from, and that it waits for the connection.
        var fetch: String?
        var paused: Bool?
        // Its rich text, and that there's a picture to ask for.
        var html: String?
        var image: Bool?
        // A pointer's shape.
        var id: UInt32?
        var w: Int?
        var h: Int?
        var hx: Double?
        var hy: Double?
        var scale: Double?
        // The text cursor.
        var x: Double?
        var y: Double?
        var caretHeight: Double?
        var rgba: String?
        // What the computer is; hosts before 0.28 don't say.
        var model: String?
        var picture: String?
        // A locked screen: what to sign to open it.
        var ask: FaceUnlock.Ask?

        private enum Keys: String, CodingKey { case t, text, msg, from, sender, on, secret, name, path, error, done, total, dir, id, w, h, hx, hy, scale, rgba, model, picture, ask, x, y, fetch, paused, html, image }
        /// Fields go by the message's kind: one of another type than expected is only not there.
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            func get<T: Decodable>(_ k: Keys) -> T? { try? c.decodeIfPresent(T.self, forKey: k) }
            t = try c.decode(String.self, forKey: .t)
            text = get(.text); msg = get(.msg); from = get(.from); sender = get(.sender); on = get(.on); secret = get(.secret); name = get(.name); path = get(.path)
            error = get(.error); done = get(.done); total = get(.total); dir = get(.dir)
            id = get(.id); w = get(.w); h = get(.h); hx = get(.hx); hy = get(.hy); scale = get(.scale); rgba = get(.rgba); model = get(.model); picture = get(.picture); ask = get(.ask)
            fetch = get(.fetch); paused = get(.paused); html = get(.html); image = get(.image)
            x = get(.x); y = get(.y); caretHeight = get(.h)
        }
    }

    var status: Status
    var msg: String
    var needsToken: Bool
    var passkey: Passkey?
    var confirm: String?
    var os: String?
    var computer: String?
    var input: Bool
    /// It takes a trackpad's gestures as they are.
    var gestures: Bool
    /// Its lock screen can be opened from here (once that's set up).
    var unlock: Bool
    var width: Int
    var height: Int
    var picture: Bool
    var stats: Stats
    var displays: [Display]
    var streams: [Stream]
    var inbox: [Message]
    var tools: [ToolMessage]
    /// What the computer can do and what this device may, as JSON (`Abilities`).
    var welcome: String
}
