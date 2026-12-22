import Foundation

// How a chapter's cover is picked when nobody chose one by hand (owner,
// 2026-12-06): the device looks at the chapter's photos and keeps a short
// list of the best ones; when AI is on with a cloud model, that model then
// chooses one of them, once per chapter (`CoverPrompt`). A cover chosen by
// hand always wins and is never re-picked.

/// One photo of a chapter as the cover picker sees it before looking at
/// any pixels: what the library already knows about it.
public struct CoverPhoto: Equatable, Sendable {
    public var id: String
    /// The size in pixels as stored; 0 when not known.
    public var width: Int
    public var height: Int
    public var isVideo: Bool
    public var isScreenshot: Bool
    public var isFavorite: Bool
    /// The partner also gave this photo a heart.
    public var partnerFavorite: Bool
    /// Someone wrote a memory on it.
    public var hasMemory: Bool
    /// How many of "me" and the sweetheart are in it: 0, 1 or 2.
    public var ourPeople: Int
    /// Local calendar day (`yyyy-MM-dd`) for multi-day stratified sampling and shortlist diversity.
    public var dayKey: String?
    /// Burst/stack identifier when this photo belongs to a collapsed stack.
    public var stackKey: String?

    public init(
        id: String,
        width: Int = 0,
        height: Int = 0,
        isVideo: Bool = false,
        isScreenshot: Bool = false,
        isFavorite: Bool = false,
        partnerFavorite: Bool = false,
        hasMemory: Bool = false,
        ourPeople: Int = 0,
        dayKey: String? = nil,
        stackKey: String? = nil
    ) {
        self.id = id
        self.width = width
        self.height = height
        self.isVideo = isVideo
        self.isScreenshot = isScreenshot
        self.isFavorite = isFavorite
        self.partnerFavorite = partnerFavorite
        self.hasMemory = hasMemory
        self.ourPeople = ourPeople
        self.dayKey = dayKey
        self.stackKey = stackKey
    }

    /// Clearly taller than wide. The cover is a wide strip, so a tall photo
    /// would lose most of itself; a square one is fine.
    public var isTall: Bool {
        width > 0 && height * 100 > width * 105
    }

    /// Something either person did with it that says it matters to them.
    public var isMarked: Bool { isFavorite || partnerFavorite || hasMemory || ourPeople > 0 }
}

/// What Vision saw in one photo's thumbnail.
public struct CoverLook: Equatable, Sendable {
    /// Vision's overall aesthetics score, from -1 to 1; nil when this
    /// device could not score it.
    public var aesthetics: Double?
    /// Vision calls it a utility image: a receipt, a document, a screenshot,
    /// a whiteboard. Not a memory to put on a cover.
    public var isUtility: Bool
    /// How sharp it is (the variance of the Laplacian); higher is sharper.
    public var sharpness: Double?
    /// Max scene classifier confidence for document/receipt/whiteboard/text classes (0...1).
    public var documentConfidence: Double
    /// Max scene classifier confidence for industrial/construction/office clutter (0...1).
    public var workConfidence: Double
    /// Max scene classifier confidence for scenic/leisure/landmark/food classes (0...1).
    public var scenicConfidence: Double
    /// Normalized bounding-box area covered by OCR text regions (0...1).
    public var textArea: Double
    /// Number of distinct OCR text lines recognized.
    public var textLineCount: Int
    /// Share of grayscale pixels with luminance > 225 (bright paper/screen signal, 0...1).
    public var brightRatio: Double
    /// Number of prominent faces detected (width >= 0.05).
    public var faceCount: Int
    /// Mean Vision face capture quality across prominent faces (0...1).
    public var faceQuality: Double
    /// Share of prominent faces with open eyes (0...1), nil when unknown.
    public var eyesOpen: Double?
    /// Normalized vertical height of the union face box (0...1), nil when no faces.
    public var faceBoxHeight: Double?

