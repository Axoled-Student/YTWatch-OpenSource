import SwiftUI
import UIKit

/// Shared top-right toolbar button that jumps straight to Now Playing from any screen.
struct NowPlayingToolbarButton: View {
    @ObservedObject private var player = WatchPlayer.shared
    @Environment(\.openNowPlaying) private var openNowPlaying

    var body: some View {
        if player.currentTrack != nil {
            Button(action: openNowPlaying) {
                Image(systemName: "waveform")
                    .foregroundStyle(Color.ytRed)
                    .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
            }
            .accessibilityLabel("Now Playing")
        }
    }
}

struct PlaylistListView: View {
    let openSearch: () -> Void
    let openSettings: () -> Void
    @ObservedObject private var receiver = WatchFileReceiver.shared
    @ObservedObject private var player = WatchPlayer.shared
    @Environment(\.openNowPlaying) private var openNowPlaying
    @State private var playlistToDelete: Playlist?

    /// Recently played smart playlist
    private var recentlyPlayedPlaylist: Playlist? {
        let recents = player.recentlyPlayed
        guard !recents.isEmpty else { return nil }
        let ids = receiver.cachedOrFreshTrackIds()
        let tracks = recents.prefix(30).compactMap { recent -> Track? in
            guard ids.contains(recent.trackVideoId) else { return nil }
            return recent.asTrack
        }
        guard !tracks.isEmpty else { return nil }
        return Playlist(id: "__recently_played__", title: "Recently Played", thumbnailURL: nil, tracks: tracks)
    }

    private var artists: [ArtistGroup] { receiver.artists }

