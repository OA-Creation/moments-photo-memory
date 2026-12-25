import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import Observation
import Photos
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import MomentsPhone

/// End-to-end iPhone Own-Zone (3D) unit tests:
/// - `PhoneStatus` + `PhoneSettingsRule` merging `moments-shared` and `moments-own`
///   without mixing personal chapters into the partner's shared chapter count;
/// - `PhoneThumbnails` on-demand preview fetch via `OwnPreviewTransport` hook
///   with disk-cache deduplication and zero fetches for partner/demo photos;
/// - `PhonePeople` projecting synced `Person`, `FaceObservation`, relations, and
///   `PersonAvatarFiles` into `RecentPersonItem` and filter memberships;
/// - `CloudSyncEngine` in iPhone push-only mode (`PhoneWriteRule.Zone.own`)
///   fetching personal library/people/avatars/groups/known places, safely writing
///   back memories and favorites, strictly blocking Mac photo/chapter deletions,
///   and keeping `moments-shared` free of private records.
@MainActor
final class PhoneOwnZoneTests: XCTestCase {
    private var folders: [URL] = []
    private var wasReplicaEnabled = false

    override func setUp() async throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
    }

    override func tearDown() async throws {
        PhotoReplica.isEnabled = wasReplicaEnabled
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }

    private func temporaryFolder(_ label: String = "PhoneOwnZoneTests") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(url)
        return url
    }

    private func makeSyntheticJPEGData(width: Int = 120, height: Int = 120) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.72, green: 0.45, blue: 0.34, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    // MARK: 1. Dual-zone status & Settings separation

    func testPhoneStatusMergesSharedAndOwnZoneCountsAndKeepsSharedChapterCountSeparate() {
        let facts = PhoneStatus.facts(
            connection: .connected,
            accountHint: .signedIn,
            phase: .notShared,
            joining: nil,
            sync: CloudSyncEngine.Status(pendingCount: 0, needsUpdate: false),
            ownSync: CloudSyncEngine.Status(pendingCount: 4, needsUpdate: true),
            isOnline: false
        )
        XCTAssertEqual(facts.account, .signedIn)
        XCTAssertEqual(facts.sharing, .none)
        XCTAssertEqual(facts.unsent, 4)
        XCTAssertTrue(facts.needsUpdate)
        // With personal chapters present, shelf shows chapters (not C2 empty state).
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: true), .chapters)
        // Only when BOTH zones are empty does C2 guidance appear.
        XCTAssertEqual(PhoneStatusRule.shelf(facts, hasChapters: false), .noSharedChapters)

        // Settings shows Sync row when own-zone is active even without a partner,
        // and reports ONLY truly shared chapters on the partner card.
        let settingsNotShared = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .none),
            sharedChapterCount: 0,
            ownZoneActive: true,
            totalChapterCount: 5
        ))
        XCTAssertTrue(settingsNotShared.showsSyncRow)
        XCTAssertEqual(settingsNotShared.partnerSubtitle, .none)
        XCTAssertEqual(settingsNotShared.syncStatus, .upToDate(nil))

        let settingsBoth = PhoneSettingsRule.presentation(.init(
            facts: SyncStatusFacts(account: .signedIn, sharing: .joined),
            sharedChapterCount: 2,
            partnerName: "Sam",
            ownZoneActive: true,
            totalChapterCount: 8
        ))
        XCTAssertEqual(settingsBoth.partnerSubtitle, .sharedChapters(2))
    }

    // MARK: 2. On-demand own-zone preview fetching in PhoneThumbnails

    func testPhoneThumbnailsFetchesOwnZonePreviewOnDemandAndSkipsPartnerAndDemoPhotos() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let previewFiles = SharedPreviewFiles(folder: temporaryFolder("own-previews"))
        let jpegData = try makeSyntheticJPEGData()

        // 1) Own-zone photo synced from Mac (sourceRaw == "shared", ownerAccountID == local-me)
        let ownPhoto = MediaItem(id: "own-photo-1", source: .file)
        ownPhoto.ownerAccountID = MomentsAccount.localID
        ownPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        // 2) Partner photo synced from moments-shared (sourceRaw == "shared", partner owner)
        let partnerPhoto = MediaItem(id: "partner-photo-1", source: .file)
        partnerPhoto.ownerAccountID = "_synthetic-partner"
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        // 3) Synthetic demo photo (no local original, not from sync zone)
        let demoPhoto = MediaItem(id: "demo-photo-1", source: .file)
        demoPhoto.sourceRaw = "demo"

        context.insert(ownPhoto)
        context.insert(partnerPhoto)
        context.insert(demoPhoto)
        try context.save()

        actor FetchRecorder {
            var requested: [String] = []
            func record(_ id: String) { requested.append(id) }
            func all() -> [String] { requested }
        }
        let recorder = FetchRecorder()

        let store = LibraryStore()
        let cache = ThumbnailCache(directory: temporaryFolder("thumb-cache"), photos: nil)
        let thumbnails = PhoneThumbnails(
            store: store,
            context: context,
            cache: cache,
            fetchOwnPreview: { mediaID in
                await recorder.record(mediaID)
                return try? previewFiles.write(jpegData, mediaID: mediaID)
            }
        )

        // First request for ownPhoto triggers on-demand fetch and returns a decoded UIImage.
        let fetchedOwn = await thumbnails.image(for: "own-photo-1", width: 120, height: 120)
        XCTAssertNotNil(fetchedOwn)
        // Partner photo and demo photo must NEVER hit OwnPreviewTransport.
        _ = await thumbnails.image(for: "partner-photo-1", width: 120, height: 120)
        _ = await thumbnails.image(for: "demo-photo-1", width: 120, height: 120)

        let requests = await recorder.all()
        XCTAssertEqual(requests, ["own-photo-1"])
    }

    // MARK: 3. PhonePeople projection & Moments multi-person filtering

    func testPhonePeopleProjectsSyncedPeopleAvatarsRelationsAndFeedsMomentsFilter() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let avatarFiles = PersonAvatarFiles(folder: temporaryFolder("phone-avatars"))
        let jpegData = try makeSyntheticJPEGData()

        let alex = Person(id: "person-alex", name: "Alex", hidden: false)
        let sam = Person(id: "person-sam", name: "Sam", hidden: false)
        let hidden = Person(id: "person-hidden", name: "Hidden", hidden: true)
        let unnamed = Person(id: "person-unnamed", name: "   ", hidden: false)
        context.insert(alex)
        context.insert(sam)
        context.insert(hidden)
        context.insert(unnamed)

        let f1 = FaceObservation(id: "f1", mediaID: "p1", rect: (x: 0, y: 0, w: 0.3, h: 0.3), embedding: Data(), cropData: Data(), quality: 0.9, personID: "person-alex", confirmed: true)
        let f2 = FaceObservation(id: "f2", mediaID: "p2", rect: (x: 0, y: 0, w: 0.3, h: 0.3), embedding: Data(), cropData: Data(), quality: 0.9, personID: "person-alex", confirmed: true)
        let f3 = FaceObservation(id: "f3", mediaID: "p2", rect: (x: 0.4, y: 0, w: 0.3, h: 0.3), embedding: Data(), cropData: Data(), quality: 0.9, personID: "person-sam", confirmed: true)
        context.insert(f1)
        context.insert(f2)
        context.insert(f3)

        let encodedRelations = try XCTUnwrap(LibraryDecisions.encode(["person-sam": PersonRelation.kind(.partner).storedValue]))
        context.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: encodedRelations))
        try context.save()

        _ = try avatarFiles.write(jpegData, personID: "person-alex")
        _ = try avatarFiles.write(jpegData, personID: "person-sam")

        let store = LibraryStore()
        let phonePeople = PhonePeople(store: store, context: context, avatars: avatarFiles)
        phonePeople.refresh()

        XCTAssertEqual(phonePeople.people.map(\.id), ["person-alex", "person-sam"])
        XCTAssertEqual(phonePeople.people.first?.photoCount, 2)
        XCTAssertEqual(phonePeople.people.last?.photoCount, 1)
        XCTAssertEqual(phonePeople.people.last?.relation, .kind(.partner))
        XCTAssertNotNil(phonePeople.people.first?.avatarFileURL)
        XCTAssertNotNil(phonePeople.partnerAvatarImage())
        XCTAssertEqual(phonePeople.personIDs(forPhoto: "p2"), ["person-alex", "person-sam"])
        XCTAssertEqual(phonePeople.recentPeople.map(\.id), ["person-alex", "person-sam"])
        XCTAssertNotNil(phonePeople.recentPeople.first?.avatarFileURL)

        // Multi-person filter on MomentsGridProjection narrows to photos containing both people.
        let now = Date(timeIntervalSince1970: 1_714_550_400)
        let input = MomentsSectionInput(
            id: "ch-1",
            chapterID: "ch-1",
            title: "Kyoto",
            startDate: now,
            endDate: now,
            isShared: false,
            photos: [
                MomentsPhotoEntry(
                    id: "p1", chapterID: "ch-1", chapterName: "Kyoto", title: "", date: now,
                    isVideo: false, isFavorite: false, writers: nil, placeNames: ["Kyoto"],
                    memoryTexts: [], commentTexts: [], personIDs: phonePeople.personIDs(forPhoto: "p1")
                ),
                MomentsPhotoEntry(
                    id: "p2", chapterID: "ch-1", chapterName: "Kyoto", title: "", date: now,
                    isVideo: false, isFavorite: false, writers: nil, placeNames: ["Kyoto"],
                    memoryTexts: [], commentTexts: [], personIDs: phonePeople.personIDs(forPhoto: "p2")
                ),
            ]
        )
        let filtered = MomentsGridProjection.sections(
            from: [input],
            filter: ChapterFilter(personIDs: ["person-alex", "person-sam"])
        )
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.photos.map(\.id), ["p2"])
    }

    // MARK: 4. Full Mac -> iPhone -> Mac own-zone round-trip + delete guard + zero shared leakage

    func testPhoneOwnZoneEnginePullsPrivateLibraryWritesBackSafelyAndBlocksMacDeletions() async throws {
        let t0 = Date(timeIntervalSince1970: 1_714_550_400)
        let t1 = t0.addingTimeInterval(60)
        let key = Data(repeating: 0x42, count: 32)
        let sharedZoneID = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        let macContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let phoneContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let macAvatars = PersonAvatarFiles(folder: temporaryFolder("mac-avatars"))
        let phoneAvatars = PersonAvatarFiles(folder: temporaryFolder("phone-avatars"))
        let cropData = try makeSyntheticJPEGData()

        // Seed Mac with an unshared private trip, a shared trip, person + face + avatar, group, and known place.
        let macCtx = macContainer.mainContext
        let privateTrip = Trip(id: "t-private", name: "Private Walk", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let privatePhoto = MediaItem(id: "m-private", captureDate: t0, kind: .photo, source: .file, tripID: "t-private", updatedAt: t0, updatedBy: MomentsAccount.localID)
        privatePhoto.trip = privateTrip

        let sharedTrip = Trip(id: "t-shared", name: "Shared Walk", updatedAt: t0, updatedBy: MomentsAccount.localID)
        let sharedPhoto = MediaItem(id: "m-shared", captureDate: t0, kind: .photo, source: .file, tripID: "t-shared", updatedAt: t0, updatedBy: MomentsAccount.localID)
        sharedPhoto.trip = sharedTrip

        let person = Person(id: "person-1", name: "Alex", hidden: false, createdAt: t0, updatedAt: t0)
        let face = FaceObservation(
            id: "face-1", mediaID: "m-private", rect: (x: 0.1, y: 0.1, w: 0.3, h: 0.3),
            embedding: Data(), cropData: cropData, quality: 0.95, personID: "person-1", confirmed: true
        )
        macCtx.insert(privateTrip)
        macCtx.insert(privatePhoto)
        macCtx.insert(sharedTrip)
        macCtx.insert(sharedPhoto)
        macCtx.insert(person)
        macCtx.insert(face)

        let groupsData = try JSONEncoder().encode([PeopleGroup(id: "grp-1", name: "Family")])
        let membersData = try JSONEncoder().encode(["grp-1": ["person-1"]])
        var book = KnownPlaceBook()
        book.places = [KnownPlace(id: "kp-home", name: "Home", role: .home, centre: GeoPoint(latitude: 0.01, longitude: 0.01), addedAt: t0)]
        macCtx.insert(LocalDecision(key: PeopleDecisionKeys.groups, value: try XCTUnwrap(LibraryDecisions.encode(groupsData)), updatedAt: t0))
        macCtx.insert(LocalDecision(key: PeopleDecisionKeys.groupMembers, value: try XCTUnwrap(LibraryDecisions.encode(membersData)), updatedAt: t0))
        macCtx.insert(LocalDecision(key: PeopleDecisionKeys.groupsSeeded, value: try XCTUnwrap(LibraryDecisions.encode(true)), updatedAt: t0))
        macCtx.insert(LocalDecision(key: KnownPlaceStore.key, value: try XCTUnwrap(LibraryDecisions.encode(book.encoded())), updatedAt: t0))
        try macCtx.save()

        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(space: .shared, zoneID: sharedZoneID, stateFolder: temporaryFolder("mac-shared")),
                CloudSyncEngine.ZoneRegistration(space: .own, zoneID: ownZoneID, stateFolder: temporaryFolder("mac-own"), recordNameKey: key),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: temporaryFolder("mac-previews")),
            avatars: macAvatars
        )

        // Mac reconciles: only t-shared goes to moments-shared; everything goes to moments-own.
        await macEngine.reconcile(sharingScope: .selectedTrips(["t-shared"]))
        let macOwnOut = await macEngine.testBuildOutgoingRecords(for: .own, now: t0)
        await macEngine.testPassOverOwnZone(now: t0)
        let macSharedOut = await macEngine.testBuildOutgoingRecords(for: .shared, now: t0)

        // Assert moments-shared has ZERO people, faces, groups, known places or unshared private trips/photos.
        let sharedTypes = Set(macSharedOut.saves.map(\.recordType))
        XCTAssertFalse(sharedTypes.contains("Person"))
        XCTAssertFalse(sharedTypes.contains("FaceObservation"))
        XCTAssertFalse(sharedTypes.contains("PeopleGroup"))
        XCTAssertFalse(sharedTypes.contains("KnownPlaceBook"))
        let sharedRecordIDs = Set(macSharedOut.saves.compactMap { $0[SyncSchema.idField] as? String })
        XCTAssertTrue(sharedRecordIDs.contains("t-shared"))
        XCTAssertTrue(sharedRecordIDs.contains("m-shared"), "photos no longer wait, so a private one would show")
        XCTAssertFalse(sharedRecordIDs.contains("t-private"))
        XCTAssertFalse(sharedRecordIDs.contains("m-private"))

        // Assert moments-own carries encrypted Own* records with HMAC record names.
        let ownTypes = Set(macOwnOut.saves.map(\.recordType))
        XCTAssertTrue(ownTypes.contains("OwnTrip"))
        XCTAssertTrue(ownTypes.contains("OwnMediaItem"))
        XCTAssertTrue(ownTypes.contains("OwnPerson"))
        XCTAssertTrue(ownTypes.contains("OwnFaceObservation"))
        XCTAssertTrue(ownTypes.contains("OwnPeopleGroup"))
        XCTAssertTrue(ownTypes.contains("OwnKnownPlaceBook"))
        XCTAssertTrue(macOwnOut.saves.allSatisfy { OwnZoneRecordName.isKeyed($0.recordID.recordName) })

        // iPhone connects in push-only own-zone mode and fetches Mac's moments-own records.
        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: temporaryFolder("phone-own"),
                    phonePushOnly: true,
                    recordNameKey: key
                ),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: temporaryFolder("phone-previews")),
            avatars: phoneAvatars
        )
        await phoneEngine.testApplyFetched(modifications: macOwnOut.saves)

        // Verify iPhone received private trip, photo, person, face, avatar, group, and known place.
        let phoneCtx = phoneContainer.mainContext
        XCTAssertEqual(Set(try phoneCtx.fetch(FetchDescriptor<Trip>()).map(\.id)), ["t-private", "t-shared"])
        XCTAssertEqual(try phoneCtx.fetch(FetchDescriptor<Person>()).map(\.name), ["Alex"])
        XCTAssertEqual(try phoneCtx.fetch(FetchDescriptor<FaceObservation>()).map(\.personID), ["person-1"])
        XCTAssertNotNil(phoneAvatars.data(personID: "person-1"))
        let phoneDecisions = try SyncModelCoding.decisionSnapshot(in: phoneCtx)
        XCTAssertEqual(phoneDecisions.peopleGroups.count, 1)
        XCTAssertNotNil(phoneDecisions.knownPlaceBook)

        // iPhone writes a personal memory & toggles a favorite on the private photo.
        let phonePhoto = try XCTUnwrap(try phoneCtx.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-private" })).first)
        let newMemory = Memory(text: "Written on iPhone", author: .me, authorAccountID: MomentsAccount.localID, updatedAt: t1, updatedBy: MomentsAccount.localID, mediaItem: phonePhoto)
        phoneCtx.insert(newMemory)
        phonePhoto.setFavorite(true, accountID: MomentsAccount.localID, context: phoneCtx)
        try phoneCtx.save()

        let favID = Favorite.recordID(mediaID: "m-private", accountID: MomentsAccount.localID)
        await phoneEngine.phoneSyncPrepare(
            saved: [SyncRecordKey(.memory, newMemory.id), SyncRecordKey(.favorite, favID)],
            deleted: []
        )
        let phoneOut = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t1)
        let phoneOutTypes = Set(phoneOut.saves.map(\.recordType))
        XCTAssertTrue(phoneOutTypes.contains("OwnMemory"))
        XCTAssertTrue(phoneOutTypes.contains("OwnFavorite"))

        // Mac fetches iPhone's write-backs and sees both the memory and the favorite.
        await macEngine.testApplyFetched(modifications: phoneOut.saves)
        let macMemories = try macCtx.fetch(FetchDescriptor<Memory>())
        XCTAssertTrue(macMemories.contains { $0.text == "Written on iPhone" })
        let macPrivatePhoto = try XCTUnwrap(try macCtx.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "m-private" })).first)
        XCTAssertTrue(macPrivatePhoto.isFavorite)

        // iPhone attempts to delete Mac's photo & trip locally: PhoneWriteRule.Zone.own MUST block both deletions.
        await phoneEngine.phoneSyncPrepare(
            saved: [],
            deleted: [SyncRecordKey(.mediaItem, "m-private"), SyncRecordKey(.trip, "t-private")]
        )
        let deleteBatch = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t1.addingTimeInterval(10))
        XCTAssertTrue(deleteBatch.deletes.isEmpty, "iPhone must never propagate deletions of Mac's photos or chapters to moments-own")
    }

    // MARK: 5. Item 76 regressions: synced stand-ins, degraded previews, PhotoKit cloud callback & shelf reactivity

    func testPhoneThumbnailsNeverCachesSyntheticStandInForMissingSyncedPreviewAndRetriesWhenReady() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let previewFiles = SharedPreviewFiles(folder: temporaryFolder("retry-previews"))
        let cacheFolder = temporaryFolder("retry-thumb-cache")
        let jpegData = try makeSyntheticJPEGData(width: 400, height: 300)

        let ownPhoto = MediaItem(id: "own-missing-1", source: .file)
        ownPhoto.ownerAccountID = MomentsAccount.localID
        ownPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw

        let partnerPhoto = MediaItem(id: "partner-missing-1", source: .file)
        partnerPhoto.ownerAccountID = "_synthetic-partner"
        partnerPhoto.sourceRaw = SyncModelCoding.sharedSourceRaw

        let demoPhoto = MediaItem(id: "demo-standin-1", source: .demo)

        context.insert(ownPhoto)
        context.insert(partnerPhoto)
        context.insert(demoPhoto)
        try context.save()

        actor FetchGate {
            var isReady = false
            func setReady(_ ready: Bool) { isReady = ready }
            func ready() -> Bool { isReady }
        }
        let gate = FetchGate()

        let store = LibraryStore()
        let cache = ThumbnailCache(directory: cacheFolder, photos: nil)
        let thumbnails = PhoneThumbnails(
            store: store,
            context: context,
            cache: cache,
            fetchOwnPreview: { mediaID in
                guard await gate.ready() else { return nil }
                return try? previewFiles.write(jpegData, mediaID: mediaID)
            }
        )

        // Before transport is ready, synced photos must return nil (quiet Paper.well)
        // and NEVER write a pastel synthetic stand-in JPEG to disk or memory.
        let initialOwn = await thumbnails.image(for: "own-missing-1", width: 240, height: 240)
        XCTAssertNil(initialOwn)
        let initialPartner = await thumbnails.image(for: "partner-missing-1", width: 240, height: 240)
        XCTAssertNil(initialPartner)
        XCTAssertNil(thumbnails.cachedImage(for: "own-missing-1", width: 240, height: 240))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cacheFolder.path)) ?? [], [])

        // Demo items still render deterministic synthetic thumbnails as designed.
        let demoImage = await thumbnails.image(for: "demo-standin-1", width: 120, height: 120)
        XCTAssertNotNil(demoImage)

        // Once ownPreviewTransport becomes ready and retryMissingSyncedPreviews() runs,
        // edition increments for missed IDs and the next fetch decodes the real preview.
        XCTAssertEqual(thumbnails.edition(of: "own-missing-1"), 0)
        await gate.setReady(true)
        thumbnails.retryMissingSyncedPreviews()
        XCTAssertEqual(thumbnails.edition(of: "own-missing-1"), 1)
        XCTAssertEqual(thumbnails.edition(of: "partner-missing-1"), 1)

        let retriedOwn = await thumbnails.image(for: "own-missing-1", width: 240, height: 240)
        XCTAssertNotNil(retriedOwn)
        XCTAssertNotNil(thumbnails.cachedImage(for: "own-missing-1", width: 240, height: 240))
    }

    func testSharedPreviewProducerRejectsDegradedMicroThumbnailsAndDetectsDegradedFiles() throws {
        // Degraded 48x36 or 120x90 cloud micro-thumbnails for full-res photos are rejected.
        XCTAssertFalse(SharedPreviewProducer.isUsablePreview(pixelWidth: 48, pixelHeight: 36, originalWidth: 4032, originalHeight: 3024))
        XCTAssertFalse(SharedPreviewProducer.isUsablePreview(pixelWidth: 120, pixelHeight: 90, originalWidth: 4032, originalHeight: 3024))
        XCTAssertFalse(SharedPreviewProducer.isUsablePreview(pixelWidth: 64, pixelHeight: 48, originalWidth: 0, originalHeight: 0))

        // Sharp local derivatives and genuinely tiny originals are accepted.
        XCTAssertTrue(SharedPreviewProducer.isUsablePreview(pixelWidth: 640, pixelHeight: 480, originalWidth: 4032, originalHeight: 3024))
        XCTAssertTrue(SharedPreviewProducer.isUsablePreview(pixelWidth: 160, pixelHeight: 120, originalWidth: 160, originalHeight: 120))

        // On-disk degraded detection distinguishes tiny blurry JPEGs from sharp previews.
        let folder = temporaryFolder("degraded-check")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tinyURL = folder.appending(path: "tiny.jpg")
        try makeSyntheticJPEGData(width: 48, height: 36).write(to: tinyURL)
        let sharpURL = folder.appending(path: "sharp.jpg")
        try makeSyntheticJPEGData(width: 480, height: 360).write(to: sharpURL)

        XCTAssertTrue(SharedPreviewProducer.isDegradedPreviewFile(at: tinyURL, originalWidth: 4032, originalHeight: 3024))
        XCTAssertFalse(SharedPreviewProducer.isDegradedPreviewFile(at: sharpURL, originalWidth: 4032, originalHeight: 3024))
        XCTAssertFalse(SharedPreviewProducer.isDegradedPreviewFile(at: tinyURL, originalWidth: 48, originalHeight: 36))
    }

    func testPhotoKitImageCallbackWaitsForCloudDownloadWhenNetworkAccessAllowed() {
        // With networkAccessAllowed == true, a degraded in-cloud callback is NOT terminal.
        let waiting = PhotoKitAssetSource.imageCallbackDecision(
            deliveryMode: .highQualityFormat,
            isDegraded: true,
            isCancelled: false,
            hasError: false,
            isInCloud: true,
            networkAccessAllowed: true
        )
        XCTAssertFalse(waiting.resume)

        // When the downloaded full-quality callback arrives, it resumes with usable == true.
        let downloaded = PhotoKitAssetSource.imageCallbackDecision(
            deliveryMode: .highQualityFormat,
            isDegraded: false,
            isCancelled: false,
            hasError: false,
            isInCloud: true,
            networkAccessAllowed: true
        )
        XCTAssertTrue(downloaded.resume)
        XCTAssertTrue(downloaded.usable)

        // With networkAccessAllowed == false, a degraded in-cloud callback IS terminal and unusable.
        let offline = PhotoKitAssetSource.imageCallbackDecision(
            deliveryMode: .highQualityFormat,
            isDegraded: true,
            isCancelled: false,
            hasError: false,
            isInCloud: true,
            networkAccessAllowed: false
        )
        XCTAssertTrue(offline.resume)
        XCTAssertFalse(offline.usable)
    }

    func testChapterShelfObservationTriggersWhenMissingChapterLaterAppears() async throws {
        let session = try PhoneSession.openInMemory(scenario: .empty)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            _ = await session.shelf.refresh()
            if session.shelf.isBuilt { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(session.shelf.isBuilt)
        XCTAssertNil(session.shelf.chapter(id: "later-trip"))

        let changed = expectation(description: "shelf.chapter(id:) triggers observation when chapter arrives")
        withObservationTracking {
            _ = session.shelf.chapter(id: "later-trip")
        } onChange: {
            changed.fulfill()
        }

        let ctx = session.container.mainContext
        let trip = Trip(id: "later-trip", name: "Arrived Trip", startDate: Date(), endDate: Date())
        let item = MediaItem(id: "later-photo", captureDate: Date(), kind: .photo, source: .demo, tripID: "later-trip", trip: trip)
        ctx.insert(trip)
        ctx.insert(item)
        try ctx.save()

        let appearDeadline = Date().addingTimeInterval(5)
        while Date() < appearDeadline {
            _ = await session.shelf.refresh()
            if session.shelf.chapter(id: "later-trip") != nil { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        await fulfillment(of: [changed], timeout: 2)
        XCTAssertNotNil(session.shelf.chapter(id: "later-trip"))
    }

    // MARK: 6. PS-2 Stage-3 phone own-zone library push-back (while delete guard stays intact)

    func testPhoneOwnZoneStage3PushesNewPhoneTripAndMediaBackToMacAndStillBlocksLocalDeletes() async throws {
        let t0 = Date(timeIntervalSince1970: 1_714_560_000)
        let key = Data(repeating: 0x51, count: 32)
        let ownZoneID = CKRecordZone.ID(zoneName: SyncStateStore.ownZoneName, ownerName: CKCurrentUserDefaultName)
        let accounts = SyncAccountMap(currentAccountID: "_synthetic-owner", partnerAccountID: "_synthetic-partner")

        let phoneContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let macContainer = try MomentsPersistence.makeContainer(inMemory: true)

        let phoneCtx = phoneContainer.mainContext
        let phoneTrip = Trip(id: "t-phone-new", name: "Phone Trip", startDate: t0, endDate: t0, updatedAt: t0, updatedBy: MomentsAccount.localID)
        let phonePhoto = MediaItem(id: "m-phone-new", captureDate: t0, kind: .photo, source: .file, tripID: "t-phone-new", updatedAt: t0, updatedBy: MomentsAccount.localID, localDayKey: "2024-05-01")
        phonePhoto.sourceRaw = SyncModelCoding.sharedSourceRaw
        phonePhoto.ownerAccountID = MomentsAccount.localID
        phonePhoto.trip = phoneTrip
        phoneCtx.insert(phoneTrip)
        phoneCtx.insert(phonePhoto)
        try phoneCtx.save()

        let phoneEngine = try CloudSyncEngine.makeForTesting(
            container: phoneContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: temporaryFolder("ps2-phone-own"),
                    phonePushOnly: true,
                    isOwner: true,
                    recordNameKey: key
                ),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: temporaryFolder("ps2-phone-previews"))
        )
        let macEngine = try CloudSyncEngine.makeForTesting(
            container: macContainer,
            scope: .privateDatabase,
            zones: [
                CloudSyncEngine.ZoneRegistration(
                    space: .own,
                    zoneID: ownZoneID,
                    stateFolder: temporaryFolder("ps2-mac-own"),
                    recordNameKey: key
                ),
            ],
            accounts: accounts,
            previews: SharedPreviewFiles(folder: temporaryFolder("ps2-mac-previews"))
        )

        await phoneEngine.phoneSyncPrepare(
            saved: [SyncRecordKey(.trip, "t-phone-new"), SyncRecordKey(.mediaItem, "m-phone-new")],
            deleted: []
        )
        let phoneOut = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0)
        XCTAssertTrue(phoneOut.saves.contains { $0.recordType == "OwnTrip" })
        XCTAssertTrue(phoneOut.saves.contains { $0.recordType == "OwnMediaItem" })
        XCTAssertTrue(phoneOut.saves.allSatisfy { OwnZoneRecordName.isKeyed($0.recordID.recordName) })

        await macEngine.testApplyFetched(modifications: phoneOut.saves)
        let macCtx = macContainer.mainContext
        XCTAssertEqual(try macCtx.fetch(FetchDescriptor<Trip>()).map(\.id), ["t-phone-new"])
        XCTAssertEqual(try macCtx.fetch(FetchDescriptor<MediaItem>()).map(\.id), ["m-phone-new"])

        // Confirm saves into phone's base, then verify local deletion of phone's own trip/media STILL emits 0 deletes.
        await phoneEngine.testApplyFetched(modifications: phoneOut.saves)
        await phoneEngine.phoneSyncPrepare(
            saved: [],
            deleted: [SyncRecordKey(.trip, "t-phone-new"), SyncRecordKey(.mediaItem, "m-phone-new")]
        )
        let deleteBatch = await phoneEngine.testBuildOutgoingRecords(for: .own, now: t0.addingTimeInterval(30))
        XCTAssertTrue(deleteBatch.deletes.isEmpty, "Stage-3 phone own-zone must never propagate local trip/media deletes")
    }
}
