import AVFoundation
import SwiftUI

/// Word card (Meaning): word + how to say it · picture · meaning (and here) · my language · how to use it ·
/// similar words · where it comes from. Bottom: Add to my words · Ask AI.
struct WordCardView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let request: WordCardRequest?
    let saved: SavedWord?
    var entry: BundleEntry? = nil                   // a bundle word: the book's meaning is shown as the meaning
    /// "Still remember?" (tapped while reading): the meaning is hidden until tapped; then remembered / forgot.
    var recall: ((Bool) -> Void)? = nil
    @State private var revealed = false
    var askAI: ((WordCard) -> Void)?

    @State private var card: WordCard?
    @State private var imagePath: String?
    @State private var caption: String?
    @State private var imageURL: URL?
    @State private var error: String?
    @State private var busy = false
    @State private var pickLanguage = false
    @State private var wordPlayer: AVAudioPlayer?
    @State private var talking = false
    @State private var vote: Vote?
    private enum Vote { case liked, disliked, remaking, remade }

    init(request: WordCardRequest, askAI: @escaping (WordCard) -> Void) {
        self.request = request; self.saved = nil; self.askAI = askAI
    }
    init(entry: BundleEntry, recall: ((Bool) -> Void)? = nil) {
        self.request = nil; self.saved = nil; self.entry = entry; self.askAI = nil; self.recall = recall
    }
    init(saved: SavedWord, recall: ((Bool) -> Void)? = nil) {
        self.request = nil; self.saved = saved; self.askAI = nil; self.recall = recall
        _card = State(initialValue: saved.card)
        _imagePath = State(initialValue: saved.imagePath ?? saved.card.imagePath)
        _caption = State(initialValue: saved.card.imageCaption)
    }

    private var word: String { entry?.term ?? card?.word ?? saved?.word ?? request?.word ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if recall != nil && !revealed { stillRemember } else { revealedBody }
                }
                .padding(.horizontal, 22).padding(.top, 26).padding(.bottom, 20)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            if recall != nil { if revealed { recallButtons } } else { buttons }
        }
        .background(Theme.sheet)
        .nightReading()
        .task { await load() }
        .sheet(isPresented: $pickLanguage) {
            LanguagePicker { lang in
                model.myLanguage = lang
                model.saveSettings()
                pickLanguage = false
                card = nil
                Task { await load() }
            }
            .hbSheet([.medium, .large])
        }
    }

    /// "Still remember?" — the meaning stays hidden until the reader taps.
    private var stillRemember: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("STILL REMEMBER?").font(Theme.ui(11, .medium)).kerning(1.4).foregroundStyle(Theme.accent)
            Text("You’re learning this word. Do you remember what it means?")
                .font(Theme.ui(17)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Button { withAnimation(.easeOut(duration: 0.2)) { revealed = true } } label: {
                Label("Show the meaning", systemImage: "eye").frame(maxWidth: .infinity)
            }
            .buttonStyle(PillButton())
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
    }

    private var recallButtons: some View {
        HStack(spacing: 12) {
            Button { recall?(false); dismiss() } label: { Text("I forgot").frame(maxWidth: .infinity) }
                .buttonStyle(PillButton(filled: false))
            Button { recall?(true); dismiss() } label: { Text("I remembered").frame(maxWidth: .infinity) }
                .buttonStyle(PillButton())
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 18)
        .frame(maxWidth: 640).frame(maxWidth: .infinity)
        .background(Theme.sheet)
    }

    @ViewBuilder private var revealedBody: some View {
                    picture
                    if let caption {
                        section("In the picture") { Text(caption.replacingOccurrences(of: "In the picture, ", with: "").capitalizedFirst) }
                    }
                    if let card { details(card); feedback(card) }
                    else if let error {
                        Text(error).font(Theme.ui(15)).foregroundStyle(Color(hex: 0xE08A7B))
                        Button("Try again") { Task { await load() } }.buttonStyle(PillButton(filled: false))
                    } else {
                        HStack(spacing: 10) { ProgressView().tint(Theme.secondary); Text("Making the card…") }
                            .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                    }
    }

    /// 👍 / 👎 — cards are shared by everyone: a like keeps this one for good, a dislike has a better one made.
    @ViewBuilder private func feedback(_ card: WordCard) -> some View {
        HStack(spacing: 12) {
            switch vote {
            case .liked?:
                Label("Thanks! Everyone will see this card.", systemImage: "hand.thumbsup.fill").foregroundStyle(Theme.accent)
            case .disliked?:
                Label("Thanks — noted.", systemImage: "hand.thumbsdown.fill").foregroundStyle(Theme.secondary)
            case .remaking?:
                ProgressView().tint(Theme.secondary)
                Text("Making a better card…").foregroundStyle(Theme.secondary)
            case .remade?:
                Label("Here’s a new card.", systemImage: "sparkles").foregroundStyle(Theme.accent)
            case nil:
                Text("Was this card helpful?").foregroundStyle(Theme.secondary)
                Spacer()
                voteButton("hand.thumbsup", "Helpful") { await send(like: true) }
                voteButton("hand.thumbsdown", "Not helpful") { await send(like: false) }
            }
        }
        .font(Theme.ui(15))
        .padding(.top, 4)
    }

    private func voteButton(_ icon: String, _ label: String, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(Theme.text)
                .frame(width: 44, height: 44).glass(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    private func send(like: Bool) async {
        let w = request?.word ?? entry?.term ?? saved?.word ?? word
        vote = like ? .liked : .disliked
        guard let remade = try? await model.api.wordCardVote(w, language: model.myLanguage, like: like), remade else { return }
        vote = .remaking
        if let saved {                                   // a saved word shows its own copy: fetch the new shared card
            if let fresh = try? await model.api.wordCard(saved.word, sentence: saved.sentence, bookId: nil,
                                                         language: model.myLanguage) { card = fresh }
        } else {
            card = nil
            await load()
        }
        vote = .remade
    }

    private var header: some View {
        let help = Pronunciation.shared.help(for: word)
        return HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(word).font(Theme.ui(32, .medium)).foregroundStyle(Theme.text)
                HStack(spacing: 8) {
                    if let s = help.syllables { Text(s) }
                    if let s = help.soundsLike { Text("· sounds like “\(s)”") }
                }
                .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                if let p = card?.partOfSpeech, !p.isEmpty {
                    Text(p).font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(Theme.accentTint, in: Capsule())
                }
            }
            Spacer()
            Button { Task { await sayWord() } } label: {
                    Image(systemName: "speaker.wave.2.fill").font(.system(size: 18)).foregroundStyle(Theme.accent)
                        .frame(width: 48, height: 48).glass(Circle())
                }
            .buttonStyle(.plain)
            .accessibilityLabel("Say it")
        }
    }

    private var picture: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18).fill(Theme.card)
            if let imageURL {
                AsyncImage(url: imageURL) { img in img.resizable().scaledToFill() } placeholder: { ProgressView().tint(Theme.secondary) }
            } else {
                VStack(spacing: 8) {
                    ProgressView().tint(Theme.secondary)
                    Text("Drawing a picture…").font(Theme.ui(13)).foregroundStyle(Theme.dim)
                }
            }
        }
        .aspectRatio(1.4, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private func details(_ c: WordCard) -> some View {
        if let m = entry?.meaning ?? c.meaning { section("Meaning") { Text(m) } }
        if let h = c.inContext, !h.isEmpty {
            section("Here") { Text(h) }
        }
        if let t = c.translation, !t.isEmpty, let lang = model.myLanguage {
            section("In \(lang)") { Text(t) }
        } else if model.myLanguage == nil && saved == nil {
            Button { pickLanguage = true } label: {
                Label("Show this word in my language", systemImage: "globe")
                    .font(Theme.ui(15, .medium)).foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        usage(c)
        if let e = c.etymology, !e.isEmpty { section("Where it comes from") { Text(e) } }
    }

    /// Everyday sentences, plus the sentence from the book where the reader found the word.
    @ViewBuilder private func usage(_ c: WordCard) -> some View {
        let ex = c.examples ?? []
        let mine = saved?.sentence ?? request?.sentence
        if !ex.isEmpty || mine != nil {
            section("How you’d use it") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(ex, id: \.self) { e in
                        HStack(alignment: .top, spacing: 8) { Text("•").foregroundStyle(Theme.accent); Text(e) }
                    }
                    if let mine {
                        Text("From your book: “\(mine.trimmingCharacters(in: .whitespacesAndNewlines))”")
                            .font(Theme.ui(15)).italic().foregroundStyle(Theme.secondary)
                    }
                }
            }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ body: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.dim)
            body().font(Theme.ui(16)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isSaved: Bool { model.isSaved(word) }

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 10) {
            if entry != nil || saved != nil {
                Button { talking = true } label: {
                    Label("Talk about this word", systemImage: "waveform").frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButton())
                .padding(.horizontal, 20).padding(.top, 10)
                .frame(maxWidth: 640)
            }
            if entry == nil { saveButtons }
        }
        .background(Theme.sheet)
        .sheet(isPresented: $talking) {
            WordTalkView(title: "Talk about “\(word)”", mode: "word",
                         words: [API.TalkWord(word: word, meaning: entry?.meaning ?? card?.meaning)], situation: nil) { w in
                model.words.usedWell(list: entry?.bundleId ?? "mine", word: w)
            }
            .environmentObject(model)
            .hbSheet(close: false)                                   // Talk has its own end button
        }
    }

    private var saveButtons: some View {
        HStack(spacing: 12) {
            if let saved {
                Button("Remove from my words") { Task { await model.removeWord(saved); dismiss() } }
                    .buttonStyle(PillButton(filled: false)).frame(maxWidth: .infinity)
            } else {
                Button {
                    guard let card else { return }
                    busy = true
                    var c = card; c.imagePath = imagePath; c.imageCaption = caption
                    Task { await model.saveWord(c, sentence: request?.sentence, bookId: request?.bookId); busy = false }
                } label: {
                    Label(isSaved ? "Saved" : "Add to my words", systemImage: isSaved ? "checkmark" : "plus")
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButton(filled: !isSaved))
                .disabled(card == nil || isSaved || busy)
                if let askAI {
                    Button { if let card { askAI(card) } } label: {
                        Label("Ask AI", systemImage: "sparkles").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PillButton(filled: false))
                    .disabled(card == nil)
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 18)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .background(Theme.sheet)
    }

    private func load() async {
        error = nil
        if card == nil, let entry {
            do {
                card = try await model.api.wordCard(entry.term, sentence: nil, bookId: nil, language: model.myLanguage)
                imagePath = card?.imagePath
            } catch {
                self.error = AppModel.friendly(error)
                return
            }
        }
        if card == nil, let request {
            do {
                card = try await model.api.wordCard(request.word, sentence: request.sentence, bookId: request.bookId,
                                                    language: model.myLanguage)
                imagePath = card?.imagePath
            } catch {
                self.error = AppModel.friendly(error)
                return
            }
        }
        if imagePath == nil || (caption == nil && saved == nil) {
            // the picture is cached under the word the reader selected (the card may show its base form)
            if let img = try? await model.api.wordImage(request?.word ?? entry?.term ?? word, sentence: request?.sentence) {
                imagePath = img.path
                caption = img.caption
            }
        }
        if let p = imagePath { imageURL = await model.coverURL(p) }
    }
}

extension WordCardView {
    /// Vincent says the word (HeyGen Voice Turbo, made once per word and shared). No device voice.
    func sayWord() async {
        guard let path = try? await model.api.wordSay(word), let url = await model.coverURL(path),
              let (data, _) = try? await URLSession.shared.data(from: url) else { return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        wordPlayer = try? AVAudioPlayer(data: data)
        wordPlayer?.play()
    }
}

/// Simple wrapping row of chips.
struct FlowRow<Item: Hashable, V: View>: View {
    let items: [Item]
    let view: (Item) -> V
    init(_ items: [Item], @ViewBuilder view: @escaping (Item) -> V) { self.items = items; self.view = view }
    var body: some View {
        FlowLayout(spacing: 8) { ForEach(items, id: \.self) { view($0) } }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > width { x = 0; y += row + spacing; row = 0 }
            x += sz.width + spacing; row = max(row, sz.height); maxX = max(maxX, x - spacing)
        }
        return CGSize(width: min(maxX, width), height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; row = max(row, sz.height)
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
