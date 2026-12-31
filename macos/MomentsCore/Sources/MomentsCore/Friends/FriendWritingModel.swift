// high-risk: sharing: what one person writes, changes and takes out on the page of a chapter with friends
import Foundation
import Observation

/// The one sender of a chapter, as its page uses it.
@MainActor
public protocol FriendContributing: AnyObject {
    var zone: FriendChapterZone { get }
    var account: String { get }
    var writing: MyWriting { get }
    /// Of this chapter: posts and take-outs whose end isn't known.
    func notes() throws -> [FriendAction]
    func read() async throws -> FriendWholeChapter
    /// When it throws, nothing was sent.
    func post(_ post: FriendPost, seen: FriendWholeChapter) async throws -> FriendPostOutcome
    /// Photos and words from the library. When it throws, nothing was sent.
    func send(
        _ step: FriendStep, seen: FriendWholeChapter, naming: (FriendPost) -> Void, isStill: (FriendChapterWords) async -> Bool
    ) async throws -> FriendPostOutcome
    func finish(_ action: FriendAction) async -> FriendPostOutcome
    /// Once, as the person confirmed. When it throws, nothing was sent.
    func takeOut(_ names: Set<String>, seen: FriendWholeChapter) async throws -> FriendTakeOutOutcome
    func look(after action: FriendAction) async -> FriendTakeOutOutcome
    /// Photos and brought words of earlier posts that aren't there, until the
    /// person was told.
    func notAdded() throws -> [FriendJournal.NotAdded]
    func forgetNotAdded(_ names: Set<String>)
}

extension FriendSender: FriendContributing {
    public func notes() throws -> [FriendAction] {
        try journal.contents().actions.filter { $0.zone == zone && $0.person == account && ($0.kind == .post || $0.kind == .takeOut) }
    }

    public func read() async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone, account: account, source: source).read()
    }

    public func post(_ post: FriendPost, seen: FriendWholeChapter) async throws -> FriendPostOutcome {
        try await self.post(post, seen: seen, lastCheck: {})
    }

    public func notAdded() throws -> [FriendJournal.NotAdded] { try journal.notAdded(in: zone) }

    public func forgetNotAdded(_ names: Set<String>) { journal.forgetNotAdded(names, in: zone) }

    func forgetAllNotAdded() { forgetNotAdded(Set(((try? notAdded()) ?? []).flatMap(\.names))) }
}

/// What this person writes and takes out on one open page. Everything they
/// type is in `MyWriting` before it is sent. Nothing is sent by itself: each
/// new try is theirs, and what may have gone out is only looked after.
@MainActor
@Observable
public final class FriendWritingModel: MyWritingPage {
    /// Words that the person wanted in the chapter and that aren't in it, or
    /// may not be.
    public struct Unsent: Equatable, Sendable, Identifiable {
        public enum State: Equatable, Sendable {
            /// Not in the chapter. They can be sent as a new try.
            case notAdded
            /// Not in the chapter now, but it isn't known that they never
            /// were. They can't appear by themselves.
            case notThere
            /// They may stand there, or still appear.
            case unanswered
        }

        public let id: String
        public let text: String
        public let photo: FriendPhotoID?
        /// The words in the chapter that they were to replace.
        public let record: String?
        public let state: State
        let replacing: String?
        /// The record they went out as, if they did.
        let sentAs: String?
    }

    /// Why something may not have been taken out.
    public struct Trouble: Equatable, Sendable {
        /// Each failure has its own.
        let id = UUID()
        /// The photo or the words.
        public let name: String
        public let why: FriendSendTrouble?
        /// False if somebody changed their words after they were shown: the
        /// new ones are another decision.
        public var mayTryAgain = true
    }

    /// Somebody else's words aren't the ones any more that were shown.
    private struct ChangedMeanwhile: Error {}

