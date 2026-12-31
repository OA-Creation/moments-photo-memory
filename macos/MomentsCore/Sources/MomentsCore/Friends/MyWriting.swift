// high-risk: sharing: a person's own words for chapters with friends, the only copy once a chapter is gone
import Foundation
import Observation

/// What one person wrote for chapters with friends, on this device: the draft
/// they are typing, and the exact words of everything they chose to add.
///
/// - Only what the person typed or chose to publish goes in, never what others
///   have in a chapter: no words of theirs, no names or chapter titles.
/// - One file per piece of writing, each replaced whole. A damaged file takes
///   no other with it and is never overwritten or deleted.
/// - One folder per iCloud account, beside the library folder and not in it:
///   the iPhone keeps its library out of the device's backup, and these words
///   belong in it. On the iPhone the files can't be opened while it is locked.
///
/// It is the only owner of what is being typed: a field reports every letter
/// with `type`, and from then on the words are here, whatever becomes of the
/// field, its page or its window. Only this decides when they go to the disk,
/// and tries again for as long as the app runs if the disk refuses.
///
/// Open it only for an account that iCloud confirmed, or offline for the one
/// it confirmed last, and `close` it on sign-out.
@MainActor
public final class MyWriting {
    /// Where a text belongs. Both IDs are the shared chapter's own random ones.
    public struct Place: Equatable, Sendable, Codable {
        public var chapterID: String
        /// The shared photo the words are under; nil for the chapter itself.
        public var photoID: String?

        public init(chapterID: String, photoID: String? = nil) {
            self.chapterID = chapterID
            self.photoID = photoID
        }
    }

    /// Words still being written, only here.
    public struct Draft: Equatable, Sendable, Codable {
        public var text: String
        public var place: Place
        public var writtenAt: Date
        /// For a change of words that stand in the chapter: their record, and
        /// what they said when the person began.
        public var record: String?
        public var replacing: String?
        /// Typed in the same field after this submission had gone out. What
        /// they are to replace depends on what became of that one.
        public var follows: String?

        /// The words themselves are as they stand in the chapter.
        var changesNothing: Bool { record != nil && text == replacing }
    }

    /// Words the person chose to add, exactly as they were then.
    public struct Submission: Equatable, Sendable, Codable, Identifiable {
        public enum Outcome: String, Sendable, Codable {
            case notKnown, added, notAdded
        }

        public var id: String
        public var text: String
        public var place: Place
        public var writtenAt: Date
        public var outcome: Outcome
        /// The record in the chapter that they were sent as.
        public var record: String?
        /// What stood in that record, if they were to replace it.
        public var replacing: String?
        /// From the library, with a step that says itself what became of it.
        public var isBrought: Bool?
        /// They aren't in the chapter, and the person left it at that.
        public var isSetAside: Bool?
    }

    public struct Entry: Equatable, Sendable, Codable, Identifiable {
        public let id: String
        public internal(set) var draft: Draft?
        /// Oldest first: the first version and every later change of it.
        public internal(set) var submissions: [Submission] = []

        public var changedAt: Date {
            max(draft?.writtenAt ?? .distantPast, submissions.last?.writtenAt ?? .distantPast)
        }

        /// The draft with what it is to replace by now: once the words it
        /// follows are in the chapter, it is a change of those.
        var openDraft: Draft? {
            guard var draft else { return nil }
            if let id = draft.follows, let sent = submissions.first(where: { $0.id == id }), sent.outcome == .added, let record = sent.record {
                draft.record = record
                draft.replacing = sent.text
            }
            return draft
        }

        /// Chosen to be added, not known to be there, and the person hasn't
        /// decided about it.
        var isOpenEnd: Bool {
            submissions.last.map { $0.outcome != .added && $0.isBrought != true && $0.isSetAside != true } ?? false
        }
    }

    public struct Contents: Equatable, Sendable {
        /// Last written first.
        public var entries: [Entry]
        /// Files that are there and can't be understood. Say so: these are
        /// words too.
        public var damagedFiles: Int
    }

