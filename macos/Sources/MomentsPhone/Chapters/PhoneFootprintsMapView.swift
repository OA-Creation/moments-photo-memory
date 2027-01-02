import MapKit
import MomentsCore
import SwiftUI

/// Full-screen iPhone Footprints world map with a native segmented
/// `All footprints | Together` switch (hidden without a partner or sharing),
/// clustered city pins, geodesic routes, light/dark adaptive appearance,
/// and offline cached-place support.
struct PhoneFootprintsMapView: View {
    let world: PhoneFootprintsWorld
    let isOffline: Bool
    let selfAvatar, partnerAvatar: Image?
    let onOpenChapter: (String) -> Void
    let onClose: () -> Void
    @State private var wishlistStore: any PhoneWishlistStoring

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var scope: FootprintsScope = .all
    @State private var cameraPosition: MapCameraPosition
    @State private var selectedPinID: String?
    @State private var isShowingCountries = false
    @State private var mapSize: CGSize = .zero
    @State private var wishlist: PhoneWishlistUIState
    @State private var wishlistMatches = LastResult<PhoneWishlistMatchInput, WishlistMatchResult>()

    init(world: PhoneFootprintsWorld, isOffline: Bool, selfAvatar: Image?, partnerAvatar: Image?,
         wishlistStore: (any PhoneWishlistStoring)? = nil,
         onOpenChapter: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        self.world = world; self.isOffline = isOffline; self.selfAvatar = selfAvatar; self.partnerAvatar = partnerAvatar
        _wishlistStore = State(initialValue: wishlistStore ?? PhoneWishlistDefaults.makeStore(chaptersByID: world.chaptersByID))
        self.onOpenChapter = onOpenChapter; self.onClose = onClose
        _cameraPosition = State(initialValue: Self.overviewCameraPosition(for: world.allView.cameraTarget, mapSize: .zero))
        _wishlist = State(initialValue: PhoneWishlistUIState(showsPins: PhoneWishlistDefaults.initialShowsPins()))
    }

    private var effectiveScope: FootprintsScope { world.showsTogetherToggle ? scope : .all }
    private var activeView: PhoneFootprintsWorld.ScopeView { world.scopeView(for: effectiveScope) }
    private var selectedPin: PhoneFootprintsWorld.Pin? { selectedPinID.flatMap { id in activeView.pins.first { $0.id == id } } }
    private var isWishlistAvailable: Bool { PhoneWishlistPolicy.current.isAvailable() }
    private var wishlistMatch: WishlistMatchResult {
        isWishlistAvailable ? wishlistMatches.value(for: wishlist.matchInput(photos: world.wishlistPhotos)) { $0.evaluate() } : .empty
    }
    private var wishlistVisiblePins: [WishlistEntry] { isWishlistAvailable ? wishlist.visiblePins() : [] }
    private var wishlistVisibleCount: Int? { isWishlistAvailable ? wishlist.visibleCount() : nil }

