// high-risk: sharing: ends one person's stay in a friend chapter and deletes the photos of that stay
import Foundation

/// Why somebody's stay wasn't ended. Nothing was sent.
public enum FriendNotLeft: Error, Equatable, Sendable {
    case wrongAccount
    /// Whoever started the chapter can't leave it; they stop it.
    case isStarter
    /// Their writer's record can't be read or trusted, so nobody can tell
    /// which photos are theirs to go.
    case recordUnclear
    /// Only the starter can open a stay for them: they were removed, or never
    /// had a record.
    case needsStarter
    /// There is nothing to clean up after this person.
    case nothingToDo
    /// Something was sent with this look already, or the person isn't in it.
    case lookAgain
}

public enum FriendDepartureOutcome: Equatable, Sendable {
    /// The stay is over: they are out, and the photos of that stay are gone.
    /// Their words stay. `unclear` are photos that nobody can tell the maker
    /// of; if it isn't 0, don't say that all are gone.
    case done(unclear: Int)
    /// They are out, but photos of that stay may still be there: a guest who
    /// is out can't see or delete them, and without a readable record nobody
    /// can tell which they are. The starter can `tidy` or take them out one
    /// by one. Never say that they are gone.
    case out
    /// The starter's `tidy`: the photos are gone. Whether the person is out
    /// wasn't looked at.
    case tidied(unclear: Int)
    /// The stay is over and its photos are gone, but the person is still in,
    /// or in again: iCloud lets them back with the old link, and from here
    /// both look the same. Nobody is put out for an old wish; ask them, then
    /// `leave` with a new look.
    case stillIn(unclear: Int)
    /// `comeBack`: they can post again. `unclear` as in `done`.
    case back(unclear: Int)
    /// Something else came first, such as a post from another device, another
    /// stay, or another change of the list of people. Look again and ask again.
    case changed
    /// The note stays in the journal for `finish`, which goes on from there.
    case notKnown(FriendDepartureStage, why: FriendSendTrouble?)
    case outdated
}

/// How far it got for certain.
public enum FriendDepartureStage: Equatable, Sendable {
    /// Perhaps nothing happened yet.
    case asked
    /// They can't add anything any more, and somebody who was removed is out.
    /// This many photos may still be there; nil if that isn't known.
    case clearing(left: Int?)
    /// The photos are gone. That they are out, or back, isn't confirmed.
    case leaving
}

/// Ends one stay: first nothing new can be added, then exactly the photos of
/// that stay go, then the person. The order is kept in the chapter's record
/// about the writer, so a post either lands before the end and is seen, or
/// never lands.
///
/// It goes on only when called, and never takes a photo from another stay.
@MainActor
public final class FriendDeparture<Source: FriendChapterSource, Sink: FriendChapterSink> {
    public let zone: FriendChapterZone
    public let account: String
    let journal: FriendJournal
    let source: Source
    let sink: Sink
    private var busy: Set<String> = []

    /// - Parameter account: the verified account that `journal` was opened for.
    public init(zone: FriendChapterZone, account: String, journal: FriendJournal, source: Source, sink: Sink) {
        self.zone = zone
        self.account = account
        self.journal = journal
        self.source = source
        self.sink = sink
    }

    var isStarter: Bool { zone.database == .privateDatabase && zone.zoneOwnerName == account }

    /// The person leaves, after they confirmed what goes and what stays while
    /// they saw `seen`. When it throws, nothing was sent.
    public func leave(seen: FriendWholeChapter) async throws -> FriendDepartureOutcome {
        guard !isStarter else { throw FriendNotLeft.isStarter }
        guard seen.reading.me == account else { throw FriendNotLeft.wrongAccount }
        guard let writer = try writer(of: account, in: seen) else {
            // That look may be old: a record made since means that they could
            // add something since.
            try await checkAccount()
            let now = try await FriendChapterReader(zone: zone, account: account, source: source).read()
            guard try writer(of: account, in: now) == nil else { return .changed }
            // Without a record there is only the way out. One made after this
            // read can't be seen, so it doesn't say that nothing is left.
            return try await withoutNote { try await self.goOut() }
        }
        return try await begin(.leave, of: account, writer)
    }

