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

        // Undo immediately restores exact draft text, clears banner, and rolls back lastSendMemory.
        let restored = coordinator.undoActiveSend()
        XCTAssertEqual(restored?.remarkText, "Latte art!")
        XCTAssertNil(coordinator.activeUndoBanner)
        XCTAssertNil(coordinator.lastSendMemory, "Undoing a send must roll back lastSendMemory so the undone circle is not remembered")
        XCTAssertTrue(coordinator.isColdLaunchSession)
        let afterUndoState = coordinator.makeQuickSendState(hasPartnerShare: true, now: Date().addingTimeInterval(60))
        XCTAssertEqual(afterUndoState.selectedRecipients, [.couple])

        // External share card renders scrubbed 0-EXIF JPEG off the main thread.
        let renderedCard = await coordinator.renderExternalShareCard(imageData: jpeg, content: DailyShareCardContent(remarkText: "Latte art!", placeName: "Old Town"))
        let cardData = try XCTUnwrap(renderedCard)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(cardData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        XCTAssertNil(props[kCGImagePropertyExifDictionary])

        // Dissolve removes circle cleanly.
        try await coordinator.dissolveCircle(id: created.id)
        XCTAssertTrue(coordinator.circles.isEmpty)
    }

    func testEndingACircleTakesItsPicturesOffThePhoneAndLeavesTheOthers() async throws {
        let container = try makeInMemoryContainer()
        let folder = FileManager.default.temporaryDirectory.appending(path: "PhoneDailyQuickSendTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        tempFolders.append(folder)
        let previews = SharedPreviewFiles(folder: folder)
        let coordinator = PhoneDailyQuickSend(container: container, previews: previews, dailyCirclesEnabled: { true })
        let ended = try await coordinator.createCircle(name: "Weekend Coffee")
        let kept = try await coordinator.createCircle(name: "Book Club")

        let context = ModelContext(container)
        context.insert(DailyMoment(id: "dm-ended", circleID: ended.id))
        context.insert(DailyMoment(id: "dm-kept", circleID: kept.id))
        try context.save()
        let picture: Data = try makeJPEGData()
        let endedURL: URL = try previews.write(picture, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-ended"))
        let keptURL: URL = try previews.write(picture, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: "dm-kept"))
        let photoURL: URL = try previews.write(picture, mediaID: "dm-ended")

        try await coordinator.dissolveCircle(id: ended.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: endedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: photoURL.path), "a photo's own preview is never a daily picture")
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
        let renderedCard = await coordinator.renderExternalShareCard(
            imageData: jpeg,
            content: DailyShareCardContent(remarkText: "Coffee walk", placeName: "Old Town")
        )
        let cardData = try XCTUnwrap(renderedCard)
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
            isWorking: { isWorking },
            setWorking: { isWorking = $0 },
            setError: { errorMessage = $0 },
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
            isWorking: { isWorking },
            setWorking: { isWorking = $0 },
            setError: { errorMessage = $0 },
            fallbackError: "Update failed"
        ) {
            ranWhileBusy = true
        }
        XCTAssertFalse(skipped)
        XCTAssertFalse(ranWhileBusy, "Double-tap while isWorking must be ignored")
    }

    func testAllowlistDoubleTapDedupCommittedMemoryAndRejectedOrFailedRecovery() async throws {
        let container = try makeInMemoryContainer()
        let coordinator = PhoneDailyQuickSend(
            container: container,
            dailyCirclesEnabled: { true },
            rejectedBannerDismissDelay: .milliseconds(80)
        )
        let created = try await coordinator.createCircle(name: "Book Club")
        let jpeg = try makeJPEGData()

        // 1. Unknown / stranger circle is rejected upfront before entering countdown.
        let strangerDraft = DailySendDraft(id: "stranger-1", recipients: [.circle(id: "unknown-circle-xyz")], remarkText: "Hi")
        let strangerResult = coordinator.enqueueSend(draft: strangerDraft, imageSource: .encodedData(jpeg), recipientNames: ["Stranger"])
        if case .failure(let error) = strangerResult {
            XCTAssertEqual(error, .invalidRecipients)
        } else {
            XCTFail("Unknown circle must be rejected upfront")
        }
        XCTAssertNil(coordinator.activeUndoBanner)

        // 2. Double-tap on same photo+recipient+remark returns duplicateDraftID without flushing first countdown early.
        let firstDraft = DailySendDraft(
            id: "tap-1",
            recipients: [.circle(id: created.id)],
            remarkText: "Great read",
            photosLocalIdentifier: "photo-local-42"
        )
        let secondTapDifferentUUID = DailySendDraft(
            id: "tap-2",
            recipients: [.circle(id: created.id)],
            remarkText: "Great read",
            photosLocalIdentifier: "photo-local-42"
        )
        guard case .success = coordinator.enqueueSend(draft: firstDraft, imageSource: .encodedData(jpeg), recipientNames: [created.name]) else {
            return XCTFail("First tap should enqueue")
        }
        let dupResult = coordinator.enqueueSend(draft: secondTapDifferentUUID, imageSource: .encodedData(jpeg), recipientNames: [created.name])
        if case .failure(let error) = dupResult {
            XCTAssertEqual(error, .duplicateDraftID)
        } else {
            XCTFail("Double-tap must be deduplicated rather than flushing the first countdown early")
        }
        let preCommitMoments = try ModelContext(container).fetch(FetchDescriptor<DailyMoment>())
        XCTAssertTrue(preCommitMoments.isEmpty, "Double-tap must not prematurely flush the first draft")
        _ = coordinator.undoActiveSend()

        // 3. Committed send remembers recipient for 30 minutes, updates circle.lastSentAt, and rejects replay of same draft ID.
        let fastQueue = DailySendQueue(
            dispatcher: FailingOrRecordingDispatcher(shouldFail: false),
            windowSeconds: 0,
            isDailyCirclesEnabled: { true }
        )
        let fastCoordinator = PhoneDailyQuickSend(
            container: container,
            dailyCirclesEnabled: { true },
            sendQueue: fastQueue,
            rejectedBannerDismissDelay: .milliseconds(60)
        )
        fastCoordinator.refreshCircles()
        let committedDraft = DailySendDraft(id: "commit-1", recipients: [.circle(id: created.id)], remarkText: "Committed")
        guard case .success = fastCoordinator.enqueueSend(draft: committedDraft, imageSource: .encodedData(jpeg), recipientNames: [created.name]) else {
            return XCTFail("Zero-window enqueue should succeed")
        }
        await fastCoordinator.waitForInFlightSends()
        XCTAssertEqual(fastCoordinator.lastSendMemory?.recipients, [.circle(id: created.id)])

        // Late undo on already-committed draft shows rejected banner then auto-dismisses.
        XCTAssertNil(fastCoordinator.undoActiveSend())
        XCTAssertEqual(fastCoordinator.activeUndoBanner?.undoRejected, true)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertNil(fastCoordinator.activeUndoBanner, "Rejected undo banner must auto-dismiss")

        // 4. Failed send surfaces in failedSends and rolls back lastSendMemory.
        let failingQueue = DailySendQueue(
            dispatcher: FailingOrRecordingDispatcher(shouldFail: true),
            windowSeconds: 0,
            isDailyCirclesEnabled: { true }
        )
        let failingCoordinator = PhoneDailyQuickSend(
            container: container,
            dailyCirclesEnabled: { true },
            sendQueue: failingQueue
        )
        failingCoordinator.refreshCircles()
        let failingDraft = DailySendDraft(id: "fail-1", recipients: [.circle(id: created.id)], remarkText: "Offline")
        guard case .success = failingCoordinator.enqueueSend(draft: failingDraft, imageSource: .encodedData(jpeg), recipientNames: [created.name]) else {
            return XCTFail("Enqueue should succeed before dispatch fails")
        }
        await failingCoordinator.waitForInFlightSends()
        XCTAssertEqual(failingCoordinator.failedSends.map(\.id), ["fail-1"])
        XCTAssertNil(failingCoordinator.lastSendMemory, "Failed send must roll back lastSendMemory")
        failingCoordinator.dismissFailedSend(draftID: "fail-1")
        XCTAssertTrue(failingCoordinator.failedSends.isEmpty)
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
                state: binding, audience: .bothOfUs, avatarsByRecipient: [:], onCreateCircle: {}, onShareExternalCard: {}, onConfirm: {}, onClose: {}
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

    func testAutoMatchChipsAndManualProtection() {
        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "L"])
        let friends = DailyRecipientOption(recipient: .circle(id: "friends"), name: "Close Friends", kind: .group, memberCount: 3, avatarInitials: ["J", "A"])
        var state = DailyQuickSendState(hasPartnerShare: true, circles: [friends], coupleOption: couple)
        let group = PersonBindingResolution(
            matchedPersonIDs: ["p-partner", "p-friend"], targets: [.partner, .circle("friends")],
            deliveryMode: .preselectConfirm, degradedFromAutoSend: true, partnerAutoSendEligibleAlone: true
        )
        XCTAssertTrue(state.applyAutomaticMatch(resolution: group, matchedNames: ["Lina", "Jie"]))
        XCTAssertTrue(state.isDegradedGroupPhoto)
        XCTAssertEqual(state.controlMode, .autoPreselectChips([couple, friends]))
        state.removeAutoSelectedChip(.circle(id: "friends"))
        XCTAssertEqual(state.selectedRecipients, [.couple])
        XCTAssertFalse(state.isDegradedGroupPhoto)
        XCTAssertFalse(state.applyAutomaticMatch(resolution: group, matchedNames: ["Lina", "Jie"]))
    }

    func testQuickSendSheetCTAsAndMissingQuickSendDoNotForceUnwrap() async throws {
        // 1. Missing daily.quickSend must throw CircleSharingError.notReady instead of force-unwrapping.
        do {
            _ = try await WritingQuickSendActions.createCircle(
                name: "Weekend Coffee",
                ownerDisplayName: "Maple",
                quickSend: nil
            )
            XCTFail("Expected CircleSharingError.notReady when quickSend is nil")
        } catch let error as CircleSharingError {
            XCTAssertEqual(error, .notReady)
        }

        // 2. RecipientPickerSheet primary CTA ("Send to …" and "Save for Only Me") triggers send for both shared recipients and Only Me, never for empty.
        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "S"])
        let friends = DailyRecipientOption(recipient: .circle(id: "c1"), name: "Coffee", kind: .group, memberCount: 3, avatarInitials: ["C"])
        let coupleState = DailyQuickSendState(hasPartnerShare: true, circles: [friends], coupleOption: couple)
        XCTAssertTrue(WritingQuickSendActions.shouldSendOnPickerConfirm(state: coupleState), "Send to Us CTA must send immediately")

        var circleOnlyState = coupleState
        circleOnlyState.setManualRecipients([.circle(id: "c1")])
        XCTAssertTrue(WritingQuickSendActions.shouldSendOnPickerConfirm(state: circleOnlyState), "Send to circle CTA must send immediately")

        var onlyMeState = coupleState
        onlyMeState.selectOnlyMe()
        XCTAssertTrue(WritingQuickSendActions.shouldSendOnPickerConfirm(state: onlyMeState), "Save for Only Me CTA must save immediately")

        let emptyState = DailyQuickSendState(hasPartnerShare: false, circles: [], coupleOption: couple)
        XCTAssertFalse(WritingQuickSendActions.shouldSendOnPickerConfirm(state: emptyState), "Empty selection must not send")

        // 3. CircleManageSheet "Create Circle and Send" sends only when creation succeeds in sendAfterCreating mode.
        XCTAssertTrue(WritingQuickSendActions.shouldSendAfterCircleCreate(mode: .create(sendAfterCreating: true), didCreate: true))
        XCTAssertFalse(WritingQuickSendActions.shouldSendAfterCircleCreate(mode: .create(sendAfterCreating: true), didCreate: false))
        XCTAssertFalse(WritingQuickSendActions.shouldSendAfterCircleCreate(mode: .create(sendAfterCreating: false), didCreate: true))
        XCTAssertFalse(WritingQuickSendActions.shouldSendAfterCircleCreate(mode: .manage, didCreate: true))
    }

    func testUndoDailySendRestoresLocalOnlyRecentPhotoAfterDismissAndTabSwitch() async throws {
        let session = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        let provider = SyntheticRecentPhotosProvider(authorizationStatus: .authorized)
        let controller = RecentPhotosController(provider: provider)
        let dayStore = RecentDayMemoryStore(persistsIn: nil)
        let localPhotoID = "local-only-undo-42"
        let localPhoto = RecentLocalPhoto(
            id: localPhotoID,
            localAssetID: "synth-local-only-42",
            libraryPhotoID: nil,
            date: Date(timeIntervalSince1970: 1_764_750_000)
        )
        var persistedText = ""
        let deck = PhoneRecentPhotoDeck(
            photos: [localPhoto],
            photosController: controller,
            dayMemoryStore: dayStore,
            onPersistDraft: { text, photo in
                if photo.id == localPhotoID { persistedText = text }
            }
        )

        let router = PhoneRouter()
        router.openRecentLocalPhoto(localPhotoID, deck: deck)
        XCTAssertNotNil(router.recentLocalDeck)

        let coordinator = PhoneDailyQuickSend(
            container: try makeInMemoryContainer(),
            dailyCirclesEnabled: { true }
        )
        let jpeg = try makeJPEGData()
        let draft = DailySendDraft(
            id: "local-undo-draft-1",
            recipients: [.couple],
            remarkText: "Morning espresso by the window",
            photosLocalIdentifier: localPhotoID
        )
        guard case .success(let item) = coordinator.enqueueSend(
            draft: draft,
            imageSource: .encodedData(jpeg),
            recipientNames: ["Us"],
            hasPartnerShare: true
        ) else {
            return XCTFail("Local-only quick send should enqueue")
        }

        // WritingPage retains the deck across the 5 s undo window, then dismisses (which clears recentLocalDeck).
        router.retainRecentLocalDeckForUndo(deck, draftID: item.id)
        router.recentPath.removeAll()
        XCTAssertNil(router.recentLocalDeck, "Dismissing WritingPage still releases active recentLocalDeck")

        // User switches away to Chapters during the 5-second undo window, then taps Undo Send.
        router.tab = .chapters
        let restored = try XCTUnwrap(coordinator.undoActiveSend())
        let didRestore = PhoneDailyUndoRestorer.restore(
            restored: restored,
            shelf: session.shelf,
            router: router
        )

        XCTAssertTrue(didRestore, "Undo must restore local-only Recent photo after dismiss")
        XCTAssertEqual(persistedText, "", "Undo alone must not save the words with the photo")
        XCTAssertEqual(coordinator.unsentWords(forPhotoIDs: [localPhotoID]).map(\.text), ["Morning espresso by the window"])
        XCTAssertEqual(router.tab, .recent, "Undo must return to the Recent tab")
        XCTAssertNotNil(router.recentLocalDeck, "Undo must reinstate recentLocalDeck for reopened WritingPage")
        XCTAssertEqual(router.recentPath, [.recentLocalPhoto(localPhotoID, opensForWriting: true)], "Undo must reopen WritingPage in typing mode")
        XCTAssertNil(router.undoRecentLocalDeck, "Retained undo deck must be consumed once restored")

        // Clearing on countdown expiry / account switch releases any retained undo deck cleanly.
        router.retainRecentLocalDeckForUndo(deck, draftID: "other-draft")
        router.clearUndoRecentLocalDeck()
        XCTAssertNil(router.undoRecentLocalDeck)
    }

    func testDailyQuickSendOnLibraryPhotoNeverCommitsChapterMemoryEvenAfterAutosaveAndUndo() async throws {
        let wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = wasReplicaEnabled }

        let session = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: true)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await session.shelf.refresh(), session.shelf.isBuilt, !session.shelf.cards.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        // Locate an unwritten library photo and a second library photo for baseline-preservation check.
        let allItems = try session.container.mainContext.fetch(FetchDescriptor<MediaItem>())
        let unwrittenItem = try XCTUnwrap(allItems.first(where: { $0.ownMemory == nil && session.shelf.photo(id: $0.id) != nil }))
        let unwrittenID = unwrittenItem.id
        let finishedBefore = session.actions.memoryFinishedCount[unwrittenID] ?? 0

        // Simulate typing on the unwritten library photo, including a >1.2 s pause that flushes an intermediate draft.
        session.actions.beginWriting(for: unwrittenID)
        session.actions.updateDraft("Daily-only coffee snap", for: unwrittenID)
        XCTAssertTrue(session.actions.saveDraft(for: unwrittenID))
        XCTAssertEqual(unwrittenItem.ownMemory?.text, "Daily-only coffee snap", "Intermediate autosave wrote a draft row")

        // Daily quick-send discards chapter writing without committing a chapter Memory or running AI.
        session.actions.discardWritingForDailyQuickSend(for: unwrittenID)
        XCTAssertNil(unwrittenItem.ownMemory, "Daily quick-send must not leave a permanent chapter Memory behind")
        XCTAssertEqual(session.actions.memoryFinishedCount[unwrittenID] ?? 0, finishedBefore)
        XCTAssertFalse(session.actions.isOrganizingMemory(for: unwrittenID))
        XCTAssertNil(session.actions.memoryDrafts[unwrittenID])

        // Tapping 5-second Undo opens WritingPage, which gives the words back, without committing a chapter Memory.
        let router = PhoneRouter()
        router.tab = .chapters
        let restoredDraft = DailySendDraft(
            id: "lib-undo-1",
            recipients: [.couple],
            remarkText: "Daily-only coffee snap",
            photosLocalIdentifier: unwrittenID
        )
        XCTAssertTrue(PhoneDailyUndoRestorer.restore(
            restored: restoredDraft,
            shelf: session.shelf,
            router: router
        ))
        XCTAssertNil(unwrittenItem.ownMemory, "Undo restore must keep chapter Memory empty until user explicitly saves")
        XCTAssertEqual(router.chaptersPath.last, .photo(unwrittenID, memoryID: nil, opensForWriting: true))

        // On a library photo that already has an existing chapter Memory, daily quick-send preserves it bit-for-bit.
        let existingItem = try XCTUnwrap(allItems.first(where: { $0.id != unwrittenID && $0.ownMemory != nil }))
        let existingID = existingItem.id
        let originalText = try XCTUnwrap(existingItem.ownMemory?.text)
        let originalRevisionsCount = existingItem.ownMemory?.revisions.count ?? 0
        session.actions.beginWriting(for: existingID)
        session.actions.updateDraft("Temporary daily remark", for: existingID)
        XCTAssertTrue(session.actions.saveDraft(for: existingID))
        let remarkSavedAt: Date = try XCTUnwrap(existingItem.ownMemory?.updatedAt)
        session.actions.discardWritingForDailyQuickSend(for: existingID)
        XCTAssertEqual(existingItem.ownMemory?.text, originalText, "Existing chapter Memory must be rolled back to its pre-sitting text")
        let takenBackAt: Date = try XCTUnwrap(existingItem.ownMemory?.updatedAt)
        XCTAssertTrue(remarkSavedAt < takenBackAt, "Taking the remark back must count as a later change on the person's other devices")
        XCTAssertEqual(existingItem.ownMemory?.revisions.count ?? 0, originalRevisionsCount, "Intermediate edit revision must be rolled back")
    }

    func testRecipientPickerCTAFitsInsideMediumDetentHeight() {
        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "S"])
        let state = DailyQuickSendState(hasPartnerShare: true, circles: [], coupleOption: couple)
        var mutableState = state
        let binding = Binding(get: { mutableState }, set: { mutableState = $0 })
        let mediumHeight: CGFloat = 420
        let host = UIHostingController(
            rootView: RecipientPickerSheet(
                state: binding, audience: .bothOfUs, avatarsByRecipient: [:],
                onCreateCircle: {}, onShareExternalCard: {}, onConfirm: {}, onClose: {}
            )
            .environment(\.colorScheme, .light)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: mediumHeight))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findConfirmFrame(in view: UIView) -> CGRect? {
            if view.accessibilityIdentifier == "recipient.picker.confirm" {
                return view.convert(view.bounds, to: window)
            }
            if let elements = view.accessibilityElements {
                for element in elements {
                    if let acc = element as? NSObject,
                       (acc as? UIAccessibilityIdentification)?.accessibilityIdentifier == "recipient.picker.confirm" {
                        let frame = (acc as? UIAccessibilityElement)?.accessibilityFrameInContainerSpace ?? .zero
                        if frame.height > 0 { return frame }
                    }
                }
            }
            for sub in view.subviews {
                if let found = findConfirmFrame(in: sub) { return found }
            }
            return nil
        }

        if let ctaFrame = findConfirmFrame(in: host.view) {
            XCTAssertGreaterThan(ctaFrame.height, 30)
            XCTAssertLessThanOrEqual(ctaFrame.maxY, mediumHeight, "RecipientPickerSheet CTA must not be clipped below .medium detent")
        } else {
            // Confirm button is pinned outside UIScrollView's content area in a safeAreaInset container.
            func hasScrollViewWithPinnedBottomSibling(in view: UIView) -> Bool {
                var scrollFrames: [CGRect] = []
                var nonScrollBottomViews: [CGRect] = []
                func walk(_ current: UIView) {
                    if current is UIScrollView {
                        scrollFrames.append(current.convert(current.bounds, to: window))
                        return
                    }
                    let frame = current.convert(current.bounds, to: window)
                    if frame.minY > mediumHeight * 0.65 && frame.maxY <= mediumHeight + 1 && frame.height >= 44 && frame.height <= 120 {
                        nonScrollBottomViews.append(frame)
                    }
                    for sub in current.subviews { walk(sub) }
                }
                walk(view)
                return !scrollFrames.isEmpty && !nonScrollBottomViews.isEmpty
            }
            XCTAssertTrue(hasScrollViewWithPinnedBottomSibling(in: host.view), "CTA must stay pinned in bottom safeAreaInset within .medium detent")
        }
        window.isHidden = true
    }

    func testUndoBannerUsesBothUsInitialsAndNeverInjectsCoupleFacesForFriendCircles() async throws {
        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "S"])
        let coffee = DailyRecipientOption(recipient: .circle(id: "c-coffee"), name: "Weekend Coffee", kind: .group, memberCount: 2, avatarInitials: ["J", "A"])
        let solo = DailyRecipientOption(recipient: .circle(id: "c-solo"), name: "Mom", kind: .group, memberCount: 1, avatarInitials: ["W"])

        // 1. Initials: single "Us" keeps BOTH initials ["M", "S"], single 2-member circle keeps ["J", "A"], single 1-member keeps ["W"], multi-select takes leading initial per target.
        XCTAssertEqual(WritingQuickSendActions.bannerAvatarInitials(for: [couple]), ["M", "S"])
        XCTAssertEqual(WritingQuickSendActions.bannerAvatarInitials(for: [coffee]), ["J", "A"])
        XCTAssertEqual(WritingQuickSendActions.bannerAvatarInitials(for: [solo]), ["W"])
        XCTAssertEqual(WritingQuickSendActions.bannerAvatarInitials(for: [couple, coffee]), ["M", "J"])

        // 2. PhoneDailyQuickSend sets isCoupleOnly ONLY for [.couple] sends, never for 1 friend circle or multi-circle sends.
        let container = try makeInMemoryContainer()
        let coordinator = PhoneDailyQuickSend(container: container, dailyCirclesEnabled: { true })
        let created = try await coordinator.createCircle(name: "Weekend Coffee")
        let jpeg = try makeJPEGData()
        let selfFace = Image(systemName: "person.circle")
        let partnerFace = Image(systemName: "person.circle.fill")

        // Couple-only send -> isCoupleOnly == true, couple faces allowed, both initials preserved.
        let coupleDraft = DailySendDraft(id: "banner-couple", recipients: [.couple], remarkText: "Hi")
        guard case .success = coordinator.enqueueSend(
            draft: coupleDraft,
            imageSource: .encodedData(jpeg),
            recipientNames: ["Us"],
            avatarInitials: WritingQuickSendActions.bannerAvatarInitials(for: [couple]),
            hasPartnerShare: true
        ) else { return XCTFail("Couple send should enqueue") }
        let coupleBanner = try XCTUnwrap(coordinator.activeUndoBanner)
        XCTAssertTrue(coupleBanner.isCoupleOnly)
        XCTAssertEqual(coupleBanner.avatarInitials, ["M", "S"])
        XCTAssertEqual(PhoneDailyUndoBannerAvatars.resolve(for: coupleBanner, selfFace: selfFace, partnerFace: partnerFace).count, 2)
        _ = coordinator.undoActiveSend()

        // Single friend circle -> recipientNames.count == 1, yet isCoupleOnly MUST be false and couple faces MUST NOT be injected.
        let friendDraft = DailySendDraft(id: "banner-friend", recipients: [.circle(id: created.id)], remarkText: "Latte")
        guard case .success = coordinator.enqueueSend(
            draft: friendDraft,
            imageSource: .encodedData(jpeg),
            recipientNames: [created.name],
            avatarInitials: ["W"],
            hasPartnerShare: true
        ) else { return XCTFail("Friend circle send should enqueue") }
        let friendBanner = try XCTUnwrap(coordinator.activeUndoBanner)
        XCTAssertEqual(friendBanner.recipientNames.count, 1)
        XCTAssertFalse(friendBanner.isCoupleOnly, "Single friend circle must never be flagged as couple-only")
        XCTAssertTrue(
            PhoneDailyUndoBannerAvatars.resolve(for: friendBanner, selfFace: selfFace, partnerFace: partnerFace).isEmpty,
            "Couple faces must never be shown for a single friend circle"
        )
        _ = coordinator.undoActiveSend()

        // Multi-target (Us + friend circle) -> isCoupleOnly MUST be false and couple faces MUST NOT be injected.
        let multiDraft = DailySendDraft(id: "banner-multi", recipients: [.couple, .circle(id: created.id)], remarkText: "Both")
        guard case .success = coordinator.enqueueSend(
            draft: multiDraft,
            imageSource: .encodedData(jpeg),
            recipientNames: ["Us", created.name],
            avatarInitials: ["M", "W"],
            hasPartnerShare: true
        ) else { return XCTFail("Multi-target send should enqueue") }
        let multiBanner = try XCTUnwrap(coordinator.activeUndoBanner)
        XCTAssertFalse(multiBanner.isCoupleOnly)
        XCTAssertTrue(PhoneDailyUndoBannerAvatars.resolve(for: multiBanner, selfFace: selfFace, partnerFace: partnerFace).isEmpty)
        _ = coordinator.undoActiveSend()
    }

    func testQuickSendFailureMessageSurfacesRealErrorsAndIgnoresDuplicateTap() {
        XCTAssertNil(WritingQuickSendActions.failureMessage(for: .duplicateDraftID))
        XCTAssertNil(WritingQuickSendActions.failureMessage(for: .featureDisabled))
        XCTAssertEqual(WritingQuickSendActions.failureMessage(for: .invalidRecipients)?.isEmpty, false)
        XCTAssertEqual(WritingQuickSendActions.failureMessage(for: .targetSlotUnavailable)?.isEmpty, false)
        XCTAssertEqual(WritingQuickSendActions.failureMessage(for: .previewRenderFailed)?.isEmpty, false)
        XCTAssertEqual(WritingQuickSendActions.failureMessage(for: .persistenceFailed)?.isEmpty, false)
        XCTAssertEqual(WritingQuickSendActions.failureMessage(for: .dispatchFailed("offline"))?.isEmpty, false)

        let couple = DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "S"])
        let state = DailyQuickSendState(hasPartnerShare: true, circles: [], coupleOption: couple)
        let host = UIHostingController(rootView: WritingQuickSendHintBar(
            state: state,
            errorMessage: WritingQuickSendActions.failureMessage(for: .targetSlotUnavailable)
        ))
        host.view.frame = CGRect(x: 0, y: 0, width: 350, height: 120)
        host.view.layoutIfNeeded()
        XCTAssertGreaterThan(host.view.bounds.height, 0)
    }
}

private struct FailingOrRecordingDispatcher: DailySendDispatcher {
    let shouldFail: Bool
    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        if shouldFail { throw DailySendError.dispatchFailed("simulated-offline") }
        return Dictionary(uniqueKeysWithValues: targets.map { ($0, "\(draft.id)-sent") })
    }
}
