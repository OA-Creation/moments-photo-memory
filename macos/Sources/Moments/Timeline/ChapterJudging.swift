import CryptoKit
import Foundation
import MomentsCore
import Observation
import SwiftData
import Vision
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Kinds on the page

extension ChapterType {
    /// The chapter kind a judged trip shows.
    init(kind: ChapterKind) {
        switch kind {
        case .trip, .daily: self = .trip
        case .businessTrip: self = .businessTrip
        case .homeVisit: self = .homeVisit
        case let .custom(label): self = .custom(label)
        }
    }
}

extension ChapterKind {
    /// What the person reads for the kind.
    var label: String {
        self == .daily ? String(localized: "Daily life") : ChapterType(kind: self).label
    }
}

// MARK: - Storage

/// The chapter judge's book (`ChapterJudgeBook`): its settings, what it
/// decided for each trip and what it learned from the person. Kept with the
/// library's decisions, so it travels with backups and never leaves the Mac.
enum ChapterJudgeStore {
    static let key = "moments.chapters.judge"

    /// The decoded book, kept so cards can read it while they draw.
    private static let cache = Cache()

    /// Holds the book with the text it was read from, so a book written
    /// elsewhere (a restored backup, another window) is read again.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        private var book: ChapterJudgeBook?

        func read(_ text: String?) -> ChapterJudgeBook {
            lock.lock()
            defer { lock.unlock() }
            if let book, stored == text { return book }
            let loaded = ChapterJudgeBook.decode(text)
            stored = text
            book = loaded
            return loaded
        }

        func write(_ value: ChapterJudgeBook, text: String) {
            lock.lock()
            book = value
            stored = text
            lock.unlock()
        }
    }

    static func book(defaults: any DecisionStore = TripAssignmentLocks.store) -> ChapterJudgeBook {
        guard defaults === TripAssignmentLocks.store else { return ChapterJudgeBook.decode(defaults.string(forKey: key)) }
        return cache.read(defaults.string(forKey: key))
    }

    static func save(_ book: ChapterJudgeBook, defaults: any DecisionStore = TripAssignmentLocks.store) {
        let text = book.encoded()
        if defaults === TripAssignmentLocks.store { cache.write(book, text: text) }
        defaults.set(text, forKey: key)
    }

    @discardableResult
    static func change(defaults: any DecisionStore = TripAssignmentLocks.store, _ edit: (inout ChapterJudgeBook) -> Void) -> ChapterJudgeBook {
        var book = book(defaults: defaults)
        edit(&book)
        save(book, defaults: defaults)
        return book
    }

    /// The kind a trip shows, or nil while it is a question or not judged.
    static func shownType(for tripID: String) -> ChapterType? {
        book().shownKind(for: tripID).map(ChapterType.init(kind:))
    }
}

// MARK: - Evidence

@MainActor
enum ChapterEvidenceBuilder {
    /// Where the person lives, works and comes from: the places they named,
    /// or, before they named any, the places the photos call home.
    static func bases(places: KnownPlaceBook, found: [FoundPlace]) -> [EvidenceBase] {
        var bases = places.places.compactMap { place -> EvidenceBase? in
            switch place.role {
            case .home, .work, .homeTown: EvidenceBase(role: place.role, name: place.name, centre: place.centre)
            case .formerWork, .notTrip: nil
            }
        }
        if !bases.contains(where: { $0.role == .home || $0.role == .work }) {
            for place in found where place.candidate.isCurrent {
                let role: PlaceRole = place.candidate.suggestedRole == .homeTown ? .homeTown : .home
                bases.append(EvidenceBase(role: role, name: place.name, centre: place.candidate.centre))
            }
        }
        return bases
    }

    /// The names of the person's places, kept out of what a model is sent.
    static func privateNames(places: KnownPlaceBook, found: [FoundPlace]) -> [String] {
        places.places.map(\.name) + found.map(\.name)
    }

    /// The photos to look at for scenes: up to eight, spread over the trip.
    static func scenePhotos(of items: [MediaItem], limit: Int = 8) -> [PhotoStackAnalyzer.PendingPhoto] {
        let stills = items.filter { $0.kind != .video && !$0.isScreenshot && ($0.photosLocalIdentifier != nil || $0.originalBookmarkData != nil) }
        guard !stills.isEmpty else { return [] }
        let step = max(1, stills.count / limit)
        return stride(from: 0, to: stills.count, by: step).prefix(limit).map { index in
            let item = stills[index]
            return PhotoStackAnalyzer.PendingPhoto(id: item.id, photosLocalIdentifier: item.photosLocalIdentifier, bookmark: item.originalBookmarkData)
        }
    }

    /// What each photo shows, in the classifier's words, off the main thread.
    /// Vision runs on its lane (`VisionLane`), never on a task's thread.
    nonisolated static func scenes(_ photos: [PhotoStackAnalyzer.PendingPhoto]) async -> [[String]] {
        var scenes: [[String]] = []
        for photo in photos {
            guard !Task.isCancelled, let image = await PhotoStackAnalyzer.loadImage(photo) else { continue }
            let words: [String] = await VisionLane.run { ChapterEvidenceBuilder.sceneWords(in: image) }
            scenes.append(words)
        }
        return scenes
    }