    /// The starter finishes what somebody's stay left behind after it was
    /// ended on another device or was interrupted. The end itself stands.
    public func tidy(after person: String, seen: FriendWholeChapter) async throws -> FriendDepartureOutcome {
        guard isStarter, seen.reading.me == account, person != account else { throw FriendNotLeft.wrongAccount }
        guard let writer = try writer(of: person, in: seen), case .closing(let reason)? = writer.writing?.state else {
            throw FriendNotLeft.nothingToDo
        }
        return try await begin(reason == .left ? .leave : .remove, of: person, writer)
    }

    /// The starter ends the stay of somebody who left without the app. Only
    /// `FriendDoor.takeOutPhotos(ofGone:)` may call it: it looks first.
    func end(afterGone person: String, _ writer: FriendAction.Writer) async throws -> FriendDepartureOutcome {
        guard isStarter, person != account else { throw FriendNotLeft.wrongAccount }
        return try await begin(.leave, of: person, writer)
    }

    /// Goes on with a note that is still in the journal, after a restart or
    /// when the person asks. A wish that never arrived ends as `changed`. If
    /// they came back meanwhile and began a new stay, nothing of it is
    /// touched, and they aren't put out again. Until they do, a leave that
    /// had closed the old stay looks like any interrupted one and is
    /// finished; the old link lets them in again.
    public func finish(_ action: FriendAction) async -> FriendDepartureOutcome { await run(action, isAskedNow: false) }

