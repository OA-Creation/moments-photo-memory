import AppKit
import CoreGraphics
import Foundation
@preconcurrency import Photos
import XCTest
@testable import Moments

/// A grid cell that scrolls away cancels its thumbnail task; the PhotoKit
/// request behind it must be cancelled too. Before, every request a fling
/// started (iCloud downloads included on the iPhone) ran to the end, and the
/// cells left on screen when the scroll stopped waited behind all of them:
/// on a simulator library of 4,200 photos the 60 visible cells took 13.9 s
/// to fill after a fling of 300 rows, against 0.6 s with this fix.
final class PhotoKitRequestCancellationTests: XCTestCase {
    func testCancellingTheTaskCancelsThePhotoKitRequestAndReturnsAtOnce() async throws {
        let requester = QueuedImageRequester(workPerRequest: .seconds(30))
        let source = Self.source(requester: requester, count: 1)

        let task = Task { await source.thumbnailImage(forLocalIdentifier: "cancel-0", targetSize: CGSize(width: 240, height: 240), networkAccessAllowed: true) }
        try await requester.waitForRequests(1)
        let start = ContinuousClock.now
        task.cancel()
        let image = await task.value

        XCTAssertNil(image)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "a cancelled cell must not wait for PhotoKit")
        XCTAssertEqual(requester.cancelledIDs, requester.issuedIDs, "PhotoKit's request must be cancelled with the task")
    }

    func testAlreadyCancelledTaskAsksPhotoKitNothing() async {
        let requester = QueuedImageRequester(workPerRequest: .milliseconds(1))
        let source = Self.source(requester: requester, count: 1)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await source.thumbnailImage(forLocalIdentifier: "cancel-0", targetSize: CGSize(width: 240, height: 240), networkAccessAllowed: false)
        }
        let image = await task.value

        XCTAssertNil(image)
        XCTAssertTrue(requester.issuedIDs.isEmpty)
    }

    func testACompletedRequestIsNotCancelledAfterwards() async {
        let requester = QueuedImageRequester(workPerRequest: .milliseconds(1))
        let source = Self.source(requester: requester, count: 1)

        let image = await source.thumbnailImage(forLocalIdentifier: "cancel-0", targetSize: CGSize(width: 240, height: 240), networkAccessAllowed: false)

        XCTAssertNotNil(image)
        XCTAssertEqual(requester.issuedIDs.count, 1)
        XCTAssertTrue(requester.cancelledIDs.isEmpty)
    }

    /// The grid after a fling: hundreds of cells started a load and scrolled
    /// away, then the scroll stops. PhotoKit works through its requests one
    /// at a time, so the cells now on screen fill only as fast as the
    /// requests ahead of them are dropped.
    func testVisibleCellsFillPromptlyAfterAFling() async throws {
        let flung = 600
        let visible = 60
        let requester = QueuedImageRequester(workPerRequest: .milliseconds(4))
        let source = Self.source(requester: requester, count: flung + visible)
        let size = CGSize(width: 240, height: 240)

        var passed: [Task<CGImage?, Never>] = []
        for index in 0..<flung {
            passed.append(Task { await source.thumbnailImage(forLocalIdentifier: "cancel-\(index)", targetSize: size, networkAccessAllowed: true) })
        }
        try await requester.waitForRequests(flung)
        for task in passed { task.cancel() }

        let stop = ContinuousClock.now
        let images = await withTaskGroup(of: CGImage?.self) { group in
            for index in flung..<(flung + visible) {
                group.addTask { await source.thumbnailImage(forLocalIdentifier: "cancel-\(index)", targetSize: size, networkAccessAllowed: true) }
            }
            var images: [CGImage?] = []
            for await image in group { images.append(image) }
            return images
        }
        let filled = ContinuousClock.now - stop

        XCTAssertEqual(images.compactMap { $0 }.count, visible, "every visible cell gets its picture")
        // 60 requests of 4 ms take about 0.25 s; the 600 dropped ones would add 2.4 s.
        XCTAssertLessThan(filled, .milliseconds(1_200), "visible cells waited behind cells that scrolled away (\(filled))")
        XCTAssertLessThan(requester.servedCount, flung / 2 + visible, "requests of cells that scrolled away were still served")
    }

    private static func source(requester: QueuedImageRequester, count: Int) -> PhotoKitAssetSource {
        let source = PhotoKitAssetSource(imageRequester: requester)
        source.storeCachedAssetsForTesting(Dictionary(uniqueKeysWithValues: (0..<count).map { ("cancel-\($0)", SyntheticAsset()) }))
        return source
    }
}

