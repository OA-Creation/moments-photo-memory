import Foundation
import MomentsCore

/// What decides how large a chapter's photos are printed, read only for the
/// book. The faces are those already found on this device; they never leave
/// it and are not written into the file.
struct ChapterBookFacts: Sendable {
    var ownFavorites: Set<String> = []
    var partnerFavorites: Set<String> = []
    /// Normalized, top-left origin.
    var faces: [String: [CoverCrop.Rect]] = [:]
}

/// The pages of a chapter's memory book. The sheets and the export plan with
/// the same rules, so the page count shown is the one that is saved.
struct ChapterBookPlan: Sendable {
    let pages: [MemoryBookPage]
    let metrics: MemoryBookLayoutMetrics

    /// `document` is prepared (see `MemoryBookPlan.prepared`).
    init(
        _ document: MemoryBookDocument, sources: [String: MemoryBookImages.Source], facts: ChapterBookFacts,
        strings: MemoryBookStrings, coverPhotoID: String?, photoTimeZoneOffsets: [String: Int],
        includesRouteMap: Bool, pageSize: MemoryBookPageSize
    ) {
        let metrics = pageSize.albumMetrics, ratios = sources.compactMapValues(\.aspectRatio)
        // The day's number stands large, its date on the line below.
        var words = strings, dates: [String: String] = [:]
        words.dayHeading = { [heading = strings.dayHeading] number, _ in heading(number, nil) }
        for day in document.days where day.number != nil {
            dates[day.id] = day.date.map { AnnualAlbum.caption(date: $0, timeZone: .autoupdatingCurrent, placeName: nil, locale: .autoupdatingCurrent) }
        }
        // A photo without its own time zone goes by the chapter's usual one.
        let usual = ChapterEvidenceBuilder.modeTimeZoneOffset(of: Array(photoTimeZoneOffsets.values))
        words.photoCaption = { Self.caption(date: $0, offsetMinutes: usual, placeName: $1) }
        var weights: [String: AlbumWeight] = [:]
        for photo in document.photos {
            weights[photo.id] = AlbumWeight(
                ownFavorite: facts.ownFavorites.contains(photo.id), partnerFavorite: facts.partnerFavorites.contains(photo.id),
                keepsWhole: metrics.cutsFace(facts.faces[photo.id], aspectRatio: ratios[photo.id])
            )
        }
        self.metrics = metrics
        pages = MemoryBookLayout.albumPages(
            MemoryBookLayout.Input(
                document: document, strings: words, aspectRatios: ratios, coverPhotoID: coverPhotoID,
                coverFooterRight: Date.now.formatted(.dateTime.year().month(.wide)), madeWith: String(localized: "Made with Moments"),
                photoTimeZoneOffsets: photoTimeZoneOffsets, photoCaptionInZone: { Self.caption(date: $0, offsetMinutes: $1, placeName: $2) }, includesRouteMap: includesRouteMap
            ),
            weights: weights, subtitles: dates, metrics: metrics, measure: MemoryBookPDF.measure
        )
    }
}

extension ChapterBookPlan {
    /// The day a photo was taken, where it was taken, and the place.
    static func caption(date: Date?, offsetMinutes: Int?, placeName: String?) -> String {
        let zone = offsetMinutes.flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? .autoupdatingCurrent
        return MemoryBookPDF.formattedYearBookPhotoCaption(date: date, timeZone: zone, placeName: placeName, locale: .autoupdatingCurrent)
    }
}

extension MemoryBookPageSize {
    /// The page as the books laid out in spreads use it.
    var albumMetrics: MemoryBookLayoutMetrics {
        var metrics = self.metrics
        if self == .a5 { metrics.horizontalMargin = 36 }
        return metrics
    }
}

extension MemoryBookLayoutMetrics {
    /// Whether a photo filling the whole page would lose part of a face.
    func cutsFace(_ faces: [CoverCrop.Rect]?, aspectRatio: Double?) -> Bool {
        guard let faces, let aspectRatio else { return false }
        return CoverCrop.cutsFace(faces, imageSize: CoverCrop.Size(width: aspectRatio, height: 1), boxSize: CoverCrop.Size(width: pageWidth, height: pageHeight))
    }
}
