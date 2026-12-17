import Foundation
import XCTest
@testable import PlaybackCore

final class YouTubeMusicCatalogTests: XCTestCase {
    func testWatchProxyRoundTripsSearchAndBoundsReply() throws {
        let request = WatchSearchProxy.Request(query: "少女", filter: .songs)
        XCTAssertEqual(WatchSearchProxy.Request.decode(try XCTUnwrap(request.encoded())), request)
        XCTAssertNil(WatchSearchProxy.Request(query: String(repeating: "x", count: 5_000), filter: .all).encoded())
        let rows = (0..<40).map { YouTubeMusicCatalog.Result(id: "\($0)", title: "Song", subtitle: "Artist",
                                                            thumbnailURL: nil, track: nil, top: $0 == 0) }
        let data = try XCTUnwrap(WatchSearchProxy.encodeResults(rows))
        XCTAssertEqual(try JSONDecoder().decode([YouTubeMusicCatalog.Result].self, from: data),
                       Array(rows.prefix(30)))
        let large = YouTubeMusicCatalog.Result(id: "large", title: String(repeating: "x", count: 20_000),
                                               subtitle: "", thumbnailURL: nil, track: nil)
        let bounded = try XCTUnwrap(WatchSearchProxy.encodeResults([rows[0], large, large]))
        XCTAssertEqual(try JSONDecoder().decode([YouTubeMusicCatalog.Result].self, from: bounded), [rows[0], large])
    }

    @MainActor
    func testWatchProxyFallsBackOnMissingInvalidAndTimedOutReplies() async throws {
        let anonymous = [YouTubeMusicCatalog.Result(id: "anonymous", title: "Song", subtitle: "",
                                                    thumbnailURL: nil, track: nil)]
        let timedOut = await WatchSearchProxy.reply(timeoutNanoseconds: 10_000_000) { _ in }
        XCTAssertNil(timedOut)
        let invalid = Data("not JSON".utf8)
        for data in [nil, invalid, timedOut] {
            let result = try await WatchSearchProxy.search(phone: { data }, anonymous: { anonymous })
            XCTAssertEqual(result.results, anonymous)
            XCTAssertFalse(result.personalized)
        }
        let empty = try XCTUnwrap(WatchSearchProxy.encodeResults([]))
        let result = try await WatchSearchProxy.search(phone: { await WatchSearchProxy.reply { $0(empty) } },
                                                       anonymous: { XCTFail("Valid reply fell back"); return anonymous })
        XCTAssertTrue(result.personalized)
        XCTAssertTrue(result.results.isEmpty)
    }

    func testContextUsesDeviceLanguageAndRegionWithTaiwanFallback() throws {
        for (identifier, language, region) in [
            ("zh-Hant-TW", "zh-TW", "TW"),
            ("en-TW", "en", "TW"),
            ("zh-Hans-CN", "zh-CN", "CN"),
            ("en-US", "en", "US"),
            ("zh", "zh-TW", "TW"),
            ("", "zh-TW", "TW"),
        ] {
            let context = YouTubeMusicCatalog.context(locale: Locale(identifier: identifier))
            let client = try XCTUnwrap(context["client"] as? [String: String])
            XCTAssertEqual(client["hl"], language, identifier)
            XCTAssertEqual(client["gl"], region, identifier)
        }
    }

