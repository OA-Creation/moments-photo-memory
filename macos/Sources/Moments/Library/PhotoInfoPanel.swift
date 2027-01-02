import MomentsCore
import SwiftData
import SwiftUI

/// The viewer's right-hand column. Everything in it can be changed where it
/// stands: click the date to adjust it, type over the place, pick another
/// trip, say who a face is, and write a longer note whose AI result shows
/// right under it.
struct PhotoInfoPanel: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Environment(SharingController.self) private var sharing: SharingController?
    let item: MediaItem
    /// Folded cross-partner duplicate counterparts whose memories and comments
    /// merge seamlessly into this photo's Memory section.
    let counterpartItems: [MediaItem]
    let libraryState: LibraryViewState
    /// True while one of the column's own fields is being typed in, so the
    /// viewer leaves Esc and the arrow keys to that field.
    @Binding var isEditing: Bool
    /// While the viewer's GPU open flight is in the air, renders visually
    /// identical lightweight SwiftUI text/surfaces instead of mounting AppKit
    /// `NSTextField`, `NSTextView`, `Menu`, `Popover`, and `Canvas` subtrees
    /// mid-flight; upgrades seamlessly once `TransitionFreezeGate` settles.
    let isInFlight: Bool
    /// When true (opened from Partner Activity), expands and focuses the reply
    /// composer on the target memory once the info panel settles.
    var autoFocusReply: Bool = false
    /// Called once `autoFocusReply` is consumed so toggling the info column
    /// (`⌘I`) never reopens the reply composer.
    var onConsumeAutoFocusReply: (() -> Void)? = nil

    /// Loaded lazily after `TransitionFreezeGate` settles (and cached by
    /// `PhotoInfoPanelCache`) so opening `PhotoViewer` never attaches two cold
    /// SwiftData `@Query`s on Frame 0.
    @State private var trips: [Trip] = []
    @State private var people: [Person] = []
    /// The photos with a copy in Daily, as of one state of the posts.
    @State private var sentPhotos = DailySentPhotos.Answer()
    @State private var renameForMeRequest: PrivateChapterNamePolicy.SheetRequest?

    private var protectedPersonNames: [String] {
        people.filter { !$0.hidden }.compactMap(\.name)
    }
    @State private var listRefreshToken = 0

    @State private var placeText = ""
    /// The place the field was last filled with.
    @State private var filledPlace = ""
    @State private var tripNameText = ""
    /// The name "New chapter…" filled in, to tell it from a typed one.
    @State private var filledTripName = ""
    @State private var isRenamingTrip = false
    @State private var isCreatingTrip = false
    @State private var showingDatePicker = false
    @State private var namingFaceID: String?
    @State private var faceNameText = ""
    @State private var isHoveringDate = false
    /// The order of each face's "Who is this?", kept up to date by a task so
    /// drawing the column never reads every face in the library.
    @State private var faceMenuOrder = FaceMenuOrder()
    @State private var dayWeather: DayWeatherSnapshot?
    @State private var weatherSettingsToken = 0
    @State private var isVoiceInteractionActive = false
    @FocusState private var field: Field?

    private let weatherService: WeatherKitService?

    private var isWeatherEnabled: Bool {
        weatherService?.isFeatureEnabled ?? WeatherSettings.isEnabled()
    }

    private var resolvedWeatherService: WeatherKitService {
        weatherService ?? .shared
    }

    private struct WeatherTaskKey: Equatable {
        let request: WeatherRequest?
        let settingsToken: Int
    }

    private var weatherRequest: WeatherRequest? {
        guard let location = item.mapLocation else { return nil }
        return WeatherRequest.make(
            latitude: location.latitude,
            longitude: location.longitude,
            captureDate: item.effectiveCaptureDate,
            timeZone: item.captureTimeZone
        )
    }

    private enum Field: Hashable {
        case place, tripName, faceName
    }

    init(
        item: MediaItem,
        counterpartItems: [MediaItem] = [],
        libraryState: LibraryViewState,
        isEditing: Binding<Bool>,
        isInFlight: Bool = false,
        autoFocusReply: Bool = false,
        onConsumeAutoFocusReply: (() -> Void)? = nil,
        weatherService: WeatherKitService? = nil
    ) {
        self.item = item
        self.counterpartItems = counterpartItems
        self.libraryState = libraryState
        _isEditing = isEditing
        self.isInFlight = isInFlight
        self.autoFocusReply = autoFocusReply
        self.onConsumeAutoFocusReply = onConsumeAutoFocusReply
        self.weatherService = weatherService
        _placeText = State(initialValue: item.namedPlace ?? "")
        _filledPlace = State(initialValue: item.namedPlace ?? "")
        let weatherEnabled = weatherService?.isFeatureEnabled ?? WeatherSettings.isEnabled()
        if weatherEnabled, let location = item.mapLocation,
           let initialWeatherRequest = WeatherRequest.make(
               latitude: location.latitude,
               longitude: location.longitude,
               captureDate: item.effectiveCaptureDate,
               timeZone: item.captureTimeZone
           )
        {
            _dayWeather = State(initialValue: (weatherService ?? .shared).cachedWeather(for: initialWeatherRequest))
        } else {
            _dayWeather = State(initialValue: nil)
        }
    }

    var body: some View {
        let shownFaces: (visible: [FaceObservation], ignored: [FaceObservation]) = categorizedFaces
        let hasPeople: Bool = !shownFaces.visible.isEmpty || !shownFaces.ignored.isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    dateSection
                    if let dayWeather {
                        WeatherBadge(snapshot: dayWeather)
                    }
                }
                row(String(localized: "Place")) {
                    // The name is typed over in place. Under it, the small
                    // map opens the large one at this photo, and the link
                    // shows every photo taken here.
                    VStack(alignment: .leading, spacing: 6) {
                        placeField
                        locationLine
                        if let name = item.namedPlace {
                            Button(String(localized: "Photos taken here")) {
                                PlaceClue.showPhotos(at: name, store: store, selection: selection)
                            }
                            .buttonStyle(.link)
                            .foregroundStyle(Paper.accent)
                            .font(.caption)
                            .accessibilityIdentifier("viewer.place.photos")
                        }
                    }
                }
                row(String(localized: "Chapter")) {
                    tripField
                    if let audience = MacPhotoAudience.resolve(
                        photos: [item] + counterpartItems, sharing: sharing,
                        sentPhotoIDs: sentPhotos.photoIDs(at: store.dailyMomentRevision)
                    ) {
                        PhotoAudienceRow(
                            audience: audience, chapterName: item.trip.map(tripDisplayTitle),
                            onOpenChapter: item.trip.map { trip in { selection.showTrip(trip.id) } }
                        )
                    }
                }
                if hasPeople {
                    row(String(localized: "People")) {
                        if isInFlight {
                            inFlightPeopleList(visibleFaces: shownFaces.visible, ignoredFaces: shownFaces.ignored)
                        } else {
                            peopleList(visibleFaces: shownFaces.visible, ignoredFaces: shownFaces.ignored)
                        }
                    }
                }
                row(String(localized: "Memory")) {
                    if isInFlight {
                        inFlightMemoryPreview
                    } else if counterpartItems.isEmpty {
                        PhotoMemories(
                            item: item,
                            state: libraryState,
                            isLarge: true,
                            autoFocusReply: autoFocusReply,
                            onConsumeAutoFocusReply: onConsumeAutoFocusReply,
                            personNames: protectedPersonNames,
                            onVoiceInteractionChanged: { isVoiceInteractionActive = $0 }
                        )
                    } else {
                        MergedPhotoMemories(
                            primary: item,
                            counterparts: counterpartItems,
                            state: libraryState,
                            autoFocusReply: autoFocusReply,
                            onConsumeAutoFocusReply: onConsumeAutoFocusReply,
                            personNames: protectedPersonNames,
                            onVoiceInteractionChanged: { isVoiceInteractionActive = $0 }
                        )
                    }
                }
            }
            .padding(20)
        }
        .onAppear {
            fillPlace()
            if !TransitionFreezeGate.shared.isInFlight {
                if trips.isEmpty, let cached = PhotoInfoPanelCache.cachedTrips(for: store) {
                    trips = cached
                }
                if people.isEmpty, !faces.isEmpty, let cached = PhotoInfoPanelCache.cachedPeople(for: store) {
                    people = cached
                }
            }
            consumeAutoFocusIfNoTargetMemory()
        }
        .onChange(of: autoFocusReply) { _, _ in
            consumeAutoFocusIfNoTargetMemory()
        }
        .onChange(of: isInFlight) { _, _ in
            consumeAutoFocusIfNoTargetMemory()
        }
        .task(id: panelListsKey) {
            let waited = TransitionFreezeGate.shared.isInFlight
            await TransitionFreezeGate.shared.waitUntilSettled()
            if waited {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            trips = PhotoInfoPanelCache.loadTrips(in: modelContext, store: store)
            let readAt: Int = store.dailyMomentRevision
            sentPhotos = .init(ids: DailySentPhotos(defaults: .standard).photoIDs(in: ModelContext(modelContext.container)), revision: readAt)
            if !faces.isEmpty {
                people = PhotoInfoPanelCache.loadPeople(in: modelContext, store: store)
            }
        }
        .task(id: WeatherTaskKey(request: weatherRequest, settingsToken: weatherSettingsToken)) {
            guard isWeatherEnabled, let request = weatherRequest else {
                dayWeather = nil
                return
            }
            let service = resolvedWeatherService
            if let cached = service.cachedWeather(for: request) {
                dayWeather = cached
                return
            }
            dayWeather = nil
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            let fetched = await service.weather(for: request)
            guard !Task.isCancelled else { return }
            dayWeather = fetched
        }
        .onReceive(NotificationCenter.default.publisher(for: .weatherSettingsDidChange)) { _ in
            weatherSettingsToken &+= 1
        }
        .onChange(of: item.namedPlace) {
            // The AI or another screen corrected the place, and nothing was typed over it.
            if field != .place || !FieldEdit.wasTyped(opened: filledPlace, typed: placeText) { fillPlace() }
        }
        .onChange(of: field) { _, value in isEditing = value != nil || isVoiceInteractionActive }
        .onChange(of: isVoiceInteractionActive) { _, value in isEditing = field != nil || value }
        // Paging away while typing: keep what was typed and give the keys back.
        .onDisappear {
            commitTypedWords()
            isVoiceInteractionActive = false
            isEditing = false
        }
        .savesBeforeQuit(when: field != nil) { commitTypedWords() }
    }

    private func commitTypedWords() {
        commitPlace()
        if isRenamingTrip || isCreatingTrip { commitTripName() }
        if let id = namingFaceID, let face = faces.first(where: { $0.id == id }) { commitFaceName(face) }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(LibraryPalette.muted)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Date and time

    @ViewBuilder
    private var dateSection: some View {
        let content = VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.effectiveCaptureDate.map { PhotoDateEditor.dayText($0, in: item.captureTimeZone) } ?? String(localized: "Add a date"))
                    .font(PaperType.title)
                    .foregroundStyle(item.effectiveCaptureDate == nil ? LibraryPalette.muted : LibraryPalette.ink)
                Image(systemName: "pencil")
                    .font(.caption)
                    .foregroundStyle(LibraryPalette.muted)
                    .opacity(isHoveringDate || showingDatePicker ? 1 : 0)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let time = item.effectiveCaptureDate.map({ PhotoDateEditor.timeText($0, in: item.captureTimeZone) }) {
                    Text(time)
                        .font(.callout)
                        .foregroundStyle(LibraryPalette.muted)
                }
                if item.userCorrectedCaptureDateUTC != nil {
                    editedMark
                }
            }
        }
        .contentShape(Rectangle())

        if isInFlight {
            content
        } else {
            Button {
                showingDatePicker = true
            } label: {
                content
            }
            .buttonStyle(.plain)
            .onHover { isHoveringDate = $0 }
            .help(String(localized: "Adjust date and time"))
            .accessibilityHint(String(localized: "Adjust date and time"))
            .accessibilityIdentifier("viewer.date")
            .popover(isPresented: $showingDatePicker, arrowEdge: .bottom) { datePopover }
        }
    }

    private var editedMark: some View {
        Text(String(localized: "Edited"))
            .font(.caption2)
            .foregroundStyle(LibraryPalette.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(LibraryPalette.well))
    }

    private var datePopover: some View {
        PhotoDateEditor(items: [item]) { showingDatePicker = false }
    }

    // MARK: Place

    private var placeField: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isInFlight {
                let shownPlace = item.namedPlace ?? ""
                Text(shownPlace.isEmpty ? String(localized: "Add a place") : shownPlace)
                    .foregroundStyle(shownPlace.isEmpty ? LibraryPalette.muted.opacity(0.6) : LibraryPalette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(InlineFieldUnderline(isFocused: false, reduceMotion: reduceMotion))
            } else {
                TextField("", text: $placeText, prompt: Text(String(localized: "Add a place")))
                    .textFieldStyle(.plain)
                    .foregroundStyle(LibraryPalette.ink)
                    .focused($field, equals: .place)
                    .modifier(InlineFieldUnderline(isFocused: field == .place, reduceMotion: reduceMotion))
                    .onSubmit { commitPlace() }
                    .onExitCommand {
                        fillPlace()
                        field = nil
                    }
                    .onChange(of: field) { old, _ in
                        if old == .place { commitPlace() }
                    }
                    .help(String(localized: "Type a place name. Return saves; empty goes back to the place found when importing."))
                    .accessibilityIdentifier("viewer.place")
            }
            if let correctedFrom {
                Text(String(localized: "Corrected, was \(correctedFrom)"))
                    .font(.caption2)
                    .foregroundStyle(LibraryPalette.muted)
            }
        }
    }

    static func inFlightPartnerName(defaults: UserDefaults = .standard) -> String {
        let stored = defaults.string(forKey: AuthorNames.partnerNameKey) ?? ""
        return AuthorNames.label(isOwn: false, myName: "", partnerName: stored)
    }

    /// Visually identical memory preview shown only while the viewer open
    /// flight is active, avoiding constructing an AppKit vertical `NSTextView`
    /// during the 0.24 s animation while still reserving partner memory lines.
    private var inFlightMemoryPreview: some View {
        let allItems = counterpartItems.isEmpty ? [item] : [item] + counterpartItems
        let allMemories = allItems.flatMap(\.memories)
        let own = allMemories.filter(\.isOwn).max { $0.updatedAt < $1.updatedAt }
        let ownID = own?.id
        let others = allMemories
            .filter { $0.id != ownID && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let draft = libraryState.draft(for: item)
        let ritualsEnabled = MacCoupleRitualPolicy.isEnabled
        let isAnsweringBlindBox = MacCoupleRitualPolicy.isAnsweringBlindBox(
            own: own,
            others: others,
            enabled: ritualsEnabled
        )
        let placeholder = isAnsweringBlindBox
            ? String(localized: "Write your memory, then open together…", table: "MainWindow")
            : String(localized: "Write a memory…")
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(others, id: \.id) { memory in
                if MacCoupleRitualPolicy.shouldMaskPartner(memory, own: own, surface: .detail, enabled: ritualsEnabled) {
                    MacBlindBoxVeilCard(
                        memoryID: memory.id,
                        partnerName: Self.inFlightPartnerName()
                    )
                } else {
                    Text(memory.text)
                        .font(.system(.body, design: .serif))
                        .foregroundStyle(LibraryPalette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Text(draft.isEmpty ? placeholder : draft)
                .font(.system(.body, design: .serif))
                .foregroundStyle(draft.isEmpty ? LibraryPalette.muted.opacity(0.6) : LibraryPalette.ink)
                .lineLimit(4...20)
                .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
                .modifier(MemoryFieldChrome(isLarge: true, isFocused: false, reduceMotion: reduceMotion))
        }
    }

    /// Where the photo stands: the small map and whether the camera or a
    /// person put it there, with Change, Clear or Use Camera Location. A
    /// photo with no location offers Set on Map.
    @ViewBuilder
    private var locationLine: some View {
        let manual = item.manualLocation?.point
        if let point = manual ?? item.cameraLocation {
            if isInFlight {
                RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                    .fill(Paper.well)
                    .frame(width: 150, height: 72)
                HStack(spacing: 5) {
                    if manual != nil {
                        ManualLocationPin(size: 11)
                        Text(String(localized: "Set by hand"))
                    } else {
                        Text(String(localized: "Camera location"))
                    }
                    Image(systemName: "ellipsis")
                        .font(.caption)
                        .foregroundStyle(LibraryPalette.muted)
                        .frame(width: 18, height: 14)
                }
                .font(.caption)
                .foregroundStyle(LibraryPalette.muted)
            } else {
                PhotoMiniMap(stops: [TripRouteStop(name: "", latitude: point.latitude, longitude: point.longitude)], width: 150, height: 72) {
                    selection.showOnMap(item.id, title: item.namedPlace ?? String(localized: "Map"))
                }
                .accessibilityIdentifier("viewer.place.map")
                HStack(spacing: 5) {
                    if manual != nil {
                        ManualLocationPin(size: 11)
                        Text(String(localized: "Set by hand"))
                            .accessibilityIdentifier("viewer.location.manual")
                    } else {
                        Text(String(localized: "Camera location"))
                    }
                    TrailingMenuButton(
                        identifier: "viewer.location.menu",
                        accessibilityLabel: String(localized: "Change Location…"),
                        help: String(localized: "Change Location…"),
                        style: .borderless
                    ) {
                        TrailingMenuItem.action(title: String(localized: "Change Location…")) {
                            selection.locationItemIDs = [item.id]
                        }
                        if hasOwnManualLocation {
                            if item.cameraLocation != nil {
                                TrailingMenuItem.action(title: String(localized: "Use Camera Location")) {
                                    clearLocation()
                                }
                            } else {
                                TrailingMenuItem.action(title: String(localized: "Clear Location")) {
                                    clearLocation()
                                }
                            }
                        }
                    } label: {
                        LocationMenuEllipsis()
                    }
                }
                .font(.caption)
                .foregroundStyle(LibraryPalette.muted)
            }
        } else {
            HStack(spacing: 6) {
                Text(String(localized: "No location"))
                    .foregroundStyle(LibraryPalette.muted)
                Button(String(localized: "Set on Map…")) { selection.locationItemIDs = [item.id] }
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .accessibilityIdentifier("viewer.location.set")
            }
            .font(.caption)
        }
    }

    /// Only this person's own hand-set location can be taken off here.
    private var hasOwnManualLocation: Bool {
        item.localPlaceOverride?.latitude != nil && item.localPlaceOverride?.longitude != nil
    }

    private func clearLocation() {
        if let undo = ManualLocationEditing.clearLocation(on: [item], context: modelContext) {
            selection.recordCorrection(undo, context: modelContext)
        }
        fillPlace()
    }

    private var correctedFrom: String? {
        guard let override = item.placeOverrideName?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty,
              let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:)), original != override else { return nil }
        return original
    }

    private func fillPlace() {
        let place: String = item.namedPlace ?? ""
        if placeText != place { placeText = place }
        filledPlace = place
    }

    private func commitPlace() {
        // With nothing typed, a place corrected elsewhere stays.
        guard FieldEdit.wasTyped(opened: filledPlace, typed: placeText) else { return fillPlace() }
        guard placeText.trimmingCharacters(in: .whitespacesAndNewlines) != (item.namedPlace ?? "") else { return }
        PhotoInfoEditing.setPlaceName(placeText, on: item, context: modelContext)
        save()
        fillPlace()
        if field == .place { field = nil }
    }

    // MARK: Trip

    private func tripDisplayTitle(_ trip: Trip) -> String {
        PrivateChapterNamePolicy.displayTitle(for: trip, sharing: sharing)
    }

    @ViewBuilder
    private var tripField: some View {
        if isInFlight {
            InlineMenuLabel(text: item.trip.map(tripDisplayTitle) ?? String(localized: "Not in a chapter"), isPlaceholder: item.trip == nil)
        } else if isCreatingTrip || (isRenamingTrip && item.trip != nil) {
            TextField("", text: $tripNameText, prompt: Text(isCreatingTrip ? String(localized: "Chapter name") : item.trip?.name ?? ""))
                .textFieldStyle(.plain)
                .foregroundStyle(LibraryPalette.ink)
                .focused($field, equals: .tripName)
                .modifier(InlineFieldUnderline(isFocused: field == .tripName, reduceMotion: reduceMotion))
                // The field only exists after the menu closes, so focus it then.
                .onAppear { DispatchQueue.main.async { field = .tripName } }
                .onSubmit { commitTripName() }
                .onExitCommand {
                    isRenamingTrip = false
                    isCreatingTrip = false
                    field = nil
                }
                .onChange(of: field) { old, _ in
                    if old == .tripName, isRenamingTrip || isCreatingTrip { commitTripName() }
                }
        } else {
            Menu {
                ForEach(namedTrips, id: \.id) { trip in
                    Button {
                        PhotoInfoEditing.setTrip(trip, on: item)
                        save()
                    } label: {
                        if trip.id == item.trip?.id {
                            Label(tripDisplayTitle(trip), systemImage: "checkmark")
                        } else {
                            Text(tripDisplayTitle(trip))
                        }
                    }
                }
                Divider()
                Button(String(localized: "Not in a chapter")) {
                    PhotoInfoEditing.setTrip(nil, on: item)
                    save()
                }
                .disabled(item.trip == nil)
                Divider()
                Button(String(localized: "New chapter…")) {
                    filledTripName = suggestedTripName
                    tripNameText = filledTripName
                    isCreatingTrip = true
                }
                if let trip = item.trip {
                    Divider()
                    Button(String(localized: "Open Chapter")) { selection.showTrip(trip.id) }
                    if PrivateChapterNamePolicy.canShowMenuItem(for: trip.id, sharing: sharing) {
                        Button(String(localized: "Rename for me…", table: "MainWindow")) {
                            renameForMeRequest = PrivateChapterNamePolicy.SheetRequest(id: trip.id, realTitle: trip.effectiveName)
                        }
                        .accessibilityIdentifier("viewer.trip.renameForMe")
                    } else if !TripRegrouping.isPartnerReceivedChapter(trip, sharing: sharing, context: modelContext) {
                        Button(String(localized: "Rename “\(tripDisplayTitle(trip))”…")) {
                            filledTripName = tripDisplayTitle(trip)
                            tripNameText = filledTripName
                            isRenamingTrip = true
                        }
                    }
                }
            } label: {
                InlineMenuLabel(text: item.trip.map(tripDisplayTitle) ?? String(localized: "Not in a chapter"), isPlaceholder: item.trip == nil)
            }
            .inlineMenuStyle()
            .accessibilityIdentifier("viewer.trip")
            .sheet(item: $renameForMeRequest) { request in
                PrivateChapterNameSheet(tripID: request.id, realTitle: request.realTitle)
            }
        }
    }

    /// Newest trip first, cached across viewer opens and photo paging by
    /// `store.chapterSourcesRevision` so opening the viewer does not re-sort
    /// every trip on the main thread.
    private var namedTrips: [Trip] {
        PhotoInfoPanelCache.namedTrips(from: trips, store: store)
    }

    /// A new trip is named after where and when this photo was taken.
    private var suggestedTripName: String {
        let date = item.effectiveCaptureDate?.formatted(.dateTime.year().month(.abbreviated).day())
        return [item.namedPlace, date].compactMap { $0 }.joined(separator: " ")
    }

    private func commitTripName() {
        if isCreatingTrip {
            // Quitting makes no chapter out of the suggested name alone.
            if !(QuitSaves.shared.isQuitting && tripNameText == filledTripName) {
                PhotoInfoEditing.moveToNewTrip(named: tripNameText, item: item, context: modelContext)
                save()
            }
        } else if isRenamingTrip, FieldEdit.wasTyped(opened: filledTripName, typed: tripNameText), let trip = item.trip {
            if PhotoInfoEditing.renameTrip(trip, to: tripNameText, sharing: sharing) {
                save()
            }
        }
        isRenamingTrip = false
        isCreatingTrip = false
        if field == .tripName { field = nil }
    }

    // MARK: People

    private var hiddenPersonIDs: Set<String> {
        Set(people.filter(\.hidden).map(\.id))
    }

    /// This photo's faces, left to right. From the store's faces by photo:
    /// a query here searched every face of the library each time a photo
    /// was opened (about 80 ms of the freeze at 50,000 photos).
    private var faces: [FaceObservation] {
        store.faces(inPhoto: item.id)
    }

    /// Partitions this photo's faces into visible and ignored in one pass,
    /// skipping person scans altogether when the photo has no faces.
    private var categorizedFaces: (visible: [FaceObservation], ignored: [FaceObservation]) {
        let all: [FaceObservation] = faces
        guard !all.isEmpty else { return ([], []) }
        let hiddenIDs: Set<String> = Set(people.lazy.filter(\.hidden).map(\.id))
        let ignoredIDs: Set<String> = Set(PeopleStoreActions.ignoredPeople(people).map { (person: Person) -> String in person.id })
        var visible: [FaceObservation] = []
        var ignored: [FaceObservation] = []
        for face in all {
            if let personID = face.personID {
                if !hiddenIDs.contains(personID) { visible.append(face) }
                if ignoredIDs.contains(personID) { ignored.append(face) }
            } else {
                visible.append(face)
            }
        }
        return (visible, ignored)
    }

    private var visibleFaces: [FaceObservation] {
        categorizedFaces.visible
    }

    private var namedPeople: [Person] {
        PhotoInfoPanelCache.namedPeople(from: people, store: store)
    }

    private func name(of face: FaceObservation) -> String? {
        guard let personID = face.personID,
              let name = people.first(where: { $0.id == personID })?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        return name
    }

    /// Visually identical lightweight People list shown while the opening GPU
    /// flight is in the air, avoiding face-crop decoding and multi-item `Menu`
    /// construction during the 0.24 s animation.
    private func inFlightPeopleList(visibleFaces: [FaceObservation], ignoredFaces: [FaceObservation]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(visibleFaces, id: \.id) { face in
                HStack(spacing: 8) {
                    Circle()
                        .fill(Paper.well)
                        .frame(width: 30, height: 30)
                    let label = name(of: face)
                    InlineMenuLabel(text: label ?? String(localized: "Who is this?"), isPlaceholder: label == nil)
                }
            }
            ForEach(ignoredFaces, id: \.id) { _ in
                HStack(spacing: 8) {
                    Circle()
                        .fill(Paper.well)
                        .frame(width: 30, height: 30)
                        .opacity(0.55)
                    InlineMenuLabel(text: String(localized: "Ignored"), isPlaceholder: true)
                }
            }
        }
    }

    private func peopleList(visibleFaces: [FaceObservation], ignoredFaces: [FaceObservation]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(visibleFaces, id: \.id) { face in
                HStack(spacing: 8) {
                    // The face itself is the way to that person's photos.
                    if let personID = face.personID, name(of: face) != nil {
                        Button {
                            PersonClue.showPhotos(ofPerson: personID, name: name(of: face), store: store, selection: selection)
                        } label: {
                            FaceCropView(face: face, size: 30)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Show photos of \(name(of: face) ?? String(localized: "this person"))"))
                        .accessibilityLabel(String(localized: "Show photos of \(name(of: face) ?? String(localized: "this person"))"))
                        .accessibilityIdentifier("viewer.face.photos.\(face.id)")
                    } else {
                        FaceCropView(face: face, size: 30)
                    }
                    if namingFaceID == face.id {
                        TextField("", text: $faceNameText, prompt: Text(String(localized: "Name")))
                            .textFieldStyle(.plain)
                            .foregroundStyle(LibraryPalette.ink)
                            .focused($field, equals: .faceName)
                            .modifier(InlineFieldUnderline(isFocused: field == .faceName, reduceMotion: reduceMotion))
                            .onAppear { DispatchQueue.main.async { field = .faceName } }
                            .onSubmit { commitFaceName(face) }
                            .onExitCommand {
                                namingFaceID = nil
                                field = nil
                            }
                            .onChange(of: field) { old, _ in
                                if old == .faceName, namingFaceID == face.id { commitFaceName(face) }
                            }
                    } else {
                        faceMenu(face)
                    }
                }
            }
            ForEach(ignoredFaces, id: \.id) { face in
                HStack(spacing: 8) {
                    FaceCropView(face: face, size: 30)
                        .opacity(0.55)
                    ignoredMenu(face)
                }
            }
        }
        .task(id: faceMenuOrderKey) { await refreshFaceMenuOrder() }
    }

    /// Moves when the faces here, anyone's faces, or the relations change.
    private var faceMenuOrderKey: Int {
        var hasher = Hasher()
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.relationRevision)
        for person in people {
            hasher.combine(person.id)
            hasher.combine(person.name)
            hasher.combine(person.hidden)
        }
        for face in visibleFaces {
            hasher.combine(face.id)
            hasher.combine(face.personID)
            hasher.combine(face.rejectedPersonIDs)
        }
        return hasher.finalize()
    }

    /// Moves whenever `Trip` or `Person` rows or local edits change.
    private var panelListsKey: Int {
        var hasher = Hasher()
        hasher.combine(item.id)
        hasher.combine(store.serial)
        hasher.combine(store.chapterSourcesRevision)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(listRefreshToken)
        hasher.combine(store.dailyMomentRevision)
        return hasher.finalize()
    }

    /// Works out the order of each face's menu. Waits for any active open flight
    /// to settle first; while faces keep moving (an import or a scan) it waits
    /// for a pause, so a run of saves reads the library's faces once.
    private func refreshFaceMenuOrder() async {
        await TransitionFreezeGate.shared.waitUntilSettled()
        guard !Task.isCancelled else { return }
        if people.isEmpty {
            people = PhotoInfoPanelCache.loadPeople(in: modelContext, store: store)
        }
        let shown: [FaceObservation] = visibleFaces
        guard !shown.isEmpty else { return }
        if let revision = faceMenuOrder.revision, revision != store.photoFaceRevision {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
        }
        let named: [Person] = namedPeople
        let ids: Set<String> = Set(named.map { (person: Person) -> String in person.id })
        var likely: [String: [String]] = [:]
        for face in shown {
            likely[face.id] = store.likelyPeople(for: face, among: ids)
        }
        let counts: [String: Int] = store.personFaceIndex().photoCounts
        faceMenuOrder = FaceMenuOrder(
            revision: store.photoFaceRevision,
            likely: likely,
            rowOrder: FaceMenuChoices.rowOrder(people: named, relations: store.relations, photoCounts: counts)
        )
    }

    /// An ignored face reads "Ignored"; its one choice brings the whole group
    /// back as faces nobody has named yet.
    private func ignoredMenu(_ face: FaceObservation) -> some View {
        Menu {
            Button(String(localized: "Stop ignoring")) { stopIgnoring(face) }
        } label: {
            InlineMenuLabel(text: String(localized: "Ignored"), isPlaceholder: true)
        }
        .inlineMenuStyle()
        .accessibilityIdentifier("viewer.face.ignored.\(face.id)")
    }

    private func stopIgnoring(_ face: FaceObservation) {
        guard let personID = face.personID else { return }
        PeopleStoreActions.restoreIgnored(personID: personID, observations: store.faces(where: { (face: FaceFacts) -> Bool in face.personID == personID }), context: modelContext)
        save()
        // The released faces are grouped again by the next scan.
        NotificationCenter.default.post(name: .momentsPeopleScanRequested, object: nil)
    }

    private func faceMenu(_ face: FaceObservation) -> some View {
        let current = name(of: face)
        let choices: (likely: [Person], others: [Person]) = menuPeople(for: face)
        return Menu {
            // On a named face this reads "This isn't Anna, it's…": picking
            // someone moves the face to them and Anna is not suggested again.
            // The people the face looks most like come first.
            Section(current.map { String(localized: "This isn’t \($0), it’s…") } ?? String(localized: "Who is this?")) {
                ForEach(choices.likely.isEmpty ? choices.others : choices.likely, id: \.id) { person in
                    Button(person.name ?? "") { assign(face, to: person) }
                }
            }
            if !choices.likely.isEmpty, !choices.others.isEmpty {
                Section(String(localized: "Other people")) {
                    ForEach(choices.others, id: \.id) { person in
                        Button(person.name ?? "") { assign(face, to: person) }
                    }
                }
            }
            Divider()
            Button(String(localized: "New name…")) {
                faceNameText = ""
                namingFaceID = face.id
            }
            if let personID = face.personID {
                Divider()
                Button(String(localized: "Show photos of \(current ?? String(localized: "this person"))")) {
                    PersonClue.showPhotos(ofPerson: personID, name: current, store: store, selection: selection)
                }
                Button(String(localized: "Not \(current ?? String(localized: "this person"))")) {
                    PeopleStoreActions.remove(face: face)
                    save()
                }
            }
        } label: {
            InlineMenuLabel(text: current ?? String(localized: "Who is this?"), isPlaceholder: current == nil)
        }
        .inlineMenuStyle()
        .accessibilityIdentifier("viewer.face.\(face.id)")
    }

    /// The people a face can be moved to: the three it looks most like, then
    /// everyone else in the order of the row of faces ("me", the
    /// sweetheart, then most photos first). Read from `faceMenuOrder`.
    private func menuPeople(for face: FaceObservation) -> (likely: [Person], others: [Person]) {
        let candidates: [Person] = namedPeople.filter { (person: Person) -> Bool in person.id != face.personID }
        return FaceMenuChoices.split(candidates: candidates, likelyIDs: faceMenuOrder.likely[face.id] ?? [], rowOrder: faceMenuOrder.rowOrder)
    }

    private func assign(_ face: FaceObservation, to person: Person) {
        record(FaceCorrection.reassign(face, to: person), name: person.name ?? "")
    }

    private func record(_ snapshot: FaceCorrection.Snapshot?, name: String) {
        save()
        guard let snapshot else { return }
        selection.recordCorrection(CorrectionUndo(
            message: FaceCorrection.message(movedTo: name),
            actionName: String(localized: "Change Person"),
            restore: { context in FaceCorrection.restore(snapshot, context: context) }
        ), context: modelContext)
    }

    private func commitFaceName(_ face: FaceObservation) {
        let value = faceNameText.trimmingCharacters(in: .whitespacesAndNewlines)
        namingFaceID = nil
        if field == .faceName { field = nil }
        guard !value.isEmpty else { return }
        // A name someone already has joins them, as on the People screen.
        let snapshot: FaceCorrection.Snapshot? = FaceCorrection.reassign(face, toName: value, people: people, context: modelContext)
        record(snapshot, name: value)
        // A new person named "我" or "妈妈" is that.
        if let created = snapshot?.createdPersonID { store.noteNamed(personID: created, name: value) }
    }

    private func save() {
        modelContext.saveOrReport()
        PhotoInfoPanelCache.invalidate()
        trips = PhotoInfoPanelCache.loadTrips(in: modelContext, store: store)
        if !faces.isEmpty || !people.isEmpty {
            people = PhotoInfoPanelCache.loadPeople(in: modelContext, store: store)
        }
        listRefreshToken &+= 1
    }

    struct MergedMemoryState {
        let orderedMemories: [Memory]
        let ownTargetItem: MediaItem
        let ownMemory: Memory?
    }

    /// Computes chronological merged memories across `primary` and folded
    /// cross-partner `counterparts`, routing own-memory edits to whichever item
    /// holds the existing own memory (or `primary` for a brand-new memory).
    static func mergedMemoryState(primary: MediaItem, counterparts: [MediaItem]) -> MergedMemoryState {
        let allItems: [MediaItem] = [primary] + counterparts.filter { $0.id != primary.id && $0.deletedAt == nil }
        var memoryByID: [String: Memory] = [:]
        var itemByID: [String: MediaItem] = [:]
        var entries: [CrossPartnerMemoryEntry] = []

        for mediaItem in allItems {
            itemByID[mediaItem.id] = mediaItem
            for memory in mediaItem.memories {
                memoryByID[memory.id] = memory
                let authorKey = memory.authorAccountID
                    ?? (memory.isOwn ? MomentsAccount.localID : "partner:\(memory.authorRaw)")
                entries.append(CrossPartnerMemoryEntry(
                    id: memory.id,
                    mediaItemID: mediaItem.id,
                    authorAccountID: authorKey,
                    isOwn: memory.isOwn,
                    text: memory.text,
                    createdAt: memory.createdAt,
                    updatedAt: memory.updatedAt
                ))
            }
        }

        let mergedEntries = CrossPartnerDuplicateResolver.mergeMemories(entries, primaryID: primary.id)
        let targetID = CrossPartnerDuplicateResolver.ownWritingTargetID(primaryID: primary.id, memories: mergedEntries)
        let ownTargetItem = itemByID[targetID] ?? primary
        let orderedMemories = mergedEntries.compactMap { memoryByID[$0.id] }
        return MergedMemoryState(
            orderedMemories: orderedMemories,
            ownTargetItem: ownTargetItem,
            ownMemory: ownTargetItem.ownMemory
        )
    }

    private var hasAutoReplyTargetMemory: Bool {
        if counterpartItems.isEmpty {
            let allMemories = item.memories
            let own = allMemories.filter(\.isOwn).max { $0.updatedAt < $1.updatedAt }
            let ownID = own?.id
            let others = allMemories.filter {
                $0.id != ownID && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return Self.autoReplyTargetMemoryID(orderedMemories: others + (own.map { [$0] } ?? [])) != nil
        }
        let merged = Self.mergedMemoryState(primary: item, counterparts: counterpartItems)
        return Self.autoReplyTargetMemoryID(orderedMemories: merged.orderedMemories) != nil
    }

    private func consumeAutoFocusIfNoTargetMemory() {
        guard !isInFlight, autoFocusReply, !hasAutoReplyTargetMemory else { return }
        onConsumeAutoFocusReply?()
    }

    /// Picks which memory should expand its reply composer when opened from
    /// Partner Activity: prefers the latest visible partner memory, falling
    /// back to the latest own memory (e.g. when the partner replied to an own
    /// memory). Never targets a partner memory masked behind a blind-box veil.
    static func autoReplyTargetMemoryID(
        orderedMemories: [Memory],
        own: Memory? = nil,
        ritualsEnabled: Bool = MacCoupleRitualPolicy.isEnabled
    ) -> String? {
        let resolvedOwn = own ?? orderedMemories.filter(\.isOwn).max { $0.updatedAt < $1.updatedAt }
        let visible = ritualsEnabled
            ? orderedMemories.filter {
                !MacCoupleRitualPolicy.shouldMaskPartner($0, own: resolvedOwn, surface: .detail, enabled: true)
            }
            : orderedMemories
        if let partner = visible.last(where: { !$0.isOwn }) {
            return partner.id
        }
        return visible.last?.id
    }
}

