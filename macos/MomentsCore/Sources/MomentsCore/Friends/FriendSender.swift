// high-risk: sharing: sends words and photos to a friend chapter once and says what became of them
import Foundation

/// Adds one person's words and photos to a chapter: sends once, makes sure
/// that an unanswered request can't land any more, reads, then speaks.
///
/// Every post changes the writer's record in the same request, quoting the
/// version the person saw. Settling quotes the same old version, so of the
/// two only one can win. Nothing is ever sent a second time.
///
/// One for a chapter in the whole app, or one screen would settle what
/// another is still sending.
@MainActor
public final class FriendSender<Source: FriendChapterSource, Sink: FriendChapterSink> {
    /// Records in one request, with the writer's own.
    public nonisolated static var mostRecords: Int { 400 }

    public let zone: FriendChapterZone
    public let account: String
    let journal: FriendJournal
    public let writing: MyWriting
    let source: Source
    let sink: Sink
    /// Actions that a call is working on now.
    var busy: Set<String> = []

    /// - Parameter account: the verified account that `journal` and `writing`
    ///   were opened for.
    public init(zone: FriendChapterZone, account: String, journal: FriendJournal, writing: MyWriting, source: Source, sink: Sink) {
        self.zone = zone
        self.account = account
        self.journal = journal
        self.writing = writing
        self.source = source
        self.sink = sink
    }

    /// Sends what the person confirmed while they saw `seen`. When it throws,
    /// nothing was sent.
    /// - Parameter lastCheck: whatever must still be true. Nothing waits
    ///   between its return and the request; when it throws, nothing is sent.
    public func post(
        _ post: FriendPost, seen: FriendWholeChapter, lastCheck: () async throws -> Void = {}
    ) async throws -> FriendPostOutcome {
        let (action, saves, texts) = try plan(post, seen: seen)
        let request = try sink.request(saves)
        guard try await source.account() == account else { throw FriendNotSent.wrongAccount }
        try Task.checkCancellation()
        try await lastCheck()
        try Task.checkCancellation()

        try journal.begin(action)
        do {
            for (words, item) in zip(action.words, texts) {
                try writing.keepSubmission(
                    item.text, submissionID: words.submissionID, id: words.entryID, place: item.place,
                    record: words.record, replacing: item.replacing, isBrought: item.isBrought
                )
            }
        } catch {
            // Not sent, so there is nothing to find out. If that can't be
            // noted either, the note stays, and `finish` notes it.
            if noteWords(of: action, wasAdded: false) { try? journal.end(action) }
            throw error
        }

        busy.insert(action.id)
        defer { busy.remove(action.id) }
        return await speaking(action, mayStillAppear: true) {
            let answer = try await journal.waiting(for: action) { await sink.send(request) }
            if answer.saved(all: action.records + [writerName]) {
                return end(action, .added(notThereNow: []), wasAdded: true)
            }
            // Refused for its old version: that is used up already.
            let isUsedUp = answer.records[writerName] == .refused(.conflict)
            return await settle(action, isUsedUp: isUsedUp, first: answer.trouble)
        }
    }

    /// Finds out what became of a post that is still in the journal, after a
    /// restart or when the person asks. Sends none of its contents.
    public func finish(_ action: FriendAction) async -> FriendPostOutcome {
        guard action.kind == .post, action.person == account, action.zone == zone else { return .outdated }
        guard busy.insert(action.id).inserted else { return .notKnown(mayStillAppear: true, why: nil) }
        defer { busy.remove(action.id) }
        if action.phase == .settled { return await read(action, wasNever: false, first: nil) }
        return await settle(action, isUsedUp: false, first: nil)
    }

    // MARK: Steps

    private var writerName: String { FriendRecordName.writer(account: account, zoneName: zone.zoneName) }