    public init(
        aesthetics: Double? = nil,
        isUtility: Bool = false,
        sharpness: Double? = nil,
        documentConfidence: Double = 0,
        workConfidence: Double = 0,
        scenicConfidence: Double = 0,
        textArea: Double = 0,
        textLineCount: Int = 0,
        brightRatio: Double = 0,
        faceCount: Int = 0,
        faceQuality: Double = 0,
        eyesOpen: Double? = nil,
        faceBoxHeight: Double? = nil
    ) {
        self.aesthetics = aesthetics
        self.isUtility = isUtility
        self.sharpness = sharpness
        self.documentConfidence = documentConfidence
        self.workConfidence = workConfidence
        self.scenicConfidence = scenicConfidence
        self.textArea = textArea
        self.textLineCount = textLineCount
        self.brightRatio = brightRatio
        self.faceCount = faceCount
        self.faceQuality = faceQuality
        self.eyesOpen = eyesOpen
        self.faceBoxHeight = faceBoxHeight
    }
}

/// Where the eye goes in a picture, 0 to 1 from its top left: the cover is
/// cropped around it.
public struct CoverFocus: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
    }
}

/// Shared pure-geometry cover framing math used across Mac, PDF export, and iOS.
public enum CoverCrop {
    public struct Size: Equatable, Sendable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    public struct Rect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public var maxX: Double { x + width }
        public var maxY: Double { y + height }
    }

    /// Where an aspect-filled image sits inside `boxSize` (top-left origin)
    /// when anchored around `focus` without showing past any image edge.
    public static func drawnRect(imageSize: Size, boxSize: Size, focus: CoverFocus) -> Rect {
        guard imageSize.width > 0, imageSize.height > 0, boxSize.width > 0, boxSize.height > 0 else {
            return Rect(x: 0, y: 0, width: boxSize.width, height: boxSize.height)
        }
        let scale = max(boxSize.width / imageSize.width, boxSize.height / imageSize.height)
        let drawnW = imageSize.width * scale
        let drawnH = imageSize.height * scale
        let x = min(0, max(boxSize.width - drawnW, boxSize.width / 2 - focus.x * drawnW))
        let y = min(0, max(boxSize.height - drawnH, boxSize.height / 2 - focus.y * drawnH))
        return Rect(x: x, y: y, width: drawnW, height: drawnH)
    }

    /// Normalized visible crop rectangle (0...1, top-left origin) within the
    /// source image when rendered in `boxSize` around `focus`.
    public static func visibleNormalizedRect(imageSize: Size, boxSize: Size, focus: CoverFocus) -> Rect {
        let drawn = drawnRect(imageSize: imageSize, boxSize: boxSize, focus: focus)
        guard drawn.width > 0, drawn.height > 0 else {
            return Rect(x: 0, y: 0, width: 1, height: 1)
        }
        return Rect(
            x: max(0, -drawn.x / drawn.width),
            y: max(0, -drawn.y / drawn.height),
            width: min(1, boxSize.width / drawn.width),
            height: min(1, boxSize.height / drawn.height)
        )
    }

    /// Face-safe `CoverFocus` from a normalized top-left-origin face union box:
    /// anchors toward the eye/forehead safe zone (`minY + 0.35 * height`,
    /// floored at 0.18) so wide aspect-fill hero crops never decapitate heads.
    public static func faceFocus(unionTopLeftBox box: Rect) -> CoverFocus {
        let x = box.x + box.width * 0.5
        let y = max(0.18, box.y + box.height * 0.35)
        return CoverFocus(x: x, y: y)
    }

    /// Whether filling `boxSize` hides enough of the photo for the choice of
    /// what stays visible to matter.
    public static func hidesPart(imageSize: Size, boxSize: Size) -> Bool {
        let shown = visibleNormalizedRect(imageSize: imageSize, boxSize: boxSize, focus: CoverFocus(x: 0.5, y: 0.5))
        return min(shown.width, shown.height) < 0.99
    }

    /// Where to anchor a photo that fills `boxSize` so that whole heads stay
    /// in the picture: every face when they fit together, else the largest
    /// ones that do. `faces` are normalized top-left-origin boxes; nil when
    /// there are none.
    public static func focus(keeping faces: [Rect], imageSize: Size, boxSize: Size) -> CoverFocus? {
        let shown = visibleNormalizedRect(imageSize: imageSize, boxSize: boxSize, focus: CoverFocus(x: 0.5, y: 0.5))
        func union(_ a: Rect, _ b: Rect) -> Rect {
            let x = min(a.x, b.x), y = min(a.y, b.y)
            return Rect(x: x, y: y, width: max(a.maxX, b.maxX) - x, height: max(a.maxY, b.maxY) - y)
        }
        /// A detected face ends at the brows: add the hair, ears and chin.
        func head(_ face: Rect) -> Rect {
            let x = max(0, face.x - face.width * 0.15), y = max(0, face.y - face.height * 0.4)
            return Rect(x: x, y: y, width: min(1, face.maxX + face.width * 0.15) - x, height: min(1, face.maxY + face.height * 0.1) - y)
        }
        let largest = faces.sorted { $0.width * $0.height > $1.width * $1.height }
        guard let first = largest.first else { return nil }
        // The faces themselves decide who fits; hair and chin come along
        // where there is room. The three largest draw the eye, as on a cover.
        var subject = first, kept = first, heads = head(first), subjects = 1
        for face in largest.dropFirst() {
            let wider = union(kept, face)
            guard wider.width <= shown.width, wider.height <= shown.height else { continue }
            kept = wider
            heads = union(heads, head(face))
            if subjects < 3 { subject = union(subject, face); subjects += 1 }
        }
        var focus = faceFocus(unionTopLeftBox: subject)
        let across = heads.width <= shown.width ? heads : kept
        let down = heads.height <= shown.height ? heads : kept
        if across.width <= shown.width {
            focus.x = min(max(focus.x, across.maxX - shown.width / 2), across.x + shown.width / 2)
        }
        if down.height <= shown.height {
            focus.y = min(max(focus.y, down.maxY - shown.height / 2), down.y + shown.height / 2)
        }
        return focus
    }
}

