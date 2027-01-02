import CoreLocation
import Foundation
import MapKit
import MomentsCore
import SwiftUI
/// Centralized visibility and display policy for iPhone Footprints "Places to visit" (CB2).
struct PhoneWishlistPolicy: Equatable, Sendable {
    static let current = PhoneWishlistPolicy(); static let showsPinsStorageKey = "map.wishlist.showsPins"
    let displayPolicy: WishlistDisplayPolicy
    init(displayPolicy: WishlistDisplayPolicy = .default) { self.displayPolicy = displayPolicy }
    func isAvailable(featureEnabled: Bool = CoupleRitualsFlag.isEnabled) -> Bool { featureEnabled }
}
struct PhoneWishlistUIState {
    var places: [PhoneWishlistItem] = []; var dismissalState: WishlistDismissalState = .empty
    var showsPins: Bool; var isShowingSheet = false; var detent: PresentationDetent = .medium
    var highlightedID: String?; var litUpNotice: (id: String, name: String)?
    var litUpPin: (id: String, name: String, point: GeoPoint)?; var confirmationTask: Task<Void, Never>?
    @MainActor mutating func reload(from store: any PhoneWishlistStoring) { places = store.loadPlaces(); dismissalState = store.readDismissalState() }
    func matchInput(photos: [WishlistPhotoEvidence]) -> PhoneWishlistMatchInput { PhoneWishlistMatchInput(wishes: places.map(\.matcherEntry), photos: photos, dismissalState: dismissalState) }
    func visiblePins(policy: PhoneWishlistPolicy = .current) -> [WishlistEntry] { WishlistMatcher.visibleMapPins(from: places.map(\.matcherEntry), userShowsPins: showsPins, policy: policy.displayPolicy) }
    func visibleCount(policy: PhoneWishlistPolicy = .current) -> Int? { WishlistMatcher.visibleCount(from: places.map(\.matcherEntry), for: .fullScreenMap, policy: policy.displayPolicy) }
}
/// Everything the match of wishes against photos reads. The map asks for the
/// match several times per redraw; an equal input is answered by `LastResult`.
struct PhoneWishlistMatchInput: Equatable {
    let wishes: [WishlistEntry]; let photos: [WishlistPhotoEvidence]; let dismissalState: WishlistDismissalState
    var policy = PhoneWishlistPolicy.current.displayPolicy
    func evaluate() -> WishlistMatchResult { WishlistMatcher.evaluate(wishes: wishes, photos: photos, dismissalState: dismissalState, policy: policy) }
}
/// Plain-value wishlist record mirroring `WishlistPlace` (SchemaV13) so iPhone pages stay
/// decoupled from SwiftData and V13-4 sync can plug in behind `PhoneWishlistStoring`.
struct PhoneWishlistItem: Identifiable, Codable, Equatable, Sendable {
    let id: String; var displayName: String; var cityName, countryCode: String?
    var latitude, longitude: Double?; var proposedByAccountID: String; var reason: String?
    var visitedAt: Date?; var visitedTripID: String?; var createdAt, updatedAt: Date
    var isVisited: Bool { visitedAt != nil }
    var point: GeoPoint? { (latitude != nil && longitude != nil && latitude!.isFinite && longitude!.isFinite) ? GeoPoint(latitude: latitude!, longitude: longitude!) : nil }
    var matcherEntry: WishlistEntry { WishlistEntry(id: id, displayName: displayName, countryCode: countryCode, cityName: cityName, coordinate: point, createdAt: createdAt, visitedAt: visitedAt) }
}
/// Storage protocol for iPhone wishlist; arrival dismissal stays local only (decision Q5).
@MainActor protocol PhoneWishlistStoring: AnyObject {
    func loadPlaces() -> [PhoneWishlistItem]
    @discardableResult func addWish(displayName: String, cityName: String?, countryCode: String?, point: GeoPoint?, proposedByAccountID: String, reason: String?, now: Date) -> PhoneWishlistItem?
    @discardableResult func markVisited(id: String, visitedAt: Date, tripID: String?, now: Date) -> Bool
    @discardableResult func reopen(id: String, now: Date) -> Bool; @discardableResult func remove(id: String) -> Bool
    func readDismissalState() -> WishlistDismissalState
    @discardableResult func dismissArrival(_ match: WishlistArrivalMatch, now: Date) -> WishlistDismissalState
    @discardableResult func clearDismissal(wishID: String) -> WishlistDismissalState
}
enum PhoneWishlistFormatting {
    static let partnerAccountID = "partner"
    static func normalizedReason(_ raw: String) -> String? { let s = raw.trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? nil : s }
    static func localizedCountryName(for code: String?, locale: Locale = .current) -> String? { guard let c = code?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else { return nil }; return locale.localizedString(forRegionCode: c.uppercased()) }
    static func proposerInitial(for name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?" }
}
final class InMemoryDecisionStore: DecisionStore {
    private var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
}

/// Default wishlist store backed by `DecisionStore` (`LibraryDecisions.shared` in live app,
/// `InMemoryDecisionStore` in tests/UI tests); swappable for SwiftData/CloudKit in V13-4.
@MainActor final class LocalDecisionWishlistStore: PhoneWishlistStoring {
    static let itemsDecisionKey = "moments.wishlist.localItems"
    private let store: any DecisionStore
    init(store: any DecisionStore = LibraryDecisions.shared, seedItems: [PhoneWishlistItem] = []) {
        self.store = store; if !seedItems.isEmpty, loadPlaces().isEmpty { save(seedItems) }
    }
    func loadPlaces() -> [PhoneWishlistItem] {
        guard let raw = store.string(forKey: Self.itemsDecisionKey), let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([PhoneWishlistItem].self, from: data) else { return [] }
        return decoded
    }
    private func save(_ items: [PhoneWishlistItem]) {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(items) { store.set(String(decoding: data, as: UTF8.self), forKey: Self.itemsDecisionKey) }
    }
    @discardableResult func addWish(displayName: String, cityName: String?, countryCode: String?, point: GeoPoint?, proposedByAccountID: String = MomentsAccount.localID, reason: String?, now: Date = .now) -> PhoneWishlistItem? {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return nil }
        let city = cityName?.trimmingCharacters(in: .whitespacesAndNewlines), country = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let item = PhoneWishlistItem(id: UUID().uuidString, displayName: trimmed, cityName: (city?.isEmpty == false ? city : nil) ?? trimmed, countryCode: country?.isEmpty == false ? country : nil, latitude: point?.latitude, longitude: point?.longitude, proposedByAccountID: proposedByAccountID, reason: reason.flatMap(PhoneWishlistFormatting.normalizedReason), visitedAt: nil, visitedTripID: nil, createdAt: now, updatedAt: now)
        var items = loadPlaces(); items.insert(item, at: 0); save(items); return item
    }
    @discardableResult func markVisited(id: String, visitedAt: Date, tripID: String?, now: Date = .now) -> Bool {
        update(id: id, now: now) { $0.visitedAt = visitedAt; $0.visitedTripID = tripID }
    }
    @discardableResult func reopen(id: String, now: Date = .now) -> Bool {
        guard update(id: id, now: now, { $0.visitedAt = nil; $0.visitedTripID = nil }) else { return false }
        _ = clearDismissal(wishID: id); return true
    }
    private func update(id: String, now: Date, _ edit: (inout PhoneWishlistItem) -> Void) -> Bool {
        var items = loadPlaces(); guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        edit(&items[i]); items[i].updatedAt = now; save(items); return true
    }
    @discardableResult func remove(id: String) -> Bool {
        var items = loadPlaces(); let before = items.count; items.removeAll { $0.id == id }
        guard items.count != before else { return false }; save(items); _ = clearDismissal(wishID: id); return true
    }
    func readDismissalState() -> WishlistDismissalState { WishlistDismissalState.decode(store.string(forKey: WishlistDismissalState.decisionKey)) }
    @discardableResult func dismissArrival(_ match: WishlistArrivalMatch, now: Date = .now) -> WishlistDismissalState {
        var s = readDismissalState(); s.dismiss(match, at: now); store.set(s.encoded(), forKey: WishlistDismissalState.decisionKey); return s
    }
    @discardableResult func clearDismissal(wishID: String) -> WishlistDismissalState {
        var s = readDismissalState(); guard s.contains(wishID: wishID) else { return s }; s.clear(wishID: wishID); store.set(s.encoded(), forKey: WishlistDismissalState.decisionKey); return s
    }
}

