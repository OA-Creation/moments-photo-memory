// high-risk: sharing: 5-second local undo queue and scrubbed preview dispatch for daily moments
import CoreGraphics
import Foundation
import MomentsCore
import Observation
import os
import SwiftData
#if canImport(UIKit)
import UIKit
#endif

enum DailySendError: Error, Equatable, Sendable {
    case featureDisabled, invalidDraftID, duplicateDraftID, invalidRecipients, previewRenderFailed
    case targetSlotUnavailable, persistenceFailed, dispatchFailed(String)

    var reasonCode: String {
        switch self {
        case .featureDisabled: return "featureDisabled"
        case .invalidDraftID: return "invalidDraftID"
        case .duplicateDraftID: return "duplicateDraftID"
        case .invalidRecipients: return "invalidRecipients"
        case .previewRenderFailed: return "previewRenderFailed"
        case .targetSlotUnavailable: return "targetSlotUnavailable"
        case .persistenceFailed: return "persistenceFailed"
        case .dispatchFailed(let code): return code
        }
    }

    /// The failed send's line in the log: fixed names only, so nothing of the
    /// photo or its words can get in.
    var failureEvent: StaticString {
        switch self {
        case .featureDisabled: return "daily-send-failed:flag-off"
        case .invalidDraftID, .duplicateDraftID, .invalidRecipients: return "daily-send-failed:draft"
        case .previewRenderFailed: return "daily-send-failed:no-picture"
        case .targetSlotUnavailable: return "daily-send-failed:no-slot"
        case .persistenceFailed: return "daily-send-failed:not-saved"
        case .dispatchFailed: return "daily-send-failed:dispatch"
        }
    }
}

/// Source image handed to ``DailySendQueue``; always redrawn via ``SharedPreview``
/// after the 5-second undo window closes so 0 EXIF / 0 GPS leave the device.
enum DailySendImageSource: Sendable {
    case encodedData(Data)
    case cgImage(CGImage)
    case deferred(@Sendable () async -> Data?)

    func renderScrubbedPreview(maxPixelSize: Int = SharedPreview.maxPixelSize) async -> SharedPreview.Rendered? {
        switch self {
        case .encodedData(let data): return SharedPreview.render(imageData: data, maxPixelSize: maxPixelSize)
        case .cgImage(let image): return SharedPreview.render(image, maxPixelSize: maxPixelSize, stripMetadata: true)
        case .deferred(let loader):
            guard let data = await loader() else { return nil }
            return SharedPreview.render(imageData: data, maxPixelSize: maxPixelSize)
        }
    }
}

/// Scrubbed daily-share draft (never holds exact GPS, EXIF, face embeddings, or person IDs).
struct DailySendDraft: Equatable, Codable, Sendable, Identifiable {
    let id: String
    var recipients: [DailyRecipient]
    let remarkText: String
    let placeName: String?
    let captureDate: Date?
    let mediaKindRaw: String
    let originalContentHash: String?
    let photosLocalIdentifier: String?
    /// The same photo's IDs on other pages (library, iCloud), so words that
    /// never went out are found from any of them. Never leaves the phone.
    let otherPhotoIDs: [String]?
    let authorAccountID: String
    let authorDisplayName: String
    let queuedAt: Date
    /// True once the page said "Sent to" and the send did not go out. The
    /// person is told until they send it again or close the notice.
    var didNotGoOut: Bool?

    init(
        id: String = UUID().uuidString, recipients: [DailyRecipient], remarkText: String,
        placeName: String? = nil, captureDate: Date? = nil, mediaKind: MediaKind = .photo,
        originalContentHash: String? = nil, photosLocalIdentifier: String? = nil, otherPhotoIDs: [String]? = nil,
        authorAccountID: String = SyncAccountMap.localAlias, authorDisplayName: String = "", queuedAt: Date = .now
    ) {
        self.id = id; self.recipients = recipients; self.remarkText = remarkText; self.placeName = placeName
        self.captureDate = captureDate; self.mediaKindRaw = mediaKind.rawValue
        self.originalContentHash = originalContentHash; self.photosLocalIdentifier = photosLocalIdentifier
        self.otherPhotoIDs = otherPhotoIDs; self.authorAccountID = authorAccountID; self.authorDisplayName = authorDisplayName; self.queuedAt = queuedAt
    }