    /// The classifier's words for one picture, surest first. Blocks while
    /// Vision works: run it on `VisionLane`.
    nonisolated static func sceneWords(in image: CGImage) -> [String] {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        let words = (request.results ?? [])
            .filter { $0.confidence >= 0.3 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(8)
            .map(\.identifier)
        return Array(words)
    }

    /// The calendar the trip's hours are read in: the mode of the photos' own time zones.
    static func calendar(for items: [MediaItem]) -> Calendar {
        calendar(timeZoneOffsetMinutes: modeTimeZoneOffset(of: items.compactMap(\.localTimeZoneOffsetMinutes)))
    }

    /// Most common time zone offset across a stretch's photos.
    nonisolated static func modeTimeZoneOffset(of offsets: [Int]) -> Int? {
        var counts: [Int: Int] = [:]
        for offset in offsets { counts[offset, default: 0] += 1 }
        return counts.max { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }?.key
    }

    /// The same from the given time zone offset. Any thread.
    nonisolated static func calendar(timeZoneOffsetMinutes offset: Int?) -> Calendar {
        var calendar = Calendar.autoupdatingCurrent
        if let offset, let zone = TimeZone(secondsFromGMT: offset * 60) {
            calendar.timeZone = zone
        }
        return calendar
    }

    /// Every trip's photos as the judge's first look reads them
    /// (`orderedItems`, then `stops(of:)` and `calendar(for:)`), by the trip
    /// their relationship points at, from the photo replica's records: every
    /// row, deleted ones and screenshots too, as a trip's `items` lists
    /// them. A trip without photos has no entry. Any thread.
    nonisolated static func tripFacts(_ tables: ReplicaTables) -> [String: TripPhotoFacts] {
        var byTrip: [String: [PhotoRecord]] = [:]
        for (_, record) in tables.recordByRow {
            guard let trip = record.tripRelationID else { continue }
            byTrip[trip, default: []].append(record)
        }
        var facts: [String: TripPhotoFacts] = [:]
        facts.reserveCapacity(byTrip.count)
        for (trip, records) in byTrip {
            let ordered: [PhotoRecord] = records.sorted { (lhs: PhotoRecord, rhs: PhotoRecord) -> Bool in
                (lhs.effectiveCaptureDate ?? .distantPast, lhs.id) < (rhs.effectiveCaptureDate ?? .distantPast, rhs.id)
            }
            let stops: [PhotoStop] = ordered.compactMap { (record: PhotoRecord) -> PhotoStop? in
                guard let date = record.effectiveCaptureDate else { return nil }
                var point: GeoPoint?
                if let latitude = record.latitude, let longitude = record.longitude, latitude != 0 || longitude != 0 {
                    point = GeoPoint(latitude: latitude, longitude: longitude)
                }
                return PhotoStop(
                    id: record.id,
                    date: date,
                    coordinate: point,
                    localDayOrdinal: PhotoStop.dayOrdinal(from: record.localDayKey),
                    timeZoneOffsetMinutes: record.localTimeZoneOffsetMinutes
                )
            }
            let offset: Int? = modeTimeZoneOffset(of: ordered.compactMap(\.localTimeZoneOffsetMinutes))
            let days: Set<String> = Set(ordered.compactMap { (record: PhotoRecord) -> String? in record.isDeleted ? nil : record.dayKey })
            facts[trip] = TripPhotoFacts(stops: stops, timeZoneOffsetMinutes: offset, dayKeys: days)
        }
        return facts
    }

    /// The city the photos were taken in, if they say.
    static func placeName(of items: [MediaItem]) -> String? {
        var counts: [String: Int] = [:]
        let step = max(1, items.count / 400)
        for index in stride(from: 0, to: items.count, by: step) {
            guard let name = KnownPlaceStore.cityName(of: items[index]) else { continue }
            counts[name, default: 0] += 1
        }
        return counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
    }

    static func stops(of items: [MediaItem]) -> [PhotoStop] {
        items.compactMap { item in
            guard let date = item.effectiveCaptureDate else { return nil }
            var point: GeoPoint?
            if let latitude = item.latitude, let longitude = item.longitude, latitude != 0 || longitude != 0 {
                point = GeoPoint(latitude: latitude, longitude: longitude)
            }
            return PhotoStop(
                id: item.id,
                date: date,
                coordinate: point,
                localDayOrdinal: PhotoStop.dayOrdinal(from: item.localDayKey),
                timeZoneOffsetMinutes: item.localTimeZoneOffsetMinutes
            )
        }
    }
}

// MARK: - Model

/// Which model judges, as Settings → AI chose it. Only that one: the
/// on-device choice never falls back to a cloud model.
enum ChapterJudgeEngine: Equatable {
    case onDevice
    case cloud
    /// No model can be used; the rules judge alone.
    case rules

