import Foundation
import Supabase

/// Downloads a book's chapters + paragraphs (paged: the server returns at most 1000 rows per request)
/// and caches them on the device, so the second open is instant and works offline.
enum BookLoader {
    static func load(_ book: Book, using client: SupabaseClient) async throws -> BookContent {
        if let cached = cache(book.id) { return cached }
        let chapters: [Chapter] = try await client.from("chapters")
            .select("book_id,idx,title,first_scene,scene_count")
            .eq("book_id", value: book.id.uuidString).order("idx").execute().value
        var scenes: [BookScene] = []
        let page = 1000
        while true {
            let batch: [BookScene] = try await client.from("scenes")
                .select("n,chapter,kind,level,text,caption,latex,image_path")
                .eq("book_id", value: book.id.uuidString).order("n")
                .range(from: scenes.count, to: scenes.count + page - 1).execute().value
            scenes += batch
            if batch.count < page { break }
        }
        let content = BookContent(bookId: book.id, chapters: chapters, scenes: scenes)
        save(content)
        return content
    }

    private static func url(_ id: UUID) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("books/\(id.uuidString).json")
    }
    private static func cache(_ id: UUID) -> BookContent? {
        guard let d = try? Data(contentsOf: url(id)) else { return nil }
        return try? JSONDecoder().decode(BookContent.self, from: d)
    }
    private static func save(_ c: BookContent) {
        let u = url(c.bookId)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(c).write(to: u, options: .atomic)
    }
}
