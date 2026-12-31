// high-risk: sharing: remembers what was asked of iCloud until it is certain what became of it
import Foundation

/// One thing asked of iCloud in a chapter shared with friends, that is not
/// finished. It names records and holds no words, pictures, titles, links or
/// contacts.
public struct FriendAction: Equatable, Sendable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        /// Adds something or changes one's own words.
        case post
        case takeOut, leave, remove, approve, stop
        /// Sets up a new chapter. `settled` means here that iCloud confirmed
        /// its zone.
        case create
        /// This device went in with a link that needed no new yes, so the
        /// person may have left before. Kept until they said what to do with
        /// their photos from then; it sends nothing.
        case enter
        /// Ends the stay from before, like `leave`, and begins a new one.
        case comeBack
    }

    public enum Phase: Equatable, Sendable, Codable {
        /// The request may have landed, or may still land.
        case unanswered
        /// It can't land any more; what is in the chapter was not read yet.
        case settled
        /// These exact records are still to be deleted.
        case clearing([String])
        /// They are gone. The last step, such as leaving the share, is not
        /// confirmed.
        case ending
    }

    /// The writer's record as it was before. Settling and repeating quote
    /// this version, never a newer one, and go on from what it said.
    public struct Writer: Equatable, Sendable, Codable {
        /// iCloud's part, without the record's contents.
        public let systemFields: Data
        private let stored: String

        public init(systemFields: Data, writing: FriendWriting) {
            self.systemFields = systemFields
            stored = writing.stored
        }

        public var writing: FriendWriting? {
            if case .known(let writing) = FriendWriting.read(stored) { return writing }
            return nil
        }
    }

    /// Where the person's own words for one of the records are in `MyWriting`.
    public struct Words: Equatable, Sendable, Codable {
        public var record: String
        public var entryID: String
        public var submissionID: String
        /// They replace words that stood there already.
        public var isEdit: Bool

        public init(record: String, entryID: String, submissionID: String, isEdit: Bool = false) {
            self.record = record
            self.entryID = entryID
            self.submissionID = submissionID
            self.isEdit = isEdit
        }
    }

    public let id: String
    public let kind: Kind
    public let zoneName: String
    public let zoneOwnerName: String
    public let isInPrivateDatabase: Bool
    /// The account whose stay it is about, and that stay.
    public let person: String
    public let period: String?
    /// The names of the records it adds or changes.
    public let records: [String]
    public let writer: Writer?
    /// The mark of the writer's record that the request writes. Found in the
    /// chapter, it proves that the request landed.
    public let mark: String?
    public let words: [Words]
    /// The version of the share that an approval quotes. While the share is
    /// still that one, the approval can land.
    public let shareVersion: String?
    public internal(set) var phase: Phase

    public init(
        _ kind: Kind, in zone: FriendChapterZone, person: String, period: String? = nil, records: [String] = [],
        writer: Writer? = nil, mark: String? = nil, words: [Words] = [], clearing: [String]? = nil,
        shareVersion: String? = nil
    ) {
        id = FriendRecordName.newRandom()
        self.kind = kind
        zoneName = zone.zoneName
        zoneOwnerName = zone.zoneOwnerName
        isInPrivateDatabase = zone.database == .privateDatabase
        self.person = person
        self.period = period
        self.records = records
        self.writer = writer
        self.mark = mark
        self.words = words
        self.shareVersion = shareVersion
        phase = clearing.map(Phase.clearing) ?? .unanswered
    }

    public var zone: FriendChapterZone? {
        FriendChapterZone(
            zoneName: zoneName, zoneOwnerName: zoneOwnerName, database: isInPrivateDatabase ? .privateDatabase : .sharedDatabase
        )
    }

    /// Whether `next` may follow. The records to delete are fixed once and
    /// only get fewer.
    func mayBecome(_ next: Phase) -> Bool {
        switch (phase, next) {
        case (.unanswered, .settled): kind == .post || kind == .approve || kind == .create
        case (.unanswered, .clearing): kind == .leave || kind == .remove || kind == .comeBack
        case (.clearing(let old), .clearing(let new)): Set(new).isSubset(of: old)
        case (.clearing([]), .ending): kind == .leave || kind == .remove || kind == .comeBack
        default: false
        }
    }

    /// A take-out starts with its targets, everything else with a request.
    /// What changes a writer's record needs the old one, or nobody could
    /// settle it after a crash.
    var mayBegin: Bool {
        if [.post, .leave, .remove, .comeBack].contains(kind), writer == nil { return false }
        return switch phase {
        case .clearing(let targets): kind == .takeOut && !targets.isEmpty
        case .unanswered: kind != .takeOut
        default: false
        }
    }

    var mayEnd: Bool {
        if case .clearing(let left) = phase { return left.isEmpty && kind == .takeOut }
        return true
    }

    /// Whether this one must be finished before `new` begins.
    func blocks(_ new: FriendAction) -> Bool {
        guard zoneName == new.zoneName, zoneOwnerName == new.zoneOwnerName else { return false }
        if kind == .stop { return new.kind != .takeOut }
        if kind == .create { return new.kind != .stop }
        guard person == new.person, period == new.period else { return false }
        switch new.kind {
        case .post: return [.post, .leave, .remove, .comeBack].contains(kind)
        case .takeOut: return false
        default: return kind == new.kind
        }
    }
}

