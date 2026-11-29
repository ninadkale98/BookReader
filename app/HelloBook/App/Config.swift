import Foundation

/// Public settings only — no secrets ever live in the app.
enum Config {
    static let supabaseURL = URL(string: "https://plwqobbulcucgfkcuadl.supabase.co")!
    static let supabasePublishableKey = "sb_publishable_aQ_3Lz5DnkU1JJtGbju2TQ_ABVV87oO"
    static let apiURL = URL(string: "https://bookreader-api.fly.dev")!
    static let keychainService = "com.ninadkale.hellobook.account"
}