    /// Oldest first.
    public private(set) var unsent: [Unsent] = []
    /// This person's stay is open, by the last read.
    public private(set) var mayWrite = false
    /// The words that are being written in a sheet.
    public private(set) var editor: FriendWordsEditor?
    public private(set) var isWorking = false
    /// What this person tried to take out here, and it may still be there.
    public var trouble: Trouble? { deletion.flatMap { $0.page === page ? $0.trouble : nil } }
    /// One photo is open over the page. The field and `trouble` show there,
    /// also when they came of something begun before.
    public private(set) var isPhotoOpen = false
    /// Fields that aren't over, also those whose words are on their way. One
    /// piece of writing is never in two of them, or it could be added twice.
    private var fields: [FriendWordsEditor] = []
    /// Perhaps gone by an earlier try, until a read tells; nil while the notes
    /// can't be read.
    private var noted: Set<String>?
    /// For "Try again", also if the alert has let go of it before.
    @ObservationIgnored private var tried: (name: String, typed: MyWriting.Entry?, shown: String?)?
    /// Words of this person reached the chapter while their photo went.
    private var landedWithoutPhoto: Set<FriendPhotoID> = []

    @ObservationIgnored let sender: any FriendContributing
    @ObservationIgnored weak var page: FriendReadingModel?
    @ObservationIgnored private(set) var isOpen = true
    /// How many photos may be in the chapter, or not; nil while the notes
    /// can't be read.
    private(set) var openPhotos: Int?
    /// The same of words that were brought from the library.
    private(set) var openTexts = 0
    /// Photos and brought words that nobody told the person about yet.
    private(set) var notAdded: [FriendJournal.NotAdded] = []
    /// What may have gone out before the page was opened was looked after.
    private(set) var hasLooked = false
    @ObservationIgnored private var isSettled = false
    @ObservationIgnored private var isLooking = false
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Those that closing the page doesn't stop.
    @ObservationIgnored private var goingOn: Set<UUID> = []
    @ObservationIgnored private var last: Task<Void, Never>?

    init(sender: any FriendContributing) {
        self.sender = sender
        sender.writing.show(on: self)
    }

    var writing: MyWriting { sender.writing }
    private var zoneName: String { sender.zone.zoneName }

    // MARK: What the page shows

    public func unsent(at photo: FriendPhotoID?) -> [Unsent] { unsent.filter { $0.photo == photo } }

    /// Those that need their photo's place, also when nothing else is there.
    public var photosWithUnsent: Set<FriendPhotoID> { Set(unsent.compactMap(\.photo)) }

    /// For a photo that was taken out while the person wrote: whether their
    /// words are there with the others'. Nil if that isn't what happened.
    public func removedMeanwhile(_ photo: FriendPhotoID) -> Bool? {
        guard isGone(photo) else { return nil }
        if unsent.contains(where: { $0.photo == photo && $0.state != .unanswered }) { return false }
        return landedWithoutPhoto.contains(photo) ? true : nil
    }

    /// In a field, on their way, or a change of words that are being deleted:
    /// nothing else may be done with them.
    public func isBusy(_ words: Unsent) -> Bool { isInField(words.id) || words.record != nil && words.record == deletion?.name }

    private var deletion: MyWritingDeletion? { writing.deletion(in: zoneName) }

    /// Being deleted, or perhaps gone.
    private var takingOut: Set<String>? { noted?.union([deletion?.name].compactMap { $0 }) }

    /// One at a time in a chapter, on all its pages.
    var mayDelete: Bool { takingOut?.isEmpty == true }

    private func isInField(_ id: String) -> Bool { fields.contains { $0.entryID == id } || writing.isInUse(id) }

    public func photoOpened() { isPhotoOpen = true }

    /// A field over it closes, too.
    public func photoClosed() {
        closeEditor()
        isPhotoOpen = false
    }

    func isGone(_ photo: FriendPhotoID) -> Bool { page?.reading?.state(of: photo) == .removed }

    /// The person's own words, while nothing is open about them.
    public func mayEdit(_ words: FriendChapterPage.Words) -> Bool {
        words.writer == .me && mayWrite && takingOut?.contains(words.id) == false
            && !unsent.contains { $0.sentAs == words.id && $0.state == .unanswered }
    }

    /// One's own photo, or anybody's for whoever started the chapter.
    public func canTakeOut(_ photo: FriendChapterPage.Photo) -> Bool {
        photo.look == .picture && (photo.addedBy == .me || isStarter)
    }