/// Seamless dual-author memory list for a photo paired with cross-partner
/// duplicate counterparts: displays memories from all folded items in natural
/// chronological order (each with its own reply thread routed to its real
/// `Memory.id`), while routing edits of an existing own memory to its real
/// `MediaItem` and new own memories to `primary`.
private struct MergedPhotoMemories: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var blindBoxCommitTrigger = 0
    let primary: MediaItem
    let counterparts: [MediaItem]
    let state: LibraryViewState
    var autoFocusReply = false
    var onConsumeAutoFocusReply: (() -> Void)? = nil
    var personNames: [String] = []
    var onVoiceInteractionChanged: ((Bool) -> Void)? = nil

    var body: some View {
        let merged = PhotoInfoPanel.mergedMemoryState(primary: primary, counterparts: counterparts)
        let ownID = merged.ownMemory?.id
        let others = merged.orderedMemories.filter { $0.id != ownID }
        let showsNames = merged.orderedMemories.contains { !$0.isOwn }
        let includesEditableOwn = merged.orderedMemories.contains { $0.id == ownID }
        let ritualsEnabled = MacCoupleRitualPolicy.isEnabled
        let isAnsweringBlindBox = MacCoupleRitualPolicy.isAnsweringBlindBox(
            own: merged.ownMemory,
            others: others,
            enabled: ritualsEnabled
        )
        let showsOpenedTogether = MacCoupleRitualPolicy.showsOpenedTogetherBadge(
            own: merged.ownMemory,
            others: others,
            enabled: ritualsEnabled
        )
        let autoReplyID: String? = autoFocusReply
            ? PhotoInfoPanel.autoReplyTargetMemoryID(orderedMemories: merged.orderedMemories)
            : nil

        VStack(alignment: .leading, spacing: 8) {
            if showsOpenedTogether {
                MacOpenedTogetherBadge(itemID: primary.id)
            }
            ForEach(merged.orderedMemories, id: \.id) { memory in
                if let ownID, memory.id == ownID {
                    ownEditorSection(
                        targetItem: merged.ownTargetItem,
                        own: memory,
                        others: others,
                        showsNames: showsNames,
                        isAnsweringBlindBox: isAnsweringBlindBox,
                        autoReplyMemoryID: autoReplyID
                    )
                } else {
                    otherMemorySection(
                        memory: memory,
                        own: merged.ownMemory,
                        showsNames: showsNames,
                        autoReplyMemoryID: autoReplyID
                    )
                }
            }
            if VoiceMemoriesFlag.isEnabled {
                MacPartnerVoiceSection(
                    mediaIDs: [primary.id] + counterparts.map(\.id), showsPartnerHeader: !showsNames,
                    partnerName: AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName),
                    glossary: TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName, personNames: personNames),
                    isSealed: isAnsweringBlindBox
                )
            }
            if !includesEditableOwn {
                ownEditorSection(
                    targetItem: merged.ownTargetItem,
                    own: merged.ownMemory,
                    others: others,
                    showsNames: showsNames,
                    isAnsweringBlindBox: isAnsweringBlindBox,
                    autoReplyMemoryID: autoReplyID
                )
            }
        }
    }

    @ViewBuilder
    private func otherMemorySection(memory: Memory, own: Memory?, showsNames: Bool, autoReplyMemoryID: String?) -> some View {
        let resolvedPartnerName = AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
        if MacCoupleRitualPolicy.shouldMaskPartner(memory, own: own, surface: .detail) {
            VStack(alignment: .leading, spacing: 2) {
                if showsNames {
                    Text(resolvedPartnerName).font(.caption).foregroundStyle(Paper.partner).lineLimit(1)
                }
                MacBlindBoxVeilCard(memoryID: memory.id, partnerName: resolvedPartnerName)
            }
        } else {
            unmaskedOtherMemorySection(memory: memory, showsNames: showsNames, autoReplyMemoryID: autoReplyMemoryID)
        }
    }

    @ViewBuilder
    private func unmaskedOtherMemorySection(memory: Memory, showsNames: Bool, autoReplyMemoryID: String?) -> some View {
        let coarsePlace = primary.effectivePlaceName
        let glossary = TranslationGlossary.fromAuthorNames(
            myName: myName,
            partnerName: partnerName,
            personNames: personNames
        )
        VStack(alignment: .leading, spacing: 2) {
            MemoryByline(
                memory: memory,
                showsName: showsNames,
                name: AuthorNames.label(isOwn: memory.isOwn, myName: myName, partnerName: partnerName)
            )
            TranslatedTextBlock(
                itemID: memory.id,
                text: memory.text,
                author: memory.isOwn ? .own : .partner,
                glossary: glossary,
                presentation: .expanded,
                font: PaperType.memory,
                foregroundStyle: LibraryPalette.ink,
                inkRevealKey: memory.isOwn ? nil : InkReveal.memoryKey(memory.id),
                textSelectionEnabled: true,
                translationContext: {
                    let targetMemoryID = memory.id
                    let replies = (try? modelContext.fetch(
                        FetchDescriptor<Comment>(
                            predicate: #Predicate { $0.memoryID == targetMemoryID },
                            sortBy: [SortDescriptor(\Comment.createdAt)]
                        )
                    )) ?? []
                    return CloudAITranslationEngine.makePhotoContext(
                        forPhotoID: primary.id,
                        replies: replies.map {
                            CloudAITranslationEngine.SamePhotoReply(
                                id: $0.id,
                                mediaID: primary.id,
                                text: $0.text,
                                createdAt: $0.createdAt
                            )
                        },
                        authorRoleDescription: "partner memory",
                        coarsePlaceName: coarsePlace
                    )
                },
                accessibilityIDPrefix: "library.memory.other.\(memory.id)"
            )
            if MacCoupleRitualPolicy.isEnabled, !memory.isOwn {
                MacPartnerMemoryStampsView(memoryID: memory.id)
            }
            MemoryComments(
                memory: memory,
                isLarge: true,
                autoFocusReply: autoReplyMemoryID == memory.id,
                onConsumeAutoFocusReply: autoReplyMemoryID == memory.id ? onConsumeAutoFocusReply : nil,
                coarsePlaceName: coarsePlace,
                personNames: personNames
            )
                .padding(.leading, 12)
        }
    }

    @ViewBuilder
    private func ownEditorSection(
        targetItem: MediaItem,
        own: Memory?,
        others: [Memory],
        showsNames: Bool,
        isAnsweringBlindBox: Bool,
        autoReplyMemoryID: String?
    ) -> some View {
        let ritualsEnabled = MacCoupleRitualPolicy.isEnabled
        VStack(alignment: .leading, spacing: 2) {
            if ritualsEnabled {
                MacOwnMemoryBylineRow(
                    own: own,
                    showsNames: showsNames,
                    ownName: AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName),
                    partnerName: AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
                )
            } else if let own {
                MemoryByline(
                    memory: own,
                    showsName: showsNames,
                    name: AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName)
                )
            } else if showsNames {
                Text(AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName))
                    .font(.caption)
                    .foregroundStyle(LibraryPalette.accent)
                    .lineLimit(1)
            }
            MemoryEditor(
                item: targetItem,
                state: state,
                isLarge: true,
                deferAutosaveUntilCommit: isAnsweringBlindBox,
                customPrompt: isAnsweringBlindBox
                    ? String(localized: "Write your memory, then open together…", table: "MainWindow")
                    : nil,
                commitTrigger: blindBoxCommitTrigger
            )
            .modifier(MacOwnMemoryVoiceModifier(targetMediaID: targetItem.id, mediaIDs: [primary.id] + counterparts.map(\.id), onInteractionChanged: onVoiceInteractionChanged))
            if ritualsEnabled {
                MacRevealTogetherControls(
                    item: targetItem,
                    ownMemory: own,
                    others: others,
                    draftText: state.draft(for: targetItem),
                    onSaveAndOpenTogether: { blindBoxCommitTrigger &+= 1 }
                )
            }
            AINotOrganizedLine(item: targetItem)
            if let own {
                MemoryComments(
                    memory: own,
                    isLarge: true,
                    autoFocusReply: autoReplyMemoryID == own.id,
                    onConsumeAutoFocusReply: autoReplyMemoryID == own.id ? onConsumeAutoFocusReply : nil,
                    coarsePlaceName: primary.effectivePlaceName,
                    personNames: personNames
                )
                    .padding(.leading, 12)
            }
        }
    }
}