    /// Uses up the version that the unanswered request quotes, so that it
    /// can't land any more.
    private func settle(_ action: FriendAction, isUsedUp: Bool, first: FriendSendTrouble?) async -> FriendPostOutcome {
        await speaking(action, mayStillAppear: true, first) {
            var wasNever = false
            if !isUsedUp {
                try Task.checkCancellation()
                let starter = zone.database == .privateDatabase ? account : zone.zoneOwnerName
                guard let old = action.writer, let next = old.writing?.after(.settle, by: account, writer: account, starter: starter),
                      let request = try? sink.request([writerSave(next, over: old.systemFields)]) else {
                    return .notKnown(mayStillAppear: true, why: first ?? .ownFiles)
                }
                guard try await journal.waiting(for: action, { try await source.account() }) == account else {
                    throw FriendSendTrouble.wrongAccount
                }
                let answer = try await journal.waiting(for: action) { await sink.send(request) }
                switch answer.records[writerName] {
                // The old version was still the newest: nothing had landed.
                case .saved:
                    wasNever = true
                    // Kept now, in case the read fails. An edit waits for
                    // it: the same words may stand there all the same.
                    if !action.isEdit { noteWords(of: action, wasAdded: false) }
                // Somebody used it up: the post itself, another device, a
                // departure, or an earlier try to settle.
                case .refused(.conflict): break
                // A record that is gone settles nothing.
                default:
                    return .notKnown(mayStillAppear: true, why: .telling([first, answer.trouble].compactMap { $0 }))
                }
            }
            return await read(try journal.advance(action, to: .settled), wasNever: wasNever, first: first)
        }
    }

    private func read(_ action: FriendAction, wasNever: Bool, first: FriendSendTrouble?) async -> FriendPostOutcome {
        await speaking(action, mayStillAppear: false, first) {
            // One of its own, so that no other read can drop it.
            let reader = FriendChapterReader(zone: zone, account: account, source: source)
            let chapter = try await journal.waiting(for: action) { try await reader.read() }.reading
            let isMarked = action.mark != nil && chapter.writers[account]?.mark == action.mark
            guard let standing = try standing(of: action, in: chapter) else {
                return .notKnown(mayStillAppear: false, why: first)
            }
            // `plan` makes a new name for every new entry, so one of them proves
            // the whole. A photo's name comes from outside and might be used
            // again, so it counts only where there are no words.
            let proof = action.words.isEmpty ? action.records : action.words.map(\.record)
            let isThere = if action.isEdit {
                // The same words from another device are what was wanted, too.
                isMarked || !standing.isEmpty
            } else {
                !wasNever && (isMarked || !Self.names(in: chapter).isDisjoint(with: proof))
            }
            if isThere {
                return end(action, .added(notThereNow: Set(action.records).subtracting(standing)), wasAdded: true)
            }
            return end(action, .notThere(wasNever: wasNever, why: first), wasAdded: wasNever ? false : nil)
        }
    }

    static func names(in chapter: FriendChapterReading) -> Set<String> {
        chapter.names
    }

    /// The records of the action that stand in the chapter as they were sent,
    /// as far as they could be read. Nil if that decides and can't be told.
    private func standing(of action: FriendAction, in chapter: FriendChapterReading) throws -> Set<String>? {
        var standing = Self.names(in: chapter).intersection(action.records)
        guard !action.words.isEmpty, !standing.isEmpty else { return standing }
        let mine = try writing.contents().entries
        for words in action.words where standing.contains(words.record) {
            let piece = mine.first { $0.id == words.entryID }
            // The person let these go, and nobody has to be told about them.
            // Without this the note would never end and stop every later post.
            if words.isEdit, piece.map({ !$0.submissions.contains { $0.id == words.submissionID } }) ?? !writing.hasFile(words.entryID) {
                standing.remove(words.record)
                continue
            }
            let isUnread = chapter.unavailable.contains { $0.name == words.record && $0.reason == .notRead }
            let sent = piece?.submissions.first { $0.id == words.submissionID }?.text
            if isUnread || sent == nil {
                // An edited entry was there before, so its name proves nothing.
                if words.isEdit { return nil }
            } else if chapter.entries.first(where: { $0.name == words.record })?.text != sent {
                standing.remove(words.record)
            }
        }
        return standing
    }

    /// Notes the end. If a file can't be written, the note stays, and
    /// `finish` comes to the same end.
    private func end(_ action: FriendAction, _ outcome: FriendPostOutcome, wasAdded: Bool?) -> FriendPostOutcome {
        if let wasAdded, !noteWords(of: action, wasAdded: wasAdded) { return outcome }
        if case .notThere(let wasNever, _) = outcome {
            do { try journal.noteNotAdded(action, texts: try broughtWords(of: action), wasNever: wasNever) } catch { return outcome }
        }
        try? journal.end(action)
        return outcome
    }

    /// The records of those that came from the library.
    private func broughtWords(of action: FriendAction) throws -> [String] {
        guard !action.words.isEmpty, !action.isEdit else { return [] }
        let brought = Set(try writing.contents().entries.flatMap(\.submissions).filter { $0.isBrought == true }.map(\.id))
        return action.words.filter { brought.contains($0.submissionID) }.map(\.record)
    }

