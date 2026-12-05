import SwiftUI
import UniformTypeIdentifiers

enum Route: Hashable { case reader(Book) }
enum Tab: Hashable { case books, words, discuss }

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var path: [Route] = []
    @State private var tab: Tab = ProcessInfo.processInfo.arguments.contains("-hbPractice") || ProcessInfo.processInfo.arguments.contains("-hbBundle") ? .words
        : ProcessInfo.processInfo.arguments.contains("-hbDiscuss") ? .discuss
        : ProcessInfo.processInfo.arguments.contains("-hbWords") ? .words : .books
    @State private var picking = false
    @State private var importing: (data: Data, name: String)?
    @State private var pickError: String?
    @AppStorage(AppModel.onboardedKey) private var onboarded = false
    @State private var widgetWord: RecallAsk?               // opened from the widget (hellobook://word?…)

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            switch model.phase {
            case .starting:
                ProgressView().tint(Theme.secondary)
            case .signIn:
                OnboardingView(signInOnly: true) { Task { await model.start() } }
            case .failed(let msg):
                VStack(spacing: 16) {
                    Text(msg).font(Theme.ui(16)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    Button("Try again") { Task { await model.start() } }.buttonStyle(PillButton())
                }.padding(32)
            case .ready:
                // our own glass bottom bar (Books · Words): the system one sits at the top on iPad
                ZStack(alignment: .bottom) {
                    NavigationStack(path: $path) {
                        Group {
                            if model.books.isEmpty { FirstLaunchView(addBook: { picking = true }) }
                            else { ShelfView(addBook: { picking = true }, open: open) }
                        }
                        .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 76) }
                        .navigationDestination(for: Route.self) { r in
                            switch r { case .reader(let b): ReaderScreen(book: b) }
                        }
                    }
                    .opacity(tab == .books ? 1 : 0)
                    .allowsHitTesting(tab == .books)
                    WordsView()
                        .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 76) }
                        .opacity(tab == .words ? 1 : 0)
                        .allowsHitTesting(tab == .words)
                    if tab == .discuss {                       // loads its topics when opened
                        DiscussHomeView()
                            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 76) }
                    }
                    if path.isEmpty {
                        BottomBar(tab: $tab).padding(.bottom, 8).transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: path.isEmpty)
                .overlay {
                    if let d = model.discussion {                 // Mac: a discussion takes the whole window
                        DiscussionView(topic: d.topic, bookTitle: d.bookTitle) {
                            withAnimation(.easeOut(duration: 0.2)) { model.discussion = nil }
                        }
                        .id(d.id)
                        .background(Theme.sheet)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.2), value: model.discussion?.id)
                .overlay {
                    if !onboarded {
                        OnboardingView { withAnimation(.easeOut(duration: 0.3)) { onboarded = true } }
                            .transition(.opacity)
                    }
                }
            }
        }
        .task {
            if model.phase == .starting { await model.start() }
            #if DEBUG
            // test hook: `-hbOpen <title words>` opens that book on launch (screenshots / UI checks)
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-hbOpen"), i + 1 < args.count,
               let b = model.books.first(where: { $0.displayTitle.localizedCaseInsensitiveContains(args[i + 1]) }) {
                open(b)
            }
            #endif
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf]) { result in
            guard case .success(let url) = result else { return }    // cancelled → stay
            receive(url)
        }
        // "Open in Hello Book" from Files, Safari, Mail… (CFBundleDocumentTypes: PDF)
        .onOpenURL { url in
            if url.isFileURL { receive(url); return }
            // the widget: hellobook://word?list=travel&term=itinerary → that word's page
            guard url.scheme == "hellobook", url.host == "word",
                  let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let term = q.first(where: { $0.name == "term" })?.value?.lowercased() else { return }
            if let src = model.words.source(of: term, saved: model.savedWords) {
                widgetWord = RecallAsk(list: src.list, saved: src.saved, entry: src.entry)
            }
        }
        .sheet(item: $widgetWord) { w in
            Group {
                if let e = w.entry { WordCardView(entry: e) } else if let s = w.saved { WordCardView(saved: s) }
            }
            .environmentObject(model)
            .hbSheet()
        }
        #if os(iOS)
        .fullScreenCover(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) { importSheet }
        #else
        .sheet(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) {
            importSheet.hbSheet(close: false, width: 480)          // fits inside the window
        }
        #endif
        .nightReading()
        .alert("Can't add this book", isPresented: Binding(get: { pickError != nil }, set: { if !$0 { pickError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(pickError ?? "") }
    }

    @ViewBuilder private var importSheet: some View {
        if let imp = importing {
            ImportView(pdf: imp.data, filename: imp.name) { book in
                importing = nil
                if let book { open(book) }
            }
            .environmentObject(model)
        }
    }

    private func receive(_ url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: url) else { pickError = "Couldn't open that file."; return }
        Task {      // a PDF can arrive while the account is still starting
            for _ in 0..<150 where model.phase != .ready { try? await Task.sleep(for: .milliseconds(200)) }
            guard model.phase == .ready else { return }
            tab = .books
            path = []
            importing = (d, url.lastPathComponent)
        }
    }

    func open(_ book: Book) {
        model.markOpened(book)
        path = [.reader(book)]
    }
}

/// Main buttons: filled = teal glass, otherwise clear glass.
struct PillButton: ButtonStyle {
    var filled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.ui(16, .medium))
            .padding(.horizontal, 22).frame(minHeight: 50)
            .foregroundStyle(filled ? Theme.onAccent : Theme.text)
            .glass(Capsule(), tint: filled ? Theme.accent : nil)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}


/// Books · Words — a floating glass capsule at the bottom of the home screens.
struct BottomBar: View {
    @Binding var tab: Tab
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 4) {
            item(.books, "Books", "books.vertical")
            item(.words, "Words", "character.book.closed")
            item(.discuss, "Discuss", "bubble.left.and.text.bubble.right")
        }
        .padding(5)
        .glass(Capsule())
    }

    private func item(_ t: Tab, _ title: String, _ icon: String) -> some View {
        Button { withAnimation(.snappy(duration: 0.25)) { tab = t } } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 18, weight: .medium))
                Text(title).font(Theme.ui(11, .medium))
            }
            .foregroundStyle(tab == t ? Theme.accent : Theme.secondary)
            .frame(width: 84, height: 50)
            .background {
                if tab == t {
                    Capsule().fill(Color.white.opacity(0.09)).matchedGeometryEffect(id: "sel", in: ns)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(tab == t ? .isSelected : [])
    }
}
