import CoreLocation
import Foundation
import MapKit
import MomentsCore
import SwiftData
import SwiftUI

/// Centralized visibility and display policy for Mac Footprints "Places to Visit" (Batch 5 CB1).
struct MacWishlistPolicy: Equatable, Sendable {
    static let current = MacWishlistPolicy()
    static let showsPinsStorageKey = "map.wishlist.showsPins"
    let displayPolicy: WishlistDisplayPolicy
    let hidesOnScopedMapOverlay: Bool

    init(displayPolicy: WishlistDisplayPolicy = .default, hidesOnScopedMapOverlay: Bool = true) {
        self.displayPolicy = displayPolicy; self.hidesOnScopedMapOverlay = hidesOnScopedMapOverlay
    }

    func isAvailable(isTopLevelFootprints: Bool, featureEnabled: Bool = CoupleRitualsFlag.isEnabled) -> Bool {
        featureEnabled && (!hidesOnScopedMapOverlay || isTopLevelFootprints)
    }
}

struct MacWishlistUIState {
    var showingPopover = false; var pinPopoverID: String?
    var showingAddSheet = false
    var highlightedID: String?; var dismissalState = MacWishlistBridge.readDismissalState()
    var litUpNotice: (id: String, name: String)?
    var litUpPin: (id: String, name: String, point: GeoPoint)?
    var tripNames: [String: String] = [:]
    var confirmationTask: Task<Void, Never>?

    var isAnyPopoverOpen: Bool { showingPopover || pinPopoverID != nil }

    mutating func handlePinTap(wishID: String, showsWorldSummary: Bool) {
        highlightedID = wishID
        if showsWorldSummary { pinPopoverID = nil; showingPopover = true }
        else { showingPopover = false; pinPopoverID = wishID }
    }

    mutating func handleWorldSummaryVisibilityChange(isShown: Bool) {
        if isShown { pinPopoverID = nil } else { showingPopover = false }
    }

    mutating func handlePinsVisibilityChange(showsPins: Bool) {
        if !showsPins { pinPopoverID = nil }
    }

    mutating func handleWishRemovedFromPins(wishID: String) {
        if pinPopoverID == wishID { pinPopoverID = nil }
    }

    mutating func toggleStatsPopover() { pinPopoverID = nil; showingPopover.toggle() }
    mutating func closeAllPopovers() { showingPopover = false; pinPopoverID = nil }
    mutating func openAddSheet() { closeAllPopovers(); showingAddSheet = true }
}

/// Everything the match of wishes against photos reads. The map asks for the
/// match several times per redraw; an equal input is answered by `LastResult`.
struct MacWishlistMatchInput: Equatable {
    let wishes: [WishlistEntry]
    let snapshot: FootprintsSnapshot
    let geocoding: [String: FootprintsGeocodeResult]
    let offline: [String: OfflinePlace]
    let context: MapTogetherContext
    let manualCoordinates: [String: GeoPoint]
    let dismissalState: WishlistDismissalState
    var policy = WishlistDisplayPolicy.default
    var language = Locale.preferredLanguages.first ?? "en"
}

/// Pure, headless-testable bridge connecting SwiftData `WishlistPlace`, `MapScreen` geocoding,
/// `LocalDecision` dismissals, and `MomentsCore.WishlistMatcher`.
enum MacWishlistBridge {
    static func entries(from places: [WishlistPlace]) -> [WishlistEntry] {
        places.map {
            let pt = ($0.latitude != nil && $0.longitude != nil) ? GeoPoint(latitude: $0.latitude!, longitude: $0.longitude!) : nil
            return WishlistEntry(id: $0.id, displayName: $0.displayName, countryCode: $0.countryCode,
                                 cityName: $0.cityName, coordinate: pt, createdAt: $0.createdAt, visitedAt: $0.visitedAt)
        }
    }