    var mediaKind: MediaKind { MediaKind(rawValue: mediaKindRaw) ?? .photo }
}

enum DailySendStatus: Equatable, Sendable {
    case queued(remainingSeconds: TimeInterval, progress: Double)
    case sending
    case sent(momentIDsByRecipient: [DailyRecipient: String])
    case cancelled
    case failed(reason: String)
    /// Was inside the 5-second countdown when the app terminated; kept unsent on relaunch so the user taps Send again.
    case unsent
}

struct DailySendItem: Equatable, Sendable, Identifiable {
    var draft: DailySendDraft
    var status: DailySendStatus
    var id: String { draft.id }
    var canUndo: Bool { if case .queued = status { return true }; return false }
    var remainingUndoSeconds: TimeInterval { if case .queued(let s, _) = status { return s }; return 0 }
}

struct DailySendClock: Sendable {
    let now: @Sendable () -> Date
    let monotonicNow: @Sendable () -> TimeInterval
    let sleep: @Sendable (TimeInterval) async throws -> Void

    static let live = DailySendClock(
        now: { Date.now },
        monotonicNow: { ProcessInfo.processInfo.systemUptime },
        sleep: { try await Task.sleep(for: .seconds(max(0, $0))) }
    )
}

@MainActor
protocol DailySendBackgroundTaskGuard: AnyObject {
    func begin(onExpire: @escaping @MainActor () -> Void)
    func end()
}

@MainActor
final class SystemDailySendBackgroundTaskGuard: DailySendBackgroundTaskGuard {
    #if canImport(UIKit)
    private let taskIDLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
    #endif

    deinit {
        #if canImport(UIKit)
        let id = taskIDLock.withLock { current -> UIBackgroundTaskIdentifier in
            let old = current; current = .invalid; return old
        }
        if id != .invalid {
            Task { @MainActor in UIApplication.shared.endBackgroundTask(id) }
        }
        #endif
    }

    func begin(onExpire: @escaping @MainActor () -> Void) {
        #if canImport(UIKit)
        guard taskIDLock.withLock({ $0 == .invalid }) else { return }
        let lock = taskIDLock
        let newID = UIApplication.shared.beginBackgroundTask(withName: "MomentsDailySendQueue") {
            let expiredID = lock.withLock { current -> UIBackgroundTaskIdentifier in
                let old = current; current = .invalid; return old
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { onExpire() }
                if expiredID != .invalid { UIApplication.shared.endBackgroundTask(expiredID) }
            } else {
                Task { @MainActor in
                    onExpire()
                    if expiredID != .invalid { UIApplication.shared.endBackgroundTask(expiredID) }
                }
            }
        }
        taskIDLock.withLock { $0 = newID }
        #else
        _ = onExpire
        #endif
    }

    func end() {
        #if canImport(UIKit)
        let id = taskIDLock.withLock { current -> UIBackgroundTaskIdentifier in
            let old = current; current = .invalid; return old
        }
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        #endif
    }
}

protocol DailySendDispatcher: Sendable {
    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String]
}

/// Persists `DailyMoment` rows + scrubbed preview JPEGs and enqueues each into its exact target zone slot.
struct LiveDailySendDispatcher: DailySendDispatcher {
    let modelContainer: ModelContainer
    let previews: SharedPreviewFiles
    let hasSlot: @Sendable (DailyRecipient) async -> Bool
    let enqueueInSlot: @Sendable (_ momentID: String, _ target: DailyRecipient) async throws -> Bool
    let discardInSlot: @Sendable (_ momentID: String, _ target: DailyRecipient) async -> Void
    let scheduleSync: (@Sendable () async -> Void)?

