import AppKit
import AVFoundation
import Foundation
import MomentsCore
import Observation
import SwiftData
import UserNotifications

/// Makes chapter films through the relay: packs a chapter, starts a run,
/// follows it while Moments is open (answering a run's request for one
/// clearer photo), and collects what comes back into this Mac's film folder.
///
/// One film goes: characters (once, for every film) → the script → the two
/// people read and edit it → drawing → the film. Each arrow is a separate
/// run on the relay; nothing is drawn until someone says "Draw it like this".
@MainActor
@Observable
final class FilmDirector {
    static let shared = FilmDirector(studio: .shared, folder: FilmDirector.defaultFolder(), pollInterval: FilmDirector.defaultPollInterval())

    let studio: FilmStudio
    let folder: FilmFolder
    let cloudMediaStore: OnDemandCloudMediaStore
    /// What this Mac remembers about each chapter's film, by chapter id.
    private(set) var records: [String: FilmChapterRecord] = [:]
    /// The relay's latest word on each chapter's run, by chapter id.
    private(set) var jobs: [String: FilmJob] = [:]
    private(set) var characters: FilmCharacterRecord
    private(set) var characterJob: FilmJob?
    /// Chapters being packed and uploaded now.
    private(set) var packing: Set<String> = []
    /// Live photo-preparation progress (`completed / total`) while packing, by chapter id (or `charactersID`).
    private(set) var packProgress: [String: FilmPackager.PackProgress] = [:]
    /// A line for the person when starting or following a run went wrong, by chapter id.
    private(set) var problems: [String: String] = [:]
    /// Goes up whenever a script, film or character card lands, so views
    /// that show files read them again.
    private(set) var revision = 0

    private let pollInterval: Duration
    /// In-flight packing/upload tasks so the user can cancel mid-preparation.
    private var packingTasks: [String: Task<(FilmJob, FilmPackage.Plan)?, Never>] = [:]
    /// What each run was packed from, by job id, so a request for a clearer
    /// photo can be answered while Moments stays open. Never written to disk.
    private var packed: [String: (prepared: FilmPackager.Prepared, plan: FilmPackage.Plan)] = [:]
    /// The script bytes sent with each in-flight draw/revise job, so collecting
    /// the finished film persists the exact script alongside that version.
    private var runningScripts: [String: Data] = [:]
    private var sweepTask: Task<Void, Never>?
    private var sweepRequested = false
    private var filmMembershipObserver: NSObjectProtocol?
    private var filmAuthorizations: [String: OnDemandCloudMediaStore.FilmAuthorization] = [:]
    private var checking: [String: UUID] = [:]
    private var answered: Set<String> = []
    private var following: Task<Void, Never>?
    /// Films the partner asked for that wait for the owner's yes, by chapter
    /// id (the owner's Mac only).
    private(set) var asks: [String: FilmJob] = [:]
    private var watching: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?
    private var cloudSharingObserver: NSObjectProtocol?
    private var cloudPartnerInviteObserver: NSObjectProtocol?
    private var consecutiveIdleChecks = 0

    static let charactersID = "characters"

    /// True while the background job-polling loop is running.
    var isFollowingJobs: Bool { following != nil }
    /// True while the background partner-polling loop is running.
    var isWatchingPartner: Bool { watching != nil }

    init(
        studio: FilmStudio,
        folder: FilmFolder,
        pollInterval: Duration = .seconds(15),
        cloudMediaStore: OnDemandCloudMediaStore = .shared
    ) {
        self.studio = studio
        self.folder = folder
        self.pollInterval = pollInterval
        self.cloudMediaStore = cloudMediaStore
        FilmStyle.folder = folder
        self.characters = folder.characters
        for record in folder.records() { records[record.chapterID] = record }
        studio.onConnectionChanged = { [weak self] link in
            guard let self else { return }
            if link == nil {
                self.handleDisconnect()
            } else {
                self.follow()
                self.watchPartner()
            }
        }
    }

    /// Resumes in-progress film and character runs at app launch, cleans up
    /// stale temporary export/invite files, removes orphaned chapter film
    /// folders, and installs foreground partner checks when linked.
    func resumeAtLaunch(container: ModelContainer) {
        FilmVideoSaver.cleanUpStaleTemporaryCopies()
        FilmStudio.cleanUpStaleInviteFiles()
        pruneOrphanedChapters(container: container)
        installForegroundObserverIfNeeded()
        installCloudPartnerPairingObserversIfNeeded()
        follow()
        watchPartner()
        Task { @MainActor [weak self] in
            await self?.scheduleUnsyncedFilmUploads()
        }
        Task { @MainActor [weak self] in
            await self?.studio.syncPartnerPairingIfNeeded()
        }
    }

    #if DEBUG
    /// Uploads any locally rendered Chapter Film `.mp4` files that have not yet
    /// been persisted to iCloud (`moments-own-previews` and, when shared,
    /// `moments-shared`). Safe to call repeatedly; skips already-uploaded items.
    @discardableResult
    func syncUnsyncedFilmsToCloud(isChapterShared: @escaping @Sendable (String) -> Bool) async -> Int {
        await cloudMediaStore.uploadUnsyncedFilms(in: folder) { isChapterShared($0) ? .shared : .own }
    }

    #endif

    /// Resolves a chapter's film `.mp4` on demand: returns the local copy when
    /// already present on this Mac, otherwise fetches it from iCloud into the
    /// `MediaCacheBudget`-governed on-demand cache.
    func fetchFilmOnDemand(
        chapterID: String,
        version: String? = nil,
        preferSharedZone: Bool = false
    ) async -> URL? {
        guard let versionID = version ?? records[chapterID]?.shownVersion?.id else { return nil }
        let localURL = folder.filmURL(chapterID, version: versionID)
        return await cloudMediaStore.fetchFilmOnDemand(
            chapterID: chapterID,
            version: versionID,
            localFilmURL: localURL,
            preferSharedZone: preferSharedZone
        )
    }