    static func makePhotoEvidence(
        snapshot: FootprintsSnapshot, geocoding: [String: FootprintsGeocodeResult], offline: [String: OfflinePlace],
        context: MapTogetherContext, manualCoordinates: [String: GeoPoint], language: String = Locale.preferredLanguages.first ?? "en"
    ) -> [WishlistPhotoEvidence] {
        func point(for id: String, fact: MapPhotoFacts?) -> GeoPoint? {
            if let manual = manualCoordinates[id] { return manual }
            guard let lat = fact?.latitude, let lon = fact?.longitude else { return nil }
            return GeoPoint(latitude: lat, longitude: lon)
        }
        let stops = snapshot.cityClusters.flatMap { c -> [WishlistPhotoEvidence] in
            let geo = geocoding[c.id], off = offline[c.id]
            let country = geo?.countryCode ?? off?.countryCode, city = geo?.cityName ?? off?.town?.name(forLanguage: language)
            return c.stopIDs.map { id in
                let fact = context.factsByID[id]
                return WishlistPhotoEvidence(id: id, capturedAt: fact?.date, countryCode: country, cityName: city,
                                             coordinate: point(for: id, fact: fact), tripID: context.signalsByID[id]?.tripID)
            }
        }
        let journeys = snapshot.journeys.flatMap { $0.cluster.stopIDs }.map { id in
            let fact = context.factsByID[id]
            return WishlistPhotoEvidence(id: id, capturedAt: fact?.date, coordinate: point(for: id, fact: fact),
                                         tripID: context.signalsByID[id]?.tripID, isInTransit: true)
        }
        return stops + journeys
    }

    static func evaluate(_ input: MacWishlistMatchInput) -> WishlistMatchResult {
        WishlistMatcher.evaluate(
            wishes: input.wishes,
            photos: makePhotoEvidence(snapshot: input.snapshot, geocoding: input.geocoding, offline: input.offline,
                                      context: input.context, manualCoordinates: input.manualCoordinates, language: input.language),
            dismissalState: input.dismissalState, policy: input.policy
        )
    }

    static func readDismissalState(from store: any DecisionStore = LibraryDecisions.shared) -> WishlistDismissalState {
        WishlistDismissalState.decode(store.string(forKey: WishlistDismissalState.decisionKey))
    }

    @discardableResult
    static func dismissArrival(_ match: WishlistArrivalMatch, in store: any DecisionStore = LibraryDecisions.shared, now: Date = .now) -> WishlistDismissalState {
        var state = readDismissalState(from: store); state.dismiss(match, at: now)
        store.set(state.encoded(), forKey: WishlistDismissalState.decisionKey); return state
    }

    @discardableResult
    static func clearDismissal(wishID: String, in store: any DecisionStore = LibraryDecisions.shared) -> WishlistDismissalState {
        var state = readDismissalState(from: store); guard state.contains(wishID: wishID) else { return state }
        state.clear(wishID: wishID); store.set(state.encoded(), forKey: WishlistDismissalState.decisionKey); return state
    }

    static func localizedCountryName(for countryCode: String?, locale: Locale = .current) -> String? {
        guard let code = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else { return nil }
        return locale.localizedString(forRegionCode: code.uppercased())
    }

    static func proposerInitial(for name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?" }
    static func normalizedReason(_ raw: String) -> String? { let s = raw.trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? nil : s }

    @MainActor @discardableResult
    static func addWish(
        displayName: String, cityName: String?, countryCode: String?, point: GeoPoint?,
        reason: String?, in context: ModelContext, now: Date = .now
    ) -> WishlistPlace? {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return nil }
        let city = cityName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let country = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let place = WishlistPlace(
            displayName: trimmed, cityName: (city?.isEmpty == false ? city : nil) ?? trimmed,
            countryCode: country?.isEmpty == false ? country : nil, latitude: point?.latitude, longitude: point?.longitude,
            proposedByAccountID: MomentsAccount.localID, reason: reason.flatMap(normalizedReason),
            createdAt: now, updatedAt: now, updatedBy: MomentsAccount.localID
        )
        context.insert(place); _ = context.saveOrReport(); return place
    }

    @MainActor @discardableResult
    static func markVisited(_ place: WishlistPlace, visitedAt: Date, tripID: String?, in context: ModelContext, now: Date = .now) -> Bool {
        place.visitedAt = visitedAt; place.visitedTripID = tripID; place.updatedAt = now; place.updatedBy = MomentsAccount.localID
        return context.saveOrReport()
    }

    @MainActor @discardableResult
    static func reopen(_ place: WishlistPlace, in context: ModelContext, dismissalStore: any DecisionStore = LibraryDecisions.shared, now: Date = .now) -> Bool {
        place.visitedAt = nil; place.visitedTripID = nil; place.updatedAt = now; place.updatedBy = MomentsAccount.localID
        _ = clearDismissal(wishID: place.id, in: dismissalStore); return context.saveOrReport()
    }