enum PhoneWishlistDefaults {
    @MainActor static func makeStore(arguments: [String] = ProcessInfo.processInfo.arguments, chaptersByID: [String: PhoneFootprintsWorld.ChapterRef] = [:]) -> any PhoneWishlistStoring {
        #if DEBUG
        if arguments.contains("-MomentsPhoneUITestWishlistSamples") { return LocalDecisionWishlistStore(store: InMemoryDecisionStore(), seedItems: syntheticSamples(chaptersByID: chaptersByID)) }
        if arguments.contains("-MomentsUITesting") { return LocalDecisionWishlistStore(store: InMemoryDecisionStore()) }
        #endif
        return LocalDecisionWishlistStore(store: LibraryDecisions.shared)
    }
    static func initialShowsPins(defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments, policy: PhoneWishlistPolicy = .current) -> Bool {
        if defaults === UserDefaults.standard, arguments.contains("-MomentsUITesting") { return policy.displayPolicy.showsDashedPinsByDefault }
        return defaults.object(forKey: PhoneWishlistPolicy.showsPinsStorageKey) != nil ? defaults.bool(forKey: PhoneWishlistPolicy.showsPinsStorageKey) : policy.displayPolicy.showsDashedPinsByDefault
    }
    static func saveShowsPins(_ value: Bool, defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) {
        if defaults === UserDefaults.standard, arguments.contains("-MomentsUITesting") { return }
        defaults.set(value, forKey: PhoneWishlistPolicy.showsPinsStorageKey)
    }
    #if DEBUG
    private static func syntheticSamples(chaptersByID: [String: PhoneFootprintsWorld.ChapterRef]) -> [PhoneWishlistItem] {
        let zh = FootprintsPlaceText.language.hasPrefix("zh"), earlier = Date(timeIntervalSince1970: 1_750_000_000), visited = Date(timeIntervalSince1970: 1_762_000_000), ch = chaptersByID.keys.sorted().first
        return [
            .init(id: "wish-lisbon", displayName: zh ? "里斯本" : "Lisbon", cityName: zh ? "里斯本" : "Lisbon", countryCode: "PT", latitude: 38.722, longitude: -9.139, proposedByAccountID: PhoneWishlistFormatting.partnerAccountID, reason: zh ? "坐一次黄色老电车，在山坡上看大西洋日落。" : "Ride the yellow tram and watch the Atlantic sunset.", visitedAt: nil, visitedTripID: nil, createdAt: earlier, updatedAt: earlier),
            .init(id: "wish-zurich", displayName: zh ? "苏黎世" : "Zurich", cityName: zh ? "苏黎世" : "Zurich", countryCode: "CH", latitude: 47.3769, longitude: 8.5417, proposedByAccountID: PhoneWishlistFormatting.partnerAccountID, reason: zh ? "在苏黎世湖边慢慢走一圈，看晚霞。" : "Stroll along Lake Zurich at golden hour.", visitedAt: nil, visitedTripID: nil, createdAt: earlier, updatedAt: earlier),
            .init(id: "wish-santorini", displayName: zh ? "圣托里尼" : "Santorini", cityName: zh ? "圣托里尼" : "Santorini", countryCode: "GR", latitude: 36.3932, longitude: 25.4615, proposedByAccountID: MomentsAccount.localID, reason: zh ? "在蓝白房子前等一场爱琴海日落。" : "Watch an Aegean sunset from the white cliffs.", visitedAt: nil, visitedTripID: nil, createdAt: earlier, updatedAt: earlier),
            .init(id: "wish-kyoto", displayName: zh ? "京都" : "Kyoto", cityName: zh ? "京都" : "Kyoto", countryCode: "JP", latitude: 35.0116, longitude: 135.7681, proposedByAccountID: MomentsAccount.localID, reason: zh ? "在鸭川边散步看红叶。" : "Walk along the Kamo River in autumn.", visitedAt: visited, visitedTripID: ch, createdAt: earlier, updatedAt: visited),
        ]
    }
    #endif
}

