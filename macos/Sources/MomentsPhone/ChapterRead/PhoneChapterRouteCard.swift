import CoreLocation
import MapKit
import MomentsCore
import SwiftUI

/// Centralized metrics and thresholds for the iPhone chapter-read route card (Batch 5 P-Map / M4).
enum PhoneChapterRoutePolicy {
    /// Map area height (~104 pt + ~34 pt footer = ~138 pt total, inside 122–148 pt).
    static let mapAreaHeight: CGFloat = 104
    static let maxCompactPins = 6
    static let singleStopWorldSpanDegrees = 3.0
    static let outlineMinimumSpanDegrees = 0.12
    static let compactPinMinSpacing: CGFloat = 52
    /// Where a jumped day's heading goes: 12 pt below the top bar.
    static func dayJumpTarget(topBarBottom: Double) -> Double { topBarBottom + 12 }

    /// What the bar at the bottom usually takes from the page. It comes in only
    /// during the jump and grows with the text, so this is a first guess, which
    /// `visibleHeight(landedAt:fraction:containerHeight:)` corrects.
    static let usualBottomInset: Double = 94

    /// `scrollTo` counts an anchor in the part of the page the bar at the bottom
    /// leaves free, not in the whole window.
    static func dayJumpAnchor(topBarBottom: Double, visibleHeight: Double) -> UnitPoint {
        let fraction = min(0.45, max(0.08, dayJumpTarget(topBarBottom: topBarBottom) / max(visibleHeight, 1)))
        return UnitPoint(x: 0.5, y: fraction)
    }

    /// The heading is clear of the top bar and near where it should be.
    /// `ChapterScrollTracker` leaves out moves under 1 pt, so the heading may
    /// lie that much higher than it says.
    static func isDayJumpDone(minY: Double, topBarBottom: Double) -> Bool {
        minY >= topBarBottom + 1 && abs(minY - dayJumpTarget(topBarBottom: topBarBottom)) < 24
    }

    /// The free height a landing shows. Nil when the page stopped for another
    /// reason, such as its end, or is not there yet.
    static func visibleHeight(landedAt minY: Double, fraction: Double, containerHeight: Double) -> Double? {
        guard fraction > 0 else { return nil }
        let height = minY / fraction
        return height >= containerHeight * 0.4 && height <= containerHeight ? height : nil
    }

    static func dayAnchorID(_ dayID: String) -> String { "chapter.route.dayAnchor.\(dayID)" }
}

/// Centralized trilingual copy for the chapter route card (`MainWindow.xcstrings`).
enum PhoneChapterRouteCopy {
    static var expandMapTitle: String { String(localized: "Expand Map", table: "MainWindow") }
    static var jumpToDayTitle: String { String(localized: "Jump to day", table: "MainWindow") }
    static var routeAccessibilityTitle: String { String(localized: "Chapter route", table: "MainWindow") }

    static func dayRangeText(firstDay: Int?, lastDay: Int?) -> String? {
        guard let first = firstDay else { return nil }
        if let last = lastDay, last > first { return String(localized: "Days \(first)–\(last)", table: "MainWindow") }
        return String(localized: "Day \(first)")
    }

    static func stopDetailText(for stop: PhoneChapterRoute.Stop) -> String {
        let countText = String(localized: "count.photos", defaultValue: "\(stop.photoCount) photos")
        if let days = dayRangeText(firstDay: stop.firstDayNumber, lastDay: stop.lastDayNumber) {
            return String(localized: "\(stop.name) · \(days) (\(countText))", table: "MainWindow")
        }
        return String(localized: "\(stop.name) (\(countText))", table: "MainWindow")
    }

    static func stopsCountText(_ count: Int) -> String { String(localized: "\(count) stops", table: "MainWindow") }
}

/// Ordered geotagged route stops for one chapter on iPhone.
/// Reuses `MapPhotoFacts`, `MapPhotoStops`, `FootprintsPlaceText`, `OfflinePlaces`,
/// `GeoPoint`, and `ChapterDays` from shared sources without forking.
struct PhoneChapterRoute: Equatable, Sendable {
    enum OfflineLookup: Sendable {
        /// Lazily reads `OfflinePlaces.shipped` off-main only if a photo has no place/hint name.
        case lazyShipped
        case custom(OfflinePlaces?)
    }

    struct Stop: Identifiable, Equatable, Hashable, Sendable {
        let id: String; let index: Int; let name: String; let coordinate: GeoPoint
        let photoCount: Int; let firstDayID: String?; let firstDayNumber, lastDayNumber: Int?
    }

    let chapterID, chapterTitle: String
    let stops: [Stop]
    let totalPhotoCount: Int
    let totalDistanceKilometres: Double