    public enum Trouble: Error, Equatable, Sendable {
        /// The account signed out; its words stay on the disk.
        case closed
        /// The iPhone is locked, or the system refuses the file for now.
        /// Nothing is lost; try again once it is unlocked.
        case locked
        case diskFull
        /// This piece of writing isn't there, or its file is damaged.
        case notReadable
        /// There are no words in it.
        case blank
        /// An ID of a submission is used once, for one text and one attempt.
        case submissionIDTaken
        case other
    }

    public private(set) var isOpen = true
    private let folder: URL
    private let disk: MyWritingDisk
    private let memory: MyWritingMemory
    private var saving: Task<Void, Never>?
    /// The disk refused, so the next try isn't soon.
    private var isWaitingLong = false

    /// The folder for every account, beside `library` and named after it, so a
    /// test build's words stay apart from the app's own.
    public static func root(besideLibrary library: URL) -> URL {
        library.deletingLastPathComponent()
            .appendingPathComponent(library.lastPathComponent + " My Writing", isDirectory: true)
    }

    public init(root: URL, accountID: String, disk: MyWritingDisk = .live, memory: MyWritingMemory = .shared) {
        folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        self.disk = disk
        self.memory = memory
    }

    /// On sign-out. Nothing can be read, added or exported here any more, and
    /// nothing is deleted. A draft that is saved late still goes into the
    /// folder of the account that wrote it, never the next one's.
    public func close() { isOpen = false }

    /// Everything there is, also what the disk doesn't have yet. Throws rather than return a part when the disk
    /// refuses: words that can't be read now are not gone.
    public func contents() throws -> Contents {
        guard isOpen else { throw Trouble.closed }
        return try Self.attempt {
            var found = Contents(entries: [], damagedFiles: 0)
            var typed = memory.typed.filter { isHere($0.key) }
            for file in try disk.list(folder) {
                switch file.pathExtension {
                case "json":
                    if var entry = try readable(file) {
                        if let words = typed.removeValue(forKey: self.file(entry.id)) { entry.draft = words }
                        found.entries.append(entry)
                    } else {
                        found.damagedFiles += 1
                    }
                case "damaged": found.damagedFiles += 1
                default: continue
                }
            }
            for (file, words) in typed {
                found.entries.append(Entry(id: file.deletingPathExtension().lastPathComponent, draft: words))
            }
            found.entries.sort { ($0.changedAt, $0.id) > ($1.changedAt, $1.id) }
            return found
        }
    }

    /// Also one that can't be understood.
    func hasFile(_ id: String) -> Bool { (try? disk.readIfThere(file(id)).map { _ in true } ?? false) ?? true }

    // MARK: What is being typed

    /// A field now writes this piece. Whichever wrote it before may still
    /// report a late word, but no longer into this piece.
    func take(_ id: String, for field: any MyWritingField) { memory.fields[file(id)] = .init(field: field) }

    func show(on page: any MyWritingPage) {
        memory.pages.removeAll { $0.page == nil }
        memory.pages.append(.init(page: page))
    }

    /// Two windows may show the same chapter.
    func tellOtherPages(than page: any MyWritingPage) {
        for other in memory.pages where other.page !== page { other.page?.wordsChanged() }
    }

    func tellPages() { for each in memory.pages { each.page?.wordsChanged() } }

    func tellPages(gone names: Set<String>) { for each in memory.pages { each.page?.wentFromChapter(names) } }

    /// Nil if the page that asked is gone.
    func deletion(in chapterID: String) -> MyWritingDeletion? {
        memory.deletions[folder.appendingPathComponent(chapterID)].flatMap { $0.trouble != nil && $0.page == nil ? nil : $0 }
    }

    func setDeletion(_ deletion: MyWritingDeletion?, in chapterID: String) {
        memory.deletions[folder.appendingPathComponent(chapterID)] = deletion
    }

    func isWritten(_ id: String, by field: any MyWritingField) -> Bool { memory.fields[file(id)]?.field === field }

