import SwiftUI

/// Every artist with songs on the Watch, across all synced playlists.
struct ArtistListView: View {
    @ObservedObject private var receiver = WatchFileReceiver.shared
    @AppStorage("artistSort") private var sort: ArtistIndex.Sort = .recent
    @State private var query = ""

    // WatchPlayer is read, not observed: observing it redraws this list (and re-sorts
    // every artist) twice a second while music plays.
    private var shown: [ArtistGroup] {
        let sorted = ArtistIndex.sorted(receiver.artists, by: sort,
                                        recent: WatchPlayer.shared.recentlyPlayed.map(\.trackVideoId),
                                        isDownloaded: { _ in true })  // the Watch list only holds songs on the Watch
        return ArtistIndex.filter(sorted, query: query)
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 4) {
                    TextField("Search artists", text: $query)
                        .font(.footnote)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }

                // One button cycles the sort: three segments don't fit a Watch row.
                Button {
                    let all = ArtistIndex.Sort.allCases
                    sort = all[(all.firstIndex(of: sort)! + 1) % all.count]
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Sort: \(sort.rawValue)")
                            .font(.footnote.weight(.medium))
                        Spacer()
                    }
                    .foregroundStyle(Color.ytRed)
                }
            }

            Section {
                ForEach(shown) { artist in
                    NavigationLink(destination: TrackListView(playlist: Playlist(
                        id: "__artist__\(artist.id)", title: artist.name, thumbnailURL: nil, tracks: artist.tracks
                    ))) {
                        WatchArtistRow(artist: artist)
                    }
                }

                if shown.isEmpty {
                    Text("No artists match")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Artists")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NowPlayingToolbarButton()
            }
        }
    }
}

private struct WatchArtistRow: View {
    let artist: ArtistGroup

    private var thumb: UIImage? {
        // The cache doesn't remember misses, so scanning every song decoded artwork on the
        // main thread on each redraw. Three tries is enough to find a cover.
        artist.tracks.prefix(3).lazy.compactMap { WatchThumbnailCache.shared.image(for: $0.videoId) }.first
    }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumb {
                    Image(uiImage: thumb).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color(white: 0.15).overlay(
                        Image(systemName: "person.fill")
                            .font(.system(size: 12, weight: .light))
                            .foregroundStyle(Color(white: 0.35))
                    )
                }
            }
            .frame(width: 30, height: 30)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text(artist.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(artist.tracks.count) \(artist.tracks.count == 1 ? "song" : "songs")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}
