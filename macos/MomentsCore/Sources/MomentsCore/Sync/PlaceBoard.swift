// high-risk: sharing: tells the invited person's shared zone where their photos are
import Foundation

/// What the two zones of the invited person tell each other about where their
/// photos are (``SyncCoordinator/join(shared:own:enabled:)``). Each zone runs
/// in an engine of its own there, so neither may look into the other's state:
/// both write here, and any thread may read.
///
/// Memory only. Attaching a zone fills in its part.
public final class PlaceBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var versions: [SyncSpace: [SyncRecordKey: SyncRecord]] = [:]
    private var reads = 0
    private var knowsOnlyPart = false
    private var readsAtPassStart: Int?
    private var shareWaits = false

    public init() {}

    /// Joins one zone to the other one through this board, or parts them.
    public func attach(_ coordinator: SyncCoordinator, enabled: Bool) {
        let space = coordinator.space
        guard space == .shared || space == .own, coordinator.placeBoard !== self || !enabled else { return }
        guard enabled else {
            coordinator.placeBoard = nil
            coordinator.state.onBaseChanged = nil
            coordinator.ownZone = nil
            coordinator.ownZoneUnreadInPass = nil
            coordinator.sharedZoneVersion = nil
            return
        }
        coordinator.placeBoard = self
        coordinator.state.onBaseChanged = { [weak self] key, record in self?.note(record, for: key, in: space) }
        var known: [SyncRecordKey: SyncRecord] = [:]
        coordinator.state.forEachBase { known[$0.key] = Self.short($0) }
        let filled = known
        lock.withLock { versions[space] = filled }
        if space == .own {
            coordinator.sharedZoneVersion = { [weak self] in self?.version(of: $0, in: .shared) }
        } else {
            coordinator.ownZone = .init(
                version: { [weak self] in self?.version(of: $0, in: .own) },
                completedReads: { [weak self] in self?.lock.withLock { self?.reads } ?? 0 },
                knowsOnlyPart: { [weak self] in self?.lock.withLock { self?.knowsOnlyPart } ?? false }
            )
            coordinator.ownZoneUnreadInPass = { [weak self] in self?.isUnreadInPass ?? true }
        }
    }

    /// The engines were replaced: what they wrote counts no more.
    public func clear() {
        lock.withLock {
            versions = [:]
            reads = 0
            knowsOnlyPart = false
            readsAtPassStart = nil
            shareWaits = false
        }
    }

    // MARK: One pass over both engines

    public func beginPass() { lock.withLock { readsAtPassStart = reads } }
    public func endPass() { lock.withLock { readsAtPassStart = nil } }

    /// True between passes too: CloudKit's engine then sends by itself, though
    /// a move made on another device may not have been read.
    public var isUnreadInPass: Bool { lock.withLock { readsAtPassStart.map { reads <= $0 } ?? true } }

    /// Whether the shared zone has something queued that a read may let go.
    public var shareAwaitsRead: Bool { lock.withLock { shareWaits } && isUnreadInPass }
    public func noteShare(waits: Bool) { lock.withLock { shareWaits = waits } }

    // MARK: Written by the zones

    func noteCompletedRead() { lock.withLock { reads += 1; knowsOnlyPart = false } }
    func noteKnowsOnlyPart() { lock.withLock { knowsOnlyPart = true } }

    private func note(_ record: SyncRecord?, for key: SyncRecordKey?, in space: SyncSpace) {
        lock.withLock {
            guard let key else { versions[space] = [:]; return }
            versions[space, default: [:]][key] = record.map(Self.short)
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
