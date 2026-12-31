// high-risk: sharing: the starter lets somebody into a chapter, or doesn't
import Foundation

/// Somebody who asked to join. iCloud tells the starter who it is: to show,
/// never to store, log or send on. So it can't be encoded, and printing it
/// shows nothing.
public struct FriendAsker: Equatable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Only for the look it came with.
    public let id: Int
    public let account: String?
    public let name: String?
    /// The e-mail address or phone number.
    public let contact: String?

    public init(id: Int, account: String?, name: String?, contact: String?) {
        self.id = id
        self.account = account
        self.name = name
        self.contact = contact
    }

    /// Whether there is anything to tell by who it is.
    public var isKnown: Bool { name != nil || contact != nil }

    public var description: String { "somebody who asks" }
    public var debugDescription: String { description }
}

/// Somebody in the share besides the starter. To show, as `FriendAsker`.
public struct FriendMember: Equatable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Only for the look it came with.
    public let id: Int
    public let account: String?
    public let name: String?
    /// They can read the chapter. If false, they left, or have yet to come.
    public let isIn: Bool

    public init(id: Int, account: String?, name: String?, isIn: Bool) {
        self.id = id
        self.account = account
        self.name = name
        self.isIn = isIn
    }

    public var description: String { "a member" }
    public var debugDescription: String { description }
}

/// The share as iCloud holds it now.
public struct FriendPeople<Share> {
    /// Changes quote exactly this version.
    public let share: Share
    /// Another one with every change of the share, also with every request.
    public let version: String
    public let askers: [FriendAsker]
    public let members: [FriendMember]

    public init(share: Share, version: String, askers: [FriendAsker], members: [FriendMember]) {
        self.share = share
        self.version = version
        self.askers = askers
        self.members = members
    }
}

/// iCloud, or a test server, for whoever started the chapter.
@MainActor
public protocol FriendDoorCloud {
    associatedtype Share
    associatedtype Request

    var canTakeRequests: Bool { get }

    /// Throws `FriendSendTrouble`.
    func people() async throws -> FriendPeople<Share>

    /// One request that lets this person read and write, and saves their
    /// writer's record with it; all or nothing, over the versions quoted.
    /// Nothing is sent yet.
    func approval(of asker: FriendAsker, in share: Share, saving writer: FriendSave?) async throws -> Request
    func refusal(of asker: FriendAsker, in share: Share) throws -> Request
    /// Takes this person out of the share and saves their writer's record
    /// with it, all or nothing.
    func removal(of member: FriendMember, in share: Share, saving writer: FriendSave?) throws -> Request
    /// Without the share.
    func request(_ saves: [FriendSave]) throws -> Request

    /// Sends it once. The share's answer is under `FriendRecordName.share`.
    func send(_ request: Request) async -> FriendAnswer
}

/// What the starter saw before they decided.
public struct FriendDoorView<Share> {
    public let people: FriendPeople<Share>
    public let chapter: FriendWholeChapter
    let id = UUID()
}

/// Why nobody was let in or refused. Nothing was sent.
public enum FriendNotAnswered: Error, Equatable, Sendable {
    case needsNewerSystem
    /// Only the starter answers.
    case wrongAccount
    /// This look was used for an answer already, sent or not. Look again
    /// first.
    case lookAgain
    /// The starter themselves, or somebody who is in.
    case isInAlready
    /// Their stay from before isn't finished; its photos may still be there.
    /// That comes first.
    case oldStay
    /// Their writer's record can't be read or trusted.
    case recordUnclear
}

public enum FriendDoorOutcome: Equatable, Sendable {
    /// For an approval: they are in and can read at once; nobody has to
    /// accept anything. For a refusal: the request is gone. They aren't told,
    /// and may ask again.
    case done
    /// It isn't so, and this try can't change that any more. Look again.
    case notDone(why: FriendSendTrouble?)
    /// It may be so, or become so. The note of an approval stays in the
    /// journal if the person's account is known.
    case notKnown(why: FriendSendTrouble?)
    case outdated
}

/// Lets people in one by one, or refuses them. Nothing is repeated by itself
/// and no list of people is ever put together from two versions.
@MainActor
public final class FriendDoor<Source: FriendChapterSource, Cloud: FriendDoorCloud> {
    public typealias View = FriendDoorView<Cloud.Share>

    public let zone: FriendChapterZone
    public let account: String
    let journal: FriendJournal
    let source: Source
    let cloud: Cloud
    private var used: Set<UUID> = []

