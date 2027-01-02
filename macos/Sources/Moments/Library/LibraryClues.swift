import MomentsCore
import SwiftData
import SwiftUI

// People and places are not pages. They show on the photos and the chapters,
// and each one is a way in: a face opens that person's photos, a place name
// the photos taken there, a small map the large map of the photos it stands
// for. This file holds those shared pieces.

// MARK: - People

/// One person, or one unnamed group of faces, in the Library's row of faces.
struct PeopleStripEntry: Identifiable {
    /// "person.<id>" or "cluster.<id>".
    let id: String
    let personID: String?
    let clusterID: String?
    /// `nil` for a group nobody has named yet.
    let name: String?
    let cover: FaceObservation?
    let mediaIDs: Set<String>
    /// What the person is to whoever uses this Mac, when they said.
    var relation: PersonRelation? = nil

    var photoCount: Int { mediaIDs.count }
}

@MainActor
enum PeopleStrip {
    /// An unnamed group shows once it is in this many photos.
    static let minimumUnnamedPhotos = 5

    /// Everyone: named people first ("me", then the sweetheart, then most
    /// photos first); then every unnamed group big enough to ask about,
    /// largest first. There is no cap, so the
    /// row never hides people; it scrolls instead (`LibraryPeopleStrip`).
    /// Faces in screenshots and in Recently Deleted photos do not count.
    /// Pages use `row(store:people:)`, which builds the same off the main
    /// thread; this form takes the faces and photos directly.
    static func entries(
        faces: [FaceObservation],
        people: [Person],
        itemsByID: [String: MediaItem],
        decisions: any DecisionStore = LibraryDecisions.shared
    ) -> [PeopleStripEntry] {
        let index: PeopleFaceIndex = Self.index(faces: faces, itemsByID: itemsByID)
        let found: [PeopleFaceEntry] = index.row(
            names: Self.names(people),
            keyFaces: Self.keyFaces(decisions),
            minimumGroupFaces: PeopleStoreActions.minimumCardFaces,
            minimumUnnamedPhotos: minimumUnnamedPhotos
        )
        let byID: [String: FaceObservation] = Self.facesByID(faces)
        let shown: [PeopleStripEntry] = found.map { (entry: PeopleFaceEntry) -> PeopleStripEntry in Self.entry(entry) { byID[$0] } }
        return Self.withRelations(shown, decisions: decisions)
    }

    /// The named people in a set of photos, most photos first, for the small
    /// faces on a chapter.
    static func people(
        in mediaIDs: Set<String>,
        faces: [FaceObservation],
        people: [Person],
        limit: Int,
        decisions: any DecisionStore = LibraryDecisions.shared
    ) -> [PeopleStripEntry] {
        var names: [String: String] = [:]
        for person in people where !person.hidden {
            let name: String = person.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { names[person.id] = name }
        }
        var byPerson: [String: [FaceObservation]] = [:]
        // All of a person's faces: the face that stands for them is the same everywhere.
        var everywhere: [String: [FaceObservation]] = [:]
        for face in faces {
            guard let personID = face.personID, names[personID] != nil else { continue }
            everywhere[personID, default: []].append(face)
            guard mediaIDs.contains(face.mediaID) else { continue }
            byPerson[personID, default: []].append(face)
        }
        var result: [PeopleStripEntry] = []
        for (personID, group) in byPerson {
            let ids: Set<String> = Set(group.map { (face: FaceObservation) -> String in face.mediaID })
            result.append(PeopleStripEntry(
                id: "person." + personID,
                personID: personID,
                clusterID: nil,
                name: names[personID],
                cover: PeopleFacePicker.cover(everywhere[personID] ?? group, keyFaceID: PeopleStoreActions.keyFaceID(for: personID, defaults: decisions)),
                mediaIDs: ids
            ))
        }
        result.sort { (left: PeopleStripEntry, right: PeopleStripEntry) -> Bool in
            if left.photoCount != right.photoCount { return left.photoCount > right.photoCount }
            return left.id < right.id
        }
        return Array(result.prefix(limit))
    }
}

extension PeopleStrip {
    /// Who was there, for each set of photos (a chapter's, by its id): the
    /// named people first, then the unnamed groups the row of faces asks
    /// about, most photos in the set first, at most `limit` each. Faces in
    /// screenshots, in photos that are gone, of hidden people, of people
    /// without a name and of groups too small to ask about do not count.
    /// Pages use `companions(in:store:people:limit:)`, which builds the same
    /// off the main thread; this form takes the faces and photos directly.
    static func companions(
        in sets: [String: Set<String>],
        faces: [FaceObservation],
        people: [Person],
        itemsByID: [String: MediaItem],
        limit: Int,
        decisions: any DecisionStore = LibraryDecisions.shared
    ) -> [String: [PeopleStripEntry]] {
        guard !sets.isEmpty, limit > 0 else { return [:] }
        let index: PeopleFaceIndex = Self.index(faces: faces, itemsByID: itemsByID)
        let found: [String: [PeopleFaceEntry]] = index.companions(
            in: sets,
            names: Self.names(people),
            keyFaces: Self.keyFaces(decisions),
            limit: limit,
            minimumGroupFaces: PeopleStoreActions.minimumCardFaces,
            minimumUnnamedPhotos: minimumUnnamedPhotos
        )
        let byID: [String: FaceObservation] = Self.facesByID(faces)
        return found.mapValues { (entries: [PeopleFaceEntry]) -> [PeopleStripEntry] in
            entries.map { (entry: PeopleFaceEntry) -> PeopleStripEntry in Self.entry(entry) { byID[$0] } }
        }
    }

    /// The row of faces, built off the main thread from the store's people
    /// index (see `entries`).
    static func row(store: LibraryStore, people: [Person], decisions: any DecisionStore = LibraryDecisions.shared) async -> [PeopleStripEntry] {
        let index: PeopleFaceIndex = await store.peopleIndex()
        let names: [String: String] = Self.names(people)
        let keyFaces: [String: String] = Self.keyFaces(decisions)
        let minimumGroupFaces: Int = PeopleStoreActions.minimumCardFaces
        let minimumPhotos: Int = minimumUnnamedPhotos
        let found: [PeopleFaceEntry] = await Task.detached(priority: .userInitiated) { () -> [PeopleFaceEntry] in
            index.row(names: names, keyFaces: keyFaces, minimumGroupFaces: minimumGroupFaces, minimumUnnamedPhotos: minimumPhotos)
        }.value
        let shown: [PeopleStripEntry] = found.map { (entry: PeopleFaceEntry) -> PeopleStripEntry in Self.entry(entry) { store.face(id: $0) } }
        return Self.withRelations(shown, decisions: decisions)
    }

    /// Who was there in each set, built off the main thread from the store's
    /// people index (see `companions(in:faces:people:itemsByID:limit:)`).
    static func companions(
        in sets: [String: Set<String>],
        store: LibraryStore,
        people: [Person],
        limit: Int,
        decisions: any DecisionStore = LibraryDecisions.shared
    ) async -> [String: [PeopleStripEntry]] {
        guard !sets.isEmpty, limit > 0 else { return [:] }
        let index: PeopleFaceIndex = await store.peopleIndex()
        let names: [String: String] = Self.names(people)
        let keyFaces: [String: String] = Self.keyFaces(decisions)
        let minimumGroupFaces: Int = PeopleStoreActions.minimumCardFaces
        let minimumPhotos: Int = minimumUnnamedPhotos
        let found: [String: [PeopleFaceEntry]] = await Task.detached(priority: .userInitiated) { () -> [String: [PeopleFaceEntry]] in
            index.companions(in: sets, names: names, keyFaces: keyFaces, limit: limit, minimumGroupFaces: minimumGroupFaces, minimumUnnamedPhotos: minimumPhotos)
        }.value
        return found.mapValues { (entries: [PeopleFaceEntry]) -> [PeopleStripEntry] in
            entries.map { (entry: PeopleFaceEntry) -> PeopleStripEntry in Self.entry(entry) { store.face(id: $0) } }
        }
    }

