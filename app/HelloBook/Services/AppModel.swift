import Foundation
import Supabase
import SwiftUI

/// App state: silent account, the shelf, reading positions and settings.
@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable { case starting, ready, signIn, failed(String) }

    @Published var phase: Phase = .starting
    @Published var books: [Book] = []
    @Published var positions: [UUID: ReadingPosition] = [:]
    @Published var chapters: [UUID: [Chapter]] = [:]
    @Published var textSize: Double = Double(Theme.readingDefault)
    @Published var gesturesSeen = false
    // Aa (synced in user_settings)
    @Published var lineSpacing: Double = 1.6
    @Published var focusOn = true
    @Published var focusShift: Double = 0          // −0.3…0.3 of the screen height from the device default
    @Published var focusSize = 1                   // 0 small · 1 medium · 2 large
    @Published var railLeft = false
    @Published var myLanguage: String?             // Translate + word cards
    // Night reading (Aa): 0 off · 1 on · 2 evenings (7 PM – 7 AM)
    @Published var nightMode = 0 { didSet { updateNight() } }
    @Published var nightDim: Double = 0.1           // extra black over everything (0…0.8)
    @Published var nightBrightness = true           // set the screen brightness while reading at night
    @Published var nightScreen: Double = 0.3        // …to this (0…1)
    @Published private(set) var nightActive = false
    private var nightTimer: Timer?

    func updateNight() {
        let h = Calendar.current.component(.hour, from: Date())
        let on = nightMode == 1 || (nightMode == 2 && (h >= 19 || h < 7))
        if on != nightActive { nightActive = on }
        if nightTimer == nil {
            nightTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateNight() }
            }
        }
    }
    @Published var savedWords: [SavedWord] = []
    /// Mac: the discussion being read full window (DiscussView — a long conversation deserves the whole page).
    @Published var discussion: OpenDiscussion?
    // Sign in with Apple (Services/AppleAccount.swift)
    @Published var appleLinked = false
    @Published var appleName: String?
    var appleSwitch: (access: String, refresh: String)?

    let supabase: SupabaseClient = AppModel.makeSupabase()

    private static func makeSupabase() -> SupabaseClient {
        #if DEBUG
        if Keychain.noKeychain {                              // local Mac test builds: the session in a dev file
            return SupabaseClient(supabaseURL: Config.supabaseURL, supabaseKey: Config.supabasePublishableKey,
                                  options: .init(auth: .init(storage: DevFileAuthStorage())))
        }
        #endif
        return SupabaseClient(supabaseURL: Config.supabaseURL, supabaseKey: Config.supabasePublishableKey)
    }
    lazy var api = API(model: self)
    /// Words v2: bundles + learning progress for every list (docs/WORDS.md).
    lazy var words = WordsStore(client: { [unowned self] in self.supabase })
    private var userId: UUID?

    // MARK: account
    func start() async {
        phase = .starting
        do {
            guard try await signIn() else { phase = .signIn; return }
            try await refresh()
            await loadSettings()
            await loadWords()
            phase = .ready
            words.savedWords = { [unowned self] in self.savedWords }
            Task { await words.loadBundles(); await words.loadProgress(); await refreshAccount() }
        } catch {
            phase = .failed(Self.friendly(error))
        }
    }

    /// → false when this install is on an Apple account whose session is gone: sign in with Apple again
    /// (never fall back to the device's silent account — that's a different account).
    private func signIn() async throws -> Bool {
        if let s = try? await supabase.auth.session {
            userId = s.user.id
            return true
        }
        if UserDefaults.standard.bool(forKey: Self.appleAccountKey) { return false }
        var creds = Keychain.load()
        if creds == nil {
            creds = try await api.createSilentAccount()
            Keychain.save(creds!)
        }
        let session = try await supabase.auth.signIn(email: creds!.email, password: creds!.password)
        userId = session.user.id
        return true
    }

    func accessToken() async throws -> String {
        try await supabase.auth.session.accessToken
    }

    // MARK: shelf
    func refresh() async throws {
        let books: [Book] = try await supabase.from("books")
            .select("id,title,author,status,status_reason,cover_path,page_count,chapter_count,total_scenes,created_at,opened_at,is_public")
            .order("created_at", ascending: false)
            .execute().value
        self.books = books
        let pos: [ReadingPosition] = try await supabase.from("reading_positions")
            .select("book_id,scene_n,scene_offset,updated_at").execute().value
        positions = Dictionary(uniqueKeysWithValues: pos.map { ($0.bookId, $0) })
        let ready = books.filter(\.isReady).map(\.id.uuidString)
        if !ready.isEmpty {
            let chs: [Chapter] = try await supabase.from("chapters")
                .select("book_id,idx,title,first_scene,scene_count")
                .in("book_id", values: ready).order("idx").execute().value
            chapters = Dictionary(grouping: chs, by: \.bookId)
        }
    }

    var ownBooks: [Book] { books.filter { !$0.isPublic } }
    var libraryBooks: [Book] { books.filter(\.isPublic) }

    /// Most recently read (or opened, or newest own) ready book. Library books count only once you read them
    /// (their `opened_at` is shared, so your own reading position is the clock).
    var currentBook: Book? {
        func when(_ b: Book) -> Date {
            let read = positions[b.id]?.updatedAt
            let own = b.isPublic ? nil : (b.openedAt ?? b.createdAt)
            return [read, own].compactMap { $0 }.max() ?? .distantPast
        }
        return books.filter(\.isReady).max { when($0) < when($1) }
    }

    func progress(of book: Book) -> Double {
        guard let total = book.totalScenes, total > 0, let p = positions[book.id] else { return 0 }
        return min(1, Double(p.sceneN) / Double(total))
    }

    func chapterLabel(of book: Book) -> String {
        guard let chs = chapters[book.id]?.filter({ !$0.isFrontMatter }), !chs.isEmpty else { return "" }
        guard let p = positions[book.id] else { return "Not started" }
        let i = chs.lastIndex { $0.firstScene <= p.sceneN } ?? 0
        return "Chapter \(i + 1) of \(chs.count)"
    }

    func savePosition(_ pos: ReadingPosition) {
        var pos = pos
        pos.updatedAt = Date()
        positions[pos.bookId] = pos
        guard let uid = userId else { return }
        struct Row: Encodable { let user_id: UUID; let book_id: UUID; let scene_n: Int; let scene_offset: Double; let updated_at: Date }
        let row = Row(user_id: uid, book_id: pos.bookId, scene_n: pos.sceneN, scene_offset: pos.sceneOffset, updated_at: Date())
        Task { try? await supabase.from("reading_positions").upsert(row, onConflict: "user_id,book_id").execute() }
    }

    func markOpened(_ book: Book) {
        if let i = books.firstIndex(of: book) { books[i].openedAt = Date() }
        if book.isPublic {          // shared row: your own reading position marks it as "now reading"
            let p = positions[book.id] ?? ReadingPosition(bookId: book.id, sceneN: 1, sceneOffset: 0)
            positions[book.id] = ReadingPosition(bookId: p.bookId, sceneN: p.sceneN, sceneOffset: p.sceneOffset, updatedAt: Date())
            return
        }
        struct Row: Encodable { let opened_at: Date }
        Task { try? await supabase.from("books").update(Row(opened_at: Date())).eq("id", value: book.id.uuidString).execute() }
    }

    func coverURL(_ path: String) async -> URL? {
        try? await supabase.storage.from("book-assets").createSignedURL(path: path, expiresIn: 3600)
    }

    // MARK: settings (synced)
    func loadSettings() async {
        struct S: Decodable {
            let text_size: Int; let gestures_seen: Bool; let line_spacing: Double; let focus_on: Bool
            let focus_shift: Double; let focus_size: Int; let rail_left: Bool; let my_language: String?
            let night_mode: Int; let night_dim: Double; let night_brightness: Bool; let night_screen: Double
        }
        if let s: [S] = try? await supabase.from("user_settings")
            .select("text_size,gestures_seen,line_spacing,focus_on,focus_shift,focus_size,rail_left,my_language,night_mode,night_dim,night_brightness,night_screen")
            .execute().value, let f = s.first {
            textSize = Double(f.text_size)
            gesturesSeen = f.gestures_seen
            lineSpacing = f.line_spacing
            focusOn = f.focus_on
            focusShift = f.focus_shift
            focusSize = f.focus_size
            railLeft = f.rail_left
            myLanguage = f.my_language
            nightDim = f.night_dim
            nightBrightness = f.night_brightness
            nightScreen = f.night_screen
            nightMode = f.night_mode
        }
        updateNight()
    }

    func saveSettings() {
        guard let uid = userId else { return }
        struct Row: Encodable {
            let user_id: UUID; let text_size: Int; let gestures_seen: Bool; let line_spacing: Double; let focus_on: Bool
            let focus_shift: Double; let focus_size: Int; let rail_left: Bool; let my_language: String?
            let night_mode: Int; let night_dim: Double; let night_brightness: Bool; let night_screen: Double
        }
        let row = Row(user_id: uid, text_size: Int(textSize.rounded()), gestures_seen: gesturesSeen,
                      line_spacing: (lineSpacing * 10).rounded() / 10, focus_on: focusOn,
                      focus_shift: (focusShift * 100).rounded() / 100, focus_size: focusSize, rail_left: railLeft,
                      my_language: myLanguage, night_mode: nightMode,
                      night_dim: (nightDim * 100).rounded() / 100, night_brightness: nightBrightness,
                      night_screen: (nightScreen * 100).rounded() / 100)
        Task { try? await supabase.from("user_settings").upsert(row, onConflict: "user_id").execute() }
    }

    // MARK: narration (story reading)
    static let narrationVoice = "narrator-m1"

    func narrations(book: UUID) async -> [Int: NarrationClip] {
        var out: [Int: NarrationClip] = [:]
        var from = 0
        while true {
            guard let rows: [NarrationClip] = try? await supabase.from("narrations")
                .select("n,path,duration,words").eq("book_id", value: book.uuidString.lowercased())
                .eq("voice", value: Self.narrationVoice).order("n").range(from: from, to: from + 499).execute().value
            else { break }
            for r in rows { out[r.n] = r }
            if rows.count < 500 { break }
            from += 500
        }
        return out
    }

    // MARK: bookmarks (per reader)
    @Published var bookmarks: [UUID: [Bookmark]] = [:]
    /// Easy English pill at the reading line (Aa on/off; this device)
    @Published var easyButton: Bool = UserDefaults.standard.object(forKey: "hb.easyButton") as? Bool ?? true {
        didSet { UserDefaults.standard.set(easyButton, forKey: "hb.easyButton") }
    }

    func loadBookmarks(_ book: UUID) async {
        if let b: [Bookmark] = try? await supabase.from("bookmarks").select("id,book_id,n,line_start,excerpt,created_at")
            .eq("book_id", value: book.uuidString.lowercased()).order("n").execute().value {
            bookmarks[book] = b
        }
    }

    func addBookmark(book: UUID, n: Int, lineStart: Int, excerpt: String) async {
        struct Row: Encodable { let book_id: UUID; let n: Int; let line_start: Int; let excerpt: String }
        if let b: Bookmark = try? await supabase.from("bookmarks")
            .insert(Row(book_id: book, n: n, line_start: lineStart, excerpt: String(excerpt.prefix(300))))
            .select("id,book_id,n,line_start,excerpt,created_at").single().execute().value {
            bookmarks[book, default: []].append(b)
            bookmarks[book]?.sort { ($0.n, $0.lineStart) < ($1.n, $1.lineStart) }
        }
    }

    func removeBookmark(_ b: Bookmark) async {
        bookmarks[b.bookId]?.removeAll { $0.id == b.id }
        _ = try? await supabase.from("bookmarks").delete().eq("id", value: b.id.uuidString).execute()
    }

    // MARK: my words
    func loadWords() async {
        if let w: [SavedWord] = try? await supabase.from("saved_words")
            .select("id,word,card,sentence,book_id,image_path,created_at,known,learning,last_practiced").order("created_at", ascending: false)
            .execute().value {
            savedWords = w
        }
    }

    func isSaved(_ word: String) -> Bool { savedWords.contains { $0.word.lowercased() == word.lowercased() } }

    func saveWord(_ card: WordCard, sentence: String?, bookId: UUID?) async {
        guard !isSaved(card.word) else { return }
        struct Row: Encodable { let word: String; let card: WordCard; let sentence: String?; let book_id: UUID?; let image_path: String? }
        let row = Row(word: card.word.lowercased(), card: card, sentence: sentence, book_id: bookId, image_path: card.imagePath)
        if let saved: SavedWord = try? await supabase.from("saved_words").insert(row)
            .select("id,word,card,sentence,book_id,image_path,created_at,known,learning,last_practiced").single().execute().value {
            savedWords.insert(saved, at: 0)
        }
    }

    /// Words practice: swipe right = know it, left = still learning.
    func practiced(_ w: SavedWord, knew: Bool) {
        guard let i = savedWords.firstIndex(where: { $0.id == w.id }) else { return }
        if knew { savedWords[i].known = (savedWords[i].known ?? 0) + 1 } else { savedWords[i].learning = (savedWords[i].learning ?? 0) + 1 }
        savedWords[i].lastPracticed = Date()
        struct Row: Encodable { let known: Int; let learning: Int; let last_practiced: Date }
        let row = Row(known: savedWords[i].known ?? 0, learning: savedWords[i].learning ?? 0, last_practiced: Date())
        Task { _ = try? await supabase.from("saved_words").update(row).eq("id", value: w.id.uuidString).execute() }
    }

    func removeWord(_ w: SavedWord) async {
        savedWords.removeAll { $0.id == w.id }
        _ = try? await supabase.from("saved_words").delete().eq("id", value: w.id.uuidString).execute()
    }

    nonisolated static func friendly(_ error: Error) -> String {
        if let e = error as? API.Failure { return e.message }
        if (error as NSError).domain == NSURLErrorDomain { return "No internet connection. Check your network and try again." }
        return "Something went wrong. Please try again."
    }
}
