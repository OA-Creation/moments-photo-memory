import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Tests for S5a-3 `PhoneDailyQuickSend`, `RecipientPickerSheet`, and `CircleManageSheet`.
/// Uses synthetic in-memory SwiftData stores and temporary directories only.
@MainActor
final class PhoneDailyQuickSendTests: XCTestCase {
    private var tempFolders: [URL] = []

    override func tearDown() async throws {
        for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        tempFolders = []
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        try MomentsPersistence.makeContainer(inMemory: true)
    }

    private func makeJPEGData(width: Int = 160, height: Int = 120) throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        let image = renderer.image { ctx in
            UIColor(red: 0.7, green: 0.35, blue: 0.2, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.85))
    }

    func testFlagOffBlocksCreateSendAndShareCard() async throws {
        let container = try makeInMemoryContainer()
        let coordinator = PhoneDailyQuickSend(container: container, dailyCirclesEnabled: { false })
        coordinator.refreshCircles()
        XCTAssertTrue(coordinator.circles.isEmpty)

        do {
            _ = try await coordinator.createCircle(name: "Friends")
            XCTFail("Expected featureDisabled")
        } catch let error as CircleSharingError {
            XCTAssertEqual(error, .featureDisabled)
        }

        let jpeg = try makeJPEGData()
        let draft = DailySendDraft(recipients: [.couple], remarkText: "Hello")
        let result = coordinator.enqueueSend(draft: draft, imageSource: .encodedData(jpeg), recipientNames: ["Us"])
        if case .failure(let error) = result {
            XCTAssertEqual(error, .featureDisabled)
        } else {
            XCTFail("Expected send refused when flag is off")
        }
        let disabledCard = await coordinator.renderExternalShareCard(imageData: jpeg, content: DailyShareCardContent(remarkText: "Hi"))
        XCTAssertNil(disabledCard)
    }

    func testCreateListAndDissolveCircleAndEnqueueWithUndoRestoresDraft() async throws {
        let container = try makeInMemoryContainer()
        let folder = FileManager.default.temporaryDirectory.appending(path: "PhoneDailyQuickSendTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tempFolders.append(folder)
        let previews = SharedPreviewFiles(folder: folder)

        let coordinator = PhoneDailyQuickSend(container: container, previews: previews, dailyCirclesEnabled: { true })
        let created = try await coordinator.createCircle(name: "Weekend Coffee", ownerDisplayName: "Maple")
        XCTAssertEqual(created.name, "Weekend Coffee")
        XCTAssertEqual(coordinator.circles.count, 1)

        // Enqueue within 5-second undo window -> active banner appears, zero DailyMoment rows persisted yet.
        let jpeg = try makeJPEGData()
        let draft = DailySendDraft(id: "draft-undo", recipients: [.circle(id: created.id)], remarkText: "Latte art!", placeName: "Old Town")
        let queued = coordinator.enqueueSend(draft: draft, imageSource: .encodedData(jpeg), recipientNames: [created.name], avatarInitials: ["W"])
        guard case .success = queued else { return XCTFail("Expected enqueue to succeed") }
        XCTAssertNotNil(coordinator.activeUndoBanner)
        XCTAssertEqual(coordinator.activeUndoBanner?.recipientNames, ["Weekend Coffee"])
        let preUndoMoments = try ModelContext(container).fetch(FetchDescriptor<DailyMoment>())
        XCTAssertTrue(preUndoMoments.isEmpty, "Zero rows/bytes should commit during 5 s undo countdown")

        // Undo immediately restores exact draft text and clears banner.
        let restored = coordinator.undoActiveSend()
        XCTAssertEqual(restored?.remarkText, "Latte art!")
        XCTAssertNil(coordinator.activeUndoBanner)

        // 30-minute memory remembers the circle on warm session.
        let state = coordinator.makeQuickSendState(hasPartnerShare: true, now: Date().addingTimeInterval(60))
        XCTAssertEqual(state.selectedRecipients, [.circle(id: created.id)])

        // External share card renders scrubbed 0-EXIF JPEG off the main thread.
        let cardData = try XCTUnwrap(await coordinator.renderExternalShareCard(imageData: jpeg, content: DailyShareCardContent(remarkText: "Latte art!", placeName: "Old Town")))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(cardData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        XCTAssertNil(props[kCGImagePropertyExifDictionary])

        // Dissolve removes circle cleanly.
        try await coordinator.dissolveCircle(id: created.id)
        XCTAssertTrue(coordinator.circles.isEmpty)
    }

    func testRenderExternalShareCardRunsOffMainThreadAndStripsEXIF() async throws {
        let container = try makeInMemoryContainer()
        let jpeg = try makeJPEGData()
        let lock = NSLock()
        var ranOnMainThread: Bool?
        let coordinator = PhoneDailyQuickSend(
            container: container,
            dailyCirclesEnabled: { true },
            shareCardRenderer: { data, content, enabled in
                lock.lock(); ranOnMainThread = Thread.isMainThread; lock.unlock()
                return DailyShareCardRenderer.render(imageData: data, content: content, dailyCirclesEnabled: enabled)?.jpegData
            }
        )
        let cardData = try XCTUnwrap(await coordinator.renderExternalShareCard(
            imageData: jpeg,
            content: DailyShareCardContent(remarkText: "Coffee walk", placeName: "Old Town")
        ))
        lock.lock(); let wasMain = ranOnMainThread; lock.unlock()
        XCTAssertEqual(wasMain, false, "External share card decode/render must never execute on @MainActor")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(cardData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        XCTAssertNil(props[kCGImagePropertyExifDictionary])
    }

    func testPendingStoreURLPersistsMidCountdownDraftAcrossRelaunchAndClearsOnAccountSwitch() async throws {
        let container = try makeInMemoryContainer()
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneDailyQuickSendPending-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tempFolders.append(folder)
        let pendingURL = DailySendQueue.pendingStoreURL(accountFolder: folder)

        let coordinator = PhoneDailyQuickSend(
            container: container,
            pendingStoreURL: pendingURL,
            dailyCirclesEnabled: { true }
        )
        let created = try await coordinator.createCircle(name: "Walk Club")
        let jpeg = try makeJPEGData()
        let draft = DailySendDraft(id: "draft-persist-1", recipients: [.circle(id: created.id)], remarkText: "Sunset sky")
        let queued = coordinator.enqueueSend(draft: draft, imageSource: .encodedData(jpeg), recipientNames: [created.name])
        guard case .success = queued else { return XCTFail("Expected enqueue to succeed") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingURL.path), "Mid-countdown draft must persist to pendingStoreURL")

        // Simulate relaunch with a fresh coordinator pointing to the same temp pendingStoreURL.
        let relaunched = PhoneDailyQuickSend(
            container: container,
            pendingStoreURL: pendingURL,
            dailyCirclesEnabled: { true }
        )
        XCTAssertEqual(relaunched.unsentDrafts.map(\.id), ["draft-persist-1"])
        XCTAssertEqual(relaunched.unsentDrafts.first?.draft.remarkText, "Sunset sky")

        // Account switch clears all in-memory quick-send state cleanly.
        coordinator.clearForAccountSwitch()
        XCTAssertTrue(coordinator.circles.isEmpty)
        XCTAssertNil(coordinator.activeUndoBanner)
        XCTAssertNil(coordinator.lastSendMemory)
        XCTAssertTrue(coordinator.isColdLaunchSession)
        XCTAssertTrue(coordinator.unsentDrafts.isEmpty)
    }

    func testCircleOwnerSelfRemovalBlockedWithLiveCloudKitIDAndMutationsSurfaceErrorsAndBlockDoubleTap() async throws {
        let container = try makeInMemoryContainer()
        let ownerRecordID = "_owner_ck_record_12345"
        let friendRecordID = "_friend_ck_record_67890"
        let context = ModelContext(container)
        let membersJSON = CircleMemberMap.encodeMemberNames([
            ownerRecordID: "Maple",
            friendRecordID: "Jie"
        ])
        context.insert(DailyCircle(
            id: "live-circle-1",
            zoneName: SyncStateStore.circleZoneName(for: "live-circle-1"),
            zoneOwnerName: "",
            isSharedDatabase: false,
            name: "Coffee Crew",
            kind: .group,
            ownerAccountID: SyncAccountMap.localAlias,
            memberNamesJSON: membersJSON
        ))
        try context.save()

        let coordinator = PhoneDailyQuickSend(
            container: container,
            currentAccountMark: { PhoneAccount.mark(of: ownerRecordID) },
            dailyCirclesEnabled: { true }
        )
        coordinator.refreshCircles()
        let circle = try XCTUnwrap(coordinator.circles.first)
        let ownerMember = try XCTUnwrap(circle.members.first(where: { $0.accountID == ownerRecordID }))
        let friendMember = try XCTUnwrap(circle.members.first(where: { $0.accountID == friendRecordID }))
        XCTAssertTrue(ownerMember.isSelf, "Live CloudKit owner recordID must be marked isSelf")
        XCTAssertFalse(friendMember.isSelf)
        XCTAssertFalse(CircleManageSheet.canRemove(member: ownerMember, in: circle), "Owner must never see Remove Member")
        XCTAssertTrue(CircleManageSheet.canRemove(member: friendMember, in: circle))

        // Mutation helper surfaces thrown errors instead of swallowing them, and blocks concurrent double-taps.
        var isWorking = false
        var errorMessage: String?
        let failedResult = await CircleManageSheet.runMutation(
            isWorking: &isWorking,
            errorMessage: &errorMessage,
            fallbackError: "Update failed"
        ) {
            throw CircleSharingError.notReady
        }
        XCTAssertFalse(failedResult)
        XCTAssertFalse(isWorking)
        XCTAssertEqual(errorMessage, "Update failed")

        isWorking = true
        var ranWhileBusy = false
        let skipped = await CircleManageSheet.runMutation(
            isWorking: &isWorking,
            errorMessage: &errorMessage,
            fallbackError: "Update failed"
        ) {
            ranWhileBusy = true
        }
        XCTAssertFalse(skipped)
        XCTAssertFalse(ranWhileBusy, "Double-tap while isWorking must be ignored")
    }

    func testRecipientPickerAndCircleManageSheetsHostInLightAndDark() {
        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "L"])
        let circle = PhoneDailyCircleInfo(
            id: "c1", name: "Close Friends", kind: .group, iconGlyph: "", isOwnedByMe: true,
            members: [.init(accountID: SyncAccountMap.localAlias, displayName: "Maple"), .init(accountID: "u2", displayName: "Jie")],
            lastSentAt: Date()
        )
        var state = DailyQuickSendState(hasPartnerShare: true, circles: [circle.asOption], coupleOption: couple)
        let binding = Binding(get: { state }, set: { state = $0 })

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let picker = UIHostingController(rootView: RecipientPickerSheet(
                state: binding, avatarsByRecipient: [:], onCreateCircle: {}, onShareExternalCard: {}, onConfirm: {}, onClose: {}
            ).environment(\.colorScheme, scheme))
            picker.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
            picker.view.layoutIfNeeded()
            XCTAssertGreaterThan(picker.view.bounds.height, 0)

            let createSheet = UIHostingController(rootView: CircleManageSheet(
                mode: .create(sendAfterCreating: true), circles: [circle],
                onCreate: { _ in circle }, onInvite: { _ in }, onRemoveMember: { _, _ in },
                onLeave: { _ in }, onDissolve: { _ in }, onClose: {}
            ).environment(\.colorScheme, scheme))
            createSheet.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
            createSheet.view.layoutIfNeeded()
            XCTAssertGreaterThan(createSheet.view.bounds.height, 0)

            let manageSheet = UIHostingController(rootView: CircleManageSheet(
                mode: .manage, circles: [circle],
                onCreate: { _ in circle }, onInvite: { _ in }, onRemoveMember: { _, _ in },
                onLeave: { _ in }, onDissolve: { _ in }, onClose: {}
            ).environment(\.colorScheme, scheme))
            manageSheet.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
            manageSheet.view.layoutIfNeeded()
            XCTAssertGreaterThan(manageSheet.view.bounds.height, 0)
        }
    }
}
