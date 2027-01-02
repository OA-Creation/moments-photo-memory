import AppKit
import Foundation
import ImageIO
import MomentsCore
import Observation
import SwiftData
import SwiftUI

extension Notification.Name {
    static let momentsPeopleScanRequested = Notification.Name("Moments.PeopleScanRequested")
}

struct PeopleScanDisplayProgress: Equatable {
    let completed: Int
    let total: Int
    let skippedUnavailable: Int
    let isPaused: Bool
}

struct PeopleFaceSnapshot: Sendable {
    let id: String
    let personID: String?
    let clusterID: String?
    let confirmed: Bool
    let assignmentSource: String
    let rejectedPersonIDs: String
    let embedding: Data
    var createdAt: Date = .distantPast
    var updatedAt: Date = .distantPast
    /// The photo the face was found in. Empty means unknown, which turns off
    /// the one-face-per-photo rule for that face.
    var mediaID: String = ""
    /// Detector capture quality, 0...1. Unknown counts as sharp, so a snapshot
    /// built without a quality keeps the grouping it had.
    var quality: Double = 1
    /// The photo's capture day in the local calendar, as days since the
    /// reference date.
    var day: Double? = nil
}

struct PeoplePersonSnapshot: Sendable {
    let id: String
    /// Has a name and is not hidden: counted for the grouping's log line only.
    var isNamedAndShown: Bool = false
}

struct PeopleFaceAssignment: Sendable {
    let id: String
    var personID: String?
    var clusterID: String?
    var confirmed: Bool
    var assignmentSource: String
}

struct PeopleAssignmentResult: Sendable {
    let assignments: [PeopleFaceAssignment]
    let clusteringStopped: Bool
    /// The planner's "same person?" questions, shown and answered by later tasks.
    var questions: [PeoplePlannerQuestion] = []
}

struct PeopleStoreAssignmentSnapshot: Sendable {
    let faces: [PeopleFaceSnapshot]
    let people: [PeoplePersonSnapshot]
}

/// The faces' state before "Ignore this group", so the change can be taken
/// back: the faces return to their old grouping and the hidden person goes.
struct IgnoredFacesSnapshot {
    struct FaceState {
        let faceID: String
        let personID: String?
        let clusterID: String?
        let confirmed: Bool
        let assignmentSource: String

        init(_ face: FaceObservation) {
            faceID = face.id
            personID = face.personID
            clusterID = face.clusterID
            confirmed = face.confirmed
            assignmentSource = face.assignmentSource
        }
    }

    let faces: [FaceState]

    init(_ faces: [FaceObservation]) {
        self.faces = faces.map { (face: FaceObservation) -> FaceState in FaceState(face) }
    }

    /// Puts every face back where it was and removes the person the click
    /// created, unless a later scan gave that person more faces to keep.
    @MainActor
    func restore(hiddenPersonID: String, context: ModelContext) {
        let ids: [String] = faces.map { (state: FaceState) -> String in state.faceID }
        let stored: [FaceObservation] = (try? context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate { ids.contains($0.id) }))) ?? []
        let byID: [String: FaceObservation] = Dictionary(
            stored.map { (face: FaceObservation) -> (String, FaceObservation) in (face.id, face) },
            uniquingKeysWith: { (first: FaceObservation, _: FaceObservation) -> FaceObservation in first }
        )
        for state in faces {
            guard let face = byID[state.faceID] else { continue }
            face.personID = state.personID
            face.clusterID = state.clusterID
            face.confirmed = state.confirmed
            face.assignmentSource = state.assignmentSource
            face.updatedAt = .edited(after: face.updatedAt)
        }
        let people: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        guard let person = people.first(where: { (person: Person) -> Bool in person.id == hiddenPersonID }) else { return }
        var stillUsed = FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID == hiddenPersonID })
        stillUsed.fetchLimit = 1
        let remaining = (try? context.fetch(stillUsed)) ?? []
        if remaining.isEmpty { context.delete(person) }
    }
}

enum PeopleFacePicker {
    /// The face that represents a group: the key photo the user chose, else a
    /// user-confirmed face, then the sharpest. Every People surface shows this
    /// face's aligned crop, never the whole source photo, so a multi-person
    /// photo shows one face.
    static func cover(_ faces: [FaceObservation], keyFaceID: String? = nil) -> FaceObservation? {
        if let keyFaceID, let key = faces.first(where: { $0.id == keyFaceID }) { return key }
        return faces.max { lhs, rhs in
            let left = lhs.confirmed && lhs.assignmentSource == "user"
            let right = rhs.confirmed && rhs.assignmentSource == "user"
            if left != right { return !left }
            return lhs.quality < rhs.quality
        }
    }
}

actor PeopleScanCoordinator {
    private var running: Task<Void, Never>?
    private var generation = 0

    func run(_ operation: @escaping @Sendable () async -> Void) async {
        running?.cancel()
        _ = await running?.result
        generation += 1
        let token = generation
        let next = Task { await operation() }
        running = next
        await next.value
        if token == generation { running = nil }
    }

    func cancel() async {
        let token = generation
        running?.cancel()
        _ = await running?.result
        if token == generation { running = nil }
    }
}

@MainActor
@Observable
final class PeopleScanController {
    enum State: Equatable {
        case idle
        case scanning
        case unavailable
        case finished
        case failed
    }

    private(set) var state: State = .idle
    private(set) var progress = PeopleScanDisplayProgress(completed: 0, total: 0, skippedUnavailable: 0, isPaused: false)
    private let embedder: any FaceEmbedder
    private var container: ModelContainer?
    private var task: Task<Void, Never>?
    private var activePipeline: PeopleScanPipeline?
    private var activeScanID = UUID()
    private let coordinator = PeopleScanCoordinator()

    init(embedder: any FaceEmbedder = SFaceCoreMLEmbedder()) {
        self.embedder = embedder
        if !embedder.isAvailable { state = .unavailable }
    }

    var isAvailable: Bool { embedder.isAvailable }
    var isScanning: Bool { state == .scanning }

    func configure(container: ModelContainer) {
        self.container = container
    }

    /// Set while a scan runs and cleared when it ends on its own, so a scan
    /// cut short by quitting can be told from one that finished. Kept with
    /// the library, next to the grouping version, not in the app's settings.
    static let unfinishedKey = "moments.people.scanUnfinished"
    /// A scan was asked for while one was running: the running one took its
    /// list of photos before, so another look follows it.
    private var requestedAgain = false

