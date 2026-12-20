import SwiftUI
import WatchKit

private struct OpenNowPlayingActionKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable () -> Void = {}
}

extension EnvironmentValues {
    var openNowPlaying: @MainActor @Sendable () -> Void {
        get { self[OpenNowPlayingActionKey.self] }
        set { self[OpenNowPlayingActionKey.self] = newValue }
    }
}

/// Now Playing, in three states:
/// - Normal: artwork backdrop, big transport controls; scroll down for options, swipe right for volume.
/// - Dimmed: shown automatically when the wrist is down (Always On) and on demand via the
///   Dark Screen option. Black, low-contrast, nothing animating, so it costs little battery and
///   watchOS keeps the app frontmost instead of returning to the watch face.
struct NowPlayingScreen: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.dismiss) private var dismiss
    @State private var darkScreen = false
    @State private var horizontalPage: HorizontalPage = .player
    @State private var page: Page = .player

    private enum HorizontalPage { case player, volume }
    private enum Page { case player, options }

    var body: some View {
        Group {
            if isLuminanceReduced || darkScreen {
                DimNowPlaying()
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { darkScreen = false } }
            } else {
                TabView(selection: $horizontalPage) {
                    TabView(selection: $page) {
                        NowPlayingMainPage {
                            withAnimation { page = .options }
                        }
                        .tag(Page.player)
                        NowPlayingOptionsPage(
                            darkScreen: $darkScreen,
                            showVolume: { withAnimation { horizontalPage = .volume } }
                        )
                        .tag(Page.options)
                    }
                    .tabViewStyle(.verticalPage)
                    .tag(HorizontalPage.player)

                    VolumeScreen(isActive: horizontalPage == .volume)
                        .tag(HorizontalPage.volume)
                }
                .tabViewStyle(.page)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isLuminanceReduced && !darkScreen {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel("Back")
                }
            }
        }
        .toolbar(darkScreen ? .hidden : .automatic, for: .navigationBar)
        .persistentSystemOverlays(darkScreen ? .hidden : .automatic)
    }
}

// MARK: - Main page

private struct NowPlayingMainPage: View {
    @ObservedObject private var player = WatchPlayer.shared
    let showOptions: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            VStack(spacing: 1) {
                ScrollingTrackTitle(title: player.currentTrack?.title ?? "Nothing playing")
                    .id(player.currentTrack?.id)
                if let artist = player.currentTrack?.artist {
                    Text(artist)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(white: 0.76))
                        .lineLimit(1)
                }
            }
            HStack(spacing: 0) {
                TransportButton(symbol: "backward.end.fill", size: 21) { player.previous() }
                    .accessibilityLabel("Previous track")
                Spacer(minLength: 0)
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 23, weight: .bold))
                        .offset(x: player.isPlaying ? 0 : 2)
                        .frame(width: 50, height: 50)
                        .background(.white.opacity(0.16), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.42), lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Spacer(minLength: 0)
                TransportButton(symbol: "forward.end.fill", size: 21) { player.next() }
                    .accessibilityLabel("Next track")
            }

            PlaybackProgress()

            HStack(spacing: 0) {
                OutputButton()
                Spacer(minLength: 0)
                if let track = player.currentTrack { CacheIndicator(track: track) }
                Spacer(minLength: 0)
                NavigationLink {
                    QueueScreen()
                } label: {
                    controlIcon("list.bullet")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Up Next")
                Button(action: showOptions) {
                    controlIcon("ellipsis")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback options")
            }

            if player.boostPreparing {
                HStack(spacing: 5) {
                    ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                    Text("Boosting this song…")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(white: 0.6))
                }
            } else if let error = player.error {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ArtworkBackdrop(videoId: player.currentTrack?.videoId)
                .id(player.artworkRevision)
        }
    }

    private func controlIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
    }
}

