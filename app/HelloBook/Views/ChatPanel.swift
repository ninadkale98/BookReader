import SwiftUI

/// Screens 9–10 logic: tap the mic → listen (sends itself after ~1 s of quiet; 🔒 keeps listening) → transcribe →
/// stream the answer (+ pictures) → keep the chat.
@MainActor
final class ChatController: ObservableObject {
    enum Phase: Equatable { case idle, listening, hearing, answering }

    @Published var messages: [ChatMessage] = []
    @Published var phase: Phase = .idle
    @Published var tool: String?
    @Published var error: String?
    @Published var isOpen = false
    /// 🔒 while listening: no auto-send on a pause — keeps listening (long thoughts) until the reader taps send.
    @Published var locked = false
    @Published private(set) var listeningSince: Date?
    let recorder = Recorder()

    private let model: AppModel
    private let book: Book
    private var sceneN = 1
    private var focusFrom = 1
    /// Where the reader is right now (paragraphs on screen + the line on the reading dot). The panel can stay open
    /// while they read on (Mac: docked), so each question re-reads this instead of using where it was opened.
    var whereNow: (() -> (from: Int, to: Int, line: String?)?)?
    private var openedAt: (Int, Int)?
    @Published private(set) var quote: String?
    private var stream: Task<Void, Never>?
    private var openedByHold = false

    init(model: AppModel, book: Book) { self.model = model; self.book = book }

    // MARK: hands-free (AirPods double press): listen until quiet → answer on screen → done
    /// Called with `resume: true` when nothing was asked (carry on reading), false after an answer (read it first).
    var onHandsFreeDone: ((Bool) -> Void)?
    private var handsFree = false
    private var silence: Timer?

