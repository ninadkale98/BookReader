import SwiftUI

/// Words tab — every word the reader saved (Meaning → Add to my words). Tap → its card.
/// (Later, the big one: practice by swiping cards left / right.)
struct WordsView: View {
    @EnvironmentObject var model: AppModel
    @State private var open: SavedWord?
    @State private var practicing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("My words").font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
                    if !model.savedWords.isEmpty {
                        Text("\(model.savedWords.count) \(model.savedWords.count == 1 ? "word" : "words")")
                            .font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                    }
                }
                .padding(.top, 12)
                if !model.savedWords.isEmpty {
                    Button { practicing = true } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "rectangle.stack.fill").font(.system(size: 20)).foregroundStyle(Theme.onAccent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Practice").font(Theme.ui(17, .medium)).foregroundStyle(Theme.onAccent)
                                Text("Swipe right if you know it, left to keep learning")
                                    .font(Theme.ui(13)).foregroundStyle(Theme.onAccent.opacity(0.75))
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Theme.onAccent.opacity(0.7))
                        }
                        .padding(16).frame(maxWidth: .infinity)
                        .glass(RoundedRectangle(cornerRadius: 18), tint: Theme.accent)
                    }
                    .buttonStyle(.plain)
                }
                if model.savedWords.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "character.book.closed").font(.system(size: 28)).foregroundStyle(Theme.accent)
                        Text("Words you save will appear here").font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
                        Text("While reading, select a word → Meaning → Add to my words.")
                            .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                    }
                    .padding(22).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 20))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                        ForEach(model.savedWords) { w in
                            Button { open = w } label: { row(w) }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(24).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .refreshable { await model.loadWords() }
        #if DEBUG
        .task { if ProcessInfo.processInfo.arguments.contains("-hbPractice") { try? await Task.sleep(for: .seconds(1.5)); practicing = true } }
        #endif
        #if os(iOS)
        .fullScreenCover(isPresented: $practicing) { PracticeView().environmentObject(model) }
        #else
        .sheet(isPresented: $practicing) { PracticeView().environmentObject(model).frame(minWidth: 480, minHeight: 720) }
        #endif
        .sheet(item: $open) { w in
            WordCardView(saved: w)
                .environmentObject(model)
                .presentationDetents([.large])
                .presentationBackground(Theme.sheet)
        }
    }

    private func row(_ w: SavedWord) -> some View {
        HStack(spacing: 14) {
            WordThumb(path: w.imagePath ?? w.card.imagePath).frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(w.card.word).font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
                if let m = w.card.meaning { Text(m).font(Theme.ui(14)).foregroundStyle(Theme.secondary).lineLimit(2) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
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
