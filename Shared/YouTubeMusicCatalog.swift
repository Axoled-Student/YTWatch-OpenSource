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

    func searchSuggestions(_ query: String) async throws -> [String] {
        Self.parseSearchSuggestions(try await request("music/get_search_suggestions", ["input": query]))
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

    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpMaximumConnectionsPerHost = 4
        #if os(watchOS) || os(iOS)
        config.networkServiceType = .avStreaming
        #endif
        return URLSession(configuration: config)
    }()

    private func request(_ endpoint: String, _ body: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!,
                                 timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.acceptLanguageHeader(), forHTTPHeaderField: "Accept-Language")
        var payload: [String: Any] = body
        payload["context"] = Self.context()
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await Self.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    static func localeComponents(for locale: Locale = .current) -> (language: String, region: String) {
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
        return (interfaceLanguage, region)
    }

    static func acceptLanguageHeader(for locale: Locale = .current) -> String {
        let language = localeComponents(for: locale).language
        if language == "en" { return "en-US,en;q=0.9" }
        let base = language.split(separator: "-").first.map(String.init)
        if let base, base != language {
            return "\(language),\(base);q=0.9,en;q=0.8"
        }
        return "\(language),en;q=0.8"
    }

    static func context(visitorData: String = "", locale: Locale = .current) -> [String: Any] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        let (interfaceLanguage, region) = localeComponents(for: locale)
        var client = [
            "clientName": "WEB_REMIX", "clientVersion": "1.\(formatter.string(from: Date())).01.00",
            "hl": interfaceLanguage, "gl": region,
            "userAgent": "\(desktopUserAgent),gzip(gfe)"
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
        let selectedContent = tabs?.first { ($0["tabRenderer"] as? Object)?["selected"] as? Bool == true }
            .flatMap { ($0["tabRenderer"] as? Object)?["content"] as? Object }
        let sectionList = selectedContent
            ?? tabs?.compactMap { ($0["tabRenderer"] as? Object)?["content"] as? Object }.first
            ?? contents
        guard let sections = (sectionList?["sectionListRenderer"] as? Object)?["contents"] as? [Object] else {
            throw URLError(.cannotParseResponse)
        }
        var primary: [Result] = []
        var deferred: [Result] = []
        for section in sections {
            if let card = section["musicCardShelfRenderer"] as? Object {
                let top = searchRow(card, top: true)
                if let top { primary.append(top) }
                let fallbackArtist = (top?.track == nil && top?.id.hasPrefix("UC") == true) ? top?.title : nil
                var seenMessage = false
                for item in card["contents"] as? [Object] ?? [] {
                    if item["messageRenderer"] != nil {
                        seenMessage = true
                        continue
                    }
                    guard let row = item["musicResponsiveListItemRenderer"] as? Object,
                          let parsed = searchRow(row, top: false, fallbackArtist: seenMessage ? nil : fallbackArtist) else { continue }
                    if seenMessage { deferred.append(parsed) } else { primary.append(parsed) }
                }
            } else {
                let shelf = section["musicShelfRenderer"] as? Object
                let item = section["itemSectionRenderer"] as? Object
                for entry in (shelf ?? item)?["contents"] as? [Object] ?? [] {
                    if let parsed = responsiveRow(entry) { primary.append(parsed) }
                }
            }
        }
        var seen = Set<String>()
        return (primary + deferred).filter { seen.insert($0.id).inserted }
    }

    static func parseSearchSuggestions(_ data: Data) -> [String] {
        guard let root = try? json(data),
              let sections = root["contents"] as? [Object] else { return [] }
        var suggestions: [String] = []
        var seen = Set<String>()
        for section in sections {
            guard let items = (section["searchSuggestionsSectionRenderer"] as? Object)?["contents"] as? [Object] else { continue }
            for item in items {
                guard let renderer = (item["searchSuggestionRenderer"] ?? item["historySuggestionRenderer"]) as? Object else { continue }
                let query = ((renderer["navigationEndpoint"] as? Object)?["searchEndpoint"] as? Object)?["query"] as? String
                let raw = (query?.nonEmpty ?? text(runs(renderer["suggestion"]))).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty, seen.insert(raw.lowercased()).inserted else { continue }
                suggestions.append(raw)
                if suggestions.count == 8 { return suggestions }
            }
        }
        return suggestions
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

    private static let excludedPageTypes: Set<String> = [
        "MUSIC_PAGE_TYPE_NON_MUSIC_AUDIO_TRACK_PAGE",
        "MUSIC_PAGE_TYPE_USER_CHANNEL",
        "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE",
    ]

    private static let videoLabels: Set<String> = [
        "video", "影片", "视频", "動画", "vídeo", "vidéo", "동영상",
    ]

    private static let trackTypeLabels: Set<String> = [
        "song", "video",
        "歌曲", "影片", "视频",
        "曲", "動画",
        "노래", "동영상",
        "canción", "chanson", "titel", "vídeo", "vidéo",
    ]

    private static let typeLabels: Set<String> = [
        "song", "video", "album", "single", "ep", "artist", "episode", "podcast", "playlist", "profile",
        "歌曲", "影片", "视频", "專輯", "专辑", "單曲", "单曲", "藝人", "艺人", "歌手", "單集", "单集", "播放清單", "個人資料",
        "曲", "動画", "アルバム", "シングル", "アーティスト", "エピソード",
        "노래", "동영상", "앨범", "싱글", "아티스트", "에피소드",
        "canción", "chanson", "titel", "vídeo", "vidéo",
    ]

    private static let metricMarkers: [String] = [
        "views", "plays", "subscribers", "monthly audience",
        "觀看次數", "播放次數", "次觀看", "次播放", "位訂閱者", "位每月觀眾",
        "回視聴", "回再生", "万回", "萬次", "조회수", "재생",
    ]

    private static func isTypeLabel(_ token: String) -> Bool {
        typeLabels.contains(token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func isNonArtistToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.isEmpty || duration(trimmed) > 0 { return true }
        if trimmed.contains(where: \.isNumber), metricMarkers.contains(where: { lowered.contains($0) }) { return true }
        return false
    }

    private static func searchRow(_ row: Object, top: Bool, fallbackArtist: String? = nil) -> Result? {
        let flex = (row["flexColumns"] as? [Object] ?? []).map {
            runs(($0["musicResponsiveListItemFlexColumnRenderer"] as? Object)?["text"])
        }
        let titleRuns = top ? runs(row["title"]) : (flex.first ?? [])
        guard let title = text(titleRuns).nonEmpty else { return nil }
        let detail = top ? runs(row["subtitle"]) : (flex.dropFirst().first ?? [])
        let endpoint = (titleRuns.first?["navigationEndpoint"] ?? row["onTap"] ?? row["navigationEndpoint"]) as? Object
        let browse = endpoint?["browseEndpoint"] as? Object
        let browseId = browse?["browseId"] as? String
        let pageType = ((browse?["browseEndpointContextSupportedConfigs"] as? Object)?["browseEndpointContextMusicConfig"] as? Object)?["pageType"] as? String
        if let pageType, excludedPageTypes.contains(pageType) { return nil }
        if let browseId, browseId.hasPrefix("MPED") || browseId.hasPrefix("MPSP") { return nil }

        let overlayContainer = (row[top ? "thumbnailOverlay" : "overlay"] as? Object)
        let overlay = overlayContainer?["musicItemThumbnailOverlayRenderer"] as? Object
        let button = (overlay?["content"] as? Object)?["musicPlayButtonRenderer"] as? Object
        let playEndpoint = button?["playNavigationEndpoint"] as? Object
        let overlayWatch = playEndpoint?["watchEndpoint"] as? Object
        let overlayPlaylistId = (playEndpoint?["watchPlaylistEndpoint"] as? Object)?["playlistId"] as? String
        let directWatch = endpoint?["watchEndpoint"] as? Object
        let watch = directWatch ?? overlayWatch
        let config = (watch?["watchEndpointMusicSupportedConfigs"] as? Object)?["watchEndpointMusicConfig"] as? Object
        let type = config?["musicVideoType"] as? String
        if type == "MUSIC_VIDEO_TYPE_PODCAST_EPISODE" { return nil }

        let directVideoId = (directWatch?["videoId"] ?? (row["playlistItemData"] as? Object)?["videoId"]) as? String
        let videoId = directVideoId ?? (browseId == nil ? overlayWatch?["videoId"] as? String : nil)
        let thumbnail = artwork(row)
        let details = text(detail)
            .components(separatedBy: " • ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let videoId {
            let firstIsVideo = details.first.map { videoLabels.contains($0.lowercased()) } ?? false
            let kind = (type == "MUSIC_VIDEO_TYPE_OMV" || type == "MUSIC_VIDEO_TYPE_UGC" || firstIsVideo) ? "Video" : "Song"
            let fixed = (row["fixedColumns"] as? [Object])?.first?["musicResponsiveListItemFixedColumnRenderer"] as? Object
            let length = details.reversed().map(duration).first { $0 > 0 } ?? duration(text(runs(fixed?["text"])))
            let artistRuns = detail.filter {
                let browse = (($0["navigationEndpoint"] as? Object)?["browseEndpoint"] as? Object)
                return (browse?["browseId"] as? String)?.hasPrefix("UC") == true
            }
            let artists = artistRuns.compactMap { $0["text"] as? String }.joined(separator: ", ")
            let nonAlbumDetails = text(detail.filter {
                let id = (($0["navigationEndpoint"] as? Object)?["browseEndpoint"] as? Object)?["browseId"] as? String
                return id.map { !$0.hasPrefix("MPRE") && !$0.hasPrefix("OLAK") } ?? true
            })
                .components(separatedBy: " • ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let candidateDetails = nonAlbumDetails.dropFirst(
                nonAlbumDetails.first.map { trackTypeLabels.contains($0.lowercased()) } == true ? 1 : 0
            )
            let artist = artists.nonEmpty
                ?? candidateDetails.first { !isNonArtistToken($0) }
                ?? fallbackArtist?.nonEmpty
                ?? ""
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
        let cleaned = Array(details.dropFirst(details.first.map(isTypeLabel) == true ? 1 : 0))
        let description = ([kind] + cleaned).joined(separator: " • ")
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