public enum CoverRanking {
    /// Rules version for Cover Aesthetics & Framing Engine 2.0.
    public static let rulesVersion = 2
    /// How many photos make the short list the AI chooses from.
    public static let shortlistSize = 12
    /// Base number of photos of one chapter the device looks at.
    public static let lookLimit = 40
    /// Maximum adaptive look budget for very large chapters (e.g. 2,000+ photos).
    public static let maximumLookLimit = 96

    /// What either person did with a photo counts this much on top of how good
    /// it looks (Vision's score runs from -1 to 1, most photos between -0.3
    /// and 0.6).
    static let favoriteBonus = 0.30
    static let bothFavoritesBonus = 0.10
    static let memoryBonus = 0.25
    static let onePersonBonus = 0.20
    static let bothBonus = 0.30

    /// Clamped blur threshold bounds: scales with chapter median sharpness
    /// while staying within [25, 80] (soft bokeh portraits use 15).
    static let blurMinimum = 25.0
    static let blurMaximum = 80.0
    static let blurShareOfMedian = 0.22
    static let portraitBlurFloor = 15.0

    /// Adaptive Vision look budget: 40 for small chapters, scaling up to 96 for
    /// 2,000+ photo chapters (`clamp(40 + N / 40, 40, 96)`).
    public static func lookBudget(for photoCount: Int) -> Int {
        min(maximumLookLimit, max(lookLimit, lookLimit + photoCount / 40))
    }

