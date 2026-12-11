import AppKit
import CloudKit
import Foundation
import MomentsCore
import os
import SwiftUI
import XCTest
@testable import Moments

/// Headless unit tests for Item 111 Package P3 (Mac Approved F4):
/// - Ultra-simple Chapter Films setup UI & default-collapsed `Advanced` disclosure
/// - 1-click Claude self-host setup prompt copy + privacy cleanliness + 2.5s feedback
/// - Single-line connection code input + conditional clipboard Paste pill
/// - Paused relay warning surfaced above the fold
/// - Automatic CloudKit shared-zone partner pairing with zero CloudKit schema drift
@MainActor
final class FilmSimplifiedF4Tests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmF4Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "moments.f4.tests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Default-Collapsed Advanced, Clipboard Pill, Paused Surface & Sharing Copy

    func testAdvancedDisclosureDefaultsCollapsedAndPausedSurfacesAboveFold() async throws {
        XCTAssertFalse(
            FilmSettingsPresentation.defaultAdvancedExpanded,
            "Advanced relay controls must start collapsed by default (F4)"
        )

        let relay = FilmRelayStandIn()
        relay.pauseReason = "too-many-wakes"
        let ownerStudio = FilmStudio(store: FilmStandInStore(relay: relay), defaults: defaults)
        try await ownerStudio.join(relay.invite(owner: true))
        XCTAssertTrue(FilmSettingsPresentation.shouldSurfacePauseAboveFold(status: ownerStudio.status))

        let partnerStudio = FilmStudio(store: FilmStandInStore(relay: relay), defaults: defaults)
        try await partnerStudio.join(relay.invite(owner: false))
        XCTAssertFalse(FilmSettingsPresentation.shouldSurfacePauseAboveFold(status: partnerStudio.status))

        await ownerStudio.resume()
        XCTAssertFalse(FilmSettingsPresentation.shouldSurfacePauseAboveFold(status: ownerStudio.status))
        XCTAssertFalse(FilmSettingsPresentation.shouldSurfacePauseAboveFold(status: nil))

        let cloudLine = FilmSettingsPresentation.partnerSharingLine(
            isOwner: true,
            partnerName: "Xiaolu",
            hasPartnerDevice: false,
            isSharedViaCloudKit: true
        )
        XCTAssertEqual(cloudLine, String(format: String(localized: "Shared with %@ via iCloud"), "Xiaolu"))

        let directLine = FilmSettingsPresentation.partnerSharingLine(
            isOwner: true,
            partnerName: "Xiaolu",
            hasPartnerDevice: true,
            isSharedViaCloudKit: false
        )
        XCTAssertEqual(directLine, String(format: String(localized: "Shared with %@"), "Xiaolu"))

        XCTAssertNil(
            FilmSettingsPresentation.partnerSharingLine(
                isOwner: true,
                partnerName: "Xiaolu",
                hasPartnerDevice: false,
                isSharedViaCloudKit: false
            )
        )
    }

    func testClipboardPastePillAndSetupSessionCopyPromptFeedback() async throws {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let validCode = #"{"type":"moments-film-invite","relay":"https://film.example.org","code":"code-1","expires":"2026-12-12T00:00:00Z"}"#
        let expiredCode = #"{"type":"moments-film-invite","relay":"https://film.example.org","code":"code-1","expires":"2026-01-01T00:00:00Z"}"#

        XCTAssertTrue(FilmSettingsPresentation.showsPasteClipboardPill(clipboardText: validCode, currentInput: "", now: now))
        XCTAssertFalse(FilmSettingsPresentation.showsPasteClipboardPill(clipboardText: validCode, currentInput: "already typing", now: now))
        XCTAssertFalse(FilmSettingsPresentation.showsPasteClipboardPill(clipboardText: expiredCode, currentInput: "", now: now))
        XCTAssertFalse(FilmSettingsPresentation.showsPasteClipboardPill(clipboardText: "hello world", currentInput: "", now: now))
        XCTAssertFalse(FilmSettingsPresentation.showsPasteClipboardPill(clipboardText: nil, currentInput: "", now: now))

        let relay = FilmRelayStandIn()
        let studio = FilmStudio(store: FilmStandInStore(relay: relay), defaults: defaults)
        let session = FilmSetupSession(studio: studio)

        let relayInviteJSON = try XCTUnwrap(String(data: relay.invite(owner: true).fileData(), encoding: .utf8))
        session.refreshClipboard(text: "```json\n\(relayInviteJSON)\n```")
        XCTAssertTrue(session.clipboardHasInvite)

        XCTAssertTrue(session.pasteInviteFromClipboard(text: "  \(relayInviteJSON)  "))
        XCTAssertEqual(session.inviteText, relayInviteJSON)
        XCTAssertFalse(session.clipboardHasInvite)
        XCTAssertTrue(session.canConnect)

        // Copying the Claude setup prompt writes the full prompt and auto-resets feedback.
        var copiedText: String?
        let returned = session.copySetupPrompt(
            language: .zh,
            writeToPasteboard: { copiedText = $0 },
            resetAfter: .milliseconds(40)
        )
        XCTAssertEqual(copiedText, returned)
        XCTAssertTrue(returned.contains("https://film.example.org"))
        XCTAssertTrue(returned.contains("POST /v1/join"))
        XCTAssertTrue(session.copiedPrompt)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertFalse(session.copiedPrompt)

        // Joining with the pasted invite connects immediately.
        let connected = await session.connectPastedInvite()
        XCTAssertTrue(connected)
        XCTAssertNotNil(studio.link)
        XCTAssertTrue(session.inviteText.isEmpty)
    }

    // MARK: - Automatic CloudKit Shared-Zone Partner Pairing (Zero Schema Drift)

    func testCloudKitPartnerAutoPairingRoundTripUsesDeployedPreviewAssetAndPreventsReconnectLoop() async throws {
        let relay = FilmRelayStandIn()
        let sharedZone = CKRecordZone.ID(zoneName: SyncStateStore.defaultZoneName, ownerName: CKCurrentUserDefaultName)
        let cloudBackend = MockPartnerInviteCloudBackend(
            storageFolder: tempRoot.appending(path: "mock-cloud", directoryHint: .isDirectory)
        )

        let ownerCloudStore = OnDemandCloudMediaStore(
            cacheFolder: tempRoot.appending(path: "owner-cache", directoryHint: .isDirectory),
            thumbnailCacheFolder: nil,
            defaults: defaults,
            sharedBackend: cloudBackend,
            sharedZoneID: sharedZone
        )
        let partnerCloudStore = OnDemandCloudMediaStore(
            cacheFolder: tempRoot.appending(path: "partner-cache", directoryHint: .isDirectory),
            thumbnailCacheFolder: nil,
            defaults: defaults,
            sharedBackend: cloudBackend,
            sharedZoneID: sharedZone
        )

        let ownerDefaultsSuite = "moments.f4.owner.\(UUID().uuidString)"
        let partnerDefaultsSuite = "moments.f4.partner.\(UUID().uuidString)"
        let ownerDefaults = try XCTUnwrap(UserDefaults(suiteName: ownerDefaultsSuite))
        let partnerDefaults = try XCTUnwrap(UserDefaults(suiteName: partnerDefaultsSuite))
        defer {
            ownerDefaults.removePersistentDomain(forName: ownerDefaultsSuite)
            partnerDefaults.removePersistentDomain(forName: partnerDefaultsSuite)
        }

        let ownerStudio = FilmStudio(
            store: FilmStandInStore(relay: relay),
            cloudMediaStore: ownerCloudStore,
            partnerSharingRole: { .owner },
            defaults: ownerDefaults
        )
        ownerStudio.defaultPartnerAutoConfirm = true

        // Joining as owner refreshes devices and automatically mints + uploads a
        // partner invite into `moments-shared` using deployed `PreviewAsset`.
        try await ownerStudio.join(relay.invite(owner: true))

        XCTAssertTrue(ownerStudio.partnerInviteSyncedViaCloudKit)
        XCTAssertTrue(ownerStudio.isSharedWithPartnerViaCloudKit)
        XCTAssertEqual(cloudBackend.savedRecords.count, 1)

        let savedRecord = try XCTUnwrap(cloudBackend.savedRecords.first)
        XCTAssertEqual(savedRecord.recordType, "PreviewAsset", "Must reuse deployed PreviewAsset with 0 CloudKit schema drift")
        XCTAssertEqual(savedRecord["mediaID"] as? String, OnDemandCloudMediaStore.partnerFilmInviteLogicalKey)
        XCTAssertTrue(OnDemandCloudMediaKey.isOnDemandKey(OnDemandCloudMediaStore.partnerFilmInviteLogicalKey))
        XCTAssertNotNil(savedRecord["preview"] as? CKAsset)

        // Calling sync again while the uploaded invite is still fresh must NOT mint a duplicate.
        let duplicateUpload = await ownerStudio.syncPartnerPairingIfNeeded()
        XCTAssertFalse(duplicateUpload)
        XCTAssertEqual(cloudBackend.savedRecords.count, 1)

        // Partner Mac starts unconnected and auto-joins from `moments-shared` with zero manual file export.
        let partnerStudio = FilmStudio(
            store: FilmStandInStore(relay: relay),
            cloudMediaStore: partnerCloudStore,
            partnerSharingRole: { .partner },
            defaults: partnerDefaults
        )
        XCTAssertNil(partnerStudio.link)

        let joinedViaCloud = await partnerStudio.syncPartnerPairingIfNeeded()
        XCTAssertTrue(joinedViaCloud)
        XCTAssertEqual(partnerStudio.link?.isOwner, false)
        XCTAssertTrue(partnerStudio.pairedViaCloudKit)
        XCTAssertTrue(partnerStudio.isSharedWithPartnerViaCloudKit)

        // Owner sees the newly paired partner Mac with autoConfirm preserved.
        await ownerStudio.refresh()
        XCTAssertEqual(ownerStudio.partnerDevices.count, 1)
        XCTAssertEqual(ownerStudio.partnerDevices.first?.autoConfirm, true)

        // Explicit disconnect on partner Mac remembers the used invite code so it
        // never auto-reconnects to the same stale invite.
        partnerStudio.disconnect()
        XCTAssertNil(partnerStudio.link)
        XCTAssertFalse(partnerStudio.pairedViaCloudKit)
        let rejoinedStale = await partnerStudio.syncPartnerPairingIfNeeded()
        XCTAssertFalse(rejoinedStale)
        XCTAssertNil(partnerStudio.link)

        // Expired invite payload is rejected cleanly without connecting.
        let expiredPayload = Data(#"{"type":"moments-film-invite","relay":"https://film.example.org","code":"expired-code","expires":"2020-01-01T00:00:00Z"}"#.utf8)
        let joinedExpired = await partnerStudio.syncPartnerPairingIfNeeded(
            prefetchedInviteData: expiredPayload,
            now: Date(timeIntervalSince1970: 1_796_000_000)
        )
        XCTAssertFalse(joinedExpired)
        XCTAssertNil(partnerStudio.link)
    }

    // MARK: - Offscreen SwiftUI Layout Smoke Rendering (Zero Window, Zero Focus)

    func testSimplifiedSettingsAndSetupPopoverRenderCleanlyOffscreen() async throws {
        let relay = FilmRelayStandIn()
        let unlinkedStudio = FilmStudio(store: FilmStandInStore(relay: relay), defaults: defaults)
        let folder = FilmFolder(root: tempRoot.appending(path: "FilmRender", directoryHint: .isDirectory))
        let unlinkedDirector = FilmDirector(studio: unlinkedStudio, folder: folder, pollInterval: .seconds(60))

        // 1. Unconnected primary card (collapsed Advanced & expanded Advanced)
        try assertRendersNonEmpty(
            Form {
                FilmSettingsSection(studio: unlinkedStudio, director: unlinkedDirector, initialAdvancedExpanded: false)
            }
            .formStyle(.grouped)
            .frame(width: 600, height: 340)
        )
        try assertRendersNonEmpty(
            Form {
                FilmSettingsSection(studio: unlinkedStudio, director: unlinkedDirector, initialAdvancedExpanded: true)
            }
            .formStyle(.grouped)
            .frame(width: 600, height: 420)
        )

        // 2. Connected owner card + paused warning above fold
        relay.pauseReason = "too-many-wakes"
        let linkedStudio = FilmStudio(store: FilmStandInStore(relay: relay), defaults: defaults)
        try await linkedStudio.join(relay.invite(owner: true))
        let linkedDirector = FilmDirector(studio: linkedStudio, folder: folder, pollInterval: .seconds(60))

        try assertRendersNonEmpty(
            Form {
                FilmSettingsSection(studio: linkedStudio, director: linkedDirector, initialAdvancedExpanded: false)
            }
            .formStyle(.grouped)
            .frame(width: 600, height: 280)
        )

        // 3. Chapter toolbar setup popover
        let session = FilmSetupSession(studio: unlinkedStudio)
        try assertRendersNonEmpty(
            FilmSetupPopoverContent(
                session: session,
                onConnectText: {},
                onImportFile: {},
                onOpenSettings: {}
            )
        )
    }

    private func assertRendersNonEmpty<V: View>(_ view: V) throws {
        let hosting = NSHostingView(rootView: view)
        let fitting = hosting.fittingSize
        let size = CGSize(width: max(380, fitting.width), height: max(180, fitting.height))
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 0)
        XCTAssertGreaterThan(rep.pixelsHigh, 0)
    }
}

