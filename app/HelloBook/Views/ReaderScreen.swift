import AVFoundation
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
    @State private var word: (text: String, rect: CGRect)?
    @State private var wordRange: NSRange?
    @State private var hideWordTask: Task<Void, Never>?
    @State private var lastPos: ReadingPosition?
    private let speech = AVSpeechSynthesizer()

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if let content {
                ReaderView(content: content, textSize: model.textSize, start: model.positions[book.id],
                           jumpTo: $jumpTo, highlight: nil, events: events(content))
                    .ignoresSafeArea(edges: .bottom)
                edgeFades
                if let w = word { WordBubble(word: w.text).position(x: w.rect.midX, y: max(40, w.rect.minY - 44)) }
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
        .task { await load() }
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
            onWordTap: { w, rect, _ in
                speak(w)
                word = (w, rect)
                hideWordTask?.cancel()
                hideWordTask = Task { try? await Task.sleep(for: .seconds(3)); if !Task.isCancelled { word = nil } }
            },
            onDoubleTap: { word = nil; showSettings = true },
            onHold: { _, _ in },                                   // milestone 2: hold to ask
            onPosition: { n, off in
                let p = ReadingPosition(bookId: book.id, sceneN: n, sceneOffset: off)
                lastPos = p
                model.savePosition(p)
            },
            onScroll: { if word != nil { word = nil } }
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

/// Screen 6 bubble (syllables + "sounds like": milestone 2).
struct WordBubble: View {
    let word: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.wave.2.fill").font(.system(size: 13)).foregroundStyle(Theme.accent)
            Text(word).font(Theme.ui(16, .medium)).foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Theme.card, in: Capsule())
        .overlay(Capsule().stroke(Theme.accent.opacity(0.35)))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
        .allowsHitTesting(false)
    }
}