    func scanIfNeeded() {
        guard isAvailable, let container else { return }
        guard task == nil else {
            requestedAgain = true
            return
        }
        Task { @MainActor [weak self] in
            let hasWork = (try? await Self.hasWork(container: container)) ?? false
            // Nothing left of a scan that was cut short: stop asking at launch.
            if !hasWork { LibraryDecisions.shared.removeObject(forKey: Self.unfinishedKey) }
            guard hasWork, let self, self.task == nil else { return }
            self.start()
        }
    }

    /// At launch: picks a scan up again when the last one was cut short, or
    /// when the grouping rules changed since the last full run. It does not
    /// ask "is anything pending?": a photo that cannot be loaded stays
    /// pending for good and would start a scan at every launch.
    func resumeIfInterrupted() {
        let groupedWith: Int = LibraryDecisions.shared.integer(forKey: PeopleScanStore.groupingVersionKey)
        let outdated: Bool = groupedWith < PeopleScanStore.groupingVersion
        let unfinished: Bool = LibraryDecisions.shared.bool(forKey: Self.unfinishedKey)
        guard unfinished || outdated else { return }
        scanIfNeeded()
    }

    /// Makes the store inside the detached task that uses it and returns only
    /// the answer, so nothing on the main actor holds the last reference and
    /// the store's context and objects are freed off the main thread.
    nonisolated static func hasWork(container: ModelContainer, defaults: any DecisionStore = LibraryDecisions.shared) async throws -> Bool {
        try await Task.detached(priority: .utility) {
            let store = PeopleScanStore(modelContainer: container)
            return try await store.hasWork(defaults: defaults)
        }.value
    }

    /// Every runScan step gets one short-lived store inside the detached task
    /// that uses it. The task's end releases it on its own thread, so a store
    /// dropped on the main actor cannot free a whole fetched library there,
    /// and only plain Sendable values cross back to the caller.
    nonisolated static func pendingDescriptors(container: ModelContainer) async throws -> [PeopleMediaDescriptor] {
        try await Task.detached(priority: .utility) {
            let store = PeopleScanStore(modelContainer: container)
            return try await store.pendingDescriptors()
        }.value
    }

    nonisolated static func save(container: ModelContainer, results: [PeopleScanResult], scannedIDs: [String], failedIDs: [String] = []) async throws {
        try await Task.detached(priority: .utility) {
            let store = PeopleScanStore(modelContainer: container)
            try await store.save(results: results, scannedIDs: scannedIDs, failedIDs: failedIDs, version: 1)
        }.value
    }

    nonisolated static func assignmentSnapshot(container: ModelContainer) async throws -> PeopleStoreAssignmentSnapshot {
        try await Task.detached(priority: .utility) {
            let store = PeopleScanStore(modelContainer: container)
            return try await store.assignmentSnapshot()
        }.value
    }

    nonisolated static func apply(container: ModelContainer, assignments: [PeopleFaceAssignment], snapshots: [PeopleFaceSnapshot]) async throws {
        try await Task.detached(priority: .utility) {
            let store = PeopleScanStore(modelContainer: container)
            try await store.apply(assignments: assignments, snapshots: snapshots)
        }.value
    }

    func start() {
        guard isAvailable, let container else {
            state = .unavailable
            return
        }
        let scanID = UUID()
        activeScanID = scanID
        state = .scanning
        LibraryDecisions.shared.set(true, forKey: Self.unfinishedKey)
        progress = PeopleScanDisplayProgress(completed: 0, total: 0, skippedUnavailable: 0, isPaused: false)
        let embedder = self.embedder
        let coordinator = self.coordinator
        task = Task { @MainActor [weak self] in
            await coordinator.run { [weak self] in
                await self?.runScan(container: container, embedder: embedder, scanID: scanID)
            }
            guard let self, self.activeScanID == scanID else { return }
            self.task = nil
            if self.requestedAgain {
                self.requestedAgain = false
                self.scanIfNeeded()
            }
        }
    }

    private final class WeakControllerBox: @unchecked Sendable {
        weak var value: PeopleScanController?
        init(_ value: PeopleScanController) { self.value = value }
    }

