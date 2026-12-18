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

    func makePDFImageLoader(sources: [String: MemoryBookImages.Source]) -> @Sendable (String) async -> (image: CGImage?, quality: MemoryBookImages.Quality) {
        let thumbnails = self.thumbnails
        return { @Sendable id in
            if let url = sources[id]?.sharedPreview, let img = MemoryBookImages.decoded(url: url, maxPixelSize: 2_000) {
                return (img, .sharedPreview)
            }
            if let ui = await thumbnails.image(for: id, longEdgePixels: 2_000)?.cgImage { return (ui, .sharedPreview) }
            if let cached = await MainActor.run(body: { thumbnails.bestCachedImage(for: id)?.cgImage }) { return (cached, .thumbnail) }
            return (nil, .missing)
        }
    }

    func loadChapterBook(chapter: TimelineTrip, visits: [ChapterDays] = []) async -> (book: MemoryBookCollector.Book?, photoTimeZoneOffsets: [String: Int]) {
        let container = self.container, itemIDs = chapter.orderedItems.map(\.id), stackAnalysis = PhotoStackAnalysisStore.shared.entries
        return await Task.detached(priority: .userInitiated) {
            let collected = try? MemoryBookCollector.book(chapter, title: chapter.name, startDate: chapter.startDate, endDate: chapter.endDate, visits: visits, container: container, collapseBursts: true, stackAnalysis: stackAnalysis)
            let context = ModelContext(container)
            var offsets: [String: Int] = [:]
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
        let inputs = shelf.cards.compactMap { shelf.chapter(id: $0.id) }.flatMap { trip in
            trip.orderedItems.map { RecapMomentInput(id: $0.id, captureDate: $0.date, localDayKey: $0.dayKey) }
        }
        return YearRecapBuilder.availableYears(from: inputs, calendar: calendar)
    }

    func loadYearRecapData(year: Int, coverIDs: Set<String>, myName: String, partnerName: String, calendar: Calendar = .autoupdatingCurrent) async -> YearRecapPDFData? {
        let container = self.container, relations = store.relations
        let couple = RecapCouplePeople(mePersonID: relations.personID(for: .me), partnerPersonID: relations.personID(for: .partner))
        return await Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            let items = ((try? context.fetch(FetchDescriptor<MediaItem>())) ?? []).filter { $0.deletedAt == nil && !$0.isScreenshot }
            let memoryIDs = Set(items.flatMap(\.writtenMemories).map(\.id))
            let commentsByMemory = (try? MemoryBookCollector.commentsByMemory(memoryIDs, context: context)) ?? [:]
            let offline = OfflinePlaces.shipped
            let moments: [RecapMomentInput] = items.map { item in
                let ownM = item.writtenMemories.filter(\.isOwn), partnerM = item.writtenMemories.filter { !$0.isOwn }
                let allC = item.writtenMemories.flatMap { commentsByMemory[$0.id] ?? [] }
                let city = item.place.flatMap(PlaceDisplayName.preferredCityName(of:)) ?? item.namedPlace
                let country = item.latitude.flatMap { lat in item.longitude.flatMap { offline?.place(at: GeoPoint(latitude: lat, longitude: $0))?.countryCode } }
                return RecapMomentInput(
                    id: item.id, captureDate: item.effectiveCaptureDate, localDayKey: item.localDayKey,
                    isVideo: item.kind == .video, isOwnFavorite: item.isFavorite,
                    hasOwnMemory: !ownM.isEmpty, hasPartnerMemory: !partnerM.isEmpty,
                    ownReplyCount: allC.filter(\.isOwn).count, partnerReplyCount: allC.filter { !$0.isOwn }.count,
                    countryKey: country, cityName: city, chapterID: item.tripID,
                    isChapterCover: coverIDs.contains(item.id), isPortrait: item.height > item.width
                )
            }
            guard let recap = YearRecapBuilder.build(year: year, from: moments, couple: couple, calendar: calendar) else { return nil }
            let collections = SmartCollectionsBuilder.buildAll(from: moments, couple: couple, year: year, calendar: calendar)
            let yearMoments = moments.filter { $0.isEligible && MemoryBookPDF.resolvedYear(of: $0, calendar: calendar) == year }
            let yearIDs = Set(yearMoments.map(\.id))
            let names = MemoryBookCollector.resolvedAuthorNames(myName: myName, partnerName: partnerName, container: container)
            var photosByID: [String: MemoryBookPhoto] = [:], sources: [String: MemoryBookImages.Source] = [:], tzOffsets: [String: Int] = [:]
            var rawStops: [(Date, String, Double, Double)] = []
            for item in items where yearIDs.contains(item.id) {
                let memories = item.writtenMemories.map { MemoryBookMemory(text: $0.text, isOwn: $0.isOwn, comments: commentsByMemory[$0.id] ?? []) }
                let city = item.place.flatMap(PlaceDisplayName.preferredCityName(of:)) ?? item.namedPlace
                photosByID[item.id] = MemoryBookPhoto(id: item.id, date: item.effectiveCaptureDate, placeName: city, memories: memories)
                sources[item.id] = MemoryBookCollector.source(for: item)
                if let offset = item.localTimeZoneOffsetMinutes { tzOffsets[item.id] = offset }
                if let lat = item.latitude, let lon = item.longitude, let city, let date = item.effectiveCaptureDate { rawStops.append((date, city, lat, lon)) }
            }
            var routeStops: [TripRouteStop] = [], seenCities: Set<String> = []
            for stop in rawStops.sorted(by: { $0.0 < $1.0 }) where seenCities.insert(stop.1.lowercased()).inserted {
                routeStops.append(TripRouteStop(name: stop.1, latitude: stop.2, longitude: stop.3))
                if routeStops.count >= 12 { break }
            }
            return YearRecapPDFData(year: year, recap: recap, moments: yearMoments, collections: collections, photosByID: photosByID, sources: sources, photoTimeZoneOffsets: tzOffsets, routeStops: routeStops, myName: names.myName, partnerName: names.partnerName)
        }.value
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
