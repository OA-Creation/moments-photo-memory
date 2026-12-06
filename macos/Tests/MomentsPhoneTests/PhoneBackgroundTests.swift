import Foundation
import MomentsCore
import UIKit
import XCTest
@testable import MomentsPhone

/// The iPhone in the background: the session opens as the launch begins
/// (also one the system makes for a push or a refresh), the refresh is
/// listed for the system, and a refresh waits for one sync pass and no
/// longer. Stand-in pass counters play the sync; nothing reaches iCloud.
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
        let sync: FakePasses = FakePasses([(0, 0), (1, 0), (1, 0), (1, 1)])
        let ended: Bool = await PhoneSession.waitForPass(within: .seconds(5), poll: .milliseconds(10), start: { sync.ask() }, passes: { sync.look() })
        XCTAssertTrue(ended)
        XCTAssertEqual(sync.asks, 1)
        XCTAssertEqual(sync.looks, 4, "it waited until the pass ended")
    }

    func testAPassAlreadyRunningEndsBeforeTheOneAskedFor() async {
        // Pass 1 is running when the wait begins; the one asked for is
        // pass 2, chained right after it with no idle moment between.
        let sync: FakePasses = FakePasses([(1, 0), (2, 0), (2, 1), (2, 1), (2, 2)])
        let ended: Bool = await PhoneSession.waitForPass(within: .seconds(5), poll: .milliseconds(10), start: { sync.ask() }, passes: { sync.look() })
        XCTAssertTrue(ended)
        XCTAssertEqual(sync.looks, 5, "the end of pass 1 is not the end of the pass asked for")
    }

    func testNothingToSyncWithEndsAtOnce() async {
        var looked: Int = 0
        let ended: Bool = await PhoneSession.waitForPass(
            within: .seconds(5),
            poll: .milliseconds(10),
            start: { false },
            passes: { () -> (started: Int, ended: Int) in
                looked += 1
                return (started: 0, ended: 0)
            }
        )
        XCTAssertFalse(ended)
        XCTAssertEqual(looked, 1)
    }

    func testACancelledWaitStopsAtOnce() async {
        let waiting: Task<Bool, Never> = Task { @MainActor () -> Bool in
            await PhoneSession.waitForPass(
                within: .seconds(30),
                poll: .milliseconds(50),
                start: { true },
                passes: { (started: 0, ended: 0) }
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

    func testAPassThatNeverEndsIsLeftInTime() async {
        let clock = ContinuousClock()
        let began: ContinuousClock.Instant = clock.now
        let ended: Bool = await PhoneSession.waitForPass(
            within: .milliseconds(300),
            poll: .milliseconds(20),
            start: { true },
            passes: { (started: 1, ended: 0) }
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

    /// Sharing's pass counters, read in a set order: each look gives the
    /// next pair, and the last pair stays.
    @MainActor
    private final class FakePasses {
        private let script: [(started: Int, ended: Int)]
        private(set) var asks: Int = 0
        private(set) var looks: Int = 0

        init(_ script: [(started: Int, ended: Int)]) {
            self.script = script
        }

        func ask() -> Bool {
            asks += 1
            return true
        }

        func look() -> (started: Int, ended: Int) {
            let pair: (started: Int, ended: Int) = script[min(looks, script.count - 1)]
            looks += 1
            return pair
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
