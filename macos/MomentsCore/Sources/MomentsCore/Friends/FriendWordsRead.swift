// high-risk: sharing: whether words from the library are as iCloud has them before friends may get them
import Foundation

/// A read, made for one question, of every zone that can hold the words this
/// person might bring into a chapter with friends. What is not proved here is
/// not offered.
public struct FriendWordsRead: Equatable, Sendable {
    /// What iCloud said when it was asked for one record by name.
    public enum Answer: Equatable, Sendable {
        case same, changed, gone, unread
    }

    public struct Zone: Equatable, Sendable {
        /// The person's own zone, not the one shared with the partner.
        public var isOwn: Bool
        /// Read to its end, and nothing in it is new to this device or missed.
        public var isComplete: Bool
        /// Records this device knows from this zone.
        public var records: [SyncRecordKey: Answer]
        /// The words as this zone last had them.
        public var texts: [SyncRecordKey: String]
        public var waitingSaves: Set<SyncRecordKey>
        public var waitingDeletes: Set<SyncRecordKey>

        public init(
            isOwn: Bool, isComplete: Bool, records: [SyncRecordKey: Answer] = [:], texts: [SyncRecordKey: String] = [:],
            waitingSaves: Set<SyncRecordKey> = [], waitingDeletes: Set<SyncRecordKey> = []
        ) {
            self.isOwn = isOwn
            self.isComplete = isComplete
            self.records = records
            self.texts = texts
            self.waitingSaves = waitingSaves
            self.waitingDeletes = waitingDeletes
        }
    }

    private let zones: [Zone]
    private let isSharing: Bool

    /// `isSharing`: there is a zone shared with the partner, so it has to be
    /// among them.
    public init(zones: [Zone], isSharing: Bool) {
        self.zones = zones
        self.isSharing = isSharing
    }

    /// Without one complete read of all, nobody can tell what is missing. A
    /// person whose own zone isn't in use here has other devices nobody asked.
    public var isComplete: Bool {
        zones.contains(where: \.isOwn) && (!isSharing || zones.contains { !$0.isOwn }) && zones.allSatisfy(\.isComplete)
    }

    /// The state of a text that rests on other records, such as its photo or
    /// the note it came from. Of those only a deletion or an unknown change
    /// counts; that this device still has something to send about them doesn't.
    /// `text`: as the library has it now. It must be what iCloud has, or it was
    /// typed since: the sync may not have noticed yet, or waits for the end of
    /// the sentence.
    public func state(of key: SyncRecordKey, text: String, on others: [SyncRecordKey] = []) -> FriendChapterWords.State {
        guard isComplete else { return .unread }
        let own = state(key, text)
        guard own == .clear else { return own }
        return others.lazy.map(basis).first { $0 != .clear } ?? .clear
    }

    /// The state of something a text rests on.
    public func basis(_ key: SyncRecordKey) -> FriendChapterWords.State {
        guard isComplete else { return .unread }
        return settled(key) ?? .clear
    }

    private func state(_ key: SyncRecordKey, _ text: String) -> FriendChapterWords.State {
        if let state = settled(key) { return state }
        // Never confirmed by iCloud, or changed here since: another device
        // may still say something else about it.
        let holding = zones.filter { $0.records[key] == .same }
        guard !holding.isEmpty, holding.allSatisfy({ $0.texts[key]?.utf8.elementsEqual(text.utf8) == true }),
              !zones.contains(where: { $0.waitingSaves.contains(key) }) else { return .unresolved }
        return .clear
    }

    private func settled(_ key: SyncRecordKey) -> FriendChapterWords.State? {
        let answers = zones.compactMap { $0.records[key] }
        if answers.contains(.gone) || zones.contains(where: { $0.waitingDeletes.contains(key) }) { return .pendingDeletion }
        if answers.contains(.unread) { return .unread }
        return answers.contains(.changed) ? .unresolved : nil
    }
}