struct PhoneWishlistCandidate: Identifiable, Equatable, Sendable { let id, displayName: String; let cityName, countryCode: String?; let detail: String; let point: GeoPoint }

/// Only typed words leave the device (same privacy rule as `PlaceSearch`); UI tests stay offline.
enum PhoneWishlistPlaceLookup {
    static func search(_ query: String) async throws -> [PhoneWishlistCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return [] }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") {
            let zh = FootprintsPlaceText.language.hasPrefix("zh"), q = trimmed.lowercased()
            let pool = [
                PhoneWishlistCandidate(id: "syn-otaru", displayName: zh ? "北海道 · 小樽" : "Otaru", cityName: zh ? "小樽" : "Otaru", countryCode: "JP", detail: zh ? "日本" : "Hokkaido, Japan", point: GeoPoint(latitude: 43.1907, longitude: 140.9947)),
                PhoneWishlistCandidate(id: "syn-reykjavik", displayName: zh ? "雷克雅未克" : "Reykjavik", cityName: zh ? "雷克雅未克" : "Reykjavik", countryCode: "IS", detail: zh ? "冰岛" : "Iceland", point: GeoPoint(latitude: 64.1466, longitude: -21.9426)),
                PhoneWishlistCandidate(id: "syn-chiangmai", displayName: zh ? "清迈" : "Chiang Mai", cityName: zh ? "清迈" : "Chiang Mai", countryCode: "TH", detail: zh ? "泰国" : "Thailand", point: GeoPoint(latitude: 18.7883, longitude: 98.9853)),
            ]
            let hits = pool.filter { $0.displayName.lowercased().contains(q) || $0.detail.lowercased().contains(q) }
            return hits.isEmpty ? [pool[0]] : hits
        }
        #endif
        let request = MKLocalSearch.Request(); request.naturalLanguageQuery = trimmed; request.resultTypes = [.address, .pointOfInterest]
        return try await MKLocalSearch(request: request).start().mapItems.prefix(6).enumerated().map { idx, item in
            let pm = item.placemark, name = item.name ?? pm.locality ?? pm.name ?? trimmed
            let detail = [pm.administrativeArea, pm.country].compactMap { $0 }.filter { $0 != name }.joined(separator: ", ")
            return PhoneWishlistCandidate(id: "\(idx)-\(name)", displayName: name, cityName: pm.locality ?? pm.administrativeArea ?? name, countryCode: pm.isoCountryCode, detail: detail, point: GeoPoint(latitude: pm.coordinate.latitude, longitude: pm.coordinate.longitude))
        }
    }
}

