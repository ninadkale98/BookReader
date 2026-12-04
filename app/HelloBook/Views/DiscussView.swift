import SwiftUI

// Discuss (docs/DISCUSS.md): topics from what you've read → a conversation with Vincent → in Practice mode, a writing
// coach scores what you wrote, marks the filler / key / weak parts in your own text, and learns your habits.

// MARK: - Home tab

struct DiscussHomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var progress: WritingProgress?
    @State private var sections: [BookTopics] = []
    @State private var loading = true
    @State private var discussed: Set<String> = []
    @State private var open: DiscussTopic?

    struct BookTopics: Identifiable { let id: UUID; let title: String; var topics: [DiscussTopic] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Discuss").font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
                    Text("Think about what you’ve read — and learn to say it well.")
                        .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                }
                .padding(.top, 12)
                WritingCard(progress: progress)
                if loading && sections.isEmpty {
                    HStack(spacing: 10) { ProgressView().tint(Theme.secondary); Text("Finding topics in your books…") }
                        .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                } else if sections.allSatisfy({ $0.topics.isEmpty }) {
                    Text("Finish a chapter of any book and its topics appear here — big ideas and deeper meanings to think about.")
                        .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                }
                ForEach(sections) { s in
                    if !s.topics.isEmpty {
                        TopicSection(title: s.title, topics: s.topics, discussed: discussed) { open = $0 }
                    }
                }
            }
            .padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .refreshable { await load() }
        .task { await load() }
        .discussionCover(item: $open, model: model, bookTitle: { t in sections.first { $0.id == t.bookId }?.title ?? "" }) {
            Task { discussed = await model.discussedTopics(); progress = try? await model.api.writingProgress() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        async let p = try? model.api.writingProgress()
        async let d = model.discussedTopics()
        let books = model.books.filter { $0.isReady && model.positions[$0.id] != nil }
            .sorted { (model.positions[$0.id]?.updatedAt ?? .distantPast) > (model.positions[$1.id]?.updatedAt ?? .distantPast) }
            .prefix(8)
        var out: [BookTopics] = books.map { BookTopics(id: $0.id, title: $0.displayTitle, topics: []) }
        await withTaskGroup(of: (UUID, [DiscussTopic]).self) { g in
            for b in books {
                g.addTask {
                    var r = try? await model.api.discussTopics(book: b.id)
                    if r?.more == true { r = (try? await model.api.discussTopics(book: b.id)) ?? r }   // a few chapters per call
                    return (b.id, r?.topics ?? [])
                }
            }
            for await (id, topics) in g { if let i = out.firstIndex(where: { $0.id == id }) { out[i].topics = topics } }
        }
        sections = out
        progress = await p
        discussed = await d
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-hbDiscussOpen"), open == nil {     // screenshots / UI checks
            open = out.first(where: { !$0.topics.isEmpty })?.topics.first
        }
        #endif
    }
}

/// One book's topics, newest chapter first.
struct TopicSection: View {
    let title: String
    let topics: [DiscussTopic]
    let discussed: Set<String>
    let open: (DiscussTopic) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
            ForEach(topics) { t in
                Button { open(t) } label: { row(t) }.buttonStyle(.plain)
            }
        }
    }

    private func row(_ t: DiscussTopic) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(t.chapterTitle.uppercased()).font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.accent)
                    .lineLimit(1)
                if discussed.contains(t.id) {
                    Text("· CONTINUE").font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.secondary)
                }
            }
            Text(t.question).font(Theme.cover(19)).foregroundStyle(Theme.text).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let why = t.why, !why.isEmpty {
                Text(why).font(Theme.ui(14)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("topic")
    }
}

/// Topics of one book (inside the book: Contents → Discuss).
struct BookTopicsList: View {
    @EnvironmentObject var model: AppModel
    let book: Book
    @State private var topics: [DiscussTopic]?
    @State private var discussed: Set<String> = []
    @State private var open: DiscussTopic?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let topics, topics.isEmpty {
                    Text("Finish a chapter and its topics appear here.").font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                } else if let topics {
                    TopicSection(title: "Topics so far", topics: topics, discussed: discussed) { open = $0 }
                } else {
                    HStack(spacing: 10) { ProgressView().tint(Theme.secondary); Text("Finding topics…") }
                        .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.vertical, 8)
        }
        .task {
            topics = (try? await model.api.discussTopics(book: book.id))?.topics ?? []
            discussed = await model.discussedTopics()
        }
        .discussionCover(item: $open, model: model, bookTitle: { _ in book.displayTitle }) {
            Task { discussed = await model.discussedTopics() }
        }
    }
}