    var body: some View {
        List {
            Section {
                if let track = player.currentTrack {
                    NowPlayingCard(track: track)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                Button(action: openSearch) {
                    Label("Search Music", systemImage: "magnifyingglass")
                        .font(.footnote.weight(.semibold))
                }

                if player.sleepTimerRemaining != nil {
                    NavigationLink(value: WatchRoute.sleepTimer) {
                        SleepTimerBadge()
                    }
                }
            }

            if let recent = recentlyPlayedPlaylist {
                Section("Recently Played") {
                    ForEach(recent.tracks.prefix(3)) { track in
                        Button {
                            if let index = recent.tracks.firstIndex(where: { $0.videoId == track.videoId }) {
                                player.load(playlist: recent, startAt: index)
                                openNowPlaying()
                            }
                        } label: {
                            SearchTrackRow(track: track, playlistTitle: "On Watch")
                        }
                    }
                    NavigationLink(value: WatchRoute.playlist(recent)) {
                        SmartPlaylistRow(title: "All Recents", icon: "clock.arrow.circlepath", count: recent.tracks.count)
                    }
                }
            }

            if !receiver.onlinePlaylists.isEmpty {
                Section("YouTube Music") {
                    ForEach(receiver.onlinePlaylists) { playlist in
                        NavigationLink(value: WatchRoute.onlinePlaylist(playlist)) {
                            OnlinePlaylistRow(playlist: playlist)
                        }
                    }
                }
            }

            if !receiver.availablePlaylists.isEmpty {
                Section("Downloaded") {
                    Button {
                        player.playAllShuffled()
                        openNowPlaying()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                            Text("Shuffle All")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .listRowBackground(
                        LinearGradient(
                            colors: [Color.ytRed, Color.ytRed.opacity(0.65)],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    )

                    if !artists.isEmpty {
                        NavigationLink(value: WatchRoute.artists) {
                            SmartPlaylistRow(title: "Artists", icon: "person.2.fill", count: artists.count, unit: "artists")
                        }
                    }

                    ForEach(receiver.availablePlaylists) { playlist in
                        NavigationLink(value: WatchRoute.playlist(playlist)) {
                            WatchPlaylistRow(playlist: playlist)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                playlistToDelete = playlist
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            } else if receiver.onlinePlaylists.isEmpty {
                Section {
                    Text("Search for music or sync from your iPhone.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            }

            Section {
                NavigationLink(value: WatchRoute.storage) {
                    HStack {
                        Label("Storage", systemImage: "internaldrive")
                            .font(.footnote)
                        Spacer()
                        Text(String(format: "%.0f MB", receiver.cachedUsedMB))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Button(action: openSettings) {
                    Label("Settings", systemImage: "gearshape")
                        .font(.footnote)
                }
            }
        }
        .navigationTitle("Library")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                if player.currentTrack != nil {
                    NowPlayingToolbarButton()
                } else {
                    Button(action: openSearch) {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Search")
                }
            }
        }
        .onAppear {
            // The launch marker stays set until the first view exists, so a crash in
            // the launch path is attributed to "launching" rather than to whatever
            // background work happened to run last.
            WatchBreadcrumb.settled()
            receiver.rescanFiles()
        }
        // Sync progress overlay
        .overlay(alignment: .bottomTrailing) {
            if receiver.receivingCount > 0 {
                SyncProgressBadge()
                    .padding(8)
            }
        }
        // Track change toast overlay
        .overlay(alignment: .top) {
            if let toast = player.trackChangeToast {
                TrackChangeToast(track: toast)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.3), value: player.trackChangeToast?.videoId)
        .alert(
            "Delete Playlist?",
            isPresented: Binding(
                get: { playlistToDelete != nil },
                set: { if !$0 { playlistToDelete = nil } }
            ),
            presenting: playlistToDelete
        ) { playlist in
            Button("Delete", role: .destructive) {
                receiver.deletePlaylist(playlist)
                playlistToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                playlistToDelete = nil
            }
        } message: { playlist in
            Text("Remove \"\(playlist.title)\" from your Watch?")
        }
    }
}

// MARK: - Now Playing Card

private struct NowPlayingCard: View {
    let track: Track
    @ObservedObject private var player = WatchPlayer.shared
    @ObservedObject private var clock = WatchPlayer.shared.clock
    @Environment(\.openNowPlaying) private var openNowPlaying

    private var fraction: Double {
        let d = clock.duration, t = clock.currentTime
        guard d.isFinite, t.isFinite, d > 0 else { return 0 }
        return min(1, max(0, t / d))
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                Button(action: openNowPlaying) {
                    HStack(spacing: 8) {
                        if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                            Image(uiImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 34, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(white: 0.15))
                                .frame(width: 34, height: 34)
                                .overlay(
                                    Image(systemName: "music.note")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(Color(white: 0.4))
                                )
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(player.isPlaying ? "NOW PLAYING" : "PAUSED")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Color.ytRed)
                            Text(track.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(track.artist)
                                .font(.system(size: 10))
                                .foregroundStyle(Color(white: 0.5))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: player.isPlaying ? 0 : 1)
                        .frame(width: 34, height: 34)
                        .background(Color.ytRed, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.15))
                    Capsule().fill(Color.ytRed)
                        .frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 3)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            LinearGradient(colors: [Color.ytRed.opacity(0.22), Color(white: 0.07)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.ytRed.opacity(0.25), lineWidth: 0.5)
        )
    }
}

// MARK: - Track Change Toast

private struct TrackChangeToast: View {
    let track: Track

    var body: some View {
        HStack(spacing: 6) {
            if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.ytRed)
                    .frame(width: 22, height: 22)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(track.title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 8))
                    .foregroundStyle(Color(white: 0.5))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
        .padding(.top, 2)
    }
}

// MARK: - Sync Progress Badge

private struct SyncProgressBadge: View {
    @ObservedObject private var receiver = WatchFileReceiver.shared

    var body: some View {
        HStack(spacing: 4) {
            ProgressView().scaleEffect(0.6).tint(Color.ytRed)
            VStack(alignment: .leading, spacing: 0) {
                if let name = receiver.syncingPlaylistName {
                    Text(name)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color(white: 0.6))
                        .lineLimit(1)
                }
                if receiver.syncedTrackCount > 0 {
                    Text("\(receiver.syncedTrackCount) tracks synced")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(Color(white: 0.4))
                } else {
                    Text("Syncing…")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(Color(white: 0.4))
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(white: 0.08))
        .clipShape(Capsule())
    }
}

// MARK: - Sleep Timer Badge

private struct SleepTimerBadge: View {
    @ObservedObject private var player = WatchPlayer.shared

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.purple)
            Text("Sleep Timer")
                .font(.footnote)
            Spacer()
            if player.isSleepTimerEndOfTrack {
                Text("End of track")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let remaining = player.sleepTimerRemaining {
                Text(formatTimer(remaining))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func formatTimer(_ seconds: TimeInterval) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Search Track Row

private struct SearchTrackRow: View {
    let track: Track
    let playlistTitle: String

    var body: some View {
        HStack(spacing: 8) {
            if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(white: 0.12))
                    .frame(width: 28, height: 28)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 9, weight: .light))
                            .foregroundStyle(Color(white: 0.3))
                    )
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(track.artist) · \(playlistTitle)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct OnlinePlaylistRow: View {
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 8) {
            OnlineLibraryArtwork(url: playlist.thumbnailURL ?? playlist.tracks.first?.thumbnailURL,
                                 symbol: playlist.id == "VLLM" ? "heart.fill" : "music.note.list")
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title).font(.footnote.weight(.semibold)).lineLimit(1)
                Text("\(playlist.trackCount) tracks").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

struct OnlinePlaylistScreen: View {
    let playlist: Playlist
    @ObservedObject private var player = WatchPlayer.shared
    @Environment(\.openNowPlaying) private var openNowPlaying

    var body: some View {
        List {
            if playlist.tracks.isEmpty {
                Text("No tracks").foregroundStyle(.secondary)
            }
            ForEach(playlist.tracks.indices, id: \.self) { index in
                let track = playlist.tracks[index]
                Button {
                    player.playOnlinePlaylist(playlist, at: index, resolver: ResolverSettings.shared.resolver)
                    openNowPlaying()
                } label: {
                    HStack(spacing: 8) {
                        OnlineLibraryArtwork(url: track.thumbnailURL, symbol: "music.note")
                        VStack(alignment: .leading) {
                            Text(track.title).font(.footnote).lineLimit(2)
                            Text(track.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        CacheIndicator(track: track)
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

private struct OnlineLibraryArtwork: View {
    let url: String?
    let symbol: String

    var body: some View {
        AsyncImage(url: url.flatMap { URL(string: $0) }) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: symbol)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
    }
}

// MARK: - Smart Playlist Row

private struct SmartPlaylistRow: View {
    let title: String
    let icon: String
    let count: Int
    var unit = "tracks"

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(colors: [Color.ytRed.opacity(0.3), Color.purple.opacity(0.2)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .frame(width: 32, height: 32)
                .overlay(
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                )

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("\(count) \(unit)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Playlist Row

private struct WatchPlaylistRow: View {
    let playlist: Playlist

    private var firstThumbImage: UIImage? {
        for track in playlist.tracks {
            if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                return img
            }
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 10) {
            if let img = firstThumbImage {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(white: 0.15))
                    .frame(width: 32, height: 32)
                    .overlay(
                        Image(systemName: "music.note.list")
                            .font(.system(size: 12, weight: .light))
                            .foregroundStyle(Color(white: 0.4))
                    )
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(playlist.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text("\(playlist.tracks.count) tracks")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }
}
