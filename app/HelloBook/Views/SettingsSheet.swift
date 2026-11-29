import SwiftUI

/// Screen 7 — double-tap. The only place progress is shown while reading. Text size = the only size control.
struct SettingsSheet: View {
    @EnvironmentObject var model: AppModel
    let book: Book
    let content: BookContent?
    let position: ReadingPosition?
    let contents: () -> Void
    let gestures: () -> Void
    let shelf: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(book.displayTitle).font(Theme.ui(20, .medium)).foregroundStyle(Theme.text)
                    HStack {
                        Text("\(Int((progress * 100).rounded()))% read")
                        if let label = chapterLabel { Text("·"); Text(label) }
                    }.font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                    ProgressView(value: progress).tint(Theme.accent)
                }
                Button("Continue reading") { dismiss() }.buttonStyle(PillButton()).frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 10) {
                    HStack { Text("Text size"); Spacer(); Text("\(Int(model.textSize))").monospacedDigit() }
                        .font(Theme.ui(15)).foregroundStyle(Theme.text)
                    HStack(spacing: 12) {
                        Text("A").font(Theme.ui(14))
                        Slider(value: $model.textSize, in: Double(Theme.readingRange.lowerBound)...Double(Theme.readingRange.upperBound), step: 1) { editing in
                            if !editing { model.saveSettings() }
                        }
                        Text("A").font(Theme.ui(22))
                    }.foregroundStyle(Theme.secondary)
                }
                .padding(16).background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
                VStack(spacing: 0) {
                    row("Contents", detail: content.map { "\(max($0.realChapters.count, 1)) chapters" }, action: contents)
                    Divider().overlay(Theme.input)
                    row("Show gestures", action: gestures)
                    Divider().overlay(Theme.input)
                    row("Back to shelf", action: shelf)
                }
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
            }
            .padding(22)
        }
        .background(Theme.sheet)
    }

    private var progress: Double {
        guard let total = book.totalScenes, total > 0, let p = position else { return 0 }
        return min(1, Double(p.sceneN) / Double(total))
    }
    private var chapterLabel: String? {
        guard let content, let p = position, let i = content.chapterNumber(for: p.sceneN) else { return nil }
        return "Chapter \(i) of \(content.realChapters.count)"
    }

    private func row(_ title: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(Theme.ui(16)).foregroundStyle(Theme.text)
                Spacer()
                if let detail { Text(detail).font(Theme.ui(14)).foregroundStyle(Theme.dim) }
                Image(systemName: "chevron.right").font(.system(size: 13)).foregroundStyle(Theme.dim)
            }
            .padding(.horizontal, 16).frame(minHeight: 52).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
