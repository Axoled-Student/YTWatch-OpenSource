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

/// Now Playing, in two states:
/// - Normal: artwork backdrop, transport controls, and direct Digital Crown volume control.
///   Left-edge swipe pops back via the root NavigationStack; Queue and Options push cleanly.
/// - Dimmed: shown automatically when the wrist is down (Always On) and on demand via the
///   Dark Screen option. Black, low-contrast, nothing animating, so it costs little battery and
///   watchOS keeps the app frontmost instead of returning to the watch face.
struct NowPlayingScreen: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var darkScreen = false

    var body: some View {
        Group {
            if isLuminanceReduced || darkScreen {
                DimNowPlaying()
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { darkScreen = false } }
            } else {
                NowPlayingMainPage(darkScreen: $darkScreen)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(darkScreen ? .hidden : .automatic, for: .navigationBar)
        .persistentSystemOverlays(darkScreen ? .hidden : .automatic)
    }
}

// MARK: - Main page

private struct NowPlayingMainPage: View {
    @ObservedObject private var player = WatchPlayer.shared
    @Binding var darkScreen: Bool
    @State private var volumeFocusTrigger = 0

    var body: some View {
        VStack(spacing: 3) {
            VStack(spacing: 1) {
                ScrollingTrackTitle(title: player.currentTrack?.title ?? "Nothing playing")
                    .id(player.currentTrack?.id)
                if let track = player.currentTrack {
                    HStack(spacing: 4) {
                        Text(track.artist)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(white: 0.76))
                            .lineLimit(1)
                        CacheIndicator(track: track)
                    }
                }
            }

            HStack(spacing: 0) {
                TransportButton(symbol: "backward.end.fill", size: 21) {
                    WKInterfaceDevice.current().play(.click)
                    player.previous()
                }
                .accessibilityLabel("Previous track")
                Spacer(minLength: 0)
                Button {
                    WKInterfaceDevice.current().play(.click)
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                        .offset(x: player.isPlaying ? 0 : 2)
                        .frame(width: 52, height: 52)
                        .background(.white.opacity(0.18), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.45), lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Spacer(minLength: 0)
                TransportButton(symbol: "forward.end.fill", size: 21) {
                    WKInterfaceDevice.current().play(.click)
                    player.next()
                }
                .accessibilityLabel("Next track")
            }

            PlaybackProgress()

            HStack(spacing: 0) {
                OutputButton()
                Spacer(minLength: 0)
                NavigationLink {
                    QueueScreen()
                } label: {
                    controlIcon("list.bullet")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Up Next")
                Spacer(minLength: 0)
                NavigationLink {
                    NowPlayingOptionsPage(darkScreen: $darkScreen)
                } label: {
                    controlIcon("ellipsis")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback options")
                Spacer(minLength: 0)
                SystemVolumeControl(focusTrigger: volumeFocusTrigger)
                    .frame(width: 36, height: 36)
                    .accessibilityLabel("Volume")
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
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            ArtworkBackdrop(videoId: player.currentTrack?.videoId)
                .id(player.artworkRevision)
        }
        .onAppear {
            volumeFocusTrigger &+= 1
        }
    }

    private func controlIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .frame(width: 36, height: 36)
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
            WKInterfaceDevice.current().play(.click)
            if player.outputMode == .speaker, player.activeAudioOutput == .headphones {
                showSpeakerHelp = true
            } else {
                player.toggleAudioOutput()
            }
        } label: {
            Image(systemName: player.activeAudioOutput?.sfSymbol ?? "airplay.audio")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 36, height: 36)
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if player.upNextTracks.isEmpty {
                Text("Nothing queued").foregroundStyle(.secondary)
            }
            ForEach(player.upNextTracks) { track in
                Button {
                    player.playQueuedTrack(videoId: track.videoId)
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.footnote.weight(.medium))
                                .lineLimit(2)
                            Text(track.artist)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        CacheIndicator(track: track)
                    }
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
        .navigationTitle("Up Next")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Options page

private struct NowPlayingOptionsPage: View {
    @ObservedObject private var player = WatchPlayer.shared
    @ObservedObject private var runtime = SpeakerRuntime.shared
    @Binding var darkScreen: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section("Output") {
                HStack(spacing: 6) {
                    OutputOption(mode: .headphones)
                    OutputOption(mode: .speaker)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)

                Text(player.outputMode == .speaker ? speakerStatus :
                     "watchOS shows its Bluetooth route picker when headphones are needed.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }

            Section("Speaker Boost") {
                HStack(spacing: 4) {
                    ForEach(VolumeBoost.allCases) { boost in
                        BoostOption(boost: boost)
                    }
                }
                .disabled(player.outputMode != .speaker)
                .opacity(player.outputMode == .speaker ? 1 : 0.4)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)

                Text(boostNote)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }

            Section("Playback") {
                HStack(spacing: 6) {
                    ToggleTile(symbol: "shuffle", title: "Shuffle", isOn: player.isShuffled) {
                        WKInterfaceDevice.current().play(.click)
                        player.toggleShuffle()
                    }
                    ToggleTile(symbol: player.repeatMode.sfSymbol,
                               title: player.repeatMode == .one ? "Repeat One" : "Repeat",
                               isOn: player.repeatMode != .none) {
                        WKInterfaceDevice.current().play(.click)
                        player.toggleRepeat()
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)

                Toggle("Auto-Play Similar", isOn: $player.autoPlaySimilar)
                    .tint(Color.ytRed)
            }

            Section("More") {
                NavigationLink {
                    SleepTimerView()
                } label: {
                    Label("Sleep Timer", systemImage: "moon.zzz.fill")
                }

                Button {
                    darkScreen = true
                    dismiss()
                } label: {
                    Label("Dark Screen", systemImage: "moon.fill")
                }

                NavigationLink {
                    WatchQualityPicker()
                } label: {
                    Label("Streaming Quality", systemImage: "waveform")
                }

                NavigationLink {
                    WatchKit.NowPlayingView()
                } label: {
                    Label("System Controls", systemImage: "dial.medium")
                }
            }
        }
        .navigationTitle("Options")
        .navigationBarTitleDisplayMode(.inline)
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

private struct OutputOption: View {
    @ObservedObject private var player = WatchPlayer.shared
    let mode: AudioOutputMode

    var body: some View {
        let selected = player.outputMode == mode
        Button {
            WKInterfaceDevice.current().play(.click)
            player.setOutputMode(mode, activateWhenPaused: true)
        } label: {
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
            .padding(.vertical, 9)
            .background(selected ? Color.ytRed : Color(white: 0.14),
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
        Button {
            WKInterfaceDevice.current().play(.click)
            player.setVolumeBoost(boost)
        } label: {
            Text(boost.shortLabel)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(selected ? .white : Color(white: 0.55))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(selected ? Color.ytRed : Color(white: 0.14),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Speaker boost \(boost.label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            .padding(.vertical, 9)
            .background(isOn ? Color.ytRed : Color(white: 0.14),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// The system volume control for the current route — Watch speaker volume in Speaker
/// mode, headphone volume otherwise. Turn the Digital Crown while it's focused.
private struct SystemVolumeControl: WKInterfaceObjectRepresentable {
    var focusTrigger: Int = 0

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

    private var isScrubbing: Bool { scrubTime != nil }

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geo in
                let fraction = duration > 0 ? CGFloat(min(1, max(0, time / duration))) : 0
                let barHeight: CGFloat = isScrubbing ? 7 : 4
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: barHeight)
                    Capsule()
                        .fill(Color.ytRed)
                        .frame(width: geo.size.width * fraction, height: barHeight)
                    if isScrubbing {
                        Circle()
                            .fill(.white)
                            .frame(width: 11, height: 11)
                            .offset(x: max(0, min(geo.size.width - 11, geo.size.width * fraction - 5.5)))
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .updating($scrubTime) { value, state, _ in
                            guard duration > 0 else { return }
                            state = seekPosition(value.location.x, width: geo.size.width)
                        }
                        .onEnded { value in
                            guard duration > 0 else { return }
                            WKInterfaceDevice.current().play(.click)
                            WatchPlayer.shared.seek(to: seekPosition(value.location.x, width: geo.size.width))
                        }
                )
                .animation(.easeOut(duration: 0.12), value: isScrubbing)
            }
            .frame(height: 20)
            HStack {
                Text(clock(time))
                Spacer()
                Text("−" + clock(max(0, duration - time)))
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(isScrubbing ? .white : Color(white: 0.6))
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