    /// Membership and the two backends can arrive separately. Coalesce events
    /// during a sweep into another pass, including backend replacement mid-save.
    func scheduleUnsyncedFilmUploads() async {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess && cloudMediaStore === OnDemandCloudMediaStore.shared { return }
        #endif
        if filmMembershipObserver == nil {
            filmMembershipObserver = NotificationCenter.default.addObserver(
                forName: .momentsFilmMembershipChanged, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.scheduleUnsyncedFilmUploads() }
            }
        }
        sweepRequested = true
        if let sweepTask { return await sweepTask.value }
        let task = Task { @MainActor in
            defer { sweepTask = nil }
            while sweepRequested {
                sweepRequested = false
                let own = await cloudMediaStore.isOwnBackendConfigured
                let shared = await cloudMediaStore.isSharedBackendConfigured
                guard own || shared, let authorization = SharingController.filmAuthorization() else { continue }
                // Bind restored versions once per launch, after account discovery.
                let retained = Set(records.values.flatMap { $0.versions.map(\.id) + [$0.jobID].compactMap { $0 } })
                filmAuthorizations = filmAuthorizations.filter { retained.contains($0.key) }
                for id in retained where filmAuthorizations[id] == nil { filmAuthorizations[id] = authorization }
                _ = await cloudMediaStore.uploadUnsyncedFilms(in: folder, versions: filmAuthorizations,
                                                              authorization: authorization)
            }
        }
        sweepTask = task
        await task.value
    }

    /// Removes film folders on disk whose chapter was permanently deleted,
    /// keeping dynamic long-stay chapters (`stay.*`) and any chapter with an
    /// active run.
    @discardableResult
    func pruneOrphanedChapters(container: ModelContainer) -> [String] {
        let context = ModelContext(container)
        var tripDescriptor = FetchDescriptor<Trip>()
        tripDescriptor.propertiesToFetch = [\.id]
        var groupDescriptor = FetchDescriptor<UserGroup>()
        groupDescriptor.propertiesToFetch = [\.id]
        guard let trips = try? context.fetch(tripDescriptor),
              let groups = try? context.fetch(groupDescriptor) else {
            return []
        }
        var validIDs = Set(trips.map(\.id))
        validIDs.formUnion(groups.map(\.id))
        validIDs.formUnion(packing)
        let removed = folder.pruneOrphanedChapters(keeping: validIDs)
        for chapterID in removed {
            records.removeValue(forKey: chapterID)
            jobs.removeValue(forKey: chapterID)
            asks.removeValue(forKey: chapterID)
            problems.removeValue(forKey: chapterID)
        }
        if !removed.isEmpty { revision += 1 }
        return removed
    }

    /// Stops all polling and clears active in-flight state when this Mac
    /// disconnects from the relay. Already-collected film versions remain on disk.
    func handleDisconnect() {
        following?.cancel()
        following = nil
        watching?.cancel()
        watching = nil
        consecutiveIdleChecks = 0
        jobs = [:]
        characterJob = nil
        asks = [:]
        for task in packingTasks.values { task.cancel() }
        packingTasks = [:]
        packProgress = [:]
        packing = []
        problems = [:]
        packed = [:]
        runningScripts = [:]
        checking = [:]
        answered = []
        if characters.jobID != nil {
            var updated = characters
            updated.jobID = nil
            characters = updated
            try? folder.save(updated)
        }
        for var record in records.values where record.jobID != nil {
            record.jobID = nil
            record.jobKind = nil
            keep(record)
        }
    }

    private func isBusy(chapterID: String) -> Bool {
        packing.contains(chapterID) || records[chapterID]?.jobID != nil
    }

    private var isOwner: Bool { studio.link?.isOwner ?? true }

    // MARK: What the chapter page shows

    func stage(for chapterID: String) -> FilmStage? {
        guard let record = records[chapterID] else { return nil }
        let drawsFilm: Bool = record.jobKind == .draw || record.jobKind == .revise
        if let job = jobs[chapterID], job.id == record.jobID { return FilmStage.of(job, isOwner: isOwner) }
        if record.jobID != nil || packing.contains(chapterID) {
            if record.jobKind == .sample { return .sampling }
            return drawsFilm ? .drawing(nil) : .preparing
        }
        if let failed = record.failed { return .failed(retry: failed) }
        if record.sampleReady { return .sampleReady }
        if record.scriptReady { return .review }
        return nil
    }

    /// The characters' run, while one runs.
    var characterStage: FilmStage? {
        if packing.contains(Self.charactersID) { return .preparing }
        guard characters.jobID != nil else { return nil }
        guard let characterJob else { return .preparing }
        return FilmStage.of(characterJob, isOwner: isOwner)
    }

    /// The film a chapter plays: the version picked, else the newest.
    func latestFilm(_ chapterID: String) -> (version: FilmChapterRecord.Version, film: URL, poster: URL)? {
        guard let version = records[chapterID]?.shownVersion else { return nil }
        return (version, folder.filmURL(chapterID, version: version.id), folder.posterURL(chapterID, version: version.id))
    }

    var newCharacterPoster: URL { folder.newCharactersFolder.appendingPathComponent("poster.jpg") }
    var approvedCharacterPoster: URL { folder.charactersFolder.appendingPathComponent("poster.jpg") }

    /// The relay's current pause reason when it affects an active run on this
    /// chapter (owner only, matching Settings › Chapter Films).
    func pauseForBanner(chapterID: String) -> FilmRelayStatus.Pause? {
        guard studio.link?.isOwner == true,
              let pause = studio.status?.pause,
              !packing.contains(chapterID),
              records[chapterID]?.jobID != nil else {
            return nil
        }
        return pause
    }

    /// Cancels an in-flight local photo packaging / upload task cleanly.
    func cancelPacking(for key: String) {
        packingTasks.removeValue(forKey: key)?.cancel()
        packProgress.removeValue(forKey: key)
        packing.remove(key)
    }

    /// Escapes a stuck remote job on a chapter without deleting previously
    /// completed versions. Best-effort cancels our own job on the relay.
    func stopWaiting(for chapterID: String) async {
        if packing.contains(chapterID) {
            cancelPacking(for: chapterID)
            return
        }
        guard var record = records[chapterID], let jobID = record.jobID else { return }
        let wasByPartner = record.byPartner
        record.jobID = nil
        record.jobKind = nil
        record.byPartner = false
        keep(record)
        jobs[chapterID] = nil
        packed[jobID] = nil
        runningScripts[jobID] = nil
        problems[chapterID] = nil
        Self.markCollected(jobID)
        if !hasRunningJobs {
            following?.cancel()
            following = nil
        }
        if !wasByPartner, let client = studio.client() {
            try? await client.deleteJob(jobID)
        }
    }

    /// Escapes a stuck remote character-card generation job cleanly.
    func stopWaitingForCharacters() async {
        if packing.contains(Self.charactersID) {
            cancelPacking(for: Self.charactersID)
            return
        }
        guard let jobID = characters.jobID else { return }
        checking[jobID] = nil
        var updated = characters
        updated.jobID = nil
        characters = updated
        try? folder.save(updated)
        characterJob = nil
        packed[jobID] = nil
        problems[Self.charactersID] = nil
        if !hasRunningJobs {
            following?.cancel()
            following = nil
        }
        if let client = studio.client() {
            try? await client.deleteJob(jobID)
        }
    }

    /// Clears a transient inline problem banner for a chapter or characters.
    func clearProblem(for key: String) {
        problems.removeValue(forKey: key)
    }

    /// Starts a fresh character-card redraw from Settings using the library's
    /// best reference chapter, without requiring unlinking or opening a chapter.
    func redrawCharacters(wish: String?, container: ModelContainer) async {
        guard !packing.contains(Self.charactersID), characters.jobID == nil else { return }
        let relations = PeopleRelationStore.relations()
        let reference: (trip: TimelineTrip, title: String)?
        do {
            reference = try await Task.detached(priority: .userInitiated) {
                try FilmPackager.referenceTrip(container: container, relations: relations)
            }.value
        } catch {
            MomentsLog.error(.trips, "film.characters-reference", error: error)
            problems[Self.charactersID] = String(localized: "Moments couldn't find photos to redraw your characters.")
            return
        }
        guard let reference else {
            problems[Self.charactersID] = String(localized: "Add some photos first so AI can draw your characters.")
            return
        }
        let trimmed = (wish ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let note: String?
        if trimmed.isEmpty {
            note = characters.note
        } else {
            note = (characters.note.map { $0 + "\n" } ?? "") + "Change: " + trimmed
        }
        await drawCharacters(from: reference.trip, title: reference.title, note: note, container: container)
    }

    // MARK: Starting runs

    /// Draws the characters once, from this chapter's photos. `note` holds
    /// what each person asked for, one line each.
    func drawCharacters(from trip: TimelineTrip, title: String, note: String?, model: String? = nil, container: ModelContainer) async {
        guard !packing.contains(Self.charactersID), characters.jobID == nil else { return }
        var record = characters
        record.note = note
        let chosenModel = model ?? studio.effectiveModelID
        guard let job = await startRun(kind: .character, key: Self.charactersID, trip: trip, title: title, style: nil,
                                       note: note, model: chosenModel, extra: [:], container: container)?.0 else { return }
        record.jobID = job.id
        record.waitingForYes = false
        characters = record
        try? folder.save(record)
        characterJob = job
        follow()
    }

    /// "That's it": every film from now on uses this card.
    func approveCharacters() {
        do {
            try folder.approveNewCharacters()
        } catch {
            MomentsLog.error(.trips, "film.keep-characters", error: error)
        }
        characters = folder.characters
        revision += 1
    }

    /// Writes the script for a chapter. The film keeps the style it is started with.
    func start(_ trip: TimelineTrip, title: String, style: String, note: String?, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id),
              let resolvedTitle = FilmPackager.realTitleForSharing(chapterID: trip.id, container: container) else { return }
        let sharingTitle = Self.nonEmptyTitle(resolvedTitle)
        var record = records[trip.id] ?? FilmChapterRecord(chapterID: trip.id, title: sharingTitle, style: style)
        let chosenModel = model ?? studio.effectiveModelID
        record.title = sharingTitle
        record.style = style
        record.note = note
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel)
        await run(.script, record: record, trip: trip, extra: characterFiles(), model: chosenModel, container: container)
    }

    /// "Rewrite it": a new script from the one being read and the person's sentence.
    func rewrite(_ trip: TimelineTrip, wish: String, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id), var record = records[trip.id] else { return }
        var extra = characterFiles()
        if let script = folder.script(trip.id), let data = try? script.data() { extra["script.json"] = data }
        let chosenModel = model ?? record.model ?? studio.effectiveModelID
        record.note = wish
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel) ?? record.modelLabel
        await run(.script, record: record, trip: trip, extra: extra, model: chosenModel, container: container)
    }

    /// Keeps the people's edits to the script being read.
    func save(_ script: FilmScript, for chapterID: String) {
        do {
            try folder.saveScript(script, for: chapterID)
        } catch {
            MomentsLog.error(.trips, "film.keep-script", error: error)
        }
    }

    /// "Draw it like this": draws exactly the script as edited.
    func draw(_ trip: TimelineTrip, script explicitScript: FilmScript? = nil, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id), var record = records[trip.id] else { return }
        let selectedScript: FilmScript? = explicitScript
            ?? (record.scriptReady ? folder.script(trip.id) : folder.script(trip.id, version: record.shownVersion?.id))
        guard let script = selectedScript, let data = try? script.data() else { return }
        let chosenModel = model ?? record.model ?? studio.effectiveModelID
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel) ?? record.modelLabel
        var extra = characterFiles()
        extra["script.json"] = data
        await run(.draw, record: record, trip: trip, extra: extra, model: chosenModel, container: container)
    }

    /// "Draw a sample first": a self-described style, from the people's
    /// words. A second try starts from the style the first one wrote.
    func sample(_ trip: TimelineTrip, title: String, words: String, note: String?, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id),
              let resolvedTitle = FilmPackager.realTitleForSharing(chapterID: trip.id, container: container) else { return }
        let sharingTitle = Self.nonEmptyTitle(resolvedTitle)
        var record = records[trip.id] ?? FilmChapterRecord(chapterID: trip.id, title: sharingTitle, style: FilmCustomStyle.relayID)
        let chosenModel = model ?? studio.effectiveModelID
        record.title = sharingTitle
        record.style = FilmCustomStyle.relayID
        record.note = note
        record.sampleWords = words
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel)
        var extra = characterFiles()
        if let earlier = folder.sampleScript(trip.id) { extra["style.js"] = earlier }
        await run(.sample, record: record, trip: trip, extra: extra, note: words, model: chosenModel, container: container)
    }

    /// "That's it, make the whole film": the sample's style becomes a card
    /// and the script is written in it.
    func takeSample(_ trip: TimelineTrip, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id), var record = records[trip.id] else { return }
        do {
            let style = try folder.keepSampleAsStyle(trip.id)
            record.style = style
            record.sampleReady = false
            keep(record)
            UserDefaults.standard.set(style, forKey: FilmStartSheet.lastStyleKey)
            await start(trip, title: record.title, style: style, note: record.note, model: record.model, container: container)
        } catch {
            MomentsLog.error(.trips, "film.keep-style", error: error)
            problems[trip.id] = String(localized: "Moments couldn't keep this style. Try the sample again.")
        }
    }

    /// "Change it": redraws what the sentence asks (only the picked shots,
    /// when some are picked) from the sources of the film playing now. The
    /// film before stays, so they can change back.
    func revise(_ trip: TimelineTrip, wish: String, shots: Set<String>, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id), var record = records[trip.id] else { return }
        let chosenModel = model ?? record.shownVersion?.model ?? record.model ?? studio.effectiveModelID
        let versionScript = folder.script(trip.id, version: record.shownVersion?.id)
        record.note = FilmRevision.note(wish: wish, shots: shots, in: versionScript)
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel) ?? record.modelLabel
        await reviseAgain(record, trip: trip, model: chosenModel, container: container)
    }

    private func reviseAgain(_ record: FilmChapterRecord, trip: TimelineTrip, model: String? = nil, container: ModelContainer) async {
        guard let version = record.shownVersion,
              let source = try? Data(contentsOf: folder.sourceURL(trip.id, version: version.id)) else {
            problems[trip.id] = String(localized: "This film's sources are no longer on this Mac, so it can only be drawn again.")
            return
        }
        var extra = characterFiles()
        if let script = folder.script(trip.id, version: version.id), let data = try? script.data() { extra["script.json"] = data }
        extra["source.zip"] = source
        await run(.revise, record: record, trip: trip, extra: extra, model: model ?? record.model ?? studio.effectiveModelID, container: container)
    }

    /// "Change style": the same script drawn again in another style or with another model.
    func restyle(_ trip: TimelineTrip, style: String, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id), var record = records[trip.id] else { return }
        let versionScript = folder.script(trip.id, version: record.shownVersion?.id)
        guard let script = versionScript, let data = try? script.data() else { return }
        let chosenModel = model ?? studio.effectiveModelID
        record.style = style
        record.note = nil
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel)
        var extra = characterFiles()
        extra["script.json"] = data
        await run(.draw, record: record, trip: trip, extra: extra, model: chosenModel, container: container)
    }

    /// "Change back": plays an earlier version (or the newest again).
    func show(_ version: String, of chapterID: String) {
        guard var record = records[chapterID], record.versions.contains(where: { $0.id == version }) else { return }
        record.shown = version == record.versions.first?.id ? nil : version
        keep(record)
    }

    /// "Try again" after a failed run: the same step again.
    func retry(_ trip: TimelineTrip, container: ModelContainer) async {
        guard !isBusy(chapterID: trip.id), let record = records[trip.id], let kind = record.failed else { return }
        if kind == .sample, let words = record.sampleWords {
            await sample(trip, title: record.title, words: words, note: record.note, model: record.model, container: container)
        } else if kind == .revise, record.note != nil, record.shownVersion != nil {
            await reviseAgain(record, trip: trip, model: record.model, container: container)
        } else if kind == .draw || kind == .revise, folder.script(trip.id, version: record.shownVersion?.id) != nil {
            await draw(trip, model: record.model, container: container)
        } else {
            await start(trip, title: record.title, style: record.style, note: record.note, model: record.model, container: container)
        }
    }

    /// "Not now" on a failed run or an unread script: the row goes away; a
    /// film already made stays.
    func dismiss(_ chapterID: String) {
        guard var record = records[chapterID] else { return }
        record.failed = nil
        record.scriptReady = false
        record.sampleReady = false
        problems[chapterID] = nil
        jobs[chapterID] = nil
        keep(record)
    }

    private func characterFiles() -> [String: Data] {
        folder.approvedCharacter.map { ["character.json": $0] } ?? [:]
    }

    /// Starts a chapter's run. `note` is what the run is told (the record's
    /// note when nil); a film in a self-described style carries its card.
    private func run(_ kind: FilmJob.Kind, record: FilmChapterRecord, trip: TimelineTrip, extra: [String: Data],
                     note: String? = nil, model: String? = nil, container: ModelContainer) async {
        guard !isBusy(chapterID: record.chapterID) else { return }
        let previousRecord = records[record.chapterID]
        var record = record
        var extra = extra
        if kind != .sample, record.style.hasPrefix(FilmCustomStyle.prefix) {
            guard let style = folder.customStyleScript(record.style) else {
                problems[record.chapterID] = String(localized: "This film's own style is no longer on this Mac. Pick a style again.")
                return
            }
            extra["style.js"] = style
        }
        let chosenModel = model ?? record.model ?? studio.effectiveModelID
        record.jobKind = kind
        record.jobID = nil
        record.failed = nil
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel) ?? record.modelLabel
        // Keep the in-memory stage responsive while packing, without wiping
        // persisted `scriptReady`/`sampleReady` on disk before the relay accepts
        // the new job.
        records[record.chapterID] = record
        let authorization = SharingController.filmAuthorization()
        guard let started = await startRun(kind: kind, key: record.chapterID, trip: trip, title: record.title,
                                           style: FilmCustomStyle.relayStyle(record.style),
                                           note: note ?? record.note, model: chosenModel, extra: extra, container: container) else {
            if let previousRecord {
                records[record.chapterID] = previousRecord
            } else {
                records.removeValue(forKey: record.chapterID)
            }
            return
        }
        let (job, plan) = started
        filmAuthorizations[job.id] = authorization
        record.jobID = job.id
        record.scriptReady = false
        record.sampleReady = false
        if let resolvedModel = job.model ?? chosenModel {
            record.model = resolvedModel
            record.modelLabel = studio.modelLabel(for: resolvedModel) ?? record.modelLabel
        }
        if let scriptBytes = extra["script.json"] {
            runningScripts[job.id] = scriptBytes
        }
        record.photos = Dictionary(plan.packageIDs.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        keep(record)
        jobs[record.chapterID] = job
        follow()
    }

    /// Packs the chapter, makes the run and uploads its package. Answers
    /// nil (with a line in `problems`) when it couldn't.
    private func startRun(kind: FilmJob.Kind, key: String, trip: TimelineTrip, title: String, style: String?,
                          note: String?, model: String?, extra: [String: Data], container: ModelContainer) async -> (FilmJob, FilmPackage.Plan)? {
        guard let client = studio.client() else {
            problems[key] = FilmStudio.message(for: FilmRelayError.notJoined)
            return nil
        }
        packing.insert(key)
        packProgress[key] = nil
        problems[key] = nil
        defer {
            packingTasks.removeValue(forKey: key)
            packProgress.removeValue(forKey: key)
            packing.remove(key)
        }
        let character = folder.approvedCharacter.flatMap { try? FilmJSON.decode($0) }
        let isOwner = self.isOwner
        let relations = PeopleRelationStore.relations()
        let knownPlaces = KnownPlaceStore.book()
        let share = Self.isShared(chapterID: trip.id, container: container)
        let sharingTitle: String
        if kind == .character {
            sharingTitle = Self.nonEmptyTitle(
                FilmPackager.realTitleForSharing(chapterID: trip.id, container: container),
                fallback: String(localized: "Characters")
            )
        } else if let resolvedTitle = FilmPackager.realTitleForSharing(chapterID: trip.id, container: container) {
            sharingTitle = Self.nonEmptyTitle(resolvedTitle)
        } else if isOwner, !share, studio.sharingRole != .partner, let storedRecord = records[trip.id] {
            let candidate = Self.nonEmptyTitle(storedRecord.title)
            let ledger = CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(container))
            guard ledger.entries[trip.id] == nil,
                  !ledger.activeNames.values.contains(candidate) else {
                return nil
            }
            sharingTitle = candidate
        } else {
            return nil
        }
        let chosenModel = model ?? studio.effectiveModelID
        let workTask = Task<(FilmJob, FilmPackage.Plan)?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            do {
                try Task.checkCancellation()
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try FilmPackager.prepare(trip, title: sharingTitle, kind: kind.rawValue, isRelayOwner: isOwner, character: character,
                                             container: container, relations: relations, knownPlaces: knownPlaces)
                }.value
                try Task.checkCancellation()
                let package = try await FilmPackager.pack(prepared, extra: extra) { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.packing.contains(key) else { return }
                        self.packProgress[key] = progress
                    }
                }
                try Task.checkCancellation()
                let made = try await client.createJob(.init(kind: kind, title: sharingTitle, style: style, note: note, model: chosenModel,
                                                            chapter: kind == .character ? nil : trip.id, share: share && kind != .character))
                do {
                    try Task.checkCancellation()
                    let job = try await client.uploadPackage(job: made.id, package: package.zip)
                    self.packed[job.id] = (prepared, package.plan)
                    return (job, package.plan)
                } catch {
                    try? await client.deleteJob(made.id)
                    throw error
                }
            } catch is CancellationError {
                return nil
            } catch let error as FilmRelayError {
                self.problems[key] = FilmStudio.message(for: error)
            } catch {
                MomentsLog.error(.trips, "film.pack", error: error)
                self.problems[key] = String(localized: "Moments couldn't pack this chapter for the film.")
            }
            return nil
        }
        packingTasks[key] = workTask
        return await workTask.value
    }

    // MARK: Following runs

    private var hasRunningJobs: Bool {
        characters.jobID != nil || records.values.contains { $0.jobID != nil }
    }

    /// Follows the running jobs while Moments is open; stops when none is left.
    func follow() {
        guard following == nil, hasRunningJobs, studio.link != nil else { return }
        following = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.hasRunningJobs else { break }
                await self.check()
                try? await Task.sleep(for: self.pollInterval)
            }
            if !Task.isCancelled { self?.following = nil }
        }
    }

    /// One look at every running job.
    func check() async {
        guard let client = studio.client() else { return }
        for record in records.values {
            guard !Task.isCancelled, let id = record.jobID else { continue }
            await check(id, chapterID: record.chapterID, client: client)
        }
        if let id = characters.jobID { await checkCharacters(id, client: client) }
    }

    private func check(_ id: String, chapterID: String, client: FilmRelayClient) async {
        guard records[chapterID]?.jobID == id, checking[id] == nil else { return }
        let token = UUID()
        checking[id] = token
        defer { if checking[id] == token { checking[id] = nil } }
        func current() -> Bool {
            !Task.isCancelled && checking[id] == token && records[chapterID]?.jobID == id
        }
        do {
            let job = try await client.job(id)
            guard current(), job.id == id else { return }
            jobs[chapterID] = job
            await answerRequests(job, client: client, current: current)
            guard current() else { return }
            switch job.status {
            case .done?:
                await collect(job, chapterID: chapterID, client: client, current: current)
            case .failed?:
                guard current(), var record = records[chapterID] else { return }
                // The other Mac's run: its own Mac offers to try again.
                if !record.byPartner { record.failed = job.kind ?? record.jobKind ?? .script }
                record.jobID = nil
                keep(record)
                jobs[chapterID] = nil
                Self.markCollected(id)
                try? await client.deleteJob(id)
            case .queued?:
                if studio.link?.isOwner == true, studio.status?.pause == nil {
                    await studio.refresh()
                }
            default:
                break
            }
        } catch FilmRelayError.refused(404, _) {
            // The relay no longer has it (deleted by hand, or long gone).
            guard current(), var record = records[chapterID] else { return }
            if !record.byPartner { record.failed = record.jobKind ?? .script }
            record.jobID = nil
            keep(record)
            jobs[chapterID] = nil
        } catch let error as FilmRelayError where Self.isPermanentRelayError(error) {
            guard current(), var record = records[chapterID] else { return }
            if !record.byPartner { record.failed = record.jobKind ?? .script }
            record.jobID = nil
            keep(record)
            jobs[chapterID] = nil
            problems[chapterID] = FilmStudio.message(for: error)
        } catch {
            // Offline or a passing problem: look again next time.
        }
    }

    private func checkCharacters(_ id: String, client: FilmRelayClient) async {
        guard characters.jobID == id, checking[id] == nil, !Task.isCancelled else { return }
        let token = UUID()
        checking[id] = token
        defer { if checking[id] == token { checking[id] = nil } }
        func current() -> Bool {
            !Task.isCancelled && checking[id] == token && characters.jobID == id
        }
        do {
            let job = try await client.job(id)
            guard current(), job.id == id else { return }
            characterJob = job
            await answerRequests(job, client: client, current: current)
            guard current() else { return }
            switch job.status {
            case .done?:
                var files: [String: Data] = [:]
                for name in FilmFolder.characterFiles where job.outputs.contains(name) {
                    files[name] = try await client.output(job: id, name: name)
                    guard current() else { return }
                }
                try folder.keepNewCharacters(files)
                characters = folder.characters
                characterJob = nil
                revision += 1
                FilmNotifier.post(title: String(localized: "AI drew your characters"), body: String(localized: "Open Moments to see them."))
                try? await client.deleteJob(id)
            case .failed?:
                var record = characters
                record.jobID = nil
                characters = record
                try? folder.save(record)
                problems[Self.charactersID] = String(localized: "The characters couldn't be drawn this time. Try again.")
                characterJob = nil
                try? await client.deleteJob(id)
            case .queued?:
                if studio.link?.isOwner == true, studio.status?.pause == nil {
                    await studio.refresh()
                }
            default:
                break
            }
        } catch FilmRelayError.refused(404, _) {
            guard current() else { return }
            var record = characters
            record.jobID = nil
            characters = record
            try? folder.save(record)
            characterJob = nil
        } catch let error as FilmRelayError where Self.isPermanentRelayError(error) {
            guard current() else { return }
            var record = characters
            record.jobID = nil
            characters = record
            try? folder.save(record)
            characterJob = nil
            problems[Self.charactersID] = FilmStudio.message(for: error)
        } catch {
            // Look again next time.
        }
    }

    private static func isPermanentRelayError(_ error: FilmRelayError) -> Bool {
        switch error {
        case .notJoined:
            return true
        case .refused(_, let code):
            return code == "unknown-device" || code == "clock"
        default:
            return false
        }
    }

    /// A run may ask for one clearer photo; send it while the package's
    /// sources are still known (this launch of Moments).
    private func answerRequests(_ job: FilmJob, client: FilmRelayClient, current: () -> Bool) async {
        guard let packed = packed[job.id] else { return }
        for request in job.requests {
            guard current() else { return }
            let key = job.id + "/" + request.name
            guard !answered.contains(key) else { continue }
            guard let data = await FilmPackager.requestedCopy(request.name, plan: packed.plan, sources: packed.prepared.sources) else { continue }
            do {
                guard current() else { return }
                try await client.uploadFile(job: job.id, name: request.name, data: data)
                guard current() else { return }
                answered.insert(key)
            } catch {
                // Keep unanswered so the next poll can retry after transient drops.
            }
        }
    }

    private func collect(_ job: FilmJob, chapterID: String, client: FilmRelayClient, current: () -> Bool) async {
        guard current(), var record = records[chapterID] else { return }
        do {
            if job.kind == .sample {
                var files: [String: Data] = [:]
                for name in FilmFolder.sampleFiles where job.outputs.contains(name) {
                    files[name] = try await client.output(job: job.id, name: name)
                    guard current() else { return }
                }
                try folder.keepSample(files, for: chapterID)
                record = records[chapterID] ?? record
                if let model = job.model {
                    record.model = model
                    record.modelLabel = studio.modelLabel(for: model) ?? record.modelLabel
                }
                record.sampleReady = true
                record.jobID = nil
                keep(record)
                FilmNotifier.post(
                    title: Self.sampleReadyNotificationTitle(for: record.title),
                    body: String(localized: "See whether it looks the way you wanted.")
                )
            } else if job.kind == .script {
                let script = try FilmScript(data: try await client.output(job: job.id, name: "script.json"))
                guard current() else { return }
                try folder.saveScript(script, for: chapterID)
                record = records[chapterID] ?? record
                if let model = job.model {
                    record.model = model
                    record.modelLabel = studio.modelLabel(for: model) ?? record.modelLabel
                }
                record.scriptReady = true
                record.jobID = nil
                keep(record)
                FilmNotifier.post(
                    title: Self.scriptReadyNotificationTitle(for: record.title),
                    body: String(localized: "Read it and change anything before it is drawn.")
                )
            } else {
                var files: [String: Data] = [:]
                for name in FilmFolder.filmFiles where job.outputs.contains(name) {
                    files[name] = try await client.output(job: job.id, name: name)
                    guard current() else { return }
                }
                if let scriptBytes = runningScripts[job.id] {
                    files["script.json"] = scriptBytes
                }
                record = records[chapterID] ?? record
                let resolvedModel = job.model ?? record.model
                let resolvedLabel = studio.modelLabel(for: resolvedModel) ?? record.modelLabel
                let fallbackSeconds: Double? = files["script.json"]
                    .flatMap { try? FilmScript(data: $0).seconds }
                    ?? folder.script(chapterID)?.seconds
                let historical = Self.isEarlierPartnerFilm(job, than: record)
                let version = FilmChapterRecord.Version(id: job.id, style: historical ? (job.style ?? record.style) : record.style, madeAt: job.finishedAt ?? .now,
                                                        seconds: fallbackSeconds,
                                                        model: resolvedModel, modelLabel: resolvedLabel)
                if !historical {
                    record.model = resolvedModel
                    record.modelLabel = resolvedLabel
                }
                let shown = record.shown
                record.jobID = nil
                record = try folder.addVersion(version, files: files, to: record)
                if historical {
                    record.versions.sort { $0.madeAt > $1.madeAt }
                    record.shown = shown
                    try folder.save(record)
                }
                records[chapterID] = record
                Task { @MainActor [weak self] in await self?.scheduleUnsyncedFilmUploads() }
                // Commit the version and retire the job without suspending. Duration
                // is optional metadata and must never restore an older chapter record.
                Task { @MainActor [weak self] in
                    guard let self,
                          let measured = await Self.measuredVideoSeconds(at: self.folder.filmURL(chapterID, version: version.id)),
                          !self.isBusy(chapterID: chapterID), var latest = self.records[chapterID],
                          let index = latest.versions.firstIndex(where: { $0.id == version.id }) else { return }
                    latest.versions[index].seconds = measured
                    self.keep(latest)
                }
                FilmNotifier.post(
                    title: Self.filmReadyNotificationTitle(for: record.title),
                    body: String(localized: "Open the chapter to watch it.")
                )
            }
            jobs[chapterID] = nil
            packed[job.id] = nil
            runningScripts[job.id] = nil
            revision += 1
            Self.markCollected(job.id)
            try? await client.deleteJob(job.id)
        } catch {
            MomentsLog.error(.trips, "film.collect", error: error)
        }
    }

    private static func measuredVideoSeconds(at url: URL) async -> Double? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue, size > 0 else {
            return nil
        }
        let duration = try? await AVURLAsset(url: url).load(.duration)
        guard let seconds = duration?.seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private func keep(_ record: FilmChapterRecord) {
        if let old = records[record.chapterID]?.jobID, old != record.jobID {
            checking[old] = nil
            filmAuthorizations[old] = nil
        }
        records[record.chapterID] = record
        do {
            try folder.save(record)
        } catch {
            MomentsLog.error(.trips, "film.keep-record", error: error)
        }
    }

    // MARK: The partner's films, on the owner's Mac

    /// Whether this Mac should run a periodic background partner-watch loop.
    /// Unlinked Macs and non-owner (partner) Macs never run an unconditional
    /// idle HTTP loop; partner Macs check on foreground activation instead.
    var shouldPollPartnerInBackground: Bool {
        guard let link = studio.link else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return true }
        #endif
        return link.isOwner
    }

    /// Exponential backoff for idle background partner checks (60s → 120s →
    /// 240s → 480s → 900s max), reset to `base` on foreground activation or
    /// whenever active/waiting jobs are present.
    static func nextIdlePollInterval(
        consecutiveIdleChecks: Int,
        base: Duration = .seconds(60),
        max maximum: Duration = .seconds(900)
    ) -> Duration {
        let clamped = Swift.max(0, Swift.min(consecutiveIdleChecks, 10))
        let baseSeconds = Double(base.components.seconds) + Double(base.components.attoseconds) / 1e18
        let maxSeconds = Double(maximum.components.seconds) + Double(maximum.components.attoseconds) / 1e18
        let scaled = Swift.min(maxSeconds, baseSeconds * pow(2.0, Double(clamped)))
        return .seconds(scaled)
    }

    /// While Moments is open on a linked Mac, checks for partner film requests
    /// on foreground activation and, for the owner's Mac, backs off
    /// exponentially when idle instead of polling unconditionally every 60s.
    func watchPartner() {
        guard studio.link != nil else {
            watching?.cancel()
            watching = nil
            return
        }
        installForegroundObserverIfNeeded()
        guard watching == nil, shouldPollPartnerInBackground else { return }
        consecutiveIdleChecks = 0
        watching = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.shouldPollPartnerInBackground else { break }
                await self.lookForPartnersFilms()
                let isBusy = !self.asks.isEmpty || self.hasRunningJobs
                let delay: Duration
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
                    delay = .milliseconds(500)
                } else {
                    if isBusy {
                        self.consecutiveIdleChecks = 0
                    } else {
                        self.consecutiveIdleChecks += 1
                    }
                    delay = Self.nextIdlePollInterval(
                        consecutiveIdleChecks: isBusy ? 0 : self.consecutiveIdleChecks - 1,
                        base: self.partnerInterval
                    )
                }
                #else
                if isBusy {
                    self.consecutiveIdleChecks = 0
                } else {
                    self.consecutiveIdleChecks += 1
                }
                delay = Self.nextIdlePollInterval(
                    consecutiveIdleChecks: isBusy ? 0 : self.consecutiveIdleChecks - 1,
                    base: self.partnerInterval
                )
                #endif
                try? await Task.sleep(for: delay)
            }
            self?.watching = nil
        }
    }

    /// Foreground activation hook: checks once when the user brings Moments to
    /// the front and resets idle backoff.
    func checkOnForegroundActivation() {
        Task { @MainActor [weak self] in
            await self?.studio.syncPartnerPairingIfNeeded()
        }
        guard studio.link != nil else { return }
        consecutiveIdleChecks = 0
        follow()
        Task { @MainActor [weak self] in
            await self?.lookForPartnersFilms()
        }
    }

    private func installCloudPartnerPairingObserversIfNeeded() {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return }
        #endif
        if cloudSharingObserver == nil {
            cloudSharingObserver = NotificationCenter.default.addObserver(
                forName: .momentsSharedZoneBackendUpdated,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.scheduleUnsyncedFilmUploads()
                }
                Task { @MainActor [weak self] in
                    await self?.studio.syncPartnerPairingIfNeeded()
                }
            }
        }
        if cloudPartnerInviteObserver == nil {
            cloudPartnerInviteObserver = NotificationCenter.default.addObserver(
                forName: .momentsPartnerFilmInviteArrived,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let data = notification.userInfo?["data"] as? Data
                Task { @MainActor [weak self] in
                    await self?.studio.syncPartnerPairingIfNeeded(prefetchedInviteData: data)
                }
            }
        }
    }

    private func installForegroundObserverIfNeeded() {
        guard foregroundObserver == nil else { return }
        #if DEBUG
        if UnitTestHostDelegate.isUnitTestHost { return }
        #endif
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkOnForegroundActivation()
            }
        }
    }

    private var partnerInterval: Duration {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return .milliseconds(500) }
        #endif
        return .seconds(60)
    }

    func lookForPartnersFilms() async {
        guard let client = studio.client() else {
            asks = [:]
            return
        }
        guard let all = try? await client.jobs() else { return }
        adoptSharedRuns(all)
        guard studio.link?.isOwner == true else { return }
        var waiting: [String: FilmJob] = [:]
        for job in all where job.by == "partner" {
            if job.status == .waiting {
                let key = job.kind == .character ? Self.charactersID : job.chapter
                if let key {
                    waiting[key] = job
                    noticeOnce(job) { FilmNotifier.postAsk(job) }
                }
            } else if job.autoConfirmed, job.status == .running || job.status == .queued {
                noticeOnce(job) {
                    FilmNotifier.post(
                        title: Self.partnerStartedNotificationTitle(chapterTitle: job.title),
                        body: String(format: String(localized: "Style: %@ · Started without asking you, as set in Settings"), FilmStyle.name(job.style ?? FilmStyle.defaultID))
                    )
                }
            }
        }
        asks = waiting
        if all.contains(where: { $0.status == .queued }) { await studio.refresh() }
    }

    private static func isEarlierPartnerFilm(_ job: FilmJob, than record: FilmChapterRecord) -> Bool {
        guard !job.mine, let finished = job.finishedAt, let latest = record.versions.first else { return false }
        return finished < latest.madeAt
    }

    /// A shared chapter's run from the other Mac: this Mac follows it too,
    /// so both see the progress, both can read the script, and both keep
    /// the film. Only the Mac that started a run answers its requests for
    /// clearer photos; a run of this Mac's own for the chapter comes first.
    private func adoptSharedRuns(_ all: [FilmJob]) {
        var adopted = false
        // Leave the active download alone. Remaining jobs stay on the relay
        // until a later list can adopt them, one per free chapter.
        for job in all.sorted(by: { ($0.createdAt ?? .distantPast, $0.id) > ($1.createdAt ?? .distantPast, $1.id) }) {
            guard !job.mine, job.share, let chapter = job.chapter, let kind = job.kind, kind != .character,
                  job.status != .waiting, job.status != .new, job.status != .failed,
                  !Self.wasCollected(job.id) else { continue }
            var record = records[chapter] ?? FilmChapterRecord(chapterID: chapter, title: Self.nonEmptyTitle(job.title), style: job.style ?? FilmStyle.defaultID)
            guard record.jobID == nil, !packing.contains(chapter) else { continue }
            let historical = Self.isEarlierPartnerFilm(job, than: record)
            if historical {
                // Backfill an older movie without replacing a newer script or the chosen film.
                guard kind == .draw || kind == .revise, record.versions.count < folder.keptVersions else { continue }
            } else {
                if let title = job.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { record.title = title }
                if let style = job.style { record.style = style }
                if let model = job.model {
                    record.model = model
                    record.modelLabel = studio.modelLabel(for: model)
                }
                record.scriptReady = false
            }
            filmAuthorizations[job.id] = SharingController.filmAuthorization()
            record.jobID = job.id
            record.jobKind = kind
            record.byPartner = true
            record.failed = nil
            keep(record)
            adopted = true
        }
        if adopted { follow() }
    }

    /// Whether this chapter is shared between the two people, so its film is too.
    static func isShared(chapterID: String, container: ModelContainer) -> Bool {
        let context = ModelContext(container)
        let sharing = SharingController.sharingOnThisMac(context: context)
        if sharing.tripIDs.contains(chapterID) { return true }
        let id = chapterID
        guard let trip = try? context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first else { return false }
        return TripRegrouping.isShared(trip, sharing: sharing)
    }

    /// Runs this Mac has collected; the relay keeps a shared one until the
    /// other Mac has it too, so it must not be taken up again meanwhile.
    private static let collectedKey = "film.collectedJobs"

    static func markCollected(_ id: String) {
        var seen = UserDefaults.standard.stringArray(forKey: collectedKey) ?? []
        guard !seen.contains(id) else { return }
        seen.append(id)
        UserDefaults.standard.set(Array(seen.suffix(100)), forKey: collectedKey)
    }

    static func wasCollected(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: collectedKey) ?? []).contains(id)
    }

    /// The owner's yes, from the chapter's line or the notification.
    func confirm(job id: String) async {
        guard let client = studio.client() else { return }
        do {
            _ = try await client.confirm(job: id)
        } catch {
            MomentsLog.error(.trips, "film.confirm", error: error)
        }
        asks = asks.filter { $0.value.id != id }
    }

    /// The owner's no; the partner reads it as an ordinary "didn't work".
    func decline(job id: String) async {
        guard let client = studio.client() else { return }
        do {
            _ = try await client.decline(job: id)
        } catch {
            MomentsLog.error(.trips, "film.decline", error: error)
        }
        asks = asks.filter { $0.value.id != id }
    }

    static var partnerName: String { AuthorNames.label(isOwn: false) }

    static func nonEmptyTitle(_ raw: String?, fallback: String = String(localized: "Chapter")) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return fallback
        }
        return trimmed
    }

    static func sampleReadyNotificationTitle(for chapterTitle: String?) -> String {
        String(format: String(localized: "The sample for “%@” is ready"), nonEmptyTitle(chapterTitle))
    }

    static func scriptReadyNotificationTitle(for chapterTitle: String?) -> String {
        String(format: String(localized: "The script for “%@” is ready"), nonEmptyTitle(chapterTitle))
    }

    static func filmReadyNotificationTitle(for chapterTitle: String?) -> String {
        String(format: String(localized: "“%@” is now a film"), nonEmptyTitle(chapterTitle))
    }

    static func partnerStartedNotificationTitle(partnerName: String? = nil, chapterTitle: String?) -> String {
        String(format: String(localized: "%1$@ started making “%2$@” into a film"), partnerName ?? Self.partnerName, nonEmptyTitle(chapterTitle))
    }

    static func partnerAskNotificationTitle(partnerName: String? = nil, chapterTitle: String?) -> String {
        String(format: String(localized: "%1$@ wants to make “%2$@” into a film"), partnerName ?? Self.partnerName, nonEmptyTitle(chapterTitle))
    }

    /// Each job is told about once, even across launches.
    private func noticeOnce(_ job: FilmJob, post: () -> Void) {
        let key = "film.noticedJobs"
        var seen = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !seen.contains(job.id) else { return }
        seen.append(job.id)
        UserDefaults.standard.set(Array(seen.suffix(50)), forKey: key)
        post()
    }

    // MARK: Where films live

    private static func defaultFolder() -> FilmFolder {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            let folder = FilmFolder(root: FileManager.default.temporaryDirectory.appending(path: "Moments Films \(UUID().uuidString)", directoryHint: .isDirectory),
                                    keptVersions: FilmFolder.multiModelKeptVersions)
            // -MomentsUITestFilmCharacters: the characters were drawn and kept already.
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITestFilmCharacters") {
                try? folder.keepNewCharacters(["character.json": Data("{}".utf8), "poster.jpg": FilmStandInSamples.poster()])
                try? folder.approveNewCharacters()
            }
            return folder
        }
        #endif
        return FilmFolder(root: URL.applicationSupportDirectory.appending(path: "Moments Films", directoryHint: .isDirectory),
                          keptVersions: FilmFolder.multiModelKeptVersions)
    }

    private static func defaultPollInterval() -> Duration {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return .milliseconds(300) }
        #endif
        return .seconds(15)
    }
}

