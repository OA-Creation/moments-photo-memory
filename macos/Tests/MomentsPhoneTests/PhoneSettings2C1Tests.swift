import Foundation
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

@MainActor
final class PhoneSettings2C1Tests: XCTestCase {
    func testSyncAccessibilityUsesContainForProblemStatesAndCombineForInlineStates() {
        XCTAssertTrue(SettingsPage.usesContainedSyncAccessibility(for: .storageFull))
        XCTAssertTrue(SettingsPage.usesContainedSyncAccessibility(for: .updateNeeded))
        XCTAssertTrue(SettingsPage.usesContainedSyncAccessibility(for: .error("Temporary error")))

        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .offline(unsent: 0)))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .syncing(remaining: 3)))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .waitingToSend(2)))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .upToDate(Date())))
        XCTAssertFalse(SettingsPage.usesContainedSyncAccessibility(for: .waitingForFirstSync))
    }

    func testAutomaticMediaCacheBudgetRespondsToDiskHeadroomAndReplacesManualOverrides() {
        XCTAssertEqual(
            PhoneSettingsCachePolicy.automaticBudget(availableCapacityBytes: 2 * 1_024 * 1_024 * 1_024),
            .mb500
        )
        XCTAssertEqual(
            PhoneSettingsCachePolicy.automaticBudget(availableCapacityBytes: PhoneSettingsCachePolicy.lowDiskThresholdBytes),
            .gb1
        )
        XCTAssertEqual(
            PhoneSettingsCachePolicy.automaticBudget(availableCapacityBytes: nil),
            .gb1
        )

        let suiteName = "com.moments.phone.tests.cache-policy.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suiteName)!

        MediaCacheBudget.save(.unlimited, to: defaults)
        var applied: [MediaCacheBudget] = []
        let target = PhoneSettingsCachePolicy.syncAutomaticBudget(
            defaults: defaults,
            availableCapacityBytes: 12 * 1_024 * 1_024 * 1_024,
            apply: { next in
                applied.append(next)
                MediaCacheBudget.save(next, to: defaults)
            }
        )
        XCTAssertEqual(target, .gb1)
        XCTAssertEqual(applied, [.gb1])
        XCTAssertEqual(MediaCacheBudget.current(in: defaults), .gb1)

        // Calling again when already at the automatic tier does not re-apply.
        let repeatTarget = PhoneSettingsCachePolicy.syncAutomaticBudget(
            defaults: defaults,
            availableCapacityBytes: 12 * 1_024 * 1_024 * 1_024,
            apply: { applied.append($0) }
        )
        XCTAssertEqual(repeatTarget, .gb1)
        XCTAssertEqual(applied, [.gb1])
    }

    func testMemoryArchiveBuilderRendersChaptersPhotosDaysAndRepliesAsMarkdown() {
        let dayDate = PhoneMemoryArchiveBuilder.parseDayKey("2026-06-14")
        XCTAssertNotNil(dayDate)

        let input = MemoryArchive.Input(
            chapters: [
                MemoryArchive.Chapter(
                    id: "trip-1",
                    title: "Lisbon",
                    startDate: dayDate,
                    endDate: dayDate,
                    memories: [MemoryBookNote(text: "Warm tram ride.", isOwn: true)],
                    dayKeys: ["2026-06-14"]
                ),
            ],
            photos: [
                MemoryArchive.Photo(
                    chapterID: "trip-1",
                    dayKey: "2026-06-14",
                    photo: MemoryBookPhoto(
                        id: "p1",
                        date: dayDate,
                        placeName: "Alfama",
                        memories: [
                            MemoryBookMemory(
                                text: "Pastel de nata at sunrise.",
                                isOwn: false,
                                comments: [
                                    MemoryBookComment(text: "Still the best one.", isOwn: true, depth: 0),
                                    MemoryBookComment(text: "Agreed!", isOwn: false, depth: 1),
                                ]
                            ),
                        ]
                    )
                ),
            ],
            dayMemories: [
                MemoryArchive.DayMemories(
                    dayKey: "2026-06-14",
                    date: dayDate,
                    memories: [MemoryBookNote(text: "Walked all evening.", isOwn: true)]
                ),
            ],
            placeNotes: []
        )

        let markdown = PhoneMemoryArchiveBuilder.markdown(
            input: input,
            myName: "Ada",
            partnerName: "Bo",
            now: dayDate ?? Date()
        )
        XCTAssertTrue(markdown.contains("Lisbon"))
        XCTAssertTrue(markdown.contains("Warm tram ride."))
        XCTAssertTrue(markdown.contains("Walked all evening."))
        XCTAssertTrue(markdown.contains("Pastel de nata at sunrise."))
        XCTAssertTrue(markdown.contains("Still the best one."))
        XCTAssertTrue(markdown.contains("Agreed!"))
        XCTAssertTrue(markdown.contains("Ada"))
        XCTAssertTrue(markdown.contains("Bo"))
    }

    func testMemoryArchiveBuilderReadsFromShelfAndActionsWithoutSwiftDataInView() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)

        let captureDate = PhoneMemoryArchiveBuilder.parseDayKey("2026-06-14") ?? Date()
        let trip = Trip(id: "archive-trip", name: "Lisbon", startDate: captureDate, endDate: captureDate)
        let photo = MediaItem(
            id: "archive-photo",
            captureDate: captureDate,
            kind: .photo,
            tripID: trip.id,
            trip: trip
        )
        let memory = Memory(
            id: "archive-memory",
            text: "Pastel de nata at sunrise.",
            author: .partner,
            authorAccountID: "partner-account",
            createdAt: captureDate,
            mediaItem: photo
        )
        let comment = Comment(
            id: "archive-comment",
            memoryID: memory.id,
            text: "Still the best one.",
            authorAccountID: MomentsAccount.localID,
            createdAt: captureDate.addingTimeInterval(60)
        )
        let chapterMemory = CollectionMemory(
            id: "archive-chapter-memory",
            scope: .trip,
            scopeKey: trip.id,
            text: "Warm tram ride.",
            authorAccountID: MomentsAccount.localID,
            createdAt: captureDate
        )
        context.insert(trip)
        context.insert(photo)
        context.insert(memory)
        context.insert(comment)
        context.insert(chapterMemory)
        try context.save()

        let shelf = ChapterShelf(store: store)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await shelf.refresh(), !shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertFalse(shelf.cards.isEmpty, "expected seeded chapter on shelf")

        let actions = PhoneActions(
            store: store,
            context: context,
            notes: PhotoNoteService(makeOrganizers: { [] })
        )
        let markdown = PhoneMemoryArchiveBuilder.renderMarkdown(
            shelf: shelf,
            actions: actions,
            people: nil,
            myName: "Ada",
            partnerName: "Bo",
            now: captureDate
        )
        XCTAssertTrue(markdown.hasPrefix("# "))
        XCTAssertTrue(markdown.contains("Lisbon"), "missing chapter title: \(markdown)")
        XCTAssertTrue(markdown.contains("Warm tram ride."), "missing chapter memory: \(markdown)")
        XCTAssertTrue(markdown.contains("Pastel de nata at sunrise."), "missing photo memory: \(markdown)")
        XCTAssertTrue(markdown.contains("Still the best one."), "missing reply: \(markdown)")
        XCTAssertTrue(markdown.contains("Ada"))
        XCTAssertTrue(markdown.contains("Bo"))
    }

    /// As on the Mac; here with no photo left at all.
    func testMemoryArchiveHasOwnWordsWhosePhotoIsGone() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = LibraryStore()
        store.start(context: context)
        let me: String = MomentsAccount.localID
        let partner = "partner-account"
        let rows: [any PersistentModel] = [
            Memory(id: "m-gone", text: "Own early words", authorAccountID: me, mediaID: "p-gone"),
            Comment(id: "c-gone", memoryID: "m-gone", text: "Own early reply", authorAccountID: me),
            Comment(id: "c-left", memoryID: "m-left", text: "Own reply to what left", authorAccountID: me),
            Comment(id: "c-theirs", memoryID: "m-gone", text: "SECRET reply", authorAccountID: partner),
            Memory(id: "m-theirs", text: "SECRET words", author: .partner, authorAccountID: partner, mediaID: "p-gone-2"),
            CollectionMemory(id: "cm-gone", scope: .trip, scopeKey: "t-gone", text: "Own early chapter line", authorAccountID: me),
            // Its photos are gone for good, so no page has this chapter.
            Trip(id: "t-empty", name: "Empty"),
            CollectionMemory(id: "cm-empty", scope: .trip, scopeKey: "t-empty", text: "Own early line of an empty chapter", authorAccountID: me),
            // Still on the Recent page.
            CollectionMemory(id: "cm-draft", scope: .photo, scopeKey: CrossDeviceSyncKeys.recentDraftPrefix + "cloud-1", text: "SECRET draft", authorAccountID: me)
        ]
        rows.forEach { context.insert($0) }
        try context.save()

        let markdown = PhoneMemoryArchiveBuilder.renderMarkdown(
            shelf: ChapterShelf(store: store),
            actions: PhoneActions(store: store, context: context, notes: PhotoNoteService(makeOrganizers: { [] })),
            people: nil,
            myName: "Ada",
            partnerName: "Bo"
        )
        for words in ["words", "reply", "chapter line", "line of an empty chapter"] {
            XCTAssertEqual(markdown.components(separatedBy: "Own early " + words).count, 2, "\(words) is not there once in:\n\(markdown)")
        }
        XCTAssertTrue(markdown.contains("Own reply to what left"), markdown)
        XCTAssertFalse(markdown.contains("SECRET"), markdown)
    }

    func testSettingsAndPushedSubpagesHostCleanly() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let shelf = ChapterShelf(store: store, decisions: LibraryDecisions.shared)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            ownZoneActive: true
        )

        let settingsHost = UIHostingController(
            rootView: SettingsPage(syncError: "Could not reach iCloud")
                .environment(status)
                .environment(shelf)
        )
        settingsHost.loadViewIfNeeded()
        XCTAssertNotNil(settingsHost.view)

        let pushedAIHost = UIHostingController(rootView: PhoneAIModelSheet(isPushed: true))
        pushedAIHost.loadViewIfNeeded()
        XCTAssertNotNil(pushedAIHost.view)

        let report = PhoneDiagnosticsReportBuilder.build(facts: status.facts, cards: [])
        let pushedDiagnosticsHost = UIHostingController(
            rootView: PhoneSendDiagnosticsSheet(report: report, isPushed: true)
        )
        pushedDiagnosticsHost.loadViewIfNeeded()
        XCTAssertNotNil(pushedDiagnosticsHost.view)

        let standaloneDiagnosticsHost = UIHostingController(
            rootView: PhoneSendDiagnosticsSheet(report: report, isPushed: false)
        )
        standaloneDiagnosticsHost.loadViewIfNeeded()
        XCTAssertNotNil(standaloneDiagnosticsHost.view)

        XCTAssertEqual(SettingsPage.exportMemoriesAccessibilityIdentifier, "settings.export-memories")
        XCTAssertEqual(SettingsPage.iCloudBackupNoteAccessibilityIdentifier, "settings.icloud-backup-note")
    }

    func testSettingsReloadsTranslationAvailabilityWhenAIKeySavedAfterPopBegins() throws {
        let suiteName = "com.moments.phone.tests.ai-key-saved-reload.\(UUID().uuidString)"
        let defaults = temporaryDefaults(suiteName)!

        var cloudAIConfigured = false
        let translationModel = TranslationSettingsModel(
            defaults: defaults,
            cloudAIConfiguredProvider: { cloudAIConfigured }
        )
        XCTAssertFalse(translationModel.isCloudAIConfigured)

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let shelf = ChapterShelf(store: store, decisions: LibraryDecisions.shared)
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true),
            ownZoneActive: true
        )

        let host = UIHostingController(
            rootView: SettingsPage(translationSettings: translationModel)
                .environment(status)
                .environment(shelf)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(translationModel.isCloudAIConfigured)

        // Simulate pushed PhoneAIModelSheet.onDisappear committing the API key
        // and posting .aiKeySaved AFTER NavigationStack already popped path.
        cloudAIConfigured = true
        NotificationCenter.default.post(name: .aiKeySaved, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let updatedState = PhoneLanguageTranslationPresentation.state(for: translationModel)
        XCTAssertTrue(
            translationModel.isCloudAIConfigured,
            "SettingsPage must reload translationSettings when .aiKeySaved fires after popping PhoneAIModelSheet"
        )
        XCTAssertTrue(updatedState.isCloudAISelectable)
        XCTAssertFalse(updatedState.showsAIConfigurationHint)
    }
}