    static func current(settings: AISettings = .load()) -> ChapterJudgeEngine {
        guard settings.enabled else { return .rules }
        switch settings.engine {
        case .onDevice:
            return AppleOnDeviceOrganizer.unavailableReason() == nil ? .onDevice : .rules
        case .cloud:
            return (try? NoteOrganizerFactory.cloudEndpoint(settings: settings).get()) == nil ? .rules : .cloud
        }
    }
}

enum ChapterJudgeModel {
    /// The language the model writes its reason in: the app's own.
    static var language: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        if code.hasPrefix("zh") { return "Simplified Chinese" }
        if code.hasPrefix("de") { return "German" }
        return "English"
    }

    /// The model's answer, as text, for the prompt. Every failure is an
    /// `AIFailure`; the custom model is asked like every other question,
    /// as work that goes on by itself, through the app's throttle
    /// (`AIThrottle`): a slow-down is waited out and the question sent again,
    /// as is a service's passing trouble, up to three times. `beforeSending`
    /// runs right before each request, after any wait, and throws to call it off.
    static func answer(
        _ prompt: JudgePrompt,
        engine: ChapterJudgeEngine,
        settings: AISettings = .load(),
        beforeSending: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws -> String {
        switch engine {
        case .rules:
            throw AIFailure(.notSetUp)
        case .onDevice:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, iOS 26.0, *) {
                try await beforeSending()
                let session = LanguageModelSession(instructions: prompt.system)
                do {
                    return try await session.respond(to: prompt.user).content
                } catch let error as LanguageModelSession.GenerationError {
                    throw AIFailure.onDevice(error)
                }
            }
            #endif
            throw AIFailure(.unavailable)
        case .cloud:
            let endpoint = try NoteOrganizerFactory.cloudEndpoint(settings: settings).get()
            let written: AIQuestion = Self.question(for: prompt)
            return try await AIThrottle.shared.ask(endpoint, .background) {
                try await beforeSending()
                return try await AIService.ask(written, of: endpoint) { (request: URLRequest) async throws -> (Data, URLResponse) in
                    try await AIConnection.judging.data(for: request)
                }
            }
        }
    }

    /// The question for a cloud model: the prompt and the verdict's JSON
    /// shape, a short answer, a minute without a byte back at most.
    static func question(for prompt: JudgePrompt) -> AIQuestion {
        AIQuestion(
            system: prompt.system,
            user: prompt.user,
            schemaJSON: prompt.responseSchemaJSON,
            maxTokens: 1_000,
            timeout: AIConnection.judgingWait
        )
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, iOS 26.0, *)
extension AIFailure {
    /// The on-device model's own errors, read as a service's are: what holds
    /// for every chapter (the model not ready here, too many requests at
    /// once) and what is this chapter's alone (a guardrail, a refusal, a
    /// prompt too long).
    static func onDevice(_ error: LanguageModelSession.GenerationError) -> AIFailure {
        switch error {
        case .assetsUnavailable, .unsupportedLanguageOrLocale:
            return AIFailure(.unavailable)
        case .rateLimited, .concurrentRequests:
            return AIFailure(.rateLimited)
        case .guardrailViolation, .refusal:
            return AIFailure(.refused)
        case .decodingFailure:
            return AIFailure(.badAnswer)
        case .exceededContextWindowSize, .unsupportedGuide:
            return AIFailure(.other)
        @unknown default:
            return AIFailure(.other)
        }
    }
}
#endif

/// One trip's photos as the judge's first look reads them, as plain values.
struct TripPhotoFacts: Sendable, Equatable {
    let stops: [PhotoStop]
    /// The first photo's time zone offset that has one, in photo order.
    let timeZoneOffsetMinutes: Int?
    /// The days a day's memory is written under, of the photos not deleted.
    let dayKeys: Set<String>
}

// MARK: - Running

/// Chapters the model was asked about and gave no answer keep the rules'
/// verdict, say so on the chapters page and are asked again (12-05 review,
/// item 7). On since the hold-out exam extended to chapter kinds
/// (`HoldoutChapterKindsTests`) showed that failing first and recovering
/// reaches the same verdicts and accuracy as an always-healthy model.
/// `-MomentsChapterJudgeAsksAgain NO` turns it off for a run. Off, a failure
/// leaves the rules' verdict unmarked, as before.
enum ChapterJudgeMisses {
    static let key = "MomentsChapterJudgeAsksAgain"

    static var isEnabled: Bool { isEnabled(in: .standard) }