    @MainActor @discardableResult
    static func remove(_ place: WishlistPlace, in context: ModelContext, dismissalStore: any DecisionStore = LibraryDecisions.shared) -> Bool {
        let id = place.id; context.delete(place); _ = clearDismissal(wishID: id, in: dismissalStore); return context.saveOrReport()
    }

    @MainActor
    static func tripNames(for places: [WishlistPlace], in context: ModelContext) -> [String: String] {
        let needed = Set(places.compactMap(\.visitedTripID)); guard !needed.isEmpty else { return [:] }
        let trips = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        return Dictionary(trips.filter { needed.contains($0.id) }.map { ($0.id, $0.effectiveName) }, uniquingKeysWith: { first, _ in first })
    }
}

struct WishlistPlaceCandidate: Identifiable, Equatable, Sendable {
    let id: String; let displayName: String; let cityName: String?; let countryCode: String?; let detail: String; let point: GeoPoint
}

/// Only typed words leave the device (same rule as `PlaceSearch`); UI tests use offline samples.
enum WishlistPlaceLookup {
    static func search(_ query: String) async throws -> [WishlistPlaceCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return [] }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
            let q = trimmed.lowercased()
            let pool = [
                WishlistPlaceCandidate(id: "syn-reykjavik", displayName: "Reykjavik", cityName: "Reykjavik", countryCode: "IS", detail: "Iceland", point: GeoPoint(latitude: 64.1466, longitude: -21.9426)),
                WishlistPlaceCandidate(id: "syn-otaru", displayName: "Otaru", cityName: "Otaru", countryCode: "JP", detail: "Hokkaido, Japan", point: GeoPoint(latitude: 43.1907, longitude: 140.9947)),
                WishlistPlaceCandidate(id: "syn-zurich", displayName: "Zurich", cityName: "Zurich", countryCode: "CH", detail: "Switzerland", point: GeoPoint(latitude: 47.3769, longitude: 8.5417))
            ]
            let hits = pool.filter { $0.displayName.lowercased().contains(q) || $0.detail.lowercased().contains(q) }
            return hits.isEmpty ? [pool[0]] : hits
        }
        #endif
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed; request.resultTypes = [.address, .pointOfInterest]
        return try await MKLocalSearch(request: request).start().mapItems.prefix(6).enumerated().map { idx, item in
            let pm = item.placemark, name = item.name ?? pm.locality ?? pm.name ?? trimmed
            let detail = [pm.administrativeArea, pm.country].compactMap { $0 }.filter { $0 != name }.joined(separator: ", ")
            return WishlistPlaceCandidate(id: "\(idx)-\(name)", displayName: name, cityName: pm.locality ?? pm.administrativeArea ?? name,
                                          countryCode: pm.isoCountryCode, detail: detail, point: GeoPoint(pm.coordinate))
        }
    }
}

/// Disclosure button merged into the Footprints top-left stats bar (`N To visit`).
struct MacWishlistStatButton: View {
    let count: Int?; let isActive: Bool; let action: () -> Void
    @State private var isHovered = false
    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let count { Text(count, format: .number).font(.headline.monospacedDigit()).foregroundStyle(isActive ? Paper.accent : Paper.ink) }
                else { Image(systemName: "sparkle").font(.caption).foregroundStyle(isActive ? Paper.accent : Paper.muted).accessibilityHidden(true) }
                Text("To visit", tableName: "MainWindow").font(.caption).foregroundStyle(isActive ? Paper.accent : Paper.muted)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(isActive ? Paper.accent : Paper.muted).accessibilityHidden(true)
            }.padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous).fill(isActive ? Paper.accent.opacity(0.08) : (isHovered ? Paper.wellHover : Color.clear)))
                .contentShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        }.buttonStyle(.plain).onHover { isHovered = $0 }
            .help(String(localized: "Places to visit", table: "MainWindow")).accessibilityIdentifier("map.stats.wishlist")
    }
}