extension SyncCoordinator {
    /// This zone's part, from what iCloud said about the records in `keys` that
    /// this device knows from here.
    public func friendWordsZone(
        _ keys: Set<SyncRecordKey>, answers: [SyncRecordKey: FriendWordsRead.Answer], isComplete: Bool
    ) -> FriendWordsRead.Zone {
        var records = answers
        // Deleted here on another device, while the zone shared with the
        // partner still has it: the library keeps it, but it was deleted.
        if space == .own {
            for key in keys where !state.hasBase(for: key) && (hasDropped(key) || keptWords.contains(key)) { records[key] = .gone }
        }
        var texts: [SyncRecordKey: String] = [:]
        for key in answers.keys { texts[key] = state.base(for: key)?.string("text") }
        return FriendWordsRead.Zone(
            isOwn: space == .own, isComplete: isComplete, records: records, texts: texts,
            waitingSaves: Set(pending.keys(for: .save)), waitingDeletes: Set(pending.keys(for: .delete))
        )
    }
}

/// Whether the words in this library were all written with the iCloud account
/// that is signed in now. "Own" in the library means "written on this device's
/// library", whoever was signed in.
public enum LibraryAccounts {
    /// The person's own answer, for exactly the accounts and the restore it
    /// was given for. Beside the account folders, so no backup carries it.
    private struct Answer: Codable, Equatable {
        var account: String
        var others: [String]
        var restoredAt: Date?
        var isMine: Bool
    }

    private static func file(_ root: URL) -> URL { root.appendingPathComponent("own-words-answer.json") }

    /// `root` holds one folder for each account this library was ever used
    /// with (``SyncStateStore/accountFolder(root:accountID:)``). An account
    /// used before the app kept such folders can't be seen.
    public static func history(root: URL, accountID: String, restoredAt: Date?) -> FriendChapterWords.AccountHistory {
        guard let situation = situation(root, accountID, restoredAt) else { return .unknown }
        if let data = try? Data(contentsOf: file(root)), let answer = try? JSONDecoder().decode(Answer.self, from: data) {
            for isMine in [true, false] where answer == situation(isMine) { return isMine ? .yes : .no }
        }
        let folders = situation(true)
        if !folders.others.isEmpty { return .no }
        return restoredAt == nil ? .yes : .unknown
    }

    /// Why only the person can say who wrote the words here.
    public enum Doubt: Equatable, Sendable {
        /// Somebody else may have written here, with an account of their own.
        case otherAccount
        /// The library came from a backup, which doesn't say who wrote what.
        case backup
    }

    /// Whether to ask who wrote the words here. Nil if there is no doubt, if
    /// they answered for exactly this, or if it can't be told now: then the
    /// words stay out (``history(root:accountID:restoredAt:)``).
    public static func mustAsk(root: URL, accountID: String, restoredAt: Date?) -> Doubt? {
        guard let situation = situation(root, accountID, restoredAt) else { return nil }
        let doubt: Doubt? = !situation(true).others.isEmpty ? .otherAccount : restoredAt == nil ? nil : .backup
        guard doubt != nil, let data = try? Data(contentsOf: file(root)),
              let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return doubt }
        return answer == situation(true) || answer == situation(false) ? nil : doubt
    }

    /// What the person said about it, asked once with nothing chosen before.
    public static func keepAnswer(_ isMine: Bool, root: URL, accountID: String, restoredAt: Date?) throws {
        guard let situation = situation(root, accountID, restoredAt) else { throw CocoaError(.fileReadUnknown) }
        try JSONEncoder().encode(situation(isMine)).write(to: file(root), options: .atomic)
    }

    /// Nil when the folders can't be read or this account's isn't among them.
    private static func situation(_ root: URL, _ accountID: String, _ restoredAt: Date?) -> ((Bool) -> Answer)? {
        TestDataIsolationGuard.assertSafeFileURL(root, purpose: "LibraryAccounts")
        guard !accountID.isEmpty, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        let account = SyncStateStore.accountFolder(root: root, accountID: accountID).lastPathComponent
        let folders = names.filter { $0.hasPrefix("account-") }.sorted()
        guard folders.contains(account) else { return nil }
        return { Answer(account: account, others: folders.filter { $0 != account }, restoredAt: restoredAt, isMine: $0) }
    }
}