    /// Now, while nothing else is being deleted.
    public func mayTakeOut(_ photo: FriendChapterPage.Photo) -> Bool { canTakeOut(photo) && mayDelete }

    /// What somebody else wrote, for whoever started the chapter. Their own
    /// words are deleted in the field.
    public func mayTakeOut(_ words: FriendChapterPage.Words) -> Bool {
        words.writer != .me && isStarter && mayDelete && page?.reading?.entries.contains { $0.name == words.id } == true
    }

    var account: String { sender.account }

    private var isStarter: Bool { sender.zone.database == .privateDatabase && page?.reading?.starter == sender.account }

    // MARK: Following the chapter

    /// After each whole read.
    func read(_ reading: FriendChapterReading) {
        show(reading, isRead: true)
        // What may have gone out before the page was opened, and any deletion
        // that may have. While this page asks, the answer looks.
        guard !isSettled || !isLooking && trouble == nil && noted?.isEmpty == false else { return }
        isSettled = true
        run { await self.settle() }
    }

    /// Also how the chapter was seen before, while it can't be read.
    func show(_ reading: FriendChapterReading?, isRead: Bool = false) {
        let me = sender.account
        mayWrite = reading.map { $0.writers[me]?.after(.post, by: me, writer: me, starter: $0.starter) != nil } ?? false
        load(isRead: isRead)
    }

    /// One row for every piece of writing that no field shows, and that none
    /// would show if the person opened it. If the files can't be read now,
    /// what was shown stays.
    /// - Parameter isRead: the chapter was read this moment. Only then the page
    ///   can say that words are in it.
    func load(isRead: Bool = false) {
        loadHere(isRead: isRead)
        writing.tellOtherPages(than: self)
    }

    func wordsChanged() { loadHere(isRead: false) }

    func wentFromChapter(_ names: Set<String>) { page?.hide(names) }

    private func loadHere(isRead: Bool) {
        guard isOpen, let notes = try? sender.notes() else { return }
        noted = Set(notes.flatMap(\.targets))
        openPhotos = notes.reduce(0) { $0 + ($1.kind == .post ? $1.photoNames.count : 0) }
        notAdded = (try? sender.notAdded()) ?? notAdded
        guard let entries = try? writing.contents().entries else { return }
        let open = Set(notes.filter { $0.kind == .post }.flatMap(\.words).map(\.submissionID))
        openTexts = entries.flatMap(\.submissions).count { $0.isBrought == true && open.contains($0.id) }
        let reading = page?.reading
        var found: [Unsent] = []
        let deletion = deletion
        for entry in entries.reversed() {
            let field = fields.first { $0.entryID == entry.id }
            // Seen in the field on the page, or in another page's.
            if let field, field.isInline, !field.isLeft { continue }
            if field == nil, writing.isInUse(entry.id) { continue }
            // Typed over words that are being deleted: a moment, then it is
            // set aside with them or has a row.
            if let deletion, deletion.trouble == nil, deletion.typed?.id == entry.id { continue }
            guard let shown = unsent(entry, field: field, open: open, among: entries, in: reading) else { continue }
            if isRead, field == nil, settled(shown, entry, in: reading) { continue }
            found.append(shown)
        }
        guard found != unsent else { return }
        unsent = found
        page?.showAgain()
    }

