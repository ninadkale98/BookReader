import Foundation

struct ChatImage: Codable, Hashable { let path: String; var scene: String? }

struct ChatMessage: Codable, Identifiable, Hashable {
    var id: UUID
    var role: String            // user | assistant
    var content: String
    var sceneN: Int?
    var quote: String?
    var images: [ChatImage]?
    var createdAt: Date
    enum CodingKeys: String, CodingKey {
        case id, role, content, quote, images
        case sceneN = "scene_n", createdAt = "created_at"
    }
}

/// Server-sent events from POST /chat.
enum ChatEvent {
    case delta(String)
    case tool(String)
    case image(String)
    case done(String)
    case failed(String)
}

extension API {
    func transcribe(_ wav: Data, bookId: UUID?) async throws -> String {
        var c = URLComponents(url: Config.apiURL.appending(path: "transcribe"), resolvingAgainstBaseURL: false)!
        if let bookId { c.queryItems = [URLQueryItem(name: "book_id", value: bookId.uuidString.lowercased())] }
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
        let boundary = "hb-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"q.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        let (data, resp) = try await URLSession.shared.upload(for: req, from: body)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure(message: "Couldn’t hear that — please try again.")
        }
        struct R: Decodable { let text: String }
        return try JSONDecoder().decode(R.self, from: data).text
    }

    struct ChatRequest: Encodable {
        let message: String
        let book_id: String
        let focus_from: Int
        let focus_to: Int
        let quote: String?
        let simpler: Bool
        var answer_language: String? = nil     // Translate → "my language"
        var talk: Bool = false                 // Talk mode: spoken-style answer
    }

    func chat(_ r: ChatRequest) -> AsyncStream<ChatEvent> {
        AsyncStream { cont in
            let task = Task {
                do {
                    var req = URLRequest(url: Config.apiURL.appending(path: "chat"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = 120
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
                    req.httpBody = try JSONEncoder().encode(r)
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    if let http = resp as? HTTPURLResponse, http.statusCode == 429 {
                        cont.yield(.failed("You’ve reached today’s limit. Please come back tomorrow.")); cont.finish(); return
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: "), let d = line.dropFirst(6).data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                        switch obj["type"] as? String {
                        case "delta": cont.yield(.delta(obj["text"] as? String ?? ""))
                        case "tool": cont.yield(.tool(obj["label"] as? String ?? "Working…"))
                        case "image": if let p = obj["path"] as? String { cont.yield(.image(p)) }
                        case "done": cont.yield(.done(obj["text"] as? String ?? ""))
                        case "error": cont.yield(.failed(obj["message"] as? String ?? "Something went wrong."))
                        default: break
                        }
                    }
                } catch {
                    cont.yield(.failed(AppModel.friendly(error)))
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

extension AppModel {
    func chatHistory(book: UUID) async -> [ChatMessage] {
        (try? await supabase.from("chat_messages")
            .select("id,role,content,scene_n,quote,images,created_at")
            .eq("book_id", value: book.uuidString).order("created_at", ascending: true)
            .limit(200).execute().value) ?? []
    }
}