/// "The script is ready", "… is now a film": the same kind of Mac
/// notification as the partner's new memories.
@MainActor
enum FilmNotifier {
    static let askCategory = "moments.film.ask"
    static let confirmAction = "moments.film.confirm"
    static let declineAction = "moments.film.decline"
    private static let handler = FilmNotificationHandler()

    /// Before launching ends, so that an answer which launched the app
    /// arrives: the buttons on the partner's film request, "Write a Line" on
    /// what they wrote, and who answers them.
    static func prepare() {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return }
        #endif
        let center = UNUserNotificationCenter.current()
        let confirm = UNNotificationAction(identifier: confirmAction, title: String(localized: "Confirm"), options: [])
        let decline = UNNotificationAction(identifier: declineAction, title: String(localized: "Cancel"), options: [])
        #if DEBUG
        NotificationReplyFlag.rememberLaunchArgument()
        #endif
        let ask = UNNotificationCategory(identifier: askCategory, actions: [confirm, decline], intentIdentifiers: [])
        NotificationCategories.add([ask] + (NotificationReplyFlag.isEnabled() ? NotificationCategories.partnerCategories() + [UnsentReplyNotice.category] : []))
        MacNotificationReplies.shared.prepare()
        center.delegate = handler
    }

    /// "Xiaolu wants to make “Three Rainy Days” into a film", with Confirm and Cancel.
    static func postAsk(_ job: FilmJob) {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return }
        #endif
        let note = UNMutableNotificationContent()
        note.title = FilmDirector.partnerAskNotificationTitle(chapterTitle: job.title)
        note.body = String(format: String(localized: "Style: %@"), FilmStyle.name(job.style ?? FilmStyle.defaultID))
        note.sound = .default
        note.categoryIdentifier = askCategory
        note.userInfo = ["filmJob": job.id]
        note.threadIdentifier = "moments.film"
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
            try? await center.add(UNNotificationRequest(identifier: "film.ask." + job.id, content: note, trigger: nil))
        }
    }

    static func post(title: String, body: String) {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess { return }
        #endif
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
            let note = UNMutableNotificationContent()
            note.title = title
            note.body = body
            note.sound = .default
            note.threadIdentifier = "moments.film"
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: note, trigger: nil))
        }
    }
}

