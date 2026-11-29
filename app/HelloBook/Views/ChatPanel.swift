import SwiftUI

/// Screens 9–10 logic: listen while held → transcribe → stream the answer (+ pictures) → keep the chat.
@MainActor
final class ChatController: ObservableObject {
    enum Phase: Equatable { case idle, listening, hearing, answering }

    @Published var messages: [ChatMessage] = []
    @Published var phase: Phase = .idle
    @Published var tool: String?
    @Published var error: String?
    @Published var isOpen = false
    let recorder = Recorder()

    private let model: AppModel
    private let book: Book
    private var sceneN = 1
    @Published private(set) var quote: String?
    private var stream: Task<Void, Never>?
    private var openedByHold = false

    init(model: AppModel, book: Book) { self.model = model; self.book = book }

    func open(scene: Int, quote: String?) async {
        sceneN = scene
        self.quote = quote.map { String($0.prefix(220)) }
        if messages.isEmpty { messages = await model.chatHistory(book: book.id) }
        isOpen = true
    }

    /// Hold on the page: open straight into listening (mic only while the finger is down).
    func holdBegan(scene: Int, sentence: String) {
        openedByHold = true
        Task {
            await open(scene: scene, quote: sentence)
            await startListening()
        }
    }

    func startListening() async {
        error = nil
        guard await Recorder.requestPermission() else { error = "Microphone access is off — allow it in Settings."; return }
        if recorder.start() { phase = .listening } else { error = "Couldn’t start the microphone." }
    }

    func stopListening() {
        guard phase == .listening else { return }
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
            }
        }
    }

    private var pendingId = UUID()

    func send(_ text: String, simpler: Bool = false) {
        openedByHold = false
        error = nil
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
                                  focus_from: max(1, sceneN - 1), focus_to: sceneN, quote: q, simpler: simpler)
        stream = Task {
            for await ev in model.api.chat(req) {
                guard let i = messages.firstIndex(where: { $0.id == answerId }) else { break }
                switch ev {
                case .delta(let t): messages[i].content += t; tool = nil
                case .tool(let label): tool = label
                case .image(let p): messages[i].images = (messages[i].images ?? []) + [ChatImage(path: p)]
                case .done(let full): if !full.isEmpty { messages[i].content = full }
                case .failed(let m): error = m; if messages[i].content.isEmpty { messages.remove(at: i) }
                }
            }
            tool = nil
            phase = .idle
        }
    }

    func close() {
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
    @EnvironmentObject var model: AppModel
    @State private var draft = ""
    @State private var drag: CGFloat = 0
    @FocusState private var typing: Bool

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.45).ignoresSafeArea()
                    .onTapGesture { if chat.phase != .listening { chat.close() } }
                VStack(spacing: 0) {
                    Capsule().fill(Theme.dim).frame(width: 40, height: 5).padding(.top, 8)
                    header
                    messagesList
                    if let e = chat.error {
                        Text(e).font(Theme.ui(14)).foregroundStyle(Color(hex: 0xE08A7B)).padding(.horizontal, 20).padding(.bottom, 6)
                    }
                    inputBar
                }
                .frame(maxWidth: 760)
                .frame(height: g.size.height * 0.86 + g.safeAreaInsets.bottom)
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
    }

    private var header: some View {
        VStack(spacing: 2) {
            Text("Ask about this book").font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
            Text(chat.phase == .listening ? "Listening…" : "Knows this book and your past chats")
                .font(Theme.ui(13)).foregroundStyle(chat.phase == .listening ? Theme.accent : Theme.dim)
        }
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
                Text("“\(q)”").font(Theme.ui(13)).italic().foregroundStyle(Theme.onAccent.opacity(0.7)).lineLimit(2)
            }
            Text(m.content).font(Theme.ui(16, .medium)).foregroundStyle(Theme.onAccent)
        }
        .padding(12)
        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 18))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
    }

    private func answer(_ m: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if m.content.isEmpty && chat.phase == .answering {
                ProgressView().tint(Theme.secondary)
            } else {
                Text(m.content).font(Theme.ui(16)).foregroundStyle(Theme.text).textSelection(.enabled)
            }
            ForEach(m.images ?? [], id: \.path) { img in ChatPicture(path: img.path) }
            if m.id == chat.lastAnswerId && chat.phase == .idle {
                Button { chat.send("", simpler: true) } label: {
                    Label("Explain simpler", systemImage: "sparkles").font(Theme.ui(14, .medium))
                        .padding(.horizontal, 14).frame(height: 36)
                        .foregroundStyle(Theme.text).background(Theme.input, in: Capsule())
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
                else { Wave(level: CGFloat(recorder.level)); Text("Listening… let go to send").foregroundStyle(Theme.secondary) }
            }.font(Theme.ui(15))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.accent.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
        .padding(.leading, 40)
    }

    private var pendingQuote: String? { chat.quote }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("Ask a question", text: $draft, axis: .vertical)
                .font(Theme.ui(16)).lineLimit(1...4).focused($typing)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Theme.input, in: RoundedRectangle(cornerRadius: 20))
                .onSubmit(sendDraft)
            if !draft.trimmingCharacters(in: .whitespaces).isEmpty {
                Button(action: sendDraft) {
                    Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.onAccent)
                        .frame(width: 44, height: 44).background(Theme.accent, in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("Send")
            } else {
                // hold-to-talk: only this button records inside the chat
                Image(systemName: chat.phase == .listening ? "waveform" : "mic.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(chat.phase == .listening ? Theme.onAccent : Theme.text)
                    .frame(width: 48, height: 48)
                    .background(chat.phase == .listening ? Theme.accent : Theme.input, in: Circle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in if chat.phase == .idle { Haptics.tick(); Task { await chat.startListening() } } }
                        .onEnded { _ in chat.stopListening() })
                    .accessibilityLabel("Hold to talk")
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 28)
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
