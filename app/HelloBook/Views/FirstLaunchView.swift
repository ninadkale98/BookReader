import SwiftUI

/// Screen 1 — no books yet. The whole dashed card is one button.
struct FirstLaunchView: View {
    let addBook: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Spacer()
            Text("Let’s add your first book").font(Theme.ui(30, .medium)).foregroundStyle(Theme.text)
            Button(action: addBook) {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "doc.badge.plus").font(.system(size: 30)).foregroundStyle(Theme.accent)
                    Text("Add a PDF").font(Theme.ui(20, .medium)).foregroundStyle(Theme.text)
                    Text("Any book works. We’ll get it ready to read, and get your helper ready too.")
                        .font(Theme.ui(15)).foregroundStyle(Theme.secondary).multilineTextAlignment(.leading)
                    Text("Choose a PDF").font(Theme.ui(15, .medium)).foregroundStyle(Theme.accent).padding(.top, 6)
                }
                .padding(24).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.dim, style: StrokeStyle(lineWidth: 1.5, dash: [7, 6])))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(); Spacer()
        }
        .padding(24).frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}
