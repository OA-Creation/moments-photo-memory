import Foundation
import MomentsCore
import SwiftUI

/// Centralized copy and visibility policy for the iPhone 42 pt footprints bar
/// and full-screen world map (Batch 5 P-Map / M3).
struct PhoneFootprintsPolicy: Equatable, Sendable {
    static let current = PhoneFootprintsPolicy()
    static let barMinHeight: CGFloat = 42
    static let worldMergeCellDegrees: Double = 4.0
    static let maxOverviewRouteSegments: Int = 120
    var filterPolicy: TogetherFootprintsPolicy = .default

    static func segmentTitle(for scope: FootprintsScope) -> String {
        scope == .all
            ? String(localized: "All footprints", table: "MainWindow")
            : String(localized: "Together", table: "MainWindow")
    }
}

/// Pure text formatter for the 42 pt warm-paper footprints bar and map headlines.
enum PhoneFootprintsBarSummary {
    struct Parts: Equatable, Sendable {
        let leadingLabel, countsText: String
        let togetherText: String?
        let actionLabel, accessibilityLabel: String
    }

    static func parts(for state: FootprintsCompactBarState) -> Parts? {
        guard state.isVisible else { return nil }
        let leading = String(localized: "Footprints", table: "MainWindow")
        var segments: [String] = []
        if state.allCountries > 0 { segments.append(String(localized: "\(state.allCountries) countries", table: "MainWindow")) }
        if state.allCities > 0 { segments.append(String(localized: "\(state.allCities) cities", table: "MainWindow")) }
        let countsText = segments.joined(separator: " · ")
        let togetherText = state.togetherCountries.map { String(localized: "\($0) together", table: "MainWindow") }
        let actionLabel = String(localized: "Expand", table: "MainWindow")
        let spoken = [leading, countsText, togetherText, actionLabel].compactMap { $0 }.filter { !$0.isEmpty }
        return Parts(leadingLabel: leading, countsText: countsText, togetherText: togetherText,
                     actionLabel: actionLabel, accessibilityLabel: spoken.joined(separator: ", "))
    }

    static func mapHeadline(summary: FootprintsCountSummary, scope: FootprintsScope) -> String {
        if scope == .together, summary.countryCount > 0, summary.cityCount > 0 {
            return String(localized: "Together in \(summary.countryCount) countries · \(summary.cityCount) cities", table: "MainWindow")
        }
        if summary.countryCount > 0, summary.cityCount > 0 {
            return String(localized: "\(summary.countryCount) countries · \(summary.cityCount) cities", table: "MainWindow")
        }
        return summary.countryCount > 0
            ? String(localized: "\(summary.countryCount) countries", table: "MainWindow")
            : String(localized: "\(summary.cityCount) cities", table: "MainWindow")
    }
}

struct PhoneFootprintsPhotoSignal: Equatable, Sendable {
    let id: String
    var tripID: String? = nil, isSharedChapter = false, date: Date? = nil
    let latitude: Double, longitude: Double
    var dayKey: String? = nil, cityName: String? = nil
    var owner: TogetherParticipant? = nil, faces: Set<TogetherParticipant> = []
}

struct PhoneFootprintsBuildInput: Sendable {
    let items: [PhoneFootprintsPhotoSignal]
    var chaptersByID: [String: PhoneFootprintsWorld.ChapterRef] = [:]
    var sharedTripIDs: Set<String> = []
    var hasPartnerOrSharing = false
    var preloadedGeocoding: [String: FootprintsGeocodeResult] = [:]
    var language: String = FootprintsPlaceText.language
    var readsDiskCache = true
}

/// Precomputed off-main-thread footprints state for both `.all` and `.together`.
struct PhoneFootprintsWorld: Equatable, Sendable {
    struct ChapterRef: Identifiable, Equatable, Sendable {
        let id, name: String; let coverPhotoID: String?; let photoCount: Int; let isShared: Bool
    }
    struct Pin: Identifiable, Equatable, Sendable {
        let id, name: String; let coordinate: GeoPoint; let photoCount: Int
        let isTogether: Bool; let primaryChapter: ChapterRef?
    }
    struct RouteLine: Identifiable, Equatable, Sendable { let id: String; let from, to: GeoPoint }
    struct ScopeView: Equatable, Sendable {
        let summary: FootprintsCountSummary; let pins: [Pin]; let routes: [RouteLine]
        let countries: [FootprintsCountrySummary]; let cameraTarget: FootprintsCameraTarget
        static let empty = ScopeView(summary: .empty, pins: [], routes: [], countries: [], cameraTarget: FootprintsSnapshot.empty.cameraTarget)
    }

