import Foundation

/// Lets at most `limit` jobs go on at once. The rest wait in the order they
/// came; one whose task is cancelled leaves the queue at once, so cells that
/// scrolled away hold nobody up.
public actor SlotGate {
    private let limit: Int
    private var taken = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    public init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// True once a slot is held, which `release()` must give back. False, with
    /// nothing held, only when the task was cancelled.
    public func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if taken < limit {
            taken += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    public func release() {
        guard waiters.isEmpty else {
            waiters.removeFirst().continuation.resume(returning: true)
            return
        }
        taken = max(0, taken - 1)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

/// The places thumbnails are made in: some for work on the device (reading
/// the disk cache, decoding, scaling, writing), others for waiting on a
/// download. A slow download therefore never holds the place of a thumbnail
/// that is ready on disk.
///
/// A downloaded picture keeps its download place until it gets a local one
/// again, so at most `downloads` of them wait in memory, however many arrive
/// at once.
public struct ThumbnailLoadSlots: Sendable {
    private let local: SlotGate
    private let network: SlotGate

    public init(local: Int, downloads: Int) {
        self.local = SlotGate(limit: local)
        self.network = SlotGate(limit: downloads)
    }

    /// Runs `work` in a local place. Nil when the task was cancelled before
    /// one was free.
    public func load<Value: Sendable>(_ work: @Sendable (Turn) async -> Value?) async -> Value? {
        guard await local.acquire() else { return nil }
        let turn = Turn(local: local, network: network)
        let value: Value? = await work(turn)
        await turn.end()
        return value
    }

    /// One load's place. Used by that load alone, one step after another.
    public actor Turn {
        private let local: SlotGate
        private let network: SlotGate
        private var holdsLocal = true

        fileprivate init(local: SlotGate, network: SlotGate) {
            self.local = local
            self.network = network
        }

        /// Gives the local place away while `fetch` waits for the network and
        /// takes one again before returning. Nil when the download brought
        /// nothing, or when the task was cancelled: the load then holds no
        /// place any more and has to stop.
        public func download<Value: Sendable>(_ fetch: @Sendable () async -> Value?) async -> Value? {
            guard holdsLocal, !Task.isCancelled else { return nil }
            holdsLocal = false
            await local.release()
            guard await network.acquire() else { return nil }
            let fetched: Value? = await fetch()
            holdsLocal = await local.acquire()
            await network.release()
            return holdsLocal ? fetched : nil
        }

        fileprivate func end() async {
            guard holdsLocal else { return }
            holdsLocal = false
            await local.release()
        }
    }
}