    func askHandsFree() async {
        handsFree = true
        openedByHold = true                                   // nothing said → close quietly
        await startListening()
        guard phase == .listening else { finishHandsFree(); return }
        let start = Date()
        var heard = false
        var quietSince: Date?
        silence = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.phase == .listening else { t.invalidate(); return }
                let level = self.recorder.level
                if level > 0.45 { heard = true; quietSince = nil }
                else if heard { quietSince = quietSince ?? Date() }
                let now = Date()
                if (heard && now.timeIntervalSince(quietSince ?? now) > 1.3)      // finished speaking
                    || (!heard && now.timeIntervalSince(start) > 6)               // said nothing
                    || now.timeIntervalSince(start) > 30 {
                    t.invalidate()
                    self.stopListening()
                }
            }
        }
    }

    private func finishHandsFree(resume: Bool = true) {
        guard handsFree else { return }
        handsFree = false
        silence?.invalidate()
        let done = onHandsFreeDone
        onHandsFreeDone = nil
        done?(resume)
    }

    /// Open on the paragraphs in the focus area (`from…to`), optionally about selected text.
    func open(from: Int, to: Int, quote: String?) async {
        focusFrom = min(from, to)
        sceneN = max(from, to)
        openedAt = whereNow?().map { (min($0.from, $0.to), max($0.from, $0.to)) }   // the screen, not the selection
        self.quote = quote.map { String($0.prefix(2000)) }
        if messages.isEmpty { messages = await model.chatHistory(book: book.id) }
        isOpen = true
    }

    /// ✦ on the page: open the chat straight into listening (same as the mic in the panel).
    func beginVoice(from: Int, to: Int, quote: String?) async {
        await open(from: from, to: to, quote: quote)
        await startVoice()
    }

    /// Tap a mic (✦ on the page, the mic in the panel — every device): listen, and send by itself after ~1 s of quiet
    /// once something was said. 🔒 (`locked`) keeps listening through pauses until send is tapped. Nothing said in
    /// 8 s → back to idle; the window stays open (the reader may want to read or type).
    func startVoice() async {
        openedByHold = false
        locked = false
        await startListening()
        guard phase == .listening else { return }
        listenForPause()
    }

    /// Nothing said for this long → stop listening (UI tests may lengthen it: `-hbQuietSeconds 25`).
    static var nothingSaid: TimeInterval {
        #if DEBUG
        let t = UserDefaults.standard.double(forKey: "hbQuietSeconds")
        if t > 0 { return t }
        #endif
        return 8
    }

    /// The pause detector: the room's noise floor is learned as it goes (a fixed level tuned on one iPhone fails on
    /// another mic), "speaking" = clearly above it, "quiet" = back near it.
    private func listenForPause() {
        silence?.invalidate()
        let start = Date()
        var heard = false
        var quietSince: Date?
        var floor: Float = -1
        silence = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.phase == .listening else { t.invalidate(); return }
                let lv = self.recorder.level
                floor = floor < 0 ? lv : (lv < floor + 0.06 ? floor * 0.9 + lv * 0.1 : floor)
                let talking = max(0.42, floor + 0.18), quiet = max(0.30, floor + 0.08)
                let now = Date()
                if lv > talking { heard = true; quietSince = nil }
                else if heard && lv < quiet { quietSince = quietSince ?? now }
                else if lv >= quiet { quietSince = nil }
                if now.timeIntervalSince(start) > 110 { t.invalidate(); self.stopListening(); return }  // recorder cap 115 s
                guard !self.locked else { return }
                if heard, let q = quietSince, now.timeIntervalSince(q) > 1.0 { t.invalidate(); self.stopListening() }
                else if !heard && now.timeIntervalSince(start) > Self.nothingSaid { t.invalidate(); self.cancelRecording() }
            }
        }
    }

    func cancelRecording() {
        silence?.invalidate()
        if phase == .listening { _ = recorder.stop() }
        phase = .idle
        locked = false
        listeningSince = nil
        if openedByHold { close() }
    }

    func startListening() async {
        error = nil
        guard await Recorder.requestPermission() else { error = "Microphone access is off — allow it in Settings."; return }
        if recorder.start() { phase = .listening; listeningSince = Date() } else { error = "Couldn’t start the microphone." }
    }

    func stopListening() {
        guard phase == .listening else { return }
        silence?.invalidate()
        locked = false
        listeningSince = nil
        guard let audio = recorder.stop() else {          // nothing said → close quietly (if the hold opened us)
            phase = .idle
            if openedByHold { close() }
            return
        }
        phase = .hearing
        Task {
            do {
                let text = try await model.api.transcribe(audio, bookId: book.id).trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { phase = .idle; if openedByHold { close() }; return }
                send(text)
            } catch {
                phase = .idle
                self.error = AppModel.friendly(error)
                finishHandsFree()
            }
        }
    }

    private var pendingId = UUID()

    func send(_ text: String, simpler: Bool = false, answerLanguage: String? = nil, talk spoken: Bool = false) {
        openedByHold = false
        error = nil
        if let now = whereNow?(), let was = openedAt, (min(now.from, now.to), max(now.from, now.to)) != was {
            // read on since the panel opened: ask about what's on screen now (the old line/selection is stale)
            focusFrom = min(now.from, now.to)
            sceneN = max(now.from, now.to)
            openedAt = (focusFrom, sceneN)                                   // later questions: same until they scroll
            quote = now.line.map { String($0.prefix(2000)) }
        }
        let q = simpler ? nil : quote
        quote = nil
        messages.append(ChatMessage(id: UUID(), role: "user", content: simpler ? "Explain simpler" : text,
                                    sceneN: sceneN, quote: q, images: nil, createdAt: Date()))
        let answerId = UUID()
        pendingId = answerId
        messages.append(ChatMessage(id: answerId, role: "assistant", content: "", sceneN: sceneN, quote: nil,
                                    images: nil, createdAt: Date()))
        phase = .answering
        tool = nil
        let req = API.ChatRequest(message: simpler ? "Explain simpler" : text, book_id: book.id.uuidString.lowercased(),
                                  focus_from: max(1, min(focusFrom, sceneN - 1)), focus_to: sceneN, quote: q,
                                  simpler: simpler, answer_language: answerLanguage, talk: spoken)
        var spokenUpTo = 0                                  // Talk mode: characters already sent to the voice
        if spoken { talk.expectAnswer() }
        stream = Task {
            for await ev in model.api.chat(req) {
                guard let i = messages.firstIndex(where: { $0.id == answerId }) else { break }
                switch ev {
                case .delta(let t):
                    messages[i].content += t; tool = nil
                    if spoken { spokenUpTo = speakSentences(messages[i].content, from: spokenUpTo, final: false) }
                case .tool(let label): tool = label
                case .image(let p): messages[i].images = (messages[i].images ?? []) + [ChatImage(path: p)]
                case .done(let full): if !full.isEmpty { messages[i].content = full }
                case .failed(let m): error = m; if messages[i].content.isEmpty { messages.remove(at: i) }
                }
            }
            tool = nil
            phase = .idle
            finishHandsFree(resume: false)             // the answer is on screen; press play to carry on
            if spoken, !Task.isCancelled, let a = messages.first(where: { $0.id == answerId }) {
                _ = speakSentences(a.content, from: spokenUpTo, final: true)
                talk.answerDone()
            }
        }
    }

    // MARK: - Talk mode (voice conversation)
    @Published private(set) var talkMode = false
    let talk = TalkEngine()
    /// Called when Talk mode ends (the reading screen resumes narration if it was playing).
    var onTalkEnded: (() -> Void)?

    func startTalk() async {
        guard !talkMode else { return }
        error = nil
        guard await TalkEngine.requestPermissions() else {
            error = "Talk needs the microphone and speech recognition — allow them in Settings."; return
        }
        if phase == .listening { _ = recorder.stop(); phase = .idle; locked = false }
        talk.token = { [model] in try await model.accessToken() }
        talk.onTurn = { [weak self] wav in self?.talkTurn(wav) }
        talk.onInterrupt = { [weak self] in self?.stream?.cancel(); self?.phase = .idle }
        do { try talk.start() } catch {
            #if DEBUG
            talkLog("start failed: \(error)")
            #endif
            self.error = "Couldn’t start Talk mode."; return
        }
        talkMode = true
        isOpen = true
    }

    func endTalk() {
        guard talkMode else { return }
        talk.stop()
        stream?.cancel()
        phase = .idle
        talkMode = false
        let f = onTalkEnded
        onTalkEnded = nil
        f?()
    }

    /// The reader paused after speaking: transcribe (DeepSeek), ask with a spoken-style answer.
    private func talkTurn(_ wav: Data) {
        phase = .hearing
        Task {
            let raw = (try? await model.api.transcribe(wav, bookId: book.id)) ?? ""
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard talkMode else { return }
            if text.isEmpty { phase = .idle; talk.listen(); return }
            send(text, talk: true)
        }
    }

    /// Hand finished sentences of the streaming answer to the voice; returns how far has been spoken.
    private func speakSentences(_ text: String, from: Int, final: Bool) -> Int {
        let ns = text as NSString
        guard from < ns.length else { return from }
        let rest = ns.substring(from: from)
        var end = 0
        if final { end = (rest as NSString).length }
        else if let re = try? NSRegularExpression(pattern: #"[.!?…]["”’')]*\s"#) {
            let ms = re.matches(in: rest, range: NSRange(location: 0, length: (rest as NSString).length))
            if let last = ms.last { end = NSMaxRange(last.range) }
        }
        guard end > 0 else { return from }
        let chunk = (rest as NSString).substring(to: end)
        if let re = try? NSRegularExpression(pattern: #"[^.!?…]+[.!?…]*["”’')]*"#) {
            for m in re.matches(in: chunk, range: NSRange(location: 0, length: (chunk as NSString).length)) {
                talk.say((chunk as NSString).substring(with: m.range))
            }
        } else { talk.say(chunk) }
        return from + end
    }

    func close() {
        endTalk()
        defer { finishHandsFree() }
        if phase == .listening { _ = recorder.stop() }
        stream?.cancel()
        phase = .idle
        tool = nil
        isOpen = false
    }

    var lastAnswerId: UUID? { messages.last(where: { $0.role == "assistant" && !$0.content.isEmpty })?.id }
}

