//
//  NowPlayingSnapshot.swift
//  YTWatch
//
//  What the Watch app tells its widget: the current track, whether it's playing, where
//  it is, and what plays next (so the widget can show the following songs on its own,
//  without the app having to wake it for every track change).
//
//  Compiled into both the Watch app and the widget extension. The two share a file in
//  their App Group container.
//

import Foundation

struct NowPlayingSnapshot: Codable, Sendable, Equatable {
    static let widgetKind = "NowPlaying"

    struct Item: Codable, Sendable, Hashable {
        var videoId: String
        var title: String
        var artist: String
        /// Seconds; 0 when unknown.
        var duration: Double
    }

    var current: Item?
    var isPlaying: Bool
    /// Playback position, in seconds, at `updatedAt`.
    var elapsed: Double
    var updatedAt: Date
    /// Tracks that will play after `current`, in order (a prediction: skipping or
    /// pausing makes the app write a fresh snapshot).
    var upNext: [Item]
    /// "speaker" or "headphones".
    var outputMode: String
    var playlistTitle: String?

    /// When position 0 of the current track was (or would have been) while playing.
    var trackStartDate: Date { updatedAt.addingTimeInterval(-elapsed) }

    /// Same content, ignoring the clock drifting forward while playing.
    func isEquivalent(to other: NowPlayingSnapshot) -> Bool {
        guard current == other.current, isPlaying == other.isPlaying,
              upNext == other.upNext, outputMode == other.outputMode,
              playlistTitle == other.playlistTitle else { return false }
        let expected = isPlaying
            ? elapsed + other.updatedAt.timeIntervalSince(updatedAt)
            : elapsed
        return abs(expected - other.elapsed) < 2
    }
}

/// The App Group container shared by the Watch app and its widget.
///
/// The group's name depends on how the app was signed:
/// - WatchBridge (isideload) appends the team ID to every bundle ID and creates
///   `group.<rewritten iPhone app ID>`, e.g. `group.com.andre.ytwatch.app.ABCDE12345`.
/// - Xcode builds use `APP_GROUP_ID` from `project.yml`.
/// - Resigned/sideloaded builds (zsign, FlareStore, Ad-Hoc/Enterprise profiles) carry
///   their own `com.apple.security.application-groups` inside `embedded.mobileprovision`.
/// Try each candidate and use the first one this process is actually entitled to.
enum SharedContainer {
    static func appGroups(fromProvisioningProfileData data: Data) -> [String] {
        let xmlStart = Data("<?xml".utf8)
        let plistStart = Data("<plist".utf8)
        let plistEnd = Data("</plist>".utf8)
        let start = data.range(of: xmlStart)?.lowerBound ?? data.range(of: plistStart)?.lowerBound
        guard let start,
              let end = data.range(of: plistEnd, options: .backwards, in: start..<data.endIndex)?.upperBound else {
            return []
        }
        let plistData = Data(data[start..<end])
        guard let root = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.filter { !$0.isEmpty }
    }

    static func provisionedAppGroups(in bundle: Bundle = .main) -> [String] {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return []
        }
        return appGroups(fromProvisioningProfileData: data)
    }

    static func candidateGroupIdentifiers(
        bundleIdentifier: String?,
        configuredGroupID: String?,
        provisionedGroups: [String]
    ) -> [String] {
        var candidates: [String] = []
        func appendUnique(_ id: String?) {
            guard let id, !id.isEmpty, !id.contains("$("), !candidates.contains(id) else { return }
            candidates.append(id)
        }
        if let id = bundleIdentifier, let range = id.range(of: ".watchkitapp") {
            appendUnique("group." + id[..<range.lowerBound])
        }
        appendUnique(configuredGroupID)
        for group in provisionedGroups {
            appendUnique(group)
        }
        return candidates
    }

    static func candidateGroupIdentifiers(in bundle: Bundle = .main) -> [String] {
        candidateGroupIdentifiers(
            bundleIdentifier: bundle.bundleIdentifier,
            configuredGroupID: bundle.object(forInfoDictionaryKey: "YTAppGroupID") as? String,
            provisionedGroups: provisionedAppGroups(in: bundle)
        )
    }

    static let groupIdentifier: String? = {
        candidateGroupIdentifiers().first {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    }()

    static var isAvailable: Bool { groupIdentifier != nil }

    private static var containerURL: URL? {
        guard let id = groupIdentifier else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }

    /// Namespace inside the App Group container so shared sideload profiles don't collide
    /// with other apps using the same group.
    private static var storageDirectory: URL? {
        containerURL?.appendingPathComponent("YTWatch", isDirectory: true)
    }

    private static var snapshotURL: URL? {
        storageDirectory?.appendingPathComponent("nowplaying.json")
    }

    static var artworkDirectory: URL? {
        guard let dir = storageDirectory?.appendingPathComponent("Artwork", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func artworkURL(for videoId: String) -> URL? {
        storageDirectory?
            .appendingPathComponent("Artwork", isDirectory: true)
            .appendingPathComponent("\(videoId).jpg")
    }

    static func read() -> NowPlayingSnapshot? {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(NowPlayingSnapshot.self, from: data)
    }

    @discardableResult
    static func write(_ snapshot: NowPlayingSnapshot) -> Bool {
        guard let dir = storageDirectory, let url = snapshotURL,
              let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