    /// Enhanced on-device utility/document/industrial clutter predicate.
    /// Fallback-safe inside `shortlist`: if 100% of photos match, all are kept.
    public static func effectiveIsUtility(photo: CoverPhoto, look: CoverLook) -> Bool {
        if look.isUtility { return true }
        if look.documentConfidence >= 0.55 && look.scenicConfidence < 0.30 { return true }
        if (look.textLineCount >= 6 && look.textArea >= 0.12)
            || (look.textLineCount >= 4 && look.brightRatio >= 0.45) {
            return true
        }
        if look.workConfidence >= 0.60
            && photo.ourPeople == 0
            && !photo.isFavorite
            && !photo.partnerFavorite
            && !photo.hasMemory {
            return true
        }
        return false
    }

    /// The photos worth looking at, in chapter order: stills that are not
    /// screenshots, burst-stack deduplicated, keeping marked portrait photos
    /// even when plenty of landscape photos exist, with stratified multi-day
    /// coverage for large chapters.
    public static func toLookAt(_ photos: [CoverPhoto], limit: Int = lookLimit) -> [CoverPhoto] {
        guard limit > 0 else { return [] }
        let stills: [CoverPhoto] = photos.filter { !$0.isVideo && !$0.isScreenshot }
        let deduped: [CoverPhoto] = deduplicateStacks(stills)
        let wideCount: Int = deduped.filter { !$0.isTall }.count
        let pool: [CoverPhoto] = wideCount >= shortlistSize
            ? deduped.filter { !$0.isTall || $0.isMarked }
            : deduped
        guard pool.count > limit else { return pool }

        let marked: [CoverPhoto] = pool.filter(\.isMarked)
        var chosen: Set<String> = Set(sampleByDayOrSpread(marked, count: limit / 2).map(\.id))
        let rest: [CoverPhoto] = pool.filter { !chosen.contains($0.id) }
        chosen.formUnion(sampleByDayOrSpread(rest, count: limit - chosen.count).map(\.id))
        return pool.filter { chosen.contains($0.id) }
    }

    /// Keeps one best representative per non-nil `stackKey` (preferring marked
    /// photos, then first in chapter order). Photos with `stackKey == nil` stay.
    private static func deduplicateStacks(_ photos: [CoverPhoto]) -> [CoverPhoto] {
        var bestByStack: [String: CoverPhoto] = [:]
        var hasStacks = false
        for photo in photos {
            guard let key = photo.stackKey else { continue }
            hasStacks = true
            if let existing = bestByStack[key] {
                if markPriority(photo) > markPriority(existing) {
                    bestByStack[key] = photo
                }
            } else {
                bestByStack[key] = photo
            }
        }
        guard hasStacks else { return photos }
        var emittedStacks = Set<String>()
        return photos.compactMap { photo in
            guard let key = photo.stackKey else { return photo }
            guard emittedStacks.insert(key).inserted else { return nil }
            return bestByStack[key]
        }
    }

    private static func markPriority(_ photo: CoverPhoto) -> Int {
        (photo.isFavorite ? 4 : 0) + (photo.partnerFavorite ? 4 : 0) + (photo.hasMemory ? 2 : 0) + photo.ourPeople
    }

    /// Stratified multi-day sampling when multiple `dayKey`s exist, falling
    /// back to evenly spaced index spread when `dayKey` is absent.
    private static func sampleByDayOrSpread(_ items: [CoverPhoto], count: Int) -> [CoverPhoto] {
        guard count > 0 else { return [] }
        guard items.count > count else { return items }
        var dayOrder: [String] = []
        var byDay: [String: [CoverPhoto]] = [:]
        for item in items {
            if let key = item.dayKey {
                if byDay[key] == nil { dayOrder.append(key) }
                byDay[key, default: []].append(item)
            }
        }
        guard dayOrder.count >= 2 else { return spread(items, count: count) }

        var chosen = Set<String>()
        if dayOrder.count >= count {
            for day in spread(dayOrder, count: count) {
                if let bucket = byDay[day], let pick = bucket[safe: bucket.count / 2] {
                    chosen.insert(pick.id)
                }
            }
        } else {
            // Guarantee at least 1 slot per day, then allocate remaining slots evenly.
            var quota: [String: Int] = Dictionary(uniqueKeysWithValues: dayOrder.map { ($0, 1) })
            var remaining = count - dayOrder.count
            while remaining > 0 {
                var addedAny = false
                for day in dayOrder where remaining > 0 {
                    let cap = byDay[day]?.count ?? 0
                    if (quota[day] ?? 0) < cap {
                        quota[day, default: 0] += 1
                        remaining -= 1
                        addedAny = true
                    }
                }
                if !addedAny { break }
            }
            for day in dayOrder {
                guard let bucket = byDay[day], let take = quota[day], take > 0 else { continue }
                for pick in spread(bucket, count: take) {
                    chosen.insert(pick.id)
                }
            }
        }
        // Top up from any remaining items (e.g. undated items) if under count.
        if chosen.count < count {
            let leftover = items.filter { !chosen.contains($0.id) }
            for pick in spread(leftover, count: count - chosen.count) {
                chosen.insert(pick.id)
            }
        }
        return items.filter { chosen.contains($0.id) }
    }

