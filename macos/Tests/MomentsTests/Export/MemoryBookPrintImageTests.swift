import CoreGraphics
import ImageIO
import MomentsCore
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// The printed book asks for each placed photo at its frame's print size,
/// downloading from iCloud Photos when needed, and reports a too-small
/// fallback. A fake Photos source and temporary files only.
final class MemoryBookPrintImageTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "MemoryBookPrintImageTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testPhotosCopyIsRequestedAtPrintSizeWithDownloadAllowed() async throws {
        let photos = RecordingPhotosSource(answer: try makeImage(width: 900, height: 675))
        let source = makeSource(localIdentifier: "SYNTH/L0/001", preview: nil)
        let pixels = MemoryBookPrintSize.targetPixels(frameWidth: 216, frameHeight: 216, aspectRatio: 4.0 / 3.0, fills: false)
        let loaded = await MemoryBookImages.loadForPrint(source, pixels: pixels, photoSource: photos)
        XCTAssertEqual(loaded.outcome, .full)
        XCTAssertEqual(loaded.image?.width, 900)
        let request = try XCTUnwrap(photos.requests.first)
        XCTAssertEqual(request.identifier, "SYNTH/L0/001")
        XCTAssertEqual(request.size, CGSize(width: 900, height: 675))
        XCTAssertTrue(request.network, "Print export may download the photo from iCloud Photos")
    }

    func testFailedDownloadFallsBackAndReportsATooSmallCopy() async throws {
        let photos = RecordingPhotosSource(answer: nil)
        let small = try writeJPEG(named: "small.jpg", width: 160, height: 120)
        let pixels = (width: 1_200, height: 900)
        let loaded = await MemoryBookImages.loadForPrint(makeSource(localIdentifier: "SYNTH/L0/002", preview: small), pixels: pixels, photoSource: photos)
        XCTAssertNotNil(loaded.image, "The best copy on this Mac still goes in")
        XCTAssertEqual(loaded.outcome, .fallbackLowQuality)
        XCTAssertTrue(MemoryBookPrintSize.isLowerQuality(loaded.outcome))
        XCTAssertEqual(photos.requests.map(\.identifier), ["SYNTH/L0/002", "SYNTH/L0/002"])
        XCTAssertEqual(photos.requests.map(\.network), [true, false], "The offline retry must use the injected source too")
    }

    func testFailedDownloadWithALargeEnoughCopyIsNotReported() async throws {
        let photos = RecordingPhotosSource(answer: nil)
        let preview = try writeJPEG(named: "preview.jpg", width: 1_600, height: 1_200)
        let loaded = await MemoryBookImages.loadForPrint(makeSource(localIdentifier: "SYNTH/L0/003", preview: preview), pixels: (1_200, 900), photoSource: photos)
        XCTAssertEqual(loaded.outcome, .fallbackGoodEnough)
        XCTAssertFalse(MemoryBookPrintSize.isLowerQuality(loaded.outcome))
    }

    func testPartnerPhotoWithOnlyASharedPreviewNeverAsksPhotos() async throws {
        let photos = RecordingPhotosSource(answer: nil)
        let preview = try writeJPEG(named: "partner.jpg", width: 1_600, height: 1_200)
        let loaded = await MemoryBookImages.loadForPrint(makeSource(localIdentifier: nil, preview: preview), pixels: (900, 675), photoSource: photos)
        XCTAssertTrue(photos.requests.isEmpty)
        XCTAssertEqual(loaded.outcome, .fallbackGoodEnough)
    }

    // MARK: Helpers

    private func makeSource(localIdentifier: String?, preview: URL?) -> MemoryBookImages.Source {
        let id = UUID().uuidString
        return MemoryBookImages.Source(
            id: id,
            original: PeopleMediaDescriptor(id: id, bookmarkData: nil, photosLocalIdentifier: localIdentifier),
            sharedPreview: preview,
            thumbnail: ThumbnailSource(id: id),
            aspectRatio: 4.0 / 3.0
        )
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.4, green: 0.6, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func writeJPEG(named name: String, width: Int, height: Int) throws -> URL {
        let url = folder.appending(path: name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try makeImage(width: width, height: height), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }
}

private final class RecordingPhotosSource: PhotosAssetSource, @unchecked Sendable {
    struct Request { let identifier: String; let size: CGSize; let network: Bool }
    private let answer: CGImage?
    private let lock = NSLock()
    private var recorded: [Request] = []
    var requests: [Request] { lock.withLock { recorded } }

    init(answer: CGImage?) { self.answer = answer }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }
    func fetchAlbums() async throws -> [PhotosAlbumDescriptor] { [] }
    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] { [] }
    func assetFacts(for identifiers: [String]) async throws -> [PhotosAssetFacts] { [] }
    func presentLocalIdentifiers(_ identifiers: [String]) async throws -> Set<String> { [] }
    func localIdentifiers(forCloudIdentifiers identifiers: [String]) async -> [String: String] { [:] }
    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? { nil }
    func thumbnailImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async -> CGImage? {
        lock.withLock { recorded.append(Request(identifier: localIdentifier, size: targetSize, network: networkAccessAllowed)) }
        return answer
    }
    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation { NoChanges() }
    func currentChangeToken() -> Data? { nil }
    func history(since token: Data) async throws -> PhotosHistory { PhotosHistory(batches: [], token: token) }
    func filterLocalIdentifiers(_ identifiers: [String], in selection: PhotosImportSelection) async throws -> [String] { identifiers }
    func importableAssets(in selection: PhotosImportSelection) async throws -> [PhotosLibraryCandidate] { [] }
}

private final class NoChanges: PhotosChangeObservation {
    func invalidate() {}
}
