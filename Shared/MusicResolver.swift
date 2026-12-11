import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ResolverFormat: Codable, Hashable, Sendable, Identifiable {
    let itag: String
    let bitrate: Int
    let ext: String
    let mime: String?
    let streamPath: String?

    var id: String { itag }
    var label: String { "\(ext == "m4a" ? "AAC" : ext.uppercased()) · \(Int((Double(bitrate) / 1000).rounded())) kbps" }
}

struct ResolverCatalog: Decodable, Sendable {
    let formats: [ResolverFormat]

    private enum CodingKeys: String, CodingKey { case formats }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let alternatives = try fields.decodeIfPresent([ResolverFormat].self, forKey: .formats) ?? []
        let primary = try? ResolverFormat(from: decoder)
        if alternatives.isEmpty, primary == nil {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No audio formats"))
        }
        var seen = Set<String>()
        formats = ([primary].compactMap { $0 } + alternatives)
            .filter { $0.bitrate > 0 && $0.streamPath != nil && seen.insert($0.id).inserted }
            .sorted { $0.bitrate > $1.bitrate }
    }

    func preferred(_ itag: String) -> ResolverFormat? {
        formats.first(where: { $0.itag == itag }) ?? formats.first
    }
}

struct MusicResolver: Sendable {
    static let defaultURL = URL(string: "https://music.598787.xyz")!
    let baseURL: URL

    static func validatedBaseURL(_ text: String) -> URL? {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }

    static func validVideoID(_ id: String) -> Bool {
        id.utf8.count == 11 && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func search(_ query: String) async throws -> [Track] {
        let response: SearchResponse = try await get("search", key: "q", value: String(query.prefix(300)))
        var seen = Set<String>()
        return response.tracks.compactMap {
            guard Self.validVideoID($0.videoId), seen.insert($0.videoId).inserted else { return nil }
            let duration = $0.duration ?? 0
            return Track(id: $0.videoId, videoId: $0.videoId, title: $0.title, artist: $0.artist ?? "",
                         album: $0.album, durationSeconds: duration.isFinite && (0..<100_000).contains(duration) ? Int(duration) : 0,
                         thumbnailURL: $0.thumbnailURL ?? "https://i.ytimg.com/vi/\($0.videoId)/mqdefault.jpg")
        }
    }

    func resolve(_ id: String) async throws -> ResolverCatalog {
        try await get("resolve", key: "v", value: id)
    }

    func streamURL(_ id: String, format: ResolverFormat? = nil) -> URL? {
        guard Self.validVideoID(id) else { return nil }
        guard let format else { return endpoint("stream", key: "v", value: id) }
        guard let path = format.streamPath, path.hasPrefix("/"), !path.hasPrefix("//"),
              let url = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              url.scheme == baseURL.scheme, url.host == baseURL.host, url.port == baseURL.port else { return nil }
        return url
    }

    private func endpoint(_ path: String, key: String, value: String) -> URL? {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: key, value: value)]
        return components?.url
    }

    private func get<T: Decodable>(_ path: String, key: String, value: String) async throws -> T {
        guard let url = endpoint(path, key: key, value: value) else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 25))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct SearchResponse: Decodable {
        struct Result: Decodable {
            let videoId: String
            let title: String
            let artist: String?
            let album: String?
            let duration: Double?
            let thumbnailURL: String?
        }
        let tracks: [Result]
    }
}

enum StreamingQueue {
    static func availableIndices(in indices: Range<Int>, excluding suspended: [Int]) -> [Int] {
        let excluded = Set(suspended)
        return indices.filter { !excluded.contains($0) }
    }

    static func additions(from candidates: [Track], excluding existing: Set<String>, limit: Int) -> [Track] {
        guard limit > 0 else { return [] }
        var seen = existing
        var additions: [Track] = []
        for candidate in candidates where seen.insert(candidate.videoId).inserted {
            additions.append(candidate)
            if additions.count == limit { break }
        }
        return additions
    }
}

struct StreamCacheBookkeeping: Sendable {
    private(set) var pending: Set<String> = []

    mutating func begin(_ id: String, isCached: Bool) -> Bool {
        !isCached && pending.insert(id).inserted
    }

    mutating func finish(_ id: String) { pending.remove(id) }

    static func accepts(status: Int, mime: String?, bytes: Int, expectedBytes: Int64) -> Bool {
        status == 200 && mime == "audio/mp4" && AudioFileGate.isValid(sizeBytes: bytes)
            && (expectedBytes < 0 || Int64(bytes) == expectedBytes)
    }
}