    /// The shown people with a name, by id: not hidden, name not blank.
    static func names(_ people: [Person]) -> [String: String] {
        var names: [String: String] = [:]
        for person in people where !person.hidden {
            let name: String = person.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { names[person.id] = name }
        }
        return names
    }

    /// Every picked key face, by person id or `PeopleStoreActions.groupKey`.
    static func keyFaces(_ decisions: any DecisionStore = LibraryDecisions.shared) -> [String: String] {
        (decisions.dictionary(forKey: PeopleStoreActions.keyFacesKey) as? [String: String]) ?? [:]
    }

    /// An index over `faces`, counting the photos in `itemsByID` that are
    /// not screenshots. Keeps the order of `faces`.
    private static func index(faces: [FaceObservation], itemsByID: [String: MediaItem]) -> PeopleFaceIndex {
        var facts: [FaceFacts] = []
        facts.reserveCapacity(faces.count)
        var shown = Set<String>()
        var checked = Set<String>()
        for face in faces {
            let mediaID: String = face.mediaID
            if checked.insert(mediaID).inserted, let item = itemsByID[mediaID], !item.isScreenshot {
                shown.insert(mediaID)
            }
            facts.append(FaceFacts(
                id: face.id,
                mediaID: mediaID,
                personID: face.personID,
                clusterID: face.clusterID,
                confirmed: face.confirmed,
                assignmentSource: face.assignmentSource,
                quality: face.quality
            ))
        }
        return PeopleFaceIndex(faces: facts, shownPhotoIDs: shown)
    }

    /// Each person's relation on their entry, and "me" first, then the
    /// sweetheart, then everyone in the index's order (most photos first,
    /// then unnamed groups).
    private static func withRelations(_ entries: [PeopleStripEntry], decisions: any DecisionStore) -> [PeopleStripEntry] {
        let relations: PersonRelations = PeopleRelationStore.relations(decisions)
        guard !relations.values.isEmpty else { return entries }
        var me: [PeopleStripEntry] = []
        var sweetheart: [PeopleStripEntry] = []
        var rest: [PeopleStripEntry] = []
        for var entry in entries {
            guard let personID = entry.personID else {
                rest.append(entry)
                continue
            }
            entry.relation = relations.relation(of: personID)
            switch relations.rank(of: personID) {
            case 0: me.append(entry)
            case 1: sweetheart.append(entry)
            default: rest.append(entry)
            }
        }
        return me + sweetheart + rest
    }

    private static func facesByID(_ faces: [FaceObservation]) -> [String: FaceObservation] {
        var byID: [String: FaceObservation] = [:]
        for face in faces where byID[face.id] == nil { byID[face.id] = face }
        return byID
    }

    private static func entry(_ entry: PeopleFaceEntry, face: (String) -> FaceObservation?) -> PeopleStripEntry {
        PeopleStripEntry(
            id: entry.id,
            personID: entry.personID,
            clusterID: entry.clusterID,
            name: entry.name,
            cover: entry.coverFaceID.flatMap(face),
            mediaIDs: entry.mediaIDs
        )
    }
}

@MainActor
enum PersonClue {
    /// The Library, showing every photo of this person or unnamed group.
    static func showPhotos(of entry: PeopleStripEntry, store: LibraryStore, selection: SelectionModel) {
        if let personID = entry.personID {
            showPhotos(ofPerson: personID, name: entry.name, store: store, selection: selection)
        } else if let clusterID = entry.clusterID {
            let ids: Set<String> = store.shownPhotoIDs { (face: FaceFacts) -> Bool in
                face.personID == nil && face.clusterID == clusterID
            }
            selection.showInLibrary(ids, title: String(localized: "Who is this?"), clusterID: clusterID)
        }
    }

    /// The Library, showing only this person's photos. `replacing` when
    /// they are already showing under another name (see `showInLibrary`).
    static func showPhotos(ofPerson personID: String, name: String?, store: LibraryStore, selection: SelectionModel, replacing: Bool = false) {
        var ids = Set<String>()
        if let index = store.currentPeopleIndex {
            ids = index.photoIDs(personID: personID)
        } else {
            ids = store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == personID }
        }
        selection.showInLibrary(ids, title: name ?? String(localized: "Who is this?"), personID: personID, replacing: replacing)
    }
}

/// Naming a group of faces nobody has named yet, from wherever it asks
/// "Who is this?": the Library's heading over its photos, or a chapter's
/// row of faces.
@MainActor
enum GroupNaming {
    /// The faces a name goes to: every face still in the group outside
    /// screenshots, the same ones the row of faces counts.
    static func faces(ofGroup clusterID: String, store: LibraryStore) -> [FaceObservation] {
        store.faces(where: { (face: FaceFacts) -> Bool in face.personID == nil && face.clusterID == clusterID }, inShownPhotos: true)
    }

    /// Names the group (see `PeopleStoreActions.name`) and saves. The face
    /// picked while the group had no name stays its face, unless it joined
    /// someone who already has one, so the person looks the same everywhere.
    /// Returns the person the faces now belong to.
    @discardableResult
    static func name(
        clusterID: String,
        faces: [FaceObservation],
        as value: String,
        mergingInto target: Person?,
        keepSeparate: Bool,
        people: [Person],
        store: LibraryStore,
        context: ModelContext
    ) -> String? {
        let shownID: String? = PeopleStoreActions.name(
            faces: faces,
            as: value,
            mergingInto: target,
            keepSeparate: keepSeparate,
            people: people,
            // Naming makes a new person, so the merge that may follow moves
            // only `faces`: no other face is that person or was said not to be.
            observations: [],
            context: context
        )
        context.saveOrReport()
        // A new person named "我" or "妈妈" is that, unless they joined
        // someone who already has a name and maybe a relation.
        if target == nil, let shownID { store.noteNamed(personID: shownID, name: value) }
        if let shownID {
            let groupKey: String = PeopleStoreActions.groupKey(clusterID)
            if let picked = PeopleStoreActions.keyFaceID(for: groupKey) {
                if PeopleStoreActions.keyFaceID(for: shownID) == nil {
                    store.setKeyFace(picked, for: shownID)
                }
                PeopleStoreActions.setKeyFace(nil, for: groupKey)
            }
        }
        return shownID
    }
}

/// A round face, or a plain disc while a group has no usable crop.
struct PersonFace: View {
    let face: FaceObservation?
    let size: CGFloat

    var body: some View {
        if let face {
            FaceCropView(face: face, size: size, usePersonAvatar: true)
        } else {
            Circle()
                .fill(Paper.well)
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.45)) // design-allow: font-size 占位图标随头像大小缩放
                        .foregroundStyle(Paper.muted)
                }
        }
    }
}

/// Works out the library's people once per change to faces or names, for
/// the row of faces and the small faces on section titles. It draws nothing.
struct LibraryPeopleIndexer: View {
    let state: LibraryViewState
    @Environment(LibraryStore.self) private var store
    @Query(sort: \Person.name) private var people: [Person]

    private var key: Int {
        var hasher = Hasher()
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.refreshCount)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(store.relationRevision)
        for person in people {
            hasher.combine(person.id)
            hasher.combine(person.name)
            hasher.combine(person.hidden)
        }
        return hasher.finalize()
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: key) {
                // Grouped off the main thread; only the few faces that stand
                // for someone are looked up here.
                let entries: [PeopleStripEntry] = await PeopleStrip.row(store: store, people: people)
                guard !Task.isCancelled else { return }
                state.peopleEntries = entries
            }
    }
}