/// Bridges Mac system notification clicks (partner memories/replies as well as
/// chapter film notifications) into the active window's navigation state.
@MainActor
final class MacNotificationRouter {
    static let shared = MacNotificationRouter()
    private(set) var pendingLink: PageLink?

    func route(_ link: PageLink) {
        pendingLink = link
        NotificationCenter.default.post(name: .momentsOpenPageLink, object: link)
    }

    func consumePendingLink() -> PageLink? {
        defer { pendingLink = nil }
        return pendingLink
    }

    /// Parses a notification `userInfo` payload into a `PageLink` and queues it
    /// for navigation when present. Returns true if a page link was routed.
    @discardableResult
    func handleNotificationUserInfo(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let link = PageLink(notification: userInfo) else { return false }
        route(link)
        return true
    }

    /// Parses a `com.momentsphotomemory.moments://open/<PageLink path>` widget deep link and routes it
    /// into the active window (or holds it until the window appears).
    @discardableResult
    func handleDeepLinkURL(_ url: URL) -> Bool {
        guard let link = WidgetDeepLink.pageLink(from: url) else { return false }
        route(link)
        return true
    }
}

extension Notification.Name {
    static let momentsFilmMembershipChanged = Notification.Name("moments.filmMembershipChanged")
    static let momentsOpenPageLink = Notification.Name("moments.openPageLink")
}