    /// False if it should be tried again. Words whose file is gone or damaged
    /// have nothing to note.
    @discardableResult
    private func noteWords(of action: FriendAction, wasAdded: Bool) -> Bool {
        var isDone = true
        for words in action.words {
            do { try writing.settle(submissionID: words.submissionID, id: words.entryID, wasAdded: wasAdded) } catch {
                if error as? MyWriting.Trouble != .notReadable { isDone = false }
            }
        }
        return isDone
    }

    /// Once something may have been sent, an error is never the answer.
    private func speaking(
        _ action: FriendAction, mayStillAppear: Bool, _ first: FriendSendTrouble? = nil,
        _ work: () async throws -> FriendPostOutcome
    ) async -> FriendPostOutcome {
        do { return try await work() } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(mayStillAppear: mayStillAppear, why: .telling([first, trouble].compactMap { $0 }))
        }
    }

    // MARK: The request

    private struct Text {
        let text: String
        let place: MyWriting.Place
        let replacing: String?
        let isBrought: Bool
    }

    private func writerSave(_ writing: FriendWriting, over old: Data) -> FriendSave {
        FriendSave(type: "Trip", name: writerName, systemFields: old, fields: ["name": .string(writing.stored)])
    }

    private func plan(_ post: FriendPost, seen: FriendWholeChapter) throws -> (FriendAction, [FriendSave], [Text]) {
        let chapter = seen.reading
        guard chapter.me == account, let writing = chapter.writers[account], let old = seen.systemFields[writerName],
              let next = writing.after(.post, by: account, writer: account, starter: chapter.starter) else { throw FriendNotSent.notOpen }
        guard !post.photos.isEmpty || !post.words.isEmpty else { throw FriendNotSent.empty }
        guard post.photos.count + post.words.count < Self.mostRecords,
              FriendPostLimit.measured.allows(post.photos.map(\.picture)) else { throw FriendNotSent.tooMany }
        guard post.photos.allSatisfy({ $0.id.period == writing.period }) else { throw FriendNotSent.oldPhotoNames }

        var saves = post.photos.map {
            FriendSave(type: "PreviewAsset", name: $0.id.name, systemFields: nil, fields: ["preview": .asset($0.picture)])
        }
        let present = Self.names(in: chapter)
        guard post.photos.allSatisfy({ !present.contains($0.id.name) }) else { throw FriendNotSent.sameTwice }
        var words: [FriendAction.Words] = [], texts: [Text] = []
        for item in post.words {
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FriendNotSent.empty }
            var save = FriendSave(type: "Memory", name: FriendRecordName.newEntry(), systemFields: nil, fields: ["text": .string(item.text)])
            var photo: FriendPhotoID?
            var isEdit = false, replacing: String?
            switch item.target {
            case .newInChapter: break
            case .newUnder(let id):
                guard post.photos.contains(where: { $0.id == id }) || chapter.state(of: id) != .removed else { throw FriendNotSent.photoGone }
                photo = id
            case .edit(let name):
                guard post.photos.count + post.words.count == 1 else { throw FriendNotSent.editNotAlone }
                guard let entry = chapter.entries.first(where: { $0.name == name }), entry.writer == account,
                      let version = seen.systemFields[name] else { throw FriendNotSent.entryGone }
                save.name = name
                save.systemFields = version
                if case .photo(let id) = entry.place { photo = id }
                isEdit = true
                replacing = entry.text
            }
            if let photo { save.fields["mediaID"] = .reference(photo.name) }
            saves.append(save)
            words.append(.init(record: save.name, entryID: item.writingID, submissionID: item.submissionID, isEdit: isEdit))
            texts.append(Text(
                text: item.text, place: .init(chapterID: zone.zoneName, photoID: photo?.name), replacing: replacing, isBrought: item.isBrought
            ))
        }
        guard Set(saves.map(\.name)).count == saves.count else { throw FriendNotSent.sameTwice }
        let action = FriendAction(
            .post, in: zone, person: account, period: writing.period, records: saves.map(\.name),
            writer: .init(systemFields: old, writing: writing), mark: next.mark, words: words
        )
        return (action, saves + [writerSave(next, over: old)], texts)
    }
}

extension FriendAction {
    /// It replaces words that stood there already, and does nothing else.
    var isEdit: Bool { words.contains(where: \.isEdit) }
}