/// Hollow dashed warm-paper marker for a wished place on the Footprints map.
struct MacWishlistPinView: View {
    let wishID: String; let displayName: String; let isOwn: Bool; let isArriving: Bool; let isLitUp: Bool; let reduceMotion: Bool; let action: () -> Void
    private var ringColor: Color { (isArriving || isLitUp) ? Paper.positive : (isOwn ? Paper.accent : Paper.partner) }
    private var suffix: String { (isArriving || isLitUp) ? String(localized: "Wish lit up", table: "MainWindow") : String(localized: "To visit", table: "MainWindow") }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack {
                    if isArriving || isLitUp { Circle().fill(Paper.positive.opacity(0.18)).frame(width: 38, height: 38) }
                    Circle().fill(Paper.raised.opacity(0.95)).frame(width: 30, height: 30)
                    Circle().strokeBorder(ringColor, style: isLitUp ? StrokeStyle(lineWidth: 2) : StrokeStyle(lineWidth: 1.5, dash: [3.5, 2.5])).frame(width: 30, height: 30)
                    Image(systemName: isLitUp ? "checkmark" : (isArriving ? "sparkle" : "star")).font(.caption.weight(.semibold)).foregroundStyle(ringColor).accessibilityHidden(true)
                }.shadow(color: Paper.shadow.opacity(0.18), radius: 4, y: 2)
                Text(verbatim: "\(displayName) · \(suffix)").font(.caption.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 3).background(Paper.raised.opacity(0.94), in: Capsule()).shadow(color: Paper.shadow.opacity(0.14), radius: 3, y: 1)
            }.animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isLitUp)
        }.buttonStyle(.plain).contentShape(Rectangle())
            .help("\(displayName) · \(suffix)").accessibilityLabel("\(displayName), \(suffix)").accessibilityIdentifier("map.wishlist.pin.\(wishID)")
    }
}

/// Quiet arrival prompt (or transient sage confirmation) floating beneath the Footprints top bar.
struct MacWishlistOverlayBanner: View {
    let litUpName: String?; let prompt: WishlistArrivalMatch?; let onAccept: (WishlistArrivalMatch) -> Void; let onDismiss: (WishlistArrivalMatch) -> Void
    var body: some View {
        if let litUpName {
            PaperStatus(.done, String(format: String(localized: "Added “%@” to your footprints", table: "MainWindow"), litUpName))
                .font(.callout).padding(.horizontal, 14).padding(.vertical, 8).paperFloatingPanel()
                .padding(.horizontal, 14).accessibilityIdentifier("map.wishlist.arrival.confirmed").transition(.opacity)
        } else if let prompt {
            HStack(spacing: 12) {
                Image(systemName: "sparkle").font(.callout.weight(.semibold)).foregroundStyle(Paper.positive)
                    .frame(width: 28, height: 28).background(Paper.positive.opacity(0.14), in: Circle()).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: String(localized: "You made it to “%@”", table: "MainWindow"), prompt.displayName)).font(.headline).foregroundStyle(Paper.ink)
                    Text("\(prompt.photoCount) photos landed here — add it to your footprints?", tableName: "MainWindow").font(.caption).foregroundStyle(Paper.muted)
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Button { onAccept(prompt) } label: { Text("Add to footprints", tableName: "MainWindow").font(.callout.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6).background(Paper.positive, in: Capsule()) }
                        .buttonStyle(.plain).accessibilityIdentifier("map.wishlist.arrival.accept")
                    Button { onDismiss(prompt) } label: { Text("Keep for now", tableName: "MainWindow").font(.callout).foregroundStyle(Paper.ink).padding(.horizontal, 10).padding(.vertical, 6).background(Paper.well, in: Capsule()) }
                        .buttonStyle(.plain).accessibilityIdentifier("map.wishlist.arrival.dismiss")
                }
            }.padding(.horizontal, 14).padding(.vertical, 10).paperFloatingPanel().frame(maxWidth: 560)
                .padding(.horizontal, 14).accessibilityElement(children: .contain).accessibilityIdentifier("map.wishlist.arrival").transition(.opacity)
        }
    }
}