    private final class PauseFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sawPause = false
        /// True when this call starts the pause.
        @discardableResult
        func markPaused() -> Bool {
            lock.withLock {
                defer { sawPause = true }
                return !sawPause
            }
        }
        func consumePaused() -> Bool {
            lock.withLock {
                let current = sawPause
                sawPause = false
                return current
            }
        }
    }

    /// Number of scanned photos buffered between SwiftData commits (reduces
    /// `ModelContext.didSave` notifications by ~8× on large first-time imports).
    nonisolated static let defaultSaveBatchSize = 128
    /// Maximum wall time before a partial batch is committed so slow scans
    /// still checkpoint progress regularly.
    nonisolated static let defaultSaveMaxInterval: TimeInterval = 5

    @discardableResult
    nonisolated static func runScanLoop(
        descriptors: [PeopleMediaDescriptor],
        pipeline: PeopleScanPipeline,
        saveBatchSize: Int = defaultSaveBatchSize,
        saveMaxInterval: TimeInterval = defaultSaveMaxInterval,
        loadImage: @escaping @Sendable (PeopleMediaDescriptor) async -> CGImage? = {
            await PeopleImageLoader.load($0, allowDownload: false)
        },
        saveBatch: @escaping @Sendable (_ results: [PeopleScanResult], _ scannedIDs: [String], _ failedIDs: [String]) async throws -> Void,
        onProgress: @escaping @Sendable (PeopleScanDisplayProgress) -> Void = { _ in },
        log: @escaping @Sendable (PeopleScanLogEvent) -> Void = { MomentsLog.people($0) }
    ) async throws -> PeopleScanDisplayProgress {
        let total = descriptors.count
        let startedAt = Date()
        var facesFound = 0
        var logThrottle = PeopleScanLogThrottle(start: startedAt)
        log(.scanStarted(pending: total))
        let effectiveBatchSize = max(1, saveBatchSize)
        var batchResults: [PeopleScanResult] = []
        var batchScannedIDs: [String] = []
        var batchFailedIDs: [String] = []
        var completed = 0
        var skippedUnavailable = 0
        var lastSaveAt = Date()
        var lastProgressAt = Date.distantPast
        var lastPaused = false
        let pauseFlag = PauseFlagBox()

        func publishProgress(completed count: Int, skipped: Int, isPaused: Bool, force: Bool) {
            let now = Date()
            if force || isPaused != lastPaused || now.timeIntervalSince(lastProgressAt) >= 0.2 {
                lastProgressAt = now
                lastPaused = isPaused
                onProgress(PeopleScanDisplayProgress(completed: count, total: total, skippedUnavailable: skipped, isPaused: isPaused))
            }
        }

        func flushPending() async throws {
            guard !batchResults.isEmpty || !batchScannedIDs.isEmpty || !batchFailedIDs.isEmpty else { return }
            let results = batchResults
            let scanned = batchScannedIDs
            let failed = batchFailedIDs
            batchResults.removeAll(keepingCapacity: true)
            batchScannedIDs.removeAll(keepingCapacity: true)
            batchFailedIDs.removeAll(keepingCapacity: true)
            try await saveBatch(results, scanned, failed)
            lastSaveAt = Date()
        }

        for descriptor in descriptors {
            try Task.checkCancellation()
            if let image = await loadImage(descriptor) {
                try Task.checkCancellation()
                let completedBefore = completed
                let skippedBefore = skippedUnavailable
                let results = await pipeline.scanDetailed([PeopleScanItem(id: descriptor.id, image: image)]) { scanProgress in
                    if scanProgress.isPaused {
                        if pauseFlag.markPaused() {
                            let reason = PeopleScanLogEvent.pauseReason(
                                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                hotMac: FaceClustering.powerPauses(lowPowerMode: false, thermalState: ProcessInfo.processInfo.thermalState)
                            )
                            log(.scanPaused(reason: reason, scanned: completedBefore, total: total))
                        }
                        onProgress(PeopleScanDisplayProgress(
                            completed: completedBefore + scanProgress.completed,
                            total: total,
                            skippedUnavailable: skippedBefore,
                            isPaused: true
                        ))
                    }
                }
                if pauseFlag.consumePaused() {
                    log(.scanResumed(scanned: completedBefore, total: total))
                    lastPaused = true
                    lastProgressAt = Date()
                }
                guard let result = results.first else { break }
                batchResults.append(result)
                facesFound += result.faces.count
                if result.failed {
                    batchFailedIDs.append(descriptor.id)
                } else {
                    batchScannedIDs.append(descriptor.id)
                }
            } else {
                skippedUnavailable += 1
            }
            completed += 1
            if completed < total, logThrottle.shouldLog(scanned: completed) {
                log(.scanProgress(scanned: completed, total: total, faces: facesFound, skipped: skippedUnavailable))
            }
            let pendingCount = batchScannedIDs.count + batchFailedIDs.count
            let shouldFlush = pendingCount >= effectiveBatchSize
                || (pendingCount > 0 && Date().timeIntervalSince(lastSaveAt) >= saveMaxInterval)
            if shouldFlush {
                try Task.checkCancellation()
                try await flushPending()
                publishProgress(completed: completed, skipped: skippedUnavailable, isPaused: false, force: true)
            } else {
                publishProgress(completed: completed, skipped: skippedUnavailable, isPaused: false, force: false)
            }
        }
        let stopped = Task.isCancelled || completed < total
        if stopped { log(.scanStopped(scanned: completed, total: total)) }
        try Task.checkCancellation()
        try await flushPending()
        if !stopped { log(.scanFinished(
            scanned: completed, total: total, faces: facesFound, skipped: skippedUnavailable,
            seconds: Int(Date().timeIntervalSince(startedAt))
        )) }
        let finalProgress = PeopleScanDisplayProgress(completed: completed, total: total, skippedUnavailable: skippedUnavailable, isPaused: false)
        publishProgress(completed: completed, skipped: skippedUnavailable, isPaused: false, force: true)
        return finalProgress
    }

    private func runScan(container: ModelContainer, embedder: any FaceEmbedder, scanID: UUID) async {
        do {
            guard activeScanID == scanID else { return }
            let descriptors = try await Self.pendingDescriptors(container: container)
            let total = descriptors.count
            #if DEBUG
            PageProbe.event("faces: scan of \(total) photos starts")
            #endif
            progress = PeopleScanDisplayProgress(completed: 0, total: total, skippedUnavailable: 0, isPaused: false)
            let pipeline = PeopleScanPipeline(embedder: embedder)
            activePipeline = pipeline
            let weakController = WeakControllerBox(self)
            let onProgress: @Sendable (PeopleScanDisplayProgress) -> Void = { next in
                Task { @MainActor in
                    guard let controller = weakController.value,
                          controller.activeScanID == scanID,
                          controller.state == .scanning else { return }
                    guard next.completed > controller.progress.completed
                        || (next.completed == controller.progress.completed && next.isPaused != controller.progress.isPaused) else {
                        return
                    }
                    controller.progress = next
                }
            }
            let scanTask = Task.detached(priority: .utility) {
                try await Self.runScanLoop(
                    descriptors: descriptors,
                    pipeline: pipeline,
                    saveBatch: { results, scannedIDs, failedIDs in
                        try await Self.save(container: container, results: results, scannedIDs: scannedIDs, failedIDs: failedIDs)
                    },
                    onProgress: onProgress
                )
            }
            let finalProgress = try await withTaskCancellationHandler(operation: {
                try await scanTask.value
            }, onCancel: {
                scanTask.cancel()
            })
            guard !Task.isCancelled else { throw CancellationError() }
            if activeScanID == scanID, state == .scanning {
                progress = finalProgress
            }
            var snapshot: PeopleStoreAssignmentSnapshot
            var assignments: PeopleAssignmentResult
            var groupingStarted: Date = Date()
            #if DEBUG
            PageProbe.event("faces: grouping starts")
            #endif
            repeat {
                // In Low Power Mode or on a hot Mac the grouping waits, checking
                // every 30 seconds like the face scan, and then runs, instead of
                // giving up until the next launch or import.
                if FaceClustering.isPowerPaused {
                    MomentsLog.people(.groupingWaits(reason: PeopleScanLogEvent.pauseReason(
                        lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                        hotMac: FaceClustering.powerPauses(lowPowerMode: false, thermalState: ProcessInfo.processInfo.thermalState)
                    )))
                }
                while FaceClustering.isPowerPaused {
                    #if DEBUG
                    PageProbe.event("faces: grouping waits (Low Power Mode or a hot Mac)")
                    #endif
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                }
                groupingStarted = Date()
                let current = try await Self.assignmentSnapshot(container: container)
                snapshot = current
                MomentsLog.people(.groupingStarted(faces: current.faces.count))
                let assignmentTask = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return PeopleAssignmentResult(assignments: [], clusteringStopped: true) }
                    return PeopleScanController.makeAssignmentsResult(
                        faces: current.faces,
                        people: current.people,
                        declinedPairs: PeopleStoreActions.declinedPairs(),
                        sameCards: PeopleStoreActions.sameCardAnswers()
                    )
                }
                assignments = await withTaskCancellationHandler(operation: {
                    await assignmentTask.value
                }, onCancel: {
                    assignmentTask.cancel()
                })
                #if DEBUG
                let groupingMilliseconds: Int = Int(Date().timeIntervalSince(groupingStarted) * 1000)
                PageProbe.event("faces: grouping of \(current.faces.count) faces done off the main thread (\(groupingMilliseconds) ms)")
                #endif
                try Task.checkCancellation()
            } while assignments.clusteringStopped && FaceClustering.isPowerPaused
            guard !assignments.clusteringStopped else {
                guard activeScanID == scanID else { return }
                activePipeline = nil
                state = .idle
                return
            }
            try await Self.apply(container: container, assignments: assignments.assignments, snapshots: snapshot.faces)
            let written = assignments.assignments
            let grouped = snapshot
            let minimumPhotos: Int = PeopleStrip.minimumUnnamedPhotos
            let finished = await Task.detached(priority: .utility) {
                Self.groupingFinishedEvent(written, snapshot: grouped, minimumUnnamedPhotos: minimumPhotos, startedAt: groupingStarted)
            }.value
            MomentsLog.people(finished)
            #if DEBUG
            PageProbe.event("faces: grouping written")
            #endif
            // Keep the remaining questions for the screen that asks them.
            PeopleStoreActions.storeQuestions(assignments.questions)
            // The grouping version moves only after the write-back succeeded,
            // so an interrupted run regroups on the next start.
            LibraryDecisions.shared.set(PeopleScanStore.groupingVersion, forKey: PeopleScanStore.groupingVersionKey)
            LibraryDecisions.shared.removeObject(forKey: Self.unfinishedKey)
            guard activeScanID == scanID else { return }
            activePipeline = nil
            state = .finished
        } catch is CancellationError {
            guard activeScanID == scanID else { return }
            activePipeline = nil
            state = .idle
        } catch {
            // It ended on its own; the next import tries again, not every launch.
            LibraryDecisions.shared.removeObject(forKey: Self.unfinishedKey)
            guard activeScanID == scanID else { return }
            activePipeline = nil
            state = .failed
        }
    }

    /// The grouping's log line: counts only, worked out with the row of
    /// faces' own rule (`PeopleFaceIndex`).
    nonisolated static func groupingFinishedEvent(
        _ assignments: [PeopleFaceAssignment],
        snapshot: PeopleStoreAssignmentSnapshot,
        minimumUnnamedPhotos: Int,
        startedAt: Date
    ) -> PeopleScanLogEvent {
        var mediaByFace: [String: String] = [:]
        for face in snapshot.faces { mediaByFace[face.id] = face.mediaID }
        let facts: [FaceFacts] = assignments.map { (assignment: PeopleFaceAssignment) -> FaceFacts in
            FaceFacts(id: assignment.id, mediaID: mediaByFace[assignment.id] ?? "", personID: assignment.personID, clusterID: assignment.clusterID)
        }
        let index = PeopleFaceIndex(faces: facts, shownPhotoIDs: Set(mediaByFace.values))
        let counts = index.unnamedGroupCounts(
            minimumGroupFaces: PeopleStoreActions.minimumCardFaces,
            minimumUnnamedPhotos: minimumUnnamedPhotos
        )
        return .groupingFinished(
            faces: assignments.count,
            groups: counts.groups,
            shownGroups: counts.shown,
            namedPeople: snapshot.people.filter(\.isNamedAndShown).count,
            seconds: Int(Date().timeIntervalSince(startedAt))
        )
    }

    func cancel() {
        activeScanID = UUID()
        if state == .scanning { state = .idle }
        let pipeline = activePipeline
        activePipeline = nil
        task = nil
        if let pipeline {
            Task { await pipeline.cancel() }
        }
        let coordinator = self.coordinator
        Task { await coordinator.cancel() }
    }

    /// Every face is grouped by `PeopleAssignmentPlanner.plan` on every run, so
    /// a person stays one card across imports. The plan reads the confirmed
    /// faces themselves, so `people` is only there for its callers. A face whose
    /// embedding does not decode keeps its assignment and takes no part in the
    /// plan.
    nonisolated static func makeAssignmentsResult(
        faces: [PeopleFaceSnapshot],
        people: [PeoplePersonSnapshot],
        declinedPairs: Set<String> = [],
        sameCards: [PeopleSameCardAnswer] = [],
        shouldStop: (@Sendable () -> Bool)? = nil
    ) -> PeopleAssignmentResult {
        let originalAssignments: [PeopleFaceAssignment] = faces.map { (face: PeopleFaceSnapshot) -> PeopleFaceAssignment in
            PeopleFaceAssignment(
                id: face.id,
                personID: face.personID,
                clusterID: face.clusterID,
                confirmed: face.confirmed,
                assignmentSource: face.assignmentSource
            )
        }
        var plannerFaces: [PeoplePlannerFace] = []
        var plannerIndices: [Int] = []
        plannerFaces.reserveCapacity(faces.count)
        plannerIndices.reserveCapacity(faces.count)
        for (index, face) in faces.enumerated() {
            // The planner needs a real vector; an empty embedding is as
            // unusable as one that does not decode.
            guard let vector = decode(face.embedding), !vector.isEmpty else { continue }
            let rejected: Set<String> = Set(face.rejectedPersonIDs.split(separator: ",").map(String.init))
            // A face without a photo gets a photo id of its own, so the
            // one-face-per-photo rule never pairs it with another face.
            let photoID: String = face.mediaID.isEmpty ? "face:\(face.id)" : face.mediaID
            // A person's centre is built from the faces the owner named; an
            // older auto row that is merely marked confirmed must not move it.
            let isUserConfirmed: Bool = face.confirmed && face.assignmentSource == "user"
            plannerFaces.append(PeoplePlannerFace(
                id: face.id,
                embedding: vector,
                quality: face.quality,
                photoID: photoID,
                day: face.day,
                personID: face.personID,
                isUserConfirmed: isUserConfirmed,
                rejectedPersonIDs: rejected
            ))
            plannerIndices.append(index)
        }
        let stop = shouldStop ?? { Task.isCancelled || FaceClustering.isPowerPaused }
        guard let plan = PeopleAssignmentPlanner.plan(
            plannerFaces,
            declinedPairs: declinedPairs,
            sameCards: sameCards,
            shouldStop: stop
        ) else {
            // Stopped: nothing is regrouped, the next run starts over.
            return PeopleAssignmentResult(assignments: originalAssignments, clusteringStopped: true)
        }
        var assignments = originalAssignments
        for (position, plannerIndex) in plannerIndices.enumerated() {
            let planned = plan.assignments[position]
            // A face the owner named, or one that is marked confirmed, keeps its
            // person from the start; only the planner's centre rule changed.
            let face = faces[plannerIndex]
            guard !(face.confirmed || face.assignmentSource == "user") else { continue }
            assignments[plannerIndex].personID = planned.personID
            assignments[plannerIndex].clusterID = planned.clusterID
            assignments[plannerIndex].confirmed = false
            assignments[plannerIndex].assignmentSource = "auto"
        }
        return PeopleAssignmentResult(assignments: assignments, clusteringStopped: false, questions: plan.questions)
    }

    nonisolated private static func decode(_ data: Data) -> [Float]? {
        guard data.count % MemoryLayout<Float>.size == 0 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

}