/// Hollow dashed warm-paper marker for a wished place on the iPhone Footprints map.
struct PhoneWishlistPinView: View {
    let wishID, displayName: String; let isOwn, isArriving, isLitUp, reduceMotion: Bool; let action: () -> Void
    private var ringColor: Color { (isArriving || isLitUp) ? Paper.positive : (isOwn ? Paper.accent : Paper.partner) }
    private var suffix: String { (isArriving || isLitUp) ? String(localized: "Wish lit up", table: "Recent") : String(localized: "To visit", table: "Recent") }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack {
                    if isArriving || isLitUp { Circle().fill(Paper.positive.opacity(0.18)).frame(width: 40, height: 40) }
                    Circle().fill(Paper.raised.opacity(0.95)).frame(width: 32, height: 32)
                    Circle().strokeBorder(ringColor, style: isLitUp ? StrokeStyle(lineWidth: 2) : StrokeStyle(lineWidth: 1.5, dash: [3.5, 2.5])).frame(width: 32, height: 32)
                    Image(systemName: isLitUp ? "checkmark" : (isArriving ? "sparkle" : "star")).font(.caption.weight(.semibold)).foregroundStyle(ringColor).accessibilityHidden(true)
                }.shadow(color: Paper.shadow.opacity(0.18), radius: 4, y: 2)
                Text(verbatim: "\(displayName) · \(suffix)").font(.caption2.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 3).background(Paper.raised.opacity(0.94), in: Capsule()).shadow(color: Paper.shadow.opacity(0.14), radius: 3, y: 1)
            }.frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control).contentShape(Rectangle()).animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isLitUp)
        }.buttonStyle(.plain).accessibilityLabel("\(displayName), \(suffix)").accessibilityIdentifier("footprints.wishlist.pin.\(wishID)")
    }
}
/// Quiet arrival prompt (or transient sage confirmation) floating beneath the Footprints top bar.
struct PhoneWishlistArrivalBanner: View {
    static let actionButtonMinHeight: CGFloat = PhoneMetrics.control
    static func acceptForeground(for scheme: ColorScheme) -> Color { scheme == .dark ? Paper.canvas : .white }
    let litUpName: String?; let prompt: WishlistArrivalMatch?; let onAccept: (WishlistArrivalMatch) -> Void; let onDismiss: (WishlistArrivalMatch) -> Void
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if let litUpName {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Paper.positive).accessibilityHidden(true)
                Text(String(format: String(localized: "Added “%@” to your footprints", table: "Recent"), litUpName)).font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink)
            }.padding(.horizontal, 14).padding(.vertical, 10).glassEffect(.regular.tint(Paper.raised.opacity(0.86)), in: Capsule()).accessibilityIdentifier("footprints.wishlist.arrival.confirmed").transition(.opacity)
        } else if let prompt {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "sparkle").font(.callout.weight(.semibold)).foregroundStyle(Paper.positive).frame(width: 28, height: 28).background(Paper.positive.opacity(0.16), in: Circle()).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: String(localized: "You made it to “%@”", table: "Recent"), prompt.displayName)).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink)
                        Text("\(prompt.photoCount) photos landed here — add it to your footprints?", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                    }; Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Button { onAccept(prompt) } label: { Text("Add to footprints", tableName: "Recent").font(.subheadline.weight(.semibold)).foregroundStyle(Self.acceptForeground(for: colorScheme)).padding(.horizontal, 14).frame(minHeight: Self.actionButtonMinHeight).background(Paper.positive, in: Capsule()) }.buttonStyle(.plain).accessibilityIdentifier("footprints.wishlist.arrival.accept")
                    Button { onDismiss(prompt) } label: { Text("Keep for now", tableName: "Recent").font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink).padding(.horizontal, 14).frame(minHeight: Self.actionButtonMinHeight).background(Paper.well, in: Capsule()) }.buttonStyle(.plain).accessibilityIdentifier("footprints.wishlist.arrival.dismiss")
                }
            }.padding(14).glassEffect(.regular.tint(Paper.raised.opacity(0.86)), in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous)).accessibilityElement(children: .contain).accessibilityIdentifier("footprints.wishlist.arrival").transition(.opacity)
        }
    }
}
private enum WishlistSheetRoute: Hashable { case add }