/// A field that reads as plain text until it is clicked: a faint rule
/// appears under it on focus, like the note line.
private struct InlineFieldUnderline: ViewModifier {
    let isFocused: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .padding(.vertical, 3)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(isFocused ? LibraryPalette.muted.opacity(0.7) : LibraryPalette.rule.opacity(0.5))
                    .frame(height: isFocused ? 1.5 : 1)
                    .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isFocused)
            }
    }
}

/// A menu that reads as the value it sets, lined up with the text around it,
/// with a small chevron to say it opens.
private struct InlineMenuLabel: View {
    let text: String
    let isPlaceholder: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(text)
                .foregroundStyle(isPlaceholder ? LibraryPalette.muted : LibraryPalette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(LibraryPalette.muted)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

private struct LocationMenuEllipsis: View {
    @State private var isHovering = false

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.caption)
            .foregroundStyle(isHovering ? Paper.ink : LibraryPalette.muted)
            .frame(minWidth: 24, minHeight: 22)
            .background(isHovering ? Paper.wellHover : Color.clear, in: Capsule())
            .contentShape(Capsule())
            .onHover { isHovering = $0 }
    }
}

private extension View {
    func inlineMenuStyle() -> some View {
        menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
    }
}

/// Caches fetched and sorted chapter and named-person lists for `PhotoInfoPanel`
/// across viewer opens and photo paging, invalidated whenever `Trip` or `Person`
/// revisions move on `LibraryStore` or while unsaved edits exist.
@MainActor
private enum PhotoInfoPanelCache {
    private struct TripsFetchKey: Equatable {
        let storeSerial: Int
        let chapterSourcesRevision: Int
    }