    /// In a field of any page: no other may open it, or the same words could
    /// be added from both.
    func isInUse(_ id: String) -> Bool { memory.fields[file(id)]?.field?.isInUse == true }

    /// The words of a field after each change: safe from here on, and on the
    /// disk within 0.4 s, however long the person goes on typing. Blank text
    /// changes nothing: letting words go is `letGo`, a choice of theirs.
    /// - Returns: the piece they are in: a new one if another field writes
    ///   `id` by now.
    func type(
        _ text: String, id: String, by field: any MyWritingField, place: Place, record: String?, replacing: String?, follows: String?
    ) -> String {
        guard !Self.isBlank(text) else { return id }
        var id = id
        var draft = Draft(text: text, place: place, writtenAt: Date(), record: record, replacing: replacing, follows: follows)
        if !isWritten(id, by: field) {
            if var old = try? contents().entries.first(where: { $0.id == id }) {
                old.draft = draft
                draft = old.openDraft ?? draft
                draft.follows = nil
            }
            id = UUID().uuidString
            take(id, for: field)
        }
        memory.typed[file(id)] = draft
        if saving == nil || isWaitingLong { save(in: .milliseconds(400), isLong: false) }
        return id
    }

    /// Everything typed goes to the disk now. What it refuses stays in memory
    /// and is tried again.
    public func save() {
        saving?.cancel()
        saving = nil
        for file in memory.typed.keys where isHere(file) {
            try? change(file.deletingPathExtension().lastPathComponent, orStart: true) { _ in }
        }
        if memory.typed.keys.contains(where: isHere) { save(in: .seconds(5), isLong: true) }
    }

    /// The disk refused the newest words of this piece: they are in memory.
    func isRefused(_ id: String) -> Bool { memory.refused.contains(file(id)) }

    /// Holds on to `self`: the words outlive every page, and a sign-out.
    private func save(in pause: Duration, isLong: Bool) {
        saving?.cancel()
        isWaitingLong = isLong
        saving = Task {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            save()
        }
    }

    /// The person emptied the field, or put the words back as they were. Once
    /// tried, they stay under what the person wrote.
    func letGo(_ id: String) throws {
        if try contents().entries.first(where: { $0.id == id })?.isOpenEnd == true {
            try keepUnsent(id: id, isSetAside: true)
        } else {
            try discardDraft(id: id)
        }
    }

    /// Puts a draft on the disk at once, without a field: for tests.
    public func keepDraft(
        _ text: String, id: String, place: Place, record: String? = nil, replacing: String? = nil, now: Date = Date()
    ) throws {
        guard !Self.isBlank(text) else { return }
        try change(id, orStart: true) { entry in
            let draft = Draft(text: text, place: place, writtenAt: entry.draft?.writtenAt ?? now, record: record, replacing: replacing)
            guard entry.draft != draft else { return }
            entry.draft = Draft(text: text, place: place, writtenAt: now, record: record, replacing: replacing)
        }
    }

    /// The person let the unsent words go. What they added before stays.
    public func discardDraft(id: String) throws {
        try change(id, orStart: false) { $0.draft = nil }
    }

    /// The person's yes to letting go of exactly these words of this piece for
    /// good: the draft, if that is what it says by now, and every try to add
    /// them that isn't known to have worked. What was added stays, and so does
    /// any other wording. Nothing happens to words that a field is open for.
    public func discard(_ text: String, id: String) throws {
        guard isOpen else { throw Trouble.closed }
        guard !isInUse(id) else { return }
        try change(id, orStart: false) { entry in
            let (draft, last) = (entry.draft, entry.submissions.last)
            if draft?.text == text { entry.draft = nil }
            entry.submissions.removeAll { $0.text == text && $0.outcome != .added }
            // An older wording must not ask to be added again instead.
            guard entry.draft != draft || entry.submissions.last != last, let older = entry.submissions.indices.last,
                  entry.submissions[older].outcome != .added else { return }
            // Unless these came late, behind words that were on their way:
            // about those the person hasn't decided anything.
            guard draft?.text != text || draft?.follows != entry.submissions[older].id else { return }
            entry.submissions[older].isSetAside = true
        }
    }

