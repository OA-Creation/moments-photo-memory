import Foundation
import MomentsCore
import SwiftData

/// Review item 16 in the app: an import's photos of a trip already in
/// Moments go into that trip's chapter, wherever `SameTripJoin` places them.
/// The photos are always imported; only their chapter changes.
///
/// An import saves its photos in chapters of its own, exactly as without
/// this. Then, queued with the chapter edits (`BackgroundTripEdits`), its
/// chapters are judged against the chapters as they are at that moment
/// (`joinNewChapters`), so an edit the person makes while a big import runs
/// is never overtaken:
///
/// - A chapter nobody touched (`TripRegrouping.isTouched`) takes the photos
///   in. The import's summary says so with Undo, which gives them back the
///   chapter the import made (`undo(_:context:defaults:)`).
/// - A chapter the person touched is not changed behind their back: the
///   photos stay in the import's chapter, and the touched chapter offers them
///   ("N new photos from these days · Move them here / No thanks", `offers`).
///   Move them here keeps its name, memories and cover and can be undone; No
///   thanks stops offering these photos. A chapter whose dates the person set
///   is offered only the photos taken on those days.
/// - A chapter from the other person's Mac never takes them, nor asks.
///
/// Folder imports and the Apple Photos imports the person starts do this;
/// the photos Moments adds from Apple Photos by itself keep their own rule
/// (`PhotosImporter.canReuseExistingTrip`). On since the two-batch exam
/// (`HoldoutTwoBatchTests`) showed that joining only raises the scores; it
/// stays on only while that exam passes. `-MomentsJoinsSameTrip NO` turns it
/// off for a run.
enum SameTripImport {
    static let switchKey = "MomentsJoinsSameTrip"

    static var isOn: Bool { isOn(in: .standard) }

