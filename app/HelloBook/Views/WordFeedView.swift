import AVFoundation
import SwiftUI

/// Fill the gap: a sentence with "____" and 3–4 options (made fresh by the AI each time; checked on the server).
struct GapQuiz: Codable, Hashable {
    let sentence: String
    let options: [String]
    let answer: String
}

/// Word around the word: partners, similar / opposite words, register, a confusing pair, the simpler way to say it.
struct AroundCard: Codable, Hashable {
    let partners: [String]?
    let similar: [String]?
    let opposite: [String]?
    let register: String?
    let confusing: String?
    let simpler: String?
}

struct FeedCard: Identifiable, Hashable {
    enum Kind: Hashable { case learn, gap(GapQuiz), around(AroundCard) }
    let id = UUID()
    let item: LearnItem
    var kind: Kind
}

/// One list's swipe feed (docs/WORDS.md §1). No session: swipe as many as you like; the app picks what's next.
struct WordFeedView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let list: WordList

    @State private var queue: [FeedCard] = []
    @State private var shown: [String] = []                 // recent keys (don't repeat a word right away)
    @State private var drag: CGSize = .zero
    @State private var picked: String?                      // fill the gap: the option tapped
    @State private var open: LearnItem?                     // word page
    @State private var browsing = false
    @State private var talking = false
    @State private var player: AVAudioPlayer?

    private let swipeAt: CGFloat = 110
    private var store: WordsStore { model.words }
    private var items: [LearnItem] { store.items(list, saved: model.savedWords) }

    var body: some View {
        VStack(spacing: 14) {
            FeedHeader(title: list.title, counts: Learning.counts(items, store.progress(list)),
                       close: { dismiss() }, browse: { browsing = true }, talk: { talking = true })
            if let card = queue.first { stack(card) } else { caughtUp }
        }
        .padding(20)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .nightReading()
        .onAppear { refill() }
        .sheet(item: $open) { item in wordPage(item) }
        .sheet(isPresented: $talking) {
            WordTalkView(title: "Talk with Vincent · \(list.title)", mode: "list", words: talkWords,
                         situation: { if case .bundle(let b) = list { return b.title }; return nil }()) { w in
                store.usedWell(list: list.key, word: w)
            }
            .environmentObject(model)
            .presentationBackground(Theme.sheet)
        }
        .sheet(isPresented: $browsing) {
            WordBrowseView(list: list, items: items) { open = $0 }
                .environmentObject(model)
                .presentationBackground(Theme.sheet)
        }
    }

    // MARK: cards
    private func stack(_ card: FeedCard) -> some View {
        VStack(spacing: 16) {
            ZStack {
                if queue.count > 1 {                                // the next card peeking (shape only)
                    RoundedRectangle(cornerRadius: 26).fill(Theme.card)
                        .frame(maxWidth: .infinity, maxHeight: 460)
                        .scaleEffect(0.94).offset(y: 10).opacity(0.5)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                cardView(card)
                    .overlay(alignment: .topLeading) { if drag.width > 0, swipeable(card) { badge("I KNOW IT", Theme.accent) } }
                    .overlay(alignment: .topTrailing) { if drag.width < 0, swipeable(card) { badge("NOT YET", Color(hex: 0xE8A75A)) } }
                    .offset(x: drag.width, y: drag.height * 0.15)
                    .rotationEffect(.degrees(Double(drag.width / 22)))
                    .gesture(DragGesture()
                        .onChanged { drag = $0.translation }
                        .onEnded { v in
                            if v.translation.width > swipeAt { finish(card, right: true) }
                            else if v.translation.width < -swipeAt { finish(card, right: false) }
                            else { withAnimation(.spring(duration: 0.3)) { drag = .zero } }
                        })
            }
            .frame(maxHeight: .infinity)
            footer(card)
        }
    }

    @ViewBuilder private func cardView(_ card: FeedCard) -> some View {
        switch card.kind {
        case .learn:
            LearnCardView(item: card.item, say: { say(card.item) })
                .onTapGesture { open = card.item }
                .accessibilityAction(named: "I know it") { finish(card, right: true) }
                .accessibilityAction(named: "Not yet") { finish(card, right: false) }
        case .gap(let q):
            GapCardView(item: card.item, quiz: q, picked: picked) { choice in tapOption(card, q, choice) }
        case .around(let a):
            AroundCardView(item: card.item, around: a).onTapGesture { open = card.item }
        }
    }

    @ViewBuilder private func footer(_ card: FeedCard) -> some View {
        switch card.kind {
        case .learn:
            HStack {
                Button { finish(card, right: false) } label: { Label("Not yet", systemImage: "arrow.left") }
                    .buttonStyle(PillButton(filled: false))
                Spacer()
                Button { finish(card, right: true) } label: { Label("I know it", systemImage: "arrow.right") }
                    .buttonStyle(PillButton())
            }
        case .gap:
            Button("Next") { advance() }.buttonStyle(PillButton(filled: picked != nil)).disabled(picked == nil)
        case .around:
            Button("Next") { advance() }.buttonStyle(PillButton())
        }
    }

    private var caughtUp: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.seal.fill").font(.system(size: 44)).foregroundStyle(Theme.accent)
            Text(items.isEmpty ? "No words here yet" : "All caught up").font(Theme.ui(24, .medium)).foregroundStyle(Theme.text)
            Text(items.isEmpty ? "Save words while reading and they’ll appear here."
                               : "Come back later — your words will be waiting at the right time.")
                .font(Theme.ui(16)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Spacer()
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(Theme.ui(14, .medium)).kerning(1.2).foregroundStyle(color)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(color, lineWidth: 2))
            .padding(18)
            .opacity(Double(min(1, abs(drag.width) / swipeAt)))
    }

    private func swipeable(_ card: FeedCard) -> Bool { if case .learn = card.kind { return true }; return false }

    /// 3–4 words for a Vincent talk: learning words first, then new ones.
    private var talkWords: [API.TalkWord] {
        let p = store.progress(list)
        let learning = items.filter { p[$0.key]?.stage == .learning }.shuffled()
        let fresh = items.filter { p[$0.key] == nil || p[$0.key]?.stage == .new }
        return (learning + fresh).prefix(4).map { API.TalkWord(word: $0.term, meaning: $0.meaning) }
    }

    // MARK: flow
    private func refill() {
        guard queue.count < 4 else { return }
        let avoid = Set(shown.suffix(min(6, max(0, items.count - 1)))).union(queue.map(\.item.key))
        let next = Learning.next(items, store.progress(list), avoid: avoid, count: 6)
        let cards = next.map { FeedCard(item: $0, kind: .learn) }
        queue += cards
        enrich(cards)
    }

    /// Ask the AI for fresh cards (learning → mostly fill the gap, sometimes word-around; known → fill the gap).
    /// Learn cards stay as they are if the AI is slow or offline; the card on screen is never swapped.
    private func enrich(_ cards: [FeedCard]) {
        let progress = store.progress(list)
        var wants: [(UUID, API.FeedRequest)] = []
        for c in cards {
            guard let p = progress[c.item.key], p.stage != .new else { continue }
            let roll = Double.random(in: 0..<1)
            let kind = p.stage == .known ? "gap" : roll < 0.6 ? "gap" : roll < 0.85 ? "around" : nil
            guard let kind else { continue }
            wants.append((c.id, API.FeedRequest(word: c.item.term, meaning: c.item.meaning, kind: kind, recent: p.recent)))
        }
        guard !wants.isEmpty else { return }
        let situation: String? = { if case .bundle(let b) = list { return b.title }; return nil }()
        Task {
            guard let got = try? await model.api.wordFeed(situation: situation, items: wants.map(\.1)) else { return }
            for r in got {
                guard let id = wants.first(where: { $0.1.word == r.word })?.0,
                      let i = queue.firstIndex(where: { $0.id == id }), i > 0 else { continue }
                if r.kind == "gap", let s = r.sentence, let a = r.answer, let o = r.options {
                    queue[i].kind = .gap(GapQuiz(sentence: s, options: o, answer: a))
                } else if r.kind == "around" {
                    queue[i].kind = .around(AroundCard(partners: r.partners, similar: r.similar, opposite: r.opposite,
                                                       register: r.register, confusing: r.confusing, simpler: r.simpler))
                }
            }
        }
    }

    /// Learn card swiped (or button): right = I know it, left = not yet.
    private func finish(_ card: FeedCard, right: Bool) {
        guard case .learn = card.kind else { advance(); return }
        Haptics.tick()
        store.record(list, card.item, right ? .right : .wrong, firstSwipe: true)
        withAnimation(.easeIn(duration: 0.2)) { drag = CGSize(width: right ? 600 : -600, height: 40) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { advance() }
    }

    private func tapOption(_ card: FeedCard, _ q: GapQuiz, _ choice: String) {
        guard picked == nil else { return }
        picked = choice
        let right = choice.caseInsensitiveCompare(q.answer) == .orderedSame
        Haptics.tick()
        store.record(list, card.item, right ? .right : .wrong)
        store.remember(list, card.item, sentence: q.sentence)
    }

    private func advance() {
        if let first = queue.first { shown.append(first.item.key) }
        if !queue.isEmpty { queue.removeFirst() }
        drag = .zero
        picked = nil
        refill()
    }

    private func say(_ item: LearnItem) {
        Task {
            guard let path = try? await model.api.wordSay(item.term), let url = await model.coverURL(path),
                  let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            player = try? AVAudioPlayer(data: data)
            player?.play()
        }
    }

    @ViewBuilder private func wordPage(_ item: LearnItem) -> some View {
        Group {
            if let e = item.entry { WordCardView(entry: e) }
            else if let s = item.saved { WordCardView(saved: s) }
        }
        .environmentObject(model)
        .presentationDetents([.large])
        .presentationBackground(Theme.sheet)
    }
}