    private func unsent(
        _ entry: MyWriting.Entry, field: FriendWordsEditor?, open: Set<String>, among entries: [MyWriting.Entry], in reading: FriendChapterReading?
    ) -> Unsent? {
        let last = entry.submissions.last, draft = entry.openDraft
        guard (last?.place ?? draft?.place)?.chapterID == zoneName else { return nil }
        func words(_ state: Unsent.State, _ text: String, _ place: MyWriting.Place, _ record: String?, _ replacing: String?) -> Unsent {
            Unsent(
                id: entry.id, text: text, photo: place.photoID.flatMap(FriendPhotoID.init(name:)), record: replacing == nil ? nil : record,
                state: state, replacing: replacing, sentAs: last?.record
            )
        }
        if let last, last.outcome == .notKnown, open.contains(last.id) {
            // With a late word, though that one waits for the answer, too.
            return last.isBrought == true ? nil : words(.unanswered, draft?.text ?? last.text, last.place, last.record, last.replacing)
        }
        // Its field is closed, and the words are still on their way.
        if field?.isLeft == true {
            if let draft { return words(.unanswered, draft.text, draft.place, draft.record, draft.replacing) }
            if let last { return words(.unanswered, last.text, last.place, last.record, last.replacing) }
        }
        let state: Unsent.State = last?.outcome == .notKnown ? .notThere : .notAdded
        // Put back as they were, but those aren't there any more.
        let isGone = draft?.record.flatMap { record in reading.map { !$0.names.contains(record) } } ?? false
        if let draft, entry.isOpenEnd || !draft.changesNothing || isGone {
            // Only typed: it waits in the field one opens there.
            if !entry.isOpenEnd, field != nil || isBehindAField(entry, draft, open: open, among: entries, in: reading) { return nil }
            return words(entry.isOpenEnd ? state : .notAdded, draft.text, draft.place, draft.record, draft.replacing)
        }
        guard entry.isOpenEnd, let last else { return nil }
        return words(state, last.text, last.place, last.record, last.replacing)
    }

    /// Where a draft belongs: over the words it is to replace, or new under a
    /// photo or in the chapter.
    private struct Spot: Equatable {
        let place: MyWriting.Place?
        let record: String?

        init(_ draft: MyWriting.Draft) { self.init(place: draft.place, record: draft.record) }

        init(place: MyWriting.Place, record: String?) {
            self.place = record == nil ? place : nil
            self.record = record
        }
    }

    /// The draft that a field opened there goes on with.
    private func waiting(at spot: Spot, among entries: [MyWriting.Entry]) -> MyWriting.Entry? {
        entries.first { entry in
            guard let draft = entry.openDraft, !entry.isOpenEnd, !draft.changesNothing else { return false }
            return Spot(draft) == spot && !isInField(entry.id)
        }
    }

    /// The page offers a field at its place, that field takes this draft, and
    /// none with other words is open there.
    private func isBehindAField(
        _ entry: MyWriting.Entry, _ draft: MyWriting.Draft, open: Set<String>, among entries: [MyWriting.Entry],
        in reading: FriendChapterReading?
    ) -> Bool {
        guard mayWrite, let reading else { return false }
        let spot = Spot(draft)
        if let record = draft.record {
            guard takingOut?.contains(record) == false,
                  reading.entries.contains(where: { $0.name == record && $0.writer == reading.me }) else { return false }
            // The pencil waits for the answer about these words.
            let sent = entries.compactMap(\.submissions.last).filter { $0.outcome == .notKnown && open.contains($0.id) }
            guard !sent.contains(where: { $0.record == record }) else { return false }
        } else if let photo = draft.place.photoID {
            guard reading.photos.contains(where: { $0.id.name == photo }) else { return false }
        }
        return waiting(at: spot, among: entries)?.id == entry.id
            && !fields.contains { (field: FriendWordsEditor) -> Bool in !field.isLeft && Spot(place: field.place, record: field.record) == spot }
    }

    /// The very same words stand in the chapter: then nothing is open.
    private func settled(_ shown: Unsent, _ entry: MyWriting.Entry, in reading: FriendChapterReading?) -> Bool {
        guard shown.state != .unanswered, let reading, let last = entry.submissions.last,
              let record = entry.draft == nil ? last.record : shown.record, takingOut?.contains(record) == false,
              reading.entries.contains(where: { $0.name == record && $0.writer == reading.me && $0.text == shown.text }) else { return false }
        do {
            if entry.draft == nil, last.outcome == .notKnown {
                try writing.settle(submissionID: last.id, id: entry.id, wasAdded: true)
            } else {
                try writing.keepUnsent(id: entry.id, isSetAside: true, isThere: true)
            }
            return true
        } catch { return false }
    }

    private func settle() async {
        defer { hasLooked = true }
        guard let notes = try? sender.notes(), !notes.isEmpty else { return }
        isLooking = true
        defer { isLooking = false }
        await finish(notes)
        load()
        await page?.refresh()
        // The look may have failed for a moment. Once more, not for ever.
        guard noted?.isEmpty == false, let left = try? sender.notes().filter({ $0.kind == .takeOut }) else { return }
        await finish(left)
        load()
    }

