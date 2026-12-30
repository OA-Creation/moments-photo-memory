// high-risk: sharing: begins a new stay in a friend chapter, or takes out the photos of one before
import Foundation

/// What somebody who is in a chapter may do there, and what comes first.
public enum FriendStanding: Equatable, Sendable {
    case mayPost
    /// They went in again on this device, and this many photos of theirs are
    /// there from before. Ask: keep them, or take them out. Never decide it:
    /// they may never have left, but gone in on two devices.
    case cameBack(photos: Int)
    /// They began to leave, which can't be undone. If they stay, this many
    /// photos of that stay go first: `comeBack(keepingPhotos: false)`. Or
    /// they finish leaving.
    case isLeaving(photos: Int)
    /// Their stay is over: they left and came back, or the way out wasn't
    /// confirmed. `comeBack` begins a new one.
    case hasLeft
    /// They were removed, or have no record yet: see `FriendDoor.admitMembers`.
    case needsStarter
    /// Their record can't be read or trusted.
    case recordUnclear
}

extension FriendDeparture {
    /// Ask this after going in and on every opening, for the person's own
    /// chapter as it was just read. Sends nothing.
    public func standing(in seen: FriendWholeChapter) throws -> FriendStanding {
        guard !isStarter else { return .mayPost }
        guard seen.reading.me == account else { throw FriendNotLeft.wrongAccount }
        let writer: FriendAction.Writer?
        do { writer = try seen.writer(of: account, zoneName: zone.zoneName) } catch { return .recordUnclear }
        guard let writing = writer?.writing else { return .needsStarter }
        let photos = seen.reading.photosToTakeOut(of: account, period: writing.period)
        switch writing.state {
        case .closing(.removed), .closed(.removed): return .needsStarter
        case .closing(.left): return .isLeaving(photos: photos.names.count)
        case .closed(.left): return .hasLeft
        case .open:
            let notes = try enterNotes()
            guard !notes.isEmpty else { return .mayPost }
            if !photos.names.isEmpty { return .cameBack(photos: photos.names.count) }
            // Nothing to ask about, now or once new photos are there. One
            // that couldn't be told may be theirs: ask another time.
            if photos.unclear.isEmpty { for note in notes { try journal.giveUp(note) } }
            return .mayPost
        }
    }

    /// The person's answer to `standing`, while they saw `seen`. Keeping goes
    /// on with the same stay, so that a later leave takes those photos, too;
    /// it is only for a stay that is open. Otherwise the photos of the stay
    /// from before go, as in a leave, and a new one begins. Words stay.
    ///
    /// When it throws, nothing was sent. `finish` goes on with what was
    /// interrupted.
    public func comeBack(keepingPhotos: Bool, seen: FriendWholeChapter) async throws -> FriendDepartureOutcome {
        guard !isStarter else { throw FriendNotLeft.isStarter }
        guard seen.reading.me == account else { throw FriendNotLeft.wrongAccount }
        guard let writer = try seen.writer(of: account, zoneName: zone.zoneName), let before = writer.writing else {
            throw FriendNotLeft.needsStarter
        }
        switch before.state {
        case .closing(.removed), .closed(.removed): throw FriendNotLeft.needsStarter
        case .open where keepingPhotos: return try await keep(writer, before)
        case _ where keepingPhotos: throw FriendNotLeft.nothingToDo
        default: return try await begin(.comeBack, of: account, writer)
        }
    }

    /// The same stay under a new mark: an older leave, or an answer from
    /// another device, that is still under way can't land any more.
    private func keep(_ writer: FriendAction.Writer, _ before: FriendWriting) async throws -> FriendDepartureOutcome {
        guard let next = before.after(.settle, by: account, writer: account, starter: starter) else { throw FriendNotLeft.nothingToDo }
        let request = try sink.request([save(next, of: account, over: writer.systemFields)])
        try await checkAccount()
        try Task.checkCancellation()
        let answer = await sink.send(request)
        do {
            if answer.records[writerName(account)] != .saved {
                let chapter = try await FriendChapterReader(zone: zone, account: account, source: source).read()
                let now = chapter.reading.writers[account]
                if now?.mark != next.mark {
                    return now?.mark == before.mark ? .notKnown(.asked, why: answer.trouble) : .changed
                }
            }
            guard journal.isOpen else { return .outdated }
            // Not an older leave of this device either.
            for note in try journal.contents().actions where note.zone == zone && [.enter, .leave, .comeBack].contains(note.kind) {
                try journal.giveUp(note)
            }
            return .back(unclear: 0)
        } catch {
            // The question stays for the next opening.
            guard journal.isOpen, let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(.asked, why: trouble)
        }
    }

    private func enterNotes() throws -> [FriendAction] {
        try journal.contents().actions.filter { $0.kind == .enter && $0.zone == zone && $0.person == account }
    }
}

/// Somebody who posted in a chapter and isn't in it any more, but didn't leave
/// in the app: in the system settings, for example.
public struct FriendGone: Equatable, Sendable {
    public let account: String
    /// Their photos that are still there.
    public let photos: Int
}

extension FriendDoor {
    /// Whom the starter may be asked about: "is no longer in this chapter".
    /// Empty if anybody who is in can't be named, for it could be them; and
    /// if the list of people changed while the chapter was read.
    ///
    /// Measured 12-30: somebody who left stays on the list as not in, without
    /// a name, so that those without a name who aren't in say nothing.
    public func gone(in view: View) async throws -> [FriendGone] {
        guard try await isSameList(view) else { return [] }
        return missing(in: view)
    }

    private func missing(in view: View) -> [FriendGone] {
        let inside = view.people.members.filter(\.isIn)
        guard !inside.contains(where: { $0.account == nil }) else { return [] }
        let names = Set(inside.compactMap(\.account)), chapter = view.chapter.reading
        return chapter.writers.filter { person, writing in
            person != account && !names.contains(person) && writing.state == .open && writing.isUsed
        }.map { person, writing in
            FriendGone(account: person, photos: chapter.photosToTakeOut(of: person, period: writing.period).names.count)
        }.sorted { $0.account < $1.account }
    }

    /// The starter's yes to taking out what `gone` told them, while they saw
    /// `view`. Looks again first: whoever is in again, or whose record
    /// changed, loses nothing. The stay ends as left, not as removed, so
    /// they may still come back with the old link.
    ///
    /// PLACE: somebody who comes back in the moment between that look and the
    /// request loses these photos all the same. A request that also quotes
    /// the share would prevent it, if iCloud checks a share that isn't
    /// changed and coming back changes it; neither is measured.
    public func takeOutPhotos<Sink: FriendChapterSink>(
        ofGone person: FriendGone, seen view: View, then departure: FriendDeparture<Source, Sink>
    ) async throws -> FriendDepartureOutcome {
        guard departure.zone == zone, departure.account == account else { throw FriendNotLeft.wrongAccount }
        guard let shown = try view.chapter.writer(of: person.account, zoneName: zone.zoneName) else { throw FriendNotLeft.nothingToDo }
        let now = try await look()
        guard try await gone(in: now).contains(person),
              let writer = try now.chapter.writer(of: person.account, zoneName: zone.zoneName),
              writer.writing == shown.writing else { return .changed }
        return try await departure.end(afterGone: person.account, writer)
    }
}
