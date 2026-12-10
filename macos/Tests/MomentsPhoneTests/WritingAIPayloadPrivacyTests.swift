import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// High-risk privacy and behaviour tests for iPhone writing AI organizing (B3,
/// E4) and earlier versions (C10).
///
/// Proves end-to-end through `PhoneActions.finishWriting` -> `PhotoNoteService`
/// -> `CloudOrganizer` -> `AIThrottle` -> `AIService.ask` that what leaves the
/// device to AI contains ONLY the user's own newly written words, photo date,
/// and place name — never photos/images, faces/people, GPS coordinates, file
/// names/paths, EXIF metadata, tags, or the partner's memory.
@MainActor
final class WritingAIPayloadPrivacyTests: XCTestCase {
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
    }

    // MARK: AI privacy proof (hard rule)

    func testAIFinishWritingSendsOnlyWordsDateAndPlaceNameNeverPhotoFacesOrCoordinates() async throws {
        let captured = CapturedRequestBox()
        let endpoint = AIEndpoint.custom(
            address: "https://example.invalid/v1",
            model: "synthetic-test-model",
            apiKey: "synthetic-test-key"
        )
        let organizer = CloudOrganizer(
            endpoint: endpoint,
            wait: 15,
            send: { (request: URLRequest) async throws -> (Data, URLResponse) in
                captured.record(request)
                let reply = #"{"choices":[{"message":{"content":"{\"placeName\":\"Kamo River\",\"placeDescription\":\"Quiet riverbank walk.\",\"memory\":\"\",\"memoryScope\":\"photo\"}"}}]}"#
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["content-type": "application/json"]
                )!
                return (Data(reply.utf8), response)
            },
            throttle: AIThrottle()
        )

        let defaultsName = "WritingAIPayloadPrivacyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { defaults.removePersistentDomain(forName: defaultsName) }

        let notes = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: defaults)
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60)
        )
        let context = session.container.mainContext

        // Seed a synthetic photo carrying every sensitive field that MUST NEVER
        // leave the device: GPS coordinates, file path/name, EXIF-like title,
        // face observation + person name + crop/embedding, partner memory, tags.
        let photoID = "privacy-probe-photo"
        let place = Place(id: "privacy-place-1", name: "Sanjo Bridge", kind: .spot, latitude: 35.011636, longitude: 135.768149)
        context.insert(place)

        let captureDate = Date(timeIntervalSince1970: 1_732_886_880) // 2024-11-29 13:28:00 UTC
        let item = MediaItem(
            id: photoID,
            captureDate: captureDate,
            latitude: 35.011636,
            longitude: 135.768149,
            kind: .photo,
            width: 4032,
            height: 3024,
            source: .file,
            title: "SYNTHETIC_EXIF_BODY_SN_4421",
            tripID: DemoSeeder.thirdDemoTripID,
            place: place,
            originalBookmarkData: Data((OriginalMediaBookmark.pathFallbackPrefix + "/synthetic-private/secret-album/SYNTHETIC_PRIVATE_FILE_9876.HEIC").utf8),
            originalFileName: "SYNTHETIC_PRIVATE_FILE_9876.HEIC"
        )
        context.insert(item)

        let person = Person(id: "privacy-person-1", name: "SyntheticSecretPerson")
        context.insert(person)
        context.insert(FaceObservation(
            id: "privacy-face-1",
            mediaID: photoID,
            rect: (0.25, 0.25, 0.30, 0.30),
            embedding: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x11, 0x22, 0x33, 0x44]),
            cropData: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46]),
            quality: 0.99,
            personID: person.id,
            clusterID: "synthetic-face-cluster-99",
            confirmed: true
        ))
        context.insert(Memory(
            id: "privacy-partner-memory",
            text: "SYNTHETIC_PARTNER_WORDS_MUST_NOT_LEAVE",
            author: .partner,
            authorAccountID: DemoSeeder.demoPartnerAccountID,
            mediaItem: item
        ))
        let tag = Tag(displayName: "SYNTHETIC_SECRET_TAG")
        context.insert(tag)
        item.addTag(tag, context: context)
        try context.save()

        // 1. Structural check on the shared context & prompt (same question as Mac).
        let noteForCheck = PhotoNote(mediaID: photoID, text: "Actually Kamo River bank at dusk.")
        let noteContext = NoteApplier.context(for: noteForCheck, item: item)
        let propertyLabels = Mirror(reflecting: noteContext).children.compactMap(\.label)
        XCTAssertEqual(propertyLabels, ["noteText", "date", "placeName"], "NoteOrganizerContext must hold only text, date, and place name")
        let question = NotePrompt.question(for: noteContext, wait: 15)
        let questionLabels = Mirror(reflecting: question).children.compactMap(\.label)
        XCTAssertEqual(questionLabels, ["system", "user", "schemaJSON", "maxTokens", "timeout"], "NotePrompt.question must produce a text-only AIQuestion with no image or binary fields")

        // 2. End-to-end iPhone finishWriting path -> actual HTTP request payload.
        let ownWords = "Actually this was Kamo River bank, great breeze by the water."
        session.actions.beginWriting(for: photoID)
        session.actions.updateDraft(ownWords, for: photoID)
        XCTAssertTrue(session.actions.finishWriting(for: photoID))

        let sent = await waitUntil { captured.lastBodyText != nil }
        XCTAssertTrue(sent, "finishWriting should invoke the shared PhotoNoteService organizer")
        let body = try XCTUnwrap(captured.lastBodyText)

        // Allowed facts MUST be present.
        XCTAssertTrue(body.contains(ownWords), "Payload must contain the user's own written words")
        XCTAssertTrue(body.contains("Sanjo Bridge"), "Payload must contain the current place name")
        XCTAssertTrue(body.contains("Photo date:"), "Payload must contain the photo's formatted date")

        // Verify the JSON request contains only plain-text message content (no
        // multimodal/image content arrays or binary attachments).
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        let messages = try XCTUnwrap(jsonObject["messages"] as? [[String: Any]])
        XCTAssertFalse(messages.isEmpty, "Outbound request must contain chat messages")
        for message in messages {
            XCTAssertTrue(message["content"] is String, "Every outbound AI message content must be plain text, never an attachment array")
        }

        // Forbidden data MUST NEVER appear anywhere in the outbound request.
        let forbiddenTokens: [String] = [
            // Image / binary encodings
            "base64",
            "JFIF",
            // Exact GPS coordinates
            "35.011",
            "35.01",
            "135.768",
            "135.76",
            // File names, paths, EXIF
            "SYNTHETIC_PRIVATE_FILE_9876",
            "secret-album",
            "/synthetic-private",
            "SYNTHETIC_EXIF_BODY_SN_4421",
            // Faces & people
            "SyntheticSecretPerson",
            "synthetic-face-cluster-99",
            "privacy-face-1",
            "privacy-person-1",
            // Partner's memory & tags
            "SYNTHETIC_PARTNER_WORDS_MUST_NOT_LEAVE",
            "SYNTHETIC_SECRET_TAG",
        ]
        for token in forbiddenTokens {
            XCTAssertFalse(body.contains(token), "Outbound AI payload leaked forbidden token: \(token)")
        }
    }

    // MARK: B3 settle, place description, and Undo without altering own words

    func testAIPlaceFixAndPlaceDescriptionSettleAndUndoWithoutTouchingOwnWords() async throws {
        let organizer = StubPhoneOrganizer(outcome: .success(NoteOrganizerResult(
            placeName: "Kamo River",
            placeDescription: "Quiet steps along the water at sunset.",
            memory: "We stayed until the lights came on.",
            memoryScope: "photo"
        )))
        let defaultsName = "WritingAISettleUndoTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { defaults.removePersistentDomain(forName: defaultsName) }

        let notes = PhotoNoteService(makeOrganizers: { [organizer] }, defaults: defaults)
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            notes: notes,
            autosaveDelay: .seconds(60)
        )
        let context = session.container.mainContext
        let photoID = "D0028"
        let item = try XCTUnwrap(context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })).first)
        let originalPlace = try XCTUnwrap(item.namedPlace)

        let ownWords = "Not Demo place 8, this was Kamo River — quiet steps along the water."
        XCTAssertTrue(session.actions.finishWriting(ownWords, for: photoID))

        let settled = await waitUntil { session.actions.placeFix(for: photoID) != nil }
        XCTAssertTrue(settled, "AI place fix should settle on PhoneActions")
        let fix = try XCTUnwrap(session.actions.placeFix(for: photoID))
        XCTAssertEqual(fix.writtenName, "Kamo River")
        XCTAssertEqual(item.namedPlace, "Kamo River")
        XCTAssertEqual(item.ownMemory?.text, ownWords, "AI must never alter the user's own words")

        let placeNotes = try context.fetch(FetchDescriptor<PlaceNote>())
        let savedDescription = try XCTUnwrap(placeNotes.first { $0.placeKey == PlaceNote.key(for: "Kamo River") })
        XCTAssertEqual(savedDescription.text, "Quiet steps along the water at sunset.")
        XCTAssertEqual(savedDescription.sourceNoteID, fix.noteID)

        // Banner state reflects B3 ("AI · was <originalPlace>" + "About this place").
        let banner = WritingAIStateLayout.placeState(
            photoID: photoID,
            basePlace: originalPlace,
            placeFixNoteID: fix.noteID,
            placeFixWrittenName: fix.writtenName,
            description: WritingPlaceDescription(text: savedDescription.text, undoNoteID: savedDescription.sourceNoteID)
        )
        XCTAssertEqual(banner.displayedPlace, "Kamo River")
        XCTAssertEqual(banner.correctedFrom, originalPlace)
        XCTAssertEqual(banner.description?.text, "Quiet steps along the water at sunset.")

        // Undo takes back both the place fix and the AI description, leaving own words untouched.
        session.actions.undoAI(noteID: fix.noteID)
        XCTAssertNil(session.actions.placeFix(for: photoID))
        XCTAssertEqual(item.namedPlace, originalPlace)
        let kamoKey = PlaceNote.key(for: "Kamo River")
        XCTAssertTrue(try context.fetch(FetchDescriptor<PlaceNote>(predicate: #Predicate { $0.placeKey == kamoKey })).isEmpty)
        XCTAssertEqual(item.ownMemory?.text, ownWords, "Undo must never touch the user's own memory words")
    }

    // MARK: AI not set up / failure matches Mac wording

    func testAINotSetUpDropsNoteAndFailuresMatchMacWording() async throws {
        let defaultsName = "WritingAINotSetUpTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { defaults.removePersistentDomain(forName: defaultsName) }

        // 1. No model set up (no key): same as Mac — note is dropped cleanly, own memory stays saved.
        let unconfigured = PhotoNoteService(
            makeOrganizers: { [NoteOrganizerFactory.cloudOrganizer(settings: AISettings(), apiKey: { _ in nil })] },
            defaults: defaults
        )
        let sessionNoKey = try PhoneSession.openInMemory(scenario: .threeChapters, notes: unconfigured, autosaveDelay: .seconds(60))
        XCTAssertTrue(sessionNoKey.actions.finishWriting("Saved even without AI setup.", for: "D0028"))
        let dropped = await waitUntil { !sessionNoKey.actions.isOrganizingMemory(for: "D0028") }
        XCTAssertTrue(dropped)
        XCTAssertNil(sessionNoKey.actions.organizeReminder(for: "D0028"))
        XCTAssertEqual(sessionNoKey.actions.memoryText(for: "D0028"), "Saved even without AI setup.")
        XCTAssertTrue(try sessionNoKey.container.mainContext.fetch(FetchDescriptor<PhotoNote>(predicate: #Predicate { $0.mediaID == "D0028" })).isEmpty)

        // 2. Service rejects API key (HTTP 401): PhoneActions exposes the exact failure Mac shows.
        let badKeyService = PhotoNoteService(
            makeOrganizers: { [StubPhoneOrganizer(outcome: .failure(AIFailure.http(status: 401)))] },
            defaults: defaults
        )
        let sessionBadKey = try PhoneSession.openInMemory(scenario: .threeChapters, notes: badKeyService, autosaveDelay: .seconds(60))
        XCTAssertTrue(sessionBadKey.actions.finishWriting("Saved while key is invalid.", for: "D0028"))
        let reminded = await waitUntil { sessionBadKey.actions.organizeReminder(for: "D0028") != nil }
        XCTAssertTrue(reminded)
        let failure = try XCTUnwrap(sessionBadKey.actions.organizeReminder(for: "D0028"))
        XCTAssertEqual(failure.kind, .badKey)

        let presentation = try XCTUnwrap(WritingAIStateLayout.reminder(aiEnabled: true, failure: failure))
        XCTAssertEqual(presentation.shortReasonKey, "wrong API key")
        XCTAssertFalse(presentation.fixesItself)
        XCTAssertFalse(WritingAIReminderLine.localizedShortReason(for: .notSetUp).isEmpty)
        XCTAssertFalse(WritingAIReminderLine.localizedShortReason(for: .badKey).isEmpty)
    }

    // MARK: C10 Earlier versions from shared store records

    func testEarlierVersionsReadsSharedMemoryRevisionsNewestFirst() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, autosaveDelay: .seconds(60))
        let context = session.container.mainContext
        let memoryID = "demo-memory-D0017-me"
        let memory = try XCTUnwrap(context.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == memoryID })).first)

        let t0 = memory.updatedAt.addingTimeInterval(-600)
        let t1 = memory.updatedAt.addingTimeInterval(-240)
        context.insert(MemoryRevision(
            id: "rev-edit-1",
            text: "Earlier edited phrasing.",
            editedBy: MomentsAccount.localID,
            editedAt: t0,
            baseRevision: 1,
            reason: "edit",
            memory: memory
        ))
        context.insert(MemoryRevision(
            id: "rev-conflict-2",
            text: "Version written on the other device.",
            editedBy: MomentsAccount.localID,
            editedAt: t1,
            baseRevision: 2,
            reason: "conflict",
            memory: memory
        ))
        try context.save()

        let mapped: [WritingEarlierVersion] = memory.revisions.map { (rev: MemoryRevision) in
            WritingEarlierVersion(id: rev.id, text: rev.text, editedAt: rev.editedAt, reason: rev.reason ?? "")
        }
        let history = try XCTUnwrap(WritingEarlierVersionLayout.history(
            memoryID: memory.id,
            isOwn: memory.isOwn,
            authorName: AuthorNames.label(isOwn: memory.isOwn),
            currentText: memory.text,
            currentUpdatedAt: memory.updatedAt,
            revisions: mapped
        ))

        XCTAssertTrue(history.isOwn)
        XCTAssertEqual(history.currentText, memory.text)
        XCTAssertEqual(history.earlier.map(\.id), ["rev-conflict-2", "rev-edit-1"])
        XCTAssertEqual(history.earlier.map(\.isConflict), [true, false])
    }

    func testPhoneActionsWritingSupplementaryReadsPlaceNoteOriginAndEarlierVersions() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, autosaveDelay: .seconds(60))

        // Seeded B3 photo (D0024): AI place fix + original place + "About this place" description.
        let fix = try XCTUnwrap(session.actions.placeFix(for: "D0024"))
        XCTAssertEqual(fix.writtenName, "Demo riverside")
        let b3Data = session.actions.writingSupplementary(for: "D0024")
        XCTAssertEqual(b3Data.correctedFrom, "Demo place 6")
        XCTAssertEqual(b3Data.placeDescription?.text, "Synthetic place description: a quiet riverside walk after dusk.")
        XCTAssertEqual(b3Data.placeDescription?.undoNoteID, fix.noteID)

        // Undo clears placeFix, origin, and PlaceNote via PhoneActions.
        session.actions.undoAI(noteID: fix.noteID)
        XCTAssertNil(session.actions.placeFix(for: "D0024"))
        let afterUndo = session.actions.writingSupplementary(for: "D0024")
        XCTAssertNil(afterUndo.correctedFrom)
        XCTAssertNil(afterUndo.placeDescription)

        // Seeded C10 photo (D0003): read-only earlier conflict revision on own memory.
        let c10Data = session.actions.writingSupplementary(for: "D0003")
        let history = try XCTUnwrap(c10Data.versionsByMemoryID["demo-memory-D0003-me"])
        XCTAssertTrue(history.isOwn)
        XCTAssertEqual(history.earlier.map(\.id), ["demo-revision-D0003-me-1"])
        XCTAssertEqual(history.earlier.map(\.isConflict), [true])
    }

    // MARK: Helpers

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}

private final class CapturedRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var body: String?

    var lastBodyText: String? {
        lock.lock()
        defer { lock.unlock() }
        return body
    }

    func record(_ request: URLRequest) {
        let text = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        lock.lock()
        body = text
        lock.unlock()
    }
}

private struct StubPhoneOrganizer: NoteOrganizing {
    var label: String = "StubPhone"
    var outcome: Result<NoteOrganizerResult, AIFailure>

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        try outcome.get()
    }
}