/// What this device asked of iCloud in chapters with friends and doesn't know
/// the end of, for one account. An action is written here before anything is
/// sent; do not send when that throws. After a crash, a lock or a lost answer
/// it is still here, to be settled. It isn't a queue: nothing in it is ever
/// sent again by itself.
///
/// Its folder stays out of backups, because on another device or a month
/// later it would be wrong. `close` it when the account changes.
@MainActor
public final class FriendJournal {
    public enum Trouble: Error, Equatable, Sendable {
        /// The account changed. What is unfinished stays for its return.
        case closed
        /// Something else in this chapter must be finished first.
        case busy
        /// The action is another one now, or over: this result is old.
        case changed
        case wrongPhase
        case disk(MyWriting.Trouble)
    }

    public struct Contents: Equatable, Sendable {
        public var actions: [FriendAction]
        /// Files that can't be understood, damaged or from a newer app. Say
        /// that the end of something is not known; never delete them.
        public var unreadable: Int
    }

    private struct Stored: Codable {
        var version: Int
        var action: FriendAction
    }

    public private(set) var isOpen = true
    private let folder: URL
    private let disk: MyWritingDisk
    private let prepare: @Sendable (URL) throws -> Void

    public static func root(besideLibrary library: URL) -> URL {
        library.deletingLastPathComponent()
            .appendingPathComponent(library.lastPathComponent + " Friend Actions", isDirectory: true)
    }

    public init(
        root: URL, accountID: String, disk: MyWritingDisk = .live,
        prepare: @escaping @Sendable (URL) throws -> Void = FriendJournal.keepOutOfBackups
    ) {
        folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        self.disk = disk
        self.prepare = prepare
    }

    public func close() { isOpen = false }

    public func contents() throws -> Contents {
        guard isOpen else { throw Trouble.closed }
        return try attempt {
            var found = Contents(actions: [], unreadable: 0)
            for file in try disk.list(folder) where file.pathExtension == "json" {
                do {
                    if let action = Self.action(try disk.read(file), in: file) {
                        found.actions.append(action)
                    } else {
                        found.unreadable += 1
                    }
                } catch where MyWriting.trouble(error) != .locked {
                    found.unreadable += 1
                }
            }
            found.actions.sort { $0.id < $1.id }
            return found
        }
    }

    /// Writes the action down. Send only after this returned.
    /// - Parameter old: notes that this one makes needless. They go once it
    ///   is written, not before.
    public func begin(_ action: FriendAction, insteadOf old: [FriendAction] = []) throws {
        guard action.mayBegin else { throw Trouble.wrongPhase }
        guard !(try contents().actions.contains { $0.blocks(action) && !old.contains($0) }) else { throw Trouble.busy }
        let file = file(action.id)
        try attempt {
            // Going on with a stored action is `advance`.
            guard try disk.readIfThere(file) == nil else { throw Trouble.busy }
            try prepare(folder)
            do { try save(action) } catch {
                // Nothing was sent, so nothing is unfinished.
                try? disk.remove(file)
                throw error
            }
            for action in old { try? disk.remove(self.file(action.id)) }
        }
    }

    /// Notes how far it got, before the next step is sent.
    @discardableResult
    public func advance(_ action: FriendAction, to phase: FriendAction.Phase) throws -> FriendAction {
        try check(action)
        guard action.mayBecome(phase) else { throw Trouble.wrongPhase }
        var next = action
        next.phase = phase
        try attempt { try save(next) }
        return next
    }

    /// It is certain what became of it: done, or refused for good.
    public func end(_ action: FriendAction) throws {
        try check(action)
        guard action.mayEnd else { throw Trouble.wrongPhase }
        try attempt { try disk.remove(file(action.id)) }
    }

    /// The chapter can't be reached any more, so nobody will find out: say
    /// exactly that, never that it is done.
    public func giveUp(_ action: FriendAction) throws {
        try check(action)
        try attempt { try disk.remove(file(action.id)) }
    }

