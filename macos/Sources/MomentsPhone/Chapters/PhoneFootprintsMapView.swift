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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scope: FootprintsScope = .all
    @State private var cameraPosition: MapCameraPosition
    @State private var selectedPinID: String?
    @State private var isShowingCountries = false
    @State private var mapSize: CGSize = .zero

    init(world: PhoneFootprintsWorld, isOffline: Bool, selfAvatar: Image?, partnerAvatar: Image?,
         onOpenChapter: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        self.world = world; self.isOffline = isOffline; self.selfAvatar = selfAvatar; self.partnerAvatar = partnerAvatar
        self.onOpenChapter = onOpenChapter; self.onClose = onClose
        _cameraPosition = State(initialValue: Self.overviewCameraPosition(for: world.allView.cameraTarget, mapSize: .zero))
    }

    private var effectiveScope: FootprintsScope { world.showsTogetherToggle ? scope : .all }
    private var activeView: PhoneFootprintsWorld.ScopeView { world.scopeView(for: effectiveScope) }
    private var selectedPin: PhoneFootprintsWorld.Pin? { selectedPinID.flatMap { id in activeView.pins.first { $0.id == id } } }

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
                PhoneGlassButton("All", glass: .regular) {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { selectedPinID = nil }
                    applyOverview(animated: true)
                }
                .accessibilityIdentifier("footprints.map.fitAll")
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
