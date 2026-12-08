import AVFoundation
import Combine
import SwiftUI

/// Reading screen (docs/READER_V2.md): slim top bar · the text with a soft focus area · AI + Listen on the edge.
struct ReaderScreen: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    #endif
    /// iPhone: one "more" button (bookmark · contents · settings) so the chapter title has room; iPad / Mac: three.
    private var compactBar: Bool {
        #if os(iOS)
        return hSize == .compact
        #else
        return false
        #endif
    }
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var savedBrightness: CGFloat?
    @State private var coverImage: PlatformImage?
    @State private var npTiming: (elapsed: Double, total: Double)?
    @State private var npStartedAt = Date()
    @State private var npPausedExtra: Double = 0
    @State private var dotLine: (n: Int, range: NSRange)?
    @State private var recap: String?
    @State private var easy: (n: Int, text: String?)?
    @State private var recall: RecallAsk?
    @State private var people: [StorySoFar.Person] = []          // who's who so far (for Meaning on a name)
    @State private var personCard: PersonAsk?

    var body: some View {
        withSheets(withLifecycle(screen))
    }

    // Split into small pieces: one big expression makes Xcode Cloud's compiler give up.
    /// The book, and the AI: over it (iPhone, iPad, a narrow Mac window) or docked beside it (Mac, VS Code style).
    private var screen: some View {
        GeometryReader { outer in
            HStack(spacing: 0) {
                main
                if dockChat(outer.size.width), let chat = chatHolder.chat, chat.isOpen, let content {
                    ChatPanel(chat: chat, recorder: chat.recorder, content: content, docked: true)
                        .frame(width: min(440, max(360, outer.size.width * 0.38)))
                        .transition(.move(edge: .trailing))
                }
            }
            .animation(.easeOut(duration: 0.2), value: chatHolder.chat?.isOpen ?? false)
            .overlay { if !dockChat(outer.size.width) { chatOverlay } }
        }
    }

    private func dockChat(_ width: CGFloat) -> Bool {
        #if os(macOS)
        return width >= 860
        #else
        return false
        #endif
    }

    private var main: some View {
        VStack(spacing: 0) {
            if let content {
                topBar(content)
                GeometryReader { g in readingArea(content, g.size) }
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
        .background(bg)
    }

    @ViewBuilder private var chatOverlay: some View {
        if let chat = chatHolder.chat, chat.isOpen, let content {
            ChatPanel(chat: chat, recorder: chat.recorder, content: content).zIndex(2)
        }
    }

    private func readerView(_ content: BookContent) -> ReaderView {
        let spots: [BookmarkSpot] = (model.bookmarks[book.id] ?? []).map { BookmarkSpot(n: $0.n, start: $0.lineStart) }
        return ReaderView(content: content, textSize: model.textSize, lineSpacing: model.lineSpacing,
                          start: model.positions[book.id], jumpTo: $jumpTo, anchor: readingLine, band: band,
                          highlight: narrator.word, follow: narrator.isPlaying, night: model.nightActive,
                          bookmarks: spots, learning: model.words.readingTerms(saved: model.savedWords),
                          handle: handle, events: events(content))
    }

    private func readingArea(_ content: BookContent, _ size: CGSize) -> some View {
        ZStack(alignment: .bottom) {
            readerView(content)
            readingDecor(size)
            overlays(size)
        }
    }

    @ViewBuilder private func readingDecor(_ size: CGSize) -> some View {
        if model.focusOn { ReadingGlow(line: readingLine, sigma: glowSigma, height: size.height, bg: bg) }
        ReadingDot(line: readingLine, height: size.height, width: size.width,
                   color: model.nightActive ? Theme.nightAccent : Theme.accent)
        edgeFades
    }

    @ViewBuilder private func overlays(_ size: CGSize) -> some View {
        if model.easyButton { easyPill(size) }
        if let e = easy { easyCard(e, size) }
        rail
        if let r = recap { recapCard(r) }
        if let note = narrator.notice { noticeToast(note) }
    }

    private func noticeToast(_ note: String) -> some View {
        Text(note).font(Theme.ui(14, .medium)).foregroundStyle(Theme.text)
            .padding(.horizontal, 16).frame(height: 40).glass(Capsule())
            .padding(.bottom, 110).transition(.opacity)
    }

    private func withLifecycle<V: View>(_ v: V) -> some View {
        v
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        #else
        .modifier(MacReaderTitleBar())                            // no "‹ Hello Book" bar over the book (Mac)
        #endif
        .onAppear { applyBrightness(true) }
        .onChange(of: model.nightActive) { applyBrightness(true) }
        .onChange(of: model.nightBrightness) { applyBrightness(true) }
        .onChange(of: model.nightScreen) { applyBrightness(true) }
        .onChange(of: scenePhase) { _, p in applyBrightness(p == .active) }
        .onChange(of: narrator.isPlaying) { _, playing in narrationChanged(playing) }
        .onChange(of: narrator.speed) { updateNowPlaying() }
        .onChange(of: narrator.currentChapterKey) { updateNowPlaying() }
        .animation(.easeOut(duration: 0.25), value: narrator.notice)
        .onDisappear { leave() }
        .task { Pronunciation.shared.warmUp(); await load() }
    }

    private func narrationChanged(_ playing: Bool) {
        if !playing { npPausedExtra = Date().timeIntervalSince(npStartedAt) * narrator.speed }
        updateNowPlaying()
    }

    private func leave() {
        applyBrightness(false)
        RemoteControls.shared.clear()
        narrator.stop()
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }

    private var contentsCurrent: Int { live?.n ?? (lastPos ?? model.positions[book.id])?.sceneN ?? 1 }

    private func withSheets<V: View>(_ v: V) -> some View {
        v
        .sheet(isPresented: $showSettings) { settingsSheet }
        .sheet(isPresented: $showContents, onDismiss: {
            // jump only after the sheet is gone (a jump during the dismiss animation can be lost)
            if let n = pendingJump { pendingJump = nil; jumpTo = n }
        }) { contentsSheet }
        .sheet(item: $wordCard) { req in wordCardSheet(req) }
        .sheet(item: languageAskBinding) { ask in languageSheet(ask) }
        .sheet(item: $personCard) { pc in personSheet(pc) }
        .sheet(item: $recall) { r in recallSheet(r) }
    }

    /// "Still remember?" — a word the reader is learning, tapped in the text.
    @ViewBuilder private func recallSheet(_ r: RecallAsk) -> some View {
        Group {
            if let e = r.entry {
                WordCardView(entry: e) { ok in model.words.recalled(list: r.list, word: e.term, ok) }
            } else if let w = r.saved {
                WordCardView(saved: w) { ok in model.words.recalled(list: r.list, word: w.word, ok) }
            }
        }
        .environmentObject(model)
        .hbSheet()
    }

    private var settingsSheet: some View {
        SettingsSheet(book: book, content: content, position: lastPos ?? model.positions[book.id])
            .environmentObject(model)
            .hbSheet([.medium, .large])
    }

    @ViewBuilder private var contentsSheet: some View {
        if let content {
            ContentsSheet(book: book, content: content, current: contentsCurrent) { n in
                pendingJump = n
                showContents = false
            }
            .environmentObject(model)
            .hbSheet()
        }
    }

    private func wordCardSheet(_ req: WordCardRequest) -> some View {
        WordCardView(request: req, askAI: { card in
            wordCard = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                ask("What does “\(card.word)” mean here?", from: req.scene, to: req.scene, quote: req.sentence)
            }
        })
        .environmentObject(model)
        .hbSheet()
    }

    private func personSheet(_ pc: PersonAsk) -> some View {
        PersonCardView(selected: pc.selected, people: pc.people) { p in
            personCard = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                ask("Who is \(p.name), and what do we know about them so far?", from: pc.scene, to: pc.scene, quote: nil)
            }
        }
        .environmentObject(model)
        .hbSheet([.medium, .large])
    }

    /// People met so far (cached on the server; cheap). Only for stories.
    private func loadPeople() async {
        let n = model.positions[book.id]?.sceneN ?? 1
        if let s = try? await model.api.storySoFar(book: book.id, n: max(n, 1)), s.isStory { people = s.people }
    }

    private var languageAskBinding: Binding<LanguageAsk?> {
        Binding(get: { askLanguage.map { LanguageAsk(sel: $0) } }, set: { if $0 == nil { askLanguage = nil } })
    }

    private func languageSheet(_ ask: LanguageAsk) -> some View {
        LanguagePicker { lang in
            model.myLanguage = lang
            model.saveSettings()
            askLanguage = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { translate(ask.sel) }
        }
        .hbSheet([.medium, .large])
    }

    /// Night reading: the chosen screen brightness while this book is open; the reader's own brightness comes back
    /// when they leave the book or the app.
    private func applyBrightness(_ reading: Bool) {
        #if os(iOS)
        guard let screen = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.screen }).first else { return }
        if reading && model.nightActive && model.nightBrightness {
            if savedBrightness == nil { savedBrightness = screen.brightness }
            screen.brightness = CGFloat(model.nightScreen)
        } else if let b = savedBrightness {
            screen.brightness = b
            savedBrightness = nil
        }
        #endif
    }

    /// True black at night (OLED pixels off — no glow in a dark room).
    private var bg: Color { model.nightActive ? .black : Theme.background }

    // MARK: reading line geometry (fractions of the reading area's height)
    /// Where the teal dot sits: iPhone a little above the middle, iPad / Mac in the upper third; Aa moves it.
    private var readingLine: CGFloat {
        #if os(iOS)
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let pad = true
        #endif
        return CGFloat(min(max((pad ? 0.36 : 0.42) + model.focusShift, 0.15), 0.8))
    }
    /// Width of the soft glow around the line (Aa: Small / Medium / Large).
    private var glowSigma: CGFloat { [0.06, 0.09, 0.13][min(max(model.focusSize, 0), 2)] }
    /// What the AI treats as "what I'm reading": the lines inside the glow.
    private var band: ClosedRange<CGFloat> {
        let r = model.focusOn ? glowSigma * 1.6 : 0.15
        return max(0, readingLine - r)...min(1, readingLine + r)
    }

    /// Where the chapter bar measures from: the spoken word while listening, else the reading line.
    private func barPosition() -> (Int, Double) {
        if narrator.isPlaying, let w = narrator.word, let n = handle.sceneAt(w.location) { return (n, 0) }
        if let l = live { return (l.n, l.off) }
        if let p = lastPos { return (p.sceneN, p.sceneOffset) }
        if let p = model.positions[book.id] { return (p.sceneN, p.sceneOffset) }
        return (1, 0)
    }

    // MARK: top bar — back · chapter + hairline · Contents · Aa
    private func topBar(_ content: BookContent) -> some View {
        let pos: (Int, Double) = barPosition()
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
            .padding(.horizontal, compactBar ? 64 : 110)
            HStack(spacing: 0) {
                barButton("chevron.left", label: "Back to books") { dismiss() }
                    .glass(Circle())
                Spacer()
                if compactBar { moreMenu } else { barButtons }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 58)
        .background(bg)
    }

    private var moreMenu: some View {
        Menu {
            Button { toggleBookmark() } label: {
                Label(dotBookmark == nil ? "Bookmark this line" : "Remove bookmark",
                      systemImage: dotBookmark == nil ? "bookmark" : "bookmark.fill")
            }
            Button { showContents = true } label: { Label("Contents", systemImage: "list.bullet") }
            Button { showSettings = true } label: { Label("Reading settings", systemImage: "textformat.size") }
        } label: {
            Image(systemName: dotBookmark == nil ? "ellipsis" : "bookmark.fill")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.text.opacity(0.85))
                .frame(width: 42, height: 42).contentShape(Circle())
        }
        .glass(Circle())
        .accessibilityLabel("More")
    }

    private var barButtons: some View {
                HStack(spacing: 0) {
                    barButton(dotBookmark == nil ? "bookmark" : "bookmark.fill",
                              label: dotBookmark == nil ? "Bookmark this line" : "Remove bookmark") { toggleBookmark() }
                    barButton("list.bullet", label: "Contents") { showContents = true }
                    barButton("textformat.size", label: "Reading settings") { showSettings = true }
                }
                .glass(Capsule())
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

    // MARK: side buttons — speed (while listening) · Listen / Stop · AI — separate glass circles
    private var rail: some View {
        VStack(alignment: model.railLeft ? .leading : .trailing, spacing: 12) {
            if narrator.isPlaying { speedControl.transition(.opacity.combined(with: .scale(scale: 0.9))) }
            railButton(narrator.isPlaying ? "stop.fill" : "play.fill", label: narrator.isPlaying ? "Stop reading" : "Listen",
                       tint: narrator.isPlaying ? Theme.accent : Theme.text) { toggleListen() }
            if let chat = chatHolder.chat { aiButton(chat) }
            else { railButton("sparkles", label: "Ask AI", gradient: true) { openAI() } }
        }
        .opacity(scrolling && !narrator.isPlaying ? 0.4 : 1)
        .animation(.easeOut(duration: 0.25), value: scrolling)
        .animation(.snappy, value: narrator.isPlaying)
        .frame(maxWidth: .infinity, alignment: model.railLeft ? .leading : .trailing)
        .padding(.horizontal, 12)
        .padding(.bottom, 30)
    }

    private func railButton(_ icon: String, label: String, tint: Color = Theme.text, gradient: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if gradient { Image(systemName: icon).foregroundStyle(Theme.aiGradient) }
                else { Image(systemName: icon).foregroundStyle(tint) }
            }
            .font(.system(size: 18, weight: .semibold))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 50, height: 50)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glass(Circle())
        .accessibilityLabel(label)
    }

    /// ✦ — tap: the AI window opens and listens (it sends when you pause; 🔒 keeps listening; ✕ then type instead).
    private func aiButton(_ chat: ChatController) -> some View {
        Button { beginVoice() } label: {
            Image(systemName: "sparkles")
                .foregroundStyle(Theme.aiGradient)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 50, height: 50)
                .contentShape(Circle())
                .glass(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ask AI")
        .accessibilityHint("Opens the AI and listens — pause to send")
    }

    /// ✦: open the AI listening, about the selection or the line on the reading dot.
    private func beginVoice() {
        narrator.stop()
        guard let chat = chatHolder.chat else { return }
        let sel = handle.selection()
        let line = handle.lineAtDot()
        let f = handle.focusScenes() ?? (line?.n ?? 1, line?.n ?? 1)
        let from = sel?.from ?? min(f.0, line?.n ?? f.0), to = sel?.to ?? max(f.1, line?.n ?? f.1)
        Task { await chat.beginVoice(from: from, to: to, quote: sel?.text ?? line?.text) }
    }

    /// Listening speed — vertical, only while listening; changes the voice immediately. Up = faster.
    private var speedControl: some View {
        VStack(spacing: 10) {
            sleepMenu
                .frame(width: 50, height: 50)
                .glass(Circle())
            VerticalSpeedSlider(value: $narrator.speed, range: 0.6...1.6, step: 0.05)
                .frame(width: 50, height: 176)
                .glass(Capsule())
        }
    }

    /// Sleep timer: stop at the end of this chapter or after 15 / 30 / 60 minutes (the voice fades out).
    private var sleepMenu: some View {
        Menu {
            Button { narrator.sleep = .off } label: { Label("Off", systemImage: narrator.sleep == .off ? "checkmark" : "") }
            Button { narrator.sleep = .chapter } label: {
                Label("End of chapter", systemImage: narrator.sleep == .chapter ? "checkmark" : "")
            }
            ForEach([15, 30, 60], id: \.self) { m in
                Button { narrator.sleep = .minutes(m) } label: {
                    Label("\(m) minutes", systemImage: narrator.sleep == .minutes(m) ? "checkmark" : "")
                }
            }
        } label: {
            VStack(spacing: 1) {
                Image(systemName: narrator.sleep == .off ? "moon.zzz" : "moon.zzz.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(narrator.sleep == .off ? Theme.secondary : Theme.accent)
                TimelineView(.periodic(from: .now, by: 30)) { t in
                    if let at = narrator.sleepAt {
                        Text("\(max(1, Int(ceil(at.timeIntervalSince(t.date) / 60))))m")
                            .font(Theme.ui(12, .medium)).monospacedDigit().foregroundStyle(Theme.accent)
                    } else if narrator.sleep == .chapter {
                        Text("Ch").font(Theme.ui(12, .medium)).foregroundStyle(Theme.accent)
                    }
                }
            }
            .frame(width: 50, height: 50)
            .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Sleep timer")
    }

    /// AI: about the selected text if there is a selection, otherwise the line on the reading dot.
    private func openAI() {
        if let sel = handle.selection() {
            openChat(from: sel.from, to: sel.to, quote: sel.text)
        } else {
            let line = handle.lineAtDot()
            let f = handle.focusScenes() ?? (line?.n ?? lastPos?.sceneN ?? 1, line?.n ?? lastPos?.sceneN ?? 1)
            openChat(from: min(f.0, line?.n ?? f.0), to: max(f.1, line?.n ?? f.1), quote: line?.text)
        }
    }

    // MARK: actions
    private func load() async {
        loadError = nil
        do {
            content = try await BookLoader.load(book, using: model.supabase)
            narrator.sign = { [model] path in await model.coverURL(path) }      // signed Storage URL (audio too)
            let starts = Set(content?.chapters.map(\.firstScene) ?? [])
            narrator.isChapterStart = { starts.contains($0) }
            if chatHolder.chat == nil { chatHolder.chat = ChatController(model: model, book: book) }
            chatHolder.chat?.whereNow = { [handle] in
                let line = handle.lineAtDot()
                guard let f = handle.focusScenes() ?? line.map({ ($0.n, $0.n) }) else { return nil }
                return (min(f.0, line?.n ?? f.0), max(f.1, line?.n ?? f.1), line?.text)
            }
            setupRemote()
            narrator.onParagraph = { n, start in
                npTiming = chapterTiming(n, start: start)
                npStartedAt = Date()
                npPausedExtra = 0
                updateNowPlaying()
            }
            await model.loadBookmarks(book.id)
            Task { await loadPeople() }
            Task { await showRecapIfAway() }
            if let p = book.coverPath, let url = await model.coverURL(p),
               let (data, _) = try? await URLSession.shared.data(from: url) { coverImage = PlatformImage(data: data) }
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
            if args.contains("-hbNight") { model.nightMode = 1 }
            if let i = args.firstIndex(of: "-hbPerson"), i + 1 < args.count {      // People card for a name
                Task {
                    await loadPeople()
                    let who = PersonCardView.matches(args[i + 1], in: people)
                    if !who.isEmpty { personCard = PersonAsk(selected: args[i + 1], people: who, scene: 1) }
                }
            }
            if let i = args.firstIndex(of: "-hbTalkSay"), i + 1 < args.count {    // Talk mode with an injected question
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard let chat = chatHolder.chat else { return }
                    let f = handle.focusScenes() ?? (1, 3)
                    Task {
                        await chat.open(from: f.0, to: f.1, quote: nil)
                        await chat.startTalk()
                        chat.send(args[i + 1], talk: true)
                    }
                }
            }
            if args.contains("-hbHandsFree") {                 // simulate an AirPods double press
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { RemoteControls.shared.next?() }
            }
            if args.contains("-hbListen") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { toggleListen() } }
            if args.contains("-hbChatOpen") {                  // the AI window by typing (no microphone prompt)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { openAI() }
            }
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
            onProgress: { n, off in
                live = (n, off)
                if let l = handle.lineAtDot() { dotLine = (l.n, l.range) }
            },
            onScrolling: { active in
                if scrolling != active { scrolling = active }
                if active { if recap != nil { withAnimation { recap = nil } }; if easy != nil { withAnimation { easy = nil } } }
            },
            onLearningTap: { term in
                guard let src = model.words.source(of: term, saved: model.savedWords) else { return }
                recall = RecallAsk(list: src.list, saved: src.saved, entry: src.entry)
            },
            onSelection: { action, sel in
                switch action {
                case .meaning:
                    narrator.stop()
                    let who = PersonCardView.matches(sel.text, in: people)
                    if !who.isEmpty { personCard = PersonAsk(selected: sel.text, people: who, scene: sel.from); return }
                    let kinds = Dictionary(content.scenes.map { ($0.n, $0.kind) }, uniquingKeysWith: { a, _ in a })
                    let para = paragraph(sel.from, kinds)
                    let say: (() -> Void)? = narrator.clips[sel.from] == nil ? nil : {
                        narrator.say(sel.raw, range: sel.range, slow: true, paragraph: para)
                    }
                    wordCard = WordCardRequest(word: sel.text, sentence: sel.sentence, bookId: book.id, scene: sel.from, say: say)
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
        if narrator.isPlaying { narrator.stop(); updateNowPlaying(); return }
        startListen(at: nil)
    }

    /// Listen from paragraph `n0`, or (nil) from the line on the reading dot.
    private func startListen(at n0: Int?) {
        guard let content else { return }
        let skip: Set<String> = ["figure", "table", "equation"]
        let kinds = Dictionary(content.scenes.map { ($0.n, $0.kind) }, uniquingKeysWith: { a, _ in a })
        let line = n0 == nil ? handle.lineAtDot() : nil
        var cur: Int? = n0 ?? line?.n ?? lastPos?.sceneN ?? 1
        var first = true
        narrator.play {
            while let n = cur {
                cur = handle.nextScene(n)
                if skip.contains(kinds[n] ?? "") { first = false; continue }
                guard var p = paragraph(n, kinds), !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if first, let line, line.n == n {          // start at the line on the reading dot
                    p.startAt = max(0, line.range.location - p.range.location)
                }
                first = false
                return p
            }
            return nil
        }
        updateNowPlaying()
    }

    // MARK: bookmarks — the line on the reading dot
    /// The bookmark on the line resting on the dot, if any (the top-bar icon fills in).
    private var dotBookmark: Bookmark? {
        guard let d = dotLine, let pr = handle.paragraph(d.n)?.range else { return nil }
        let lo = d.range.location - pr.location, hi = lo + d.range.length
        return model.bookmarks[book.id]?.first { $0.n == d.n && $0.lineStart >= lo && $0.lineStart < max(hi, lo + 1) }
    }

    private func toggleBookmark() {
        Haptics.tick()
        if let b = dotBookmark { Task { await model.removeBookmark(b) }; return }
        guard let l = handle.lineAtDot(), let pr = handle.paragraph(l.n)?.range else { return }
        dotLine = (l.n, l.range)
        Task { await model.addBookmark(book: book.id, n: l.n, lineStart: max(0, l.range.location - pr.location), excerpt: l.text) }
    }

    // MARK: Easy English — the paragraph on the reading dot, simpler, in a card just under the line
    private func easyPill(_ size: CGSize) -> some View {
        Button {
            Haptics.tick()
            if easy != nil { withAnimation(.easeOut(duration: 0.2)) { easy = nil }; return }
            guard let dotN = handle.lineAtDot()?.n, let content else { return }
            // a heading / title on the dot → the first real paragraph after it
            let prose: Set<String> = ["para", "quote", "list_item"]
            let n = content.scenes.first { $0.n >= dotN && prose.contains($0.kind) }?.n ?? dotN
            withAnimation(.easeOut(duration: 0.2)) { easy = (n, nil) }
            Task {
                let t = try? await model.api.easy(book: book.id, n: n)
                if easy?.n == n { withAnimation(.easeOut(duration: 0.2)) { easy = (n, t ?? "Couldn’t simplify this paragraph. Try again.") } }
            }
        } label: {
            // a small icon on the reading line, mirroring the teal dot on the other side — out of the text's way
            Image(systemName: easy == nil ? "e.circle" : "e.circle.fill")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(easy == nil ? Theme.dim : Theme.accent)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: easyPillX(size.width), y: readingLine * size.height)
        .accessibilityLabel(easy == nil ? "Easy English for this paragraph" : "Hide Easy English")
    }

    /// Same distance from the right edge as the teal dot is from the left (see ReadingDot).
    private func easyPillX(_ width: CGFloat) -> CGFloat {
        let margin = max(Theme.sideMargin, (width - Theme.maxColumn) / 2)
        return width - max(11, margin - 13)
    }

    private func easyCard(_ e: (n: Int, text: String?), _ size: CGSize) -> some View {
        let w: CGFloat = min(size.width - 32, Theme.maxColumn)
        let y: CGFloat = min(size.height * 0.8, readingLine * size.height + 24 + size.height * 0.17)
        let maxH: CGFloat = size.height * 0.34
        return easyCardBody(e.text, maxHeight: maxH)
            .padding(16)
            .frame(width: w, alignment: .leading)
            .background(Theme.card.opacity(0.97), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.07)))
            .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
            .position(x: size.width / 2, y: y)
            .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { easy = nil } }
            .transition(.opacity.combined(with: .move(edge: .top)))
    }

    @ViewBuilder private func easyCardBody(_ text: String?, maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("EASY ENGLISH").font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.accent)
            if let t = text {
                ScrollView {
                    Text(t).font(Theme.ui(16)).foregroundStyle(Theme.text).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: maxHeight)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) {
                    ProgressView().tint(Theme.secondary)
                    Text("Making it simpler…")
                }
                .font(Theme.ui(14)).foregroundStyle(Theme.dim)
            }
        }
    }

    // MARK: "Previously…" — after 12+ hours away
    private func showRecapIfAway() async {
        var away = (model.positions[book.id]?.updatedAt).map { Date().timeIntervalSince($0) > 12 * 3600 } ?? false
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-hbRecap") { away = true }
        #endif
        guard away, let n = model.positions[book.id]?.sceneN, n > 20 else { return }
        if let s = try? await model.api.storySoFar(book: book.id, n: n), let r = s.recap {
            try? await Task.sleep(for: .seconds(0.8))
            withAnimation(.spring(duration: 0.4)) { recap = r }
        }
    }

    private func recapCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PREVIOUSLY…").font(Theme.ui(11, .medium)).kerning(1.3).foregroundStyle(Theme.accent)
            Text(text).font(Theme.ui(16)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Button("Continue") { withAnimation(.easeOut(duration: 0.25)) { recap = nil } }
                .buttonStyle(PillButton()).padding(.top, 4)
        }
        .padding(18)
        .frame(maxWidth: Theme.maxColumn, alignment: .leading)
        .background(Theme.card.opacity(0.98), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.white.opacity(0.07)))
        .shadow(color: .black.opacity(0.4), radius: 16, y: 6)
        .padding(.horizontal, 16)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: lock screen · Control Centre · AirPods
    private func setupRemote() {
        let rc = RemoteControls.shared
        rc.activate()
        rc.toggle = { toggleListen() }
        rc.next = {                                         // AirPods double press: ask AI (app open only)
            if RemoteControls.appIsActive { askHandsFree() }
        }
        updateNowPlaying()
    }

    /// AirPods double press while the app is open: Talk mode (speak with the AI; it answers out loud). When Talk ends,
    /// the story carries on if it was playing.
    private func askHandsFree() {
        let wasPlaying = narrator.isPlaying
        narrator.stop()
        guard let chat = chatHolder.chat, !chat.talkMode else { return }
        chat.onTalkEnded = { if wasPlaying { startListen(at: nil) } else { updateNowPlaying() } }
        let line = handle.lineAtDot()
        let f = handle.focusScenes() ?? (line?.n ?? 1, line?.n ?? 1)
        Task {
            await chat.open(from: min(f.0, line?.n ?? f.0), to: max(f.1, line?.n ?? f.1), quote: nil)
            await chat.startTalk()
        }
    }

    /// Lock screen: chapter, book, cover, play/pause and the chapter's progress (elapsed / total narration).
    private func updateNowPlaying() {
        guard let content else { return }
        let n = narrator.currentN ?? handle.lineAtDot()?.n ?? 1
        let title = chapterProgress(content, n: n, off: 0).0
        var elapsed: Double? = nil, total: Double? = nil
        if let t = npTiming {
            let running = narrator.isPlaying ? Date().timeIntervalSince(npStartedAt) * narrator.speed : npPausedExtra
            elapsed = t.elapsed + running
            total = t.total
        }
        RemoteControls.shared.nowPlaying(title: title, author: book.author, book: book.displayTitle, cover: coverImage,
                                         playing: narrator.isPlaying, rate: narrator.speed, elapsed: elapsed, duration: total)
    }

    /// Seconds of narration before paragraph n in its chapter (+ `start` into n), and the chapter's total.
    private func chapterTiming(_ n: Int, start: Double) -> (elapsed: Double, total: Double)? {
        guard let content, let ch = content.chapter(for: n) else { return nil }
        let next = content.chapters.first { $0.firstScene > ch.firstScene }?.firstScene ?? Int.max
        var total = 0.0, before = 0.0
        for (k, c) in narrator.clips where k >= ch.firstScene && k < next {
            total += c.duration
            if k < n { before += c.duration }
        }
        return total > 0 ? (before + start, total) : nil
    }

    private func paragraph(_ n: Int, _ kinds: [Int: String]) -> Narrator.Paragraph? {
        guard let p = handle.paragraph(n) else { return nil }
        return Narrator.Paragraph(n: n, text: p.text, range: p.range, prefix: kinds[n] == "list_item" ? 3 : 0)
    }

    /// Text fades softly at the top and bottom edges of the reading area.
    private var edgeFades: some View {
        GeometryReader { g in
            VStack(spacing: 0) {
                LinearGradient(colors: [bg, bg.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 22)
                Spacer(minLength: 0)
                LinearGradient(colors: [bg.opacity(0), bg.opacity(0.85), bg],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: g.safeAreaInsets.bottom + 48)
            }
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }
}

/// Soft gaussian glow around the reading line: brightest on the line, fading smoothly above and below.
struct ReadingGlow: View {
    let line: CGFloat
    let sigma: CGFloat
    let height: CGFloat
    var bg: Color = Theme.background
    private let dim = 0.42
    private let tint = 0.035

    var body: some View {
        let xs = (0...40).map { CGFloat($0) / 40 }
        let g = { (x: CGFloat) -> Double in Double(exp(-pow(x - line, 2) / (2 * sigma * sigma))) }
        ZStack {
            LinearGradient(stops: xs.map { .init(color: bg.opacity(dim * (1 - g($0))), location: $0) },
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: xs.map { .init(color: Color.white.opacity(tint * g($0)), location: $0) },
                           startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The teal dot in the left margin: the reading line. The text moves; the dot stays.
struct ReadingDot: View {
    let line: CGFloat
    let height: CGFloat
    let width: CGFloat
    var color: Color = Theme.accent
    var body: some View {
        let margin = max(Theme.sideMargin, (width - Theme.maxColumn) / 2)
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .shadow(color: color.opacity(0.6), radius: 4)
            .position(x: max(9, margin - 13), y: line * height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A slim vertical slider for the listening speed: drag up = faster. Shows the speed at the top.
struct VerticalSpeedSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(spacing: 8) {
            Text(String(format: "%.2g×", value)).font(Theme.ui(12, .medium)).monospacedDigit().foregroundStyle(Theme.text)
            GeometryReader { g in
                let h = g.size.height, thumb: CGFloat = 22
                let f = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
                let y = (h - thumb) * (1 - f)
                ZStack(alignment: .top) {
                    Capsule().fill(Color.white.opacity(0.14)).frame(width: 4)
                    Capsule().fill(Theme.accent).frame(width: 4, height: max(0, h - y - thumb / 2))
                        .offset(y: y + thumb / 2)
                    Circle().fill(Color.white).frame(width: thumb, height: thumb)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .offset(y: y)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                    let fr = 1 - min(max((d.location.y - thumb / 2) / max(1, h - thumb), 0), 1)
                    let raw = range.lowerBound + Double(fr) * (range.upperBound - range.lowerBound)
                    let v = (raw / step).rounded() * step
                    if abs(v - value) >= step / 2 { Haptics.tick(); value = v }
                })
            }
            Image(systemName: "tortoise.fill").font(.system(size: 11)).foregroundStyle(Theme.dim)
        }
        .padding(.vertical, 12)
        .accessibilityElement()
        .accessibilityLabel("Listening speed")
        .accessibilityValue(String(format: "%.2g times", value))
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
        }
    }
}

struct WordCardRequest: Identifiable {
    let id = UUID()
    let word: String
    let sentence: String?
    let bookId: UUID?
    let scene: Int
    var say: (() -> Void)? = nil          // the narrator saying the word (only where the paragraph is narrated)
}

struct PersonAsk: Identifiable {
    let id = UUID()
    let selected: String
    let people: [StorySoFar.Person]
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


/// A learning word tapped while reading (its list, and where it comes from).
struct RecallAsk: Identifiable {
    let id = UUID()
    let list: String
    let saved: SavedWord?
    let entry: BundleEntry?
}

#if os(macOS)
/// Mac, reading: the window keeps its close / minimise / full-screen buttons, but no "‹ Hello Book" title or back
/// button, and no bar background — the book's own top bar is the only bar.
private struct MacReaderTitleBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: .title).toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .navigationBarBackButtonHidden(true)
        } else {
            content.toolbarBackground(.hidden, for: .windowToolbar).navigationBarBackButtonHidden(true)
        }
    }
}
#endif
