// high-risk: sharing: stops a chapter with friends for good, after its starter said so
import Foundation
import Observation

/// What stopping a chapter asks of iCloud. Only the Mac has it.
@MainActor
public protocol FriendStopDoor: AnyObject {
    /// A stop was sent, and its end isn't known.
    var isStopping: Bool { get }
    func read() async throws -> FriendWholeChapter
    /// Deletes the chapter for everybody. When it throws, nothing was sent.
    func stop() async throws -> FriendStopOutcome
    /// Nil if the chapter is still there. Sends nothing.
    func lookAfterStop() async -> FriendStopOutcome?
    func callOffStop() throws
}

/// "Stop sharing…" of a chapter that this person started. One for a chapter
/// in the whole app. Nothing is deleted without a yes that named the photos,
/// and nothing says that it stopped before iCloud did.
@MainActor
@Observable
public final class FriendStopModel {
    public struct Question: Equatable, Sendable, Identifiable {
        public let id = UUID()
        public let photos: Int
        let names: Set<String>
    }

    public private(set) var question: Question?
    /// m17: friends may still see it.
    public private(set) var isUnknown = false
    public private(set) var notice: FriendPeopleModel.Notice?
    public var isWorking: Bool { work.isWorking }
    public var mayStop: Bool { !isWorking && writing.deletion(in: zone.zoneName) == nil }

    @ObservationIgnored private let zone: FriendChapterZone
    @ObservationIgnored private let door: any FriendStopDoor
    @ObservationIgnored private let writing: MyWriting
    @ObservationIgnored private var pages: [FriendPeopleModel.Page] = []
    @ObservationIgnored private var answered: Set<UUID> = []
    private let work = FriendPageWork()

    public init(zone: FriendChapterZone, door: any FriendStopDoor, writing: MyWriting) {
        self.zone = zone
        self.door = door
        self.writing = writing
        isUnknown = door.isStopping
    }

    func show(on page: FriendReadingModel) {
        pages.removeAll { $0.model == nil }
        pages.append(FriendPeopleModel.Page(model: page))
        notice = nil
    }

    /// Somebody else is signed in now.
    public func close() {
        work.close()
        (question, notice, isUnknown) = (nil, nil, false)
    }

    /// Reads first, so that the question names what is there now.
    public func ask() async {
        guard mayStop else { return }
        await work.run {
            self.notice = nil
            await self.askNow()
        }
    }

    private func askNow() async {
        do {
            let question = Self.question(try await door.read())
            if !work.isClosed { self.question = question }
        } catch { await failed(error) }
    }

    private static func question(_ chapter: FriendWholeChapter) -> Question {
        // Also those this app can't show: they go, too.
        let unread = chapter.reading.unavailable.filter { if case .photo = $0.kind { true } else { false } }.map(\.name)
        let names = Set(chapter.reading.photos.map(\.id.name) + unread)
        return Question(photos: names.count, names: names)
    }

    /// "Check" (m17) only looks. If the chapter is still there, it asks again.
    /// The person always sees something of it.
    public func check() async {
        await work.idle()
        guard isUnknown, !isWorking else { return }
        guard mayStop else { return notice = .failed }
        await work.run {
            self.notice = nil
            switch await self.door.lookAfterStop() {
            case .stopped?: self.hasStopped()
            case .notKnown(let why)?: self.notice = FriendPeopleModel.notice(why)
            case .outdated?:
                self.isUnknown = self.door.isStopping
                if self.isUnknown { self.notice = .failed }
            case nil: await self.askNow()
            }
        }
    }

    /// The question went away without an answer, or right before one is heard.
    public func hide(_ asked: Question) { if question == asked { question = nil } }

    /// "Cancel". After a stop that didn't arrive the chapter goes on.
    public func cancel(_ asked: Question) {
        guard answered.insert(asked.id).inserted else { return }
        if question == asked { question = nil }
        guard isUnknown, !isWorking else { return }
        try? door.callOffStop()
        isUnknown = door.isStopping
    }

    /// The person's yes. It counts once.
    @discardableResult
    public func stop(_ asked: Question) -> Task<Void, Never>? {
        guard !work.isClosed, answered.insert(asked.id).inserted else { return nil }
        if question == asked { question = nil }
        return Task {
            await self.work.idle()
            await self.work.run { await self.stopNow(asked) }
        }
    }

    private func stopNow(_ asked: Question) async {
        guard writing.deletion(in: zone.zoneName) == nil else { return notice = .failed }
        notice = nil
        writing.setDeletion(MyWritingDeletion(name: FriendRecordName.heading), in: zone.zoneName)
        defer { writing.setDeletion(nil, in: zone.zoneName) }
        do {
            let now = Self.question(try await door.read())
            // Somebody added more than was named.
            guard now.names.isSubset(of: asked.names) else { return question = now }
            switch try await door.stop() {
            case .stopped: hasStopped()
            case .notKnown(let why):
                isUnknown = door.isStopping
                if !isUnknown { notice = FriendPeopleModel.notice(why) }
            case .outdated: break
            }
        } catch { await failed(error) }
    }

    private func failed(_ error: any Error) async {
        guard !work.isClosed else { return }
        if case FriendSendTrouble.noAccess = error { for page in pages.compactMap(\.model) { Task { await page.refresh() } } }
        notice = FriendPeopleModel.notice(error)
    }

    private func hasStopped() {
        guard !work.isClosed else { return }
        (question, notice, isUnknown) = (nil, nil, false)
        for page in pages.compactMap(\.model) { page.end() }
    }

    /// iCloud has no such chapter any more. After a stop that is its end.
    func endsStopping() async -> Bool {
        guard door.isStopping else { return false }
        // The answer to it is on its way and says so.
        if isWorking { return true }
        guard await door.lookAfterStop() == .stopped else { return false }
        hasStopped()
        return true
    }
}