private struct RequestsNeverArrived: Error {}

/// Reading properties on an empty PHAsset can trigger a system privacy
/// preflight. The queue only needs the dimensions for thumbnail sizing.
private final class SyntheticAsset: PHAsset, @unchecked Sendable {
    override var pixelWidth: Int { 8 }
    override var pixelHeight: Int { 8 }
}

/// Stands in for `PHImageManager`: requests are served one at a time in the
/// order they came, each taking `workPerRequest`, and a cancelled request is
/// answered with `PHImageCancelledKey` and dropped from the queue, as
/// PhotoKit does.
private final class QueuedImageRequester: PhotoKitImageRequesting, @unchecked Sendable {
    private struct Pending {
        let id: PHImageRequestID
        let handler: (NSImage?, [AnyHashable: Any]?) -> Void
    }

    private let workPerRequest: Duration
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "QueuedImageRequester")
    private var nextID: PHImageRequestID = 1
    private var waiting: [Pending] = []
    private var issued: [PHImageRequestID] = []
    private var cancelled: [PHImageRequestID] = []
    private var served = 0
    private var isWorking = false
    private let image: NSImage

    init(workPerRequest: Duration) {
        self.workPerRequest = workPerRequest
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.4, green: 0.6, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        image = NSImage(cgImage: context.makeImage()!, size: NSSize(width: 8, height: 8))
    }

    var issuedIDs: [PHImageRequestID] { lock.withLock { issued } }
    var cancelledIDs: [PHImageRequestID] { lock.withLock { cancelled } }
    var servedCount: Int { lock.withLock { served } }

    func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while issuedIDs.count < count {
            guard ContinuousClock.now < deadline else { throw RequestsNeverArrived() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func requestImage(
        for asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        deliveryMode: PHImageRequestOptionsDeliveryMode,
        networkAccessAllowed: Bool,
        resultHandler: @escaping (NSImage?, [AnyHashable: Any]?) -> Void
    ) -> PHImageRequestID {
        let id: PHImageRequestID = lock.withLock {
            let id = nextID
            nextID += 1
            issued.append(id)
            waiting.append(Pending(id: id, handler: resultHandler))
            return id
        }
        serveNext()
        return id
    }

    func cancelImageRequest(_ requestID: PHImageRequestID) {
        let dropped: Pending? = lock.withLock {
            cancelled.append(requestID)
            guard let index = waiting.firstIndex(where: { $0.id == requestID }) else { return nil }
            return waiting.remove(at: index)
        }
        dropped?.handler(nil, [PHImageCancelledKey: true])
    }

    private func serveNext() {
        let next: Pending? = lock.withLock {
            guard !isWorking, !waiting.isEmpty else { return nil }
            isWorking = true
            return waiting.removeFirst()
        }
        guard let next else { return }
        let components = workPerRequest.components
        let microseconds = Int(components.seconds) * 1_000_000 + Int(components.attoseconds / 1_000_000_000_000)
        queue.asyncAfter(deadline: .now() + .microseconds(microseconds)) { [self] in
            lock.withLock {
                served += 1
                isWorking = false
            }
            next.handler(image, [PHImageResultIsDegradedKey: false])
            serveNext()
        }
    }
}