    /// Finds out about them. Sends no words.
    /// - Returns: what became of the last one with photos or brought words.
    @discardableResult
    func finish(_ notes: [FriendAction]) async -> FriendPostOutcome? {
        var last: FriendPostOutcome?
        for note in notes where !Task.isCancelled {
            guard note.kind == .post else {
                _ = await look(after: note)
                continue
            }
            let outcome = await sender.finish(note)
            if case .added(let notThereNow) = outcome { found(note.words.filter { !notThereNow.contains($0.record) }) }
            guard isFromLibrary(note) else { continue }
            last = outcome
        }
        return last
    }

    /// Photos or brought words, not what was typed here.
    func isFromLibrary(_ note: FriendAction) -> Bool {
        guard note.kind == .post, note.photoNames.isEmpty else { return note.kind == .post }
        let sent = Set(note.words.map(\.submissionID))
        return (try? writing.contents().entries.flatMap(\.submissions).contains { $0.isBrought == true && sent.contains($0.id) }) ?? false
    }

    /// The page may not be read again right now, and must not call them
    /// not added until then.
    private func found(_ words: [FriendAction.Words]) {
        guard let reading = page?.reading, let entries = try? writing.contents().entries else { return }
        for words in words where !reading.names.contains(words.record) {
            guard let sent = entries.first(where: { $0.id == words.entryID })?.submissions.first(where: { $0.id == words.submissionID })
            else { continue }
            landed(.init(
                name: words.record, writer: sender.account, text: sent.text,
                place: sent.place.photoID.flatMap(FriendPhotoID.init(name:)).map { .photo($0) } ?? .chapter, created: sent.writtenAt
            ))
        }
    }

    /// Before words go out: an earlier post has to be settled, and so has a
    /// wish to delete what these are to replace.
    func finishBefore(_ record: String?) async throws {
        await finish(try sender.notes().filter { note in note.kind == .post || record.map(note.targets.contains) ?? false })
        // Else the deletion could take the new words.
        guard let record, try deletion?.name == record || sender.notes().contains(where: { $0.targets.contains(record) }) else { return }
        throw FriendNotSent.entryGone
    }

    /// The person asks what became of it.
    public func check(_ words: Unsent) async { await check() }

    public func check() async {
        await run {
            await self.finish((try? self.sender.notes())?.filter { $0.kind == .post } ?? [])
            self.load()
            await self.page?.refresh()
        }.value
    }

    // MARK: Writing

    /// New words under a photo, or about the whole chapter: goes on with what
    /// was typed there and never added.
    public func write(at photo: FriendPhotoID?) {
        guard editor == nil else { return }
        open(field(at: photo, isInline: false))
    }

    /// For a field that stands on the page itself. It must `leave` when it
    /// goes away.
    public func newWords(at photo: FriendPhotoID?) -> FriendWordsEditor {
        let field = field(at: photo, isInline: true)
        fields.append(field)
        load()
        return field
    }

    private func field(at photo: FriendPhotoID?, isInline: Bool) -> FriendWordsEditor {
        let place = MyWriting.Place(chapterID: zoneName, photoID: photo?.name)
        let waiting = (try? writing.contents().entries).flatMap { self.waiting(at: Spot(place: place, record: nil), among: $0) }
        return FriendWordsEditor(
            model: self, id: waiting?.id ?? UUID().uuidString, place: place, text: waiting?.draft?.text ?? "", isInline: isInline
        )
    }

    /// The person's own words in the chapter.
    public func edit(_ words: FriendChapterPage.Words) {
        load()
        guard editor == nil, mayEdit(words), let entry = page?.reading?.entries.first(where: { $0.name == words.id }) else { return }
        let place = place(of: entry)
        let entries = (try? writing.contents().entries) ?? []
        let waiting = self.waiting(at: Spot(place: place, record: words.id), among: entries)
        if waiting == nil, let shown = unsent.first(where: { $0.record == words.id }) { return open(shown) }
        let draft = waiting?.openDraft, id = waiting?.id ?? piece(for: words.id, among: entries)
        guard !isInField(id) else { return }
        open(FriendWordsEditor(
            model: self, id: id, place: place,
            text: draft?.text ?? entry.text, record: words.id, original: draft?.replacing ?? entry.text, now: entry.text
        ))
    }