/// The people of the library as a row of faces over the photos. A click shows
/// that person's photos right here in the Library; a group nobody has named
/// yet shows as "?" and asks who it is.
///
/// Everyone is in the row, however many: it stays one line and scrolls
/// sideways. When more faces are off to a side, that edge fades out and a
/// round arrow button pages along, so it never looks like these are all the
/// people (a mouse wheel does not scroll a row sideways).
struct LibraryPeopleStrip: View {
    let entries: [PeopleStripEntry]
    @Environment(SelectionModel.self) private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Measured geometry lives outside SwiftUI `@State` so scrollbar-width
    /// passes inside the outer `ScrollView` never write `@State` synchronously
    /// during `NSDisplayCycle` (which can loop `updateConstraints` and crash
    /// AppKit on macOS). Edge flags coalesce onto the next runloop turn after
    /// layout settles.
    @State private var metrics = StripMetrics()
    @State private var hasEarlier = false
    @State private var hasLater = false

    private final class StripMetrics {
        /// The row's own frame in the strip's visible area: `minX` is 0 at the
        /// start and negative once scrolled.
        var rowFrame: CGRect = .zero
        var visibleWidth: CGFloat = 0
        var syncScheduled = false
    }

    private static let space = "library.people.viewport"
    /// The row itself, padding included: paging back to the first face
    /// scrolls here, so the row comes all the way back to its start.
    private static let startID = "library.people.start"
    private static let itemWidth: CGFloat = 64
    private static let spacing: CGFloat = 16
    private static let faceSize: CGFloat = 48
    private static let fadeWidth: CGFloat = 36

    private var step: CGFloat { Self.itemWidth + Self.spacing }
    /// The first unnamed group after the named people, which a hairline
    /// sets apart; `nil` when the row is all one kind.
    private var firstUnnamedID: String? {
        guard let index = entries.firstIndex(where: { (entry: PeopleStripEntry) -> Bool in entry.personID == nil }), index > 0 else { return nil }
        return entries[index].id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PeopleMergeSuggestionBar()
            if !entries.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: Self.spacing) {
                            ForEach(entries) { (entry: PeopleStripEntry) in
                                if entry.id == firstUnnamedID {
                                    // A hairline between the people with a name
                                    // and the groups that still ask for one.
                                    Rectangle()
                                        .fill(Paper.rule)
                                        .frame(width: 1, height: Self.faceSize - 12)
                                        .padding(.top, 6)
                                        .accessibilityHidden(true)
                                }
                                Button { open(entry) } label: { label(entry) }
                                    .buttonStyle(.plain)
                                    .help(Self.tooltip(entry))
                                    .accessibilityLabel(entry.name ?? String(localized: "Who is this?"))
                                    .accessibilityIdentifier("library.person." + (entry.name ?? "unnamed"))
                                    .id(entry.id)
                            }
                        }
                        .padding(.vertical, 2)
                        .padding(.horizontal, 2)
                        .id(Self.startID)
                        .onGeometryChange(for: CGRect.self, of: { (geometry: GeometryProxy) -> CGRect in geometry.frame(in: .named(Self.space)) }) { (frame: CGRect) in
                            metrics.rowFrame = frame
                            scheduleEdgeSync()
                        }
                    }
                    .scrollIndicators(.never)
                    .coordinateSpace(.named(Self.space))
                    .onGeometryChange(for: CGFloat.self, of: { (geometry: GeometryProxy) -> CGFloat in geometry.size.width }) { (width: CGFloat) in
                        metrics.visibleWidth = width
                        scheduleEdgeSync()
                    }
                    .mask { edgeFade }
                    .overlay(alignment: .topLeading) {
                        if hasEarlier {
                            pageButton(forward: false) { page(forward: false, proxy: proxy) }
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if hasLater {
                            pageButton(forward: true) { page(forward: true, proxy: proxy) }
                        }
                    }
                    .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: hasEarlier)
                    .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: hasLater)
                }
                .padding(.bottom, 20)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("library.people")
            }
        }
    }

    /// Opaque in the middle; each edge fades out while more faces are past it.
    private var edgeFade: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [Color.black.opacity(hasEarlier ? 0 : 1), Color.black], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.fadeWidth)
            Color.black
            LinearGradient(colors: [Color.black, Color.black.opacity(hasLater ? 0 : 1)], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.fadeWidth)
        }
    }

    private func pageButton(forward: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Paper.ink)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Paper.raised))
                .shadow(color: Paper.shadow.opacity(0.18), radius: 3, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // Level with the middle of the faces.
        .padding(.top, 2 + (Self.faceSize - 28) / 2)
        .help(forward ? String(localized: "More people") : String(localized: "Earlier people"))
        .accessibilityLabel(forward ? String(localized: "More people") : String(localized: "Earlier people"))
        .accessibilityIdentifier(forward ? "library.people.more" : "library.people.earlier")
        .transition(.opacity)
    }

    /// Updates the edge-fade and paging-arrow flags after the current layout
    /// pass finishes, so two alternating widths in one display cycle never
    /// schedule another `updateConstraints` pass.
    private func scheduleEdgeSync() {
        guard !metrics.syncScheduled else { return }
        metrics.syncScheduled = true
        DispatchQueue.main.async {
            metrics.syncScheduled = false
            guard metrics.visibleWidth > 0 else { return }
            let earlier: Bool = metrics.rowFrame.minX < -1
            let later: Bool = metrics.rowFrame.maxX > metrics.visibleWidth + 1
            if hasEarlier != earlier { hasEarlier = earlier }
            if hasLater != later { hasLater = later }
        }
    }

    /// Moves the row by about one width of faces, keeping one face of the
    /// last view in sight so the eye can follow.
    private func page(forward: Bool, proxy: ScrollViewProxy) {
        let perPage: Int = max(1, Int((metrics.visibleWidth / step).rounded(.down)) - 1)
        let first: Int = max(0, Int((-metrics.rowFrame.minX / step).rounded()))
        let target: Int = forward
            ? min(entries.count - 1, first + perPage)
            : max(0, first - perPage)
        guard entries.indices.contains(target) else { return }
        let id: String = target == 0 ? Self.startID : entries[target].id
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            proxy.scrollTo(id, anchor: .leading)
        }
    }

    private func label(_ entry: PeopleStripEntry) -> some View {
        VStack(spacing: 4) {
            PersonFace(face: entry.cover, size: Self.faceSize)
            Text(verbatim: entry.name ?? "?")
                .font(.caption)
                .foregroundStyle(entry.name == nil ? LibraryPalette.muted : LibraryPalette.ink)
                .lineLimit(1)
            Text(verbatim: "\(entry.photoCount)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(LibraryPalette.muted)
        }
        .frame(width: Self.itemWidth)
        .contentShape(Rectangle())
    }

    /// A person with a relation reads "小王 · Friend"; anyone else says what
    /// a click does.
    static func tooltip(_ entry: PeopleStripEntry) -> String {
        guard let name = entry.name else { return String(localized: "Who is this?") }
        guard let relation = entry.relation else { return String(localized: "Show photos of \(name)") }
        return name + " · " + PeopleRelationStore.label(relation)
    }

    private func open(_ entry: PeopleStripEntry) {
        selection.showInLibrary(
            entry.mediaIDs,
            title: entry.name ?? String(localized: "Who is this?"),
            personID: entry.personID,
            clusterID: entry.clusterID
        )
    }
}

/// One live "same person?" merge suggestion resolved for display above the
/// Library's people strip.
struct PeopleMergeSuggestion: Identifiable {
    let pairKey: String
    let primary: Side
    let secondary: Side

