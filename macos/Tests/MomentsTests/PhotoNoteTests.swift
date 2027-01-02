import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

private struct StubOrganizer: NoteOrganizing {
    var label = "Stub"
    var outcome: Result<NoteOrganizerResult, AIFailure>

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        try outcome.get()
    }
}

/// Records what a model was given, to prove only the allowed facts are sent.
private final class CapturingOrganizer: NoteOrganizing, @unchecked Sendable {
    var label: String { "Capture" }
    var received: NoteOrganizerContext?

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        received = context
        return NoteOrganizerResult(memory: "ok")
    }
}

/// A model whose answer a test changes between tries; it keeps the words it
/// was asked about.
private final class ScriptedOrganizer: NoteOrganizing, @unchecked Sendable {
    var label: String { "Scripted" }
    /// Stands in for Apple's on-device model.
    var staysOnDevice = false
    var outcome: Result<NoteOrganizerResult, AIFailure>
    /// Runs while the model reads, as if something happened meanwhile.
    var during: (@MainActor () throws -> Void)?
    private(set) var asked: [String] = []

    init(_ outcome: Result<NoteOrganizerResult, AIFailure>) {
        self.outcome = outcome
    }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        asked.append(context.noteText)
        if let during { try await during() }
        return try outcome.get()
    }
}

/// How often a request went out.
private actor SendCount {
    private(set) var count = 0
    func add() { count += 1 }
}

/// What a test saw while a model read.
private final class Seen<Value> {
    var value: Value?
}

/// The models a test's settings name, changed between tries.
private final class ChosenModels {
    var list: [any NoteOrganizing]

    init(_ list: [any NoteOrganizing]) {
        self.list = list
    }
}

/// A service's answer, without touching the network: its status and JSON body.
private func answering(_ status: Int, _ body: [String: Any]) -> @Sendable (URLRequest) async throws -> (Data, URLResponse) {
    let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    return { request in
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["content-type": "application/json"])!
        return (data, response)
    }
}

