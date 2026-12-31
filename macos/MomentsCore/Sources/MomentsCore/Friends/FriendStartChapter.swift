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
public final class FriendOwnChapter<Source: FriendChapterSource, Host: FriendChapterHost, Sink: FriendChapterSink>: FriendStartChapter, FriendStopDoor {
    public var zone: FriendChapterZone { maker.zone }
    private let maker: FriendChapterMaker<Source, Host>
    private let sender: FriendSender<Source, Sink>
    private let journal: FriendJournal
    private let source: Source
    private let findLink: (FriendChapterZone) async -> URL?

    /// - Parameters:
    ///   - zone: of a chapter from before; nil for a new one.
    ///   - sender: the one that every page of the app uses for that chapter.
    public init?(
        zone: FriendChapterZone?, account: String, journal: FriendJournal,
        source: (FriendChapterZone) -> Source, host: (FriendChapterZone) -> Host,
        sender: (FriendChapterZone) -> FriendSender<Source, Sink>?,
        link: @escaping (FriendChapterZone) async -> URL?
    ) {
        if let zone {
            maker = FriendChapterMaker(zone: zone, account: account, journal: journal, source: source(zone), host: host(zone))
        } else if let new = FriendChapterMaker(newChapterOf: account, journal: journal, source: source, host: host) {
            maker = new
        } else { return nil }
        self.journal = journal
        self.source = source(maker.zone)
        guard let sender = sender(maker.zone) else { return nil }
        self.sender = sender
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
        told(try await sender.send(step, seen: seen, isStill: isStill))
    }

    public func finish() async -> FriendPostOutcome? {
        let notes: [FriendAction]
        do { notes = try journal.contents().actions.filter { $0.zone == zone && $0.kind == .post } } catch {
            return .notKnown(mayStillAppear: true, why: .ownFiles)
        }
        var last: FriendPostOutcome?
        for note in notes { last = told(await sender.finish(note)) }
        return last
    }

    /// The page of the start says it, so the chapter needn't.
    private func told(_ outcome: FriendPostOutcome) -> FriendPostOutcome {
        if case .notThere = outcome { sender.forgetAllNotAdded() }
        return outcome
    }

    /// For a start that was interrupted, from the list of chapters. That says
    /// nothing about photos that aren't there, so the chapter does.
    public func finishInterrupted() async {
        guard let notes = try? journal.contents().actions.filter({ $0.zone == zone && $0.kind == .post }) else { return }
        for note in notes { _ = await sender.finish(note) }
        sender.writing.tellPages()
    }

    public func link() async -> URL? { await findLink(zone) }

    // MARK: Stopping

    public var isStopping: Bool { maker.isStopping }
    public func stop() async throws -> FriendStopOutcome { try await maker.stop() }
    public func lookAfterStop() async -> FriendStopOutcome? { await maker.lookAfterStop() }
    public func callOffStop() throws { try maker.callOffStop() }
}

/// A start that was interrupted, or whose end isn't known, for the list of
/// chapters. Nothing goes on by itself.
public struct FriendInterruptedStart: Equatable, Sendable, Identifiable {
    public let zone: FriendChapterZone
    /// Nothing of the person's was sent yet: an empty chapter may stand there.
    public let isEmpty: Bool
    public var id: FriendChapterZone { zone }

    /// Photos are among what isn't known. Else it was only words, perhaps
    /// written much later.
    public let hasPhotos: Bool

    public init(zone: FriendChapterZone, isEmpty: Bool, hasPhotos: Bool) {
        (self.zone, self.isEmpty, self.hasPhotos) = (zone, isEmpty, hasPhotos)
    }

    public static func all(in contents: FriendJournal.Contents) -> [FriendInterruptedStart] {
        let notes = contents.actions.filter { $0.isInPrivateDatabase && ($0.kind == .create || $0.kind == .post) }
        return Dictionary(grouping: notes) { $0.zone }.compactMap { zone, notes in
            zone.map {
                FriendInterruptedStart(
                    zone: $0, isEmpty: notes.allSatisfy { $0.kind == .create }, hasPhotos: notes.contains { !$0.photoNames.isEmpty }
                )
            }
        }.sorted { $0.zone.zoneName < $1.zone.zoneName }
    }
}
