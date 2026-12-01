import Foundation

/// A word card (docs/READER_V2.md): made by the backend once per word + language, shared; saved per reader.
struct WordCard: Codable, Hashable {
    var word: String
    var partOfSpeech: String?
    var meaning: String?
    var inContext: String?
    var etymology: String?
    var similar: [String]?
    var examples: [String]?
    var translation: String?
    var imagePath: String?
    var imageCaption: String?       // "In the picture, … — that's what X means"
    var liked: Bool?                // a reader liked this shared card: it's kept for everyone
    enum CodingKeys: String, CodingKey {
        case word, meaning, etymology, similar, examples, translation, liked
        case partOfSpeech = "part_of_speech", inContext = "in_context", imagePath = "image_path"
        case imageCaption = "image_caption"
    }
}

struct SavedWord: Codable, Identifiable, Hashable {
    let id: UUID
    var word: String
    var card: WordCard
    var sentence: String?
    var bookId: UUID?
    var imagePath: String?
    var createdAt: Date
    var known: Int? = 0
    var learning: Int? = 0
    var lastPracticed: Date? = nil
    enum CodingKeys: String, CodingKey {
        case id, word, card, sentence, known, learning
        case bookId = "book_id", imagePath = "image_path", createdAt = "created_at", lastPracticed = "last_practiced"
    }
    /// Practice order: still-learning and never-practised words first.
    var practiceScore: Int { (known ?? 0) * 2 - (learning ?? 0) * 3 }
}

extension API {
    func wordCard(_ word: String, sentence: String?, bookId: UUID?, language: String?) async throws -> WordCard {
        struct Body: Encodable { let word: String; let sentence: String?; let book_id: String?; let language: String? }
        struct R: Decodable { let card: WordCard }
        let data = try await post("words/card", Body(word: word, sentence: sentence.map { String($0.prefix(1000)) },
                                                     book_id: bookId?.uuidString.lowercased(), language: language))
        return try JSONDecoder().decode(R.self, from: data).card
    }

    /// 👍 keeps the shared card for everyone; 👎 (on a card nobody liked) has a new one made → true if remade.
    func wordCardVote(_ word: String, language: String?, like: Bool) async throws -> Bool {
        struct Body: Encodable { let word: String; let language: String?; let vote: String }
        struct R: Decodable { let remade: Bool }
        let data = try await post("words/card/vote", Body(word: word, language: language, vote: like ? "like" : "dislike"))
        return try JSONDecoder().decode(R.self, from: data).remade
    }

    /// The word spoken by Vincent (made once, shared) → storage path of a WAV.
    /// Words v2: fresh fill-the-gap / word-around cards for the next words of a list (one AI call per batch).
    struct FeedRequest: Encodable { let word: String; let meaning: String?; let kind: String; let recent: [String] }
    struct FeedResponse: Decodable {
        let word: String
        let kind: String
        let sentence: String?
        let answer: String?
        let options: [String]?
        let partners: [String]?
        let similar: [String]?
        let opposite: [String]?
        let register: String?
        let confusing: String?
        let simpler: String?
    }
    func wordFeed(situation: String?, items: [FeedRequest]) async throws -> [FeedResponse] {
        struct Body: Encodable { let situation: String?; let items: [FeedRequest] }
        struct R: Decodable { let cards: [FeedResponse] }
        return try JSONDecoder().decode(R.self, from: try await post("words/feed", Body(situation: situation, items: items))).cards
    }

