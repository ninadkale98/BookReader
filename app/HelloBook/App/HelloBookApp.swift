import SwiftUI

@main
struct HelloBookApp: App {
    @StateObject private var model = AppModel()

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
