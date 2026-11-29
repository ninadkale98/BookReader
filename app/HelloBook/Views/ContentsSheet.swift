import SwiftUI

/// ☰ Contents — the book's table of contents in its real hierarchy (chapters → their sections). Tap → jump.
struct ContentsSheet: View {
    let book: Book
    let content: BookContent
    let current: Int
    let jump: (Int) -> Void

    struct Entry: Identifiable {
        let title: String
        let first: Int
        let next: Int
        let depth: Int
        var id: Int { first * 10 + depth }
    }

    var body: some View {
        let entries = Self.entries(content)
        let here = entries.filter { $0.depth == 0 }.last { $0.first <= current }?.id
        VStack(alignment: .leading, spacing: 4) {
            Text("Contents").font(Theme.ui(22, .medium)).foregroundStyle(Theme.text).padding(.top, 22)
            Text(book.displayTitle).font(Theme.ui(14)).foregroundStyle(Theme.secondary).padding(.bottom, 12)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { e in
                            Button { jump(e.first) } label: {
                                Text(e.title)
                                    .font(Theme.ui(e.depth == 0 ? 16 : 15, e.depth == 0 ? .medium : .regular))
                                    .foregroundStyle(e.id == here ? Theme.accent : (e.depth == 0 ? Theme.text : Theme.secondary))
                                    .lineLimit(2)
                                    .padding(.leading, CGFloat(e.depth) * 20)
                                    .padding(.horizontal, 14).padding(.vertical, e.depth == 0 ? 13 : 9)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(e.id == here ? Theme.accentTint : .clear, in: RoundedRectangle(cornerRadius: 12))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(e.id)
                            .accessibilityAddTraits(e.id == here ? .isSelected : [])
                        }
                    }
                    .padding(.bottom, 30)
                }
                .onAppear { if let here { proxy.scrollTo(here, anchor: .center) } }
            }
        }
        .padding(.horizontal, 16)
        .background(Theme.sheet)
    }

    /// Chapters (top level) with the book's own sub-headings nested under them. Books without chapters:
    /// their headings; nothing at all → parts of ~40 paragraphs.
    static func entries(_ content: BookContent) -> [Entry] {
        let real = content.realChapters
        let last = (content.scenes.last?.n ?? 1) + 1
        let headings = content.scenes.filter { $0.kind == "heading" && !($0.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
        if !real.isEmpty {
            var out: [Entry] = []
            for (i, ch) in real.enumerated() {
                let next = i + 1 < real.count ? real[i + 1].firstScene : last
                let name = ch.title.isEmpty ? "Chapter \(i + 1)" : ch.title
                out.append(Entry(title: name, first: ch.firstScene, next: next, depth: 0))
                // sub-headings inside this chapter: deeper level than the chapter's own heading, no repeats
                let inside = headings.filter { $0.n > ch.firstScene && $0.n < next }
                let top = headings.first { $0.n >= ch.firstScene && $0.n < next }?.level ?? 1
                var seen: Set<String> = [name.lowercased()]
                for h in inside where (h.level ?? 1) > top {
                    let t = (h.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard seen.insert(t.lowercased()).inserted else { continue }
                    out.append(Entry(title: t, first: h.n, next: next, depth: min(2, (h.level ?? 2) - top)))
                }
            }
            return out
        }
        if !headings.isEmpty {
            let top = headings.compactMap(\.level).min() ?? 1
            return headings.enumerated().map { i, h in
                Entry(title: h.text ?? "", first: h.n, next: i + 1 < headings.count ? headings[i + 1].n : last,
                      depth: min(2, (h.level ?? top) - top))
            }
        }
        let step = 40
        return stride(from: 1, through: max(1, last - 1), by: step).map { s in
            Entry(title: "Part \((s - 1) / step + 1)", first: s, next: s + step, depth: 0)
        }
    }
}