    /// On unless set off, as `-MomentsChapterJudgeAsksAgain NO` does: a launch
    /// argument comes as the text "NO", which `bool(forKey:)` reads as off.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }
}

/// Judges the trips that need it and keeps the page told. A trip's photos
/// are looked at one at a time, newest first, and its question goes as soon
/// as it is ready, as many at once as the service's throttle lets
/// (`AIBatch`, `AIThrottle`); the on-device model is asked one at a time.
@MainActor
@Observable
final class ChapterJudgeRunner {
    /// What the runner asks and where it keeps its book: the app's own, or
    /// a test's.
    struct Tools {
        var engine: @MainActor () -> ChapterJudgeEngine = { ChapterJudgeEngine.current() }
        /// The last one runs right before a request goes, and throws to call it off.
        var answer: @MainActor (JudgePrompt, ChapterJudgeEngine, @escaping @MainActor @Sendable () async throws -> Void) async throws -> String = {
            (prompt: JudgePrompt, engine: ChapterJudgeEngine, beforeSending: @escaping @MainActor @Sendable () async throws -> Void) in
            try await ChapterJudgeModel.answer(prompt, engine: engine, beforeSending: beforeSending)
        }
        /// Chapters asked one at a time: the on-device model, which runs on
        /// this Mac, and the rules alone. A cloud model is asked as its
        /// throttle lets (`-MomentsUITestJudgeOneAtATime`: one at a time
        /// too, as before the throttle, for timing the two).
        var oneAtATime: @MainActor (ChapterJudgeEngine) -> Bool = { (engine: ChapterJudgeEngine) -> Bool in
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-MomentsUITestJudgeOneAtATime") { return true }
            #endif
            return engine != .cloud
        }
        var decisions: @MainActor () -> any DecisionStore = { TripAssignmentLocks.store }
        /// Chapters the model missed are marked and asked again (`ChapterJudgeMisses`).
        var asksAgain: @MainActor () -> Bool = { ChapterJudgeMisses.isEnabled }
        /// When Settings › AI last found the setup working.
        var setupWorksAt: @MainActor () -> Date? = { AISettings.setupWorksAt }
        var now: @MainActor () -> Date = { Date.now }
        /// Whether a chapter is shared, nil while that is not known: from a
        /// chapter not shared for certain, only this person's words go.
        var sharing: @MainActor (ModelContext) -> (String) -> Bool? = { (context: ModelContext) -> (String) -> Bool? in
            ChapterJudgeWords.sharing(context: context)
        }
        /// True when the active cloud plan requires manual user triggers for automatic AI calls.
        var requiresManualTrigger: @MainActor () -> Bool = { AISettings.load().requiresManualTriggerForAutomaticAI }
    }

    /// Trips being judged in this pass, and how many are done.
    private(set) var total = 0
    private(set) var done = 0
    /// Which pass the counts belong to, so a pass that was cancelled and
    /// ends late leaves the newer pass's counts alone.
    private var pass = 0
    private let tools: Tools

    init(tools: Tools = Tools()) {
        self.tools = tools
    }

    var isRunning: Bool { total > 0 && done < total }