    /// Waits for `work` as part of `action`. Its result, or its error, comes
    /// back only if the same account is still open and the action is still as
    /// it was; otherwise it is dropped, and the action stays unfinished.
    public func waiting<Value: Sendable>(for action: FriendAction, _ work: @MainActor () async throws -> Value) async throws -> Value {
        try check(action)
        let result: Result<Value, any Error>
        do { result = .success(try await work()) } catch { result = .failure(error) }
        try check(action)
        return try result.get()
    }

    // MARK: What wasn't added

    /// Photos of a post, and words brought from the library, that aren't in the
    /// chapter. Kept from the moment that is certain until somebody was told.
    public struct NotAdded: Equatable, Sendable, Codable {
        public let zoneName: String
        public let zoneOwnerName: String
        public let photos: [String]
        /// The records the words would have had; nil where there were none.
        public var texts: [String]?
        /// They surely never were there.
        public let wasNever: Bool

        var names: [String] { photos + (texts ?? []) }
    }

    /// Before `end`: if this throws, `action` must stay.
    /// - Parameter texts: the records of brought words. What was typed in the
    ///   chapter has a row of its own there.
    func noteNotAdded(_ action: FriendAction, texts: [String], wasNever: Bool) throws {
        let photos = action.photoNames
        guard action.kind == .post, !photos.isEmpty || !texts.isEmpty else { return }
        try check(action)
        let note = NotAdded(
            zoneName: action.zoneName, zoneOwnerName: action.zoneOwnerName, photos: photos, texts: texts.isEmpty ? nil : texts, wasNever: wasNever
        )
        try attempt { try disk.write(JSONEncoder().encode(note), notAddedFile(action.id)) }
    }

    func notAdded(in zone: FriendChapterZone) throws -> [NotAdded] { try notAddedFiles(in: zone).map(\.note) }

    /// The person was told about these photos and words.
    func forgetNotAdded(_ names: Set<String>, in zone: FriendChapterZone) {
        for (file, note) in (try? notAddedFiles(in: zone)) ?? [] where !names.isDisjoint(with: note.names) { try? disk.remove(file) }
    }

    /// The chapters with something the person wasn't told yet.
    /// By the names of their zones.
    public func chaptersWithNotAdded() -> Set<String> { Set(((try? notAddedFiles()) ?? []).map(\.note.zoneName)) }

    /// This person is surely not in these chapters any more. The names say
    /// when photos were taken, and nobody could be told any more.
    public func forgetNotAdded(inChapters zoneNames: Set<String>) {
        for (file, note) in (try? notAddedFiles()) ?? [] where zoneNames.contains(note.zoneName) { try? disk.remove(file) }
    }

    private func notAddedFiles(in zone: FriendChapterZone? = nil) throws -> [(file: URL, note: NotAdded)] {
        guard isOpen else { throw Trouble.closed }
        return try attempt {
            try disk.list(folder).filter { $0.pathExtension == Self.notAdded }.compactMap { file in
                guard let note = try? JSONDecoder().decode(NotAdded.self, from: disk.read(file)),
                      zone.map({ $0.zoneName == note.zoneName && $0.zoneOwnerName == note.zoneOwnerName }) ?? true else { return nil }
                return (file, note)
            }
        }
    }

    private static let notAdded = "not-added"

    private func notAddedFile(_ id: String) -> URL { folder.appendingPathComponent("\(id).\(Self.notAdded)", isDirectory: false) }

    // MARK: Files

    private func check(_ action: FriendAction) throws {
        guard isOpen else { throw Trouble.closed }
        let file = file(action.id)
        let stored = try attempt { try disk.readIfThere(file) }
        guard let stored, Self.action(stored, in: file) == action else { throw Trouble.changed }
    }

    private func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".json", isDirectory: false) }

    private func save(_ action: FriendAction) throws {
        try disk.write(JSONEncoder().encode(Stored(version: 1, action: action)), file(action.id))
    }

    private static func action(_ data: Data, in file: URL) -> FriendAction? {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.version == 1,
              stored.action.id == file.deletingPathExtension().lastPathComponent, stored.action.zone != nil,
              stored.action.writer.map({ $0.writing != nil }) ?? true else { return nil }
        return stored.action
    }

    private func attempt<Value>(_ body: () throws -> Value) throws -> Value {
        do { return try body() } catch let trouble as Trouble { throw trouble } catch {
            throw Trouble.disk(error as? MyWriting.Trouble ?? MyWriting.trouble(error))
        }
    }

    public nonisolated static func keepOutOfBackups(_ folder: URL) throws {
        TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "FriendJournal")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #endif
    }
}
