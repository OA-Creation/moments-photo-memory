import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The people clicks (a person's photos, naming a group, merging, restoring an
/// ignored group), the person filter and the hidden screen images walk the
/// store's values instead of every face or photo model. Each walk must give
/// what the old walk over `store.faces` and `store.itemsByID` gave, also in
/// the moment after a save and before the store applies it. Every face,
/// name and photo here is synthetic.
@MainActor
final class FaceFactsWalkTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    /// Kept for the length of a test, so its main context stays valid.
    private var container: ModelContainer?

    private static let rect: (x: Double, y: Double, w: Double, h: Double) = (x: 0.1, y: 0.1, w: 0.2, h: 0.2)

    private func face(
        _ id: String,
        photo: String,
        personID: String? = nil,
        clusterID: String? = nil,
        rejected: String = "",
        quality: Double = 0.5
    ) -> FaceObservation {
        FaceObservation(
            id: id,
            mediaID: photo,
            rect: Self.rect,
            embedding: Data(repeating: 0, count: 8 * MemoryLayout<Float>.size),
            cropData: Data([1, 2, 3]),
            quality: quality,
            personID: personID,
            clusterID: clusterID,
            confirmed: false,
            rejectedPersonIDs: rejected,
            assignmentSource: "auto"
        )
    }

    /// A small library: two people, an unnamed group, faces in a screen
    /// image and in a deleted photo, and faces said not to be someone.
    private func makeLibrary() throws -> (context: ModelContext, store: LibraryStore) {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        for number in 1...8 {
            context.insert(MediaItem(id: "p\(number)", captureDate: base.addingTimeInterval(Double(number))))
        }
        let shot: MediaItem = MediaItem(id: "shot", captureDate: base, isScreenshot: true)
        context.insert(shot)
        let gone: MediaItem = MediaItem(id: "gone", captureDate: base)
        context.insert(gone)
        gone.deletedAt = base.addingTimeInterval(1)
        var faces: [FaceObservation] = []
        faces.append(face("a1", photo: "p1", personID: "anna", quality: 0.9))
        faces.append(face("a2", photo: "p2", personID: "anna"))
        faces.append(face("a3", photo: "shot", personID: "anna"))
        faces.append(face("a4", photo: "gone", personID: "anna"))
        faces.append(face("b1", photo: "p2", personID: "ben", rejected: "anna"))
        faces.append(face("b2", photo: "p3", personID: "ben"))
        faces.append(face("g1", photo: "p4", clusterID: "c1"))
        faces.append(face("g2", photo: "p5", clusterID: "c1", rejected: "ben,carl"))
        faces.append(face("g3", photo: "shot", clusterID: "c1"))
        faces.append(face("x1", photo: "p6", rejected: "anna"))
        for face in faces { context.insert(face) }
        try context.save()
        let store: LibraryStore = LibraryStore()
        store.start(context: context)
        return (context, store)
    }

    // MARK: - The old walks, over every model

    private func oldShownPhotos(_ store: LibraryStore, _ include: (FaceObservation) -> Bool) -> Set<String> {
        var ids = Set<String>()
        for face in store.faces where include(face) {
            guard let item = store.itemsByID[face.mediaID], !item.isScreenshot else { continue }
            ids.insert(face.mediaID)
        }
        return ids
    }

    private func oldShownFaces(_ store: LibraryStore, _ include: (FaceObservation) -> Bool) -> [String] {
        store.faces.filter { (face: FaceObservation) -> Bool in
            guard include(face), let item = store.itemsByID[face.mediaID] else { return false }
            return !item.isScreenshot
        }.map(\.id)
    }

    private func oldMergeFaces(_ store: LibraryStore, from personID: String) -> [String] {
        store.faces.filter { (face: FaceObservation) -> Bool in
            face.personID == personID || face.rejectedPersonIDSet.contains(personID)
        }.map(\.id)
    }

    /// The people in each photo, from every face model.
    private func oldPersonIndex(_ faces: [FaceObservation]) -> [String: Set<String>] {
        faces.reduce(into: [:]) { (index: inout [String: Set<String>], face: FaceObservation) in
            if let personID = face.personID { index[face.mediaID, default: []].insert(personID) }
        }
    }

    private func assertWalksMatch(_ store: LibraryStore, file: StaticString = #filePath, line: UInt = #line) {
        for personID in ["anna", "ben", "carl"] {
            let newPhotos: Set<String> = store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == personID }
            XCTAssertEqual(newPhotos, oldShownPhotos(store) { (face: FaceObservation) -> Bool in face.personID == personID }, personID, file: file, line: line)
            let newFaces: [String] = store.faces(where: { (face: FaceFacts) -> Bool in face.personID == personID }, inShownPhotos: true).map(\.id)
            XCTAssertEqual(newFaces, oldShownFaces(store) { (face: FaceObservation) -> Bool in face.personID == personID }, personID, file: file, line: line)
            let allOfThem: [String] = store.faces(where: { (face: FaceFacts) -> Bool in face.personID == personID }).map(\.id)
            XCTAssertEqual(allOfThem, store.faces.filter { (face: FaceObservation) -> Bool in face.personID == personID }.map(\.id), personID, file: file, line: line)
            XCTAssertEqual(store.faces(mergingFrom: personID).map(\.id), oldMergeFaces(store, from: personID), personID, file: file, line: line)
        }
        let groupPhotos: Set<String> = store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == nil && face.clusterID == "c1" }
        XCTAssertEqual(groupPhotos, oldShownPhotos(store) { (face: FaceObservation) -> Bool in face.personID == nil && face.clusterID == "c1" }, file: file, line: line)
        XCTAssertEqual(
            GroupNaming.faces(ofGroup: "c1", store: store).map(\.id),
            oldShownFaces(store) { (face: FaceObservation) -> Bool in face.personID == nil && face.clusterID == "c1" },
            file: file,
            line: line
        )
        XCTAssertEqual(store.personIDsByPhoto(), oldPersonIndex(store.faces), file: file, line: line)
    }

    func testEveryWalkMatchesTheWalkOverTheModels() throws {
        let (_, store) = try makeLibrary()
        assertWalksMatch(store)
        // Spot checks, so a walk that matched a wrong old walk still fails.
        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "anna" }, ["p1", "p2"])
        XCTAssertEqual(store.faces(mergingFrom: "anna").map(\.id), ["a1", "a2", "a3", "a4", "b1", "x1"])
        XCTAssertEqual(GroupNaming.faces(ofGroup: "c1", store: store).map(\.id), ["g1", "g2"])
    }

    func testAWalkRightAfterASaveSeesWhatWasSaved() async throws {
        let (context, store) = try makeLibrary()
        let index: [String: Set<String>] = store.personIDsByPhoto()
        XCTAssertEqual(index["p4"], nil)
        // Naming the group, as `GroupNaming.name` does, then asking at once,
        // before the store has applied the save.
        let named: [FaceObservation] = GroupNaming.faces(ofGroup: "c1", store: store)
        for face in named {
            face.personID = "dana"
            face.clusterID = nil
        }
        try context.save()
        let removed: FaceObservation = try XCTUnwrap(store.face(id: "b2"))
        context.delete(removed)
        try context.save()

        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "dana" }, ["p4", "p5"])
        XCTAssertEqual(store.personIDsByPhoto()["p4"], ["dana"])
        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "ben" }, ["p2"])
        XCTAssertTrue(GroupNaming.faces(ofGroup: "c1", store: store).isEmpty)
        XCTAssertEqual(store.faces(mergingFrom: "carl").map(\.id), ["g2"])

        let revision: Int = store.photoFaceRevision
        let applied: Bool = await waitUntil(timeout: 3) { store.photoFaceRevision > revision }
        XCTAssertTrue(applied, "the store never applied the save")
        assertWalksMatch(store)
        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "dana" }, ["p4", "p5"])
        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "ben" }, ["p2"])
    }

    func testAFaceSavedFromAnotherContextIsSeenOnceApplied() async throws {
        let (_, store) = try makeLibrary()
        let other: ModelContext = ModelContext(try XCTUnwrap(container))
        let faces: [FaceObservation] = try other.fetch(FetchDescriptor<FaceObservation>())
        let face: FaceObservation = try XCTUnwrap(faces.first { (face: FaceObservation) -> Bool in face.id == "x1" })
        face.personID = "ben"
        face.rejectedPersonIDs = ""
        try other.save()
        let revision: Int = store.photoFaceRevision
        let applied: Bool = await waitUntil(timeout: 3) { store.photoFaceRevision > revision }
        XCTAssertTrue(applied, "the store never saw the save")
        assertWalksMatch(store)
        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "ben" }, ["p2", "p3", "p6"])
        XCTAssertEqual(store.faces(mergingFrom: "anna").map(\.id), ["a1", "a2", "a3", "a4", "b1"])
    }

    func testAMergeOverTheNarrowedFacesEndsLikeAMergeOverEveryFace() throws {
        // Anna merged into Ben, once over the faces the store narrows the
        // merge to and once over every face model of a second, equal library.
        func merged(narrowed: Bool) throws -> (who: [String: String], rejected: [String: String]) {
            let (context, store) = try makeLibrary()
            let people: [Person] = [Person(id: "anna", name: "Anna"), Person(id: "ben", name: "Ben")]
            for person in people { context.insert(person) }
            try context.save()
            let observations: [FaceObservation] = narrowed
                ? store.faces(mergingFrom: "anna")
                : try context.fetch(FetchDescriptor<FaceObservation>())
            PeopleStoreActions.merge(sourceID: "anna", into: "ben", people: people, observations: observations, context: context)
            try context.save()
            var who: [String: String] = [:]
            var rejected: [String: String] = [:]
            for face in try context.fetch(FetchDescriptor<FaceObservation>()) {
                who[face.id] = face.personID ?? "-"
                rejected[face.id] = face.rejectedPersonIDs
            }
            return (who, rejected)
        }
        let everyFace = try merged(narrowed: false)
        let narrowed = try merged(narrowed: true)
        XCTAssertEqual(narrowed.who, everyFace.who)
        XCTAssertEqual(narrowed.rejected, everyFace.rejected)

        XCTAssertEqual(narrowed.who["a1"], "ben")
        XCTAssertEqual(narrowed.who["a4"], "ben")
        // b1 is Ben and was said not to be Anna. Now that Anna is Ben, the
        // merge drops "not Anna" and never makes a face say it is not its
        // own person (#518), so b1 stays Ben with nothing rejected.
        XCTAssertEqual(narrowed.who["b1"], "ben")
        XCTAssertEqual(narrowed.rejected["b1"], "")
        // Faces of nobody or of a group that were said not to be Anna are
        // now said not to be Ben.
        XCTAssertEqual(narrowed.rejected["x1"], "ben")
        XCTAssertEqual(narrowed.rejected["g2"], "ben,carl")
    }

    func testRejectionsKeptBesideTheFactsAreFoundOnceApplied() async throws {
        let (context, store) = try makeLibrary()
        let people: [Person] = [Person(id: "anna", name: "Anna"), Person(id: "ben", name: "Ben")]
        for person in people { context.insert(person) }
        try context.save()
        PeopleStoreActions.merge(sourceID: "anna", into: "ben", people: people, observations: store.faces(mergingFrom: "anna"), context: context)
        try context.save()
        let revision: Int = store.photoFaceRevision
        let applied: Bool = await waitUntil(timeout: 3) { store.photoFaceRevision > revision }
        XCTAssertTrue(applied, "the store never applied the merge")
        assertWalksMatch(store)
        // b1, x1 and g2 only say they are not Ben: found from the kept rejections.
        XCTAssertEqual(store.faces(mergingFrom: "ben").map(\.id), ["a1", "a2", "a3", "a4", "b1", "b2", "g2", "x1"])
        XCTAssertTrue(store.faces(mergingFrom: "anna").isEmpty)
    }

    func testAWalkWhileAFullFetchWaitsReadsTheModels() throws {
        let (context, store) = try makeLibrary()
        let face: FaceObservation = try XCTUnwrap(store.face(id: "x1"))
        face.personID = "anna"
        // A save that cannot say what it touched: a full fetch is coming.
        store.scheduleRefresh()
        XCTAssertEqual(store.shownPhotoIDs { (face: FaceFacts) -> Bool in face.personID == "anna" }, ["p1", "p2", "p6"])
        assertWalksMatch(store)
        withExtendedLifetime(context) {}
    }

    func testRestoringAnIgnoredGroupReleasesOnlyItsFaces() throws {
        let (context, store) = try makeLibrary()
        let hidden: Person = Person(id: "ignored", name: nil, hidden: true)
        context.insert(hidden)
        let faces: [FaceObservation] = GroupNaming.faces(ofGroup: "c1", store: store)
        for face in faces { face.personID = "ignored" }
        try context.save()
        let owned: [FaceObservation] = store.faces(where: { (face: FaceFacts) -> Bool in face.personID == "ignored" })
        XCTAssertEqual(owned.map(\.id), ["g1", "g2"])
        let released: [FaceObservation] = PeopleStoreActions.restoreIgnored(personID: "ignored", observations: owned, context: context)
        XCTAssertEqual(released.map(\.id), ["g1", "g2"])
        XCTAssertTrue(released.allSatisfy { (face: FaceObservation) -> Bool in face.personID == nil })
    }

    func testHiddenScreenImagesComeFromTheKeysNewestFirst() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context: ModelContext = container.mainContext
        let older: MediaItem = MediaItem(id: "s-old", captureDate: base, isScreenshot: true)
        let newer: MediaItem = MediaItem(id: "s-new", captureDate: base.addingTimeInterval(60), isScreenshot: true)
        let undated: MediaItem = MediaItem(id: "s-none", captureDate: nil, isScreenshot: true)
        let trashed: MediaItem = MediaItem(id: "s-gone", captureDate: base.addingTimeInterval(90), isScreenshot: true)
        let plain: MediaItem = MediaItem(id: "plain", captureDate: base.addingTimeInterval(30))
        for item in [older, newer, undated, trashed, plain] { context.insert(item) }
        trashed.deletedAt = base.addingTimeInterval(100)
        try context.save()
        let store: LibraryStore = LibraryStore()
        store.start(context: context)

        let hidden: [String] = ["s-old", "plain", "s-gone", "s-none", "s-new", "missing"]
        XCTAssertEqual(store.liveScreenImages(among: hidden).map(\.id), ["s-new", "s-old", "s-none"])
        XCTAssertTrue(store.isLiveScreenImage("s-old"))
        XCTAssertFalse(store.isLiveScreenImage("plain"))
        XCTAssertFalse(store.isLiveScreenImage("s-gone"))
        XCTAssertFalse(store.isLiveScreenImage("missing"))

        // "Not a Screenshot": gone from the list once the store applied it.
        newer.isScreenshot = false
        try context.save()
        let revision: Int = store.photoFaceRevision
        let applied: Bool = await waitUntil(timeout: 3) { store.photoFaceRevision > revision }
        XCTAssertTrue(applied, "the store never applied the save")
        XCTAssertEqual(store.liveScreenImages(among: hidden).map(\.id), ["s-old", "s-none"])
        XCTAssertFalse(store.isLiveScreenImage("s-new"))
    }

    /// Polls every 50 ms, like the app's settle timer would.
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