/// Owns the write context away from the view's main-actor context. Each batch
/// is committed independently so cancellation can resume at the next item.
@ModelActor
actor PeopleScanStore {
    /// Bumped when the grouping rule changes: every existing library regroups
    /// once, so the new rule reaches photos that were scanned before it.
    static let groupingVersionKey = PeopleDecisionKeys.groupingVersion
    static let groupingVersion = 2

    func hasWork(defaults: any DecisionStore = LibraryDecisions.shared) throws -> Bool {
        if defaults.integer(forKey: Self.groupingVersionKey) < Self.groupingVersion { return true }
        let completedIDs = try completedScanIDs()
        var itemsDescriptor = FetchDescriptor<MediaItem>()
        itemsDescriptor.propertiesToFetch = [\.id, \.kindRaw, \.isScreenshot, \.ownerAccountID, \.deletedAt]
        let items = try modelContext.fetch(itemsDescriptor)
        // Screenshots and recently deleted photos are never scanned for faces
        // and their faces never reach the planner.
        var excludedIDs: Set<String> = []
        var liveItemIDs: Set<String> = []
        for item in items {
            if item.isScreenshot || item.deletedAt != nil {
                excludedIDs.insert(item.id)
            } else {
                liveItemIDs.insert(item.id)
            }
        }
        let needsFaceScan = items.contains { item in
            Self.isEligibleForScan(item) && !completedIDs.contains(item.id)
        }
        var facesDescriptor = FetchDescriptor<FaceObservation>()
        facesDescriptor.propertiesToFetch = [\.mediaID, \.personID, \.clusterID, \.confirmed, \.assignmentSource]
        let faces = try modelContext.fetch(facesDescriptor).filter { face in
            if excludedIDs.contains(face.mediaID) { return false }
            return items.isEmpty || liveItemIDs.contains(face.mediaID)
        }
        let needsClustering = faces.contains { $0.personID == nil && $0.clusterID?.hasPrefix("pending-") == true }
        return needsFaceScan || needsClustering || Self.hasSamePhotoSuggestions(faces)
    }

    /// True when an unnamed group or a machine-suggested person holds two faces
    /// from one photo, as groups made before the one-face-per-photo rule can.
    static func hasSamePhotoSuggestions(_ faces: [FaceObservation]) -> Bool {
        var seen = Set<String>()
        // Faces without a photo and faces the write-back never moves can't
        // make work; a loose face is on its own, so it is no group either.
        for face in faces where !face.mediaID.isEmpty && !face.confirmed && face.assignmentSource != "user" {
            let group: String
            if let personID = face.personID { group = "person:\(personID)" }
            else if let clusterID = face.clusterID, !clusterID.hasPrefix("pending-"), !clusterID.hasPrefix("loose-") { group = "cluster:\(clusterID)" }
            else { continue }
            if !seen.insert("\(group)|\(face.mediaID)").inserted { return true }
        }
        return false
    }

    func pendingDescriptors() throws -> [PeopleMediaDescriptor] {
        let completedIDs = try completedScanIDs()
        var itemsDescriptor = FetchDescriptor<MediaItem>()
        itemsDescriptor.propertiesToFetch = [\.id, \.kindRaw, \.isScreenshot, \.ownerAccountID, \.deletedAt, \.originalBookmarkData, \.photosLocalIdentifier]
        let items = try modelContext.fetch(itemsDescriptor)
        return items.compactMap { item in
            guard Self.isEligibleForScan(item), !completedIDs.contains(item.id) else { return nil }
            return PeopleMediaDescriptor(item)
        }
    }

    /// Photos whose faces this Mac looks for: not videos; not screenshots,
    /// whose faces are game or cartoon faces (they get no scan record, and
    /// `hasWork` leaves them out too); and not the partner's photos, which
    /// come without the original or an Apple Photos reference, so there is
    /// nothing on this Mac to scan and every pass would try them in vain.
    static func scansFaces(in item: MediaItem) -> Bool {
        item.kind != .video && !item.isScreenshot && AuthorNames.isLocal(item.ownerAccountID)
    }

    private static func isEligibleForScan(_ item: MediaItem) -> Bool {
        item.deletedAt == nil && scansFaces(in: item)
    }

    /// Photos recorded as scanned. A record with a negative version is a
    /// photo whose scan failed that many times: it is still to be scanned.
    private func completedScanIDs() throws -> Set<String> {
        var recordsDescriptor = FetchDescriptor<FaceScanRecord>()
        recordsDescriptor.propertiesToFetch = [\.id, \.version]
        let records = try modelContext.fetch(recordsDescriptor)
        return Set(records.filter { $0.version > 0 }.map(\.id))
    }

    func save(results: [PeopleScanResult], scannedIDs: [String], failedIDs: [String] = [], version: Int) throws {
        // A fresh context per call: a long-lived context would serve faces it
        // inserted earlier from its cache, hiding edits made on the main context.
        try PeopleScanWriteBarrier.withLock {
            let modelContext = ModelContext(modelContainer)
            let candidateIDs = Set(scannedIDs).union(failedIDs).union(results.map(\.mediaID))
            let liveIDs = Set(try ChunkedFetch.itemsOrThrow(
                withIDs: candidateIDs,
                propertiesToFetch: [\.id, \.deletedAt],
                context: modelContext
            ).filter { $0.deletedAt == nil }.map(\.id))
            let scannedIDs = scannedIDs.filter { liveIDs.contains($0) }
            let failedIDs = failedIDs.filter { liveIDs.contains($0) }
            let results = results.filter { liveIDs.contains($0.mediaID) }
            // A photo whose scan failed is tried again (`ScanRetry`): its record
            // keeps the failed tries as a negative version, and what a failed
            // try found is kept only from its last try, which records it as
            // scanned.
            let allRecordIDs = Set(failedIDs).union(scannedIDs)
            var recordsByID: [String: FaceScanRecord] = [:]
            for chunk in ChunkedFetch.chunks(allRecordIDs) {
                let fetched = try modelContext.fetch(FetchDescriptor<FaceScanRecord>(predicate: #Predicate { chunk.contains($0.id) }))
                for record in fetched where recordsByID[record.id] == nil {
                    recordsByID[record.id] = record
                }
            }
            var tryAgain = Set<String>()
            for mediaID in failedIDs {
                let record = recordsByID[mediaID]
                if let record, record.version > 0 { continue }
                let earlierFailures: Int = record.map { (record: FaceScanRecord) -> Int in -record.version } ?? 0
                let recorded: Int
                if let failures = ScanRetry.failuresToKeep(after: earlierFailures) {
                    tryAgain.insert(mediaID)
                    recorded = -failures
                } else {
                    recorded = version
                }
                if let record {
                    record.version = recorded
                    record.scannedAt = .now
                } else {
                    let inserted = FaceScanRecord(id: mediaID, scannedAt: .now, version: recorded)
                    modelContext.insert(inserted)
                    recordsByID[mediaID] = inserted
                }
            }
            let kept: [PeopleScanResult] = results.filter { (result: PeopleScanResult) -> Bool in !tryAgain.contains(result.mediaID) }
            var keys = Set<String>()
            let keptMediaIDs = Set(kept.filter { !$0.faces.isEmpty }.map(\.mediaID))
            for chunk in ChunkedFetch.chunks(keptMediaIDs) {
                var descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate { chunk.contains($0.mediaID) })
                descriptor.propertiesToFetch = [\.mediaID, \.rectX, \.rectY, \.rectWidth, \.rectHeight]
                keys.formUnion(try modelContext.fetch(descriptor).map { Self.key(mediaID: $0.mediaID, rect: ($0.rectX, $0.rectY, $0.rectWidth, $0.rectHeight)) })
            }
            for result in kept {
                for draft in result.faces {
                    let key = Self.key(mediaID: result.mediaID, rect: draft.rect)
                    guard keys.insert(key).inserted else { continue }
                    let face = FaceObservation(
                        mediaID: result.mediaID,
                        rect: draft.rect,
                        embedding: draft.embedding,
                        cropData: draft.cropData,
                        quality: draft.quality,
                        assignmentSource: "auto"
                    )
                    face.clusterID = "pending-\(face.id)"
                    modelContext.insert(face)
                }
            }
            for mediaID in scannedIDs {
                if let record = recordsByID[mediaID] {
                    // Read this time after failing before.
                    if record.version <= 0 {
                        record.version = version
                        record.scannedAt = .now
                    }
                } else {
                    let inserted = FaceScanRecord(id: mediaID, scannedAt: .now, version: version)
                    modelContext.insert(inserted)
                    recordsByID[mediaID] = inserted
                }
            }
            if modelContext.hasChanges { try modelContext.save() }
        }
    }

    func assignmentSnapshot() throws -> PeopleStoreAssignmentSnapshot {
        // A fresh context per call: a long-lived context would serve faces it
        // inserted earlier from its cache, hiding edits made on the main context.
        let modelContext = ModelContext(modelContainer)
        var descriptor = FetchDescriptor<FaceObservation>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.propertiesToFetch = [\.id, \.mediaID, \.embedding, \.personID, \.clusterID, \.confirmed, \.rejectedPersonIDs, \.assignmentSource, \.createdAt, \.updatedAt, \.quality]
        // One fetch for the capture dates the planner's day rule needs.
        var itemsDescriptor = FetchDescriptor<MediaItem>()
        itemsDescriptor.propertiesToFetch = [\.id, \.captureDate, \.isScreenshot, \.deletedAt]
        let allItems = try modelContext.fetch(itemsDescriptor)
        var captureDates: [String: Date] = [:]
        var excludedIDs: Set<String> = []
        var liveItemIDs: Set<String> = []
        for item in allItems {
            if item.isScreenshot || item.deletedAt != nil {
                excludedIDs.insert(item.id)
            } else {
                liveItemIDs.insert(item.id)
                if let captureDate = item.captureDate { captureDates[item.id] = captureDate }
            }
        }
        // Faces in screenshots, recently deleted photos, and orphan faces whose
        // photo is gone are left out of the planner input so they never bias
        // centroids or form ghost cards.
        let faces: [PeopleFaceSnapshot] = try modelContext.fetch(descriptor)
            .filter { face in
                if excludedIDs.contains(face.mediaID) { return false }
                return allItems.isEmpty || liveItemIDs.contains(face.mediaID)
            }
            .map { (face: FaceObservation) -> PeopleFaceSnapshot in
                let date = captureDates[face.mediaID]
                return PeopleFaceSnapshot(
                    id: face.id,
                    personID: face.personID,
                    clusterID: face.clusterID,
                    confirmed: face.confirmed,
                    assignmentSource: face.assignmentSource,
                    rejectedPersonIDs: face.rejectedPersonIDs,
                    embedding: face.embedding,
                    createdAt: face.createdAt,
                    updatedAt: face.updatedAt,
                    mediaID: face.mediaID,
                    quality: face.quality,
                    day: date.map { (date: Date) -> Double in
                        (date.timeIntervalSinceReferenceDate + Double(TimeZone.current.secondsFromGMT(for: date))) / 86_400
                    }
                )
            }
        var peopleDescriptor = FetchDescriptor<Person>()
        peopleDescriptor.propertiesToFetch = [\.id, \.name, \.hidden]
        let people = try modelContext.fetch(peopleDescriptor).map { (person: Person) -> PeoplePersonSnapshot in
            let named: Bool = !(person.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return PeoplePersonSnapshot(id: person.id, isNamedAndShown: named && !person.hidden)
        }
        return PeopleStoreAssignmentSnapshot(faces: faces, people: people)
    }

    func apply(assignments: [PeopleFaceAssignment], snapshots: [PeopleFaceSnapshot]) throws {
        // A fresh context per call: a long-lived context would serve faces it
        // inserted earlier from its cache, hiding edits made on the main context.
        let modelContext = ModelContext(modelContainer)
        let snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        // One fetch for every face in this write-back instead of one per face.
        let faceIDs = assignments.map(\.id)
        var descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate { faceIDs.contains($0.id) })
        descriptor.propertiesToFetch = [\.id, \.personID, \.clusterID, \.confirmed, \.assignmentSource, \.updatedAt, \.rejectedPersonIDs]
        let facesByID = Dictionary(try modelContext.fetch(descriptor).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A person merged or removed while the scan ran must not get faces back;
        // such a face stays as it was and the next scan places it again.
        var peopleDescriptor = FetchDescriptor<Person>()
        peopleDescriptor.propertiesToFetch = [\.id]
        let livePersonIDs = Set(try modelContext.fetch(peopleDescriptor).map(\.id))
        for assignment in assignments {
            if let personID = assignment.personID, !livePersonIDs.contains(personID) { continue }
            guard let snapshot = snapshotsByID[assignment.id] else { continue }
            guard let face = facesByID[assignment.id],
                  face.updatedAt == snapshot.updatedAt,
                  face.personID == snapshot.personID,
                  face.confirmed == snapshot.confirmed,
                  face.assignmentSource == snapshot.assignmentSource,
                  face.rejectedPersonIDs == snapshot.rejectedPersonIDs else { continue }
            guard face.assignmentSource != "user", !face.confirmed else { continue }
            // Touch only faces whose assignment actually changed, so a scan does
            // not rewrite every face and force the People screen to recompute.
            guard face.personID != assignment.personID
                || face.clusterID != assignment.clusterID
                || face.confirmed != assignment.confirmed
                || face.assignmentSource != assignment.assignmentSource else { continue }
            face.personID = assignment.personID
            face.clusterID = assignment.clusterID
            face.confirmed = assignment.confirmed
            face.assignmentSource = assignment.assignmentSource
            face.updatedAt = .touched(after: face.updatedAt)
        }
        if modelContext.hasChanges { try modelContext.save() }
    }

    private static func key(mediaID: String, rect: (x: Double, y: Double, w: Double, h: Double)) -> String {
        let values = [rect.x, rect.y, rect.w, rect.h].map { String(format: "%.4f", $0) }.joined(separator: ",")
        return "\(mediaID)|\(values)"
    }
}

enum PeopleImageLoader {
    /// A photo about 2,000 pixels across. `allowDownload` is only for a
    /// photo someone opened; scanning and every other look at a photo use
    /// what is on this Mac, a smaller copy when the original is in iCloud.
    static func load(
        _ descriptor: PeopleMediaDescriptor,
        allowDownload: Bool,
        photoSource: any PhotosAssetSource = PhotoKitAssetSource.shared
    ) async -> CGImage? {
        if let localIdentifier = descriptor.photosLocalIdentifier,
           let image = await photoSource.thumbnailImage(forLocalIdentifier: localIdentifier, targetSize: CGSize(width: 2_000, height: 2_000), networkAccessAllowed: allowDownload) {
            return image
        }
        guard let bookmark = descriptor.bookmarkData,
              let resolved = try? OriginalMediaBookmark.resolve(bookmark) else { return nil }
        let scoped = resolved.url.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.url.stopAccessingSecurityScopedResource() } }
        return ImageDecoding.thumbnail(at: resolved.url, maxPixelSize: 2_000)
    }
}