    var id: String { pairKey }

    struct Side {
        let plannerSide: PeoplePlannerSide
        let name: String?
        let cover: FaceObservation?
        let photoCount: Int
    }

    var prompt: String {
        if let name = primary.name, !name.isEmpty {
            return String(localized: "people.merge.sameAs", defaultValue: "Same person as \(name)?")
        }
        return String(localized: "Are these the same person?", defaultValue: "Are these the same person?")
    }

    var undoMessage: String {
        if let name = primary.name, !name.isEmpty {
            return String(localized: "Merged into “\(name)”")
        }
        return String(localized: "Merged people", defaultValue: "Merged people")
    }

    @MainActor
    static func load(
        store: LibraryStore,
        people: [Person],
        defaults: any DecisionStore = LibraryDecisions.shared,
        excluding skippedKeys: Set<String> = []
    ) async -> [PeopleMergeSuggestion] {
        let index: PeopleFaceIndex = await store.peopleIndex()
        let liveKeys: [String] = PeopleStoreActions.liveQuestions(in: index, people: people, defaults: defaults)
            .filter { !skippedKeys.contains($0) }
        guard !liveKeys.isEmpty else { return [] }

        let names: [String: String] = PeopleStrip.names(people)
        let keyFaces: [String: String] = PeopleStrip.keyFaces(defaults)

        func makeSide(_ side: PeoplePlannerSide) -> Side {
            switch side {
            case .person(let personID):
                let coverID = index.coverFaceID(personID: personID, keyFaceID: keyFaces[personID])
                return Side(
                    plannerSide: side,
                    name: names[personID],
                    cover: coverID.flatMap { store.face(id: $0) },
                    photoCount: index.photoIDs(personID: personID).count
                )
            case .cluster(let clusterID):
                let groupKey = PeopleStoreActions.groupKey(clusterID)
                let coverID = index.coverFaceID(clusterID: clusterID, keyFaceID: keyFaces[groupKey])
                return Side(
                    plannerSide: side,
                    name: nil,
                    cover: coverID.flatMap { store.face(id: $0) },
                    photoCount: index.photoIDs(clusterID: clusterID).count
                )
            }
        }

        return liveKeys.compactMap { pairKey -> PeopleMergeSuggestion? in
            guard let (first, second) = PeopleStoreActions.sides(of: pairKey) else { return nil }
            let ordered: (PeoplePlannerSide, PeoplePlannerSide)
            switch (first, second) {
            case (.cluster, .person):
                ordered = (second, first)
            default:
                ordered = (first, second)
            }
            return PeopleMergeSuggestion(
                pairKey: pairKey,
                primary: makeSide(ordered.0),
                secondary: makeSide(ordered.1)
            )
        }
    }

    /// Merges the pair with a lossless ``PeopleStoreActions.MergePeopleSnapshot``
    /// and registers an 8-second hover-pausing floating Undo pill + `⌘Z` entry.
    @MainActor
    @discardableResult
    static func performMerge(
        _ suggestion: PeopleMergeSuggestion,
        store: LibraryStore,
        selection: SelectionModel,
        context: ModelContext,
        defaults: any DecisionStore = LibraryDecisions.shared,
        undoManager: UndoManager? = nil,
        onRestore: (@MainActor () -> Void)? = nil
    ) -> PeopleStoreActions.MergePeopleSnapshot? {
        guard let (first, second) = PeopleStoreActions.sides(of: suggestion.pairKey) else { return nil }
        let clusterIDs: Set<String> = Set([first, second].compactMap { side in
            if case .cluster(let id) = side { return id }
            return nil
        })
        let observations: [FaceObservation] = store.faces { (face: FaceFacts) -> Bool in
            guard face.personID == nil, let clusterID = face.clusterID else { return false }
            return clusterIDs.contains(clusterID)
        }
        let snapshot = PeopleStoreActions.answerSameWithUndoSnapshot(
            suggestion.pairKey,
            observations: observations,
            context: context,
            defaults: defaults
        )
        store.relationsChanged()
        if let snapshot {
            selection.recordCorrection(
                CorrectionUndo(
                    message: suggestion.undoMessage,
                    actionName: String(localized: "Merge"),
                    lifetime: CorrectionUndoBar.peopleMergeLifetime,
                    restore: { restoreContext in
                        PeopleStoreActions.restore(
                            snapshot,
                            context: restoreContext,
                            defaults: defaults,
                            avatars: PersonAvatarFiles.standard
                        )
                        store.relationsChanged()
                        onRestore?()
                    }
                ),
                context: context,
                undoManager: undoManager
            )
        }
        return snapshot
    }
}

/// Calm single-line warm-paper merge suggestion bar above the people strip.
/// Occupies zero space when there are no live "same person?" questions.
struct PeopleMergeSuggestionBar: View {
    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \Person.name) private var people: [Person]
    @State private var suggestions: [PeopleMergeSuggestion] = []
    @State private var skippedInSession: Set<String> = []
    @State private var decisionRevision = 0

    private var reloadKey: Int {
        var hasher = Hasher()
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.refreshCount)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(decisionRevision)
        hasher.combine(skippedInSession.count)
        for person in people {
            hasher.combine(person.id)
            hasher.combine(person.name)
            hasher.combine(person.hidden)
        }
        return hasher.finalize()
    }

    var body: some View {
        Group {
            if let current = suggestions.first {
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: -6) {
                        PersonFace(face: current.primary.cover, size: 30)
                            .overlay { Circle().stroke(Paper.raised, lineWidth: 1.5) }
                        PersonFace(face: current.secondary.cover, size: 30)
                            .overlay { Circle().stroke(Paper.raised, lineWidth: 1.5) }
                    }
                    .accessibilityHidden(true)

                    Text(current.prompt)
                        .font(.callout)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        Button(String(localized: "Yes, Merge", defaultValue: "Yes, Merge")) {
                            merge(current)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("library.people.merge.yes")

                        Button(String(localized: "Not Same", defaultValue: "Not Same")) {
                            decline(current)
                        }
                        .controlSize(.small)
                        .accessibilityIdentifier("library.people.merge.no")

                        Button(String(localized: "Skip", defaultValue: "Skip")) {
                            skip(current)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Paper.muted)
                        .controlSize(.small)
                        .accessibilityIdentifier("library.people.merge.skip")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
                        .fill(Paper.raised)
                        .shadow(color: Paper.shadow.opacity(0.06), radius: 4, y: 1)
                )
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("library.people.merge.bar")
            }
        }
        .task(id: reloadKey) {
            let loaded = await PeopleMergeSuggestion.load(
                store: store,
                people: people,
                excluding: skippedInSession
            )
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                suggestions = loaded
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            guard let key = note.object as? String,
                  key == PeopleStoreActions.questionsKey || key == PeopleStoreActions.declinedPairsKey else { return }
            decisionRevision &+= 1
        }
    }

    private func merge(_ suggestion: PeopleMergeSuggestion) {
        let pairKey = suggestion.pairKey
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            suggestions.removeAll { $0.pairKey == pairKey }
        }
        PeopleMergeSuggestion.performMerge(
            suggestion,
            store: store,
            selection: selection,
            context: modelContext,
            onRestore: {
                skippedInSession.remove(pairKey)
                decisionRevision &+= 1
            }
        )
        decisionRevision &+= 1
    }

    private func decline(_ suggestion: PeopleMergeSuggestion) {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            suggestions.removeAll { $0.pairKey == suggestion.pairKey }
        }
        PeopleStoreActions.answerDifferent(suggestion.pairKey)
        decisionRevision &+= 1
    }

    private func skip(_ suggestion: PeopleMergeSuggestion) {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            suggestions.removeAll { $0.pairKey == suggestion.pairKey }
        }
        skippedInSession.insert(suggestion.pairKey)
        PeopleStoreActions.skip(suggestion.pairKey)
        decisionRevision &+= 1
    }
}

