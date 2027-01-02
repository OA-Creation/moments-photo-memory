import Foundation
import MomentsCore
import SwiftData

/// Bridges `MomentsCore.YearRecapHintPolicy` with local decision storage so the
/// Dec–Jan shelf hint window, surface rule, and warm copy live in one place.
enum YearRecapHintStore {
    static let testDateArgument = "-MomentsUITestRecapHintDate"

    static func dismissedYears(from store: any DecisionStore = LibraryDecisions.shared) -> Set<Int> {
        Set((store.stringArray(forKey: YearRecapHintPolicy.dismissalDecisionKey) ?? []).compactMap(Int.init))
    }

    @discardableResult
    static func dismiss(year: Int, in store: any DecisionStore = LibraryDecisions.shared) -> Set<Int> {
        let updated = YearRecapHintPolicy.recordDismissal(year: year, into: dismissedYears(from: store))
        store.set(updated.sorted().map(String.init), forKey: YearRecapHintPolicy.dismissalDecisionKey)
        return updated
    }

    static func referenceDate(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        #if DEBUG
        if let index = arguments.firstIndex(of: testDateArgument),
           index + 1 < arguments.count,
           let parsed = parseDay(arguments[index + 1], calendar: calendar) {
            return parsed
        }
        #endif
        return Date()
    }

    static func activeHint(
        availableYears: Set<Int>,
        surface: YearRecapHintSurface = .chaptersShelf,
        date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent,
        policy: YearRecapHintPolicy = .default,
        dismissedYears: Set<Int>? = nil,
        store: any DecisionStore = LibraryDecisions.shared
    ) -> YearRecapShelfHint? {
        policy.hint(
            for: surface,
            on: date ?? referenceDate(calendar: calendar),
            availableYears: availableYears,
            dismissedYears: dismissedYears ?? self.dismissedYears(from: store),
            calendar: calendar
        )
    }

    static func availableYears(
        in document: TimelineDocument,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Int] {
        let inputs = document.trips.flatMap { trip in
            trip.days.map { day in
                RecapMomentInput(
                    id: day.id,
                    captureDate: day.date,
                    localDayKey: day.places.first?.items.first?.dayKey
                )
            }
        }
        return YearRecapBuilder.availableYears(from: inputs, calendar: calendar)
    }

    static func localized(
        _ key: String,
        table: String = YearRecapHintPolicy.default.stringTable,
        year: Int? = nil,
        bundle: Bundle = .main
    ) -> String {
        let template = bundle.localizedString(forKey: key, value: nil, table: table)
        return year.map { String(format: template, Int64($0)) } ?? template
    }

    private static func parseDay(_ raw: String, calendar: Calendar) -> Date? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        guard let date = gregorian.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) else {
            return nil
        }
        let check = gregorian.dateComponents([.year, .month, .day], from: date)
        return (check.year == year && check.month == month && check.day == day) ? date : nil
    }
}

struct YearRecapLibrarySnapshot: Sendable {
    let moments: [RecapMomentInput]
    let couple: RecapCouplePeople
    let availableYears: [Int]
    var smartCollections: [SmartCollectionResult] = []
    var momentByID: [String: RecapMomentInput] = [:]
}

/// Prebuilt year recap together with deterministically ordered viewer navigation lists,
/// built off the main thread so `YearRecapView.body` stays O(1).
struct YearRecapBuiltPage: Sendable, Equatable {
    let year: Int
    let recap: YearRecap
    let yearOrder: [String]
    let dayOrders: [String: [String]]
}

struct YearRecapLoadResult: Sendable, Equatable {
    let availableYears: [Int]
    let page: YearRecapBuiltPage?
    let smartCollections: [SmartCollectionResult]
    let momentByID: [String: RecapMomentInput]
}

/// Loads `RecapMomentInput` and builds `YearRecapBuiltPage` off the main thread,
/// caching snapshots and built pages by library revision so switching tabs or
/// revisiting already-built years is instant.
enum YearRecapLoader {
    private final class SnapshotHandOff: @unchecked Sendable {
        private var snapshot: ReplicaSnapshot?
        init(_ snapshot: ReplicaSnapshot) { self.snapshot = snapshot }
        func take() -> ReplicaSnapshot? {
            defer { snapshot = nil }
            return snapshot
        }
    }