    /// `count` of `items`, evenly spread from first to last.
    static func spread<T>(_ items: [T], count: Int) -> [T] {
        guard count > 0 else { return [] }
        guard items.count > count else { return items }
        if count == 1 { return [items[items.count / 2]] }
        return (0..<count).map { (step: Int) -> T in
            items[step * (items.count - 1) / (count - 1)]
        }
    }

    /// The short list, best first. Utility/document/industrial clutter and
    /// blurry photos are left out while better options remain; marked or
    /// face-containing portrait photos stay eligible with a soft crop penalty
    /// instead of being wiped out by any single landscape photo.
    public static func shortlist(_ photos: [CoverPhoto], looks: [String: CoverLook], size: Int = shortlistSize) -> [String] {
        var pool: [(photo: CoverPhoto, look: CoverLook)] = photos.compactMap { photo in
            looks[photo.id].map { (photo, $0) }
        }
        guard !pool.isEmpty, size > 0 else { return [] }
        func keep(_ rule: ((photo: CoverPhoto, look: CoverLook)) -> Bool) {
            let kept = pool.filter(rule)
            if !kept.isEmpty { pool = kept }
        }
        keep { !effectiveIsUtility(photo: $0.photo, look: $0.look) }
        let sharpness: [Double] = pool.compactMap(\.look.sharpness).sorted()
        if !sharpness.isEmpty {
            let median: Double = sharpness[sharpness.count / 2]
            let line: Double = min(blurMaximum, max(blurMinimum, median * blurShareOfMedian))
            keep { entry in
                guard let value = entry.look.sharpness else { return true }
                let isBokehPortrait = entry.look.faceCount > 0 && entry.look.faceQuality >= 0.45
                return value >= (isBokehPortrait ? portraitBlurFloor : line)
            }
        }
        keep { !$0.photo.isTall || $0.photo.isMarked || $0.look.faceCount > 0 }

        let scored: [(id: String, dayKey: String?, score: Double, order: Int)] = pool.enumerated().map { index, entry in
            (entry.photo.id, entry.photo.dayKey, score(photo: entry.photo, look: entry.look), index)
        }
        let sorted = scored.sorted { left, right in
            left.score != right.score ? left.score > right.score : left.order < right.order
        }

        // Day diversity cap: when a chapter spans >= 4 distinct days, cap any
        // single day at 3 slots in the shortlist before spilling over.
        let distinctDays = Set(sorted.compactMap(\.dayKey))
        guard distinctDays.count >= 4, sorted.count > size else {
            return sorted.prefix(size).map(\.id)
        }
        var picked: [String] = []
        var overflow: [String] = []
        var perDay: [String: Int] = [:]
        for entry in sorted {
            if picked.count >= size { break }
            if let day = entry.dayKey {
                if (perDay[day] ?? 0) >= 3 {
                    overflow.append(entry.id)
                    continue
                }
                perDay[day, default: 0] += 1
            }
            picked.append(entry.id)
        }
        if picked.count < size {
            picked.append(contentsOf: overflow.prefix(size - picked.count))
        }
        return picked
    }