    init(
        modelContainer: ModelContainer,
        previews: SharedPreviewFiles,
        hasSlot: @escaping @Sendable (DailyRecipient) async -> Bool,
        enqueueInSlot: @escaping @Sendable (_ momentID: String, _ target: DailyRecipient) async throws -> Bool,
        discardInSlot: @escaping @Sendable (_ momentID: String, _ target: DailyRecipient) async -> Void = { _, _ in },
        scheduleSync: (@Sendable () async -> Void)? = nil
    ) {
        self.modelContainer = modelContainer
        self.previews = previews
        self.hasSlot = hasSlot
        self.enqueueInSlot = enqueueInSlot
        self.discardInSlot = discardInSlot
        self.scheduleSync = scheduleSync
    }

    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        guard !targets.isEmpty else { throw DailySendError.invalidRecipients }
        for target in targets {
            guard target != .onlyMe, await hasSlot(target) else { throw DailySendError.targetSlotUnavailable }
        }
        var momentIDs: [DailyRecipient: String] = [:], previewKeys: [String] = [], insertedIDs: [String] = []
        var previousLastSentAt: [String: Date?] = [:]
        let now = Date.now
        do {
            for target in targets {
                let momentID = Self.momentID(for: draft.id, target: target, fanOutCount: targets.count)
                let key = SharedPreview.dailyMomentPreviewKey(momentID: momentID)
                _ = try previews.write(renderedPreview.data, mediaID: key)
                previewKeys.append(key); momentIDs[target] = momentID
            }
            let context = ModelContext(modelContainer)
            for target in targets {
                guard let momentID = momentIDs[target], let circleID = Self.circleID(for: target) else { throw DailySendError.invalidRecipients }
                context.insert(DailyMoment(
                    id: momentID, circleID: circleID, authorAccountID: draft.authorAccountID,
                    authorDisplayName: draft.authorDisplayName, captureDate: draft.captureDate,
                    createdAt: draft.queuedAt, updatedAt: now, mediaKind: draft.mediaKind,
                    originalContentHash: draft.originalContentHash, photosLocalIdentifier: draft.photosLocalIdentifier,
                    placeName: draft.placeName, remarkText: draft.remarkText
                ))
                insertedIDs.append(momentID)
                if case .circle(let id) = target,
                   let circle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == id }, in: context) {
                    if previousLastSentAt[id] == nil { previousLastSentAt[id] = circle.lastSentAt }
                    circle.lastSentAt = now
                }
            }
            try context.save()
        } catch let error as DailySendError {
            cleanup(momentIDs: insertedIDs, previewKeys: previewKeys, previousLastSentAt: previousLastSentAt)
            throw error
        } catch {
            cleanup(momentIDs: insertedIDs, previewKeys: previewKeys, previousLastSentAt: previousLastSentAt)
            throw DailySendError.persistenceFailed
        }

        var enqueuedTargets: [(momentID: String, target: DailyRecipient)] = []
        for target in targets {
            guard let momentID = momentIDs[target] else { continue }
            do {
                guard try await enqueueInSlot(momentID, target) else { throw DailySendError.targetSlotUnavailable }
                enqueuedTargets.append((momentID, target))
            } catch let error as DailySendError {
                for item in enqueuedTargets { await discardInSlot(item.momentID, item.target) }
                cleanup(momentIDs: insertedIDs, previewKeys: previewKeys, previousLastSentAt: previousLastSentAt)
                throw error
            } catch {
                for item in enqueuedTargets { await discardInSlot(item.momentID, item.target) }
                cleanup(momentIDs: insertedIDs, previewKeys: previewKeys, previousLastSentAt: previousLastSentAt)
                throw DailySendError.dispatchFailed("slot-enqueue-failed")
            }
        }
        await scheduleSync?()
        return momentIDs
    }

    private func cleanup(momentIDs: [String], previewKeys: [String], previousLastSentAt: [String: Date?]) {
        for key in previewKeys { previews.remove(mediaID: key) }
        guard !momentIDs.isEmpty || !previousLastSentAt.isEmpty else { return }
        let context = ModelContext(modelContainer)
        for id in momentIDs {
            if let existing = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == id }, in: context) { context.delete(existing) }
        }
        for (circleID, previousDate) in previousLastSentAt {
            if let circle = try? SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context) {
                circle.lastSentAt = previousDate
            }
        }
        do {
            try context.save()
        } catch {
            MomentsLog.error(.sharing, "daily-send-cleanup-save-failed", error: error)
        }
    }

    static func momentID(for draftID: String, target: DailyRecipient, fanOutCount: Int) -> String {
        guard fanOutCount > 1 else { return draftID }
        switch target {
        case .couple: return "\(draftID):couple"
        case .circle(let id): return "\(draftID):circle:\(id)"
        case .onlyMe: return draftID
        }
    }

    static func circleID(for target: DailyRecipient) -> String? {
        switch target {
        case .couple: return SyncModelCoding.coupleCircleID
        case .circle(let id): return id
        case .onlyMe: return nil
        }
    }

    /// True when every target `DailyMoment` produced by `draft` (including
    /// multi-recipient fan-out IDs) already exists in `context`.
    static func isAlreadyCommitted(_ draft: DailySendDraft, in context: ModelContext) -> Bool {
        let targets = draft.recipients.filter { $0 != .onlyMe }
        guard !targets.isEmpty else { return false }
        return targets.allSatisfy { target in
            let id = momentID(for: draft.id, target: target, fanOutCount: targets.count)
            return (try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == id }, in: context)) != nil
        }
    }
}

