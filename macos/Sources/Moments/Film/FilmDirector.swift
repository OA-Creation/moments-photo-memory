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
    /// What this Mac remembers about each chapter's film, by chapter id.
    private(set) var records: [String: FilmChapterRecord] = [:]
    /// The relay's latest word on each chapter's run, by chapter id.
    private(set) var jobs: [String: FilmJob] = [:]
    private(set) var characters: FilmCharacterRecord
    private(set) var characterJob: FilmJob?
    /// Chapters being packed and uploaded now.
    private(set) var packing: Set<String> = []
    /// A line for the person when starting or following a run went wrong, by chapter id.
    private(set) var problems: [String: String] = [:]
    /// Goes up whenever a script, film or character card lands, so views
    /// that show files read them again.
    private(set) var revision = 0

    private let pollInterval: Duration
    /// What each run was packed from, by job id, so a request for a clearer
    /// photo can be answered while Moments stays open. Never written to disk.
    private var packed: [String: (prepared: FilmPackager.Prepared, plan: FilmPackage.Plan)] = [:]
    private var answered: Set<String> = []
    private var following: Task<Void, Never>?
    /// Films the partner asked for that wait for the owner's yes, by chapter
    /// id (the owner's Mac only).
    private(set) var asks: [String: FilmJob] = [:]
    private var watching: Task<Void, Never>?

    static let charactersID = "characters"

    init(studio: FilmStudio, folder: FilmFolder, pollInterval: Duration = .seconds(15)) {
        self.studio = studio
        self.folder = folder
        self.pollInterval = pollInterval
        FilmStyle.folder = folder
        self.characters = folder.characters
        for record in folder.records() { records[record.chapterID] = record }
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

    // MARK: Starting runs

    /// Draws the characters once, from this chapter's photos. `note` holds
    /// what each person asked for, one line each.
    func drawCharacters(from trip: TimelineTrip, title: String, note: String?, model: String? = nil, container: ModelContainer) async {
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
        var record = records[trip.id] ?? FilmChapterRecord(chapterID: trip.id, title: title, style: style)
        let chosenModel = model ?? studio.effectiveModelID
        record.title = title
        record.style = style
        record.note = note
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel)
        await run(.script, record: record, trip: trip, extra: characterFiles(), model: chosenModel, container: container)
    }

    /// "Rewrite it": a new script from the one being read and the person's sentence.
    func rewrite(_ trip: TimelineTrip, wish: String, model: String? = nil, container: ModelContainer) async {
        guard var record = records[trip.id] else { return }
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
    func draw(_ trip: TimelineTrip, model: String? = nil, container: ModelContainer) async {
        guard var record = records[trip.id], let script = folder.script(trip.id), let data = try? script.data() else { return }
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
        var record = records[trip.id] ?? FilmChapterRecord(chapterID: trip.id, title: title, style: FilmCustomStyle.relayID)
        let chosenModel = model ?? studio.effectiveModelID
        record.title = title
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
        guard var record = records[trip.id] else { return }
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
        guard var record = records[trip.id] else { return }
        let chosenModel = model ?? record.shownVersion?.model ?? record.model ?? studio.effectiveModelID
        record.note = FilmRevision.note(wish: wish, shots: shots, in: folder.script(trip.id))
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
        if let script = folder.script(trip.id), let data = try? script.data() { extra["script.json"] = data }
        extra["source.zip"] = source
        await run(.revise, record: record, trip: trip, extra: extra, model: model ?? record.model ?? studio.effectiveModelID, container: container)
    }

    /// "Change style": the same script drawn again in another style or with another model.
    func restyle(_ trip: TimelineTrip, style: String, model: String? = nil, container: ModelContainer) async {
        guard var record = records[trip.id] else { return }
        let chosenModel = model ?? studio.effectiveModelID
        record.style = style
        record.note = nil
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel)
        keep(record)
        await draw(trip, model: chosenModel, container: container)
    }

    /// "Change back": plays an earlier version (or the newest again).
    func show(_ version: String, of chapterID: String) {
        guard var record = records[chapterID], record.versions.contains(where: { $0.id == version }) else { return }
        record.shown = version == record.versions.first?.id ? nil : version
        keep(record)
    }

    /// "Try again" after a failed run: the same step again.
    func retry(_ trip: TimelineTrip, container: ModelContainer) async {
        guard let record = records[trip.id], let kind = record.failed else { return }
        if kind == .sample, let words = record.sampleWords {
            await sample(trip, title: record.title, words: words, note: record.note, model: record.model, container: container)
        } else if kind == .revise, record.note != nil, record.shownVersion != nil {
            await reviseAgain(record, trip: trip, model: record.model, container: container)
        } else if kind == .draw || kind == .revise, folder.script(trip.id) != nil {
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
        record.scriptReady = false
        record.sampleReady = false
        record.model = chosenModel
        record.modelLabel = studio.modelLabel(for: chosenModel) ?? record.modelLabel
        keep(record)
        guard let started = await startRun(kind: kind, key: record.chapterID, trip: trip, title: record.title,
                                           style: FilmCustomStyle.relayStyle(record.style),
                                           note: note ?? record.note, model: chosenModel, extra: extra, container: container) else {
            // Nothing started: back to where it was.
            record.jobKind = nil
            record.scriptReady = kind == .draw && folder.script(record.chapterID) != nil
            keep(record)
            return
        }
        let (job, plan) = started
        record.jobID = job.id
        if let resolvedModel = job.model ?? chosenModel {
            record.model = resolvedModel
            record.modelLabel = studio.modelLabel(for: resolvedModel) ?? record.modelLabel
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
        problems[key] = nil
        defer { packing.remove(key) }
        let character = folder.approvedCharacter.flatMap { try? FilmJSON.decode($0) }
        let isOwner = self.isOwner
        let relations = PeopleRelationStore.relations()
        let knownPlaces = KnownPlaceStore.book()
        let share = Self.isShared(chapterID: trip.id, container: container)
        let chosenModel = model ?? studio.effectiveModelID
        do {
            let prepared = try await Task.detached(priority: .userInitiated) {
                try FilmPackager.prepare(trip, title: title, kind: kind.rawValue, isRelayOwner: isOwner, character: character,
                                         container: container, relations: relations, knownPlaces: knownPlaces)
            }.value
            let package = try await FilmPackager.pack(prepared, extra: extra)
            let made = try await client.createJob(.init(kind: kind, title: title, style: style, note: note, model: chosenModel,
                                                        chapter: kind == .character ? nil : trip.id, share: share && kind != .character))
            do {
                let job = try await client.uploadPackage(job: made.id, package: package.zip)
                packed[job.id] = (prepared, package.plan)
                return (job, package.plan)
            } catch {
                try? await client.deleteJob(made.id)
                throw error
            }
        } catch let error as FilmRelayError {
            problems[key] = FilmStudio.message(for: error)
        } catch {
            MomentsLog.error(.trips, "film.pack", error: error)
            problems[key] = String(localized: "Moments couldn't pack this chapter for the film.")
        }
        return nil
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
            self?.following = nil
        }
    }

    /// One look at every running job.
    func check() async {
        guard let client = studio.client() else { return }
        for record in records.values {
            guard let id = record.jobID else { continue }
            await check(id, chapterID: record.chapterID, client: client)
        }
        if let id = characters.jobID { await checkCharacters(id, client: client) }
    }

    private func check(_ id: String, chapterID: String, client: FilmRelayClient) async {
        do {
            let job = try await client.job(id)
            jobs[chapterID] = job
            await answerRequests(job, client: client)
            switch job.status {
            case .done?:
                await collect(job, chapterID: chapterID, client: client)
            case .failed?:
                guard var record = records[chapterID] else { return }
                // The other Mac's run: its own Mac offers to try again.
                if !record.byPartner { record.failed = job.kind ?? record.jobKind ?? .script }
                record.jobID = nil
                keep(record)
                jobs[chapterID] = nil
                Self.markCollected(id)
                try? await client.deleteJob(id)
            default:
                break
            }
        } catch FilmRelayError.refused(404, _) {
            // The relay no longer has it (deleted by hand, or long gone).
            guard var record = records[chapterID] else { return }
            if !record.byPartner { record.failed = record.jobKind ?? .script }
            record.jobID = nil
            keep(record)
            jobs[chapterID] = nil
        } catch {
            // Offline or a passing problem: look again next time.
        }
    }

    private func checkCharacters(_ id: String, client: FilmRelayClient) async {
        do {
            let job = try await client.job(id)
            characterJob = job
            await answerRequests(job, client: client)
            switch job.status {
            case .done?:
                var files: [String: Data] = [:]
                for name in FilmFolder.characterFiles where job.outputs.contains(name) {
                    files[name] = try await client.output(job: id, name: name)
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
            default:
                break
            }
        } catch FilmRelayError.refused(404, _) {
            var record = characters
            record.jobID = nil
            characters = record
            try? folder.save(record)
            characterJob = nil
        } catch {
            // Look again next time.
        }
    }

    /// A run may ask for one clearer photo; send it while the package's
    /// sources are still known (this launch of Moments).
    private func answerRequests(_ job: FilmJob, client: FilmRelayClient) async {
        guard let packed = packed[job.id] else { return }
        for request in job.requests {
            let key = job.id + "/" + request.name
            guard !answered.contains(key) else { continue }
            answered.insert(key)
            guard let data = await FilmPackager.requestedCopy(request.name, plan: packed.plan, sources: packed.prepared.sources) else { continue }
            try? await client.uploadFile(job: job.id, name: request.name, data: data)
        }
    }

    private func collect(_ job: FilmJob, chapterID: String, client: FilmRelayClient) async {
        guard var record = records[chapterID] else { return }
        do {
            if job.kind == .sample {
                var files: [String: Data] = [:]
                for name in FilmFolder.sampleFiles where job.outputs.contains(name) {
                    files[name] = try await client.output(job: job.id, name: name)
                }
                try folder.keepSample(files, for: chapterID)
                if let model = job.model {
                    record.model = model
                    record.modelLabel = studio.modelLabel(for: model) ?? record.modelLabel
                }
                record.sampleReady = true
                record.jobID = nil
                keep(record)
                FilmNotifier.post(
                    title: String(format: String(localized: "The sample for “%@” is ready"), record.title),
                    body: String(localized: "See whether it looks the way you wanted.")
                )
            } else if job.kind == .script {
                let script = try FilmScript(data: try await client.output(job: job.id, name: "script.json"))
                try folder.saveScript(script, for: chapterID)
                if let model = job.model {
                    record.model = model
                    record.modelLabel = studio.modelLabel(for: model) ?? record.modelLabel
                }
                record.scriptReady = true
                record.jobID = nil
                keep(record)
                FilmNotifier.post(
                    title: String(format: String(localized: "The script for “%@” is ready"), record.title),
                    body: String(localized: "Read it and change anything before it is drawn.")
                )
            } else {
                var files: [String: Data] = [:]
                for name in FilmFolder.filmFiles where job.outputs.contains(name) {
                    files[name] = try await client.output(job: job.id, name: name)
                }
                let resolvedModel = job.model ?? record.model
                let resolvedLabel = studio.modelLabel(for: resolvedModel) ?? record.modelLabel
                let version = FilmChapterRecord.Version(id: job.id, style: record.style, madeAt: job.finishedAt ?? .now,
                                                        seconds: folder.script(chapterID)?.seconds,
                                                        model: resolvedModel, modelLabel: resolvedLabel)
                record.model = resolvedModel
                record.modelLabel = resolvedLabel
                record.jobID = nil
                record = try folder.addVersion(version, files: files, to: record)
                records[chapterID] = record
                FilmNotifier.post(
                    title: String(format: String(localized: "“%@” is now a film"), record.title),
                    body: String(localized: "Open the chapter to watch it.")
                )
            }
            jobs[chapterID] = nil
            packed[job.id] = nil
            revision += 1
            Self.markCollected(job.id)
            try? await client.deleteJob(job.id)
        } catch {
            MomentsLog.error(.trips, "film.collect", error: error)
        }
    }

    private func keep(_ record: FilmChapterRecord) {
        records[record.chapterID] = record
        do {
            try folder.save(record)
        } catch {
            MomentsLog.error(.trips, "film.keep-record", error: error)
        }
    }

    // MARK: The partner's films, on the owner's Mac

    /// While Moments is open on the owner's Mac, looks now and then for
    /// films the partner asked for: one that waits gets a notification with
    /// Confirm and Cancel and the same line on its chapter; one that started
    /// by itself (auto-confirm) only a notification. Also notices when the
    /// relay paused itself, since that holds jobs.
    func watchPartner() {
        guard watching == nil else { return }
        watching = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.lookForPartnersFilms()
                try? await Task.sleep(for: self.partnerInterval)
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
            if job.status == .waiting, let chapter = job.chapter {
                waiting[chapter] = job
                noticeOnce(job) { FilmNotifier.postAsk(job) }
            } else if job.autoConfirmed, job.status == .running || job.status == .queued {
                noticeOnce(job) {
                    FilmNotifier.post(
                        title: String(format: String(localized: "%1$@ started making “%2$@” into a film"), Self.partnerName, job.title ?? ""),
                        body: String(format: String(localized: "Style: %@ · Started without asking you, as set in Settings"), FilmStyle.name(job.style ?? FilmStyle.defaultID))
                    )
                }
            }
        }
        asks = waiting
        if all.contains(where: { $0.status == .queued }) { await studio.refresh() }
    }

    /// A shared chapter's run from the other Mac: this Mac follows it too,
    /// so both see the progress, both can read the script, and both keep
    /// the film. Only the Mac that started a run answers its requests for
    /// clearer photos; a run of this Mac's own for the chapter comes first.
    private func adoptSharedRuns(_ all: [FilmJob]) {
        var adopted = false
        for job in all.sorted(by: { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }) {
            guard !job.mine, job.share, let chapter = job.chapter, let kind = job.kind, kind != .character,
                  job.status != .waiting, job.status != .new, job.status != .failed,
                  !Self.wasCollected(job.id) else { continue }
            var record = records[chapter] ?? FilmChapterRecord(chapterID: chapter, title: job.title ?? "", style: job.style ?? FilmStyle.defaultID)
            if let running = record.jobID, running != job.id, !record.byPartner { continue }
            guard record.jobID != job.id else { continue }
            if let title = job.title, !title.isEmpty { record.title = title }
            if let style = job.style { record.style = style }
            if let model = job.model {
                record.model = model
                record.modelLabel = studio.modelLabel(for: model)
            }
            record.jobID = job.id
            record.jobKind = kind
            record.byPartner = true
            record.failed = nil
            record.scriptReady = false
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
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") || UnitTestHostDelegate.isUnitTestHost {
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

    /// Once at launch: the Confirm / Cancel buttons on the partner's request,
    /// and who answers them.
    static func prepare() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") || UnitTestHostDelegate.isUnitTestHost { return }
        #endif
        let center = UNUserNotificationCenter.current()
        let confirm = UNNotificationAction(identifier: confirmAction, title: String(localized: "Confirm"), options: [])
        let decline = UNNotificationAction(identifier: declineAction, title: String(localized: "Cancel"), options: [])
        center.setNotificationCategories([UNNotificationCategory(identifier: askCategory, actions: [confirm, decline], intentIdentifiers: [])])
        center.delegate = handler
    }

    /// "Xiaolu wants to make “Three Rainy Days” into a film", with Confirm and Cancel.
    static func postAsk(_ job: FilmJob) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") || UnitTestHostDelegate.isUnitTestHost { return }
        #endif
        let note = UNMutableNotificationContent()
        note.title = String(format: String(localized: "%1$@ wants to make “%2$@” into a film"), FilmDirector.partnerName, job.title ?? "")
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
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") || UnitTestHostDelegate.isUnitTestHost { return }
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

/// Answers Confirm and Cancel on the partner's request. Every other
/// notification keeps behaving as before: not shown while Moments is in
/// front, a click opens Moments.
final class FilmNotificationHandler: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = response.notification.request.content.userInfo["filmJob"] as? String else { return }
        switch response.actionIdentifier {
        case FilmNotifier.confirmAction:
            await FilmDirector.shared.confirm(job: id)
        case FilmNotifier.declineAction:
            await FilmDirector.shared.decline(job: id)
        default:
            break
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }
}
