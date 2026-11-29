import SwiftUI

/// Screen 4 — shown once, own solid screen. Tap anywhere to start.
struct GesturesView: View {
    let close: () -> Void
    private let items: [(String, String, String)] = [
        ("hand.draw", "Scroll", "Read on, like any page."),
        ("hand.tap", "Tap a word", "Hear how it’s said."),
        ("hand.point.up.left.and.text", "Hold", "Hold for half a second to ask a question. Let go to send."),
        ("hand.tap.fill", "Double-tap", "Open settings: text size, chapters and more."),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Text("No buttons in your way").font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
                Text("Four simple gestures, that’s all.").font(Theme.ui(16)).foregroundStyle(Theme.secondary)
            }
            ForEach(items, id: \.1) { icon, title, detail in
                HStack(alignment: .top, spacing: 16) {
                    Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Theme.accent).frame(width: 36)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
                        Text(detail).font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                    }
                }
            }
            Spacer()
            Text("Tap anywhere to start").font(Theme.ui(16, .medium)).foregroundStyle(Theme.onAccent)
                .frame(maxWidth: .infinity).frame(height: 52).background(Theme.accent, in: Capsule())
        }
        .padding(28).frame(maxWidth: 560).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .contentShape(Rectangle())
        .onTapGesture(perform: close)
    }
}
