import Foundation

/// Public settings only — no secrets ever live in the app.
enum Config {
    static let supabaseURL = URL(string: "https://plwqobbulcucgfkcuadl.supabase.co")!
    static let supabasePublishableKey = "sb_publishable_aQ_3Lz5DnkU1JJtGbju2TQ_ABVV87oO"
    static var apiURL: URL {
        #if DEBUG
        // simulator testing against a local server: launch with `-hbAPI http://127.0.0.1:8931`
        if let s = UserDefaults.standard.string(forKey: "hbAPI"), let u = URL(string: s) { return u }
        #endif
        return URL(string: "https://bookreader-api.fly.dev")!
    }
    static let keychainService = "com.ninadkale.hellobook.account"
}