    /// - Parameter account: the verified account that `journal` was opened for.
    public init(zone: FriendChapterZone, account: String, journal: FriendJournal, source: Source, cloud: Cloud) {
        self.zone = zone
        self.account = account
        self.journal = journal
        self.source = source
        self.cloud = cloud
    }

    /// Who asks, who is in, and the chapter. Throws `FriendNotAnswered`,
    /// `FriendSendTrouble` or `FriendReadFailure`.
    public func look() async throws -> View {
        guard cloud.canTakeRequests else { throw FriendNotAnswered.needsNewerSystem }
        guard zone.database == .privateDatabase, zone.zoneOwnerName == account else { throw FriendNotAnswered.wrongAccount }
        // The share first: what landed before it was read is in the chapter,
        // too. The reader checks the account before and after.
        try await checkAccount()
        let people = try await cloud.people()
        // Also whoever something is unfinished about: out of the list and
        // without a photo, nothing else in the chapter names them.
        let unfinished = ((try? journal.contents().actions) ?? []).filter { $0.zone == zone && $0.kind != .post && !$0.person.isEmpty }
        let known = Set(people.askers.compactMap(\.account) + people.members.compactMap(\.account) + unfinished.map(\.person))
        let chapter = try await FriendChapterReader(zone: zone, account: account, source: source).read(others: known)
        guard journal.isOpen else { throw FriendNotAnswered.wrongAccount }
        return View(people: people, chapter: chapter)
    }

