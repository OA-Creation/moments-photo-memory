// high-risk: sharing: deletes chosen photos and words from a chapter shared with friends
import Foundation

/// Why nothing was taken out. Nothing was sent.
public enum FriendNotTakenOut: Error, Equatable, Sendable {
    case empty
    /// Not in the chapter as it was read. Look again.
    case notThere
    /// Added by somebody else, or it can't be told by whom. Only whoever
    /// started the chapter can take that out.
    case notYours
    case wrongAccount
    /// Words whose text can't be read now, so they couldn't be kept here.
    case notRead
    /// An edit changed words that were there before; taking those out is
    /// something else than taking the edit back.
    case isEdit
}

public enum FriendTakeOutOutcome: Equatable, Sendable {
    /// None of them is in the chapter any more. Somebody may have seen them.
    case takenOut
    /// `left` may still be there. The note stays in the journal for
    /// `finishTakingOut`, which deletes only these.
    case notKnown(left: Set<String>, why: FriendSendTrouble?)
    /// Only for `withdraw`: the post may still appear, so nothing was deleted.
    case mayStillAppear(why: FriendSendTrouble?)
    /// It was called off, and some of them are there.
    case stays
    case outdated
}

/// Taking out names exact records and deletes nothing else. Words under a
/// photo that goes stay in the chapter, and what the person wrote stays in
/// `MyWriting`.
///
/// A name is never used again, so a deletion can safely be sent twice.
extension FriendSender {
    /// Takes out what the person confirmed while they saw `seen`: their own
    /// photos and entries, or anybody's if they started the chapter. When it
    /// throws, nothing was sent.
    public func takeOut(_ names: Set<String>, seen: FriendWholeChapter) async throws -> FriendTakeOutOutcome {
        guard seen.reading.me == account else { throw FriendNotTakenOut.wrongAccount }
        guard !names.isEmpty else { throw FriendNotTakenOut.empty }
        let makers = Self.makers(in: seen.reading)
        guard names.allSatisfy({ makers[$0] != nil }) else { throw FriendNotTakenOut.notThere }
        let isStarter = zone.database == .privateDatabase && seen.reading.starter == account
        guard isStarter || names.allSatisfy({ makers[$0] == .some(account) }) else { throw FriendNotTakenOut.notYours }
        return try await takeOut(named: Array(names))
    }

    /// Notes what the person confirmed. `finishTakingOut` does it.
    public func noteTakeOut(_ name: String) throws {
        guard let old = try takeOutNote(of: name) else {
            return try journal.begin(FriendAction(.takeOut, in: zone, person: account, clearing: [name]))
        }
        // The newer wish holds.
        if old.isCalledOff == true { _ = try journal.note(old) { $0.isCalledOff = nil } }
    }

    /// The person takes it back. If nothing went out, nothing ever will;
    /// otherwise `finishTakingOut` only looks.
    public func callOffTakeOut(_ name: String) throws {
        guard let note = try takeOutNote(of: name) else { return }
        if note.mayHaveGone == true { _ = try journal.note(note) { $0.isCalledOff = true } } else { try journal.giveUp(note) }
    }

    private func takeOutNote(of name: String) throws -> FriendAction? {
        try notes().first { $0.kind == .takeOut && $0.targets.contains(name) }
    }

