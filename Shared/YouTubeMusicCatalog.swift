import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct YouTubeMusicCatalog {
    enum Filter: String, CaseIterable, Hashable, Codable, Sendable {
        case all = "All", songs = "Songs", videos = "Videos", albums = "Albums", artists = "Artists"

        var params: String? {
            switch self {
            case .all: return nil
            case .songs: return "EgWKAQIIAWoMEA4QChADEAQQCRAF"
            case .videos: return "EgWKAQIQAWoMEA4QChADEAQQCRAF"
            case .albums: return "EgWKAQIYAWoMEA4QChADEAQQCRAF"
            case .artists: return "EgWKAQIgAWoMEA4QChADEAQQCRAF"
            }
        }
    }

    struct Result: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let title: String
        let subtitle: String
        let thumbnailURL: String?
        let track: Track?
        var top: Bool = false

        init(id: String, title: String, subtitle: String, thumbnailURL: String?, track: Track?, top: Bool = false) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.thumbnailURL = thumbnailURL
            self.track = track
            self.top = top
        }

        init(track: Track) {
            self.init(id: track.videoId, title: track.title,
                      subtitle: YouTubeMusicCatalog.subtitle(kind: "Song", artist: track.artist, duration: track.durationSeconds),
                      thumbnailURL: track.thumbnailURL, track: track)
        }
    }

    struct RadioPage {
        let tracks: [Track]
        let continuation: String?
    }

    struct RadioCursor {
        private(set) var continuation: String?
        private(set) var started = false
        private var seenTokens: Set<String> = []
        var hasMore: Bool { !started || continuation != nil }

        mutating func consume(_ page: RadioPage) {
            started = true
            continuation = page.continuation.flatMap { seenTokens.insert($0).inserted ? $0 : nil }
        }
    }

    func search(_ query: String, filter: Filter) async throws -> [Result] {
        try await Self.parseSearch(request("search", Self.searchBody(query, filter: filter)))
    }

    static func searchBody(_ query: String, filter: Filter) -> [String: String] {
        var body = ["query": query]
        body["params"] = filter.params
        return body
    }

    func radio(seed: String, continuation: String?) async throws -> RadioPage {
        let body = continuation.map { ["continuation": $0] } ?? ["videoId": seed, "playlistId": "RDAMVM\(seed)"]
        return try Self.parseRadio(await request("next", body))
    }

    private func request(_ endpoint: String, _ body: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!,
                                 timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        var payload: [String: Any] = body
        payload["context"] = Self.context()
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    static func context(visitorData: String = "", locale: Locale = .current) -> [String: Any] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        let region: String
        let language: String?
        if #available(macOS 13, iOS 16, watchOS 9, *) {
            region = locale.region?.identifier ?? "TW"
            language = locale.language.languageCode?.identifier
        } else {
            region = locale.regionCode ?? "TW"
            language = locale.languageCode
        }
        let interfaceLanguage = language == "zh" ? (region == "CN" ? "zh-CN" : "zh-TW")
            : (language ?? (region == "TW" ? "zh-TW" : "en"))
        var client = [
            "clientName": "WEB_REMIX", "clientVersion": "1.\(formatter.string(from: Date())).01.00",
            "hl": interfaceLanguage, "gl": region,
            "userAgent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36,gzip(gfe)"
        ]
        if !visitorData.isEmpty { client["visitorData"] = visitorData }
        return ["client": client, "user": ["lockedSafetyMode": false],
                "request": ["useSsl": true, "internalExperimentFlags": [String]()]]
    }

    private typealias Object = [String: Any]

    static func parseSearch(_ data: Data) throws -> [Result] {
        let root = try json(data)
        let contents = root["contents"] as? Object
        let tabs = (contents?["tabbedSearchResultsRenderer"] as? Object)?["tabs"] as? [Object]
        let sectionList = tabs?.compactMap { ($0["tabRenderer"] as? Object)?["content"] as? Object }.first ?? contents
        guard let sections = (sectionList?["sectionListRenderer"] as? Object)?["contents"] as? [Object] else {
            throw URLError(.cannotParseResponse)
        }
        var seen = Set<String>()
        return sections.flatMap { section -> [Result] in
            if let card = section["musicCardShelfRenderer"] as? Object {
                let top = searchRow(card, top: true).map { [$0] } ?? []
                return top + (card["contents"] as? [Object] ?? []).compactMap(responsiveRow)
            }
            let shelf = section["musicShelfRenderer"] as? Object
            let item = section["itemSectionRenderer"] as? Object
            return ((shelf ?? item)?["contents"] as? [Object] ?? []).compactMap(responsiveRow)
        }.filter { seen.insert($0.id).inserted }
    }

    static func parseRadio(_ data: Data) throws -> RadioPage {
        let root = try json(data)
        let continued = (root["continuationContents"] as? Object)?["playlistPanelContinuation"] as? Object
        let next = (root["contents"] as? Object)?["singleColumnMusicWatchNextResultsRenderer"] as? Object
        let tabbed = (next?["tabbedRenderer"] as? Object)?["watchNextTabbedResultsRenderer"] as? Object
        let tabs = tabbed?["tabs"] as? [Object] ?? []
        let panel = tabs.compactMap { tab -> Object? in
            let content = (tab["tabRenderer"] as? Object)?["content"] as? Object
            let queue = (content?["musicQueueRenderer"] as? Object)?["content"] as? Object
            return queue?["playlistPanelRenderer"] as? Object
        }.first
        guard let page = continued ?? panel, let entries = page["contents"] as? [Object] else {
            throw URLError(.cannotParseResponse)
        }
        let tracks = entries.compactMap { entry -> Track? in
            guard let row = entry["playlistPanelVideoRenderer"] as? Object,
                  let id = row["videoId"] as? String,
                  let title = text(runs(row["title"])).nonEmpty else { return nil }
            return track(id, title, text(runs(row["shortBylineText"])),
                         duration(text(runs(row["lengthText"]))), artwork(row))
        }
        let cursors = page["continuations"] as? [Object] ?? []
        let token = cursors.compactMap {
            let cursor = ($0["nextRadioContinuationData"] ?? $0["nextContinuationData"]) as? Object
            return (cursor?["continuation"] as? String)?.nonEmpty
        }.first
        return RadioPage(tracks: tracks, continuation: token)
    }

    private static func responsiveRow(_ item: Object) -> Result? {
        (item["musicResponsiveListItemRenderer"] as? Object).flatMap { searchRow($0, top: false) }
    }

    private static func searchRow(_ row: Object, top: Bool) -> Result? {
        let flex = (row["flexColumns"] as? [Object] ?? []).map {
            runs(($0["musicResponsiveListItemFlexColumnRenderer"] as? Object)?["text"])
        }
        let titleRuns = top ? runs(row["title"]) : (flex.first ?? [])
        guard let title = text(titleRuns).nonEmpty else { return nil }
        let detail = top ? runs(row["subtitle"]) : (flex.dropFirst().first ?? [])
        let endpoint = (titleRuns.first?["navigationEndpoint"] ?? row["onTap"] ?? row["navigationEndpoint"]) as? Object
        let browse = endpoint?["browseEndpoint"] as? Object
        let browseId = browse?["browseId"] as? String
        let overlayContainer = (row[top ? "thumbnailOverlay" : "overlay"] as? Object)
        let overlay = overlayContainer?["musicItemThumbnailOverlayRenderer"] as? Object
        let button = (overlay?["content"] as? Object)?["musicPlayButtonRenderer"] as? Object
        let playEndpoint = button?["playNavigationEndpoint"] as? Object
        let overlayWatch = playEndpoint?["watchEndpoint"] as? Object
        let overlayPlaylistId = (playEndpoint?["watchPlaylistEndpoint"] as? Object)?["playlistId"] as? String
        let directWatch = endpoint?["watchEndpoint"] as? Object
        let watch = directWatch ?? overlayWatch
        let directVideoId = (directWatch?["videoId"] ?? (row["playlistItemData"] as? Object)?["videoId"]) as? String
        let videoId = directVideoId ?? (browseId == nil ? overlayWatch?["videoId"] as? String : nil)
        let thumbnail = artwork(row)
        let details = text(detail).components(separatedBy: " • ")
        if let videoId {
            let config = (watch?["watchEndpointMusicSupportedConfigs"] as? Object)?["watchEndpointMusicConfig"] as? Object
            let type = config?["musicVideoType"] as? String
            let kind = (type == "MUSIC_VIDEO_TYPE_OMV" || type == "MUSIC_VIDEO_TYPE_UGC" || details.first == "Video") ? "Video" : "Song"
            let fixed = (row["fixedColumns"] as? [Object])?.first?["musicResponsiveListItemFixedColumnRenderer"] as? Object
            let length = details.reversed().map(duration).first { $0 > 0 } ?? duration(text(runs(fixed?["text"])))
            let artistRuns = detail.filter {
                let browse = (($0["navigationEndpoint"] as? Object)?["browseEndpoint"] as? Object)
                return (browse?["browseId"] as? String)?.hasPrefix("UC") == true
            }
            let artists = artistRuns.compactMap { $0["text"] as? String }.joined(separator: ", ")
            let artist = artists.nonEmpty ?? details.first { !["Song", "Video"].contains($0) && duration($0) == 0 } ?? ""
            let artistId = ((artistRuns.first?["navigationEndpoint"] as? Object)?["browseEndpoint"] as? Object)?["browseId"] as? String
            let albumRun = (detail + flex.dropFirst(2).flatMap { $0 }).first {
                let endpoint = (($0["navigationEndpoint"] as? Object)?["browseEndpoint"] as? Object)
                guard let id = endpoint?["browseId"] as? String else { return false }
                return id.hasPrefix("MPRE") || id.hasPrefix("OLAK")
            }
            let albumId = ((albumRun?["navigationEndpoint"] as? Object)?["browseEndpoint"] as? Object)?["browseId"] as? String
            guard let track = track(videoId, title, artist, length, thumbnail, artistId: artistId,
                                    album: albumRun?["text"] as? String, albumId: albumId) else { return nil }
            return Result(id: videoId, title: title, subtitle: subtitle(kind: kind, artist: artist, duration: length),
                          thumbnailURL: track.thumbnailURL, track: track, top: top)
        }
        guard let browseId = browseId ?? overlayPlaylistId else { return nil }
        let kind: String
        if browseId.hasPrefix("UC") { kind = "Artist" }
        else if browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK") { kind = "Album" }
        else { return nil }
        let description = details.first == kind ? details.joined(separator: " • ")
            : ([kind] + details.filter { !$0.isEmpty }).joined(separator: " • ")
        return Result(id: browseId, title: title, subtitle: description, thumbnailURL: thumbnail, track: nil, top: top)
    }

    private static func json(_ data: Data) throws -> Object {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object else { throw URLError(.cannotParseResponse) }
        return root
    }

    private static func runs(_ value: Any?) -> [Object] {
        guard let object = value as? Object else { return [] }
        if let simple = object["simpleText"] as? String { return [["text": simple]] }
        return object["runs"] as? [Object] ?? []
    }

    private static func text(_ runs: [Object]) -> String { runs.compactMap { $0["text"] as? String }.joined() }

    private static func duration(_ value: String) -> Int {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0.count <= 3 && Int($0).map { $0 >= 0 } == true }) else { return 0 }
        return parts.compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
    }

    private static func subtitle(kind: String, artist: String, duration: Int) -> String {
        var parts = [kind]
        if !artist.isEmpty { parts.append(artist) }
        if duration > 0 { parts.append(String(format: "%d:%02d", duration / 60, duration % 60)) }
        return parts.joined(separator: " • ")
    }

    private static func artwork(_ row: Object) -> String? {
        let thumb = row["thumbnail"] as? Object
        let renderer = (thumb?["musicThumbnailRenderer"] ?? thumb?["croppedSquareThumbnailRenderer"]) as? Object
        let container = (renderer?["thumbnail"] as? Object) ?? renderer ?? thumb
        let sizes = container?["thumbnails"] as? [Object]
        return sizes?.last?["url"] as? String
    }

    private static func track(_ id: String, _ title: String, _ artist: String, _ duration: Int, _ artwork: String?,
                              artistId: String? = nil, album: String? = nil, albumId: String? = nil) -> Track? {
        guard MusicResolver.validVideoID(id) else { return nil }
        return Track(id: id, videoId: id, title: title, artist: artist, album: album, durationSeconds: duration,
                     thumbnailURL: artwork ?? "https://i.ytimg.com/vi/\(id)/mqdefault.jpg",
                     artistId: artistId, albumId: albumId)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

enum WatchSearchProxy {
    static let messageKey = "ytmPersonalizedSearch"
    private static let requestLimit = 4_096
    private static let replyLimit = 32_000

    struct Request: Codable, Equatable, Sendable {
        let query: String
        let filter: YouTubeMusicCatalog.Filter

        func encoded() -> Data? {
            guard let data = try? JSONEncoder().encode(self), data.count <= WatchSearchProxy.requestLimit else { return nil }
            return data
        }

        static func decode(_ data: Data) -> Self? {
            guard data.count <= WatchSearchProxy.requestLimit,
                  let request = try? JSONDecoder().decode(Self.self, from: data),
                  !request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return request
        }
    }

    static func encodeResults(_ results: [YouTubeMusicCatalog.Result]) -> Data? {
        let encoder = JSONEncoder()
        var bounded = Array(results.prefix(30))
        while let data = try? encoder.encode(bounded) {
            if data.count <= replyLimit { return data }
            guard !bounded.isEmpty else { return nil }
            bounded.removeLast()
            if bounded.isEmpty { return nil }
        }
        return nil
    }

    @MainActor
    static func search(
        phone: () async -> Data?,
        anonymous: () async throws -> [YouTubeMusicCatalog.Result]
    ) async throws -> (results: [YouTubeMusicCatalog.Result], personalized: Bool) {
        try Task.checkCancellation()
        let data = await phone()
        try Task.checkCancellation()
        if let data, data.count <= replyLimit,
           let results = try? JSONDecoder().decode([YouTubeMusicCatalog.Result].self, from: data) {
            return (results, true)
        }
        return (try await anonymous(), false)
    }

    @MainActor
    static func reply(
        timeoutNanoseconds: UInt64 = 4_000_000_000,
        send: (@escaping @Sendable (Data?) -> Void) -> Void
    ) async -> Data? {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let timer = Task {
            try await Task.sleep(nanoseconds: timeoutNanoseconds)
            continuation.finish()
        }
        defer {
            timer.cancel()
            continuation.finish()
        }
        send { data in
            if let data { continuation.yield(data) }
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}
