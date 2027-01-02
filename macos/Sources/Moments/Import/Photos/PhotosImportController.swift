import Foundation
import AppKit
import MomentsCore
import Observation
import SwiftData
import SwiftUI

private struct StoredPhotosImportScope: Codable {
    enum Kind: String, Codable {
        case all
        case albums
        case dateRange
    }

    let kind: Kind
    let albumIdentifiers: [String]?
    let startDate: Date?
    let endDate: Date?

    init?(selection: PhotosImportSelection) {
        switch selection {
        case .all:
            kind = .all
            albumIdentifiers = nil
            startDate = nil
            endDate = nil
        case .albums(let identifiers):
            kind = .albums
            albumIdentifiers = identifiers
            startDate = nil
            endDate = nil
        case .dateRange(let start, let end):
            kind = .dateRange
            albumIdentifiers = nil
            startDate = start
            endDate = end
        case .identifiers:
            return nil
        }
    }

    var selection: PhotosImportSelection? {
        switch kind {
        case .all:
            return .all
        case .albums:
            return .albums(albumIdentifiers ?? [])
        case .dateRange:
            guard let startDate, let endDate else { return nil }
            return .dateRange(start: startDate, end: endDate)
        }
    }
}

extension PhotosImportSelection {
    /// The scope later photos are checked against. A date range was how far
    /// back to import; photos taken after its last day are newer still, so
    /// it counts from its first day on.
    var forNewPhotos: PhotosImportSelection {
        guard case .dateRange(let start, _) = self else { return self }
        return .dateRange(start: start, end: .distantFuture)
    }
}

@MainActor
@Observable
public final class PhotosImportController {
    public enum State: Equatable {
        case idle
        case previewing
        case importing
        case finished
        case cancelled
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var authorizationStatus: PhotosAuthorizationStatus = .notDetermined
    public private(set) var albums: [PhotosAlbumDescriptor] = []
    public private(set) var pendingNewAssetIdentifiers: [String] = []
    public private(set) var pendingDeletedAssetCount = 0
    public private(set) var preview: PhotosImportPreview?
    /// The selection `preview` counted.
    private var previewSelection: PhotosImportSelection?
    public private(set) var progress = ImportProgress(phase: .scanning, completed: 0, total: 0, message: "")
    public private(set) var summary: ImportSummary?
    /// How the last import ended is showing: for one Moments started by
    /// itself, "Added N new photos" until it goes by itself; otherwise the
    /// line in the status rows until it is closed.
    public private(set) var showsResult = false
    /// The status rows' line about how an import ended: the person's own,
    /// or an automatic one that was stopped or failed. It stays until it is
    /// closed, also while Moments adds new photos by itself or a selection
    /// is counted: a line that went and came back would move the photos
    /// and lay the whole Library out again each time.
    public private(set) var statusResult: StatusResult?
    /// Hovering over the completed Photos import line pauses its auto-dismiss
    /// timer so View or Undo does not slip away under the pointer.
    public var statusResultIsHovered = false
    /// IDs imported by the finished manual Apple Photos import, for View.
    public private(set) var importedItemIDsResult: [String] = []
    /// The import Resume or Try Again on that line runs again: still the
    /// same one after Moments added new photos by itself meanwhile.
    private var statusResultAttempt: Attempt?
    /// Whether the next manual retry/resume is continuing an interrupted
    /// multi-batch import and should reuse boundary trips and places on disk.
    private var resumingInterruptedImport = false
    /// Photos the person's import on that line put into chapters already in
    /// Moments (review item 16): said on the line, with Undo, until it goes.
    public private(set) var joinedResult: [SameTripJoin.Joined] = []
    /// Photos still in the library whose Apple Photos asset was deleted.
    public private(set) var missingAssetCount = 0
    /// Photos found again in this Mac's Apple Photos by their cloud
    /// identifier (a library from another Mac), until the note is closed.
    public private(set) var relinkedCount = 0
    public var showsMissingNotice: Bool { missingAssetCount > dismissedMissingCount }
    /// How many missing photos the note showed when it was closed.
    private var dismissedMissingCount = 0

    /// Whether new photos in Apple Photos come in without a click: on until
    /// it is turned off in the import sheet.
    public var addsNewPhotosAutomatically: Bool {
        get { automaticPreference }
        set {
            automaticPreference = newValue
            userDefaults.set(newValue, forKey: Self.automaticDefaultsKey)
            if newValue { automaticStopped = false }
            scheduleAutomaticImport()
        }
    }
    /// New photos found in Photos are added without a click right now: the
    /// setting is on, something was imported from Photos before, Photos can
    /// be read, and no automatic import was cancelled or failed this session.
    public var addsNewPhotosByItself: Bool {
        automaticPreference && !automaticStopped && lastImportSelection != nil && authorizationStatus.canRead
    }
    /// Moments follows Apple Photos: photos deleted there go to Recently
    /// Deleted here (unless someone wrote under them) and come back when
    /// restored there. Part of the same setting as adding new photos; off,
    /// a deleted photo is only marked as no longer in Photos.
    var followsPhotosDeletions: Bool {
        automaticPreference && lastImportSelection != nil
    }
    /// Moments follows edits made in Apple Photos too: a new date and time
    /// or place (unless corrected in Moments), and a new look for the
    /// thumbnails. Same setting.
    var followsPhotosEdits: Bool { followsPhotosDeletions }
    /// The running (or last) import was started by Moments itself.
    public private(set) var isAutomaticImport = false
    /// How many new photos the running automatic import is adding.
    public private(set) var automaticImportCount = 0

    /// How an import ended, as the status rows say it.
    public enum StatusResult: Equatable {
        case finished(importedCount: Int, skippedCount: Int)
        case cancelled(message: String)
        case failed(message: String)
    }
    private var automaticPreference: Bool
    /// A cancelled or failed automatic import is not started again by
    /// itself until the person imports, or Moments opens again.
    private var automaticStopped = false
    /// When the first photo still waiting was found.
    private var waitingSince: Date?
    /// Photos' last change while Moments was open.
    private var lastPhotosChange: Date?
    private let launchedAt = Date.now
    private let automaticTiming: PhotosAutoImportTiming
    private let secondsSinceInput: @MainActor () -> Double?
    private var automaticTask: Task<Void, Never>?
    private var resultHideTask: Task<Void, Never>?
    private var statusResultHideTask: Task<Void, Never>?
    private let statusResultShownFor: Duration
    private var statusResultRun = 0
    /// Counts counts and imports, so one that was replaced (cancelled by the
    /// next) and ends late changes nothing.
    private var taskRun = 0
    /// The new photos the running import is adding.
    private var inFlightIdentifiers = Set<String>()
    /// Counts imports only (not counts), so the result of one is hidden
    /// only while it is still the last import.
    private var importRun = 0
    /// Counts missing-photo counts, so an older one that ends late is dropped.
    private var missingCountRun = 0
    /// The launch catch-up is working out what is new; nothing is added
    /// by itself until it knows.
    private var isCatchingUp = false
    /// New assets are being checked against the scope; they are not in the
    /// waiting list yet, so the change token must not move past them.
    private var scopeChecksRunning = 0
    /// Assets edited in Photos whose edits are still to follow.
    private var editedIdentifiers = Set<String>()
    /// Of those, the ones whose picture changed while Moments was open.
    private var newLookIdentifiers = Set<String>()
    /// Of those, ones updated while Moments was closed: Photos does not say
    /// whether the picture changed, so edited ones are compared by time.
    private var maybeNewLookIdentifiers = Set<String>()
    private var editsWaitingSince: Date?
    /// Photos' last edit while Moments was open.
    private var lastPhotosEdit: Date?
    private var editTask: Task<Void, Never>?
    /// Edits are being followed: an automatic import waits for it.
    private var isFollowingEdits: Bool { editFollowsRunning > 0 }
    private var editFollowsRunning = 0
    /// Edits made in Photos while earlier ones were being followed: they
    /// stay waiting when those are done.
    private var editedWhileFollowing = Set<String>()
    private var newLookWhileFollowing = Set<String>()
    private var maybeNewLookWhileFollowing = Set<String>()
    /// How many times edits were followed, for tests.
    private(set) var editRounds = 0
    /// The chosen albums are looked at again: photos already in Photos
    /// that were added to them come in too.
    private var albumCheckTask: Task<Void, Never>?
    private var albumsChangedSince: Date?
    private var lastAlbumChange: Date?
    /// How many times the chosen albums were looked at, for tests.
    private(set) var albumChecks = 0
    /// Writing down the chosen albums' members after an import of them.
    private var albumBaselineTask: Task<Void, Never>?
    /// Album photos offered as new this session.
    private var albumPhotosOffered = Set<String>()
    /// Thumbnails to make again after edits in Photos: every one of the
    /// first set, and those of the second saved before the given time.
    /// Set by tests; the app's thumbnail cache otherwise.
    var photosLooksChanged: @MainActor (Set<String>, [String: Date]) async -> Void = { redo, ifSavedBefore in
        await ThumbnailCache.shared.followPhotosEdits(redo: redo, ifSavedBefore: ifSavedBefore)
    }
    /// Follows the same edits for the small copies other people and devices
    /// get, and asks for a sync. False when they could not be noted.
    var sharedCopiesEdited: @MainActor ([SharedPreviewLooks.Edit]) async -> Bool = { edits in
        guard let files = SharedPreviewFiles.standard else { return true }
        let noted = await Task.detached(priority: .utility) { await SharedPreviewLooks.follow(edits, in: files) }.value
        SharingController.current?.scheduleSync(after: 2)
        return noted
    }
    /// Whether another import (a folder) is running; an automatic import
    /// waits for it. Set by the app.
    var otherImportIsRunning: @MainActor () -> Bool = { false }

