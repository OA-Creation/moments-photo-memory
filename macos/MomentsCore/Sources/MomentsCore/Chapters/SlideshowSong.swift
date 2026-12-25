import Foundation

/// A song the person imported for their chapter slideshows. The app plays its
/// own copy, so moving or deleting the original changes nothing. Songs stay on
/// this device: they are never synced, shared with the partner or sent anywhere.
public struct SlideshowSong: Codable, Equatable, Identifiable, Sendable {
    public static let longestTitle = 80

    public let id: String
    public private(set) var title: String
    /// The copy's name in the songs folder.
    public let fileName: String
    public let duration: TimeInterval
    /// Tells the same file imported twice.
    public let sha256: String
    public let addedAt: Date

    public init(id: String, title: String, fileName: String, duration: TimeInterval, sha256: String, addedAt: Date) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.duration = duration
        self.sha256 = sha256
        self.addedAt = addedAt
    }

    /// The song under another name, or nil when the new name is empty.
    public func renamed(to newTitle: String) -> SlideshowSong? {
        guard let clean = Self.cleanTitle(newTitle) else { return nil }
        var copy = self
        copy.title = clean
        return copy
    }

    /// The song's own title from its metadata, or else its file name.
    public static func title(metadata: String?, originalFileName: String) -> String {
        if let metadata, let clean = cleanTitle(metadata) { return clean }
        let stem = (originalFileName as NSString).deletingPathExtension
        return cleanTitle(stem) ?? originalFileName
    }

    /// One line without outer spaces, cut to `longestTitle`; nil when nothing is left.
    public static func cleanTitle(_ text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let line = words.joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return String(line.prefix(longestTitle))
    }

    /// Oldest import first, so a song keeps its place in the menu.
    public static func inMenuOrder(_ songs: [SlideshowSong]) -> [SlideshowSong] {
        songs.sorted { ($0.addedAt, $0.id) < ($1.addedAt, $1.id) }
    }
}

/// What a slideshow plays: one of the app's tracks or one of the person's songs.
public enum SlideshowPick: Equatable, Sendable {
    case track(SlideshowTrack)
    case song(id: String)

    public static let lightPiano = SlideshowPick.track(.lightPiano)
    public static let acousticGuitar = SlideshowPick.track(.acousticGuitar)
    public static let gentleRain = SlideshowPick.track(.gentleRain)

    public var isSilent: Bool { self == .track(.none) }

    private static let trackPrefix = "track:"
    private static let songPrefix = "song:"

    /// The form kept in settings.
    public var stored: String {
        switch self {
        case .track(let track): return Self.trackPrefix + track.rawValue
        case .song(let id): return Self.songPrefix + id
        }
    }

    public init?(stored: String) {
        if stored.hasPrefix(Self.trackPrefix) {
            guard let track = SlideshowTrack(rawValue: String(stored.dropFirst(Self.trackPrefix.count))) else { return nil }
            self = .track(track)
        } else if stored.hasPrefix(Self.songPrefix) {
            let id = String(stored.dropFirst(Self.songPrefix.count))
            guard !id.isEmpty else { return nil }
            self = .song(id: id)
        } else {
            return nil
        }
    }

    /// What to start with: the last pick, or the default track when there is
    /// none, it cannot be read, its song is gone, or it was silence.
    public static func starting(
        stored: String?,
        songs: [SlideshowSong],
        defaultTrack: SlideshowTrack = SlideshowMusicCatalog.defaultTrack
    ) -> SlideshowPick {
        guard let stored, let pick = SlideshowPick(stored: stored) else { return .track(defaultTrack) }
        switch pick {
        case .track(let track): return track.isSilent ? .track(defaultTrack) : pick
        case .song(let id): return songs.contains { $0.id == id } ? pick : .track(defaultTrack)
        }
    }
}
