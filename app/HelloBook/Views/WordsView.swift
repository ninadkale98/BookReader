import SwiftUI

/// Words tab (docs/WORDS.md): My words + the bundles. Tap a list → its own swipe feed (never mixed).
struct WordsView: View {
    @EnvironmentObject var model: AppModel
    @State private var open: WordList?

    var body: some View {
        WordsHome(model: model, words: model.words, open: $open)
            #if os(iOS)
            .fullScreenCover(item: $open) { list in WordFeedView(list: list).environmentObject(model) }
            #else
            .sheet(item: $open) { list in WordFeedView(list: list).environmentObject(model).hbSheet(close: false) }   // has its own ✕
            #endif
            #if DEBUG
            .task {
                let args = ProcessInfo.processInfo.arguments
                try? await Task.sleep(for: .seconds(2))
                if args.contains("-hbPractice") { open = .mine }
                if let i = args.firstIndex(of: "-hbBundle"), i + 1 < args.count {
                    for _ in 0..<20 where model.words.bundles.isEmpty { try? await Task.sleep(for: .seconds(0.5)) }
                    if let b = model.words.bundles.first(where: { $0.id == args[i + 1] }) { open = .bundle(b) }
                }
            }
            #endif
    }
}

private struct WordsHome: View {
    let model: AppModel
    @ObservedObject var words: WordsStore
    @Binding var open: WordList?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Words").font(Theme.ui(28, .medium)).foregroundStyle(Theme.text).padding(.top, 12)
                myWordsCard
                if !words.bundles.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Bundles").font(Theme.ui(20, .medium)).foregroundStyle(Theme.text)
                        Text("Words, phrasal verbs and idioms for real-life situations")
                            .font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                    }
                    .padding(.top, 8)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                        ForEach(words.bundles) { b in
                            Button { open = .bundle(b) } label: { bundleCard(b) }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(24).padding(.bottom, 90)              // room for the floating tab bar
            .frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .refreshable { await model.loadWords(); await words.loadProgress() }
    }

    private var myWordsCard: some View {
        let items = words.items(.mine, saved: model.savedWords)
        return Button { if !items.isEmpty { open = .mine } } label: {
            HStack(spacing: 14) {
                Image(systemName: "character.book.closed.fill").font(.system(size: 24)).foregroundStyle(Theme.onAccent)
                    .frame(width: 48, height: 48).background(Theme.accent, in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 3) {
                    Text("My words").font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
                    Text(items.isEmpty ? "While reading: select a word → Meaning → Add to my words"
                                       : summary(items, .mine))
                        .font(Theme.ui(13)).foregroundStyle(Theme.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if !items.isEmpty { Image(systemName: "chevron.right").foregroundStyle(Theme.dim) }
            }
            .padding(16).frame(maxWidth: .infinity)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("My words")
    }

    private func bundleCard(_ b: WordBundle) -> some View {
        let items = words.items(.bundle(b), saved: [])
        return VStack(alignment: .leading, spacing: 6) {
            Text(b.title).font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
            if let s = b.subtitle { Text(s).font(Theme.ui(13)).foregroundStyle(Theme.secondary).lineLimit(2) }
            Spacer(minLength: 4)
            Text(summary(items, .bundle(b))).font(Theme.ui(12)).foregroundStyle(Theme.dim)
        }
        .padding(14).frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(b.title)
    }

    private func summary(_ items: [LearnItem], _ list: WordList) -> String {
        let c = Learning.counts(items, words.progress(list))
        var parts = ["\(items.count) \(items.count == 1 ? "word" : "words")"]
        if c.learning > 0 { parts.append("\(c.learning) learning") }
        if c.known > 0 { parts.append("\(c.known) known") }
        return parts.joined(separator: " · ")
    }
}

struct WordThumb: View {
    @EnvironmentObject var model: AppModel
    let path: String?
    @State private var url: URL?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Theme.input)
            if let url { AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: { Color.clear } }
            else { Image(systemName: "character.book.closed").foregroundStyle(Theme.dim) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: path) { if let path { url = await model.coverURL(path) } }
    }
}