    /// What the judge's answers rest on besides the photos: which of the
    /// person's places it measures from, and the model. When these change,
    /// its answers are redone. Places count by id and role, never by where
    /// they are, so a guessed centre that drifts a little redoes nothing,
    /// and the key is hashed, so the book holds no trace of a place. A named
    /// place moved on the map keeps its id: its chapters are redone when
    /// their photos change, not at once.
    static func contextKey(bases: [EvidenceBase], places: KnownPlaceBook, engine: ChapterJudgeEngine) -> String {
        let measured: Set<PlaceRole> = [.home, .work, .homeTown]
        let named = places.places
            .filter { measured.contains($0.role) }
            .map { "\($0.role.rawValue):\($0.id)" }
            .sorted()
        let guessed = bases.count - named.count
        let text = "\(engine)|\(named.joined(separator: ";"))|guessed:\(max(0, guessed))"
        return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Judges every trip that needs it. What to remove or ask about is the
    /// page's to decide afterwards, from the book.
    ///
    /// With `store`, every trip's photos are read from the photo replica's
    /// records off the main thread when it can answer, and only the trips
    /// to judge read their photo models; otherwise every trip's models are
    /// read here, as before.
    ///
    /// Until the model answers once in a pass, the trips are asked one at a
    /// time (`AIBatch`); then as many at once as the service's throttle
    /// lets, the answers taken in turn as they come.
    ///
    /// With `ChapterJudgeMisses` on, a trip the model gave no answer for
    /// keeps the rules' verdict, marked, and is asked again when that can
    /// help (`ModelMiss`); misses within a minute of the first one share its
    /// time, so they are asked again together, and a later miss or a hold-up
    /// by the setup or the service starts a new one, so a wait the service
    /// asked for counts from then. Once trouble with the setup or the service (a
    /// key, a balance, the network, a busy service) holds up a pass, the
    /// trips not asked yet are not asked: they wait with the same reason, so
    /// a wrong key costs one request, not one for each chapter, and the ones
    /// whose photos haven't changed aren't looked at again; those asked
    /// already are taken as they come back. A failure that can be one
    /// trip's own (an answer in the wrong form) holds up the pass only when
    /// the next answer fails the same way; a refusal never does. Asked
    /// again, trips held up go first. Off, or with the rules alone, a trip
    /// marked by an earlier run is judged again once, unmarked, as before.
    ///
    /// The words written on a chapter go along (`ChapterJudgeWords`). When
    /// only they changed, the chapter is asked again after the others, a few
    /// a day (`ChapterJudgeBook.askedForWords`), and keeps its verdict
    /// until the model answers.
    func run(
        trips: [Trip],
        places: KnownPlaceBook,
        found: [FoundPlace],
        store: LibraryStore? = nil,
        manual: Bool = false,
        pruneMissing: Bool = true
    ) async {
        let manualOnly = tools.requiresManualTrigger()
        guard manual || !manualOnly else { return }
        let decisions = tools.decisions()
        var book = ChapterJudgeStore.book(defaults: decisions)
        guard book.enabled, !trips.isEmpty else { return }
        // Read before the wait below: a trip deleted meanwhile is not read again.
        let tripIDs: [String] = trips.map(\.id)
        let modelContext: ModelContext? = trips.lazy.compactMap(\.modelContext).first
        var tripFacts: [String: TripPhotoFacts]?
        if let store {
            tripFacts = await PlacePhotoSource.withSnapshot(from: store) { (tables: ReplicaTables, _: [String]) -> [String: TripPhotoFacts]? in
                ChapterEvidenceBuilder.tripFacts(tables)
            }
            guard !Task.isCancelled else { return }
        }
        let bases = ChapterEvidenceBuilder.bases(places: places, found: found)
        let engine = tools.engine()
        let context = Self.contextKey(bases: bases, places: places, engine: engine)
        let judging = ChapterJudgePass(
            tools: tools,
            decisions: decisions,
            engine: engine,
            // With no model, judging with the rules alone takes the marks off.
            // Under personal coding plans, automatic miss retries stay disabled.
            asksAgain: tools.asksAgain() && engine != .rules && !manualOnly,
            manual: manual,
            setupWorksAt: tools.setupWorksAt(),
            bases: bases,
            names: ChapterEvidenceBuilder.privateNames(places: places, found: found)
        )

        var work: [ChapterJudgePass.Entry] = []
        var unchanged: [ChapterJudgePass.Entry] = []
        for trip in trips {
            // A trip may have gone while the photos were read.
            guard !trip.isDeleted, trip.modelContext != nil else { continue }
            let items: [MediaItem]?
            let stops: [PhotoStop]
            let calendar: Calendar
            let dayKeys: Set<String>
            if let tripFacts {
                guard let facts = tripFacts[trip.id] else { continue }
                items = nil
                stops = facts.stops
                calendar = ChapterEvidenceBuilder.calendar(timeZoneOffsetMinutes: facts.timeZoneOffsetMinutes)
                dayKeys = facts.dayKeys
            } else {
                guard !trip.items.isEmpty else { continue }
                let ordered: [MediaItem] = trip.orderedItems
                items = ordered
                stops = ChapterEvidenceBuilder.stops(of: ordered)
                calendar = ChapterEvidenceBuilder.calendar(for: ordered)
                dayKeys = Set(ordered.compactMap { (item: MediaItem) -> String? in item.deletedAt == nil ? PhotoNoteDay.key(for: item) : nil })
            }
            guard let quick = SegmentEvidence.make(photos: stops, bases: bases, calendar: calendar) else { continue }
            let signature = quick.signature + "|" + context
            var entry = ChapterJudgePass.Entry(trip: trip, items: items, stops: stops, calendar: calendar, dayKeys: dayKeys, signature: signature)
            guard judging.wanted(book, trip.id, signature) else {
                unchanged.append(entry)
                continue
            }
            if judging.asksAgain, !book.needsJudging(trip.id, signature: signature), let miss = book.verdicts[trip.id]?.modelMiss {
                entry.rank = miss.heldUp ? 1 : 2
            }
            work.append(entry)
        }
        if pruneMissing {
            book.prune(keeping: Set(tripIDs))
            ChapterJudgeStore.save(book, defaults: decisions)
        }
        if engine != .rules, let modelContext {
            work += await judging.changedWords(unchanged, context: modelContext)
            guard !Task.isCancelled else { return }
            // A trip may have gone while the words were read.
            work.removeAll { (entry: ChapterJudgePass.Entry) -> Bool in entry.trip.isDeleted || entry.trip.modelContext == nil }
        }
        guard !work.isEmpty else { return }
        // Newest first: what was just imported is judged first. Asked again,
        // trips a failure held up go before the ones that failed themselves,
        // so one trip's own trouble can't keep the others from being asked.
        work.sort { (a: ChapterJudgePass.Entry, b: ChapterJudgePass.Entry) -> Bool in
            if a.rank != b.rank { return a.rank < b.rank }
            return (a.trip.startDate ?? .distantPast) > (b.trip.startDate ?? .distantPast)
        }

        pass &+= 1
        let current = pass
        total = work.count
        done = 0
        defer {
            if pass == current { total = 0; done = 0 }
        }
        await judging.judge(work, oneAtATime: tools.oneAtATime(engine)) { [weak self] in
            guard let self, self.pass == current else { return }
            self.done += 1
        }
    }
}

/// One pass of the chapter judge (`ChapterJudgeRunner.run`): the trips it
/// judges, what it met on the way, and what it records. Answers are taken
/// in turn as they come back, so "the chapter before" is the one answered
/// just before.
@MainActor
private final class ChapterJudgePass {
    /// A trip to judge, as the first look read it.
    struct Entry {
        let trip: Trip
        /// Nil when read from the records: read when it is judged.
        let items: [MediaItem]?
        let stops: [PhotoStop]
        let calendar: Calendar
        let dayKeys: Set<String>
        let signature: String
        /// Asking again, 1 for a trip another's failure held up, 2 for
        /// one that was asked itself, 3 for one whose words changed; 0 for
        /// every other.
        var rank = 0
        /// Asked again only because the words written on it changed.
        var forWords: Bool { rank == 3 }
    }

