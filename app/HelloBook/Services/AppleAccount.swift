import AuthenticationServices
import CryptoKit
import Foundation
import Supabase

/// Sign in with Apple (docs/ACCOUNT.md). Every install starts on a silent account (synced through iCloud Keychain,
/// so one person's iPhone, iPad and Mac already share it). Signing in with Apple *links* the Apple ID to that
/// account — nothing moves. Only when the Apple ID already belongs to another Hello Book account (e.g. a new
/// device of someone who linked before) does the app switch to it — and it asks first if this account has
/// books of its own.
enum AppleSignIn {
    /// A random nonce: Apple gets its SHA-256, Supabase the raw value.
    static func nonce() -> (raw: String, hashed: String) {
        let chars = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let raw = String(bytes.map { chars[Int($0) % chars.count] })
        let hashed = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        return (raw, hashed)
    }

    /// What to do once we know who owns the Apple ID.
    enum Decision: Equatable {
        case done                  // linked to this account (or already was)
        case switchNow             // the Apple ID has another account; this one has no books of its own → switch
        case askFirst(books: Int)  // …but this account has books of its own → ask before switching
    }

    static func decide(current: UUID, appleOwner: UUID, ownBooks: Int) -> Decision {
        if appleOwner == current { return .done }
        return ownBooks == 0 ? .switchNow : .askFirst(books: ownBooks)
    }
}

/// Session storage that lives only in memory — for the throwaway client that finds out who owns an Apple ID
/// without replacing the app's own session.
final class MemoryAuthStorage: AuthLocalStorage, @unchecked Sendable {
    private var items: [String: Data] = [:]
    private let lock = NSLock()
    func store(key: String, value: Data) throws { lock.lock(); items[key] = value; lock.unlock() }
    func retrieve(key: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return items[key] }
    func remove(key: String) throws { lock.lock(); items[key] = nil; lock.unlock() }
}

extension AppModel {
    static let appleAccountKey = "hbAppleAccount"     // this install switched to an Apple-only account
    static let onboardedKey = "hbOnboarded"

    /// Re-read whether this account has an Apple ID linked.
    func refreshAccount() async {
        guard let user = try? await supabase.auth.user() else { return }
        appleLinked = (user.identities ?? []).contains { $0.provider == "apple" }
        appleName = user.userMetadata["full_name"]?.stringValue
    }

    /// Step 1 after Apple's sheet: link, or find out the Apple ID's own account. A pending switch lands in
    /// `appleSwitch` (the caller asks the reader, then calls `confirmAppleSwitch`).
    func signInWithApple(_ auth: ASAuthorization, nonce: String) async throws -> AppleSignIn.Decision {
        guard let cred = auth.credential as? ASAuthorizationAppleIDCredential,
              let tokenData = cred.identityToken, let idToken = String(data: tokenData, encoding: .utf8) else {
            throw AppleError.noToken
        }
        let name = [cred.fullName?.givenName, cred.fullName?.familyName].compactMap { $0 }.joined(separator: " ")
        let creds = OpenIDConnectCredentials(provider: .apple, idToken: idToken, nonce: nonce)

        await refreshAccount()
        if appleLinked { return .done }
        do {
            try await supabase.auth.linkIdentityWithIdToken(credentials: creds)
            await saveName(name)
            await refreshAccount()
            return .done
        } catch {
            // Most likely the Apple ID already has its own account. Sign in to it on a throwaway client so this
            // device's session stays as it is until the reader agrees to switch.
            let probe = SupabaseClient(supabaseURL: Config.supabaseURL, supabaseKey: Config.supabasePublishableKey,
                                       options: .init(auth: .init(storage: MemoryAuthStorage(), autoRefreshToken: false)))
            guard let other = try? await probe.auth.signInWithIdToken(credentials: creds) else { throw error }
            guard let me = try? await supabase.auth.session.user.id else { throw error }
            let decision = AppleSignIn.decide(current: me, appleOwner: other.user.id, ownBooks: ownBooks.count)
            if decision == .done { await refreshAccount(); return .done }
            appleSwitch = (other.accessToken, other.refreshToken)
            if decision == .switchNow { try await confirmAppleSwitch() }
            return decision
        }
    }

    /// Move this install to the Apple ID's own account (its books, words and settings).
    func confirmAppleSwitch() async throws {
        guard let s = appleSwitch else { return }
        appleSwitch = nil
        try await supabase.auth.setSession(accessToken: s.access, refreshToken: s.refresh)
        UserDefaults.standard.set(true, forKey: Self.appleAccountKey)   // never fall back to the silent account
        positions = [:]; chapters = [:]; books = []
        try await refresh()
        await loadSettings()
        await loadWords()
        await refreshAccount()
        Task { await words.loadProgress() }
    }

    private func saveName(_ name: String) async {
        guard !name.isEmpty else { return }       // Apple shares the name only the first time
        _ = try? await supabase.auth.update(user: UserAttributes(data: ["full_name": .string(name)]))
    }

    enum AppleError: LocalizedError {
        case noToken
        var errorDescription: String? { "Apple didn’t send a sign-in. Please try again." }
    }
}

#if DEBUG
/// `-hbNoKeychain`: the Supabase session in a dev file (see Keychain.noKeychain).
final class DevFileAuthStorage: AuthLocalStorage, @unchecked Sendable {
    private let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HelloBook-dev/auth", isDirectory: true)
    private func url(_ key: String) -> URL { dir.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_")) }
    func store(key: String, value: Data) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try value.write(to: url(key), options: .atomic)
    }
    func retrieve(key: String) throws -> Data? { try? Data(contentsOf: url(key)) }
    func remove(key: String) throws { try? FileManager.default.removeItem(at: url(key)) }
}
#endif