    /// Whether there is anything to show, also if it can't be read right now.
    public var hasAnything: Bool {
        guard isOpen else { return false }
        guard !memory.typed.keys.contains(where: isHere) else { return true }
        return (try? disk.list(folder).contains { ["json", "damaged"].contains($0.pathExtension) }) ?? true
    }

    /// Unsent words the person wanted in the chapter, which are not in it: now
    /// they are no longer a draft. `isSetAside`: the person leaves it at that,
    /// and the words stay only here.
    /// - Parameter isThere: the chapter holds the very same words of theirs,
    ///   by another way.
    public func keepUnsent(id: String, isSetAside: Bool, isThere: Bool = false) throws {
        try change(id, orStart: false) { entry in
            if let draft = entry.openDraft {
                let last = entry.submissions.last
                let isSame = last?.outcome == .notAdded && last?.isSetAside != true && last?.text == draft.text
                    && last?.place == draft.place && last?.record == draft.record && last?.replacing == draft.replacing
                if !isSame {
                    entry.submissions.append(Submission(
                        id: FriendRecordName.newRandom(), text: draft.text, place: draft.place, writtenAt: draft.writtenAt,
                        outcome: .notAdded, record: draft.record, replacing: draft.replacing
                    ))
                }
                entry.draft = nil
            }
            guard isSetAside, let last = entry.submissions.indices.last, entry.submissions[last].outcome != .added else { return }
            entry.submissions[last].isSetAside = true
            if isThere { entry.submissions[last].outcome = .added }
        }
    }

    /// The person's own words as they stand in the chapter, before those are
    /// deleted there: they may have been written on another device. In a piece
    /// of its own, never in one that the person may be writing.
    public func keepCopy(_ text: String, place: Place, record: String, writtenAt: Date) throws {
        func isKept(_ entry: Entry) -> Bool {
            entry.submissions.contains { $0.record == record && $0.text == text && $0.outcome == .added }
        }
        guard !(try contents().entries.contains(where: isKept)) else { return }
        try change(Self.copyID(of: record), orStart: true) { entry in
            entry.submissions.append(Submission(
                id: FriendRecordName.newRandom(), text: text, place: place, writtenAt: writtenAt, outcome: .added, record: record
            ))
        }
    }

    /// Keeps the exact words before they are sent or replace earlier ones. Do
    /// not send when this throws. A draft with the same words is done; one
    /// with other words, typed meanwhile, stays. Calling again with the same ID
    /// is safe until the outcome is known; a new attempt after that is a new
    /// submission with an ID of its own.
    public func keepSubmission(
        _ text: String, submissionID: String, id: String, place: Place, record: String? = nil, replacing: String? = nil,
        isBrought: Bool = false, now: Date = Date()
    ) throws {
        guard isOpen else { throw Trouble.closed }
        guard !Self.isBlank(text) else { throw Trouble.blank }
        try change(id, orStart: true, alwaysWrite: true) { entry in
            if let same = entry.submissions.first(where: { $0.id == submissionID }) {
                guard same.text == text, same.place == place, same.outcome == .notKnown else { throw Trouble.submissionIDTaken }
            } else {
                entry.submissions.append(Submission(
                    id: submissionID, text: text, place: place, writtenAt: now, outcome: .notKnown, record: record,
                    replacing: replacing, isBrought: isBrought ? true : nil
                ))
            }
            if entry.draft?.text == text, entry.draft?.place == place { entry.draft = nil }
            if !isBrought { entry.draft?.follows = submissionID }
        }
    }

