// high-risk: sharing: a person's own words for chapters with friends, the only copy once a chapter is gone
import Foundation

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

    /// The folder for every account, beside `library` and named after it, so a
    /// test build's words stay apart from the app's own.
    public static func root(besideLibrary library: URL) -> URL {
        library.deletingLastPathComponent()
            .appendingPathComponent(library.lastPathComponent + " My Writing", isDirectory: true)
    }

    public init(root: URL, accountID: String, disk: MyWritingDisk = .live) {
        folder = SyncStateStore.accountFolder(root: root, accountID: accountID)
        self.disk = disk
    }

    /// On sign-out. Nothing can be read, added or exported here any more, and
    /// nothing is deleted. A draft that is saved late still goes into the
    /// folder of the account that wrote it, never the next one's.
    public func close() { isOpen = false }

    /// Everything there is. Throws rather than return a part when the disk
    /// refuses: words that can't be read now are not gone.
    public func contents() throws -> Contents {
        guard isOpen else { throw Trouble.closed }
        return try Self.attempt {
            var found = Contents(entries: [], damagedFiles: 0)
            for file in try disk.list(folder) {
                switch file.pathExtension {
                case "json":
                    if let entry = try readable(file) {
                        found.entries.append(entry)
                    } else {
                        found.damagedFiles += 1
                    }
                case "damaged": found.damagedFiles += 1
                default: continue
                }
            }
            found.entries.sort { ($0.changedAt, $0.id) > ($1.changedAt, $1.id) }
            return found
        }
    }

    /// Saves what is being typed; call it while the person writes. Blank text
    /// changes nothing: letting words go is `discardDraft`, a choice of theirs.
    /// A save still waiting to run is called off before `discardDraft` or
    /// `keepSubmission`, or it would bring the draft back.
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

    /// Unsent words the person wanted in the chapter, which are not in it: now
    /// they are no longer a draft. `isSetAside`: the person leaves it at that,
    /// and the words stay only here.
    public func keepUnsent(id: String, isSetAside: Bool) throws {
        try change(id, orStart: false) { entry in
            if let draft = entry.draft {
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
        }
    }

    /// The person's own words as they stand in the chapter, before those are
    /// deleted there: they may have been written on another device.
    public func keepCopy(_ text: String, id: String, place: Place, record: String, writtenAt: Date) throws {
        guard isOpen else { throw Trouble.closed }
        try change(id, orStart: true) { entry in
            guard !entry.submissions.contains(where: { $0.record == record && $0.text == text && $0.outcome == .added }) else { return }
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

    // MARK: - Files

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

    /// `alwaysWrite`: also when nothing changed, because an earlier write may
    /// have failed after it replaced the file.
    private func change(_ id: String, orStart: Bool, alwaysWrite: Bool = false, _ body: (inout Entry) throws -> Void) throws {
        // The ID is the file's name.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw Trouble.other }
        let file = folder.appendingPathComponent(id + ".json", isDirectory: false)
        try Self.attempt {
            var old: Entry?
            var isDamaged = false
            // Only a file that isn't there counts as new. Locked is locked.
            if let data = try disk.readIfThere(file) {
                old = Self.entry(data, in: file)
                isDamaged = old == nil
            }
            guard old != nil || orStart else { throw Trouble.notReadable }
            var entry = old ?? Entry(id: id)
            try body(&entry)
            guard alwaysWrite || entry != old else { return }
            if entry.draft == nil, entry.submissions.isEmpty {
                // Only a draft the person let go: nothing of it stays.
                try disk.remove(file)
                return
            }
            let data = try JSONEncoder().encode(entry)
            if isDamaged {
                // Its bytes may still hold words: set aside, not replaced.
                try disk.move(file, file.appendingPathExtension("\(UUID().uuidString).damaged"))
            }
            try disk.write(data, file)
        }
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
