// high-risk: sharing: one field in which a person writes for a chapter with friends, from the first letter to the answer
import Foundation
import Observation

/// One opening of the field for words: new ones, or a change of the person's
/// own. What is typed is kept on this device while they type, before it is
/// sent and when the field closes.
@MainActor
@Observable
public final class FriendWordsEditor: Identifiable {
    public enum Stage: Equatable, Sendable {
        case writing
        case sending
        /// These words were changed elsewhere, to what is said here.
        case compare(inChapter: String)
        /// The iCloud storage of whoever started the chapter is full.
        /// `mayTryAgain`: the words are surely not in the chapter.
        case full(mayTryAgain: Bool)
    }

    /// Changed by typing only. Set from here it would break the system's undo.
    public var text: String { didSet { if text != oldValue { textChanged() } } }
    public private(set) var stage = Stage.writing
    /// The words couldn't be stored on this device, so they weren't sent.
    public private(set) var isNotKept = false
    /// Nothing is left to do here: the field goes away, or becomes empty.
    public private(set) var isDone = false
    /// The words in the chapter that these replace; nil for new ones.
    public private(set) var record: String?
    public let isOverPhoto: Bool

    let place: MyWriting.Place
    private let entryID: String
    /// What `record` said when the person began, or last saw it.
    private var original: String?
    private var isKept: Bool
    private let wasTried: Bool
    /// As they went out. An input method may still finish a word after that.
    private var sent = ""
    private let model: FriendWritingModel
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var sending: Task<Void, Never>?

    /// - Parameters:
    ///   - isKept: `text` is on this device already, as this piece of writing.
    ///   - wasTried: the page shows these words as not added.
    ///   - now: what `record` says in the chapter now.
    init(
        model: FriendWritingModel, id: String, place: MyWriting.Place, text: String, isKept: Bool, wasTried: Bool = false,
        record: String? = nil, original: String? = nil, now: String? = nil, isOverPhoto: Bool
    ) {
        self.model = model
        entryID = id
        self.place = place
        self.text = text
        self.isKept = isKept
        self.wasTried = wasTried
        self.record = record
        self.original = original
        self.isOverPhoto = isOverPhoto
        if let now, let original, now != original, now != text { stage = .compare(inChapter: now) }
    }

    public var photo: FriendPhotoID? { place.photoID.flatMap(FriendPhotoID.init(name:)) }
    private var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isUnchanged: Bool { record != nil && text == original }
    public var maySend: Bool {
        // New words can't go under a photo that was taken out.
        guard !isBlank, !isDone, record != nil || photo.map(model.isGone) != true else { return false }
        return stage == .writing || stage == .full(mayTryAgain: true)
    }

    // MARK: Keeping