/// The row over the photos while the Library shows only some of them: whose
/// or where they are, how many, a small map of them, and the way back to
/// every photo. A person's or a place's name is typed right here. A name
/// another place already has joins the two places; a name another person
/// already has asks first, since two people can share a name.
struct LibraryScopeHeading: View {
    let scope: LibraryScope
    let photoCount: Int
    @Environment(SelectionModel.self) private var selection
    @Environment(LibraryStore.self) private var store
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Person.name) private var people: [Person]
    @State private var nameText = ""
    @State private var stops: [TripRouteStop] = []
    @State private var pendingMerge: PendingMerge?
    @State private var isPickingKeyFace = false
    /// A relation picked for a group before it has a name; it goes to the
    /// person the name makes.
    @State private var pendingRelation: PersonRelation?
    /// The store's people index, once built for the faces as they are now.
    @State private var loadedIndex: PeopleFaceIndex?
    @FocusState private var isNaming: Bool

    /// A typed name that another person already has, waiting for the answer
    /// to "merge or keep separate?".
    private struct PendingMerge: Equatable {
        let name: String
        let targetID: String
        let targetName: String
    }

    private var isPerson: Bool { scope.personID != nil || scope.clusterID != nil }
    private var isPlace: Bool { scope.placeName != nil }

    /// The faces this heading is about: the person's, or the unnamed group's,
    /// in the same photos the row of faces counts, so the heading shows the
    /// same face for them as the row and the chapters.
    private var faces: [FaceObservation] {
        if let personID = scope.personID {
            return store.faces(where: { (face: FaceFacts) -> Bool in face.personID == personID }, inShownPhotos: true)
        }
        if let clusterID = scope.clusterID {
            return store.faces(where: { (face: FaceFacts) -> Bool in face.personID == nil && face.clusterID == clusterID }, inShownPhotos: true)
        }
        return []
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if isPerson {
                headingFace
                TextField("", text: $nameText, prompt: Text(String(localized: "Who is this?")))
                    .textFieldStyle(.plain)
                    .font(PaperType.title)
                    .foregroundStyle(LibraryPalette.ink)
                    .frame(minWidth: 90, idealWidth: 160, maxWidth: 220)
                    .fixedSize(horizontal: true, vertical: false)
                    .focused($isNaming)
                    .onSubmit { commitName() }
                    .onChange(of: isNaming) { _, focused in
                        if !focused { commitName() }
                    }
                    .accessibilityIdentifier("library.scope.name")
                PersonRelationMenu(
                    relation: shownRelation,
                    meHolder: holderName(of: .me),
                    partnerHolder: holderName(of: .partner),
                    onPick: pickRelation
                )
                .accessibilityIdentifier("library.scope.relation")
            } else if isPlace {
                Image(systemName: "mappin.and.ellipse")
                    .foregroundStyle(Paper.accent)
                TextField("", text: $nameText, prompt: Text(scope.title))
                    .textFieldStyle(.plain)
                    .font(PaperType.title)
                    .foregroundStyle(LibraryPalette.ink)
                    .frame(minWidth: 90, idealWidth: 180, maxWidth: 260)
                    .fixedSize(horizontal: true, vertical: false)
                    .focused($isNaming)
                    .onSubmit { commitPlaceName() }
                    .onChange(of: isNaming) { _, focused in
                        if !focused { commitPlaceName() }
                    }
                    .help(String(localized: "Rename this place for every photo taken here. Return saves."))
                    .accessibilityIdentifier("library.scope.place")
            } else {
                Text(scope.title)
                    .font(PaperType.title)
                    .foregroundStyle(LibraryPalette.ink)
                    .lineLimit(1)
                    .accessibilityIdentifier("library.scope.title")
            }
            Text(String(localized: "\(photoCount) photos"))
                .font(.caption)
                .rollingDigits(photoCount)
                .foregroundStyle(LibraryPalette.muted)
                .lineLimit(1)
            if scope.clusterID != nil {
                Button(String(localized: "Ignore this group")) { ignore() }
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .accessibilityIdentifier("library.scope.ignore")
            }
            Spacer(minLength: 8)
            if !stops.isEmpty {
                PhotoMiniMap(stops: stops) {
                    selection.showMap(title: scope.title, itemIDs: scope.itemIDs)
                }
                .accessibilityIdentifier("library.scope.map")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        .padding(.horizontal, PaperMetrics.screenInset)
        .padding(.top, PaperMetrics.screenTopInset)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.scope")
        .alert(
            String(format: String(localized: "Merge with existing %@?"), pendingMerge?.targetName ?? ""),
            isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } }),
            presenting: pendingMerge
        ) { pending in
            Button(String(localized: "Merge")) { resolve(pending, merge: true) }
                .keyboardShortcut(.defaultAction)
            Button(String(localized: "Keep separate")) { resolve(pending, merge: false) }
            Button(String(localized: "Cancel"), role: .cancel) {
                pendingMerge = nil
                resetName()
            }
        }
        .task(id: store.photoFaceRevision) {
            // A place's photos have no face to show.
            guard isPerson else { return }
            let index: PeopleFaceIndex = await store.peopleIndex()
            guard !Task.isCancelled else { return }
            loadedIndex = index
        }
        .task(id: scope) {
            nameText = scope.personID != nil || scope.placeName != nil ? scope.title : ""
            pendingRelation = nil
            let items: [MediaItem] = scope.itemIDs.compactMap { (id: String) -> MediaItem? in store.itemsByID[id] }
            stops = MiniMapStops.make(items)
            // A group nobody has named: the cursor waits in the name field.
            if scope.clusterID != nil { isNaming = true }
        }
    }

    /// Whose key face the heading shows and changes: the person's, or the
    /// unnamed group's until it gets a name.
    private var keyOwner: String? {
        if let personID = scope.personID { return personID }
        return scope.clusterID.map(PeopleStoreActions.groupKey)
    }

    /// The face is a button: it opens the person's or the group's faces, and
    /// the one clicked stands for them from then on.
    @ViewBuilder
    private var headingFace: some View {
        if let owner = keyOwner {
            Button { isPickingKeyFace = true } label: {
                PersonFace(face: cover, size: 40).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Choose key photo"))
            .accessibilityLabel(String(localized: "Choose key photo"))
            .accessibilityValue(cover?.id ?? "")
            .accessibilityIdentifier("library.scope.face")
            .popover(isPresented: $isPickingKeyFace, arrowEdge: .bottom) {
                KeyFacePicker(faces: faces, current: cover?.id) { (face: FaceObservation) in
                    store.setKeyFace(face.id, for: owner)
                    isPickingKeyFace = false
                }
            }
        } else {
            PersonFace(face: cover, size: 40)
        }
    }

    /// The same face the row of faces shows for them, from the store's
    /// people index (the last one built while a newer one is on its way), so
    /// drawing the heading never sorts their faces.
    private var cover: FaceObservation? {
        // Read so a new key face redraws the heading.
        _ = store.keyFaceRevision
        if let index = store.currentPeopleIndex ?? loadedIndex {
            let faceID: String?
            if let personID = scope.personID {
                faceID = index.coverFaceID(personID: personID, keyFaceID: PeopleStoreActions.keyFaceID(for: personID))
            } else if let clusterID = scope.clusterID {
                faceID = index.coverFaceID(clusterID: clusterID, keyFaceID: PeopleStoreActions.keyFaceID(for: PeopleStoreActions.groupKey(clusterID)))
            } else {
                faceID = nil
            }
            if let face = faceID.flatMap({ (id: String) -> FaceObservation? in store.face(id: id) }) { return face }
        }
        // Not in an index yet (no index built, or a name or merge saved this
        // moment): worked out from the faces themselves, as it always was.
        let group: [FaceObservation] = faces
        if let owner = keyOwner {
            return PeopleFacePicker.cover(group, keyFaceID: PeopleStoreActions.keyFaceID(for: owner))
        }
        return PeopleFacePicker.cover(group)
    }

    /// Typing a name: an unnamed group becomes that person; a person takes
    /// the new name. A name another person already has asks whether the two
    /// are the same person before anything is joined.
    private func commitName() {
        let value: String = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The question is on screen: the field losing focus to it is not a
        // second answer.
        guard !value.isEmpty, pendingMerge == nil else { return }
        if let personID = scope.personID {
            guard let person = people.first(where: { (person: Person) -> Bool in person.id == personID }),
                  person.name != value else { return }
            if let target = PeopleStoreActions.mergeCandidate(forName: value, people: people, excluding: personID) {
                pendingMerge = PendingMerge(name: value, targetID: target.id, targetName: target.name ?? value)
                return
            }
            rename(person, to: value, keepSeparate: false)
        } else if scope.clusterID != nil {
            if let target = PeopleStoreActions.mergeCandidate(forName: value, people: people) {
                pendingMerge = PendingMerge(name: value, targetID: target.id, targetName: target.name ?? value)
                return
            }
            nameGroup(as: value, mergingInto: nil, keepSeparate: false)
        }
    }

    /// The answer to "Merge with existing …?".
    private func resolve(_ pending: PendingMerge, merge: Bool) {
        pendingMerge = nil
        let target: Person? = merge
            ? people.first(where: { (person: Person) -> Bool in person.id == pending.targetID && !person.hidden })
            : nil
        // The other person went away while the question was up.
        guard !merge || target != nil else {
            resetName()
            return
        }
        if let personID = scope.personID {
            guard let person = people.first(where: { (person: Person) -> Bool in person.id == personID }) else { return }
            if let target {
                let shownName: String = target.name ?? pending.name
                let snapshot = PeopleStoreActions.mergeWithUndoSnapshot(
                    sourceID: personID,
                    into: target.id,
                    people: people,
                    observations: store.faces(mergingFrom: personID),
                    context: modelContext,
                    avatars: PersonAvatarFiles.standard
                )
                modelContext.saveOrReport()
                store.relationsChanged()
                if let snapshot {
                    let restoredName: String = snapshot.sourceName ?? String(localized: "Unnamed person")
                    selection.recordCorrection(
                        CorrectionUndo(
                            message: String(localized: "Merged into “\(shownName)”"),
                            actionName: String(localized: "Merge"),
                            lifetime: CorrectionUndoBar.peopleMergeLifetime,
                            restore: { context in
                                PeopleStoreActions.restore(snapshot, context: context, avatars: PersonAvatarFiles.standard)
                                store.relationsChanged()
                                PersonClue.showPhotos(ofPerson: snapshot.sourceID, name: restoredName, store: store, selection: selection, replacing: true)
                            }
                        ),
                        context: modelContext
                    )
                }
                // Both people's photos, now one person's.
                PersonClue.showPhotos(ofPerson: target.id, name: shownName, store: store, selection: selection, replacing: true)
            } else {
                rename(person, to: pending.name, keepSeparate: true)
            }
        } else if scope.clusterID != nil {
            nameGroup(as: pending.name, mergingInto: target, keepSeparate: !merge)
        }
    }

    private func rename(_ person: Person, to value: String, keepSeparate: Bool) {
        person.name = value
        person.updatedAt = .edited(after: person.updatedAt)
        // Otherwise a later naming would offer to fold the two together again.
        if keepSeparate { PeopleStoreActions.setKeepSeparate(person.id, true) }
        modelContext.saveOrReport()
        store.noteNamed(personID: person.id, name: value)
        selection.libraryScope = LibraryScope(title: value, itemIDs: scope.itemIDs, personID: person.id)
    }

    private func nameGroup(as value: String, mergingInto target: Person?, keepSeparate: Bool) {
        guard let clusterID = scope.clusterID else { return }
        let group: [FaceObservation] = faces
        // A scan regrouped these faces meanwhile: nothing here to name.
        guard !group.isEmpty else {
            resetName()
            return
        }
        let shownID: String? = GroupNaming.name(
            clusterID: clusterID,
            faces: group,
            as: value,
            mergingInto: target,
            keepSeparate: keepSeparate,
            people: people,
            store: store,
            context: modelContext
        )
        if let pendingRelation, let shownID { store.setRelation(pendingRelation, for: shownID) }
        pendingRelation = nil
        if let target, let shownID {
            // Joined someone: their photos and these, together.
            PersonClue.showPhotos(ofPerson: shownID, name: target.name ?? value, store: store, selection: selection, replacing: true)
        } else {
            selection.libraryScope = LibraryScope(
                title: value,
                itemIDs: scope.itemIDs,
                personID: shownID,
                clusterID: shownID == nil ? clusterID : nil
            )
        }
    }

    /// The relation beside the name: the person's, or the one picked for a
    /// group that has no name yet.
    private var shownRelation: PersonRelation? {
        guard let personID = scope.personID else { return pendingRelation }
        return store.relations.relation(of: personID)
    }

    /// The name of whoever else is "me" or the sweetheart, for the menu.
    private func holderName(of role: PersonRelation.Role) -> String? {
        guard let holderID = store.relations.personID(for: role), holderID != scope.personID else { return nil }
        guard let holder = people.first(where: { (person: Person) -> Bool in person.id == holderID && !person.hidden }) else { return nil }
        let name: String = holder.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    /// A person takes the relation at once. A group with no name keeps it
    /// until it is named: the name is never filled in for them, so the
    /// cursor waits in the name field unless a name is typed already.
    private func pickRelation(_ relation: PersonRelation?) {
        if let personID = scope.personID {
            store.setRelation(relation, for: personID)
            return
        }
        pendingRelation = relation
        guard relation != nil else { return }
        if nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isNaming = true
        } else {
            commitName()
        }
    }

    /// Back to the name the heading had before typing.
    private func resetName() {
        nameText = scope.personID != nil ? scope.title : ""
    }

    /// Typing over a place's name renames the place for every photo taken
    /// there. A name another place already has joins the two places.
    private func commitPlaceName() {
        // The scope as it is now: losing focus right after Return calls this
        // a second time, and the heading may not have been redrawn yet.
        guard let before: LibraryScope = self.selection.libraryScope, let oldName = before.placeName else { return }
        let value: String = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != oldName else {
            nameText = oldName
            return
        }
        let changes: PlaceNames.Changes = PlaceNames.rename(
            key: PlaceNames.key(oldName),
            to: value,
            items: store.regularItems,
            context: modelContext
        )
        guard !changes.isEmpty else {
            nameText = oldName
            return
        }
        modelContext.saveOrReport()
        let selection: SelectionModel = self.selection
        let store: LibraryStore = self.store
        selection.recordCorrection(CorrectionUndo(
            message: String(localized: "Renamed “\(oldName)” to “\(value)”"),
            actionName: String(localized: "Rename Place"),
            restore: { context in
                PlaceNames.restore(changes, context: context)
                // Still looking at the renamed place: back to what was shown
                // before, under its old name.
                if selection.libraryScope?.placeName == value {
                    selection.libraryScope = before
                }
            }
        ), context: modelContext)
        // The photos now listed under the new name: more than before when
        // the name joined another place.
        PlaceClue.showPhotos(at: value, store: store, selection: selection, replacing: true)
        // Typing is over, so a later change to the name (Undo) shows.
        isNaming = false
    }

    /// "Ignore this group": a stranger, or something that is not a face. The
    /// group leaves the row of faces; Undo brings it back.
    private func ignore() {
        let free: [FaceObservation] = faces.filter { (face: FaceObservation) -> Bool in face.personID == nil }
        guard !free.isEmpty else { return }
        let snapshot = IgnoredFacesSnapshot(free)
        guard let person = PeopleStoreActions.ignore(faces: free, context: modelContext) else { return }
        modelContext.saveOrReport()
        let hiddenPersonID: String = person.id
        selection.libraryScope = nil
        selection.recordCorrection(CorrectionUndo(
            message: String(localized: "Ignore this group"),
            actionName: String(localized: "Ignore Group"),
            restore: { context in snapshot.restore(hiddenPersonID: hiddenPersonID, context: context) }
        ), context: modelContext)
    }
}