    var routeLineText: String { stops.map(\.name).joined(separator: " → ") }
    var hasMultipleStops: Bool { stops.count > 1 }

    var compactCardStops: [Stop] {
        let limit = PhoneChapterRoutePolicy.maxCompactPins
        guard stops.count > limit else { return stops }
        return (0..<limit).reduce(into: []) { picked, slot in
            let idx = Int((Double(slot) * Double(stops.count - 1) / Double(limit - 1)).rounded())
            if picked.last?.id != stops[idx].id { picked.append(stops[idx]) }
        }
    }

    /// Runs `build` off `@MainActor` and prewarms `WorldOutline.shared` on the same background task.
    static func buildAsync(
        chapter: TimelineTrip, visibleDays: [TimelineDay]? = nil, calendar: Calendar = .current,
        offlineLookup: OfflineLookup = .lazyShipped, language: String = FootprintsPlaceText.language
    ) async -> PhoneChapterRoute? {
        await Task.detached(priority: .userInitiated) {
            let built = build(chapter: chapter, visibleDays: visibleDays, calendar: calendar, offlineLookup: offlineLookup, language: language)
            if built != nil { _ = WorldOutline.shared }
            return built
        }.value
    }

    nonisolated static func build(
        chapter: TimelineTrip, visibleDays: [TimelineDay]? = nil, calendar: Calendar = .current,
        offlineLookup: OfflineLookup = .lazyShipped, language: String = FootprintsPlaceText.language
    ) -> PhoneChapterRoute? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsPhoneUITestChapterRouteSamples") { return syntheticUITestRoute(for: chapter, language: language) }
        #endif
        let days = visibleDays ?? chapter.days
        guard !days.isEmpty else { return nil }
        let chapterDays = chapter.chapterDays(calendar: calendar)
        var rawByID: [String: (name: String, dayID: String, dayNum: Int?)] = [:], facts: [MapPhotoFacts] = []
        var cachedOffline: OfflinePlaces?, didLoadOffline = false
        func resolveOffline() -> OfflinePlaces? {
            if !didLoadOffline {
                didLoadOffline = true
                switch offlineLookup { case .lazyShipped: cachedOffline = OfflinePlaces.shipped; case .custom(let db): cachedOffline = db }
            }
            return cachedOffline
        }

        for day in days {
            let dayNum = day.date.flatMap { chapterDays?.number(of: $0) }
            for place in day.places {
                let placeLabel = cleaned(place.cityName) ?? cleaned(place.name)
                for item in place.items {
                    guard let coord = item.coordinate, rawByID[item.id] == nil else { continue }
                    let name = placeLabel ?? cleaned(item.placeHint)
                        ?? offlineName(at: coord, offlinePlaces: resolveOffline(), language: language)
                        ?? FootprintsPlaceText.unknownPlace(at: coord)
                    facts.append(MapPhotoFacts(id: item.id, date: item.date, latitude: coord.latitude, longitude: coord.longitude))
                    rawByID[item.id] = (name, day.id, dayNum)
                }
            }
        }
        guard !facts.isEmpty else { return nil }