    @MainActor private static var cachedSnapshot: (refreshKey: Int, coverIDs: Set<String>, snapshot: YearRecapLibrarySnapshot)?
    @MainActor private static var cachedPages: (refreshKey: Int, pages: [Int: YearRecapBuiltPage])?

    @MainActor
    static func cachedPage(refreshKey: Int, requestedYear: Int?) -> YearRecapBuiltPage? {
        guard let cachedSnapshot, cachedSnapshot.refreshKey == refreshKey else { return nil }
        guard let targetYear = resolveYear(requestedYear, in: cachedSnapshot.snapshot.availableYears) else {
            return nil
        }
        guard let cachedPages, cachedPages.refreshKey == refreshKey else { return nil }
        return cachedPages.pages[targetYear]
    }

    @MainActor
    static func cachedAvailableYears(refreshKey: Int) -> [Int]? {
        guard let cachedSnapshot, cachedSnapshot.refreshKey == refreshKey else { return nil }
        return cachedSnapshot.snapshot.availableYears
    }

    @MainActor
    static func refreshKey(for store: LibraryStore) -> Int {
        var hasher = Hasher()
        hasher.combine(store.serial)
        hasher.combine(store.photoPlaceRevision)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(store.favoriteRevision)
        hasher.combine(store.relationRevision)
        hasher.combine(store.photoFaceRevision)
        return hasher.finalize()
    }

    @MainActor
    static func cachedSmartCollections(refreshKey: Int) -> [SmartCollectionResult]? {
        cachedSnapshot?.refreshKey == refreshKey ? cachedSnapshot?.snapshot.smartCollections : nil
    }

    @MainActor
    static func cachedMomentByID(refreshKey: Int) -> [String: RecapMomentInput]? {
        cachedSnapshot?.refreshKey == refreshKey ? cachedSnapshot?.snapshot.momentByID : nil
    }

    @MainActor
    static func resetCache() {
        cachedSnapshot = nil
        cachedPages = nil
    }

    @MainActor
    static func loadPage(
        refreshKey: Int,
        requestedYear: Int?,
        store: LibraryStore,
        container: ModelContainer,
        coverIDs: Set<String>,
        calendar: Calendar = .autoupdatingCurrent,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) async -> YearRecapLoadResult {
        if let cachedSnapshot, cachedSnapshot.refreshKey == refreshKey {
            let snapshot = cachedSnapshot.snapshot
            guard let targetYear = resolveYear(requestedYear, in: snapshot.availableYears) else {
                return YearRecapLoadResult(availableYears: [], page: nil, smartCollections: snapshot.smartCollections, momentByID: snapshot.momentByID)
            }
            if let cachedPages, cachedPages.refreshKey == refreshKey, let page = cachedPages.pages[targetYear] {
                return YearRecapLoadResult(availableYears: snapshot.availableYears, page: page, smartCollections: snapshot.smartCollections, momentByID: snapshot.momentByID)
            }
            let built = await Task.detached(priority: .userInitiated) {
                buildPage(year: targetYear, from: snapshot, calendar: calendar)
            }.value
            guard !Task.isCancelled else {
                return YearRecapLoadResult(availableYears: snapshot.availableYears, page: built, smartCollections: snapshot.smartCollections, momentByID: snapshot.momentByID)
            }
            if let built {
                var pages = (cachedPages?.refreshKey == refreshKey ? cachedPages?.pages : nil) ?? [:]
                pages[targetYear] = built
                cachedPages = (refreshKey, pages)
            }
            return YearRecapLoadResult(availableYears: snapshot.availableYears, page: built, smartCollections: snapshot.smartCollections, momentByID: snapshot.momentByID)
        }

        let (snapshot, page) = await loadOffMain(store: store, container: container, coverIDs: coverIDs, requestedYear: requestedYear, calendar: calendar, ritualsEnabled: ritualsEnabled)
        if !Task.isCancelled {
            cachedSnapshot = (refreshKey, coverIDs, snapshot)
            cachedPages = (refreshKey, page.map { [$0.year: $0] } ?? [:])
        }
        return YearRecapLoadResult(availableYears: snapshot.availableYears, page: page, smartCollections: snapshot.smartCollections, momentByID: snapshot.momentByID)
    }

