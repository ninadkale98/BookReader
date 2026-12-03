import SwiftUI

/// Talk with Vincent about words (docs/WORDS.md §4): one word (from the word page) or a whole list (feed button).
/// Same voice engine as Talk mode (pause to send, talk over him to interrupt). At the end, the words the reader
/// used well count toward Known.
@MainActor
final class WordTalk: ObservableObject {
    struct Line: Identifiable { let id = UUID(); let role: String; var text: String }
    enum Phase { case idle, hearing, answering, summing, done }

    let mode: String                    // "word" | "list"
    let words: [API.TalkWord]
    let situation: String?
    let talk = TalkEngine()
    @Published var lines: [Line] = []
    @Published var phase: Phase = .idle
    @Published var error: String?
    @Published var used: [String] = []
    @Published var note: String?

    private var stream: Task<Void, Never>?
    private weak var model: AppModel?
    /// Another conversation (Discuss: Vincent on a book topic) — its own stream, no word summary at the end.
    private var source: ((API, [API.TalkLine], String?) -> AsyncStream<ChatEvent>)?

    init(mode: String, words: [API.TalkWord], situation: String?) {
        self.mode = mode; self.words = words; self.situation = situation
    }

    init(source: @escaping (API, [API.TalkLine], String?) -> AsyncStream<ChatEvent>) {
        self.mode = "custom"; self.words = []; self.situation = nil; self.source = source
    }

    func start(_ model: AppModel) async {
        self.model = model
        guard await TalkEngine.requestPermissions() else {
            error = "Talking needs the microphone and speech recognition — allow them in Settings."; return
        }
        talk.token = { [model] in try await model.accessToken() }
        talk.onTurn = { [weak self] wav in self?.turn(wav) }
        talk.onInterrupt = { [weak self] in self?.stream?.cancel(); self?.phase = .idle }
        do { try talk.start() } catch { self.error = "Couldn’t start talking."; return }
        send(nil)                                           // Vincent opens
    }

