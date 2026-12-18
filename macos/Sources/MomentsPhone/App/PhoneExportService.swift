// not-high-risk: temporary export files deleted immediately after system share finishes
import CoreGraphics
import Foundation
import MomentsCore
import Observation
import SwiftData

/// Off-main image loader and temporary-file manager for iPhone exports (Postcard & Story Card).
/// Lives in `MomentsPhone/App/` so pages stay SwiftData-free and trigger zero new permissions.
@MainActor
@Observable
final class PhoneExportService {
    let container: ModelContainer
    let store: LibraryStore
    let shelf: ChapterShelf
    let thumbnails: PhoneThumbnails

    init(container: ModelContainer, store: LibraryStore, shelf: ChapterShelf, thumbnails: PhoneThumbnails) {
        self.container = container; self.store = store; self.shelf = shelf; self.thumbnails = thumbnails
    }

    func loadCGImage(for photoID: String, longEdgePixels: Int = 2_000) async -> CGImage? {
        if let rendered = await thumbnails.image(for: photoID, longEdgePixels: longEdgePixels)?.cgImage { return rendered }
        return thumbnails.bestCachedImage(for: photoID)?.cgImage
    }

    nonisolated static func downscaledPreview(_ image: CGImage, maxPixelSize: Int = 640) -> CGImage {
        let longEdge = max(image.width, image.height)
        guard longEdge > maxPixelSize, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        let scale = CGFloat(maxPixelSize) / CGFloat(longEdge)
        let w = max(1, Int((CGFloat(image.width) * scale).rounded())), h = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        ctx.interpolationQuality = .high; ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    nonisolated static func safeFileName(_ raw: String, fallback: String = "Moments") -> String {
        let cleaned = raw.components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\t")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(120))
    }

    nonisolated static func makeTemporaryExportURL(fileName: String, ext: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "MomentsExport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "\(safeFileName(fileName)).\(ext)")
    }

    nonisolated static func writeTemporaryFile(_ data: Data, fileName: String, ext: String) throws -> URL {
        let url = try makeTemporaryExportURL(fileName: fileName, ext: ext)
        do { try data.write(to: url, options: .atomic); return url }
        catch { cleanupTemporaryFile(url); throw error }
    }

    /// Runs `render` off-main with full structured cancellation propagation and cleans up
    /// any temporary file/folder if cancelled or failed at any point.
    nonisolated static func runTempFileExport(fileName: String, ext: String, render: @escaping @Sendable () throws -> Data?) async -> Result<URL, Error> {
        let work = Task.detached(priority: .userInitiated) { () throws -> URL in
            try Task.checkCancellation()
            guard let data = try render() else { throw CocoaError(.fileWriteUnknown) }
            try Task.checkCancellation()
            let url = try writeTemporaryFile(data, fileName: fileName, ext: ext)
            if Task.isCancelled { cleanupTemporaryFile(url); throw CancellationError() }
            return url
        }
        let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        if case let .success(url) = outcome, Task.isCancelled { cleanupTemporaryFile(url); return .failure(CancellationError()) }
        return outcome
    }

    nonisolated static func cleanupTemporaryFile(_ url: URL?) {
        guard let url else { return }
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: parent.lastPathComponent.hasPrefix("MomentsExport-") ? parent : url)
    }
}