    @MainActor
    static func loadSnapshot(
        store: LibraryStore, container: ModelContainer, coverIDs: Set<String>,
        calendar: Calendar = .autoupdatingCurrent, ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) async -> YearRecapLibrarySnapshot {
        let key = refreshKey(for: store)
        if let cachedSnapshot, cachedSnapshot.refreshKey == key, coverIDs.isEmpty || cachedSnapshot.coverIDs == coverIDs {
            return cachedSnapshot.snapshot
        }
        let (snapshot, page) = await loadOffMain(store: store, container: container, coverIDs: coverIDs, requestedYear: nil, calendar: calendar, ritualsEnabled: ritualsEnabled)
        if !Task.isCancelled {
            cachedSnapshot = (key, coverIDs, snapshot)
            cachedPages = (key, page.map { [$0.year: $0] } ?? [:])
        }
        return snapshot
    }

    @MainActor
    private static func loadOffMain(
        store: LibraryStore, container: ModelContainer, coverIDs: Set<String>,
        requestedYear: Int?, calendar: Calendar, ritualsEnabled: Bool
    ) async -> (snapshot: YearRecapLibrarySnapshot, page: YearRecapBuiltPage?) {
        let relations = store.relations
        let couple = RecapCouplePeople(mePersonID: relations.personID(for: .me), partnerPersonID: relations.personID(for: .partner))
        let our = ChapterCoverRunner.ourPhotos(index: await store.peopleIndex(), relations: relations)
        let handOff = store.photoReplica.isReady ? store.photoReplica.photosSnapshot().map(SnapshotHandOff.init) : nil
        return await loadAndBuildOffMain(
            regularIDs: store.regularIDs, handOff: handOff, container: container, couple: couple,
            myPhotoIDs: our.mine, partnerPhotoIDs: our.theirs, coverIDs: coverIDs,
            requestedYear: requestedYear, calendar: calendar, ritualsEnabled: ritualsEnabled
        )
    }

    nonisolated static func loadFromContainer(
        container: ModelContainer,
        couple: RecapCouplePeople = RecapCouplePeople(),
        myPhotoIDs: Set<String> = [],
        partnerPhotoIDs: Set<String> = [],
        coverIDs: Set<String> = [],
        calendar: Calendar = .autoupdatingCurrent,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) async -> YearRecapLibrarySnapshot {
        await loadAndBuildOffMain(
            regularIDs: [],
            handOff: nil,
            container: container,
            couple: couple,
            myPhotoIDs: myPhotoIDs,
            partnerPhotoIDs: partnerPhotoIDs,
            coverIDs: coverIDs,
            requestedYear: nil,
            calendar: calendar,
            ritualsEnabled: ritualsEnabled
        ).snapshot
    }

    nonisolated static func loadPageFromContainer(
        container: ModelContainer,
        requestedYear: Int? = nil,
        couple: RecapCouplePeople = RecapCouplePeople(),
        myPhotoIDs: Set<String> = [],
        partnerPhotoIDs: Set<String> = [],
        coverIDs: Set<String> = [],
        calendar: Calendar = .autoupdatingCurrent,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) async -> YearRecapLoadResult {
        let (snapshot, page) = await loadAndBuildOffMain(
            regularIDs: [],
            handOff: nil,
            container: container,
            couple: couple,
            myPhotoIDs: myPhotoIDs,
            partnerPhotoIDs: partnerPhotoIDs,
            coverIDs: coverIDs,
            requestedYear: requestedYear,
            calendar: calendar,
            ritualsEnabled: ritualsEnabled
        )
        return YearRecapLoadResult(availableYears: snapshot.availableYears, page: page, smartCollections: snapshot.smartCollections, momentByID: snapshot.momentByID)
    }

    nonisolated static func buildPage(
        year: Int,
        from snapshot: YearRecapLibrarySnapshot,
        calendar: Calendar = .autoupdatingCurrent
    ) -> YearRecapBuiltPage? {
        guard let recap = YearRecapBuilder.build(
            year: year,
            from: snapshot.moments,
            couple: snapshot.couple,
            calendar: calendar
        ) else {
            return nil
        }

        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone

        let inYear: [(id: String, dayKey: String, date: Date?)] = snapshot.moments.compactMap { moment in
            guard moment.isEligible,
                  let resolved = resolvedDay(for: moment, gregorian: gregorian),
                  resolved.year == year else { return nil }
            return (moment.id, resolved.dayKey, moment.captureDate)
        }.sorted { lhs, rhs in
            if lhs.dayKey != rhs.dayKey { return lhs.dayKey < rhs.dayKey }
            switch (lhs.date, rhs.date) {
            case let (l?, r?) where l != r: return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            default: return lhs.id < rhs.id
            }
        }

        var yearOrder: [String] = []
        yearOrder.reserveCapacity(inYear.count)
        var dayOrders: [String: [String]] = [:]
        for item in inYear {
            yearOrder.append(item.id)
            dayOrders[item.dayKey, default: []].append(item.id)
        }
        return YearRecapBuiltPage(year: year, recap: recap, yearOrder: yearOrder, dayOrders: dayOrders)
    }

