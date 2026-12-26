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
    private var unreadNames = Set<String>()
    private var ownNames: ((SyncRecordKey) -> String)?
    private var readsAtPassStart: Int?
    private var shareWaits = false
    private var missing = false

    public init() {}

    /// Joins one zone to the other one through this board.
    public func attach(_ coordinator: SyncCoordinator) {
        let space = coordinator.space
        guard space == .shared || space == .own, coordinator.placeBoard !== self else { return }
        coordinator.placeBoard = self
        coordinator.state.onBaseChanged = { [weak self] key, record in self?.note(record, for: key, in: space) }
        var known: [SyncRecordKey: SyncRecord] = [:]
        coordinator.state.forEachBase { known[$0.key] = Self.short($0) }
        let filled = known
        lock.withLock { versions[space] = filled }
        if space == .own {
            coordinator.sharedZoneVersion = { [weak self] in self?.version(of: $0, in: .shared) }
            let names = coordinator.recordNames
            lock.withLock { ownNames = names }
            noteUnread(coordinator.unreadPhotos)
            noteUnread(names: coordinator.unreadNames)
        } else {
            coordinator.ownZone = .init(
                version: { [weak self] in self?.version(of: $0, in: .own) },
                completedReads: { [weak self] in self?.lock.withLock { self?.reads } ?? 0 },
                knowsOnlyPart: { [weak self] in self?.lock.withLock { self?.knowsOnlyPart } ?? false }
            )
            coordinator.ownZone?.isUnread = { [weak self] key in self?.isUnread(key) ?? false }
            coordinator.ownZone?.hasUnread = { [weak self] in self?.lock.withLock { self.map { !$0.unread.isEmpty || !$0.unreadNames.isEmpty } } ?? false }
            coordinator.ownZone?.isMissing = { [weak self] in self?.isMissing ?? false }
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
    public func noteOwnZoneMissing() { lock.withLock { missing = readsAtPassStart != nil } }
    private var isMissing: Bool { lock.withLock { missing } }

    /// Whether the shared zone has something queued that a read may let go.
    public var shareAwaitsRead: Bool { lock.withLock { shareWaits } && isUnreadInPass }
    public func noteShare(waits: Bool) { lock.withLock { shareWaits = waits } }

    // MARK: Written by the zones

    func noteCompletedRead() { lock.withLock { reads += 1; knowsOnlyPart = false; missing = false } }
    func noteKnowsOnlyPart() { lock.withLock { knowsOnlyPart = true } }
    func noteUnread(_ photos: Set<SyncRecordKey>) { lock.withLock { unread = photos } }
    func noteUnread(names: Set<String>) { lock.withLock { unreadNames = names } }

    private func isUnread(_ photo: SyncRecordKey) -> Bool {
        let (known, names, nameOf) = lock.withLock { (unread.contains(photo), unreadNames, ownNames) }
        return known || (!names.isEmpty && nameOf.map { names.contains($0(photo)) } == true)
    }

    private func note(_ record: SyncRecord?, for key: SyncRecordKey?, in space: SyncSpace) {
        lock.withLock {
            guard let key else { versions[space] = [:]; return }
            versions[space, default: [:]][key] = record.map(Self.short)
            if space == .own, record != nil { missing = false }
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