        let orderedStops = MapPhotoStops.footprintStops(MapPhotoStops.ordered(facts, visibleIDs: nil), manualCoordinates: [:])
        var order: [String] = []
        var buckets: [String: (displayName: String, latSum: Double, lonSum: Double, count: Int, firstDayID: String?, minDay: Int?, maxDay: Int?)] = [:]
        for stop in orderedStops {
            guard let raw = rawByID[stop.id], let coord = stop.coordinate else { continue }
            let folded = SearchFolding.fold(raw.name), key = folded.isEmpty ? raw.name : folded
            var b = buckets[key] ?? (raw.name, 0, 0, 0, nil, nil, nil)
            if buckets[key] == nil { order.append(key) }
            b.latSum += coord.latitude; b.lonSum += coord.longitude; b.count += 1
            if b.firstDayID == nil { b.firstDayID = raw.dayID }
            if let dn = raw.dayNum { b.minDay = b.minDay.map { min($0, dn) } ?? dn; b.maxDay = b.maxDay.map { max($0, dn) } ?? dn }
            buckets[key] = b
        }
        let builtStops: [Stop] = order.enumerated().compactMap { offset, key in
            guard let b = buckets[key], b.count > 0 else { return nil }
            return Stop(id: "\(chapter.id)-stop-\(offset + 1)", index: offset + 1, name: b.displayName,
                        coordinate: GeoPoint(latitude: b.latSum / Double(b.count), longitude: b.lonSum / Double(b.count)),
                        photoCount: b.count, firstDayID: b.firstDayID, firstDayNumber: b.minDay, lastDayNumber: b.maxDay)
        }
        guard !builtStops.isEmpty else { return nil }
        let km = (1..<builtStops.count).reduce(0.0) { $0 + builtStops[$1 - 1].coordinate.distance(to: builtStops[$1].coordinate) } / 1_000.0
        return PhoneChapterRoute(chapterID: chapter.id, chapterTitle: chapter.name, stops: builtStops, totalPhotoCount: orderedStops.count, totalDistanceKilometres: km)
    }

    static func cameraRegion(for stops: [Stop], focusedStop: Stop? = nil) -> MKCoordinateRegion {
        if let focusedStop { return MKCoordinateRegion(center: focusedStop.coordinate.coordinate, span: MKCoordinateSpan(latitudeDelta: 0.14, longitudeDelta: 0.14)) }
        guard !stops.isEmpty else { return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 20, longitude: 0), span: MKCoordinateSpan(latitudeDelta: 40, longitudeDelta: 40)) }
        if stops.count == 1 { return MKCoordinateRegion(center: stops[0].coordinate.coordinate, span: MKCoordinateSpan(latitudeDelta: 0.16, longitudeDelta: 0.16)) }
        let lats = stops.map(\.coordinate.latitude), lons = stops.map(\.coordinate.longitude)
        let minLat = lats.min()!, maxLat = lats.max()!, minLon = lons.min()!, maxLon = lons.max()!
        let latSpan = min(150, max((maxLat - minLat) * 1.9, 0.03)), lonSpan = min(320, max((maxLon - minLon) * 1.6, 0.03))
        return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: max(-80, min(80, (minLat + maxLat) / 2 - latSpan * 0.09)), longitude: (minLon + maxLon) / 2),
                                  span: MKCoordinateSpan(latitudeDelta: latSpan, longitudeDelta: lonSpan))
    }

    private nonisolated static func cleaned(_ raw: String?) -> String? {
        let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    private nonisolated static func offlineName(at coord: GeoPoint, offlinePlaces: OfflinePlaces?, language: String) -> String? {
        guard let place = offlinePlaces?.place(at: coord) else { return nil }
        return place.town?.name(forLanguage: language) ?? place.countryCode.map { FootprintsPlaceText.countryName(for: $0, language: language) }
    }

    #if DEBUG
    private nonisolated static func syntheticUITestRoute(for chapter: TimelineTrip, language: String) -> PhoneChapterRoute {
        let zh = language.hasPrefix("zh"), days = chapter.days
        let d0 = days.first?.id, d1 = days.dropFirst(2).first?.id ?? d0, d2 = days.dropFirst(3).first?.id ?? d1
        let stops: [Stop] = [
            .init(id: "\(chapter.id)-stop-1", index: 1, name: zh ? "京都" : "Kyoto",
                  coordinate: GeoPoint(latitude: 35.0116, longitude: 135.7681), photoCount: 24, firstDayID: d0, firstDayNumber: 1, lastDayNumber: 2),
            .init(id: "\(chapter.id)-stop-2", index: 2, name: zh ? "宇治" : "Uji",
                  coordinate: GeoPoint(latitude: 34.8893, longitude: 135.8077), photoCount: 8, firstDayID: d1, firstDayNumber: 3, lastDayNumber: 3),
            .init(id: "\(chapter.id)-stop-3", index: 3, name: zh ? "大阪" : "Osaka",
                  coordinate: GeoPoint(latitude: 34.6937, longitude: 135.5023), photoCount: 10, firstDayID: d2, firstDayNumber: 4, lastDayNumber: 4),
        ]
        let km = (stops[0].coordinate.distance(to: stops[1].coordinate) + stops[1].coordinate.distance(to: stops[2].coordinate)) / 1_000.0
        return PhoneChapterRoute(chapterID: chapter.id, chapterTitle: chapter.name, stops: stops, totalPhotoCount: 42, totalDistanceKilometres: km)
    }
    #endif
}

/// Pure geometric projection for the compact route card canvas, keeping stops
/// legible, separated, and clear of the top-right Expand Map pill.
struct PhoneChapterRouteLayout: Equatable, Sendable {
    let points: [CGPoint]
    let landPath: Path?

    static func computeAsync(stops: [PhoneChapterRoute.Stop], in size: CGSize) async -> PhoneChapterRouteLayout {
        await Task.detached(priority: .userInitiated) {
            compute(stops: stops, in: size, outline: WorldOutline.shared)
        }.value
    }