    /// The one that holds these words already, unless something else is open
    /// in it.
    private func piece(for record: String, among entries: [MyWriting.Entry]) -> String {
        [known(record)?.id, Self.id(of: record, in: zoneName)].compactMap { $0 }.first { id in
            entries.first { $0.id == id }.map { !$0.isOpenEnd && $0.openDraft?.changesNothing != false } ?? true
        } ?? UUID().uuidString
    }

    /// Words that aren't in the chapter, to go on writing.
    public func open(_ words: Unsent) {
        guard editor == nil, let words = newest(words), words.state != .unanswered, !isBusy(words) else { return }
        open(field(for: words))
    }

    /// "Continue" beside these words on the page of all that the person wrote:
    /// opens the field with them, if they still are what they were there.
    func goOn(with text: String, in id: String) {
        load()
        guard isOpen, editor == nil, mayWrite, !isInField(id), let entry = entry(id) else { return }
        if let shown = unsent.first(where: { $0.id == id }) {
            if shown.text == text { open(shown) }
            return
        }
        if let draft = entry.openDraft, !draft.changesNothing {
            guard draft.text == text else { return }
            guard let record = draft.record else { return write(at: draft.place.photoID.flatMap(FriendPhotoID.init(name:))) }
            let words = (page?.page?.opening ?? []) + (page?.page?.days.flatMap(\.photos).flatMap(\.words) ?? [])
            if let there = words.first(where: { $0.id == record }) { edit(there) }
            return
        }
        // The person left them at that before.
        guard !entry.isOpenEnd, let last = entry.submissions.last(where: { $0.text == text && $0.isSetAside == true && $0.outcome != .added }),
              last.replacing == nil || last.record.map({ takingOut?.contains($0) == false }) == true else { return }
        let field = field(for: Unsent(
            id: id, text: text, photo: last.place.photoID.flatMap(FriendPhotoID.init(name:)), record: last.replacing == nil ? nil : last.record,
            state: .notAdded, replacing: last.replacing, sentAs: nil
        ))
        open(field)
        field.beginAgain()
    }

    /// As they are by now: a late word may have come since the row was shown.
    private func newest(_ words: Unsent) -> Unsent? {
        load()
        return unsent.first { $0.id == words.id }
    }

    private func field(for words: Unsent) -> FriendWordsEditor {
        let place = MyWriting.Place(chapterID: zoneName, photoID: words.photo?.name)
        let entry = page?.reading?.entries.first { $0.name == words.record }
        return FriendWordsEditor(
            model: self, id: words.id, place: place, text: words.text, record: words.record, original: words.replacing,
            isGone: isGone(words), now: entry?.text
        )
    }

    /// What they were to replace was taken out. Then they would be new words.
    private func isGone(_ words: Unsent) -> Bool {
        guard let record = words.record, let reading = page?.reading else { return false }
        return !reading.names.contains(record)
    }

    /// Whether another try can work: words under a photo need the photo, and
    /// those that were to replace others need these.
    public func mayTryAgain(_ words: Unsent) -> Bool {
        guard mayWrite, words.state != .unanswered, let reading = page?.reading else { return false }
        return words.photo.map { reading.state(of: $0) != .removed || words.record != nil && !isGone(words) } ?? true
    }

    /// The same words once more, as the person asks. Where they have to see
    /// something first, the field opens.
    public func tryAgain(_ words: Unsent) async {
        guard isOpen, editor == nil, let words = newest(words), mayTryAgain(words), !isBusy(words) else { return }
        let field = field(for: words)
        guard field.stage == .writing, !isGone(words) else { return open(field) }
        await send(field)
    }

    /// Whether these can only still stand at the start of the chapter: their
    /// photo was taken out, and nothing that they could change is there.
    public func mayMoveToStart(_ words: Unsent) -> Bool {
        guard mayWrite, words.state != .unanswered, let photo = words.photo, isGone(photo) else { return false }
        return !mayTryAgain(words)
    }