    /// A trip made ready to ask: what its photos show, the rules' verdict,
    /// and the question for the model, when there is a model to ask.
    struct Question: Sendable {
        let evidence: SegmentEvidence
        let rules: ChapterVerdict
        let prompt: JudgePrompt?
        /// Of the words in the prompt; nil when they could not be read.
        let wordsKey: String?
        /// Its place in the pass's work.
        var index = 0
    }

    let asksAgain: Bool
    private let manual: Bool
    private let tools: ChapterJudgeRunner.Tools
    private let decisions: any DecisionStore
    private let engine: ChapterJudgeEngine
    private let setupWorksAt: Date?
    private let bases: [EvidenceBase]
    private let names: [String]
    private var work: [Entry] = []
    private var step: @MainActor () -> Void = {}

    /// Set once trouble with the setup or the service holds up this pass:
    /// the first such answer's reason.
    private var heldUp: AIFailure?
    /// Why the chapter answered just before gave no answer; nil when it answered.
    private var previousMiss: AIFailure?
    /// The time this pass's misses carry: the first miss's, for a minute
    /// (so a long pass doesn't cut a pause short by more than that), and
    /// from a hold-up by the setup or the service on, the hold-up's.
    private var missedAt: Date?

    init(
        tools: ChapterJudgeRunner.Tools,
        decisions: any DecisionStore,
        engine: ChapterJudgeEngine,
        asksAgain: Bool,
        manual: Bool = false,
        setupWorksAt: Date?,
        bases: [EvidenceBase],
        names: [String]
    ) {
        self.tools = tools
        self.decisions = decisions
        self.engine = engine
        self.asksAgain = asksAgain
        self.manual = manual
        self.setupWorksAt = setupWorksAt
        self.bases = bases
        self.names = names
    }

    /// The photos changed, or the model missed it and it is time to ask
    /// again; off, a mark left by an earlier run is taken off once.
    /// An explicit manual pass judges any chapter the person did not already
    /// decide by hand.
    func wanted(_ book: ChapterJudgeBook, _ id: String, _ signature: String) -> Bool {
        if manual {
            return book.verdicts[id]?.verdict.source != .person
        }
        if book.needsJudging(id, signature: signature) { return true }
        guard asksAgain else { return book.hasMiss(id) }
        return book.asksAgain(id, now: tools.now(), setupWorksAt: setupWorksAt)
    }

    /// The trips whose words changed since the model judged them, as many as
    /// may be asked again today, newest first.
    func changedWords(_ entries: [Entry], context: ModelContext) async -> [Entry] {
        let shared: (String) -> Bool? = tools.sharing(context)
        let newestFirst: [Entry] = entries.filter { stands($0.trip) }.sorted { (a: Entry, b: Entry) -> Bool in
            (a.trip.startDate ?? .distantPast, a.trip.id) > (b.trip.startDate ?? .distantPast, b.trip.id)
        }
        let chapters: [ChapterJudgeWords.Chapter] = newestFirst.compactMap { (entry: Entry) -> ChapterJudgeWords.Chapter? in
            guard let isShared = shared(entry.trip.id) else { return nil }
            return ChapterJudgeWords.Chapter(id: entry.trip.id, isShared: isShared, dayKeys: entry.dayKeys)
        }
        guard !chapters.isEmpty, let words = await ChapterJudgeWords.readInBackground(chapters, container: context.container) else { return [] }
        let keys: [(id: String, key: String)] = chapters.map { (id: $0.id, key: ChapterJudgeWords.key(words[$0.id])) }
        let ids: Set<String> = Set(ChapterJudgeStore.book(defaults: decisions).askedForWords(keys, now: tools.now()))
        return newestFirst.filter { stands($0.trip) && ids.contains($0.trip.id) }.map { (entry: Entry) -> Entry in
            var again = entry
            again.rank = 3
            return again
        }
    }

    /// A trip's words as they are now; nil when they could not be read, or
    /// sharing stopped or started meanwhile.
    private func words(of entry: Entry) async -> ChapterWords? {
        guard let context = entry.trip.modelContext else { return nil }
        let id: String = entry.trip.id
        let isShared: Bool? = tools.sharing(context)(id)
        // Asked only for the words: not with half of them.
        if entry.forWords, isShared == nil { return nil }
        let chapter = ChapterJudgeWords.Chapter(id: id, isShared: isShared ?? false, dayKeys: entry.dayKeys)
        guard let found = await ChapterJudgeWords.readInBackground([chapter], container: context.container),
              tools.sharing(context)(id) == isShared else { return nil }
        return found[id] ?? ChapterWords()
    }