/// Metadata used to render a face avatar when `FaceObservation.cropData` is
/// empty (such as after an iCloud `moments-own` sync onto a fresh Mac).
struct FaceCropFallbackSource: Sendable, Equatable {
    let faceID: String
    let mediaID: String
    let personID: String?
    /// Vision normalized bounding box (bottom-left origin, `[0, 1]`).
    let rect: CGRect
    /// True when representing the person as a whole (e.g. People strip),
    /// allowing a synced `PersonAvatarFiles` image to satisfy the lookup first.
    let usePersonAvatar: Bool

    init(
        faceID: String,
        mediaID: String,
        personID: String? = nil,
        rect: CGRect = .zero,
        usePersonAvatar: Bool = false
    ) {
        self.faceID = faceID
        self.mediaID = mediaID
        self.personID = personID
        self.rect = rect
        self.usePersonAvatar = usePersonAvatar
    }

    init(face: FaceObservation, usePersonAvatar: Bool = false) {
        self.init(
            faceID: face.id,
            mediaID: face.mediaID,
            personID: face.personID,
            rect: CGRect(x: face.rectX, y: face.rectY, width: face.rectWidth, height: face.rectHeight),
            usePersonAvatar: usePersonAvatar
        )
    }
}

/// Off-main fallback face cropper for synced `FaceObservation` rows whose
/// `cropData` was not transferred over CloudKit. Uses synced `PersonAvatarFiles`
/// when available for a named person, otherwise loads the key photo via
/// `ThumbnailCache` (local original, PhotoKit + cloud-ID binding, `SharedPreviewFiles`,
/// or on-demand `OwnPreviewTransport`) and crops the normalized face box.
enum FaceCropFallback {
    static let maxCropPixelSize = 256
    private static let sourceDecodeLongEdge = 1_024