/// Slides up over the page (an overlay, not a modal, so the held finger keeps being tracked).
struct ChatPanel: View {
    @ObservedObject var chat: ChatController
    @ObservedObject var recorder: Recorder
    let content: BookContent
    /// Mac (wide window): the chat sits beside the text like a side panel (VS Code style), not over it.
    var docked = false
    @EnvironmentObject var model: AppModel
    @State private var draft = ""
    @State private var drag: CGFloat = 0
    @FocusState private var typing: Bool
    @State private var keyboard: CGFloat = 0           // iPhone/iPad: how much of the panel the keyboard covers
    @State private var panelBottom: CGFloat = 0        // the panel's bottom edge, in screen points

    var body: some View {
        if docked { dockedBody } else { sheetBody }
    }

    /// The panel's own content (header · messages · input) — the same docked or as a sheet.
    private var panelContent: some View {
        VStack(spacing: 0) {
            if !docked { Capsule().fill(Theme.dim).frame(width: 40, height: 5).padding(.top, 8) }
            header.padding(.top, docked ? 10 : 0)
            messagesList
            if let e = chat.error {
                Text(e).font(Theme.ui(14)).foregroundStyle(Color(hex: 0xE08A7B)).padding(.horizontal, 20).padding(.bottom, 6)
            }
            inputBar
        }
    }