    private func run(_ action: FriendAction, isAskedNow: Bool) async -> FriendDepartureOutcome {
        guard [.leave, .remove, .comeBack].contains(action.kind), action.zone == zone,
              isStarter ? action.person != account && action.kind != .comeBack : action.person == account && action.kind != .remove else { return .outdated }
        guard busy.insert(action.id).inserted else { return .notKnown(.asked, why: nil) }
        defer { busy.remove(action.id) }
        var action = action
        do {
            if action.phase == .unanswered {
                if let outcome = try await close(&action, isAskedNow: isAskedNow) { return outcome }
            }
            if case .clearing = action.phase {
                let why = try await FriendClearing(zone: zone, account: account, journal: journal, source: source, sink: sink).run(&action)
                guard action.targets.isEmpty else {
                    if why == .noAccess, await isOut(action) { return out(action) }
                    return .notKnown(.clearing(left: action.targets.count), why: why)
                }
                action = try journal.advance(action, to: .ending)
            }
            return try await end(action, isAskedNow: isAskedNow)
        } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            if trouble == .noAccess, await isOut(action) { return out(action) }
            return .notKnown(stage(of: action), why: trouble)
        }
    }

    // MARK: Steps

    func begin(_ kind: FriendAction.Kind, of person: String, _ writer: FriendAction.Writer) async throws -> FriendDepartureOutcome {
        try await checkAccount()
        let action = FriendAction(
            kind, in: zone, person: person, period: writer.writing?.period, records: [writerName(person)], writer: writer
        )
        // Leaving and coming back are opposite wishes: the newer one counts.
        // What the older one had chosen is chosen again from the record.
        let other: FriendAction.Kind? = kind == .leave ? .comeBack : kind == .comeBack ? .leave : nil
        try journal.begin(action, insteadOf: journal.contents().actions.filter {
            $0.kind == other && $0.zone == zone && $0.person == person
        })
        return await run(action, isAskedNow: true)
    }

    /// Makes sure that the stay is closed, and fixes which photos go.
    private func close(_ action: inout FriendAction, isAskedNow: Bool) async throws -> FriendDepartureOutcome? {
        guard let old = action.writer, let before = old.writing else { return .notKnown(.asked, why: .ownFiles) }
        let now = action
        var why: FriendSendTrouble?
        // A removal was sent with the share; only the starter's next decision
        // may send that again.
        // An old wish that never arrived isn't sent later: they may have left
        // another way and come back since, here or on another device.
        if before.state == .open, action.kind != .remove, isAskedNow {
            guard let next = before.after(.leave, by: account, writer: action.person, starter: starter) else { return .outdated }
            let request = try sink.request([save(next, of: action.person, over: old.systemFields)])
            try await checkBeforeSending(now)
            let answer = try await journal.waiting(for: now) { await sink.send(request) }
            if answer.records[writerName(action.person)] != .saved { why = answer.trouble }
        }
        let chapter = try await read(now)
        guard let writing = chapter.reading.writers[action.person] else { return .notKnown(.asked, why: why) }
        guard writing.period == before.period else { return isBack(writing, action) ? back(action, unclear: 0) : changed(action) }
        let isEnded = switch writing.state {
        case .open: false
        // A removal of somebody who was leaving changes only the reason.
        case .closing(let reason), .closed(let reason): action.kind != .remove || reason == .removed
        }
        if !isEnded {
            // Still the version that the request quotes: it can land.
            // For an old wish the question is simply asked again.
            guard writing.mark != before.mark || !isAskedNow && action.kind != .remove else { return .notKnown(.asked, why: why) }
            return changed(action)
        }
        // The end is the newest change of that record and came after every
        // post of the stay, so whoever sees it sees all of them. A photo that
        // couldn't be read this time may be one of them: read again later.
        // Measured 12-30: of 10 uploads under way while their sender left, none
        // landed with an answer later than the one to leaving.
        let photos = chapter.reading.photosToTakeOut(of: action.person, period: before.period)
        let unread = Set(chapter.reading.unavailable.filter { $0.reason == .notRead }.map(\.name))
        guard unread.isDisjoint(with: photos.unclear) else { return .notKnown(.clearing(left: nil), why: why) }
        action = try journal.advance(action, to: .clearing(photos.names.sorted()))
        return nil
    }

    private func end(_ action: FriendAction, isAskedNow: Bool) async throws -> FriendDepartureOutcome {
        let chapter: FriendWholeChapter
        do { chapter = try await read(action) } catch FriendReadFailure.notThere where !isStarter {
            guard try await isSameAccount(action) else { throw FriendSendTrouble.wrongAccount }
            // By an earlier try or by the starter. The chosen photos went
            // before; whether there were unclear ones can't be seen any more.
            _ = done(action, unclear: 0)
            return .out
        }
        guard let writing = chapter.reading.writers[action.person], let period = action.period else {
            return .notKnown(.leaving, why: nil)
        }
        // Another stay began, or the starter let them in again. This end
        // isn't about it. PLACE: an old tag after leaving and coming back.
        if isBack(writing, action) { return back(action, unclear: 0) }
        guard writing.period == period, writing.state != .open else { return changed(action) }
        let photos = chapter.reading.photosToTakeOut(of: action.person, period: period)
        // Not among the chosen ones, or an old read: a new look chooses again.
        guard photos.names.isEmpty else { return changed(action) }

        if action.kind == .comeBack {
            // From closing in one step: nothing is between the two, and only
            // the new stay's posts can land over it. Not after a removal.
            let closed = writing.after(.finish, by: account, writer: account, starter: starter) ?? writing
            guard let next = closed.after(.reopen, by: account, writer: account, starter: starter) else { return changed(action) }
            guard let version = chapter.systemFields[writerName(account)] else { return .notKnown(.leaving, why: nil) }
            let request = try sink.request([save(next, of: account, over: version)])
            try await checkBeforeSending(action)
            let answer = try await journal.waiting(for: action) { await sink.send(request) }
            guard answer.records[writerName(account)] == .saved else { return .notKnown(.leaving, why: answer.trouble) }
            return back(action, unclear: photos.unclear.count)
        }
        if case .closing = writing.state,
           let next = writing.after(.finish, by: account, writer: action.person, starter: starter) {
            guard let version = chapter.systemFields[writerName(action.person)] else { return .notKnown(.leaving, why: nil) }
            let request = try sink.request([save(next, of: action.person, over: version)])
            try await checkBeforeSending(action)
            let answer = try await journal.waiting(for: action) { await sink.send(request) }
            guard answer.records[writerName(action.person)] == .saved else { return .notKnown(.leaving, why: answer.trouble) }
        } else if !isStarter, !isAskedNow {
            try? journal.end(action)
            return .stillIn(unclear: photos.unclear.count)
        }
        if !isStarter, let left = try await journal.waiting(for: action, { try await goOut() }) { return left }
        return done(action, unclear: photos.unclear.count)
    }

    /// Takes this person out of the share. Nil once they are out. On its own,
    /// because whether iCloud does it in one step with a record isn't
    /// measured (PLACE).
    private func goOut() async throws -> FriendDepartureOutcome? {
        let request = try sink.request([], deleting: [FriendRecordName.share])
        try await checkAccount()
        try Task.checkCancellation()
        let answer = await sink.send(request)
        if answer.records[FriendRecordName.share] == .saved { return nil }
        // Lost, or refused because they are out already.
        do { _ = try await FriendChapterReader(zone: zone, account: account, source: source).read() } catch FriendReadFailure.notThere {
            // For another account that would say nothing.
            try await checkAccount()
            return nil
        } catch { throw answer.trouble ?? error }
        return .notKnown(.leaving, why: answer.trouble)
    }

    /// Without a note, trying again by hand is all there is.
    private func withoutNote(_ work: () async throws -> FriendDepartureOutcome?) async throws -> FriendDepartureOutcome {
        do { return try await work() ?? .out } catch {
            guard journal.isOpen, let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(.leaving, why: trouble)
        }
    }

    private func done(_ action: FriendAction, unclear: Int) -> FriendDepartureOutcome {
        // A post of that stay can't land any more; whether it did, nobody
        // can find out from outside. `MyWriting` goes on saying so.
        if !isStarter, let actions = try? journal.contents().actions {
            for post in actions where post.zone == zone {
                if post.kind == .post && post.period == action.period || post.kind == .enter { try? journal.giveUp(post) }
            }
        }
        if !isStarter, action.kind == .leave { journal.forgetNotAdded(inChapters: [zone.zoneName]) }
        try? journal.end(action)
        return isStarter && action.kind == .leave ? .tidied(unclear: unclear) : .done(unclear: unclear)
    }

    /// Whether the new stay that `action` was to begin is there, by this
    /// request, whose answer was lost, or by another device.
    private func isBack(_ writing: FriendWriting, _ action: FriendAction) -> Bool {
        action.kind == .comeBack && writing.period != action.period && writing.state == .open
    }

    private func back(_ action: FriendAction, unclear: Int) -> FriendDepartureOutcome {
        _ = done(action, unclear: unclear)
        return .back(unclear: unclear)
    }

    /// Whether a guest is out, or the chapter was stopped.
    private func isOut(_ action: FriendAction) async -> Bool {
        guard !isStarter else { return false }
        do { _ = try await read(action) } catch {
            guard error as? FriendReadFailure == .notThere else { return false }
            return (try? await isSameAccount(action)) == true
        }
        return false
    }

    private func isSameAccount(_ action: FriendAction) async throws -> Bool {
        try await journal.waiting(for: action) { try await source.account() } == account
    }

    private func out(_ action: FriendAction) -> FriendDepartureOutcome {
        try? journal.giveUp(action)
        return .out
    }

    private func changed(_ action: FriendAction) -> FriendDepartureOutcome {
        try? journal.giveUp(action)
        return .changed
    }

    // MARK: Helpers

    var starter: String { isStarter ? account : zone.zoneOwnerName }

    func writerName(_ person: String) -> String { FriendRecordName.writer(account: person, zoneName: zone.zoneName) }

    func save(_ writing: FriendWriting, of person: String, over old: Data) -> FriendSave {
        FriendSave(type: "Trip", name: writerName(person), systemFields: old, fields: ["name": .string(writing.stored)])
    }

    /// Nil if the person never had a record.
    private func writer(of person: String, in chapter: FriendWholeChapter) throws -> FriendAction.Writer? {
        try chapter.writer(of: person, zoneName: zone.zoneName)
    }

    private func read(_ action: FriendAction) async throws -> FriendWholeChapter {
        try await journal.waiting(for: action) {
            try await FriendChapterReader(zone: zone, account: account, source: source).read(others: [action.person])
        }
    }

    func checkAccount() async throws {
        guard journal.isOpen, try await source.account() == account, journal.isOpen else { throw FriendNotLeft.wrongAccount }
    }

    private func checkBeforeSending(_ action: FriendAction) async throws {
        try Task.checkCancellation()
        guard try await isSameAccount(action) else { throw FriendSendTrouble.wrongAccount }
    }

    private func stage(of action: FriendAction) -> FriendDepartureStage {
        switch action.phase {
        case .clearing(let left): .clearing(left: left.count)
        case .ending: .leaving
        case .unanswered, .settled: .asked
        }
    }
}