    /// Converts a Vision normalized bounding box (bottom-left origin, `[0, 1]`)
    /// into a square portrait-framed pixel rect in `CGImage` top-left coordinates.
    /// Falls back to a centered square when `rect` is missing or non-positive.
    nonisolated static func cropRect(in imageSize: CGSize, visionNormalizedRect rect: CGRect) -> CGRect {
        let width = imageSize.width
        let height = imageSize.height
        guard width > 0, height > 0 else { return .zero }

        let hasValidBox = rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.size.width > 0
            && rect.size.height > 0

        let rawRect: CGRect
        if hasValidBox {
            let faceLeft = rect.origin.x * width
            let faceTop = (1.0 - (rect.origin.y + rect.size.height)) * height
            let faceWidth = rect.size.width * width
            let faceHeight = rect.size.height * height
            let centerX = faceLeft + faceWidth * 0.5
            // Shift slightly upward so circular crops keep forehead and hair framed.
            let centerY = faceTop + faceHeight * 0.5 - faceHeight * 0.08
            let side = min(min(width, height), max(faceWidth, faceHeight) * 1.65)
            let originX = min(max(0, centerX - side * 0.5), width - side)
            let originY = min(max(0, centerY - side * 0.5), height - side)
            rawRect = CGRect(x: originX, y: originY, width: side, height: side)
        } else {
            let side = min(width, height)
            rawRect = CGRect(x: (width - side) * 0.5, y: (height - side) * 0.5, width: side, height: side)
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let clamped = rawRect.integral.intersection(bounds)
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else {
            return bounds
        }
        return clamped
    }

    /// Crops `image` around `visionNormalizedRect` (or center square if empty)
    /// and downscales to at most `maxPixelSize` on the long edge.
    nonisolated static func cropFace(
        from image: CGImage,
        visionNormalizedRect rect: CGRect,
        maxPixelSize: Int = maxCropPixelSize
    ) -> CGImage? {
        let pixelRect = cropRect(
            in: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)),
            visionNormalizedRect: rect
        )
        guard let cropped = image.cropping(to: pixelRect) else { return nil }
        let longEdge = max(cropped.width, cropped.height)
        guard longEdge > maxPixelSize, maxPixelSize > 0 else { return cropped }
        let scale = Double(maxPixelSize) / Double(longEdge)
        let targetWidth = max(1, Int((Double(cropped.width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(cropped.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: targetWidth,
                height: targetHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return cropped
        }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? cropped
    }

    /// Loads a face crop for a synced `FaceObservation` whose `cropData` is empty.
    @MainActor
    static func loadImage(
        for source: FaceCropFallbackSource,
        thumbnailSource: ThumbnailSource? = nil,
        thumbnailCache: ThumbnailCache = .shared,
        avatars: PersonAvatarFiles? = PersonAvatarFiles.standard
    ) async -> CGImage? {
        if source.usePersonAvatar,
           let personID = source.personID,
           !personID.isEmpty,
           let avatars {
            let avatarURL = avatars.url(personID: personID)
            let diskAvatar = await Task.detached(priority: .utility) { () -> CGImage? in
                guard !Task.isCancelled, FileManager.default.fileExists(atPath: avatarURL.path) else { return nil }
                return ImageDecoding.thumbnail(at: avatarURL, maxPixelSize: maxCropPixelSize)
            }.value
            if let diskAvatar {
                return diskAvatar
            }
        }
        guard !Task.isCancelled, !source.mediaID.isEmpty else { return nil }
        let effectiveSource = thumbnailSource ?? ThumbnailSource(
            id: source.mediaID,
            sharedPreview: SharedPreviewFiles.presence.validatedURL(mediaID: source.mediaID, in: .standard),
            isSyncedPhoto: true,
            isOwnPhoto: true
        )
        guard let loaded = await thumbnailCache.image(
            for: effectiveSource,
            width: sourceDecodeLongEdge,
            height: sourceDecodeLongEdge,
            allowNetworkAccess: true
        ) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        var proposedRect = CGRect(origin: .zero, size: loaded.size)
        guard let cgImage = loaded.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return nil
        }
        let rect = source.rect
        return await Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            return Self.cropFace(from: cgImage, visionNormalizedRect: rect)
        }.value
    }
}

struct FaceCropView: View {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    /// Returns a face avatar already decoded in memory, without decoding on the
    /// main thread (used by the Library pinch canvas when the people strip is
    /// visible at the top of the grid).
    static func cachedImage(for key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }
    let data: Data
    /// The face's own ID. `Data` hashes only its first 80 bytes, which are the
    /// same JPEG header for every crop, so a data-derived key could show one
    /// person's face in another person's slot.
    let cacheKey: String
    let size: CGFloat
    /// Optional fallback metadata for synced `FaceObservation` rows with empty `cropData`.
    var fallback: FaceCropFallbackSource? = nil
    /// The page probe phase this crop was built in (DEBUG only).
    var probeToken: UInt64? = nil
    @Environment(LibraryStore.self) private var store: LibraryStore?
    @State private var image: NSImage?