    var body: some View {
        mapCanvas
            .ignoresSafeArea()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                guard newSize.width > 0, newSize.height > 0, mapSize != newSize else { return }
                let initial = mapSize == .zero
                mapSize = newSize
                if initial { applyOverview(animated: false) }
            }
            .overlay(alignment: .top) { topChrome }
            .overlay(alignment: .bottom) { bottomPanel }
            .sheet(isPresented: $isShowingCountries) {
                PhoneFootprintsCountriesSheet(countries: activeView.countries) { country in
                    isShowingCountries = false
                    if let center = country.firstCenter { flyTo(center, spanDelta: 12) }
                } onClose: { isShowingCountries = false }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $wishlist.isShowingSheet) {
                let arriving = Dictionary(uniqueKeysWithValues: (wishlistMatch.pendingPrompts + wishlistMatch.dismissedMatches).map { ($0.wishID, $0) })
                PhoneWishlistSheet(
                    activePlaces: wishlist.places.filter { !$0.isVisited }, visitedPlaces: wishlist.places.filter(\.isVisited),
                    arrivingByWishID: arriving, primaryArrival: wishlistMatch.primaryPrompt, litUpName: wishlist.litUpNotice?.name,
                    chaptersByID: world.chaptersByID, hasPartner: world.showsTogetherToggle, myName: myName, partnerName: partnerName,
                    highlightedWishID: wishlist.highlightedID, showsPins: $wishlist.showsPins, detent: $wishlist.detent,
                    onAddWish: addWish, onSelectPlace: focusWish, onAcceptArrival: acceptArrival,
                    onMarkVisited: markWishVisited, onReopen: { if wishlistStore.reopen(id: $0.id, now: .now) { wishlist.reload(from: wishlistStore) } },
                    onRemove: { if wishlistStore.remove(id: $0.id) { if wishlist.highlightedID == $0.id { wishlist.highlightedID = nil }; wishlist.reload(from: wishlistStore) } },
                    onOpenChapter: { wishlist.isShowingSheet = false; onOpenChapter($0) }, onClose: { wishlist.isShowingSheet = false }
                )
                .presentationDetents([.medium, .large], selection: $wishlist.detent)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            }
            .onAppear { if isWishlistAvailable { wishlist.reload(from: wishlistStore) } }
            .onChange(of: world) { _, _ in if isWishlistAvailable { wishlist.reload(from: wishlistStore) } }
            .onDisappear { wishlist.confirmationTask?.cancel() }
            .onChange(of: wishlist.showsPins) { _, next in PhoneWishlistDefaults.saveShowsPins(next) }
            .onChange(of: scope) { _, _ in
                if let current = selectedPinID, !activeView.pins.contains(where: { $0.id == current }) { selectedPinID = nil }
                applyOverview(animated: true)
            }
            .foregroundStyle(Paper.ink).tint(Paper.accent)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("footprints.map.screen")
    }

    private var mapCanvas: some View {
        let selectedID = selectedPin?.id
        return Map(
            position: $cameraPosition,
            bounds: MapCameraBounds(maximumDistance: .infinity),
            interactionModes: [.pan, .zoom, .rotate, .pitch]
        ) {
            ForEach(activeView.routes) { line in
                let coords = [line.from.coordinate, line.to.coordinate]
                MapPolyline(MKGeodesicPolyline(coordinates: coords, count: coords.count))
                    .stroke(Paper.accent.opacity(0.85), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [6, 5]))
                    .mapOverlayLevel(level: .aboveRoads)
            }
            ForEach(activeView.pins) { pin in
                Annotation(coordinate: pin.coordinate.coordinate, anchor: .bottom) {
                    pinMarker(pin, isSelected: pin.id == selectedID)
                } label: { EmptyView() }
            }
            if isWishlistAvailable {
                let placesByID = Dictionary(uniqueKeysWithValues: wishlist.places.map { ($0.id, $0) })
                let matchedIDs = wishlistMatch.matchedWishIDs
                ForEach(wishlistVisiblePins.filter { $0.id != wishlist.litUpPin?.id }) { entry in
                    if let point = entry.coordinate, let item = placesByID[entry.id] {
                        Annotation(coordinate: point.coordinate, anchor: .bottom) {
                            PhoneWishlistPinView(wishID: item.id, displayName: item.displayName, isOwn: AuthorNames.isLocal(item.proposedByAccountID),
                                                 isArriving: matchedIDs.contains(item.id), isLitUp: false, reduceMotion: reduceMotion) {
                                wishlist.highlightedID = item.id; wishlist.detent = .medium; wishlist.isShowingSheet = true
                                flyTo(point, spanDelta: 8)
                            }
                        } label: { EmptyView() }
                    }
                }
                if let lit = wishlist.litUpPin {
                    Annotation(coordinate: lit.point.coordinate, anchor: .bottom) {
                        PhoneWishlistPinView(wishID: lit.id, displayName: lit.name, isOwn: true, isArriving: false, isLitUp: true, reduceMotion: reduceMotion) {
                            wishlist.detent = .medium; wishlist.isShowingSheet = true
                        }
                    } label: { EmptyView() }
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
        .accessibilityIdentifier("footprints.map.canvas")
    }

    private func pinMarker(_ pin: PhoneFootprintsWorld.Pin, isSelected: Bool) -> some View {
        Button {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                selectedPinID = (selectedPinID == pin.id) ? nil : pin.id
            }
        } label: {
            VStack(spacing: 3) {
                Circle().fill(isSelected || pin.isTogether ? Paper.accent : Paper.muted)
                    .frame(width: isSelected ? 18 : 12, height: isSelected ? 18 : 12)
                    .overlay(Circle().strokeBorder(Paper.printPaper, lineWidth: isSelected ? 2.5 : 2))
                    .shadow(color: Paper.shadow.opacity(0.28), radius: 3, y: 1)
                Text(pin.name).font(.caption2.weight(.semibold)).lineLimit(1)
                    .foregroundStyle(isSelected ? .white : Paper.ink)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(isSelected ? Paper.accent : Paper.raised, in: Capsule())
                    .shadow(color: Paper.shadow.opacity(0.18), radius: 3, y: 1)
            }
            .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pin.name)
        .accessibilityValue(String(localized: "\(pin.photoCount) photos"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("footprints.map.pin.\(pin.id)")
    }

    private var topChrome: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                PhoneGlassButton("Close", symbol: "chevron.backward", glass: .regular, iconOnly: true, action: onClose)
                    .accessibilityIdentifier("footprints.map.close")
                if world.showsTogetherToggle {
                    Picker(String(localized: "Footprints scope", table: "MainWindow"), selection: $scope) {
                        ForEach(FootprintsScope.allCases, id: \.self) { Text(PhoneFootprintsPolicy.segmentTitle(for: $0)).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityLabel(String(localized: "Footprints scope", table: "MainWindow"))
                    .accessibilityIdentifier("footprints.map.scope")
                } else { Spacer(minLength: 0) }
                if isWishlistAvailable {
                    let label = wishlistVisibleCount.map { String(localized: "To visit \($0)", table: "Recent") }
                        ?? String(localized: "To visit", table: "Recent")
                    PhoneGlassButton(label, symbol: "sparkle", glass: .regular) {
                        wishlist.highlightedID = nil; wishlist.detent = .medium; wishlist.isShowingSheet = true
                    }.accessibilityIdentifier("footprints.map.wishlist")
                } else {
                    PhoneGlassButton("All", glass: .regular) {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { selectedPinID = nil }
                        applyOverview(animated: true)
                    }.accessibilityIdentifier("footprints.map.fitAll")
                }
            }
            if isWishlistAvailable {
                PhoneWishlistArrivalBanner(litUpName: wishlist.litUpNotice?.name, prompt: wishlistMatch.primaryPrompt,
                                           onAccept: acceptArrival, onDismiss: { wishlist.dismissalState = wishlistStore.dismissArrival($0, now: .now) })
            }
            if isOffline {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.slash").accessibilityHidden(true)
                    Text("Offline: new places named from the built-in map").lineLimit(1).minimumScaleFactor(0.85)
                }
                .font(.caption).foregroundStyle(Paper.muted)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Paper.raised.opacity(0.92), in: Capsule())
                .shadow(color: Paper.shadow.opacity(0.14), radius: 6, y: 2)
                .accessibilityIdentifier("footprints.map.offline")
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 8)
    }

    private var bottomPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if effectiveScope == .together, !activeView.summary.hasAnyPlace {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No places together yet", tableName: "MainWindow").font(PaperType.heading)
                    Text("Places from shared chapters or days you both photographed appear here.", tableName: "MainWindow")
                        .font(.footnote).foregroundStyle(Paper.muted)
                    PhoneActionButton(String(localized: "Show all footprints", table: "MainWindow"), kind: .plain, size: .small) {
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { scope = .all }
                    }
                    .accessibilityIdentifier("footprints.map.showAll")
                }
                .accessibilityIdentifier("footprints.map.emptyTogether")
            } else if effectiveScope == .together, selectedPin == nil {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(PhoneFootprintsBarSummary.mapHeadline(summary: activeView.summary, scope: .together))
                            .font(PaperType.title).monospacedDigit().accessibilityIdentifier("footprints.map.headline")
                        Text("Tap a city to browse its chapters", tableName: "MainWindow").font(.footnote).foregroundStyle(Paper.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: -6) {
                        coupleAvatarBadge(face: selfAvatar, tint: Paper.accent)
                        coupleAvatarBadge(face: partnerAvatar, tint: Paper.partner)
                    }
                }
            } else {
                summaryHeaderRow
                if let pin = selectedPin {
                    Text(String(localized: "Selected: \(pin.name) · \(pin.photoCount) photos", table: "MainWindow"))
                        .font(.footnote).monospacedDigit().foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("footprints.map.selectedSubtitle")
                } else if isWishlistAvailable, let count = wishlistVisibleCount {
                    HStack(spacing: 8) {
                        Text("\(count) places to visit", tableName: "Recent")
                            .font(.footnote).monospacedDigit().foregroundStyle(Paper.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { wishlist.highlightedID = nil; wishlist.detent = .medium; wishlist.isShowingSheet = true } label: {
                            HStack(spacing: 2) {
                                Text("Wishlist", tableName: "Recent")
                                Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                            }.font(.footnote.weight(.medium)).foregroundStyle(Paper.accent)
                        }.buttonStyle(.plain).accessibilityIdentifier("footprints.map.wishlistLink")
                    }
                } else {
                    Text("Tap a city to browse its chapters", tableName: "MainWindow").font(.footnote).foregroundStyle(Paper.muted)
                }
                if let chapter = selectedPin?.primaryChapter ?? activeView.pins.compactMap(\.primaryChapter).first {
                    chapterPreviewRow(chapter)
                }
            }
        }
        .phoneGlassPanel(solid: true)
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.bottom, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("footprints.map.bottomCard")
    }

    private var summaryHeaderRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(PhoneFootprintsBarSummary.mapHeadline(summary: activeView.summary, scope: effectiveScope))
                .font(PaperType.title).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("footprints.map.headline")
            if !activeView.countries.isEmpty {
                Button { isShowingCountries = true } label: {
                    HStack(spacing: 2) {
                        Text("Visited countries")
                        Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                    }
                    .font(.footnote.weight(.medium)).foregroundStyle(Paper.accent)
                }
                .buttonStyle(.plain).accessibilityIdentifier("footprints.map.countriesButton")
            }
        }
    }

    private func chapterPreviewRow(_ chapter: PhoneFootprintsWorld.ChapterRef) -> some View {
        Button { onOpenChapter(chapter.id) } label: {
            HStack(spacing: 12) {
                if let coverID = chapter.coverPhotoID { FootprintsChapterThumb(photoID: coverID) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.name).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink).lineLimit(1)
                    Text("\(chapter.photoCount) photos").font(.caption).monospacedDigit().foregroundStyle(Paper.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 2) {
                    Text("Browse", tableName: "MainWindow")
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                }
                .font(.footnote.weight(.medium)).foregroundStyle(Paper.accent)
            }
            .padding(10)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
        }
        .buttonStyle(.plain).accessibilityIdentifier("footprints.map.openChapter")
    }

    @ViewBuilder
    private func coupleAvatarBadge(face: Image?, tint: Color) -> some View {
        if face != nil {
            PhoneAvatar(face: face, size: .chip)
        } else {
            Image(systemName: "person.fill")
                .font(.caption2)
                .foregroundStyle(tint)
                .frame(width: PhoneAvatar.Size.chip.side, height: PhoneAvatar.Size.chip.side)
                .background(tint.opacity(0.14), in: Circle())
                .overlay(Circle().strokeBorder(Paper.raised, lineWidth: 1.5))
                .accessibilityHidden(true)
        }
    }

    static func overviewCameraPosition(for target: FootprintsCameraTarget, mapSize: CGSize) -> MapCameraPosition {
        let distance = target.isGlobeOverview ? FootprintsCameraTarget.globeDistance(fitting: mapSize) : target.distanceMetres
        return .camera(MapCamera(centerCoordinate: target.coordinate, distance: distance))
    }

    private func applyOverview(animated: Bool) {
        let next = Self.overviewCameraPosition(for: activeView.cameraTarget, mapSize: mapSize)
        if animated { withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { cameraPosition = next } }
        else { cameraPosition = next }
    }

    private func flyTo(_ point: GeoPoint, spanDelta: CLLocationDegrees) {
        let next = MapCameraPosition.region(MKCoordinateRegion(
            center: point.coordinate,
            span: MKCoordinateSpan(latitudeDelta: spanDelta, longitudeDelta: spanDelta)
        ))
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { cameraPosition = next }
    }

    private func addWish(_ name: String, _ city: String?, _ country: String?, _ point: GeoPoint?, _ proposer: String, _ reason: String?) {
        guard let added = wishlistStore.addWish(displayName: name, cityName: city, countryCode: country, point: point, proposedByAccountID: proposer, reason: reason, now: .now) else { return }
        wishlist.reload(from: wishlistStore); wishlist.highlightedID = added.id; if let pt = added.point { flyTo(pt, spanDelta: 8) }
    }

    private func focusWish(_ place: PhoneWishlistItem) { wishlist.highlightedID = place.id; if let pt = place.point { flyTo(pt, spanDelta: 8) } }

    private func acceptArrival(_ match: WishlistArrivalMatch) {
        let point = wishlist.places.first { $0.id == match.wishID }?.point
        guard wishlistStore.markVisited(id: match.wishID, visitedAt: match.latestPhotoDate ?? .now, tripID: match.suggestedTripID, now: .now) else { return }
        _ = wishlistStore.clearDismissal(wishID: match.wishID); wishlist.reload(from: wishlistStore); showLitUp(id: match.wishID, name: match.displayName, point: point)
    }

    private func markWishVisited(_ place: PhoneWishlistItem) {
        let matched = (wishlistMatch.pendingPrompts + wishlistMatch.dismissedMatches).first { $0.wishID == place.id }
        guard wishlistStore.markVisited(id: place.id, visitedAt: matched?.latestPhotoDate ?? .now, tripID: matched?.suggestedTripID, now: .now) else { return }
        _ = wishlistStore.clearDismissal(wishID: place.id); wishlist.reload(from: wishlistStore); showLitUp(id: place.id, name: place.displayName, point: place.point)
    }

    private func showLitUp(id: String, name: String, point: GeoPoint?) {
        wishlist.confirmationTask?.cancel()
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { wishlist.litUpNotice = (id, name); wishlist.litUpPin = point.map { (id, name, $0) } }
        if let point { flyTo(point, spanDelta: 8) }
        wishlist.confirmationTask = Task {
            try? await Task.sleep(for: .seconds(4)); guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                if wishlist.litUpNotice?.id == id { wishlist.litUpNotice = nil }; if wishlist.litUpPin?.id == id { wishlist.litUpPin = nil }
            }
        }
    }
}