/// Client-side 5-second true-undo send queue gated behind ``DailyCirclesFlag``.
/// Zero bytes leave the device during countdown; mid-countdown drafts survive
/// termination as ``DailySendStatus/unsent`` so the user explicitly taps Send again.
@Observable
@MainActor
final class DailySendQueue {
    /// Per-account unsent-draft store path under `Sync/account-<hash>/` so
    /// drafts stay isolated across account switches and are cleared with
    /// sync-state resets.
    static func pendingStoreURL(accountFolder: URL) -> URL {
        accountFolder.appendingPathComponent("daily-send-unsent.json")
    }

    private(set) var items: [DailySendItem] = []
    private(set) var activeCountdownItem: DailySendItem?
    private(set) var remainingUndoSeconds: TimeInterval = 0
    private(set) var remainingUndoProgress: Double = 0
    private(set) var lastUndoRejectionDraftID: String?
    var unsentItems: [DailySendItem] { items.filter { $0.status == .unsent } }
    /// Drafts that never went out, oldest first: interrupted ones and failed ones.
    var undeliveredItems: [DailySendItem] {
        items.filter { item in
            switch item.status {
            case .unsent, .failed: return true
            case .queued, .sending, .sent, .cancelled: return false
            }
        }.sorted { $0.draft.queuedAt < $1.draft.queuedAt }
    }

    /// Sends the person believes went out and that did not, oldest first. Drafts
    /// they took back themselves are not among them.
    var failedItems: [DailySendItem] {
        undeliveredItems.filter { item in
            if case .failed = item.status { return true }
            return item.draft.didNotGoOut == true
        }
    }

    @ObservationIgnored private var stateMachine: DailyUndoSendStateMachine
    @ObservationIgnored private let dispatcher: any DailySendDispatcher
    @ObservationIgnored private let isDailyCirclesEnabled: @MainActor () -> Bool
    @ObservationIgnored private let clock: DailySendClock
    @ObservationIgnored private let tickInterval: TimeInterval
    @ObservationIgnored private let backgroundGuard: any DailySendBackgroundTaskGuard
    @ObservationIgnored private let pendingStoreURL: URL?
    @ObservationIgnored private let isAlreadyCommitted: (@MainActor (DailySendDraft) -> Bool)?
    @ObservationIgnored private let onCommitted: (@MainActor (DailySendDraft, [DailyRecipient: String]) -> Void)?
    @ObservationIgnored private var draftsByID: [String: DailySendDraft] = [:]
    @ObservationIgnored private var imageSourcesByID: [String: DailySendImageSource] = [:]
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var commitTasks: [String: Task<Void, Never>] = [:]