/// Every face of one person, one per photo, sharpest first; the one clicked
/// becomes the face that stands for them.
struct KeyFacePicker: View {
    let faces: [FaceObservation]
    let current: String?
    let onPick: (FaceObservation) -> Void

    static let size: CGFloat = 64
    static let columns = 5

    /// One face per photo, so a burst does not fill the grid.
    private var choices: [FaceObservation] {
        var seen = Set<String>()
        var result: [FaceObservation] = []
        let sorted: [FaceObservation] = faces.sorted { (left: FaceObservation, right: FaceObservation) -> Bool in
            if left.quality != right.quality { return left.quality > right.quality }
            return left.id < right.id
        }
        for face in sorted {
            let mediaID: String = face.mediaID
            if face.id == current || seen.insert(mediaID).inserted { result.append(face) }
        }
        return result
    }

    var body: some View {
        let shown: [FaceObservation] = choices
        let rows: Int = (shown.count + Self.columns - 1) / Self.columns
        let gridHeight: CGFloat = min(CGFloat(rows) * (Self.size + 8), 340)
        VStack(alignment: .leading, spacing: 10) {
            PaperFormLabel(String(localized: "Choose key photo"))
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.size), spacing: 8), count: Self.columns), spacing: 8) {
                    ForEach(shown, id: \.id) { (face: FaceObservation) in
                        Button { onPick(face) } label: {
                            FaceCropView(face: face, size: Self.size)
                                .overlay {
                                    if face.id == current {
                                        Circle().stroke(Paper.accent, lineWidth: 3)
                                    }
                                }
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("library.scope.face.pick.\(face.id)")
                    }
                }
                .padding(2)
            }
            .frame(width: CGFloat(Self.columns) * Self.size + CGFloat(Self.columns - 1) * 8 + 4, height: gridHeight + 4)
        }
        .padding(14)
    }
}