    private var dockedBody: some View {
        panelContent
            .frame(maxHeight: .infinity)
            .background(Theme.sheet)
            .overlay(alignment: .leading) { Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1) }
            .accessibilityIdentifier("chatDocked")
    }

    private var sheetBody: some View {
        GeometryReader { g in
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.45).ignoresSafeArea()
                    .onTapGesture { if chat.phase != .listening { chat.close() } }
                panelContent
                .padding(.bottom, keyboard)                    // the reader screen ignores the keyboard: lift the bar ourselves
                .frame(maxWidth: 760)
                .frame(height: g.size.height * 0.86 + g.safeAreaInsets.bottom)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { panelBottom = $0 }
                .background(Theme.sheet, in: UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24))
                .offset(y: max(0, drag))
                .gesture(DragGesture().onChanged { drag = $0.translation.height }.onEnded { v in
                    if v.translation.height > 120 { chat.close() }
                    drag = 0
                })
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .transition(.move(edge: .bottom))
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { n in
            guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let screen = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.screen }).first
            else { return }
            // only the part of the panel the keyboard really covers (no gap above the keyboard)
            let bottom = panelBottom > 0 ? min(panelBottom, screen.bounds.height) : screen.bounds.height
            withAnimation(.easeOut(duration: 0.25)) { keyboard = max(0, bottom - end.minY) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.25)) { keyboard = 0 }
        }
        #endif
    }

    private var header: some View {
        HStack(spacing: 10) {
            CloseButton { chat.close() }
            headerText.frame(maxWidth: .infinity)
            if !chat.talkMode {
                Button { Task { await chat.startTalk() } } label: {
                    Label("Talk", systemImage: "headphones").font(Theme.ui(13, .medium)).foregroundStyle(Theme.accent)
                        .padding(.horizontal, 12).frame(height: 32).glass(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Talk with the AI by voice; it answers out loud")
            } else {
                Color.clear.frame(width: 34, height: 32)          // keeps the title centred
            }
        }
        .padding(.horizontal, 16)
    }

    private var headerText: some View {
        VStack(spacing: 2) {
            Text(chat.talkMode ? "Talk" : "Ask about this book").font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
            Text(chat.talkMode ? "Pause when you finish · talk any time to interrupt"
             : chat.phase == .listening ? (chat.locked ? "Locked — keep talking, tap ↑ when you’re done" : "Listening… pause to send")
             : "Knows this book and your past chats")
                .font(Theme.ui(13)).foregroundStyle(chat.phase == .listening ? Theme.accent : Theme.dim)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 10)
    }

    private var messagesList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(chat.messages.enumerated()), id: \.element.id) { i, m in
                        if let label = groupLabel(i) {
                            Text(label).font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.dim)
                                .frame(maxWidth: .infinity).padding(.top, 6)
                        }
                        if m.role == "user" { userBubble(m) } else { answer(m) }
                    }
                    if chat.phase == .listening || chat.phase == .hearing { listeningBubble }
                    if let t = chat.tool {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(t) }
                            .font(Theme.ui(13)).foregroundStyle(Theme.dim)
                    }
                    Color.clear.frame(height: 4).id("bottom")
                }
                .padding(.horizontal, 18).padding(.bottom, 8)
            }
            .onChange(of: chat.messages) { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: chat.phase) { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func userBubble(_ m: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let q = m.quote, !q.isEmpty {
                Text("“\(q)”").font(Theme.ui(13)).italic().foregroundStyle(Theme.onAccent.opacity(0.7)).lineLimit(3)
            }
            Text(m.content).font(Theme.ui(16, .medium)).foregroundStyle(Theme.onAccent)
        }
        .padding(12)
        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 18))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
    }

    /// **bold** / *italic* in answers; paragraphs and "•" lines kept as written.
    static func rich(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }

    private func answer(_ m: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if m.content.isEmpty && chat.phase == .answering {
                ProgressView().tint(Theme.secondary)
            } else {
                Text(Self.rich(m.content)).font(Theme.ui(16)).foregroundStyle(Theme.text).lineSpacing(3)
                    .textSelection(.enabled)
            }
            ForEach(m.images ?? [], id: \.path) { img in ChatPicture(path: img.path) }
            if m.id == chat.lastAnswerId && chat.phase == .idle {
                Button { chat.send("", simpler: true) } label: {
                    Label("Explain simpler", systemImage: "sparkles").font(Theme.ui(14, .medium))
                        .padding(.horizontal, 14).frame(height: 36)
                        .foregroundStyle(Theme.text).glass(Capsule())
                }.buttonStyle(.plain)
            }
        }
        .padding(.trailing, 24)
    }

    private var listeningBubble: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let q = pendingQuote { Text("“\(q)”").font(Theme.ui(13)).italic().foregroundStyle(Theme.secondary).lineLimit(2) }
            HStack(spacing: 10) {
                if chat.phase == .hearing { ProgressView().controlSize(.small); Text("…").foregroundStyle(Theme.secondary) }
                else {
                    Wave(level: CGFloat(recorder.level))
                    Text(chat.locked ? "Locked — keep talking, tap ↑ when done" : "Listening… pause to send").foregroundStyle(Theme.secondary)
                }
            }.font(Theme.ui(15))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.accent.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
        .padding(.leading, 40)
    }

    private var pendingQuote: String? { chat.quote }

    @ViewBuilder private var inputBar: some View {
        if chat.talkMode { TalkBar(chat: chat, talk: chat.talk) }
        else if chat.phase == .listening { listeningBar } else { typingBar }
    }

    /// Listening: ✕ cancel · timer + wave · 🔒 keep listening (no auto-send) · ↑ send now.
    private var listeningBar: some View {
        HStack(spacing: 12) {
            Button { chat.cancelRecording() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 44, height: 44).glass(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel("Cancel")
            HStack(spacing: 8) {
                Circle().fill(Color(hex: 0xE0675A)).frame(width: 8, height: 8)
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    let secs = Int(t.date.timeIntervalSince(chat.listeningSince ?? t.date))
                    Text(String(format: "%d:%02d", secs / 60, secs % 60)).monospacedDigit()
                }
                Wave(level: CGFloat(recorder.level))
            }
            .font(Theme.ui(15, .medium)).foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity)
            Button { Haptics.tick(); chat.locked.toggle() } label: {
                Image(systemName: chat.locked ? "lock.fill" : "lock.open").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(chat.locked ? Theme.onAccent : Theme.text)
                    .frame(width: 44, height: 44).glass(Circle(), tint: chat.locked ? Theme.accent : nil)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(chat.locked ? "Unlock" : "Lock")
            .accessibilityHint("Keep listening through pauses — for something long")
            Button { Haptics.tick(); chat.stopListening() } label: {
                Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.onAccent)
                    .frame(width: 48, height: 48).glass(Circle(), tint: Theme.accent)
            }
            .buttonStyle(.plain).accessibilityLabel("Send")
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 28)
    }

    private var typingBar: some View {
        HStack(spacing: 10) {
            TextField("Ask a question", text: $draft, axis: .vertical)
                .font(Theme.ui(16)).lineLimit(1...4).focused($typing)
                .accessibilityIdentifier("askField")
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Theme.input, in: RoundedRectangle(cornerRadius: 20))
                .onSubmit(sendDraft)
            if !draft.trimmingCharacters(in: .whitespaces).isEmpty {
                Button(action: sendDraft) {
                    Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.onAccent)
                        .frame(width: 46, height: 46).glass(Circle(), tint: Theme.accent)
                }.buttonStyle(.plain).accessibilityLabel("Send")
            } else {
                // tap to talk: it sends itself when you pause (🔒 to keep going)
                Button { typing = false; Task { await chat.startVoice() } } label: {
                    Image(systemName: "mic.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.text)
                        .frame(width: 48, height: 48).glass(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Speak")
                .accessibilityHint("Listens and sends when you pause")
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, typing ? 10 : 28)
        .disabled(chat.phase == .answering || chat.phase == .hearing)
    }

    private func sendDraft() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        draft = ""; typing = false
        chat.send(t)
    }

    /// "TODAY · CHAPTER 40" when the day or chapter changes.
    private func groupLabel(_ i: Int) -> String? {
        let m = chat.messages[i]
        guard m.role == "user" else { return nil }
        let prev = chat.messages[..<i].last { $0.role == "user" }
        let cal = Calendar.current
        let ch = m.sceneN.flatMap { content.chapterNumber(for: $0) }
        if let p = prev, cal.isDate(p.createdAt, inSameDayAs: m.createdAt),
           p.sceneN.flatMap({ content.chapterNumber(for: $0) }) == ch { return nil }
        let day = cal.isDateInToday(m.createdAt) ? "TODAY" : cal.isDateInYesterday(m.createdAt) ? "YESTERDAY"
            : m.createdAt.formatted(.dateTime.day().month(.abbreviated)).uppercased()
        return ch.map { "\(day) · CHAPTER \($0)" } ?? day
    }
}