extension FriendWholeChapter {
    /// Somebody's record as it stands here. Nil if they never had one.
    func writer(of person: String, zoneName: String) throws -> FriendAction.Writer? {
        let name = FriendRecordName.writer(account: person, zoneName: zoneName)
        guard let writing = reading.writers[person] else {
            guard !reading.unavailable.contains(where: { $0.name == name }) else { throw FriendNotLeft.recordUnclear }
            return nil
        }
        guard let version = systemFields[name] else { throw FriendNotLeft.recordUnclear }
        return FriendAction.Writer(systemFields: version, writing: writing)
    }
}

extension FriendDoor {
    /// The starter removes the member they chose while they saw `view`, after
    /// they confirmed what goes and what stays. Access ends with the first
    /// request; then `departure` takes out the photos of that stay. When it
    /// throws, nothing was sent.
    ///
    /// They can't come back with the old link. They may ask again.
    public func remove<Sink: FriendChapterSink>(
        _ member: FriendMember, seen view: View, then departure: FriendDeparture<Source, Sink>
    ) async throws -> FriendDepartureOutcome {
        guard departure.zone == zone, departure.account == account else { throw FriendNotLeft.wrongAccount }
        guard isUnused(view), view.people.members.contains(member) else { throw FriendNotLeft.lookAgain }
        // Putting somebody out must work also when nobody can tell who they
        // are or what is theirs.
        guard let person = member.account else { return try await removeOnly(member, view, then: .out) }
        guard person != account else { throw FriendNotLeft.isStarter }
        let writer: FriendAction.Writer?
        do { writer = try view.chapter.writer(of: person, zoneName: zone.zoneName) } catch {
            return try await removeOnly(member, view, then: .out)
        }
        guard let writer, let before = writer.writing else {
            // With them goes a first record that says so. If another device
            // made one meanwhile, they may have posted, and all is refused.
            return try await removeOnly(member, view, saving: .removed(), of: person, then: .done(unclear: 0))
        }
        // Nil if they were removed before; `tidy` finishes that.
        guard let next = before.after(.remove, by: account, writer: person, starter: account) else {
            return try await removeOnly(member, view, then: .out)
        }
        let request = try cloud.removal(of: member, in: claim(view), saving: save(next, of: person, over: writer.systemFields))
        return try await end(person, writer, before, next, request, departure)
    }