    init(
        dispatcher: any DailySendDispatcher,
        windowSeconds: TimeInterval = DailyUndoSendStateMachine.undoWindowSeconds,
        tickInterval: TimeInterval = 0.1, clock: DailySendClock = .live,
        backgroundGuard: (any DailySendBackgroundTaskGuard)? = nil,
        pendingStoreURL: URL? = nil,
        isAlreadyCommitted: (@MainActor (DailySendDraft) -> Bool)? = nil,
        isDailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        onCommitted: (@MainActor (DailySendDraft, [DailyRecipient: String]) -> Void)? = nil
    ) {
        self.stateMachine = DailyUndoSendStateMachine(windowSeconds: windowSeconds)
        self.dispatcher = dispatcher; self.tickInterval = max(0.01, tickInterval); self.clock = clock
        self.backgroundGuard = backgroundGuard ?? SystemDailySendBackgroundTaskGuard()
        self.pendingStoreURL = pendingStoreURL; self.isAlreadyCommitted = isAlreadyCommitted
        self.isDailyCirclesEnabled = isDailyCirclesEnabled; self.onCommitted = onCommitted
        loadUnsentAfterRelaunch()
    }

    deinit {
        countdownTask?.cancel()
        for task in commitTasks.values { task.cancel() }
    }

    /// Cancels in-memory countdowns/tasks and clears observable state when
    /// switching or signing out of an iCloud account so drafts from one
    /// account never bleed into another.
    func clearForAccountSwitch() {
        countdownTask?.cancel(); countdownTask = nil
        for task in commitTasks.values { task.cancel() }
        commitTasks.removeAll()
        _ = stateMachine.handle(.reset)
        draftsByID.removeAll()
        imageSourcesByID.removeAll()
        items.removeAll()
        activeCountdownItem = nil
        remainingUndoSeconds = 0
        remainingUndoProgress = 0
        lastUndoRejectionDraftID = nil
        backgroundGuard.end()
    }

    @discardableResult
    func enqueue(_ draft: DailySendDraft, imageSource: DailySendImageSource, dailyCirclesEnabled: Bool? = nil) -> Result<DailySendItem, DailySendError> {
        guard dailyCirclesEnabled ?? isDailyCirclesEnabled() else {
            MomentsLog.notice(.sharing, "daily-send-refused-flag-off"); return .failure(.featureDisabled)
        }
        let trimmedID = draft.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return .failure(.invalidDraftID) }
        guard stateMachine.activeCountdown?.id != trimmedID,
              commitTasks[trimmedID] == nil else {
            return .failure(.duplicateDraftID)
        }
        let targets = Self.uniqueSharedTargets(from: draft.recipients)
        guard !targets.isEmpty else { return .failure(.invalidRecipients) }

