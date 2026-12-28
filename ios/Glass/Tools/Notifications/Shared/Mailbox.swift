import CryptoKit
import Foundation
import Security
import UserNotifications

/// A computer that may send this device notifications, and what opens them. Shared between the
/// app and its notification extension, which has only this folder of the app.
///
/// Each computer gets a key pair of its own, so what opens a message also says who sent it.
nonisolated struct Correspondent: Codable, Equatable, Sendable {
    struct Kinds: Codable, Equatable, Sendable {
        var chat = true, asks = true, activity = false, computer = true, offline = false
    }
    /// The computer's own public key (VAPID): the same however it's reached.
    let host: String
    /// Its id in the app's list, and its name.
    var id: String
    var name: String
    var privateKey = P256.KeyAgreement.PrivateKey().rawRepresentation
    var auth = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    /// Proves an answer from a notification came from this device.
    var key: String?
    /// Where it sends, and this device's token that's for.
    var endpoint: String?
    var token: String?
    var kinds = Kinds()
    /// The ways to it, best first (`Target`s as JSON, with nothing secret in them).
    var ways: [Data] = []
    /// What it proves itself with at an address, by the way's name for it.
    var proofs: [String: String] = [:]
    /// Forgotten here at this time; it hasn't heard yet.
    var over: Date?

    var publicKey: Data { (try? P256.KeyAgreement.PrivateKey(rawRepresentation: privateKey).publicKey.x963Representation) ?? Data() }

    /// Opens a message encrypted as for Web Push (RFC 8291, one aes128gcm record; `encrypt` in
    /// crates/glass-host/src/push.rs). Nil: it isn't from this computer.
    func open(_ message: Data) -> Data? {
        let m = [UInt8](message)
        // Salt, record size, the length of the sender's key, and that key.
        guard m.count >= 16 + 4 + 1 + 65 + 17, m[20] == 65 else { return nil }
        let (salt, sender, sealed) = (Data(m[0..<16]), Data(m[21..<86]), m[86...])
        guard let mine = try? P256.KeyAgreement.PrivateKey(rawRepresentation: privateKey),
              let theirs = try? P256.KeyAgreement.PublicKey(x963Representation: sender),
              let shared = try? mine.sharedSecretFromKeyAgreement(with: theirs) else { return nil }
        let info = Data("WebPush: info\0".utf8) + mine.publicKey.x963Representation + sender
        let secret = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: info, outputByteCount: 32)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt, info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt, info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12).withUnsafeBytes { Data($0) }
        guard let box = try? AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let plain = try? AES.GCM.open(box, using: key),
              // The end of the last record, then only padding.
              let end = plain.lastIndex(where: { $0 != 0 }), plain[end] == 2 else { return nil }
        return plain[..<end]
    }
}

nonisolated extension Correspondent.Kinds {
    /// Those kept by an earlier version don't have the newer ones.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chat = try c.decodeIfPresent(Bool.self, forKey: .chat) ?? chat
        asks = try c.decodeIfPresent(Bool.self, forKey: .asks) ?? asks
        activity = try c.decodeIfPresent(Bool.self, forKey: .activity) ?? activity
        computer = try c.decodeIfPresent(Bool.self, forKey: .computer) ?? computer
        offline = try c.decodeIfPresent(Bool.self, forKey: .offline) ?? offline
    }
}

/// What a computer says in one (`payload` in push.rs).
nonisolated struct Letter: Decodable, Sendable {
    struct Answer: Decodable, Sendable {
        var what: String
        var id: UInt64
    }
    struct About: Decodable, Sendable {
        var kind: String?
        var answer: Answer?
    }
    struct Note: Decodable, Sendable {
        var title: String
        var body: String?
        var tag: String?
        var data: About?
    }
    var notification: Note
}

/// Everyone who may write, in the keychain the app and its extension share, readable from the
/// first unlock on: notifications come while the device is locked.
nonisolated enum Mailbox {
    static let group = "group.dev.glassdesk.app"
    static let service = "notifications"

    private static var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccessGroup: group, kSecUseDataProtectionKeychain: true]
    }

    static func all() -> [Correspondent] {
        var q = item
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [Data] else { return [] }
        return items.compactMap { try? JSONDecoder().decode(Correspondent.self, from: $0) }
    }

    @discardableResult
    static func keep(_ c: Correspondent) -> Bool {
        guard let data = try? JSONEncoder().encode(c) else { return false }
        var q = item
        q[kSecAttrAccount] = c.host
        let changed = SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard changed == errSecItemNotFound else { return changed == errSecSuccess }
        q[kSecValueData] = data
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func remove(_ host: String) {
        var q = item
        q[kSecAttrAccount] = host
        SecItemDelete(q as CFDictionary)
    }

    /// Who sent it, and what it says.
    static func open(_ message: Data, from all: [Correspondent]) -> (Correspondent, Letter)? {
        for c in all {
            guard let plain = c.open(message) else { continue }
            return (try? JSONDecoder().decode(Letter.self, from: plain)).map { (c, $0) }
        }
        return nil
    }

    /// Notifications since Glass was last opened: its badge.
    static var unread: Int {
        get { UserDefaults(suiteName: group)?.integer(forKey: "unread") ?? 0 }
        set { UserDefaults(suiteName: group)?.set(newValue, forKey: "unread") }
    }
}

nonisolated extension Data {
    /// base64url, with or without its padding.
    init?(web text: String) {
        let s = text.replacing("-", with: "+").replacing("_", with: "/").replacing("=", with: "")
        self.init(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4))
    }
}

/// What a notification says about itself to the app.
nonisolated enum Slip {
    static let computer = "computer", tag = "tag", what = "what", id = "id"
    /// Its buttons, by what they answer.
    static func category(_ what: String) -> String? { ["connect", "agent"].contains(what) ? "answer.\(what)" : nil }
}

/// What a computer said, as this device shows it.
nonisolated func fill(_ content: UNMutableNotificationContent, _ from: Correspondent, _ letter: Letter) {
    let note = letter.notification
    content.title = note.title
    content.subtitle = from.name
    content.body = note.body ?? ""
    content.threadIdentifier = from.host
    var slip: [String: Any] = [Slip.computer: from.host]
    slip[Slip.tag] = note.tag
    // Forgotten here, and it hasn't heard: it can't be kept from showing, only from ringing.
    guard from.over == nil else {
        content.userInfo = slip
        content.sound = nil
        content.interruptionLevel = .passive
        return
    }
    if let answer = note.data?.answer, from.key != nil, let category = Slip.category(answer.what) {
        content.categoryIdentifier = category
        slip[Slip.what] = answer.what
        slip[Slip.id] = String(answer.id)
    }
    // Someone is waiting for a minute, or an agent until it's answered.
    if note.data?.kind == "ask" { content.interruptionLevel = .timeSensitive }
    content.userInfo = slip
}
