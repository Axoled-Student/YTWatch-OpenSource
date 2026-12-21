import SwiftUI

struct WatchSearchView: View {
    @ObservedObject private var settings = ResolverSettings.shared
    @ObservedObject private var player = WatchPlayer.shared
    @AppStorage("watchUsePhoneSearch") private var usePhoneSearch = false
    @ObservedObject private var receiver = WatchFileReceiver.shared
    @State private var text = ""
    @State private var results: [YouTubeMusicCatalog.Result] = []
    @State private var filter: YouTubeMusicCatalog.Filter = .all
    @State private var usingFallback = false
    @State private var personalized = false
    @State private var loading = false
    @State private var failed = false
    @State private var retry = 0
    @Environment(\.openNowPlaying) private var openNowPlaying

    private static let watchFilters: [YouTubeMusicCatalog.Filter] = [.all, .songs, .videos]

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var localTracks: [(Track, Playlist)] {
        guard !query.isEmpty else { return [] }
        let q = query.lowercased()
        var matches: [(rank: Int, track: Track, playlist: Playlist)] = []
        var seen = Set<String>()
        for playlist in receiver.availablePlaylists {
            for track in playlist.tracks {
                let title = track.title.lowercased()
                let artist = track.artist.lowercased()
                let rank: Int
                if title == q {
                    rank = 0
                } else if title.hasPrefix(q) {
                    rank = 1
                } else if title.contains(q) {
                    rank = 2
                } else if artist.contains(q) {
                    rank = 3
                } else {
                    continue
                }
                if seen.insert(track.videoId).inserted {
                    matches.append((rank, track, playlist))
                }
            }
        }
        return matches
            .sorted { $0.rank < $1.rank }
            .prefix(15)
            .map { ($0.track, $0.playlist) }
    }