        let normalized = DailySendDraft(
            id: trimmedID, recipients: targets, remarkText: draft.remarkText, placeName: draft.placeName,
            captureDate: draft.captureDate, mediaKind: draft.mediaKind, originalContentHash: draft.originalContentHash,
            photosLocalIdentifier: draft.photosLocalIdentifier, otherPhotoIDs: draft.otherPhotoIDs,
            authorAccountID: draft.authorAccountID, authorDisplayName: draft.authorDisplayName, queuedAt: clock.now()
        )
        draftsByID[trimmedID] = normalized; imageSourcesByID[trimmedID] = imageSource; lastUndoRejectionDraftID = nil
        let monotonic = clock.monotonicNow()
        let effects = stateMachine.handle(.enqueue(
            id: trimmedID, recipients: targets, remarkText: normalized.remarkText,
            placeName: normalized.placeName, at: normalized.queuedAt, monotonicNow: monotonic
        ))
        upsertItem(DailySendItem(draft: normalized, status: .queued(
            remainingSeconds: stateMachine.remainingSeconds(monotonicNow: monotonic),
            progress: stateMachine.remainingProgress(monotonicNow: monotonic)
        )))
        process(effects); syncObservableState(monotonicNow: monotonic); persistUnsentCountdownStore()
        MomentsLog.notice(.sharing, "daily-send-queued", count: targets.count)
        guard let item = items.first(where: { $0.id == trimmedID }) else { return .failure(.invalidDraftID) }
        return .success(item)
    }

    @discardableResult
    func undo(draftID: String) -> DailySendDraft? {
        let monotonic = clock.monotonicNow()
        let effects = stateMachine.handle(.undo(draftID: draftID, monotonicNow: monotonic))
        var restored: DailySendDraft?
        for effect in effects {
            switch effect {
            case .restoreDraft(let pending):
                countdownTask?.cancel(); countdownTask = nil
                imageSourcesByID.removeValue(forKey: pending.id)
                restored = draftsByID.removeValue(forKey: pending.id)
                updateStatus(draftID: pending.id, to: .cancelled)
                MomentsLog.notice(.sharing, "daily-send-undone")
            case .dispatchUpload(let pending): startCommit(for: pending)
            case .alreadyCommittingCannotUndo(let id):
                lastUndoRejectionDraftID = id
                MomentsLog.notice(.sharing, "daily-send-undo-too-late")
            case .startCountdown, .rejectedInvalidRecipients: break
            }
        }
        syncObservableState(monotonicNow: monotonic); persistUnsentCountdownStore(); releaseBackgroundGuardIfIdle()
        return restored
    }

    func tick() {
        let monotonic = clock.monotonicNow()
        process(stateMachine.handle(.tick(monotonicNow: monotonic)))
        syncObservableState(monotonicNow: monotonic); persistUnsentCountdownStore(); releaseBackgroundGuardIfIdle()
    }

    func commitImmediately(draftID: String) {
        process(stateMachine.handle(.commitImmediately(draftID: draftID)))
        syncObservableState(monotonicNow: clock.monotonicNow()); persistUnsentCountdownStore()
    }

    @discardableResult
    func resendUnsent(draftID: String, imageSource: DailySendImageSource, dailyCirclesEnabled: Bool? = nil) -> Result<DailySendItem, DailySendError> {
        guard let existing = items.first(where: { $0.id == draftID && $0.status == .unsent }) else { return .failure(.invalidDraftID) }
        return enqueue(existing.draft, imageSource: imageSource, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    func discardUnsent(draftID: String) {
        items.removeAll { $0.id == draftID && $0.status == .unsent }
        draftsByID.removeValue(forKey: draftID); imageSourcesByID.removeValue(forKey: draftID)
        persistUnsentCountdownStore()
    }

    /// Keeps an undone draft like an interrupted one, so its words and
    /// recipients come back to the writing box and survive quitting.
    func keepUndone(_ draft: DailySendDraft) {
        guard !draft.remarkText.isEmpty else { return }
        draftsByID[draft.id] = draft
        upsertItem(DailySendItem(draft: draft, status: .unsent))
        persistUnsentCountdownStore()
    }

    /// Forgets drafts whose words the person sent again, kept or cleared.
    func discardUndelivered(draftIDs: Set<String>) {
        let gone = Set(undeliveredItems.map(\.id)).intersection(draftIDs)
        guard !gone.isEmpty else { return }
        items.removeAll { gone.contains($0.id) }
        for id in gone { draftsByID.removeValue(forKey: id); imageSourcesByID.removeValue(forKey: id) }
        persistUnsentCountdownStore()
    }

    /// The person closed the notice of a failed send. Its words stay with the
    /// photo like any unsent words; without words nothing is left to keep.
    func closeFailure(draftID: String) {
        guard let index = items.firstIndex(where: { $0.id == draftID }), failedItems.contains(where: { $0.id == draftID }) else { return }
        guard !items[index].draft.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return discardUndelivered(draftIDs: [draftID])
        }
        items[index].draft.didNotGoOut = nil
        items[index].status = .unsent
        draftsByID[draftID] = items[index].draft
        persistUnsentCountdownStore()
    }

    /// The failed send's photo goes to `recipients` in another send: only those
    /// it still misses are left, and without any the failure is settled.
    func settleFailure(draftID: String, sentTo recipients: [DailyRecipient]) {
        guard let index = items.firstIndex(where: { $0.id == draftID }), failedItems.contains(where: { $0.id == draftID }) else { return }
        let missing: [DailyRecipient] = items[index].draft.recipients.filter { !recipients.contains($0) }
        guard !missing.isEmpty else { return discardUndelivered(draftIDs: [draftID]) }
        items[index].draft.recipients = missing
        draftsByID[draftID] = items[index].draft
        persistUnsentCountdownStore()
    }

    func waitForInFlightCommits() async {
        while !commitTasks.isEmpty {
            let pending = Array(commitTasks.values)
            for task in pending { await task.value }
        }
    }

    private func process(_ effects: [DailyUndoSendStateMachine.SideEffect]) {
        for effect in effects {
            switch effect {
            case .startCountdown(let pending, _): startCountdownLoop(for: pending.id)
            case .dispatchUpload(let pending): startCommit(for: pending)
            case .restoreDraft, .alreadyCommittingCannotUndo, .rejectedInvalidRecipients: break
            }
        }
    }

    private func startCountdownLoop(for draftID: String) {
        countdownTask?.cancel()
        backgroundGuard.begin { [weak self] in self?.handleBackgroundExpiration() }
        let interval = tickInterval, sleepFn = clock.sleep
        countdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await sleepFn(interval) } catch { return }
                guard let self, !Task.isCancelled, self.stateMachine.activeCountdown?.id == draftID else { return }
                self.tick()
                if self.stateMachine.activeCountdown?.id != draftID { return }
            }
        }
    }

    private func handleBackgroundExpiration() {
        countdownTask?.cancel(); countdownTask = nil
        guard let active = stateMachine.activeCountdown else { return }
        _ = stateMachine.handle(.undo(draftID: active.id, monotonicNow: active.enqueuedMonotonic))
        imageSourcesByID.removeValue(forKey: active.id)
        updateStatus(draftID: active.id, to: .unsent)
        if let index = items.firstIndex(where: { $0.id == active.id }) { items[index].draft.didNotGoOut = true }
        syncObservableState(monotonicNow: clock.monotonicNow()); persistUnsentCountdownStore()
        MomentsLog.notice(.sharing, "daily-send-background-expired")
    }

    private func startCommit(for pending: DailyUndoSendStateMachine.PendingDraft) {
        if stateMachine.activeCountdown == nil { countdownTask?.cancel(); countdownTask = nil }
        let draft = draftsByID[pending.id] ?? DailySendDraft(
            id: pending.id, recipients: pending.recipients, remarkText: pending.remarkText,
            placeName: pending.placeName, queuedAt: pending.queuedAt
        )
        let imageSource = imageSourcesByID.removeValue(forKey: pending.id)
        updateStatus(draftID: pending.id, to: .sending)
        backgroundGuard.begin { [weak self] in self?.handleBackgroundExpiration() }
        commitTasks[pending.id] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.performCommit(draft: draft, imageSource: imageSource)
            guard !Task.isCancelled else { return }
            self.commitTasks.removeValue(forKey: draft.id)
            self.releaseBackgroundGuardIfIdle()
        }
    }

    private func performCommit(draft: DailySendDraft, imageSource: DailySendImageSource?) async {
        guard !Task.isCancelled else { return }
        guard isDailyCirclesEnabled() else {
            finishCommitFailure(draftID: draft.id, error: .featureDisabled)
            return
        }
        guard let imageSource else {
            finishCommitFailure(draftID: draft.id, error: .previewRenderFailed)
            return
        }
        let rendered = await imageSource.renderScrubbedPreview()
        guard !Task.isCancelled else { return }
        guard let rendered else {
            finishCommitFailure(draftID: draft.id, error: .previewRenderFailed)
            return
        }
        do {
            let sentMap = try await dispatcher.dispatch(draft: draft, renderedPreview: rendered, targets: draft.recipients)
            guard !Task.isCancelled else { return }
            _ = stateMachine.handle(.markCommitted(draftID: draft.id))
            draftsByID.removeValue(forKey: draft.id)
            updateStatus(draftID: draft.id, to: .sent(momentIDsByRecipient: sentMap))
            syncObservableState(monotonicNow: clock.monotonicNow())
            persistUnsentCountdownStore()
            MomentsLog.notice(.sharing, "daily-send-committed", count: sentMap.count)
            onCommitted?(draft, sentMap)
        } catch let error as DailySendError {
            guard !Task.isCancelled else { return }
            finishCommitFailure(draftID: draft.id, error: error)
        } catch {
            guard !Task.isCancelled else { return }
            finishCommitFailure(draftID: draft.id, error: .dispatchFailed("dispatchFailed"))
        }
    }

    private func finishCommitFailure(draftID: String, error: DailySendError) {
        let reason: String = error.reasonCode
        _ = stateMachine.handle(.markFailed(draftID: draftID, reason: reason))
        updateStatus(draftID: draftID, to: .failed(reason: reason))
        syncObservableState(monotonicNow: clock.monotonicNow())
        persistUnsentCountdownStore()
        MomentsLog.notice(.sharing, error.failureEvent)
    }

    private func syncObservableState(monotonicNow: TimeInterval) {
        if let active = stateMachine.activeCountdown {
            let remaining = stateMachine.remainingSeconds(monotonicNow: monotonicNow)
            let progress = stateMachine.remainingProgress(monotonicNow: monotonicNow)
            remainingUndoSeconds = remaining; remainingUndoProgress = progress
            updateStatus(draftID: active.id, to: .queued(remainingSeconds: remaining, progress: progress))
            activeCountdownItem = items.first { $0.id == active.id }
        } else {
            activeCountdownItem = nil; remainingUndoSeconds = 0; remainingUndoProgress = 0
        }
    }

    private func upsertItem(_ item: DailySendItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item } else { items.append(item) }
    }
    private func updateStatus(draftID: String, to status: DailySendStatus) {
        if let index = items.firstIndex(where: { $0.id == draftID }) { items[index].status = status }
    }
    private func releaseBackgroundGuardIfIdle() {
        if stateMachine.activeCountdown == nil && commitTasks.isEmpty { backgroundGuard.end() }
    }

    private func loadUnsentAfterRelaunch() {
        guard isDailyCirclesEnabled(), let url = pendingStoreURL,
              let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([DailySendDraft].self, from: data),
              !saved.isEmpty else { return }
        var restoredCount = 0
        var skippedCommitted = false
        for draft in saved {
            if isAlreadyCommitted?(draft) == true {
                skippedCommitted = true
                continue
            }
            draftsByID[draft.id] = draft
            upsertItem(DailySendItem(draft: draft, status: .unsent))
            restoredCount += 1
        }
        if skippedCommitted { persistUnsentCountdownStore() }
        if restoredCount > 0 {
            MomentsLog.notice(.sharing, "daily-send-restored-unsent", count: restoredCount)
        }
    }

    private func persistUnsentCountdownStore() {
        guard let url = pendingStoreURL else { return }
        // Read back after a quit, a send that was under way did not go out.
        let notGoneOut: (DailySendDraft) -> DailySendDraft = { draft in
            var draft = draft
            draft.didNotGoOut = true
            return draft
        }
        var toKeep: [DailySendDraft] = items.compactMap { item in
            switch item.status {
            case .unsent: return item.draft
            // The writing page let go of the words when they were sent, so
            // this is their only copy. Without words the person is told too.
            case .sending, .failed: return notGoneOut(item.draft)
            case .queued, .sent, .cancelled: return nil
            }
        }
        if let active = stateMachine.activeCountdown, let draft = draftsByID[active.id],
           !toKeep.contains(where: { $0.id == draft.id }) { toKeep.append(notGoneOut(draft)) }
        if toKeep.isEmpty { try? FileManager.default.removeItem(at: url); return }
        do {
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            SharedPreviewFiles.excludeFromBackup(parent)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(toKeep).write(to: url, options: .atomic)
            SharedPreviewFiles.excludeFromBackup(url)
        } catch { MomentsLog.error(.sharing, "daily-send-persist-failed", error: error) }
    }

    private static func uniqueSharedTargets(from recipients: [DailyRecipient]) -> [DailyRecipient] {
        var seen = Set<DailyRecipient>(), result: [DailyRecipient] = []
        for target in recipients where target != .onlyMe { if seen.insert(target).inserted { result.append(target) } }
        return result
    }
}
