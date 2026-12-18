import Foundation

/// Recognises a player parked at the end of its item while playback is still intended.
///
/// Auto-advance normally runs off AVPlayerItemDidPlayToEndTime. When that signal doesn't
/// arrive (build 53 lost it by setting `actionAtItemEnd = .none`, and playback then stopped
/// at the end of every track until skipped by hand) nothing else catches it quickly: the
/// stall detector ignores a stopped player by design, so only the 8s watchdog was left.
/// This gives a ~1s check that doesn't depend on the notification at all.
///
/// Stateful so a single reading can't act on its own: `time` and `itemDuration` are read
/// from a live player and can disagree for a moment during an item swap (a stale clock
/// against an already-resolved shorter duration reads as "ended"). Requiring consecutive
/// agreeing samples removes that race, matching the sibling detectors in this module.
struct EndOfItemDetector: Equatable {
    /// The configured audio endpoint can be earlier than a malformed container's end.
    static func effectiveEndTime(itemDuration: Double?, playbackEndTime: Double?) -> Double? {
        [itemDuration, playbackEndTime].compactMap { $0 }
            .filter { $0.isFinite && $0 > 0 }.min()
    }

    /// How close to the end still counts as "at the end".
    static let endTolerance: Double = 0.35
    /// Consecutive confirming samples required before reporting an ending.
    static let confirmationsRequired = 2

    private(set) var confirmations = 0

    /// Call when a new item is installed.
    mutating func reset() {
        confirmations = 0
    }

    /// - Parameters:
    ///   - time: `player.currentTime().seconds`
    ///   - itemDuration: duration of the item the clock was read from — pass nil when the
    ///     player's current item isn't the one being tracked, so a swap can't be misread.
    ///     Use the container duration capped by the configured audio endpoint;
    ///     track metadata alone can under-report and would cut tracks short.
    ///   - rate: `player.rate` — a player parked at the end has stopped.
    ///   - intendsToPlay: the app's own intent, so user pauses never look like an ending.
    /// - Returns: true once enough consecutive samples agree the item has ended.
    mutating func tick(time: Double, itemDuration: Double?, rate: Float, intendsToPlay: Bool) -> Bool {
        guard Self.looksParked(time: time, itemDuration: itemDuration, rate: rate, intendsToPlay: intendsToPlay) else {
            confirmations = 0
            return false
        }
        confirmations += 1
        if confirmations >= Self.confirmationsRequired {
            confirmations = 0
            return true
        }
        return false
    }

    /// The single-sample rule, without the confirmation requirement.
    static func looksParked(time: Double, itemDuration: Double?, rate: Float, intendsToPlay: Bool) -> Bool {
        guard intendsToPlay, rate == 0 else { return false }
        guard !time.isNaN, time > 1 else { return false }
        guard let d = itemDuration, !d.isNaN, d > 0 else { return false }
        return time >= d - endTolerance
    }
}

/// Resolves trustworthy playback duration and `forwardPlaybackEndTime` for tracks whose
/// MP4/AAC container reports an inflated duration (commonly ~2× on YouTube DASH `audio/mp4`
/// streams, where AVPlayer otherwise keeps running silently past the real song end).
enum StreamDurationPolicy {
    struct ResolvedDuration: Equatable, Sendable {
        /// Duration to display in Now Playing / scrubber.
        let displayDuration: Double
        /// Optional `forwardPlaybackEndTime` to install on the `AVPlayerItem` so AVPlayer
        /// stops and posts `AVPlayerItemDidPlayToEndTime` instead of playing a silent tail.
        let forwardPlaybackEndTime: Double?
    }

    /// True when `assetDuration` looks like an inflated/doubled container length compared
    /// to a known real duration (e.g. 317s container vs 159s track, or 368s vs 184s).
    /// Requires both >25% and >15s excess so ordinary metadata variance is untouched.
    static func isInflatedContainerDuration(assetDuration: Double, expectedDuration: Double) -> Bool {
        guard assetDuration.isFinite, expectedDuration.isFinite,
              assetDuration > 0, expectedDuration > 0 else { return false }
        return assetDuration > expectedDuration * 1.25 && (assetDuration - expectedDuration) > 15
    }

    /// Decide the display duration and optional `forwardPlaybackEndTime` once an item reports
    /// `assetDuration`.
    static func resolve(
        assetDuration: Double?,
        existingPlaybackEndTime: Double?,
        streamDuration: Double?,
        metadataDuration: Double
    ) -> ResolvedDuration? {
        let validExistingEnd = existingPlaybackEndTime.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let validAsset = assetDuration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let validStream = streamDuration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let validMeta = (metadataDuration.isFinite && metadataDuration > 0) ? metadataDuration : nil
        let expected = validStream ?? validMeta

        if let existingEnd = validExistingEnd {
            let effective = EndOfItemDetector.effectiveEndTime(itemDuration: validAsset, playbackEndTime: existingEnd) ?? existingEnd
            return ResolvedDuration(displayDuration: effective, forwardPlaybackEndTime: nil)
        }

        if let asset = validAsset {
            if let expected, isInflatedContainerDuration(assetDuration: asset, expectedDuration: expected) {
                let margin = validStream != nil ? 0.5 : 1.0
                return ResolvedDuration(displayDuration: expected, forwardPlaybackEndTime: expected + margin)
            }
            return ResolvedDuration(displayDuration: asset, forwardPlaybackEndTime: nil)
        }

        if let expected {
            return ResolvedDuration(displayDuration: expected, forwardPlaybackEndTime: nil)
        }
        return nil
    }

    /// True when playback is already at or near the effective end of the track, so a
    /// `.waitingToPlayAtSpecifiedRate` stall should not get the 25-second mid-track
    /// network buffering grace period.
    static func isNearEffectiveEnd(time: Double, effectiveEnd: Double?) -> Bool {
        guard time.isFinite, let end = effectiveEnd, end.isFinite, end > 5 else { return false }
        return time >= end - 2.0
    }
}
