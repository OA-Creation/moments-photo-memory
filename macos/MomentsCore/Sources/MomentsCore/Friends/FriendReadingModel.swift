// high-risk: sharing: what the page of a chapter with friends shows when it can't be read whole
import Foundation
import Observation

/// Where one page gets its chapter from: iCloud, or a made-up one for tests.
@MainActor
public struct FriendReadingTools {
    /// The whole chapter, without its pictures. Throws `FriendReadFailure`.
    public var read: () async throws -> FriendChapterReading
    /// What iCloud calls whoever is in, by account. Empty if it doesn't say.
    public var names: () async -> [String: String]
    /// The picture of one photo, on this device; nil if it can't be had now.
    public var picture: (FriendPhotoID) async -> URL?
    /// After a whole read: the pictures of all other photos may go.
    public var keepOnly: (Set<FriendPhotoID>) -> Void
    /// The page is gone: nothing that still arrives may be kept.
    public var close: () -> Void

    public init(
        read: @escaping () async throws -> FriendChapterReading,
        names: @escaping () async -> [String: String],
        picture: @escaping (FriendPhotoID) async -> URL?,
        keepOnly: @escaping (Set<FriendPhotoID>) -> Void,
        close: @escaping () -> Void
    ) {
        self.read = read
        self.names = names
        self.picture = picture
        self.keepOnly = keepOnly
        self.close = close
    }
}

/// A page as it was last read whole. Only in memory, never stored.
public struct FriendSeenChapter: Equatable, Sendable {
    public let page: FriendChapterPage
    public let seenAt: Date
    public let names: [String: String]
}

/// One open page of a chapter with friends, for both apps. Reads only.
@MainActor
@Observable
public final class FriendReadingModel {
    /// What the page says above the photos.
    public enum Note: Equatable, Sendable {
        case missing
        case newerVersion
        /// This is how it looked today at that time.
        case offlineSince(Date)
        /// Not read today: no time is said.
        case offline
    }

    public let card: FriendShelfCard
    public private(set) var seen: FriendSeenChapter?
    public private(set) var isReading = false
    /// Stopped, or this person is no longer in it. iCloud says the same for
    /// both, and nothing is shown any more.
    public private(set) var isGone = false
    /// Of an account that isn't signed in any more: show not even the card.
    public private(set) var isForgotten = false
    /// Goes up when pictures that failed are worth another try.
    public private(set) var attempt = 0
    private var failed: Set<FriendPhotoID> = []
    private var trouble: Note?

    public var page: FriendChapterPage? { seen?.page }
    /// The heading, or the card's title while that isn't known.
    public var title: String { page?.title ?? card.title }

    public var note: Note? {
        if let trouble { return trouble }
        switch page?.missing {
        case .partly: return .missing
        case .newerVersion: return failed.isEmpty ? .newerVersion : .missing
        case .nothing, nil: return failed.isEmpty ? nil : .missing
        }
    }

    @ObservationIgnored private let tools: FriendReadingTools
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var isOpen = true
    @ObservationIgnored private var newest = 0

    /// - Parameter earlier: what this page showed when it was last open.
    public init(
        card: FriendShelfCard, tools: FriendReadingTools, earlier: FriendSeenChapter? = nil,
        calendar: Calendar = .current, now: @escaping () -> Date = Date.init
    ) {
        self.card = card
        self.tools = tools
        self.calendar = calendar
        self.now = now
        seen = earlier
    }

    /// The page closed. `forgetting` if somebody else is signed in now: then
    /// it also shows nothing more while it goes away.
    public func close(forgetting: Bool = false) {
        if forgetting {
            isForgotten = true
            seen = nil
            failed = []
        }
        guard isOpen else { return }
        isOpen = false
        isReading = false
        tools.close()
    }

    /// The newest read wins. What was shown stays until another whole read.
    public func refresh() async {
        guard isOpen, !isGone else { return }
        newest += 1
        let mine = newest
        isReading = true
        // Beside the read: a name that comes late or not at all holds up nothing else.
        let naming = Task { [tools] in await tools.names() }
        let answer: Result<FriendChapterReading, any Error>
        do { answer = .success(try await tools.read()) } catch { answer = .failure(error); naming.cancel() }
        var names: [String: String] = [:]
        if case .success = answer { names = await naming.value }
        guard isOpen, mine == newest else { return }
        isReading = false
        switch answer {
        case .success(let reading):
            let known = (seen?.names ?? [:]).merging(names) { (_: String, new: String) in new }
            let page = FriendChapterPage(reading, names: known)
            seen = FriendSeenChapter(page: page, seenAt: now(), names: known)
            trouble = nil
            let there = Set(page.days.flatMap(\.photos).filter { $0.look != .removed }.compactMap(\.photo))
            failed.formIntersection(there)
            tools.keepOnly(there)
        case .failure(let error):
            // Left the page meanwhile: that says nothing about the chapter.
            if Task.isCancelled || error is CancellationError { return }
            switch error as? FriendReadFailure {
            case .outdated: return
            case .notThere:
                seen = nil
                trouble = nil
                failed = []
                tools.keepOnly([])
                isGone = true
                return
            case .wait:
                if let at = seen?.seenAt, calendar.isDate(at, inSameDayAs: now()) { trouble = .offlineSince(at) } else { trouble = .offline }
            case .wrongAccount, .tokenExpired, .stuck, .nothingThere, .other, nil:
                trouble = .missing
            }
        }
        if !failed.isEmpty { attempt += 1 }
    }

    public func picture(of photo: FriendPhotoID) async -> URL? {
        guard isOpen else { return nil }
        let file = await tools.picture(photo)
        guard isOpen, !Task.isCancelled else { return nil }
        if file == nil {
            failed.insert(photo)
        } else if failed.contains(photo) {
            failed.remove(photo)
        }
        return file
    }

    public func isFailed(_ photo: FriendPhotoID) -> Bool { failed.contains(photo) }
}