    /// Notes what became of a submission, once the app knows it for certain.
    /// The first answer stands; until then it says `notKnown`.
    public func settle(submissionID: String, id: String, wasAdded: Bool) throws {
        try change(id, orStart: false) { entry in
            guard let index = entry.submissions.firstIndex(where: { $0.id == submissionID }) else { throw Trouble.notReadable }
            guard entry.submissions[index].outcome == .notKnown else { return }
            entry.submissions[index].outcome = wasAdded ? .added : .notAdded
        }
    }

    /// The person's own words from these pieces of writing as plain text, the
    /// oldest first: every wording once, under its day. No chapter, photo or
    /// person is named. Throws when one of them can't be read.
    public func exportText(ids: Set<String>, day: (Date) -> String) throws -> String {
        let chosen = try contents().entries.filter { ids.contains($0.id) }
        guard chosen.count == ids.count else { throw Trouble.notReadable }
        var pieces: [(date: Date, text: String)] = []
        for entry in chosen {
            var written = entry.submissions.map { (date: $0.writtenAt, text: $0.text) }
            if let draft = entry.draft { written.append((date: draft.writtenAt, text: draft.text)) }
            var seen = Set<String>()
            pieces += written.filter { seen.insert($0.text).inserted }
        }
        return pieces.sorted { $0.date < $1.date }
            .map { "\(day($0.date))\n\($0.text)\n" }
            .joined(separator: "\n")
    }

    /// The same at each try. Names of records are random and used once.
    static func copyID(of record: String) -> String { FilmHash.sha256Hex(Data("copy|\(record)".utf8)) }

    // MARK: - Files

    private func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".json", isDirectory: false) }

    private func isHere(_ file: URL) -> Bool { file.deletingLastPathComponent() == folder }

    /// The entry in a file; nil when the file is damaged. One bad file must
    /// not hide the others, but a locked phone hides them all.
    private func readable(_ file: URL) throws -> Entry? {
        do {
            return Self.entry(try disk.read(file), in: file)
        } catch {
            guard Self.trouble(error) != .locked else { throw error }
            return nil
        }
    }

    /// Every write takes the newest typed words along.
    /// `alwaysWrite`: also when nothing changed, because an earlier write may
    /// have failed after it replaced the file.
    private func change(_ id: String, orStart: Bool, alwaysWrite: Bool = false, _ body: (inout Entry) throws -> Void) throws {
        // The ID is the file's name.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw Trouble.other }
        let file = file(id), typed = memory.typed[file]
        do {
            try Self.attempt {
                var old: Entry?
                var isDamaged = false
                // Only a file that isn't there counts as new. Locked is locked.
                if let data = try disk.readIfThere(file) {
                    old = Self.entry(data, in: file)
                    isDamaged = old == nil
                }
                guard old != nil || orStart || typed != nil else { throw Trouble.notReadable }
                var entry = old ?? Entry(id: id)
                if let typed { entry.draft = typed }
                try body(&entry)
                guard alwaysWrite || entry != old else { return }
                if entry.draft == nil, entry.submissions.isEmpty {
                    // Only a draft the person let go: nothing of it stays.
                    if old != nil { try disk.remove(file) }
                    return
                }
                let data = try JSONEncoder().encode(entry)
                if isDamaged {
                    // Its bytes may still hold words: set aside, not replaced.
                    try disk.move(file, file.appendingPathExtension("\(UUID().uuidString).damaged"))
                }
                try disk.write(data, file)
            }
        } catch {
            if typed != nil, [.locked, .diskFull, .other].contains(error as? Trouble) { memory.refused.insert(file) }
            throw error
        }
        memory.typed[file] = nil
        memory.refused.remove(file)
    }

    private static func entry(_ data: Data, in file: URL) -> Entry? {
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.id == file.deletingPathExtension().lastPathComponent else { return nil }
        return entry
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func attempt<Value>(_ body: () throws -> Value) throws -> Value {
        do { return try body() } catch let trouble as Trouble { throw trouble } catch { throw trouble(error) }
    }

    static func trouble(_ error: Error) -> Trouble {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: error.code) {
            case .fileReadNoPermission, .fileWriteNoPermission: return .locked
            case .fileWriteOutOfSpace: return .diskFull
            default: break
            }
        }
        if error.domain == NSPOSIXErrorDomain {
            switch POSIXErrorCode(rawValue: Int32(error.code)) {
            case .EPERM, .EACCES: return .locked
            case .ENOSPC, .EDQUOT: return .diskFull
            default: break
            }
        }
        guard let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return .other }
        return trouble(cause)
    }
}