    nonisolated static func compute(stops: [PhoneChapterRoute.Stop], in size: CGSize, outline: WorldOutline) -> PhoneChapterRouteLayout {
        guard !stops.isEmpty, size.width > 0, size.height > 0 else { return .init(points: [], landPath: nil) }
        let box = CGRect(x: 42, y: 20, width: max(size.width - 84, 20), height: max(size.height - 56, 16))
        let squeeze = max(cos((stops.map(\.coordinate.latitude).reduce(0, +) / Double(stops.count)) * .pi / 180), 0.2)
        let xs = stops.map { $0.coordinate.longitude * squeeze }, ys = stops.map { -$0.coordinate.latitude }
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        let width = maxX - minX, height = maxY - minY, span = max(width, height)

        var landPath: Path?, rawPoints: [CGPoint]
        if stops.count == 1 {
            let scale = min(box.width, box.height) / PhoneChapterRoutePolicy.singleStopWorldSpanDegrees
            rawPoints = [CGPoint(x: box.midX, y: box.midY)]
            landPath = buildLandPath(outline: outline, squeeze: squeeze, scale: scale, ox: box.midX - xs[0] * scale, oy: box.midY - ys[0] * scale, size: size)
        } else if span < 0.002 {
            rawPoints = stops.indices.map { i in
                let t = Double(i) / Double(max(stops.count - 1, 1))
                return CGPoint(x: box.minX + box.width * (0.1 + 0.8 * t), y: box.midY + sin(t * .pi) * -box.height * 0.35)
            }
        } else {
            let scale = min(box.width / max(width, span * 0.28), box.height / max(height, span * 0.28))
            let ox = box.midX - (minX + width / 2) * scale, oy = box.midY - (minY + height / 2) * scale
            rawPoints = stops.indices.map { CGPoint(x: xs[$0] * scale + ox, y: ys[$0] * scale + oy) }
            if span >= PhoneChapterRoutePolicy.outlineMinimumSpanDegrees {
                landPath = buildLandPath(outline: outline, squeeze: squeeze, scale: scale, ox: ox, oy: oy, size: size)
            }
        }

        if rawPoints.count > 1 && rawPoints.count <= PhoneChapterRoutePolicy.maxCompactPins {
            let minGap = min(PhoneChapterRoutePolicy.compactPinMinSpacing, box.width / CGFloat(rawPoints.count))
            let sorted = rawPoints.indices.sorted { rawPoints[$0].x < rawPoints[$1].x }
            for i in 1..<sorted.count {
                let prev = sorted[i - 1], curr = sorted[i]
                if abs(rawPoints[curr].y - rawPoints[prev].y) < 28 && (rawPoints[curr].x - rawPoints[prev].x) < minGap {
                    let push = (minGap - (rawPoints[curr].x - rawPoints[prev].x)) / 2
                    rawPoints[prev].x = max(box.minX, rawPoints[prev].x - push)
                    rawPoints[curr].x = min(box.maxX, rawPoints[curr].x + push)
                }
            }
        }
        // Keep top-right pins completely below the Expand Map pill (including longer German labels),
        // checked after horizontal separation so a nudged pin cannot enter the pill zone.
        for i in rawPoints.indices where rawPoints[i].x > size.width - 144 && rawPoints[i].y < 52 { rawPoints[i].y = min(box.maxY, 54) }
        return PhoneChapterRouteLayout(points: rawPoints, landPath: landPath)
    }

    private nonisolated static func buildLandPath(outline: WorldOutline, squeeze: Double, scale: Double, ox: Double, oy: Double, size: CGSize) -> Path? {
        guard !outline.rings.isEmpty else { return nil }
        let v = CGRect(origin: .zero, size: size).insetBy(dx: -6, dy: -6)
        let w = (v.minX - ox) / scale / squeeze, e = (v.maxX - ox) / scale / squeeze
        let n = -(v.minY - oy) / scale, s = -(v.maxY - oy) / scale
        let rings = outline.rings(longitudes: min(w, e)...max(w, e), latitudes: min(s, n)...max(s, n))
        guard !rings.isEmpty else { return nil }
        var path = Path()
        for ring in rings {
            guard let first = ring.points.first else { continue }
            path.move(to: CGPoint(x: first.x * squeeze * scale + ox, y: -first.y * scale + oy))
            for pt in ring.points.dropFirst() { path.addLine(to: CGPoint(x: pt.x * squeeze * scale + ox, y: -pt.y * scale + oy)) }
            path.closeSubpath()
        }
        return path
    }
}

/// Bounded in-memory caches for routes and compact layouts so re-renders, stop
/// taps, and pop-backs from `WritingPage` do zero main-thread work or jumps.
@MainActor
enum PhoneChapterRouteCache {
    struct LayoutKey: Hashable {
        let stops: [PhoneChapterRoute.Stop]; let widthBucket, heightBucket: Int
        init(stops: [PhoneChapterRoute.Stop], size: CGSize) {
            self.stops = stops
            self.widthBucket = Int((size.width * 2).rounded()); self.heightBucket = Int((size.height * 2).rounded())
        }
    }

