import SwiftUI

struct WatchSearchView: View {
    @ObservedObject private var settings = ResolverSettings.shared
    @ObservedObject private var player = WatchPlayer.shared
    @AppStorage("watchUsePhoneSearch") private var usePhoneSearch = false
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

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                TextField("Search music", text: $text)
                    .font(.footnote)
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("watchMusicSearch")
                if !query.isEmpty {
                    filterChips
                }
                if loading {
                    ProgressView("Searching…")
                } else if failed {
                    Button("Search failed. Retry") { retry += 1 }
                } else if !query.isEmpty {
                    if usingFallback {
                        Text("Resolver songs only").font(.caption2).foregroundStyle(.secondary)
                    } else if personalized {
                        Text("Personalized via iPhone").font(.caption2).foregroundStyle(.secondary)
                    }
                    if results.isEmpty {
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
        .toolbar {
            if player.currentTrack != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: openNowPlaying) { Image(systemName: "play.circle") }
                        .accessibilityLabel("Now Playing")
                }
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
            HStack(spacing: 4) {
                ForEach(Self.watchFilters, id: \.self) { item in
                    Button { filter = item } label: {
                        Text(item.rawValue)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(filter == item ? Color.white : Color.white.opacity(0.15), in: Capsule())
                            .foregroundStyle(filter == item ? Color.black : Color.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == item ? .isSelected : [])
                }
            }
        }
    }

    private func resultCard(_ result: YouTubeMusicCatalog.Result) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if result.top {
                Text("Top result").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            resultRow(result)
        }
        .padding(5)
        .background(.white.opacity(result.top ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
    }

    private func resultRow(_ result: YouTubeMusicCatalog.Result) -> some View {
        HStack(spacing: 7) {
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
        let size: CGFloat = result.top ? 42 : 28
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

    var body: some View {
        List {
            Section("Playback") {
                Toggle("Auto queue", isOn: $player.autoQueueOnline)
                NavigationLink("Streaming quality") { WatchQualityPicker() }
            }
            Section("Network") {
                Toggle("iPhone search proxy", isOn: $usePhoneSearch)
            }
            Section("Music Server") {
                ResolverURLEditor()
                    .buttonStyle(.bordered)
            }
        }
        .navigationTitle("Settings")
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
