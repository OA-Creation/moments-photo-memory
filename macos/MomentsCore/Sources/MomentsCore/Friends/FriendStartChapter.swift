// high-risk: sharing: one new chapter with friends on its way: set up, sent to, found out about, taken away
import Foundation

/// The chapter that `FriendStartFlow` makes, in iCloud or made up for tests.
@MainActor
public protocol FriendStartChapter: AnyObject {
    /// Once for each chapter. When it throws, nothing was sent.
    func create(name: String) async throws -> FriendSetupOutcome
    func look() async -> FriendSetupOutcome
    /// Only an empty one, when the person asks.
    func remove() async -> FriendSetupOutcome
    func read() async throws -> FriendWholeChapter
    /// When it throws, nothing was sent.
    func send(
        _ step: FriendStep, seen: FriendWholeChapter, isStill: @escaping (FriendChapterWords) async -> Bool
    ) async throws -> FriendPostOutcome
    /// What became of a post that wasn't confirmed; nil if no note is left.
    func finish() async -> FriendPostOutcome?
    /// To send to friends. Nil if it can't be had now.
    func link() async -> URL?
}

/// `FriendChapterMaker` and `FriendSender` of one of the person's own
/// chapters. Keep one for a chapter in the whole app.
@MainActor
public final class FriendOwnChapter<Source: FriendChapterSource, Host: FriendChapterHost, Sink: FriendChapterSink>: FriendStartChapter {
    public var zone: FriendChapterZone { maker.zone }
    private let maker: FriendChapterMaker<Source, Host>
    private let sender: FriendSender<Source, Sink>
    private let journal: FriendJournal
    private let source: Source
    private let findLink: (FriendChapterZone) async -> URL?

    /// - Parameter zone: of a chapter from before; nil for a new one.
    public init?(
        zone: FriendChapterZone?, account: String, journal: FriendJournal, writing: MyWriting,
        source: (FriendChapterZone) -> Source, host: (FriendChapterZone) -> Host, sink: (FriendChapterZone) -> Sink,
        link: @escaping (FriendChapterZone) async -> URL?
    ) {
        if let zone {
            maker = FriendChapterMaker(zone: zone, account: account, journal: journal, source: source(zone), host: host(zone))
        } else if let new = FriendChapterMaker(newChapterOf: account, journal: journal, source: source, host: host) {
            maker = new
        } else { return nil }
        self.journal = journal
        self.source = source(maker.zone)
        sender = FriendSender(
            zone: maker.zone, account: account, journal: journal, writing: writing, source: self.source, sink: sink(maker.zone)
        )
        findLink = link
    }

    public func create(name: String) async throws -> FriendSetupOutcome { try await maker.create(name: name) }
    public func look() async -> FriendSetupOutcome { await maker.look() }
    public func remove() async -> FriendSetupOutcome { await maker.remove() }

    public func read() async throws -> FriendWholeChapter {
        do {
            return try await FriendChapterReader(zone: zone, account: maker.account, source: source).read()
        } catch {
            try Task.checkCancellation()
            throw FriendSendTrouble(error) ?? .wrongAccount
        }
    }

    public func send(
        _ step: FriendStep, seen: FriendWholeChapter, isStill: @escaping (FriendChapterWords) async -> Bool
    ) async throws -> FriendPostOutcome {
        try await sender.send(step, seen: seen, isStill: isStill)
    }

    public func finish() async -> FriendPostOutcome? {
        let notes: [FriendAction]
        do { notes = try journal.contents().actions.filter { $0.zone == zone && $0.kind == .post } } catch {
            return .notKnown(mayStillAppear: true, why: .ownFiles)
        }
        var last: FriendPostOutcome?
        for note in notes { last = await sender.finish(note) }
        return last
    }

    public func link() async -> URL? { await findLink(zone) }
}