    private static var routes: [String: PhoneChapterRoute?] = [:], routeOrder: [String] = []
    private static var layouts: [LayoutKey: PhoneChapterRouteLayout] = [:], layoutOrder: [LayoutKey] = []
    private static let limit = 32

    static func route(for key: String) -> PhoneChapterRoute?? { routes[key] }
    static func storeRoute(_ route: PhoneChapterRoute?, for key: String) {
        if routes[key] == nil { routeOrder.append(key) }
        routes[key] = route
        if routeOrder.count > limit { routes[routeOrder.removeFirst()] = nil }
    }

    static func layout(for key: LayoutKey) -> PhoneChapterRouteLayout? { layouts[key] }
    static func storeLayout(_ layout: PhoneChapterRouteLayout, for key: LayoutKey) {
        if layouts[key] == nil { layoutOrder.append(key) }
        layouts[key] = layout
        if layoutOrder.count > limit { layouts[layoutOrder.removeFirst()] = nil }
    }

    static func resetForTesting() { routes.removeAll(); routeOrder.removeAll(); layouts.removeAll(); layoutOrder.removeAll() }
}

extension View {
    /// Attaches a 1 pt top-edge scroll target so `ScrollViewReader.scrollTo(anchorID, anchor: dayJumpAnchor)`
    /// aligns the day header cleanly below the collapsed top bar regardless of section height.
    func phoneChapterRouteDayAnchor(dayID: String) -> some View {
        overlay(alignment: .top) {
            Color.clear.frame(height: 1)
                .allowsHitTesting(false)
                .id(PhoneChapterRoutePolicy.dayAnchorID(dayID))
        }
    }
}

/// Async off-main host mounted in `ChapterReadPage`: reads from `PhoneChapterRouteCache`
/// immediately on cache hit (zero pop-back jump) and computes once off-main on miss.
struct PhoneChapterRouteSection: View {
    let chapter: TimelineTrip
    let visibleDays: [TimelineDay]
    let shelfRevision: Int
    let calendar: Calendar
    let onSelectDay: (String) -> Void

    @State private var loadedKey: String?
    @State private var loadedRoute: PhoneChapterRoute?

    private var cacheKey: String {
        Self.cacheKey(chapter: chapter, visibleDays: visibleDays, shelfRevision: shelfRevision, calendar: calendar)
    }

    /// Two filters can leave as many photos between the same days, so with a
    /// filter on, the key names the photos themselves.
    static func cacheKey(chapter: TimelineTrip, visibleDays: [TimelineDay], shelfRevision: Int, calendar: Calendar) -> String {
        let count: Int = visibleDays.reduce(0) { $0 + $1.media.photos + $1.media.videos }
        var photos = "all"
        if count != chapter.itemCount {
            var hasher = Hasher()
            for day in visibleDays {
                for place in day.places {
                    for item in place.items { hasher.combine(item.id) }
                }
            }
            photos = "\(count)-\(hasher.finalize())"
        }
        return "\(chapter.id)|\(shelfRevision)|\(photos)|\(calendar.identifier)"
    }

    private var isResolved: Bool {
        PhoneChapterRouteCache.route(for: cacheKey) != nil || loadedKey == cacheKey
    }

    private var activeRoute: PhoneChapterRoute? {
        if let hit = PhoneChapterRouteCache.route(for: cacheKey) { return hit }
        return loadedKey == cacheKey ? loadedRoute : nil
    }

    @ViewBuilder
    var body: some View {
        if let route = activeRoute {
            PhoneChapterRouteCard(route: route, onSelectDay: onSelectDay)
                .task(id: cacheKey) { await loadIfNeeded() }
        } else if !isResolved {
            Color.clear
                .frame(height: chapter.routeStops.isEmpty ? 0 : PhoneChapterRoutePolicy.mapAreaHeight + 34)
                .accessibilityHidden(true)
                .task(id: cacheKey) { await loadIfNeeded() }
        }
    }

    private func loadIfNeeded() async {
        let key = cacheKey
        if let hit = PhoneChapterRouteCache.route(for: key) { loadedRoute = hit; loadedKey = key; return }
        let built = await PhoneChapterRoute.buildAsync(chapter: chapter, visibleDays: visibleDays, calendar: calendar)
        guard !Task.isCancelled else { return }
        PhoneChapterRouteCache.storeRoute(built, for: key)
        loadedRoute = built; loadedKey = key
    }
}