    /// Ends what is left of somebody's stay who is out already but whose
    /// record is still open: iCloud didn't name them when they were put out.
    /// Only then could they be let in again.
    public func close<Sink: FriendChapterSink>(
        _ person: String, seen view: View, then departure: FriendDeparture<Source, Sink>
    ) async throws -> FriendDepartureOutcome {
        guard departure.zone == zone, departure.account == account else { throw FriendNotLeft.wrongAccount }
        // Somebody without a name in it could be this one.
        guard isUnused(view), !view.people.members.contains(where: { $0.account == nil || $0.account == person }) else {
            throw FriendNotLeft.lookAgain
        }
        guard let writer = try view.chapter.writer(of: person, zoneName: zone.zoneName), let before = writer.writing,
              before.state == .open, let next = before.after(.remove, by: account, writer: person, starter: account) else { throw FriendNotLeft.nothingToDo }
        _ = try claim(view)
        let request = try cloud.request([save(next, of: person, over: writer.systemFields)])
        return try await end(person, writer, before, next, request, departure)
    }

    private func save(_ writing: FriendWriting, of person: String, over old: Data?) -> FriendSave {
        FriendSave(
            type: "Trip", name: FriendRecordName.writer(account: person, zoneName: zone.zoneName),
            systemFields: old, fields: ["name": .string(writing.stored)]
        )
    }