private struct FootprintsChapterThumb: View {
    let photoID: String
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(\.displayScale) private var displayScale
    @State private var slot = ThumbnailSlot<ThumbnailImage>()
    private let thumbSize = CGSize(width: 44, height: 44)

    var body: some View {
        let picture = slot.shown(for: photoID, exact: thumbnails.cachedImage(for: photoID, size: thumbSize, scale: displayScale),
                                 best: thumbnails.bestCachedImage(for: photoID))
        ZStack { Paper.well; if let picture { PhoneFocusedFill(image: picture, focus: nil) } }
            .frame(width: thumbSize.width, height: thumbSize.height)
            .clipShape(.rect(cornerRadius: PhoneRadius.thumbnail))
            .task(id: "\(photoID)|\(thumbnails.edition(of: photoID))|\(Int(displayScale))") {
                slot.begin(photoID)
                if let cached = thumbnails.cachedImage(for: photoID, size: thumbSize, scale: displayScale) { slot.finish(photoID, loaded: cached); return }
                if let loaded = await thumbnails.image(for: photoID, size: thumbSize, scale: displayScale), !Task.isCancelled { slot.finish(photoID, loaded: loaded) }
            }
    }
}

private struct PhoneFootprintsCountriesSheet: View {
    let countries: [FootprintsCountrySummary]
    let onSelect: (FootprintsCountrySummary) -> Void
    let onClose: () -> Void

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(spacing: 0) {
                    ForEach(Array(countries.enumerated()), id: \.element.id) { index, country in
                        if index > 0 { Divider().overlay(Paper.line) }
                        Button { onSelect(country) } label: {
                            HStack(spacing: 10) {
                                Text(country.flag).accessibilityHidden(true)
                                Text(country.name).font(.body).foregroundStyle(Paper.ink)
                                Spacer()
                                Text("\(country.photoCount) photos").font(.caption).monospacedDigit().foregroundStyle(Paper.muted)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 12)
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("footprints.countries.row.\(country.id)")
                    }
                }
                .phoneGroup()
            }
            .navigationTitle("Visited countries")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close, action: onClose).accessibilityIdentifier("footprints.countries.close") } }
        }
        .accessibilityIdentifier("footprints.countries.sheet")
    }
}
