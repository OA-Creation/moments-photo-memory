// high-risk: sharing: which photo in a friend chapter a person's own words may belong under
import Foundation

/// Whether a photo of this person's library is one that already stands in the
/// chapter. Only `sure` may be filled in, and the person still confirms it.
public enum FriendPhotoMatch: Equatable, Sendable {
    case sure(FriendPhotoID)
    /// It may be one of these, best first, or another one; also when nothing
    /// could be compared. Never decide it for the person.
    case ask([FriendPhotoID])
    /// It was compared, and it isn't there.
    case none
}

/// Compares on this device only. The chapter holds no ID of anybody's library,
/// so a photo is known by the second it was taken and by how it looks. Neither
/// is enough alone: two people press at the same second, and one motif is
/// photographed again and again.
public enum FriendPhotoMatcher {
    /// How a picture looks: its 64-bit difference hash (16 hex digits) and size.
    public struct Look: Equatable, Sendable {
        public var hash: String?
        public var width: Int
        public var height: Int

        public init(hash: String?, width: Int, height: Int) {
            self.hash = hash
            self.width = width
            self.height = height
        }
    }

    public struct Own: Equatable, Sendable {
        public var libraryID: String
        /// As it would be written into the chapter.
        public var time: FriendPhotoTime
        public var look: Look

        public init(libraryID: String, time: FriendPhotoTime, look: Look) {
            self.libraryID = libraryID
            self.time = time
            self.look = look
        }
    }

    /// The same limit as for one photo from a folder and from Apple Photos.
    static let mostBits = CrossSourceDuplicateMatcher().maximumHashDistance
    /// A plain wall or a night sky has nearly nothing to tell it from another.
    static let leastDetail = 8

    /// - Parameters:
    ///   - own: every photo of the person's chapter, not only those with words,
    ///     or a second one that fits as well would go unnoticed.
    ///   - looks: of the pictures in the chapter that could be opened.
    /// - Returns: by library ID.
    public static func matches(
        _ own: [Own], in chapter: FriendChapterReading, looks: [FriendPhotoID: Look]
    ) -> [String: FriendPhotoMatch] {
        compare(own, in: chapter, looks: looks).mapValues(\.match)
    }

    struct Comparison {
        var match: FriendPhotoMatch
        /// Photos of the chapter that were seen and are other ones.
        var others: Set<FriendPhotoID>
    }

    /// - Parameter known: photos of the chapter that are none of these.
    static func compare(
        _ own: [Own], in chapter: FriendChapterReading, looks: [FriendPhotoID: Look], except known: Set<FriendPhotoID> = []
    ) -> [String: Comparison] {
        let live = Set(chapter.photos.map(\.id))
        // It is there, and nobody can look at it. Perhaps not even its name
        // can be read.
        let hidden = chapter.unavailable.compactMap { record -> Picture? in
            guard case .photo(let id) = record.kind else { return nil }
            return Picture(time: id?.time ?? .taken(""), look: nil, id: id)
        }
        let there = (chapter.photos.map { Picture(time: $0.id.time, look: looks[$0.id], id: $0.id) } + hidden)
            .filter { $0.id.map(known.contains) != true }
        let mine = own.map { Picture(time: $0.time, look: $0.look, id: nil) }
        let fits = mine.map { photo in there.map { Fit(photo, $0) } }

        var result: [String: Comparison] = [:]
        for (index, photo) in own.enumerated() {
            let found = there.indices.filter { fits[index][$0].isPossible }
            let ranked = found.filter { there[$0].id.map(live.contains) == true }.sorted {
                (fits[index][$0].rank, there[$0].id!) < (fits[index][$1].rank, there[$1].id!)
            }.map { there[$0].id! }
            // A rival is another one that the time doesn't rule out, on either side.
            let rivals = found.filter { fits[index][$0].isRival }
            let match: FriendPhotoMatch = if rivals.count == 1, fits[index][rivals[0]].isSure, let id = there[rivals[0]].id,
                                             live.contains(id), fits.filter({ $0[rivals[0]].isRival }).count == 1 {
                .sure(id)
            } else {
                found.isEmpty ? .none : .ask(ranked)
            }
            // One ID twice says nothing about which is meant.
            result[photo.libraryID] = result[photo.libraryID] == nil ? Comparison(
                match: match, others: Set(there.indices.filter { !fits[index][$0].isPossible }.compactMap { there[$0].id })
            ) : Comparison(match: .ask([]), others: [])
        }
        return result
    }

    private struct Picture {
        let id: FriendPhotoID?
        let bits: UInt64?
        /// Nil without a date.
        let time: String?
        let shape: Double?

        init(time: FriendPhotoTime, look: Look?, id: FriendPhotoID?) {
            self.id = id
            if case .taken(let text) = time { self.time = text } else { self.time = nil }
            bits = look?.hash.flatMap { $0.utf8.count == 16 ? UInt64($0, radix: 16) : nil }
            shape = look.flatMap { $0.width > 0 && $0.height > 0
                ? Double(max($0.width, $0.height)) / Double(min($0.width, $0.height)) : nil
            }
        }

        var hasDetail: Bool {
            let count = bits?.nonzeroBitCount ?? 0
            return count >= FriendPhotoMatcher.leastDetail && count <= 64 - FriendPhotoMatcher.leastDetail
        }
    }

    private struct Fit {
        let isSameSecond: Bool
        let isUndated: Bool
        let areBothUndated: Bool
        /// Bits that differ; nil if one of the two couldn't be seen.
        let distance: Int?
        let isSure: Bool

        init(_ a: Picture, _ b: Picture) {
            isUndated = a.time == nil || b.time == nil
            areBothUndated = a.time == nil && b.time == nil
            isSameSecond = !isUndated && a.time == b.time
            let bits: Int? = if let x = a.bits, let y = b.bits { (x ^ y).nonzeroBitCount } else { nil }
            distance = bits
            let isSameShape = if let x = a.shape, let y = b.shape { abs(x - y) <= 0.02 * x } else { false }
            isSure = isSameSecond && isSameShape && a.hasDetail && b.hasDetail && bits.map { $0 <= FriendPhotoMatcher.mostBits } == true
        }

        private var looksAlike: Bool { distance.map { $0 <= FriendPhotoMatcher.mostBits } ?? false }

        /// The same second counts although it looks different: it may have been
        /// edited since. Another second counts if it looks the same: the time
        /// may have been corrected, or read in another zone. Two without a date
        /// can't be told apart by an edit, and what wasn't seen, by nothing.
        var isPossible: Bool { isSameSecond || looksAlike || areBothUndated || distance == nil }
        var isRival: Bool { isPossible && (isSameSecond || isUndated) }
        var rank: Int { (isSameSecond ? 0 : 100) + (distance ?? 65) }
    }
}
