import MomentsCore
import XCTest

final class ThumbnailLoadSlotsTests: XCTestCase {
    /// The fault this type was made for: downloads that hang must not hold up
    /// a thumbnail that is ready on the device.
    func testLocalLoadsGoOnWhileEveryDownloadHangs() async {
        let slots = ThumbnailLoadSlots(local: 2, downloads: 2)
        let network = HeldNetwork()
        let meter = Meter()
        let downloads = (0 ..< 6).map { _ in Task { await Self.cloudLoad(slots, network, meter) } }
        await waitUntil("both download places are taken") { await network.waiting == 2 }

        let finished = Meter()
        let locals = (0 ..< 20).map { _ in
            Task { await slots.load { _ in await meter.working { 1 } }; await finished.working { 0 } }
        }
        await waitUntil("every local load is done while the downloads hang") { await finished.count == 20 }
        let waiting = await network.waiting
        XCTAssertEqual(waiting, 2, "no more downloads at once than places")

        await network.open()
        for local in locals { await local.value }
        for download in downloads {
            let value: Int? = await download.value
            XCTAssertEqual(value, 1)
        }
        let mostWorking = await meter.most
        XCTAssertLessThanOrEqual(mostWorking, 2, "no more local work at once than places")
        let mostDownloading = await network.most
        XCTAssertEqual(mostDownloading, 2)
    }

    /// Pictures that arrive while the local places are busy wait in the
    /// download places, so they cannot pile up in memory.
    func testArrivedPicturesKeepTheirDownloadPlaceUntilTheyAreWorkedOn() async {
        let slots = ThumbnailLoadSlots(local: 1, downloads: 2)
        let network = HeldNetwork()
        let meter = Meter()
        let downloads = (0 ..< 5).map { _ in Task { await Self.cloudLoad(slots, network, meter) } }
        await waitUntil("both download places are taken") { await network.waiting == 2 }

        let busy = HeldNetwork()
        let local = Task { await slots.load { _ in await busy.fetch() } }
        await waitUntil("the local place is taken") { await busy.waiting == 1 }
        await network.open()
        await waitUntil("both pictures arrived") { await network.delivered == 2 }
        try? await Task.sleep(for: .milliseconds(50))
        let delivered = await network.delivered
        XCTAssertEqual(delivered, 2, "a third download started while two pictures were waiting")

        await busy.open()
        _ = await local.value
        for download in downloads {
            let value: Int? = await download.value
            XCTAssertEqual(value, 1)
        }
    }

    /// Fast scrolling: cells that leave give back or never take a place,
    /// wherever they were when it happened.
    func testCancelledLoadsLeaveEveryPlaceFree() async {
        let slots = ThumbnailLoadSlots(local: 2, downloads: 2)
        for round in 0 ..< 30 {
            let network = HeldNetwork()
            let meter = Meter()
            let loads = (0 ..< 12).map { _ in Task { await Self.cloudLoad(slots, network, meter) } }
            for _ in 0 ..< round { await Task.yield() }
            if round.isMultiple(of: 3) { await network.open() }
            for load in loads { load.cancel() }
            for load in loads { _ = await load.value }
        }

        // Both kinds of places are all there again.
        let network = HeldNetwork()
        let meter = Meter()
        let downloads = (0 ..< 2).map { _ in Task { await Self.cloudLoad(slots, network, meter) } }
        await waitUntil("both download places are free again") { await network.waiting == 2 }
        let busy = HeldNetwork()
        let locals = (0 ..< 2).map { _ in Task { await slots.load { _ in await busy.fetch() } } }
        await waitUntil("both local places are free again") { await busy.waiting == 2 }
        await network.open()
        await busy.open()
        for task in downloads + locals {
            let value: Int? = await task.value
            XCTAssertEqual(value, 1)
        }
    }

    /// Offline: the load goes on with what the device has, in a local place.
    func testAFailedDownloadLetsTheLoadGoOn() async {
        let slots = ThumbnailLoadSlots(local: 1, downloads: 1)
        for _ in 0 ..< 3 {
            let value: Int? = await slots.load { turn in
                let fetched: Int? = await turn.download { nil }
                return fetched ?? 7
            }
            XCTAssertEqual(value, 7)
        }
    }

    private static func cloudLoad(_ slots: ThumbnailLoadSlots, _ network: HeldNetwork, _ meter: Meter) async -> Int? {
        await slots.load { turn in
            await meter.working { 0 }
            guard let fetched: Int = await turn.download({ await network.fetch() }) else { return nil }
            return await meter.working { fetched }
        }
    }

    private func waitUntil(_ what: String, _ holds: () async -> Bool) async {
        let limit = ContinuousClock.now + .seconds(10)
        while await !holds() {
            guard ContinuousClock.now < limit else { return XCTFail("Waited 10 s in vain until \(what)") }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// Answers nothing until it is opened; a cancelled fetch ends with nothing.
private actor HeldNetwork {
    private(set) var waiting = 0
    private(set) var most = 0
    private(set) var delivered = 0
    private var isOpen = false

    func open() { isOpen = true }

    func fetch() async -> Int? {
        waiting += 1
        most = max(most, waiting)
        defer { waiting -= 1 }
        while !isOpen {
            do { try await Task.sleep(for: .milliseconds(1)) } catch { return nil }
        }
        delivered += 1
        return 1
    }
}

/// Counts how much local work goes on at once.
private actor Meter {
    private(set) var most = 0
    private(set) var count = 0
    private var now = 0

    @discardableResult
    func working(_ work: @Sendable () -> Int) async -> Int {
        now += 1
        most = max(most, now)
        await Task.yield()
        now -= 1
        count += 1
        return work()
    }
}
