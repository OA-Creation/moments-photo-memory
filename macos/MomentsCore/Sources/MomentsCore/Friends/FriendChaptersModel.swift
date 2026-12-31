// high-risk: sharing: what the list of chapters with friends and the join page show
import Foundation
import Observation

/// Where the list gets everything from: iCloud, or a made-up state for tests.
@MainActor
public struct FriendChaptersTools {
    /// Asking needs macOS 26 or iOS 26.
    public var canAsk: Bool
    public var read: ([FriendShelfCard]) async throws -> FriendShelfRead
    public var requests: () throws -> [FriendRequestNote]
    public var forget: (String) throws -> Void
    /// Sends nothing: see `FriendEntering.open`.
    public var open: (FriendChapterLink) async -> FriendEntry
    /// Goes in, after the person said so.
    public var accept: (FriendChapterLink) async -> FriendEntry
    /// One request for one tap.
    public var ask: (FriendChapterLink) async throws -> FriendAskOutcome
    /// The picture of one photo, on this device.
    public var picture: (FriendChapterZone, FriendPhotoID) async -> URL?

    public init(
        canAsk: Bool,
        read: @escaping ([FriendShelfCard]) async throws -> FriendShelfRead,
        requests: @escaping () throws -> [FriendRequestNote],
        forget: @escaping (String) throws -> Void,
        open: @escaping (FriendChapterLink) async -> FriendEntry,
        accept: @escaping (FriendChapterLink) async -> FriendEntry,
        ask: @escaping (FriendChapterLink) async throws -> FriendAskOutcome,
        picture: @escaping (FriendChapterZone, FriendPhotoID) async -> URL?
    ) {
        self.canAsk = canAsk
        self.read = read
        self.requests = requests
        self.forget = forget
        self.open = open
        self.accept = accept
        self.ask = ask
        self.picture = picture
    }
}

/// The list of chapters with friends and the way in by a link, for the pages
/// of both apps.
@MainActor
@Observable
public final class FriendChaptersModel {
    /// What the join page says under the field.
    public enum JoinNotice: Equatable, Sendable {
        /// The text holds no chapter link, or its link is to something else.
        case notALink
        /// iCloud finds nothing behind it: stopped, wrong or closed.
        case leadsNowhere
        case newerVersion
        /// Nothing was sent.
        case offline
        case failed
    }

    public enum JoinStep: Equatable, Sendable {
        /// Stay on the page; `notice` says why.
        case stay
        /// The request went out, or may have: the list says which.
        case asked
        /// They are in, or it is their own chapter: the list shows it.
        case isIn
        /// They may go in without a new yes, once they said so.
        case mayAccept(FriendChapterLink)
    }

    public private(set) var cards: [FriendShelfCard] = []
    public private(set) var requests: [FriendRequestNote] = []
    /// The person asked whether these were approved, and the last read, a
    /// whole one, didn't show it.
    private var unapproved: [FriendRequestNote] = []
    @ObservationIgnored private var checked: [FriendRequestNote] = []
    /// False also before the first read: then nothing may be called empty.
    public private(set) var isWhole = false
    /// The last read ended without telling everything.
    public private(set) var mayMissSome = false
    public private(set) var isReading = false
    public private(set) var isJoining = false
    public private(set) var notice: JoinNotice?
    public var canAsk: Bool { tools?.canAsk == true }
    /// Nobody is signed in, or sharing isn't ready: no list at all.
    public var isReady: Bool { tools != nil }

    /// Observed: the pages show nothing until it is there.
    private var tools: FriendChaptersTools?
    /// Goes up with the account, so that nothing of the last one arrives.
    @ObservationIgnored private var era = 0
    @ObservationIgnored private var newestRead = 0
    /// Goes up with each way in that starts or is let go.
    @ObservationIgnored private var newestJoin = 0

    public init() {}

    /// With the account, or nil without one. Forgets all that was shown.
    public func use(_ tools: FriendChaptersTools?) {
        era += 1
        self.tools = tools
        cards = []
        isWhole = false
        mayMissSome = false
        isReading = false
        isJoining = false
        notice = nil
        requests = []
        unapproved = []
        checked = []
        readRequests()
    }