    private struct PeopleFetchKey: Equatable {
        let storeSerial: Int
        let writtenTextRevision: Int
        let photoFaceRevision: Int
    }

    private struct TripsKey: Equatable {
        let storeSerial: Int
        let chapterSourcesRevision: Int
        let count: Int
        let firstID: PersistentIdentifier?
        let lastID: PersistentIdentifier?
    }

    private struct PeopleKey: Equatable {
        let storeSerial: Int
        let writtenTextRevision: Int
        let count: Int
        let firstID: PersistentIdentifier?
        let lastID: PersistentIdentifier?
    }

    private static var fetchedTripsCache: (key: TripsFetchKey, trips: [Trip])?
    private static var fetchedPeopleCache: (key: PeopleFetchKey, people: [Person])?
    private static var tripsCache: (key: TripsKey, trips: [Trip])?
    private static var peopleCache: (key: PeopleKey, people: [Person])?

    static func invalidate() {
        fetchedTripsCache = nil
        fetchedPeopleCache = nil
        tripsCache = nil
        peopleCache = nil
    }

    static func cachedTrips(for store: LibraryStore) -> [Trip]? {
        guard !store.hasUnsavedEdits else { return nil }
        let key = TripsFetchKey(storeSerial: store.serial, chapterSourcesRevision: store.chapterSourcesRevision)
        guard let cached = fetchedTripsCache, cached.key == key else { return nil }
        return cached.trips
    }

