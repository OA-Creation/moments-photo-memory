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

    func makePDFImageLoader(sources: [String: MemoryBookImages.Source]) -> MemoryBookPDFImageLoader {
        let thumbnails = self.thumbnails
        return { @Sendable id, printPixels in
            if let printPixels, let source = sources[id] {
                let fallbackImage: @Sendable () async -> CGImage? = {
                    if let image = await thumbnails.image(for: id, width: printPixels.width, height: printPixels.height)?.cgImage {
                        return image
                    }
                    if let url = source.sharedPreview,
                       let image = MemoryBookImages.decoded(url: url, maxPixelSize: max(printPixels.width, printPixels.height)) {
                        return image
                    }
                    return await MainActor.run { thumbnails.bestCachedImage(for: id)?.cgImage }
                }
                let loaded = await MemoryBookImages.loadForPrint(source, pixels: printPixels, fallbackImage: fallbackImage)
                let quality: MemoryBookImages.Quality
                switch loaded.outcome {
                case .full: quality = .original
                case .fallbackGoodEnough: quality = .sharedPreview
                case .fallbackLowQuality: quality = .thumbnail
                case .missing: quality = .missing
                }
                return (loaded.image, quality)
            }
            if let url = sources[id]?.sharedPreview, let img = MemoryBookImages.decoded(url: url, maxPixelSize: 2_000) { return (img, .sharedPreview) }
            if let ui = await thumbnails.image(for: id, longEdgePixels: 2_000)?.cgImage { return (ui, .sharedPreview) }
            if let cached = await MainActor.run(body: { thumbnails.bestCachedImage(for: id)?.cgImage }) { return (cached, .thumbnail) }
            return (nil, .missing)
        }
    }

    func loadChapterBook(chapter: TimelineTrip, visits: [ChapterDays] = []) async -> (book: MemoryBookCollector.Book?, photoTimeZoneOffsets: [String: Int]) {
        let container = self.container, itemIDs = chapter.orderedItems.map(\.id), stackAnalysis = PhotoStackAnalysisStore.shared.entries
        return await Task.detached(priority: .userInitiated) {
            var collected = try? MemoryBookCollector.book(chapter, title: chapter.name, startDate: chapter.startDate, endDate: chapter.endDate, visits: visits, container: container, collapseBursts: true, stackAnalysis: stackAnalysis)
            if let sources = collected?.sources { collected?.facts = MemoryBookCollector.facts(on: sources, container: container) }
            let context = ModelContext(container); var offsets: [String: Int] = [:]
            for start in stride(from: 0, to: itemIDs.count, by: 400) {
                let chunk = Array(itemIDs[start..<min(itemIDs.count, start + 400)])
                for item in (try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) }))) ?? [] where item.deletedAt == nil {
                    if let offset = item.localTimeZoneOffsetMinutes { offsets[item.id] = offset }
                }
            }
            return (collected, offsets)
        }.value
    }

    func availableRecapYears(calendar: Calendar = .autoupdatingCurrent) -> [Int] {
        let inputs = shelf.cards.compactMap { shelf.chapter(id: $0.id) }.flatMap { $0.orderedItems.map { RecapMomentInput(id: $0.id, captureDate: $0.date, localDayKey: $0.dayKey) } }
        return YearRecapBuilder.availableYears(from: inputs, calendar: calendar)
    }

    func loadYearRecapData(year: Int, coverIDs: Set<String>, myName: String, partnerName: String, calendar: Calendar = .autoupdatingCurrent) async -> YearRecapPDFData? {
        let snapshot = await YearRecapLoader.loadSnapshot(store: store, container: container, coverIDs: coverIDs, calendar: calendar)
        guard !Task.isCancelled else { return nil }
        return await MemoryBookCollector.collectYearRecapData(year: year, container: container, couple: snapshot.couple, coverIDs: coverIDs, myName: myName, partnerName: partnerName, calendar: calendar, snapshot: snapshot)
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

    /// Runs an async PDF `export` into a fresh temporary directory with structured cancellation
    /// propagation and guaranteed temp-directory cleanup on error, cancellation, or post-finish race.
    nonisolated static func runTempPDFExport(fileName: String, export: @escaping @Sendable (URL) async throws -> URL) async -> Result<URL, Error> {
        let work = Task.detached(priority: .userInitiated) { () throws -> URL in
            try Task.checkCancellation()
            let destination = try makeTemporaryExportURL(fileName: fileName, ext: "pdf")
            do {
                let url = try await export(destination)
                if Task.isCancelled { cleanupTemporaryFile(url); if url != destination { cleanupTemporaryFile(destination) }; throw CancellationError() }
                return url
            } catch { cleanupTemporaryFile(destination); throw error }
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
