import SwiftUI

/// Screen 8 — every chapter with its first line; current one marked "You're here". Tap → jump.
struct ContentsSheet: View {
    let book: Book
    let content: BookContent
    let current: Int
    let jump: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Contents").font(Theme.ui(22, .medium)).foregroundStyle(Theme.text).padding(.top, 22)
            Text("\(book.displayTitle) · \(rows.count) \(rows.count == 1 ? "chapter" : "chapters")")
                .font(Theme.ui(14)).foregroundStyle(Theme.secondary).padding(.bottom, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(rows, id: \.first) { r in
                            let here = r.first <= current && current < r.next
                            Button { jump(r.first) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(r.title).font(Theme.ui(16, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                                        Spacer()
                                        if here { Text("You’re here").font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent) }
                                    }
                                    if !r.preview.isEmpty {
                                        Text(r.preview).font(Theme.ui(14)).foregroundStyle(Theme.dim).lineLimit(1)
                                    }
                                }
                                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                                .background(here ? Theme.accentTint : Theme.card, in: RoundedRectangle(cornerRadius: 14))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).id(r.first)
                        }
                    }
                    .padding(.bottom, 30)
                }
                .onAppear { if let h = rows.last(where: { $0.first <= current }) { proxy.scrollTo(h.first, anchor: .center) } }
            }
        }
        .padding(.horizontal, 20)
        .background(Theme.sheet)
    }

    struct Row { let title: String; let first: Int; let next: Int; let preview: String }

    /// Real chapters; if a book has none, sections of 10 pages are not available yet → ~40 paragraphs each.
    private var rows: [Row] {
        let real = content.realChapters
        let firstLine: (Int) -> String = { n in
            content.scenes.first { $0.n >= n && $0.kind == "para" && !($0.text ?? "").isEmpty }?.text ?? ""
        }
        if !real.isEmpty {
            return real.enumerated().map { i, ch in
                let next = i + 1 < real.count ? real[i + 1].firstScene : Int.max
                let name = ch.title.isEmpty ? "Chapter \(i + 1)" : ch.title
                return Row(title: name, first: ch.firstScene, next: next, preview: firstLine(ch.firstScene + (ch.title.isEmpty ? 0 : 1)))
            }
        }
        let step = 40
        return stride(from: 1, through: max(1, content.scenes.last?.n ?? 1), by: step).map { s in
            Row(title: "Part \((s - 1) / step + 1)", first: s, next: s + step, preview: firstLine(s))
        }
    }
}
