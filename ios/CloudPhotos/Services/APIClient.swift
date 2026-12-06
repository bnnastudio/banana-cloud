import Foundation

struct APIClient: Sendable {
    let server: URL
    var token: String?
    var userID: String? = nil

    // Ephemeral networking avoids writing private image responses to the shared URL cache.
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 24 * 3600
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func validateServer(_ text: String) throws -> URL {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else {
            throw CloudError.message("Enter the server address, for example https://photos.example.com or http://raspberrypi.local:8000. Include only the address and port.")
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        let privateIP = octets.count == 4 && octets.allSatisfy { (0...255).contains($0) } && (
            octets[0] == 10 || octets[0] == 127 ||
            (octets[0] == 192 && octets[1] == 168) ||
            (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 100 && (64...127).contains(octets[1])))
        let local = privateIP || host == "::1" || host == "localhost" || host.hasSuffix(".local") || !host.contains(".") && !host.contains(":")
        guard scheme == "https" || local else {
            throw CloudError.message("Use HTTPS for a public server. HTTP is allowed only for a trusted local network address.")
        }
        return url
    }

    func url(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false),
              let relative = URLComponents(string: path), relative.scheme == nil, relative.host == nil,
              path.hasPrefix("/") else { throw URLError(.badURL) }
        parts.path = relative.path
        let parameters = (relative.queryItems ?? []) + query
        parts.queryItems = parameters.isEmpty ? nil : parameters
        guard let url = parts.url else { throw URLError(.badURL) }
        return url
    }

    func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil) throws -> URLRequest {
        var result = URLRequest(url: try url(path, query: query))
        result.httpMethod = method
        result.httpBody = body
        if body != nil { result.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { result.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return result
    }

    static func decoder() -> JSONDecoder {
        let result = JSONDecoder()
        result.keyDecodingStrategy = .convertFromSnakeCase
        let formatter = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions.insert(.withFractionalSeconds)
        result.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = formatter.date(from: text) { return date }
            if let date = fractional.date(from: text) { return date }
            throw CloudError.message("The server returned an invalid date.")
        }
        return result
    }

    static func check(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw CloudError.unauthorized }
            if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = json["detail"] as? String { throw CloudError.message(detail) }
            throw CloudError.message("Server request failed (\(http.statusCode)). Check the server address and connection.")
        }
    }

    func fetch<T: Decodable>(_ path: String, method: String = "GET", query: [URLQueryItem] = [], json: [String: Any]? = nil) async throws -> T {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await Self.session.data(for: request(path, method: method, query: query, body: body))
        try Self.check(response, data: data)
        return try Self.decoder().decode(T.self, from: data)
    }

    func perform(_ path: String, method: String, json: [String: Any]? = nil) async throws {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await Self.session.data(for: request(path, method: method, body: body))
        try Self.check(response, data: data)
    }

    func allMedia(albumId: String? = nil, scope: LibraryScope = .personal) async throws -> [Media] {
        var result: [Media] = []
        var offset: Int? = 0
        while let current = offset {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "offset", value: String(current))]
            if let albumId { query.append(URLQueryItem(name: "album_id", value: albumId)) }
            let page: MediaPage = try await fetch(scope == .family ? "/api/family/library" : "/api/media", query: query)
            result.append(contentsOf: page.items)
            offset = page.nextOffset
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    func allFiles(parentID: String?) async throws -> [CloudFile] {
        var result: [CloudFile] = []
        var offset: Int? = 0
        while let current = offset {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "offset", value: String(current))]
            if let parentID { query.append(URLQueryItem(name: "parent_id", value: parentID)) }
            let page: FilePage = try await fetch("/api/files", query: query)
            result.append(contentsOf: page.items)
            offset = page.nextOffset
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    func downloadFile(_ item: CloudFile) async throws -> URL {
        let (temp, response) = try await Self.session.download(for: request("/api/files/\(item.id)/download"))
        try Self.check(response)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent((item.name as NSString).lastPathComponent)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    func upload(file: URL, hash: String, progress: UploadProgressDelegate) async throws -> UploadResponse {
        let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        var query = [URLQueryItem(name: "filename", value: file.lastPathComponent), URLQueryItem(name: "sha256", value: hash)]
        if let date { query.append(URLQueryItem(name: "captured_at", value: ISO8601DateFormatter().string(from: date))) }
        var upload = try request("/api/media/upload", method: "POST", query: query)
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await Self.session.upload(for: upload, fromFile: file, delegate: progress)
        try Self.check(response, data: data)
        return try Self.decoder().decode(UploadResponse.self, from: data)
    }

    func download(_ item: Media) async throws -> URL {
        let (temp, response) = try await Self.session.download(for: request("/api/media/\(item.id)/original"))
        try Self.check(response)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent((item.filename as NSString).lastPathComponent)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }
}

final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let onProgress: @MainActor (Double) -> Void
    init(onProgress: @escaping @MainActor (Double) -> Void) { self.onProgress = onProgress }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        Task { @MainActor in onProgress(fraction) }
    }
}
