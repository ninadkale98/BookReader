import AVFoundation
import Combine
import SwiftUI

/// Screen 5 — only the text. Tap a word · double-tap = Settings · hold = ask (milestone 2).
struct ReaderScreen: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let book: Book

    @State private var content: BookContent?
    @State private var loadError: String?
    @State private var showSettings = false
    @State private var showContents = false
    @State private var showGestures = false
    @State private var jumpTo: Int?
    @State private var word: (help: WordHelp, rect: CGRect)?
    @StateObject private var chatHolder = ChatHolder()
    @State private var wordRange: NSRange?
    @State private var hideWordTask: Task<Void, Never>?
    @State private var lastPos: ReadingPosition?
    private let speech = AVSpeechSynthesizer()

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if let content {
                ReaderView(content: content, textSize: model.textSize, start: model.positions[book.id],
                           jumpTo: $jumpTo, highlight: wordRange, events: events(content))
                    .ignoresSafeArea(edges: .bottom)
                edgeFades
                if let w = word {
                    GeometryReader { g in
                        WordBubble(help: w.help)
                            .fixedSize()
                            .position(x: min(max(w.rect.midX, 120), g.size.width - 120),
                                      y: w.rect.minY > 90 ? w.rect.minY - 40 : w.rect.maxY + 44)
                    }
                }
                if let chat = chatHolder.chat, chat.isOpen {
                    ChatPanel(chat: chat, recorder: chat.recorder, content: content).zIndex(2)
                }
            } else if let loadError {
                VStack(spacing: 16) {
                    Text(loadError).font(Theme.ui(16)).foregroundStyle(Theme.secondary)
                    Button("Try again") { Task { await load() } }.buttonStyle(PillButton())
                }
            } else {
                ProgressView().tint(Theme.secondary)
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(false)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        .task { Pronunciation.shared.warmUp(); await load() }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(book: book, content: content, position: lastPos ?? model.positions[book.id],
                          contents: { showSettings = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showContents = true } },
                          gestures: { showSettings = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showGestures = true } },
                          shelf: { showSettings = false; dismiss() })
                .environmentObject(model)
                .presentationDetents([.medium])
                .presentationBackground(Theme.sheet)
        }
        .sheet(isPresented: $showContents) {
            if let content {
                ContentsSheet(book: book, content: content, current: (lastPos ?? model.positions[book.id])?.sceneN ?? 1) { n in
                    showContents = false; jumpTo = n
                }
                .presentationDetents([.large])
                .presentationBackground(Theme.sheet)
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showGestures) { GesturesView { showGestures = false; markGesturesSeen() } }
        #else
        .sheet(isPresented: $showGestures) { GesturesView { showGestures = false; markGesturesSeen() }.frame(minWidth: 460, minHeight: 560) }
        #endif
    }

    private func debugStart() {
        #if DEBUG
        print("HB reader start position: \(String(describing: model.positions[book.id]?.sceneN))")
        #endif
    }

    private func load() async {
        loadError = nil
        do {
            content = try await BookLoader.load(book, using: model.supabase)
            if !model.gesturesSeen && !ProcessInfo.processInfo.arguments.contains("-hbNoGestures") { showGestures = true }
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-hbSettings") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { showSettings = true } }
            if args.contains("-hbContents") { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { showContents = true } }
            if let i = args.firstIndex(of: "-hbWordDemo"), i + 1 < args.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    word = (Pronunciation.shared.help(for: args[i + 1]), CGRect(x: 120, y: 420, width: 140, height: 30))
                }
            }
            if let i = args.firstIndex(of: "-hbAsk"), i + 1 < args.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    let chat = chatHolder.chat ?? ChatController(model: model, book: book)
                    chatHolder.chat = chat
                    Task {
                        let n = (lastPos ?? model.positions[book.id])?.sceneN ?? 1
                        await chat.open(scene: n, quote: nil)
                        chat.send(args[i + 1])
                    }
                }
            }
            if let i = args.firstIndex(of: "-hbJump"), i + 1 < args.count, let n = Int(args[i + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { jumpTo = n }
            }
            #endif
        } catch {
            loadError = AppModel.friendly(error)
        }
    }

    private func markGesturesSeen() {
        if !model.gesturesSeen { model.gesturesSeen = true; model.saveSettings() }
    }

    private func events(_ content: BookContent) -> ReaderEvents {
        ReaderEvents(
            onWordTap: { w, rect, _, range in
                speak(w)                                       // same word again = replay
                word = (Pronunciation.shared.help(for: w), rect)
                wordRange = range
                hideWordTask?.cancel()
                hideWordTask = Task {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { word = nil; wordRange = nil }
                }
            },
            onDoubleTap: { word = nil; wordRange = nil; showSettings = true },
            onHold: { n, sentence in
                word = nil
                let chat = chatHolder.chat ?? ChatController(model: model, book: book)
                chatHolder.chat = chat
                withAnimation(.spring(duration: 0.3)) { chat.holdBegan(scene: n, sentence: String(sentence.prefix(220))) }
            },
            onHoldEnd: { chatHolder.chat?.stopListening() },
            onPosition: { n, off in
                let p = ReadingPosition(bookId: book.id, sceneN: n, sceneOffset: off)
                lastPos = p
                model.savePosition(p)
            },
            onScroll: { if word != nil { word = nil; wordRange = nil } }
        )
    }

    private func speak(_ w: String) {
        speech.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: w)
        u.voice = AVSpeechSynthesisVoice(language: "en-GB") ?? AVSpeechSynthesisVoice(language: "en-US")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.85
        speech.speak(u)
    }

    /// Text fades out softly under the status bar and at the bottom edge — gradients run to the screen edges.
    private var edgeFades: some View {
        GeometryReader { g in
            VStack(spacing: 0) {
                LinearGradient(colors: [Theme.background, Theme.background, Theme.background.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: g.safeAreaInsets.top + 28)
                Spacer(minLength: 0)
                LinearGradient(colors: [Theme.background.opacity(0), Theme.background.opacity(0.85), Theme.background],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: g.safeAreaInsets.bottom + 56)
            }
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }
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

/// Screen 6 bubble: syllables + an easy "sounds like" spelling.
struct WordBubble: View {
    let help: WordHelp
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 13)).foregroundStyle(Theme.accent)
                Text(help.syllables ?? help.word).font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
            }
            if let s = help.soundsLike {
                Text("sounds like “\(s)”").font(Theme.ui(14)).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.accent.opacity(0.35)))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
        .allowsHitTesting(false)
    }
}
