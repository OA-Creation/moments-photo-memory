import CloudKit
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Regression coverage for Wave 1-B Part 2:
/// - #6 (S5-2 / iOS-2.2): Localized join failure translation and weak-network retry wiring
/// - #27 (S1-4): Determinate incoming sync count pass-through
/// - #39 (iOS-1.3): Store-open failure diagnostics error code capture and retry recovery
/// - #46 (S7-3): Foreign Apple Account switch banner state
@MainActor
final class PhoneLaunchWave1BPart2Tests: XCTestCase {
    private var folders: [URL] = []
    private var suiteNames: [String] = []

    override func tearDown() async throws {
        for suite in suiteNames {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        suiteNames = []
        for folder in folders {
            try? FileManager.default.removeItem(at: folder)
        }
        folders = []
    }

    // MARK: - #6 Join failure translation & weak-network retry

    func testJoinFailureMessageTranslatesNetworkSignedOutBusyAndExpiredLinkErrors() {
        let offline = SharingController.joinFailureMessage(for: URLError(.notConnectedToInternet))
        let ckOffline = SharingController.joinFailureMessage(for: NSError(domain: CKError.errorDomain, code: CKError.networkUnavailable.rawValue))
        XCTAssertEqual(offline, ckOffline)
        XCTAssertFalse(offline.contains("NSURLErrorDomain"))
        XCTAssertFalse(offline.contains("CKErrorDomain"))

        let signedOut = SharingController.joinFailureMessage(for: NSError(domain: CKError.errorDomain, code: CKError.notAuthenticated.rawValue))
        let busy = SharingController.joinFailureMessage(for: NSError(domain: CKError.errorDomain, code: CKError.serviceUnavailable.rawValue))
        let expired = SharingController.joinFailureMessage(for: NSError(domain: CKError.errorDomain, code: CKError.unknownItem.rawValue))
        let permission = SharingController.joinFailureMessage(for: NSError(domain: CKError.errorDomain, code: CKError.permissionFailure.rawValue))
        let generic = SharingController.joinFailureMessage(for: NSError(domain: "SyntheticDomain", code: 999, userInfo: [NSLocalizedDescriptionKey: "Raw internal error 999"]))

        XCTAssertEqual(expired, permission)
        XCTAssertEqual(Set([offline, signedOut, busy, expired, generic]).count, 5, "Each join failure category should map to its own clear message")
        XCTAssertFalse(generic.contains("Raw internal error 999"), "Raw system error text must not leak to the banner")
    }

    func testPhoneStatusRetryJoiningRecoversAfterWeakNetworkFailure() async throws {
        let defaults = try makeDefaults()
        let library = PhoneLibrary(folder: temporaryFolder("join-retry"))
        var attempts = 0
        let session = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .signedIn("account-a") },
            acceptShare: { _, _ in
                attempts += 1
                if attempts == 1 {
                    return .failed(SharingController.joinFailureMessage(for: URLError(.timedOut)))
                }
                return .accepted
            }
        )
        let connected = await waitUntil { session.status.connection == .connected && !session.isAsking }
        XCTAssertTrue(connected)

        session.acceptInvitation(.synthetic("invite-weak-net"))
        await session.waitForInvitation()

        XCTAssertTrue(session.status.isJoinFailed)
        XCTAssertEqual(session.status.joinFailure, SharingController.joinFailureMessage(for: URLError(.timedOut)))

