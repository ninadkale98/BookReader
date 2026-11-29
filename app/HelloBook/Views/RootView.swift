import SwiftUI
import UniformTypeIdentifiers

enum Route: Hashable { case reader(Book) }
enum Tab: Hashable { case books, words }

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var path: [Route] = []
    @State private var tab: Tab = .books
    @State private var picking = false
    @State private var importing: (data: Data, name: String)?
    @State private var pickError: String?

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            switch model.phase {
            case .starting:
                ProgressView().tint(Theme.secondary)
            case .failed(let msg):
                VStack(spacing: 16) {
                    Text(msg).font(Theme.ui(16)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    Button("Try again") { Task { await model.start() } }.buttonStyle(PillButton())
                }.padding(32)
            case .ready:
                TabView(selection: $tab) {
                    NavigationStack(path: $path) {
                        Group {
                            if model.books.isEmpty { FirstLaunchView(addBook: { picking = true }) }
                            else { ShelfView(addBook: { picking = true }, open: open) }
                        }
                        .navigationDestination(for: Route.self) { r in
                            switch r { case .reader(let b): ReaderScreen(book: b) }
                        }
                    }
                    .tabItem { Label("Books", systemImage: "books.vertical") }
                    .tag(Tab.books)
                    WordsView()
                        .tabItem { Label("Words", systemImage: "character.book.closed") }
                        .tag(Tab.words)
                }
                .tint(Theme.accent)
                #if os(iOS)
                .toolbarBackground(Theme.background, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                #endif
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
        .onOpenURL { url in if url.isFileURL { receive(url) } }
        #if os(iOS)
        .fullScreenCover(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) { importSheet }
        #else
        .sheet(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) {
            importSheet.frame(minWidth: 480, minHeight: 560)
        }
        #endif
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

struct PillButton: ButtonStyle {
    var filled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.ui(16, .medium))
            .padding(.horizontal, 22).frame(minHeight: 48)
            .foregroundStyle(filled ? Theme.onAccent : Theme.text)
            .background(filled ? Theme.accent : Theme.input, in: Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
