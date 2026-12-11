import SwiftUI
import UIKit

struct PlaylistListView: View {
    let selectSearch: () -> Void
    @ObservedObject private var receiver = WatchFileReceiver.shared
    @ObservedObject private var player = WatchPlayer.shared
    @State private var isRefreshing = false
    @State private var searchText = ""
    @State private var showSearch = false
    @State private var diagnosticsMessage: String?
    @State private var openNowPlaying = false

    private var filteredPlaylists: [Playlist] {
        let all = receiver.availablePlaylists
        guard !searchText.isEmpty else { return all }
        let q = searchText.lowercased()
        return all.filter { playlist in
            playlist.title.lowercased().contains(q) ||
            playlist.tracks.contains { $0.title.lowercased().contains(q) || $0.artist.lowercased().contains(q) }
        }
    }

    /// Tracks matching search query (shown when searching)
    private var matchingTracks: [(Track, Playlist)] {
        guard !searchText.isEmpty else { return [] }
        let q = searchText.lowercased()
        var results: [(Track, Playlist)] = []
        for playlist in receiver.availablePlaylists {
            for track in playlist.tracks where track.title.lowercased().contains(q) || track.artist.lowercased().contains(q) {
                if !results.contains(where: { $0.0.videoId == track.videoId }) {
                    results.append((track, playlist))
                }
            }
        }
        return Array(results.prefix(20))
    }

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
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                    ScrollView {
                        LazyVStack(spacing: 6) {
                            // Current track: progress, play/pause, tap for Now Playing
                            if let track = player.currentTrack {
                                NowPlayingCard(track: track)
                            }

                            Button(action: selectSearch) {
                                Label("Search Music", systemImage: "magnifyingglass")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.bordered)

                            if searchText.isEmpty, let recent = recentlyPlayedPlaylist {
                                SectionLabel(title: "Recently Played")
                                ForEach(recent.tracks.prefix(3)) { track in
                                    Button {
                                        if let index = recent.tracks.firstIndex(where: { $0.videoId == track.videoId }) {
                                            player.load(playlist: recent, startAt: index)
                                        }
                                    } label: {
                                        SearchTrackRow(track: track, playlistTitle: "On Watch")
                                    }
                                    .buttonStyle(.plain)
                                }
                                NavigationLink(destination: TrackListView(playlist: recent)) {
                                    SmartPlaylistRow(title: "All Recents", icon: "clock.arrow.circlepath", count: recent.tracks.count)
                                }
                                .buttonStyle(.plain)
                            }

                            if searchText.isEmpty {
                                if !receiver.onlinePlaylists.isEmpty {
                                    SectionLabel(title: "YouTube Music")
                                    ForEach(receiver.onlinePlaylists) { playlist in
                                        NavigationLink(destination: OnlinePlaylistScreen(playlist: playlist)) {
                                            OnlinePlaylistRow(playlist: playlist)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                if receiver.availablePlaylists.isEmpty && receiver.onlinePlaylists.isEmpty {
                                    Text("Search for music or sync from your iPhone.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }

                            // Search bar
                            if !receiver.availablePlaylists.isEmpty {
                            Button {
                                withAnimation { showSearch.toggle() }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.system(size: 10, weight: .medium))
                                        Text("Search Library")
                                        .font(.system(size: 11, weight: .medium))
                                    Spacer()
                                }
                                .foregroundStyle(Color(white: 0.4))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color(white: 0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            if showSearch {
                                TextField("Songs, artists…", text: $searchText)
                                    .font(.system(size: 12))
                                    .textFieldStyle(.plain)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color(white: 0.1))
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }

                            }

                            // Search results: matching artists, then tracks
                            if !searchText.isEmpty {
                                let q = searchText.lowercased()
                                let artistHits = artists.filter { $0.name.lowercased().contains(q) }.prefix(5)
                                if !artistHits.isEmpty {
                                    SectionLabel(title: "Artists")
                                    ForEach(artistHits) { artist in
                                        NavigationLink(destination: TrackListView(playlist: Playlist(
                                            id: "__artist__\(artist.id)", title: artist.name, thumbnailURL: nil, tracks: artist.tracks
                                        ))) {
                                            SmartPlaylistRow(title: artist.name, icon: "person.fill", count: artist.tracks.count)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                let tracks = matchingTracks
                                if !tracks.isEmpty {
                                    SectionLabel(title: "Tracks")
                                    ForEach(tracks, id: \.0.videoId) { (track, playlist) in
                                        Button {
                                            if let idx = playlist.tracks.firstIndex(where: { $0.videoId == track.videoId }) {
                                                player.load(playlist: playlist, startAt: idx)
                                            }
                                        } label: {
                                            SearchTrackRow(track: track, playlistTitle: playlist.title)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                let playlists = filteredPlaylists
                                if !playlists.isEmpty {
                                    SectionLabel(title: "Playlists")
                                }
                            }

                            // Shuffle All — play every downloaded track in random order
                            if searchText.isEmpty && !receiver.availablePlaylists.isEmpty {
                                Button {
                                    player.playAllShuffled()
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
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .background(
                                        LinearGradient(
                                            colors: [Color.ytRed, Color.ytRed.opacity(0.65)],
                                            startPoint: .leading, endPoint: .trailing
                                        )
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }

                            // Browse by artist across every synced playlist
                            if searchText.isEmpty {
                                let all = artists
                                if !all.isEmpty {
                                    NavigationLink(destination: ArtistListView()) {
                                        SmartPlaylistRow(title: "Artists", icon: "person.2.fill", count: all.count, unit: "artists")
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            // Playlists
                            ForEach(searchText.isEmpty ? receiver.availablePlaylists : filteredPlaylists) { playlist in
                                NavigationLink(destination: TrackListView(playlist: playlist)) {
                                    WatchPlaylistRow(playlist: playlist)
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        receiver.deletePlaylist(playlist)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }

                            // Navigation links
                            HStack(spacing: 8) {
                                NavigationLink(destination: StorageManagementView()) {
                                    StorageIndicator(usedMB: receiver.cachedUsedMB)
                                }
                                .buttonStyle(.plain)

                                if player.sleepTimerRemaining != nil {
                                    NavigationLink(destination: SleepTimerView()) {
                                        SleepTimerBadge()
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.top, 8)

                            // Sleep timer + Settings row
                            if player.sleepTimerRemaining == nil {
                                NavigationLink(destination: SleepTimerView()) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "moon.zzz")
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(Color(white: 0.3))
                                        Text("Sleep Timer")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(Color(white: 0.3))
                                    }
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 2)
                            }

                            // Auto-play similar toggle — keep music going when a playlist ends
                            Toggle(isOn: $player.autoPlaySimilar) {
                                HStack(spacing: 6) {
                                    Image(systemName: "infinity")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.ytRed)
                                    Text("Auto-Play Similar")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(white: 0.7))
                                }
                            }
                            .tint(Color.ytRed)
                            .padding(.horizontal, 8)
                            .padding(.top, 6)

                            // Output — headphones (Bluetooth) or the Watch's own speaker
                            Toggle(isOn: Binding(
                                get: { player.outputMode == .speaker },
                                set: { player.setOutputMode($0 ? .speaker : .headphones) }
                            )) {
                                HStack(spacing: 6) {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.ytRed)
                                    Text("Play on Watch Speaker")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(white: 0.7))
                                }
                            }
                            .tint(Color.ytRed)
                            .padding(.horizontal, 8)

                            // Diagnostics, on the main screen rather than buried behind the
                            // storage bar: it's needed exactly when something has gone wrong,
                            // which is the worst time to go hunting for it.
                            Button {
                                WatchDiagnostics.shared.sendToPhone(reason: "manual")
                                diagnosticsMessage = WatchDiagnostics.shared.lastExportSummary
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color(white: 0.5))
                                    Text("Send Diagnostics")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(white: 0.5))
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color(white: 0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 8)

                            if let diagnosticsMessage {
                                Text(diagnosticsMessage)
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color(white: 0.45))
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 2)
                            }

                            // Build number in plain sight — the first question after any
                            // report is which build is actually installed.
                            Text("v\(AppVersion.display)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Color(white: 0.28))
                                .frame(maxWidth: .infinity)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            // The widget opens ytwatch://nowplaying.
            .navigationDestination(isPresented: $openNowPlaying) {
                NowPlayingScreen()
            }
            .onOpenURL { url in
                guard url.scheme == "ytwatch", url.host == "nowplaying",
                      player.currentTrack != nil else { return }
                openNowPlaying = true
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if isRefreshing {
                        ProgressView()
                            .tint(Color.ytRed)
                            .scaleEffect(0.6)
                    } else {
                        Button {
                            isRefreshing = true
                            receiver.rescanFiles(force: true)
                            Task {
                                try? await Task.sleep(nanoseconds: 600_000_000)
                                withAnimation { isRefreshing = false }
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(white: 0.5))
                        }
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
        }
    }
}

// MARK: - Now Playing Card

private struct NowPlayingCard: View {
    let track: Track
    @ObservedObject private var player = WatchPlayer.shared

    private var fraction: Double {
        let d = player.duration, t = player.currentTime
        guard d.isFinite, t.isFinite, d > 0 else { return 0 }
        return min(1, max(0, t / d))
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                NavigationLink(destination: NowPlayingScreen()) {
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
                        .frame(width: 32, height: 32)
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
        HStack(spacing: 4) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.purple)
            if player.isSleepTimerEndOfTrack {
                Text("End of track")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color(white: 0.5))
            } else if let remaining = player.sleepTimerRemaining {
                Text(formatTimer(remaining))
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(white: 0.5))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.purple.opacity(0.1))
        .clipShape(Capsule())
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
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("\(track.artist) · \(playlistTitle)")
                    .font(.system(size: 9))
                    .foregroundStyle(Color(white: 0.35))
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(white: 0.07))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(6)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct OnlinePlaylistScreen: View {
    let playlist: Playlist
    @ObservedObject private var player = WatchPlayer.shared
    @State private var showPlayer = false

    var body: some View {
        List {
            if playlist.tracks.isEmpty {
                Text("No tracks").foregroundStyle(.secondary)
            }
            ForEach(playlist.tracks.indices, id: \.self) { index in
                let track = playlist.tracks[index]
                Button {
                    player.playOnlinePlaylist(playlist, at: index, resolver: ResolverSettings.shared.resolver)
                    showPlayer = true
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
        .navigationDestination(isPresented: $showPlayer) { NowPlayingScreen() }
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

// MARK: - Section Label

private struct SectionLabel: View {
    let title: String

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(white: 0.4))
                .textCase(.uppercase)
            Spacer()
        }
        .padding(.top, 6)
        .padding(.horizontal, 4)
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
                .frame(width: 36, height: 36)
                .overlay(
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("\(count) \(unit)")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(white: 0.38))
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(white: 0.2))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(white: 0.09))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Storage Indicator

private struct StorageIndicator: View {
    let usedMB: Double

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "internaldrive")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Color(white: 0.3))
            Text(String(format: "%.0f MB", usedMB))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color(white: 0.3))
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
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(white: 0.15))
                    .frame(width: 36, height: 36)
                    .overlay(
                        Image(systemName: "music.note.list")
                            .font(.system(size: 12, weight: .light))
                            .foregroundStyle(Color(white: 0.3))
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text("\(playlist.tracks.count) tracks")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(white: 0.38))
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(white: 0.2))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(white: 0.09))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
