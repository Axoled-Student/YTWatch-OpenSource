import Foundation
import XCTest
@testable import PlaybackCore

final class YouTubeMusicCatalogTests: XCTestCase {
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