struct ChatPicture: View {
    @EnvironmentObject var model: AppModel
    let path: String
    @State private var url: URL?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(Theme.card)
            if let url {
                AsyncImage(url: url) { img in img.resizable().scaledToFit() } placeholder: { ProgressView() }
            } else { ProgressView() }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 420)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .task(id: path) { url = await model.coverURL(path) }
    }
}

/// Small live sound wave while listening.
struct Wave: View {
    let level: CGFloat
    @State private var phase = 0.0
    var body: some View {
        TimelineView(.animation) { t in
            let time = t.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<5) { i in
                    let h = 6 + 18 * max(0.15, level) * CGFloat(abs(sin(time * 6 + Double(i) * 0.9)))
                    Capsule().fill(Theme.accent).frame(width: 3, height: h)
                }
            }.frame(height: 26)
        }
    }
}


// MARK: - Talk mode bar: the orb shows whose turn it is · pause · end
struct TalkBar: View {
    @ObservedObject var chat: ChatController
    @ObservedObject var talk: TalkEngine

    var body: some View {
        HStack(spacing: 18) {
            Button { talk.togglePause() } label: {
                Image(systemName: talk.state == .paused ? "mic.slash.fill" : "pause.fill")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 46, height: 46).glass(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(talk.state == .paused ? "Resume listening" : "Pause")
            VStack(spacing: 8) {
                Orb(state: talk.state, level: CGFloat(talk.level))
                    .frame(width: 92, height: 92)
                    .onTapGesture { if talk.state == .speaking { talk.stopSpeaking(); talk.listen() } }
                Text(status).font(Theme.ui(13, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            Button { chat.endTalk() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 46, height: 46).glass(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("End Talk")
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 26)
    }

    private var status: String {
        switch talk.state {
        case .listening: return chat.phase == .hearing ? "Got it…" : (talk.heard.isEmpty ? "Listening…" : "“\(talk.heard.suffix(40))”")
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking — talk to interrupt"
        case .paused: return "Paused"
        case .off: return ""
        }
    }
}

/// Soft orb: ripples with your voice (listening), breathes (thinking), glows teal (speaking).
struct Orb: View {
    let state: TalkEngine.State
    let level: CGFloat
    var body: some View {
        TimelineView(.animation) { t in
            let time = t.date.timeIntervalSinceReferenceDate
            let breathe = 0.5 + 0.5 * sin(time * (state == .thinking ? 3 : 1.2))
            let scale: CGFloat = {
                switch state {
                case .listening: return 0.82 + 0.25 * max(0, level - 0.35) / 0.65
                case .thinking: return 0.86 + 0.06 * breathe
                case .speaking: return 0.9 + 0.08 * CGFloat(abs(sin(time * 5)))
                default: return 0.8
                }
            }()
            ZStack {
                Circle().fill(Theme.accent.opacity(state == .paused ? 0.08 : 0.16 + 0.1 * breathe)).scaleEffect(scale * 1.25)
                Circle().fill(RadialGradient(colors: [Theme.accent.opacity(state == .paused ? 0.3 : 0.95), Color(hex: 0x3E8F87)],
                                             center: .topLeading, startRadius: 2, endRadius: 70))
                    .scaleEffect(scale)
                Image(systemName: state == .speaking ? "waveform" : state == .thinking ? "ellipsis" : "mic.fill")
                    .font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.onAccent)
            }
        }
        .accessibilityHidden(true)
    }
}