    private func textChanged() {
        guard !isDone, stage != .sending else { return }
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.keep()
        }
    }

    /// Right now: the app goes to the background, or the iPhone may be locked.
    @discardableResult
    public func keep() -> Bool {
        stopSaving()
        guard !isDone, stage != .sending, !isBlank, isKept || !isUnchanged else { return true }
        do {
            try model.writing.keepDraft(text, id: entryID, place: place, record: record, replacing: original)
            isKept = true
            isNotKept = false
        } catch { isNotKept = true }
        return !isNotKept
    }

    /// A save that comes later would bring the draft back.
    private func stopSaving() {
        saving?.cancel()
        saving = nil
    }

    /// The field closes. What is on its way and wasn't sent yet isn't sent any
    /// more; words the person emptied, or put back as they were, are let go.
    public func leave() {
        stopSaving()
        guard !isDone else { return }
        if stage == .sending {
            sending?.cancel()
            return
        }
        if case .full = stage {
            // Kept as they were sent.
        } else if isBlank || isUnchanged {
            if isKept { letGo() }
        } else if !keep() {
            model.hold(self)
            return
        }
        isDone = true
        model.load()
    }

    private func letGo() {
        do {
            // Once tried, they stay under what the person wrote.
            if wasTried {
                try model.writing.keepUnsent(id: entryID, isSetAside: true)
            } else {
                try model.writing.discardDraft(id: entryID)
            }
        } catch {}
    }

    /// Opened again after `leave` couldn't store it.
    func again(_ isOverPhoto: Bool) -> FriendWordsEditor {
        FriendWordsEditor(
            model: model, id: entryID, place: place, text: text, isKept: isKept, wasTried: wasTried, record: record, original: original,
            isOverPhoto: isOverPhoto
        )
    }

    // MARK: Sending

    /// "Add to chapter", or "Done" for a change. Nil if there is nothing to
    /// send, or the words couldn't be stored first.
    @discardableResult
    public func send() -> Task<Void, Never>? {
        guard maySend else { return nil }
        if isUnchanged {
            end()
            return nil
        }
        guard keep() else { return nil }
        sent = text
        stage = .sending
        let task = model.run { await self.deliver() }
        sending = task
        return task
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
        do { try model.writing.keepUnsent(id: entryID, isSetAside: true) } catch {
            isNotKept = true
            return
        }
        end()
    }

    /// The person's words in the chapter go, after they confirmed it.
    public func deleteFromChapter() {
        guard let record, stage != .sending else { return }
        // What was typed last stays on this device, too.
        if !isUnchanged, !isBlank {
            guard keep() else { return }
            try? model.writing.keepUnsent(id: entryID, isSetAside: true)
        } else {
            stopSaving()
            if isKept { letGo() }
        }
        end()
        model.takeOut(record, isOverPhoto: isOverPhoto)
    }

    private func end() {
        if isUnchanged, isKept { letGo() }
        stopSaving()
        isDone = true
        model.isOver(self)
        model.load()
    }

    private func deliver() async {
        do {
            try await model.finishBefore(record)
            let seen = try await model.sender.read()
            guard let target = try target(in: seen.reading) else { return }
            let post = FriendPost(photos: [], words: [.init(writingID: entryID, text: sent, target: target)])
            await took(try await model.sender.post(post, seen: seen))
        } catch {
            switch error {
            case let trouble as MyWriting.Trouble where trouble != .closed: couldNotKeep()
            case FriendJournal.Trouble.disk: couldNotKeep()
            default: await notAdded()
            }
        }
    }

    private func couldNotKeep() {
        stage = .writing
        isNotKept = true
    }

    /// Nil if there is something to show first, or nothing to do.
    private func target(in chapter: FriendChapterReading) throws -> FriendPost.Words.Target? {
        guard let record else {
            guard let photo else { return .newInChapter }
            guard chapter.state(of: photo) != .removed else { throw FriendNotSent.photoGone }
            return .newUnder(photo)
        }
        guard let entry = chapter.entries.first(where: { $0.name == record }) else { throw FriendNotSent.entryGone }
        if entry.text == sent {
            // Changed to the same on another device.
            try model.writing.keepUnsent(id: entryID, isSetAside: true)
            model.landed(entry)
            end()
            return nil
        }
        guard entry.text == original else {
            stage = .compare(inChapter: entry.text)
            return nil
        }
        return .edit(record)
    }

    private func took(_ outcome: FriendPostOutcome) async {
        switch outcome {
        case .added(let notThereNow):
            let kept = try? model.writing.contents().entries.first { $0.id == entryID }?.submissions.last
            if let record = kept?.record, !notThereNow.contains(record) {
                if text != sent { try? model.writing.keepDraft(text, id: entryID, place: place, record: record, replacing: sent) }
                model.landed(.init(
                    name: record, writer: model.sender.account, text: sent, place: photo.map { .photo($0) } ?? .chapter,
                    created: model.page?.reading?.entries.first { $0.name == record }?.created ?? Date()
                ))
            }
            end()
            await model.page?.refresh()
            if record == nil { model.lookFor(photo) }
        case .notThere(_, let why):
            if why == .storageFull {
                stage = .full(mayTryAgain: true)
            } else if let now = await changedElsewhere() {
                stage = .compare(inChapter: now)
                keep()
            } else {
                await over()
            }
        case .notKnown(_, let why):
            if why == .storageFull {
                stage = .full(mayTryAgain: false)
                model.load()
            } else {
                await over()
            }
        case .outdated: end()
        }
    }

    private func changedElsewhere() async -> String? {
        guard let record, let seen = try? await model.sender.read(),
              let entry = seen.reading.entries.first(where: { $0.name == record }), entry.text != original, entry.text != sent else { return nil }
        return entry.text
    }

    /// Nothing was sent. The page shows the words as not added.
    private func notAdded() async {
        if text != sent { try? model.writing.keepDraft(text, id: entryID, place: place, record: record, replacing: original) }
        try? model.writing.keepUnsent(id: entryID, isSetAside: false)
        await over()
    }

    private func over() async {
        end()
        await model.page?.refresh()
    }
}