    /// Words v2: talk with Vincent about one word or a list (streamed like /chat).
    struct TalkWord: Encodable { let word: String; let meaning: String? }
    struct TalkLine: Encodable { let role: String; let text: String }
    struct WordTalkRequest: Encodable {
        let mode: String; let words: [TalkWord]; let situation: String?; let history: [TalkLine]; let message: String?
    }
    func wordTalk(_ r: WordTalkRequest) -> AsyncStream<ChatEvent> {
        AsyncStream { cont in
            let task = Task {
                do {
                    var req = URLRequest(url: Config.apiURL.appending(path: "words/talk"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = 60
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
                    req.httpBody = try JSONEncoder().encode(r)
                    let (bytes, _) = try await URLSession.shared.bytes(for: req)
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
    struct TalkSummary: Decodable {
        let usedWell: [String]; let note: String?
        enum CodingKeys: String, CodingKey { case note; case usedWell = "used_well" }
    }
    func wordTalkSummary(words: [TalkWord], transcript: [TalkLine]) async throws -> TalkSummary {
        struct Body: Encodable { let words: [TalkWord]; let transcript: [TalkLine] }
        return try JSONDecoder().decode(TalkSummary.self, from: try await post("words/talk/summary", Body(words: words, transcript: transcript)))
    }

    func wordSay(_ word: String) async throws -> String {
        var c = URLComponents(url: Config.apiURL.appending(path: "words/say"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "word", value: word)]
        var req = URLRequest(url: c.url!)
        req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(message: "Couldn’t say this word.") }
        struct R: Decodable { let path: String }
        return try JSONDecoder().decode(R.self, from: data).path
    }

    func wordImage(_ word: String, sentence: String?) async throws -> (path: String, caption: String?) {
        struct Body: Encodable { let word: String; let sentence: String? }
        struct R: Decodable { let path: String; let caption: String? }
        let data = try await post("words/image", Body(word: word, sentence: sentence.map { String($0.prefix(1000)) }))
        let r = try JSONDecoder().decode(R.self, from: data)
        return (r.path, r.caption)
    }

    private func post<B: Encodable>(_ path: String, _ body: B) async throws -> Data {
        var req = URLRequest(url: Config.apiURL.appending(path: path))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            if (resp as? HTTPURLResponse)?.statusCode == 429 { throw Failure(message: "You’ve reached today’s limit. Please come back tomorrow.") }
            throw Failure(message: "Couldn’t load this word. Please try again.")
        }
        return data
    }
}

/// Languages offered for "my language" (Translate + word cards).
enum Languages {
    static let all = ["Hindi", "Marathi", "Gujarati", "Bengali", "Tamil", "Telugu", "Kannada", "Malayalam", "Punjabi",
                      "Urdu", "Spanish", "French", "German", "Portuguese", "Italian", "Russian", "Arabic", "Chinese",
                      "Japanese", "Korean", "Indonesian", "Turkish", "Vietnamese", "Thai"]
}

/// Narration clip for one paragraph (backend/scripts/narrate.py): audio + word timings.
struct NarrationClip: Codable, Hashable {
    let n: Int
    let path: String
    let duration: Double
    let words: [[Int]]          // [start_ms, end_ms, char_offset, char_len] in the paragraph's text
}

// MARK: - Story so far (recap + people) and Easy English
struct StorySoFar: Decodable {
    struct Person: Decodable, Hashable { let name: String; let who: String }
    let recap: String?
    let isStory: Bool
    let people: [Person]
    let uptoN: Int?
    enum CodingKeys: String, CodingKey { case recap, people; case isStory = "is_story", uptoN = "upto_n" }
}

struct Bookmark: Codable, Identifiable, Hashable {
    let id: UUID
    let bookId: UUID
    let n: Int
    let lineStart: Int
    let excerpt: String
    let createdAt: Date
    enum CodingKeys: String, CodingKey {
        case id, n, excerpt
        case bookId = "book_id", lineStart = "line_start", createdAt = "created_at"
    }
}

extension API {
    private func get(_ path: String, _ query: [URLQueryItem]) async throws -> Data {
        var c = URLComponents(url: Config.apiURL.appending(path: path), resolvingAgainstBaseURL: false)!
        c.queryItems = query
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = 90
        req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            if (resp as? HTTPURLResponse)?.statusCode == 429 { throw Failure(message: "You’ve reached today’s limit. Please come back tomorrow.") }
            throw Failure(message: "Couldn’t load this. Please try again.")
        }
        return data
    }

    /// "Previously…" + People, up to paragraph n (spoiler-free).
    func storySoFar(book: UUID, n: Int) async throws -> StorySoFar {
        let data = try await get("books/\(book.uuidString.lowercased())/so-far", [URLQueryItem(name: "n", value: String(n))])
        return try JSONDecoder().decode(StorySoFar.self, from: data)
    }

    /// A simpler version of paragraph n.
    func easy(book: UUID, n: Int) async throws -> String {
        struct R: Decodable { let easy: String }
        let data = try await get("books/\(book.uuidString.lowercased())/easy", [URLQueryItem(name: "n", value: String(n))])
        return try JSONDecoder().decode(R.self, from: data).easy
    }
}