private final class MockPartnerInviteCloudBackend: OnDemandCloudMediaBackend, @unchecked Sendable {
    private struct State {
        var records: [CKRecord.ID: CKRecord] = [:]
        var savedOrder: [CKRecord] = []
    }

    private let storageFolder: URL
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(storageFolder: URL) {
        self.storageFolder = storageFolder
    }

    var savedRecords: [CKRecord] {
        state.withLock { $0.savedOrder }
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) async throws {}

    func saveRecord(_ record: CKRecord) async throws {
        try FileManager.default.createDirectory(at: storageFolder, withIntermediateDirectories: true)
        let stored = CKRecord(recordType: record.recordType, recordID: record.recordID)
        for key in record.allKeys() {
            if let asset = record[key] as? CKAsset, let sourceURL = asset.fileURL {
                let copyURL = storageFolder.appending(path: "\(UUID().uuidString)-\(sourceURL.lastPathComponent)")
                try FileManager.default.copyItem(at: sourceURL, to: copyURL)
                stored[key] = CKAsset(fileURL: copyURL)
            } else {
                stored[key] = record[key]
            }
        }
        state.withLock {
            $0.records[record.recordID] = stored
            $0.savedOrder.append(stored)
        }
    }

    func fetchRecord(with id: CKRecord.ID) async throws -> CKRecord? {
        state.withLock { $0.records[id] }
    }
}
