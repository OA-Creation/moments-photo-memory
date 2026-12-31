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
    func finish(_ action: FriendAction) async -> FriendPostOutcome
    func takeOut(_ names: Set<String>, seen: FriendWholeChapter) async throws -> FriendTakeOutOutcome
    func finishTakingOut(_ action: FriendAction) async -> FriendTakeOutOutcome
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
}

/// What this person writes and takes out on one open page. Everything they
/// type is in `MyWriting` before it is sent. Nothing is sent by itself: each
/// new try is theirs, and what may have gone out is only looked after.
@MainActor
@Observable
public final class FriendWritingModel {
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
    }

    /// Why something may not have been taken out.
    public struct Trouble: Equatable, Sendable {
        /// The photo or the words.
        public let name: String
        public let why: FriendSendTrouble?
    }

    /// Oldest first.
    public private(set) var unsent: [Unsent] = []
    /// This person's stay is open, by the last read.
    public private(set) var mayWrite = false
    /// The words that are being written in a sheet.
    public private(set) var editor: FriendWordsEditor?
    public private(set) var isWorking = false
    public var trouble: Trouble?
    /// One photo is open over the page. The field and `trouble` show there,
    /// also when they came of something begun before.
    public private(set) var isPhotoOpen = false
    /// Fields that aren't over, also those whose words are on their way. One
    /// piece of writing is never in two of them, or it could be added twice.
    private var fields: [FriendWordsEditor] = []
    /// Being taken out just now.
    private var takingOut: Set<String> = []
    /// Words of this person reached the chapter while their photo went.
    private var landedWithoutPhoto: Set<FriendPhotoID> = []

    @ObservationIgnored let sender: any FriendContributing
    @ObservationIgnored weak var page: FriendReadingModel?
    @ObservationIgnored private(set) var isOpen = true
    @ObservationIgnored private var isSettled = false
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var last: Task<Void, Never>?
    /// Words that this device couldn't store, while the page is open.
    @ObservationIgnored private var held: [FriendWordsEditor] = []

    init(sender: any FriendContributing) { self.sender = sender }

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

    /// In a field, or on their way: nothing else may be done with them.
    public func isBusy(_ words: Unsent) -> Bool { isInField(words.id) }

    private func isInField(_ id: String) -> Bool { fields.contains { $0.entryID == id } }

    public func photoOpened() { isPhotoOpen = true }

    /// A field over it closes, too.
    public func photoClosed() {
        closeEditor()
        isPhotoOpen = false
    }

    func isGone(_ photo: FriendPhotoID) -> Bool { page?.reading?.state(of: photo) == .removed }

    /// The person's own words, while nothing is open about them.
    public func mayEdit(_ words: FriendChapterPage.Words) -> Bool {
        words.writer == .me && mayWrite && !takingOut.contains(words.id)
            && !unsent.contains { $0.record == words.id && $0.state == .unanswered }
    }

    public func mayTakeOut(_ photo: FriendChapterPage.Photo) -> Bool {
        photo.look == .picture && photo.addedBy == .me && !takingOut.contains(photo.id)
    }

    // MARK: Following the chapter

    /// After each whole read.
    func read(_ reading: FriendChapterReading) {
        show(reading)
        guard !isSettled else { return }
        isSettled = true
        // What may have gone out before the page was opened.
        run { await self.settle() }
    }

    /// Also how the chapter was seen before, while it can't be read.
    func show(_ reading: FriendChapterReading?) {
        let me = sender.account
        mayWrite = reading.map { $0.writers[me]?.after(.post, by: me, writer: me, starter: $0.starter) != nil } ?? false
        load()
    }

    /// What the files on this device say. If they can't be read now, what was
    /// shown stays.
    func load() {
        guard isOpen, let contents = try? writing.contents(), let notes = try? sender.notes() else { return }
        let open = Set(notes.filter { $0.kind == .post }.flatMap(\.words).map(\.submissionID))
        let reading = page?.reading
        var found: [Unsent] = []
        // Those in a field on the page are seen there.
        for entry in contents.entries.reversed() where !fields.contains(where: { $0.isInline && !$0.isLeft && $0.entryID == entry.id }) {
            guard let shown = unsent(entry, open: open, in: reading) else { continue }
            if settled(shown, entry, in: reading) { continue }
            found.append(shown)
        }
        guard found != unsent else { return }
        unsent = found
        page?.showAgain()
    }

    private func unsent(_ entry: MyWriting.Entry, open: Set<String>, in reading: FriendChapterReading?) -> Unsent? {
        let last = entry.submissions.last
        guard (last?.place ?? entry.draft?.place)?.chapterID == zoneName else { return nil }
        func words(_ state: Unsent.State, _ text: String, _ place: MyWriting.Place, _ record: String?, _ replacing: String?) -> Unsent {
            Unsent(
                id: entry.id, text: text, photo: place.photoID.flatMap(FriendPhotoID.init(name:)), record: replacing == nil ? nil : record,
                state: state, replacing: replacing
            )
        }
        if let last, last.outcome == .notKnown, open.contains(last.id) {
            return last.isBrought == true ? nil : words(.unanswered, last.text, last.place, last.record, last.replacing)
        }
        // Its field is closed, and the words are still on their way.
        if fields.contains(where: { $0.isLeft && $0.entryID == entry.id }) {
            if let draft = entry.draft { return words(.unanswered, draft.text, draft.place, draft.record, draft.replacing) }
            if let last { return words(.unanswered, last.text, last.place, last.record, last.replacing) }
        }
        let isOpenEnd = Self.isOpenEnd(last)
        let state: Unsent.State = last?.outcome == .notKnown ? .notThere : .notAdded
        if let draft = entry.draft {
            // A draft waits in its field, unless there is none any more.
            guard isOpenEnd || !hasField(draft, in: reading) else { return nil }
            return words(isOpenEnd ? state : .notAdded, draft.text, draft.place, draft.record, draft.replacing)
        }
        guard isOpenEnd, let last else { return nil }
        return words(state, last.text, last.place, last.record, last.replacing)
    }

    /// Sent, not there, and the person hasn't decided about it.
    private static func isOpenEnd(_ last: MyWriting.Submission?) -> Bool {
        last.map { $0.outcome != .added && $0.isBrought != true && $0.isSetAside != true } ?? false
    }

    private func hasField(_ draft: MyWriting.Draft, in reading: FriendChapterReading?) -> Bool {
        guard let reading else { return true }
        if let record = draft.record {
            return reading.entries.contains { $0.name == record } || reading.unavailable.contains { $0.name == record }
        }
        guard let photo = draft.place.photoID.flatMap(FriendPhotoID.init(name:)) else { return true }
        return reading.state(of: photo) != .removed
    }

    /// The very same words stand in the chapter: then nothing is open.
    private func settled(_ shown: Unsent, _ entry: MyWriting.Entry, in reading: FriendChapterReading?) -> Bool {
        guard shown.state != .unanswered, let reading, let last = entry.submissions.last,
              let record = entry.draft == nil ? last.record : shown.record,
              reading.entries.contains(where: { $0.name == record && $0.writer == reading.me && $0.text == shown.text }) else { return false }
        do {
            if entry.draft == nil, last.outcome == .notKnown {
                try writing.settle(submissionID: last.id, id: entry.id, wasAdded: true)
            } else {
                try writing.keepUnsent(id: entry.id, isSetAside: true)
            }
            return true
        } catch { return false }
    }

    private func settle() async {
        guard let notes = try? sender.notes(), !notes.isEmpty else { return }
        await finish(notes)
        load()
        await page?.refresh()
    }

    /// Finds out about them. Sends no words.
    private func finish(_ notes: [FriendAction]) async {
        for note in notes where !Task.isCancelled {
            guard note.kind == .post else {
                _ = await sender.finishTakingOut(note)
                continue
            }
            if case .added(let notThereNow) = await sender.finish(note) { found(note.words.filter { !notThereNow.contains($0.record) }) }
        }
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
    }

    /// The person asks what became of it.
    public func check(_ words: Unsent) async {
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
        if let index = held.firstIndex(where: { $0.place == place && $0.record == nil && !isInField($0.entryID) }) {
            return held.remove(at: index).again(isInline: isInline)
        }
        let waiting = try? writing.contents().entries.first { entry in
            guard let draft = entry.draft, draft.record == nil, draft.place == place else { return false }
            return !Self.isOpenEnd(entry.submissions.last) && !isInField(entry.id)
        }
        return FriendWordsEditor(
            model: self, id: waiting?.id ?? UUID().uuidString, place: place, text: waiting?.draft?.text ?? "", isKept: waiting != nil,
            isInline: isInline
        )
    }

    /// The person's own words in the chapter.
    public func edit(_ words: FriendChapterPage.Words) {
        guard editor == nil, mayEdit(words), let entry = page?.reading?.entries.first(where: { $0.name == words.id }) else { return }
        if let index = held.firstIndex(where: { $0.record == words.id }) { return open(held.remove(at: index).again(isInline: false)) }
        if let shown = unsent.first(where: { $0.record == words.id }) { return open(shown) }
        let known = known(words.id)
        let draft = known?.draft?.record == words.id ? known?.draft : nil
        open(FriendWordsEditor(
            model: self, id: known?.id ?? Self.id(of: words.id, in: zoneName), place: place(of: entry), text: draft?.text ?? entry.text,
            isKept: draft != nil, record: words.id, original: draft?.replacing ?? entry.text, now: entry.text
        ))
    }

    /// Words that aren't in the chapter, to go on writing.
    public func open(_ words: Unsent) {
        guard editor == nil, words.state != .unanswered, !isInField(words.id) else { return }
        if let index = held.firstIndex(where: { $0.entryID == words.id }) { return open(held.remove(at: index).again(isInline: false)) }
        open(field(for: words))
    }

    private func field(for words: Unsent) -> FriendWordsEditor {
        let place = MyWriting.Place(chapterID: zoneName, photoID: words.photo?.name)
        let entry = page?.reading?.entries.first { $0.name == words.record }
        let isGone = isGone(words)
        return FriendWordsEditor(
            model: self, id: words.id, place: place, text: words.text, isKept: true, wasTried: true,
            record: isGone ? nil : words.record, original: isGone ? nil : words.replacing, now: entry?.text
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
        guard isOpen, mayTryAgain(words), editor == nil, !isInField(words.id) else { return }
        // Newer than the row, if this device couldn't store it.
        guard !held.contains(where: { $0.entryID == words.id }) else { return open(words) }
        let field = field(for: words)
        guard field.stage == .writing, !isGone(words) else { return open(field) }
        fields.append(field)
        await field.send()?.value
        guard !field.isDone else { return }
        fields.removeAll { $0 === field }
        // Another field may be open by now. Then the words wait in their row.
        if isOpen, editor == nil { open(field) } else { field.leave() }
    }

    private func open(_ editor: FriendWordsEditor) {
        guard isOpen, self.editor == nil, !isInField(editor.entryID) else { return }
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
    func letGo(_ editor: FriendWordsEditor) {
        fields.removeAll { $0 === editor }
        if self.editor === editor { self.editor = nil }
    }

    /// It can't be stored now: it stays in memory for the next opening.
    func hold(_ editor: FriendWordsEditor) {
        letGo(editor)
        held.append(editor)
    }

    func known(_ record: String) -> MyWriting.Entry? {
        try? writing.contents().entries.first { entry in
            entry.draft?.record == record || entry.submissions.contains { $0.record == record }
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

    /// One's own photo, or one's own words, after the person confirmed it.
    /// Others' words under the photo stay.
    public func takeOut(_ name: String) {
        guard isOpen, takingOut.insert(name).inserted else { return }
        trouble = nil
        run { await self.takeOutNow(name) }
    }

    private func takeOutNow(_ name: String) async {
        var why: FriendSendTrouble?
        var isKnown = false
        defer { takingOut.remove(name) }
        do {
            let outcome: FriendTakeOutOutcome
            if let note = try sender.notes().first(where: { $0.targets.contains(name) }) {
                outcome = await sender.finishTakingOut(note)
            } else {
                // A change of these words may still be on its way.
                await finish(try sender.notes().filter { $0.words.contains { $0.record == name } })
                let seen = try await sender.read()
                if let entry = seen.reading.entries.first(where: { $0.name == name }) {
                    guard entry.writer == sender.account else { throw FriendNotTakenOut.notYours }
                    try writing.keepCopy(
                        entry.text, id: known(name)?.id ?? Self.id(of: name, in: zoneName), place: place(of: entry), record: name,
                        writtenAt: entry.created
                    )
                }
                let isThere = seen.reading.names.contains(name)
                outcome = isThere ? try await sender.takeOut([name], seen: seen) : .takenOut
            }
            switch outcome {
            case .takenOut:
                isKnown = true
                // With the words, a change of them that never got there.
                if let entry = known(name) { try? writing.keepUnsent(id: entry.id, isSetAside: true) }
                page?.showAgain { $0.without([name]) }
            case .notKnown(_, let trouble), .mayStillAppear(let trouble): why = trouble
            case .outdated: isKnown = true
            }
        } catch is CancellationError {
            isKnown = true
        } catch {
            why = FriendSendTrouble(error)
        }
        load()
        if !isKnown, isOpen, !Task.isCancelled { trouble = Trouble(name: name, why: why) }
        await page?.refresh()
    }

    // MARK: Work

    /// One after another: one post must be settled before the next.
    @discardableResult
    func run(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID(), before = last
        isWorking = true
        let task = Task { [weak self] in
            await before?.value
            await work()
            guard let self else { return }
            // Also for a field that closed while it was sending.
            self.load()
            self.tasks[id] = nil
            self.isWorking = !self.tasks.isEmpty
        }
        tasks[id] = task
        last = task
        return task
    }

    /// The page closed: what wasn't sent isn't sent any more, and what was
    /// typed is kept for the account that typed it.
    func close() {
        guard isOpen else { return }
        closeEditor()
        isOpen = false
        for task in tasks.values { task.cancel() }
    }
}
