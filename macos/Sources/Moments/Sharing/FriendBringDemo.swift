#if DEBUG
// high-risk: sharing: a made-up iCloud for bringing from one's own chapter in UI tests, never the real one
import Foundation
import MomentsCore
import SwiftData

/// `-MomentsFriendBringDemo <state>`, together with `-MomentsFriendReadDemo`:
/// "Bring from my chapter…" with the sample chapters. The words are the
/// library's, by the real rules; only iCloud, the pictures and which photos
/// are alike are made up. In the newest sample chapter one photo with words
/// surely stands in the friends' chapter, one may be there, four aren't.
@MainActor
final class FriendBringDemo {
    enum State: String {
        case plain
        /// Somebody else used this library, or it came from a backup.
        case asks, restored
        /// The library can't be read, until "Try again".
        case unread
        /// The second photo takes ten seconds.
        case slow
        /// The second photo can't be loaded.
        case missing
        /// The words change at the first try.
        case changed
        /// No chapter of their own.
        case none
        /// Nothing in any chapter can be brought.
        case nothing
    }

    static let launchArgument = "-MomentsFriendBringDemo"

    private let state: State
    private let container: ModelContainer
    private var answer: Bool?
    private var checks = 0
    private var reads = 0
    private var copies: [String: ChapterPictureCopies.Copy] = [:]

    private var doubt: LibraryAccounts.Doubt? {
        guard answer == nil else { return nil }
        return state == .asks ? .otherAccount : state == .restored ? .backup : nil
    }

    private init(_ state: State, _ container: ModelContainer) {
        self.state = state
        self.container = container
    }

    static func tools(for model: FriendReadingModel, container: ModelContainer) -> FriendBringTools? {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        guard arguments.contains("-MomentsUITesting"), let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count,
              let state = State(rawValue: arguments[index + 1]) else { return nil }
        // The same three chapters in both apps, also where the library starts empty.
        if state != .none { _ = try? DemoSeeder.seedSharedChapters(context: container.mainContext) }
        return FriendBringDemo(state, container).tools(for: model)
    }

    /// iCloud has everything as this library has it.
    /// - Parameter isWaiting: one text still has to go up.
    static func read(_ keys: Set<SyncRecordKey>, in container: ModelContainer, isWaiting: Bool = false) -> FriendWordsRead {
        let context = ModelContext(container)
        var texts: [SyncRecordKey: String] = [:]
        for memory in (try? context.fetch(FetchDescriptor<Memory>())) ?? [] { texts[SyncRecordKey(.memory, memory.id)] = memory.text }
        for comment in (try? context.fetch(FetchDescriptor<Comment>())) ?? [] { texts[SyncRecordKey(.comment, comment.id)] = comment.text }
        for text in (try? context.fetch(FetchDescriptor<CollectionMemory>())) ?? [] {
            texts[SyncRecordKey(.collectionMemory, text.id)] = text.text
        }
        let records: [SyncRecordKey: FriendWordsRead.Answer] = Dictionary(uniqueKeysWithValues: keys.map { ($0, FriendWordsRead.Answer.same) })
        // Best one that nothing else rests on.
        let known: [SyncRecordKey] = keys.filter { texts[$0] != nil }
            .sorted { ($0.type == .memory ? 1 : 0, $0.id) < ($1.type == .memory ? 1 : 0, $1.id) }
        let waiting: Set<SyncRecordKey> = Set(isWaiting ? Array(known.prefix(1)) : [])
        return FriendWordsRead(
            zones: [.init(isOwn: true, isComplete: true, records: records, texts: texts, waitingSaves: waiting)], isSharing: false
        )
    }

    private func words(_ chapter: FriendBringTools.Chapter) -> FriendWordsOffer {
        let mayBring: Bool = doubt == nil && answer != false
        return FriendWordsOffer(
            container: container, chapterID: chapter.id, photoIDs: state == .nothing ? [] : chapter.items.map(\.id), isBringing: true,
            history: { mayBring ? .yes : .no },
            read: { (keys: Set<SyncRecordKey>) async -> FriendWordsRead? in
                self.reads += 1
                return self.state == .unread && self.reads == 1 ? nil : Self.read(keys, in: self.container)
            }
        )
    }

    private func tools(for model: FriendReadingModel) -> FriendBringTools {
        var tools = FriendBringTools.make(
            for: model, container: container, title: { (chapter: FriendOwnChapters.Row) -> String in chapter.name },
            mustAsk: { self.doubt }, keepAnswer: { (allMine: Bool) in self.answer = allMine },
            words: { (chapter: FriendBringTools.Chapter) -> FriendWordsOffer in self.words(chapter) }
        )
        let still = tools.isStill, own = tools.own
        if state == .none { tools.chapters = { [] } }
        tools.isStill = { (chapter: FriendBringTools.Chapter, offer: FriendChapterWords) async -> Bool in
            self.checks += 1
            let isStill: Bool = await still(chapter, offer)
            return isStill && (self.state != .changed || self.checks > 1)
        }
        tools.own = { (ids: [String]) -> [FriendPhotoMatcher.Own] in
            own(ids).map { (photo: FriendPhotoMatcher.Own) -> FriendPhotoMatcher.Own in
                Self.alike(photo, among: model.page?.days.flatMap(\.photos).compactMap(\.photo) ?? [])
            }
        }
        tools.looks = { (photos: [FriendPhotoID]) async -> [FriendPhotoID: FriendPhotoMatcher.Look] in
            Dictionary(uniqueKeysWithValues: photos.map { ($0, Self.look($0.name)) })
        }
        tools.prepare = { (ids: [String], progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] in
            try await self.prepare(ids, progress)
        }
        tools.lend = { (ids: [String], work: ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome in
            let lent = ids.compactMap { (id: String) -> (libraryID: String?, copy: ChapterPictureCopies.Copy)? in
                self.copies[id].map { (libraryID: id, copy: $0) }
            }
            return try await FriendStepPictures.shared.lend(lent, work)
        }
        return tools
    }

    // MARK: Which photos are alike

    private static func look(_ name: String) -> FriendPhotoMatcher.Look {
        FriendPhotoMatcher.Look(hash: String(FilmHash.sha256Hex(Data(name.utf8)).prefix(16)), width: 4, height: 3)
    }

    /// The first stands there. The second was taken in the same second as
    /// another one, and looks different.
    private static func alike(_ photo: FriendPhotoMatcher.Own, among there: [FriendPhotoID]) -> FriendPhotoMatcher.Own {
        var photo = photo
        photo.look = look(photo.libraryID)
        let seconds: [String: String] = ["D0029": "20261129T101200", "D0031": "20261130T142000"]
        guard let second = seconds[photo.libraryID], let same = there.first(where: { $0.time == .taken(second) }) else { return photo }
        photo.time = same.time
        if photo.libraryID == "D0029" { photo.look = look(same.name) }
        return photo
    }

    // MARK: Copies

    private func prepare(_ ids: [String], _ progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] {
        copies = [:]
        for (index, id) in ids.enumerated() {
            if state == .slow, index == 1 { try await Task.sleep(for: .seconds(10)) }
            if state != .missing || index != 1, let file = FriendChaptersDemo.picture(index % 5 + 1) {
                let time = ChapterPictureTime(date: Date(timeIntervalSince1970: 1_795_950_000 + Double(index) * 3_600), isClockOnly: true)
                copies[id] = ChapterPictureCopies.copy(of: .init(content: .data(try Data(contentsOf: file)), takenAt: time))
            }
            progress(index + 1)
        }
        return copies.mapValues(\.jpeg.count)
    }
}
#endif