@MainActor
final class PhotoNoteTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    /// Held for the whole test: a ModelContext whose container is released crashes.
    private var container: ModelContainer?

    private func makeContext() throws -> ModelContext {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    /// A throwaway defaults domain, removed after the test.
    private func makeDefaults() throws -> UserDefaults {
        let name = "PhotoNoteTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        return defaults
    }

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    /// A service that keeps the last failure in a throwaway domain, never in
    /// the app's own settings.
    private func makeService(_ organizers: @escaping () -> [any NoteOrganizing], now: @escaping () -> Date = { Date() }) throws -> PhotoNoteService {
        PhotoNoteService(makeOrganizers: organizers, defaults: try makeDefaults(), now: now)
    }

    @discardableResult
    private func insertItem(
        _ id: String,
        minutes: Double = 0,
        place: Place? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        tripID: String? = nil,
        in context: ModelContext
    ) -> MediaItem {
        let item = MediaItem(
            id: id,
            captureDate: base.addingTimeInterval(minutes * 60),
            latitude: latitude,
            longitude: longitude,
            title: id,
            tripID: tripID,
            place: place
        )
        context.insert(item)
        return item
    }

    // MARK: Parsing and building

    func testParserReadsFencedJSONAndDropsEmptyFields() throws {
        let reply = """
        Here you go:
        ```json
        {"placeName": " Old Lane ", "placeDescription": "", "memory": "We climbed slowly.", "memoryScope": "day"}
        ```
        """
        let result = try NoteOrganizerParser.parse(reply)
        XCTAssertEqual(result, NoteOrganizerResult(placeName: "Old Lane", placeDescription: nil, memory: "We climbed slowly.", memoryScope: "day"))
        XCTAssertThrowsError(try NoteOrganizerParser.parse("no json here"))
    }

    func testBuilderSkipsUnchangedPlaceAndPlacelessDescription() {
        var counter = 0
        let makeID = { () -> String in counter += 1; return "s\(counter)" }

        let same = NoteSuggestionBuilder.suggestions(
            from: NoteOrganizerResult(placeName: "harbor ", placeDescription: "Windy.", memory: "Nice", memoryScope: "bogus"),
            currentPlaceName: "Harbor",
            nearbyMediaIDs: ["n1"],
            makeID: makeID
        )
        XCTAssertEqual(same.map(\.kind), [.placeDescription, .memory])
        XCTAssertEqual(same.first?.placeName, "Harbor")
        XCTAssertEqual(same.last?.scope, .photo, "An unknown scope falls back to this photo")

        let corrected = NoteSuggestionBuilder.suggestions(
            from: NoteOrganizerResult(placeName: "Old Lane", placeDescription: "Steep steps."),
            currentPlaceName: "Harbor",
            nearbyMediaIDs: ["n1", "n2"],
            makeID: makeID
        )
        XCTAssertEqual(corrected.map(\.kind), [.placeCorrection, .placeDescription])
        XCTAssertEqual(corrected[0].previousPlaceName, "Harbor")
        XCTAssertTrue(corrected[0].applyToNearby)
        XCTAssertEqual(corrected[0].nearbyMediaIDs, ["n1", "n2"])
        XCTAssertEqual(corrected[1].placeName, "Old Lane", "The description belongs to the corrected place")

        let noPlace = NoteSuggestionBuilder.suggestions(
            from: NoteOrganizerResult(placeDescription: "Quiet."),
            currentPlaceName: nil,
            nearbyMediaIDs: []
        )
        XCTAssertTrue(noPlace.isEmpty)
    }

    func testNearbyUsesTimeWindowAndPlaceOrDistance() throws {
        let context = try makeContext()
        let harbor = Place(name: "Harbor")
        context.insert(harbor)
        let item = insertItem("a", place: harbor, latitude: 0.001, longitude: 0.001, in: context)
        insertItem("samePlace", minutes: 60, place: harbor, in: context)
        insertItem("close", minutes: -30, latitude: 0.0015, longitude: 0.001, in: context)
        insertItem("far", minutes: 10, latitude: 0.05, longitude: 0.05, in: context)
        insertItem("late", minutes: 200, place: harbor, in: context)
        let corrected = insertItem("ownCorrection", minutes: 5, place: harbor, in: context)
        context.insert(PlaceOverride(mediaID: "ownCorrection", nameOverride: "Pier", mediaItem: corrected))
        let all = try context.fetch(FetchDescriptor<MediaItem>())

        XCTAssertEqual(NoteApplier.nearbyMediaIDs(for: item, among: all), ["close", "samePlace"])
    }

    func testNotesNeverSeeTheImportsInternalSpotHandle() throws {
        let context = try makeContext()
        let city = Place(id: "city-1", name: "Marrakesh", kind: .city)
        let spot = Place(id: "spot-26b47e", name: "Spot 26b47e", parent: city)
        let orphan = Place(id: "spot-6cd466", name: "Spot 6cd466")
        for place in [city, spot, orphan] { context.insert(place) }
        let named = insertItem("named", place: spot, in: context)
        let unnamed = insertItem("unnamed", place: orphan, in: context)

        XCTAssertEqual(named.namedPlace, "Marrakesh")
        XCTAssertNil(unnamed.namedPlace)
        XCTAssertNil(NoteApplier.context(for: PhotoNote(mediaID: "unnamed", text: "x"), item: unnamed).placeName)
        context.insert(PlaceOverride(mediaID: "unnamed", nameOverride: "Riad", mediaItem: unnamed))
        XCTAssertEqual(unnamed.namedPlace, "Riad")
    }

    // MARK: Applying and undoing

    func testPlaceCorrectionCoversNearbyPhotosAndUndoRestoresThem() throws {
        let context = try makeContext()
        let harbor = Place(name: "Harbor")
        context.insert(harbor)
        let item = insertItem("a", place: harbor, in: context)
        let neighbour = insertItem("b", minutes: 5, place: harbor, in: context)
        context.insert(PlaceOverride(mediaID: "b", nameOverride: "Pier", mediaItem: neighbour))
        try context.save()

        let note = PhotoNote(mediaID: "a", text: "Not the harbor, it is Old Lane", status: .ready)
        note.suggestions = [NoteSuggestion(id: "c", kind: .placeCorrection, text: "Old Lane", previousPlaceName: "Harbor", applyToNearby: true, nearbyMediaIDs: ["b"])]
        context.insert(note)

        XCTAssertEqual(try NoteApplier.accept(["c"], of: note, item: item, context: context), 1)
        try context.save()
        XCTAssertEqual(item.effectivePlaceName, "Old Lane")
        XCTAssertEqual(neighbour.effectivePlaceName, "Old Lane")
        XCTAssertEqual(note.status, .done)

        try NoteApplier.undo(note, context: context)
        try context.save()
        XCTAssertNil(item.localPlaceOverride, "An override created from the note is removed")
        XCTAssertEqual(item.effectivePlaceName, "Harbor")
        XCTAssertEqual(neighbour.effectivePlaceName, "Pier", "An existing override gets its old name back")
        XCTAssertEqual(note.status, .ready)
        XCTAssertEqual(note.suggestions.first?.decision, .pending)
        XCTAssertEqual(note.text, "Not the harbor, it is Old Lane", "The original words are never touched")
    }

    func testRevisingAWrittenItemRewritesItAndKeepsUndo() throws {
        let context = try makeContext()
        let harbor = Place(name: "Harbor")
        context.insert(harbor)
        let item = insertItem("a", place: harbor, in: context)
        let neighbour = insertItem("b", minutes: 5, place: harbor, in: context)
        try context.save()

        let note = PhotoNote(mediaID: "a", text: "It is Old Lane", status: .ready)
        note.suggestions = [
            NoteSuggestion(id: "c", kind: .placeCorrection, text: "Old Lane", previousPlaceName: "Harbor", applyToNearby: true, nearbyMediaIDs: ["b"]),
            NoteSuggestion(id: "m", kind: .memory, text: "Quiet morning", scope: .photo)
        ]
        context.insert(note)
        try NoteApplier.accept(["c", "m"], of: note, item: item, context: context)
        try context.save()

        try NoteApplier.revise("c", of: note, to: "Old Lane Café", item: item, context: context)
        try context.save()
        XCTAssertEqual(item.effectivePlaceName, "Old Lane Café")
        XCTAssertEqual(neighbour.effectivePlaceName, "Old Lane Café")
        XCTAssertEqual(item.memories.map(\.text), ["Quiet morning"], "Other written items stay written")
        XCTAssertEqual(note.status, .done)

        try NoteApplier.undo(note, context: context)
        try context.save()
        XCTAssertEqual(item.effectivePlaceName, "Harbor")
        XCTAssertEqual(neighbour.effectivePlaceName, "Harbor")
    }

    func testMemoryAppendsToOwnMemoryLeavesPartnerAloneAndUndoes() throws {
        let context = try makeContext()
        let mine = insertItem("mine", in: context)
        let theirs = insertItem("theirs", in: context)
        context.insert(Memory(text: "First line", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: mine))
        context.insert(Memory(text: "Partner words", author: .partner, authorAccountID: "partner-account", mediaItem: theirs))
        try context.save()

        let first = PhotoNote(mediaID: "mine", text: "x", status: .ready)
        first.suggestions = [NoteSuggestion(id: "m1", kind: .memory, text: "Second line", scope: .photo)]
        context.insert(first)
        try NoteApplier.accept(["m1"], of: first, item: mine, context: context)

        let second = PhotoNote(mediaID: "theirs", text: "y", status: .ready)
        second.suggestions = [NoteSuggestion(id: "m2", kind: .memory, text: "My view", scope: .photo)]
        context.insert(second)
        try NoteApplier.accept(["m2"], of: second, item: theirs, context: context)
        try context.save()

        XCTAssertEqual(mine.memories.map(\.text), ["First line\nSecond line"])
        XCTAssertEqual(Set(theirs.memories.map(\.text)), ["Partner words", "My view"])

        try NoteApplier.undo(first, context: context)
        try NoteApplier.undo(second, context: context)
        try context.save()
        XCTAssertEqual(mine.memories.map(\.text), ["First line"])
        XCTAssertEqual(theirs.memories.map(\.text), ["Partner words"])
    }

    func testUndoLeavesLaterEditsAlone() throws {
        let context = try makeContext()
        let item = insertItem("a", in: context)
        let note = PhotoNote(mediaID: "a", text: "x", status: .ready)
        note.suggestions = [
            NoteSuggestion(id: "m", kind: .memory, text: "From the note", scope: .photo),
            NoteSuggestion(id: "c", kind: .placeCorrection, text: "Old Lane")
        ]
        context.insert(note)
        try NoteApplier.accept(["m", "c"], of: note, item: item, context: context)
        try context.save()

        item.memories.first?.text = "From the note, then edited by hand"
        item.localPlaceOverride?.nameOverride = "Renamed later"
        try NoteApplier.undo(note, context: context)
        try context.save()

        XCTAssertEqual(item.memories.map(\.text), ["From the note, then edited by hand"])
        XCTAssertEqual(item.effectivePlaceName, "Renamed later")
    }

    func testDayTripAndPlaceDescriptionWritesAndUndo() throws {
        let context = try makeContext()
        let item = insertItem("a", tripID: "trip-1", in: context)
        let note = PhotoNote(mediaID: "a", text: "z", status: .ready)
        note.suggestions = [
            NoteSuggestion(id: "d", kind: .memory, text: "A long day", scope: .day),
            NoteSuggestion(id: "t", kind: .memory, text: "Best trip", scope: .trip),
            NoteSuggestion(id: "p", kind: .placeDescription, text: "Steep steps.", placeName: "Old Lane"),
            NoteSuggestion(id: "s", kind: .memory, text: "Skipped")
        ]
        context.insert(note)
        NoteApplier.reject("s", of: note)
        try NoteApplier.accept(["d", "t", "p"], of: note, item: item, context: context)
        try context.save()

        let collection = try context.fetch(FetchDescriptor<CollectionMemory>())
        XCTAssertEqual(Set(collection.map(\.scopeKey)), [PhotoNoteDay.key(for: base), "trip-1"])
        let placeNotes = try context.fetch(FetchDescriptor<PlaceNote>())
        XCTAssertEqual(placeNotes.map(\.placeKey), ["old lane"])
        XCTAssertTrue(item.memories.isEmpty)
        XCTAssertEqual(note.status, .done)

        try NoteApplier.undo(note, context: context)
        try context.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<CollectionMemory>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<PlaceNote>()).isEmpty)
        XCTAssertEqual(note.suggestions.first { $0.id == "s" }?.decision, .rejected, "Undo keeps skipped suggestions skipped")
    }

    // MARK: Service

    /// Waits on the service, not the note: a note no model could take is deleted.
    private func waitUntilDone(_ note: PhotoNote, _ service: PhotoNoteService) async {
        for _ in 0..<1000 where !service.runningNoteIDs.isEmpty { await Task.yield() }
    }

    func testOrganizeSendsOnlyTheWordsAndWritesPlaceFixesButNoMemory() async throws {
        let context = try makeContext()
        let harbor = Place(name: "Harbor")
        context.insert(harbor)
        let item = insertItem("a", place: harbor, latitude: 0.001, longitude: 0.002, in: context)
        context.insert(Memory(text: "It was Old Lane", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: item))
        try context.save()
        let capture = CapturingOrganizer()
        let service = try makeService({ [capture] })

        let note = try XCTUnwrap(service.organize("  It was Old Lane  ", for: item, context: context))
        XCTAssertEqual(note.text, "It was Old Lane")
        XCTAssertTrue(service.isRunning(note), "A just-handed note counts as organizing at once")
        await waitUntilDone(note, service)
        XCTAssertFalse(service.isRunning(note))

        XCTAssertEqual(capture.received?.noteText, "It was Old Lane")
        XCTAssertEqual(capture.received?.placeName, "Harbor")
        XCTAssertEqual(note.organizerLabel, "Capture")
        // The model answered only with a memory: the words already are one.
        XCTAssertTrue(note.suggestions.isEmpty)
        XCTAssertEqual(note.status, .nothingFound)
        XCTAssertEqual(item.memories.map(\.text), ["It was Old Lane"], "The person's words are never rewritten")
        XCTAssertNil(service.organize("   ", for: item, context: context), "Blank words are not organized")
    }

    func testOrganizeWritesPlaceDescriptionAndDayLineAtOnceAndUndoTakesThemBack() async throws {
        let context = try makeContext()
        let harbor = Place(name: "Harbor")
        context.insert(harbor)
        let item = insertItem("a", place: harbor, tripID: "trip-1", in: context)
        context.insert(Memory(text: "Old Lane, steep steps, best day", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: item))
        try context.save()
        let service = try makeService({
            [StubOrganizer(outcome: .success(NoteOrganizerResult(placeName: "Old Lane", placeDescription: "Steep steps.", memory: "Best day", memoryScope: "day")))]
        })
        let note = try XCTUnwrap(service.organize("Old Lane, steep steps, best day", for: item, context: context))
        XCTAssertTrue(service.isOrganizing(item), "The photo shows that AI is reading its words")
        await waitUntilDone(note, service)
        XCTAssertFalse(service.isOrganizing(item))

        XCTAssertEqual(Set(note.suggestions.map(\.kind)), [.placeCorrection, .placeDescription, .memory])
        XCTAssertEqual(note.suggestions.map(\.decision), [.accepted, .accepted, .accepted], "Nothing waits for a choice")
        XCTAssertEqual(note.status, .done)
        XCTAssertEqual(item.effectivePlaceName, "Old Lane")
        XCTAssertEqual(service.placeFix(for: item)?.noteID, note.id, "The place line can mark the fix AI")
        let revealKey: String = PhotoNoteService.PlaceFix.revealKey(noteID: note.id, mediaID: item.id)
        XCTAssertTrue(InkReveal.consume(revealKey), "The new place name comes in like ink")
        XCTAssertFalse(InkReveal.consume(revealKey), "Only once")
        XCTAssertEqual(try context.fetch(FetchDescriptor<PlaceNote>()).map(\.sourceNoteID), [note.id])
        let dayLines = try context.fetch(FetchDescriptor<CollectionMemory>())
        XCTAssertEqual(dayLines.map(\.text), ["Best day"])
        XCTAssertEqual(dayLines.map(\.scope), [.day])
        XCTAssertEqual(dayLines.map(\.sourceNoteID), [note.id])
        XCTAssertEqual(item.memories.map(\.text), ["Old Lane, steep steps, best day"], "The person's words are never rewritten")

        // After a relaunch the place line still knows the fix was AI's.
        let reloaded = try makeService({ [] })
        reloaded.loadPlaceFixes(context: context)
        XCTAssertEqual(reloaded.placeFix(for: item)?.writtenName, "Old Lane", "Fixes are read back after a relaunch")

        service.undo(noteID: note.id, context: context)
        XCTAssertEqual(item.effectivePlaceName, "Harbor")
        XCTAssertNil(service.placeFix(for: item))
        XCTAssertTrue(try context.fetch(FetchDescriptor<PlaceNote>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<CollectionMemory>()).isEmpty)
        XCTAssertEqual(item.memories.map(\.text), ["Old Lane, steep steps, best day"], "Undo never touches the person's words")
        XCTAssertFalse(note.suggestions.contains { $0.decision == .pending }, "Nothing is offered again")
        XCTAssertEqual(note.status, .done)
    }

    func testUndoNeverTouchesAMemoryAnOlderNoteWrote() throws {
        let context = try makeContext()
        let harbor = Place(name: "Harbor")
        context.insert(harbor)
        let item = insertItem("a", place: harbor, in: context)
        try context.save()
        // From before words were saved as typed: the note wrote the photo
        // memory (the only copy of those words) and fixed the place.
        let note = PhotoNote(mediaID: "a", text: "This is Old Lane, lovely", createdAt: base, status: .ready)
        note.suggestions = [
            NoteSuggestion(id: "c", kind: .placeCorrection, text: "Old Lane", previousPlaceName: "Harbor"),
            NoteSuggestion(id: "m", kind: .memory, text: "Lovely", scope: .photo)
        ]
        context.insert(note)
        try NoteApplier.accept(["c", "m"], of: note, item: item, context: context)
        try context.save()
        XCTAssertEqual(item.ownMemory?.text, "Lovely")

        let service = try makeService({ [] })
        service.loadPlaceFixes(context: context)
        XCTAssertEqual(service.placeFix(for: item)?.noteID, note.id)
        service.undo(noteID: note.id, context: context)
        XCTAssertEqual(item.effectivePlaceName, "Harbor", "The AI place fix is taken back")
        XCTAssertEqual(item.ownMemory?.text, "Lovely", "The person's memory is never taken back")
    }

    func testUndoTakesBackTheNewestDescriptionAndLeavesThePartnersNotesAlone() async throws {
        let context = try makeContext()
        let lane = Place(name: "Old Lane")
        context.insert(lane)
        let item = insertItem("a", place: lane, in: context)
        context.insert(PlaceNote(placeName: "Old Lane", text: "Written by hand."))
        try context.save()
        let service = try makeService({
            [StubOrganizer(outcome: .success(NoteOrganizerResult(placeDescription: "Steep steps.")))]
        })
        let note = try XCTUnwrap(service.organize("Steep steps", for: item, context: context))
        await waitUntilDone(note, service)
        let written: [PlaceNote] = try context.fetch(FetchDescriptor<PlaceNote>())
        XCTAssertEqual(Set(written.map(\.text)), ["Written by hand.", "Steep steps."], "Each source keeps a text of its own")
        XCTAssertEqual(written.first { $0.text == "Steep steps." }?.aiNoteID, note.id, "The AI text is what its Undo takes back")
        XCTAssertNil(written.first { $0.text == "Written by hand." }?.sourceNoteID)

        service.undo(noteID: note.id, context: context)
        let left: [PlaceNote] = try context.fetch(FetchDescriptor<PlaceNote>())
        XCTAssertEqual(left.map(\.text), ["Written by hand."])
        XCTAssertNil(left.first?.sourceNoteID, "Nothing AI-made is left to mark")

        // A note from the other person is theirs; this Mac doesn't undo it.
        let theirs = PhotoNote(mediaID: "a", authorAccountID: "partner-account", text: "Theirs", createdAt: base, status: .done)
        context.insert(theirs)
        try context.save()
        let before = theirs.updatedAt
        service.undo(noteID: theirs.id, context: context)
        XCTAssertEqual(theirs.updatedAt, before)
    }

    /// The source says who may read a text, so it outlives an edit and an Undo.
    func testARewrittenLineKeepsItsSourceButNotItsMark() async throws {
        let context = try makeContext()
        let item = insertItem("a", in: context)
        try context.save()
        let service = try makeService({
            [StubOrganizer(outcome: .success(NoteOrganizerResult(memory: "Best day", memoryScope: "day")))]
        })
        let note = try XCTUnwrap(service.organize("Best day", for: item, context: context))
        await waitUntilDone(note, service)
        let line = try XCTUnwrap(try context.fetch(FetchDescriptor<CollectionMemory>()).first)
        XCTAssertEqual(line.aiNoteID, note.id)

        // Merging chapters changes the time, not the words.
        line.updatedAt = line.createdAt.addingTimeInterval(30)
        XCTAssertEqual(line.aiNoteID, note.id)
        line.rewrite("The best day of all", inChapter: "trip")
        XCTAssertNil(line.aiNoteID, "Theirs now: no AI mark")
        service.undo(noteID: note.id, context: context)
        let left: [CollectionMemory] = try context.fetch(FetchDescriptor<CollectionMemory>())
        XCTAssertEqual(left.map(\.text), ["The best day of all"], "Undo leaves what the person rewrote")
        XCTAssertEqual(left.map { Set(SourceNotes.ids($0.sourceNoteID)) }, [[note.id, "trip:trip"]])
    }

    func testTwoNotesNeverShareOnePlaceDescription() throws {
        let context = try makeContext()
        let lane = Place(name: "Old Lane")
        context.insert(lane)
        var notes: [PhotoNote] = []
        for (id, text) in [("a", "Steep steps."), ("b", "Quiet at noon."), ("c", "Steep steps.")] {
            let item = insertItem(id, place: lane, in: context)
            let note = PhotoNote(mediaID: id, text: text, createdAt: base, status: .ready)
            note.suggestions = [NoteSuggestion(id: "d", kind: .placeDescription, text: text, placeName: "Old Lane")]
            context.insert(note)
            XCTAssertEqual(try NoteApplier.accept(["d"], of: note, item: item, context: context), 1)
            notes.append(note)
        }
        try context.save()
        let rows: [PlaceNote] = try context.fetch(FetchDescriptor<PlaceNote>())
        XCTAssertEqual(rows.map(\.text).sorted(), ["Quiet at noon.", "Steep steps.", "Steep steps."])
        XCTAssertEqual(Set(rows.map(\.placeKey)), [PlaceNote.key(for: "Old Lane")])
        XCTAssertEqual(Set(rows.map(\.sourceNoteID)), Set(notes.map { $0.id }), "The same words from two photos are two texts: one can be shared, the other not")
    }

    /// Up to 1.2.1 an edit cut a line's source, and a place description took
    /// in the words of several notes under the newest one's name.
    func testTextsOfEarlierVersionsGetTheirSourceBack() throws {
        let context = try makeContext()
        let edited = CollectionMemory(id: "edited", scope: .day, scopeKey: "2026-01-01", text: "Rewritten", createdAt: base)
        edited.updatedAt = base.addingTimeInterval(60)
        let typed = CollectionMemory(id: "typed", scope: .day, scopeKey: "2026-01-01", text: "Typed", createdAt: base)
        let one = PlaceNote(id: "one", placeName: "Harbor", text: "By hand.\nOf n1", updatedAt: base)
        let mixed = PlaceNote(id: "mixed", placeName: "Old Lane", text: "Of n1\nOf n2", updatedAt: base, sourceNoteID: "n2")
        for line in [edited, typed] { context.insert(line) }
        for text in [one, mixed] { context.insert(text) }
        typealias Change = PhotoNoteUndoRecord.TextChange
        for id in ["n1", "n2"] {
            let note = PhotoNote(id: id, mediaID: id, text: id, createdAt: base, status: .done)
            var record = PhotoNoteUndoRecord()
            if id == "n1" {
                record.collectionMemoryIDs = ["edited"]
                record.placeNotes = [
                    Change(recordID: "one", previousText: "By hand.", created: false, writtenText: one.text),
                    Change(recordID: "mixed", previousText: nil, created: true, writtenText: "Of n1")
                ]
            } else {
                record.placeNotes = [Change(recordID: "mixed", previousText: "Of n1", created: false, writtenText: mixed.text)]
            }
            note.undoRecord = record
            context.insert(note)
        }
        try context.save()

        let service = try makeService({ [] })
        service.loadPlaceFixes(context: context)
        XCTAssertEqual(edited.sourceNoteID, "kept:n1")
        XCTAssertNil(edited.aiNoteID)
        XCTAssertEqual(edited.updatedAt, base.addingTimeInterval(60), "Naming the source is not an edit")
        XCTAssertNil(typed.sourceNoteID, "Typed words come from no note")
        XCTAssertEqual(one.sourceNoteID, "n1")
        XCTAssertEqual(mixed.sourceNoteID, "kept:n1,n2")
        XCTAssertNil(mixed.aiNoteID)

        // Cut again after launch, as by an edit that arrives late: Undo names
        // the source before the note forgets the line.
        edited.sourceNoteID = nil
        // The first note's words are under the second's, so they stay, and
        // the text must not become the second note's alone.
        service.undo(noteID: "n1", context: context)
        XCTAssertEqual(one.text, "By hand.")
        XCTAssertNil(one.sourceNoteID)
        XCTAssertEqual(mixed.text, "Of n1\nOf n2")
        XCTAssertEqual(mixed.sourceNoteID, "kept:n1,n2")
        XCTAssertEqual(edited.text, "Rewritten")
        XCTAssertEqual(edited.sourceNoteID, "kept:n1")
    }

    /// A chapter's page shows every own line of the day; a change made there
    /// may be about that chapter, whoever saw the line until now.
    func testWordsChangedOnAnotherChaptersPageNameBoth() {
        let line = CollectionMemory(scope: .day, scopeKey: "2026-01-01", text: "Open", sourceNoteID: SourceNotes.chapters(["shared"]))
        line.rewrite("Open, edited", inChapter: "shared")
        XCTAssertEqual(line.sourceNoteID, "kept:trip:shared")
        line.rewrite("Open, secret", inChapter: "private")
        XCTAssertEqual(line.sourceNoteID, "kept:trip:private,trip:shared")
        line.rewrite("Open, secret, more", inChapter: "shared")
        XCTAssertEqual(line.sourceNoteID, "kept:trip:private,trip:shared")
        let chapter = CollectionMemory(scope: .trip, scopeKey: "shared", text: "Typed")
        chapter.rewrite("Edited", inChapter: "shared")
        XCTAssertNil(chapter.sourceNoteID, "Words about a chapter follow it")
        let old = CollectionMemory(scope: .day, scopeKey: "2026-01-01", text: "Old")
        old.rewrite("Old, edited", inChapter: "shared")
        XCTAssertNil(old.sourceNoteID, "Named for all chapters of the day, not for this one alone")
    }

    /// Taking back an earlier version takes back the chapters its words came
    /// from, and what it replaces keeps its own.
    func testWordsTakenBackNameTheirChaptersAgain() throws {
        let context = try makeContext()
        let line = CollectionMemory(id: "line", scope: .day, scopeKey: "2026-01-01", text: "Open", sourceNoteID: SourceNotes.chapters(["shared"]))
        context.insert(line)
        let named = MemoryRevision(
            id: "named", memoryID: "line", text: "Secret", baseRevision: 0,
            reason: SyncMerger.conflictReason(for: .collectionMemory, source: SourceNotes.chapters(["private"]))
        )
        let old = MemoryRevision(id: "old", memoryID: "line", text: "Older", baseRevision: 0, reason: "conflict:CollectionMemory")
        for revision in [named, old] { context.insert(revision) }
        try context.save()
        let kept = ConflictRevisionStore.restore(named, into: line, in: context)
        XCTAssertEqual(line.text, "Secret")
        XCTAssertEqual(line.sourceNoteID, "kept:trip:private,trip:shared")
        XCTAssertEqual(SyncMerger.source(ofRevisionReason: kept?.reason), "kept:trip:shared")
        ConflictRevisionStore.restore(old, into: line, in: context)
        XCTAssertEqual(line.sourceNoteID, "kept:trip:private,trip:shared,unknown", "Nobody knows where it was written")
    }

    /// Up to 1.2.2 words typed about a day did not say in which chapter.
    func testOldWordsAboutADayGetTheirChaptersNamed() throws {
        let context = try makeContext()
        for (id, day, trip) in [("a", "2026-01-01", "t1"), ("b", "2026-01-02", "t1"), ("c", "2026-01-02", "t2"), ("d", "2026-01-03", "t1"), ("e", "2026-01-03", nil)] as [(String, String, String?)] {
            let item = insertItem(id, in: context)
            item.localDayKey = day
            item.tripID = trip
        }
        var lines: [String: CollectionMemory] = [:]
        for day in ["2026-01-01", "2026-01-02", "2026-01-03", "2026-01-04"] {
            let line = CollectionMemory(id: day, scope: .day, scopeKey: day, text: "Typed", createdAt: base)
            context.insert(line)
            lines[day] = line
        }
        let theirs = CollectionMemory(id: "theirs", scope: .day, scopeKey: "2026-01-01", text: "Theirs", authorAccountID: "someone-else", createdAt: base)
        let chapter = CollectionMemory(id: "chapter", scope: .trip, scopeKey: "t1", text: "Typed", createdAt: base)
        let place = PlaceNote(id: "place", placeName: "Harbor", text: "By hand.", updatedAt: base)
        context.insert(theirs)
        context.insert(chapter)
        context.insert(place)
        try context.save()

        try NoteApplier.nameChapters(context: context)
        XCTAssertEqual(lines["2026-01-01"]?.sourceNoteID, "kept:trip:t1")
        XCTAssertEqual(lines["2026-01-02"]?.sourceNoteID, "kept:trip:t1,trip:t2")
        XCTAssertEqual(lines["2026-01-03"]?.sourceNoteID, "kept:unknown", "One photo of the day is in no chapter")
        XCTAssertNil(lines["2026-01-04"]?.sourceNoteID, "No photo yet: asked again at the next launch")
        XCTAssertEqual(lines["2026-01-01"]?.updatedAt, base, "Naming the chapter is not an edit")
        XCTAssertNil(theirs.sourceNoteID)
        XCTAssertNil(chapter.sourceNoteID)
        XCTAssertEqual(place.sourceNoteID, "kept:unknown")
        XCTAssertNil(lines["2026-01-01"]?.aiNoteID)
    }

    func testAnOldAnthropicKeyMovesToTheCustomModelOnlyWhenTheKeychainAnswers() throws {
        // Found: the key and Anthropic's address move over.
        let found = try makeDefaults()
        found.set("https://models.example.com/v1", forKey: AISettings.baseURLKey)
        var stored: [(String, CloudProvider)] = []
        AISettings.moveOldAnthropicSetup(defaults: found, lookup: { $0 == .claude ? .found("old-key") : .notFound }, store: { stored.append(($0, $1)); return true })
        XCTAssertEqual(stored.map { $0.0 }, ["old-key"])
        XCTAssertEqual(stored.map { $0.1 }, [.openAICompatible])
        XCTAssertEqual(found.string(forKey: AISettings.baseURLKey), "https://api.anthropic.com/v1", "A stale address from trying another service is replaced")
        XCTAssertNil(found.string(forKey: AISettings.modelKey), "No model was named, so none is kept as if it were chosen")
        XCTAssertEqual(found.string(forKey: AISettings.providerKey), CloudProvider.openAICompatible.rawValue)
        XCTAssertEqual(found.string(forKey: AISettings.keyHostKey), "api.anthropic.com", "The key is Anthropic's, and goes nowhere else")

        // No key: just the custom model from now on.
        let none = try makeDefaults()
        AISettings.moveOldAnthropicSetup(defaults: none, lookup: { _ in .notFound }, store: { _, _ in XCTFail("Nothing to store"); return false })
        XCTAssertEqual(none.string(forKey: AISettings.providerKey), CloudProvider.openAICompatible.rawValue)
        XCTAssertNil(none.string(forKey: AISettings.baseURLKey))
        XCTAssertNil(none.string(forKey: AISettings.keyHostKey))

        // Keychain locked or access denied: nothing changes, tried again later.
        let locked = try makeDefaults()
        AISettings.moveOldAnthropicSetup(defaults: locked, lookup: { _ in .failed }, store: { _, _ in XCTFail("Nothing to store"); return false })
        XCTAssertNil(locked.string(forKey: AISettings.providerKey))

        // Already moved: left alone.
        let moved = try makeDefaults()
        moved.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
        AISettings.moveOldAnthropicSetup(defaults: moved, lookup: { _ in XCTFail("No lookup needed"); return .notFound }, store: { _, _ in false })
    }

    func testOnlyDayAndTripLinesThatHaveAPlaceToGoAreKept() {
        let dated = MediaItem(id: "dated", captureDate: base, title: "dated", tripID: "trip-1")
        let undated = MediaItem(id: "undated", title: "undated")
        let suggestions = [
            NoteSuggestion(id: "p", kind: .placeCorrection, text: "Old Lane"),
            NoteSuggestion(id: "photo", kind: .memory, text: "Lovely", scope: .photo),
            NoteSuggestion(id: "day", kind: .memory, text: "Best day", scope: .day),
            NoteSuggestion(id: "trip", kind: .memory, text: "Best trip", scope: .trip)
        ]
        XCTAssertEqual(NoteApplier.suggestionsAfterWords(suggestions, item: dated).map(\.id), ["p", "day", "trip"])
        XCTAssertEqual(NoteApplier.suggestionsAfterWords(suggestions, item: undated).map(\.id), ["p"])
    }

    func testAIStartsOnAndTurnsOffCompletely() throws {
        let context = try makeContext()
        let item = insertItem("a", in: context)
        let service = try makeService({ [] })
        XCTAssertNil(service.organize("Lovely evening", for: item, context: context))
        XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty)

        var settings = AISettings()
        XCTAssertTrue(settings.enabled, "AI starts turned on")
        let defaults = try makeDefaults()
        XCTAssertTrue(AISettings.load(from: defaults).enabled)
        defaults.set(false, forKey: AISettings.enabledKey)
        XCTAssertFalse(AISettings.load(from: defaults).enabled)
        settings.enabled = false
        XCTAssertTrue(NoteOrganizerFactory.organizers(settings: settings, apiKey: { _ in "k" }).isEmpty, "Off sends nothing")
    }

    func testWithNoModelTheNoteGoesWhileAModelThatGaveNoAnswerKeepsIt() async throws {
        let context = try makeContext()
        let item = insertItem("a", in: context)
        context.insert(Memory(text: "Lovely", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: item))
        try context.save()

        let unavailable = try makeService({
            [StubOrganizer(outcome: .failure(AIFailure(.unavailable, detail: "Apple Intelligence is off")))]
        })
        let onDevice = try XCTUnwrap(unavailable.organize("Lovely", for: item, context: context))
        await waitUntilDone(onDevice, unavailable)
        // No key is a model that isn't set up, not a failure.
        let keyless = try makeService({
            [NoteOrganizerFactory.cloudOrganizer(settings: AISettings(), apiKey: { _ in nil })]
        })
        let noKey = try XCTUnwrap(keyless.organize("Lovely", for: item, context: context))
        await waitUntilDone(noKey, keyless)
        // No model to wait for, and the words are the memory already: no
        // dead copies are kept.
        XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty)

        // A model that is set up but can't be reached keeps the words for
        // later (12-05 review, item 5), without a word under the memory; also
        // after this Mac's own model couldn't run.
        let offline = try makeService({
            [
                StubOrganizer(outcome: .failure(AIFailure(.unavailable, detail: "off"))),
                StubOrganizer(outcome: .failure(AIFailure.network(code: -1009)))
            ]
        })
        let unsent = try XCTUnwrap(offline.organize("Lovely", for: item, context: context))
        await waitUntilDone(unsent, offline)
        XCTAssertEqual(unsent.status, .waiting)
        XCTAssertEqual(unsent.failure?.kind, .offline)
        XCTAssertNil(offline.reminder(for: item), "Words written offline wait without a word")
        XCTAssertEqual(offline.gate, .closed(forNetwork: true))
        context.delete(unsent)
        try context.save()

        let fallback = try makeService({
            [
                StubOrganizer(outcome: .failure(AIFailure(.unavailable, detail: "off"))),
                StubOrganizer(label: "Cloud", outcome: .success(NoteOrganizerResult()))
            ]
        })
        let found = try XCTUnwrap(fallback.organize("Lovely", for: item, context: context))
        await waitUntilDone(found, fallback)
        XCTAssertEqual(found.status, .nothingFound)
        XCTAssertEqual(found.organizerLabel, "Cloud")

        let failing = try makeService({ [StubOrganizer(outcome: .failure(AIFailure(.badAnswer)))] })
        let failed = try XCTUnwrap(failing.organize("Lovely", for: item, context: context))
        await waitUntilDone(failed, failing)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.text, "Lovely")
        XCTAssertEqual(failed.failure?.kind, .badAnswer)
        XCTAssertEqual(failing.reminder(for: item)?.kind, .badAnswer, "Its memory says why")

        // A key the service refuses is kept as that, to say so.
        let refusing = try makeService({ [StubOrganizer(outcome: .failure(AIFailure.http(status: 401)))] })
        let refused = try XCTUnwrap(refusing.organize("Lovely", for: item, context: context))
        await waitUntilDone(refused, refusing)
        XCTAssertEqual(refused.status, .failed)
        XCTAssertEqual(refused.failure, AIFailure(.badKey, status: 401, detail: "HTTP 401"))
    }

    // MARK: Kept words (12-05 review, item 5)

    /// A photo with the person's memory, as `MemoryEditor` leaves it before
    /// the AI is asked.
    @discardableResult
    private func photo(_ id: String, memory: String, minutes: Double = 0, in context: ModelContext) throws -> MediaItem {
        let item = insertItem(id, minutes: minutes, in: context)
        context.insert(Memory(text: memory, author: .me, authorAccountID: MomentsAccount.localID, mediaItem: item))
        try context.save()
        return item
    }

    /// A service that tries kept words only when the test says so.
    private func startedService(_ organizer: ScriptedOrganizer, context: ModelContext, defaults: UserDefaults? = nil) throws -> PhotoNoteService {
        let service = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: try defaults ?? makeDefaults())
        service.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        return service
    }

    private func lastFailure(in defaults: UserDefaults) -> LastOrganizeFailure? {
        LastOrganizeFailure(stored: defaults.string(forKey: PhotoNoteService.lastFailureKey))
    }

    func testAKeyTheServiceRefusesIsToldOnceAndTheWordsGoOnceTheSetupWorks() async throws {
        let context = try makeContext()
        let first = try photo("a", memory: "Synthetic memory: the café by the river", in: context)
        let second = try photo("b", memory: "Synthetic memory: the bridge", minutes: 5, in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let defaults = try makeDefaults()
        let service = try startedService(organizer, context: context, defaults: defaults)

        let a = try XCTUnwrap(service.organize("Synthetic memory: the café by the river", for: first, context: context))
        await waitUntilDone(a, service)
        XCTAssertEqual(a.status, .failed)
        XCTAssertEqual(service.reminder(for: first)?.kind, .badKey, "The memory says why")
        XCTAssertEqual(lastFailure(in: defaults)?.failure.kind, .badKey, "Settings shows it after a relaunch too")
        XCTAssertEqual(service.gate, .closed(forNetwork: false))
        XCTAssertEqual(service.reopensAfter, 600, "Tried again in ten minutes, in case the key was put right elsewhere")

        let b = try XCTUnwrap(service.organize("Synthetic memory: the bridge", for: second, context: context))
        await waitUntilDone(b, service)
        XCTAssertEqual(b.status, .waiting, "The same reason is told once")
        XCTAssertEqual(b.failure?.kind, .badKey)
        XCTAssertNil(service.reminder(for: second))
        XCTAssertEqual(service.reminder(for: first)?.kind, .badKey)

        // Settings' test got an answer with the new key: both go now.
        organizer.outcome = .success(NoteOrganizerResult())
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(a.status, .nothingFound)
        XCTAssertEqual(b.status, .nothingFound)
        XCTAssertNil(a.failure)
        XCTAssertNil(service.reminder(for: first), "The line goes once the words got through")
        XCTAssertNil(lastFailure(in: defaults), "Settings no longer shows the old failure")
        XCTAssertEqual(service.gate, .open)
        XCTAssertNil(service.reopensAfter)
        XCTAssertEqual(organizer.asked.count, 4)
    }

    func testSettingsFindingTheSetupWorkingReachesTheService() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 402)))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(service.reminder(for: item)?.kind, .noBalance)

        organizer.outcome = .success(NoteOrganizerResult())
        NotificationCenter.default.post(name: .aiSetupWorks, object: nil)
        for _ in 0..<2000 where note.status != .nothingFound {
            await Task.yield()
            await service.roundFinished()
        }
        XCTAssertEqual(note.status, .nothingFound)
        XCTAssertNil(service.reminder(for: item))
    }

    func testWordsWrittenOfflineWaitWithoutAWordAndGoWhenTheNetworkComesBack() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory on the train", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.network(code: -1009)))
        let defaults = try makeDefaults()
        let service = try startedService(organizer, context: context, defaults: defaults)
        service.networkChanged(online: false)

        let note = try XCTUnwrap(service.organize("Synthetic memory on the train", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(note.status, .waiting, "Not dropped")
        XCTAssertNil(service.reminder(for: item), "Nothing to do for the person: no line")
        XCTAssertEqual(service.gate, .closed(forNetwork: true))
        XCTAssertNil(service.reopensAfter, "No tries while this Mac knows it is offline")
        XCTAssertEqual(lastFailure(in: defaults)?.failure.kind, .offline)
        XCTAssertEqual(lastFailure(in: defaults)?.failure.fixesItself, true, "Settings shows a clock")

        organizer.outcome = .success(NoteOrganizerResult())
        service.networkChanged(online: true)
        await service.roundFinished()
        XCTAssertEqual(note.status, .nothingFound)
        XCTAssertEqual(organizer.asked, ["Synthetic memory on the train", "Synthetic memory on the train"])
        XCTAssertEqual(service.gate, .open)
        XCTAssertNil(lastFailure(in: defaults))
    }

    func testTroubleThatPassesByItselfIsTriedAFewTimesThenToldOnce() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 500)))
        let service = try startedService(organizer, context: context)

        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(note.status, .waiting)
        XCTAssertNil(service.reminder(for: item))
        XCTAssertEqual(service.reopensAfter, 60)

        // Each pause longer than the last; no word yet.
        for expected: Double in [300, 1800, 7200, 7200] {
            service.pauseEnded()
            await service.roundFinished()
            XCTAssertEqual(note.status, .waiting)
            XCTAssertNil(service.reminder(for: item))
            XCTAssertEqual(service.reopensAfter, expected)
        }
        // The fifth try again in a row: said under the memory, and no more
        // tries by themselves.
        service.pauseEnded()
        await service.roundFinished()
        XCTAssertEqual(note.status, .failed)
        XCTAssertEqual(service.reminder(for: item)?.kind, .serverError)
        XCTAssertEqual(service.gate, .closed(forNetwork: false))
        XCTAssertNil(service.reopensAfter)
        XCTAssertEqual(organizer.asked.count, 1 + OrganizeRetry.triesBeforeTelling)
    }

    func testAWaitTheServiceAskedForIsKeptTo() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let body = Data(#"{"error":{"message":"Rate limit reached. Please try again in 20s.","type":"requests","code":"rate_limit_exceeded"}}"#.utf8)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 429, headers: ["Retry-After": "20"], body: body)))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(note.status, .waiting)
        XCTAssertEqual(service.reopensAfter, 20)
    }

    func testWhileOnlyThePersonCanPutItRightTheWordsAreTriedNowAndThenSlower() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 402)))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(service.reminder(for: item)?.kind, .noBalance)
        XCTAssertEqual(service.reopensAfter, 600)
        // Topped up on the website, which Settings never hears of: a try now
        // and then finds out, every six hours at the slowest.
        for expected: Double in [1800, 3600, 21_600, 21_600] {
            service.pauseEnded()
            await service.roundFinished()
            XCTAssertEqual(note.status, .failed, "Still says why")
            XCTAssertEqual(service.reopensAfter, expected)
        }
        organizer.outcome = .success(NoteOrganizerResult())
        service.pauseEnded()
        await service.roundFinished()
        XCTAssertEqual(note.status, .nothingFound)
        XCTAssertNil(service.reminder(for: item))
        XCTAssertEqual(service.gate, .open)

        // No service at the address may also be the network's doing.
        organizer.outcome = .failure(AIFailure.network(code: -1004))
        let again = try XCTUnwrap(service.organize("Synthetic memory, more", for: item, context: context))
        await waitUntilDone(again, service)
        XCTAssertEqual(service.gate, .closed(forNetwork: true))
        XCTAssertEqual(service.reminder(for: item)?.kind, .cannotConnect)
    }

    func testWordsRewrittenSinceAreDroppedNotSent() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic morning swim", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic morning swim", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertNotNil(service.reminder(for: item))

        // Rewritten before the key was put right: only the new words go.
        let memory = try XCTUnwrap(item.ownMemory)
        memory.text = "Synthetic evening walk"
        try context.save()
        organizer.outcome = .success(NoteOrganizerResult())
        service.setupWorks()
        await service.roundFinished()
        XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty, "Words no longer written are not sent")
        XCTAssertEqual(organizer.asked, ["Synthetic morning swim"])
        XCTAssertNil(service.reminder(for: item))

        // Writing again drops kept words that are gone from the memory at once.
        organizer.outcome = .failure(AIFailure.http(status: 401))
        let kept = try XCTUnwrap(service.organize("Synthetic evening walk", for: item, context: context))
        await waitUntilDone(kept, service)
        XCTAssertEqual(kept.status, .failed)
        memory.text = "Synthetic night bus"
        try context.save()
        let rewritten = try XCTUnwrap(service.organize("Synthetic night bus", for: item, context: context))
        await waitUntilDone(rewritten, service)
        let notes = try context.fetch(FetchDescriptor<PhotoNote>())
        XCTAssertEqual(notes.map(\.text), ["Synthetic night bus"])
        XCTAssertEqual(service.reminder(for: item)?.kind, .badKey, "The new words say why instead")
    }

    func testADeclinedNoteIsAskedAgainOnlyOnceTheSetupWorks() async throws {
        let context = try makeContext()
        let declined = try photo("a", memory: "Synthetic memory A", in: context)
        let waiting = try photo("b", memory: "Synthetic memory B", minutes: 5, in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure(.refused)))
        let service = try startedService(organizer, context: context)
        let a = try XCTUnwrap(service.organize("Synthetic memory A", for: declined, context: context))
        await waitUntilDone(a, service)
        XCTAssertEqual(service.reminder(for: declined)?.kind, .refused)
        XCTAssertEqual(service.gate, .open, "One note declined says nothing about the others")

        // Another kept note goes in the next round; the declined one doesn't.
        organizer.outcome = .failure(AIFailure.network(code: -1009))
        let b = try XCTUnwrap(service.organize("Synthetic memory B", for: waiting, context: context))
        await waitUntilDone(b, service)
        organizer.outcome = .success(NoteOrganizerResult())
        service.networkChanged(online: false)
        service.networkChanged(online: true)
        await service.roundFinished()
        XCTAssertEqual(b.status, .nothingFound)
        XCTAssertEqual(a.status, .failed)
        XCTAssertEqual(organizer.asked, ["Synthetic memory A", "Synthetic memory B", "Synthetic memory B"])

        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(a.status, .nothingFound)
        XCTAssertNil(service.reminder(for: declined))
    }

    func testALaunchKeepsWhatAModelWasReadingAndTellsEachReasonOnce() async throws {
        let context = try makeContext()
        let now = Date()
        var notes: [String: PhotoNote] = [:]
        let kinds: [(id: String, status: PhotoNoteStatus, failure: AIFailure?, daysAgo: Double)] = [
            ("reading", .organizing, nil, 0),
            ("key-older", .failed, AIFailure(.badKey, status: 401), 2),
            ("key-newer", .failed, AIFailure(.badKey, status: 401), 1),
            ("balance", .failed, AIFailure(.noBalance, status: 402), 3),
            ("long-ago", .failed, AIFailure(.quotaUsedUp, status: 429), 40),
            ("partner", .failed, AIFailure(.forbidden, status: 403), 1),
        ]
        for (index, kind) in kinds.enumerated() {
            let item = try photo("photo-\(kind.id)", memory: "Synthetic words \(kind.id)", minutes: Double(index), in: context)
            let note = PhotoNote(mediaID: item.id, text: "Synthetic words \(kind.id)", createdAt: now.addingTimeInterval(-kind.daysAgo * 86_400), status: kind.status)
            if kind.id == "partner" { note.authorAccountID = "partner-account" }
            note.failure = kind.failure
            context.insert(note)
            notes[kind.id] = note
        }
        try context.save()

        let organizer = ScriptedOrganizer(.success(NoteOrganizerResult()))
        // Kept by this version: marks were made before these notes.
        let defaults = try makeDefaults()
        defaults.set(now.addingTimeInterval(-50 * 86_400), forKey: PhotoNoteService.marksSinceKey)
        let service = try startedService(organizer, context: context, defaults: defaults)
        XCTAssertEqual(notes["reading"]?.status, .waiting, "A note a model was reading when the app quit waits again")
        XCTAssertEqual(notes["key-newer"]?.status, .failed)
        XCTAssertEqual(notes["key-older"]?.status, .waiting, "One memory says each reason")
        XCTAssertEqual(notes["balance"]?.status, .failed)
        XCTAssertEqual(notes["long-ago"]?.status, .waiting, "Words from long ago say nothing")
        XCTAssertEqual(notes["partner"]?.status, .failed, "The partner's notes are not this Mac's to try")
        let keyNewer = try XCTUnwrap(notes["key-newer"])
        let balance = try XCTUnwrap(notes["balance"])
        XCTAssertEqual(Set(service.reminders.keys), Set([keyNewer.id, balance.id]))

        service.tryKeptNotes()
        await service.roundFinished()
        XCTAssertEqual(Set(organizer.asked), ["Synthetic words reading", "Synthetic words key-older", "Synthetic words key-newer", "Synthetic words balance"])
        XCTAssertEqual(notes["long-ago"]?.status, .waiting, "Not sent again by itself")
        XCTAssertTrue(service.reminders.isEmpty)
    }

    func testAFailureLeavesNoWordsOfTheServiceInSettings() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Dinner by the lake with ZZNOTE", in: context)
        let failure = AIFailure(.badRequest, status: 400, detail: "Flagged: “ZZNOTE”")
        let organizer = ScriptedOrganizer(.failure(failure))
        let defaults = try makeDefaults()
        let service = try startedService(organizer, context: context, defaults: defaults)
        let note = try XCTUnwrap(service.organize("Dinner by the lake with ZZNOTE", for: item, context: context))
        await waitUntilDone(note, service)
        let stored = try XCTUnwrap(defaults.string(forKey: PhotoNoteService.lastFailureKey))
        XCTAssertFalse(stored.contains("ZZNOTE"), stored)
        XCTAssertEqual(lastFailure(in: defaults)?.failure.kind, .badRequest)
    }

    /// A started service asking whichever models `chosen` names now.
    private func startedService(_ chosen: ChosenModels, context: ModelContext) throws -> PhotoNoteService {
        let service = PhotoNoteService(makeOrganizers: { chosen.list }, defaults: try makeDefaults())
        service.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        return service
    }

    func testWordsTheOnDeviceModelReadGoToNoOtherModel() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory on this Mac", in: context)
        let onDevice = ScriptedOrganizer(.failure(AIFailure(.other, detail: "Synthetic guardrail")))
        onDevice.staysOnDevice = true
        let custom = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let chosen = ChosenModels([onDevice, custom])
        let service = try startedService(chosen, context: context)
        let markedWhileReading = Seen<Bool>()
        onDevice.during = { markedWhileReading.value = try context.fetch(FetchDescriptor<PhotoNote>()).first?.staysOnDevice }

        let note = try XCTUnwrap(service.organize("Synthetic memory on this Mac", for: item, context: context))
        await waitUntilDone(note, service)
        onDevice.during = nil
        XCTAssertEqual(markedWhileReading.value, true, "Marked before it reads, so a quit half way keeps the mark")
        XCTAssertEqual(note.status, .failed)
        XCTAssertTrue(note.staysOnDevice)
        XCTAssertEqual(service.reminder(for: item)?.kind, .other)
        XCTAssertTrue(custom.asked.isEmpty, "Written while this Mac's model could run: the words never leave it")

        // This Mac's model can't run when they are tried again: the custom
        // model, next in line, still doesn't get them, and they are looked
        // at again later.
        onDevice.outcome = .failure(AIFailure(.unavailable, detail: "Synthetic: not ready"))
        service.pauseEnded()
        await service.roundFinished()
        XCTAssertTrue(custom.asked.isEmpty)
        XCTAssertTrue(note.staysOnDevice)
        XCTAssertEqual(note.status, .failed, "Still says why")
        XCTAssertEqual(service.gate, .closed(forNetwork: false))
        XCTAssertEqual(service.reopensAfter, 600)

        // The custom model chosen in Settings and found working: not these
        // words, which wait without a line nothing in Settings could clear.
        chosen.list = [custom]
        service.setupWorks()
        await service.roundFinished()
        XCTAssertTrue(custom.asked.isEmpty)
        XCTAssertEqual(note.status, .waiting)
        XCTAssertNil(service.reminder(for: item))

        // Back on this Mac's model, which answers now.
        onDevice.outcome = .success(NoteOrganizerResult())
        chosen.list = [onDevice, custom]
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(note.status, .nothingFound)
        XCTAssertNil(service.reminder(for: item))
        XCTAssertTrue(custom.asked.isEmpty)
        XCTAssertEqual(onDevice.asked.count, 3)
    }

    func testWordsTheOnDeviceModelCouldNotRunOnGoToTheCustomModelAsBefore() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let onDevice = ScriptedOrganizer(.failure(AIFailure(.unavailable, detail: "Synthetic: off")))
        onDevice.staysOnDevice = true
        let custom = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let service = try startedService(ChosenModels([onDevice, custom]), context: context)

        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertFalse(note.staysOnDevice, "This Mac's model couldn't run, so it never read them")
        XCTAssertEqual(service.reminder(for: item)?.kind, .badKey)

        custom.outcome = .success(NoteOrganizerResult())
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(note.status, .nothingFound)
        XCTAssertEqual(custom.asked.count, 2)
    }

    func testAnOnDeviceReadStoppedHalfWayGoesToNoOtherModel() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let onDevice = ScriptedOrganizer(.success(NoteOrganizerResult()))
        onDevice.staysOnDevice = true
        onDevice.during = { throw CancellationError() }
        let custom = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let service = try startedService(ChosenModels([onDevice, custom]), context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertTrue(custom.asked.isEmpty, "Stopped half way: still read on this Mac")
        XCTAssertTrue(note.staysOnDevice)
        XCTAssertEqual(note.status, .waiting)
        XCTAssertNil(service.reminder(for: item))
    }

    func testTheSetupFoundWorkingWhileAnOldAnswerIsUnderWayIsNotLost() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let defaults = try makeDefaults()
        let service = try startedService(organizer, context: context, defaults: defaults)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(service.reminder(for: item)?.kind, .badKey)

        // Settings finds the new key working while a try with the old one
        // is still waiting for its answer, which then says no.
        organizer.outcome = .success(NoteOrganizerResult())
        let fired = Seen<Bool>()
        // Weakly: the service holds the organizer, and a service kept alive
        // past its test would answer a later test's signal from a store
        // already gone.
        organizer.during = { [weak service] in
            guard fired.value == nil else { return }
            fired.value = true
            service?.setupWorks()
            throw AIFailure.http(status: 401)
        }
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(note.status, .nothingFound, "Tried again with the new key at once")
        XCTAssertNil(service.reminder(for: item))
        XCTAssertNil(lastFailure(in: defaults))
        XCTAssertEqual(service.gate, .open)
        XCTAssertEqual(organizer.asked.count, 3)
    }

    func testAPauseTheServiceAsksForAfterTheSetupWorksStands() async throws {
        let context = try makeContext()
        let first = try photo("a", memory: "Synthetic memory A", in: context)
        let second = try photo("b", memory: "Synthetic memory B", minutes: 5, in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let service = try startedService(organizer, context: context)
        let a = try XCTUnwrap(service.organize("Synthetic memory A", for: first, context: context))
        await waitUntilDone(a, service)
        let b = try XCTUnwrap(service.organize("Synthetic memory B", for: second, context: context))
        await waitUntilDone(b, service)

        // The setup is found working again while A is read; A gets through,
        // then B meets a service asking for two minutes.
        organizer.outcome = .success(NoteOrganizerResult())
        let calls = Seen<Int>()
        let body = Data(#"{"error":{"message":"Rate limit reached.","type":"requests","code":"rate_limit_exceeded"}}"#.utf8)
        organizer.during = { [weak service] in
            calls.value = (calls.value ?? 0) + 1
            if calls.value == 1 { service?.setupWorks() }
            if calls.value == 2 { throw AIFailure.http(status: 429, headers: ["Retry-After": "120"], body: body) }
        }
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(a.status, .nothingFound)
        XCTAssertEqual(b.status, .waiting)
        XCTAssertEqual(service.gate, .closed(forNetwork: false))
        XCTAssertEqual(service.reopensAfter, 120, "Not sent again at once")
        XCTAssertEqual(organizer.asked.count, 4)
    }

    func testWithNothingKeptALaunchAsksForNoModel() async throws {
        let context = try makeContext()
        let calls = Seen<Int>()
        let service = PhotoNoteService(makeOrganizers: { () -> [any NoteOrganizing] in
            calls.value = (calls.value ?? 0) + 1
            return []
        }, defaults: try makeDefaults())
        service.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        service.tryKeptNotes()
        await service.roundFinished()
        XCTAssertNil(calls.value, "Nothing to send: the key isn't read")
    }

    func testAMemoryDeletedForGoodWhileTheModelReadsGetsNothingWritten() async throws {
        let context = try makeContext()
        let answers: [Result<NoteOrganizerResult, AIFailure>] = [
            .failure(AIFailure.http(status: 401)),
            .success(NoteOrganizerResult(placeName: "Synthetic Lane", memory: "Synthetic day line", memoryScope: "day")),
        ]
        for (index, answer) in answers.enumerated() {
            let item = try photo("p\(index)", memory: "Synthetic memory \(index)", in: context)
            let organizer = ScriptedOrganizer(answer)
            // Emptied from Recently Deleted meanwhile: the photo and its notes go.
            organizer.during = {
                for note in try context.fetch(FetchDescriptor<PhotoNote>()) { context.delete(note) }
                context.delete(item)
                try context.save()
            }
            let service = try startedService(organizer, context: context)
            let note = try XCTUnwrap(service.organize("Synthetic memory \(index)", for: item, context: context))
            await waitUntilDone(note, service)
            XCTAssertTrue(service.reminders.isEmpty, "No memory to say it under")
            XCTAssertTrue(service.placeFixes.isEmpty, "No place written")
            XCTAssertTrue(service.runningNoteIDs.isEmpty)
            XCTAssertEqual(service.gate, .open, "Nothing waits")
            XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<CollectionMemory>()).isEmpty, "No day line written")
        }
    }

    func testWordsKeptBeforeMarksWereMadeThatTheOnDeviceModelMayHaveReadStayOnThisMac() async throws {
        let context = try makeContext()
        let launchedAt = Date()
        // Kept by an earlier version: nothing says which model read them.
        var notes: [String: PhotoNote] = [:]
        let earlier: [(id: String, status: PhotoNoteStatus, failure: AIFailure?)] = [
            ("reading", .organizing, nil),
            ("on-device", .failed, AIFailure(.other, detail: "Synthetic guardrail")),
            ("old-words", .failed, AIFailure(.other, detail: "Synthetic words kept before failures were sorted")),
            ("key", .failed, AIFailure(.badKey, status: 401)),
            ("offline", .waiting, AIFailure.network(code: -1009)),
        ]
        for (index, entry) in earlier.enumerated() {
            let item = try photo("photo-\(entry.id)", memory: "Synthetic words \(entry.id)", minutes: Double(index), in: context)
            let createdAt = launchedAt.addingTimeInterval(-86_400 + Double(index) * 60)
            let note = PhotoNote(mediaID: item.id, text: "Synthetic words \(entry.id)", createdAt: createdAt, status: entry.status)
            note.failure = entry.failure
            context.insert(note)
            notes[entry.id] = note
        }
        try context.save()

        let onDevice = ScriptedOrganizer(.failure(AIFailure(.unavailable, detail: "Synthetic: not ready")))
        onDevice.staysOnDevice = true
        let custom = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let defaults = try makeDefaults()
        let service = PhotoNoteService(makeOrganizers: { [onDevice, custom] }, defaults: defaults, now: { launchedAt })
        service.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        XCTAssertEqual(notes["reading"]?.staysOnDevice, true, "A model it was reading when the app quit may have been this Mac's")
        XCTAssertEqual(notes["on-device"]?.staysOnDevice, true, "Not a service's failure")
        XCTAssertEqual(notes["old-words"]?.staysOnDevice, true)
        XCTAssertEqual(notes["key"]?.staysOnDevice, false, "A service answered: the words went to it already")
        XCTAssertEqual(notes["offline"]?.staysOnDevice, false)
        let key = try XCTUnwrap(notes["key"])
        XCTAssertEqual(Set(service.reminders.keys), [key.id], "Words waiting for this Mac's model say why again once it is asked")
        XCTAssertEqual(notes["old-words"]?.status, .waiting)

        // This Mac's model isn't ready: only the words a service had go.
        service.tryKeptNotes()
        await service.roundFinished()
        XCTAssertEqual(custom.asked, ["Synthetic words key", "Synthetic words offline"])
        XCTAssertEqual(notes["key"]?.status, .nothingFound)
        XCTAssertEqual(notes["offline"]?.status, .nothingFound)
        XCTAssertEqual(notes["reading"]?.status, .waiting)
        XCTAssertEqual(onDevice.asked.count, 5)

        // Words kept by this version are marked only by what reads them.
        let later = try photo("photo-later", memory: "Synthetic words later", minutes: 10, in: context)
        let kept = PhotoNote(mediaID: later.id, text: "Synthetic words later", createdAt: launchedAt.addingTimeInterval(60), status: .failed)
        kept.failure = AIFailure(.other, detail: "Synthetic: no status")
        context.insert(kept)
        try context.save()
        let relaunched = PhotoNoteService(makeOrganizers: { [onDevice, custom] }, defaults: defaults, now: { launchedAt.addingTimeInterval(3600) })
        relaunched.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        XCTAssertFalse(kept.staysOnDevice)
        relaunched.tryKeptNotes()
        await relaunched.roundFinished()
        XCTAssertEqual(kept.status, .nothingFound)
        XCTAssertEqual(custom.asked.last, "Synthetic words later")
        XCTAssertFalse(custom.asked.contains("Synthetic words reading"))
    }

    func testAReasonIsToldUnderAMemoryStillInTheLibrary() async throws {
        let context = try makeContext()
        let first = try photo("a", memory: "Synthetic memory A", in: context)
        let second = try photo("b", memory: "Synthetic memory B", minutes: 5, in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let defaults = try makeDefaults()
        let service = try startedService(organizer, context: context, defaults: defaults)
        let a = try XCTUnwrap(service.organize("Synthetic memory A", for: first, context: context))
        await waitUntilDone(a, service)
        XCTAssertEqual(service.reminder(for: first)?.kind, .badKey)

        // Its photo went to Recently Deleted, where no one reads the line:
        // the next memory with the same reason says it.
        first.deletedAt = Date()
        try context.save()
        let b = try XCTUnwrap(service.organize("Synthetic memory B", for: second, context: context))
        await waitUntilDone(b, service)
        XCTAssertEqual(b.status, .failed)
        XCTAssertEqual(service.reminder(for: second)?.kind, .badKey)
        XCTAssertNil(service.reminder(for: first))
        XCTAssertEqual(a.status, .waiting)

        // After a launch too, whichever is newer.
        let relaunched = try startedService(organizer, context: context, defaults: defaults)
        XCTAssertEqual(Set(relaunched.reminders.keys), [b.id])
        XCTAssertEqual(a.status, .waiting)
    }

    func testANewMemoryGettingThroughTakesTheKeptWordsAlong() async throws {
        let context = try makeContext()
        let first = try photo("a", memory: "Synthetic memory A", in: context)
        let second = try photo("b", memory: "Synthetic memory B", minutes: 5, in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 500)))
        let service = try startedService(organizer, context: context)
        let a = try XCTUnwrap(service.organize("Synthetic memory A", for: first, context: context))
        await waitUntilDone(a, service)
        XCTAssertEqual(a.status, .waiting)
        XCTAssertEqual(service.reopensAfter, 60)

        organizer.outcome = .success(NoteOrganizerResult())
        let b = try XCTUnwrap(service.organize("Synthetic memory B", for: second, context: context))
        await waitUntilDone(b, service)
        await service.roundFinished()
        XCTAssertEqual(b.status, .nothingFound)
        XCTAssertEqual(a.status, .nothingFound, "The words kept from before go too")
        XCTAssertEqual(service.gate, .open)
        XCTAssertNil(service.reopensAfter)
    }

    func testWhileAIIsOffOrNotSetUpKeptWordsStay() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.network(code: -1009)))
        let chosen = ChosenModels([organizer])
        let service = try startedService(chosen, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(note.status, .waiting)
        XCTAssertEqual(service.gate, .closed(forNetwork: true))

        // AI turned off, then the network comes back: nothing is asked.
        chosen.list = []
        organizer.outcome = .success(NoteOrganizerResult())
        service.networkChanged(online: false)
        service.networkChanged(online: true)
        await service.roundFinished()
        XCTAssertEqual(organizer.asked.count, 1)
        XCTAssertEqual(note.status, .waiting)

        // On again but not set up: the words are kept, unlike new words
        // that no model could ever take.
        chosen.list = [organizer]
        organizer.outcome = .failure(AIFailure(.notSetUp))
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(note.status, .waiting)
        XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).count, 1)
        XCTAssertEqual(service.reopensAfter, 600, "Looked at again later, as no word comes when a model gets ready")

        organizer.outcome = .success(NoteOrganizerResult())
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(note.status, .nothingFound)
    }

    func testKeptWordsUnderAPhotoInRecentlyDeletedWaitAndGoWithThePhoto() async throws {
        let context = try makeContext()
        let binned = try photo("a", memory: "Synthetic memory A", in: context)
        let removed = try photo("b", memory: "Synthetic memory B", minutes: 5, in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let service = try startedService(organizer, context: context)
        let a = try XCTUnwrap(service.organize("Synthetic memory A", for: binned, context: context))
        await waitUntilDone(a, service)
        let b = try XCTUnwrap(service.organize("Synthetic memory B", for: removed, context: context))
        await waitUntilDone(b, service)
        let bID = b.id

        // One photo in Recently Deleted, the other gone for good (a sync).
        binned.deletedAt = Date()
        context.delete(removed)
        try context.save()
        organizer.outcome = .success(NoteOrganizerResult())
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(organizer.asked, ["Synthetic memory A", "Synthetic memory B"], "Neither is sent")
        let ids = try context.fetch(FetchDescriptor<PhotoNote>()).map(\.id)
        XCTAssertEqual(ids, [a.id], "The note of a photo gone for good goes with it")
        XCTAssertFalse(ids.contains(bID))

        // Put back: its words go.
        binned.deletedAt = nil
        try context.save()
        service.setupWorks()
        await service.roundFinished()
        XCTAssertEqual(a.status, .nothingFound)
    }

    func testAPhotoAlreadyInRecentlyDeletedSendsNothingAndItsWordsGoOnceItIsPutBack() async throws {
        let context = try makeContext()
        let binned = try photo("a", memory: "Synthetic memory A", in: context)
        binned.deletedAt = Date()
        try context.save()
        let organizer = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory A", for: binned, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(organizer.asked, [], "Nothing is sent")
        XCTAssertEqual(note.status, .waiting)
        XCTAssertNil(service.reminder(for: binned))

        RecentlyDeleted.recover([binned], context: context)
        for _ in 0..<2000 where note.status != .nothingFound {
            await Task.yield()
            await service.roundFinished()
        }
        XCTAssertEqual(organizer.asked, ["Synthetic memory A"])
        XCTAssertEqual(note.status, .nothingFound)
    }

    /// The notes hear of every save, and a save in the background (an import,
    /// a sync) must not wait for the main thread because of that.
    func testABackgroundSaveEndsWhileTheMainThreadIsHeld() throws {
        let context = try makeContext()
        let service = try startedService(ScriptedOrganizer(.success(NoteOrganizerResult())), context: context)
        let container: ModelContainer = context.container
        let saved = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let background = ModelContext(container)
            background.insert(MediaItem(id: "elsewhere", captureDate: Date(timeIntervalSince1970: 1_700_000_000)))
            try? background.save()
            saved.signal()
        }
        withExtendedLifetime(service) {
            XCTAssertEqual(saved.wait(timeout: .now() + 10), .success, "a background save waited for the main thread")
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "elsewhere" })), 1)
    }

    /// Kept notes don't go by themselves on a personal plan; words held back
    /// only because the photo was deleted do, once it is put back.
    func testWordsHeldBackOnAPersonalPlanGoOnceThePhotoIsPutBack() async throws {
        let context = try makeContext()
        let binned = try photo("a", memory: "Synthetic memory A", in: context)
        binned.deletedAt = Date()
        try context.save()
        let organizer = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let defaults = try makeDefaults()
        var service: PhotoNoteService! = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: defaults, requiresManualTrigger: { true })
        service.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        let note = try XCTUnwrap(service.organize("Synthetic memory A", for: binned, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(organizer.asked, [])

        // The app starts again; the photo comes back another way (Photos, a
        // sync), beside a second row still in Recently Deleted.
        service = nil
        let relaunched = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: defaults, requiresManualTrigger: { true })
        relaunched.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        insertItem("a", in: context).deletedAt = Date()
        binned.deletedAt = nil
        try context.save()
        for _ in 0..<2000 where note.status != .nothingFound {
            await Task.yield()
            await relaunched.roundFinished()
        }
        XCTAssertEqual(organizer.asked, ["Synthetic memory A"])
        XCTAssertEqual(note.status, .nothingFound)
    }

    func testRetryOnADeletedPhotoSendsNothingAndKeepsItsLine() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory A", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory A", for: item, context: context))
        await waitUntilDone(note, service)
        item.deletedAt = Date()
        try context.save()
        XCTAssertFalse(service.retry(for: item, context: context))
        XCTAssertEqual(organizer.asked.count, 1)
        XCTAssertEqual(service.reminder(for: item)?.kind, .badKey)
        XCTAssertEqual(service.lastFailure(for: item)?.kind, .badKey)
    }

    /// One id, two rows: the one in the library counts.
    func testAPhotoWithASecondRowInRecentlyDeletedIsStillSent() async throws {
        let context = try makeContext()
        let twin = insertItem("a", in: context)
        twin.deletedAt = Date()
        let item = try photo("a", memory: "Synthetic memory A", in: context)
        let organizer = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory A", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(organizer.asked, ["Synthetic memory A"])
    }

    /// A service that rejects the reasoning parameter gets the question once
    /// more without it: not when the photo was deleted in between.
    func testTheSecondSendOfAQuestionAsksAgain() async throws {
        let context = try makeContext()
        for (deletes, expected) in [(false, 2), (true, 1)] {
            let item = try photo("photo-\(deletes)", memory: "Synthetic memory", in: context)
            let sends = SendCount()
            // A name of its own: a rejection is remembered per model.
            let endpoint = AIEndpoint(
                style: .openAICompatible, url: try XCTUnwrap(URL(string: "https://example.com/v1/chat/completions")),
                apiKey: "k", model: "synthetic-\(UUID().uuidString)", reasoningEffort: .low
            )
            let rejects = answering(400, ["error": ["message": "Unsupported parameter: reasoning_effort"]])
            let cloud = CloudOrganizer(endpoint: .success(endpoint), send: { (request: URLRequest) in
                await sends.add()
                if deletes {
                    try await MainActor.run {
                        item.deletedAt = Date()
                        try context.save()
                    }
                }
                return try await rejects(request)
            }, throttle: AIThrottle())
            let service = try makeService({ [cloud] })
            let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
            for _ in 0..<500 where !service.runningNoteIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            let count = await sends.count
            XCTAssertEqual(count, expected, "deleted in between: \(deletes)")
            if deletes { XCTAssertEqual(note.status, .waiting) }
        }
    }

    func testAPhotoDeletedWhileOneModelReadsGoesToNoOther() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory A", in: context)
        let first = ScriptedOrganizer(.failure(AIFailure.network(code: -1009)))
        first.during = {
            item.deletedAt = Date()
            try context.save()
        }
        let second = ScriptedOrganizer(.success(NoteOrganizerResult()))
        let service = try makeService({ [first, second] })
        let note = try XCTUnwrap(service.organize("Synthetic memory A", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertEqual(first.asked, ["Synthetic memory A"])
        XCTAssertEqual(second.asked, [], "The next model never gets them")
        XCTAssertEqual(note.status, .waiting)
    }

    func testWordsInLineAreNotSentOnceTheirPhotoIsDeleted() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory A", in: context)
        let sends = SendCount()
        let endpoint = AIEndpoint(style: .openAICompatible, url: try XCTUnwrap(URL(string: "https://example.com/v1/chat/completions")), apiKey: "k", model: "some-model")
        // The service has trouble; the photo is deleted in the wait.
        let throttle = AIThrottle(sleep: { (_: TimeInterval) in
            try await MainActor.run {
                item.deletedAt = Date()
                try context.save()
            }
        })
        let broken = answering(500, [:])
        let cloud = CloudOrganizer(endpoint: .success(endpoint), send: { (request: URLRequest) in
            await sends.add()
            return try await broken(request)
        }, throttle: throttle)
        let models = ChosenModels([ScriptedOrganizer(.failure(AIFailure.http(status: 401)))])
        let service = PhotoNoteService(makeOrganizers: { models.list }, defaults: try makeDefaults())
        service.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        let note = try XCTUnwrap(service.organize("Synthetic memory A", for: item, context: context))
        await waitUntilDone(note, service)

        // Tried again as background work, in line.
        models.list = [cloud]
        service.setupWorks()
        await service.roundFinished()
        let count = await sends.count
        XCTAssertEqual(count, 1, "Not sent again after the photo was deleted")
        XCTAssertNotNil(item.deletedAt, "The wait happened")
    }

    func testEmptyingAMemoryDropsItsKeptWordsAndTheLine() async throws {
        let context = try makeContext()
        let item = try photo("a", memory: "Synthetic memory", in: context)
        let organizer = ScriptedOrganizer(.failure(AIFailure.http(status: 401)))
        let service = try startedService(organizer, context: context)
        let note = try XCTUnwrap(service.organize("Synthetic memory", for: item, context: context))
        await waitUntilDone(note, service)
        XCTAssertNotNil(service.reminder(for: item))

        let memory = try XCTUnwrap(item.ownMemory)
        memory.text = ""
        try context.save()
        XCTAssertNil(service.organize("", for: item, context: context))
        XCTAssertNil(service.reminder(for: item))
        XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty)
    }

    func testAFailedOrganizingReachesTheDiagnosticsFileAsACodeOnly() async throws {
        let context = try makeContext()
        let lake = Place(name: "Lakeside ZZPLACE")
        context.insert(lake)
        let item = insertItem("a", place: lake, in: context)
        // A service that quotes the question back in its error.
        let words = "Dinner by the lake with ZZNOTE"
        let failure = AIFailure(.badRequest, status: 400, detail: "Flagged: “ZZNOTE” at Lakeside ZZPLACE")
        let failing = try makeService({ [StubOrganizer(outcome: .failure(failure))] })
        let note = try XCTUnwrap(failing.organize(words, for: item, context: context))
        await waitUntilDone(note, failing)
        XCTAssertEqual(note.status, .failed)

        // The app's own journal, as Send Diagnostics reads it.
        let text = DiagnosticsExport.report(context: nil).text
        let line = try XCTUnwrap(text.split(separator: "\n").last { $0.contains("ai organize-failed") }, text)
        XCTAssertTrue(line.hasSuffix("error=AI/400"), String(line))
        XCTAssertFalse(text.contains("ZZNOTE"), text)
        XCTAssertFalse(text.contains("ZZPLACE"), text)
    }

    func testAFailureIsKeptWithTheNoteAndOlderWordsStillRead() throws {
        let context = try makeContext()
        let note = PhotoNote(mediaID: "a", text: "Lovely")
        context.insert(note)
        XCTAssertNil(note.failure)
        let failure = AIFailure(.rateLimited, status: 429, retryAfter: 20, model: "m", detail: "Rate limit reached")
        note.failure = failure
        XCTAssertEqual(note.failure, failure)
        // A note that failed before kept the words themselves.
        note.failureReason = "401: invalid x-api-key"
        XCTAssertEqual(note.failure, AIFailure(.other, detail: "401: invalid x-api-key"))
        note.failure = nil
        XCTAssertNil(note.failureReason)
    }

    func testAddedWordsAreOnlyWhatIsNew() {
        XCTAssertEqual(PhotoNoteService.addedWords(from: "", to: " Rainy morning "), "Rainy morning")
        XCTAssertEqual(PhotoNoteService.addedWords(from: "Rainy morning", to: "Rainy morning\nThen sun at Old Lane"), "Then sun at Old Lane")
        XCTAssertEqual(PhotoNoteService.addedWords(from: "Rainy morning", to: "Sunny morning"), "Sunny morning")
        XCTAssertEqual(PhotoNoteService.addedWords(from: "Same", to: "Same "), "")
        XCTAssertEqual(PhotoNoteService.addedWords(from: "Gone", to: ""), "")
    }

    // MARK: Words are the memory

    func testOwnWordsAddToOwnMemoryAndNeverToThePartners() throws {
        let context = try makeContext()
        let item = insertItem("a", in: context)
        context.insert(Memory(text: "Partner words", author: .partner, authorAccountID: "partner-account", createdAt: base, mediaItem: item))
        try context.save()

        XCTAssertNotNil(NoteApplier.writeOwnWords("  First  ", on: item, context: context, now: base.addingTimeInterval(60)))
        NoteApplier.writeOwnWords("Second", on: item, context: context, now: base.addingTimeInterval(120))
        NoteApplier.writeOwnWords("Second", on: item, context: context, now: base.addingTimeInterval(180))
        XCTAssertNil(NoteApplier.writeOwnWords("   ", on: item, context: context))
        try context.save()

        XCTAssertEqual(item.ownMemory?.text, "First\nSecond", "Repeated words are not added twice")
        XCTAssertEqual(item.ownMemory?.authorAccountID, MomentsAccount.localID)
        XCTAssertEqual(item.writtenMemories.map(\.text), ["Partner words", "First\nSecond"], "Both people, oldest first")
        XCTAssertEqual(item.writtenMemories.map(\.isOwn), [false, true])
        XCTAssertTrue(item.hasWrittenMemory)
    }

    func testEarlierUnorganizedWordsBecomeMemoriesOnce() throws {
        let context = try makeContext()
        let waitingItem = insertItem("waiting", in: context)
        let failedItem = insertItem("failed", in: context)
        let doneItem = insertItem("done", in: context)
        let partnerItem = insertItem("partner", in: context)
        context.insert(PhotoNote(mediaID: "waiting", text: "No key yet", createdAt: base, status: .waiting))
        context.insert(PhotoNote(mediaID: "failed", text: "Offline words", createdAt: base, status: .failed))
        let organized = PhotoNote(mediaID: "done", text: "Organized words", createdAt: base, status: .done)
        var wroteMemory = PhotoNoteUndoRecord()
        wroteMemory.memories = [PhotoNoteUndoRecord.TextChange(recordID: "m", previousText: nil, created: true, writtenText: "Organized")]
        organized.undoRecord = wroteMemory
        context.insert(organized)
        let placeOnlyItem = insertItem("placeOnly", in: context)
        let placeOnly = PhotoNote(mediaID: "placeOnly", text: "This is Old Lane", createdAt: base, status: .done)
        var fixedPlace = PhotoNoteUndoRecord()
        fixedPlace.overrides = [PhotoNoteUndoRecord.OverrideChange(mediaID: "placeOnly", previousName: nil, created: true, writtenName: "Old Lane")]
        placeOnly.undoRecord = fixedPlace
        context.insert(placeOnly)
        context.insert(PhotoNote(mediaID: "partner", authorAccountID: "partner-account", text: "Theirs", createdAt: base, status: .waiting))
        try context.save()
        let defaults = try makeDefaults()

        XCTAssertEqual(PhotoNoteService.writeEarlierWords(context: context, defaults: defaults), 3)
        XCTAssertEqual(placeOnlyItem.ownMemory?.text, "This is Old Lane", "A note that only fixed the place kept its words nowhere else")
        XCTAssertEqual(waitingItem.ownMemory?.text, "No key yet")
        XCTAssertEqual(failedItem.ownMemory?.text, "Offline words")
        XCTAssertTrue(doneItem.memories.isEmpty, "A note that wrote a memory is left alone")
        XCTAssertTrue(partnerItem.memories.isEmpty, "The partner's words are theirs to write")

        // Once only: a memory cleared afterwards stays cleared.
        context.delete(try XCTUnwrap(waitingItem.ownMemory))
        try context.save()
        XCTAssertEqual(PhotoNoteService.writeEarlierWords(context: context, defaults: defaults), 0)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Memory>()).filter { $0.mediaID == "waiting" }.isEmpty)
    }

    func testAuthorNamesFallBackToMeAndPartner() throws {
        XCTAssertEqual(AuthorNames.label(isOwn: true, myName: "  ", partnerName: "Sam"), String(localized: "Me"))
        XCTAssertEqual(AuthorNames.label(isOwn: false, myName: "Alex", partnerName: ""), String(localized: "Partner"))
        XCTAssertEqual(AuthorNames.label(isOwn: true, myName: " Alex ", partnerName: "Sam"), "Alex")
        XCTAssertEqual(AuthorNames.label(isOwn: false, myName: "Alex", partnerName: "Sam"), "Sam")
        let defaults = try makeDefaults()
        defaults.set("Sam", forKey: AuthorNames.partnerNameKey)
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Sam")
        XCTAssertTrue(AuthorNames.isLocal(nil))
        XCTAssertTrue(AuthorNames.isLocal(MomentsAccount.localID))
        XCTAssertFalse(AuthorNames.isLocal("partner-account"))
        XCTAssertTrue(Memory(text: "old", author: .me).isOwn)
        XCTAssertFalse(Memory(text: "old", author: .partner).isOwn)
        XCTAssertFalse(Memory(text: "x", author: .me, authorAccountID: "partner-account").isOwn, "The account wins over the old label")
    }

    func testSearchAndMemoryFilterReadBothPeoplesMemories() throws {
        let context = try makeContext()
        let shared = insertItem("shared", in: context)
        let empty = insertItem("empty", in: context)
        context.insert(Memory(text: "Lanterns by the river", author: .partner, authorAccountID: "partner-account", createdAt: base, updatedAt: base.addingTimeInterval(10), mediaItem: shared))
        context.insert(Memory(text: "Cold hands", author: .me, authorAccountID: MomentsAccount.localID, createdAt: base, updatedAt: base, mediaItem: shared))
        context.insert(Memory(text: "  ", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: empty))
        try context.save()

        // The older memory is found too, not only the newest one.
        XCTAssertTrue(LibraryFilterEngine.matches(shared, criteria: LibraryFilterCriteria(searchText: "cold")))
        XCTAssertTrue(LibraryFilterEngine.matches(shared, criteria: LibraryFilterCriteria(searchText: "lanterns")))
        XCTAssertTrue(LibraryFilterEngine.matches(shared, criteria: LibraryFilterCriteria(memoryFilter: .hasMemory)))
        XCTAssertFalse(LibraryFilterEngine.matches(empty, criteria: LibraryFilterCriteria(memoryFilter: .hasMemory)))
        XCTAssertTrue(LibraryFilterEngine.matches(empty, criteria: LibraryFilterCriteria(memoryFilter: .noMemory)))
        XCTAssertEqual(shared.ownMemory?.text, "Cold hands", "Your own field shows your words, never the partner's")
    }

    func testFactoryTriesThisMacThenTheCustomModel() {
        var settings = AISettings()
        XCTAssertEqual(NoteOrganizerFactory.organizers(settings: settings, apiKey: { _ in nil }).count, 2, "On this Mac first, then the custom model")
        settings.engine = .cloud
        XCTAssertEqual(NoteOrganizerFactory.organizers(settings: settings, apiKey: { _ in "k" }).map(\.label), ["Anthropic"], "A key from before the custom model keeps working")

        // A custom model is any address; Anthropic's own gets its own API.
        // An address left from once trying another service is not used for
        // a key set up for Anthropic before the custom model.
        settings.baseURL = "https://models.example.com/v1"
        var legacyAsked: [CloudProvider] = []
        let legacy = NoteOrganizerFactory.organizers(settings: settings, apiKey: { legacyAsked.append($0); return "k" })
        XCTAssertEqual(legacy.map(\.label), ["Anthropic"])
        XCTAssertEqual(legacyAsked, [.claude])

        settings.provider = .openAICompatible
        settings.model = "some-model"
        var asked: [CloudProvider] = []
        let custom = NoteOrganizerFactory.organizers(settings: settings, apiKey: { asked.append($0); return "k" })
        XCTAssertEqual(custom.map(\.label), ["some-model"])
        XCTAssertEqual(asked, [.openAICompatible])
        settings.baseURL = "https://api.anthropic.com/v1"
        XCTAssertEqual(NoteOrganizerFactory.organizers(settings: settings, apiKey: { _ in "k" }).map(\.label), ["Anthropic"])
        XCTAssertFalse(AIService.isAnthropic("https://anthropic.com.example.org/v1"))
    }

    /// Organizing a memory and judging a chapter ask the same custom model.
    func testTheCustomModelIsOneEndpointForEveryQuestion() throws {
        var settings = AISettings()
        settings.provider = .openAICompatible
        settings.baseURL = "https://example.com/v1/"
        settings.model = "some-model"
        let endpoint = try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }).get()
        XCTAssertEqual(endpoint, AIEndpoint(style: .openAICompatible, url: try XCTUnwrap(URL(string: "https://example.com/v1/chat/completions")), apiKey: "k", model: "some-model"))
        settings.model = " "
        XCTAssertEqual(NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }), .failure(AIFailure(.notSetUp, detail: "no model")))
        settings.provider = .claude
        XCTAssertEqual(try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }).get().model, ClaudeModel.haiku.rawValue)
        XCTAssertEqual(NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in nil }), .failure(AIFailure(.notSetUp, detail: "no key")))
    }

    /// A key typed for one service never goes to another, a letter off or
    /// half-typed (12-05 review, item 25).
    func testTheKeyGoesOnlyToTheHostItWasTypedFor() throws {
        var settings = AISettings()
        settings.provider = .openAICompatible
        settings.model = "some-model"
        settings.keyHost = "api.deepseek.com"
        for address in ["https://api.deepseek.com/v1", "https://API.deepseek.com:443/beta"] {
            settings.baseURL = address
            XCTAssertEqual(try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }).get().apiKey, "k", address)
        }
        for address in ["https://api.deepseek.co/v1", "https://api.deeps", "https://example.com/api.deepseek.com", ""] {
            settings.baseURL = address
            let endpoint = NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { (_: CloudProvider) -> String? in
                XCTFail("The key is not even read for “\(address)”")
                return "k"
            })
            XCTAssertEqual(endpoint, .failure(AIFailure(.notSetUp, detail: "no key")), address)
        }

        // Typed before any address: it goes nowhere.
        settings.baseURL = "https://api.deepseek.com/v1"
        settings.keyHost = ""
        XCTAssertEqual(NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }), .failure(AIFailure(.notSetUp, detail: "no key")))
        // Kept from before keys were tied: as before, until the app ties it.
        settings.keyHost = nil
        XCTAssertEqual(try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }).get().apiKey, "k")
        // A key saved for Anthropic before the custom model goes to Anthropic only.
        settings.provider = .claude
        settings.keyHost = "api.deepseek.com"
        XCTAssertEqual(try NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: { _ in "k" }).get().url, AIService.anthropicMessagesURL)
    }

    /// The key kept before this version goes on with the address it was used
    /// with, tied once at launch; a key typed later is tied to its own.
    func testAKeyKeptFromBeforeIsTiedOnceToTheAddressItWasUsedWith() throws {
        let defaults = try makeDefaults()
        defaults.set("https://api.deepseek.com/v1", forKey: AISettings.baseURLKey)
        XCTAssertNil(AISettings.load(from: defaults).keyHost)
        AISettings.tieKeptKey(defaults: defaults)
        XCTAssertEqual(AISettings.load(from: defaults).keyHost, "api.deepseek.com")
        defaults.set("https://api.openai.com/v1", forKey: AISettings.baseURLKey)
        AISettings.tieKeptKey(defaults: defaults)
        XCTAssertEqual(AISettings.load(from: defaults).keyHost, "api.deepseek.com", "Only once: an address changed later doesn't take the key along")
        AISettings.tieKey(toAddress: "https://api.openai.com/v1", defaults: defaults)
        XCTAssertEqual(AISettings.load(from: defaults).keyHost, "api.openai.com")

        let empty = try makeDefaults()
        AISettings.tieKeptKey(defaults: empty)
        XCTAssertEqual(AISettings.load(from: empty).keyHost, "", "No address yet: the key, if any, goes nowhere")
    }

    /// A key is tied to no host while it goes into the keychain, so the app
    /// stopping in between sends neither key anywhere new; a keychain that
    /// says no leaves the key kept before tied as it was.
    func testAKeyIsTiedToNoHostWhileItGoesIntoTheKeychain() throws {
        let defaults = try makeDefaults()
        AISettings.tieKey(toAddress: "https://api.deepseek.com/v1", defaults: defaults)
        var tieWhileStoring: String?
        XCTAssertTrue(AISettings.keepKey("test-key-2", forAddress: "https://api.openai.com/v1", defaults: defaults, store: { (_: String, _: CloudProvider) -> Bool in
            tieWhileStoring = AISettings.load(from: defaults).keyHost
            return true
        }))
        XCTAssertEqual(tieWhileStoring, AIKeyGuard.keyBeingKept)
        XCTAssertEqual(AISettings.load(from: defaults).keyHost, "api.openai.com")

        // Stopped in between: no address gets the key, and none shows it.
        var caught = AISettings.load(from: defaults)
        caught.provider = .openAICompatible
        caught.model = "some-model"
        caught.keyHost = tieWhileStoring
        for address in ["https://api.deepseek.com/v1", "https://api.openai.com/v1"] {
            caught.baseURL = address
            XCTAssertEqual(NoteOrganizerFactory.cloudEndpoint(settings: caught, apiKey: { _ in "k" }), .failure(AIFailure(.notSetUp, detail: "no key")), address)
        }

        // The keychain says no: the key kept before is still the one tied.
        XCTAssertFalse(AISettings.keepKey("test-key-3", forAddress: "https://api.example.com/v1", defaults: defaults, store: { _, _ in false }))
        XCTAssertEqual(AISettings.load(from: defaults).keyHost, "api.openai.com")
        let untied = try makeDefaults()
        XCTAssertFalse(AISettings.keepKey("test-key-3", forAddress: "https://api.example.com/v1", defaults: untied, store: { _, _ in false }))
        XCTAssertNil(AISettings.load(from: untied).keyHost, "Nothing was tied before, and nothing is now")
    }

    func testMissingKeyIsReportedBeforeAnyRequest() async {
        var organizer = NoteOrganizerFactory.cloudOrganizer(settings: AISettings(), apiKey: { _ in nil })
        organizer.send = { _ in
            XCTFail("Nothing is sent without a key")
            throw URLError(.badURL)
        }
        do {
            _ = try await organizer.organize(NoteOrganizerContext(noteText: "x"))
            XCTFail("Expected notSetUp")
        } catch {
            XCTAssertEqual((error as? AIFailure)?.kind, .notSetUp)
        }
    }

    func testClaudeRequestUsesLowEffortAndServerFallback() throws {
        let context = NoteOrganizerContext(noteText: "Quiet café by the river.")
        let question = NotePrompt.question(for: context, wait: AIConnection.organizingWait)
        let opus = AIService.request(question, for: .anthropic(apiKey: "k", model: ClaudeModel.opus.rawValue))
        XCTAssertEqual(opus.timeoutInterval, 120)
        XCTAssertEqual(opus.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(opus.value(forHTTPHeaderField: "x-api-key"), "k")
        XCTAssertEqual(opus.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(opus.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(opus.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 8_000)
        XCTAssertEqual(body["system"] as? String, NotePrompt.instructions)
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNil(body["thinking"], "Opus 5.5 rejects disabled thinking; effort is the only control")
        let output = try XCTUnwrap(body["output_config"] as? [String: Any])
        XCTAssertEqual(output["effort"] as? String, "low")
        XCTAssertEqual((output["format"] as? [String: Any])?["type"] as? String, "json_schema")

        // Haiku has no server-side fallback: no header, no parameter.
        let haiku = AIService.request(question, for: .anthropic(apiKey: "k", model: ClaudeModel.haiku.rawValue))
        XCTAssertNil(haiku.value(forHTTPHeaderField: "anthropic-beta"))
        let haikuBody = AIService.body(question, for: .anthropic(apiKey: "k", model: ClaudeModel.haiku.rawValue))
        XCTAssertNil(haikuBody["fallbacks"])
        XCTAssertEqual((haikuBody["output_config"] as? [String: Any])?["effort"] as? String, "low")

        // A model typed by hand gets only the plain request.
        let custom = AIService.body(question, for: .anthropic(apiKey: "k", model: "claude-haiku-4-5"))
        XCTAssertNil(custom["fallbacks"])
        XCTAssertNil((custom["output_config"] as? [String: Any])?["effort"])
        XCTAssertNotNil((custom["output_config"] as? [String: Any])?["format"], "Any Claude model gets the answer's shape")
        XCTAssertEqual(CloudProvider.claude.defaultModel, ClaudeModel.haiku.rawValue)
    }

    func testClaudeReadsTextAfterThinkingBlocks() async throws {
        let note = #"{"placeName":"","placeDescription":"Quiet in the afternoon.","memory":"We sat by the river.","memoryScope":"photo"}"#
        var organizer = CloudOrganizer(endpoint: .success(.anthropic(apiKey: "k", model: ClaudeModel.opus.rawValue)))
        organizer.send = answering(200, [
            "content": [["type": "thinking", "thinking": ""], ["type": "text", "text": note]],
            "stop_reason": "end_turn"
        ])
        let result = try await organizer.organize(NoteOrganizerContext(noteText: "x"))
        XCTAssertEqual(result, NoteOrganizerResult(placeName: nil, placeDescription: "Quiet in the afternoon.", memory: "We sat by the river.", memoryScope: "photo"))
    }

    /// Each failure says what to do, the same for every service.
    func testFailuresSayWhatToDo() async throws {
        func failure(_ send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) async -> AIFailure? {
            var organizer = CloudOrganizer(endpoint: .success(.anthropic(apiKey: "k", model: ClaudeModel.opus.rawValue)))
            // A throttle of its own: the slow-downs below pause no other test's service.
            organizer.throttle = AIThrottle()
            organizer.send = send
            do {
                _ = try await organizer.organize(NoteOrganizerContext(noteText: "x"))
                return nil
            } catch {
                return error as? AIFailure
            }
        }
        let regionAnswer = await failure(answering(403, ["type": "error", "error": ["type": "forbidden", "message": "Request not allowed"]]))
        let region = try XCTUnwrap(regionAnswer)
        XCTAssertEqual(region.kind, .regionNotServed)
        // Compared through the app's own strings, so the test reads the same in any language.
        XCTAssertEqual(region.message, String(localized: "The service doesn't accept requests from this network (a regional limit). Turn on a proxy or use another service."))
        XCTAssertEqual(region.details, "HTTP 403 · Request not allowed")

        let keyAnswer = await failure(answering(401, ["type": "error", "error": ["type": "authentication_error", "message": "invalid x-api-key"]]))
        let key = try XCTUnwrap(keyAnswer)
        XCTAssertEqual(key.kind, .badKey)
        XCTAssertEqual(key.message, String(localized: "The API key is wrong or no longer valid. Copy it again from the service's website."))
        XCTAssertFalse(key.fixesItself)

        let busyAnswer = await failure(answering(429, ["type": "error", "error": ["type": "rate_limit_error", "message": "Please try again in 20s."]]))
        let busy = try XCTUnwrap(busyAnswer)
        XCTAssertEqual(busy.kind, .rateLimited)
        XCTAssertEqual(busy.secondsToWait, 20)
        XCTAssertEqual(busy.message, String(localized: "Too many requests too quickly. Trying again in \(20) seconds."))
        XCTAssertTrue(busy.fixesItself)

        let missingAnswer = await failure(answering(404, ["type": "error", "error": ["type": "not_found_error", "message": "model: claude-opus-5-5"]]))
        let missing = try XCTUnwrap(missingAnswer)
        XCTAssertEqual(missing.message, String(localized: "This service has no model called “\("claude-opus-5-5")”. Check the model name."))

        // Offline: the note waits for the next model instead of failing.
        let offlineAnswer = await failure { _ in throw URLError(.notConnectedToInternet) }
        let offline = try XCTUnwrap(offlineAnswer)
        XCTAssertEqual(offline.kind, .offline)
        XCTAssertTrue(PhotoNoteService.triesTheNextModel(after: offline))
        XCTAssertTrue(offline.details.hasPrefix("NSURLErrorDomain -1009"), offline.details)

        // An http:// address to a domain says so, not "check the network".
        let insecureAnswer = await failure { _ in throw URLError(.appTransportSecurityRequiresSecureConnection) }
        let insecure = try XCTUnwrap(insecureAnswer)
        XCTAssertEqual(insecure.message, String(localized: "Use an address that starts with https:// (macOS allows http:// only to this Mac)."))

        // A time-out says how long it really waited.
        let stuckAnswer = await failure { _ in throw URLError(.timedOut) }
        let stuck = try XCTUnwrap(stuckAnswer)
        XCTAssertEqual(stuck.kind, .timedOut)
        XCTAssertEqual(stuck.message, String(localized: "The service took too long to answer. Moments tries again later."), "Under a second is no wait worth naming")
        XCTAssertEqual(AIFailure(.timedOut, waited: 120).message, String(localized: "No answer from the service after \(120) seconds; it may be stuck. Moments tries again later."))
        // Waits too long to show, and no wait named, promise no countdown.
        XCTAssertEqual(AIFailure(.rateLimited, retryAfter: 3_600).message, String(localized: "Too many requests too quickly. Moments tries again later."))
        XCTAssertEqual(AIFailure(.rateLimited).message, String(localized: "Too many requests too quickly. Moments tries again later."))
    }

    func testOnlyNoModelOrNoNetworkTriesTheNextModel() {
        let nextModel: Set<AIFailure.Kind> = [.notSetUp, .unavailable, .offline, .cannotConnect, .timedOut, .insecureAddress]
        for kind in AIFailure.Kind.allCases {
            XCTAssertEqual(PhotoNoteService.triesTheNextModel(after: AIFailure(kind, status: 400)), nextModel.contains(kind), "\(kind)")
        }
        // Any error of the system's network is no answer from the service,
        // whatever it is read as: the next model is tried, as before.
        for code in [-1011, -1012, -1013, -1015, -1016, -1017, -1103] {
            XCTAssertTrue(PhotoNoteService.triesTheNextModel(after: AIFailure.network(code: code)), "\(code)")
        }
        // The service's own answer is kept as a failure.
        XCTAssertFalse(PhotoNoteService.triesTheNextModel(after: AIFailure.http(status: 500)))
        XCTAssertFalse(PhotoNoteService.triesTheNextModel(after: AIFailure.http(status: 429)))
    }

    func testTheQuestionsCarryTheirAnswersShape() throws {
        // A note: its JSON shape as text that reads back the same.
        let schemaText = try XCTUnwrap(NotePrompt.jsonSchemaText)
        let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(schemaText.utf8)) as? NSDictionary)
        XCTAssertEqual(schema, NotePrompt.jsonSchema as NSDictionary)
        let note = NotePrompt.question(for: NoteOrganizerContext(noteText: "x"), wait: AIConnection.organizingWait)
        XCTAssertEqual(note.schemaJSON, schemaText)
        XCTAssertEqual(note.maxTokens, 8_000)
        XCTAssertEqual(note.timeout, 120)

        // A chapter: the verdict's shape, a short answer, a minute without a byte.
        let prompt = JudgePrompt(system: "Judge the trip.", user: "Facts.", allowedKeys: ["trip", "outing"])
        let chapter = ChapterJudgeModel.question(for: prompt)
        XCTAssertEqual(chapter.system, "Judge the trip.")
        XCTAssertEqual(chapter.user, "Facts.")
        XCTAssertEqual(chapter.schemaJSON, prompt.responseSchemaJSON)
        XCTAssertEqual(chapter.maxTokens, 1_000)
        XCTAssertEqual(chapter.timeout, 60)
        let request = AIService.request(chapter, for: .anthropic(apiKey: "k", model: ClaudeModel.haiku.rawValue))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["max_tokens"] as? Int, 1_000)
        XCTAssertEqual(request.timeoutInterval, 60)
    }

    // MARK: Migration

    func testFrozenV6StoreWithPeopleOpensWithNoteEntities() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-v6-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeURL = folder.appending(path: "Moments.store")
        defer { try? FileManager.default.removeItem(at: folder) }

        let legacy = try MomentsPersistence.makeV6Container(url: storeURL)
        let oldContext = legacy.mainContext
        let item = SchemaV6.MediaItem(id: "frozen-v6-item", title: "Synthetic V6 item")
        oldContext.insert(item)
        oldContext.insert(SchemaV6.Memory(text: "Synthetic memory", mediaItem: item))
        oldContext.insert(SchemaV6.Person(id: "person-1", name: "Synthetic person"))
        oldContext.insert(SchemaV6.FaceScanRecord(id: "frozen-v6-item"))
        try oldContext.save()

        let current = try MomentsPersistence.makeContainer(url: storeURL)
        let context = current.mainContext
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["frozen-v6-item"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).map(\.text), ["Synthetic memory"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Person>()).map(\.name), ["Synthetic person"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<FaceScanRecord>()).map(\.id), ["frozen-v6-item"])
        XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty)

        context.insert(PhotoNote(mediaID: "frozen-v6-item", text: "Synthetic note"))
        context.insert(CollectionMemory(scope: .trip, scopeKey: "trip-1", text: "Synthetic trip memory"))
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).count, 1)
    }

    func testFrozenV5StoreOpensWithNoteEntities() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-v5-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeURL = folder.appending(path: "Moments.store")
        defer { try? FileManager.default.removeItem(at: folder) }

        let legacy = try MomentsPersistence.makeV5Container(url: storeURL)
        let oldContext = legacy.mainContext
        let item = SchemaV5.MediaItem(id: "frozen-v5-item", title: "Synthetic V5 item")
        oldContext.insert(item)
        oldContext.insert(SchemaV5.Memory(text: "Synthetic memory", mediaItem: item))
        oldContext.insert(SchemaV5.UserGroup(name: "Synthetic group"))
        try oldContext.save()

        let current = try MomentsPersistence.makeContainer(url: storeURL)
        let context = current.mainContext
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["frozen-v5-item"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Memory>()).map(\.text), ["Synthetic memory"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<UserGroup>()).map(\.name), ["Synthetic group"])
        XCTAssertTrue(try context.fetch(FetchDescriptor<PhotoNote>()).isEmpty)

        context.insert(PhotoNote(mediaID: "frozen-v5-item", text: "Synthetic note"))
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoNote>()).count, 1)
    }
}
