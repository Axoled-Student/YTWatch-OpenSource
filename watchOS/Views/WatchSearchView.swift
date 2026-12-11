import SwiftUI

struct WatchSearchView: View {
    @ObservedObject private var settings = ResolverSettings.shared
    @ObservedObject private var receiver = WatchFileReceiver.shared
    @ObservedObject private var player = WatchPlayer.shared
    @State private var text = ""
    @State private var results: [Track] = []
    @State private var loading = false
    @State private var failed = false
    @State private var retry = 0
    @State private var showPlayer = false

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            TextField("Songs or artists", text: $text)
                .accessibilityIdentifier("watchMusicSearch")
            if query.isEmpty {
                Label("Find music on your Watch", systemImage: "magnifyingglass")
                    .foregroundStyle(.secondary)
            } else if loading {
                ProgressView("Searching…")
            } else if failed {
                Button("Search failed. Retry") { retry += 1 }
            } else if results.isEmpty {
                Text("No songs found").foregroundStyle(.secondary)
            } else {
                ForEach(results) { track in
                    Button {
                        player.playOnline(track, from: results, resolver: settings.resolver)
                        showPlayer = true
                    } label: {
                        HStack(spacing: 6) {
                            thumbnail(for: track)
                            VStack(alignment: .leading) {
                                Text(track.title).lineLimit(2)
                                Text(track.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            CacheIndicator(track: track)
                        }
                    }
                    .accessibilityIdentifier("onlineTrack-\(track.videoId)")
                }
            }
        }
        .navigationTitle("Search")
        .navigationDestination(isPresented: $showPlayer) { NowPlayingScreen() }
        .toolbar {
            if player.currentTrack != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showPlayer = true } label: { Image(systemName: "play.circle") }
                        .accessibilityLabel("Now Playing")
                }
            }
        }
        .task(id: SearchRequest(query: query, baseURL: settings.baseURL, retry: retry)) {
            let requested = query
            let resolver = settings.resolver
            results = []
            failed = false
            loading = !requested.isEmpty
            guard !requested.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                let found = try await resolver.search(requested)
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

    private func thumbnail(for track: Track) -> some View {
        AsyncImage(url: track.thumbnailURL.flatMap { URL(string: $0) }) { phase in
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
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
    }

    private struct SearchRequest: Hashable {
        let query: String
        let baseURL: URL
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

    var body: some View {
        List {
            Section("Playback") {
                Toggle("Auto queue", isOn: $player.autoQueueOnline)
                NavigationLink("Streaming quality") { WatchQualityPicker() }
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