    /// "Check for approval". Whether nothing was seen is said only after a
    /// whole read; a request that was approved is gone by then.
    public func check(_ request: FriendRequestNote) async {
        checked.append(request)
        await refresh()
    }

    public func isUnapproved(_ request: FriendRequestNote) -> Bool { unapproved.contains(request) }

    /// The newest read wins.
    public func refresh() async {
        guard let tools else { return }
        newestRead += 1
        let (mine, now) = (newestRead, era)
        isReading = true
        let read = try? await tools.read(cards)
        guard now == era, mine == newestRead else { return }
        isReading = false
        // Left the page meanwhile: that says nothing about the chapters.
        if Task.isCancelled, read == nil { return }
        if let read { cards = read.cards }
        isWhole = read?.isWhole == true
        mayMissSome = !isWhole
        readRequests()
        unapproved = isWhole ? unapproved + checked : []
        checked = []
    }

    public func picture(of card: FriendShelfCard) async -> URL? {
        guard let cover = card.cover, let tools else { return nil }
        let now = era
        let file = await tools.picture(card.zone, cover)
        return now == era ? file : nil
    }

    /// Only the reminder: a request can't be taken back.
    public func hide(_ request: FriendRequestNote) {
        try? tools?.forget(request.id)
        readRequests()
    }

    /// The text in the field changed, or the page closed.
    public func clearNotice() { notice = nil }

    /// Nobody waits for the running way in any more: its answer changes only
    /// the list, never a page.
    public func letGo() {
        newestJoin += 1
        isJoining = false
        notice = nil
    }

    /// The page said before who will see what. Looks first: whoever may go in
    /// already doesn't ask.
    public func askToJoin(_ text: String) async -> JoinStep {
        guard let link = FriendChapterLink(pasted: text) else { notice = .notALink; return .stay }
        return await joining { tools in
            do {
                switch try await tools.ask(link) {
                case .submitted, .notConfirmed: return .step(.asked)
                case .outdated: return .step(.stay)
                }
            } catch FriendNotAsked.meaning(let meaning) {
                switch meaning {
                case .isIn, .own: return .step(.isIn)
                case .invited: return .step(.mayAccept(link))
                case .newerVersion: return .say(.newerVersion)
                case .somethingElse, .canAsk: return .say(.notALink)
                }
            } catch FriendNotAsked.leadsNowhere {
                return .say(.leadsNowhere)
            } catch FriendSendTrouble.wait {
                return .say(.offline)
            } catch { return .say(.failed) }
        }
    }

    /// A link the system handed over. Sends nothing.
    public func look(at link: FriendChapterLink) async -> JoinStep {
        await joining { tools in Self.answer(await tools.open(link), link) }
    }

    /// The person's yes to going in.
    public func accept(_ link: FriendChapterLink) async -> JoinStep {
        await joining { tools in Self.answer(await tools.accept(link), link) }
    }

    private enum JoinAnswer {
        case step(JoinStep)
        /// Stays on the page, which says why.
        case say(JoinNotice)
    }

    private static func answer(_ entry: FriendEntry, _ link: FriendChapterLink) -> JoinAnswer {
        switch entry {
        case .isIn, .own: .step(.isIn)
        case .mayAccept: .step(.mayAccept(link))
        // The page to ask from is open already.
        case .canAsk, .outdated: .step(.stay)
        case .newerVersion: .say(.newerVersion)
        case .somethingElse: .say(.notALink)
        case .leadsNowhere: .say(.leadsNowhere)
        case .notKnown(.wait?): .say(.offline)
        case .notKnown: .say(.failed)
        }
    }

    /// One at a time: a second tap sends nothing.
    private func joining(_ work: (FriendChaptersTools) async -> JoinAnswer) async -> JoinStep {
        guard let tools, !isJoining else { return .stay }
        newestJoin += 1
        let (mine, now) = (newestJoin, era)
        isJoining = true
        notice = nil
        let answer = await work(tools)
        guard now == era else { return .stay }
        readRequests()
        if mine == newestJoin { isJoining = false }
        switch answer {
        case .step(let step): return step
        case .say(let why):
            if mine == newestJoin { notice = why }
            return .stay
        }
    }

    private func readRequests() { requests = (try? tools?.requests()) ?? requests }
}
