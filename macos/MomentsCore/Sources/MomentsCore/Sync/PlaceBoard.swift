// high-risk: sharing: tells the invited person's shared zone where their photos are
import Foundation

/// What the two zones of the invited person tell each other about where their
/// photos are (``SyncCoordinator/ownZone``). Each zone runs
/// in an engine of its own there, so neither may look into the other's state:
/// both write here, and any thread may read.
///
/// Memory only: attaching a zone fills in its part, and new engines get a new
/// board, so that nothing an old one still writes counts.
public final class PlaceBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var versions: [SyncSpace: [SyncRecordKey: SyncRecord]] = [:]
    private var reads = 0
    private var knowsOnlyPart = false
    private var unread = Set<SyncRecordKey>()
    private var missesUnknown = false
    private var readsAtPassStart: Int?
    private var shareWaits = false
    private var missing = false
    private var missingAnswers = 0

    public init() {}

    /// Joins one zone to the other one through this board. With `guests`, for
    /// a guest zone and an own zone whose `moments-shared` is not on this
    /// board: the guest zone asks the own zone, and nothing here ever stands
    /// for `moments-shared`, or its photos would seem to have left it.
    public func attach(_ coordinator: SyncCoordinator, guests: Bool = false) {
        let space = coordinator.space
        guard space == .shared || space == .own, coordinator.placeBoard !== self else { return }
        coordinator.placeBoard = self
        if space == .own || !guests {
            coordinator.state.onBaseChanged = { [weak self] key, record in self?.note(record, for: key, in: space) }
            var known: [SyncRecordKey: SyncRecord] = [:]
            coordinator.state.forEachBase { known[$0.key] = Self.short($0) }
            let filled = known
            lock.withLock { versions[space] = filled }
        }
        if space == .own {
            if !guests { coordinator.sharedZoneVersion = { [weak self] in self?.version(of: $0, in: .shared) } }
            noteUnread(coordinator.unreadPhotos)
            noteMissesUnknown(coordinator.missesUnknownRecords)
        } else {
            coordinator.ownZone = .init(
                version: { [weak self] in self?.version(of: $0, in: .own) },
                completedReads: { [weak self] in self?.lock.withLock { self?.reads } ?? 0 },
                knowsOnlyPart: { [weak self] in self?.lock.withLock { self?.knowsOnlyPart } ?? false }
            )
            coordinator.ownZone?.isUnread = { [weak self] key in self?.lock.withLock { self?.unread.contains(key) } ?? false }
            coordinator.ownZone?.missesUnknownRecords = { [weak self] in self?.lock.withLock { self?.missesUnknown } ?? false }
            coordinator.ownZone?.isMissing = { [weak self] in self?.isMissing ?? false }
            coordinator.ownZone?.missingAnswers = { [weak self] in self?.lock.withLock { self?.missingAnswers } ?? 0 }
            coordinator.ownZone?.isKnown = { [weak self] in
                self?.lock.withLock { self.map { $0.reads > 0 || $0.versions[.own]?.isEmpty == false } } ?? false
            }
            coordinator.ownZoneUnreadInPass = { [weak self] in self?.isUnreadInPass ?? true }
        }
    }

    // MARK: One pass over both engines

    public func beginPass() { lock.withLock { readsAtPassStart = reads; missing = false } }
    public func endPass() { lock.withLock { readsAtPassStart = nil; missing = false } }

    /// True between passes too: CloudKit's engine then sends by itself, though
    /// a move made on another device may not have been read.
    public var isUnreadInPass: Bool { lock.withLock { readsAtPassStart.map { reads <= $0 && !missing } ?? true } }

    /// iCloud answered in this pass that there is no own zone. The invited
    /// person's iPhone never makes one, so without a Mac nothing would ever be
    /// read, and what waits for that would wait for ever. The answer holds for
    /// this pass only: a Mac may make the zone at any time.
    public func noteOwnZoneMissing() {
        lock.withLock {
            if readsAtPassStart != nil, !missing { missingAnswers += 1 }
            missing = readsAtPassStart != nil
        }
    }
    private var isMissing: Bool { lock.withLock { missing } }

    /// Whether the shared zone has something queued that a read may let go.
    public var shareAwaitsRead: Bool { lock.withLock { shareWaits } && isUnreadInPass }
    public func noteShare(waits: Bool) { lock.withLock { shareWaits = waits } }

    // MARK: Written by the zones

    func noteCompletedRead() { lock.withLock { reads += 1; knowsOnlyPart = false; missing = false; missingAnswers = 0 } }
    func noteKnowsOnlyPart() { lock.withLock { knowsOnlyPart = true } }
    func noteUnread(_ photos: Set<SyncRecordKey>) { lock.withLock { unread = photos } }
    func noteMissesUnknown(_ misses: Bool) { lock.withLock { missesUnknown = misses } }

    private func note(_ record: SyncRecord?, for key: SyncRecordKey?, in space: SyncSpace) {
        lock.withLock {
            guard let key else { versions[space] = [:]; return }
            versions[space, default: [:]][key] = record.map(Self.short)
            if space == .own, record != nil { missing = false; missingAnswers = 0 }
        }
    }

    private func version(of key: SyncRecordKey, in space: SyncSpace) -> SyncRecord? {
        lock.withLock { versions[space]?[key] }
    }

    /// Words as they are, to merge from; of the rest only where it is.
    private static func short(_ record: SyncRecord) -> SyncRecord {
        guard !record.type.spec.fields.contains(where: \.isAuthoredText) else { return record }
        return SyncRecord(type: record.type, id: record.id, fields: record.fields.filter { $0.key == "tripID" })
    }
}