    /// The person wants the same words in the chapter without the photo. The
    /// piece of writing stays one: from here on its place is the chapter,
    /// also if this try doesn't work.
    public func moveToStart(_ words: Unsent) async {
        guard isOpen, editor == nil, let words = newest(words), mayMoveToStart(words), !isBusy(words) else { return }
        let field = FriendWordsEditor(model: self, id: words.id, place: .init(chapterID: zoneName), text: words.text)
        field.beginAgain()
        await send(field)
    }

    /// Without a sheet, unless there is something to see first.
    private func send(_ field: FriendWordsEditor) async {
        fields.append(field)
        await field.send()?.value
        guard !field.isDone else { return }
        fields.removeAll { $0 === field }
        // Another field may be open by now. Then the words wait in their row.
        if isOpen, editor == nil { open(field) } else { field.leave() }
    }

    /// The piece in it was in no other field before.
    private func open(_ editor: FriendWordsEditor) {
        guard isOpen, self.editor == nil else { return }
        self.editor = editor
        fields.append(editor)
    }

    /// The sheet went away, however that came.
    public func closeEditor() {
        let old = editor
        editor = nil
        old?.leave()
    }

    /// The field is over.
    func closed(_ editor: FriendWordsEditor) {
        fields.removeAll { $0 === editor }
        if self.editor === editor { self.editor = nil }
    }

    func known(_ record: String) -> MyWriting.Entry? {
        try? writing.contents().entries.first { entry in
            entry.id != MyWriting.copyID(of: record) && (entry.draft?.record == record || entry.submissions.contains { $0.record == record })
        }
    }

    /// The same each time, for words that were written on another device.
    static func id(of record: String, in zoneName: String) -> String { FilmHash.sha256Hex(Data("\(zoneName)|\(record)".utf8)) }

    private func place(of entry: FriendChapterReading.Entry) -> MyWriting.Place {
        var photo: FriendPhotoID?
        if case .photo(let id) = entry.place { photo = id }
        return MyWriting.Place(chapterID: zoneName, photoID: photo?.name)
    }

    func landed(_ entry: FriendChapterReading.Entry) { page?.showAgain { $0.with(entry) } }

    /// After words of this person were added.
    func lookFor(_ photo: FriendPhotoID?) {
        if let photo, isGone(photo) { landedWithoutPhoto.insert(photo) }
    }

    // MARK: Taking out

    /// One's own photo or words, or anybody's for whoever started the
    /// chapter, after the person confirmed it.
    /// Others' words under the photo stay. This tries once: if it doesn't get
    /// there, trying again is the person's new decision.
    /// For somebody else's words this is only for trying again, which stays
    /// about what was shown at first.
    public func takeOut(_ name: String) {
        guard trouble?.name != name || trouble?.mayTryAgain == true else { return }
        let last = tried?.name == name ? tried : nil
        takeOut(name, with: last?.typed, shown: last?.shown)
    }

    /// What somebody else wrote, as it stood there when the starter was asked:
    /// only that goes, also if it is tried again.
    public func takeOut(_ words: FriendChapterPage.Words) { takeOut(words.id, with: nil, shown: words.text) }

    /// - Parameter typed: what the field held in which it was confirmed.
    func takeOut(_ name: String, with typed: MyWriting.Entry?, shown: String? = nil) {
        guard isOpen, deletion == nil || trouble?.name == name, noted?.subtracting([name]).isEmpty != false else { return }
        let shown = shown ?? page?.reading?.entries.first { $0.name == name && $0.writer != sender.account }?.text
        tried = (name, typed, shown)
        writing.setDeletion(MyWritingDeletion(name: name, typed: typed), in: zoneName)
        load()
        // It goes on if the page closes.
        run(untilDone: true) { await self.takeOutNow(name, typed: typed, shown: shown) }
    }

    /// "Cancel" where it says that this may not have been taken out, or the
    /// alert went away in another way: nothing is sent any more, only looked
    /// at, and something else may be deleted.
    /// - Parameter asked: what the alert was about; a newer one stays.
    public func callOff(_ asked: Trouble) {
        guard trouble == asked else { return }
        writing.setDeletion(nil, in: zoneName)
        load()
        run(untilDone: true) { await self.settle() }
    }

