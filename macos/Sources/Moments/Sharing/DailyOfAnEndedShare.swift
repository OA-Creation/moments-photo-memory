// high-risk: deletion, sharing: what the other person posted for the two goes when this person left the share
import Foundation
import MomentsCore
import SwiftData

/// "Just us" in Daily after this person left the other one's share: what the
/// other person posted, replied and liked goes from this device. This person's
/// own posts stay. Own replies under a post that goes, sent or not, and a reply
/// still being written are saved in the text file first (``WordsKeptOnLeaving``).
enum DailyOfAnEndedShare {
    /// Takes it out of `context` without saving. Returns the posts that go, for
    /// ``removePictures(of:in:from:)`` once the rows are gone.
    static func remove(in context: ModelContext, keeping words: inout WordsKeptOnLeaving) throws -> Set<String> {
        let couple: String = SyncModelCoding.coupleCircleID
        let posts: [DailyMoment] = try context.fetch(FetchDescriptor<DailyMoment>(
            predicate: #Predicate { $0.circleID == couple || $0.circleID == "" }
        ))
        guard !posts.isEmpty else { return [] }
        let allIDs = Set(posts.map(\.id))
        let gone: [DailyMoment] = posts.filter { isTheirs($0.authorAccountID) }
        let goneIDs = Set(gone.map(\.id))
        let replies: [DailyReply] = try context.fetch(FetchDescriptor<DailyReply>()).filter { allIDs.contains($0.dailyMomentID) }
        let repliesByPost: [String: [DailyReply]] = Dictionary(grouping: replies, by: \.dailyMomentID)
        let title = String(localized: "Just us", table: "Recent")
        for post in gone {
            words.add(
                post, replies: repliesByPost[post.id] ?? [], draft: try draft(under: post.id, in: context),
                circleID: couple, circleName: title
            )
        }
        var goneReplies = Set<String>()
        for reply in replies where goneIDs.contains(reply.dailyMomentID) || isTheirs(reply.authorAccountID) {
            goneReplies.insert(reply.id)
            context.delete(reply)
        }
        for reply in replies where !goneReplies.contains(reply.id) && reply.parentReplyID.map(goneReplies.contains) == true {
            reply.parentReplyID = nil
        }
        for reaction in try context.fetch(FetchDescriptor<DailyReaction>())
        where goneIDs.contains(reaction.dailyMomentID)
            || (allIDs.contains(reaction.dailyMomentID) && isTheirs(reaction.accountID)) {
            context.delete(reaction)
        }
        for post in gone { context.delete(post) }
        return goneIDs
    }

    /// Without an author it may be this person's own, and stays.
    private static func isTheirs(_ accountID: String) -> Bool {
        !accountID.isEmpty && !AuthorNames.isLocal(accountID)
    }

    private static func draft(under postID: String, in context: ModelContext) throws -> String? {
        let key: String = DailyReplyDraftKeeper.key(momentID: postID)
        let saved: LocalDecision? = try context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == key })).first
        return saved.flatMap { LibraryDecisions.decode($0.value) as? String }
    }

    /// A share that was left before the app did this. Nothing goes unless the
    /// words are in their file.
    static func removeLeftBehind(
        in container: ModelContainer, previews: SharedPreviewFiles? = SharedPreviewFiles.standard, keptWordsFolder: URL? = nil
    ) throws {
        if container.mainContext.hasChanges { try container.mainContext.save() }
        let context = ModelContext(container)
        var words = WordsKeptOnLeaving(photos: [], trips: [], names: PrivateChapterNameLedger())
        let gone: Set<String> = try remove(in: context, keeping: &words)
        guard context.hasChanges else { return }
        let file: URL? = try words.save(in: keptWordsFolder ?? WordsKeptOnLeaving.folder(for: container))
        do {
            try context.save()
        } catch {
            // The words are all still in the library; the next try writes them anew.
            if let file { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        CircleSharingManager.removePreviews(ofPurged: gone, in: container, from: previews)
    }

    /// Whether the account with this folder was in somebody's share and never
    /// made one: only who left lets go of the other person's posts, and who
    /// shared their own library keeps them.
    static func onlyEverJoined(accountFolder: URL) -> Bool {
        func has(_ role: SyncStateStore.Role) -> Bool {
            FileManager.default.fileExists(atPath: SyncStateStore.engineFolder(accountFolder: accountFolder, role: role).path)
        }
        return has(.participant) && !has(.owner)
    }
}