/// Shared numbered stop marker for both the compact card and expanded MapKit map.
private struct PhoneChapterRoutePinBadge: View {
    let stop: PhoneChapterRoute.Stop
    let isSelected, compact: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
        let dotSide: CGFloat = compact ? (isSelected ? 22 : 18) : (isSelected ? 26 : 22)
        let minTouch: CGFloat = compact ? 36 : PhoneMetrics.control
        Button(action: action) {
            VStack(spacing: compact ? 2 : 3) {
                Text("\(stop.index)").font(compact ? .caption2.weight(.bold) : .caption.weight(.bold)).monospacedDigit()
                    .foregroundStyle(isSelected ? .white : Paper.ink).frame(width: dotSide, height: dotSide)
                    .background(isSelected ? Paper.accent : Paper.raised, in: Circle())
                    .overlay(Circle().strokeBorder(isSelected ? Paper.printPaper : Paper.accent, lineWidth: compact ? 2 : 2.5))
                    .shadow(color: Paper.shadow.opacity(compact ? 0.22 : 0.28), radius: compact ? 2 : 3, y: 1)
                Text(stop.name).font(.caption2.weight(.semibold)).lineLimit(1)
                    .foregroundStyle(!compact && isSelected ? .white : Paper.ink)
                    .padding(.horizontal, compact ? 6 : 8).padding(.vertical, compact ? 1 : 3)
                    .background(!compact && isSelected ? Paper.accent : Paper.raised.opacity(0.94), in: Capsule())
                    .shadow(color: Paper.shadow.opacity(compact ? 0.14 : 0.18), radius: compact ? 2 : 3, y: 1)
            }
            .frame(minWidth: minTouch, minHeight: minTouch).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(stop.name).accessibilityValue(PhoneChapterRouteCopy.stopDetailText(for: stop))
        .accessibilityAddTraits(isSelected ? .isSelected : []).accessibilityIdentifier(identifier)
    }
}

/// Compact warm-paper / warm-night route card embedded under the chapter cover
/// and trip memories (122–148 pt), expanding via native zoom transition to a
/// full-screen interactive MapKit map.
struct PhoneChapterRouteCard: View {
    let route: PhoneChapterRoute
    let onSelectDay: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var zoomNamespace
    @State private var selectedStopIndex = 0
    @State private var isShowingLargeMap = false
    @State private var pendingJumpDayID: String?
    @State private var previewSize: CGSize = .zero
    @State private var loadedLayoutKey: PhoneChapterRouteCache.LayoutKey?
    @State private var loadedLayout: PhoneChapterRouteLayout?

    private var compactStops: [PhoneChapterRoute.Stop] { route.compactCardStops }
    private var safeIndex: Int { min(selectedStopIndex, max(route.stops.count - 1, 0)) }
    private var selectedStop: PhoneChapterRoute.Stop { route.stops[safeIndex] }
    private var transitionID: String { "chapter-route-\(route.chapterID)" }
    private var layoutKey: PhoneChapterRouteCache.LayoutKey { .init(stops: compactStops, size: previewSize) }
    private var activeLayout: PhoneChapterRouteLayout {
        if let hit = PhoneChapterRouteCache.layout(for: layoutKey) { return hit }
        return loadedLayoutKey == layoutKey ? (loadedLayout ?? .init(points: [], landPath: nil)) : .init(points: [], landPath: nil)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous), night = colorScheme == .dark
        VStack(spacing: 0) { mapPreview(night: night).frame(height: PhoneChapterRoutePolicy.mapAreaHeight); footerRow }
            .background(Paper.raised, in: shape).clipShape(shape)
            .overlay(shape.strokeBorder(Paper.ink.opacity(night ? 0.08 : 0.06), lineWidth: 0.5))
            .shadow(color: Paper.shadow.opacity(night ? 0.28 : 0.06), radius: night ? 10 : 8, y: night ? 6 : 4)
            .matchedTransitionSource(id: transitionID, in: zoomNamespace)
            .fullScreenCover(isPresented: $isShowingLargeMap, onDismiss: {
                if let dayID = pendingJumpDayID { pendingJumpDayID = nil; onSelectDay(dayID) }
            }) {
                PhoneChapterRouteMapView(route: route, initialStopIndex: safeIndex,
                                         onSelectDay: { dayID in pendingJumpDayID = dayID; isShowingLargeMap = false },
                                         onClose: { isShowingLargeMap = false })
                    .navigationTransition(.zoom(sourceID: transitionID, in: zoomNamespace))
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(PhoneChapterRouteCopy.routeAccessibilityTitle).accessibilityIdentifier("chapter.route.card")
    }