/// Native half-height warm-paper wishlist sheet with strictly 3 inputs on Add
/// (place + who suggested it + optional reason) and arrival archive loop.
struct PhoneWishlistSheet: View {
    let activePlaces, visitedPlaces: [PhoneWishlistItem]; let arrivingByWishID: [String: WishlistArrivalMatch]
    let primaryArrival: WishlistArrivalMatch?; let litUpName: String?; let chaptersByID: [String: PhoneFootprintsWorld.ChapterRef]
    let hasPartner: Bool; let myName, partnerName: String; let highlightedWishID: String?
    @Binding var showsPins: Bool; @Binding var detent: PresentationDetent
    let onAddWish: (String, String?, String?, GeoPoint?, String, String?) -> Void
    let onSelectPlace: (PhoneWishlistItem) -> Void; let onAcceptArrival: (WishlistArrivalMatch) -> Void
    let onMarkVisited: (PhoneWishlistItem) -> Void; let onReopen: (PhoneWishlistItem) -> Void; let onRemove: (PhoneWishlistItem) -> Void
    let onOpenChapter: (String) -> Void; let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var path: [WishlistSheetRoute] = []; @State private var showingVisited = false

    var body: some View {
        PhoneNavigationSheet(path: $path) { listPage } destination: { _ in
            PhoneAddWishlistPage(hasPartner: hasPartner, myName: myName, partnerName: partnerName) { n, c, cc, pt, p, r in
                onAddWish(n, c, cc, pt, p, r); path.removeAll(); detent = .medium
            }
        }.onChange(of: litUpName) { _, next in if next != nil { showingVisited = true } }.accessibilityIdentifier("footprints.wishlist.sheet")
    }