private struct FeedHeader: View {
    let title: String
    let counts: (new: Int, learning: Int, known: Int)
    let close: () -> Void
    let browse: () -> Void
    let talk: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                circle("xmark", "Close", close)
                Color.clear.frame(width: 44, height: 44)            // balances the two buttons on the right
                Spacer()
                Text(title).font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
                Spacer()
                HStack(spacing: 10) {
                    circle("waveform", "Talk with Vincent", talk)
                    circle("list.bullet", "Browse", browse)
                }
            }
            HStack(spacing: 14) {
                stat(counts.new, "new", Theme.secondary)
                stat(counts.learning, "learning", Color(hex: 0xE8A75A))
                stat(counts.known, "known", Theme.accent)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func circle(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                .frame(width: 44, height: 44).glass(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    private func stat(_ n: Int, _ label: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(n) \(label)").font(Theme.ui(13)).foregroundStyle(Theme.secondary).monospacedDigit()
        }
    }
}

/// Learn card: just the word (and what kind of phrase it is) + a speaker. Tap → the word page.
struct LearnCardView: View {
    let item: LearnItem
    let say: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            if let k = item.entry?.kind, k != "word" {
                Text(k == "phrasal" ? "PHRASAL VERB" : "IDIOM").font(Theme.ui(11, .medium)).kerning(1.4)
                    .foregroundStyle(Theme.accent)
            }
            Text(item.term).font(Theme.ui(item.term.count > 18 ? 30 : 40, .medium)).foregroundStyle(Theme.text)
                .multilineTextAlignment(.center).minimumScaleFactor(0.6)
                .accessibilityIdentifier("learnWord")
            Button(action: say) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 20)).foregroundStyle(Theme.accent)
                    .frame(width: 56, height: 56).glass(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel("Say it")
            Spacer()
            Text("Tap to see everything").font(Theme.ui(13)).foregroundStyle(Theme.dim)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: 460)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.07)))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 26))
    }
}