private struct ScrollingTrackTitle: View {
    let title: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var titleWidth: CGFloat = 0
    @State private var started = Date()

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(title).fixedSize()
            if reduceMotion {
                Text(title).truncationMode(.tail)
            } else {
                GeometryReader { geometry in
                    let distance = max(0, titleWidth - geometry.size.width)
                    TimelineView(.animation(minimumInterval: 1.0 / 12, paused: distance == 0 || isLuminanceReduced)) { context in
                        Text(title)
                            .fixedSize()
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { titleWidth = $0 }
                            .offset(x: offset(at: context.date, distance: distance))
                    }
                }
                .frame(height: 22)
                .clipped()
            }
        }
        .font(.system(size: 17, weight: .bold))
        .lineLimit(1)
        .accessibilityLabel(title)
    }

    private func offset(at date: Date, distance: CGFloat) -> CGFloat {
        guard distance > 0 else { return 0 }
        let hold = 1.2
        let travel = Double(distance) / 28
        let phase = max(0, date.timeIntervalSince(started))
            .truncatingRemainder(dividingBy: 2 * (hold + travel))
        let progress = phase < hold + travel ? (phase - hold) / travel : (2 * (hold + travel) - phase) / travel
        return -distance * min(1, max(0, progress))
    }
}

private struct TransportButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct OutputButton: View {
    @ObservedObject private var player = WatchPlayer.shared
    @State private var showSpeakerHelp = false

    var body: some View {
        Button {
            if player.outputMode == .speaker, player.activeAudioOutput == .headphones {
                showSpeakerHelp = true
            } else {
                player.toggleAudioOutput()
            }
        } label: {
            Image(systemName: player.activeAudioOutput?.sfSymbol ?? "airplay.audio")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 44, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Audio output: \(player.activeAudioOutput?.label ?? "No active route")")
        .accessibilityHint("Switch between Bluetooth headphones and the watch speaker")
        .alert("Headphones still connected", isPresented: $showSpeakerHelp) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Disconnect your headphones if you want to use the Watch speaker. watchOS controls the active output.")
        }
    }
}

private struct QueueScreen: View {
    @ObservedObject private var player = WatchPlayer.shared

    var body: some View {
        List {
            if player.upNextTracks.isEmpty {
                Text("Nothing queued").foregroundStyle(.secondary)
            }
            ForEach(player.upNextTracks) { track in
                NavigationLink {
                    QueueTrackActions(track: track)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(track.title).lineLimit(2)
                            Text(track.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        CacheIndicator(track: track)
                    }
                }
            }
        }
        .navigationTitle("Up Next")
    }
}

private struct QueueTrackActions: View {
    let track: Track
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Button("Play Next") {
                WatchPlayer.shared.playTrackNext(videoId: track.videoId)
                dismiss()
            }
            Button("Remove", role: .destructive) {
                WatchPlayer.shared.removeFromQueue(videoId: track.videoId)
                dismiss()
            }
        }
        .navigationTitle(track.title)
    }
}

// MARK: - Options page

private struct NowPlayingOptionsPage: View {
    @ObservedObject private var player = WatchPlayer.shared
    @ObservedObject private var runtime = SpeakerRuntime.shared
    @Binding var darkScreen: Bool
    let showVolume: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                // The back button floats over the top of this page.
                Color.clear.frame(height: 22)
                OptionLabel("Output")
                HStack(spacing: 6) {
                    OutputOption(mode: .headphones)
                    OutputOption(mode: .speaker)
                }

