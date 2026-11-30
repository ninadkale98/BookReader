import SwiftUI

@main
struct HelloBookApp: App {
    @StateObject private var model = AppModel()

    init() {
        #if DEBUG
        // UI tests: `-hbOnboarding` shows the first-launch pages again (others pass `-hbOnboarded YES` to skip them)
        if ProcessInfo.processInfo.arguments.contains("-hbOnboarding") {
            UserDefaults.standard.set(false, forKey: AppModel.onboardedKey)
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 600)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 900, height: 1000)
        #endif
    }
}