    private func turn(_ wav: Data) {
        phase = .hearing
        Task {
            let text = ((try? await model?.api.transcribe(wav, bookId: nil)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard phase != .done else { return }
            if text.isEmpty { phase = .idle; talk.listen(); return }
            send(text)
        }
    }

    func send(_ text: String?) {
        guard let model else { return }
        let history = lines.map { API.TalkLine(role: $0.role, text: $0.text) }
        if let text { lines.append(Line(role: "user", text: text)) }
        lines.append(Line(role: "assistant", text: ""))
        let i = lines.count - 1
        phase = .answering
        talk.expectAnswer()
        var spoken = 0
        let req = API.WordTalkRequest(mode: mode, words: words, situation: situation, history: history, message: text)
        let events = source.map { $0(model.api, history, text) } ?? model.api.wordTalk(req)
        stream = Task {
            for await ev in events {
                guard i < lines.count else { break }
                switch ev {
                case .delta(let t): lines[i].text += t; spoken = speak(lines[i].text, from: spoken, final: false)
                case .done(let full): if !full.isEmpty { lines[i].text = full }
                case .failed(let m): error = m
                default: break
                }
            }
            if !Task.isCancelled, i < lines.count {
                _ = speak(lines[i].text, from: spoken, final: true)
                talk.answerDone()
            }
            if phase == .answering { phase = .idle }
        }
    }

    /// Hand finished sentences of the streaming answer to the voice; returns how far has been spoken.
    private func speak(_ text: String, from: Int, final: Bool) -> Int {
        let ns = text as NSString
        guard from < ns.length else { return from }
        let rest = ns.substring(from: from)
        var end = 0
        if final { end = (rest as NSString).length }
        else if let re = try? NSRegularExpression(pattern: #"[.!?…]["”’')]*\s"#),
                let last = re.matches(in: rest, range: NSRange(location: 0, length: (rest as NSString).length)).last {
            end = NSMaxRange(last.range)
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

    /// End: stop the voice, ask which words the reader used well; those count toward Known.
    func end(record: @escaping (String) -> Void) {
        talk.stop()
        stream?.cancel()
        let transcript = lines.filter { !$0.text.isEmpty }.map { API.TalkLine(role: $0.role, text: $0.text) }
        guard source == nil else { phase = .done; return }          // a discussion: nothing to score
        guard let model, transcript.contains(where: { $0.role == "user" }) else { phase = .done; return }
        phase = .summing
        Task {
            if let s = try? await model.api.wordTalkSummary(words: words, transcript: transcript) {
                used = s.usedWell
                note = s.note
                s.usedWell.forEach(record)
            }
            phase = .done
        }
    }
}

struct WordTalkView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: WordTalk
    let title: String
    let record: (String) -> Void

    init(title: String, mode: String, words: [API.TalkWord], situation: String?, record: @escaping (String) -> Void) {
        self.title = title
        self.record = record
        _session = StateObject(wrappedValue: WordTalk(mode: mode, words: words, situation: situation))
    }

    /// Talk with Vincent about a Discuss topic. `finished` gets the spoken lines when the talk ends.
    init(title: String, source: @escaping (API, [API.TalkLine], String?) -> AsyncStream<ChatEvent>,
         finished: @escaping ([WordTalk.Line]) -> Void) {
        self.title = title
        self.record = { _ in }
        self.finished = finished
        _session = StateObject(wrappedValue: WordTalk(source: source))
    }
    var finished: (([WordTalk.Line]) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                Text(title).font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
                Text("Pause when you finish · talk any time to interrupt").font(Theme.ui(13)).foregroundStyle(Theme.dim)
            }
            .padding(.top, 22).padding(.bottom, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(session.lines.filter { !$0.text.isEmpty }) { l in bubble(l).id(l.id) }
                        if let e = session.error { Text(e).font(Theme.ui(14)).foregroundStyle(Color(hex: 0xE08A7B)) }
                        if session.phase == .summing || (session.phase == .done && (!session.used.isEmpty || session.note != nil)) { summary }
                    }
                    .padding(20)
                }
                .onChange(of: session.lines.last?.text) { _, _ in
                    if let id = session.lines.last?.id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
            controls
        }
        .frame(maxWidth: 640).frame(maxWidth: .infinity)
        .background(Theme.sheet)
        .task {
            await session.start(model)
            #if DEBUG
            if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-hbTalkSay"), i + 1 < ProcessInfo.processInfo.arguments.count {
                for _ in 0..<40 where session.phase != .idle || session.lines.isEmpty { try? await Task.sleep(for: .seconds(0.5)) }
                session.send(ProcessInfo.processInfo.arguments[i + 1])
            }
            #endif
        }
        .onDisappear { if session.phase != .done { session.talk.stop() } }
    }

    private func bubble(_ l: WordTalk.Line) -> some View {
        let me = l.role == "user"
        return HStack {
            if me { Spacer(minLength: 40) }
            Text(l.text).font(Theme.ui(16)).foregroundStyle(me ? Theme.onAccent : Theme.text)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(me ? Theme.accent : Theme.card, in: RoundedRectangle(cornerRadius: 16))
            if !me { Spacer(minLength: 40) }
        }
    }

    @ViewBuilder private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.phase == .summing {
                HStack(spacing: 8) { ProgressView().tint(Theme.secondary); Text("Looking at how you did…") }
                    .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
            } else {
                if !session.used.isEmpty {
                    Text("You used " + session.used.map { "“\($0)”" }.joined(separator: ", ") + " 👍")
                        .font(Theme.ui(17, .medium)).foregroundStyle(Theme.accent)
                }
                if let n = session.note, !n.isEmpty { Text(n).font(Theme.ui(15)).foregroundStyle(Theme.text) }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var controls: some View {
        if session.phase == .done {
            Button("Done") { finished?(session.lines.filter { !$0.text.isEmpty }); dismiss() }
                .buttonStyle(PillButton()).padding(.bottom, 26).padding(.top, 10)
        } else {
            WordTalkBar(session: session, talk: session.talk) { session.end(record: record) }
        }
    }
}

private struct WordTalkBar: View {
    @ObservedObject var session: WordTalk
    @ObservedObject var talk: TalkEngine
    let end: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            Button { talk.togglePause() } label: {
                Image(systemName: talk.state == .paused ? "mic.slash.fill" : "pause.fill")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 46, height: 46).glass(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(talk.state == .paused ? "Resume listening" : "Pause")
            VStack(spacing: 8) {
                Orb(state: talk.state, level: CGFloat(talk.level)).frame(width: 92, height: 92)
                    .onTapGesture { if talk.state == .speaking { talk.stopSpeaking(); talk.listen() } }
                Text(status).font(Theme.ui(13, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            Button(action: end) {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(width: 46, height: 46).glass(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel("End talk")
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 26)
    }

    private var status: String {
        switch talk.state {
        case .listening: return session.phase == .hearing ? "Got it…" : (talk.heard.isEmpty ? "Listening…" : "“\(talk.heard.suffix(40))”")
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking — talk to interrupt"
        case .paused: return "Paused"
        case .off: return ""
        }
    }
}
