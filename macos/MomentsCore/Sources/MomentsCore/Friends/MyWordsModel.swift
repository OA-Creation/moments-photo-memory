// high-risk: sharing: everything a person wrote for chapters with friends on this device, and letting go of it
import Foundation
import Observation

/// Where the page of all that a person wrote gets it from.
@MainActor
public struct MyWordsTools {
    public let writing: MyWriting
    public let journal: FriendJournal
    /// The one sender of a chapter; nil if there can't be one.
    public let sender: (FriendChapterZone) -> (any FriendContributing)?

    public init(writing: MyWriting, journal: FriendJournal, sender: @escaping (FriendChapterZone) -> (any FriendContributing)?) {
        self.writing = writing
        self.journal = journal
        self.sender = sender
    }
}

/// "What I wrote", one opening of it: every wording of this person that is
/// kept on this device, also of chapters they are no longer in. It sends no
/// words; whoever wants to go on with some does so in their chapter.
@MainActor
@Observable
public final class MyWordsModel: MyWritingPage, Identifiable {
    /// One wording of one piece of writing.
    public struct Row: Equatable, Sendable, Identifiable {
        public enum State: Equatable, Sendable {
            /// They may be in the chapter, or still get there. Looking tells.
            case unanswered
            /// They can't appear any more, but may have been there.
            case notKnown
            /// The person tried, and they aren't there.
            case notAdded
            /// Typed, and never added.
            case draft
            /// They were added. Whether they are still there is another matter.
            case added
        }

        /// The piece in `MyWriting`.
        public let entryID: String
        public let text: String
        public let place: MyWriting.Place
        public let state: State
        public let writtenAt: Date
        /// Nothing is waiting for the person: they left it at that, or wrote
        /// something else since.
        public let isSettled: Bool
        /// Whether a field may open with them, as far as this piece tells.
        let mayGoOn: Bool

        public var id: String { entryID + "\n" + text }
    }

    /// Something else in a chapter whose end isn't known. Its page looks
    /// after it.
    public struct Unfinished: Equatable, Sendable, Identifiable {
        public enum Kind: Hashable, Sendable {
            case photos, stop, other
        }

        public let card: FriendShelfCard
        public let kind: Kind
        /// Of photos.
        public let count: Int
        public var id: String { "\(card.zone.zoneOwnerName).\(card.zone.zoneName).\(kind)" }
    }

    public enum Notice: Equatable, Sendable {
        case offline, failed
    }

    /// What isn't settled, last written first.
    public private(set) var open: [Row] = []
    public private(set) var added: [Row] = []
    /// Not in a chapter, and nothing waits for the person.
    public private(set) var kept: [Row] = []
    /// Files that are there and can't be understood.
    public private(set) var damaged = 0
    /// Nothing could be read, so nothing may be called empty.
    public private(set) var isUnread = false
    /// Some notes of what was under way can't be read.
    public private(set) var mayMissSome = false
    public private(set) var notice: Notice?
    /// iCloud is being asked about some of them.
    public var isWorking: Bool { work.isWorking }
    public var isEmpty: Bool { open.isEmpty && added.isEmpty && kept.isEmpty }

    private var actions: [FriendAction] = []
    @ObservationIgnored private let tools: MyWordsTools
    private let shelf: FriendChaptersModel
    @ObservationIgnored private let page: () -> FriendReadingModel?
    private let work = FriendPageWork()

    /// - Parameters:
    ///   - shelf: tells which chapters can be opened, and their names.
    ///   - page: the chapter that is open under this page.
    public init(tools: MyWordsTools, shelf: FriendChaptersModel, page: @escaping () -> FriendReadingModel? = { nil }) {
        self.tools = tools
        self.shelf = shelf
        self.page = page
        tools.writing.show(on: self)
        load()
    }

    /// The page went away, or somebody else is signed in: nothing of this
    /// person's is shown any more.
    public func close() {
        work.close()
        open = []
        added = []
        kept = []
        actions = []
        damaged = 0
        notice = nil
    }

    // MARK: What it shows

    /// The chapter the words are for, while it can be opened. Its name is
    /// known only then.
    public func chapter(of row: Row) -> FriendShelfCard? { shelf.cards.first { $0.zone.zoneName == row.place.chapterID } }

    public var unfinished: [Unfinished] {
        var found: [Unfinished] = []
        for card in shelf.cards {
            let here = actions.filter { $0.zone == card.zone }
            let photos = here.filter { $0.kind == .post }.reduce(0) { $0 + $1.photoNames.count }
            if photos > 0 { found.append(Unfinished(card: card, kind: .photos, count: photos)) }
            if here.contains(where: { $0.kind == .stop }) {
                found.append(Unfinished(card: card, kind: .stop, count: 0))
            } else if here.contains(where: { [.takeOut, .leave, .remove, .approve, .comeBack].contains($0.kind) }) {
                found.append(Unfinished(card: card, kind: .other, count: 0))
            }
        }
        return found
    }