    static func cachedPeople(for store: LibraryStore) -> [Person]? {
        guard !store.hasUnsavedEdits else { return nil }
        let key = PeopleFetchKey(
            storeSerial: store.serial,
            writtenTextRevision: store.writtenTextRevision,
            photoFaceRevision: store.photoFaceRevision
        )
        guard let cached = fetchedPeopleCache, cached.key == key else { return nil }
        return cached.people
    }

    static func loadTrips(in context: ModelContext, store: LibraryStore) -> [Trip] {
        if let cached = cachedTrips(for: store) { return cached }
        let fetched: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        if !store.hasUnsavedEdits {
            let key = TripsFetchKey(storeSerial: store.serial, chapterSourcesRevision: store.chapterSourcesRevision)
            fetchedTripsCache = (key, fetched)
        }
        return fetched
    }

    static func loadPeople(in context: ModelContext, store: LibraryStore) -> [Person] {
        if let cached = cachedPeople(for: store) { return cached }
        let fetched: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        if !store.hasUnsavedEdits {
            let key = PeopleFetchKey(
                storeSerial: store.serial,
                writtenTextRevision: store.writtenTextRevision,
                photoFaceRevision: store.photoFaceRevision
            )
            fetchedPeopleCache = (key, fetched)
        }
        return fetched
    }