    func testSearchParsesCardAndUnfilteredItemSections() throws {
        let fixture = #"""
        {"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"musicCardShelfRenderer":{"title":{"runs":[{"text":"Fly Away","navigationEndpoint":{"watchEndpoint":{"videoId":"cMg8KaMdDYo"}}}]},"subtitle":{"runs":[{"text":"Song • Anjulie • 3:15"}]},"thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://example.com/fly.jpg"}]}}}}},
          {"itemSectionRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Different video","navigationEndpoint":{"watchEndpoint":{"videoId":"EtoB3U6FlKU","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"dreem • 2:18"}]}}}
          ]}}]}},
          {"musicShelfRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"An album","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_example"}}}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Album • Anjulie"}]}}}
          ]}}]}}
        ]}}}}]}}}
        """#
        let results = try YouTubeMusicCatalog.parseSearch(Data(fixture.utf8))
        XCTAssertEqual(results.map(\.title), ["Fly Away", "Different video", "An album"])
        XCTAssertEqual(results.map(\.top), [true, false, false])
        XCTAssertEqual(results[0].thumbnailURL, "https://example.com/fly.jpg")
        XCTAssertEqual(results[0].track?.durationSeconds, 195)
        XCTAssertEqual(results[1].subtitle, "Video • dreem • 2:18")
        XCTAssertNil(results[2].track)
    }

    func testSearchParsesOverlayOnlySongAndAlbum() throws {
        let fixture = #"""
        {"contents":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[
          {"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"simpleText":"Overlay song"}}}
          ],"overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{
            "playNavigationEndpoint":{"watchEndpoint":{"videoId":"EtoB3U6FlKU"}}
          }}}}}},
          {"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"simpleText":"Overlay album"}}}
          ],"overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{
            "playNavigationEndpoint":{"watchPlaylistEndpoint":{"playlistId":"OLAK5uy_example"}}
          }}}}}}
        ]}}]}}}
        """#
        let results = try YouTubeMusicCatalog.parseSearch(Data(fixture.utf8))
        XCTAssertEqual(results.map(\.id), ["EtoB3U6FlKU", "OLAK5uy_example"])
        XCTAssertEqual(results.first?.track?.videoId, "EtoB3U6FlKU")
        XCTAssertNil(results.last?.track)
        XCTAssertEqual(results.last?.subtitle, "Album")
    }

    func testSearchReadsAlbumFromThirdFlexColumn() throws {
        let fixture = #"""
        {"contents":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[
          {"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Fly Away","navigationEndpoint":{"watchEndpoint":{"videoId":"cMg8KaMdDYo"}}}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"simpleText":"Anjulie"}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Fly Away EP","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_example"}}}]}}}
          ]}}
        ]}}]}}}
        """#
        let track = try YouTubeMusicCatalog.parseSearch(Data(fixture.utf8)).first?.track
        XCTAssertEqual(track?.artist, "Anjulie")
        XCTAssertEqual(track?.album, "Fly Away EP")
        XCTAssertEqual(track?.albumId, "MPREb_example")
    }

    func testSearchExcludesPodcastEpisodesAndUserProfilesAndDefersMoreFromYouTube() throws {
        let fixture = #"""
        {"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,"content":{"sectionListRenderer":{"contents":[
          {"musicCardShelfRenderer":{
            "title":{"runs":[{"text":"くらべられっ子 - Compared Child","navigationEndpoint":{"watchEndpoint":{"videoId":"olWvy0PiLfA","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}]},
            "subtitle":{"runs":[{"text":"影片"},{"text":" • "},{"text":"Tsuyu","navigationEndpoint":{"browseEndpoint":{"browseId":"UCZkClY03Vnv-X9qMnEHzxHQ"}}},{"text":" • "},{"text":"觀看次數：6191萬次"},{"text":" • "},{"text":"3:37"}]},
            "contents":[
              {"messageRenderer":{"text":{"runs":[{"text":"更多 YouTube 內容"}]}}},
              {"musicResponsiveListItemRenderer":{"flexColumns":[
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Compared Child Cover","navigationEndpoint":{"watchEndpoint":{"videoId":"g5BLyRWYPZY","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}]}}},
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"JubyPhonic • 觀看次數：79萬次 • 3:48"}]}}}
              ]}}
            ]
          }},
          {"itemSectionRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"くらべられっ子","navigationEndpoint":{"watchEndpoint":{"videoId":"YvBhUmyk3I0","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"歌曲 • "},{"text":"TUYU","navigationEndpoint":{"browseEndpoint":{"browseId":"UCZkClY03Vnv-X9qMnEHzxHQ"}}}]}}}
          ]}}]}},
          {"itemSectionRenderer":{"contents":[{"musicResponsiveListItemRenderer":{
            "flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"How Color Blind People See the World","navigationEndpoint":{"browseEndpoint":{"browseId":"MPEDGCQE1U2EQ_4","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_NON_MUSIC_AUDIO_TRACK_PAGE"}}}}}]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"單集 • 2017年9月18日 • BODY FACTS"}]}}}
            ],
            "playlistItemData":{"videoId":"GCQE1U2EQ_4"}
          }}]}},
          {"itemSectionRenderer":{"contents":[{"musicResponsiveListItemRenderer":{
            "flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Random User"}]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"個人資料 • @randomuser"}]}}}
            ],
            "navigationEndpoint":{"browseEndpoint":{"browseId":"UCJwzApAzV0rAM34oo7_VHOQ","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_USER_CHANNEL"}}}}
          }}]}}
        ]}}}}]}}}
        """#
        let results = try YouTubeMusicCatalog.parseSearch(Data(fixture.utf8))
        XCTAssertEqual(results.map(\.id), ["olWvy0PiLfA", "YvBhUmyk3I0", "g5BLyRWYPZY"])
        XCTAssertEqual(results[0].subtitle, "Video • Tsuyu • 3:37")
        XCTAssertEqual(results[1].subtitle, "Song • TUYU")
        XCTAssertEqual(results[2].subtitle, "Video • JubyPhonic • 3:48")
    }

    func testArtistCardSubSongsInheritArtistNameAndAvoidLocalizedLabels() throws {
        let fixture = #"""
        {"contents":{"sectionListRenderer":{"contents":[
          {"musicCardShelfRenderer":{
            "title":{"runs":[{"text":"Tsuyu","navigationEndpoint":{"browseEndpoint":{"browseId":"UCZkClY03Vnv-X9qMnEHzxHQ","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}]},
            "subtitle":{"runs":[{"text":"藝人 • 47.9萬位每月觀眾"}]},
            "contents":[
              {"musicResponsiveListItemRenderer":{"flexColumns":[
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"やっぱり雨は降るんだね","navigationEndpoint":{"watchEndpoint":{"videoId":"YvBhUmyk3I0","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}]}}},
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"歌曲 • 4:05"}]}}}
              ]}},
              {"musicResponsiveListItemRenderer":{"flexColumns":[
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Collab Track","navigationEndpoint":{"watchEndpoint":{"videoId":"ioVULIy60X4","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}]}}},
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"歌曲 • Guest Artist • 3:21"}]}}}
              ]}},
              {"musicResponsiveListItemRenderer":{"flexColumns":[
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Album Only Subsong","navigationEndpoint":{"watchEndpoint":{"videoId":"ccc33333333","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}]}}},
                {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"歌曲 • "},{"text":"It's Raining After All","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_album123"}}},{"text":" • 3:50"}]}}}
              ]}}
            ]
          }}
        ]}}}
        """#
        let results = try YouTubeMusicCatalog.parseSearch(Data(fixture.utf8))
        XCTAssertEqual(results.count, 4)
        XCTAssertEqual(results[0].subtitle, "Artist • 47.9萬位每月觀眾")
        XCTAssertEqual(results[1].track?.artist, "Tsuyu")
        XCTAssertEqual(results[1].subtitle, "Song • Tsuyu • 4:05")
        XCTAssertEqual(results[2].track?.artist, "Guest Artist")
        XCTAssertEqual(results[2].subtitle, "Song • Guest Artist • 3:21")
        XCTAssertEqual(results[3].track?.artist, "Tsuyu")
        XCTAssertEqual(results[3].track?.album, "It's Raining After All")
    }

    func testPlainTextArtistNamesMatchingTypeOrMetricWordsArePreserved() throws {
        let fixture = #"""
        {"contents":{"sectionListRenderer":{"contents":[
          {"itemSectionRenderer":{"contents":[
            {"musicResponsiveListItemRenderer":{"flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Track One","navigationEndpoint":{"watchEndpoint":{"videoId":"aaa11111111","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song • Single • 3:10"}]}}}
            ]}},
            {"musicResponsiveListItemRenderer":{"flexColumns":[
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Track Two","navigationEndpoint":{"watchEndpoint":{"videoId":"bbb22222222","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}]}}},
              {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"The Views • 12K views • 2:55"}]}}}
            ]}}
          ]}}
        ]}}}
        """#
        let results = try YouTubeMusicCatalog.parseSearch(Data(fixture.utf8))
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].track?.artist, "Single")
        XCTAssertEqual(results[1].track?.artist, "The Views")
    }

    func testParseSearchSuggestionsIgnoresEntityMetadataAndDeduplicates() {
        let fixture = #"""
        {"contents":[{"searchSuggestionsSectionRenderer":{"contents":[
          {"searchSuggestionRenderer":{"suggestion":{"runs":[{"text":"compared child"}]},"navigationEndpoint":{"searchEndpoint":{"query":"compared child"}}}},
          {"searchSuggestionRenderer":{"suggestion":{"runs":[{"text":"Compared Child"}]},"navigationEndpoint":{"searchEndpoint":{"query":"Compared Child"}}}},
          {"searchSuggestionRenderer":{"suggestion":{"runs":[{"text":"compared child tuyu"}]}}},
          {"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"歌曲 • Rachie • 播放次數：137萬"}]}}}
          ]}}
        ]}}]}
        """#
        XCTAssertEqual(YouTubeMusicCatalog.parseSearchSuggestions(Data(fixture.utf8)),
                       ["compared child", "compared child tuyu"])
    }

    func testAcceptLanguageHeaderMatchesLocale() {
        XCTAssertEqual(YouTubeMusicCatalog.acceptLanguageHeader(for: Locale(identifier: "zh-Hant-TW")), "zh-TW,zh;q=0.9,en;q=0.8")
        XCTAssertEqual(YouTubeMusicCatalog.acceptLanguageHeader(for: Locale(identifier: "en-US")), "en-US,en;q=0.9")
        XCTAssertEqual(YouTubeMusicCatalog.acceptLanguageHeader(for: Locale(identifier: "ja-JP")), "ja,en;q=0.8")
    }

    func testRadioContinuationParsesOrderAndStopsTokenCycles() throws {
        let initial = #"""
        {"contents":{"singleColumnMusicWatchNextResultsRenderer":{"tabbedRenderer":{"watchNextTabbedResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"musicQueueRenderer":{"content":{"playlistPanelRenderer":{"contents":[
          {"playlistPanelVideoRenderer":{"videoId":"NOMa56y_Was","title":{"runs":[{"text":"Seed"}]}}},
          {"playlistPanelVideoRenderer":{"videoId":"cMg8KaMdDYo","title":{"runs":[{"text":"Related"}]},"shortBylineText":{"runs":[{"text":"Anjulie"}]},"lengthText":{"runs":[{"text":"3:15"}]},"thumbnail":{"thumbnails":[{"url":"https://example.com/radio.jpg"}]}}}
        ],"continuations":[{"nextRadioContinuationData":{"continuation":"page-2"}}]}}}}}}]}}}}}
        """#
        let more = #"""
        {"continuationContents":{"playlistPanelContinuation":{"contents":[
          {"playlistPanelVideoRenderer":{"videoId":"cMg8KaMdDYo","title":{"simpleText":"Already queued"}}},
          {"playlistPanelVideoRenderer":{"videoId":"EtoB3U6FlKU","title":{"simpleText":"New track"}}}
        ],"continuations":[{"nextRadioContinuationData":{"continuation":"page-2"}}]}}}
        """#
        let first = try YouTubeMusicCatalog.parseRadio(Data(initial.utf8))
        let second = try YouTubeMusicCatalog.parseRadio(Data(more.utf8))
        var cursor = YouTubeMusicCatalog.RadioCursor()
        XCTAssertTrue(cursor.hasMore)
        XCTAssertNil(cursor.continuation)
        cursor.consume(first)
        XCTAssertEqual(cursor.continuation, "page-2")
        XCTAssertEqual(first.tracks.map(\.title), ["Seed", "Related"])
        XCTAssertEqual(first.tracks.last?.artist, "Anjulie")
        XCTAssertEqual(first.tracks.last?.thumbnailURL, "https://example.com/radio.jpg")
        let additions = StreamingQueue.additions(from: second.tracks, excluding: Set(first.tracks.map(\.videoId)), limit: 12)
        XCTAssertEqual(additions.map(\.title), ["New track"])
        cursor.consume(second)
        XCTAssertFalse(cursor.hasMore)
    }

    func testOnlineLibrarySnapshotPreservesArtworkAndTrackOrder() throws {
        let tracks = [
            Track(id: "b", videoId: "NOMa56y_Was", title: "End of Line", artist: "Daft Punk",
                  durationSeconds: 157, thumbnailURL: "https://example.com/end.jpg"),
            Track(id: "a", videoId: "cMg8KaMdDYo", title: "Fly Away", artist: "Anjulie", durationSeconds: 195),
        ]
        let liked = Playlist(id: "VLLM", title: "Liked Songs", thumbnailURL: "https://example.com/liked.jpg", tracks: tracks)
        let mix = Playlist(id: "PLmix", title: "Mix", thumbnailURL: nil, tracks: Array(tracks.reversed()))
        let snapshot = OnlineLibrarySnapshot(revision: Date(timeIntervalSince1970: 10), playlists: [liked, mix])
        let roundTrip = try OnlineLibrarySnapshot.decode(snapshot.encoded())
        XCTAssertEqual(roundTrip, snapshot)
        XCTAssertEqual(roundTrip.playlists.map { $0.tracks.map(\.id) }, [["b", "a"], ["a", "b"]])
    }
}
