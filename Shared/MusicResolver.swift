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

    static func accepts(status: Int, mime: String?, bytes: Int, expectedBytes: Int64, contentRange: String? = nil) -> Bool {
        guard mime == "audio/mp4", AudioFileGate.isValid(sizeBytes: bytes) else { return false }
        if status == 200 {
            return expectedBytes < 0 || Int64(bytes) == expectedBytes
        }
        if status == 206, let contentRange {
            return isCompleteContentRange(contentRange, bytes: bytes)
                && (expectedBytes < 0 || Int64(bytes) == expectedBytes)
        }
        return false
    }

    /// Returns true only when `Content-Range` proves the entire file from byte 0
    /// through `total - 1` was delivered (used for `Range: bytes=0-` downloads).
    static func isCompleteContentRange(_ header: String, bytes: Int) -> Bool {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return false }
        let spec = trimmed.dropFirst(6)
        let parts = spec.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let total = Int(parts[1]), total == bytes, total > 0 else { return false }
        let bounds = parts[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]) else { return false }
        return start == 0 && end == total - 1
    }
}

struct DirectStreamResult: Sendable, Equatable {
    let url: URL
    let durationSeconds: Double?
}

/// Resolves direct YouTube `audio/mp4` (AAC) stream URLs via the anonymous VISIONOS
/// innertube client. Unlike `music.598787.xyz` (which enforces `premium-aac-only`
/// >= 240 kbps and returns HTTP 502 on covers, YouTube Videos, and many Japanese
/// songs), VISIONOS returns direct `googlevideo.com` AAC streams (`itag=140` / `139`)
/// in ~150 ms with `moov`+`mdat` in the first 3 KB.
actor DirectStreamResolver {
    static let shared = DirectStreamResolver()

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let defaultTTL: TimeInterval = 2 * 60 * 60

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 18
        config.httpMaximumConnectionsPerHost = 4
        #if os(watchOS) || os(iOS)
        config.networkServiceType = .avStreaming
        #endif
        return URLSession(configuration: config)
    }()

    private struct CachedEntry {
        let result: DirectStreamResult
        let expiresAt: Date
    }

    private var visitorData = ""
    private var visitorDataTask: Task<String, Never>?
    private var cache: [String: CachedEntry] = [:]
    private var inFlight: [String: Task<DirectStreamResult?, Never>] = [:]

    /// Prefer direct VISIONOS streaming when using the default resolver with no
    /// explicit format override: it starts ~10x faster on cold tracks and plays
    /// covers, videos, and Japanese songs that the default resolver rejects with 502.
    nonisolated static func preferDirectStream(formatID: String, baseURL: URL) -> Bool {
        formatID.isEmpty && baseURL == MusicResolver.defaultURL
    }

    nonisolated static func isGoogleVideoHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
    }

    /// Pre-fetch `visitorData` on app launch so the first track tap doesn't block
    /// waiting for the YouTube homepage HTML.
    func warmUp() async {
        _ = await ensureVisitorData()
    }

    func resolve(_ videoId: String) async -> URL? {
        await resolveStream(videoId)?.url
    }

    func resolveStream(_ videoId: String) async -> DirectStreamResult? {
        guard MusicResolver.validVideoID(videoId) else { return nil }
        let now = Date()
        if let cached = cache[videoId], cached.expiresAt > now {
            return cached.result
        }
        cache.removeValue(forKey: videoId)
        if let existing = inFlight[videoId] {
            return await existing.value
        }
        let task = Task<DirectStreamResult?, Never> { [self] in
            await self.fetchWithRetry(videoId: videoId)
        }
        inFlight[videoId] = task
        let result = await task.value
        inFlight.removeValue(forKey: videoId)
        if let result {
            let now = Date()
            let expiry = Self.expiryDate(for: result.url, now: now)
            if expiry > now {
                cache[videoId] = CachedEntry(result: result, expiresAt: expiry)
                if cache.count > 64 {
                    cache = cache.filter { $0.value.expiresAt > now }
                }
            }
        }
        return result
    }

    func prefetch(_ videoId: String) {
        guard MusicResolver.validVideoID(videoId) else { return }
        if let cached = cache[videoId], cached.expiresAt > Date() { return }
        if inFlight[videoId] != nil { return }
        Task { _ = await self.resolveStream(videoId) }
    }

    func invalidate(_ videoId: String) {
        cache.removeValue(forKey: videoId)
    }

    private func ensureVisitorData() async -> String {
        if !visitorData.isEmpty { return visitorData }
        if let existing = visitorDataTask { return await existing.value }
        let task = Task<String, Never> { [self] in
            await self.fetchVisitorData()
        }
        visitorDataTask = task
        let fetched = await task.value
        visitorDataTask = nil
        if !fetched.isEmpty { visitorData = fetched }
        return visitorData
    }

    private func fetchWithRetry(videoId: String) async -> DirectStreamResult? {
        if let result = await fetchOnce(videoId: videoId) {
            return result
        }
        visitorData = ""
        return await fetchOnce(videoId: videoId)
    }

    private func fetchOnce(videoId: String) async -> DirectStreamResult? {
        let currentVisitorData = await ensureVisitorData()
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            return nil
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("101", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue("1.02", forHTTPHeaderField: "X-Youtube-Client-Version")
        var client: [String: Any] = [
            "clientName": "VISIONOS",
            "clientVersion": "1.02",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice17,1",
            "osName": "visionOS",
            "osVersion": "26.5.23O471",
            "userAgent": Self.userAgent,
            "hl": "en",
        ]
        if !currentVisitorData.isEmpty {
            client["visitorData"] = currentVisitorData
            request.setValue(currentVisitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": client],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        request.httpBody = httpBody
        guard let (data, response) = try? await Self.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        if visitorData.isEmpty, let respVisitor = Self.extractResponseVisitorData(from: data) {
            visitorData = respVisitor
        }
        return Self.pickBestAudioStream(from: data)
    }

    private func fetchVisitorData() async -> String {
        guard let url = URL(string: "https://www.youtube.com/") else { return "" }
        var page = URLRequest(url: url)
        page.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        page.setValue("SOCS=CAI", forHTTPHeaderField: "Cookie")
        guard let (data, _) = try? await Self.session.data(for: page),
              let html = String(data: data, encoding: .utf8) else { return "" }
        return Self.extractVisitorData(from: html) ?? ""
    }

    nonisolated static func extractVisitorData(from html: String) -> String? {
        let marker = "\"VISITOR_DATA\":\""
        guard let start = html.range(of: marker)?.upperBound,
              let end = html[start...].firstIndex(of: "\"") else { return nil }
        let value = String(html[start..<end])
        return value.isEmpty ? nil : value
    }

    nonisolated static func extractResponseVisitorData(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ctx = json["responseContext"] as? [String: Any],
              let vd = ctx["visitorData"] as? String, !vd.isEmpty else { return nil }
        return vd
    }

    /// Selects the highest-bitrate `audio/mp4` stream from a YouTube `/player` response,
    /// preferring the original/default audio track on multi-language (auto-dubbed) videos.
    nonisolated static func pickBestAudioURL(from data: Data) -> URL? {
        pickBestAudioStream(from: data)?.url
    }

    nonisolated static func pickBestAudioStream(from data: Data) -> DirectStreamResult? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let playability = json["playabilityStatus"] as? [String: Any],
              playability["status"] as? String == "OK",
              let streaming = json["streamingData"] as? [String: Any],
              let adaptive = streaming["adaptiveFormats"] as? [[String: Any]] else {
            return nil
        }
        let aacFormats = adaptive.filter {
            ($0["mimeType"] as? String ?? "").hasPrefix("audio/mp4") && ($0["url"] as? String) != nil
        }
        guard !aacFormats.isEmpty else { return nil }
        let primaryTracks = aacFormats.filter { format in
            guard let track = format["audioTrack"] as? [String: Any] else { return true }
            return (track["audioIsDefault"] as? Bool) == true
        }
        let pool = primaryTracks.isEmpty ? aacFormats : primaryTracks
        let best = pool.max { ($0["bitrate"] as? Int ?? 0) < ($1["bitrate"] as? Int ?? 0) }
        guard let best, let rawURL = best["url"] as? String, let url = makeURL(rawURL) else { return nil }
        let durationSeconds = extractDurationSeconds(format: best, root: json)
        return DirectStreamResult(url: url, durationSeconds: durationSeconds)
    }

    nonisolated private static func extractDurationSeconds(format: [String: Any], root: [String: Any]) -> Double? {
        if let ms = parseNumeric(format["approxDurationMs"]), ms > 0 {
            let secs = ms / 1000.0
            if secs.isFinite && secs > 0 && secs < 100_000 { return secs }
        }
        if let details = root["videoDetails"] as? [String: Any],
           let secs = parseNumeric(details["lengthSeconds"]),
           secs.isFinite && secs > 0 && secs < 100_000 {
            return secs
        }
        return nil
    }

    nonisolated private static func parseNumeric(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String { return Double(s) }
        return nil
    }

    nonisolated static func makeURL(_ raw: String) -> URL? {
        if let url = URL(string: raw) { return url }
        let cleaned = raw
            .replacingOccurrences(of: "|", with: "%7C")
            .replacingOccurrences(of: " ", with: "%20")
        return URL(string: cleaned)
    }

    nonisolated static func expiryDate(for url: URL, now: Date) -> Date {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let raw = items.first(where: { $0.name == "expire" })?.value,
           let epoch = TimeInterval(raw) {
            let safe = Date(timeIntervalSince1970: epoch - 300)
            return min(safe, now.addingTimeInterval(defaultTTL))
        }
        return now.addingTimeInterval(defaultTTL)
    }
}