    private var listPage: some View {
        PhoneSheetPage {
            VStack(alignment: .leading, spacing: 14) {
                Text("Jot down places together, whenever works.", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted)
                if let litUpName { sageStrip(symbol: "checkmark", text: String(format: String(localized: "Added “%@” to your footprints", table: "Recent"), litUpName)).accessibilityIdentifier("footprints.wishlist.sheet.confirmed") }
                if activePlaces.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Jot down places you’d like to visit someday.", tableName: "Recent").font(.callout).foregroundStyle(Paper.muted)
                        PhoneActionButton(String(localized: "Add a place", table: "Recent"), kind: .prominent, size: .small) { detent = .large; path.append(.add) }.accessibilityIdentifier("footprints.wishlist.emptyAdd")
                    }.padding(16).phoneGroup()
                } else {
                    VStack(spacing: 0) { ForEach(Array(activePlaces.enumerated()), id: \.element.id) { idx, place in if idx > 0 { Divider().overlay(Paper.line) }; activeRow(place) } }.phoneGroup()
                }
                if let prompt = primaryArrival, litUpName == nil {
                    Button { onAcceptArrival(prompt) } label: { sageStrip(symbol: "sparkle", text: String(format: String(localized: "Photos landed in “%@” — tap to add to footprints", table: "Recent"), prompt.displayName)) }.buttonStyle(.plain).accessibilityIdentifier("footprints.wishlist.sheet.arrivalStrip")
                }
                if !visitedPlaces.isEmpty { visitedSection }
                Toggle(String(localized: "Show wishlist pins", table: "Recent"), isOn: $showsPins).font(.subheadline).foregroundStyle(Paper.ink).padding(.horizontal, 16).padding(.vertical, 10).phoneGroup().accessibilityIdentifier("footprints.wishlist.togglePins")
            }
        }.navigationTitle(Text("Places to visit", tableName: "Recent")).toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(role: .close, action: onClose).accessibilityIdentifier("footprints.wishlist.close") }
            ToolbarItem(placement: .primaryAction) { Button { detent = .large; path.append(.add) } label: { Image(systemName: "plus").font(.body.weight(.semibold)) }.accessibilityLabel(String(localized: "Add a place", table: "Recent")).accessibilityIdentifier("footprints.wishlist.add") }
        }
    }
    private func sageStrip(symbol: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.caption.weight(.semibold)).foregroundStyle(Paper.positive).accessibilityHidden(true)
            Text(text).font(.footnote.weight(.medium)).foregroundStyle(Paper.ink).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 14).padding(.vertical, 10).background(Paper.positive.opacity(0.14), in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
    }

    private func activeRow(_ place: PhoneWishlistItem) -> some View {
        let isOwn = AuthorNames.isLocal(place.proposedByAccountID), proposer = AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName)
        return Button { onSelectPlace(place) } label: {
            HStack(alignment: .top, spacing: 12) {
                Text(PhoneWishlistFormatting.proposerInitial(for: proposer)).font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28).background(isOwn ? Paper.accent : Paper.partner, in: Circle()).accessibilityLabel(proposer)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(place.displayName).font(.body.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1)
                        if arrivingByWishID[place.id] != nil {
                            Text("Arrived", tableName: "Recent").font(.caption2.weight(.semibold)).foregroundStyle(Paper.positive).padding(.horizontal, 6).padding(.vertical, 2).background(Paper.positive.opacity(0.14), in: Capsule())
                        }
                        Spacer(minLength: 4)
                        if let country = PhoneWishlistFormatting.localizedCountryName(for: place.countryCode) { Text(country).font(.caption).foregroundStyle(Paper.muted).lineLimit(1) }
                    }
                    if let reason = place.reason, !reason.isEmpty { Text(reason).font(.footnote).foregroundStyle(Paper.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                }
            }.padding(.horizontal, 14).padding(.vertical, 12).background(highlightedWishID == place.id ? Paper.accent.opacity(0.08) : Color.clear).contentShape(Rectangle())
        }.buttonStyle(.plain).contextMenu {
            if place.point != nil { Button(String(localized: "Show on map", table: "Recent")) { onSelectPlace(place) } }
            Button(String(localized: "Add to footprints", table: "Recent")) { onMarkVisited(place) }
            Divider(); Button(String(localized: "Remove"), role: .destructive) { onRemove(place) }
        }.accessibilityIdentifier("footprints.wishlist.row.\(place.id)")
    }

    private var visitedSection: some View {
        VStack(spacing: 0) {
            Button { withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { showingVisited.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(Paper.positive).accessibilityHidden(true)
                    Text(verbatim: "\(String(localized: "Visited wishes", table: "Recent")) · \(visitedPlaces.count)").font(.subheadline.monospacedDigit()).foregroundStyle(Paper.muted)
                    Spacer(minLength: 8); Image(systemName: showingVisited ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
                }.padding(.horizontal, 14).padding(.vertical, 12).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("footprints.wishlist.visitedToggle")
            if showingVisited {
                ForEach(visitedPlaces) { place in
                    Divider().overlay(Paper.line)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(place.displayName).font(.body.weight(.medium)).foregroundStyle(Paper.ink); Spacer(minLength: 4)
                            if let visitedAt = place.visitedAt { Text(visitedAt, format: .dateTime.year().month()).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted) }
                        }
                        if let tripID = place.visitedTripID, let ch = chaptersByID[tripID] {
                            Button { onOpenChapter(tripID) } label: { HStack(spacing: 2) { Text(String(format: String(localized: "Open “%@”", table: "Recent"), ch.name)); Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true) }.font(.caption.weight(.medium)).foregroundStyle(Paper.accent) }.buttonStyle(.plain).accessibilityIdentifier("footprints.wishlist.visited.chapter.\(place.id)")
                        }
                        if let reason = place.reason, !reason.isEmpty { Text(String(format: String(localized: "Originally: %@", table: "Recent"), reason)).font(.caption).foregroundStyle(Paper.muted).lineLimit(2) }
                    }.padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contextMenu {
                        Button(String(localized: "Move back to wishlist", table: "Recent")) { onReopen(place) }; Divider(); Button(String(localized: "Remove"), role: .destructive) { onRemove(place) }
                    }.accessibilityElement(children: .contain).accessibilityIdentifier("footprints.wishlist.visited.\(place.id)")
                }
            }
        }.phoneGroup()
    }
}