    private let importer: PhotosImporter
    private let userDefaults: UserDefaults
    private var task: Task<Void, Never>?
    private var albumTask: Task<Void, Never>?
    private var changeTask: Task<Void, Never>?
    /// When the photos now waiting for the short scope-check wait began to
    /// arrive.
    private var scopeCheckBatchStartedAt: Date?
    /// The last Photos change being followed; the next waits for it.
    private(set) var followTask: Task<Void, Never>?
    /// Photos changes queued or being followed, new photos among them.
    private var followsWaiting = 0
    /// The launch could not compare the library: the token stays where it
    /// was this session, so the next launch compares again.
    private var tokenHeldBack = false
    private var pendingScopeCheckIdentifiers = Set<String>()
    private var deletedDuringScopeCheck = Set<String>()
    private var container: ModelContainer?
    private var lastImportSelection: PhotosImportSelection?
    private typealias Attempt = (selection: PhotosImportSelection, changeScope: PhotosImportSelection?, clearing: Set<String>?)
    private var lastAttempt: Attempt?
    // Read in the nonisolated deinit to stop observing; only mutated on the main actor.
    nonisolated(unsafe) private var changeObservation: (any PhotosChangeObservation)?

    public init(
        importer: PhotosImporter,
        userDefaults: UserDefaults = .standard,
        automaticTiming: PhotosAutoImportTiming = PhotosAutoImportTiming(),
        statusResultShownFor: Duration = .seconds(10),
        secondsSinceInput: (@MainActor () -> Double?)? = nil
    ) {
        self.importer = importer
        self.userDefaults = userDefaults
        self.automaticTiming = automaticTiming
        self.statusResultShownFor = statusResultShownFor
        // How long the person has left the keyboard and mouse alone (tests
        // pass their own clock).
        self.secondsSinceInput = secondsSinceInput ?? { MainThreadTurns.secondsSinceInput }
        self.dismissedMissingCount = userDefaults.integer(forKey: Self.dismissedMissingDefaultsKey)
        self.automaticPreference = userDefaults.object(forKey: Self.automaticDefaultsKey) as? Bool ?? true
    }

    public var isRunning: Bool { state == .previewing || state == .importing }

    public func configure(container: ModelContainer) {
        self.container = container
        if let data = userDefaults.data(forKey: Self.lastImportScopeDefaultsKey),
           let stored = try? JSONDecoder().decode(StoredPhotosImportScope.self, from: data) {
            lastImportSelection = stored.selection?.forNewPhotos
        }
        if statusResult == nil, let data = userDefaults.data(forKey: Self.incompleteScopeDefaultsKey) {
            do {
                let stored = try JSONDecoder().decode(StoredPhotosImportScope.self, from: data)
                if let selection = stored.selection {
                    resumingInterruptedImport = true
                    statusResultAttempt = (selection, selection.forNewPhotos, nil)
                    statusResult = .cancelled(message: String(localized: "Apple Photos import cancelled"))
                    showsResult = true
                } else {
                    clearIncompleteImportSelection()
                }
            } catch {
                MomentsLog.error(.importing, "photos-incomplete-scope-decode-failed", error: error)
                clearIncompleteImportSelection()
            }
        }
    }

    private func registerChangeObservationIfNeeded() {
        guard changeObservation == nil, let container else { return }
        changeObservation = importer.source.observeChanges { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let deletedIdentifiers = Set(event.deletedLocalIdentifiers)
                pendingNewAssetIdentifiers.removeAll { deletedIdentifiers.contains($0) }
                scheduleAutomaticImport()
                pendingScopeCheckIdentifiers.subtract(deletedIdentifiers)
                deletedDuringScopeCheck.formUnion(deletedIdentifiers)
                if followsPhotosDeletions {
                    // Only a new picture remakes thumbnails: Photos also
                    // updates assets for favorites and its own work.
                    queueEdits(event.changedLocalIdentifiers, newLook: event.contentChangedLocalIdentifiers, whileOpen: true)
                }
                pendingDeletedAssetCount += event.deletedLocalIdentifiers.count
                noteAlbumsMayHaveChanged(whileOpen: true)
                // One event after the other: a deletion undone at once in
                // Photos finds the deletion already followed.
                let previous = followTask
                followsWaiting += 1
                followTask = Task { @MainActor [weak self] in
                    await previous?.value
                    guard let self else { return }
                    await self.followAddedAndRemoved(event)
                    self.followsWaiting -= 1
                    // The token waits for the changes still to be followed.
                    if self.followsWaiting == 0 { self.saveChangeTokenIfCaughtUp() }
                }
            }
        }
    }

    deinit {
        changeObservation?.invalidate()
    }

    /// New photos are offered; deleted ones are followed into Recently
    /// Deleted (or only marked), and restored ones come back.
    private func followAddedAndRemoved(_ event: PhotosChangeEvent) async {
        let follows = followsPhotosDeletions
        // Restored in Photos after Moments followed its deletion: the photo
        // comes back, it is not a new one (also after following was turned
        // off, so it is not left to be deleted for good).
        let insertedWithoutPartnerEcho = event.insertedLocalIdentifiers.filter {
            !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(localIdentifier: $0)
        }
        if !event.insertedLocalIdentifiers.isEmpty {
            let insertedIDs = event.insertedLocalIdentifiers
            Task {
                await PartnerPhotosAutoSaver.shared.notifyPhotosLibraryInserted(insertedIDs)
            }
        }
        let restoring = !insertedWithoutPartnerEcho.isEmpty
            ? Set(insertedWithoutPartnerEcho).intersection(PhotosDeletedWithPhotos.identifiers())
            : []
        let added = insertedWithoutPartnerEcho.filter { !restoring.contains($0) }
        guard let container, !event.deletedLocalIdentifiers.isEmpty || !restoring.isEmpty || !added.isEmpty else {
            queueInsertedIdentifiers(added)
            return
        }
        let deleted = event.deletedLocalIdentifiers
        let restored = Array(restoring)
        let trashes = follows && importer.source.authorizationStatus == .authorized
        // Off the main thread: the store has 50,000 photos to look through.
        let followed = await Task.detached(priority: .utility) {
            Self.followPhotos(deleted: deleted, restored: restored, foundAgain: added, trashing: trashes, in: container)
        }.value
        // A marked photo Photos has again is already here, not a new one.
        queueInsertedIdentifiers(added.filter { !followed.foundAgain.contains($0) })
        // Not waited for: the next change from Photos goes on meanwhile.
        if followed.marksChanged { Task { await self.refreshMissingCount() } }
    }

    public func requestAccess() async {
        let status = await importer.requestAccess()
        guard !Task.isCancelled else { return }
        authorizationStatus = status
        if status.canRead {
            registerChangeObservationIfNeeded()
            Task { await self.rebindSyncedPhotosIfNeeded() }
        }
    }

    /// The count for this selection, or `nil` when the last count was for
    /// another one: after the selection changes, the window asks to count
    /// again rather than show the old number next to Import. The same after
    /// "Also import screenshots" is ticked or unticked.
    public func preview(for selection: PhotosImportSelection) -> PhotosImportPreview? {
        preview(for: selection, includesScreenshots: ScreenshotImportChoice.includesScreenshots())
    }

    /// Matches the cached preview against an explicit `includesScreenshots`
    /// flag so SwiftUI views do not depend on `UserDefaults` observation timing.
    public func preview(for selection: PhotosImportSelection, includesScreenshots: Bool) -> PhotosImportPreview? {
        guard previewSelection == selection, let preview,
              preview.includesScreenshots == includesScreenshots else { return nil }
        return preview
    }

    /// Cancels an in-flight preview count without ever interrupting an active import.
    public func cancelPreview() {
        guard state == .previewing else { return }
        task?.cancel()
        task = nil
        taskRun += 1
        state = .idle
        scheduleAutomaticImport()
    }

    /// Reads Photos access again, without asking: it may have been given or
    /// taken away in System Settings since. Asked when the import window
    /// opens and whenever Moments comes back to the front.
    public func refreshAccess() {
        let status = importer.source.authorizationStatus
        guard status != authorizationStatus else { return }
        let couldRead = authorizationStatus.canRead
        authorizationStatus = status
        // What Photos lets Moments see changed: count again.
        preview = nil
        previewSelection = nil
        guard status.canRead else { return }
        registerChangeObservationIfNeeded()
        if !couldRead {
            loadAlbums()
            scheduleAutomaticImport()
            Task { await self.rebindSyncedPhotosIfNeeded() }
        }
    }