/// The named people in one Library section, as small faces beside its
/// title. A face opens that person's photos.
struct LibrarySectionFaces: View {
    let sectionID: String
    let itemIDs: [String]
    let state: LibraryViewState
    @Environment(SelectionModel.self) private var selection
    @State private var shown: [PeopleStripEntry] = []

    static let limit = 4

    private var key: Int {
        var hasher = Hasher()
        hasher.combine(sectionID)
        hasher.combine(itemIDs.count)
        for entry in state.peopleEntries where entry.name != nil {
            hasher.combine(entry.id)
            hasher.combine(entry.photoCount)
            hasher.combine(entry.cover?.id)
        }
        return hasher.finalize()
    }

    var body: some View {
        HStack(spacing: -4) {
            ForEach(shown) { entry in
                Button {
                    selection.showInLibrary(
                        entry.mediaIDs,
                        title: entry.name ?? String(localized: "Who is this?"),
                        personID: entry.personID,
                        clusterID: entry.clusterID
                    )
                } label: {
                    PersonFace(face: entry.cover, size: 20)
                        .overlay { Circle().stroke(Paper.canvas, lineWidth: 1.5) }
                }
                .buttonStyle(.plain)
                .help(CompanionFaces.help(for: entry))
                .accessibilityLabel(entry.name ?? String(localized: "Who is this?"))
                .accessibilityIdentifier("library.section.person." + (entry.name ?? entry.id))
            }
        }
        .task(id: key) {
            var found: [PeopleStripEntry] = []
            for entry in state.peopleEntries where entry.name != nil {
                let isHere: Bool = itemIDs.contains { (id: String) -> Bool in entry.mediaIDs.contains(id) }
                if isHere { found.append(entry) }
                if found.count == Self.limit { break }
            }
            shown = found
        }
    }
}

/// The people in a chapter's photos, as faces with names. An unnamed group
/// asks "Who is this?" in a field right beside its face, so the name is
/// typed where the question is. A face opens that person's photos in the
/// Library.
struct ChapterPeopleRow: View {
    let itemIDs: Set<String>
    /// The spacing of the stack this row sits in, taken back while there is
    /// nobody to show, so an empty row leaves no gap.
    var stackSpacing: CGFloat = 0
    /// Pre-seeded companions passed directly from `TripShelfView` so Frame 0
    /// shows faces immediately without a cold `@Query(Person)` spin.
    var initialEntries: [PeopleStripEntry] = []
    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection
    @Environment(\.modelContext) private var modelContext
    @State private var people: [Person] = []
    @State private var entries: [PeopleStripEntry]

    init(
        itemIDs: Set<String>,
        stackSpacing: CGFloat = 0,
        initialEntries: [PeopleStripEntry] = []
    ) {
        self.itemIDs = itemIDs
        self.stackSpacing = stackSpacing
        self.initialEntries = initialEntries
        _entries = State(initialValue: initialEntries)
    }

    private var key: Int {
        var hasher = Hasher()
        hasher.combine(itemIDs.count)
        hasher.combine(store.photoFaceRevision)
        hasher.combine(store.refreshCount)
        hasher.combine(store.keyFaceRevision)
        hasher.combine(store.writtenTextRevision)
        hasher.combine(store.relationRevision)
        return hasher.finalize()
    }