        await session.status.retryJoining()

        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(session.status.isJoinFailed)
        XCTAssertNil(session.status.joinFailure)
        if case .awaitingFirstChapters = session.status.invitationState {
            // Expected post-retry state while waiting for first chapters to arrive.
        } else {
            XCTFail("Expected awaitingFirstChapters after retry succeeded, got \(session.status.invitationState)")
        }
    }

    func testJoinFailureCanBeDismissedAndNeverOverlapsActiveJoiningTransition() {
        let sharing = SharingController()
        let network = NetworkWatch()
        let status = PhoneStatus(sharing: sharing, network: network)
        let expiredMessage = SharingController.joinFailureMessage(
            for: NSError(domain: CKError.errorDomain, code: CKError.unknownItem.rawValue)
        )

        // Failed invitation can be dismissed so expired links do not pin the banner.
        status.invitationState = .failed(expiredMessage)
        XCTAssertTrue(status.isJoinFailed)
        XCTAssertEqual(status.joinFailure, expiredMessage)

        status.dismissJoinFailure()
        XCTAssertFalse(status.isJoinFailed)
        XCTAssertNil(status.joinFailure)
        XCTAssertEqual(status.invitationState, .idle)

        // A new failure re-surfaces the banner after dismissal.
        status.invitationState = .failed(expiredMessage)
        XCTAssertTrue(status.isJoinFailed)

        // Transitioning into .pending / .inProgress / .awaitingFirstChapters hides
        // the failure state immediately even if SharingController still holds a
        // stale failure, preventing JoinFailedBanner and JoiningBanner overlap.
        for activeState in [
            PhoneStatus.InvitationState.pending,
            .inProgress,
            .awaitingFirstChapters(syncBefore: nil)
        ] {
            status.invitationState = activeState
            XCTAssertFalse(status.isJoinFailed, "Active joining state \(activeState) must hide JoinFailedBanner")
            XCTAssertNil(status.joinFailure)
        }
    }

    // MARK: - #27 Determinate incoming sync count pass-through & indeterminate first-sync progress

    func testOwnZoneEmptyLibraryStillExposesInitialSyncProgressAlongsideNoSharedState() {
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true),
            ownZoneActive: true,
            connection: .connected,
            initialSyncInProgress: true
        )
        XCTAssertEqual(status.shelf(hasChapters: false), .noSharedChapters)
        XCTAssertTrue(status.isInitialSyncInProgress)
        XCTAssertTrue(StatusNoticePresentation.inlineNotices(for: status.facts).isEmpty)
        XCTAssertNil(StatusNoticePresentation.syncingRemaining(in: StatusNoticePresentation.inlineNotices(for: status.facts)))
    }

    func testSyncingNoticeBarStopsLeadingSymbolRotationUnderReduceMotionAndSwitchesToDeterminateCount() {
        XCTAssertTrue(SyncingNoticeBar.rotatesLeadingSymbol(reduceMotion: false))
        XCTAssertFalse(SyncingNoticeBar.rotatesLeadingSymbol(reduceMotion: true))

        // Without a remaining count, indeterminate first-sync mode is active.
        let indeterminateFacts = PhoneStatus.facts(
            connection: .connected,
            accountHint: .signedIn,
            phase: .shared(isOwner: false),
            joining: nil,
            sync: CloudSyncEngine.Status(lastSync: nil, isSyncing: true),
            isOnline: true,
            incoming: nil
        )
        let indeterminateNotices = StatusNoticePresentation.inlineNotices(for: indeterminateFacts)
        XCTAssertNil(StatusNoticePresentation.syncingRemaining(in: indeterminateNotices))
        XCTAssertTrue(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: false),
                sync: CloudSyncEngine.Status(lastSync: nil, isSyncing: true),
                isOnline: true
            )
        )

        // Once a positive remaining count arrives, determinate C7 syncing notice takes over.
        let determinateFacts = PhoneStatus.facts(
            connection: .connected,
            accountHint: .signedIn,
            phase: .shared(isOwner: false),
            joining: nil,
            sync: CloudSyncEngine.Status(lastSync: nil, isSyncing: true),
            isOnline: true,
            incoming: 24
        )
        let determinateNotices = StatusNoticePresentation.inlineNotices(for: determinateFacts)
        XCTAssertEqual(StatusNoticePresentation.syncingRemaining(in: determinateNotices), 24)
    }

    func testInitialSyncProgressShowsOnlyForFirstSyncPostJoinOrCatchUpWhileOnline() {
        let initialShared = CloudSyncEngine.Status(lastSync: nil, isSyncing: true)
        XCTAssertTrue(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: false),
                sync: initialShared,
                isOnline: true
            ),
            "First shared sync (lastSync == nil) should show initial sync progress"
        )

        let incrementalShared = CloudSyncEngine.Status(lastSync: Date(timeIntervalSinceReferenceDate: 1_000), isSyncing: true)
        XCTAssertFalse(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: false),
                sync: incrementalShared,
                isOnline: true
            ),
            "Routine incremental sync must stay quiet"
        )

        let postJoinBefore = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: false),
                sync: CloudSyncEngine.Status(lastSync: postJoinBefore, isSyncing: true),
                isOnline: true,
                invitationState: .awaitingFirstChapters(syncBefore: postJoinBefore)
            ),
            "Post-join sync waiting for first chapters should show progress"
        )

        let catchingUp = CloudSyncEngine.Status(lastSync: Date(timeIntervalSinceReferenceDate: 1_000), isSyncing: true, catchingUp: true)
        XCTAssertTrue(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: true),
                sync: catchingUp,
                isOnline: true
            )
        )

        let ownInitial = CloudSyncEngine.Status(lastSync: nil, isSyncing: true)
        XCTAssertTrue(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .notShared,
                sync: CloudSyncEngine.Status(),
                ownSync: ownInitial,
                ownZoneActive: true,
                isOnline: true
            ),
            "First own-zone sync should show initial sync progress"
        )

        // Quiet when offline, needsUpdate, signedOut, or disconnected.
        XCTAssertFalse(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: false),
                sync: initialShared,
                isOnline: false
            )
        )
        XCTAssertFalse(
            PhoneStatus.isInitialSyncInProgress(
                connection: .connected,
                phase: .shared(isOwner: false),
                sync: CloudSyncEngine.Status(lastSync: nil, isSyncing: true, needsUpdate: true),
                isOnline: true
            )
        )
        XCTAssertFalse(
            PhoneStatus.isInitialSyncInProgress(
                connection: .otherAccount,
                phase: .shared(isOwner: false),
                sync: initialShared,
                isOnline: true
            )
        )
    }

    func testPhoneStatusFactsPassesPositiveIncomingCountAndDropsZero() {
        let withIncoming = PhoneStatus.facts(
            connection: .connected,
            accountHint: .signedIn,
            phase: .shared(isOwner: false),
            joining: nil,
            sync: CloudSyncEngine.Status(isSyncing: true),
            isOnline: true,
            incoming: 24
        )
        XCTAssertEqual(withIncoming.incoming, 24)
        XCTAssertEqual(PhoneStatusRule.notices(withIncoming), [.syncing(remaining: 24)])

        let withZero = PhoneStatus.facts(
            connection: .connected,
            accountHint: .signedIn,
            phase: .shared(isOwner: false),
            joining: nil,
            sync: CloudSyncEngine.Status(isSyncing: true),
            isOnline: true,
            incoming: 0
        )
        XCTAssertNil(withZero.incoming)
    }

    // MARK: - #39 Store failure diagnostics & retry recovery

    func testPhoneAppCapturesSanitizedOpenErrorAndRecoversOnRetry() async throws {
        var attempts = 0
        let app = PhoneApp(launch: PhoneLaunch(library: .inMemory, scenario: .threeChapters, link: nil, isUnitTestHost: true)) { launch in
            attempts += 1
            if attempts == 1 {
                throw NSError(domain: "MomentsStoreTest", code: 17)
            }
            return try PhoneSession.openInMemory(scenario: launch.scenario, startsStore: false)
        }

        await app.start()
        if case .failed = app.state {
            // Expected on first failure.
        } else {
            XCTFail("Expected .failed after first store open error")
        }
        XCTAssertEqual(app.lastOpenErrorCode, "MomentsStoreTest/17")

        await app.reopenIfFailed()
        if case .open = app.state {
            // Expected recovery on retry.
        } else {
            XCTFail("Expected .open after reopenIfFailed() succeeded")
        }
        XCTAssertNil(app.lastOpenErrorCode)
    }

    // MARK: - #46 Foreign Apple Account banner state

    func testPhoneStatusReportsOtherAccountWhenConnectionFreezes() {
        let status = PhoneStatus(
            fixed: SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true),
            connection: .otherAccount
        )
        XCTAssertTrue(status.isOtherAccount)

        status.connection = .connected
        XCTAssertFalse(status.isOtherAccount)
    }

    // MARK: - Helpers

    private func makeDefaults() throws -> UserDefaults {
        let name = "PhoneLaunchWave1BPart2Tests-\(UUID().uuidString)"
        suiteNames.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func temporaryFolder(_ label: String) -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PhoneLaunchWave1BPart2Tests-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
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