    public func loadAlbums() {
        albumTask?.cancel()
        albumTask = Task { [weak self] in
            guard let self else { return }
            do { albums = try await importer.source.fetchAlbums() }
            catch { albums = [] }
        }
    }

    public func preview(selection: PhotosImportSelection) {
        // Counting never stops an import that is running.
        guard state != .importing else { return }
        // "Added N new photos" goes; the status rows' line stays.
        if isAutomaticImport { dismissAutomaticResult() }
        task?.cancel()
        automaticTask?.cancel()
        automaticTask = nil
        taskRun += 1
        let run = taskRun
        state = .previewing
        preview = nil
        previewSelection = nil
        task = Task { [weak self] in
            guard let self else { return }
            // Waiting photos are looked at again once counting ends.
            defer { if run == self.taskRun { self.scheduleAutomaticImport() } }
            do {
                let value = try await importer.preview(selection: selection)
                guard run == taskRun else { return }
                guard !Task.isCancelled else {
                    // Stopped while counting: never left looking busy.
                    state = .cancelled
                    return
                }
                authorizationStatus = await importer.requestAccess()
                if authorizationStatus.canRead { registerChangeObservationIfNeeded() }
                guard run == taskRun else { return }
                preview = value
                previewSelection = selection
                state = .idle
            } catch is CancellationError {
                guard run == taskRun else { return }
                state = .cancelled
            } catch {
                guard run == taskRun else { return }
                state = .failed(error.localizedDescription)
            }
        }
    }

    public func start(selection: PhotosImportSelection) {
        start(selection: selection, changeScope: selection.forNewPhotos)
    }

    private func start(
        selection: PhotosImportSelection,
        changeScope: PhotosImportSelection?,
        clearingPendingIdentifiers: Set<String>? = nil,
        automatic: Bool = false,
        resuming: Bool = false
    ) {
        guard let container else { return }
        task?.cancel()
        automaticTask?.cancel()
        automaticTask = nil
        resultHideTask?.cancel()
        let isScopeSelection = StoredPhotosImportScope(selection: selection) != nil
        if !automatic {
            statusResultHideTask?.cancel()
            statusResultIsHovered = false
        }
        // An import the person starts comes first: edits being followed
        // stop, and are followed again once it ends.
        if isFollowingEdits {
            editTask?.cancel()
            editTask = nil
        }
        PlaceNameBackfillScheduler.shared.beginImport()
        PhotosPerceptualHashBackfillScheduler.shared.beginImport()
        lastImportSelection = changeScope
        persistLastImportSelection(changeScope)
        lastAttempt = (selection, changeScope, clearingPendingIdentifiers)
        taskRun += 1
        importRun += 1
        let run = taskRun
        isAutomaticImport = automatic
        automaticImportCount = automatic ? clearingPendingIdentifiers?.count ?? 0 : 0
        inFlightIdentifiers = clearingPendingIdentifiers ?? []
        // Photos found from here on wait from when they arrive.
        waitingSince = nil
        if !automatic { automaticStopped = false }
        progress = ImportProgress(phase: .scanning, completed: 0, total: automaticImportCount, message: "")
        state = .importing
        showsResult = false
        // The person's own import shows its progress where the last one's
        // line was; one Moments starts by itself leaves that line alone.
        if !automatic {
            statusResult = nil
            statusResultAttempt = nil
            joinedResult = []
            importedItemIDsResult = []
        }
        summary = nil
        // Review item 16, behind its switch: chapters of the same trip
        // already in Moments take the photos of an import the person starts.
        // Tests set their own.
        var configured: PhotosImporter = importer
        if !automatic, configured.sameTrip == nil, SameTripImport.isOn {
            configured.sameTrip = SameTripImport.setting(context: container.mainContext)
        }
        let runImporter: PhotosImporter = configured
        let shouldReuseExistingClusters = resuming || (isScopeSelection && resumingInterruptedImport)
        if !automatic && isScopeSelection { resumingInterruptedImport = false }
        task = Task { [weak self] in
            defer {
                PlaceNameBackfillScheduler.shared.endImport()
                PhotosPerceptualHashBackfillScheduler.shared.endImport()
            }
            guard let self else { return }
            do {
                authorizationStatus = await runImporter.requestAccess()
                guard authorizationStatus.canRead else { throw PhotosImportError.permissionDenied(authorizationStatus) }
                if !automatic && isScopeSelection { persistIncompleteImportSelection(selection) }
                registerChangeObservationIfNeeded()
                // A few updates a second reach the screen, not one per photo.
                let gate = ProgressGate<ImportProgress.Phase>()
                let value = try await runImporter.importPhotos(
                    selection: selection,
                    container: container,
                    reusingExistingClusters: shouldReuseExistingClusters
                ) { [weak self] progress in
                    guard gate.shouldPass(phase: progress.phase, completed: progress.completed, total: progress.total) else { return }
                    Task { @MainActor [weak self] in
                        // A replaced import's late updates never reach the new one.
                        guard let self, self.taskRun == run else { return }
                        self.progress = progress
                    }
                }
                // Stopped, or replaced by a newer import, while its photos
                // joined chapters already in Moments: they go back to the
                // chapters the import made, as when it is stopped before.
                if run != taskRun || Task.isCancelled, !value.joined.isEmpty {
                    SameTripImport.undoLater(value.joined, container: container)
                }
                guard run == taskRun else { return }
                guard !Task.isCancelled else {
                    // Cancelled as it finished: what was saved stays.
                    endCancelled(automatic: automatic, isScopeSelection: isScopeSelection)
                    return
                }
                inFlightIdentifiers = []
                if let clearingPendingIdentifiers {
                    pendingNewAssetIdentifiers.removeAll { clearingPendingIdentifiers.contains($0) }
                }
                if !automatic && isScopeSelection { clearIncompleteImportSelection() }
                summary = value
                state = .finished
                if automatic {
                    // Said once in the line floating over the photos, then
                    // gone by itself.
                    showsResult = value.importedCount > 0
                    if showsResult { hideAutomaticResultLater() }
                } else {
                    showsResult = true
                    statusResultRun += 1
                    statusResult = .finished(importedCount: value.importedCount, skippedCount: value.skippedCount)
                    joinedResult = value.joined
                    importedItemIDsResult = value.importedItemIDs
                    hideStatusResultLater()
                }
                saveChangeTokenIfCaughtUp()
                PhotosPerceptualHashBackfillScheduler.shared.start(container: container, source: runImporter.source)
                // Counted while the import's own work goes on.
                Task { await self.refreshMissingCount() }
                // Photos that arrived while this import ran.
                scheduleAutomaticImport()
                // The albums as they are now, so photos added to them later
                // are found.
                if !automatic, case .albums(let albums) = selection {
                    rememberAlbumsAfterImport(albums)
                } else {
                    noteAlbumsMayHaveChanged(whileOpen: false)
                }
                // Queued on the edit worker off the main thread, after any
                // regroup or chapter edit already queued, so finding big days
                // over tens of thousands of daily photos never stalls the UI.
                BackgroundTripEdits.perform(container: container) { (worker: ModelContext) -> Void in
                    EventSuggestions.suggest(in: worker)
                }
                NotificationCenter.default.post(name: .momentsPeopleScanRequested, object: nil)
            } catch is CancellationError {
                // Replaced by a newer import: that one owns the status now.
                guard run == taskRun else { return }
                endCancelled(automatic: automatic, isScopeSelection: isScopeSelection)
            } catch {
                guard run == taskRun else { return }
                inFlightIdentifiers = []
                if !automatic && isScopeSelection {
                    switch error {
                    case PhotosImportError.noAssets, PhotosImportError.permissionDenied:
                        clearIncompleteImportSelection()
                    default:
                        resumingInterruptedImport = true
                    }
                }
                if case PhotosImportError.noAssets = error, let clearingPendingIdentifiers {
                    pendingNewAssetIdentifiers.removeAll { clearingPendingIdentifiers.contains($0) }
                    summary = ImportSummary(importedCount: 0, skippedCount: 0, tripCount: 0, placeCount: 0, collectionCount: 0, routeCount: 0, trips: [])
                    state = .finished
                    saveChangeTokenIfCaughtUp()
                    scheduleAutomaticImport()
                } else {
                    state = .failed(error.localizedDescription)
                    showsResult = true
                    statusResult = .failed(message: error.localizedDescription)
                    joinedResult = []
                    importedItemIDsResult = []
                    statusResultAttempt = lastAttempt
                    // Try Again stays in the status bar; no retrying in a loop.
                    if automatic { automaticStopped = true }
                    scheduleAutomaticImport()
                    // Albums still empty: photos put into them later come in.
                    if case PhotosImportError.noAssets = error, !automatic, case .albums(let albums) = selection {
                        rememberAlbumsAfterImport(albums, empty: true)
                    }
                }
            }
        }
    }