/// Fill the gap: tap one option; green = right, the right one is shown if not.
struct GapCardView: View {
    let item: LearnItem
    let quiz: GapQuiz
    let picked: String?
    let choose: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("FILL THE GAP").font(Theme.ui(11, .medium)).kerning(1.4).foregroundStyle(Theme.accent)
            Text(quiz.sentence.replacingOccurrences(of: "____", with: "_____"))
                .font(Theme.ui(21)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            VStack(spacing: 10) {
                ForEach(quiz.options, id: \.self) { o in option(o) }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: 460, alignment: .top)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.07)))
    }

    private func option(_ o: String) -> some View {
        let isAnswer = o.caseInsensitiveCompare(quiz.answer) == .orderedSame
        let state: Color? = picked == nil ? nil : (isAnswer ? Theme.accent : (picked == o ? Color(hex: 0xE08A7B) : nil))
        return Button { choose(o) } label: {
            HStack {
                Text(o).font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
                Spacer()
                if let state, isAnswer || picked == o {
                    Image(systemName: isAnswer ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(state)
                }
            }
            .padding(.horizontal, 16).frame(height: 50).frame(maxWidth: .infinity)
            .background((state ?? Theme.input).opacity(state == nil ? 1 : 0.22), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(picked != nil)
    }
}

/// Word around the word: a quick read, no question.
struct AroundCardView: View {
    let item: LearnItem
    let around: AroundCard

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AROUND THE WORD").font(Theme.ui(11, .medium)).kerning(1.4).foregroundStyle(Theme.accent)
            Text(item.term).font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
            if let p = around.partners, !p.isEmpty { row("Goes with", p.joined(separator: " · ")) }
            if let s = around.similar, !s.isEmpty { row("Similar", s.joined(separator: " · ")) }
            if let o = around.opposite, !o.isEmpty { row("Opposite", o.joined(separator: " · ")) }
            if let r = around.register, !r.isEmpty { row("When to use it", r) }
            if let c = around.confusing, !c.isEmpty { row("Don’t mix it up", c) }
            if let s = around.simpler, !s.isEmpty { row("Simpler way to say it", s) }
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: 460, alignment: .top)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.07)))
    }

    private func row(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased()).font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.dim)
            Text(text).font(Theme.ui(16)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Browse: the list as a plain dictionary (optional — the feed is the default). Tap → the word page.
struct WordBrowseView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let list: WordList
    let items: [LearnItem]
    let open: (LearnItem) -> Void

    private var groups: [(String, [LearnItem])] {
        guard case .bundle = list else { return [("", items)] }
        let order = ["word", "phrasal", "idiom"]
        return order.compactMap { k in
            let g = items.filter { $0.entry?.kind == k }
            return g.isEmpty ? nil : (g[0].entry?.kindTitle ?? "", g)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups, id: \.0) { title, rows in
                    Section(title) {
                        ForEach(rows) { i in
                            Button { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { open(i) } } label: {
                                BrowseRow(item: i, stage: model.words.progress(list)[i.key]?.stage ?? .new)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.sheet)
            .navigationTitle(list.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct BrowseRow: View {
    let item: LearnItem
    let stage: Stage
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(stage == .known ? Theme.accent : stage == .learning ? Color(hex: 0xE8A75A) : Theme.input)
                .frame(width: 8, height: 8).padding(.top, 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.term).font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
                if let m = item.meaning { Text(m).font(Theme.ui(14)).foregroundStyle(Theme.secondary).lineLimit(2) }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .listRowBackground(Theme.card)
    }
}