/// Native popover opened from `N To visit` inside the Footprints top-left stats bar.
struct MacWishlistPopover: View {
    let activePlaces: [WishlistPlace]; let visitedPlaces: [WishlistPlace]; let arrivingMatchesByWishID: [String: WishlistArrivalMatch]
    let tripNamesByID: [String: String]; let highlightedWishID: String?; @Binding var showsPins: Bool
    let onAdd: () -> Void; let onSelectPlace: (WishlistPlace) -> Void; let onMarkVisited: (WishlistPlace) -> Void
    let onReopen: (WishlistPlace) -> Void; let onRemove: (WishlistPlace) -> Void; let onOpenTrip: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingVisited = false; @State private var hoveredID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Places to visit", tableName: "MainWindow").font(PaperType.heading).foregroundStyle(Paper.ink); Spacer(minLength: 8)
                Button(action: onAdd) { Label { Text("Add", tableName: "MainWindow") } icon: { Image(systemName: "plus") }.font(.callout.weight(.medium)).foregroundStyle(Paper.accent) }
                    .buttonStyle(.borderless).accessibilityIdentifier("map.wishlist.add")
            }.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if activePlaces.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Jot down places you’d like to visit someday.", tableName: "MainWindow").font(.callout).foregroundStyle(Paper.muted)
                            Button(String(localized: "Add a place", table: "MainWindow"), action: onAdd).buttonStyle(.borderedProminent).controlSize(.small).accessibilityIdentifier("map.wishlist.emptyAdd")
                        }.padding(.horizontal, 16).padding(.vertical, 12)
                    } else { ForEach(activePlaces, id: \.id) { activeRow($0) } }
                    if !visitedPlaces.isEmpty {
                        Divider().overlay(Paper.line).padding(.vertical, 6).padding(.horizontal, 16)
                        Button { withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { showingVisited.toggle() } } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(Paper.positive).accessibilityHidden(true)
                                Text(verbatim: "\(String(localized: "Visited wishes", table: "MainWindow")) · \(visitedPlaces.count)").font(.callout.monospacedDigit()).foregroundStyle(Paper.muted)
                                Spacer(minLength: 8)
                                Image(systemName: showingVisited ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
                            }.padding(.horizontal, 16).padding(.vertical, 8).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("map.wishlist.visitedToggle")
                        if showingVisited { ForEach(visitedPlaces, id: \.id) { visitedRow($0) } }
                    }
                }.padding(.bottom, 10)
            }.frame(maxHeight: 330)
            HStack {
                Toggle(String(localized: "Show wishlist pins", table: "MainWindow"), isOn: $showsPins).toggleStyle(.switch).controlSize(.mini).font(.caption).foregroundStyle(Paper.muted).accessibilityIdentifier("map.wishlist.togglePins")
                Spacer(minLength: 0)
            }.padding(.horizontal, 16).padding(.vertical, 10).background(Paper.well.opacity(0.6))
        }.frame(width: 320).background(Paper.canvas).accessibilityElement(children: .contain).accessibilityIdentifier("map.wishlist.popover")
    }

    private func activeRow(_ place: WishlistPlace) -> some View {
        let isOwn = AuthorNames.isLocal(place.proposedByAccountID), proposer = AuthorNames.label(isOwn: isOwn)
        return Button { onSelectPlace(place) } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(MacWishlistBridge.proposerInitial(for: proposer)).font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 24, height: 24).background(isOwn ? Paper.accent : Paper.partner, in: Circle()).accessibilityLabel(proposer)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(place.displayName).font(.body.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1)
                        if arrivingMatchesByWishID[place.id] != nil {
                            Text("Arrived", tableName: "MainWindow").font(.caption.weight(.medium)).foregroundStyle(Paper.positive)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Paper.positive.opacity(0.14), in: Capsule())
                        }
                        Spacer(minLength: 4)
                        if let country = MacWishlistBridge.localizedCountryName(for: place.countryCode) { Text(country).font(.caption).foregroundStyle(Paper.muted).lineLimit(1) }
                    }
                    if let reason = place.reason, !reason.isEmpty { Text(reason).font(PaperType.comment).foregroundStyle(Paper.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
                .background(highlightedWishID == place.id ? Paper.accent.opacity(0.08) : (hoveredID == place.id ? Paper.wellHover : Color.clear)).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hoveredID = $0 ? place.id : (hoveredID == place.id ? nil : hoveredID) }
            .contextMenu {
                if place.latitude != nil, place.longitude != nil { Button(String(localized: "Show on map", table: "MainWindow")) { onSelectPlace(place) } }
                Button(String(localized: "Add to footprints", table: "MainWindow")) { onMarkVisited(place) }
                Divider(); Button(String(localized: "Remove", table: "MainWindow"), role: .destructive) { onRemove(place) }
            }.accessibilityIdentifier("map.wishlist.row.\(place.id)")
    }

    private func visitedRow(_ place: WishlistPlace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(place.displayName).font(.body.weight(.medium)).foregroundStyle(Paper.ink); Spacer(minLength: 4)
                if let visitedAt = place.visitedAt { Text(visitedAt, format: .dateTime.year().month()).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted) }
            }
            if let tripID = place.visitedTripID, let tripName = tripNamesByID[tripID] {
                Button { onOpenTrip(tripID) } label: { Text(String(format: String(localized: "Open “%@”", table: "MainWindow"), tripName)).font(.caption).foregroundStyle(Paper.accent) }
                    .buttonStyle(.plain).accessibilityIdentifier("map.wishlist.visited.trip.\(place.id)")
            }
            if let reason = place.reason, !reason.isEmpty { Text(String(format: String(localized: "Originally: %@", table: "MainWindow"), reason)).font(.caption).foregroundStyle(Paper.muted).lineLimit(2) }
        }.padding(.horizontal, 16).padding(.vertical, 7)
            .contextMenu {
                Button(String(localized: "Move back to wishlist", table: "MainWindow")) { onReopen(place) }
                Divider(); Button(String(localized: "Remove", table: "MainWindow"), role: .destructive) { onRemove(place) }
            }.accessibilityIdentifier("map.wishlist.visited.\(place.id)")
    }
}

