import Foundation
import Security

/// Stores the silent account's credentials in iCloud Keychain (synchronizable), so every Apple device of the
/// same person signs in to the same account. Falls back to a local file when the keychain isn't available
/// (e.g. an unsigned local Mac build) — then sync across devices won't work, but the app still runs.
struct Credentials: Codable, Equatable {
    let email: String
    let password: String
}

enum Keychain {
    private static let account = "silent"

    static func load() -> Credentials? {
        var query = base()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
           let c = try? JSONDecoder().decode(Credentials.self, from: data) {
            return c
        }
        if let data = try? Data(contentsOf: fallbackURL), let c = try? JSONDecoder().decode(Credentials.self, from: data) {
            return c
        }
        return nil
    }

    @discardableResult
    static func save(_ c: Credentials) -> Bool {
        let data = (try? JSONEncoder().encode(c)) ?? Data()
        SecItemDelete(base() as CFDictionary)
        var add = base()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess { return true }
        // fallback: local only
        try? FileManager.default.createDirectory(at: fallbackURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fallbackURL, options: [.atomic, .completeFileProtection])
        return false
    }

    private static func base() -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Config.keychainService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanTrue as Any,   // iCloud Keychain
        ]
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    private static var fallbackURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HelloBook/account.json")
    }
}