    /// Judges `work` in its order, calling `step` once for each trip.
    func judge(_ work: [Entry], oneAtATime: Bool, step: @escaping @MainActor () -> Void) async {
        self.work = work
        self.step = step
        await AIBatch.run(
            count: work.count,
            oneAtATime: oneAtATime,
            prepare: { (index: Int) async -> Question? in
                await self.prepare(index)
            },
            ask: { (question: Question) async throws -> ChapterVerdict? in
                try await self.ask(question)
            },
            answered: { (index: Int, question: Question, result: Result<ChapterVerdict?, any Error>) -> AIBatch.Next in
                self.answered(index, question, result)
            },
            notAsked: { (index: Int, question: Question?) in
                await self.notAsked(index, question)
            }
        )
    }

    private func stands(_ trip: Trip) -> Bool {
        !trip.isDeleted && trip.modelContext != nil
    }

    /// Makes trip `index` ready to ask. Nil when it went meanwhile, or its
    /// photos say nothing: it is done with.
    private func prepare(_ index: Int) async -> Question? {
        var question = await question(for: work[index], asking: engine != .rules)
        question?.index = index
        if question == nil { step() }
        return question
    }

    /// What a trip's photos show (looked at off the main thread), the rules'
    /// verdict, and, `asking`, the question for the model.
    private func question(for entry: Entry, asking: Bool) async -> Question? {
        // The trip may have gone since the first look.
        guard stands(entry.trip) else { return nil }
        let items: [MediaItem] = entry.items ?? entry.trip.orderedItems
        let photos = ChapterEvidenceBuilder.scenePhotos(of: items)
        // Read before the wait for the scenes, while the photos are known to stand.
        let placeName: String? = ChapterEvidenceBuilder.placeName(of: items)
        // Off the main actor (`scenes` is nonisolated), and in this task,
        // so a judge that is cancelled stops asking Vision.
        let scenes: [[String]] = await ChapterEvidenceBuilder.scenes(photos)
        guard !Task.isCancelled, stands(entry.trip) else { return nil }
        let words: ChapterWords? = asking ? await self.words(of: entry) : nil
        guard !Task.isCancelled, words != nil || !entry.forWords else { return nil }
        // The trip may have gone while its photos were looked at.
        guard stands(entry.trip),
              let evidence = SegmentEvidence.make(
                  photos: entry.stops,
                  bases: bases,
                  scenes: scenes,
                  calendar: entry.calendar,
                  placeName: placeName,
                  title: entry.trip.overrideName
              ) else { return nil }
        let book = ChapterJudgeStore.book(defaults: decisions)
        let prompt: JudgePrompt? = asking
            ? JudgePrompt.make(evidence: evidence, book: book, language: ChapterJudgeModel.language, calendar: entry.calendar, privateNames: names, words: words ?? ChapterWords())
            : nil
        return Question(evidence: evidence, rules: RuleJudge.judge(evidence, book: book), prompt: prompt, wordsKey: words.map { ChapterJudgeWords.key($0) })
    }

    /// Right before a request goes, which can be long after the question was
    /// made ready: when the trip went, or its words are no longer the ones in
    /// the question (deleted, changed, no longer shared), it is called off,
    /// and the trip stays as it was for the next pass.
    private func readyToSend(_ question: Question) async throws {
        let entry = work[question.index]
        guard stands(entry.trip) else { throw CancellationError() }
        if let key = question.wordsKey {
            guard let words = await words(of: entry), ChapterJudgeWords.key(words) == key else { throw CancellationError() }
        }
        guard !Task.isCancelled, stands(entry.trip) else { throw CancellationError() }
        guard entry.forWords else { return }
        let id: String = entry.trip.id
        ChapterJudgeStore.change(defaults: decisions) { $0.noteAskedForWords([id], now: tools.now()) }
    }

    /// The model's verdict; nil with nothing to ask (the rules alone). An
    /// answer that names no kind on the list is a failure (`.badAnswer`), so
    /// the batch doesn't take it for a sign that the setup works (`AIBatch`):
    /// two in a row cost two requests, as one at a time.
    private func ask(_ question: Question) async throws -> ChapterVerdict? {
        guard let prompt = question.prompt else { return nil }
        let text = try await tools.answer(prompt, engine) { [self] () async throws -> Void in
            try await readyToSend(question)
        }
        guard let model = prompt.parse(text) else { throw AIFailure(.badAnswer) }
        return model
    }

