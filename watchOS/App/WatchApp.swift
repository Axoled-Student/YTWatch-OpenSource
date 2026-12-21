import SwiftUI

enum WatchRoute: Hashable {
    case nowPlaying
    case search
    case settings
    case playlist(Playlist)
    case onlinePlaylist(Playlist)
    case artists
    case storage
    case sleepTimer
}

@main
struct YTWatchWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var navigationPath = NavigationPath()
    @State private var isNowPlayingTop = false

    init() {
        // Genuinely first: everything below — library decode, directory scan, WCSession,
        // audio-session setup, queue restore — is where a launch crash would come from, and
        // a handler installed after them can't see it.
        WatchCrashReporter.install()
        let previousCrash = WatchCrashReporter.takePreviousCrash()

        // If a marker survived, the previous run died mid-activity.
        let previous = CrashBreadcrumb.consumePrevious()
        // Stays set until the first view has been built, so a crash in the launch path
        // (library load, view construction) is reported as "launching" rather than as
        // whatever ran last. PlaylistListView's onAppear settles it.
        CrashBreadcrumb.mark(.launching)

        // Record the evidence before doing anything else that could fail.
        WatchDiagnostics.shared.log("launch \(AppVersion.display)")
        if let previous {
            WatchDiagnostics.shared.log("PREVIOUS RUN ENDED UNEXPECTEDLY during: \(previous)")
        }
        if let previousCrash {
            for line in previousCrash.split(separator: "\n").prefix(60) {
                WatchDiagnostics.shared.log(String(line))
            }
        }
        if previous != nil || previousCrash != nil {
            // Sent as soon as WatchConnectivity activates (see WatchFileReceiver), as a small
            // raw log with no directory scans. Waiting a fixed delay missed every crash that
            // happens within seconds of launch — which is exactly the one being chased.
            WatchDiagnostics.shared.crashReportPending = true
        }

        _ = WatchFileReceiver.shared  // activate WCSession
        WatchPlayer.shared.configureAudioSession()
        Task { await DirectStreamResolver.shared.warmUp() }
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $navigationPath) {
                PlaylistListView(
                    openSearch: { navigationPath.append(WatchRoute.search) },
                    openSettings: { navigationPath.append(WatchRoute.settings) }
                )
                .navigationDestination(for: WatchRoute.self) { route in
                    switch route {
                    case .nowPlaying:
                        NowPlayingScreen()
                            .onAppear { isNowPlayingTop = true }
                            .onDisappear { isNowPlayingTop = false }
                    case .search:
                        WatchSearchView()
                    case .settings:
                        WatchStreamingSettings()
                    case .playlist(let playlist):
                        TrackListView(playlist: playlist)
                    case .onlinePlaylist(let playlist):
                        OnlinePlaylistScreen(playlist: playlist)
                    case .artists:
                        ArtistListView()
                    case .storage:
                        StorageManagementView()
                    case .sleepTimer:
                        SleepTimerView()
                    }
                }
            }
            .environment(\.openNowPlaying) {
                guard !isNowPlayingTop else { return }
                navigationPath.append(WatchRoute.nowPlaying)
            }
            .onOpenURL { url in
                if url.scheme == "ytwatch", url.host == "nowplaying", WatchPlayer.shared.currentTrack != nil {
                    guard !isNowPlayingTop else { return }
                    navigationPath.append(WatchRoute.nowPlaying)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                WatchDiagnostics.shared.log("app active")
                // Re-sync sleep timer from absolute target after background
                WatchPlayer.shared.refreshSleepTimer()
                // Renew the speaker keep-alive session if it expired while the screen was off.
                WatchPlayer.shared.appBecameActive()
                WidgetPublisher.shared.schedule()
            case .inactive:
                WatchPlayer.shared.setClockPublishMode(.dimmed)
                // Wrist down / Crown press to Smart Stack: push the latest state before
                // watchOS takes the snapshot or suspends the app.
                WidgetPublisher.shared.publishNow()
            case .background:
                WatchPlayer.shared.setClockPublishMode(.suspended)
                // Screen-off/wrist-down is when playback problems are reported, so record
                // the transition — it's what correlates a stop with the app backgrounding.
                WatchDiagnostics.shared.log("app backgrounded (playing: \(WatchPlayer.shared.isPlaying))")
                WatchDiagnostics.shared.flush()
                // Hand the widget the latest state before watchOS may suspend us.
                WidgetPublisher.shared.publishNow()
                // Persist any deferred playlist changes before we can be suspended —
                // audio files are written immediately, but their metadata is debounced,
                // so without this a sync that finishes just before backgrounding leaves
                // tracks on disk that no playlist knows about.
                WatchFileReceiver.shared.flushLibraryNow()
                // Being killed while suspended with nothing in flight is routine, not a
                // crash. Anything still running (playback, an in-progress sync) keeps its
                // marker so a death there is still reported.
                if !WatchPlayer.shared.isPlaying && WatchFileReceiver.shared.receivingCount == 0 {
                    CrashBreadcrumb.clearForCleanExit()
                }
                // Free image memory while the screen is off (e.g. during a run) —
                // keeps the app well under the Watch's memory ceiling so long
                // playback sessions don't get jetsammed.
                WatchThumbnailCache.shared.clear()
            default:
                break
            }
        }
    }
}
