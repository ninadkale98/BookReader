import Foundation

/// Our backend (bookreader-api.fly.dev): accounts, upload, and (milestone 2) voice + chat.
struct API {
    struct Failure: Error { let message: String }
    unowned let model: AppModel

    func createSilentAccount() async throws -> Credentials {
        var req = URLRequest(url: Config.apiURL.appending(path: "account/silent"))
        req.httpMethod = "POST"
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data)
        struct R: Decodable { let email: String; let password: String }
        let r = try JSONDecoder().decode(R.self, from: data)
        return Credentials(email: r.email, password: r.password)
    }

    /// Upload a PDF → the book row (status "queued", or an existing book if the same file was added before).
    func upload(pdf: Data, filename: String) async throws -> Book {
        var req = URLRequest(url: Config.apiURL.appending(path: "books"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
        let boundary = "hb-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: application/pdf\r\n\r\n".data(using: .utf8)!)
        body.append(pdf)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        let (data, resp) = try await URLSession.shared.upload(for: req, from: body)
        try check(resp, data)
        struct R: Decodable { let book: Book }
        return try Self.decoder.decode(R.self, from: data).book
    }

    func book(_ id: UUID) async throws -> Book {
        var req = URLRequest(url: Config.apiURL.appending(path: "books/\(id.uuidString.lowercased())"))
        req.setValue("Bearer \(try await model.accessToken())", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp, data)
        return try Self.decoder.decode(Book.self, from: data)
    }

    private func check(_ resp: URLResponse, _ data: Data) throws {
        guard let http = resp as? HTTPURLResponse else { throw Failure(message: "No response from server.") }
        guard (200..<300).contains(http.statusCode) else {
            struct E: Decodable { let detail: String? }
            let detail = (try? JSONDecoder().decode(E.self, from: data))?.detail
            throw Failure(message: detail ?? "Server error (\(http.statusCode)). Please try again.")
        }
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            for f in [ISO8601DateFormatter.Options.withInternetDateTime.union(.withFractionalSeconds), .withInternetDateTime] {
                let fmt = ISO8601DateFormatter(); fmt.formatOptions = f
                if let d = fmt.date(from: s) { return d }
            }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "bad date \(s)"))
        }
        return d
    }()
}
