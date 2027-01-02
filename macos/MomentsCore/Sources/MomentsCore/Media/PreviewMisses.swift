import Foundation

/// Pictures the small copy could not be made of, because nothing usable is on
/// this device (the original is only in iCloud Photos, on a disk that is not
/// connected, or gone), and when to look at each again. Every sync pass asks
/// for the copies still missing; without this it would ask Photos for the
/// same pictures every time.
///
/// Kept in memory only: a launch looks at everything again. No picture waits
/// for good, and the first waits are short, because Photos often brings a new
/// picture's data just after the photo itself.
public struct PreviewMisses: Sendable {
    /// The wait after the first miss; each later one is twice as long.
    public static let firstWait: Duration = .seconds(60)
    public static let longestWait: Duration = .seconds(6 * 60 * 60)

    /// One picture in one library's folder of small copies.
    public struct Picture: Hashable, Sendable {
        public let folder: String
        /// The id in Photos, or the library's own id for an imported file.
        public let id: String
        public let isInPhotos: Bool

        public init(folder: String, id: String, isInPhotos: Bool) {
            self.folder = folder
            self.id = id
            self.isInPhotos = isInPhotos
        }
    }

    private struct Miss {
        let source: Int
        let count: Int
        let until: ContinuousClock.Instant
    }

    private var misses: [Picture: Miss] = [:]
    /// The folders of `misses`: one, unless a library was switched.
    private var folders: Set<String> = []
    /// Goes up whenever something may have become readable.
    public private(set) var news: UInt64 = 0

    public init() {}

    public var isEmpty: Bool { misses.isEmpty }

    /// Whether to leave `picture` alone for now. `source` stands for what it
    /// would be read from: another file, size or access to Photos than at the
    /// miss is looked at right away.
    public func waits(_ picture: Picture, source: Int, now: ContinuousClock.Instant) -> Bool {
        guard let miss = misses[picture] else { return false }
        return miss.source == source && now < miss.until
    }

    /// Nothing usable was found. `news` is the value from before looking: what
    /// came meanwhile may have been missed, so then nothing is kept.
    public mutating func missed(_ picture: Picture, source: Int, news: UInt64, now: ContinuousClock.Instant) {
        guard news == self.news, !waits(picture, source: source, now: now) else { return }
        let before: Miss? = misses[picture]
        let count: Int = before?.source == source ? (before?.count ?? 0) + 1 : 1
        // Past ten doublings it is the longest wait anyway.
        let wait: Duration = min(Self.firstWait * (1 << min(count - 1, 10)), Self.longestWait)
        folders.insert(picture.folder)
        misses[picture] = Miss(source: source, count: count, until: now.advanced(by: wait))
    }

    public mutating func made(_ picture: Picture) {
        misses[picture] = nil
    }

    /// Photos has these pictures anew: added, edited or downloaded.
    public mutating func photosChanged(_ ids: some Sequence<String>) {
        news &+= 1
        guard !misses.isEmpty else { return }
        for id in ids {
            for folder in folders { misses[Picture(folder: folder, id: id, isInPhotos: true)] = nil }
        }
    }

    /// A disk was connected: files that are not in Photos may be there again.
    public mutating func diskConnected() {
        news &+= 1
        misses = misses.filter { $0.key.isInPhotos }
    }

    /// The person asked to sync now.
    public mutating func lookAgainAtAll() {
        news &+= 1
        misses.removeAll()
    }
}