/// Your writing: the recent average, the trend, the last scores and the habits the coach sees most.
struct WritingCard: View {
    let progress: WritingProgress?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("YOUR WRITING").font(Theme.ui(11, .medium)).kerning(1.3).foregroundStyle(Theme.accent)
            if let p = progress, let recent = p.recent {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(recent)").font(Theme.ui(40, .medium)).foregroundStyle(Theme.text).monospacedDigit()
                    Text("/ 100").font(Theme.ui(15)).foregroundStyle(Theme.dim)
                    if let b = p.before {
                        let d = recent - b
                        Text(d == 0 ? "steady" : (d > 0 ? "↑ \(d)" : "↓ \(-d)"))
                            .font(Theme.ui(14, .medium)).foregroundStyle(d >= 0 ? Theme.accent : Color(hex: 0xE08A7B))
                    }
                    Spacer()
                    bars(p.scores.suffix(20).map { $0 })
                }
                if !p.habits.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Working on").font(Theme.ui(13, .medium)).foregroundStyle(Theme.secondary)
                        ForEach(p.habits, id: \.key) { h in
                            Text("• \(h.label.capitalizedFirst)  ×\(h.count)").font(Theme.ui(14)).foregroundStyle(Theme.text)
                        }
                    }
                }
            } else {
                Text("Turn on Practice in a discussion: your writing coach scores what you write, marks the filler, shows a cleaner version, and learns your habits.")
                    .font(Theme.ui(15)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityIdentifier("writingCard")
    }

    private func bars(_ s: [Int]) -> some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(s.enumerated()), id: \.offset) { _, v in
                Capsule().fill(Theme.accent.opacity(0.35 + 0.65 * Double(v) / 100))
                    .frame(width: 5, height: max(4, CGFloat(v) / 100 * 40))
            }
        }
        .frame(height: 40, alignment: .bottom)
    }
}

extension View {
    /// The conversation: full screen on iPhone / iPad (its own keyboard handling), a window-sized sheet on the Mac.
    @ViewBuilder func discussionCover(item: Binding<DiscussTopic?>, model: AppModel, bookTitle: @escaping (DiscussTopic) -> String,
                                      onClose: @escaping () -> Void) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item, onDismiss: onClose) { t in
            DiscussionView(topic: t, bookTitle: bookTitle(t)).environmentObject(model)
        }
        #else
        // Mac: a full page over the whole window (RootView shows it), not a sheet
        self.onChange(of: item.wrappedValue) { _, t in
            guard let t else { return }
            model.discussion = OpenDiscussion(topic: t, bookTitle: bookTitle(t))
            item.wrappedValue = nil
        }
        .onChange(of: model.discussion == nil) { _, closed in if closed { onClose() } }
        #endif
    }
}

/// A discussion opened full window (Mac).
struct OpenDiscussion: Identifiable, Equatable {
    let topic: DiscussTopic
    let bookTitle: String
    var id: String { topic.id }
}

// MARK: - The conversation