/// Minimal two-input sheet for adding a wished place (place + optional reason; proposer is automatic).
struct MacAddWishlistSheet: View {
    let onSave: (_ displayName: String, _ cityName: String?, _ countryCode: String?, _ point: GeoPoint?, _ reason: String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""; @State private var reason = ""
    @State private var candidates: [WishlistPlaceCandidate] = []; @State private var selected: WishlistPlaceCandidate?
    @State private var searchTask: Task<Void, Never>?
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        PaperSheet(String(localized: "Places to visit", table: "MainWindow")) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Which city or place", tableName: "MainWindow").font(.caption.weight(.medium)).foregroundStyle(Paper.muted)
                    TextField(String(localized: "Search a city or place", table: "MainWindow"), text: $query)
                        .textFieldStyle(.paper).accessibilityIdentifier("map.wishlist.add.query")
                        .onChange(of: query) { _, next in
                            if selected?.displayName == next { return }
                            selected = nil; scheduleSearch(for: next)
                        }
                    if !candidates.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(candidates) { c in
                                let chosen = selected?.id == c.id
                                Button { selected = c; query = c.displayName } label: {
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(c.displayName).font(.callout.weight(.medium)).foregroundStyle(Paper.ink)
                                            if !c.detail.isEmpty { Text(c.detail).font(.caption).foregroundStyle(Paper.muted) }
                                        }; Spacer(minLength: 8)
                                        if chosen { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent) }
                                    }.padding(.horizontal, 8).padding(.vertical, 6)
                                        .background(chosen ? Paper.accent.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("map.wishlist.add.candidate.\(c.id)")
                            }
                        }.paperWell(padding: 6)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Why you want to go (optional)", tableName: "MainWindow").font(.caption.weight(.medium)).foregroundStyle(Paper.muted)
                    TextField(String(localized: "One line about why it calls to you…", table: "MainWindow"), text: $reason)
                        .textFieldStyle(.paper).accessibilityIdentifier("map.wishlist.add.reason")
                }
                Text("Shows as a dashed ring on your footprints map. When photos land there, it lights up quietly.", tableName: "MainWindow")
                    .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(String(localized: "Jot down", table: "MainWindow")) {
                onSave(selected?.displayName ?? trimmedQuery, selected?.cityName ?? trimmedQuery, selected?.countryCode, selected?.point, MacWishlistBridge.normalizedReason(reason))
                dismiss()
            }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(trimmedQuery.isEmpty).accessibilityIdentifier("map.wishlist.add.save")
        }.frame(width: 400).onDisappear { searchTask?.cancel() }
    }

    private func scheduleSearch(for text: String) {
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines); guard trimmed.count >= 2 else { candidates = []; return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(250)); guard !Task.isCancelled else { return }
            let results = (try? await WishlistPlaceLookup.search(trimmed)) ?? []
            guard !Task.isCancelled else { return }; candidates = results
        }
    }
}
