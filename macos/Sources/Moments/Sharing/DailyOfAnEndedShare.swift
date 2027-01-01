// high-risk: deletion, sharing: what the other person posted for the two goes when this person left the share
import Foundation
import MomentsCore
import SwiftData

/// "Just us" in Daily after this person was a guest in somebody's share
/// (``SyncStateStore/loadShareHosts()``): what those `hosts` posted, replied and
/// liked goes from this device. What anybody else posted stays, this person's
/// own posts above all. Own replies under a post that goes, sent or not, and a reply
/// still being written are saved in the text file first (``WordsKeptOnLeaving``).
@MainActor
enum DailyOfAnEndedShare {
    /// Takes it out of `context` without saving. Returns the posts that go, for
    /// ``CircleSharingManager/removePreviews(ofPurged:in:from:)`` once the rows are gone.
    static func remove(of hosts: Set<String>, in context: ModelContext, keeping words: inout WordsKeptOnLeaving) throws -> Set<String> {
        guard !hosts.isEmpty else { return [] }
        func isTheirs(_ accountID: String) -> Bool {
            !accountID.isEmpty && !AuthorNames.isLocal(accountID) && hosts.contains(SharingController.accountMark(of: accountID))
        }
        let couple: String = SyncModelCoding.coupleCircleID
        let posts: [DailyMoment] = try Self.posts(in: context)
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

    private static func posts(in context: ModelContext) throws -> [DailyMoment] {
        let couple: String = SyncModelCoding.coupleCircleID
        return try context.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.circleID == couple || $0.circleID == "" }))
    }

    private static func draft(under postID: String, in context: ModelContext) throws -> String? {
        let key: String = DailyReplyDraftKeeper.key(momentID: postID)
        let saved: LocalDecision? = try context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == key })).first
        return saved.flatMap { LibraryDecisions.decode($0.value) as? String }
    }

    /// The same on its own, for a share that was over before the app did this
    /// or a library restored since. Nothing goes unless the words are in their file.
    static func removeLeftBehind(
        by hosts: Set<String>, in container: ModelContainer, previews: SharedPreviewFiles? = SharedPreviewFiles.standard, keptWordsFolder: URL? = nil
    ) throws {
        if container.mainContext.hasChanges { try container.mainContext.save() }
        let context = ModelContext(container)
        var words = WordsKeptOnLeaving(photos: [], trips: [], names: PrivateChapterNameLedger())
        let gone: Set<String> = try remove(of: hosts, in: context, keeping: &words)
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

    /// For a library from before the hosts were written down: everybody else in
    /// "Just us", if the account with this folder was in somebody's share and
    /// never made one. Otherwise it can't be told whose share it was: nobody.
    static func formerHosts(in container: ModelContainer, accountFolder: URL) throws -> Set<String> {
        func has(_ role: SyncStateStore.Role) -> Bool {
            FileManager.default.fileExists(atPath: SyncStateStore.engineFolder(accountFolder: accountFolder, role: role).path)
        }
        guard has(.participant), !has(.owner) else { return [] }
        let context = ModelContext(container)
        let posts: [DailyMoment] = try Self.posts(in: context)
        let ids = Set(posts.map(\.id))
        var people = Set(posts.map(\.authorAccountID))
        people.formUnion(try context.fetch(FetchDescriptor<DailyReply>()).filter { ids.contains($0.dailyMomentID) }.map(\.authorAccountID))
        people.formUnion(try context.fetch(FetchDescriptor<DailyReaction>()).filter { ids.contains($0.dailyMomentID) }.map(\.accountID))
        return Set(people.filter { !$0.isEmpty && !AuthorNames.isLocal($0) }.map { SharingController.accountMark(of: $0) })
    }
}