    /// Reads the files again. If they can't be read now, what was shown stays.
    public func load() {
        guard !work.isClosed else { return }
        let notes = try? tools.journal.contents()
        mayMissSome = notes.map { $0.unreadable > 0 } ?? true
        if let notes { actions = notes.actions }
        guard let contents = try? tools.writing.contents() else { return isUnread = isEmpty }
        isUnread = false
        damaged = contents.damagedFiles
        // Without the notes nobody knows what is still under way.
        let underWay = notes.map { Set($0.actions.filter { $0.kind == .post }.flatMap(\.words).map(\.submissionID)) }
        let rows = contents.entries.flatMap { Self.rows(of: $0, underWay: underWay) }.sorted { ($0.writtenAt, $0.id) > ($1.writtenAt, $1.id) }
        open = rows.filter { !$0.isSettled }
        added = rows.filter { $0.isSettled && $0.state == .added }
        kept = rows.filter { $0.isSettled && $0.state != .added }
    }

    func wordsChanged() { load() }

    func wentFromChapter(_: Set<String>) { load() }

    /// Every wording once, as what matters most about it.
    static func rows(of entry: MyWriting.Entry, underWay: Set<String>?) -> [Row] {
        var rows: [Row] = []
        let draft = entry.openDraft, last = entry.submissions.last
        func isUnderWay(_ sent: MyWriting.Submission) -> Bool { sent.outcome == .notKnown && underWay?.contains(sent.id) != false }
        let waits = entry.submissions.contains(where: isUnderWay)
        func add(_ text: String, _ place: MyWriting.Place, _ at: Date, _ state: Row.State, isSettled: Bool, mayGoOn: Bool = false) {
            guard !rows.contains(where: { $0.text == text }) else { return }
            rows.append(Row(
                entryID: entry.id, text: text, place: place, state: state, writtenAt: at, isSettled: isSettled, mayGoOn: mayGoOn && !waits
            ))
        }
        for sent in entry.submissions where isUnderWay(sent) { add(sent.text, sent.place, sent.writtenAt, .unanswered, isSettled: false) }
        if let draft {
            if draft.changesNothing {
                add(draft.text, draft.place, draft.writtenAt, .added, isSettled: true)
            } else {
                let mayHaveBeenThere = entry.submissions.contains { $0.text == draft.text && $0.outcome == .notKnown }
                add(draft.text, draft.place, draft.writtenAt, mayHaveBeenThere ? .notKnown : .draft, isSettled: false, mayGoOn: true)
            }
        }
        // Before the added ones: these may be an earlier wording, put back.
        let isOpenEnd = entry.isOpenEnd && draft == nil
        if isOpenEnd, let last {
            add(last.text, last.place, last.writtenAt, last.outcome == .notKnown ? .notKnown : .notAdded, isSettled: false, mayGoOn: true)
        }
        for sent in entry.submissions where sent.outcome == .added { add(sent.text, sent.place, sent.writtenAt, .added, isSettled: true) }
        for sent in entry.submissions.reversed() where sent.outcome != .added {
            add(
                sent.text, sent.place, sent.writtenAt, sent.outcome == .notKnown ? .notKnown : .notAdded, isSettled: true,
                mayGoOn: sent.isSetAside == true && draft == nil && !isOpenEnd
            )
        }
        return rows
    }

    // MARK: What a person may do

    /// Their chapter can be opened, and nothing else holds the words.
    public func mayGoOn(_ row: Row) -> Bool { row.mayGoOn && chapter(of: row) != nil && !tools.writing.isInUse(row.entryID) }

    /// Not what was added. While words may still get into a chapter, that has
    /// to be looked after first, as long as anybody can.
    public func mayDiscard(_ row: Row) -> Bool {
        guard row.state != .added, !tools.writing.isInUse(row.entryID) else { return false }
        return row.state != .unanswered || shelf.isWhole && chapter(of: row) == nil
    }

    /// The person's yes, for these words only. If they became something else
    /// meanwhile, nothing goes.
    public func discard(_ row: Row) {
        load()
        guard let now = (open + kept).first(where: { $0.id == row.id }), now.state == row.state, mayDiscard(now) else { return }
        notice = nil
        do { try tools.writing.discard(row.text, id: row.entryID) } catch { notice = .failed }
        load()
        tools.writing.tellOtherPages(than: self)
    }

    /// Finds out what became of words that may have gone out. Sends none.
    public func check(_ row: Row) async {
        await work.run({ () -> Notice? in await self.look(after: row.entryID) }, end: { (notice: Notice?) in
            self.notice = notice
            self.load()
        })
    }

    private func look(after id: String) async -> Notice? {
        func notes() -> [FriendAction]? {
            try? tools.journal.contents().actions.filter { $0.kind == .post && $0.words.contains { $0.entryID == id } }
        }
        var isOffline = false
        for note in notes() ?? [] {
            if let page = page(), page.card.zone == note.zone, let writing = page.writing {
                // It shows them, too.
                await writing.check()
                switch page.note {
                case .offline, .offlineSince: isOffline = true
                default: break
                }
            } else if let zone = note.zone, let sender = tools.sender(zone) {
                if case .notKnown(_, .wait?) = await sender.finish(note) { isOffline = true }
            }
        }
        tools.writing.tellOtherPages(than: self)
        return notes()?.isEmpty == true ? nil : isOffline ? .offline : .failed
    }

    /// Everything on the page as plain text, the oldest first: the person's
    /// own words and when they wrote them, nothing else. Throws rather than
    /// leave out words that can't be read now.
    public func exportText(time: (Date) -> String) throws -> String {
        do {
            let ids = Set(try tools.writing.contents().entries.map(\.id))
            let text = try tools.writing.exportText(ids: ids, day: time)
            notice = nil
            return text
        } catch {
            notice = .failed
            throw error
        }
    }

    /// The file couldn't be written.
    public func couldNotExport() { notice = .failed }
}
