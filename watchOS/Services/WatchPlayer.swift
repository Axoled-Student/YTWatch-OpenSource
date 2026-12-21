//
//  WatchPlayer.swift
//  YTWatch
//
//  Core playback engine for the Apple Watch.
//
//  Architecture Notes:
//  - Uses a single `AVPlayer` instance across the entire lifecycle to prevent Jetsam memory
//    crashes caused by allocating a new player for every track.
//  - Handles padded audio containers gracefully (common with scraped audio streams) using
//    a custom stall detection timer.
//  - Fully integrates with `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` for lock screen controls.
//

import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import WatchKit
import ImageIO

enum RepeatMode: String {
    case none, one, all

    var next: RepeatMode {
        switch self {
        case .none: return .all
        case .all:  return .one
        case .one:  return .none
        }
    }

    var sfSymbol: String {
        switch self {
        case .none, .all: return "repeat"
        case .one:        return "repeat.1"
        }
    }
}

/// Where audio plays. Headphones uses watchOS long-form audio (Bluetooth only, runs in the
/// background natively). Speaker uses the default policy, which routes to the built-in
/// speaker, and relies on SpeakerRuntime to keep the app alive with the screen off.
enum AudioOutputMode: String {
    case headphones, speaker

    var label: String { self == .speaker ? "Watch Speaker" : "Headphones" }
    var sfSymbol: String {
        if self == .speaker { return "speaker.wave.2.fill" }
        return UIImage(systemName: "airpods") != nil ? "airpods" : "headphones"
    }
}

struct RecentPlay: Codable, Identifiable {
    var id: String { trackVideoId }
    let trackVideoId: String
    let trackTitle: String
    let trackArtist: String
    let trackDurationSeconds: Int
    let playlistId: String
    let playlistTitle: String
    let date: Date

    init(track: Track, playlistId: String, playlistTitle: String, date: Date) {
        self.trackVideoId = track.videoId
        self.trackTitle = track.title
        self.trackArtist = track.artist
        self.trackDurationSeconds = track.durationSeconds
        self.playlistId = playlistId
        self.playlistTitle = playlistTitle
        self.date = date
    }

    var asTrack: Track {
        Track(id: trackVideoId, videoId: trackVideoId, title: trackTitle, artist: trackArtist, durationSeconds: trackDurationSeconds)
    }
}

/// Dedicated observable clock so only progress views redraw each second instead of
/// re-evaluating every screen observing WatchPlayer.shared.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
}

@MainActor
final class WatchPlayer: ObservableObject {

    static let shared = WatchPlayer()

    enum ClockPublishMode {
        case live
        case dimmed
        case suspended
    }

    let clock = PlaybackClock()
    private var clockPublishMode: ClockPublishMode = .live

