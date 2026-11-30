import AVFoundation
import SwiftUI

/// Words practice: a deck of the reader's saved words. Swipe right = I know it, left = still learning.
/// Tap a card to flip it (meaning, "in the picture", an example). Still-learning words come up first next time.
struct PracticeView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var deck: [SavedWord] = []
    @State private var index = 0
    @State private var knew = 0
    @State private var learning = 0
    @State private var drag: CGSize = .zero
    @State private var flipped = false
    @State private var player: AVAudioPlayer?

    private let swipeAt: CGFloat = 110

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                        .frame(width: 44, height: 44).glass(Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("Close")
                Spacer()
                Text(index < deck.count ? "\(index + 1) of \(deck.count)" : "Done")
                    .font(Theme.ui(15, .medium)).foregroundStyle(Theme.secondary).monospacedDigit()
                Spacer()
                Color.clear.frame(width: 44, height: 44)
            }
            ProgressView(value: Double(min(index, deck.count)), total: Double(max(deck.count, 1))).tint(Theme.accent)
            if index < deck.count { cardStack } else { summary }
            if index < deck.count { hints }
        }
        .padding(20)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .nightReading()
        .onAppear { start() }
    }

    private func start() {
        deck = model.savedWords.shuffled().sorted { $0.practiceScore < $1.practiceScore }
        index = 0; knew = 0; learning = 0; flipped = false; drag = .zero
    }

    // MARK: cards
    private var cardStack: some View {
        ZStack {
            if index + 1 < deck.count {                     // the next card peeking behind
                RoundedRectangle(cornerRadius: 26).fill(Theme.card)
                    .frame(maxWidth: .infinity, maxHeight: 520)
                    .scaleEffect(0.94).offset(y: 10).opacity(0.5)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            WordFace(word: deck[index], flipped: flipped, say: { say(deck[index]) })
                .overlay(alignment: .topLeading) {
                    if drag.width > 0 { badge("KNOW IT", Theme.accent).opacity(Double(min(1, drag.width / swipeAt))) }
                }
                .overlay(alignment: .topTrailing) {
                    if drag.width < 0 { badge("LEARNING", Color(hex: 0xE8A75A)).opacity(Double(min(1, -drag.width / swipeAt))) }
                }
                .offset(x: drag.width, y: drag.height * 0.15)
                .rotationEffect(.degrees(Double(drag.width / 22)))
                .gesture(DragGesture()
                    .onChanged { drag = $0.translation }
                    .onEnded { v in
                        if v.translation.width > swipeAt { swipe(true) }
                        else if v.translation.width < -swipeAt { swipe(false) }
                        else { withAnimation(.spring(duration: 0.3)) { drag = .zero } }
                    })
                .onTapGesture { withAnimation(.easeInOut(duration: 0.25)) { flipped.toggle() } }
                .accessibilityAction(named: "I know it") { swipe(true) }
                .accessibilityAction(named: "Still learning") { swipe(false) }
        }
        .frame(maxHeight: .infinity)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(Theme.ui(14, .medium)).kerning(1.2).foregroundStyle(color)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(color, lineWidth: 2))
            .padding(18)
    }

    private var hints: some View {
        HStack {
            Button { swipe(false) } label: { Label("Still learning", systemImage: "arrow.left") }
                .buttonStyle(PillButton(filled: false))
            Spacer()
            Button { swipe(true) } label: { Label("I know it", systemImage: "arrow.right") }
                .buttonStyle(PillButton())
        }
    }

    private func swipe(_ known: Bool) {
        guard index < deck.count else { return }
        Haptics.tick()
        model.practiced(deck[index], knew: known)
        if known { knew += 1 } else { learning += 1 }
        withAnimation(.easeIn(duration: 0.22)) { drag = CGSize(width: known ? 600 : -600, height: 40) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            index += 1; flipped = false; drag = .zero
        }
    }

    private var summary: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.seal.fill").font(.system(size: 44)).foregroundStyle(Theme.accent)
            Text("Nice work!").font(Theme.ui(26, .medium)).foregroundStyle(Theme.text)
            Text("You knew \(knew) · still learning \(learning)").font(Theme.ui(16)).foregroundStyle(Theme.secondary)
            Button("Practice again") { start() }.buttonStyle(PillButton()).padding(.top, 8)
            Spacer()
        }
    }

    /// Vincent says the word (made once per word, shared).
    private func say(_ w: SavedWord) {
        Task {
            guard let path = try? await model.api.wordSay(w.card.word), let url = await model.coverURL(path),
                  let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            player = try? AVAudioPlayer(data: data)
            player?.play()
        }
    }
}

/// One card: front = picture + word + how to say it; back = meaning, in the picture, an example.
struct WordFace: View {
    let word: SavedWord
    let flipped: Bool
    var say: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if flipped { back } else { front }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: 520, alignment: .top)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.07)))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 26))
    }

    private var front: some View {
        Group {
            WordThumb(path: word.imagePath ?? word.card.imagePath)
                .aspectRatio(1.3, contentMode: .fit)
                .frame(maxWidth: .infinity)
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(word.card.word).font(Theme.ui(34, .medium)).foregroundStyle(Theme.text)
                    let help = Pronunciation.shared.help(for: word.card.word)
                    HStack(spacing: 8) {
                        if let s = help.syllables { Text(s) }
                        if let s = help.soundsLike { Text("· “\(s)”") }
                    }
                    .font(Theme.ui(15)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                if let say {
                    Button(action: say) {
                        Image(systemName: "speaker.wave.2.fill").font(.system(size: 18)).foregroundStyle(Theme.accent)
                            .frame(width: 48, height: 48).glass(Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Say it")
                }
            }
            Text("Tap to see the meaning").font(Theme.ui(13)).foregroundStyle(Theme.dim)
        }
    }

    private var back: some View {
        Group {
            Text(word.card.word).font(Theme.ui(26, .medium)).foregroundStyle(Theme.text)
            if let m = word.card.meaning { field("Meaning", m) }
            if let c = word.card.imageCaption { field("In the picture", c.replacingOccurrences(of: "In the picture, ", with: "")) }
            if let e = word.card.examples?.first { field("Example", e) }
            if let t = word.card.translation { field("Translation", t) }
            Spacer(minLength: 0)
            Text("Swipe right if you know it · left to keep learning").font(Theme.ui(13)).foregroundStyle(Theme.dim)
        }
    }

    private func field(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(Theme.ui(11, .medium)).kerning(1.2).foregroundStyle(Theme.dim)
            Text(text).font(Theme.ui(16)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