    func entry(_ id: String) -> MyWriting.Entry? { try? writing.contents().entries.first { $0.id == id } }

    private func look(after note: FriendAction) async -> FriendTakeOutOutcome {
        let outcome = await sender.look(after: note)
        if outcome == .takenOut { writing.tellPages(gone: Set(note.records)) }
        return outcome
    }

    /// - Parameter shown: somebody else's words as the starter saw them.
    private func deleteOnce(_ name: String, shown: String?) async throws -> FriendTakeOutOutcome {
        // An earlier try may have got there.
        for note in try sender.notes() where note.targets.contains(name) {
            // Another page may have looked first: then this one's read decides.
            let outcome = await look(after: note)
            guard outcome == .stays || outcome == .outdated else { return outcome }
        }
        // A change of them may still be on its way.
        await finish(try sender.notes().filter { $0.kind == .post && $0.words.contains { $0.record == name } })
        let seen = try await sender.read()
        guard seen.reading.names.contains(name) else { return .takenOut }
        // Changed meanwhile: the page shows them first.
        if let shown, seen.reading.entries.first(where: { $0.name == name })?.text != shown { throw ChangedMeanwhile() }
        try keepCopies(of: [name], in: seen.reading)
        return try await sender.takeOut([name], seen: seen)
    }

    /// This person's words, before they are deleted in the chapter. Throws if
    /// there can't be a copy: then they must stay there.
    private func keepCopies(of names: [String], in reading: FriendChapterReading) throws {
        for name in names {
            if let entry = reading.entries.first(where: { $0.name == name }) {
                guard entry.writer == sender.account else { continue }
                try writing.keepCopy(entry.text, place: place(of: entry), record: name, writtenAt: entry.created)
            } else if let record = reading.unavailable.first(where: { $0.name == name }) {
                guard case .photo = record.kind else { throw FriendNotTakenOut.notRead }
            }
        }
    }

    private func takeOutNow(_ name: String, typed: MyWriting.Entry?, shown: String?) async {
        var failed: Trouble?
        do {
            switch try await deleteOnce(name, shown: shown) {
            case .takenOut:
                writing.tellPages(gone: [name])
                // With the words, the change of them that was in the field. Not
                // what was typed since.
                if let typed, typed.draft != nil || typed.isOpenEnd, !writing.isInUse(typed.id), entry(typed.id) == typed {
                    try? writing.keepUnsent(id: typed.id, isSetAside: true)
                }
            case .notKnown(_, let why), .mayStillAppear(let why): failed = Trouble(name: name, why: why)
            case .stays, .outdated: failed = Trouble(name: name, why: nil)
            }
        } catch {
            failed = Trouble(name: name, why: FriendSendTrouble(error), mayTryAgain: !(error is ChangedMeanwhile))
        }
        // Without its page nobody is asked, and the look after it comes now.
        let page = isOpen ? page : nil
        writing.setDeletion(page != nil && failed != nil ? MyWritingDeletion(name: name, trouble: failed, page: page) : nil, in: zoneName)
        load()
        if let page { await page.refresh() } else { await settle() }
    }

    // MARK: Work

    /// One after another: one post must be settled before the next.
    @discardableResult
    func run(untilDone: Bool = false, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID(), before = last
        isWorking = true
        let task = Task { [weak self] in
            await before?.value
            await work()
            guard let self else { return }
            // Also for a field that closed while it was sending.
            self.load()
            self.tasks[id] = nil
            self.goingOn.remove(id)
            self.isWorking = !self.tasks.isEmpty
        }
        tasks[id] = task
        if untilDone { goingOn.insert(id) }
        last = task
        return task
    }

    /// The page closed: what wasn't sent isn't sent any more, and what was
    /// typed is kept for the account that typed it.
    func close() {
        guard isOpen else { return }
        if let trouble { callOff(trouble) }
        closeEditor()
        for field in fields { field.leave() }
        writing.save()
        isOpen = false
        for (id, task) in tasks where !goingOn.contains(id) { task.cancel() }
    }
}