                Text(player.outputMode == .speaker ? speakerStatus :
                     "watchOS shows its Bluetooth route picker when headphones are needed.")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(white: 0.65))
                    .fixedSize(horizontal: false, vertical: true)

                Button(action: showVolume) {
                    OptionRow(symbol: "speaker.wave.3.fill", title: "Volume")
                }
                .buttonStyle(.plain)

                OptionLabel("Speaker Boost")
                HStack(spacing: 4) {
                    ForEach(VolumeBoost.allCases) { boost in
                        BoostOption(boost: boost)
                    }
                }
                .disabled(player.outputMode != .speaker)
                .opacity(player.outputMode == .speaker ? 1 : 0.4)
                Text(boostNote)
                    .font(.system(size: 10))
                    .foregroundStyle(Color(white: 0.5))
                    .fixedSize(horizontal: false, vertical: true)

                OptionLabel("Playback")
                HStack(spacing: 6) {
                    ToggleTile(symbol: "shuffle", title: "Shuffle", isOn: player.isShuffled) {
                        player.toggleShuffle()
                    }
                    ToggleTile(symbol: player.repeatMode.sfSymbol,
                               title: player.repeatMode == .one ? "Repeat One" : "Repeat",
                               isOn: player.repeatMode != .none) {
                        player.toggleRepeat()
                    }
                }

                NavigationLink(destination: SleepTimerView()) {
                    OptionRow(symbol: "moon.zzz.fill", title: "Sleep Timer")
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeOut(duration: 0.2)) { darkScreen = true }
                } label: {
                    OptionRow(symbol: "moon.fill", title: "Dark Screen")
                }
                .buttonStyle(.plain)

                NavigationLink(destination: WatchQualityPicker()) {
                    OptionRow(symbol: "waveform", title: "Streaming Quality")
                }
                .buttonStyle(.plain)

                NavigationLink(destination: WatchKit.NowPlayingView()) {
                    OptionRow(symbol: "dial.medium", title: "System Controls")
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 6)
            .padding(.trailing, 12) // clear of the page indicator
        }
    }

    private var boostNote: String {
        if player.outputMode != .speaker { return "Boost works on the Watch speaker only." }
        if player.volumeBoost == .off { return "Louder than 100%. Higher boosts sound more squeezed." }
        return "Each song is prepared a few seconds before it plays; peaks are limited, not clipped."
    }

    private var speakerStatus: String {
        if player.activeAudioOutput == .headphones {
            return "watchOS is still using headphones. Disconnect them to use the Watch speaker."
        }
        if runtime.isRunning {
            if let end = runtime.expiresAt {
                return "Keeps playing with the screen off until \(end.formatted(date: .omitted, time: .shortened)). Open YTWatch to extend."
            }
            return "Keeps playing with the screen off."
        }
        if let reason = runtime.lastEndReason {
            return "Background play ended: \(reason)."
        }
        return "Screen-off speaker playback depends on your Watch model, watchOS, and the current route."
    }
}

private struct OptionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color(white: 0.45))
            .textCase(.uppercase)
            .padding(.top, 2)
    }
}

private struct OutputOption: View {
    @ObservedObject private var player = WatchPlayer.shared
    let mode: AudioOutputMode

