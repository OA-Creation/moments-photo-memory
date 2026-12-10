import Foundation
import SwiftData

/// Trip and chapter edits on a context of their own, off the main thread.
/// Moving hundreds of photos reads them, moves them, writes the correction
/// log and saves here; the main context and the pages see the result through
/// the save, as they see any other context's. Made inside the detached task
/// that uses it (as `PeopleScanStore` is), so its context and objects live
/// and are freed off the main thread.
@ModelActor
actor TripEditWorker {
    /// Runs `change` here and returns what Undo needs, or nil when a save
    /// failed: then nothing of it is kept here, and the caller makes the
    /// change on the main context instead, where a failed save stays on
    /// screen and can be tried again.
    func edit(continuing undo: TripEdits.Undo, defaults: any DecisionStore, _ change: @Sendable (TripEdits.Session) -> Void) -> TripEdits.Undo? {
        let session = TripEdits.Session(context: modelContext, defaults: defaults, continuing: undo)
        TripEditTimings.step("worker: whole edit") { change(session) }
        guard !session.saveFailed else {
            modelContext.rollback()
            return nil
        }
        return session.undo
    }

    /// False when the save failed; nothing of it is kept here then.
    func undo(_ undo: TripEdits.Undo, defaults: any DecisionStore) -> Bool {
        TripEditTimings.step("worker: whole undo") { TripEdits.undo(undo, context: modelContext, defaults: defaults) }
        guard !modelContext.hasChanges else {
            modelContext.rollback()
            return false
        }
        return true
    }

    /// Runs `work` on this context. False when something it changed was not
    /// saved; nothing of it is kept here then.
    func perform(_ work: @Sendable (ModelContext) -> Void) -> Bool {
        TripEditTimings.step("worker: whole job") { work(modelContext) }
        guard !modelContext.hasChanges else {
            modelContext.rollback()
            return false
        }
        return true
    }

    /// Runs `work` on this context and returns what it hands back, or nil
    /// when something it changed was not saved; nothing of it is kept here
    /// then.
    func run<Result: Sendable>(_ work: @Sendable (ModelContext) -> Result) -> Result? {
        let result: Result = TripEditTimings.step("worker: whole job") { work(modelContext) }
        guard !modelContext.hasChanges else {
            modelContext.rollback()
            return nil
        }
        return result
    }
}

/// Queues edits for `TripEditWorker`: one at a time, in the order asked, so a
/// second edit always sees the first one saved. Edits made on the main
/// context wait for the queue too (`whenIdle`), so the two never write the
/// same trip at once.
@MainActor
enum BackgroundTripEdits {
    private static var last: Task<Void, Never>?
    /// Edits and undos queued or running.
    private static var running = 0
    private static var waiting: [@MainActor () -> Void] = []

    /// No edit is queued or running on the worker.
    static var isIdle: Bool { running == 0 }

    /// Runs `body` now when the queue is empty, otherwise once it is, in the
    /// order asked.
    static func whenIdle(_ body: @escaping @MainActor () -> Void) {
        guard !isIdle else {
            waiting.append(body)
            return
        }
        body()
    }

    private static func started() { running += 1 }

    private static func finished() {
        running -= 1
        // A body may queue a new edit: the rest wait for that one too.
        while isIdle, !waiting.isEmpty {
            let body = waiting.removeFirst()
            body()
        }
    }

    /// Runs `change` off the main thread after the edits queued before it.
    /// `change` gets a session on the worker's context: it finds its trip or
    /// chapter there by id (`Session.trip(id:)`, `Session.group(id:)`), never
    /// through a model object of the main context.
    /// A save that fails on the worker is made again on `container`'s main
    /// context, where it stays on screen until saving works.
    static func edit(
        container: ModelContainer,
        continuing undo: TripEdits.Undo = TripEdits.Undo(),
        defaults: any DecisionStore = TripAssignmentLocks.store,
        _ change: @escaping @Sendable (TripEdits.Session) -> Void
    ) async -> TripEdits.Undo {
        started()
        defer { finished() }
        let previous: Task<Void, Never>? = last
        let task = Task.detached(priority: .userInitiated) { () -> TripEdits.Undo? in
            await previous?.value
            let worker = TripEditWorker(modelContainer: container)
            return await worker.edit(continuing: undo, defaults: defaults, change)
        }
        last = Task { _ = await task.value }
        if let done = await task.value { return done }
        MomentsLog.error(.trips, "trip-edit-worker-save-failed")
        let session = TripEdits.Session(context: container.mainContext, defaults: defaults, continuing: undo)
        change(session)
        return session.undo
    }

    /// Puts back what one edit changed, off the main thread, in turn; on the
    /// main context when the worker's save fails.
    static func undo(_ undo: TripEdits.Undo, container: ModelContainer, defaults: any DecisionStore = TripAssignmentLocks.store) async {
        started()
        defer { finished() }
        let previous: Task<Void, Never>? = last
        let task = Task.detached(priority: .userInitiated) { () -> Bool in
            await previous?.value
            let worker = TripEditWorker(modelContainer: container)
            return await worker.undo(undo, defaults: defaults)
        }
        last = Task { _ = await task.value }
        guard !(await task.value) else { return }
        MomentsLog.error(.trips, "trip-edit-worker-save-failed")
        TripEdits.undo(undo, context: container.mainContext, defaults: defaults)
    }

    /// Queues `work` for the worker's context, off the main thread, after
    /// the edits queued before it; it counts as queued as soon as this
    /// returns, so edits asked for later wait for it. `work` saves what it
    /// changes; when a save fails there, it runs again on `container`'s main
    /// context before the next queued edit starts. Done once the returned
    /// task is.
    @discardableResult
    static func perform(container: ModelContainer, _ work: @escaping @Sendable (ModelContext) -> Void) -> Task<Void, Never> {
        started()
        let previous: Task<Void, Never>? = last
        let onWorker = Task.detached(priority: .userInitiated) { () -> Bool in
            await previous?.value
            let worker = TripEditWorker(modelContainer: container)
            return await worker.perform(work)
        }
        let done = Task { @MainActor () -> Void in
            defer { finished() }
            guard !(await onWorker.value) else { return }
            MomentsLog.error(.trips, "trip-edit-worker-save-failed")
            work(container.mainContext)
        }
        last = done
        return done
    }

    /// As `perform`, for work that hands back what it did (the joins after an
    /// import, `SameTripImport.joinNewChapters`): queued after the edits
    /// before it, run on the worker's context, and again on `container`'s
    /// main context when the worker's save fails.
    static func run<Result: Sendable>(container: ModelContainer, _ work: @escaping @Sendable (ModelContext) -> Result) async -> Result {
        started()
        defer { finished() }
        let previous: Task<Void, Never>? = last
        let task = Task.detached(priority: .userInitiated) { () -> Result? in
            await previous?.value
            let worker = TripEditWorker(modelContainer: container)
            return await worker.run(work)
        }
        last = Task { _ = await task.value }
        if let done = await task.value { return done }
        MomentsLog.error(.trips, "trip-edit-worker-save-failed")
        return work(container.mainContext)
    }
}

extension TripEdits.Session {
    /// The trip with this id in the session's context.
    func trip(id: String) -> Trip? {
        let descriptor = FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })
        return (try? context.fetch(descriptor))?.first
    }

    /// The chapter (not a trip) with this id in the session's context.
    func group(id: String) -> UserGroup? {
        let descriptor = FetchDescriptor<UserGroup>(predicate: #Predicate { $0.id == id })
        return (try? context.fetch(descriptor))?.first
    }
}
