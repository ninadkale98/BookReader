import SwiftUI

/// ☰ — Contents (with "Story so far") · People (stories only, spoiler-free) · Bookmarks · Discuss. Tap → jump.
struct ContentsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let book: Book
    let content: BookContent
    let current: Int
    let jump: (Int) -> Void

    enum Tab: Hashable { case contents, people, bookmarks, discuss }
    @State private var tab: Tab = .contents
    @State private var soFar: StorySoFar?
    @State private var soFarError = false

    struct Entry: Identifiable {
        let title: String
        let first: Int
        let next: Int
        let depth: Int
        var id: Int { first * 10 + depth }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(book.displayTitle).font(Theme.ui(22, .medium)).foregroundStyle(Theme.text).padding(.top, 22)
            Picker("", selection: $tab) {
                Text("Contents").tag(Tab.contents)
                if soFar?.isStory ?? true { Text("People").tag(Tab.people) }
                Text("Bookmarks").tag(Tab.bookmarks)
                Text("Discuss").tag(Tab.discuss)
            }
            .pickerStyle(.segmented)
            .padding(.vertical, 10)
            switch tab {
            case .contents: contentsList
            case .people: peopleList
            case .bookmarks: bookmarkList
            case .discuss: BookTopicsList(book: book)
            }
        }
        .padding(.horizontal, 16)
        .background(Theme.sheet)
        .nightReading()
        #if os(macOS)
        .onChange(of: model.discussion?.id) { _, id in if id != nil { dismiss() } }   // the discussion opens full window
        #endif
        .task {
            do { soFar = try await model.api.storySoFar(book: book.id, n: current) } catch { soFarError = true }
        }
    }

    // MARK: contents (+ story so far)
    private var contentsList: some View {
        let entries = Self.entries(content)
        let here = entries.filter { $0.depth == 0 }.last { $0.first <= current }?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    storySoFarCard.padding(.bottom, 10)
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
            .onAppear {                     // keep "Story so far" in view unless your chapter is further down
                if let here, let i = entries.firstIndex(where: { $0.id == here }), i > 6 { proxy.scrollTo(here, anchor: .center) }
            }
        }
    }

    @ViewBuilder private var storySoFarCard: some View {
        if soFar == nil && !soFarError {
            HStack(spacing: 10) { ProgressView().tint(Theme.secondary); Text("Story so far…") }
                .font(Theme.ui(14)).foregroundStyle(Theme.dim).padding(14)
        } else if let r = soFar?.recap {
            VStack(alignment: .leading, spacing: 6) {
                Text((soFar?.isStory ?? true) ? "STORY SO FAR" : "KEY IDEAS SO FAR")
                    .font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.accent)
                Text(r).font(Theme.ui(15)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    // MARK: people (who's who so far)
    @ViewBuilder private var peopleList: some View {
        if let s = soFar, !s.people.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    Text("People you've met so far").font(Theme.ui(13)).foregroundStyle(Theme.dim).padding(.bottom, 4)
                    ForEach(s.people, id: \.self) { p in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(p.name).font(Theme.ui(16, .medium)).foregroundStyle(Theme.text)
                            Text(p.who).font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
                .padding(.bottom, 30)
            }
        } else if soFar == nil && !soFarError {
            HStack(spacing: 10) { ProgressView().tint(Theme.secondary); Text("Getting the people ready…") }
                .font(Theme.ui(14)).foregroundStyle(Theme.dim).padding(.top, 20)
            Spacer()
        } else {
            Text("People appear here as you meet them in the story.")
                .font(Theme.ui(15)).foregroundStyle(Theme.secondary).padding(.top, 20)
            Spacer()
        }
    }

    // MARK: bookmarks
    @ViewBuilder private var bookmarkList: some View {
        let marks = model.bookmarks[book.id] ?? []
        if marks.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "bookmark").font(.system(size: 24)).foregroundStyle(Theme.accent)
                Text("No bookmarks yet").font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
                Text("Tap the bookmark at the top while reading to save the line on the teal dot.")
                    .font(Theme.ui(14)).foregroundStyle(Theme.secondary)
            }
            .padding(.top, 20)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(marks) { b in
                        Button { jump(b.n) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(chapterTitle(b.n)).font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent)
                                Text("“\(b.excerpt)”").font(Theme.ui(15)).foregroundStyle(Theme.text).lineLimit(3)
                            }
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) { Task { await model.removeBookmark(b) } } label: {
                                Label("Remove bookmark", systemImage: "bookmark.slash")
                            }
                        }
                    }
                }
                .padding(.bottom, 30)
            }
        }
    }

    private func chapterTitle(_ n: Int) -> String {
        guard let ch = content.chapter(for: n), !ch.isFrontMatter else { return book.displayTitle }
        return ch.title.isEmpty ? "Chapter \(content.chapterNumber(for: n) ?? 1)" : ch.title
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