    init(
        data: Data,
        cacheKey: String,
        size: CGFloat,
        fallback: FaceCropFallbackSource? = nil,
        probeToken: UInt64? = nil
    ) {
        self.data = data
        self.cacheKey = cacheKey
        self.size = size
        self.fallback = fallback
        self.probeToken = probeToken
    }

    init(
        face: FaceObservation,
        size: CGFloat,
        usePersonAvatar: Bool = false,
        probeToken: UInt64? = nil
    ) {
        self.init(
            data: face.cropData,
            cacheKey: face.id,
            size: size,
            fallback: FaceCropFallbackSource(face: face, usePersonAvatar: usePersonAvatar),
            probeToken: probeToken
        )
    }

    private var taskKey: String {
        if data.isEmpty, let fallback {
            let edition = fallback.mediaID.isEmpty ? 0 : ThumbnailCache.shared.editions.count(of: fallback.mediaID)
            return "\(cacheKey)#\(edition)"
        }
        return cacheKey
    }

    var body: some View {
        let shown = image ?? Self.cache.object(forKey: cacheKey as NSString)
        Group {
            if let shown {
                Image(nsImage: shown).resizable().scaledToFill()
            } else {
                Paper.well
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1))
        .task(id: taskKey) {
            let key = cacheKey as NSString
            if let cached = Self.cache.object(forKey: key) {
                image = cached
                #if DEBUG
                if let probeToken { PageProbe.thumbnailReady(token: probeToken) }
                #endif
                return
            }
            let decodedImage: CGImage?
            if !data.isEmpty {
                // Decoded once, off the main thread, straight into an image that
                // draws without decoding again.
                let rawData = data
                let decodeTask = Task.detached(priority: .utility) { () -> CGImage? in
                    guard !Task.isCancelled else { return nil }
                    return ImageDecoding.image(from: rawData)
                }
                decodedImage = await withTaskCancellationHandler(operation: {
                    await decodeTask.value
                }, onCancel: {
                    decodeTask.cancel()
                })
            } else if let fallback {
                let thumbnailSource: ThumbnailSource? = fallback.mediaID.isEmpty
                    ? nil
                    : store?.liveItem(id: fallback.mediaID).map(ThumbnailSource.init(item:))
                decodedImage = await FaceCropFallback.loadImage(
                    for: fallback,
                    thumbnailSource: thumbnailSource
                )
            } else {
                decodedImage = nil
            }
            guard !Task.isCancelled, let decodedImage else { return }
            let decoded = NSImage(cgImage: decodedImage, size: NSSize(width: decodedImage.width, height: decodedImage.height))
            Self.cache.setObject(decoded, forKey: key)
            image = decoded
            #if DEBUG
            if let probeToken { PageProbe.thumbnailReady(token: probeToken) }
            #endif
        }
    }
}
