import SwiftUI
import UIKit
import ImageIO

// MARK: - Watch Thumbnail Cache

@MainActor
final class WatchThumbnailCache {
    static let shared = WatchThumbnailCache()
    private var cache: [String: UIImage] = [:]
    // Keep this modest — full-size YouTube thumbnails in memory are a big source of
    // memory pressure on the Watch. We downsample and cap the cache.
    private let maxEntries = 50

    func image(for videoId: String) -> UIImage? {
        if let cached = cache[videoId] { return cached }
        guard let url = WatchFileReceiver.shared.thumbnailURL(for: videoId),
              let img = Self.downsampledImage(at: url, maxPixel: 200) else { return nil }
        if cache.count >= maxEntries {
            // Evict roughly half when full
            let keys = Array(cache.keys.prefix(maxEntries / 2))
            for k in keys { cache.removeValue(forKey: k) }
        }
        cache[videoId] = img
        return img
    }

    func clear() { cache.removeAll() }

    /// Decode a downsampled thumbnail with ImageIO — never holds the full-size bitmap.
    private static func downsampledImage(at url: URL, maxPixel: CGFloat) -> UIImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct TrackListView: View {
    let playlist: Playlist
    @ObservedObject private var player = WatchPlayer.shared
    @Environment(\.openNowPlaying) private var openNowPlaying

    var body: some View {
        List {
            Section {
                Button {
                    guard !playlist.tracks.isEmpty else { return }
                    player.load(playlist: playlist, startAt: Int.random(in: 0..<playlist.tracks.count))
                    if !player.isShuffled { player.toggleShuffle() }
                    openNowPlaying()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 11, weight: .bold))
                        Text("Shuffle All")
                            .font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(Color.ytRed)
                    .frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.ytRed.opacity(0.14).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)))
            }

            Section {
                ForEach(Array(playlist.tracks.enumerated()), id: \.element.id) { index, track in
                    Button {
                        player.load(playlist: playlist, startAt: index)
                        openNowPlaying()
                    } label: {
                        WatchTrackRow(
                            track: track,
                            isActive: player.currentTrack?.id == track.id
                        )
                    }
                }
            }

            if let current = player.currentTrack,
               playlist.tracks.contains(where: { $0.id == current.id }) {
                let upcoming = player.upNextTracks
                if !upcoming.isEmpty {
                    Section("Up Next (\(upcoming.count))") {
                        ForEach(Array(upcoming.prefix(10)), id: \.videoId) { track in
                            Button {
                                player.playQueuedTrack(videoId: track.videoId)
                                openNowPlaying()
                            } label: {
                                UpNextRow(track: track)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    player.removeFromQueue(videoId: track.videoId)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    player.playTrackNext(videoId: track.videoId)
                                } label: {
                                    Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                }
                                .tint(Color.ytRed)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(playlist.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NowPlayingToolbarButton()
            }
        }
    }
}

private struct WatchTrackRow: View {
    let track: Track
    let isActive: Bool
    @ObservedObject private var player = WatchPlayer.shared

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .center) {
                if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(white: 0.15))
                        .frame(width: 30, height: 30)
                        .overlay(
                            Image(systemName: "music.note")
                                .font(.system(size: 10, weight: .light))
                                .foregroundStyle(Color(white: 0.35))
                        )
                }

                if isActive {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.black.opacity(0.5))
                        .frame(width: 30, height: 30)
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.ytRed)
                        .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.footnote.weight(isActive ? .bold : .medium))
                    .foregroundStyle(isActive ? Color.ytRed : .white)
                    .lineLimit(2)
                Text(track.artist)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Text(track.durationFormatted)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .animation(.easeOut(duration: 0.2), value: isActive)
    }
}

private struct UpNextRow: View {
    let track: Track

    var body: some View {
        HStack(spacing: 8) {
            if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(white: 0.12))
                    .frame(width: 24, height: 24)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
    }
}
