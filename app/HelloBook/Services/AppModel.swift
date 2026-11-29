import Foundation
import Supabase
import SwiftUI

/// App state: silent account, the shelf, reading positions and settings.
@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable { case starting, ready, failed(String) }

    @Published var phase: Phase = .starting
    @Published var books: [Book] = []
    @Published var positions: [UUID: ReadingPosition] = [:]
    @Published var chapters: [UUID: [Chapter]] = [:]
    @Published var textSize: Double = Double(Theme.readingDefault)
    @Published var gesturesSeen = false

    let supabase = SupabaseClient(supabaseURL: Config.supabaseURL, supabaseKey: Config.supabasePublishableKey)
    lazy var api = API(model: self)
    private var userId: UUID?

    // MARK: account
    func start() async {
        phase = .starting
        do {
            try await signIn()
            try await refresh()
            await loadSettings()
            phase = .ready
        } catch {
            phase = .failed(Self.friendly(error))
        }
    }

    private func signIn() async throws {
        if let s = try? await supabase.auth.session, !s.isExpired {
            userId = s.user.id
            return
        }
        var creds = Keychain.load()
        if creds == nil {
            creds = try await api.createSilentAccount()
            Keychain.save(creds!)
        }
        let session = try await supabase.auth.signIn(email: creds!.email, password: creds!.password)
        userId = session.user.id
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
    private func loadSettings() async {
        struct S: Decodable { let text_size: Int; let gestures_seen: Bool }
        if let s: [S] = try? await supabase.from("user_settings").select("text_size,gestures_seen").execute().value,
           let first = s.first {
            textSize = Double(first.text_size)
            gesturesSeen = first.gestures_seen
        }
    }

    func saveSettings() {
        guard let uid = userId else { return }
        struct Row: Encodable { let user_id: UUID; let text_size: Int; let gestures_seen: Bool }
        let row = Row(user_id: uid, text_size: Int(textSize.rounded()), gestures_seen: gesturesSeen)
        Task { try? await supabase.from("user_settings").upsert(row, onConflict: "user_id").execute() }
    }

    nonisolated static func friendly(_ error: Error) -> String {
        if let e = error as? API.Failure { return e.message }
        if (error as NSError).domain == NSURLErrorDomain { return "No internet connection. Check your network and try again." }
        return "Something went wrong. Please try again."
    }
}