/// Words the disk doesn't have yet, by the file they belong in. One for the
/// whole app, so that every `MyWriting` of an account finds the same ones,
/// also after a sign-out. A test takes a new one where the app was ended.
@MainActor
@Observable
public final class MyWritingMemory {
    public static let shared = MyWritingMemory()

    @ObservationIgnored fileprivate var typed: [URL: MyWriting.Draft] = [:]
    /// The field that writes each piece, or did last.
    @ObservationIgnored fileprivate var fields: [URL: Holder] = [:]
    fileprivate var refused: Set<URL> = []
    @ObservationIgnored fileprivate var pages: [Page] = []
    fileprivate var deletions: [URL: MyWritingDeletion] = [:]

    public init() {}

    fileprivate struct Page { weak var page: (any MyWritingPage)? }

    fileprivate struct Holder { weak var field: (any MyWritingField)? }
}

/// The one deletion of a chapter, for all its pages: from the person's yes
/// until it is over, or until they answered that it didn't work.
struct MyWritingDeletion {
    let name: String
    /// What the field held in which it was confirmed.
    var typed: MyWriting.Entry?
    /// It didn't work, and this page asks what to do. The page itself, since
    /// an open field keeps its writing model in memory.
    var trouble: FriendWritingModel.Trouble?
    weak var page: FriendReadingModel?
}

/// An open page with rows for these words.
@MainActor
protocol MyWritingPage: AnyObject {
    /// Another page changed them.
    func wordsChanged()
    /// These records were taken out of the chapter.
    func wentFromChapter(_ names: Set<String>)
}

/// A field for words, as their owner knows it.
@MainActor
protocol MyWritingField: AnyObject {
    /// The person can go on in it, or its words are being sent.
    var isInUse: Bool { get }
}

/// The disk as `MyWriting` uses it; replaced in tests to be full or locked.
public struct MyWritingDisk: Sendable {
    /// The files of a folder; none when the folder isn't there.
    public var list: @Sendable (URL) throws -> [URL]
    public var read: @Sendable (URL) throws -> Data
    /// Replaces the file whole, and returns once it is really on the disk.
    public var write: @Sendable (Data, URL) throws -> Void
    public var move: @Sendable (URL, URL) throws -> Void
    public var remove: @Sendable (URL) throws -> Void

    public static let live = MyWritingDisk(
        list: { folder in
            TestDataIsolationGuard.assertSafeFileURL(folder, purpose: "MyWriting")
            do {
                return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            } catch where isMissing(error) { return [] }
        },
        read: { file in
            TestDataIsolationGuard.assertSafeFileURL(file, purpose: "MyWriting")
            return try Data(contentsOf: file)
        },
        write: { data, file in
            TestDataIsolationGuard.assertSafeFileURL(file, purpose: "MyWriting")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try data.write(to: file, options: options)
            let handle = try FileHandle(forUpdating: file)
            defer { try? handle.close() }
            try handle.synchronize()
            #if canImport(Darwin)
            // Also out of the drive's own cache; not every volume can.
            _ = fcntl(handle.fileDescriptor, F_FULLFSYNC)
            #endif
        },
        move: { try FileManager.default.moveItem(at: $0, to: $1) },
        remove: { try FileManager.default.removeItem(at: $0) }
    )

    func readIfThere(_ file: URL) throws -> Data? {
        do { return try read(file) } catch where Self.isMissing(error) { return nil }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && [CocoaError.Code.fileReadNoSuchFile.rawValue, CocoaError.Code.fileNoSuchFile.rawValue].contains(error.code)
    }
}
