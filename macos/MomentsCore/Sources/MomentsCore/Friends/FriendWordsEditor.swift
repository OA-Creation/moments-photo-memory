// high-risk: sharing: one field in which a person writes for a chapter with friends, from the first letter to the answer
import Foundation
import Observation

/// The system's field on the screen. While an input method composes a word,
/// the field shows letters that its binding gets late, in part or never.
@MainActor
public protocol FriendWordsScreen: AnyObject {
    /// False once it is taken off the screen: what it says then counts no more.
    var isOnScreen: Bool { get }
    /// All it shows, also letters that are still being composed. Nil if that
    /// can't be told.
    var shown: String? { get }
}

/// One opening of the field for words: new ones, or a change of the person's
/// own. It shows and sends; the words themselves belong to `MyWriting`, which
/// gets every change of the text at once, in every stage and also after the
/// field closed. So nothing here has to carry words over from one stage, or
/// from one answer, to the next.
@MainActor
@Observable
public final class FriendWordsEditor: Identifiable, MyWritingField {
    public enum Stage: Equatable, Sendable {
        case writing
        case sending
        /// These words were changed elsewhere, to what is said here.
        case compare(inChapter: String)
        /// The iCloud storage of whoever started the chapter is full, and
        /// what is known of the words.
        case full(FriendWritingModel.Unsent.State)
    }

    /// For the system's field only, which changes it by typing. `words` says
    /// what the person wrote.
    ///
    /// Each time SwiftUI draws the field again it puts this text into it, also
    /// over letters that are being composed. So it is never older than what
    /// the field shows (`follow`): whatever draws the field, there is nothing
    /// to put back.
    public var text: String { didSet { if text != oldValue { textChanged() } } }
    /// What the field shows, or showed last: this is kept and sent.
    public private(set) var words: String
    public private(set) var stage = Stage.writing
    /// The words couldn't be stored on this device, so they weren't sent.
    public var isNotKept: Bool { wasRefused || model.writing.isRefused(entryID) }
    /// Nothing is left to do here: the field goes away, or becomes empty.
    public private(set) var isDone = false
    /// The words in the chapter that these replace; nil for new ones.
    public var record: String? { isNew ? nil : base }
    /// Also if the page says that they were taken out: then the text would be
    /// new words, unless they turn out to stand there when it is sent.
    private let base: String?
    private var isNew: Bool
    /// It stands on the page itself, not in a sheet.
    let isInline: Bool

    let place: MyWriting.Place
    private(set) var entryID: String
    /// What `base` said when the person began, or last saw it.
    private var original: String?
    /// The attempt with which they went out last.
    private var submissionID: String?
    /// What was to be sent couldn't be noted first.
    private var wasRefused = false
    private let model: FriendWritingModel
    /// Closed while its words were on their way.
    private(set) var isLeft = false
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private weak var screen: (any FriendWordsScreen)?
    @ObservationIgnored private var hadScreen = false
    /// It said once what it shows. If it can't any more, it is going away.
    @ObservationIgnored private var hasSpoken = false
    /// The field itself said what it showed when a button was pressed.
    @ObservationIgnored private var saidAll = false
    /// It did when it closed. No later word is from the person.
    @ObservationIgnored private var hasAll = false
    /// Nobody can type while the words are on their way, or wait for an answer.
    private var isOff: Bool { stage != .writing && saidAll }

    /// - Parameters:
    ///   - id: the piece of writing in `MyWriting`, a new one or one there.
    ///   - isGone: the page doesn't have `record` any more.
    ///   - now: what `record` says in the chapter now.
    init(
        model: FriendWritingModel, id: String, place: MyWriting.Place, text: String, record: String? = nil, original: String? = nil,
        isGone: Bool = false, now: String? = nil, isInline: Bool = false
    ) {
        self.model = model
        entryID = id
        self.place = place
        self.text = text
        words = text
        base = record
        isNew = record == nil || isGone
        self.original = original
        self.isInline = isInline
        if let now, let original, now != original, now != text { stage = .compare(inChapter: now) }
        model.writing.take(id, for: self)
    }

