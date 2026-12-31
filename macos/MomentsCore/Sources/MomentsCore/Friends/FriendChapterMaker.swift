// high-risk: sharing: sets up a chapter for friends and ends it by deleting its zone
import Foundation

/// The starter's side of iCloud for one chapter. What it can't confirm it
/// throws as `FriendSendTrouble`; then the request may have landed.
@MainActor
public protocol FriendChapterHost {
    /// Whether this system can let people ask to join by a link.
    var canTakeRequests: Bool { get }

    /// Makes the chapter's own zone, with nothing in it.
    func createZone() async throws

    /// Saves the private share, which holds nobody yet and a title that says
    /// nothing, and these new records in one request, all or nothing.
    func createShare(with saves: [FriendSave]) async throws

    /// Lets people with the link ask. Nobody is in by that.
    func allowRequests() async throws

    /// Whether the share is private, has its link and lets people ask.
    func isShareReady() async throws -> Bool

    /// Deletes the zone with everything in it. Also returns if it isn't there.
    func deleteZone() async throws
}

/// Why a chapter wasn't set up. Nothing left the device.
public enum FriendNotMade: Error, Equatable, Sendable {
    case needsNewerSystem
    case noName
    case wrongAccount
    /// It was set up or tried before. Every try needs a new zone.
    case notNew
}

public enum FriendSetupOutcome: Equatable, Sendable {
    /// It stands and was read back. Nobody else is in it, and nothing but its
    /// name.
    case ready(FriendWholeChapter)
    /// Something without content may be in iCloud, now or in a moment. The
    /// note stays in the journal for `look` and `remove`; the setup never
    /// goes on by itself.
    case unfinished(why: FriendSendTrouble?)
    /// It isn't in iCloud.
    case notThere
    /// Not removed: something is in it, or can't be told. It is a chapter
    /// like any other; only `stop` ends it.
    case notEmpty
    /// The account changed meanwhile. Say nothing.
    case outdated
}

public enum FriendStopOutcome: Equatable, Sendable {
    /// The chapter is gone for everybody.
    case stopped
    /// Not confirmed. The note stays; `stop` again does the same.
    case notKnown(why: FriendSendTrouble?)
    case outdated
}

/// Sets up a chapter for friends, and stops it for good. Only its starter
/// does either.
///
/// A zone is made for one try and never used again. So whatever arrives late
/// finds no zone, or leaves an empty one that only the starter can see.
@MainActor
public final class FriendChapterMaker<Source: FriendChapterSource, Host: FriendChapterHost> {
    public let zone: FriendChapterZone
    public let account: String
    private let journal: FriendJournal
    private let source: Source
    private let host: Host
    private var isWorking = false
    /// Its zone's name was made here and nothing was sent to it.
    private var isNew = false

    /// For a new chapter, in a zone of its own.
    /// - Parameter account: the verified account that `journal` was opened for.
    public convenience init?(
        newChapterOf account: String, journal: FriendJournal, source: (FriendChapterZone) -> Source, host: (FriendChapterZone) -> Host
    ) {
        guard let zone = FriendChapterZone(zoneOwnerName: account) else { return nil }
        self.init(zone: zone, account: account, journal: journal, source: source(zone), host: host(zone))
        isNew = true
    }

    /// For one that was set up before, whole or not.
    public init(zone: FriendChapterZone, account: String, journal: FriendJournal, source: Source, host: Host) {
        self.zone = zone
        self.account = account
        self.journal = journal
        self.source = source
        self.host = host
    }

    /// Sets the chapter up under the name the person confirmed; it can't be
    /// changed later. When it throws, nothing was sent.
    public func create(name: String) async throws -> FriendSetupOutcome {
        guard host.canTakeRequests else { throw FriendNotMade.needsNewerSystem }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw FriendNotMade.noName }
        guard isMine else { throw FriendNotMade.wrongAccount }
        guard isNew, !isWorking else { throw FriendNotMade.notNew }
        isWorking = true
        defer { isWorking = false }
        guard try await source.account() == account else { throw FriendNotMade.wrongAccount }
        try Task.checkCancellation()