    var body: some View {
        // One view in either case: a modifier on an empty `Group` never runs,
        // so the lookup would not start.
        Group {
            if entries.isEmpty {
                Color.clear
                    .frame(width: 0, height: 0)
                    .padding(.top, -stackSpacing)
                    .accessibilityHidden(true)
            } else {
                FlowLayout(spacing: 12) {
                    ForEach(entries) { entry in
                        if entry.personID == nil, let clusterID = entry.clusterID {
                            ChapterGroupNameField(entry: entry, clusterID: clusterID, people: people)
                        } else {
                            ChapterPersonChip(entry: entry) { open(entry) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("trips.people")
            }
        }
        .task(id: key) {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            let fetched: [Person] = (try? modelContext.fetch(FetchDescriptor<Person>(sortBy: [SortDescriptor(\Person.name)]))) ?? []
            guard !Task.isCancelled else { return }
            people = fetched
            let found: [String: [PeopleStripEntry]] = await PeopleStrip.companions(in: ["chapter": itemIDs], store: store, people: fetched, limit: 6)
            guard !Task.isCancelled else { return }
            entries = found["chapter"] ?? []
        }
    }

    private func open(_ entry: PeopleStripEntry) {
        PersonClue.showPhotos(of: entry, store: store, selection: selection)
    }
}

private struct ChapterPersonChip: View {
    let entry: PeopleStripEntry
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                PersonFace(face: entry.cover, size: 26)
                Text(verbatim: entry.name ?? String(localized: "Who is this?"))
                    .font(.callout)
                    .foregroundStyle(entry.name == nil ? Paper.muted : Paper.ink)
                    .lineLimit(1)
            }
            .padding(.trailing, 8)
            .padding(.vertical, 2)
            .background(isHovering ? Paper.wellHover : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(CompanionFaces.help(for: entry))
        .accessibilityLabel(entry.name ?? String(localized: "Who is this?"))
        .accessibilityIdentifier("trips.person." + (entry.name ?? entry.id))
    }
}

/// An unnamed group on a chapter: its face, which opens its photos, and
/// "Who is this?" as a ruled field to type the name into. Return or
/// clicking elsewhere names the group everywhere, and the chapter stays
/// open. A name another person already has asks first whether the two are
/// the same person, as in the Library.
struct ChapterGroupNameField: View {
    let entry: PeopleStripEntry
    let clusterID: String
    let people: [Person]
    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection
    @Environment(\.modelContext) private var modelContext
    @State private var nameText = ""
    @State private var pendingMerge: PendingMerge?
    /// Named already: the field losing focus right after Return is not a
    /// second answer.
    @State private var isNamed = false
    @FocusState private var isNaming: Bool

    private struct PendingMerge: Equatable {
        let name: String
        let targetID: String
        let targetName: String
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                PersonClue.showPhotos(of: entry, store: store, selection: selection)
            } label: {
                PersonFace(face: entry.cover, size: 26).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Show these photos in Moments"))
            .accessibilityLabel(String(localized: "Who is this?"))
            .accessibilityIdentifier("trips.person." + entry.id)
            TextField("", text: $nameText, prompt: Text(String(localized: "Who is this?")))
                .textFieldStyle(.plain)
                .font(.callout)
                .foregroundStyle(Paper.ink)
                .frame(minWidth: 80, idealWidth: 110, maxWidth: 160)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 2)
                .overlay(alignment: .bottom) {
                    // Ruled like the memory lines, so it reads as a place to type.
                    Rectangle()
                        .fill(isNaming ? Paper.muted.opacity(0.7) : Paper.rule)
                        .frame(height: 1)
                }
                .focused($isNaming)
                .onSubmit { commit() }
                .onChange(of: isNaming) { _, focused in
                    if !focused { commit() }
                }
                .onExitCommand {
                    nameText = ""
                    isNaming = false
                }
                .accessibilityIdentifier("trips.person.name." + clusterID)
        }
        .alert(
            String(format: String(localized: "Merge with existing %@?"), pendingMerge?.targetName ?? ""),
            isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } }),
            presenting: pendingMerge
        ) { pending in
            Button(String(localized: "Merge")) { resolve(pending, merge: true) }
                .keyboardShortcut(.defaultAction)
            Button(String(localized: "Keep separate")) { resolve(pending, merge: false) }
            Button(String(localized: "Cancel"), role: .cancel) {
                pendingMerge = nil
                nameText = ""
            }
        }
    }

    private func commit() {
        let value: String = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !isNamed, pendingMerge == nil else { return }
        if let target = PeopleStoreActions.mergeCandidate(forName: value, people: people) {
            pendingMerge = PendingMerge(name: value, targetID: target.id, targetName: target.name ?? value)
            return
        }
        name(as: value, mergingInto: nil, keepSeparate: false)
    }

    /// The answer to "Merge with existing …?".
    private func resolve(_ pending: PendingMerge, merge: Bool) {
        pendingMerge = nil
        let target: Person? = merge
            ? people.first(where: { (person: Person) -> Bool in person.id == pending.targetID && !person.hidden })
            : nil
        // The other person went away while the question was up.
        guard !merge || target != nil else {
            nameText = ""
            return
        }
        name(as: pending.name, mergingInto: target, keepSeparate: !merge)
    }

    private func name(as value: String, mergingInto target: Person?, keepSeparate: Bool) {
        let faces: [FaceObservation] = GroupNaming.faces(ofGroup: clusterID, store: store)
        // A scan regrouped these faces meanwhile: nothing here to name.
        guard !faces.isEmpty else {
            nameText = ""
            return
        }
        isNamed = true
        GroupNaming.name(
            clusterID: clusterID,
            faces: faces,
            as: value,
            mergingInto: target,
            keepSeparate: keepSeparate,
            people: people,
            store: store,
            context: modelContext
        )
        isNaming = false
    }
}

/// Who was on a chapter, as small overlapping faces on its card on the
/// shelf. A face opens that person's photos in the Library; the card itself
/// still opens the chapter.
struct CompanionFaces: View {
    let entries: [PeopleStripEntry]
    var size: CGFloat = 22
    @Environment(LibraryStore.self) private var store
    @Environment(SelectionModel.self) private var selection

    var body: some View {
        if !entries.isEmpty {
            HStack(spacing: -5) {
                ForEach(entries) { entry in
                    Button {
                        PersonClue.showPhotos(of: entry, store: store, selection: selection)
                    } label: {
                        PersonFace(face: entry.cover, size: size)
                            .overlay { Circle().stroke(Paper.raised, lineWidth: 1.5) }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(Self.help(for: entry))
                    .accessibilityLabel(entry.name ?? String(localized: "Who is this?"))
                    .accessibilityIdentifier("trips.card.person." + (entry.name ?? entry.id))
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("trips.card.people")
        }
    }

    static func help(for entry: PeopleStripEntry) -> String {
        guard let name = entry.name else { return String(localized: "Who is this?") }
        return String(localized: "Show photos of \(name)")
    }
}

// MARK: - Places

@MainActor
enum PlaceClue {
    /// The Library, showing only the photos taken at the place called
    /// `name`: the photos whose own place name is that, and the photos of
    /// places with that name or inside one.
    static func showPhotos(at name: String, store: LibraryStore, selection: SelectionModel, replacing: Bool = false) {
        let key: String = PlaceNames.key(name)
        guard !key.isEmpty else { return }
        var ids: [String] = []
        for item in store.regularItems where PlaceNames.matches(item, key: key) {
            ids.append(item.id)
        }
        selection.showInLibrary(ids, title: name, placeName: name, replacing: replacing)
    }
}

enum MiniMapStops {
    /// Where a set of photos was taken, as a few stamps for a small map: one
    /// per half-degree cell with photos, the fullest cells first.
    @MainActor
    static func make(_ items: [MediaItem], limit: Int = 12) -> [TripRouteStop] {
        var sums: [String: (latitude: Double, longitude: Double, count: Int)] = [:]
        for item in items {
            guard let location = item.mapLocation else { continue }
            let latitude = location.latitude
            let longitude = location.longitude
            let cell: String = "\(Int((latitude * 2).rounded())):\(Int((longitude * 2).rounded()))"
            let sum = sums[cell] ?? (0, 0, 0)
            sums[cell] = (sum.latitude + latitude, sum.longitude + longitude, sum.count + 1)
        }
        let cells = sums.sorted { (left, right) -> Bool in
            if left.value.count != right.value.count { return left.value.count > right.value.count }
            return left.key < right.key
        }
        return cells.prefix(limit).map { cell -> TripRouteStop in
            TripRouteStop(
                name: "",
                latitude: cell.value.latitude / Double(cell.value.count),
                longitude: cell.value.longitude / Double(cell.value.count)
            )
        }
    }
}

/// A small drawn map that opens the large one. It stands for a set of
/// photos: one photo, a person's, a place's, a chapter's.
struct PhotoMiniMap: View {
    let stops: [TripRouteStop]
    var width: CGFloat = 104
    var height: CGFloat = 58
    let action: () -> Void

    var body: some View {
        MapZoomButton(action: action) {
            TripRouteMap(stops: stops, showsRoute: false, inset: CGSize(width: 14, height: 12))
                .frame(width: width, height: height)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .imageScale(.small)
                        .foregroundStyle(Paper.muted)
                        .padding(4)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Open the map"))
        .accessibilityLabel(String(localized: "Open the map"))
    }
}