    /// Lets in the person the starter chose while they saw `view`. When it
    /// throws, nothing was sent.
    public func approve(_ asker: FriendAsker, seen view: View) async throws -> FriendDoorOutcome {
        try check(asker, in: view)
        // Without an account their record can't be named. `admitMembers` makes
        // it once iCloud says who they are.
        guard let person = asker.account else {
            let request = try await cloud.approval(of: asker, in: claim(view), saving: nil)
            try await beforeSending()
            return await answer(to: request, for: [FriendRecordName.share])
        }
        guard person != account, person != FriendWriting.currentUser,
              !view.people.members.contains(where: { $0.account == person && $0.isIn }) else { throw FriendNotAnswered.isInAlready }
        let (writing, save) = try admission(of: person, in: view.chapter)
        let request = try await cloud.approval(of: asker, in: claim(view), saving: save)
        try await beforeSending()

        // A new decision about the same person. An older one that didn't land
        // quotes this version of the share or an older one: only one can win.
        let action = FriendAction(
            .approve, in: zone, person: person, records: [save.name], mark: writing.mark,
            shareVersion: view.people.version
        )
        try journal.begin(action, insteadOf: approvals(of: person))
        do {
            let answer = try await journal.waiting(for: action) { await cloud.send(request) }
            if answer.saved(all: [FriendRecordName.share, save.name]) {
                try? journal.end(action)
                return .done
            }
            return await finish(action, after: answer)
        } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(why: trouble)
        }
    }

    public func refuse(_ asker: FriendAsker, seen view: View) async throws -> FriendDoorOutcome {
        try check(asker, in: view)
        let request = try cloud.refusal(of: asker, in: claim(view))
        try await beforeSending()
        return await answer(to: request, for: [FriendRecordName.share])
    }

    /// Gives a writer's record to whoever is in without ever having had one:
    /// when the starter let them in, iCloud didn't say who they were. This is
    /// part of that yes, so it needs no new one. So does somebody who was
    /// removed before: being in after it takes a yes. Any other record that
    /// is there, however old, is never touched.
    public func admitMembers(seen view: View) async throws -> FriendDoorOutcome {
        let saves = admissions(in: view)
        guard !saves.isEmpty else { return .done }
        // The list was read before the records: a removal in between would
        // look like a yes after it.
        guard try await isSameList(view) else { return .notDone(why: .conflict) }
        let request = try cloud.request(saves)
        try await beforeSending()
        return await answer(to: request, for: saves.map(\.name))
    }

    /// Whether `admitMembers` has anything to do.
    func hasToAdmit(in view: View) -> Bool { !admissions(in: view).isEmpty }

    private func admissions(in view: View) -> [FriendSave] {
        Set(view.people.members.filter(\.isIn).compactMap(\.account)).sorted().compactMap { person -> FriendSave? in
            guard person != account, person != FriendWriting.currentUser else { return nil }
            if let state = view.chapter.reading.writers[person]?.state, state != .closed(.removed) { return nil }
            return try? admission(of: person, in: view.chapter).1
        }
    }

    /// Finds out what became of an approval that is still in the journal.
    /// Sends nothing.
    public func finish(_ action: FriendAction) async -> FriendDoorOutcome {
        guard action.kind == .approve, action.zone == zone else { return .outdated }
        return await finish(action, after: nil)
    }

    /// Whether the list of people is still the one of that look, so that the
    /// records in it are neither older nor newer.
    func isSameList(_ view: View) async throws -> Bool {
        try await checkAccount()
        let now = try await cloud.people()
        try await checkAccount()
        // Whether coming back changes the version isn't measured.
        return now.version == view.people.version && now.members == view.people.members
    }

    // MARK: Steps

    private func finish(_ action: FriendAction, after answer: FriendAnswer?) async -> FriendDoorOutcome {
        let first = answer?.trouble
        let share = answer?.records[FriendRecordName.share], record = answer?.records[action.records.first ?? ""]
        let isUsedUp = [share, record].contains(.refused(.conflict))
        do {
            let view = try await journal.waiting(for: action) { try await look() }
            let person = action.person
            let writing = view.chapter.reading.writers[person]
            let isMember = view.people.members.contains { $0.account == person && $0.isIn }
            // iCloud should never take one half alone. If it did, the list
            // decides: `admitMembers` makes a record that is missing.
            let isHalf = if case .refused? = share { record == .saved } else { false }
            let hasLanded = writing?.mark == action.mark && view.people.version != action.shareVersion && !isHalf
            if hasLanded || isMember && (writing?.state == .open || share == .saved) {
                try? journal.end(action)
                return .done
            }
            // The request quotes that version, so it can still land.
            guard isUsedUp || view.people.version != action.shareVersion else { return .notKnown(why: first) }
            try? journal.end(action)
            return .notDone(why: first)
        } catch FriendNotAnswered.wrongAccount {
            return journal.isOpen ? .notKnown(why: .wrongAccount) : .outdated
        } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(why: .telling([first, trouble].compactMap { $0 }))
        }
    }

    /// For what has no note: a refusal leaves nothing behind that would have
    /// to be found out later.
    func answer(to request: Cloud.Request, for names: [String]) async -> FriendDoorOutcome {
        let answer = await cloud.send(request)
        guard journal.isOpen else { return .outdated }
        if answer.saved(all: names) { return .done }
        if names.contains(where: { answer.records[$0] == .refused(.conflict) }) { return .notDone(why: .conflict) }
        return .notKnown(why: answer.trouble)
    }

    private func approvals(of person: String) throws -> [FriendAction] {
        try journal.contents().actions.filter { $0.kind == .approve && $0.person == person && $0.zoneName == zone.zoneName }
    }

    private func check(_ asker: FriendAsker, in view: View) throws {
        guard isUnused(view), view.people.askers.contains(asker) else { throw FriendNotAnswered.lookAgain }
    }

    private func checkAccount() async throws {
        guard journal.isOpen, try await source.account() == account, journal.isOpen else { throw FriendNotAnswered.wrongAccount }
    }

    func isUnused(_ view: View) -> Bool { !used.contains(view.id) }

    /// The share, for one answer. CloudKit's share is changed in place, so
    /// after a try that failed it could still hold the first person when the
    /// next one is let in.
    func claim(_ view: View) throws -> Cloud.Share {
        guard used.insert(view.id).inserted else { throw FriendNotAnswered.lookAgain }
        return view.people.share
    }

    func beforeSending() async throws {
        try await checkAccount()
        try Task.checkCancellation()
    }

    /// The person's writer's record for a new stay.
    private func admission(of person: String, in chapter: FriendWholeChapter) throws -> (FriendWriting, FriendSave) {
        let name = FriendRecordName.writer(account: person, zoneName: zone.zoneName)
        func save(_ writing: FriendWriting, over old: Data?) -> (FriendWriting, FriendSave) {
            (writing, FriendSave(type: "Trip", name: name, systemFields: old, fields: ["name": .string(writing.stored)]))
        }
        guard let old = chapter.reading.writers[person] else {
            // Named by the read but not understood is not the same as new.
            guard !chapter.reading.unavailable.contains(where: { $0.name == name }) else { throw FriendNotAnswered.recordUnclear }
            return save(.admitted(), over: nil)
        }
        guard let version = chapter.systemFields[name] else { throw FriendNotAnswered.recordUnclear }
        // Nothing was ever posted in that stay, so there is nothing to clear.
        // A post under way quotes the version that is replaced here.
        if old.state == .open, !old.isUsed { return save(.admitted(), over: version) }
        guard case .closed = old.state, let next = old.after(.reopen, by: account, writer: person, starter: account) else {
            throw FriendNotAnswered.oldStay
        }
        return save(next, over: version)
    }
}
