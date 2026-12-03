import Foundation
import Supabase

// Discuss (docs/DISCUSS.md): topics from what you've read, a conversation with Vincent, and a writing coach that
// scores what you write, marks the filler / key / weak parts, and learns your habits.

struct DiscussTopic: Codable, Identifiable, Hashable {
    let id: String
    let bookId: UUID
    let chapterIdx: Int
    let chapterTitle: String
    let question: String
    let why: String?
    let kind: String?
    enum CodingKeys: String, CodingKey {
        case id, question, why, kind
        case bookId = "book_id", chapterIdx = "chapter_idx", chapterTitle = "chapter_title"
    }
}

struct TutorMark: Codable, Hashable {
    let quote: String
    let kind: String            // filler | key | weak
    let note: String?
    let better: String?
}

struct TutorResult: Codable, Hashable {
    struct WordFix: Codable, Hashable { let said: String; let better: String; let why: String? }
    struct Habit: Codable, Hashable { let key: String; let label: String; let count: Int }
    struct PracticeWord: Codable, Hashable { let word: String; let how: String? }
    var score: Int?
    var subscores: [String: Int]?
    var verdict: String?
    var marks: [TutorMark]?
    var rewrite: String?
    var words: [WordFix]?
    var patterns: [Habit]?
    var practiceWord: PracticeWord?
    var usedPractice: [String]?
    var focus: String?
    var short: Bool?
    var message: String?
    enum CodingKeys: String, CodingKey {
        case score, subscores, verdict, marks, rewrite, words, patterns, focus, short, message
        case practiceWord = "practice_word", usedPractice = "used_practice"
    }
}

struct WritingProgress: Decodable {
    let scores: [Int]
    let attempts: Int
    let recent: Int?
    let before: Int?
    let habits: [TutorResult.Habit]
}

struct DiscussMessage: Codable, Identifiable, Hashable {
    var id = UUID()
    let role: String            // user | assistant
    var text: String
    var at = Date()
    var practice = false        // the coach was asked about this one
    var tutor: TutorResult?
}

/// One conversation per (reader, topic) — table `discussions`, the reader's own rows.
struct DiscussionRow: Codable {
    var bookId: UUID
    var topicId: String
    var question: String
    var chapterIdx: Int?
    var messages: [DiscussMessage]
    var updatedAt: Date?
    enum CodingKeys: String, CodingKey {
        case question, messages
        case bookId = "book_id", topicId = "topic_id", chapterIdx = "chapter_idx", updatedAt = "updated_at"
    }
}

extension API {
    struct TopicsResponse: Decodable {
        let bookId: UUID
        let title: String
        let topics: [DiscussTopic]
        let more: Bool
        enum CodingKeys: String, CodingKey { case title, topics, more; case bookId = "book_id" }
    }

    func discussTopics(book: UUID) async throws -> TopicsResponse {
        struct Body: Encodable { let book_id: String }
        return try JSONDecoder().decode(TopicsResponse.self,
                                        from: try await post("discuss/topics", Body(book_id: book.uuidString.lowercased())))
    }

    struct DiscussChatRequest: Encodable {
        let book_id: String
        let question: String
        let chapter_idx: Int?
        let history: [TalkLine]
        let message: String?
        let voice: Bool
    }

    /// Vincent's next turn, streamed (delta … done) like /chat.
    func discussChat(_ r: DiscussChatRequest) -> AsyncStream<ChatEvent> {
        AsyncStream { cont in
            let task = Task {
                do {
                    var req = URLRequest(url: Config.apiURL.appending(path: "discuss/chat"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = 90
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
                    req.httpBody = try JSONEncoder().encode(r)
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    if (resp as? HTTPURLResponse)?.statusCode == 429 {
                        cont.yield(.failed("You’ve reached today’s limit. Please come back tomorrow.")); cont.finish(); return
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: "), let d = line.dropFirst(6).data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                        switch obj["type"] as? String {
                        case "delta": cont.yield(.delta(obj["text"] as? String ?? ""))
                        case "done": cont.yield(.done(obj["text"] as? String ?? ""))
                        case "error": cont.yield(.failed(obj["message"] as? String ?? "Something went wrong."))
                        default: break
                        }
                    }
                } catch { cont.yield(.failed(AppModel.friendly(error))) }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    func tutor(text: String, topic: String?, bookId: UUID?, practiceWords: [String]) async throws -> TutorResult {
        struct Body: Encodable { let text: String; let topic: String?; let book_id: String?; let practice_words: [String] }
        let data = try await post("discuss/tutor", Body(text: String(text.prefix(12_000)), topic: topic,
                                                       book_id: bookId?.uuidString.lowercased(),
                                                       practice_words: Array(practiceWords.prefix(40))))
        return try JSONDecoder().decode(TutorResult.self, from: data)
    }

    func writingProgress() async throws -> WritingProgress {
        try JSONDecoder().decode(WritingProgress.self, from: try await get("discuss/progress", []))
    }
}

extension AppModel {
    private static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .custom(AppModel.decodeDate); return d }()

    nonisolated private static func decodeDate(_ d: Decoder) throws -> Date {
        let s = try d.singleValueContainer().decode(String.self)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let x = f.date(from: s) { return x }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s) ?? Date()
    }

    func loadDiscussion(topicId: String) async -> DiscussionRow? {
        guard let data = try? await supabase.from("discussions").select("book_id,topic_id,question,chapter_idx,messages,updated_at")
            .eq("topic_id", value: topicId).limit(1).execute().data,
              let rows = try? Self.iso.decode([DiscussionRow].self, from: data) else { return nil }
        return rows.first
    }

    /// Topic ids the reader has talked about (for the "continue" marks).
    func discussedTopics() async -> Set<String> {
        struct R: Decodable { let topic_id: String }
        guard let data = try? await supabase.from("discussions").select("topic_id").execute().data,
              let rows = try? JSONDecoder().decode([R].self, from: data) else { return [] }
        return Set(rows.map(\.topic_id))
    }

    func saveDiscussion(_ row: DiscussionRow) async {
        guard let uid = supabase.auth.currentUser?.id else { return }
        struct Row: Encodable {
            let user_id: UUID; let book_id: UUID; let topic_id: String; let question: String; let chapter_idx: Int?
            let messages: [DiscussMessage]; let updated_at: Date
        }
        let r = Row(user_id: uid, book_id: row.bookId, topic_id: row.topicId, question: row.question,
                    chapter_idx: row.chapterIdx, messages: row.messages, updated_at: Date())
        _ = try? await supabase.from("discussions").upsert(r, onConflict: "user_id,topic_id").execute()
    }
}
