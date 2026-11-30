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
    enum CodingKeys: String, CodingKey {
        case word, meaning, etymology, similar, examples, translation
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
    enum CodingKeys: String, CodingKey {
        case id, word, card, sentence
        case bookId = "book_id", imagePath = "image_path", createdAt = "created_at"
    }
}

extension API {
    func wordCard(_ word: String, sentence: String?, bookId: UUID?, language: String?) async throws -> WordCard {
        struct Body: Encodable { let word: String; let sentence: String?; let book_id: String?; let language: String? }
        struct R: Decodable { let card: WordCard }
        let data = try await post("words/card", Body(word: word, sentence: sentence.map { String($0.prefix(1000)) },
                                                     book_id: bookId?.uuidString.lowercased(), language: language))
        return try JSONDecoder().decode(R.self, from: data).card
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
