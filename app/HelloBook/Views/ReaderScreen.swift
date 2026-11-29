import Combine
import SwiftUI

/// Reading screen (docs/READER_V2.md): slim top bar · the text with a soft focus area · AI + Listen on the edge.
struct ReaderScreen: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let book: Book

    @State private var content: BookContent?
    @State private var loadError: String?
    @State private var showSettings = false
    @State private var showContents = false
    @State private var pendingJump: Int?
    @State private var jumpTo: Int?
    @State private var lastPos: ReadingPosition?
    @State private var live: (n: Int, off: Double)?          // reading line while scrolling (chapter bar)
    @State private var scrolling = false
    @State private var wordCard: WordCardRequest?
    @State private var askLanguage: ReaderSelection?
    @State private var handle = ReaderHandle()
    @StateObject private var chatHolder = ChatHolder()
    @StateObject private var narrator = Narrator()

    var body: some View {
        VStack(spacing: 0) {
            if let content {
                topBar(content)
                GeometryReader { g in
                    ZStack(alignment: .bottom) {
                        ReaderView(content: content, textSize: model.textSize, lineSpacing: model.lineSpacing,
                                   start: model.positions[book.id], jumpTo: $jumpTo,
                                   anchor: model.focusOn ? band.lowerBound : 0, band: model.focusOn ? band : 0...1,
                                   highlight: narrator.word, follow: narrator.isPlaying, handle: handle,
                                   events: events(content))
                        if model.focusOn { FocusArea(band: band, height: g.size.height) }
                        edgeFades
                        rail
                    }
                }
                .ignoresSafeArea(edges: .bottom)
            } else if let loadError {
                Spacer()
                VStack(spacing: 16) {
                    Text(loadError).font(Theme.ui(16)).foregroundStyle(Theme.secondary)
                    Button("Try again") { Task { await load() } }.buttonStyle(PillButton())
                }
                Spacer()
            } else {
                Spacer(); ProgressView().tint(Theme.secondary); Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .overlay {
            if let chat = chatHolder.chat, chat.isOpen, let content {
                ChatPanel(chat: chat, recorder: chat.recorder, content: content).zIndex(2)
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        #endif
        .onDisappear {
            narrator.stop()
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = false
            #endif
        }
        .task { Pronunciation.shared.warmUp(); await load() }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(book: book, content: content, position: lastPos ?? model.positions[book.id])
                .environmentObject(model)
                .presentationDetents([.medium, .large])
                .presentationBackground(Theme.sheet)
        }
        .sheet(isPresented: $showContents, onDismiss: {
            // jump only after the sheet is gone (a jump during the dismiss animation can be lost)
            if let n = pendingJump { pendingJump = nil; jumpTo = n }
        }) {
            if let content {
                ContentsSheet(book: book, content: content, current: live?.n ?? (lastPos ?? model.positions[book.id])?.sceneN ?? 1) { n in
                    pendingJump = n
                    showContents = false
                }
                .presentationDetents([.large])
                .presentationBackground(Theme.sheet)
            }
        }
        .sheet(item: $wordCard) { req in
            WordCardView(request: req, askAI: { card in
                wordCard = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    ask("What does “\(card.word)” mean here?", from: req.scene, to: req.scene, quote: req.sentence)
                }
            })
            .environmentObject(model)
            .presentationDetents([.large])
            .presentationBackground(Theme.sheet)
        }
        .sheet(item: Binding(get: { askLanguage.map { LanguageAsk(sel: $0) } }, set: { if $0 == nil { askLanguage = nil } })) { ask in
            LanguagePicker { lang in
                model.myLanguage = lang
                model.saveSettings()
                askLanguage = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { translate(ask.sel) }
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Theme.sheet)
        }
    }

    // MARK: focus area geometry
    private var band: ClosedRange<CGFloat> {
        #if os(iOS)
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let pad = true
        #endif
        let center = (pad ? 0.38 : 0.45) + model.focusShift
        let size = (pad ? 0.30 : 0.35) * [0.7, 1.0, 1.4][min(max(model.focusSize, 0), 2)]
        let top = min(max(0.06, center - size / 2), 0.7)
        return CGFloat(top)...CGFloat(min(0.94, top + size))
    }

    // MARK: top bar — back · chapter + hairline · Contents · Aa
    private func topBar(_ content: BookContent) -> some View {
        let spoken = narrator.isPlaying ? narrator.word.flatMap { handle.sceneAt($0.location) }.map { ($0, 0.0) } : nil
        let pos = spoken ?? live ?? lastPos.map { ($0.sceneN, $0.sceneOffset) } ?? model.positions[book.id].map { ($0.sceneN, $0.sceneOffset) } ?? (1, 0)
        let (title, fraction) = chapterProgress(content, n: pos.0, off: pos.1)
        return ZStack {
            VStack(spacing: 7) {
                Text(title).font(Theme.ui(14, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                    .accessibilityIdentifier("chapterTitle")
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.07))
                    Capsule().fill(Theme.accent.opacity(0.5)).frame(width: 120 * fraction)
                }
                .frame(width: 120, height: 2)
                .accessibilityLabel("\(Int(fraction * 100)) percent of this chapter read")
            }
            .padding(.horizontal, 110)
            HStack(spacing: 0) {
                barButton("chevron.left", label: "Back to books") { dismiss() }
                    .glass(Circle())
                Spacer()
                HStack(spacing: 0) {
                    barButton("list.bullet", label: "Contents") { showContents = true }
                    barButton("textformat.size", label: "Reading settings") { showSettings = true }
                }
                .glass(Capsule())
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 58)
        .background(Theme.background)
    }

    private func barButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.text.opacity(0.85))
                .frame(width: 42, height: 42).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Current chapter's title and how much of it is read (0…1).
    private func chapterProgress(_ content: BookContent, n: Int, off: Double) -> (String, CGFloat) {
        guard let ch = content.chapter(for: n), !ch.isFrontMatter else { return (book.displayTitle, 0) }
        let next = content.chapters.first { $0.firstScene > ch.firstScene }?.firstScene ?? ((content.scenes.last?.n ?? n) + 1)
        let span = max(1, next - ch.firstScene)
        let f = (Double(n - ch.firstScene) + off) / Double(span)
        let title = ch.title.isEmpty ? (content.chapterNumber(for: n).map { "Chapter \($0)" } ?? book.displayTitle) : ch.title
        return (title, CGFloat(min(max(f, 0), 1)))
    }

    // MARK: side buttons — Listen / Stop, AI (one glass capsule)
    private var rail: some View {
        VStack(spacing: 2) {
            Button { toggleListen() } label: {
                Image(systemName: narrator.isPlaying ? "stop.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(narrator.isPlaying ? Theme.accent : Theme.text)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 48, height: 48).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(narrator.isPlaying ? "Stop reading" : "Listen")
            Capsule().fill(Color.white.opacity(0.1)).frame(width: 22, height: 1)
            Button {
                let f = handle.focusScenes() ?? (lastPos?.sceneN ?? 1, lastPos?.sceneN ?? 1)
                openChat(from: f.0, to: f.1, quote: nil)
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Theme.aiGradient)
                    .frame(width: 48, height: 48).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Ask AI")
        }
        .padding(.vertical, 4)
        .glass(Capsule())
        .opacity(scrolling ? 0.4 : 1)
        .animation(.easeOut(duration: 0.25), value: scrolling)
        .animation(.snappy, value: narrator.isPlaying)
        .frame(maxWidth: .infinity, alignment: model.railLeft ? .leading : .trailing)
        .padding(.horizontal, 12)
        .padding(.bottom, 30)
    }

    // MARK: actions
    private func load() async {
        loadError = nil
        do {
            content = try await BookLoader.load(book, using: model.supabase)
            narrator.sign = { [model] path in await model.coverURL(path) }      // signed Storage URL (audio too)
            Task { narrator.clips = await model.narrations(book: book.id) }
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-hbSettings") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { showSettings = true } }
            if args.contains("-hbContents") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { showContents = true } }
            if let i = args.firstIndex(of: "-hbWord"), i + 1 < args.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    wordCard = WordCardRequest(word: args[i + 1], sentence: nil, bookId: book.id, scene: 1)
                }
            }
            if let i = args.firstIndex(of: "-hbAsk"), i + 1 < args.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    let f = handle.focusScenes() ?? (1, 1)
                    ask(args[i + 1], from: f.0, to: f.1, quote: nil)
                }
            }
            if args.contains("-hbListen") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { toggleListen() } }
            if let i = args.firstIndex(of: "-hbJump"), i + 1 < args.count, let n = Int(args[i + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { jumpTo = n }
            }
            #endif
        } catch {
            loadError = AppModel.friendly(error)
        }
    }

    private func events(_ content: BookContent) -> ReaderEvents {
        ReaderEvents(
            onPosition: { n, off in
                let p = ReadingPosition(bookId: book.id, sceneN: n, sceneOffset: off)
                lastPos = p
                model.savePosition(p)
            },
            onProgress: { n, off in live = (n, off) },
            onScrolling: { active in if scrolling != active { scrolling = active } },
            onSelection: { action, sel in
                switch action {
                case .meaning:
                    narrator.stop()
                    wordCard = WordCardRequest(word: sel.text, sentence: sel.sentence, bookId: book.id, scene: sel.from)
                case .readAloud:
                    let kinds = Dictionary(content.scenes.map { ($0.n, $0.kind) }, uniquingKeysWith: { a, _ in a })
                    narrator.say(sel.raw, range: sel.range, slow: sel.isWord,
                                 paragraph: sel.from == sel.to ? paragraph(sel.from, kinds) : nil)
                case .askAI:
                    ask(sel.isWord ? "What does “\(sel.text)” mean here?" : "What does this mean here, in the story?",
                        from: sel.from, to: sel.to, quote: sel.text)
                case .translate:
                    if model.myLanguage == nil { askLanguage = sel } else { translate(sel) }
                }
            }
        )
    }

    private func translate(_ sel: ReaderSelection) {
        guard let lang = model.myLanguage else { return }
        ask("Translate this into \(lang).", from: sel.from, to: sel.to, quote: sel.text, language: lang)
    }

    private func openChat(from: Int, to: Int, quote: String?) {
        narrator.stop()
        let chat = chatHolder.chat ?? ChatController(model: model, book: book)
        chatHolder.chat = chat
        Task { await chat.open(from: from, to: to, quote: quote) }
    }

    /// Open the AI panel and send straight away (selection actions — no typing needed).
    private func ask(_ message: String, from: Int, to: Int, quote: String?, language: String? = nil) {
        narrator.stop()
        let chat = chatHolder.chat ?? ChatController(model: model, book: book)
        chatHolder.chat = chat
        Task {
            await chat.open(from: from, to: to, quote: quote)
            chat.send(message, answerLanguage: language)
        }
    }

    private func toggleListen() {
        if narrator.isPlaying { narrator.stop(); return }
        guard let content else { return }
        let skip: Set<String> = ["figure", "table", "equation"]
        let kinds = Dictionary(content.scenes.map { ($0.n, $0.kind) }, uniquingKeysWith: { a, _ in a })
        var cur: Int? = handle.focusScenes()?.0 ?? lastPos?.sceneN ?? 1
        narrator.play {
            while let n = cur {
                cur = handle.nextScene(n)
                if skip.contains(kinds[n] ?? "") { continue }
                if let p = paragraph(n, kinds), !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return p }
            }
            return nil
        }
    }

    private func paragraph(_ n: Int, _ kinds: [Int: String]) -> Narrator.Paragraph? {
        guard let p = handle.paragraph(n) else { return nil }
        return Narrator.Paragraph(n: n, text: p.text, range: p.range, prefix: kinds[n] == "list_item" ? 3 : 0)
    }

    /// Text fades softly at the top and bottom edges of the reading area.
    private var edgeFades: some View {
        GeometryReader { g in
            VStack(spacing: 0) {
                LinearGradient(colors: [Theme.background, Theme.background.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 22)
                Spacer(minLength: 0)
                LinearGradient(colors: [Theme.background.opacity(0), Theme.background.opacity(0.85), Theme.background],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: g.safeAreaInsets.bottom + 48)
            }
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }
}

/// The soft band where the reader reads: text outside is a little dimmer, inside sits on a faint tint.
/// Every edge is a gradient — no lines.
struct FocusArea: View {
    let band: ClosedRange<CGFloat>
    let height: CGFloat
    private let dim = 0.34
    private let tint = 0.03
    private let feather: CGFloat = 44

    var body: some View {
        let h = max(height, 1)
        let t = band.lowerBound, b = band.upperBound, f = feather / h
        let c = { (x: CGFloat) in min(max(x, 0), 1) }
        ZStack {
            LinearGradient(stops: [
                .init(color: Theme.background.opacity(dim), location: 0),
                .init(color: Theme.background.opacity(dim), location: c(t - f)),
                .init(color: Theme.background.opacity(0), location: c(t)),
                .init(color: Theme.background.opacity(0), location: c(b)),
                .init(color: Theme.background.opacity(dim), location: c(b + f)),
                .init(color: Theme.background.opacity(dim), location: 1),
            ], startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: [
                .init(color: Color.white.opacity(0), location: c(t - f)),
                .init(color: Color.white.opacity(tint), location: c(t + f / 2)),
                .init(color: Color.white.opacity(tint), location: c(b - f / 2)),
                .init(color: Color.white.opacity(0), location: c(b + f)),
            ], startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct WordCardRequest: Identifiable {
    let id = UUID()
    let word: String
    let sentence: String?
    let bookId: UUID?
    let scene: Int
}

private struct LanguageAsk: Identifiable {
    let sel: ReaderSelection
    var id: Int { sel.range.location }
}

/// Holds the chat and re-publishes its changes, so the reading screen redraws when the panel opens/closes.
@MainActor
final class ChatHolder: ObservableObject {
    private var forward: AnyCancellable?
    var chat: ChatController? {
        willSet { objectWillChange.send() }
        didSet { forward = chat?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() } }
    }
}