    /// Unified calibrated cover aesthetics score S(p).
    public static func score(photo: CoverPhoto, look: CoverLook) -> Double {
        let baseQuality: Double
        if let aesthetics = look.aesthetics {
            baseQuality = min(1.0, max(-1.0, aesthetics))
        } else if let sharpness = look.sharpness {
            // Log-compressed sharpness prevents high-frequency paper/scaffolding
            // edges from dominating when Vision aesthetics is unavailable.
            let clamped = min(max(0.0, sharpness), 600.0)
            let normalized = log(1.0 + clamped) / log(601.0) * 0.3 - 0.15
            baseQuality = min(0.15, max(-0.15, normalized))
        } else {
            baseQuality = 0.0
        }

        let personalBonus = bonus(photo)

        var faceBonus = 0.0
        if look.faceCount > 0 {
            if let eyes = look.eyesOpen, eyes < 0.5 {
                faceBonus = -0.35
            } else if look.faceQuality > 0 {
                faceBonus = 0.25 * (look.faceQuality - 0.40)
            }
        }

        let scenicBonus = 0.15 * min(1.0, max(0.0, look.scenicConfidence))

        let utilityPenalty =
            0.45 * max(0.0, look.documentConfidence - 0.25)
            + 0.45 * max(0.0, look.workConfidence - 0.30)
            + 0.40 * min(1.0, max(0.0, look.textArea) / 0.15)

        var cropPenalty = 0.0
        if photo.isTall {
            let aspect = Double(photo.height) / Double(max(1, photo.width))
            if aspect >= 2.0 {
                cropPenalty = 0.65
            } else if (look.faceCount > 0 && (look.faceBoxHeight ?? 0.35) <= 0.42) || photo.ourPeople > 0 {
                cropPenalty = 0.12
            } else {
                cropPenalty = 0.28
            }
        }

        return baseQuality + personalBonus + faceBonus + scenicBonus - utilityPenalty - cropPenalty
    }

