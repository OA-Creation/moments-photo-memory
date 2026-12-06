import Foundation
import MomentsCore
import UIKit
import XCTest
@testable import MomentsPhone

/// The iPhone in the background: the session opens as the launch begins
/// (also one the system makes for a push or a refresh), the refresh is
/// listed for the system, and a refresh waits for one sync pass and no
/// longer. A stand-in status plays the sync; nothing reaches iCloud.
@MainActor
final class PhoneBackgroundTests: XCTestCase {
    private var folders: [URL] = []
    private var suiteName: String = ""
    private var defaults: UserDefaults = .standard

    override func setUp() async throws {
        suiteName = "PhoneBackgroundTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    func testTheRefreshAndThePushesAreListedForTheSystem() throws {
        let permitted: [String] = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        XCTAssertEqual(permitted, [PhoneBackground.refreshIdentifier], "an identifier the code books has to be listed, or the system refuses it")
        let modes: [String] = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        XCTAssertEqual(Set(modes), ["fetch", "remote-notification"])
    }

    func testTheDelegateOpensTheSessionAsTheLaunchBegins() async {
        let delegate: PhoneAppDelegate = PhoneAppDelegate()
        XCTAssertNil(delegate.app.session)
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
        if delegate.opensSelfCheck {
            // A self-check the Mac left on this simulator keeps the library shut.
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(delegate.app.session)
        } else {
            let opened: Bool = await waitUntil { delegate.app.session != nil }
            XCTAssertTrue(opened, "no page has to appear for the session to open")
        }
    }

    func testEveryCallerWaitsForTheSameOpening() async {
        let app: PhoneApp = PhoneApp(launch: PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: true))
        async let first: Void = app.start()
        async let second: Void = app.start()
        _ = await (first, second)
        let session: PhoneSession? = app.session
        XCTAssertNotNil(session, "the second caller returned only once the session was open")
        await app.start()
        XCTAssertTrue(app.session === session, "one session per launch")
    }

    func testAPassIsWaitedForUntilItEnds() async {
        let sync: FakeSync = FakeSync()
        let ended: Bool = await PhoneSession.waitForPass(within: .seconds(5), poll: .milliseconds(10), start: { sync.start() }, status: { sync.status() })
        XCTAssertTrue(ended)
        XCTAssertEqual(sync.starts, 1)
        XCTAssertGreaterThanOrEqual(sync.reads, 4, "it waited through the pass")
    }

    func testAPassAlreadyRunningEndsBeforeTheOneAskedFor() async {
        var reads: Int = 0
        var current: CloudSyncEngine.Status = CloudSyncEngine.Status(isSyncing: true)
        let ended: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: {},
            status: { () -> CloudSyncEngine.Status in
                reads += 1
                switch reads {
                case 2:
                    // The earlier pass ends.
                    current.isSyncing = false
                    current.lastSync = Date(timeIntervalSinceReferenceDate: 1)
                case 3:
                    current.isSyncing = true
                case 5:
                    current.isSyncing = false
                    current.lastSync = Date(timeIntervalSinceReferenceDate: 2)
                default:
                    break
                }
                return current
            }
        )
        XCTAssertTrue(ended)
        XCTAssertEqual(reads, 5, "it waited for the pass it asked for, not the one already running")
    }

    func testTheSyncTimeMovingMidPassIsNotAnEnd() async {
        var reads: Int = 0
        var current: CloudSyncEngine.Status = CloudSyncEngine.Status()
        let ended: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: {},
            status: { () -> CloudSyncEngine.Status in
                reads += 1
                switch reads {
                case 2:
                    current.isSyncing = true
                case 3:
                    // The fetch is in; the send is still to come.
                    current.lastSync = Date(timeIntervalSinceReferenceDate: 1)
                case 5:
                    current.isSyncing = false
                    current.lastSync = Date(timeIntervalSinceReferenceDate: 2)
                default:
                    break
                }
                return current
            }
        )
        XCTAssertTrue(ended)
        XCTAssertEqual(reads, 5, "it waited for the send as well")
    }

    func testACancelledWaitStopsAtOnce() async {
        let waiting: Task<Bool, Never> = Task { @MainActor () -> Bool in
            await PhoneSession.waitForPass(
                within: .seconds(30),
                poll: .milliseconds(50),
                start: {},
                status: { CloudSyncEngine.Status(isSyncing: true) }
            )
        }
        try? await Task.sleep(for: .milliseconds(120))
        let clock = ContinuousClock()
        let cancelled: ContinuousClock.Instant = clock.now
        waiting.cancel()
        let ended: Bool = await waiting.value
        XCTAssertFalse(ended)
        XCTAssertLessThan(clock.now - cancelled, .seconds(2), "the system's time is up: it stops instead of polling on")
    }

    func testAPassStoppedByAnErrorEndsTheWait() async {
        var status: CloudSyncEngine.Status = CloudSyncEngine.Status()
        let ended: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: { status.lastErrorCode = "CKError/3" },
            status: { status }
        )
        XCTAssertTrue(ended)
    }

    func testAPassThatNeverEndsIsLeftInTime() async {
        let clock = ContinuousClock()
        let began: ContinuousClock.Instant = clock.now
        let ended: Bool = await PhoneSession.waitForPass(
            within: .milliseconds(300),
            poll: .milliseconds(20),
            start: {},
            status: { CloudSyncEngine.Status(isSyncing: true) }
        )
        XCTAssertFalse(ended)
        XCTAssertLessThan(clock.now - began, .seconds(3))
    }

    func testARefreshWithNothingSharedEndsAtOnce() async throws {
        let demo: PhoneSession = try PhoneSession.openInMemory(scenario: .threeChapters, startsStore: false)
        let demoSynced: Bool = await demo.syncOnce(within: .seconds(5))
        XCTAssertFalse(demoSynced, "a demo state never syncs")

        let library: PhoneLibrary = PhoneLibrary(folder: temporaryFolder())
        let own: PhoneSession = try await PhoneSession.openOwn(library: library, defaults: defaults, lookUp: { .noICloudInThisBuild })
        let clock = ContinuousClock()
        let began: ContinuousClock.Instant = clock.now
        let ownSynced: Bool = await own.syncOnce(within: .seconds(20))
        XCTAssertFalse(ownSynced)
        XCTAssertLessThan(clock.now - began, .seconds(5), "it does not sit out the refresh's time when nothing can sync")
    }

    // MARK: Helpers

    /// A pass that shows as running for a few reads, then as done.
    @MainActor
    private final class FakeSync {
        private(set) var starts: Int = 0
        private(set) var reads: Int = 0
        private var current: CloudSyncEngine.Status = CloudSyncEngine.Status()

        func start() {
            starts += 1
        }

        func status() -> CloudSyncEngine.Status {
            reads += 1
            if starts > 0, reads == 2 { current.isSyncing = true }
            if reads == 4 {
                current.isSyncing = false
                current.lastSync = Date()
            }
            return current
        }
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
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "PhoneBackgroundTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        folders.append(folder)
        return folder
    }
}