    public var photo: FriendPhotoID? { place.photoID.flatMap(FriendPhotoID.init(name:)) }
    var isInUse: Bool { !isDone && (!isLeft || stage == .sending && sending?.isCancelled == false) }
    private var isBlank: Bool { words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isUnchanged: Bool { record != nil && words == original }
    public var maySend: Bool {
        // New words can't go under a photo that was taken out.
        guard !isBlank, !isDone, record != nil || photo.map(model.isGone) != true else { return false }
        if case .full(let state) = stage { return state != .unanswered }
        return stage == .writing
    }
    /// A full iCloud, and nobody knows whether the words got in before.
    public var mayCheck: Bool { !isDone && stage == .full(.unanswered) }

    // MARK: Keeping

    /// Words that were left only on this device are a draft again from the
    /// moment the field opens with them.
    func beginAgain() { report() }

    public func attach(_ screen: any FriendWordsScreen) {
        self.screen = screen
        hadScreen = true
        hasSpoken = false
    }

    /// The field shows something else, whether or not its binding says so.
    public func screenChanged() {
        guard !isLeft, !isDone, !isOff, let screen, screen.isOnScreen, let shown = screen.shown else { return }
        hasSpoken = true
        follow(shown)
    }

    /// An input method may finish a word when the button was pressed already,
    /// and also when the field is closed.
    private func textChanged() {
        guard !hasAll, !isOff else { return }
        var isThere = !isLeft && !isDone && (!hadScreen || screen?.isOnScreen == true)
        let shown = isThere ? screen?.shown : nil
        if shown != nil { hasSpoken = true } else if hasSpoken { isThere = false }
        let now = shown ?? text
        // A field that goes away may give up what it was composing. The
        // person didn't delete that.
        guard isThere || now.count >= words.count else { return }
        follow(now)
    }

    private func follow(_ now: String) {
        let isNew = now != words
        if isNew { words = now }
        // Also if only the binding got something else.
        showWords()
        if isNew { report() }
    }

    /// A button is pressed, or the field goes: what it shows at this moment is
    /// what counts, and nothing that comes later. The input method is left
    /// alone: when its composing is ended here, the system takes the letters
    /// out and puts them in again, and SwiftUI puts back what the binding had.
    private func takeIn() {
        guard !isLeft, !isDone, !isOff else { return }
        let shown = screen?.isOnScreen == true ? screen?.shown : nil
        if let shown { follow(shown) }
        saidAll = shown != nil
        // The next field that shows these words begins with `text`.
        showWords()
    }

    private func report() {
        wasRefused = false
        entryID = model.writing.type(
            words, id: entryID, by: self, place: place, record: base, replacing: original, follows: submissionID
        )
        // A late word: the next moment may be the answer, or the last one.
        if stage != .writing || isDone { keep() }
        if isDone { model.load() }
    }

    /// Right now: the person leaves the field, the app goes to the background,
    /// or the iPhone may be locked.
    @discardableResult
    public func keep() -> Bool {
        screenChanged()
        model.writing.save()
        wasRefused = false
        return !isNotKept
    }

    /// The field closes. What is on its way and wasn't sent yet isn't sent any
    /// more; words the person emptied, or put back as they were, are let go.
    /// - Parameter stopsSending: false if the page stays and only shows
    ///   something else, such as the next photo.
    public func leave(stopsSending: Bool = true) {
        guard !isDone else { return }
        takeIn()
        if !isLeft { hasAll = saidAll }
        isLeft = true
        if stage == .sending {
            keep()
            if stopsSending { sending?.cancel() }
            model.load()
            return
        }
        if stage == .writing, isBlank || isUnchanged { letGo() }
        keep()
        end()
    }

    private func letGo() {
        // Another field may write this piece by now.
        if model.writing.isWritten(entryID, by: self) { try? model.writing.letGo(entryID) }
    }

    // MARK: Sending

    /// "Add to chapter", or "Done" for a change. Nil if there is nothing to
    /// send, or the words couldn't be stored first.
    @discardableResult
    public func send() -> Task<Void, Never>? {
        takeIn()
        guard maySend else { return nil }
        if isUnchanged {
            leave()
            return nil
        }
        guard keep() else { return nil }
        stage = .sending
        let task = model.run {
            await self.deliver()
            // Nobody sees any more what there is to choose or to say.
            if self.isLeft { self.leave() }
        }
        sending = task
        return task
    }

    /// `mayCheck`: looks what became of the words, and sends none.
    public func check() async {
        await model.run {
            guard self.mayCheck, self.keep() else { return }
            try? await self.model.finishBefore(self.base)
            let last = (try? self.model.writing.contents())?.entries.first { $0.id == self.entryID }?.submissions.last
            let isOpen = (try? self.model.sender.notes().contains { note in note.words.contains { $0.submissionID == last?.id } }) ?? true
            guard !isOpen else { return }
            if last?.outcome == .added {
                await self.over()
            } else {
                self.becomeFull(last?.outcome == .notKnown ? .notThere : .notAdded)
            }
        }.value
    }

    /// `compare`: the person's words take the place of those they now saw.
    public func useMine() {
        guard case .compare(let now) = stage else { return }
        original = now
        stage = .writing
        send()
    }

    /// `compare`: the chapter keeps its words, and these stay only here.
    public func keepTheirs() {
        guard case .compare = stage, keep() else { return }
        do { try setAside() } catch {
            wasRefused = true
            return
        }
        end()
    }

    /// One at a time in a chapter.
    public var mayDelete: Bool { record != nil && !isDone && stage == .writing && model.mayDelete }

    /// The person's words in the chapter go, after they confirmed it. What was
    /// typed last stays on this device. If another page is deleting by now,
    /// the field just stays.
    public func deleteFromChapter() {
        guard mayDelete, let record else { return }
        takeIn()
        hasAll = saidAll
        let hasMore = !isUnchanged && !isBlank
        guard !hasMore || keep() else {
            hasAll = false
            return
        }
        if !hasMore { letGo() }
        model.takeOut(record, with: model.entry(entryID))
        end()
    }

    /// The words stay only on this device, and nothing is open about them.
    private func setAside(isThere: Bool = false) throws {
        guard model.writing.isWritten(entryID, by: self) else { return }
        try model.writing.keepUnsent(id: entryID, isSetAside: true, isThere: isThere)
    }

    private func end() {
        isDone = true
        model.closed(self)
        model.load()
    }

    private func over() async {
        end()
        await model.page?.refresh()
    }

    private func deliver() async {
        do {
            try await model.finishBefore(base)
            let seen = try await model.sender.read()
            guard let target = try target(in: seen.reading) else { return }
            // What the field showed when the button was pressed. If it couldn't
            // say, also what was finished since; the rest follows this attempt.
            let post = FriendPost.Words(writingID: entryID, text: words, target: target)
            submissionID = post.submissionID
            guard keep() else { throw MyWriting.Trouble.other }
            await took(try await model.sender.post(FriendPost(photos: [], words: [post]), seen: seen), sent: post.text)
        } catch {
            switch error {
            case let trouble as MyWriting.Trouble where trouble != .closed: couldNotKeep()
            case FriendJournal.Trouble.disk: couldNotKeep()
            default: await notAdded()
            }
        }
    }

    /// The field has to show what is kept, and what goes out next. Its binding
    /// hears late of letters being composed, and may get something else while
    /// the field is off.
    private func showWords() { if text != words { text = words } }

    private func becomeFull(_ state: FriendWritingModel.Unsent.State) {
        showWords()
        stage = .full(state)
    }

    /// The field stays, and says so.
    private func couldNotKeep() {
        showWords()
        stage = .writing
        wasRefused = true
    }

    /// Nil if there is something to show first, or nothing to do.
    private func target(in chapter: FriendChapterReading) throws -> FriendPost.Words.Target? {
        // What the page had read may be older than the words.
        if let base, isNew, chapter.names.contains(base) { isNew = false }
        guard let record else {
            // The same piece of writing got there another way.
            let entry = try model.writing.contents().entries.first { $0.id == entryID }
            if let there = entry?.submissions.last(where: { $0.outcome == .added && $0.text == words })?.record,
               let found = chapter.entries.first(where: { $0.name == there && $0.text == words }) {
                try setAside(isThere: true)
                model.landed(found)
                end()
                return nil
            }
            guard let photo else { return .newInChapter }
            guard chapter.state(of: photo) != .removed else { throw FriendNotSent.photoGone }
            return .newUnder(photo)
        }
        guard let entry = chapter.entries.first(where: { $0.name == record }) else { throw FriendNotSent.entryGone }
        if entry.text == words {
            // Changed to the same on another device.
            try setAside(isThere: true)
            model.landed(entry)
            end()
            return nil
        }
        guard entry.text == original else {
            compare(with: entry)
            return nil
        }
        return .edit(record)
    }

    private func took(_ outcome: FriendPostOutcome, sent: String) async {
        switch outcome {
        case .added(let notThereNow):
            let entries = (try? model.writing.contents())?.entries
            let submission = entries?.flatMap(\.submissions).first { $0.id == submissionID }
            if let record = submission?.record, !notThereNow.contains(record) {
                model.landed(.init(
                    name: record, writer: model.sender.account, text: sent, place: photo.map { .photo($0) } ?? .chapter,
                    created: model.page?.reading?.entries.first { $0.name == record }?.created ?? Date()
                ))
            }
            await over()
            if record == nil { model.lookFor(photo) }
        case .notThere(let wasNever, let why):
            if why == .storageFull {
                becomeFull(wasNever ? .notAdded : .notThere)
            } else if let now = await changedElsewhere(sent) {
                compare(with: now)
            } else {
                await over()
            }
        case .notKnown(_, let why):
            if why == .storageFull {
                becomeFull(.unanswered)
                model.load()
            } else {
                await over()
            }
        case .outdated: end()
        }
    }

    /// The page behind the sheet shows them, too: the person may choose them,
    /// or just close.
    private func compare(with now: FriendChapterReading.Entry) {
        stage = .compare(inChapter: now.text)
        model.landed(now)
    }

    private func changedElsewhere(_ sent: String) async -> FriendChapterReading.Entry? {
        guard let record, let seen = try? await model.sender.read(),
              let entry = seen.reading.entries.first(where: { $0.name == record }), entry.text != original, entry.text != sent else { return nil }
        return entry
    }

    /// Nothing was sent. The page shows the words as not added.
    private func notAdded() async {
        if model.writing.isWritten(entryID, by: self) {
            // A draft alone would look as if nobody had wanted to add it.
            do { try model.writing.keepUnsent(id: entryID, isSetAside: false) } catch { return couldNotKeep() }
        }
        await over()
    }
}