    nonisolated private static func resolveYear(_ requestedYear: Int?, in availableYears: [Int]) -> Int? {
        guard !availableYears.isEmpty else { return nil }
        if let requestedYear, availableYears.contains(requestedYear) {
            return requestedYear
        }
        return availableYears[0]
    }

    nonisolated private static func loadAndBuildOffMain(
        regularIDs: [String],
        handOff: SnapshotHandOff?,
        container: ModelContainer,
        couple: RecapCouplePeople,
        myPhotoIDs: Set<String>,
        partnerPhotoIDs: Set<String>,
        coverIDs: Set<String>,
        requestedYear: Int?,
        calendar: Calendar,
        ritualsEnabled: Bool
    ) async -> (snapshot: YearRecapLibrarySnapshot, page: YearRecapBuiltPage?) {
        await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            var replies: [String: (own: Int, partner: Int)] = [:]
            for comment in (try? bgContext.fetch(FetchDescriptor<Comment>())) ?? [] {
                var entry = replies[comment.memoryID] ?? (0, 0)
                if AuthorNames.isLocal(comment.authorAccountID) {
                    entry.own += 1
                } else {
                    entry.partner += 1
                }
                replies[comment.memoryID] = entry
            }
            let favs = (try? bgContext.fetch(FetchDescriptor<Favorite>(predicate: #Predicate { $0.isFavorite }))) ?? []
            let partnerFavs = Set(favs.compactMap {
                AuthorNames.isLocal($0.accountID) ? nil : ($0.mediaID ?? $0.mediaItem?.id)
            })
            let offline = OfflinePlaces.shipped
            var countryCache: [Int: String?] = [:]

            func makeMoment(
                id: String,
                date: Date?,
                dayKey: String?,
                isVideo: Bool,
                isFavorite: Bool,
                tripID: String?,
                lat: Double?,
                lon: Double?,
                city: String?,
                isPortrait: Bool,
                memories: [(id: String, text: String, isOwn: Bool, isSealed: Bool)]
            ) -> RecapMomentInput {
                var hasOwn = false
                var hasPartner = false
                var ownR = 0
                var partnerR = 0
                var snippet: String?
                let ownWrittenText = memories.first {
                    $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }?.text
                for (memoryID, rawText, isOwn, isSealed) in memories {
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isMasked = !isOwn && BlindBoxVisibility.shouldMaskPartner(
                        partnerText: rawText,
                        partnerSealed: isSealed,
                        ownText: ownWrittenText,
                        surface: .chapterRead,
                        enabled: ritualsEnabled
                    )
                    if !trimmed.isEmpty {
                        if isOwn { hasOwn = true } else { hasPartner = true }
                        if snippet == nil, !isMasked { snippet = trimmed }
                    }
                    if !isMasked, let counts = replies[memoryID] {
                        ownR += counts.own
                        partnerR += counts.partner
                    }
                }
                var people = Set<String>()
                if let me = couple.mePersonID, myPhotoIDs.contains(id) { people.insert(me) }
                if let partner = couple.partnerPersonID, partnerPhotoIDs.contains(id) { people.insert(partner) }
                var country: String?
                if let lat, let lon, let offline {
                    let key = (Int((lat * 100).rounded()) &* 100_003) ^ Int((lon * 100).rounded())
                    if let cached = countryCache[key] {
                        country = cached
                    } else {
                        country = offline.place(at: GeoPoint(latitude: lat, longitude: lon))?.countryCode
                        countryCache[key] = country
                    }
                }
                return RecapMomentInput(
                    id: id,
                    captureDate: date,
                    localDayKey: dayKey,
                    isVideo: isVideo,
                    isOwnFavorite: isFavorite,
                    isPartnerFavorite: partnerFavs.contains(id),
                    hasOwnMemory: hasOwn,
                    hasPartnerMemory: hasPartner,
                    ownReplyCount: ownR,
                    partnerReplyCount: partnerR,
                    featuredMemoryText: snippet,
                    countryKey: country,
                    cityName: city,
                    chapterID: tripID == TimelineBuilder.unassignedTripID ? nil : tripID,
                    personIDs: people,
                    isChapterCover: coverIDs.contains(id),
                    isPortrait: isPortrait
                )
            }

            let moments: [RecapMomentInput]
            if let snapshot = handOff?.take() {
                moments = regularIDs.compactMap { id in
                    guard let record = snapshot.tables.record(for: id),
                          !record.isDeleted,
                          !record.isScreenshot else { return nil }
                    let sortedMemories = snapshot.tables.memories(ofPhoto: id)
                        .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                        .map { ($0.id, $0.text, $0.isOwn, $0.isSealedUntilBothWritten) }
                    return makeMoment(
                        id: id,
                        date: record.effectiveCaptureDate,
                        dayKey: record.dayKey,
                        isVideo: record.kind == .video,
                        isFavorite: record.isFavorite,
                        tripID: record.tripID,
                        lat: record.latitude,
                        lon: record.longitude,
                        city: PlacePhotoSource.cityName(of: record, places: snapshot.tables.placeTable),
                        isPortrait: record.height > record.width,
                        memories: sortedMemories
                    )
                }
            } else {
                let items = (try? bgContext.fetch(FetchDescriptor<MediaItem>())) ?? []
                moments = items.compactMap { item in
                    // `isDeleted` on a model is SwiftData's own flag; a photo in
                    // Recently Deleted is one with a `deletedAt`.
                    guard item.deletedAt == nil, !item.isScreenshot else { return nil }
                    let sortedMemories = item.memories
                        .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
                        .map { ($0.id, $0.text, $0.isOwn, $0.isSealedUntilBothWritten) }
                    return makeMoment(
                        id: item.id,
                        date: item.effectiveCaptureDate,
                        dayKey: PhotoNoteDay.key(for: item),
                        isVideo: item.kind == .video,
                        isFavorite: item.isFavorite,
                        tripID: item.tripID,
                        lat: item.latitude,
                        lon: item.longitude,
                        city: item.place.flatMap(PlaceDisplayName.preferredCityName(of:)),
                        isPortrait: item.height > item.width,
                        memories: sortedMemories
                    )
                }
            }

            let availableYears = YearRecapBuilder.availableYears(from: moments, calendar: calendar)
            let smartCollections = SmartCollectionsBuilder.buildAll(from: moments, couple: couple, year: nil, calendar: calendar)
            let momentByID = Dictionary(moments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let snapshot = YearRecapLibrarySnapshot(
                moments: moments, couple: couple, availableYears: availableYears,
                smartCollections: smartCollections, momentByID: momentByID
            )
            let targetYear = resolveYear(requestedYear, in: availableYears)
            let page = targetYear.flatMap { buildPage(year: $0, from: snapshot, calendar: calendar) }
            return (snapshot, page)
        }.value
    }

    /// Mirrors `RecapMomentInput.resolvedDay` / `formattedDayKey` in `MomentsCore` so viewer
    /// order includes photos dated only via `captureDate` (`localDayKey == nil`).
    nonisolated private static func resolvedDay(
        for moment: RecapMomentInput,
        gregorian: Calendar
    ) -> (year: Int, dayKey: String)? {
        if let rawKey = moment.localDayKey, let parsed = parseDayKey(rawKey) {
            return (parsed.year, formatDayKey(year: parsed.year, month: parsed.month, day: parsed.day))
        }
        guard let date = moment.captureDate else { return nil }
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return (year, formatDayKey(year: year, month: month, day: day))
    }

    nonisolated private static func parseDayKey(_ raw: String) -> (year: Int, month: Int, day: Int)? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              year >= 1 else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard let date = utc.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let check = utc.dateComponents([.year, .month, .day], from: date)
        return (check.year == year && check.month == month && check.day == day) ? (year, month, day) : nil
    }

    nonisolated private static func formatDayKey(year: Int, month: Int, day: Int) -> String {
        let y = year < 1000 ? String(format: "%04d", year) : "\(year)"
        let m = month < 10 ? "0\(month)" : "\(month)"
        let d = day < 10 ? "0\(day)" : "\(day)"
        return "\(y)-\(m)-\(d)"
    }
}