    /// On unless set off, as `-MomentsJoinsSameTrip NO` does: a launch
    /// argument comes as the text "NO", which `bool(forKey:)` reads as off.
    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: switchKey) == nil || defaults.bool(forKey: switchKey)
    }

    /// Library decisions: the chapters whose dates the person set, whether
    /// the ones set before Moments kept them were read from the correction
    /// log, and the photos offered on touched chapters.
    static let datesByHandKey = "moments.trip.datesByHand"
    static let datesByHandFromLogKey = "moments.trip.datesByHand.fromLog"
    static let offersKey = "moments.trip.newPhotoOffers"

    /// What an import needs besides the store, taken when it starts.
    struct Setting {
        /// Sharing on this Mac: a shared chapter counts as touched.
        var sharing = TripRegrouping.Sharing()
        /// Where covers, photos placed by hand, dates set by hand and the
        /// offers are kept.
        var decisions: any DecisionStore = TripAssignmentLocks.store
        /// The correction log (`TripCorrectionLog`), read once for the
        /// chapters whose dates the person set before Moments kept them;
        /// nil reads none.
        var correctionLog: URL?
    }

    @MainActor
    static func setting(context: ModelContext) -> Setting {
        Setting(
            sharing: SharingController.sharingOnThisMac(context: context),
            correctionLog: TripCorrectionRecorder.log.fileURL
        )
    }

    // MARK: - After an import

    /// Every chapter an import made (`made`), with its new photos (`isNew`)
    /// that carry a date of their own: a photo dated only by its file says
    /// nothing about the trip, so it stays where the import put it. A
    /// chapter of such photos only is listed too, without photos, so it is
    /// never taken for a chapter already in Moments.
    static func newChapters(
        _ plan: OrganizedImportPlan,
        made: (String) -> Bool,
        isNew: (String) -> Bool = { (_: String) -> Bool in true }
    ) -> [SameTripJoin.NewChapter] {
        var byTrip: [String: [PhotoStop]] = [:]
        for media in plan.media {
            let metadata: ImportedMediaMetadata = media.metadata
            guard let tripID = media.tripID, made(tripID), isNew(metadata.id), metadata.captureDateSource != .fileDateFallback else { continue }
            var place: GeoPoint?
            if let latitude = metadata.latitude, let longitude = metadata.longitude {
                place = GeoPoint(latitude: latitude, longitude: longitude)
            }
            byTrip[tripID, default: []].append(PhotoStop(id: metadata.id, date: metadata.exactCaptureDate ?? metadata.captureDate, coordinate: place))
        }
        return plan.trips.compactMap { (trip: OrganizedTrip) -> SameTripJoin.NewChapter? in
            guard made(trip.id) else { return nil }
            return SameTripJoin.NewChapter(id: trip.id, name: trip.name, photos: byTrip[trip.id] ?? [])
        }
    }

    /// Once an import's photos are saved: its chapters of a trip already in
    /// Moments go to that trip's chapter, after the chapter edits queued
    /// before (`BackgroundTripEdits`). Returns what the summary says and Undo
    /// needs.
    @MainActor
    static func joinNewChapters(
        _ chapters: [SameTripJoin.NewChapter],
        container: ModelContainer,
        setting: Setting,
        configuration: ImportConfiguration
    ) async -> [SameTripJoin.Joined] {
        guard chapters.contains(where: { (chapter: SameTripJoin.NewChapter) -> Bool in !chapter.photos.isEmpty }) else { return [] }
        let rules = SameTripJoin.Rules(
            maximumTimeGap: configuration.maximumTimeGap,
            maximumTripDistanceMeters: configuration.maximumTripDistanceMeters,
            home: configuration.homeCoordinate,
            awayRadiusMeters: TripSegmenter().awayRadiusMeters
        )
        // The worker reads the store: whatever the main context still holds
        // goes there first.
        if container.mainContext.hasChanges { container.mainContext.saveOrReport() }
        var setting: Setting = setting
        setting.sharing = sharing(
            setting.sharing,
            now: SharingController.sharingOnThisMac(context: container.mainContext),
            made: chapters.map(\.id)
        )
        let taken: Setting = setting
        return await BackgroundTripEdits.run(container: container) { (context: ModelContext) -> [SameTripJoin.Joined] in
            joinNewChapters(chapters, context: context, setting: taken, rules: rules)
        }
    }

    /// The sharing an import's chapters are judged with: as it was when the
    /// import started, and a chapter shared since counts as shared too.
    /// Sharing everything shares the import's own chapters as well, as they
    /// come: those stay the import's to judge. One the person shared by hand
    /// is theirs.
    static func sharing(_ taken: TripRegrouping.Sharing, now: TripRegrouping.Sharing, made: [String]) -> TripRegrouping.Sharing {
        var sharing: TripRegrouping.Sharing = taken
        var shared: Set<String> = now.tripIDs
        if now.sharesEverything { shared.subtract(made) }
        sharing.tripIDs.formUnion(shared)
        sharing.friendsTripIDs.formUnion(now.friendsTripIDs)
        sharing.receivesShares = sharing.receivesShares || now.receivesShares
        return sharing
    }

    /// The import's chapters judged against the chapters in `context` as
    /// they are now, and saved. A chapter of the import the person touched
    /// meanwhile, and its photos they moved or placed by hand, stay as they
    /// are. A joined chapter's dates, when it has some, widen to hold its new
    /// photos; a chapter of the import left without photos goes, and one
    /// left with some keeps their dates. Touched chapters are asked instead
    /// (`offers`).
    static func joinNewChapters(
        _ chapters: [SameTripJoin.NewChapter],
        context: ModelContext,
        setting: Setting,
        rules: SameTripJoin.Rules,
        now: Date = .now
    ) -> [SameTripJoin.Joined] {
        guard !chapters.isEmpty else { return [] }
        let decisions: any DecisionStore = setting.decisions
        if let log = setting.correctionLog { readDatesByHand(fromLog: log, defaults: decisions) }
        let trips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        guard trips.count > 1 else { return [] }
        let tripByID: [String: Trip] = Dictionary(
            trips.map { (trip: Trip) -> (String, Trip) in (trip.id, trip) },
            uniquingKeysWith: { (first: Trip, _: Trip) -> Trip in first }
        )
        let locked: Set<String> = TripAssignmentLocks.lockedIDs(defaults: decisions)
        let covered = Set(TripCoverChoice.decode(decisions.string(forKey: TripCoverChoice.defaultsKey) ?? "").keys)
        let byHand: Set<String> = datesByHand(defaults: decisions)
        let tripScope: String = NoteMemoryScope.trip.rawValue
        let memories: [CollectionMemory] = (try? context.fetch(FetchDescriptor<CollectionMemory>(
            predicate: #Predicate { $0.scopeRaw == tripScope }
        ))) ?? []
        let remembered = Set(memories.map(\.scopeKey))
        func isTouched(_ trip: Trip, _ items: [MediaItem]) -> Bool {
            TripRegrouping.isTouched(trip, items: items, remembered: remembered, covered: covered, locked: locked, sharing: setting.sharing)
        }

        // The import's chapters as they are now: still there and untouched,
        // with their photos still in them, not deleted, not placed by hand.
        let itemByID: [String: MediaItem] = Dictionary(
            ChunkedFetch.items(withIDs: chapters.flatMap { (chapter: SameTripJoin.NewChapter) -> [String] in chapter.photos.map(\.id) }, context: context)
                .map { (item: MediaItem) -> (String, MediaItem) in (item.id, item) },
            uniquingKeysWith: { (first: MediaItem, _: MediaItem) -> MediaItem in first }
        )
        var judged: [(chapter: SameTripJoin.NewChapter, trip: Trip, items: [MediaItem], photos: [PhotoStop])] = []
        for chapter in chapters {
            guard let trip = tripByID[chapter.id] else { continue }
            let items: [MediaItem] = trip.items
            guard !isTouched(trip, items) else { continue }
            let photos: [PhotoStop] = chapter.photos.filter { (photo: PhotoStop) -> Bool in
                guard let item = itemByID[photo.id] else { return false }
                return isLive(item) && !locked.contains(item.id) && chapterID(of: item) == chapter.id
            }
            if !photos.isEmpty { judged.append((chapter: chapter, trip: trip, items: items, photos: photos)) }
        }
        guard !judged.isEmpty else { return [] }

        // The chapters already there near these photos' days.
        let newIDs = Set(chapters.map(\.id))
        let spans: [(start: Date, end: Date)] = judged.compactMap { (entry: (chapter: SameTripJoin.NewChapter, trip: Trip, items: [MediaItem], photos: [PhotoStop])) -> (start: Date, end: Date)? in
            span(of: entry.photos.map(\.date))
        }
        var candidates: [SameTripJoin.Chapter] = []
        for trip in trips where !newIDs.contains(trip.id) {
            var items: [MediaItem]?
            var start: Date? = trip.startDate
            var end: Date? = trip.endDate
            if start == nil || end == nil {
                let all: [MediaItem] = trip.items
                items = all
                let held: (start: Date, end: Date)? = span(of: all.filter(isLive).compactMap(\.effectiveCaptureDate))
                start = start ?? held?.start
                end = end ?? held?.end
            }
            guard let start, let end else { continue }
            let isNear: Bool = spans.contains { (span: (start: Date, end: Date)) -> Bool in
                !(max(rules.maximumTimeGap, rules.farTimeGap) < SameTripJoin.timeBetween(span.start, span.end, start, end))
            }
            guard isNear else { continue }
            let theirItems: [MediaItem] = items ?? trip.items
            var daysByHand: ClosedRange<String>?
            if byHand.contains(trip.id), let first = trip.startDate, let last = trip.endDate {
                let cal = Self.chapterCalendar(for: theirItems)
                let firstDay: String = TripEdits.dayKey(first, calendar: cal)
                let lastDay: String = TripEdits.dayKey(last, calendar: cal)
                if !(lastDay < firstDay) { daysByHand = firstDay...lastDay }
            }
            candidates.append(SameTripJoin.Chapter(
                id: trip.id,
                start: start,
                end: end,
                places: SameTripJoin.thinned(theirItems.filter(isLive).compactMap(coordinate)),
                isTouched: isTouched(trip, theirItems),
                daysByHand: daysByHand,
                isTheOtherPersons: TripRegrouping.isReceived(theirItems) || (setting.sharing.receivesShares && theirItems.isEmpty)
            ))
        }
        guard !candidates.isEmpty else { return [] }

        var joined: [SameTripJoin.Joined] = []
        var asks: [String: [String: [String]]] = [:]
        var emptied: [Trip] = []
        for entry in judged {
            var days: [String: String] = [:]
            for photo in entry.photos {
                if let item = itemByID[photo.id], let day = TripEdits.dayKey(item) { days[photo.id] = day }
            }
            let placement: SameTripJoin.Placement = SameTripJoin.placement(for: entry.photos, among: candidates, rules: rules, days: days)
            if !placement.asks.isEmpty { asks[entry.chapter.id] = placement.asks }
            guard !placement.joins.isEmpty else { continue }
            let dateOf: [String: Date] = Dictionary(
                entry.photos.map { (photo: PhotoStop) -> (String, Date) in (photo.id, photo.date) },
                uniquingKeysWith: { (first: Date, _: Date) -> Date in first }
            )
            var moved: Set<String> = []
            for chapterID in placement.joins.keys.sorted() {
                guard let chapter = tripByID[chapterID] else { continue }
                let items: [MediaItem] = (placement.joins[chapterID] ?? []).compactMap { (id: String) -> MediaItem? in itemByID[id] }
                guard !items.isEmpty else { continue }
                let startBefore: Date? = chapter.startDate
                let endBefore: Date? = chapter.endDate
                TripEdits.relink(items, to: chapter)
                for item in items {
                    item.tripID = chapter.id
                    item.updatedAt = now
                }
                // Dates it has widen to hold them; without dates, its photos
                // give it its dates, the new ones among them.
                if let held = span(of: items.compactMap { (item: MediaItem) -> Date? in dateOf[item.id] }) {
                    if let start = chapter.startDate, held.start < start { chapter.startDate = held.start }
                    if let end = chapter.endDate, end < held.end { chapter.endDate = held.end }
                }
                // Not `updatedBy`: nobody touched it.
                chapter.updatedAt = now
                moved.formUnion(items.map(\.id))
                joined.append(SameTripJoin.Joined(
                    chapterID: chapter.id,
                    chapterName: chapter.effectiveName,
                    photoIDs: items.map(\.id),
                    ownChapterID: entry.chapter.id,
                    ownChapterName: entry.chapter.name,
                    startBefore: startBefore,
                    endBefore: endBefore,
                    startAfter: chapter.startDate,
                    endAfter: chapter.endDate
                ))
            }
            // The import's chapter: without the photos that left it; gone
            // when none is left.
            let left: [MediaItem] = entry.items.filter { (item: MediaItem) -> Bool in !moved.contains(item.id) }
            if left.isEmpty {
                emptied.append(entry.trip)
            } else if let held = span(of: left.filter(isLive).compactMap(\.effectiveCaptureDate)) {
                entry.trip.startDate = held.start
                entry.trip.endDate = held.end
            }
        }
        if !asks.isEmpty { addOffers(asks, context: context, defaults: decisions) }
        // Saved before the deletes, so they cannot take the photos' new
        // chapters along (as `TripEdits.merge`). A failed save keeps the
        // changes here, and the worker's caller makes them again elsewhere.
        guard context.saveOrReport(), !emptied.isEmpty else { return joined }
        for trip in emptied { context.delete(trip) }
        // The joins are saved: when only the deletes are not, the emptied
        // chapters stay, empty, and the joins keep their Undo, which puts
        // the photos back in them.
        if !context.saveOrReport() { context.rollback() }
        return joined
    }

    // MARK: - Undo on the import's summary

    /// Queues `undo` after the chapter edits before it; done once the
    /// returned task is.
    @MainActor
    @discardableResult
    static func undoLater(
        _ joined: [SameTripJoin.Joined],
        container: ModelContainer,
        defaults: any DecisionStore = TripAssignmentLocks.store
    ) -> Task<Void, Never>? {
        guard !joined.isEmpty else { return nil }
        // The worker reads the store: whatever the main context still holds
        // goes there first.
        if container.mainContext.hasChanges { container.mainContext.saveOrReport() }
        return BackgroundTripEdits.perform(container: container) { (context: ModelContext) -> Void in
            undo(joined, context: context, defaults: defaults)
        }
    }

    /// The photos these joins put into chapters already there go back to the
    /// chapters the imports made, made again where they went. Photos moved
    /// since, or placed by hand, stay. A joined chapter whose dates nobody
    /// changed since gets back the dates it had.
    static func undo(_ joined: [SameTripJoin.Joined], context: ModelContext, defaults: any DecisionStore = TripAssignmentLocks.store) {
        guard !joined.isEmpty else { return }
        var tripByID: [String: Trip] = Dictionary(
            ((try? context.fetch(FetchDescriptor<Trip>())) ?? []).map { (trip: Trip) -> (String, Trip) in (trip.id, trip) },
            uniquingKeysWith: { (first: Trip, _: Trip) -> Trip in first }
        )
        let locked: Set<String> = TripAssignmentLocks.lockedIDs(defaults: defaults)
        let now = Date()
        var back: [String: [MediaItem]] = [:]
        for record in joined {
            for item in ChunkedFetch.items(withIDs: record.photoIDs, context: context) {
                guard chapterID(of: item) == record.chapterID, !locked.contains(item.id) else { continue }
                back[record.ownChapterID, default: []].append(item)
            }
        }
        var made: Set<String> = []
        for record in joined where made.insert(record.ownChapterID).inserted {
            guard let items = back[record.ownChapterID], !items.isEmpty else { continue }
            let own: Trip
            if let existing = tripByID[record.ownChapterID] {
                own = existing
            } else {
                own = Trip(id: record.ownChapterID, name: record.ownChapterName, updatedAt: now, suggestionStatusRaw: "suggestion")
                context.insert(own)
                tripByID[own.id] = own
            }
            TripEdits.relink(items, to: own)
            for item in items {
                item.tripID = own.id
                item.updatedAt = now
            }
            let ownID: String = own.id
            let holding: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.tripID == ownID }))) ?? items
            if let held = span(of: holding.filter(isLive).compactMap(\.effectiveCaptureDate)) {
                own.startDate = held.start
                own.endDate = held.end
            }
        }
        // Each joined chapter: its dates before the first join, when they are
        // still what the last join made them.
        var before: [String: (start: Date?, end: Date?)] = [:]
        var after: [String: (start: Date?, end: Date?)] = [:]
        for record in joined {
            if before[record.chapterID] == nil { before[record.chapterID] = (start: record.startBefore, end: record.endBefore) }
            after[record.chapterID] = (start: record.startAfter, end: record.endAfter)
        }
        for (chapterID, dates) in after {
            guard let chapter = tripByID[chapterID], let first = before[chapterID],
                  chapter.startDate == dates.start, chapter.endDate == dates.end else { continue }
            chapter.startDate = first.start
            chapter.endDate = first.end
            chapter.updatedAt = now
        }
        context.saveOrReport()
    }

    // MARK: - Dates set by hand

    static func datesByHand(defaults: any DecisionStore = TripAssignmentLocks.store) -> Set<String> {
        Set(defaults.stringArray(forKey: datesByHandKey) ?? [])
    }

    static func setDatesByHand(_ ids: Set<String>, defaults: any DecisionStore = TripAssignmentLocks.store) {
        if ids.isEmpty {
            defaults.removeObject(forKey: datesByHandKey)
        } else {
            defaults.set(ids.sorted(), forKey: datesByHandKey)
        }
    }

    /// The trips whose dates the person set before Moments kept them here,
    /// from the correction log, once: each set date (`changeDates`) or trip
    /// made over dates (`create`) that was not undone.
    static func readDatesByHand(fromLog url: URL, defaults: any DecisionStore) {
        guard !defaults.bool(forKey: datesByHandFromLogKey) else { return }
        defer { defaults.set(true, forKey: datesByHandFromLogKey) }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        var entries: [TripCorrectionLog.Entry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let entry = try? decoder.decode(TripCorrectionLog.Entry.self, from: Data(line.utf8)) else { continue }
            entries.append(entry)
        }
        let undone = Set(entries.compactMap { (entry: TripCorrectionLog.Entry) -> UUID? in entry.action == .undo ? entry.reverses : nil })
        var ids: Set<String> = datesByHand(defaults: defaults)
        let before: Set<String> = ids
        for entry in entries where (entry.action == .changeDates || entry.action == .create) && !undone.contains(entry.id) {
            for snapshot in entry.after where snapshot.kind == "trip" { ids.insert(snapshot.id) }
        }
        if ids != before { setDatesByHand(ids, defaults: defaults) }
    }

    // MARK: - Offers on touched chapters

    /// Photos an import made a chapter of their own for, offered on a
    /// touched chapter of the same trip.
    struct StoredOffer: Codable, Equatable, Sendable {
        /// The chapter the import made for them.
        let from: String
        let photos: [String]
    }

    /// What a touched chapter offers now: its offered photos still in the
    /// chapter the import made for them and not deleted, and, when the
    /// person set its dates, taken on those days.
    struct Offer: Equatable, Sendable {
        let chapterID: String
        /// By the chapter the import made for them.
        let photos: [String: [String]]

        var count: Int { photos.values.reduce(0) { (count: Int, ids: [String]) -> Int in count + ids.count } }
    }

    static func storedOffers(defaults: any DecisionStore = TripAssignmentLocks.store) -> [String: [StoredOffer]] {
        guard let text = defaults.string(forKey: offersKey),
              let value = try? JSONDecoder().decode([String: [StoredOffer]].self, from: Data(text.utf8)) else { return [:] }
        return value
    }

    static func saveOffers(_ offers: [String: [StoredOffer]], defaults: any DecisionStore = TripAssignmentLocks.store) {
        guard !offers.isEmpty else {
            defaults.removeObject(forKey: offersKey)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(offers) else { return }
        defaults.set(String(decoding: data, as: UTF8.self), forKey: offersKey)
    }

    /// An import's questions join the ones already asked; the same question
    /// twice is kept once. Offers none of whose photos are still in the
    /// chapter the import made for them (all moved in, or elsewhere) go:
    /// nothing is left to ask about.
    static func addOffers(_ asks: [String: [String: [String]]], context: ModelContext, defaults: any DecisionStore = TripAssignmentLocks.store) {
        guard !asks.isEmpty else { return }
        let stored: [String: [StoredOffer]] = storedOffers(defaults: defaults)
        let offered: [String] = stored.values.flatMap { (entries: [StoredOffer]) -> [String] in entries.flatMap(\.photos) }
        let chapterOf: [String: String] = Dictionary(
            ChunkedFetch.items(withIDs: offered, context: context).compactMap { (item: MediaItem) -> (String, String)? in
                chapterID(of: item).map { (item.id, $0) }
            },
            uniquingKeysWith: { (first: String, _: String) -> String in first }
        )
        var all: [String: [StoredOffer]] = [:]
        for (chapterID, entries) in stored {
            let open: [StoredOffer] = entries.filter { (entry: StoredOffer) -> Bool in
                entry.photos.contains { (id: String) -> Bool in chapterOf[id] == entry.from }
            }
            if !open.isEmpty { all[chapterID] = open }
        }
        for from in asks.keys.sorted() {
            let byChapter: [String: [String]] = asks[from] ?? [:]
            for chapterID in byChapter.keys.sorted() {
                let entry = StoredOffer(from: from, photos: byChapter[chapterID] ?? [])
                if !(all[chapterID] ?? []).contains(entry) { all[chapterID, default: []].append(entry) }
            }
        }
        saveOffers(all, defaults: defaults)
    }

    /// The offers to show, by chapter id. `trip` and `item` look up the
    /// chapters and photos in Moments by id.
    static func offers(
        trip: (String) -> Trip?,
        item: (String) -> MediaItem?,
        defaults: any DecisionStore = TripAssignmentLocks.store
    ) -> [String: Offer] {
        let stored: [String: [StoredOffer]] = storedOffers(defaults: defaults)
        guard !stored.isEmpty else { return [:] }
        let byHand: Set<String> = datesByHand(defaults: defaults)
        var result: [String: Offer] = [:]
        for (offeredOn, entries) in stored {
            guard let chapter = trip(offeredOn) else { continue }
            var photos: [String: [String]] = [:]
            for entry in entries {
                let open: [String] = entry.photos.filter { (id: String) -> Bool in
                    guard let photo = item(id), isLive(photo), Self.chapterID(of: photo) == entry.from else { return false }
                    guard byHand.contains(offeredOn) else { return true }
                    return isInside(photo, chapter)
                }
                if !open.isEmpty { photos[entry.from, default: []].append(contentsOf: open) }
            }
            if !photos.isEmpty { result[offeredOn] = Offer(chapterID: offeredOn, photos: photos) }
        }
        return result
    }

    /// Move them here: the offered photos join the chapter, which keeps its
    /// name, memories and cover. A chapter the import made that is left with
    /// nothing else merges in; otherwise the photos are added and it keeps
    /// the dates of the photos it still holds. Returns how many joined. Runs
    /// on the edit worker's session (`BackgroundTripEdits.edit`).
    @discardableResult
    static func join(_ offer: Offer, into chapter: Trip, session: TripEdits.Session) -> Int {
        let keepsDates: Bool = datesByHand(defaults: session.defaults).contains(chapter.id)
        var joined = 0
        for from in offer.photos.keys.sorted() where from != chapter.id {
            // Still there, and inside the dates the person set, which may
            // have changed since the offer showed.
            let items: [MediaItem] = session.items(withIDs: offer.photos[from] ?? []).filter { (item: MediaItem) -> Bool in
                item.deletedAt == nil && chapterID(of: item) == from && (!keepsDates || isInside(item, chapter))
            }
            guard !items.isEmpty else { continue }
            let joining = Set(items.map(\.id))
            let own: Trip? = session.trip(id: from)
            // Hidden photos (screenshots) keep no chapter of their own.
            let others: [MediaItem] = session.items(inTrip: from).filter { (item: MediaItem) -> Bool in
                isLive(item) && !joining.contains(item.id)
            }
            if let own, others.isEmpty {
                // Dates the person set stay theirs: the photos offered are
                // inside them, the chapter's hidden or deleted ones may not be.
                TripEdits.merge(own, into: chapter, session: session, keepsTarget: keepsDates)
            } else {
                TripEdits.add(items.map(\.id), to: chapter, session: session)
                if let own, let held = span(of: others.compactMap(\.effectiveCaptureDate)) {
                    session.record(own)
                    own.startDate = held.start
                    own.endDate = held.end
                    session.save()
                }
            }
            joined += items.count
        }
        return joined
    }

    /// No thanks: the imports whose photos the row showed are not offered on
    /// this chapter again. Photos a later import brings are, even when they
    /// came while the row showed.
    static func decline(_ offer: Offer, defaults: any DecisionStore = TripAssignmentLocks.store) {
        var all: [String: [StoredOffer]] = storedOffers(defaults: defaults)
        guard let entries = all[offer.chapterID] else { return }
        let kept: [StoredOffer] = entries.filter { (entry: StoredOffer) -> Bool in offer.photos[entry.from] == nil }
        guard kept.count < entries.count else { return }
        all[offer.chapterID] = kept.isEmpty ? nil : kept
        saveOffers(all, defaults: defaults)
    }

    // MARK: - The import's summary

    /// The import's chapters as its summary lists them: without the photos
    /// that went into chapters already there, and without the chapters
    /// those left empty.
    static func summaries(of trips: [OrganizedTrip], plan: OrganizedImportPlan, joined: [SameTripJoin.Joined]) -> [ImportTripSummary] {
        let gone: Set<String> = Set(joined.flatMap(\.photoIDs))
        guard !gone.isEmpty else {
            return trips.map { (trip: OrganizedTrip) -> ImportTripSummary in
                ImportTripSummary(id: trip.id, name: trip.name, itemCount: trip.itemIDs.count, startDate: trip.startDate, endDate: trip.endDate, isSuggestion: true)
            }
        }
        var dateOf: [String: Date] = [:]
        for media in plan.media { dateOf[media.metadata.id] = media.metadata.exactCaptureDate ?? media.metadata.captureDate }
        return trips.compactMap { (trip: OrganizedTrip) -> ImportTripSummary? in
            let kept: [String] = trip.itemIDs.filter { (id: String) -> Bool in !gone.contains(id) }
            guard !kept.isEmpty else { return nil }
            var start: Date? = trip.startDate
            var end: Date? = trip.endDate
            if kept.count < trip.itemIDs.count, let held = span(of: kept.compactMap { (id: String) -> Date? in dateOf[id] }) {
                start = held.start
                end = held.end
            }
            return ImportTripSummary(id: trip.id, name: trip.name, itemCount: kept.count, startDate: start, endDate: end, isSuggestion: true)
        }
    }

    // MARK: - Helpers

    static func isLive(_ item: MediaItem) -> Bool {
        item.deletedAt == nil && !item.isScreenshot
    }

    /// The chapter a photo is in: its relation, else its chapter id.
    static func chapterID(of item: MediaItem) -> String? {
        item.trip?.id ?? item.tripID
    }

    private static func coordinate(_ item: MediaItem) -> GeoPoint? {
        guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
        return GeoPoint(latitude: latitude, longitude: longitude)
    }

    /// On a day inside the chapter's dates, both ends included: the photo's
    /// own day, as the Chapters page groups it, against the days the person
    /// set (`TripEdits.changeDates`), as `joinNewChapters` judges it.
    private static func isInside(_ item: MediaItem, _ chapter: Trip) -> Bool {
        guard let day = TripEdits.dayKey(item) else { return false }
        let cal = chapterCalendar(for: chapter.items)
        if let start = chapter.startDate, day < TripEdits.dayKey(start, calendar: cal) { return false }
        if let end = chapter.endDate, TripEdits.dayKey(end, calendar: cal) < day { return false }
        return true
    }

    /// Calendar in the chapter's mode photo time zone when available, else `.current`.
    private static func chapterCalendar(for items: [MediaItem]) -> Calendar {
        var counts: [Int: Int] = [:]
        for item in items where item.deletedAt == nil {
            if let offset = item.localTimeZoneOffsetMinutes {
                counts[offset, default: 0] += 1
            }
        }
        guard let modeOffset = counts.max(by: { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value })?.key,
              let zone = TimeZone(secondsFromGMT: modeOffset * 60) else {
            return .current
        }
        var cal = Calendar.current
        cal.timeZone = zone
        return cal
    }

    static func span(of dates: [Date]) -> (start: Date, end: Date)? {
        guard var start = dates.first else { return nil }
        var end: Date = start
        for date in dates.dropFirst() {
            if date < start { start = date }
            if end < date { end = date }
        }
        return (start: start, end: end)
    }
}