    /// An answer, or why there is none, as it comes back.
    private func answered(_ index: Int, _ question: Question, _ result: Result<ChapterVerdict?, any Error>) -> AIBatch.Next {
        let entry = work[index]
        var verdict = question.rules
        var missed: AIFailure?
        // The request stopped without an answer or a reason.
        var stopped = false
        switch result {
        case .success(let model):
            if let model {
                let book = ChapterJudgeStore.book(defaults: decisions)
                verdict = RuleJudge.combine(rules: verdict, model: model, evidence: question.evidence, book: book)
            }
        case .failure(let error):
            // Nil when the request was cancelled.
            missed = try? AIFailure.reading(error)
            stopped = missed == nil
        }
        /// The model was asked about this trip itself.
        let asked = question.prompt != nil
        let stopsOnHoldUp = asksAgain || manual
        if stopsOnHoldUp, asked, !stopped {
            if let missed {
                MomentsLog.error(.ai, "chapter-judge-missed", error: missed)
                if heldUp == nil, ModelMiss.holdsUpThePass(missed, after: previousMiss) {
                    heldUp = missed
                    // The setup's or the service's own say: its wait counts from now.
                    if asksAgain, ModelMiss.holdsUpThePass(missed) { missedAt = tools.now() }
                }
            }
            previousMiss = missed
        }
        defer { step() }
        let next: AIBatch.Next = heldUp == nil ? .goOn : .stop
        // The trip may have gone while it was asked.
        guard stands(entry.trip) else { return next }
        // Stopped while the pass goes on (its session went away): the
        // trip stays as it was, to be asked next time.
        if stopsOnHoldUp, stopped { return next }
        // Asked only for its words and not answered: the verdict there is stays.
        if entry.forWords, missed != nil || stopped { return next }
        record(verdict, for: entry, missed: missed, asked: asked, wordsKey: question.wordsKey)
        return next
    }

    /// A trip the pass did not ask, held up by trouble with the setup or the
    /// service. One whose photos haven't changed keeps its verdict, marked
    /// again with the same reason, without its photos being looked at
    /// again; one whose photos changed is given the rules' verdict, marked.
    private func notAsked(_ index: Int, _ question: Question?) async {
        let entry = work[index]
        defer { step() }
        guard asksAgain, let heldUp, stands(entry.trip) else { return }
        if markAgain(entry, heldUp) { return }
        var ready = question
        if ready == nil { ready = await self.question(for: entry, asking: false) }
        guard let ready, !Task.isCancelled, stands(entry.trip) else { return }
        record(ready.rules, for: entry, missed: heldUp, asked: false)
    }

    /// True when the trip's photos haven't changed since its verdict, which
    /// is marked again with `heldUp` when the trip still wants judging.
    private func markAgain(_ entry: Entry, _ heldUp: AIFailure) -> Bool {
        var book = ChapterJudgeStore.book(defaults: decisions)
        guard let stored = book.verdicts[entry.trip.id], stored.signature == entry.signature else { return false }
        if book.enabled, stored.verdict.source != .person, wanted(book, entry.trip.id, entry.signature) {
            book.record(stored.verdict, for: entry.trip.id, signature: entry.signature, now: tools.now(),
                        missed: heldUp, missedAt: missTime(), heldUp: true)
            ChapterJudgeStore.save(book, defaults: decisions)
        }
        return true
    }

    /// Records a verdict, with the switch on and no answer, marked.
    private func record(_ verdict: ChapterVerdict, for entry: Entry, missed: AIFailure?, asked: Bool, wordsKey: String? = nil) {
        // The person may have answered meanwhile; their answer stays.
        var book = ChapterJudgeStore.book(defaults: decisions)
        let id: String = entry.trip.id
        let standsAsAsked: Bool = entry.forWords && book.verdicts[id].map { $0.verdict.source != .person && $0.signature == entry.signature } == true
        guard book.enabled, standsAsAsked || wanted(book, id, entry.signature) else { return }
        // On a manual personal-plan pass without automatic retries, a failed
        // request must not downgrade an existing verdict (such as `.model`) to `.rules`.
        if manual, missed != nil, !asksAgain, book.verdicts[entry.trip.id] != nil {
            return
        }
        if asksAgain, let missed {
            book.record(verdict, for: entry.trip.id, signature: entry.signature, now: tools.now(),
                        missed: missed, missedAt: missTime(), heldUp: !asked)
        } else {
            book.record(verdict, for: id, signature: entry.signature, now: tools.now(),
                        wordsKey: missed == nil ? wordsKey : nil, forWords: entry.forWords)
        }
        ChapterJudgeStore.save(book, defaults: decisions)
    }

    private func missTime() -> Date {
        let current = tools.now()
        if let at = missedAt, current.timeIntervalSince(at) < 60 { return at }
        missedAt = current
        return current
    }
}

// MARK: - Evidence for a decision

@MainActor
enum ChapterJudgeEvidence {
    /// The facts about a trip, for remembering what the person decided.
    static func evidence(of trip: Trip, places: KnownPlaceBook, found: [FoundPlace]) -> SegmentEvidence? {
        let items = trip.orderedItems
        return SegmentEvidence.make(
            photos: ChapterEvidenceBuilder.stops(of: items),
            bases: ChapterEvidenceBuilder.bases(places: places, found: found),
            calendar: ChapterEvidenceBuilder.calendar(for: items),
            placeName: ChapterEvidenceBuilder.placeName(of: items),
            title: trip.overrideName
        )
    }
}
