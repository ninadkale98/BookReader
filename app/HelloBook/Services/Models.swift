import Foundation

struct Book: Codable, Identifiable, Hashable {
    let id: UUID
    var title: String?
    var author: String?
    var status: String
    var statusReason: String?
    var coverPath: String?
    var pageCount: Int?
    var chapterCount: Int?
    var totalScenes: Int?
    var createdAt: Date
    var openedAt: Date?
    /// Free-library book (processed once by Hello Book, read-only for every reader).
    var isPublic: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, title, author, status, isPublic = "is_public"
        case statusReason = "status_reason", coverPath = "cover_path", pageCount = "page_count"
        case chapterCount = "chapter_count", totalScenes = "total_scenes", createdAt = "created_at", openedAt = "opened_at"
    }
    var displayTitle: String { (title?.isEmpty == false ? title : nil) ?? "Untitled book" }
    var isReady: Bool { status == "ready" }
}

struct Chapter: Codable, Hashable, Identifiable {
    let bookId: UUID
    let idx: Int
    let title: String
    let firstScene: Int
    let sceneCount: Int
    var id: Int { idx }
    enum CodingKeys: String, CodingKey {
        case idx, title
        case bookId = "book_id", firstScene = "first_scene", sceneCount = "scene_count"
    }
    /// "Front matter" (title page, copyright…) is not a real chapter.
    var isFrontMatter: Bool { idx == 0 && title.lowercased() == "front matter" }
}

struct BookScene: Codable, Hashable, Identifiable {
    let n: Int
    let chapter: Int
    let kind: String
    var level: Int?
    var text: String?
    var caption: String?
    var latex: String?
    var imagePath: String?
    var id: Int { n }
    enum CodingKeys: String, CodingKey {
        case n, chapter, kind, level, text, caption, latex
        case imagePath = "image_path"
    }
}

struct ReadingPosition: Codable, Hashable {
    let bookId: UUID
    var sceneN: Int
    var sceneOffset: Double
    var updatedAt: Date? = nil
    enum CodingKeys: String, CodingKey {
        case bookId = "book_id", sceneN = "scene_n", sceneOffset = "scene_offset", updatedAt = "updated_at"
    }
}

/// Everything needed to read one book, cached on the device after the first download.
struct BookContent: Codable {
    let bookId: UUID
    let chapters: [Chapter]
    let scenes: [BookScene]

    var realChapters: [Chapter] { chapters.filter { !$0.isFrontMatter } }
    func chapter(for n: Int) -> Chapter? { chapters.last { $0.firstScene <= n } }
    /// 1-based chapter number among real chapters (nil inside front matter).
    func chapterNumber(for n: Int) -> Int? {
        guard let ch = chapter(for: n), !ch.isFrontMatter else { return nil }
        return realChapters.firstIndex(of: ch).map { $0 + 1 }
    }
}
