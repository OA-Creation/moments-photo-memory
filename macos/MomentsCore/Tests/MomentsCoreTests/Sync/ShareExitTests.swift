import XCTest
@testable import MomentsCore

/// Leaving a share, or ending one's own: iCloud first, then this device
/// (whole-app review item 9). Offline, nothing changes and syncing goes on;
/// changes the person asked to send first are never dropped.
final class ShareExitTests: XCTestCase {
    /// A device that writes down each step it is asked to take.
    @MainActor
    private final class Device {
        var steps: [String] = []
        var unsentAfterSending = 0
        var reach = ShareExit.Reach.online
        var answer = ShareExit.Answer.done

        func run(sendingFirst: Bool) async -> ShareExit.Outcome {
            await ShareExit.run(sendingFirst: sendingFirst, ShareExit.Steps(
                sendQueued: { () async -> Int in
                    self.steps.append("send")
                    return self.unsentAfterSending
                },
                reach: { () async -> ShareExit.Reach in
                    self.steps.append("check")
                    return self.reach
                },
                stopSyncing: { () async -> Void in self.steps.append("stop") },
                askServer: { () async -> ShareExit.Answer in
                    self.steps.append("ask")
                    return self.answer
                },
                resumeSyncing: { () async -> Void in self.steps.append("resume") },
                forget: { () async -> Void in self.steps.append("forget") }
            ))
        }
    }

    @MainActor
    func testTheDeviceForgetsOnlyAfterICloudHasDoneIt() async {
        let device = Device()
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: false)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(device.steps, ["stop", "ask", "forget"], "syncing stops before iCloud is asked, and is forgotten only after")
    }

    @MainActor
    func testOfflineNothingIsForgottenAndSyncingGoesOn() async {
        let device = Device()
        device.answer = .offline
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: false)
        XCTAssertEqual(outcome, .stayed(.offline))
        XCTAssertEqual(device.steps, ["stop", "ask", "resume"])
    }

    @MainActor
    func testARefusalKeepsTheShareAndSyncingGoesOn() async {
        let device = Device()
        device.answer = .refused
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: false)
        XCTAssertEqual(outcome, .stayed(.refused))
        XCTAssertEqual(device.steps, ["stop", "ask", "resume"])
    }

    @MainActor
    func testSendingFirstLeavesOnceEverythingWent() async {
        let device = Device()
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: true)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(device.steps, ["send", "stop", "ask", "forget"])
    }

    @MainActor
    func testChangesThatCouldNotBeSentOfflineKeepThePersonInTheShare() async {
        let device = Device()
        device.unsentAfterSending = 3
        device.reach = .offline
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: true)
        XCTAssertEqual(outcome, .stayed(.offline), "offline, the person is told they need a connection")
        XCTAssertEqual(device.steps, ["send", "check"], "syncing never stops and iCloud is never asked to leave")
    }

    @MainActor
    func testChangesThatCouldNotBeSentOnlineAreCounted() async {
        let device = Device()
        device.unsentAfterSending = 2
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: true)
        XCTAssertEqual(outcome, .stayed(.unsent(2)), "iCloud full or busy: the changes are still waiting")
        XCTAssertEqual(device.steps, ["send", "check"])
    }

    @MainActor
    func testWhenICloudRefusesTheCheckThatIsWhatThePersonIsTold() async {
        let device = Device()
        device.unsentAfterSending = 1
        device.reach = .refused
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: true)
        XCTAssertEqual(outcome, .stayed(.refused), "signed out or no permission: not \"changes not sent\"")
        XCTAssertEqual(device.steps, ["send", "check"])
    }

    @MainActor
    func testSendingFirstThenOfflineAtTheLastStepStillForgetsNothing() async {
        let device = Device()
        device.answer = .offline
        let outcome: ShareExit.Outcome = await device.run(sendingFirst: true)
        XCTAssertEqual(outcome, .stayed(.offline))
        XCTAssertEqual(device.steps, ["send", "stop", "ask", "resume"])
    }
}
