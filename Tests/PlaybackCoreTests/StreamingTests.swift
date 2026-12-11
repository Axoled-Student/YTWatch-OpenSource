import Foundation
import XCTest
@testable import PlaybackCore

final class StreamingTests: XCTestCase {
    func testResolverReportsOnlyActualFormatsAndOrdersByBitrate() throws {
        let current = Data(#"{"itag":"141","ext":"m4a","mime":"audio/mp4","bitrate":257575,"streamPath":"/stream?v=OjpX8ILe2N4"}"#.utf8)
        let catalog = try JSONDecoder().decode(ResolverCatalog.self, from: current)
        XCTAssertEqual(catalog.formats.map(\.itag), ["141"])
        XCTAssertEqual(catalog.preferred("")?.bitrate, 257575)

        let multi = Data(#"{"formats":[{"itag":"140","ext":"m4a","bitrate":128000,"streamPath":"/stream?v=OjpX8ILe2N4&itag=140"},{"itag":"141","ext":"m4a","bitrate":256000,"streamPath":"/stream?v=OjpX8ILe2N4&itag=141"},{"itag":"unknown","ext":"m4a","bitrate":320000}]}"#.utf8)
        let options = try JSONDecoder().decode(ResolverCatalog.self, from: multi)
        XCTAssertEqual(options.formats.map(\.itag), ["141", "140"])
        XCTAssertEqual(options.preferred("missing")?.itag, "141")
        let resolver = MusicResolver(baseURL: MusicResolver.defaultURL)
        XCTAssertEqual(resolver.streamURL("OjpX8ILe2N4", format: options.preferred("140"))?.query,
                       "v=OjpX8ILe2N4&itag=140")
        XCTAssertNil(resolver.streamURL("../not-a-video"))
        XCTAssertNil(resolver.streamURL("OjpX8ILe2N4", format: .init(itag: "1", bitrate: 1, ext: "m4a", mime: nil, streamPath: "//invalid.example/audio")))
    }

    func testAutoFillAvoidsRepeatsAndPreservesTheCurrentQueuePosition() {
        let tracks = ["a", "b", "b", "c", "d"].map { Track(id: $0, videoId: $0, title: $0, artist: "", durationSeconds: 0) }
        XCTAssertEqual(StreamingQueue.additions(from: tracks, excluding: ["a"], limit: 2).map(\.videoId), ["b", "c"])
        XCTAssertEqual(StreamingQueue.additions(from: tracks, excluding: [], limit: 0), [])
        var queue = PlaybackQueue()
        var rng = SystemRandomNumberGenerator()
        queue.build(availableIndices: [0, 1, 2], startAt: 1, shuffled: false, using: &rng)
        queue.remove(trackIndex: 2)
        queue.append([0, 3, 3, 4])
        XCTAssertEqual(queue.currentIndex, 1)
        XCTAssertEqual(queue.upNext(limit: 10), [3, 4])
        queue.trimUpcoming()
        XCTAssertEqual(queue.currentIndex, 1)
        XCTAssertTrue(queue.upNext(limit: 10).isEmpty)
    }

    func testRepeatAllDoesNotRestoreSuspendedAutoQueueTracks() {
        var queue = PlaybackQueue()
        var rng = SystemRandomNumberGenerator()
        let indices = 0..<4
        queue.build(availableIndices: Array(indices), startAt: 1, shuffled: false, using: &rng)
        let suspended = queue.upNext(limit: queue.order.count)
        queue.trimUpcoming()

        let available = StreamingQueue.availableIndices(in: indices, excluding: suspended)
        XCTAssertEqual(queue.advance(forward: true, repeatAll: true, availableIndices: available, using: &rng), .play(0))
        XCTAssertEqual(queue.upNext(limit: 10), [1])
        XCTAssertEqual(queue.advance(forward: true, repeatAll: true, availableIndices: available, using: &rng), .play(1))
        XCTAssertTrue(queue.upNext(limit: 10).isEmpty)

        queue.append(suspended)
        XCTAssertEqual(queue.upNext(limit: 10), [2, 3])
    }

    func testCacheDeduplicatesWorkAndRejectsPartialDownloads() {
        var cache = StreamCacheBookkeeping()
        XCTAssertFalse(cache.begin("saved", isCached: true))
        XCTAssertTrue(cache.begin("new", isCached: false))
        XCTAssertFalse(cache.begin("new", isCached: false))
        cache.finish("new")
        XCTAssertTrue(cache.begin("new", isCached: false))
        XCTAssertTrue(StreamCacheBookkeeping.accepts(status: 200, mime: "audio/mp4", bytes: 100_000, expectedBytes: 100_000))
        XCTAssertFalse(StreamCacheBookkeeping.accepts(status: 206, mime: "audio/mp4", bytes: 100_000, expectedBytes: 100_000))
        XCTAssertFalse(StreamCacheBookkeeping.accepts(status: 200, mime: "audio/mp4", bytes: 90_000, expectedBytes: 100_000))
        XCTAssertFalse(StreamCacheBookkeeping.accepts(status: 200, mime: "text/html", bytes: 100_000, expectedBytes: 100_000))
    }
}