/// Strictly 3-input form: place + who suggested it + optional reason (zero dates/budget/hotel/season/photo).
private struct PhoneAddWishlistPage: View {
    let hasPartner: Bool; let myName, partnerName: String; let onSave: (String, String?, String?, GeoPoint?, String, String?) -> Void
    @State private var query = ""; @State private var proposerIsOwn = true; @State private var reason = ""
    @State private var candidates: [PhoneWishlistCandidate] = []; @State private var selected: PhoneWishlistCandidate?; @State private var searchTask: Task<Void, Never>?
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        PhoneSheetPage {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Which city or place", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.subheadline).foregroundStyle(Paper.muted).accessibilityHidden(true)
                        TextField(String(localized: "Search a city or place", table: "Recent"), text: $query).textFieldStyle(.plain).font(.body).foregroundStyle(Paper.ink)
                            .accessibilityIdentifier("footprints.wishlist.add.query").onChange(of: query) { _, next in if selected?.displayName != next { selected = nil }; scheduleSearch(for: next) }
                    }.padding(14).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                    if !candidates.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { idx, c in
                                if idx > 0 { Divider().overlay(Paper.line) }
                                let chosen = selected?.id == c.id
                                Button { selected = c; query = c.displayName } label: {
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) { Text(c.displayName).font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink); if !c.detail.isEmpty { Text(c.detail).font(.caption).foregroundStyle(Paper.muted) } }
                                        Spacer(minLength: 8); if chosen { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent) }
                                    }.padding(.horizontal, 14).padding(.vertical, 10).background(chosen ? Paper.accent.opacity(0.08) : Color.clear).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("footprints.wishlist.add.candidate.\(c.id)")
                            }
                        }.phoneGroup()
                    }
                }
                if hasPartner {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Who suggested it", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
                        Picker(String(localized: "Who suggested it", table: "Recent"), selection: $proposerIsOwn) {
                            Text(AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName)).tag(true); Text(AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)).tag(false)
                        }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("footprints.wishlist.add.proposer")
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Why you want to go (optional)", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
                    TextField(String(localized: "One line about why it calls to you…", table: "Recent"), text: $reason, axis: .vertical).textFieldStyle(.plain).font(.body).foregroundStyle(Paper.ink).lineLimit(3...6)
                        .padding(14).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)).accessibilityIdentifier("footprints.wishlist.add.reason")
                }
                Text("Shows as a dashed ring on your footprints map. When photos land there, it lights up quietly.", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.navigationTitle(Text("Places to visit", tableName: "Recent")).toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Jot down", table: "Recent")) { onSave(selected?.displayName ?? trimmedQuery, selected?.cityName ?? trimmedQuery, selected?.countryCode, selected?.point, proposerIsOwn ? MomentsAccount.localID : PhoneWishlistFormatting.partnerAccountID, PhoneWishlistFormatting.normalizedReason(reason)) }
                    .disabled(trimmedQuery.isEmpty).accessibilityIdentifier("footprints.wishlist.add.save")
            }
        }.onDisappear { searchTask?.cancel() }.accessibilityIdentifier("footprints.wishlist.add.page")
    }
    private func scheduleSearch(for text: String) {
        searchTask?.cancel(); let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines); guard trimmed.count >= 2 else { candidates = []; return }
        searchTask = Task { try? await Task.sleep(for: .milliseconds(250)); guard !Task.isCancelled else { return }; let results = (try? await PhoneWishlistPlaceLookup.search(trimmed)) ?? []; guard !Task.isCancelled else { return }; candidates = results }
    }
}
