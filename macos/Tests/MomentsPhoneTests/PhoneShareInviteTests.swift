import CloudKit
import Foundation
import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Accepting a CloudKit share invitation on the iPhone (cold launch and while
/// running), gating acceptance on the confirmed iCloud account, transitioning
/// the Chapters page smoothly from joining to shared chapters (and retrying on
/// failure), plus the foreground direct read and background refresh edge cases.
/// Uses temporary folders, synthetic invitations and stand-in hooks; nothing
/// reaches iCloud.
@MainActor
final class PhoneShareInviteTests: XCTestCase {
    private var folders: [URL] = []
    private var suiteName: String = ""
    private var defaults: UserDefaults = .standard

    override func setUp() async throws {
        suiteName = "PhoneShareInviteTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(temporaryDefaults(suiteName))
    }

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    // MARK: Info.plist and SceneDelegate wiring

    func testInfoPlistSupportsCloudKitSharingAndSceneDelegateWiring() throws {
        XCTAssertEqual(
            Bundle.main.object(forInfoDictionaryKey: "CKSharingSupported") as? Bool,
            true,
            "MomentsPhone-Info.plist must enable CKSharingSupported so iOS delivers share invitations"
        )
        XCTAssertNotNil(
            Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest"),
            "The iPhone app must carry a scene manifest so UIKit connects a scene delegate"
        )
        XCTAssertTrue(
            PhoneAppDelegate.instancesRespond(to: #selector(UIApplicationDelegate.application(_:configurationForConnecting:options:))),
            "PhoneAppDelegate must supply the scene configuration carrying PhoneSceneDelegate"
        )
        XCTAssertTrue(
            PhoneSceneDelegate.instancesRespond(to: #selector(UISceneDelegate.scene(_:willConnectTo:options:))),
            "PhoneSceneDelegate must handle cold-launch connectionOptions.cloudKitShareMetadata"
        )
        XCTAssertTrue(
            PhoneSceneDelegate.instancesRespond(to: #selector(UIWindowSceneDelegate.windowScene(_:userDidAcceptCloudKitShareWith:))),
            "PhoneSceneDelegate must handle warm-launch CloudKit share invitations"
        )
        XCTAssertGreaterThan(
            PhoneSceneDelegate.connectedScenesCount,
            0,
            "Launching the iPhone app must connect PhoneSceneDelegate through SwiftUI's scene lifecycle"
        )
    }

    // MARK: Cold launch and warm launch invitation delivery

    func testColdLaunchInvitationWaitsForSessionAndAccountThenTransitionsToChapters() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        let accountGate = AsyncGate<PhoneAccount.Check>()
        let acceptGate = AsyncGate<PhoneSession.AcceptOutcome>()
        var acceptedIDs: [String] = []

        let app = PhoneApp(
            launch: PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false),
            replyLibrary: library,
            openSession: { (_: PhoneLaunch) async throws -> PhoneSession in
                try await PhoneSession.openOwn(
                    library: library,
                    defaults: self.defaults,
                    lookUp: { await accountGate.wait() },
                    acceptShare: { (invitation: ShareInvitation, _: SharingController) async -> PhoneSession.AcceptOutcome in
                        if case .synthetic(let id) = invitation { acceptedIDs.append(id) }
                        return await acceptGate.wait()
                    }
                )
            }
        )
        let sceneDelegate = PhoneSceneDelegate { (invitation: ShareInvitation) in
            app.acceptInvitation(invitation)
        }

        // Cold launch: invitation arrives from scene(_:willConnectTo:options:)
        // before PhoneApp.start() has opened the session.
        XCTAssertNil(app.session)
        sceneDelegate.receive(.synthetic("cold-invite-1"))
        XCTAssertEqual(app.router.tab, .chapters)
        XCTAssertEqual(app.router.chaptersPath, [])
        XCTAssertFalse(app.router.isShowingSettings)

        // Start opening the session; account lookup is still waiting so the
        // library opens first and holds the invitation in `.pending`.
        let startTask = Task { @MainActor in await app.start() }
        let opened: Bool = await waitUntil { app.session != nil }
        XCTAssertTrue(opened)
        let session: PhoneSession = try XCTUnwrap(app.session)
        XCTAssertEqual(session.status.invitationState, .pending)
        XCTAssertEqual(session.status.facts.sharing, .joining)
        XCTAssertEqual(session.status.shelf(hasChapters: false), .joining)
        XCTAssertEqual(acceptedIDs, [], "must not accept before iCloud confirms the account")

        // iCloud confirms the account -> sharing connects -> accept starts.
        accountGate.resolve(.signedIn("account-a"))
        await startTask.value
        let startedAccept: Bool = await waitUntil { session.status.invitationState == .inProgress }
        XCTAssertTrue(startedAccept)
        XCTAssertEqual(acceptedIDs, ["cold-invite-1"])
        XCTAssertFalse(session.status.isJoinFailed)

        // Accept succeeds -> stays awaiting first chapters until chapters load.
        acceptGate.resolve(.accepted)
        await session.waitForInvitation()
        guard case .awaitingFirstChapters = session.status.invitationState else {
            return XCTFail("expected awaitingFirstChapters after accept, got \(session.status.invitationState)")
        }

        // A shared chapter arrives in the store and rebuilds the shelf.
        let trip = Trip(id: "shared-trip-1", name: "Lisbon")
        session.container.mainContext.insert(trip)
        session.container.mainContext.insert(MediaItem(captureDate: Date(timeIntervalSinceReferenceDate: 1000), trip: trip))
        try session.container.mainContext.save()
        let shelfUpdated: Bool = await waitUntil { session.shelf.mayHoldChapters }
        XCTAssertTrue(shelfUpdated)
        await session.shelf.refresh()
        session.noteChaptersLoaded()
        XCTAssertEqual(session.status.invitationState, .idle)
    }

    func testWarmLaunchInvitationSwitchesToChaptersAndAcceptsImmediately() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        var acceptedIDs: [String] = []
        let app = PhoneApp(
            launch: PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false),
            replyLibrary: library,
            openSession: { (_: PhoneLaunch) async throws -> PhoneSession in
                try await PhoneSession.openOwn(
                    library: library,
                    defaults: self.defaults,
                    lookUp: { .signedIn("account-a") },
                    acceptShare: { (invitation: ShareInvitation, _: SharingController) async -> PhoneSession.AcceptOutcome in
                        if case .synthetic(let id) = invitation { acceptedIDs.append(id) }
                        return .accepted
                    }
                )
            }
        )
        await app.start()
        let session: PhoneSession = try XCTUnwrap(app.session)
        let connected: Bool = await waitUntil { session.status.connection == .connected }
        XCTAssertTrue(connected)

        // User was on Recent with Settings open when tapping the share link.
        app.router.tab = .recent
        app.router.isShowingSettings = true
        let sceneDelegate = PhoneSceneDelegate { (invitation: ShareInvitation) in
            app.acceptInvitation(invitation)
        }
        sceneDelegate.receive(.synthetic("warm-invite-1"))
        await session.waitForInvitation()

        XCTAssertEqual(app.router.tab, .chapters)
        XCTAssertFalse(app.router.isShowingSettings)
        XCTAssertEqual(acceptedIDs, ["warm-invite-1"])
        guard case .awaitingFirstChapters = session.status.invitationState else {
            return XCTFail("expected awaitingFirstChapters, got \(session.status.invitationState)")
        }
    }

    func testInvitationReopensAFailedLaunchAndAcceptsOnceOpen() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        var attempts: Int = 0
        var acceptedIDs: [String] = []
        enum SyntheticOpenError: Error { case locked }

        let app = PhoneApp(
            launch: PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false),
            replyLibrary: library,
            openSession: { (_: PhoneLaunch) async throws -> PhoneSession in
                attempts += 1
                if attempts == 1 { throw SyntheticOpenError.locked }
                return try await PhoneSession.openOwn(
                    library: library,
                    defaults: self.defaults,
                    lookUp: { .signedIn("account-a") },
                    acceptShare: { (invitation: ShareInvitation, _: SharingController) async -> PhoneSession.AcceptOutcome in
                        if case .synthetic(let id) = invitation { acceptedIDs.append(id) }
                        return .accepted
                    }
                )
            }
        )
        await app.start()
        XCTAssertNil(app.session)

        app.acceptInvitation(.synthetic("after-unlock-invite"))
        let accepted: Bool = await waitUntil { acceptedIDs == ["after-unlock-invite"] }
        XCTAssertTrue(accepted)
        XCTAssertEqual(attempts, 2)
    }

    // MARK: Account gating

    func testSignedOutHoldsInvitationUntilAccountSignsIn() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        let answers = AnswerQueue([.signedOut, .signedIn("account-a")])
        var acceptedIDs: [String] = []

        let session: PhoneSession = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { answers.next() },
            acceptShare: { (invitation: ShareInvitation, _: SharingController) async -> PhoneSession.AcceptOutcome in
                if case .synthetic(let id) = invitation { acceptedIDs.append(id) }
                return .accepted
            }
        )
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)
        XCTAssertEqual(session.status.entry, .signInToICloud)

        // Tapping an invite while signed out triggers an account check, which
        // now returns signedIn (simulating signing in via Settings and coming back).
        session.acceptInvitation(.synthetic("after-signin-invite"))
        let accepted: Bool = await waitUntil { acceptedIDs == ["after-signin-invite"] }
        XCTAssertTrue(accepted)
        XCTAssertEqual(session.status.entry, .app)
    }

    func testOtherAccountNeverAcceptsInvitationIntoWrongLibrary() async throws {
        let library: PhoneLibrary = try libraryWithATrip(owner: "account-a")
        defaults.set("account-a", forKey: PhoneAccount.lastSeenKey)
        var acceptedCount: Int = 0

        let session: PhoneSession = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .unknown },
            acceptShare: { (_: ShareInvitation, _: SharingController) async -> PhoneSession.AcceptOutcome in
                acceptedCount += 1
                return .accepted
            }
        )
        let settled: Bool = await waitUntil { !session.isAsking }
        XCTAssertTrue(settled)

        session.settle(.signedIn("account-b"))
        XCTAssertEqual(session.status.connection, .otherAccount)

        session.acceptInvitation(.synthetic("wrong-account-invite"))
        await session.waitForInvitation()
        XCTAssertEqual(acceptedCount, 0, "must never accept into another account's library")
        XCTAssertEqual(session.status.invitationState, .idle)
        XCTAssertEqual(session.status.facts.sharing, .none)
    }

    func testUnsignedBuildClearsInvitationCleanlyWithoutTouchingCloudKit() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        let session: PhoneSession = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .noICloudInThisBuild }
        )
        let connected: Bool = await waitUntil { session.status.connection == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(session.sharing?.phase, .unavailable)

        session.acceptInvitation(.synthetic("unsigned-invite"))
        await session.waitForInvitation()
        XCTAssertEqual(session.status.invitationState, .idle)
        XCTAssertFalse(session.status.isJoinFailed)
    }

    // MARK: Failure and retry flow

    func testFailedInvitationReportsJoinFailedAndRetrySucceeds() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        var attemptCount: Int = 0
        var retriedIDs: [String] = []

        let session: PhoneSession = try await PhoneSession.openOwn(
            library: library,
            defaults: defaults,
            lookUp: { .signedIn("account-a") },
            acceptShare: { (invitation: ShareInvitation, _: SharingController) async -> PhoneSession.AcceptOutcome in
                attemptCount += 1
                if case .synthetic(let id) = invitation { retriedIDs.append(id) }
                if attemptCount == 1 {
                    return .failed("Unable to reach iCloud")
                }
                return .accepted
            }
        )
        let connected: Bool = await waitUntil { session.status.connection == .connected }
        XCTAssertTrue(connected)

        session.acceptInvitation(.synthetic("retry-invite-1"))
        await session.waitForInvitation()
        XCTAssertEqual(session.status.invitationState, .failed("Unable to reach iCloud"))
        XCTAssertTrue(session.status.isJoinFailed)
        XCTAssertEqual(session.status.joinFailure, "Unable to reach iCloud")

        await session.retryJoining()
        XCTAssertEqual(retriedIDs, ["retry-invite-1", "retry-invite-1"])
        XCTAssertFalse(session.status.isJoinFailed)
        XCTAssertNil(session.status.joinFailure)
        guard case .awaitingFirstChapters = session.status.invitationState else {
            return XCTFail("expected awaitingFirstChapters after retry succeeded, got \(session.status.invitationState)")
        }
    }

    // MARK: PhoneStatus transitions for joining and failure

    func testPhoneStatusFactsTransitionSmoothlyFromJoiningToChaptersAndHandleFailure() {
        func facts(
            phase: SharingController.Phase,
            connection: PhoneStatus.Connection = .connected,
            hint: SyncStatusFacts.Account = .signedIn,
            joining: SharingController.Joining? = nil,
            invitationState: PhoneStatus.InvitationState = .idle,
            lastSync: Date? = nil,
            isOnline: Bool = true
        ) -> SyncStatusFacts {
            PhoneStatus.facts(
                connection: connection,
                accountHint: hint,
                phase: phase,
                joining: joining,
                sync: CloudSyncEngine.Status(lastSync: lastSync),
                isOnline: isOnline,
                invitationState: invitationState
            )
        }

        // Before invite: no shared chapters.
        let before = facts(phase: .notShared)
        XCTAssertEqual(before.sharing, .none)
        XCTAssertEqual(PhoneStatusRule.shelf(before, hasChapters: false), .noSharedChapters)

        // Pending invitation while account lookup is still running (signed-in hint).
        let pendingUnknown = facts(phase: .checking, connection: .unknown, invitationState: .pending)
        XCTAssertEqual(pendingUnknown.sharing, .joining)
        XCTAssertEqual(PhoneStatusRule.shelf(pendingUnknown, hasChapters: false), .joining)

        // Pending invitation while signed out still keeps WelcomePage on screen.
        let pendingSignedOut = facts(phase: .checking, connection: .unknown, hint: .signedOut, invitationState: .pending)
        XCTAssertEqual(PhoneStatusRule.entry(pendingSignedOut), .signInToICloud)

        // Pending invitation on another account's library never shows joining.
        let pendingOther = facts(phase: .checking, connection: .otherAccount, invitationState: .pending)
        XCTAssertEqual(pendingOther.sharing, .none)

        // Accepting in progress (even while refresh is still checking).
        let checkingInProgress = facts(phase: .checking, invitationState: .inProgress)
        XCTAssertEqual(checkingInProgress.sharing, .joining)
        let notSharedInProgress = facts(phase: .notShared, joining: .inProgress, invitationState: .inProgress)
        XCTAssertEqual(notSharedInProgress.sharing, .joining)

        // Accepted: phase is now participant, but first sync has not completed yet -> stays joining.
        let awaitingFirst = facts(phase: .shared(isOwner: false), invitationState: .awaitingFirstChapters(syncBefore: nil), lastSync: nil)
        XCTAssertEqual(awaitingFirst.sharing, .joining)
        XCTAssertEqual(PhoneStatusRule.shelf(awaitingFirst, hasChapters: false), .joining)

        // First sync completes -> transitions cleanly from joining to joined/chapters.
        let afterFirstSync = facts(phase: .shared(isOwner: false), invitationState: .awaitingFirstChapters(syncBefore: nil), lastSync: Date())
        XCTAssertEqual(afterFirstSync.sharing, .joined)
        XCTAssertEqual(PhoneStatusRule.shelf(afterFirstSync, hasChapters: true), .chapters)

        // Accepting failed -> leaves joining state instead of getting stuck.
        let failed = facts(phase: .notShared, joining: .failed("offline"), invitationState: .failed("offline"))
        XCTAssertEqual(failed.sharing, .none)
        XCTAssertEqual(PhoneStatusRule.shelf(failed, hasChapters: false), .noSharedChapters)
    }

    // MARK: Foreground refresh and background sync review items

    func testNoEngineReturnFromSyncNowDoesNotCountAsCompletedPass() async {
        // Pass 1 returned immediately with no engine (lastRan == false).
        let noEngine = ScriptedPasses([
            (started: 0, ended: 0, lastRan: false),
            (started: 1, ended: 1, lastRan: false),
        ])
        let clock = ContinuousClock()
        let began = clock.now
        let ranWhenNoEngine: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: { noEngine.ask() },
            passes: { noEngine.look() }
        )
        XCTAssertFalse(ranWhenNoEngine, "an immediate no-engine return from syncNow must not count as a completed pass")
        XCTAssertLessThan(clock.now - began, .seconds(2), "must return promptly instead of sitting out the timeout")

        // Pass 1 succeeded earlier, then engine stopped before pass 2 (our target).
        let stoppedMidway = ScriptedPasses([
            (started: 1, ended: 0, lastRan: true),
            (started: 2, ended: 1, lastRan: true),
            (started: 2, ended: 2, lastRan: false),
        ])
        let ranAfterStop: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: { stoppedMidway.ask() },
            passes: { stoppedMidway.look() }
        )
        XCTAssertFalse(ranAfterStop)

        // Pass 1 had no engine, pass 2 ran on an active engine -> succeeds.
        let recovered = ScriptedPasses([
            (started: 1, ended: 1, lastRan: false),
            (started: 2, ended: 1, lastRan: false),
            (started: 2, ended: 2, lastRan: true),
        ])
        let ranAfterRecovery: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: { recovered.ask() },
            passes: { recovered.look() }
        )
        XCTAssertTrue(ranAfterRecovery)
    }

    func testColdLaunchRefreshPerformsDirectReadAfterPassOnlyWhenReadsZoneAndPassRan() async {
        // readsZone == true and pass ran -> post-pass direct read runs once.
        let withZone = ScriptedPasses([
            (started: 0, ended: 0, lastRan: false),
            (started: 1, ended: 1, lastRan: true),
        ])
        var directReads = 0
        let ranWithZone: Bool = await PhoneSession.runSyncPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            readsZone: true,
            start: { withZone.ask() },
            passes: { withZone.look() },
            readZoneAfterPass: { directReads += 1 }
        )
        XCTAssertTrue(ranWithZone)
        XCTAssertEqual(directReads, 1)

        // readsZone == false -> no post-pass direct read.
        let withoutZone = ScriptedPasses([
            (started: 0, ended: 0, lastRan: false),
            (started: 1, ended: 1, lastRan: true),
        ])
        directReads = 0
        let ranWithoutZone: Bool = await PhoneSession.runSyncPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            readsZone: false,
            start: { withoutZone.ask() },
            passes: { withoutZone.look() },
            readZoneAfterPass: { directReads += 1 }
        )
        XCTAssertTrue(ranWithoutZone)
        XCTAssertEqual(directReads, 0)

        // Pass returned immediately with no engine -> returns false and skips post-pass read.
        let noEngine = ScriptedPasses([
            (started: 0, ended: 0, lastRan: false),
            (started: 1, ended: 1, lastRan: false),
        ])
        directReads = 0
        let ranNoEngine: Bool = await PhoneSession.runSyncPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            readsZone: true,
            start: { noEngine.ask() },
            passes: { noEngine.look() },
            readZoneAfterPass: { directReads += 1 }
        )
        XCTAssertFalse(ranNoEngine)
        XCTAssertEqual(directReads, 0)
    }

    func testCameToFrontReopensFailedLaunchAndUsesAppBecameActiveWithoutFullSyncPass() async throws {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        var attempts = 0
        enum SyntheticOpenError: Error { case locked }

        let app = PhoneApp(
            launch: PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false),
            replyLibrary: library,
            openSession: { (_: PhoneLaunch) async throws -> PhoneSession in
                attempts += 1
                if attempts == 1 { throw SyntheticOpenError.locked }
                return try await PhoneSession.openOwn(
                    library: library,
                    defaults: self.defaults,
                    lookUp: { .noICloudInThisBuild }
                )
            }
        )
        await app.start()
        XCTAssertNil(app.session)

        await app.cameToFront()
        let session: PhoneSession = try XCTUnwrap(app.session)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(session.sharing?.syncPassesStarted, 0, "cameToFront reads the zone via appBecameActive instead of scheduling a full pass")
    }

    // MARK: Helpers

    @MainActor
    private final class AsyncGate<Value: Sendable> {
        private var continuation: CheckedContinuation<Value, Never>?
        private var value: Value?

        func wait() async -> Value {
            if let value { return value }
            return await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
                self.continuation = continuation
            }
        }

        func resolve(_ value: Value) {
            self.value = value
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    @MainActor
    private final class AnswerQueue {
        private var queue: [PhoneAccount.Check]
        init(_ queue: [PhoneAccount.Check]) { self.queue = queue }
        func next() -> PhoneAccount.Check { queue.isEmpty ? .unknown : queue.removeFirst() }
    }

    @MainActor
    private final class ScriptedPasses {
        private let script: [(started: Int, ended: Int, lastRan: Bool)]
        private var index: Int = 0
        init(_ script: [(started: Int, ended: Int, lastRan: Bool)]) { self.script = script }
        func ask() -> Bool { true }
        func look() -> (started: Int, ended: Int, lastRan: Bool) {
            let item = script[min(index, script.count - 1)]
            index += 1
            return item
        }
    }

    private func libraryWithATrip(owner: String) throws -> PhoneLibrary {
        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        try library.prepare()
        try library.apply(.adopt(owner))
        do {
            let container: ModelContainer = try library.open(notices: defaults)
            container.mainContext.insert(Trip(id: "synthetic-trip", name: "Synthetic trip"))
            try container.mainContext.save()
        }
        return library
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline: Date = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func temporaryFolder() -> URL {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "PhoneShareInviteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }
}