    private func end<Sink: FriendChapterSink>(
        _ person: String, _ writer: FriendAction.Writer, _ before: FriendWriting, _ next: FriendWriting,
        _ request: Cloud.Request, _ departure: FriendDeparture<Source, Sink>
    ) async throws -> FriendDepartureOutcome {
        let name = FriendRecordName.writer(account: person, zoneName: zone.zoneName)
        try await beforeSending()
        let action = FriendAction(
            .remove, in: zone, person: person, period: before.period, records: [name], writer: writer, mark: next.mark
        )
        // A new decision about the same person: of it and an older one that
        // may still land only one can win.
        try journal.begin(action, insteadOf: journal.contents().actions.filter {
            $0.kind == .remove && $0.zone == zone && $0.person == person && $0.phase == .unanswered
        })
        let isRefused: Bool
        do {
            // The record says whether it landed, and the share went with it.
            let answer = try await journal.waiting(for: action) { await cloud.send(request) }
            // iCloud should never take the record alone. If it did, they are
            // still in: their photos stay until a new try puts them out.
            // Unheard, `finish` couldn't tell; it rests on all or nothing,
            // measured (12-30) for requests of one spelling.
            if case .refused? = answer.records[FriendRecordName.share], answer.records[name] == .saved {
                try? journal.giveUp(action)
                return .changed
            }
            isRefused = [.conflict, .together, .gone, .noAccess, .storageFull, .tooLarge].contains {
                (why: FriendSendTrouble) in answer.records[name] == .refused(why)
            }
        } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(.asked, why: trouble)
        }
        let outcome = await departure.finish(action)
        // Refused, and the record is still the old one: it can't land later.
        if isRefused, outcome == .notKnown(.asked, why: nil) {
            try? journal.giveUp(action)
            return .changed
        }
        return outcome
    }

    /// Takes them out of the share and nothing more.
    private func removeOnly(
        _ member: FriendMember, _ view: View, saving writing: FriendWriting? = nil, of person: String = "",
        then end: FriendDepartureOutcome
    ) async throws -> FriendDepartureOutcome {
        let first = writing.map { save($0, of: person, over: nil) }
        let request = try cloud.removal(of: member, in: claim(view), saving: first)
        try await beforeSending()
        return switch await answer(to: request, for: [FriendRecordName.share] + [first?.name].compactMap { $0 }) {
        case .done: end
        case .notDone: .changed
        case .notKnown(let why): .notKnown(.asked, why: why)
        case .outdated: .outdated
        }
    }
}
