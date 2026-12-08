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

    /// The calendar the trip's hours are read in: the photos' own time zone.
    static func calendar(for items: [MediaItem]) -> Calendar {
        calendar(timeZoneOffsetMinutes: items.lazy.compactMap(\.localTimeZoneOffsetMinutes).first)
    }

    /// The same from the first photo's offset that has one. Any thread.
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
                return PhotoStop(id: record.id, date: date, coordinate: point)
            }
            let offset: Int? = ordered.lazy.compactMap(\.localTimeZoneOffsetMinutes).first
            facts[trip] = TripPhotoFacts(stops: stops, timeZoneOffsetMinutes: offset)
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
            return PhotoStop(id: item.id, date: date, coordinate: point)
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
    /// `AIFailure`; the custom model is asked like every other question.
    static func answer(_ prompt: JudgePrompt, engine: ChapterJudgeEngine, settings: AISettings = .load()) async throws -> String {
        switch engine {
        case .rules:
            throw AIFailure(.notSetUp)
        case .onDevice:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, iOS 26.0, *) {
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
            return try await AIService.ask(question(for: prompt), of: endpoint) { request in
                try await AIConnection.judging.data(for: request)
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
}

// MARK: - Running

/// Chapters the model was asked about and gave no answer keep the rules'
/// verdict, say so on the chapters page and are asked again (12-05 review,
/// item 7). Off until the hold-out exam has run both ways (the model
/// answering; the model failing first, then coming back) with the same
/// verdicts; a PR of its own turns it on then. `-MomentsChapterJudgeAsksAgain
/// YES` turns it on for a run. Off, a failure leaves the rules' verdict
/// unmarked, as before.
enum ChapterJudgeMisses {
    static let key = "MomentsChapterJudgeAsksAgain"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

/// Judges the trips that need it, one at a time, and keeps the page told.
@MainActor
@Observable
final class ChapterJudgeRunner {
    /// What the runner asks and where it keeps its book: the app's own, or
    /// a test's.
    struct Tools {
        var engine: @MainActor () -> ChapterJudgeEngine = { ChapterJudgeEngine.current() }
        var answer: @MainActor (JudgePrompt, ChapterJudgeEngine) async throws -> String = { (prompt: JudgePrompt, engine: ChapterJudgeEngine) in
            try await ChapterJudgeModel.answer(prompt, engine: engine)
        }
        var decisions: @MainActor () -> any DecisionStore = { TripAssignmentLocks.store }
        /// Chapters the model missed are marked and asked again (`ChapterJudgeMisses`).
        var asksAgain: @MainActor () -> Bool = { ChapterJudgeMisses.isEnabled }
        /// When Settings › AI last found the setup working.
        var setupWorksAt: @MainActor () -> Date? = { AISettings.setupWorksAt }
        var now: @MainActor () -> Date = { Date.now }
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
    /// With `ChapterJudgeMisses` on, a trip the model gave no answer for
    /// keeps the rules' verdict, marked, and is asked again when that can
    /// help (`ModelMiss`); misses within a minute of the first one share its
    /// time, so they are asked again together, and a later miss or a hold-up
    /// by the setup or the service starts a new one, so a wait the service
    /// asked for counts from then. Once trouble with the setup or the service (a
    /// key, a balance, the network, a busy service) holds up a pass, the
    /// trips after it are not asked: they wait with the same reason, so a
    /// wrong key costs one request, not one for each chapter, and the ones
    /// whose photos haven't changed aren't looked at again. A failure that
    /// can be one trip's own (an answer in the wrong form) holds up the
    /// pass only when the next trip fails the same way; a refusal never
    /// does. Asked again, trips held up go first. Off, or with the rules
    /// alone, a trip marked by an earlier run is judged again once,
    /// unmarked, as before.
    func run(trips: [Trip], places: KnownPlaceBook, found: [FoundPlace], store: LibraryStore? = nil) async {
        let decisions = tools.decisions()
        var book = ChapterJudgeStore.book(defaults: decisions)
        guard book.enabled, !trips.isEmpty else { return }
        // Read before the wait below: a trip deleted meanwhile is not read again.
        let tripIDs: [String] = trips.map(\.id)
        var tripFacts: [String: TripPhotoFacts]?
        if let store {
            tripFacts = await PlacePhotoSource.withSnapshot(from: store) { (tables: ReplicaTables, _: [String]) -> [String: TripPhotoFacts]? in
                ChapterEvidenceBuilder.tripFacts(tables)
            }
            guard !Task.isCancelled else { return }
        }
        let bases = ChapterEvidenceBuilder.bases(places: places, found: found)
        let names = ChapterEvidenceBuilder.privateNames(places: places, found: found)
        let engine = tools.engine()
        let context = Self.contextKey(bases: bases, places: places, engine: engine)
        // With no model, judging with the rules alone takes the marks off.
        let asksAgain = tools.asksAgain() && engine != .rules
        let setupWorksAt = tools.setupWorksAt()
        let now = tools.now
        /// The photos changed, or the model missed it and it is time to ask
        /// again; off, a mark left by an earlier run is taken off once.
        func wanted(_ book: ChapterJudgeBook, _ id: String, _ signature: String) -> Bool {
            if book.needsJudging(id, signature: signature) { return true }
            guard asksAgain else { return book.hasMiss(id) }
            return book.asksAgain(id, now: now(), setupWorksAt: setupWorksAt)
        }

        struct Pending {
            let trip: Trip
            /// Nil when read from the records: read when it is judged.
            let items: [MediaItem]?
            let stops: [PhotoStop]
            let calendar: Calendar
            let signature: String
            /// Asking again, 1 for a trip another's failure held up, 2 for
            /// one that was asked itself; 0 for every other.
            let rank: Int
        }
        var work: [Pending] = []
        for trip in trips {
            // A trip may have gone while the photos were read.
            guard !trip.isDeleted, trip.modelContext != nil else { continue }
            let items: [MediaItem]?
            let stops: [PhotoStop]
            let calendar: Calendar
            if let tripFacts {
                guard let facts = tripFacts[trip.id] else { continue }
                items = nil
                stops = facts.stops
                calendar = ChapterEvidenceBuilder.calendar(timeZoneOffsetMinutes: facts.timeZoneOffsetMinutes)
            } else {
                guard !trip.items.isEmpty else { continue }
                let ordered: [MediaItem] = trip.orderedItems
                items = ordered
                stops = ChapterEvidenceBuilder.stops(of: ordered)
                calendar = ChapterEvidenceBuilder.calendar(for: ordered)
            }
            guard let quick = SegmentEvidence.make(photos: stops, bases: bases, calendar: calendar) else { continue }
            let signature = quick.signature + "|" + context
            guard wanted(book, trip.id, signature) else { continue }
            var rank = 0
            if asksAgain, !book.needsJudging(trip.id, signature: signature), let miss = book.verdicts[trip.id]?.modelMiss {
                rank = miss.heldUp ? 1 : 2
            }
            work.append(Pending(trip: trip, items: items, stops: stops, calendar: calendar, signature: signature, rank: rank))
        }
        book.prune(keeping: Set(tripIDs))
        ChapterJudgeStore.save(book, defaults: decisions)
        guard !work.isEmpty else { return }
        // Newest first: what was just imported is judged first. Asked again,
        // trips a failure held up go before the ones that failed themselves,
        // so one trip's own trouble can't keep the others from being asked.
        work.sort { (a: Pending, b: Pending) -> Bool in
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
        func step() { if pass == current { done += 1 } }

        /// Set once trouble with the setup or the service holds up this pass.
        var heldUp: AIFailure?
        /// Why the trip asked just before gave no answer; nil when it answered.
        var previousMiss: AIFailure?
        /// The time this pass's misses carry: the first miss's, for a minute
        /// (so a long pass doesn't cut a pause short by more than that), and
        /// from a hold-up by the setup or the service on, the hold-up's.
        var missedAt: Date?
        func missTime() -> Date {
            let current = now()
            if let at = missedAt, current.timeIntervalSince(at) < 60 { return at }
            missedAt = current
            return current
        }
        for entry in work {
            guard !Task.isCancelled else { break }
            // The trip may have gone since the first look.
            guard !entry.trip.isDeleted, entry.trip.modelContext != nil else { step(); continue }
            // Held up, a trip whose photos haven't changed keeps its verdict,
            // marked again with the same reason, without its photos being
            // looked at again.
            if let heldUp {
                book = ChapterJudgeStore.book(defaults: decisions)
                if let stored = book.verdicts[entry.trip.id], stored.signature == entry.signature {
                    if book.enabled, stored.verdict.source != .person, wanted(book, entry.trip.id, entry.signature) {
                        book.record(stored.verdict, for: entry.trip.id, signature: entry.signature, now: now(),
                                    missed: heldUp, missedAt: missTime(), heldUp: true)
                        ChapterJudgeStore.save(book, defaults: decisions)
                    }
                    step()
                    continue
                }
            }
            let items: [MediaItem] = entry.items ?? entry.trip.orderedItems
            let photos = ChapterEvidenceBuilder.scenePhotos(of: items)
            // Read before the wait for the scenes, while the photos are known to stand.
            let placeName: String? = ChapterEvidenceBuilder.placeName(of: items)
            // Off the main actor (`scenes` is nonisolated), and in this task,
            // so a judge that is cancelled stops asking Vision.
            let scenes: [[String]] = await ChapterEvidenceBuilder.scenes(photos)
            guard !Task.isCancelled else { break }
            // The trip may have gone while its photos were looked at.
            guard !entry.trip.isDeleted, entry.trip.modelContext != nil,
                  let evidence = SegmentEvidence.make(
                      photos: entry.stops,
                      bases: bases,
                      scenes: scenes,
                      calendar: entry.calendar,
                      placeName: placeName,
                      title: entry.trip.overrideName
                  ) else { step(); continue }
            book = ChapterJudgeStore.book(defaults: decisions)
            var verdict = RuleJudge.judge(evidence, book: book)
            var missed: AIFailure?
            /// The model was asked about this trip itself.
            var asked = false
            if engine != .rules {
                // The request stopped without an answer or a reason.
                var stopped = false
                if let heldUp {
                    // Its photos changed: the rules' verdict is new, the reason the same.
                    missed = heldUp
                } else {
                    asked = true
                    let prompt = JudgePrompt.make(evidence: evidence, book: book, language: ChapterJudgeModel.language, calendar: entry.calendar, privateNames: names)
                    do {
                        let text = try await tools.answer(prompt, engine)
                        if let model = prompt.parse(text) {
                            verdict = RuleJudge.combine(rules: verdict, model: model, evidence: evidence, book: book)
                        } else {
                            missed = AIFailure(.badAnswer)
                        }
                    } catch {
                        // Nil when the request was cancelled.
                        missed = try? AIFailure.reading(error)
                        stopped = missed == nil
                    }
                    if asksAgain, !Task.isCancelled, !stopped {
                        if let missed {
                            MomentsLog.error(.ai, "chapter-judge-missed", error: missed)
                            if ModelMiss.holdsUpThePass(missed, after: previousMiss) {
                                heldUp = missed
                                // The setup's or the service's own say: its wait counts from now.
                                if ModelMiss.holdsUpThePass(missed) { missedAt = now() }
                            }
                        }
                        previousMiss = missed
                    }
                }
                guard !Task.isCancelled else { break }
                guard !entry.trip.isDeleted, entry.trip.modelContext != nil else { step(); continue }
                // Stopped while the pass goes on (its session went away): the
                // trip stays as it was, to be asked next time.
                if asksAgain, stopped { step(); continue }
            }
            // The person may have answered meanwhile; their answer stays.
            book = ChapterJudgeStore.book(defaults: decisions)
            guard book.enabled, wanted(book, entry.trip.id, entry.signature) else { step(); continue }
            if asksAgain, let missed {
                book.record(verdict, for: entry.trip.id, signature: entry.signature, now: now(),
                            missed: missed, missedAt: missTime(), heldUp: !asked)
            } else {
                book.record(verdict, for: entry.trip.id, signature: entry.signature, now: now())
            }
            ChapterJudgeStore.save(book, defaults: decisions)
            step()
        }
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