    var body: some View {
        let selected = player.outputMode == mode
        Button { player.setOutputMode(mode, activateWhenPaused: true) } label: {
            VStack(spacing: 3) {
                Image(systemName: mode.sfSymbol)
                    .font(.system(size: 15, weight: .semibold))
                Text(mode == .speaker ? "Speaker" : "Headphones")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? .white : Color(white: 0.55))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(selected ? Color.ytRed : Color(white: 0.12),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct BoostOption: View {
    @ObservedObject private var player = WatchPlayer.shared
    let boost: VolumeBoost

    var body: some View {
        let selected = player.volumeBoost == boost
        Button { player.setVolumeBoost(boost) } label: {
            Text(boost.shortLabel)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(selected ? .white : Color(white: 0.55))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(selected ? Color.ytRed : Color(white: 0.12),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Speaker boost \(boost.label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Volume on its own horizontal page: the volume control only mounts while this page is
/// active so it takes over the Digital Crown here without hijacking vertical paging on the player.
private struct VolumeScreen: View {
    @ObservedObject private var player = WatchPlayer.shared
    var isActive = true

    var body: some View {
        VStack(spacing: 10) {
            if isActive {
                SystemVolumeControl()
                    .frame(width: 80, height: 80)
            } else {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(Color(white: 0.6))
                    .frame(width: 80, height: 80)
            }
            Text(player.outputMode == .speaker ? "Watch speaker" : "Headphones")
                .font(.system(size: 13, weight: .semibold))
            Text("Turn the Digital Crown")
                .font(.system(size: 11))
                .foregroundStyle(Color(white: 0.65))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ArtworkBackdrop(videoId: player.currentTrack?.videoId)
                .id(player.artworkRevision)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingVolumePage")
    }
}

private struct ToggleTile: View {
    let symbol: String
    let title: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(isOn ? .white : Color(white: 0.55))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(isOn ? Color.ytRed : Color(white: 0.12),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct OptionRow: View {
    let symbol: String
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.ytRed)
                .frame(width: 18)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(white: 0.3))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// The system volume control for the current route — Watch speaker volume in Speaker
/// mode, headphone volume otherwise. Turn the Digital Crown while it's focused.
private struct SystemVolumeControl: WKInterfaceObjectRepresentable {
    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        let control = WKInterfaceVolumeControl(origin: .local)
        control.focus()
        return control
    }

    func updateWKInterfaceObject(_ wkInterfaceObject: WKInterfaceVolumeControl, context: Context) {
        wkInterfaceObject.focus()
    }
}

// MARK: - Dimmed (Always On / dark screen)

private struct DimNowPlaying: View {
    @ObservedObject private var player = WatchPlayer.shared
    @ObservedObject private var playbackClock = WatchPlayer.shared.clock

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 6) {
                Image(systemName: player.isPlaying ? player.outputMode.sfSymbol : "pause.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color(white: 0.35))
                Text(player.currentTrack?.title ?? "Nothing playing")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(white: 0.55))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if let artist = player.currentTrack?.artist {
                    Text(artist)
                        .font(.system(size: 11))
                        .foregroundStyle(Color(white: 0.35))
                        .lineLimit(1)
                }
                if playbackClock.duration > 0 {
                    Text("−" + clock(max(0, playbackClock.duration - playbackClock.currentTime)))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(white: 0.3))
                }
            }
            .padding(.horizontal, 12)
        }
    }
}

// MARK: - Shared pieces

private struct PlaybackProgress: View {
    @ObservedObject private var playbackClock = WatchPlayer.shared.clock
    @GestureState private var scrubTime: Double?

    private var duration: Double {
        playbackClock.duration.isFinite ? min(max(0, playbackClock.duration), 100_000_000) : 0
    }

    private var time: Double {
        scrubTime ?? (playbackClock.currentTime.isFinite ? min(max(0, playbackClock.currentTime), duration) : 0)
    }

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                    Capsule().fill(Color.ytRed)
                        .frame(width: duration > 0 ? geo.size.width * time / duration : 0)
                }
                .frame(height: 4)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($scrubTime) { value, state, _ in
                            state = seekPosition(value.location.x, width: geo.size.width)
                        }
                        .onEnded { value in
                            if duration > 0 { WatchPlayer.shared.seek(to: seekPosition(value.location.x, width: geo.size.width)) }
                        }
                )
            }
            .frame(height: 16)
            HStack {
                Text(clock(time))
                Spacer()
                Text("−" + clock(max(0, duration - time)))
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(Color(white: 0.55))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue(clock(time))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: WatchPlayer.shared.seek(to: min(duration, time + 10))
            case .decrement: WatchPlayer.shared.seek(to: max(0, time - 10))
            @unknown default: break
            }
        }
    }

    private func seekPosition(_ x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return Double(min(1, max(0, x / width))) * duration
    }
}

private struct ArtworkBackdrop: View {
    let videoId: String?

    var body: some View {
        ZStack {
            Color.black
            GeometryReader { geometry in
                if let videoId, let img = WatchThumbnailCache.shared.image(for: videoId) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                        .blur(radius: 8)
                        .scaleEffect(1.1)
                }
            }
            LinearGradient(colors: [.black.opacity(0.38), .black.opacity(0.65)],
                           startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private func clock(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "0:00" }
    let whole = Int(seconds)
    return "\(whole / 60):\(String(format: "%02d", whole % 60))"
}