    /// What either person did with the photo, as a score.
    static func bonus(_ photo: CoverPhoto) -> Double {
        var bonus = 0.0
        if photo.isFavorite || photo.partnerFavorite { bonus += favoriteBonus }
        if photo.isFavorite && photo.partnerFavorite { bonus += bothFavoritesBonus }
        if photo.hasMemory { bonus += memoryBonus }
        if photo.ourPeople >= 2 {
            bonus += bothBonus
        } else if photo.ourPeople == 1 {
            bonus += onePersonBonus
        }
        return bonus
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// What the cover picker decided for each chapter, and what it needs to
/// decide again only when it should. Kept with the library's decisions on
/// this device (it is not synced: each device picks its own).
public struct ChapterCoverBook: Codable, Equatable, Sendable {
    public struct Pick: Codable, Equatable, Sendable {
        /// The cover shown while nobody chose one by hand.
        public var itemID: String
        /// The device's short list when it last looked, best first.
        public var shortlist: [String]
        /// The chapter's photos when it last looked: how many, and a digest
        /// of their ids, so new photos can be told from removed ones.
        public var photoCount: Int
        public var digest: String
        /// The person's AI chose `itemID` from the short list.
        public var byAI: Bool
        /// The AI was asked about this chapter, whatever it answered. It is
        /// asked once.
        public var askedAI: Bool
        /// The day (`ChapterCoverBook.day(of:)`) the chapter was last on
        /// the shelf: a chapter missing for a while is forgotten, one that
        /// is only missing while the shelf is still being built is not.
        public var seen: Int?
        /// Cover ranking engine version used to build this pick (nil == v1).
        public var rulesVersion: Int?
        /// Digest of favorites (both people), memories, and people signals for
        /// this chapter, so adding a heart or memory triggers reactive re-pick.
        public var signalDigest: String?

        public init(
            itemID: String,
            shortlist: [String],
            photoCount: Int,
            digest: String,
            byAI: Bool = false,
            askedAI: Bool = false,
            seen: Int? = nil,
            rulesVersion: Int? = nil,
            signalDigest: String? = nil
        ) {
            self.itemID = itemID
            self.shortlist = shortlist
            self.photoCount = photoCount
            self.digest = digest
            self.byAI = byAI
            self.askedAI = askedAI
            self.seen = seen
            self.rulesVersion = rulesVersion
            self.signalDigest = signalDigest
        }
    }

    /// By chapter id.
    public var picks: [String: Pick] = [:]
    /// Where the eye goes in a cover photo, by photo id, for cropping it.
    public var focus: [String: CoverFocus] = [:]
    /// The AI setup that turned a cover request down for good (a key it
    /// refused, a model that takes no pictures): not asked again until the
    /// setup changes.
    public var refusedSetup: String?

    public init() {}

    private enum CodingKeys: String, CodingKey { case picks, focus, refusedSetup }

    /// Reads what it can, so a book from another version keeps what it has
    /// in common.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        picks = (try? container.decodeIfPresent([String: Pick].self, forKey: .picks)) ?? [:]
        focus = (try? container.decodeIfPresent([String: CoverFocus].self, forKey: .focus)) ?? [:]
        refusedSetup = try? container.decodeIfPresent(String.self, forKey: .refusedSetup)
    }

    public static func decode(_ stored: String?) -> ChapterCoverBook {
        guard let data = stored?.data(using: .utf8) else { return ChapterCoverBook() }
        return (try? JSONDecoder().decode(ChapterCoverBook.self, from: data)) ?? ChapterCoverBook()
    }

    public func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The same digest for the same photos in any order.
    public static func digest(of photoIDs: [String]) -> String {
        // FNV-1a over the sorted ids: stable across launches and platforms,
        // unlike Swift's own hashing.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for id in photoIDs.sorted() {
            for byte in id.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash ^= 0xff
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Stable FNV-1a digest over a chapter's emotional/people signals
    /// (own favorites, partner favorites, photos with memories, and our people).
    public static func signalDigest(
        favoriteIDs: Set<String>,
        partnerFavoriteIDs: Set<String>,
        memoryPhotoIDs: Set<String>,
        ourPhotoIDs: Set<String>
    ) -> String {
        var tokens: [String] = []
        tokens.reserveCapacity(favoriteIDs.count + partnerFavoriteIDs.count + memoryPhotoIDs.count + ourPhotoIDs.count)
        for id in favoriteIDs { tokens.append("f:" + id) }
        for id in partnerFavoriteIDs { tokens.append("p:" + id) }
        for id in memoryPhotoIDs { tokens.append("m:" + id) }
        for id in ourPhotoIDs { tokens.append("u:" + id) }
        return digest(of: tokens)
    }

    /// Whether the chapter needs the device to look (again): never while a
    /// cover was chosen by hand; when it has no pick yet, when its pick left
    /// the chapter, when the cover ranking engine upgraded, when favorites/
    /// memories/people signals changed, or when new photos came in.
    public func needsPick(
        _ chapterID: String,
        photoIDs: [String],
        chosenByHand: Bool,
        signalDigest: String? = nil,
        currentRulesVersion: Int? = nil
    ) -> Bool {
        guard !chosenByHand, !photoIDs.isEmpty else { return false }
        guard let pick = picks[chapterID] else { return true }
        guard photoIDs.contains(pick.itemID) else { return true }
        if let currentRulesVersion, (pick.rulesVersion ?? 1) < currentRulesVersion { return true }
        if let signalDigest, pick.signalDigest != signalDigest { return true }
        return photoIDs.count >= pick.photoCount && Self.digest(of: photoIDs) != pick.digest
    }

    /// Notes the chapter's photos without looking again, after some were
    /// taken out, so photos that come in later are still seen as new.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func settle(_ chapterID: String, photoIDs: [String]) -> Bool {
        guard var pick = picks[chapterID], pick.photoCount != photoIDs.count else { return false }
        pick.photoCount = photoIDs.count
        pick.digest = Self.digest(of: photoIDs)
        picks[chapterID] = pick
        return true
    }

    /// Records what the device found and returns the cover: its first
    /// choice, or the AI's earlier choice while that is still on the short
    /// list and signals did not change.
    @discardableResult
    public mutating func record(
        shortlist: [String],
        for chapterID: String,
        photoIDs: [String],
        signalDigest: String? = nil,
        rulesVersion: Int? = nil
    ) -> String? {
        guard let first = shortlist.first else { return nil }
        let previous: Pick? = picks[chapterID]
        let signalsChanged: Bool = {
            guard let previous, let signalDigest, let prevSignal = previous.signalDigest else { return false }
            return prevSignal != signalDigest
        }()
        let upgradedRules: Bool = {
            guard let previous, let rulesVersion else { return false }
            return (previous.rulesVersion ?? 1) < rulesVersion
        }()
        var pick = Pick(
            itemID: first,
            shortlist: shortlist,
            photoCount: photoIDs.count,
            digest: Self.digest(of: photoIDs),
            askedAI: previous?.askedAI ?? false,
            seen: previous?.seen,
            rulesVersion: rulesVersion ?? previous?.rulesVersion,
            signalDigest: signalDigest ?? previous?.signalDigest
        )
        if let previous, previous.byAI, !signalsChanged, !upgradedRules, shortlist.contains(previous.itemID) {
            pick.itemID = previous.itemID
            pick.byAI = true
        }
        picks[chapterID] = pick
        return pick.itemID
    }

    /// Whether to ask the AI about this chapter now: it has a short list
    /// of more than one photo, was never asked, and the setup did not turn
    /// cover requests down.
    public func needsAI(_ chapterID: String, setup: String) -> Bool {
        guard let pick = picks[chapterID], !pick.askedAI, pick.shortlist.count > 1 else { return false }
        return refusedSetup != setup
    }

    /// The AI answered (`choice` nil: it named nothing on the list). It is
    /// not asked about this chapter again.
    public mutating func recordAI(choice: String?, for chapterID: String) {
        guard var pick = picks[chapterID] else { return }
        pick.askedAI = true
        if let choice, pick.shortlist.contains(choice) {
            pick.itemID = choice
            pick.byAI = true
        }
        picks[chapterID] = pick
    }

    /// Days since 2001, the unit of `Pick.seen`.
    public static func day(of date: Date) -> Int {
        Int((date.timeIntervalSinceReferenceDate / 86_400).rounded(.down))
    }

    /// Notes that the chapter is on the shelf today. Returns whether that
    /// changed anything (once a day at most).
    @discardableResult
    public mutating func markSeen(_ chapterID: String, day: Int) -> Bool {
        guard var pick = picks[chapterID], pick.seen != day else { return false }
        pick.seen = day
        picks[chapterID] = pick
        return true
    }

    /// How long a chapter missing from the shelf keeps its pick, and with it
    /// the note that the AI was asked about it.
    public static let keepDays = 30

    /// Forgets the chapters not on the shelf (`chapterIDs`) and not seen
    /// for `keepDays`, and the crop of photos that are no longer the cover
    /// of anything kept or shown (`covers`). A shelf still being built, or
    /// a chapter that comes back within the month, loses nothing. Returns
    /// whether anything was dropped.
    @discardableResult
    public mutating func prune(keeping chapterIDs: Set<String>, covers: Set<String>, today: Int) -> Bool {
        let before: (picks: Int, focus: Int) = (picks.count, focus.count)
        picks = picks.filter { (entry: (key: String, value: Pick)) -> Bool in
            chapterIDs.contains(entry.key) || (entry.value.seen ?? today) > today - Self.keepDays
        }
        let kept: Set<String> = covers.union(picks.values.map(\.itemID))
        focus = focus.filter { kept.contains($0.key) }
        return picks.count != before.picks || focus.count != before.focus
    }
}
