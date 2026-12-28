import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Opens a Mac's lock screen with this device's Face ID, Touch ID or passcode
/// (`crates/glass-host/src/unlock.rs` is the Mac's side).
///
/// A key in this device's Secure Enclave says yes. With it goes a secret kept behind the same
/// lock, which opens the Mac's password: that's kept on the Mac, sealed, and never here. Each
/// computer has its own key and secret, which leave with this device's app.
enum FaceUnlock {
    /// What a locked Mac asks to have signed.
    nonisolated struct Ask: Decodable, Equatable, Sendable {
        nonisolated struct Passkey: Decodable, Equatable, Sendable {
            var origin: String
            var id: String
        }
        var challenge: String
        var passkeys: [Passkey]
    }

    /// One just made: kept only once the computer has taken it.
    struct Made {
        let message: [String: Any]
        let keep: () throws -> Void
    }

    private static var biometry: LABiometryType {
        let lock = LAContext()
        _ = lock.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return lock.biometryType
    }

    /// What a person would call it.
    static var kind: String {
        switch biometry {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        default: "your passcode"
        }
    }
    static var icon: String {
        switch biometry {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        default: "lock.open"
        }
    }

    /// No website can have this name, so none can ask for an answer; and it's another for each
    /// computer, so none can ask for one meant for another. (As in `viewer/unlock.rs`.)
    static func origin(_ t: Target) -> String { origin(t.remote.flatMap { $0.count == 2 ? $0[1] : nil } ?? t.dns) }
    private static func origin(_ computer: String) -> String {
        "https://" + SHA256.hash(data: Data(computer.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() + ".glass-app.invalid"
    }

    /// This device's key among those the Mac takes.
    static func key(for ask: Ask, _ t: Target) -> String? {
        let here = origin(t)
        guard let id = saved("id", here).map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
        return ask.passkeys.contains { $0.origin == here && $0.id == id } ? id : nil
    }

    static func make(_ t: Target, _ name: String) async throws -> Made {
        let lock = try await person("Let this device unlock \(name)")
        let here = origin(t), id = random(16).base64URL, secret = random(32)
        let key = try Signer.make(lock)
        let message: [String: Any] = ["t": "unlockSetup", "origin": here, "id": id, "public_key": key.publicKey.base64URL, "secret": secret.base64URL]
        return Made(message: message) {
            // The one there was opened nothing any more.
            forget(origin: here)
            try save(secret, "secret", here, locked: true)
            try save(key.kept, "key", here)
            try save(Data(id.utf8), "id", here)
        }
    }

    /// The `unlock` message, once this device has made sure who it is.
    static func answer(_ ask: Ask, _ t: Target, _ name: String) async throws -> [String: Any] {
        let here = origin(t)
        guard let id = key(for: ask, t), let kept = saved("key", here) else { throw Problem("Set up unlocking \(name) again.") }
        let lock = try await person("Unlock \(name)")
        guard let secret = saved("secret", here, lock) else { throw Problem("Set up unlocking \(name) again.") }
        // What a browser would say for a passkey (WebAuthn).
        let client = try JSONSerialization.data(withJSONObject: ["type": "webauthn.get", "challenge": ask.challenge, "origin": here, "crossOrigin": false], options: .withoutEscapingSlashes)
        let site = here.dropFirst("https://".count)
        // It's them, and this device checked. (No count: 0.)
        let device = Data(SHA256.hash(data: Data(site.utf8))) + [0x05, 0, 0, 0, 0]
        let signature = try Signer.open(kept, lock).sign(device + Data(SHA256.hash(data: client)))
        return ["t": "unlock", "id": id, "client_data": client.base64URL, "authenticator_data": device.base64URL, "signature": signature.base64URL, "secret": secret.base64URL]
    }

    static func forget(_ kept: Kept) {
        switch kept {
        case .address(_, let dns), .tailnet(let dns): forget(origin: origin(dns))
        case .link(let key): forget(origin: origin(key))
        }
    }

    // MARK: Who it is

    /// Tests can't show a face.
    #if DEBUG
    static var trusting = UserDefaults.standard.bool(forKey: "GlassTrusting")
    #endif

    private static func person(_ why: String) async throws -> LAContext {
        let lock = LAContext()
        #if DEBUG && targetEnvironment(simulator)
        if trusting { return lock }
        #endif
        guard lock.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { throw Problem("Set a passcode on this device first.") }
        do {
            guard try await lock.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why) else { throw CancellationError() }
        } catch { throw CancellationError() }
        return lock
    }

    /// Only for whoever unlocks this device, on this device, and gone if its passcode goes.
    fileprivate static func access(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, flags, nil) else { throw Problem("This device couldn’t keep a key.") }
        return a
    }

    private static func random(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    // MARK: The keychain

    private static func item(_ what: String, _ origin: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "unlock.\(what)", kSecAttrAccount: origin]
    }

    private static func save(_ data: Data, _ what: String, _ origin: String, locked: Bool = false) throws {
        var q = item(what, origin)
        q[kSecValueData] = data
        q[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #if !targetEnvironment(simulator) // It has no passcode to lock with.
        if locked {
            q[kSecAttrAccessible] = nil
            q[kSecAttrAccessControl] = try access(.userPresence)
        }
        #endif
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw Problem("This device couldn’t keep a key (\(status)).") }
    }

    private static func saved(_ what: String, _ origin: String, _ lock: LAContext? = nil) -> Data? {
        var q = item(what, origin)
        q[kSecReturnData] = true
        if let lock { q[kSecUseAuthenticationContext] = lock }
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    private static func forget(origin: String) {
        for what in ["secret", "key", "id"] { SecItemDelete(item(what, origin) as CFDictionary) }
    }
}

/// A key that never leaves this device's Secure Enclave. (Simulators: a plain one.)
private struct Signer {
    let publicKey: Data
    /// What to keep: useless anywhere else.
    let kept: Data
    let sign: (Data) throws -> Data

    static func make(_ lock: LAContext) throws -> Signer {
        #if targetEnvironment(simulator)
        plain(P256.Signing.PrivateKey())
        #else
        enclave(try SecureEnclave.P256.Signing.PrivateKey(accessControl: FaceUnlock.access([.privateKeyUsage, .userPresence]), authenticationContext: lock))
        #endif
    }

    static func open(_ kept: Data, _ lock: LAContext) throws -> Signer {
        #if targetEnvironment(simulator)
        plain(try P256.Signing.PrivateKey(rawRepresentation: kept))
        #else
        enclave(try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: kept, authenticationContext: lock))
        #endif
    }

    #if targetEnvironment(simulator)
    private static func plain(_ k: P256.Signing.PrivateKey) -> Signer {
        Signer(publicKey: k.publicKey.derRepresentation, kept: k.rawRepresentation) { try k.signature(for: $0).derRepresentation }
    }
    #else
    private static func enclave(_ k: SecureEnclave.P256.Signing.PrivateKey) -> Signer {
        Signer(publicKey: k.publicKey.derRepresentation, kept: k.dataRepresentation) { try k.signature(for: $0).derRepresentation }
    }
    #endif
}