    /// Goes on with a take-out that is still in the journal, after a restart
    /// or when the person asks.
    public func finishTakingOut(_ action: FriendAction) async -> FriendTakeOutOutcome {
        guard action.kind == .takeOut, action.person == account, action.zone == zone,
              case .clearing(let targets) = action.phase else { return .outdated }
        guard busy.insert(action.id).inserted else { return .notKnown(left: Set(targets), why: nil) }
        defer { busy.remove(action.id) }
        var action = action
        do {
            if action.isCalledOff == true {
                let reader = FriendChapterReader(zone: zone, account: account, source: source)
                let there = Self.names(in: try await journal.waiting(for: action) { try await reader.read() }.reading)
                try journal.giveUp(action)
                return there.isDisjoint(with: targets) ? .takenOut : .stays
            }
            let why = try await FriendClearing(zone: zone, account: account, journal: journal, source: source, sink: sink).run(&action)
            guard action.targets.isEmpty else { return .notKnown(left: Set(action.targets), why: why) }
            try? journal.end(action)
            return .takenOut
        } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(left: Set(action.targets), why: trouble)
        }
    }

    /// Takes back a new post whose end isn't known: first it is made sure
    /// that it can't land any more, then whatever of it did is deleted. If it
    /// throws, the post may stand in the chapter, to be taken out there.
    public func withdraw(_ action: FriendAction) async throws -> FriendTakeOutOutcome {
        guard !action.isEdit else { throw FriendNotTakenOut.isEdit }
        switch await finish(action) {
        case .outdated: return .outdated
        case .notThere(wasNever: true, _): return .takenOut
        case .notKnown(_, let why): return .mayStillAppear(why: why)
        case .added, .notThere:
            // Also when it seems to be gone: a part of it may stand there. By
            // their names, which this post alone was given, so it doesn't
            // matter what a read could make of them.
            return try await takeOut(named: action.records)
        }
    }

    private func takeOut(named names: [String]) async throws -> FriendTakeOutOutcome {
        guard try await source.account() == account else { throw FriendNotTakenOut.wrongAccount }
        try Task.checkCancellation()
        let action = FriendAction(.takeOut, in: zone, person: account, clearing: names.sorted())
        try journal.begin(action)
        return await finishTakingOut(action)
    }

    /// Photos and entries with the account that made them, also those that
    /// can't be shown. The heading and writers' records are never among them.
    private static func makers(in chapter: FriendChapterReading) -> [String: String?] {
        var makers: [String: String?] = [:]
        for photo in chapter.photos { makers[photo.id.name] = .some(photo.writer) }
        for entry in chapter.entries { makers[entry.name] = .some(entry.writer) }
        for record in chapter.unavailable {
            switch record.kind {
            case .photo, .entry: makers[record.name] = .some(record.creator)
            case .heading, .writer, .unknown: break
            }
        }
        return makers
    }
}

extension FriendAction {
    /// What is still to be deleted.
    var targets: [String] {
        if case .clearing(let names) = phase { return names }
        return []
    }
}

/// Deletes the exact records that an action names, and nothing else, in
/// groups. How far it got is in the journal after each one.
@MainActor
struct FriendClearing<Source: FriendChapterSource, Sink: FriendChapterSink> {
    static var most: Int { FriendSender<Source, Sink>.mostRecords }
    let zone: FriendChapterZone
    let account: String
    let journal: FriendJournal
    let source: Source
    let sink: Sink

    /// Done when `action.targets` is empty. If not, the answer says why.
    func run(_ action: inout FriendAction) async throws -> FriendSendTrouble? {
        var why: FriendSendTrouble?
        // One that was gone already can hold up the others, so the rest is
        // sent a second time.
        for _ in 0..<2 where !action.targets.isEmpty {
            why = nil
            let round = action.targets
            for start in stride(from: 0, to: round.count, by: Self.most) {
                let part = Array(round[start..<min(start + Self.most, round.count)])
                try Task.checkCancellation()
                let request = try sink.request([], deleting: part)
                guard try await journal.waiting(for: action, { try await source.account() }) == account else {
                    throw FriendSendTrouble.wrongAccount
                }
                if action.kind == .takeOut, action.mayHaveGone != true { action = try journal.note(action) { $0.mayHaveGone = true } }
                let now = action
                let answer = try await journal.waiting(for: now) { await sink.send(request) }
                let gone = Set(part.filter { [.saved, .refused(.gone)].contains(answer.records[$0]) })
                action = try journal.advance(action, to: .clearing(action.targets.filter { !gone.contains($0) }))
                if gone.count < part.count { why = .telling([why, answer.trouble].compactMap { $0 }) }
            }
            guard !action.targets.isEmpty else { return nil }
            let reader = FriendChapterReader(zone: zone, account: account, source: source), now = action
            let chapter = try await journal.waiting(for: now) { try await reader.read() }.reading
            // By every name in it, also of what couldn't be read.
            let there = FriendSender<Source, Sink>.names(in: chapter)
            action = try journal.advance(action, to: .clearing(action.targets.filter(there.contains)))
            guard why == .gone else { break }
        }
        return why
    }
}