    static func namedTrips(from trips: [Trip], store: LibraryStore) -> [Trip] {
        let key = TripsKey(
            storeSerial: store.serial,
            chapterSourcesRevision: store.chapterSourcesRevision,
            count: trips.count,
            firstID: trips.first?.persistentModelID,
            lastID: trips.last?.persistentModelID
        )
        if !store.hasUnsavedEdits, let cached = tripsCache, cached.key == key {
            return cached.trips
        }
        let sorted: [Trip] = trips
            .filter { !$0.effectiveName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.startDate ?? .distantPast, $0.id) > ($1.startDate ?? .distantPast, $1.id) }
        if !store.hasUnsavedEdits {
            tripsCache = (key, sorted)
        }
        return sorted
    }

    static func namedPeople(from people: [Person], store: LibraryStore) -> [Person] {
        let key = PeopleKey(
            storeSerial: store.serial,
            writtenTextRevision: store.writtenTextRevision,
            count: people.count,
            firstID: people.first?.persistentModelID,
            lastID: people.last?.persistentModelID
        )
        if !store.hasUnsavedEdits, let cached = peopleCache, cached.key == key {
            return cached.people
        }
        let sorted: [Person] = people
            .filter { !$0.hidden && $0.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
            .sorted { ($0.name ?? "").localizedStandardCompare($1.name ?? "") == .orderedAscending }
        if !store.hasUnsavedEdits {
            peopleCache = (key, sorted)
        }
        return sorted
    }
}
