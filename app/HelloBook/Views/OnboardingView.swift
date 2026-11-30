import SwiftUI

/// First launch: a few pages that show what Hello Book does, then Sign in with Apple (docs/ACCOUNT.md).
/// `signInOnly`: an install on an Apple account lost its session — just the last page.
struct OnboardingView: View {
    @EnvironmentObject var model: AppModel
    var signInOnly = false
    let finish: () -> Void
    @State private var page = 0
    private let count = 5

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if !signInOnly && page < count - 1 {
                    Button("Skip") { withAnimation(.easeInOut) { page = count - 1 } }
                        .font(Theme.ui(15, .medium)).foregroundStyle(Theme.secondary).buttonStyle(.plain)
                        .accessibilityIdentifier("onbSkip")
                }
            }
            .frame(height: 44).padding(.horizontal, 24)

            pager.frame(maxWidth: 560).frame(maxHeight: .infinity)

            VStack(spacing: 18) {
                if !signInOnly { dots }
                if signInOnly || page == count - 1 {
                    AppleSignInBlock(onDone: finish)
                    Button(signInOnly ? "Use without signing in" : "Not now") { notNow() }
                        .font(Theme.ui(15)).foregroundStyle(Theme.secondary).buttonStyle(.plain)
                        .accessibilityIdentifier("onbNotNow")
                } else {
                    Button { withAnimation(.easeInOut) { page += 1 } } label: {
                        Text("Continue").font(Theme.ui(17, .medium)).foregroundStyle(Theme.onAccent)
                            .frame(maxWidth: 380).frame(height: 50).background(Theme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("onbContinue")
                    Text(" ").font(Theme.ui(15))          // keeps the button where the Apple one will be
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .onAppear { if signInOnly { page = count - 1 } }
    }

    // MARK: pages

    @ViewBuilder private var pager: some View {
        #if os(iOS)
        if signInOnly { pageView(count - 1) } else {
            TabView(selection: $page) {
                ForEach(0..<count, id: \.self) { i in pageView(i).tag(i) }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        #else
        pageView(signInOnly ? count - 1 : page).id(page)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
        #endif
    }

    private func pageView(_ i: Int) -> some View {
        let p = Self.pages[i]
        return VStack(spacing: 30) {
            Spacer(minLength: 0)
            Group {
                switch i {
                case 0: OnbBook()
                case 1: OnbListen()
                case 2: OnbAsk()
                case 3: OnbWords()
                default: OnbDevices()
                }
            }
            .frame(height: 220).padding(.horizontal, 24)
            VStack(spacing: 12) {
                Text(p.title).font(Theme.cover(30)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
                Text(p.body).font(Theme.ui(17)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 28)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var dots: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { i in
                Capsule().fill(i == page ? Theme.accent : Theme.dim.opacity(0.4))
                    .frame(width: i == page ? 22 : 7, height: 7)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: page)
    }

    private func notNow() {
        if signInOnly {                       // back to this device's own (silent) account
            UserDefaults.standard.set(false, forKey: AppModel.appleAccountKey)
            Task { await model.start() }
        }
        finish()
    }

    static let pages: [(title: String, body: String)] = [
        ("Hello Book", "Read any book in English — with a friend beside you who explains, reads aloud and talks it through."),
        ("Listen like a film", "A full cast reads your book: a narrator, and a voice for every character. Each word lights up as it’s read."),
        ("Ask about anything", "Tap a word, a line or a person to understand it. Ask in writing, or just talk."),
        ("Words that stay", "Save the words you meet. Swipe through a few each day, see them again as you read, and use them with Vincent."),
        ("Your books, everywhere", "Sign in with Apple to keep your library on your iPhone, iPad and Mac. Books you add are private to you; the free library is open to everyone."),
    ]
}

// MARK: illustrations (small, live)

private struct OnbBook: View {
    @State private var on = false
    var body: some View {
        ZStack {
            Circle().fill(Theme.accentTint).frame(width: 200, height: 200).scaleEffect(on ? 1 : 0.92)
            Image(systemName: "book.pages").font(.system(size: 78, weight: .light)).foregroundStyle(Theme.accent)
        }
        .onAppear { withAnimation(.easeInOut(duration: 2.4).repeatForever()) { on = true } }
    }
}

private struct OnbListen: View {
    private let words = "“I like cassettes,” Kafuku said. “I use them to rehearse my lines.”".split(separator: " ").map(String.init)
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.42)) { ctx in
            let k = Int(ctx.date.timeIntervalSinceReferenceDate / 0.42) % (words.count + 3)
            VStack(spacing: 22) {
                FlowText(words: words, lit: k)
                HStack(spacing: 4) {
                    ForEach(0..<18, id: \.self) { i in
                        Capsule().fill(Theme.accent.opacity(0.75))
                            .frame(width: 4, height: 8 + CGFloat(abs(sin(Double(i * 7 + k * 3) * 0.6))) * 26)
                    }
                }
                .animation(.easeInOut(duration: 0.35), value: k)
            }
            .padding(22).frame(maxWidth: 400).background(Theme.card, in: RoundedRectangle(cornerRadius: 22))
        }
    }
}

/// Words in lines; the word being "read" is highlighted.
private struct FlowText: View {
    let words: [String]
    let lit: Int
    var body: some View {
        words.enumerated().reduce(Text("")) { acc, w in
            let t = Text(w.element + " ").font(Theme.cover(21))
                .foregroundColor(w.offset == lit ? Theme.accent : (w.offset < lit ? Theme.text : Theme.dim))
            return acc + t
        }
        .multilineTextAlignment(.center).lineSpacing(6)
    }
}

private struct OnbAsk: View {
    @State private var step = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            bubble("Why does Misaki prefer a manual car?", me: true).opacity(step >= 1 ? 1 : 0)
            bubble("She likes being in control of the drive — it fits how calm and precise she is.", me: false)
                .opacity(step >= 2 ? 1 : 0)
        }
        .frame(maxWidth: 400)
        .animation(.easeOut(duration: 0.4), value: step)
        .task {
            while !Task.isCancelled {
                step = 0; try? await Task.sleep(for: .seconds(0.6))
                step = 1; try? await Task.sleep(for: .seconds(1.2))
                step = 2; try? await Task.sleep(for: .seconds(3.2))
            }
        }
    }
    private func bubble(_ t: String, me: Bool) -> some View {
        HStack {
            if me { Spacer(minLength: 40) }
            Text(t).font(Theme.ui(16)).foregroundStyle(me ? Theme.onAccent : Theme.text)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(me ? Theme.accent : Theme.card, in: RoundedRectangle(cornerRadius: 16))
            if !me { Spacer(minLength: 40) }
        }
    }
}

private struct OnbWords: View {
    @State private var flip = false
    var body: some View {
        VStack(spacing: 14) {
            Text("inundated").font(Theme.cover(34)).foregroundStyle(Theme.text)
                .overlay(alignment: .bottom) {
                    Line().stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [2, 4])).frame(height: 1).offset(y: 4)
                }
            Text(flip ? "We were inundated with letters after the show." : "overwhelmed by too much of something")
                .font(Theme.ui(16)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                .id(flip).transition(.opacity)
        }
        .padding(26).frame(maxWidth: 360).background(Theme.card, in: RoundedRectangle(cornerRadius: 22))
        .rotation3DEffect(.degrees(flip ? 0 : -4), axis: (x: 0, y: 1, z: 0))
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.6))
                withAnimation(.easeInOut(duration: 0.5)) { flip.toggle() }
            }
        }
    }
    private struct Line: Shape {
        func path(in r: CGRect) -> Path { Path { $0.move(to: CGPoint(x: 0, y: r.midY)); $0.addLine(to: CGPoint(x: r.maxX, y: r.midY)) } }
    }
}

private struct OnbDevices: View {
    var body: some View {
        HStack(alignment: .bottom, spacing: 18) {
            device("iphone", 54); device("ipad", 76); device("laptopcomputer", 92)
        }
        .overlay(alignment: .top) {
            Image(systemName: "icloud").font(.system(size: 30, weight: .light)).foregroundStyle(Theme.accent).offset(y: -58)
        }
    }
    private func device(_ s: String, _ size: CGFloat) -> some View {
        Image(systemName: s).font(.system(size: size, weight: .ultraLight)).foregroundStyle(Theme.text)
    }
}