    private func mapPreview(night: Bool) -> some View {
        let layout = activeLayout
        return ZStack(alignment: .topTrailing) {
            Button { isShowingLargeMap = true } label: {
                Canvas { context, size in drawCompactCanvas(context: &context, size: size, layout: layout, night: night) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityHidden(true).accessibilityIdentifier("chapter.route.canvas")

            ForEach(Array(compactStops.enumerated()), id: \.element.id) { idx, stop in
                if idx < layout.points.count {
                    let isSelected = stop.id == selectedStop.id
                    PhoneChapterRoutePinBadge(stop: stop, isSelected: isSelected, compact: true, identifier: "chapter.route.stop.\(stop.index)") {
                        if isSelected, let dayID = stop.firstDayID { onSelectDay(dayID) }
                        else if let fullIdx = route.stops.firstIndex(where: { $0.id == stop.id }) {
                            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { selectedStopIndex = fullIdx }
                        }
                    }
                    .position(layout.points[idx])
                }
            }

            Button { isShowingLargeMap = true } label: {
                HStack(spacing: 3) { Text(verbatim: PhoneChapterRouteCopy.expandMapTitle); Image(systemName: "arrow.up.right").imageScale(.small).accessibilityHidden(true) }
                    .font(.caption2.weight(.semibold)).foregroundStyle(Paper.accent)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Paper.raised.opacity(0.94), in: Capsule())
                    .overlay(Capsule().strokeBorder(Paper.ink.opacity(night ? 0.10 : 0.06), lineWidth: 0.5))
                    .shadow(color: Paper.shadow.opacity(night ? 0.30 : 0.10), radius: 4, y: 2)
            }
            .buttonStyle(.plain).padding(8).accessibilityIdentifier("chapter.route.expand")
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            guard newSize.width > 0, newSize.height > 0, newSize != previewSize else { return }
            previewSize = newSize
        }
        .task(id: layoutKey) {
            let key = layoutKey, size = previewSize
            guard size.width > 0, size.height > 0 else { return }
            if let hit = PhoneChapterRouteCache.layout(for: key) { loadedLayout = hit; loadedLayoutKey = key; return }
            let computed = await PhoneChapterRouteLayout.computeAsync(stops: compactStops, in: size)
            guard !Task.isCancelled else { return }
            PhoneChapterRouteCache.storeLayout(computed, for: key)
            loadedLayout = computed; loadedLayoutKey = key
        }
    }

    private func drawCompactCanvas(context: inout GraphicsContext, size: CGSize, layout: PhoneChapterRouteLayout, night: Bool) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(night ? Paper.canvas : Paper.well))
        if let land = layout.landPath {
            context.fill(land, with: .color(night ? Paper.well : Paper.raised))
            context.stroke(land, with: .color(Paper.rule.opacity(night ? 0.6 : 0.8)), style: StrokeStyle(lineWidth: 0.8, lineJoin: .round))
        } else {
            var hill = Path(); hill.move(to: CGPoint(x: 0, y: size.height * 0.28))
            hill.addQuadCurve(to: CGPoint(x: size.width, y: size.height * 0.34), control: CGPoint(x: size.width * 0.48, y: size.height * 0.06))
            hill.addLine(to: CGPoint(x: size.width, y: size.height)); hill.addLine(to: CGPoint(x: 0, y: size.height)); hill.closeSubpath()
            context.fill(hill, with: .color(night ? Paper.well : Paper.raised))
        }
        var dots = Path()
        for x in stride(from: 10.0, to: size.width, by: 16) { for y in stride(from: 10.0, to: size.height, by: 16) { dots.addEllipse(in: CGRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2)) } }
        context.fill(dots, with: .color(Paper.rule.opacity(night ? 0.35 : 0.55)))
        guard layout.points.count > 1 else { return }
        var routePath = Path(); routePath.move(to: layout.points[0])
        for i in 1..<layout.points.count {
            let from = layout.points[i - 1], to = layout.points[i]
            let mid = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2), bend: CGFloat = i.isMultiple(of: 2) ? 0.16 : -0.16
            routePath.addQuadCurve(to: to, control: CGPoint(x: mid.x - (to.y - from.y) * bend, y: mid.y + (to.x - from.x) * bend))
        }
        context.stroke(routePath, with: .color(Paper.accent), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [5.5, 4.5]))
    }

    private var footerRow: some View {
        let summary = Button {
            if let dayID = selectedStop.firstDayID { onSelectDay(dayID) } else { isShowingLargeMap = true }
        } label: {
            Text(verbatim: PhoneChapterRouteCopy.stopDetailText(for: selectedStop))
                .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(Paper.accent).lineLimit(1)
        }
        .buttonStyle(.plain).accessibilityIdentifier("chapter.route.selectedSummary")

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(route.routeLineText).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(2); summary
                }
            } else {
                HStack(spacing: 8) {
                    Text(route.routeLineText).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                    Spacer(minLength: 4); summary.layoutPriority(1)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

/// Full-screen interactive MapKit route view expanded from `PhoneChapterRouteCard`.
private struct PhoneChapterRouteMapView: View {
    let route: PhoneChapterRoute
    let onSelectDay: (String) -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedStopIndex: Int
    @State private var cameraPosition: MapCameraPosition

    init(route: PhoneChapterRoute, initialStopIndex: Int, onSelectDay: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        self.route = route; self.onSelectDay = onSelectDay; self.onClose = onClose
        _selectedStopIndex = State(initialValue: min(initialStopIndex, max(route.stops.count - 1, 0)))
        _cameraPosition = State(initialValue: .region(PhoneChapterRoute.cameraRegion(for: route.stops)))
    }

    private var selectedStop: PhoneChapterRoute.Stop { route.stops[min(selectedStopIndex, max(route.stops.count - 1, 0))] }

    var body: some View {
        Map(position: $cameraPosition, interactionModes: [.pan, .zoom, .rotate, .pitch]) {
            if route.stops.count > 1 {
                ForEach(1..<route.stops.count, id: \.self) { idx in
                    let coords = [route.stops[idx - 1].coordinate.coordinate, route.stops[idx].coordinate.coordinate]
                    MapPolyline(MKGeodesicPolyline(coordinates: coords, count: coords.count))
                        .stroke(Paper.accent.opacity(0.9), style: StrokeStyle(lineWidth: 2.8, lineCap: .round, dash: [6, 5]))
                        .mapOverlayLevel(level: .aboveRoads)
                }
            }
            ForEach(Array(route.stops.enumerated()), id: \.element.id) { idx, stop in
                Annotation(coordinate: stop.coordinate.coordinate, anchor: .bottom) {
                    PhoneChapterRoutePinBadge(stop: stop, isSelected: idx == selectedStopIndex, compact: false,
                                              identifier: "chapter.route.map.pin.\(stop.index)") { selectStop(idx) }
                } label: { EmptyView() }
            }
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
        .ignoresSafeArea().overlay(alignment: .top) { topChrome }.overlay(alignment: .bottom) { bottomPanel }
        .foregroundStyle(Paper.ink).tint(Paper.accent)
        .accessibilityElement(children: .contain).accessibilityIdentifier("chapter.route.map")
    }

    private var topChrome: some View {
        HStack(spacing: 8) {
            PhoneGlassButton("Close", symbol: "xmark", glass: .regular, iconOnly: true, action: onClose).accessibilityIdentifier("chapter.route.map.close")
            Spacer(minLength: 0)
            if !route.chapterTitle.isEmpty {
                Text(route.chapterTitle).font(.subheadline.weight(.semibold)).lineLimit(1).foregroundStyle(Paper.ink)
                    .padding(.horizontal, 14).padding(.vertical, 8).glassEffect(.regular.tint(Paper.raised.opacity(0.8)), in: Capsule())
            }
            Spacer(minLength: 0)
            PhoneGlassButton("All", glass: .regular) {
                withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                    cameraPosition = .region(PhoneChapterRoute.cameraRegion(for: route.stops))
                }
            }
            .accessibilityIdentifier("chapter.route.map.fitAll")
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 8)
    }

    private var bottomPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(route.routeLineText).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("chapter.route.map.headline")
                Text(verbatim: PhoneChapterRouteCopy.stopsCountText(route.stops.count)).font(.caption).monospacedDigit().foregroundStyle(Paper.muted)
            }
            if route.hasMultipleStops {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(route.stops.enumerated()), id: \.element.id) { idx, stop in
                            let selected = idx == selectedStopIndex
                            Button { selectStop(idx) } label: {
                                HStack(spacing: 4) { Text("\(stop.index)").font(.caption2.weight(.bold)).monospacedDigit(); Text(stop.name).font(.caption.weight(.medium)).lineLimit(1) }
                                    .foregroundStyle(selected ? .white : Paper.ink).padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(selected ? Paper.accent : Paper.well, in: Capsule())
                            }
                            .buttonStyle(.plain).accessibilityIdentifier("chapter.route.map.chip.\(stop.index)")
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Text(verbatim: PhoneChapterRouteCopy.stopDetailText(for: selectedStop))
                    .font(.footnote).monospacedDigit().foregroundStyle(Paper.muted).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("chapter.route.map.selectedDetail")
                if let dayID = selectedStop.firstDayID {
                    Button { onSelectDay(dayID) } label: {
                        HStack(spacing: 2) { Text(verbatim: PhoneChapterRouteCopy.jumpToDayTitle); Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true) }
                            .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent)
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("chapter.route.map.jumpToDay")
                }
            }
        }
        .phoneGlassPanel(solid: true).padding(.horizontal, PhoneMetrics.screenInset).padding(.bottom, 10)
        .accessibilityElement(children: .contain).accessibilityIdentifier("chapter.route.map.bottomCard")
    }

    private func selectStop(_ index: Int) {
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            selectedStopIndex = index
            if index < route.stops.count { cameraPosition = .region(PhoneChapterRoute.cameraRegion(for: route.stops, focusedStop: route.stops[index])) }
        }
    }
}