struct DiscussionView: View {
    let topic: DiscussTopic
    let bookTitle: String
    /// Mac full-page: how ✕ closes it (a sheet / full-screen cover uses dismiss).
    var close: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var messages: [DiscussMessage] = []
    @State private var draft = ""
    @AppStorage("hb.practiceMode") private var practice = true
    @State private var answering = false
    @State private var coaching: Set<UUID> = []
    @State private var error: String?
    @State private var talking = false
    @State private var showCard: UUID?                 // scroll to this message when its coach card arrives
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        ForEach(messages) { m in row(m).id(m.id) }
                        if let error { Text(error).font(Theme.ui(14)).foregroundStyle(Color(hex: 0xE08A7B)) }
                        Color.clear.frame(height: 4).id("end")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: 760).frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: messages.last?.text) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: messages.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: showCard) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
                }
            }
            composer
        }
        .background(Theme.sheet.ignoresSafeArea())
        .task { await openTopic() }
        .sheet(isPresented: $talking) { talkSheet }
    }

    // MARK: parts

    private var topBar: some View {
        HStack(spacing: 12) {
            CloseButton { if let close { close() } else { dismiss() } }
            VStack(spacing: 1) {
                Text(bookTitle).font(Theme.ui(14, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text(topic.chapterTitle).font(Theme.ui(12)).foregroundStyle(Theme.dim).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            Button { typing = false; talking = true } label: {
                Label("Talk", systemImage: "headphones").font(Theme.ui(13, .medium)).foregroundStyle(Theme.accent)
                    .padding(.horizontal, 12).frame(height: 32).glass(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Talk with Vincent by voice")
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(topic.question).font(Theme.cover(24)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            if let why = topic.why, !why.isEmpty {
                Text(why).font(Theme.ui(14)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder private func row(_ m: DiscussMessage) -> some View {
        if m.role == "assistant" {
            HStack(alignment: .top, spacing: 10) {
                Text("V").font(Theme.ui(13, .medium)).foregroundStyle(Theme.onAccent)
                    .frame(width: 26, height: 26).background(Theme.accent, in: Circle())
                if m.text.isEmpty { ProgressView().tint(Theme.secondary).padding(.top, 4) }
                else {
                    Text(m.text).font(Theme.ui(16)).foregroundStyle(Theme.text).lineSpacing(3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 24)
            }
        } else {
            VStack(alignment: .trailing, spacing: 10) {
                HStack {
                    Spacer(minLength: 48)
                    Text(m.text).font(Theme.ui(16)).foregroundStyle(Theme.onAccent).lineSpacing(3).textSelection(.enabled)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 16))
                }
                if let t = m.tutor {
                    if t.short == true {
                        Text(t.message ?? "Write a few sentences to get a score.").font(Theme.ui(13)).foregroundStyle(Theme.dim)
                    } else { TutorCard(text: m.text, result: t) }
                } else if coaching.contains(m.id) {
                    HStack(spacing: 8) { ProgressView().tint(Theme.secondary); Text("Your coach is reading…") }
                        .font(Theme.ui(13)).foregroundStyle(Theme.secondary)
                }
            }
        }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { practice.toggle() } label: {
                    Label(practice ? "Practice on" : "Practice off", systemImage: practice ? "pencil.and.outline" : "pencil.slash")
                        .font(Theme.ui(13, .medium)).foregroundStyle(practice ? Theme.onAccent : Theme.secondary)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(practice ? Theme.accent : Theme.input, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("practiceToggle")
                Text(practice ? "Your coach scores what you write" : "Just the conversation")
                    .font(Theme.ui(12)).foregroundStyle(Theme.dim)
                Spacer()
                if !draft.isEmpty {
                    Text("\(draft.split { $0.isWhitespace || $0.isNewline }.count) words")
                        .font(Theme.ui(12)).foregroundStyle(Theme.dim).monospacedDigit()
                }
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField(practice ? "Write your thoughts…" : "Your thoughts…", text: $draft, axis: .vertical)
                    .font(Theme.ui(16)).lineLimit(practice ? 3...12 : 1...8)
                    .focused($typing)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(Theme.input, in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityIdentifier("discussField")
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.onAccent)
                        .frame(width: 46, height: 46).background(canSend ? Theme.accent : Theme.dim.opacity(0.4), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)          // ⌘↩ sends; ↩ is a new line
                .accessibilityLabel("Send")
                .accessibilityIdentifier("sendDiscuss")
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .background(Theme.sheet)
    }

    private var canSend: Bool { !answering && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var talkSheet: some View {
        WordTalkView(title: "Talk with Vincent", source: { api, history, message in
            api.discussChat(API.DiscussChatRequest(book_id: topic.bookId.uuidString.lowercased(), question: topic.question,
                                                   chapter_idx: topic.chapterIdx, history: lines() + history,
                                                   message: message, voice: true))
        }, finished: { spoken in
            for l in spoken { messages.append(DiscussMessage(role: l.role, text: l.text)) }
            if !spoken.isEmpty { Task { await save() } }
        })
        .environmentObject(model)
        .hbSheet(close: false)
    }

    // MARK: actions

    private func openTopic() async {
        guard messages.isEmpty else { return }
        if let row = await model.loadDiscussion(topicId: topic.id), !row.messages.isEmpty {
            messages = row.messages
        } else {
            ask(nil)                                                     // Vincent opens with a question for you
        }
    }

    private func lines() -> [API.TalkLine] {
        messages.filter { !$0.text.isEmpty }.map { API.TalkLine(role: $0.role, text: $0.text) }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !answering else { return }
        draft = ""
        typing = false                                                   // the keyboard goes: room for the coach's card
        let m = DiscussMessage(role: "user", text: text, practice: practice)
        let history = lines()
        messages.append(m)
        ask(text, history: history)
        if practice { coach(m) }
    }

    /// Vincent's turn, streamed into a new bubble.
    private func ask(_ text: String?, history: [API.TalkLine]? = nil) {
        error = nil
        answering = true
        let req = API.DiscussChatRequest(book_id: topic.bookId.uuidString.lowercased(), question: topic.question,
                                         chapter_idx: topic.chapterIdx, history: history ?? lines(), message: text, voice: false)
        let reply = DiscussMessage(role: "assistant", text: "")
        messages.append(reply)
        Task {
            for await ev in model.api.discussChat(req) {
                guard let i = messages.firstIndex(where: { $0.id == reply.id }) else { break }
                switch ev {
                case .delta(let t): messages[i].text += t
                case .done(let full): if !full.isEmpty { messages[i].text = full }
                case .failed(let msg): error = msg
                default: break
                }
            }
            if let i = messages.firstIndex(where: { $0.id == reply.id }), messages[i].text.isEmpty { messages.remove(at: i) }
            answering = false
            await save()
        }
    }

    /// The writing coach — in parallel with Vincent; never holds up the conversation.
    private func coach(_ m: DiscussMessage) {
        coaching.insert(m.id)
        let words = Array(model.words.readingTerms(saved: model.savedWords)).sorted()
        Task {
            var result: TutorResult?
            var why = "The coach couldn’t read this one — try again."
            do { result = try await model.api.tutor(text: m.text, topic: topic.question, bookId: topic.bookId, practiceWords: words) }
            catch { why = AppModel.friendly(error) }                   // e.g. today's AI limit — say so
            coaching.remove(m.id)
            if let i = messages.firstIndex(where: { $0.id == m.id }) {
                messages[i].tutor = result ?? TutorResult(short: true, message: why)
                if result?.score != nil, !typing { showCard = m.id }   // show it (unless they're already writing again)
            }
            await save()
        }
    }

    private func save() async {
        await model.saveDiscussion(DiscussionRow(bookId: topic.bookId, topicId: topic.id, question: topic.question,
                                                 chapterIdx: topic.chapterIdx, messages: messages))
    }
}

// MARK: - The coach's card

struct TutorCard: View {
    let text: String
    let result: TutorResult

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            top
            if let s = result.subscores { subscores(s) }
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.marked(text, result.marks ?? [])).font(Theme.ui(15)).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                legend
            }
            fixes
            if let r = result.rewrite, !r.isEmpty { cleaner(r) }
            betterWords
            habits
            if let pw = result.practiceWord, let how = pw.how {
                section("Your word") { Text("**\(pw.word)** — \(how)").font(Theme.ui(14)).foregroundStyle(Theme.text) }
            }
            if let f = result.focus, !f.isEmpty {
                section("Next time") { Text(f).font(Theme.ui(15, .medium)).foregroundStyle(Theme.accent) }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.accent.opacity(0.18)))
        .accessibilityIdentifier("tutorCard")
    }

    private var top: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                Circle().stroke(Theme.input, lineWidth: 5)
                Circle().trim(from: 0, to: CGFloat(result.score ?? 0) / 100)
                    .stroke(scoreColor, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90))
                Text("\(result.score ?? 0)").font(Theme.ui(18, .medium)).foregroundStyle(Theme.text).monospacedDigit()
            }
            .frame(width: 54, height: 54)
            .accessibilityIdentifier("scoreBadge")
            VStack(alignment: .leading, spacing: 3) {
                Text("WRITING COACH").font(Theme.ui(11, .medium)).kerning(1.3).foregroundStyle(Theme.accent)
                if let v = result.verdict { Text(v).font(Theme.ui(15)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private var scoreColor: Color {
        let s = result.score ?? 0
        return s >= 75 ? Theme.accent : (s >= 50 ? Color(hex: 0xE8C27A) : Color(hex: 0xE08A7B))
    }

    private func subscores(_ s: [String: Int]) -> some View {
        HStack(spacing: 14) {
            ForEach([("clarity", "Clarity"), ("concise", "Concise"), ("structure", "Structure"), ("words", "Words")], id: \.0) { k, label in
                VStack(alignment: .leading, spacing: 4) {
                    Text(label).font(Theme.ui(11)).foregroundStyle(Theme.dim)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.input)
                            Capsule().fill(Theme.accent.opacity(0.8)).frame(width: g.size.width * CGFloat(s[k] ?? 0) / 25)
                        }
                    }
                    .frame(height: 5)
                    Text("\(s[k] ?? 0)/25").font(Theme.ui(11)).foregroundStyle(Theme.secondary).monospacedDigit()
                }
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            Text("filler").strikethrough().foregroundStyle(Self.filler)
            Text("key").underline().foregroundStyle(Theme.accent)
            Text("weak").underline(pattern: .dot).foregroundStyle(Self.weak)
        }
        .font(Theme.ui(12))
    }

    @ViewBuilder private var fixes: some View {
        let weak = (result.marks ?? []).filter { $0.kind == "weak" && $0.better != nil }
        if !weak.isEmpty {
            section("Fixes") {
                ForEach(weak, id: \.quote) { m in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("“\(m.quote)” → **\(m.better ?? "")**").font(Theme.ui(14)).foregroundStyle(Theme.text)
                        if let n = m.note { Text(n).font(Theme.ui(12)).foregroundStyle(Theme.dim) }
                    }
                }
            }
        }
    }

    private func cleaner(_ r: String) -> some View {
        section("Cleaner") {
            VStack(alignment: .leading, spacing: 8) {
                Text(r).font(Theme.ui(15)).foregroundStyle(Theme.text).lineSpacing(3).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(words(r)) words instead of \(words(text))").font(Theme.ui(12)).foregroundStyle(Theme.dim)
            }
        }
    }

    @ViewBuilder private var betterWords: some View {
        if let w = result.words, !w.isEmpty {
            section("Better words") {
                ForEach(w, id: \.said) { x in
                    (Text("“\(x.said)” → ") + Text(x.better).bold() + Text(x.why.map { "  · \($0)" } ?? "").foregroundColor(Theme.dim))
                        .font(Theme.ui(14)).foregroundStyle(Theme.text)
                }
            }
        }
    }

    @ViewBuilder private var habits: some View {
        if let p = result.patterns, !p.isEmpty {
            section("Habits") {
                ForEach(p, id: \.key) { h in
                    HStack(spacing: 6) {
                        Text(h.label.capitalizedFirst).font(Theme.ui(14)).foregroundStyle(Theme.text)
                        if h.count > 1 {
                            Text("again · \(h.count)×").font(Theme.ui(12, .medium)).foregroundStyle(Self.filler)
                        }
                    }
                }
            }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.secondary)
            content()
        }
    }

    private func words(_ s: String) -> Int { s.split { $0.isWhitespace || $0.isNewline }.count }

    static let filler = Color(hex: 0xE08A7B)
    static let weak = Color(hex: 0xE8C27A)

    /// The reader's own text with the coach's marks: filler struck through, key underlined, weak dotted.
    static func marked(_ text: String, _ marks: [TutorMark]) -> AttributedString {
        var out = AttributedString(text)
        out.foregroundColor = Theme.text
        var from = text.startIndex
        for m in marks {
            guard let r = text.range(of: m.quote, range: from..<text.endIndex) ?? text.range(of: m.quote),
                  let ar = Range(r, in: out) else { continue }
            if r.lowerBound >= from { from = r.upperBound }
            switch m.kind {
            case "filler":
                out[ar].strikethroughStyle = .single
                out[ar].foregroundColor = filler
            case "key":
                out[ar].underlineStyle = .single
                out[ar].foregroundColor = Theme.accent
            default:
                out[ar].underlineStyle = Text.LineStyle(pattern: .dot)
                out[ar].foregroundColor = weak
            }
        }
        return out
    }
}