    let compactBarState: FootprintsCompactBarState; let showsTogetherToggle: Bool; let allView, togetherView: ScopeView
    let wishlistPhotos: [WishlistPhotoEvidence]; let chaptersByID: [String: ChapterRef]

    init(compactBarState: FootprintsCompactBarState, showsTogetherToggle: Bool, allView: ScopeView, togetherView: ScopeView,
         wishlistPhotos: [WishlistPhotoEvidence] = [], chaptersByID: [String: ChapterRef] = [:]) {
        self.compactBarState = compactBarState; self.showsTogetherToggle = showsTogetherToggle
        self.allView = allView; self.togetherView = togetherView
        self.wishlistPhotos = wishlistPhotos; self.chaptersByID = chaptersByID
    }

    static let empty = PhoneFootprintsWorld(
        compactBarState: FootprintsCompactBarState(isVisible: false, allCountries: 0, allCities: 0, togetherCountries: nil, wishlistCount: nil),
        showsTogetherToggle: false, allView: .empty, togetherView: .empty
    )

    func scopeView(for scope: FootprintsScope) -> ScopeView {
        (showsTogetherToggle && scope == .together) ? togetherView : allView
    }
}

/// Collects shelf signals and builds `PhoneFootprintsWorld` off `@MainActor`
/// reusing `MapPhotoStops`, `FootprintsCalculator`, `TogetherFootprintsFilter`,
/// `MapPinGrid`, and `MapRoutes` with zero network calls.
enum PhoneFootprintsBuilder {
    @MainActor
    static func collectInput(shelf: ChapterShelf, status: PhoneStatus, people: PhonePeople?) -> PhoneFootprintsBuildInput {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsPhoneUITestFootprintsSamples") {
            return syntheticUITestInput(shelf: shelf, soloOnly: ProcessInfo.processInfo.arguments.contains("-MomentsPhoneUITestFootprintsSolo"))
        }
        #endif
        let entries = people?.people ?? [], facesByPhoto = people?.personIDsByPhoto ?? [:]
        let meID = entries.first(where: { $0.relation?.role == .me })?.id
        let partnerID = entries.first(where: { $0.relation?.role == .partner })?.id
        var items: [PhoneFootprintsPhotoSignal] = [], chaptersByID: [String: PhoneFootprintsWorld.ChapterRef] = [:]
        var sharedTripIDs: Set<String> = shelf.sharedChapterIDs ?? [], seen: Set<String> = []
        for card in shelf.cards {
            if card.isShared { sharedTripIDs.insert(card.id) }
            chaptersByID[card.id] = .init(id: card.id, name: card.name, coverPhotoID: card.coverPhotoIDs.first, photoCount: card.photoCount, isShared: card.isShared)
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            for day in chapter.days {
                for place in day.places {
                    let placeLabel = place.cityName ?? place.name
                    for item in place.items {
                        guard let lat = item.latitude, let lon = item.longitude,
                              lat.isFinite, lon.isFinite, seen.insert(item.id).inserted else { continue }
                        let pIDs = facesByPhoto[item.id] ?? []
                        let faces = pIDs.isEmpty ? Set<TogetherParticipant>() : TogetherParticipant.faces(in: pIDs, mePersonID: meID, partnerPersonID: partnerID)
                        items.append(.init(id: item.id, tripID: card.id, isSharedChapter: card.isShared, date: item.date,
                                           latitude: lat, longitude: lon, dayKey: item.dayKey, cityName: placeLabel ?? item.placeHint, faces: faces))
                    }
                }
            }
        }
        let sharingActive = status.facts.sharing == .invited || status.facts.sharing == .joined
        return PhoneFootprintsBuildInput(items: items, chaptersByID: chaptersByID, sharedTripIDs: sharedTripIDs,
                                         hasPartnerOrSharing: sharingActive || !sharedTripIDs.isEmpty || partnerID != nil)
    }

    static func taskKey(
        shelfRevision: Int,
        cardCount: Int,
        sharedChapterIDs: Set<String>?,
        peopleRevision: Int,
        sharing: SyncStatusFacts.Sharing
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(shelfRevision)
        hasher.combine(cardCount)
        hasher.combine(sharedChapterIDs)
        hasher.combine(peopleRevision)
        hasher.combine(sharing)
        return hasher.finalize()
    }

    static func buildAsync(input: PhoneFootprintsBuildInput, policy: PhoneFootprintsPolicy = .current) async -> PhoneFootprintsWorld {
        await Task.detached(priority: .userInitiated) { build(input: input, policy: policy) }.value
    }

    nonisolated static func build(input: PhoneFootprintsBuildInput, policy: PhoneFootprintsPolicy = .current) -> PhoneFootprintsWorld {
        guard !input.items.isEmpty else { return .empty }
        let facts = input.items.map { MapPhotoFacts(id: $0.id, date: $0.date, latitude: $0.latitude, longitude: $0.longitude) }
        let stops = MapPhotoStops.footprintStops(MapPhotoStops.ordered(facts, visibleIDs: nil), manualCoordinates: [:])
        let baseSnap = FootprintsCalculator.snapshot(for: FootprintsInput(stops: stops))
        let signalByID = Dictionary(input.items.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let diskCache: FootprintsGeocodeCache? = input.readsDiskCache ? FootprintsGeocodeCache() : nil
        let offlineDB = OfflinePlaces.shipped

        func resolve(_ snap: FootprintsSnapshot) -> ([String: FootprintsGeocodeResult], [String: OfflinePlace], [String: String]) {
            var geo: [String: FootprintsGeocodeResult] = [:], off: [String: OfflinePlace] = [:], fb: [String: String] = [:]
            for c in snap.cityClusters {
                guard let center = c.center else { continue }
                let k = FootprintsGeocodeCache.key(for: center), lk = FootprintsGeocodeCache.legacyKey(for: center)
                if let hit = input.preloadedGeocoding[k] ?? input.preloadedGeocoding[lk] ?? diskCache?.result(for: center) { geo[c.id] = hit }
                else if let found = offlineDB?.place(atAny: snap.probes[c.id] ?? [center]), found.countryCode != nil || found.town != nil { off[c.id] = found }
                if let city = majority(for: c.stopIDs, value: { signalByID[$0]?.cityName?.trimmingCharacters(in: .whitespacesAndNewlines) }) { fb[c.id] = city }
            }
            return (geo, off, fb)
        }

        let (baseGeo, baseOff, baseFB) = resolve(baseSnap)
        var evalPhotos: [TogetherFootprintsPhoto] = []; evalPhotos.reserveCapacity(baseSnap.photoCount)
        var wishlistPhotos: [WishlistPhotoEvidence] = []; wishlistPhotos.reserveCapacity(baseSnap.photoCount)
        for c in baseSnap.cityClusters {
            let g: FootprintsGeocodeResult? = baseGeo[c.id]
            let o: OfflinePlace? = baseOff[c.id]
            let city: String? = g?.cityName ?? o?.town?.name(forLanguage: input.language) ?? baseFB[c.id]
            let country: String? = g?.countryCode ?? o?.countryCode
            for stopID in c.stopIDs {
                guard let sig = signalByID[stopID] else { continue }
                evalPhotos.append(.init(id: stopID, tripID: sig.tripID, isInSharedChapter: sig.isSharedChapter,
                                        countryCode: country, cityName: city, cityClusterID: c.id,
                                        dayOrdinal: TogetherFootprintsPhoto.resolveDayOrdinal(dayKey: sig.dayKey, date: sig.date),
                                        owner: sig.owner, faces: sig.faces))
                wishlistPhotos.append(.init(id: stopID, capturedAt: sig.date, countryCode: country, cityName: city,
                                            coordinate: GeoPoint(latitude: sig.latitude, longitude: sig.longitude), tripID: sig.tripID))
            }
        }
        for stopID in baseSnap.journeys.flatMap(\.cluster.stopIDs) {
            guard let sig = signalByID[stopID] else { continue }
            wishlistPhotos.append(.init(id: stopID, capturedAt: sig.date, coordinate: GeoPoint(latitude: sig.latitude, longitude: sig.longitude), tripID: sig.tripID, isInTransit: true))
        }
        let result = TogetherFootprintsFilter.evaluate(photos: evalPhotos, sharedTripIDs: input.sharedTripIDs, policy: policy.filterPolicy)
        let togetherSnap = narrowSnapshot(baseSnap, keeping: result.togetherPhotoIDs, orderedStops: stops)

        func makeView(_ snap: FootprintsSnapshot, summary: FootprintsCountSummary,
                      geo: [String: FootprintsGeocodeResult], off: [String: OfflinePlace], fb: [String: String]) -> PhoneFootprintsWorld.ScopeView {
            let merged = MapPinGrid.merge(snap.cityClusters, cellDegrees: PhoneFootprintsPolicy.worldMergeCellDegrees)
            let clusterByStop = Dictionary(snap.cityClusters.flatMap { c in c.stopIDs.map { ($0, c.id) } }, uniquingKeysWith: { f, _ in f })
            let sizeByCluster = Dictionary(snap.cityClusters.map { ($0.id, $0.stopIDs.count) }, uniquingKeysWith: { f, _ in f })
            let pins: [PhoneFootprintsWorld.Pin] = merged.compactMap { c in
                guard let center = c.center else { return nil }
                let pid = Set(c.stopIDs.compactMap { clusterByStop[$0] }).max { (sizeByCluster[$0] ?? 0, $1) < (sizeByCluster[$1] ?? 0, $0) } ?? c.id
                let g: FootprintsGeocodeResult? = geo[pid]
                let o: OfflinePlace? = off[pid]
                let name: String = g?.cityName ?? o?.town?.name(forLanguage: input.language) ?? fb[pid]
                    ?? g?.countryName ?? FootprintsPlaceText.unknownPlace(at: center)
                let cid = majority(for: c.stopIDs) { id in signalByID[id]?.tripID.flatMap { input.chaptersByID[$0] != nil ? $0 : nil } }
                return .init(id: c.id, name: name, coordinate: center, photoCount: c.stopIDs.count,
                             isTogether: c.stopIDs.contains(where: result.togetherPhotoIDs.contains),
                             primaryChapter: cid.flatMap { input.chaptersByID[$0] })
            }
            let routes = MapRoutes(segments: snap.overviewSegments, limit: PhoneFootprintsPolicy.maxOverviewRouteSegments).segments.compactMap { s in
                s.from.center.flatMap { from in s.to.center.map { PhoneFootprintsWorld.RouteLine(id: s.id, from: from, to: $0) } }
            }
            let countries = FootprintsCountrySummary.build(clusters: snap.cityClusters, geocoding: geo, offline: off).filter { $0.id != "unknown" }
            return .init(summary: summary, pins: pins, routes: routes, countries: countries, cameraTarget: snap.cameraTarget)
        }

        return PhoneFootprintsWorld(
            compactBarState: result.compactBarState(wishlistCount: 0, policy: policy.filterPolicy),
            showsTogetherToggle: result.shouldShowTogetherToggle(hasPartnerOrSharing: input.hasPartnerOrSharing, policy: policy.filterPolicy),
            allView: makeView(baseSnap, summary: result.all, geo: baseGeo, off: baseOff, fb: baseFB),
            togetherView: makeView(togetherSnap, summary: result.together, geo: baseGeo, off: baseOff, fb: baseFB),
            wishlistPhotos: wishlistPhotos,
            chaptersByID: input.chaptersByID
        )
    }

    /// Narrows `base` clusters in-place to `keptIDs` while keeping cluster IDs intact so
    /// geocoding and offline lookups stay aligned without re-running `InTransitPhotos`.
    private nonisolated static func narrowSnapshot(
        _ base: FootprintsSnapshot, keeping keptIDs: Set<String>, orderedStops: [PhotoStop]
    ) -> FootprintsSnapshot {
        guard !keptIDs.isEmpty else { return .empty }
        let byID = Dictionary(orderedStops.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let clusters: [PlaceCluster] = base.cityClusters.compactMap { c in
            let ids = c.stopIDs.filter { keptIDs.contains($0) }
            guard !ids.isEmpty else { return nil }
            return PlaceCluster(
                id: c.id, level: c.level, stopIDs: ids,
                center: GeoPoint.centre(of: ids.compactMap { byID[$0]?.coordinate }) ?? c.center,
                firstDate: ids.compactMap { byID[$0]?.date }.min() ?? c.firstDate, name: c.name
            )
        }
        let dated = orderedStops.filter { keptIDs.contains($0.id) && $0.date != .distantPast }
        return FootprintsSnapshot(
            cityClusters: clusters,
            overviewSegments: RouteBuilder(stops: dated, clusterer: PlaceClusterer()).overview(level: .city),
            cameraTarget: FootprintsCalculator.cameraTarget(for: clusters)
        )
    }

    private nonisolated static func majority(for ids: [String], value: (String) -> String?) -> String? {
        var counts: [String: Int] = [:]
        for id in ids { if let v = value(id), !v.isEmpty { counts[v, default: 0] += 1 } }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }

    #if DEBUG
    @MainActor
    private static func syntheticUITestInput(shelf: ChapterShelf, soloOnly: Bool) -> PhoneFootprintsBuildInput {
        let lang = FootprintsPlaceText.language, zh = lang.hasPrefix("zh"), cards = shelf.cards
        let t0 = cards.first?.id ?? "journeyA", t1 = cards.dropFirst().first?.id ?? t0, t2 = cards.dropFirst(2).first?.id ?? t0
        let chaptersByID = Dictionary(uniqueKeysWithValues: cards.map {
            ($0.id, PhoneFootprintsWorld.ChapterRef(id: $0.id, name: $0.name, coverPhotoID: $0.coverPhotoIDs.first, photoCount: $0.photoCount, isShared: !soloOnly && $0.isShared))
        })
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let spots: [(String, String?, Bool, Double, Double, String, String, String, Bool)] = [
            ("syn-lisbon-1", t1, !soloOnly, 38.722, -9.139, "PT", zh ? "里斯本" : "Lisbon", "2026-09-04", false),
            ("syn-paris-1", t0, !soloOnly, 48.857, 2.352, "FR", zh ? "巴黎" : "Paris", "2026-10-18", false),
            ("syn-munich-1", t2, !soloOnly, 48.135, 11.582, "DE", zh ? "慕尼黑" : "Munich", "2026-01-12", false),
            ("syn-rome-1", nil, false, 41.903, 12.496, "IT", zh ? "罗马" : "Rome", "2026-05-01", false),
            ("syn-rome-2", nil, false, 41.905, 12.498, "IT", zh ? "罗马" : "Rome", "2026-05-01", !soloOnly),
            ("syn-reykjavik-1", nil, false, 64.146, -21.942, "IS", zh ? "雷克雅未克" : "Reykjavik", "2026-06-10", false),
        ]
        var items: [PhoneFootprintsPhotoSignal] = [], preloaded: [String: FootprintsGeocodeResult] = [:]
        for (i, s) in spots.enumerated() {
            items.append(.init(id: s.0, tripID: s.1, isSharedChapter: s.2, date: base.addingTimeInterval(Double(i) * 2_592_000),
                               latitude: s.3, longitude: s.4, dayKey: s.7, cityName: s.6, owner: s.8 ? .partner : .me))
            preloaded[FootprintsGeocodeCache.key(for: GeoPoint(latitude: s.3, longitude: s.4))] = .init(
                countryCode: s.5, countryName: FootprintsPlaceText.countryName(for: s.5, language: lang), cityName: s.6)
        }
        return PhoneFootprintsBuildInput(items: items, chaptersByID: chaptersByID, sharedTripIDs: soloOnly ? [] : Set([t0, t1, t2]),
                                         hasPartnerOrSharing: !soloOnly, preloadedGeocoding: preloaded, language: lang, readsDiskCache: false)
    }
    #endif
}

/// One 42 pt warm-paper footprints row at the top of the Chapters tab.
struct PhoneFootprintsBar: View {
    let state: FootprintsCompactBarState
    let onTap: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let parts = PhoneFootprintsBarSummary.parts(for: state) {
            let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous), night = colorScheme == .dark
            Button(action: onTap) {
                HStack(spacing: 6) {
                    Image(systemName: "globe").font(.subheadline).foregroundStyle(Paper.accent).accessibilityHidden(true)
                    summaryText(parts).font(.subheadline).monospacedDigit()
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 2) {
                        Text(parts.actionLabel)
                        Image(systemName: "arrow.up.right").imageScale(.small).accessibilityHidden(true)
                    }
                    .font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).fixedSize()
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: PhoneFootprintsPolicy.barMinHeight)
                .background(Paper.raised, in: shape)
                .overlay(shape.strokeBorder(Paper.ink.opacity(night ? 0.06 : 0), lineWidth: 0.5))
                .shadow(color: Paper.shadow.opacity(night ? 0.28 : 0.06), radius: night ? 8 : 6, y: night ? 4 : 3)
            }
            .buttonStyle(.plain).accessibilityElement(children: .combine)
            .accessibilityLabel(parts.accessibilityLabel).accessibilityIdentifier("chapters.footprints.bar")
        }
    }

    private func summaryText(_ parts: PhoneFootprintsBarSummary.Parts) -> Text {
        var text = Text(parts.leadingLabel).fontWeight(.medium).foregroundStyle(Paper.ink)
        if !parts.countsText.isEmpty { text = text + Text(verbatim: " · \(parts.countsText)").foregroundStyle(Paper.muted) }
        if let together = parts.togetherText { text = text + Text(verbatim: " · \(together)").fontWeight(.medium).foregroundStyle(Paper.partner) }
        return text
    }
}
