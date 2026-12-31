import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// Regression coverage for Wave 1-B Part 1:
/// - Optimistic same-account cold launch without blocking 1s on CloudKit (#4 / S-05)
/// - `PhonePeople` avoiding written-text invalidations and full avatar cache flushes (#4 / #37)
/// - `ChapterShelf.ensureFocus` on `VisionLane` with deduplication (#3 / S-03)
/// - `ChapterShelf` off-main `NearestPlaceIndex(placeTable:)` & skipping full rebuilds on favorite-only saves (#10 / S-11)
/// - `ChapterCoverStore.book` caching (#37 / S-22)
/// - `PhoneRoutePushFreezePolicy` aligned to 240ms phone open tempo (#11 / S-16)
/// - `MainThreadTurns` iPhone launch policy (#37 / S-19)
@MainActor
final class PhoneLaunchWave1BTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders = []
    }

    // MARK: - #4 (S-05) Optimistic same-account cold launch

    func testSameAccountColdLaunchDoesNotBlockOnSlowCloudKitLookup() async throws {
        let defaults = try makeDefaults()
        let library = try makeLibraryWithTrip(owner: "account-same", defaults: defaults)
        defaults.set("account-same", forKey: PhoneAccount.lastSeenKey)

        let started = ContinuousClock.now
        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: {
                try? await Task.sleep(for: .milliseconds(700))
                return .signedIn("account-same")
            }
        )
        let elapsed = ContinuousClock.now - started
        XCTAssertLessThan(
            elapsed,
            .milliseconds(450),
            "Known same-account launch should open the local library immediately without waiting for CloudKit"
        )
        XCTAssertEqual(session.status.entry, .app)

        let connected = await waitUntil { session.status.connection == .connected && !session.isAsking }
        XCTAssertTrue(connected, "Background account verification should still connect sharing once CloudKit answers")
    }

    func testSameAccountOptimisticLaunchFreezesOnLateForeignAccount() async throws {
        let defaults = try makeDefaults()
        let library = try makeLibraryWithTrip(owner: "account-a", defaults: defaults)
        defaults.set("account-a", forKey: PhoneAccount.lastSeenKey)

        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: {
                try? await Task.sleep(for: .milliseconds(150))
                return .signedIn("account-b")
            }
        )
        let frozen = await waitUntil { session.status.connection == .otherAccount && !session.isAsking }
        XCTAssertTrue(frozen, "A foreign account arriving after optimistic open must freeze sync at .otherAccount")
        XCTAssertEqual(defaults.string(forKey: PhoneAccount.lastSeenKey), "account-b")
        XCTAssertEqual(library.owner, "account-a")
        XCTAssertEqual(session.sharing?.phase, .checking, "Sharing must never connect for a foreign account")
    }

    /// Cached pictures of friends go then, also when sharing never connects.
    func testSigningOutOrAnotherAccountIsPassedOnWhateverHeardItFirst() async throws {
        for answer in [PhoneAccount.Check.signedOut, .signedIn("account-b")] {
            let defaults = try makeDefaults()
            let library = try makeLibraryWithTrip(owner: "account-a", defaults: defaults)
            defaults.set("account-a", forKey: PhoneAccount.lastSeenKey)
            // Changed while the app was not running.
            let session = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: {
                try? await Task.sleep(for: .milliseconds(150))
                return answer
            })
            var told: [String?] = []
            session.sharing?.friendAccountSettled = { (id: String?) in told.append(id) }
            let heard = await waitUntil { !told.isEmpty && !session.isAsking }
            XCTAssertTrue(heard, "\(answer)")
            XCTAssertEqual(Set(told), [nil], "\(answer)")
            session.sharing?.friendAccountSettled = nil
        }
        // The lock itself, without knowing who it is.
        let sharing = SharingController(phonePushOnly: true)
        var told: [String?] = []
        sharing.friendAccountSettled = { (id: String?) in told.append(id) }
        await sharing.lockForForeignAccountSwitch()
        XCTAssertEqual(told, [nil])
    }

    // MARK: - #4 & #37 PhonePeople buildKey and avatar cache retention

    func testPhonePeopleBuildKeyIgnoresWrittenTextAndRetainsUnchangedAvatars() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let defaults = try makeDefaults()

        let avatarFolder = temporaryFolder("avatars")
        let avatarFiles = PersonAvatarFiles(folder: avatarFolder)
        let person = Person(id: "person-1", name: "Robin", hidden: false)
        context.insert(person)
        let item = MediaItem(id: "photo-1", captureDate: Date(timeIntervalSinceReferenceDate: 1_000))
        context.insert(item)
        context.insert(FaceObservation(
            id: "face-1",
            mediaID: item.id,
            rect: (x: 0.2, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data(),
            cropData: Data(),
            quality: 0.9,
            personID: person.id,
            confirmed: true
        ))
        try context.save()

        let jpegData = try makeSyntheticJPEG(width: 64, height: 64)
        try FileManager.default.createDirectory(at: avatarFolder, withIntermediateDirectories: true)
        try jpegData.write(to: avatarFiles.url(personID: person.id))

        let store = LibraryStore()
        store.start(context: context)
        let people = PhonePeople(
            store: store,
            context: context,
            avatars: avatarFiles,
            authorNamesDefaults: defaults
        )
        people.refresh()

        let initialKey = people.buildKey
        let firstImage = try XCTUnwrap(people.avatarImage(for: person.id))

        // Writing a memory bumps `store.writtenTextRevision`, which must NOT
        // invalidate `PhonePeople.buildKey`.
        let memory = Memory(text: "Warm evening walk", authorAccountID: MomentsAccount.localID, mediaItem: item)
        context.insert(memory)
        try context.save()
        let textBumped = await waitUntil { store.writtenTextRevision > 0 }
        XCTAssertTrue(textBumped)
        XCTAssertEqual(people.buildKey, initialKey, "Typing/saving a memory must not invalidate PhonePeople.buildKey")

        // Even when `refresh()` runs again, unchanged avatar files keep their cached UIImage.
        people.refresh()
        let secondImage = try XCTUnwrap(people.avatarImage(for: person.id))
        XCTAssertTrue(firstImage === secondImage, "Unchanged avatar files should remain cached across refresh()")
    }

    func testPhonePeopleBuildKeyTracksSyncedPersonRenameHideRelationAndAvatarUpdates() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let defaults = try makeDefaults()

        let avatarFolder = temporaryFolder("avatars-sync")
        let avatarFiles = PersonAvatarFiles(folder: avatarFolder)
        let person = Person(id: "person-sync-1", name: "Robin", hidden: false)
        context.insert(person)
        let item = MediaItem(id: "photo-sync-1", captureDate: Date(timeIntervalSinceReferenceDate: 2_000))
        context.insert(item)
        context.insert(FaceObservation(
            id: "face-sync-1",
            mediaID: item.id,
            rect: (x: 0.2, y: 0.2, w: 0.3, h: 0.3),
            embedding: Data(),
            cropData: Data(),
            quality: 0.9,
            personID: person.id,
            confirmed: true
        ))
        try context.save()

        let initialJPEG = try makeSyntheticJPEG(width: 48, height: 48)
        try FileManager.default.createDirectory(at: avatarFolder, withIntermediateDirectories: true)
        try initialJPEG.write(to: avatarFiles.url(personID: person.id))

        let store = LibraryStore()
        store.start(context: context)
        let people = PhonePeople(
            store: store,
            context: context,
            avatars: avatarFiles,
            authorNamesDefaults: defaults
        )
        people.refreshIfNeeded()
        XCTAssertEqual(people.people.map(\.name), ["Robin"])
        let firstAvatar = try XCTUnwrap(people.avatarImage(for: person.id))

        // 1. Saving a Memory must NOT change `personRevision` or `buildKey`.
        let keyBeforeMemory = people.buildKey
        let revBeforeMemory = store.personRevision
        context.insert(Memory(text: "Autosaved note", authorAccountID: MomentsAccount.localID, mediaItem: item))
        try context.save()
        let textBumped = await waitUntil { store.writtenTextRevision > 0 }
        XCTAssertTrue(textBumped)
        XCTAssertEqual(store.personRevision, revBeforeMemory)
        XCTAssertEqual(people.buildKey, keyBeforeMemory)

        // 2. Synced Person rename + relation + avatar update bumps `personRevision` and refreshes live.
        let keyBeforeRename = people.buildKey
        person.name = "Robin Renamed"
        person.updatedAt = Date(timeIntervalSinceReferenceDate: 2_500)
        let encodedRelations = try XCTUnwrap(LibraryDecisions.encode([person.id: PersonRelation.kind(.partner).storedValue]))
        context.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: encodedRelations))
        let updatedJPEG = try makeSyntheticJPEG(width: 96, height: 96)
        try updatedJPEG.write(to: avatarFiles.url(personID: person.id))
        try context.save()

        let renamedBumped = await waitUntil { people.buildKey != keyBeforeRename }
        XCTAssertTrue(renamedBumped, "Synced Person rename/relation/avatar save must move PhonePeople.buildKey")
        people.refreshIfNeeded()
        XCTAssertEqual(people.people.map(\.name), ["Robin Renamed"])
        XCTAssertEqual(people.people.first?.relation, .kind(.partner))
        let updatedAvatar = try XCTUnwrap(people.avatarImage(for: person.id))
        XCTAssertFalse(firstAvatar === updatedAvatar, "Modified avatar file must be evicted and reloaded")

        // 3. Synced Person hide bumps `personRevision` and removes the person from visible entries.
        let keyBeforeHide = people.buildKey
        person.hidden = true
        person.updatedAt = Date(timeIntervalSinceReferenceDate: 2_600)
        try context.save()

        let hiddenBumped = await waitUntil { people.buildKey != keyBeforeHide }
        XCTAssertTrue(hiddenBumped, "Synced Person hide must move PhonePeople.buildKey")
        people.refreshIfNeeded()
        XCTAssertTrue(people.people.isEmpty)
    }

    // MARK: - #3 (S-03) ChapterShelf.ensureFocus on VisionLane with deduplication

    func testChapterShelfEnsureFocusDeduplicatesConcurrentCallsAndCaches() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let defaults = try makeDefaults()
        let shelf = ChapterShelf(store: store, decisions: defaults)
        let image = try makeSyntheticCGImage(width: 64, height: 64)

        async let first = shelf.ensureFocus(for: "photo-focus-1", image: image)
        async let second = shelf.ensureFocus(for: "photo-focus-1", image: image)
        let (focus1, focus2) = await (first, second)

        XCTAssertNotNil(focus1)
        XCTAssertEqual(focus1, focus2)
        XCTAssertEqual(shelf.photoFocus(for: "photo-focus-1"), focus1)
    }

    // MARK: - #10 (S-11) Off-main NearestPlaceIndex & skipping full rebuild on favorite-only save

    func testChapterShelfBuildsPlaceIndexFromReplicaAndSkipsFullRebuildOnFavoriteOnlySave() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let defaults = try makeDefaults()

        let place = Place(
            id: "place-kyoto",
            name: "Kyoto",
            latitude: 35.0116,
            longitude: 135.7681
        )
        let trip = Trip(id: "trip-1", name: "Autumn in Kyoto")
        let item = MediaItem(
            id: "photo-kyoto-1",
            captureDate: Date(timeIntervalSinceReferenceDate: 700_000_000),
            latitude: 35.0120,
            longitude: 135.7685,
            tripID: trip.id,
            trip: trip
        )
        context.insert(place)
        context.insert(trip)
        context.insert(item)
        try context.save()

        let store = LibraryStore()
        store.start(context: context)
        let shelf = ChapterShelf(store: store, decisions: defaults)

        let built = await waitUntil {
            await shelf.refresh()
            return shelf.isBuilt && shelf.cards.count == 1
        }
        XCTAssertTrue(built, "ChapterShelf should build from PhotoReplica")
        let initialBuilds = shelf.fullBuildCount
        XCTAssertGreaterThanOrEqual(initialBuilds, 1)
        XCTAssertEqual(shelf.photo(id: "photo-kyoto-1")?.placeHint, "Kyoto")

        // Saving a Favorite moves `photoReplica.generation` without changing
        // photos, places, chapters, memories, or faces.
        let genBefore = store.photoReplica.generation
        context.insert(Favorite(accountID: MomentsAccount.localID, isFavorite: true, mediaItem: item))
        try context.save()
        let replicaMoved = await waitUntil {
            store.photoReplica.generation != genBefore && store.photoReplica.photosAreCurrent
        }
        XCTAssertTrue(replicaMoved)

        _ = await shelf.refresh()
        XCTAssertEqual(
            shelf.fullBuildCount,
            initialBuilds,
            "Favorite-only save should not trigger a full ChapterShelf timeline rebuild"
        )
    }

    // MARK: - #37 (S-22) ChapterCoverStore.book cache

    func testChapterCoverStoreBookCachesAndInvalidatesOnChange() throws {
        let defaults = try makeDefaults()
        var book = ChapterCoverBook()
        book.focus["p1"] = CoverFocus(x: 0.3, y: 0.4)
        ChapterCoverStore.save(book, defaults: defaults)

        let first = ChapterCoverStore.book(defaults: defaults)
        let second = ChapterCoverStore.book(defaults: defaults)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.focus["p1"], CoverFocus(x: 0.3, y: 0.4))

        book.focus["p1"] = CoverFocus(x: 0.7, y: 0.2)
        ChapterCoverStore.save(book, defaults: defaults)
        let updated = ChapterCoverStore.book(defaults: defaults)
        XCTAssertEqual(updated.focus["p1"], CoverFocus(x: 0.7, y: 0.2))
    }

    // MARK: - #11 (S-16) TransitionFreezeGate route push duration

    func testRoutePushFreezePolicyMatchesPhoneOpenTempoAndSkipsReduceMotion() {
        XCTAssertEqual(PhoneRoutePushFreezePolicy.duration, .milliseconds(240))
        XCTAssertEqual(PhoneRoutePushFreezePolicy.freezeDuration(reduceMotion: false), .milliseconds(240))
        XCTAssertNil(PhoneRoutePushFreezePolicy.freezeDuration(reduceMotion: true))
    }

    // MARK: - #37 (S-19) MainThreadTurns iPhone launch policy

    func testMainThreadTurnsLaunchPolicyOnIPhone() {
        XCTAssertFalse(MainThreadTurns.isRunning, "Unit-test host must keep MainThreadTurns inactive")
        XCTAssertTrue(
            PhoneAppDelegate.shouldStartMainThreadTurns(
                isUnitTestHost: false,
                opensSelfCheck: false,
                opensShowcase: false
            )
        )
        XCTAssertFalse(
            PhoneAppDelegate.shouldStartMainThreadTurns(
                isUnitTestHost: true,
                opensSelfCheck: false,
                opensShowcase: false
            )
        )
        XCTAssertFalse(
            PhoneAppDelegate.shouldStartMainThreadTurns(
                isUnitTestHost: false,
                opensSelfCheck: true,
                opensShowcase: false
            )
        )
        XCTAssertFalse(
            PhoneAppDelegate.shouldStartMainThreadTurns(
                isUnitTestHost: false,
                opensSelfCheck: false,
                opensShowcase: true
            )
        )
    }

    // MARK: - Helpers

    private func makeDefaults() throws -> UserDefaults {
        let name = "PhoneLaunchWave1BTests-\(UUID().uuidString)"
        return try XCTUnwrap(temporaryDefaults(name))
    }

    private func temporaryFolder(_ label: String) -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneLaunchWave1BTests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }

    private func makeLibraryWithTrip(owner: String, defaults: UserDefaults) throws -> PhoneLibrary {
        let library = PhoneLibrary(folder: temporaryFolder("lib"))
        try library.prepare()
        try library.apply(.adopt(owner))
        do {
            let container = try library.open(notices: defaults)
            container.mainContext.insert(Trip(id: "synthetic-trip", name: "Synthetic trip"))
            try container.mainContext.save()
        }
        return library
    }

    private func makeSyntheticCGImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "PhoneLaunchWave1BTests", code: 1)
        }
        context.setFillColor(red: 0.72, green: 0.48, blue: 0.36, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeSyntheticJPEG(width: Int, height: Int) throws -> Data {
        let cgImage = try makeSyntheticCGImage(width: width, height: height)
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }
}