    private var localPlaylists: [Playlist] {
        guard !query.isEmpty else { return [] }
        let q = query.lowercased()
        return receiver.availablePlaylists.filter { $0.title.lowercased().contains(q) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    TextField("Search music", text: $text)
                        .font(.footnote)
                        .accessibilityIdentifier("watchMusicSearch")
                    if !text.isEmpty {
                        Button {
                            text = ""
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
                if !query.isEmpty {
                    let offlineTracks = localTracks
                    let offlinePlaylists = localPlaylists
                    if !offlineTracks.isEmpty || !offlinePlaylists.isEmpty {
                        Text("On Watch")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        ForEach(offlineTracks, id: \.0.videoId) { track, playlist in
                            Button {
                                if let idx = playlist.tracks.firstIndex(where: { $0.videoId == track.videoId }) {
                                    player.load(playlist: playlist, startAt: idx)
                                    openNowPlaying()
                                }
                            } label: {
                                localTrackRow(track: track, playlistTitle: playlist.title)
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(offlinePlaylists) { playlist in
                            NavigationLink(value: WatchRoute.playlist(playlist)) {
                                HStack(spacing: 8) {
                                    Image(systemName: "music.note.list")
                                        .font(.caption)
                                        .foregroundStyle(Color.ytRed)
                                        .frame(width: 28, height: 28)
                                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(playlist.title).font(.subheadline).lineLimit(1)
                                        Text("\(playlist.tracks.count) tracks · Offline")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(7)
                                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    filterChips
                }
                if loading {
                    ProgressView("Searching…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                } else if failed {
                    Button("Online search failed. Retry") { retry += 1 }
                } else if !query.isEmpty {
                    if usingFallback {
                        Text("Resolver songs only").font(.caption2).foregroundStyle(.secondary)
                    } else if personalized {
                        Text("Personalized via iPhone").font(.caption2).foregroundStyle(.secondary)
                    }
                    if results.isEmpty && localTracks.isEmpty && localPlaylists.isEmpty {
                        Text("No results").foregroundStyle(.secondary)
                    }
                    ForEach(results) { result in
                        if let track = result.track {
                            Button {
                                player.playOnline(track, from: results.compactMap(\.track), resolver: settings.resolver)
                                openNowPlaying()
                            } label: {
                                resultCard(result)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("onlineTrack-\(track.videoId)")
                        } else {
                            resultCard(result)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NowPlayingToolbarButton()
            }
        }
        .task(id: SearchRequest(query: query, baseURL: settings.baseURL, filter: filter, retry: retry)) {
            let requested = query
            let resolver = settings.resolver
            let requestedFilter = filter
            results = []
            failed = false
            usingFallback = false
            personalized = false
            loading = !requested.isEmpty
            guard !requested.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                let found: [YouTubeMusicCatalog.Result]
                do {
                    let request = WatchSearchProxy.Request(query: requested, filter: requestedFilter)
                    let result = try await WatchSearchProxy.search(
                        phone: { usePhoneSearch ? await WatchFileReceiver.shared.personalizedSearch(request) : nil },
                        anonymous: { try await YouTubeMusicCatalog().search(requested, filter: requestedFilter) }
                    )
                    try Task.checkCancellation()
                    let playable = result.results.filter { $0.track != nil }
                    if playable.isEmpty && (requestedFilter == .all || requestedFilter == .songs) {
                        let fallback = (try? await resolver.search(requested)) ?? []
                        try Task.checkCancellation()
                        if !fallback.isEmpty {
                            usingFallback = true
                            found = fallback.map(YouTubeMusicCatalog.Result.init(track:))
                        } else {
                            found = playable
                            personalized = result.personalized
                        }
                    } else {
                        found = playable
                        personalized = result.personalized
                    }
                } catch {
                    try Task.checkCancellation()
                    let fallback = try await resolver.search(requested)
                    try Task.checkCancellation()
                    usingFallback = true
                    found = fallback.map(YouTubeMusicCatalog.Result.init(track:))
                }
                try Task.checkCancellation()
                results = found
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                loading = false
            }
        }
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.watchFilters, id: \.self) { item in
                    Button { filter = item } label: {
                        Text(item.rawValue)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(filter == item ? Color.white : Color.white.opacity(0.16), in: Capsule())
                            .foregroundStyle(filter == item ? Color.black : Color.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == item ? .isSelected : [])
                }
            }
        }
    }

    private func localTrackRow(track: Track, playlistTitle: String) -> some View {
        HStack(spacing: 8) {
            if let img = WatchThumbnailCache.shared.image(for: track.videoId) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                Image(systemName: "music.note")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.subheadline).lineLimit(2)
                Text("\(track.artist) · \(playlistTitle)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Available offline")
        }
        .padding(7)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    private func resultCard(_ result: YouTubeMusicCatalog.Result) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if result.top {
                Text("Top result").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            resultRow(result)
        }
        .padding(7)
        .background(.white.opacity(result.top ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    private func resultRow(_ result: YouTubeMusicCatalog.Result) -> some View {
        HStack(spacing: 8) {
            thumbnail(for: result)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                    .font(result.top ? .headline : .subheadline)
                    .lineLimit(2)
                Text(result.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if let track = result.track { CacheIndicator(track: track) }
        }
    }

    private func thumbnail(for result: YouTubeMusicCatalog.Result) -> some View {
        let size: CGFloat = result.top ? 42 : 30
        return AsyncImage(url: result.thumbnailURL.flatMap { URL(string: $0) }) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
    }

    private struct SearchRequest: Hashable {
        let query: String
        let baseURL: URL
        let filter: YouTubeMusicCatalog.Filter
        let retry: Int
    }
}

struct CacheIndicator: View {
    let track: Track
    @ObservedObject private var receiver = WatchFileReceiver.shared

    var body: some View {
        if receiver.isAvailable(track.videoId) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Available offline")
        } else if receiver.streamCache.pending.contains(track.videoId) {
            ProgressView()
                .scaleEffect(0.55)
                .frame(width: 18, height: 18)
                .accessibilityLabel("Saving offline")
        }
    }
}

struct WatchStreamingSettings: View {
    @ObservedObject private var settings = ResolverSettings.shared
    @ObservedObject private var player = WatchPlayer.shared
    @AppStorage("watchUsePhoneSearch") private var usePhoneSearch = false
    @ObservedObject private var receiver = WatchFileReceiver.shared
    @State private var isRefreshing = false
    @State private var diagnosticsMessage: String?

    var body: some View {
        List {
            Section("Playback") {
                Toggle("Watch Speaker", isOn: Binding(
                    get: { player.outputMode == .speaker },
                    set: { player.setOutputMode($0 ? .speaker : .headphones) }
                ))
                .tint(Color.ytRed)

                Toggle("Auto-Play Similar", isOn: $player.autoPlaySimilar)
                    .tint(Color.ytRed)

                Toggle("Auto queue", isOn: $player.autoQueueOnline)
                    .tint(Color.ytRed)

                NavigationLink("Streaming quality") { WatchQualityPicker() }
                NavigationLink("Sleep Timer", value: WatchRoute.sleepTimer)
            }
            Section("Network") {
                Toggle("iPhone search proxy", isOn: $usePhoneSearch)
                    .tint(Color.ytRed)
            }

            Section("Library") {
                NavigationLink(value: WatchRoute.storage) {
                    HStack {
                        Text("Storage")
                        Spacer()
                        Text(String(format: "%.0f MB", receiver.cachedUsedMB))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    isRefreshing = true
                    receiver.rescanFiles(force: true)
                    Task {
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        withAnimation { isRefreshing = false }
                    }
                } label: {
                    HStack {
                        Text("Rescan Library")
                        Spacer()
                        if isRefreshing {
                            ProgressView().scaleEffect(0.6)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section("Music Server") {
                ResolverURLEditor()
                    .buttonStyle(.bordered)
            }

            Section("Diagnostics") {
                Button {
                    WatchDiagnostics.shared.sendToPhone(reason: "manual")
                    diagnosticsMessage = WatchDiagnostics.shared.lastExportSummary
                } label: {
                    Label("Send Diagnostics", systemImage: "square.and.arrow.up")
                }
                if let diagnosticsMessage {
                    Text(diagnosticsMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("v\(AppVersion.display)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NowPlayingToolbarButton()
            }
        }
    }
}

struct WatchQualityPicker: View {
    @ObservedObject private var settings = ResolverSettings.shared
    @State private var formats: [ResolverFormat] = []
    @State private var status = ""

    var body: some View {
        List {
            Picker("Quality", selection: $settings.formatID) {
                Text("Highest available").tag("")
                ForEach(formats) { format in Text(format.label).tag(format.itag) }
                if !settings.formatID.isEmpty, !formats.contains(where: { $0.id == settings.formatID }) {
                    Text("Saved preference").tag(settings.formatID)
                }
            }
            if !status.isEmpty { Text(status).font(.caption2).foregroundStyle(.secondary) }
            Text("Applies to new streams. Saved tracks play offline at their stored quality.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .navigationTitle("Quality")
        .task(id: settings.baseURL) {
            formats = []
            status = "Checking server formats…"
            // /resolve needs a video ID. Use the documented example before any track is selected.
            let id = WatchPlayer.shared.currentTrack?.videoId ?? "OjpX8ILe2N4"
            do {
                let catalog = try await settings.resolver.resolve(id)
                try Task.checkCancellation()
                formats = catalog.formats
                status = formats.isEmpty ? "No selectable formats reported." : ""
            } catch {
                if !Task.isCancelled { status = "Couldn’t check available formats." }
            }
        }
    }
}
