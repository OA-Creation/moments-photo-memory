// high-risk: sharing: goes into a chapter shared with friends by its link
import Foundation

/// Where somebody stands who opened a chapter's link.
public enum FriendEntry: Equatable, Sendable {
    /// They are in and the chapter was read. Without a writer's record of
    /// their own in it they can't post yet: the starter's app makes it.
    case isIn(FriendChapterZone, FriendWholeChapter)
    case own(FriendChapterZone)
    /// They may come in, after they said so. Either the starter let them in,
    /// or they left before: then the old link needs no new yes.
    case mayAccept(FriendChapterZone)
    /// Only asking helps: see `FriendAsking`.
    case canAsk
    case newerVersion
    case somethingElse
    case leadsNowhere
    /// Accepting wasn't confirmed, or the chapter couldn't be read. Trying
    /// again by hand does no harm.
    case notKnown(why: FriendSendTrouble?)
    case outdated
}

/// Opens a chapter by its link. Everything is told by the link as iCloud
/// answers for it now, never by an answer from before a yes.
@MainActor
public final class FriendEntering<Cloud: FriendLinkCloud, Source: FriendChapterSource> {
    public let account: String
    private let journal: FriendJournal
    private let cloud: Cloud
    private let source: (FriendChapterZone) -> Source
    public private(set) var isOpen = true

    /// - Parameter account: the verified account that `journal` was opened for.
    public init(account: String, journal: FriendJournal, cloud: Cloud, source: @escaping (FriendChapterZone) -> Source) {
        self.account = account
        self.journal = journal
        self.cloud = cloud
        self.source = source
    }

    /// When the account changes.
    public func close() { isOpen = false }

    /// Reads where the person stands. Changes nothing.
    public func open(_ link: FriendChapterLink) async -> FriendEntry {
        await speaking { try await entry(try await look(at: link).meaning) }
    }

    /// Goes in, after the person said so, if they may. Then ask
    /// `FriendDeparture.standing` whether something of an earlier stay comes
    /// first.
    public func accept(_ link: FriendChapterLink) async -> FriendEntry {
        await speaking {
            let told = try await look(at: link)
            guard case .invited(let zone) = told.meaning else { return try await entry(told.meaning) }
            try Task.checkCancellation()
            // First, so that the question isn't lost if the app ends here. An
            // older wish to leave is over: they are out, and want in.
            let before = try journal.contents().actions.filter {
                [.enter, .leave, .comeBack].contains($0.kind) && $0.zone == zone && $0.person == account
            }
            try journal.begin(FriendAction(.enter, in: zone, person: account), insteadOf: before)
            var why: FriendSendTrouble?
            do { try await cloud.accept(told.invitation) } catch { why = FriendSendTrouble(error) }
            // Lost or not, the link says whether it worked.
            switch try await look(at: link).meaning {
            case .invited: return .notKnown(why: why)
            case .isIn(let now) where now != zone: return .notKnown(why: why)
            case let meaning: return try await entry(meaning)
            }
        }
    }

    private func look(at link: FriendChapterLink) async throws -> (meaning: FriendLinkMeaning, invitation: Cloud.Invitation) {
        try await checkAccount()
        let told = try await cloud.look(at: link, account: account)
        try await checkAccount()
        return told
    }

    private func entry(_ meaning: FriendLinkMeaning) async throws -> FriendEntry {
        switch meaning {
        case .canAsk: return .canAsk
        case .invited(let zone): return .mayAccept(zone)
        case .own(let zone): return .own(zone)
        case .newerVersion: return .newerVersion
        case .somethingElse: return .somethingElse
        case .isIn(let zone):
            let whole = try await FriendChapterReader(zone: zone, account: account, source: source(zone)).read()
            guard isOpen else { return .outdated }
            return .isIn(zone, whole)
        }
    }

    private func checkAccount() async throws {
        guard isOpen else { throw FriendReadFailure.outdated }
        let now = try await cloud.account()
        guard isOpen else { throw FriendReadFailure.outdated }
        guard now == account else { throw FriendSendTrouble.wrongAccount }
    }

    private func speaking(_ work: () async throws -> FriendEntry) async -> FriendEntry {
        do { return try await work() } catch FriendSendTrouble.gone { return isOpen ? .leadsNowhere : .outdated } catch {
            guard isOpen, let trouble = FriendSendTrouble(error) else { return .outdated }
            return .notKnown(why: trouble)
        }
    }
}