    private func endCancelled(automatic: Bool, isScopeSelection: Bool) {
        inFlightIdentifiers = []
        progress = ImportProgress(phase: .cancelled, completed: progress.completed, total: progress.total, message: String(localized: "Apple Photos import cancelled"))
        state = .cancelled
        showsResult = true
        statusResult = .cancelled(message: progress.message)
        joinedResult = []
        importedItemIDsResult = []
        statusResultAttempt = lastAttempt
        if !automatic && isScopeSelection { resumingInterruptedImport = true }
        // Stopped by hand: not started again by itself this session.
        if automatic { automaticStopped = true }
        scheduleAutomaticImport()
    }

    public func importPendingChanges() {
        importPendingChanges(automatic: false)
    }

    private func importPendingChanges(automatic: Bool) {
        let ids = pendingNewAssetIdentifiers
        guard !ids.isEmpty else { return }
        start(selection: .identifiers(ids), changeScope: lastImportSelection ?? .identifiers(ids), clearingPendingIdentifiers: Set(ids), automatic: automatic)
    }

    /// Starts adding the waiting photos once the timing allows: Photos quiet
    /// for a minute (at most five), the opening page shown, and the person
    /// ten seconds away from the keyboard and mouse. Asked again whenever
    /// photos arrive or an import ends; it never polls Photos.
    private func scheduleAutomaticImport() {
        // Edits waiting while an import ran are followed once it ends.
        scheduleEditFollowing()
        automaticTask?.cancel()
        automaticTask = nil
        // The photos the running import is adding are not waiting.
        guard pendingNewAssetIdentifiers.contains(where: { !inFlightIdentifiers.contains($0) }) else {
            waitingSince = nil
            return
        }
        if waitingSince == nil { waitingSince = Date.now }
        // Started again when the running count or import ends.
        // At launch, once the catch-up knows what is new.
        guard addsNewPhotosByItself, !isRunning, !isCatchingUp else { return }
        automaticTask = Task { [weak self] in
            while true {
                guard let delay = self?.secondsUntilAutomaticImport() else { return }
                if delay <= 0 { break }
                do {
                    try await Task.sleep(nanoseconds: UInt64(min(delay, 3_600) * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.addsNewPhotosByItself, !self.isRunning, !self.isCatchingUp else { return }
            self.automaticTask = nil
            self.importPendingChanges(automatic: true)
        }
    }

    /// Seconds until the waiting photos may be added; `nil` when none wait.
    /// While a folder import runs, it looks again every few seconds (a flag
    /// in memory; Photos is not asked).
    private func secondsUntilAutomaticImport() -> TimeInterval? {
        let now = Date.now
        let lastInput = secondsSinceInput().map { now.addingTimeInterval(-$0) }
        guard let start = automaticTiming.start(waitingSince: waitingSince, lastChange: lastPhotosChange, lastInput: lastInput, launchedAt: launchedAt) else { return nil }
        let delay = start.timeIntervalSince(now)
        if delay <= 0, otherImportIsRunning() || isFollowingEdits { return 5 }
        return delay
    }

    // MARK: Following edits made in Apple Photos

    private func queueEdits(_ identifiers: [String], newLook: [String] = [], maybeNewLook: [String] = [], whileOpen: Bool) {
        guard !identifiers.isEmpty else { return }
        editedIdentifiers.formUnion(identifiers)
        newLookIdentifiers.formUnion(newLook)
        maybeNewLookIdentifiers.formUnion(maybeNewLook)
        if isFollowingEdits {
            editedWhileFollowing.formUnion(identifiers)
            newLookWhileFollowing.formUnion(newLook)
            maybeNewLookWhileFollowing.formUnion(maybeNewLook)
        }
        if whileOpen { lastPhotosEdit = Date.now }
        if editsWaitingSince == nil { editsWaitingSince = Date.now }
        scheduleEditFollowing()
    }

    /// Follows the edits on the same timing as new photos (Photos quiet,
    /// the person away from the keyboard and mouse), after any import.
    private func scheduleEditFollowing() {
        guard editTask == nil, !editedIdentifiers.isEmpty else { return }
        editTask = Task { [weak self] in
            while true {
                guard let delay = self?.secondsUntilFollowingEdits() else {
                    self?.editTask = nil
                    return
                }
                if delay <= 0 { break }
                do {
                    try await Task.sleep(nanoseconds: UInt64(min(delay, 3_600) * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            let followed = await self.followEdits()
            guard !Task.isCancelled else { return }
            self.editTask = nil
            // Edits made while these were followed; after a failure, only
            // the next change in Photos tries again.
            if followed { self.scheduleEditFollowing() }
        }
    }

    private func secondsUntilFollowingEdits() -> TimeInterval? {
        let now = Date.now
        let lastInput = secondsSinceInput().map { now.addingTimeInterval(-$0) }
        guard !editedIdentifiers.isEmpty,
              let start = automaticTiming.start(waitingSince: editsWaitingSince, lastChange: lastPhotosEdit, lastInput: lastInput, launchedAt: launchedAt) else { return nil }
        let delay = start.timeIntervalSince(now)
        if delay <= 0, state == .importing || otherImportIsRunning() { return 5 }
        return delay
    }

    /// Takes over what changed: the import reads assets with a new date,
    /// place or size again, a photo with a new place joins the spot it falls
    /// in now, chapters nobody touched are grouped again, and thumbnails
    /// with an old look are made again. Returns false when Photos or the
    /// import failed: the edits stay waiting (and the change token where
    /// it is) until Photos changes again or Moments opens again.
    private func followEdits() async -> Bool {
        let identifiers = editedIdentifiers
        let newLook = newLookIdentifiers
        let maybeNewLook = maybeNewLookIdentifiers
        editFollowsRunning += 1
        defer {
            editFollowsRunning -= 1
            if !isFollowingEdits {
                editedWhileFollowing = []
                newLookWhileFollowing = []
                maybeNewLookWhileFollowing = []
            }
            editRounds += 1
        }
        guard let container, followsPhotosEdits, authorizationStatus.canRead else {
            // Turned off: nothing to follow.
            finishEdits(identifiers, newLook: newLook, maybeNewLook: maybeNewLook)
            return true
        }
        guard let facts = try? await importer.source.assetFacts(for: identifiers.sorted()) else { return false }
        let plan = await Task.detached(priority: .utility) {
            PhotosLibraryStore.editPlan(for: facts, in: container)
        }.value
        guard !Task.isCancelled else { return false }
        // Stopped half way last time: the photos already hold their new
        // place, so only what was owed tells that they still have to move.
        let owedPlaces = PhotosEditsOwed.places()
        let owedRegroup = PhotosEditsOwed.regroups()
        let moved = Array(Set(plan.placeFollows).union(owedPlaces)).sorted()
        let regroups = plan.regroups || owedRegroup
        if !plan.refresh.isEmpty {
            if !moved.isEmpty || regroups { PhotosEditsOwed.owe(places: moved, regroups: regroups) }
            PlaceNameBackfillScheduler.shared.beginImport()
            defer { PlaceNameBackfillScheduler.shared.endImport() }
            do {
                _ = try await importer.importPhotos(selection: .identifiers(plan.refresh), container: container, followingEdits: true)
            } catch PhotosImportError.noAssets {
                // Gone from Photos, or screenshots: nothing to take over.
            } catch {
                return false
            }
            guard !Task.isCancelled else { return false }
        }
        if !moved.isEmpty {
            let namesNeeded = await Task.detached(priority: .utility) { () -> Bool? in
                try? PhotosLibraryStore.followPlaces(itemIDs: moved, in: container)
            }.value
            // Not saved: still owed, followed again later.
            guard let namesNeeded else { return false }
            if namesNeeded { PlaceNameBackfillScheduler.shared.start(container: container) }
        }
        // A photo with a new date or place may belong to another chapter;
        // chapters someone touched keep their photos. Owed until it ran.
        if regroups { await KnownPlaceStore.regroupInBackground(context: container.mainContext).value }
        if !moved.isEmpty || regroups { PhotosEditsOwed.clear() }
        let copies = facts.flatMap { (fact: PhotosAssetFacts) -> [SharedPreviewLooks.Edit] in
            let isNewPicture = newLook.contains(fact.localIdentifier)
            guard isNewPicture || maybeNewLook.contains(fact.localIdentifier) else { return [] }
            return (plan.copyIDs[fact.localIdentifier] ?? []).map { (id: String) -> SharedPreviewLooks.Edit in
                SharedPreviewLooks.Edit(
                    mediaID: id, photosLocalIdentifier: fact.localIdentifier,
                    width: fact.pixelWidth, height: fact.pixelHeight,
                    hasAdjustments: fact.hasAdjustments, isNewPicture: isNewPicture
                )
            }
        }
        if !copies.isEmpty {
            guard await sharedCopiesEdited(copies) else { return false }
        }
        var redo = Set<String>()
        var ifSavedBefore: [String: Date] = [:]
        for fact in facts {
            guard let itemID = plan.itemIDs[fact.localIdentifier] else { continue }
            if newLook.contains(fact.localIdentifier) {
                redo.insert(itemID)
            } else if maybeNewLook.contains(fact.localIdentifier), fact.hasAdjustments, let modified = fact.modificationDate {
                ifSavedBefore[itemID] = modified
            }
        }
        if !redo.isEmpty || !ifSavedBefore.isEmpty { await photosLooksChanged(redo, ifSavedBefore) }
        guard !Task.isCancelled else { return false }
        finishEdits(identifiers, newLook: newLook, maybeNewLook: maybeNewLook)
        return true
    }

    /// The edits followed; the change token may move past them.
    private func finishEdits(_ identifiers: Set<String>, newLook: Set<String>, maybeNewLook: Set<String>) {
        editedIdentifiers.subtract(identifiers)
        newLookIdentifiers.subtract(newLook)
        maybeNewLookIdentifiers.subtract(maybeNewLook)
        // Edited again meanwhile: followed again.
        editedIdentifiers.formUnion(editedWhileFollowing)
        newLookIdentifiers.formUnion(newLookWhileFollowing)
        maybeNewLookIdentifiers.formUnion(maybeNewLookWhileFollowing)
        if editedIdentifiers.isEmpty { editsWaitingSince = nil }
        saveChangeTokenIfCaughtUp()
    }

    // MARK: Photos added to the chosen albums

    /// With albums as the scope, any change in Photos may have put an older
    /// photo into one of them. They are looked at again once Photos has been
    /// quiet for a while (at most five minutes), and at launch.
    private func noteAlbumsMayHaveChanged(whileOpen: Bool) {
        guard case .albums? = lastImportSelection else { return }
        if whileOpen { lastAlbumChange = Date.now }
        if albumsChangedSince == nil { albumsChangedSince = Date.now }
        guard albumCheckTask == nil else { return }
        albumCheckTask = Task { [weak self] in
            while true {
                guard let delay = self?.secondsUntilAlbumCheck() else {
                    self?.albumCheckTask = nil
                    return
                }
                if delay <= 0 { break }
                do {
                    try await Task.sleep(nanoseconds: UInt64(min(delay, 3_600) * 1_000_000_000))
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.albumsChangedSince = nil
            await self.checkAlbums()
            guard !Task.isCancelled else { return }
            self.albumCheckTask = nil
            // Photos changed again while the albums were read.
            if self.albumsChangedSince != nil { self.noteAlbumsMayHaveChanged(whileOpen: false) }
        }
    }

    /// Writes down the albums' members right after importing them by hand,
    /// so a quit before the next look loses nothing: the photos in the
    /// library (or removed from it) are the ones seen, and the rest joined
    /// during the import and are found by the next look. Albums still empty
    /// are written down as empty.
    private func rememberAlbumsAfterImport(_ albums: [String], empty: Bool = false) {
        guard let container else { return }
        let source = importer.source
        albumBaselineTask?.cancel()
        albumBaselineTask = Task { [weak self] in
            let candidates: [PhotosLibraryCandidate]
            if empty {
                candidates = []
            } else {
                guard let found = try? await source.importableAssets(in: .albums(albums)) else {
                    // Photos could not say: the next look writes them down.
                    guard !Task.isCancelled else { return }
                    self?.albumBaselineTask = nil
                    self?.noteAlbumsMayHaveChanged(whileOpen: false)
                    return
                }
                candidates = found
            }
            guard !Task.isCancelled else { return }
            let removed = PhotosRemovedInMoments.identifiers()
            let baseline = await Task.detached(priority: .utility) { () -> Set<String> in
                let members = Set(candidates.map(\.localIdentifier))
                guard !members.isEmpty else { return [] }
                let known = Set(PhotosLibraryStore.entries(in: container).map(\.localIdentifier))
                return members.filter { known.contains($0) || removed.contains($0) }
            }.value
            // Replaced by a newer import meanwhile: that one writes its own.
            guard let self, !Task.isCancelled else { return }
            PhotosAlbumMembers.remember(baseline, for: albums)
            self.albumBaselineTask = nil
            // Photos that joined during the import are looked for next.
            self.noteAlbumsMayHaveChanged(whileOpen: false)
        }
    }

    private func secondsUntilAlbumCheck() -> TimeInterval? {
        guard let start = automaticTiming.start(waitingSince: albumsChangedSince, lastChange: lastAlbumChange, lastInput: nil, launchedAt: launchedAt) else { return nil }
        let delay = start.timeIntervalSince(Date.now)
        // Not while an import runs: it may be reading the albums right now.
        return state == .importing ? max(delay, 5) : delay
    }

    /// Offers the photos that joined the chosen albums since the last look
    /// as new photos; they come in like any other (by themselves, or with a
    /// click when that is turned off). The remembered members only grow,
    /// and photos offered but not imported yet are left out of them, so they
    /// are found again after a relaunch.
    private func checkAlbums() async {
        defer { albumChecks += 1 }
        // The members an import is writing down come first.
        await albumBaselineTask?.value
        let source = importer.source
        guard let container, case .albums(let albums)? = lastImportSelection, source.authorizationStatus.canRead else { return }
        // An album Photos cannot find right now (still syncing, or gone)
        // would read as empty: look again another time.
        guard let available = try? await source.fetchAlbums(),
              Set(albums).isSubset(of: Set(available.map(\.localIdentifier))),
              let candidates = try? await source.importableAssets(in: .albums(albums)) else { return }
        guard !Task.isCancelled, case .albums(let current)? = lastImportSelection, current == albums else { return }
        guard state != .importing else {
            // An import started meanwhile: look once it is done.
            albumsChangedSince = albumsChangedSince ?? Date.now
            return
        }
        let removed = PhotosRemovedInMoments.identifiers()
        let waiting = Set(pendingNewAssetIdentifiers).union(inFlightIdentifiers).union(pendingScopeCheckIdentifiers)
        let offered = albumPhotosOffered
        // Off the main thread: an album can hold thousands of photos, and the
        // library is read when one of them is new.
        let added = await Task.detached(priority: .utility) { () -> [String] in
            let members = Set(candidates.map(\.localIdentifier))
            let notNew = removed.union(waiting).union(offered)
            guard let seen = PhotosAlbumMembers.seen(for: albums) else {
                // Albums chosen before Moments wrote down their members
                // (an import writes them): everything in them now counts as
                // seen.
                PhotosAlbumMembers.remember(members, for: albums)
                return []
            }
            // Most looks end here: no album gained a photo.
            let unseen = members.subtracting(seen).subtracting(notNew)
            var added: [String] = []
            if !unseen.isEmpty {
                let known = Set(PhotosLibraryStore.entries(in: container).map(\.localIdentifier))
                added = PhotosLibraryChanges.addedToAlbums(members: Array(unseen), seenBefore: [], known: known, removedInMoments: removed)
            }
            // Offered earlier and no longer waiting: imported, or Photos had
            // nothing to hand over. Either way seen.
            let remembered = seen.union(members.subtracting(added).subtracting(waiting))
            if remembered != seen { PhotosAlbumMembers.remember(remembered, for: albums) }
            return added
        }.value
        guard !Task.isCancelled, case .albums(let current)? = lastImportSelection, current == albums else { return }
        albumPhotosOffered.formUnion(added)
        queueInsertedIdentifiers(added)
    }

    private func hideAutomaticResultLater() {
        resultHideTask?.cancel()
        let seconds = automaticTiming.resultShownFor
        let run = importRun
        resultHideTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            } catch {
                return
            }
            // Only this import's result; a newer import's stays. Counting
            // photos meanwhile does not keep it.
            guard let self, run == self.importRun, self.isAutomaticImport, self.state != .importing else { return }
            self.showsResult = false
        }
    }

    /// Auto-dismisses the completed manual Photos import line after a short
    /// pause, matching folder imports (S3-3), while staying open under hover.
    private func hideStatusResultLater() {
        statusResultHideTask?.cancel()
        let wait = statusResultShownFor
        let run = statusResultRun
        statusResultHideTask = Task { [weak self] in
            do {
                try await Task.sleep(for: wait)
                while self?.statusResultIsHovered == true {
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                return
            }
            guard let self, run == self.statusResultRun, case .finished = self.statusResult else { return }
            self.statusResult = nil
            self.statusResultAttempt = nil
            self.joinedResult = []
            self.importedItemIDsResult = []
            if !self.isAutomaticImport { self.showsResult = false }
        }
    }

    /// The new assets an import of the last scope would bring in. Photos
    /// answers for every scope, so a new screenshot, which is never
    /// imported, does not show up as a new photo.
    private func insertedIdentifiers(in identifiers: [String]) async -> [String] {
        guard !identifiers.isEmpty, lastImportSelection != nil else { return [] }
        // Removed from Moments for good, or written into Apple Photos by
        // Moments for a partner-shared photo: never new own photos.
        let removed = PhotosRemovedInMoments.identifiers()
        let identifiers = identifiers.filter {
            !removed.contains($0) && !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(localIdentifier: $0)
        }
        guard !identifiers.isEmpty, let selection = lastImportSelection else { return [] }
        do {
            return try await importer.source.filterLocalIdentifiers(identifiers, in: selection)
        } catch {
            // Photos could not answer. Offer what the scope alone allows
            // rather than lose new photos; the import still leaves
            // screenshots out.
            switch selection {
            case .all:
                return identifiers
            case .identifiers(let selected):
                let selectedIdentifiers = Set(selected)
                return identifiers.filter(selectedIdentifiers.contains)
            case .albums(_), .dateRange(_, _):
                return []
            }
        }
    }

    public func cancel() {
        task?.cancel()
    }

    /// Runs the import that failed or was cancelled again, with the same
    /// selection.
    public func retry() {
        guard let attempt = statusResultAttempt ?? lastAttempt, !isRunning else { return }
        start(
            selection: attempt.selection,
            changeScope: attempt.changeScope,
            clearingPendingIdentifiers: attempt.clearing,
            resuming: resumingInterruptedImport
        )
    }

    /// Closes the status rows' line, and "Added N new photos" with it.
    /// Clears an interrupted scope checkpoint only when the dismissed banner
    /// belongs to that scope import (never when closing a `.finished` or
    /// `.identifiers` pending-change banner).
    public func dismissResult() {
        let clearsScopeCheckpoint: Bool = {
            guard let attempt = statusResultAttempt else { return false }
            return StoredPhotosImportScope(selection: attempt.selection) != nil
        }()
        resultHideTask?.cancel()
        statusResultHideTask?.cancel()
        statusResultIsHovered = false
        showsResult = false
        statusResult = nil
        statusResultAttempt = nil
        joinedResult = []
        importedItemIDsResult = []
        if clearsScopeCheckpoint {
            resumingInterruptedImport = false
            clearIncompleteImportSelection()
        }
    }

    /// Undo on the line: the photos the import put into chapters already in
    /// Moments go back to chapters of their own (`SameTripImport.undo`),
    /// queued after the chapter edits before it.
    func undoJoins() {
        guard let container else { return }
        let joined: [SameTripJoin.Joined] = joinedResult
        guard !joined.isEmpty else { return }
        joinedResult = []
        SameTripImport.undoLater(joined, container: container)
    }

    private func dismissAutomaticResult() {
        resultHideTask?.cancel()
        showsResult = false
    }

    public func dismissMissingNotice() {
        setDismissedMissingCount(missingAssetCount)
    }

    private func setDismissedMissingCount(_ count: Int) {
        dismissedMissingCount = count
        userDefaults.set(count, forKey: Self.dismissedMissingDefaultsKey)
    }

    public func dismissRelinked() {
        relinkedCount = 0
    }

    /// Rebinds synced own-zone `MediaItem`s (`photosLocalIdentifier == nil`,
    /// `photosCloudIdentifier != nil`) to this Mac's local Apple Photos assets
    /// whenever Photos access has already been granted. Safe to call at launch
    /// and after own-zone sync batches; never prompts for permission.
    @discardableResult
    public func rebindSyncedPhotosIfNeeded() async -> Int {
        guard let container else { return 0 }
        let source = importer.source
        guard source.authorizationStatus.canRead else { return 0 }
        let entries = await Task.detached(priority: .utility) {
            PhotosLibraryStore.syncedOwnCloudEntries(in: container)
        }.value
        guard !entries.isEmpty, !Task.isCancelled else { return 0 }
        let uniqueCloudIDs = Array(Set(entries.map(\.cloudIdentifier))).sorted()
        let mapping = await source.localIdentifiers(forCloudIdentifiers: uniqueCloudIDs)
        guard !mapping.isEmpty, !Task.isCancelled else { return 0 }
        var localByMediaID: [String: String] = [:]
        localByMediaID.reserveCapacity(entries.count)
        for entry in entries {
            if let localID = mapping[entry.cloudIdentifier], !localID.isEmpty {
                localByMediaID[entry.id] = localID
            }
        }
        guard !localByMediaID.isEmpty else { return 0 }
        let reboundIDs = await Task.detached(priority: .utility) {
            (try? PhotosLibraryStore.rebindSyncedPhotos(localByMediaID, in: container)) ?? []
        }.value
        guard !reboundIDs.isEmpty else { return 0 }
        relinkedCount += reboundIDs.count
        ThumbnailCache.shared.editions.bump(reboundIDs)
        return reboundIDs.count
    }

    /// At launch: what happened in Apple Photos while Moments was closed.
    /// Photos added since the last time everything was imported are offered
    /// again, deleted ones are marked, and a library from another Mac is
    /// pointed at this Mac's copies of its photos. Only once Photos access
    /// was given; this never asks for it. Runs off the main thread.
    public func catchUpAtLaunch() async {
        guard let container else { return }
        let source = importer.source
        guard source.authorizationStatus.canRead else {
            await refreshMissingCount()
            return
        }
        authorizationStatus = source.authorizationStatus
        // Even on a fresh Mac install with no prior local Photos import scope,
        // rebind synced own-zone items that carry `photosCloudIdentifier`.
        await rebindSyncedPhotosIfNeeded()
        PhotosPerceptualHashBackfillScheduler.shared.start(container: container, source: source)
        guard lastImportSelection != nil else {
            await refreshMissingCount()
            return
        }
        // The notice from last time shows while Photos is read; counted
        // again once the catch-up has marked what it found.
        Task { await self.refreshMissingCount() }
        authorizationStatus = source.authorizationStatus
        isCatchingUp = true
        defer {
            isCatchingUp = false
            // Photos added while Moments was closed come in by themselves.
            scheduleAutomaticImport()
        }
        registerChangeObservationIfNeeded()
        let entries = await Task.detached(priority: .utility) {
            PhotosLibraryStore.entries(in: container)
        }.value
        guard !Task.isCancelled else { return }

        var history: PhotosHistory?
        let savedToken = userDefaults.data(forKey: Self.changeTokenDefaultsKey)
        if let savedToken {
            history = try? await source.history(since: savedToken)
        }
        // Photos kept a token but cannot say what changed since (its history
        // expired, or the token is another Mac's): new photos are found by
        // comparing, or the ones added meanwhile would never be offered.
        let historyUnreadable = savedToken != nil && history == nil
        var canMoveToken = true
        let net = history.map { PhotosLibraryChanges.net($0.batches) }
        var compareAll = history == nil
        if let net {
            // A store restored from another Mac: its photos are unknown here.
            // Photos already marked or just deleted say nothing about that.
            let gone = Set(net.deleted)
            let sample = Self.sample(entries.filter { !$0.isMarkedMissing && !gone.contains($0.localIdentifier) })
            if !sample.isEmpty,
               let present = try? await source.presentLocalIdentifiers(sample.map(\.localIdentifier)),
               PhotosLibraryReconciliation.looksLikeAnotherMac(sampleCount: sample.count, unknownInSample: sample.count - present.count) {
                compareAll = true
            }
        }

        var known = Set(entries.map(\.localIdentifier))
        var deleted: [String] = []
        var inserted: [String] = []
        if compareAll {
            guard let present = try? await source.presentLocalIdentifiers(entries.map(\.localIdentifier)) else { return }
            let lookups = PhotosLibraryReconciliation.cloudIdentifiersToLookUp(entries, present: present)
            var mapping: [String: String] = [:]
            if !lookups.isEmpty { mapping = await source.localIdentifiers(forCloudIdentifiers: lookups) }
            let plan = PhotosLibraryReconciliation.plan(entries, present: present, localForCloud: mapping)
            // Photos Moments followed into Recently Deleted that Photos has
            // again come back; photos found missing are only marked.
            let restored = Array(present.intersection(PhotosDeletedWithPhotos.identifiers()))
            _ = await Task.detached(priority: .utility) {
                try? PhotosLibraryStore.apply(plan, in: container)
                _ = try? PhotosLibraryStore.followRestores(localIdentifiers: restored, in: container)
            }.value
            known.formUnion(plan.relinked.values)
            relinkedCount += plan.relinked.count
            if historyUnreadable, let selection = lastImportSelection {
                let caughtUpAt = (userDefaults.object(forKey: Self.changeTokenDateDefaultsKey) as? Date)
                    ?? entries.compactMap(\.captureDate).max()
                if let candidates = try? await source.importableAssets(in: selection) {
                    inserted = PhotosLibraryChanges.missedWhileHistoryWasUnreadable(
                        candidates,
                        known: known,
                        removedInMoments: PhotosRemovedInMoments.identifiers(),
                        caughtUpAt: caughtUpAt
                    ).filter {
                        !PartnerPhotosWriteGuard.shared.shouldSkipImportEcho(localIdentifier: $0)
                    }
                } else {
                    // Nothing could be compared: keep the old token, so the
                    // next launch looks again instead of skipping ahead.
                    canMoveToken = false
                    tokenHeldBack = true
                }
            }
        } else if let net {
            deleted = net.deleted
            inserted = await insertedIdentifiers(in: net.inserted)
            let follows = followsPhotosDeletions
            if follows, let history {
                // Edited while Moments was closed. Photos does not say what
                // changed: the look is checked for edited assets only.
                let edited = PhotosLibraryChanges.edited(history.batches)
                queueEdits(edited, maybeNewLook: edited, whileOpen: false)
            }
            let restored = Array(Set(net.inserted).intersection(PhotosDeletedWithPhotos.identifiers()))
            let added = net.inserted.filter { !restored.contains($0) }
            if !net.deleted.isEmpty || !restored.isEmpty || !added.isEmpty {
                let gone = net.deleted
                let trashes = follows && source.authorizationStatus == .authorized
                _ = await Task.detached(priority: .utility) {
                    Self.followPhotos(deleted: gone, restored: restored, foundAgain: added, trashing: trashes, in: container)
                }.value
            }
        }
        guard !Task.isCancelled else { return }
        pendingNewAssetIdentifiers = PhotosLibraryChanges.pending(
            waiting: pendingNewAssetIdentifiers,
            inserted: inserted,
            deleted: deleted,
            alreadyImported: known
        )
        await refreshMissingCount()
        if pendingNewAssetIdentifiers.isEmpty, pendingScopeCheckIdentifiers.isEmpty, scopeChecksRunning == 0, followsWaiting == 0, editedIdentifiers.isEmpty, canMoveToken {
            // Everything up to now is in the library: next time, look from here.
            if let token = history?.token ?? source.currentChangeToken() {
                saveChangeToken(token)
            }
        }
        noteAlbumsMayHaveChanged(whileOpen: false)
    }

    /// What `followPhotos` did.
    struct FollowResult: Sendable {
        /// A mark may have changed: the missing count is redone.
        var marksChanged: Bool
        /// Marked photos found again, which are not new photos.
        var foundAgain: Set<String>
    }

    /// What Moments does when photos were deleted or restored in Apple
    /// Photos: follows the deletions into Recently Deleted, or (turned off,
    /// or with access to only some photos, where a photo taken out of the
    /// selection looks deleted) only marks them. Photos restored there
    /// always come back, and photos Photos has again that were only marked
    /// (restored there, or back in a limited selection) lose the mark.
    @discardableResult
    nonisolated private static func followPhotos(deleted: [String], restored: [String], foundAgain: [String], trashing: Bool, in container: ModelContainer) -> FollowResult {
        if !deleted.isEmpty {
            if trashing {
                _ = try? PhotosLibraryStore.followDeletions(localIdentifiers: deleted, in: container)
            } else {
                _ = try? PhotosLibraryStore.markMissing(localIdentifiers: deleted, in: container)
            }
        }
        if !restored.isEmpty {
            _ = try? PhotosLibraryStore.followRestores(localIdentifiers: restored, in: container)
        }
        // Restored ones too: one Moments could not bring back keeps no mark.
        let cleared = (try? PhotosLibraryStore.clearMissing(localIdentifiers: restored + foundAgain, in: container)) ?? []
        return FollowResult(marksChanged: !deleted.isEmpty || !restored.isEmpty || !cleared.isEmpty, foundAgain: cleared)
    }

    /// The change token marks the point up to which every new photo is in
    /// the library, so it moves only when nothing is waiting. Asset
    /// identifiers are never written to user defaults.
    private func saveChangeTokenIfCaughtUp() {
        // The launch catch-up saves the token itself once it has queued
        // what it found.
        guard !isCatchingUp, !tokenHeldBack, followsWaiting == 0, pendingNewAssetIdentifiers.isEmpty, pendingScopeCheckIdentifiers.isEmpty, scopeChecksRunning == 0, editedIdentifiers.isEmpty,
              let token = importer.source.currentChangeToken() else { return }
        saveChangeToken(token)
    }

    /// The token, and when Moments caught up to it: if Photos later cannot
    /// read its history from the token, photos taken since then are compared.
    private func saveChangeToken(_ token: Data) {
        userDefaults.set(token, forKey: Self.changeTokenDefaultsKey)
        userDefaults.set(Date.now, forKey: Self.changeTokenDateDefaultsKey)
    }

    /// Counts the photos no longer in Apple Photos off the main thread:
    /// with 50,000 photos the count took tens of milliseconds on it, right
    /// as an import ended. Only the newest count is kept. It reads the
    /// saved store in a context of its own, so whatever marks photos as
    /// missing or found again saves before asking for a count.
    private func refreshMissingCount() async {
        guard let container else { return }
        missingCountRun += 1
        let run = missingCountRun
        let count = await Task.detached(priority: .utility) {
            PhotosLibraryStore.missingCount(in: ModelContext(container))
        }.value
        guard run == missingCountRun else { return }
        missingAssetCount = count
        // Photos found again or removed: a later deletion shows the note again.
        if dismissedMissingCount > missingAssetCount { setDismissedMissingCount(missingAssetCount) }
    }

    /// Up to 50 items spread over the library, the same ones each launch.
    private static func sample(_ entries: [PhotosLibraryReconciliation.Entry]) -> [PhotosLibraryReconciliation.Entry] {
        let sorted = entries.sorted { $0.id < $1.id }
        let step = max(1, sorted.count / 50)
        return stride(from: 0, to: sorted.count, by: step).prefix(50).map { sorted[$0] }
    }

    /// Apple Photos was removed as a source: stop offering its new photos
    /// until someone imports from it again.
    public func forgetImportScope() {
        lastImportSelection = nil
        userDefaults.removeObject(forKey: Self.lastImportScopeDefaultsKey)
        clearIncompleteImportSelection()
        resumingInterruptedImport = false
        changeTask?.cancel()
        changeTask = nil
        scopeCheckBatchStartedAt = nil
        automaticTask?.cancel()
        automaticTask = nil
        waitingSince = nil
        editTask?.cancel()
        editTask = nil
        editedIdentifiers = []
        newLookIdentifiers = []
        maybeNewLookIdentifiers = []
        editsWaitingSince = nil
        albumCheckTask?.cancel()
        albumCheckTask = nil
        albumsChangedSince = nil
        albumBaselineTask?.cancel()
        albumBaselineTask = nil
        albumPhotosOffered = []
        pendingScopeCheckIdentifiers.removeAll()
        pendingNewAssetIdentifiers = []
        pendingDeletedAssetCount = 0
        tokenHeldBack = false
        userDefaults.removeObject(forKey: Self.changeTokenDefaultsKey)
        userDefaults.removeObject(forKey: Self.changeTokenDateDefaultsKey)
    }

    private static let lastImportScopeDefaultsKey = "Moments.photosImport.lastScope"
    private static let incompleteScopeDefaultsKey = "Moments.photosImport.incompleteScope"
    private static let changeTokenDefaultsKey = "Moments.photosImport.changeToken"
    private static let changeTokenDateDefaultsKey = "Moments.photosImport.changeTokenSavedAt"
    private static let dismissedMissingDefaultsKey = "Moments.photosImport.dismissedMissingCount"
    static let automaticDefaultsKey = "Moments.photosImport.addsNewPhotosAutomatically"

    private func persistLastImportSelection(_ selection: PhotosImportSelection?) {
        guard let selection,
              let stored = StoredPhotosImportScope(selection: selection),
              let data = try? JSONEncoder().encode(stored) else { return }
        userDefaults.set(data, forKey: Self.lastImportScopeDefaultsKey)
    }

    private func persistIncompleteImportSelection(_ selection: PhotosImportSelection) {
        guard let stored = StoredPhotosImportScope(selection: selection),
              let data = try? JSONEncoder().encode(stored) else { return }
        userDefaults.set(data, forKey: Self.incompleteScopeDefaultsKey)
    }

    private func clearIncompleteImportSelection() {
        userDefaults.removeObject(forKey: Self.incompleteScopeDefaultsKey)
    }

    private func queueInsertedIdentifiers(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        pendingScopeCheckIdentifiers.formUnion(identifiers)
        // Each new photo restarts the short wait, but only for a few
        // seconds: a steady stream (iCloud bringing photos one by one) is
        // still looked at, so the longest wait for an import holds.
        if changeTask != nil, let started = scopeCheckBatchStartedAt, Date.now.timeIntervalSince(started) > 3 { return }
        if changeTask == nil { scopeCheckBatchStartedAt = Date.now }
        changeTask?.cancel()
        changeTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let candidates = Array(self.pendingScopeCheckIdentifiers).sorted()
            self.pendingScopeCheckIdentifiers.removeAll()
            self.deletedDuringScopeCheck.removeAll()
            // The debounce task owns this batch once it has taken the identifiers.
            // A later change starts its own debounce task while this scope check
            // finishes, so cancellation cannot discard the taken identifiers.
            self.changeTask = nil
            self.scopeCheckBatchStartedAt = nil
            // Assets deleted while the scope check ran must not come back as new.
            self.scopeChecksRunning += 1
            let scoped = await self.insertedIdentifiers(in: candidates)
                .filter { !self.deletedDuringScopeCheck.contains($0) }
            self.scopeChecksRunning -= 1
            self.pendingNewAssetIdentifiers = Array(Set(self.pendingNewAssetIdentifiers + scoped)).sorted()
            // iCloud brings photos one by one: the automatic import waits
            // until no photo it would add has arrived for a while. Edits and
            // screenshots do not count.
            if !scoped.isEmpty { self.lastPhotosChange = Date.now }
            self.scheduleAutomaticImport()
        }
    }
}

/// A compact permission and count surface that can be embedded in the library
/// import sheet. It intentionally keeps selection state in the controller.
public struct PhotosImportStatusView: View {
    @Bindable private var controller: PhotosImportController
    let selection: PhotosImportSelection
    let includesScreenshots: Bool

    public init(
        controller: PhotosImportController,
        selection: PhotosImportSelection,
        includesScreenshots: Bool? = nil
    ) {
        self.controller = controller
        self.selection = selection
        self.includesScreenshots = includesScreenshots ?? ScreenshotImportChoice.includesScreenshots()
    }

    private var hasEmptyAlbumSelection: Bool {
        if case .albums(let ids) = selection { return ids.isEmpty }
        return false
    }

    /// "52,418 photos or videos selected (1,206 more are screenshots)":
    /// the screenshots the import leaves out unless the box is ticked.
    static func countText(_ preview: PhotosImportPreview) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(String(localized: "\(preview.count) photos or videos selected"))
            if preview.screenshotCount > 0 {
                Text(String(localized: "(\(preview.screenshotCount) more are screenshots)"))
                    .foregroundStyle(Paper.muted)
            }
        }
        .monospacedDigit()
    }

    private static func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") else { return }
        NSWorkspace.shared.open(url)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                switch controller.authorizationStatus {
                case .denied, .restricted:
                    Label("Apple Photos access is unavailable", systemImage: "lock.slash")
                        .foregroundStyle(Paper.muted)
                case .limited:
                    VStack(alignment: .leading, spacing: 4) {
                        statusSummary
                        Label("Apple Photos access is limited", systemImage: "photo.on.rectangle.angled")
                            .foregroundStyle(Paper.muted)
                    }
                default:
                    statusSummary
                }
                Spacer(minLength: 8)
                switch controller.authorizationStatus {
                case .denied, .restricted:
                    Button("Open System Settings") { Self.openPrivacySettings() }
                case .limited:
                    Button(String(localized: "Change Access…", table: "PhotosLocalizable")) {
                        Self.openPrivacySettings()
                    }
                    .accessibilityIdentifier("photosImport.changeAccess")
                default:
                    EmptyView()
                }
            }
            if controller.state == .importing {
                HStack(spacing: 10) {
                    if let fraction = controller.progress.fraction {
                        ProgressView(value: fraction)
                    } else {
                        WaitingLine()
                    }
                    Button("Cancel") { controller.cancel() }
                }
            } else if case .failed(let message) = controller.state {
                // Why counting or importing failed. A failed import also
                // stays in the window's status bar, with Try Again.
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    PaperStatus(.problem, message)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("photosImport.sheet.failure")
                    if controller.authorizationStatus.canRead, !hasEmptyAlbumSelection {
                        Spacer(minLength: 8)
                        Button("Try Again") { controller.preview(selection: selection) }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("photosImport.sheet.retry")
                    }
                }
            }
        }
        .task {
            if controller.authorizationStatus == .notDetermined { await controller.requestAccess() }
        }
    }

    @ViewBuilder
    private var statusSummary: some View {
        if let preview = controller.preview(for: selection, includesScreenshots: includesScreenshots) {
            Self.countText(preview)
        } else if controller.state == .previewing {
            WaitingLine(text: String(localized: "Counting photos…", table: "PhotosLocalizable"))
        } else {
            Label("Apple Photos", systemImage: "photo.on.rectangle")
        }
    }
}

public struct PhotosImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var controller: PhotosImportController
    @State private var mode = "all"
    @State private var selectedAlbums = Set<String>()
    @State private var startDate = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
    @State private var endDate = Date.now
    @State private var includesScreenshots = ScreenshotImportChoice.includesScreenshots()

    public init(controller: PhotosImportController) {
        self.controller = controller
    }

    private var selection: PhotosImportSelection {
        switch mode {
        case "albums": return .albums(Array(selectedAlbums).sorted())
        case "date": return .dateRange(start: startDate, end: max(startDate, endDate))
        default: return .all
        }
    }

    private var hasEmptyAlbumSelection: Bool {
        mode == "albums" && selectedAlbums.isEmpty
    }

    private var canStartImport: Bool {
        controller.authorizationStatus.canRead
            && controller.state != .importing
            && !hasEmptyAlbumSelection
            && controller.preview(for: selection, includesScreenshots: includesScreenshots) != nil
    }

    struct AutoCountKey: Equatable {
        let status: PhotosAuthorizationStatus
        let selection: PhotosImportSelection
        let includesScreenshots: Bool
        let isImporting: Bool
    }

    private var autoCountKey: AutoCountKey {
        AutoCountKey(
            status: controller.authorizationStatus,
            selection: selection,
            includesScreenshots: includesScreenshots,
            isImporting: controller.state == .importing
        )
    }

    /// Writes `UserDefaults` synchronously with the state update so `canStartImport`
    /// and `.task(id: autoCountKey)` never observe stale screenshot settings.
    private var screenshotChoiceBinding: Binding<Bool> {
        Binding(
            get: { includesScreenshots },
            set: { newValue in
                ScreenshotImportChoice.set(newValue)
                includesScreenshots = newValue
            }
        )
    }

    public var body: some View {
        PaperSheet(String(localized: "Import from Apple Photos")) {
            VStack(alignment: .leading, spacing: 16) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 14) {
                    GridRow {
                        PaperFormLabel(String(localized: "Selection"))
                        Picker("Selection", selection: $mode) {
                            Text("All photos").tag("all")
                            Text("Albums").tag("albums")
                            Text("Date range").tag("date")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    if mode == "albums" {
                        GridRow(alignment: .top) {
                            PaperFormLabel(String(localized: "Albums"))
                            if controller.albums.isEmpty {
                                Text("No albums are available with the current Photos access.")
                                    .foregroundStyle(Paper.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                List(controller.albums, selection: $selectedAlbums) { album in
                                    Text(album.title).tag(album.localIdentifier)
                                }
                                .scrollContentBackground(.hidden)
                                .paperWell(padding: 2)
                                .frame(minHeight: 130)
                            }
                        }
                    } else if mode == "date" {
                        GridRow {
                            PaperFormLabel(String(localized: "From"))
                            DatePicker("From", selection: $startDate, displayedComponents: [.date])
                                .labelsHidden()
                                .fixedSize()
                                .onChange(of: startDate) { _, newStart in
                                    if endDate < newStart { endDate = newStart }
                                }
                        }
                        GridRow {
                            PaperFormLabel(String(localized: "To"))
                            DatePicker("To", selection: $endDate, in: startDate..., displayedComponents: [.date])
                                .labelsHidden()
                                .fixedSize()
                        }
                    }
                }
                PhotosImportStatusView(
                    controller: controller,
                    selection: selection,
                    includesScreenshots: includesScreenshots
                )
                    .paperWell(padding: 12)
                // Remembered, and followed by the automatic adding below.
                ScreenshotChoiceToggle(includes: screenshotChoiceBinding)
                Toggle("Add new photos automatically from now on", isOn: $controller.addsNewPhotosAutomatically)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("photosImport.automatic")
                if !controller.pendingNewAssetIdentifiers.isEmpty, !controller.addsNewPhotosByItself {
                    HStack(alignment: .firstTextBaseline) {
                        Text(String(localized: "\(controller.pendingNewAssetIdentifiers.count) new photos in Apple Photos"))
                            .foregroundStyle(Paper.muted)
                        Spacer(minLength: 8)
                        Button("Import new photos") {
                            controller.importPendingChanges()
                            dismiss()
                        }
                        .disabled(controller.state == .importing)
                    }
                }
            }
        } footer: {
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Import") {
                controller.start(selection: selection)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(!canStartImport)
            .accessibilityIdentifier("photosImport.start")
        }
        .frame(width: 520)
        .frame(minHeight: 340)
        .task {
            // Given or taken away in System Settings since the last look.
            controller.refreshAccess()
            if controller.authorizationStatus == .notDetermined { await controller.requestAccess() }
            controller.loadAlbums()
        }
        .task(id: autoCountKey) {
            if hasEmptyAlbumSelection {
                controller.cancelPreview()
                return
            }
            guard controller.authorizationStatus.canRead,
                  controller.state != .importing,
                  controller.preview(for: selection, includesScreenshots: includesScreenshots) == nil else { return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled,
                  controller.authorizationStatus.canRead,
                  controller.state != .importing,
                  !hasEmptyAlbumSelection,
                  controller.preview(for: selection, includesScreenshots: includesScreenshots) == nil else { return }
            controller.preview(selection: selection)
        }
        // Back from System Settings with access given: no need to reopen.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshAccess()
        }
    }
}

extension Notification.Name {
    static let momentsShowPhotosImport = Notification.Name("Moments.ShowPhotosImport")
}