    @Published var currentTrack: Track?
    @Published var currentPlaylist: Playlist?
    @Published var isPlaying = false {
        didSet { if isPlaying != oldValue { updateSpeakerRuntime() } }
    }
    @Published private(set) var outputMode: AudioOutputMode =
        AudioOutputMode(rawValue: UserDefaults.standard.string(forKey: "audioOutputMode") ?? "") ?? .headphones
    @Published private(set) var activeAudioOutput: AudioOutputMode?
    private var audioOutputRevision = 0
    private(set) var currentTime: Double = 0 {
        didSet {
            switch clockPublishMode {
            case .live:
                if abs(currentTime - clock.currentTime) >= 0.45 || currentTime == 0 {
                    clock.currentTime = currentTime
                }
            case .dimmed:
                if currentTime == 0 || currentTime < clock.currentTime || abs(currentTime - clock.currentTime) >= 5.0 {
                    clock.currentTime = currentTime
                }
            case .suspended:
                if currentTime == 0 && clock.currentTime != 0 {
                    clock.currentTime = 0
                }
            }
        }
    }
    private(set) var duration: Double = 0 {
        didSet {
            if abs(duration - clock.duration) >= 0.1 || duration == 0 {
                clock.duration = duration
            }
        }
    }
    @Published var error: String?
    @Published var isShuffled = false
    @Published var repeatMode: RepeatMode = .none
    /// The player's own gain, on top of the system volume. Full by default: the system
    /// volume (Digital Crown / volume HUD) is what the wearer adjusts, and anything lower
    /// here just caps it — 0.5 made the Watch speaker too quiet even at 100%.
    @Published var currentVolume: Float = 1.0
    /// Extra loudness for the Watch speaker (see BoostRenderer). Persisted.
    @Published private(set) var volumeBoost: VolumeBoost =
        VolumeBoost(rawValue: UserDefaults.standard.integer(forKey: "volumeBoostDB")) ?? .off
    /// True while the boosted copy of the song that should be playing is being made.
    @Published private(set) var boostPreparing = false
    /// When a playlist ends, keep playing an endless shuffle of the whole library
    /// instead of stopping.
    @Published var autoPlaySimilar: Bool = (UserDefaults.standard.object(forKey: "autoPlaySimilar") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoPlaySimilar, forKey: "autoPlaySimilar") }
    }
    /// Bumped whenever the play queue is edited, so views re-read `upNextTracks`.
    @Published private(set) var queueRevision = 0
    @Published var autoQueueOnline = UserDefaults.standard.object(forKey: "autoQueueOnline") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoQueueOnline, forKey: "autoQueueOnline")
            guard radioSeed != nil else { return }
            if autoQueueOnline {
                queue.append(suspendedOnlineIndices)
                suspendedOnlineIndices = []
                queueRevision += 1
                WidgetPublisher.shared.schedule()
                extendOnlineQueueIfNeeded()
            } else {
                refillTask?.cancel()
                refillTask = nil
                waitingForRefill = false
                suspendedOnlineIndices = queue.upNext(limit: queue.order.count)
                queue.trimUpcoming()
                queueRevision += 1
                WidgetPublisher.shared.schedule()
                if finishedGeneration == playbackGeneration, isPlaying { stopPlayback() }
            }
        }
    }
    @Published private(set) var artworkRevision = 0
    private var onlineResolver: MusicResolver?
    private var onlineCandidates: [Track] = []
    private var radioSeed: String?
    private var radioCursor = YouTubeMusicCatalog.RadioCursor()
    private var radioPending: [Track] = []
    private var radioFailed = false
    private var suspendedOnlineIndices: [Int] = []
    private var relatedQueries: Set<String> = []
    private var refillTask: Task<Void, Never>?
    private var waitingForRefill = false
    private var sourceTask: Task<Void, Never>?
    private var currentStreamURL: URL?
    private var currentStreamDuration: Double?
    private var streamStartedAt: Date?
    private var streamWaitingSince: Date?
    private var currentStreamIsDirect = false
    private var fallbackStreamAttempted = false
    private var streamCacheRequested = false
    private var preloadTask: Task<Void, Never>?
    private var preloadingVideoId: String?

    // Sleep timer
    @Published var sleepTimerRemaining: TimeInterval? = nil
    private var sleepTimer: Timer?
    private var sleepTimerTarget: Date? // absolute target time — survives background

    // Track change toast
    @Published var trackChangeToast: Track? = nil

    // Recently played tracking
    @Published var recentlyPlayed: [RecentPlay] = []
    private static let maxRecentPlays = 200  // also ranks artists by last listen

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var currentIndex = 0

    /// Tested, crash-proof queue logic (see PlaybackQueue + PlaybackCoreTests).
    private var queue = PlaybackQueue()
    private var rng = SystemRandomNumberGenerator()
    private var wasPlayingBeforeInterruption = false
    private var timeObserverTick = 0
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    // Incremented each time we start a new track — guards against stale async callbacks
    private var playbackGeneration: Int = 0
    private var sessionActivated = false
    // Stall detection — catches tracks where container duration > actual audio
    private var stallDetector = StallDetector()
    /// Catches playback that silently stopped while we still intend to play (see type).
    private var playbackWatchdog = PlaybackWatchdog()
    /// Catches a track that ended without the end notification arriving.
    private var endOfItemDetector = EndOfItemDetector()
    /// Fails the start attempt if audio-session activation never calls back.
    private var activationTimeout: Task<Void, Never>?
    private var stallTimer: Timer?
    private var failObserver: NSObjectProtocol?
    /// Set when Bluetooth audio disappears mid-playback, so playback can resume on its
    /// own when the headphones reconnect — they drop out routinely during a run.
    private var routeLossPauseDate: Date?
    private static let routeResumeWindow: TimeInterval = 300
    /// Last moment audio was confirmed flowing; lets a route-loss that arrives just after
    /// an interruption already paused us still count as "was playing".
    private var lastAudibleAt: Date?
    /// The known duration from track metadata (API-sourced, accurate).
    /// Separate from `duration` which may be overwritten by AVPlayer container duration.
    private var knownTrackDuration: Double = 0
    /// Guards against double-advance — a finishing track can trigger the end
    /// notification, duration detection, and stall detection all at once.
    private var finishedGeneration: Int = -1
    /// Bounded skip counter — prevents infinite recursion/crash when nothing is playable.
    private var consecutiveFailures: Int = 0
    private static let maxConsecutiveFailures = 40

    // MARK: - Session setup

    func configureAudioSession() {
        applySessionCategory()
        updateActiveAudioOutput()
        setupRemoteControls()
        setupInterruptionHandling()
        setupRouteChangeHandling()
        loadRecentlyPlayed()
        restoreLastPlayed()
    }

    private func applySessionCategory() {
        do {
            let session = AVAudioSession.sharedInstance()
            // Long-form audio presents the watchOS system route picker when headphones are needed.
            // Default policy can use the built-in speaker where watchOS permits it; it does not force that route.
            let policy: AVAudioSession.RouteSharingPolicy = outputMode == .speaker ? .default : .longFormAudio
            try session.setCategory(.playback, mode: .default, policy: policy)
        } catch {
            self.error = "Audio session: \(error.localizedDescription)"
        }
    }

    func toggleAudioOutput() {
        let current = activeAudioOutput ?? outputMode
        setOutputMode(current == .speaker ? .headphones : .speaker, activateWhenPaused: true)
    }

    /// Switch between headphones and the built-in speaker, keeping the current track.
    func setOutputMode(_ mode: AudioOutputMode, activateWhenPaused: Bool = false) {
        guard mode != outputMode || activateWhenPaused else { return }
        WatchDiagnostics.shared.log("output mode -> \(mode.rawValue)")
        let wasPlaying = isPlaying
        if wasPlaying { pause() }
        audioOutputRevision += 1
        outputMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "audioOutputMode")
        cancelActivationTimeout()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        sessionActivated = false
        applySessionCategory()
        updateActiveAudioOutput()
        haptic(.click)
        if mode == .headphones { SpeakerRuntime.shared.stop() }
        if volumeBoost != .off, currentTrack != nil, currentStreamURL == nil {
            // The loaded file is the boosted copy or the original; switch to the other.
            isPlaying = wasPlaying
            refreshBoostForCurrentTrack()
        } else if wasPlaying {
            play()
        } else if activateWhenPaused {
            activateAudioSession { [weak self] success, _ in
                guard let self else { return }
                if success {
                    self.sessionActivated = true
                } else if self.outputMode == .headphones {
                    self.error = "Connect Bluetooth headphones to use this output."
                }
            }
        }
        WidgetPublisher.shared.schedule()
    }

    // MARK: - Volume boost

    /// The boost in effect: only on the speaker.
    private var activeBoost: VolumeBoost? {
        outputMode == .speaker && volumeBoost != .off ? volumeBoost : nil
    }

    func setVolumeBoost(_ boost: VolumeBoost) {
        guard boost != volumeBoost else { return }
        volumeBoost = boost
        UserDefaults.standard.set(boost.rawValue, forKey: "volumeBoostDB")
        WatchDiagnostics.shared.log("volume boost -> \(boost.label)")
        haptic(.click)
        if boost == .off { BoostRenderer.shared.clearAll() }
        guard outputMode == .speaker, currentTrack != nil else { return }
        refreshBoostForCurrentTrack()
    }

    /// Prefer the local file (boosted if ready and wanted) over the stream.
    private func playbackURL(for track: Track) -> URL? {
        guard let raw = WatchFileReceiver.shared.audioURL(for: track.videoId) else { return currentStreamURL }
        if let boost = activeBoost,
           let boosted = BoostRenderer.shared.cachedURL(videoId: track.videoId, boost: boost) {
            return boosted
        }
        return raw
    }

    /// Reload the current song at the same position from the right file (original, or
    /// boosted copy — rendering it first if needed).
    private func refreshBoostForCurrentTrack() {
        guard currentStreamURL == nil else {
            if isPlaying { play() }
            return
        }
        guard let track = currentTrack,
              let raw = WatchFileReceiver.shared.audioURL(for: track.videoId) else { return }
        let gen = playbackGeneration
        guard let boost = activeBoost else {
            swapCurrentAudio(to: raw)
            return
        }
        if let ready = BoostRenderer.shared.cachedURL(videoId: track.videoId, boost: boost) {
            swapCurrentAudio(to: ready)
            prepareUpcomingBoost()
            return
        }
        boostPreparing = true
        Task { @MainActor [weak self] in
            let rendered = await BoostRenderer.shared.render(
                videoId: track.videoId, source: raw, boost: boost, exclusive: true)
            guard let self, self.playbackGeneration == gen,
                  self.currentTrack?.videoId == track.videoId else { return }
            self.boostPreparing = false
            guard let rendered else { return } // keep playing the original
            self.swapCurrentAudio(to: rendered)
            self.prepareUpcomingBoost()
        }
    }

    /// Replace the loaded file for the current song, keeping position and play state.
    /// beginPlayback seeks to `currentTime`.
    private func swapCurrentAudio(to url: URL) {
        guard currentTrack != nil else { return }
        WatchDiagnostics.shared.log("  switching audio file at \(WatchDiagnostics.seconds(currentTime))")
        removeItemObservers()
        stopStallTimer()
        playerItem = nil
        playbackGeneration += 1
        stallDetector.reset()
        endOfItemDetector.reset()
        playbackWatchdog.userTookControl()
        activateSessionAndPlay(url: url, generation: playbackGeneration)
    }

    /// Make the next song's boosted copy while this one plays; drop older copies.
    private func prepareUpcomingBoost() {
        guard let boost = activeBoost else { return }
        var keep = Set<String>()
        if let current = currentTrack { keep.insert(current.videoId) }
        let next = upNextTracks.first
        if let next { keep.insert(next.videoId) }
        BoostRenderer.shared.prune(keeping: keep)
        guard let next, BoostRenderer.shared.cachedURL(videoId: next.videoId, boost: boost) == nil,
              let raw = WatchFileReceiver.shared.audioURL(for: next.videoId) else { return }
        Task { @MainActor in
            _ = await BoostRenderer.shared.render(videoId: next.videoId, source: raw, boost: boost)
        }
    }

    private func updateSpeakerRuntime() {
        guard outputMode == .speaker else {
            SpeakerRuntime.shared.stop()
            return
        }
        if isPlaying {
            SpeakerRuntime.shared.ensureRunning()
        } else {
            SpeakerRuntime.shared.scheduleStopAfterPause()
        }
    }

    /// Called when the app changes foreground visibility: publishes at full cadence while
    /// active, throttles to 5s/track-change in Always-On Display (.dimmed), and suppresses
    /// periodic UI publishes while backgrounded (.suspended).
    func setClockPublishMode(_ mode: ClockPublishMode) {
        clockPublishMode = mode
        if mode != .suspended {
            clock.currentTime = currentTime
            clock.duration = duration
        }
    }

    /// Called when the app comes back on screen: renews an expired speaker session.
    func appBecameActive() {
        setClockPublishMode(.live)
        if outputMode == .speaker && isPlaying {
            SpeakerRuntime.shared.ensureRunning()
        }
    }

    /// Long-form sessions must use the async activate(options:); default-policy sessions
    /// (speaker) use plain setActive. Completion always runs on the main actor.
    private func activateAudioSession(_ completion: @escaping @MainActor @Sendable (Bool, Error?) -> Void) {
        let session = AVAudioSession.sharedInstance()
        if outputMode == .speaker {
            do {
                try session.setActive(true)
                updateActiveAudioOutput()
                completion(true, nil)
            } catch {
                completion(false, error)
            }
            return
        }
        // This legacy API calls back off the main actor. Without @Sendable, Swift 6
        // inherits this method's actor and traps before the Task can dispatch to it.
        let revision = audioOutputRevision
        session.activate(options: []) { @Sendable [weak self] success, activationError in
            Task { @MainActor in
                guard let self, self.audioOutputRevision == revision else { return }
                self.updateActiveAudioOutput()
                completion(success, activationError)
            }
        }
    }

    private var activationRetryCount = 0
    private static let maxActivationRetries = 3

    private func activateSessionAndPlay(url: URL, generation: Int) {
        if sessionActivated {
            activationRetryCount = 0
            beginPlayback(url: url, generation: generation)
            return
        }
        // Activation is asynchronous and can simply never call back (it is entered on every
        // track start after an interruption, since `.began` clears sessionActivated). While
        // waiting, the stall timer is stopped and no item is installed, so nothing else is
        // watching: playback would die silently showing the new track's title. Time it out.
        startActivationTimeout(generation: generation)
        WatchDiagnostics.shared.log("  activating audio session")
        let revision = audioOutputRevision
        activateAudioSession { [weak self] success, activationError in
            guard let self, self.playbackGeneration == generation else { return }
            guard success else {
                if self.activationRetryCount < Self.maxActivationRetries {
                    self.activationRetryCount += 1
                    let delay = UInt64(self.activationRetryCount) * 500_000_000
                    print("[Player] Activation retry \(self.activationRetryCount)/\(Self.maxActivationRetries)")
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: delay)
                        guard let self, self.playbackGeneration == generation,
                              self.audioOutputRevision == revision else { return }
                        self.activateSessionAndPlay(url: url, generation: generation)
                    }
                } else {
                    self.activationRetryCount = 0
                    self.cancelActivationTimeout()
                    WatchDiagnostics.shared.log("audio session activation failed: \(activationError?.localizedDescription ?? "unknown")")
                    self.error = "Audio activation failed: \(activationError?.localizedDescription ?? "unknown")"
                    // playTrack no longer empties the player up front (so track handoffs
                    // stay gapless), so the previous item may still be loaded here. Clear
                    // it, or "play" would resume the old song under the new one's title.
                    self.tearDownPlayer()
                    self.isPlaying = false
                }
                return
            }
            self.activationRetryCount = 0
            self.sessionActivated = true
            WatchDiagnostics.shared.log("  audio session active")
            if let item = self.playerItem, self.player?.currentItem === item {
                self.cancelActivationTimeout()
                if self.isPlaying { self.player?.play() }
                self.updateNowPlaying()
            } else {
                self.beginPlayback(url: url, generation: generation)
            }
        }
    }

    /// Longer than the retry ladder (0.5 + 1.0 + 1.5s) so it only fires on a genuine hang.
    private static let activationTimeoutSeconds: UInt64 = 8

    private func startActivationTimeout(generation: Int) {
        activationTimeout?.cancel()
        activationTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.activationTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.playbackGeneration == generation, !self.sessionActivated else { return }
            self.cancelActivationTimeout()
            self.playbackGeneration += 1 // invalidate any late activation callback
            if !self.isPlaying {
                // A pause during activation is intentional. Invalidate the delayed
                // activation callback so it cannot install an item after this timeout.
                self.tearDownPlayer()
                return
            }
            WatchDiagnostics.shared.log("audio session activation timed out")
            self.activationRetryCount = 0
            self.error = self.outputMode == .speaker
                ? "Speaker didn't start. Tap Play to retry."
                : "Connect your headphones and tap Play."
            self.stopPlayback()
        }
    }

    private func cancelActivationTimeout() {
        activationTimeout?.cancel()
        activationTimeout = nil
    }

    func setVolume(_ vol: Float) {
        let clamped = max(0, min(1, vol))
        currentVolume = clamped
        player?.volume = clamped
    }

    // MARK: - Playback control

    func load(playlist: Playlist, startAt index: Int = 0) {
        resetOnlineQueue()
        currentPlaylist = playlist
        consecutiveFailures = 0
        playbackWatchdog.userTookControl()
        buildQueue(startingAt: index)
        guard let idx = queue.currentIndex else {
            error = "No downloaded tracks in \(playlist.title)"
            stopPlayback()
            return
        }
        currentIndex = idx
        playTrack(at: currentIndex)
    }

    func playOnline(_ track: Track, from results: [Track], resolver: MusicResolver) {
        resetOnlineQueue()
        onlineResolver = resolver
        onlineCandidates = results
        radioSeed = track.videoId
        isShuffled = false
        repeatMode = .none
        consecutiveFailures = 0
        playbackWatchdog.userTookControl()
        currentPlaylist = Playlist(id: "__online_search__", title: "Radio", thumbnailURL: nil, tracks: [track])
        buildQueue(startingAt: 0)
        playTrack(at: 0)
    }

    func playOnlinePlaylist(_ playlist: Playlist, at index: Int, resolver: MusicResolver) {
        guard playlist.tracks.indices.contains(index) else { return }
        resetOnlineQueue()
        onlineResolver = resolver
        isShuffled = false
        repeatMode = .none
        consecutiveFailures = 0
        playbackWatchdog.userTookControl()
        currentPlaylist = playlist
        buildQueue(startingAt: index)
        playTrack(at: index)
    }

    private func resetOnlineQueue() {
        refillTask?.cancel()
        refillTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        preloadingVideoId = nil
        waitingForRefill = false
        onlineResolver = nil
        onlineCandidates = []
        radioSeed = nil
        radioCursor = YouTubeMusicCatalog.RadioCursor()
        radioPending = []
        radioFailed = false
        suspendedOnlineIndices = []
        relatedQueries = []
    }

    private func extendOnlineQueueIfNeeded() {
        guard autoQueueOnline, let resolver = onlineResolver, let track = currentTrack,
              let seed = radioSeed, queue.upNext(limit: 3).count < 3, refillTask == nil else { return }
        if !radioPending.isEmpty {
            appendOnlineCandidates(radioPending)
            let queued = Set(currentPlaylist?.tracks.map(\.videoId) ?? [])
            radioPending.removeAll { queued.contains($0.videoId) }
            if queue.upNext(limit: 3).count >= 3 { return }
        }
        if !radioFailed, radioCursor.hasMore {
            let continuation = radioCursor.continuation
            refillTask = Task { [weak self] in
                let page = try? await YouTubeMusicCatalog().radio(seed: seed, continuation: continuation)
                guard let self, !Task.isCancelled else { return }
                self.refillTask = nil
                if let page {
                    self.radioCursor.consume(page)
                    let queued = self.currentPlaylist?.tracks.map(\.videoId) ?? []
                    self.radioPending = StreamingQueue.additions(from: page.tracks, excluding: Set(queued), limit: page.tracks.count)
                    // A duplicate-only page still consumes its token; do not leave an ended track waiting.
                    if self.radioPending.isEmpty { self.radioFailed = true }
                } else {
                    self.radioFailed = true
                }
                self.extendOnlineQueueIfNeeded()
                self.resumeAfterRefillIfNeeded()
            }
            return
        }
        appendOnlineCandidates(onlineCandidates)
        guard queue.upNext(limit: 3).count < 3 else { return }
        // This resolver has no related endpoint or pagination; search by artist once per queue.
        let query = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, relatedQueries.insert(query.lowercased()).inserted else { return }
        refillTask = Task { [weak self] in
            let results = try? await resolver.search(query)
            guard let self, !Task.isCancelled else { return }
            self.refillTask = nil
            if let results { self.appendOnlineCandidates(results) }
            self.resumeAfterRefillIfNeeded()
        }
    }

    private func resumeAfterRefillIfNeeded() {
        guard waitingForRefill, refillTask == nil || !queue.upNext(limit: 1).isEmpty else { return }
        waitingForRefill = false
        if isPlaying { advanceQueue(forward: true, reason: "online queue refilled") }
    }

    private func appendOnlineCandidates(_ candidates: [Track]) {
        guard var playlist = currentPlaylist else { return }
        let additions = StreamingQueue.additions(from: candidates, excluding: Set(playlist.tracks.map(\.videoId)), limit: 12)
        guard !additions.isEmpty else { return }
        let start = playlist.tracks.count
        playlist.tracks.append(contentsOf: additions)
        queue.append(Array(start..<playlist.tracks.count))
        currentPlaylist = playlist
        queueRevision += 1
        WidgetPublisher.shared.schedule()
        preloadNextOnlineTrack(downloadAudio: currentStreamURL == nil || streamCacheRequested)
    }

    private func preloadNextOnlineTrack(downloadAudio: Bool) {
        guard let resolver = onlineResolver, let next = upNextTracks.first else {
            preloadTask?.cancel()
            preloadTask = nil
            preloadingVideoId = nil
            return
        }
        let videoId = next.videoId
        let formatID = ResolverSettings.shared.formatID
        let receiver = WatchFileReceiver.shared

        if receiver.audioURL(for: videoId) != nil {
            if preloadingVideoId != nil {
                preloadTask?.cancel()
                preloadTask = nil
                preloadingVideoId = nil
            }
            if receiver.thumbnailURL(for: videoId) == nil {
                Task { _ = await receiver.cacheStreamArtwork(for: next) }
            }
            return
        }

        if !downloadAudio || ProcessInfo.processInfo.isLowPowerModeEnabled {
            if DirectStreamResolver.preferDirectStream(formatID: formatID, baseURL: resolver.baseURL) {
                Task { await DirectStreamResolver.shared.prefetch(videoId) }
            }
            if !ProcessInfo.processInfo.isLowPowerModeEnabled, receiver.thumbnailURL(for: videoId) == nil {
                Task { _ = await receiver.cacheStreamArtwork(for: next) }
            }
            return
        }

        if preloadingVideoId == videoId, preloadTask != nil { return }
        preloadTask?.cancel()
        preloadingVideoId = videoId
        preloadTask = Task { @MainActor [weak self] in
            defer {
                if self?.preloadingVideoId == videoId {
                    self?.preloadTask = nil
                    self?.preloadingVideoId = nil
                }
            }
            async let artworkTask: Bool = receiver.cacheStreamArtwork(for: next)
            let streamURL = await Self.resolvePreloadURL(for: videoId, resolver: resolver, formatID: formatID)
            guard !Task.isCancelled, let streamURL else {
                _ = await artworkTask
                return
            }
            let cached = await receiver.cacheStreamAsync(streamURL, track: next)
            _ = await artworkTask
            if cached {
                WatchDiagnostics.shared.log("preloaded next \"\(next.title.prefix(30))\"")
            }
        }
    }

    private static func resolvePreloadURL(for videoId: String, resolver: MusicResolver, formatID: String) async -> URL? {
        if DirectStreamResolver.preferDirectStream(formatID: formatID, baseURL: resolver.baseURL) {
            if let direct = await DirectStreamResolver.shared.resolveStream(videoId) {
                return direct.url
            }
            return resolver.streamURL(videoId)
        }
        if formatID.isEmpty {
            return resolver.streamURL(videoId)
        }
        if let catalog = try? await resolver.resolve(videoId),
           let url = catalog.preferred(formatID).flatMap({ resolver.streamURL(videoId, format: $0) }) {
            return url
        }
        if let direct = await DirectStreamResolver.shared.resolveStream(videoId) {
            return direct.url
        }
        return resolver.streamURL(videoId)
    }

    /// Shuffle every downloaded track across ALL albums/playlists and play them in
    /// random order. Loops forever (repeat all) so it keeps going through everything.
    func playAllShuffled() {
        startLibraryShuffle(id: "__all_songs__", title: "Shuffle All", userInitiated: true)
    }

    /// Endless library shuffle used to auto-continue when a playlist ends.
    private func beginAutoMix() {
        startLibraryShuffle(id: "__auto_mix__", title: "Auto Mix", userInitiated: false)
    }

    /// - Parameter userInitiated: false for the automatic continuation. That path must not
    ///   reset the failure counters — it's reached from the skip loop itself, and resetting
    ///   there would let a library of unplayable files cycle forever instead of stopping.
    private func startLibraryShuffle(id: String, title: String, userInitiated: Bool) {
        // Gather every available track across all playlists, deduped by videoId
        var seen = Set<String>()
        var tracks: [Track] = []
        for pl in WatchFileReceiver.shared.availablePlaylists {
            for t in pl.tracks where seen.insert(t.videoId).inserted {
                tracks.append(t)
            }
        }
        guard !tracks.isEmpty else {
            error = "No downloaded tracks"
            stopPlayback()
            return
        }

        let synthetic = Playlist(id: id, title: title, thumbnailURL: nil, tracks: tracks)
        resetOnlineQueue()
        isShuffled = true
        repeatMode = .all
        currentPlaylist = synthetic
        if userInitiated {
            consecutiveFailures = 0
            playbackWatchdog.userTookControl()
        }
        queueRevision += 1
        buildQueue(startingAt: Int.random(in: 0..<tracks.count))
        guard let idx = queue.currentIndex else { stopPlayback(); return }
        if userInitiated { haptic(.start) }
        currentIndex = idx
        playTrack(at: currentIndex)
    }

    // MARK: - Queue Editing

    /// Remove a track from the Up Next queue (only affects not-yet-played items).
    func removeFromQueue(videoId: String) {
        guard let playlist = currentPlaylist,
              let trackIdx = playlist.tracks.firstIndex(where: { $0.videoId == videoId }) else { return }
        queue.remove(trackIndex: trackIdx)
        queueRevision += 1
        haptic(.click)
        WidgetPublisher.shared.schedule()
        preloadNextOnlineTrack(downloadAudio: currentStreamURL == nil || streamCacheRequested)
    }

    /// Move a queued track to play immediately after the current one.
    func playTrackNext(videoId: String) {
        guard let playlist = currentPlaylist,
              let trackIdx = playlist.tracks.firstIndex(where: { $0.videoId == videoId }) else { return }
        queue.moveToNext(trackIndex: trackIdx)
        queueRevision += 1
        haptic(.click)
        WidgetPublisher.shared.schedule()
        preloadNextOnlineTrack(downloadAudio: currentStreamURL == nil || streamCacheRequested)
    }

    /// Jump directly to a queued track in Up Next and start playing it.
    func playQueuedTrack(videoId: String) {
        guard let playlist = currentPlaylist,
              let trackIdx = playlist.tracks.firstIndex(where: { $0.videoId == videoId }),
              let idx = queue.jumpTo(trackIndex: trackIdx) else { return }
        queueRevision += 1
        currentIndex = idx
        haptic(.click)
        playTrack(at: idx)
    }

    func play() {
        routeLossPauseDate = nil
        playbackWatchdog.userTookControl()
        if sourceTask != nil {
            isPlaying = true
            updateNowPlaying()
            return
        }
        if activationTimeout != nil {
            // A previous item's AVPlayerItem can still be installed during a handoff.
            // Let the pending activation complete instead of replaying that old item.
            isPlaying = true
            updateNowPlaying()
            return
        }
        // A finished item is still loaded, parked at its end, so "play" on it would be
        // silent — move on to the next track instead.
        if player?.currentItem != nil, finishedGeneration == playbackGeneration {
            advanceQueue(forward: true, reason: "play pressed on a finished track")
            return
        }
        if !sessionActivated, let track = currentTrack,
           let url = playbackURL(for: track) {
            isPlaying = true
            activateSessionAndPlay(url: url, generation: playbackGeneration)
            return
        }
        guard player?.currentItem != nil else {
            // No item loaded — (re)load the current track
            if let track = currentTrack,
               let url = playbackURL(for: track) {
                knownTrackDuration = track.durationSeconds > 0 ? Double(track.durationSeconds) : 0
                if duration <= 0 { duration = knownTrackDuration }
                stallDetector.reset()
                playbackGeneration += 1
                isPlaying = true
                activateSessionAndPlay(url: url, generation: playbackGeneration)
            } else if onlineResolver != nil, currentTrack != nil, currentPlaylist != nil {
                playTrack(at: currentIndex)
            } else if currentPlaylist != nil {
                // A download can disappear while the app is paused or syncing. A play
                // tap must never silently do nothing on that stale queue entry.
                advanceQueue(forward: true, reason: "play pressed on missing file")
            }
            return
        }
        player?.play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause(clearRouteLoss: Bool = true) {
        if clearRouteLoss {
            routeLossPauseDate = nil
            wasPlayingBeforeInterruption = false
        }
        playbackWatchdog.userTookControl()
        player?.pause()
        isPlaying = false
        waitingForRefill = false
        updateNowPlaying()
        WatchBreadcrumb.settled()
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func next() {
        playbackWatchdog.userTookControl()
        advanceQueue(forward: true, reason: "user tapped next")
    }

    func previous() {
        waitingForRefill = false
        playbackWatchdog.userTookControl()
        if currentTime > 3 {
            seek(to: 0)
        } else {
            advanceQueue(forward: false, reason: "user tapped previous")
        }
    }

    func seek(to time: Double) {
        let cmTime = CMTime(seconds: time, preferredTimescale: 1000)
        player?.seek(to: cmTime)
        currentTime = time
        updateNowPlaying()
    }

    func toggleShuffle() {
        isShuffled.toggle()
        haptic(.click)
        guard currentPlaylist != nil else { return }
        // Rebuild around the current track — buildQueue filters to available tracks
        // and keeps the current song at the front, so shuffle never gets "stuck".
        buildQueue(startingAt: currentIndex)
        WidgetPublisher.shared.schedule()
        preloadNextOnlineTrack(downloadAudio: currentStreamURL == nil || streamCacheRequested)
    }

    func toggleRepeat() {
        repeatMode = repeatMode.next
        haptic(.click)
        WidgetPublisher.shared.schedule()
    }

    // MARK: - Up Next

    var upNextTracks: [Track] {
        guard let playlist = currentPlaylist else { return [] }
        _ = queueRevision // observe edits so the UI refreshes
        return queue.upNext(limit: 20).compactMap { idx -> Track? in
            guard idx >= 0, idx < playlist.tracks.count else { return nil }
            return playlist.tracks[idx]
        }
    }

    // MARK: - Sleep Timer

    func startSleepTimer(minutes: Int) {
        cancelSleepTimer()
        let target = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerTarget = target
        sleepTimerRemaining = TimeInterval(minutes * 60)
        haptic(.start)
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let target = self.sleepTimerTarget else { return }
                let remaining = target.timeIntervalSinceNow
                if remaining <= 0 {
                    self.cancelSleepTimer()
                    self.pause()
                    self.haptic(.stop)
                } else {
                    self.sleepTimerRemaining = remaining
                }
            }
        }
    }

    /// Sleep at end of current track
    func startSleepTimerEndOfTrack() {
        cancelSleepTimer()
        sleepTimerRemaining = -1 // sentinel: end-of-track mode
        haptic(.start)
    }

    func cancelSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerRemaining = nil
        sleepTimerTarget = nil
    }

    /// Re-sync timer on app wake — recalculates remaining from absolute target
    func refreshSleepTimer() {
        guard let target = sleepTimerTarget else { return }
        let remaining = target.timeIntervalSinceNow
        if remaining <= 0 {
            cancelSleepTimer()
            pause()
            haptic(.stop)
        } else {
            sleepTimerRemaining = remaining
        }
    }

    var isSleepTimerEndOfTrack: Bool { sleepTimerRemaining == -1 }

    // MARK: - Recently Played

    func loadRecentlyPlayed() {
        guard let data = UserDefaults.standard.data(forKey: "recentlyPlayed"),
              let decoded = try? JSONDecoder().decode([RecentPlay].self, from: data) else { return }
        recentlyPlayed = decoded
    }

    private func recordPlay(_ track: Track, playlist: Playlist) {
        recentlyPlayed.removeAll { $0.trackVideoId == track.videoId }
        let entry = RecentPlay(track: track, playlistId: playlist.id, playlistTitle: playlist.title, date: Date())
        recentlyPlayed.insert(entry, at: 0)
        if recentlyPlayed.count > Self.maxRecentPlays {
            recentlyPlayed = Array(recentlyPlayed.prefix(Self.maxRecentPlays))
        }
        if let data = try? JSONEncoder().encode(recentlyPlayed) {
            UserDefaults.standard.set(data, forKey: "recentlyPlayed")
        }
    }

    // MARK: - Haptics

    private func haptic(_ type: WKHapticType) {
        WKInterfaceDevice.current().play(type)
    }

    // MARK: - Private

    private func availableIndices(in playlist: Playlist) -> [Int] {
        if onlineResolver != nil {
            return StreamingQueue.availableIndices(in: playlist.tracks.indices, excluding: suspendedOnlineIndices)
        }
        let availableIds = WatchFileReceiver.shared.cachedOrFreshTrackIds()
        return playlist.tracks.indices.filter {
            availableIds.contains(playlist.tracks[$0].videoId)
        }
    }

    private func buildQueue(startingAt index: Int) {
        let avail = currentPlaylist.map { availableIndices(in: $0) } ?? []
        queue.build(availableIndices: avail, startAt: index, shuffled: isShuffled, using: &rng)
        if radioSeed != nil, !autoQueueOnline { queue.trimUpcoming() }
    }

    private func advanceQueue(forward: Bool, reason: String = "unspecified") {
        CrashBreadcrumb.mark(.advancingQueue)
        if forward { extendOnlineQueueIfNeeded() }
        guard let playlist = currentPlaylist else { return }
        let avail = availableIndices(in: playlist)
        let result = queue.advance(
            forward: forward,
            repeatAll: repeatMode == .all,
            availableIndices: avail,
            using: &rng
        )
        WatchDiagnostics.shared.log("advance \(reason) -> \(result) | available \(avail.count)")
        switch result {
        case .play(let idx):
            currentIndex = idx
            playTrack(at: idx)
        case .endReached:
            // End of queue in .none mode. Auto-continue with an endless library
            // shuffle if enabled; otherwise move to the next album, then stop.
            if onlineResolver != nil {
                if refillTask != nil && isPlaying {
                    waitingForRefill = true
                } else {
                    stopPlayback()
                }
            } else if autoPlaySimilar && currentPlaylist?.id != "__auto_mix__" {
                beginAutoMix()
            } else {
                stopPlayback()
            }
        case .atStart:
            break // already at the first track
        case .empty:
            if autoPlaySimilar {
                beginAutoMix()
            } else {
                stopPlayback()
            }
        }
    }

    private func playTrack(at index: Int) {
        guard let playlist = currentPlaylist,
              index >= 0, index < playlist.tracks.count else { return }

        // Invalidate pending failure/finish callbacks before checking the file. Even a
        // missing file is a new selection: otherwise its queued auto-skip can run after
        // a user presses Next and advance a second time.
        playbackGeneration += 1
        let gen = playbackGeneration
        sourceTask?.cancel()
        sourceTask = nil
        cancelActivationTimeout()
        currentStreamURL = nil
        currentStreamDuration = nil
        streamStartedAt = nil
        streamWaitingSince = nil
        currentStreamIsDirect = false
        fallbackStreamAttempted = false
        streamCacheRequested = false
        waitingForRefill = false
        boostPreparing = false
        let track = playlist.tracks[index]
        let receiver = WatchFileReceiver.shared
        var localURL = receiver.audioURL(for: track.videoId)
        if let url = localURL {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if !AudioFileGate.isValid(sizeBytes: bytes) {
                receiver.deleteCorruptAudioFile(videoId: track.videoId)
                if onlineResolver == nil { receiver.requestRedownload(videoIds: [track.videoId]) }
                localURL = nil
            }
        }
        guard localURL != nil || onlineResolver != nil else {
            // The queue only offers tracks the availability cache says are on disk, so
            // reaching here means that cache is stale. Drop it, or every subsequent
            // advance keeps picking missing tracks until the skip guard stops playback.
            WatchFileReceiver.shared.invalidateAvailabilityCache()
            handleUnplayable(track: track, reason: "not downloaded")
            return
        }

        // Do NOT pause or empty the player between tracks. With the screen off (e.g. on a
        // run) watchOS may suspend a background-audio app as soon as its audio stops, and
        // the async readiness callback that used to start the next track then never runs —
        // playback silently ends a few songs in. beginPlayback swaps the item and re-issues
        // play() in the same turn, so the player never goes idle across the handoff.
        removeItemObservers()
        stopStallTimer()
        playerItem = nil // the old item may keep playing during this handoff

        playbackWatchdog.trackStarted()
        endOfItemDetector.reset()
        WatchDiagnostics.shared.log("play #\(index) \"\(track.title.prefix(30))\" (\(track.durationSeconds)s) \(WatchDiagnostics.memoryNote)")

        CrashBreadcrumb.mark(.startingTrack(track.title))
        currentIndex = index
        currentTrack = track
        isPlaying = true
        error = nil
        knownTrackDuration = track.durationSeconds > 0 ? Double(track.durationSeconds) : 0
        duration = knownTrackDuration
        currentTime = 0
        stallDetector.reset()

        // Haptic + toast on track change
        haptic(.click)
        trackChangeToast = track
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self.trackChangeToast?.videoId == track.videoId {
                self.trackChangeToast = nil
            }
        }

        // Record play
        if let playlist = currentPlaylist {
            recordPlay(track, playlist: playlist)
        }

        // Update Now Playing immediately so it shows even before audio starts
        updateNowPlaying()

        if let resolver = onlineResolver {
            extendOnlineQueueIfNeeded()
            Task { @MainActor [weak self] in
                guard await receiver.cacheStreamArtwork(for: track), let self, self.playbackGeneration == gen else { return }
                self.cachedArtwork = nil
                self.artworkRevision += 1
                self.updateNowPlaying()
            }
            if localURL == nil {
                preloadNextOnlineTrack(downloadAudio: false)
                startStream(track: track, resolver: resolver, generation: gen)
                return
            } else {
                preloadNextOnlineTrack(downloadAudio: true)
            }
        }
        guard let url = localURL else { return }

        guard let boost = activeBoost else {
            activateSessionAndPlay(url: url, generation: gen)
            return
        }
        if let ready = BoostRenderer.shared.cachedURL(videoId: track.videoId, boost: boost) {
            activateSessionAndPlay(url: ready, generation: gen)
            prepareUpcomingBoost()
            return
        }
        // Not ready (first boosted song, or a skip past the prepared one). Hold the old
        // song instead of letting it run on under the new title while this one renders.
        boostPreparing = true
        player?.pause()
        WatchDiagnostics.shared.log("  boosting \(boost.label) before playing")
        Task { @MainActor [weak self] in
            let rendered = await BoostRenderer.shared.render(
                videoId: track.videoId, source: url, boost: boost, exclusive: true)
            guard let self, self.playbackGeneration == gen else { return }
            self.boostPreparing = false
            if rendered == nil { WatchDiagnostics.shared.log("  boost unavailable — playing original") }
            self.activateSessionAndPlay(url: rendered ?? url, generation: gen)
            self.prepareUpcomingBoost()
        }
    }

    private func startStream(track: Track, resolver: MusicResolver, generation: Int) {
        let formatID = ResolverSettings.shared.formatID
        let useStream: @MainActor (URL?, Double?, Bool, Bool) -> Void = { [weak self] url, streamDuration, isDirect, exhaustedFallback in
            guard let self, self.playbackGeneration == generation else { return }
            self.sourceTask = nil
            if exhaustedFallback { self.fallbackStreamAttempted = true }
            guard let url else {
                self.error = "This track has no playable stream."
                self.handleUnplayable(track: track, reason: "invalid stream")
                return
            }
            self.currentStreamURL = url
            self.currentStreamDuration = streamDuration
            self.currentStreamIsDirect = isDirect
            self.activateSessionAndPlay(url: url, generation: generation)
        }
        if DirectStreamResolver.preferDirectStream(formatID: formatID, baseURL: resolver.baseURL) {
            sourceTask = Task {
                if let direct = await DirectStreamResolver.shared.resolveStream(track.videoId) {
                    guard !Task.isCancelled else { return }
                    useStream(direct.url, direct.durationSeconds, true, false)
                    return
                }
                guard !Task.isCancelled else { return }
                useStream(resolver.streamURL(track.videoId), nil, false, true)
            }
        } else if formatID.isEmpty {
            useStream(resolver.streamURL(track.videoId), nil, false, false)
        } else {
            player?.pause()
            sourceTask = Task {
                if let catalog = try? await resolver.resolve(track.videoId),
                   let url = catalog.preferred(formatID).flatMap({ resolver.streamURL(track.videoId, format: $0) }) {
                    guard !Task.isCancelled else { return }
                    useStream(url, nil, false, false)
                    return
                }
                guard !Task.isCancelled else { return }
                if let direct = await DirectStreamResolver.shared.resolveStream(track.videoId) {
                    guard !Task.isCancelled else { return }
                    useStream(direct.url, direct.durationSeconds, true, true)
                    return
                }
                guard !Task.isCancelled else { return }
                useStream(resolver.streamURL(track.videoId), nil, false, true)
            }
        }
    }

    private func attemptStreamFallback(track: Track, resolver: MusicResolver, generation: Int, reason: String) {
        guard playbackGeneration == generation, !fallbackStreamAttempted else { return }
        fallbackStreamAttempted = true
        // Advance playbackGeneration so any second failure callback already queued for the
        // failed primary AVPlayerItem (e.g. both .failed KVO and FailedToPlayToEndTime) is ignored.
        playbackGeneration += 1
        let fallbackGen = playbackGeneration
        let wasDirect = currentStreamIsDirect
        WatchDiagnostics.shared.log("stream fallback (\(wasDirect ? "direct->resolver" : "resolver->direct")) for \"\(track.title.prefix(30))\": \(reason)")
        removeItemObservers()
        stopStallTimer()
        playerItem = nil
        sourceTask?.cancel()
        sourceTask = Task { [weak self] in
            let fallbackURL: URL?
            let fallbackDuration: Double?
            let nextIsDirect: Bool
            if wasDirect {
                await DirectStreamResolver.shared.invalidate(track.videoId)
                fallbackURL = resolver.streamURL(track.videoId)
                fallbackDuration = nil
                nextIsDirect = false
            } else {
                let direct = await DirectStreamResolver.shared.resolveStream(track.videoId)
                fallbackURL = direct?.url
                fallbackDuration = direct?.durationSeconds
                nextIsDirect = true
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.playbackGeneration == fallbackGen else { return }
                self.sourceTask = nil
                guard let fallbackURL else {
                    self.finishedGeneration = fallbackGen
                    self.error = "Couldn’t stream this track. Check your connection."
                    self.handleUnplayable(track: track, reason: reason)
                    return
                }
                self.currentStreamURL = fallbackURL
                self.currentStreamDuration = fallbackDuration
                self.currentStreamIsDirect = nextIsDirect
                self.streamCacheRequested = false
                self.activateSessionAndPlay(url: fallbackURL, generation: fallbackGen)
            }
        }
    }

    /// Called when a track can't be played. Bounded so it never infinitely
    /// recurses or crashes when many/all tracks are missing.
    private func handleUnplayable(track: Track, reason: String) {
        consecutiveFailures += 1
        WatchDiagnostics.shared.log("skip \"\(track.title.prefix(30))\": \(reason) (\(consecutiveFailures)/\(Self.maxConsecutiveFailures))")
        guard consecutiveFailures < Self.maxConsecutiveFailures else {
            consecutiveFailures = 0
            error = "No playable tracks available"
            stopPlayback()
            return
        }
        // Hop before advancing. A run of unplayable tracks otherwise recurses synchronously
        // (playTrack → handleUnplayable → advanceQueue → playTrack …) up to
        // maxConsecutiveFailures frames deep inside one main-actor turn, each doing file I/O.
        let gen = playbackGeneration
        Task { @MainActor in
            guard self.playbackGeneration == gen else { return } // user already moved on
            self.advanceQueue(forward: true, reason: "unplayable track")
        }
    }

    /// An item that errors partway through never posts DidPlayToEndTime, and its player
    /// stops — which the stall detector deliberately ignores. Without this the UI kept
    /// showing "playing" over silence and nothing ever advanced.
    private func handleItemFailedMidPlayback(generation: Int, error: String?) {
        guard generation == playbackGeneration, finishedGeneration != generation else { return }
        let track = currentTrack ?? Track(id: "", videoId: "", title: "?", artist: "", durationSeconds: 0)
        if currentStreamURL != nil, currentTime < 3, !fallbackStreamAttempted, let resolver = onlineResolver {
            attemptStreamFallback(track: track, resolver: resolver, generation: generation, reason: "failed mid-track: \(error ?? "unknown")")
            return
        }
        finishedGeneration = generation
        // Don't delete the file: mid-track failures can be transient (decoder/route), and
        // launch validation already purges files that are genuinely unplayable.
        handleUnplayable(track: track, reason: "failed mid-track: \(error ?? "unknown")")
    }

    private func stopPlayback() {
        sourceTask?.cancel()
        sourceTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        preloadingVideoId = nil
        streamWaitingSince = nil
        tearDownPlayer()
        isPlaying = false
        currentTime = 0
        updateNowPlaying()
        WatchDiagnostics.shared.log("playback stopped")
        WatchBreadcrumb.settled()
    }

    /// Lazily create the ONE long-lived AVPlayer + its single time observer.
    /// We reuse this player for the whole session and only swap items — creating a
    /// fresh AVPlayer per track was churning AVFoundation resources and is the classic
    /// cause of intermittent playback crashes / memory growth over a long run.
    private func ensurePlayer() -> AVPlayer {
        if let p = player { return p }
        let p = AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = false
        // Must stay .pause (the default). Build 53 set this to .none, hoping to keep the
        // rate at 1 across a track handoff so watchOS wouldn't see the audio stop — but
        // in practice playback then stopped at the end of EVERY track and had to be
        // skipped by hand, so the end-of-item signal we rely on does not survive it.
        // The gap is kept short instead: playTrack no longer empties the player, and
        // beginPlayback swaps the item and calls play() in the same turn.
        p.actionAtItemEnd = .pause
        player = p
        let interval = CMTime(seconds: 1.0, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, let live = self.player, let item = live.currentItem,
                      item === self.playerItem else { return }
                self.handleTimeTick(live.currentTime().seconds)
            }
        }
        return p
    }

    /// Remove the per-ITEM observers (status + end notification). The player and its
    /// periodic time observer persist across tracks.
    private func removeItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
    }

    private func beginPlayback(url: URL, generation: Int) {
        guard playbackGeneration == generation else { return }
        cancelActivationTimeout()

        let avPlayer = ensurePlayer()
        if url.isFileURL { currentStreamURL = nil }
        avPlayer.automaticallyWaitsToMinimizeStalling = !url.isFileURL
        streamStartedAt = url.isFileURL ? nil : Date()
        streamWaitingSince = nil
        removeItemObservers()

        WatchDiagnostics.shared.log("  creating player item")
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        if !url.isFileURL {
            item.preferredForwardBufferDuration = 2
            if let streamDur = currentStreamDuration, streamDur.isFinite, streamDur > 0 {
                duration = streamDur
                WatchDiagnostics.shared.log("  stream length \(WatchDiagnostics.seconds(streamDur))")
            }
        }
        // Some downloaded AAC files report twice their audio length through AVAsset.
        // AVAudioFile reads the actual frame count without decoding the song. Set the
        // native end time before playback so even a moving clock cannot play the tail.
        if url.isFileURL, let audio = try? AVAudioFile(forReading: url) {
            let rate = audio.fileFormat.sampleRate > 0 ? audio.fileFormat.sampleRate : audio.processingFormat.sampleRate
            let seconds = rate > 0 ? Double(audio.length) / rate : 0
            if seconds.isFinite, seconds > 0 {
                item.forwardPlaybackEndTime = CMTime(seconds: seconds, preferredTimescale: 44_100)
                duration = seconds
                WatchDiagnostics.shared.log("  audio length \(WatchDiagnostics.seconds(seconds))")
            }
        }
        playerItem = item

        let capturedGen = generation

        // End observer captures THIS item's generation so the end notification, duration
        // detection, and stall detection all dedupe against the same generation.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                WatchDiagnostics.shared.log("end notification received")
                self?.handleTrackFinished(generation: capturedGen)
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in self?.handleItemFailedMidPlayback(generation: capturedGen, error: reason) }
        }
        statusObservation = item.observe(\.status, options: [.new, .initial]) { @Sendable [weak self] observedItem, _ in
            let status = observedItem.status
            let dur = observedItem.duration.seconds
            let errMsg = observedItem.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == capturedGen else { return }
                switch status {
                case .readyToPlay:
                    WatchDiagnostics.shared.log("  item ready (asset \(dur.isNaN ? -1 : dur.rounded())s)")
                    self.consecutiveFailures = 0 // successful start resets the skip guard
                    // beginPlayback already requested playback and set the intent. Re-issue
                    // play() only if that intent still stands, so pausing while a track is
                    // loading isn't overridden the moment it becomes ready.
                    if self.isPlaying {
                        self.player?.play()
                        self.player?.volume = self.currentVolume
                    }
                    // Resolve display duration and clamp inflated (often 2x) AAC container
                    // durations so playback stops cleanly at the real song end instead of
                    // running through a silent tail.
                    if let resolved = StreamDurationPolicy.resolve(
                        assetDuration: dur,
                        existingPlaybackEndTime: self.playerItem?.forwardPlaybackEndTime.seconds,
                        streamDuration: url.isFileURL ? nil : self.currentStreamDuration,
                        metadataDuration: self.knownTrackDuration
                    ) {
                        if let clampEnd = resolved.forwardPlaybackEndTime {
                            self.playerItem?.forwardPlaybackEndTime = CMTime(seconds: clampEnd, preferredTimescale: 44_100)
                            WatchDiagnostics.shared.log("  clamped inflated container (\(dur.rounded())s -> \(resolved.displayDuration.rounded())s)")
                        }
                        if self.knownTrackDuration <= 0 || !url.isFileURL || resolved.forwardPlaybackEndTime != nil {
                            self.duration = resolved.displayDuration
                            if url.isFileURL, let vid = self.currentTrack?.videoId, resolved.displayDuration < 100_000 {
                                WatchFileReceiver.shared.updateTrackDuration(videoId: vid, duration: Int(resolved.displayDuration.rounded()))
                            }
                        }
                    }
                    self.updateNowPlaying()
                    self.saveLastPlayed()
                    self.preloadNextOnlineTrack(downloadAudio: url.isFileURL || self.streamCacheRequested)
                    let artworkGen = capturedGen
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        guard self.playbackGeneration == artworkGen else { return }
                        self.updateNowPlaying()
                    }
                case .failed:
                    // A failing item can also post FailedToPlayToEndTime; both routes
                    // share finishedGeneration so one bad track is skipped exactly once.
                    guard self.finishedGeneration != capturedGen else { return }
                    let msg = errMsg ?? "Playback failed"
                    let failed = self.currentTrack
                    if !url.isFileURL, !self.fallbackStreamAttempted,
                       let track = failed, let resolver = self.onlineResolver {
                        self.attemptStreamFallback(track: track, resolver: resolver, generation: capturedGen, reason: "load failed: \(msg)")
                        return
                    }
                    self.finishedGeneration = capturedGen
                    print("[Player] \u{2717} \(failed?.title ?? "?"): \(msg)")
                    // Corrupt file — delete it + ask the phone to re-send a clean copy.
                    if url.isFileURL, let vid = failed?.videoId, !vid.isEmpty {
                        WatchFileReceiver.shared.deleteCorruptAudioFile(videoId: vid)
                        WatchFileReceiver.shared.requestRedownload(videoIds: [vid])
                    } else {
                        self.error = "Couldn’t stream this track. Check your connection."
                    }
                    self.handleUnplayable(track: failed ?? Track(id: "", videoId: "", title: "?", artist: "", durationSeconds: 0), reason: "load failed")
                default:
                    break
                }
            }
        }

        // Swap the item into the persistent player (no per-track AVPlayer churn) and ask
        // for playback in the same turn. AVPlayer honours the request as soon as the item
        // is ready, so we don't depend on the async .readyToPlay callback running — which
        // it may not, if the app was suspended during a silent handoff.
        avPlayer.replaceCurrentItem(with: item)
        avPlayer.volume = currentVolume
        if currentTime.isFinite, currentTime > 0 {
            avPlayer.seek(to: CMTime(seconds: min(currentTime, duration), preferredTimescale: 44_100))
        }
        // The user may have paused while session activation or item setup was pending.
        if isPlaying { avPlayer.play() } else { avPlayer.pause() }
        startStallTimer()
        WatchDiagnostics.shared.log("  item installed, play requested")
    }

    private func startStallTimer() {
        stallTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.currentTrack != nil, let player = self.player else { return }
                let t = player.currentTime().seconds
                let liveItem = player.currentItem
                let sameItem = liveItem != nil && liveItem === self.playerItem
                let endTime = sameItem ? EndOfItemDetector.effectiveEndTime(
                    itemDuration: liveItem?.duration.seconds,
                    playbackEndTime: liveItem?.forwardPlaybackEndTime.seconds
                ) : nil
                let effectiveEnd = endTime ?? (self.duration > 0 ? self.duration : nil)

                if self.streamStartedAt != nil, self.isPlaying,
                   player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                   !StreamDurationPolicy.isNearEffectiveEnd(time: t, effectiveEnd: effectiveEnd) {
                    let since = self.streamWaitingSince ?? Date()
                    self.streamWaitingSince = since
                    if Date().timeIntervalSince(since) < 25 { return }
                } else {
                    self.streamWaitingSince = nil
                }

                // Watchdog first: it covers the stopped-player case the stall detector
                // ignores. If it changed track, this tick's samples are stale.
                if self.runPlaybackWatchdog(player: player, time: t) { return }

                // Track finished but the end notification never reached us: advance now
                // instead of leaving playback stopped until the user skips by hand.
                // Duration is read from the item the clock belongs to — mid-swap those can
                // disagree, and a stale clock against a new shorter duration reads as an
                // ending, skipping the track that just started.
                let effectiveRate: Float = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    && StreamDurationPolicy.isNearEffectiveEnd(time: t, effectiveEnd: endTime)) ? 0 : player.rate
                if self.endOfItemDetector.tick(
                    time: t,
                    itemDuration: endTime,
                    rate: effectiveRate,
                    intendsToPlay: self.isPlaying
                ) {
                    WatchDiagnostics.shared.log("end-of-item detected (no end notification) at \(String(format: "%.1f", t))s")
                    self.handleTrackFinished(generation: self.playbackGeneration)
                    return
                }

                guard self.isPlaying, player.rate > 0 else {
                    // System paused/ducked playback (route change, brief throttle, etc) —
                    // see StallDetector.reset() for why this must not count as a stall.
                    self.stallDetector.reset()
                    return
                }

                let outcome = self.stallDetector.tick(
                    time: t,
                    metadataDuration: self.duration,
                    assetDuration: endTime
                )
                if outcome == .stalled {
                    WatchDiagnostics.shared.log("stall detected at \(String(format: "%.1f", t))s of \(String(format: "%.1f", self.duration))s")
                    self.handleTrackFinished(generation: self.playbackGeneration)
                }
            }
        }
        timer.tolerance = 0.25
        stallTimer = timer
    }

    /// Returns true when it moved off the current track (or stopped).
    private func runPlaybackWatchdog(player: AVPlayer, time: Double) -> Bool {
        switch playbackWatchdog.tick(intendsToPlay: isPlaying, rate: player.rate, time: time) {
        case .none:
            return false
        case .nudge:
            WatchDiagnostics.shared.log("watchdog nudge: silent while playing, re-issuing play()")
            player.play()
            return false
        case .skip:
            let track = currentTrack ?? Track(id: "", videoId: "", title: "?", artist: "", durationSeconds: 0)
            finishedGeneration = playbackGeneration // dedupe a late end notification
            WatchDiagnostics.shared.log("watchdog skip: no playback for 8s")
            handleUnplayable(track: track, reason: "no playback for 8s")
            return true
        case .giveUp:
            // Two tracks in a row never produced audio: the problem isn't the files.
            // Stop cleanly rather than cycling the whole library every 8 seconds.
            WatchDiagnostics.shared.log("watchdog gave up: two tracks in a row never played")
            pause()
            error = "Playback stopped. Check your headphones and tap play."
            return true
        }
    }

    private func stopStallTimer() {
        stallTimer?.invalidate()
        stallTimer = nil
    }

    /// Periodic playback tick (drives progress, end detection, Now Playing).
    private func handleTimeTick(_ t: Double) {
        guard currentTrack != nil, !t.isNaN else { return }
        if isPlaying, abs(t - currentTime) > 0.05 { lastAudibleAt = Date() }
        currentTime = t
        var needsNowPlayingUpdate = false
        let cacheThreshold = duration > 0 ? min(10.0, duration * 0.5) : 10.0
        if isPlaying, t >= cacheThreshold, player?.timeControlStatus == .playing,
           !streamCacheRequested, let url = currentStreamURL, let track = currentTrack {
            streamCacheRequested = true
            let gen = playbackGeneration
            Task { @MainActor [weak self] in
                if !ProcessInfo.processInfo.isLowPowerModeEnabled {
                    _ = await WatchFileReceiver.shared.cacheStreamAsync(url, track: track)
                }
                guard let self, self.playbackGeneration == gen else { return }
                self.preloadNextOnlineTrack(downloadAudio: true)
            }
            // Re-anchor Now Playing and the widget clock once stream buffering finishes
            // and audio is actually advancing.
            needsNowPlayingUpdate = true
        }

        // Fall back to container duration only when metadata duration is unknown,
        // still guarding against inflated 2x AAC container durations.
        if knownTrackDuration <= 0 && duration <= 0,
           let d = playerItem?.duration.seconds, !d.isNaN, d > 0 {
            if let resolved = StreamDurationPolicy.resolve(
                assetDuration: d,
                existingPlaybackEndTime: playerItem?.forwardPlaybackEndTime.seconds,
                streamDuration: currentStreamURL == nil ? nil : currentStreamDuration,
                metadataDuration: knownTrackDuration
            ) {
                if let clampEnd = resolved.forwardPlaybackEndTime {
                    playerItem?.forwardPlaybackEndTime = CMTime(seconds: clampEnd, preferredTimescale: 44_100)
                }
                duration = resolved.displayDuration
                needsNowPlayingUpdate = true
            }
        }

        // NOTE: do NOT feed `stallDetector` here — it is owned exclusively by the
        // stall timer, which compares consecutive samples of its own. If this periodic
        // observer also ticked it, the two 0.5s timers can drift into phase and the
        // stall check sees "no progress" against a value just set to ~now → false stall
        // → tracks skip mid-play. Keep the two mechanisms independent.

        timeObserverTick += 1
        // Every 30s while playing (periodic observer ticks once per second).
        if timeObserverTick % 30 == 0 {
            WatchDiagnostics.shared.log("playing \(WatchDiagnostics.seconds(t))/\(WatchDiagnostics.seconds(duration)) \(WatchDiagnostics.memoryNote)")
        }
        // Now Playing extrapolates elapsed time from playback rate. Publish only when
        // duration changes; play/pause/seek and track changes already publish explicitly.
        if needsNowPlayingUpdate {
            updateNowPlaying()
        }
        if timeObserverTick % 10 == 0 { saveLastPlayed() }
    }

    /// Stop the current item but keep the persistent player + time observer alive.
    private func tearDownPlayer() {
        removeItemObservers()
        stopStallTimer()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerItem = nil
    }

    /// Handle a track finishing. `generation` is the generation of the item that
    /// finished — dedupes the three finish signals (end notification, duration
    /// detection, stall detection) so a track is only advanced once.
    private func handleTrackFinished(generation: Int) {
        // Only act on the currently-playing generation, and only once for it.
        guard generation == playbackGeneration else {
            WatchDiagnostics.shared.log("finish ignored: stale generation \(generation) vs \(playbackGeneration)")
            return
        }
        guard finishedGeneration != generation else {
            WatchDiagnostics.shared.log("finish ignored: already handled generation \(generation)")
            return
        }
        finishedGeneration = generation
        guard isPlaying else { return } // a late end signal must not undo a user pause
        WatchDiagnostics.shared.log("track finished at \(WatchDiagnostics.seconds(currentTime)) of \(WatchDiagnostics.seconds(duration)) stated")

        // A file that runs out well before the track's stated length is a part-finished
        // download, not a skip — it just sounds like the music stopping. Ask the phone for
        // a complete copy; playback still advances normally below.
        let statedLength = knownTrackDuration > 0 ? knownTrackDuration : duration
        // AVFoundation reports NaN/infinity for an unknown duration, and Int() traps on both.
        let statedWhole = statedLength.isFinite && statedLength < 100_000 ? Int(statedLength) : 0
        if currentStreamURL == nil, currentTime > 1,
           WatchFileReceiver.isTruncated(actualSeconds: currentTime, expectedSeconds: statedWhole),
           let videoId = currentTrack?.videoId {
            WatchDiagnostics.shared.log("ENDED EARLY — \(WatchDiagnostics.seconds(currentTime)) of \(WatchDiagnostics.seconds(statedLength)); requesting a fresh copy")
            WatchFileReceiver.shared.requestRedownload(videoIds: [videoId])
        }

        // Sleep timer: end-of-track mode
        if isSleepTimerEndOfTrack {
            cancelSleepTimer()
            pause()
            haptic(.stop)
            return
        }

        switch repeatMode {
        case .one:
            // Replay same track (playTrack bumps generation so it can finish again)
            playTrack(at: currentIndex)
        case .all, .none:
            // advanceQueue handles end-of-queue: .all restarts, .none moves to next album
            advanceQueue(forward: true, reason: "track finished")
        }
    }

    private func playNextPlaylist() {
        let all = WatchFileReceiver.shared.availablePlaylists
        guard !all.isEmpty else { stopPlayback(); return }

        let currentId = currentPlaylist?.id
        let startIdx = all.firstIndex(where: { $0.id == currentId }) ?? -1

        // Walk forward looking for the next album/playlist that has playable tracks.
        for offset in 1...all.count {
            let idx = ((startIdx < 0 ? 0 : startIdx) + offset) % all.count
            let candidate = all[idx]

            if candidate.id == currentId {
                // Wrapped all the way back to the current playlist.
                if repeatMode == .all {
                    currentPlaylist = candidate
                    consecutiveFailures = 0
                    buildQueue(startingAt: 0)
                    if let ci = queue.currentIndex {
                        currentIndex = ci
                        playTrack(at: ci)
                        return
                    }
                }
                break
            }

            let candidateAvail = availableIndices(in: candidate)
            if !candidateAvail.isEmpty {
                currentPlaylist = candidate
                consecutiveFailures = 0
                buildQueue(startingAt: candidateAvail.first ?? 0)
                if let ci = queue.currentIndex {
                    currentIndex = ci
                    playTrack(at: ci)
                    return
                }
            }
        }
        // Nothing playable anywhere — stop cleanly.
        stopPlayback()
    }

    // MARK: - Now Playing + Remote Controls

    private var cachedArtwork: (videoId: String, artwork: MPMediaItemArtwork?)?

    private func updateNowPlaying() {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = currentTrack else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            WidgetPublisher.shared.schedule()
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPMediaItemPropertyPlaybackDuration: duration
        ]
        if let album = track.album {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if let artwork = artworkForCurrentTrack(track) {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
        WidgetPublisher.shared.schedule()
    }

    private func artworkForCurrentTrack(_ track: Track) -> MPMediaItemArtwork? {
        if let cached = cachedArtwork, cached.videoId == track.videoId {
            return cached.artwork
        }
        // Cache a miss as well: no thumbnail should cost one disk lookup per song,
        // rather than another ImageIO attempt and diagnostic write every second.
        cachedArtwork = (track.videoId, nil)
        WatchDiagnostics.shared.log("  decoding artwork")
        guard let url = WatchFileReceiver.shared.thumbnailURL(for: track.videoId),
              let image = Self.downsampledImage(at: url, maxPixel: 300) else { return nil }
        // MediaPlayer invokes this on its access queue, including during activation.
        let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        cachedArtwork = (track.videoId, artwork)
        return artwork
    }

    /// Decode a downsampled image with ImageIO — avoids holding a full-size bitmap
    /// in memory (important on the memory-constrained Watch).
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

    private func setupRemoteControls() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        center.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = e.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }

    // MARK: - Interruption Handling

    private func setupInterruptionHandling() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    @objc private nonisolated func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt
        Task { @MainActor in
            switch type {
            case .began:
                WatchDiagnostics.shared.log("audio interrupted (was playing: \(self.isPlaying))")
                self.wasPlayingBeforeInterruption = self.isPlaying || self.routeLossPauseDate != nil
                self.sessionActivated = false
                self.pause(clearRouteLoss: false)
            case .ended:
                if let optionsValue {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if options.contains(.shouldResume) && self.wasPlayingBeforeInterruption {
                        let gen = self.playbackGeneration
                        self.activateAudioSession { [weak self] success, _ in
                            guard success, let self, self.playbackGeneration == gen,
                                  self.wasPlayingBeforeInterruption else { return }
                            self.sessionActivated = true
                            self.play()
                        }
                    }
                }
            @unknown default:
                break
            }
        }
    }

    // MARK: - Route Change Handling

    private func updateActiveAudioOutput() {
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        let output: AudioOutputMode?
        if ports.contains(where: { [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .headphones].contains($0) }) {
            output = .headphones
        } else if ports.contains(.builtInSpeaker) {
            output = .speaker
        } else {
            output = nil
        }
        if activeAudioOutput != output { activeAudioOutput = output }
    }

    private func setupRouteChangeHandling() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    @objc private nonisolated func handleRouteChange(_ notification: Notification) {
        let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
            .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        Task { @MainActor in
            self.updateActiveAudioOutput()
            guard let reason else { return }
            switch reason {
            case .oldDeviceUnavailable where self.outputMode == .headphones:
                // Headphones gone — pause so nothing is lost, but remember it was the route,
                // not the user. On a Watch long-form audio only plays over Bluetooth, and
                // headphones drop out routinely mid-run; previously that stopped playback
                // for good. An interruption may already have paused us a moment earlier,
                // so "was playing" also counts audio confirmed within the last few seconds.
                WatchDiagnostics.shared.log("audio route lost (playing: \(self.isPlaying))")
                let wasPlaying = self.isPlaying
                    || (self.lastAudibleAt.map { Date().timeIntervalSince($0) < 3 } ?? false)
                self.pause() // clears any older route-loss marker
                if wasPlaying { self.routeLossPauseDate = Date() }
            case .newDeviceAvailable where self.outputMode == .headphones:
                guard let lost = self.routeLossPauseDate,
                      Date().timeIntervalSince(lost) < Self.routeResumeWindow else { return }
                WatchDiagnostics.shared.log("audio route back — resuming")
                // Re-activate first: the session may have been torn down with the route.
                let gen = self.playbackGeneration
                self.activateAudioSession { [weak self] success, _ in
                    guard let self, success, self.playbackGeneration == gen,
                          self.routeLossPauseDate == lost else { return }
                    self.sessionActivated = true
                    self.play()
                }
            default:
                break
            }
        }
    }

    // MARK: - Last-Played Persistence

    private func saveLastPlayed() {
        guard let track = currentTrack, let playlist = currentPlaylist else { return }
        let savedPlaylist = onlineResolver == nil ? playlist : WatchFileReceiver.shared.availablePlaylists.first {
            $0.tracks.contains { $0.videoId == track.videoId }
        }
        guard let savedPlaylist, let savedIndex = savedPlaylist.tracks.firstIndex(where: { $0.videoId == track.videoId }) else { return }
        let state: [String: Any] = [
            "playlistId": savedPlaylist.id,
            "trackVideoId": track.videoId,
            "currentTime": currentTime,
            "currentIndex": savedIndex
        ]
        UserDefaults.standard.set(state, forKey: "lastPlayedState")
    }

    private func restoreLastPlayed() {
        guard let state = UserDefaults.standard.dictionary(forKey: "lastPlayedState"),
              let playlistId = state["playlistId"] as? String,
              let trackVideoId = state["trackVideoId"] as? String,
              let savedTime = state["currentTime"] as? Double,
              let savedIndex = state["currentIndex"] as? Int else { return }

        let playlists = WatchFileReceiver.shared.availablePlaylists
        guard let playlist = playlists.first(where: { $0.id == playlistId }),
              savedIndex >= 0,
              savedIndex < playlist.tracks.count,
              playlist.tracks[savedIndex].videoId == trackVideoId else { return }

        currentPlaylist = playlist
        currentIndex = savedIndex
        let track = playlist.tracks[savedIndex]
        currentTrack = track
        buildQueue(startingAt: savedIndex)
        knownTrackDuration = track.durationSeconds > 0 ? Double(track.durationSeconds) : 0
        duration = knownTrackDuration
        currentTime = savedTime
        // Show the restored (paused) track on the widget until something plays.
        WidgetPublisher.shared.schedule()
    }
}