        let action = FriendAction(
            .create, in: zone, person: account, records: [FriendRecordName.heading, writerName]
        )
        isNew = false
        try journal.begin(action)
        return await speaking {
            try await journal.waiting(for: action) { try await host.createZone() }
            let made = try journal.advance(action, to: .settled)
            try await step(made) {
                try await host.createShare(with: [
                    save(FriendRecordName.heading, name), save(writerName, FriendWriting.admitted().stored)
                ])
            }
            try await step(made) { try await host.allowRequests() }
            return try await look(at: made)
        }
    }

    /// Finds out what became of a setup that is still in the journal, after a
    /// restart or when the person asks. Changes nothing in iCloud.
    public func look() async -> FriendSetupOutcome {
        guard isMine else { return .outdated }
        guard !isWorking else { return .unfinished(why: nil) }
        isWorking = true
        defer { isWorking = false }
        return await speaking {
            guard let action = try notes().first(where: { $0.kind == .create }) else { return .outdated }
            return try await look(at: action)
        }
    }

    /// Takes away a setup that holds nothing yet, when the person asks. Also
    /// for an empty zone that arrived late and has no note any more.
    public func remove() async -> FriendSetupOutcome {
        guard isMine else { return .outdated }
        guard !isWorking else { return .unfinished(why: nil) }
        isWorking = true
        isNew = false
        defer { isWorking = false }
        return await speaking {
            do {
                // A post of this device may be under way.
                guard try !hasOtherNotes(), try await isEmpty() else { return .notEmpty }
                try await checkBeforeSending()
                guard try !hasOtherNotes() else { return .notEmpty }
                try await host.deleteZone()
                try await checkAccount()
            } catch FriendReadFailure.notThere {
                // Its zone may still arrive, but nothing else: the share and
                // the name are only sent once the zone is confirmed.
                try await checkAccount()
            }
            for action in try notes() where action.kind == .create { try journal.end(action) }
            return .notThere
        }
    }

    /// Deletes the chapter for everybody, for good, after the person confirmed
    /// that. The same call goes on with a stop that wasn't confirmed or was
    /// interrupted. When it throws, nothing was sent.
    public func stop() async throws -> FriendStopOutcome {
        guard isMine else { throw FriendNotMade.wrongAccount }
        guard !isWorking else { return .notKnown(why: nil) }
        isWorking = true
        isNew = false
        defer { isWorking = false }
        guard try await source.account() == account else { throw FriendNotMade.wrongAccount }
        try Task.checkCancellation()
        let action: FriendAction
        if let old = try notes().first(where: { $0.kind == .stop }) {
            action = old
        } else {
            action = FriendAction(.stop, in: zone, person: account)
            try journal.begin(action)
        }
        do {
            // Once is enough: this zone's name never comes again.
            try await journal.waiting(for: action) { try await host.deleteZone() }
            // For another account "not there" would say nothing.
            guard try await journal.waiting(for: action, { try await source.account() }) == account else {
                return .notKnown(why: .wrongAccount)
            }
            settle(action)
            return .stopped
        } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(why: trouble)
        }
    }

    /// Whether the end of a stop isn't known.
    public var isStopping: Bool { (try? notes().contains { $0.kind == .stop }) == true }

    /// Whether a stop got there. Sends nothing.
    /// - Returns: nil if the chapter is still there.
    public func lookAfterStop() async -> FriendStopOutcome? {
        guard !isWorking, isMine, let action = try? notes().first(where: { $0.kind == .stop }) else { return .outdated }
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await journal.waiting(for: action) { try await read() }
            return nil
        } catch FriendReadFailure.nothingThere {
            return nil
        } catch FriendReadFailure.notThere {
            do { guard try await journal.waiting(for: action, { try await source.account() }) == account else { return .outdated } } catch {
                return .notKnown(why: FriendSendTrouble(error))
            }
            settle(action)
            return .stopped
        } catch { return .notKnown(why: FriendSendTrouble(error)) }
    }

    /// The person saw that it is still there, and keeps it. A request that
    /// was already on its way could still end it.
    public func callOffStop() throws { for note in try notes() where note.kind == .stop { try journal.giveUp(note) } }

    /// The zone is gone, so what else was asked of this chapter can't land
    /// any more. That first: a crash here leaves the stop to be finished.
    private func settle(_ stop: FriendAction) {
        for other in (try? notes()) ?? [] where other != stop { try? journal.giveUp(other) }
        try? journal.end(stop)
    }

    // MARK: Steps

    private var writerName: String { FriendRecordName.writer(account: account, zoneName: zone.zoneName) }

    private var isMine: Bool {
        zone.database == .privateDatabase && zone.zoneOwnerName == account && !account.isEmpty && account != FriendWriting.currentUser
    }

    private func notes() throws -> [FriendAction] {
        try journal.contents().actions.filter { $0.zoneName == zone.zoneName }
    }

    private func hasOtherNotes() throws -> Bool { try notes().contains { $0.kind != .create && $0.kind != .stop } }

    private func save(_ name: String, _ text: String) -> FriendSave {
        FriendSave(type: "Trip", name: name, systemFields: nil, fields: ["name": .string(text)])
    }

    private func checkAccount() async throws {
        guard try await source.account() == account else { throw FriendSendTrouble.wrongAccount }
        guard journal.isOpen else { throw FriendJournal.Trouble.closed }
    }

    private func checkBeforeSending() async throws {
        try await checkAccount()
        try Task.checkCancellation()
    }

    private func step(_ action: FriendAction, _ work: @MainActor () async throws -> Void) async throws {
        try await journal.waiting(for: action) { try await checkBeforeSending() }
        try await journal.waiting(for: action, work)
    }

    private func read() async throws -> FriendWholeChapter {
        try await FriendChapterReader(zone: zone, account: account, source: source).read()
    }

    private func look(at action: FriendAction) async throws -> FriendSetupOutcome {
        let whole: FriendWholeChapter
        do { whole = try await journal.waiting(for: action) { try await read() } } catch FriendReadFailure.notThere {
            guard action.phase == .settled else { return .unfinished(why: nil) }
            // It was there: somebody removed or stopped it on another device.
            // For another account "not there" would say nothing.
            try await journal.waiting(for: action) { try await checkAccount() }
            try journal.end(action)
            return .notThere
        } catch FriendReadFailure.nothingThere {
            return .unfinished(why: nil)
        }
        guard whole.reading.title != nil, whole.reading.writers[account]?.state == .open,
              try await journal.waiting(for: action, { try await host.isShareReady() }) else { return .unfinished(why: nil) }
        try? journal.end(action)
        return .ready(whole)
    }

    /// Nothing but the name and the starter's own unused record.
    private func isEmpty() async throws -> Bool {
        let chapter: FriendChapterReading
        do { chapter = try await read().reading } catch FriendReadFailure.nothingThere { return true }
        return chapter.photos.isEmpty && chapter.entries.isEmpty && chapter.unavailable.isEmpty
            && chapter.writers.allSatisfy { $0.key == account && !$0.value.isUsed }
    }

    /// Once something may have been sent, an error is never the answer.
    private func speaking(_ work: () async throws -> FriendSetupOutcome) async -> FriendSetupOutcome {
        do { return try await work() } catch {
            guard let trouble = FriendSendTrouble(error) else { return .outdated }
            return .unfinished(why: trouble)
        }
    }
}