/// Answers Confirm and Cancel on the partner's film request and routes clicks
/// on partner memory/reply notifications into the Mac window.
final class FilmNotificationHandler: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        let userInfo = request.content.userInfo
        if response.actionIdentifier == NotificationCategories.replyAction {
            guard let text = (response as? UNTextInputNotificationResponse)?.userText,
                  let target = NotificationReplyTarget(notification: userInfo) else { return }
            let delivered = "\(request.identifier)|\(response.notification.date.timeIntervalSince1970)"
            // No page opens: the words are on disk before anything else.
            await MacNotificationReplies.shared.answer(text, to: target, notification: delivered)
            return
        }
        if UnsentReplyNotice.isOne(userInfo) {
            // Cleared away, it may still have carried the only copy.
            let opens: Bool = response.actionIdentifier != UNNotificationDismissActionIdentifier
            if opens { await MainActor.run { NSApp.activate(ignoringOtherApps: true) } }
            await MacNotificationReplies.shared.unsentNotice(UnsentReplyNotice.carried(in: userInfo), opens: opens)
            return
        }
        if let id = userInfo["filmJob"] as? String {
            switch response.actionIdentifier {
            case FilmNotifier.confirmAction:
                await FilmDirector.shared.confirm(job: id)
            case FilmNotifier.declineAction:
                await FilmDirector.shared.decline(job: id)
            default:
                await MainActor.run {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            return
        }
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            _ = MacNotificationRouter.shared.handleNotificationUserInfo(userInfo)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Self.presentation(of: notification.request.content.userInfo)
    }

    /// The system drops a notice that is neither shown nor listed. One about
    /// words that were not sent may carry them, and with the sheet closed on
    /// this visit it is all that says so.
    static func presentation(of userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        UnsentReplyNotice.isOne(userInfo) ? .list : []
    }
}
