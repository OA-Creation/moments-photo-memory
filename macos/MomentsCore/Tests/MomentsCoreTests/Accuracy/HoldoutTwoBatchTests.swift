import Foundation
import XCTest
@testable import MomentsCore

/// The hold-out exam (E5) with one trip imported in two goes (review item
/// 16): the phone's photos and a camera's folder, one after the other.
///
/// Each E5 library is split in two. On half of its trips a camera took a
/// share of the photos (30–70 %); in some libraries the camera was also out
/// on a few days at home. Three orders (`TwoBatchOrder`): the phone first
/// (as Apple Photos) and then a camera without GPS, the camera without GPS
/// first and then the phone, and the phone first and then a camera with GPS
/// (whose places are checked against the chapters'). Each batch is placed as
/// its import would place it: the phone's photos with `TripSegmenter`, a
/// folder with `locationlessDefaultsToAway`, each with the located photos
/// already in Moments as context (`ImportOrganizer.libraryStops`). Then each
/// chapter the second import would start is judged by `SameTripJoin`
/// against the chapters of the first, all untouched, so every match joins.
///
/// The scores of both ways are printed: chapters kept apart (the switch
/// off) and joined (on). Joining may only raise them; the switch is turned
/// on by default only while it does. The judge was shaped on the exam and
/// check seeds; the fresh seeds were first run once it was settled. For
/// comparison, a third line places each chapter whole by the rule an Apple
/// Photos refresh uses (`PhotosImporter.canReuseExistingTrip`, unchanged):
/// it is printed, not checked.
final class HoldoutTwoBatchTests: XCTestCase {
    static let freshSeeds: [UInt64] = [5301, 5302, 5303]

    func testJoiningTheSecondBatchOnlyRaisesTheScores() {
        let groups: [(label: String, seeds: [UInt64])] = [
            ("exam", HoldoutExam.examSeeds),
            ("check", HoldoutExam.checkSeeds),
            ("fresh", Self.freshSeeds)
        ]
        var asked: [TwoBatchOrder: Int] = [:]
        var right: [TwoBatchOrder: Int] = [:]
        for group in groups {
            var apart: [TwoBatchOrder: TwoBatchTotals] = [:]
            var joined: [TwoBatchOrder: TwoBatchTotals] = [:]
            var reused: [TwoBatchOrder: TwoBatchTotals] = [:]
            for seed in group.seeds {
                for library in HoldoutExam.libraries(seed: seed) {
                    let split = TwoBatchSplit(library: library, seed: seed)
                    for order in TwoBatchOrder.allCases {
                        let sample: TwoBatchSample = split.sample(order)
                        apart[order, default: TwoBatchTotals()].add(sample, joins: false)
                        joined[order, default: TwoBatchTotals()].add(sample, joins: true)
                        reused[order, default: TwoBatchTotals()].add(sample, result: sample.predicted(placements: sample.placementsAsReuse()))
                        let counted: (asked: Int, right: Int) = sample.askedPhotos()
                        asked[order, default: 0] += counted.asked
                        right[order, default: 0] += counted.right
                    }
                }
            }
            for order in TwoBatchOrder.allCases {
                let label: String = group.label + " " + order.rawValue
                let off: TwoBatchTotals = apart[order] ?? TwoBatchTotals()
                let on: TwoBatchTotals = joined[order] ?? TwoBatchTotals()
                print(off.line(label: label + " apart"))
                print(on.line(label: label + " joined"))
                print((reused[order] ?? TwoBatchTotals()).line(label: label + " reuse"))
                XCTAssertGreaterThanOrEqual(on.scores.meanTrips, off.scores.meanTrips, "\(label): joining lowered the trip pair F1")
                XCTAssertGreaterThanOrEqual(on.together, off.together, "\(label): joining left fewer photos with the rest of their trip")
                XCTAssertGreaterThan(on.joins, 0, "\(label): nothing joined")
                // Photos joined to a chapter of another trip: few.
                XCTAssertLessThanOrEqual(Double(on.wrongJoins), 0.02 * Double(on.joins), "\(label): too many wrong joins")
                XCTAssertLessThanOrEqual(Double(on.wrongPhotos), 0.02 * Double(on.joinedPhotos), "\(label): too many photos joined to another trip")
            }
        }
        // The touched chapters' side: of the photos a touched chapter would
        // be asked about, how many are of its trip.
        for order in TwoBatchOrder.allCases {
            let total: Int = asked[order] ?? 0
            let good: Int = right[order] ?? 0
            print(String(format: "TWOBATCH %@ asked photos=%d right=%.4f", order.rawValue, total, total == 0 ? 1 : Double(good) / Double(total)))
            XCTAssertGreaterThan(total, 0, "\(order.rawValue): nothing asked")
            XCTAssertGreaterThanOrEqual(Double(good), 0.98 * Double(total), "\(order.rawValue): too many photos asked about on another trip's chapter")
        }
    }
}

/// Which import comes first, and whether the camera has GPS.
enum TwoBatchOrder: String, CaseIterable {
    /// Apple Photos (the phone, with GPS) first, then a camera's folder
    /// without GPS.
    case phoneThenCamera = "phone-then-camera"
    /// The camera's folder without GPS first, then the phone's photos.
    case cameraThenPhone = "camera-then-phone"
    /// The phone first, then the folder of a camera with GPS.
    case phoneThenGPSCamera = "phone-then-gps-camera"
}

/// One E5 library's photos split between the phone and a camera.
struct TwoBatchSplit {
    let name: String
    let ids: [String]
    let truth: [[String]]
    let truthTrip: [String: String]
    /// The phone's photos, with their places.
    let phone: [PhotoStop]
    /// The camera's photos, with the places a camera with GPS records.
    let camera: [PhotoStop]
    /// The phone's photos placed as an Apple Photos import first.
    let phoneFirst: [(id: String, photos: [PhotoStop])]

    init(library: HoldoutExamLibrary, seed: UInt64) {
        let scenario: SyntheticScenario = library.scenario
        name = scenario.name
        ids = scenario.photos.map { (photo: SyntheticPhoto) -> String in photo.id }
        truth = scenario.truthTrips
        var truthTrip: [String: String] = [:]
        for photo in scenario.photos {
            if let trip = photo.truthTrip { truthTrip[photo.id] = trip }
        }
        self.truthTrip = truthTrip

        var rng = SeededRandom(seed: seed &* 7_919 &+ UInt64(abs(scenario.name.hashValueStable)))
        var onCamera: Set<String> = []
        // Half the trips: a camera took 30–70 % of their photos.
        for trip in scenario.truthTrips where rng.chance(0.5) {
            let share: Double = rng.double(in: 0.3..<0.7)
            for id in trip where rng.chance(share) { onCamera.insert(id) }
        }
        // Some libraries: the camera out on a few days at home too.
        if rng.chance(0.3) {
            let homeDays: [Int] = Array(Set(scenario.photos.compactMap { (photo: SyntheticPhoto) -> Int? in
                photo.truthTrip == nil ? TwoBatchSplit.day(of: photo.date) : nil
            })).sorted()
            let occasions: Int = min(homeDays.count, rng.int(in: 1...3))
            for _ in 0..<occasions {
                let day: Int = homeDays[rng.int(in: 0...(homeDays.count - 1))]
                for photo in scenario.photos where photo.truthTrip == nil && TwoBatchSplit.day(of: photo.date) == day {
                    if rng.chance(0.6) { onCamera.insert(photo.id) }
                }
            }
        }
        phone = scenario.photos.filter { (photo: SyntheticPhoto) -> Bool in !onCamera.contains(photo.id) }.map(\.stop)
        camera = scenario.photos.filter { (photo: SyntheticPhoto) -> Bool in onCamera.contains(photo.id) }.map(\.stop)
        phoneFirst = Self.chapters("phone", TripSegmenter().segment(phone).trips, of: phone)
    }

    /// The two imports in `order`: the first one's chapters, and the ones
    /// the second would start.
    func sample(_ order: TwoBatchOrder) -> TwoBatchSample {
        var folder = TripSegmenter()
        folder.locationlessDefaultsToAway = true
        let withoutGPS: [PhotoStop] = camera.map { (stop: PhotoStop) -> PhotoStop in PhotoStop(id: stop.id, date: stop.date, coordinate: nil) }
        let phoneLocated: [PhotoStop] = Self.located(phone)
        let existing: [(id: String, photos: [PhotoStop])]
        let new: [(id: String, photos: [PhotoStop])]
        switch order {
        case .phoneThenCamera:
            existing = phoneFirst
            new = withoutGPS.isEmpty ? [] : Self.chapters("camera", folder.segment(withoutGPS, context: phoneLocated).trips, of: withoutGPS)
        case .phoneThenGPSCamera:
            existing = phoneFirst
            new = camera.isEmpty ? [] : Self.chapters("camera", folder.segment(camera, context: phoneLocated).trips, of: camera)
        case .cameraThenPhone:
            // Nothing the camera took has a place: the phone's import has
            // no located photos in Moments to go by.
            existing = withoutGPS.isEmpty ? [] : Self.chapters("camera", folder.segment(withoutGPS).trips, of: withoutGPS)
            new = Self.chapters("phone", TripSegmenter().segment(phone, context: Self.located(withoutGPS)).trips, of: phone)
        }
        return TwoBatchSample(split: self, existing: existing, new: new)
    }

    private static func located(_ stops: [PhotoStop]) -> [PhotoStop] {
        stops.filter { (stop: PhotoStop) -> Bool in stop.coordinate != nil }
    }

    private static func chapters(_ prefix: String, _ trips: [[String]], of stops: [PhotoStop]) -> [(id: String, photos: [PhotoStop])] {
        let byID: [String: PhotoStop] = Dictionary(uniqueKeysWithValues: stops.map { (stop: PhotoStop) -> (String, PhotoStop) in (stop.id, stop) })
        return trips.enumerated().map { (index: Int, trip: [String]) -> (id: String, photos: [PhotoStop]) in
            (id: prefix + "-" + String(index), photos: trip.compactMap { (id: String) -> PhotoStop? in byID[id] })
        }
    }

    static func day(of date: Date) -> Int {
        Int((date.timeIntervalSince(SyntheticLibrary.baseDate) / 86_400).rounded(.down))
    }
}

/// One library after both imports: the first import's chapters and the
/// ones the second would start.
struct TwoBatchSample {
    let split: TwoBatchSplit
    /// The first import's chapters, by chapter id.
    let existing: [(id: String, photos: [PhotoStop])]
    /// The chapters the second import would start, by chapter id.
    let new: [(id: String, photos: [PhotoStop])]

    var newPhotoCount: Int {
        new.reduce(0) { (count: Int, chapter: (id: String, photos: [PhotoStop])) -> Int in count + chapter.photos.count }
    }

    /// The first import's chapters as the judge sees them.
    func chapters(touched: Bool) -> [SameTripJoin.Chapter] {
        existing.compactMap { (chapter: (id: String, photos: [PhotoStop])) -> SameTripJoin.Chapter? in
            let dates: [Date] = chapter.photos.map(\.date)
            guard let start: Date = dates.min(), let end: Date = dates.max() else { return nil }
            return SameTripJoin.Chapter(
                id: chapter.id,
                start: start,
                end: end,
                places: SameTripJoin.thinned(chapter.photos.compactMap(\.coordinate)),
                isTouched: touched
            )
        }
    }

    /// Where the photos of each of the second import's chapters go.
    func placements(touched: Bool) -> [(newChapterID: String, placement: SameTripJoin.Placement)] {
        let judged: [SameTripJoin.Chapter] = chapters(touched: touched)
        return new.map { (chapter: (id: String, photos: [PhotoStop])) -> (newChapterID: String, placement: SameTripJoin.Placement) in
            (newChapterID: chapter.id, placement: SameTripJoin.placement(for: chapter.photos, among: judged))
        }
    }

    /// The photos the second import's chapters would ask touched chapters
    /// about, and how many of them are of that chapter's trip.
    func askedPhotos() -> (asked: Int, right: Int) {
        var asked = 0
        var right = 0
        for entry in placements(touched: true) {
            for (chapterID, photoIDs) in entry.placement.asks {
                let truth: String? = truthTrip(ofChapter: chapterID)
                asked += photoIDs.count
                right += photoIDs.filter { (id: String) -> Bool in truth != nil && split.truthTrip[id] == truth }.count
            }
        }
        return (asked: asked, right: right)
    }

    /// The truth trip most of a first-import chapter's photos are in.
    func truthTrip(ofChapter chapterID: String) -> String? {
        guard let chapter = existing.first(where: { (entry: (id: String, photos: [PhotoStop])) -> Bool in entry.id == chapterID }) else { return nil }
        return truthTrip(of: chapter.photos.map(\.id))
    }

    /// The truth trip most of these photos are in.
    func truthTrip(of photoIDs: [String]) -> String? {
        var counts: [String: Int] = [:]
        for id in photoIDs {
            if let trip = split.truthTrip[id] { counts[trip, default: 0] += 1 }
        }
        return counts.max { (left: (key: String, value: Int), right: (key: String, value: Int)) -> Bool in
            left.value == right.value ? left.key > right.key : left.value < right.value
        }?.key
    }

    /// Each of the second import's chapters placed whole by the rule an
    /// Apple Photos refresh uses (`PhotosImporter.canReuseExistingTrip`):
    /// into the first import's chapter nearest in time whose dates overlap
    /// or come within the time gap, when each of its located photos can
    /// join the chapter's located photo nearest to it; photos without a
    /// place pass. For comparison with the judge only.
    func placementsAsReuse(rules: SameTripJoin.Rules = SameTripJoin.Rules()) -> [(newChapterID: String, placement: SameTripJoin.Placement)] {
        let spans: [(id: String, start: Date, end: Date, places: [GeoPoint])] = existing.compactMap { (chapter: (id: String, photos: [PhotoStop])) -> (id: String, start: Date, end: Date, places: [GeoPoint])? in
            let dates: [Date] = chapter.photos.map(\.date)
            guard let start: Date = dates.min(), let end: Date = dates.max() else { return nil }
            return (id: chapter.id, start: start, end: end, places: chapter.photos.compactMap(\.coordinate))
        }
        return new.map { (chapter: (id: String, photos: [PhotoStop])) -> (newChapterID: String, placement: SameTripJoin.Placement) in
            let ids: [String] = chapter.photos.map(\.id)
            let dates: [Date] = chapter.photos.map(\.date)
            guard let start: Date = dates.min(), let end: Date = dates.max() else {
                return (newChapterID: chapter.id, placement: SameTripJoin.Placement(own: ids))
            }
            var best: (id: String, start: Date, distance: TimeInterval)?
            for candidate in spans {
                let distance: TimeInterval = SameTripJoin.timeBetween(start, end, candidate.start, candidate.end)
                guard !(rules.maximumTimeGap < distance) else { continue }
                let near: Bool = chapter.photos.allSatisfy { (photo: PhotoStop) -> Bool in
                    guard let place = photo.coordinate else { return true }
                    let nearest: GeoPoint? = candidate.places.min { (left: GeoPoint, right: GeoPoint) -> Bool in
                        left.distance(to: place) < right.distance(to: place)
                    }
                    guard let nearest else { return true }
                    return SameTripJoin.placesCanJoin(nearest, place, rules: rules)
                }
                guard near else { continue }
                if let current = best {
                    let closer: Bool = distance == current.distance
                        ? (candidate.start, candidate.id) < (current.start, current.id)
                        : distance < current.distance
                    if closer { best = (id: candidate.id, start: candidate.start, distance: distance) }
                } else {
                    best = (id: candidate.id, start: candidate.start, distance: distance)
                }
            }
            guard let best else { return (newChapterID: chapter.id, placement: SameTripJoin.Placement(own: ids)) }
            return (newChapterID: chapter.id, placement: SameTripJoin.Placement(joins: [best.id: ids]))
        }
    }

    /// The chapters once both imports are in: with `joins`, the photos the
    /// judge places in a first-import chapter are inside it. A part joined
    /// to a chapter of another trip counts as a wrong join.
    func predicted(joins: Bool) -> (chapters: [[String]], joins: Int, wrongJoins: Int, joinedPhotos: Int, wrongPhotos: Int) {
        predicted(placements: joins ? placements(touched: false) : nil)
    }

    /// As `predicted(joins:)`, with the second import's chapters placed as
    /// given; nil keeps them apart.
    func predicted(placements: [(newChapterID: String, placement: SameTripJoin.Placement)]?) -> (chapters: [[String]], joins: Int, wrongJoins: Int, joinedPhotos: Int, wrongPhotos: Int) {
        let firstIDs: [[String]] = existing.map { (chapter: (id: String, photos: [PhotoStop])) -> [String] in chapter.photos.map(\.id) }
        guard let placements else {
            let newIDs: [[String]] = new.map { (chapter: (id: String, photos: [PhotoStop])) -> [String] in chapter.photos.map(\.id) }
            return (chapters: firstIDs + newIDs, joins: 0, wrongJoins: 0, joinedPhotos: 0, wrongPhotos: 0)
        }
        var first: [String: [String]] = Dictionary(uniqueKeysWithValues: existing.map { (chapter: (id: String, photos: [PhotoStop])) -> (String, [String]) in
            (chapter.id, chapter.photos.map(\.id))
        })
        var own: [[String]] = []
        var joined = 0
        var wrong = 0
        var joinedPhotos = 0
        var wrongPhotos = 0
        for entry in placements {
            for chapterID in entry.placement.joins.keys.sorted() {
                let photoIDs: [String] = entry.placement.joins[chapterID] ?? []
                first[chapterID, default: []].append(contentsOf: photoIDs)
                joined += 1
                let truth: String? = truthTrip(ofChapter: chapterID)
                if truthTrip(of: photoIDs) != truth { wrong += 1 }
                joinedPhotos += photoIDs.count
                wrongPhotos += photoIDs.filter { (id: String) -> Bool in truth == nil || split.truthTrip[id] != truth }.count
            }
            if !entry.placement.own.isEmpty { own.append(entry.placement.own) }
        }
        let chapters: [[String]] = existing.map { (chapter: (id: String, photos: [PhotoStop])) -> [String] in first[chapter.id] ?? [] } + own
        return (chapters: chapters, joins: joined, wrongJoins: wrong, joinedPhotos: joinedPhotos, wrongPhotos: wrongPhotos)
    }

    /// Of each truth trip's photos, how many are in the one chapter that
    /// holds most of them, and how many it has. Joining a trip's two halves
    /// raises it; a part joined to another trip's chapter can lower it.
    static func together(chapters: [[String]], truth: [[String]]) -> (kept: Int, total: Int) {
        var chapterOf: [String: Int] = [:]
        for (index, chapter) in chapters.enumerated() {
            for id in chapter { chapterOf[id] = index }
        }
        var kept = 0
        var total = 0
        for trip in truth {
            var counts: [Int: Int] = [:]
            for id in trip {
                if let index = chapterOf[id] { counts[index, default: 0] += 1 }
            }
            kept += counts.values.max() ?? 0
            total += trip.count
        }
        return (kept: kept, total: total)
    }
}

/// The exam's means, and how many of the second import's chapters and
/// photos joined.
struct TwoBatchTotals {
    var scores = HoldoutTotals()
    var kept = 0
    var tripPhotos = 0
    var joins = 0
    var wrongJoins = 0
    var joinedPhotos = 0
    var wrongPhotos = 0
    var newChapters = 0
    var newPhotos = 0

    /// Of all truth trips' photos, the share in the chapter with most of
    /// their trip.
    var together: Double { tripPhotos == 0 ? 1 : Double(kept) / Double(tripPhotos) }

    mutating func add(_ sample: TwoBatchSample, joins joining: Bool) {
        add(sample, result: sample.predicted(joins: joining))
    }

    mutating func add(_ sample: TwoBatchSample, result: (chapters: [[String]], joins: Int, wrongJoins: Int, joinedPhotos: Int, wrongPhotos: Int)) {
        let trips: Double = AccuracyScoring.pairwise(predicted: result.chapters, truth: sample.split.truth, universe: sample.split.ids).f1
        let agreement: Double = AccuracyScoring.membershipAgreement(predicted: result.chapters, truth: sample.split.truth, universe: sample.split.ids)
        scores.add((trips: trips, agreement: agreement, frequent: 0))
        let counted: (kept: Int, total: Int) = TwoBatchSample.together(chapters: result.chapters, truth: sample.split.truth)
        kept += counted.kept
        tripPhotos += counted.total
        joins += result.joins
        wrongJoins += result.wrongJoins
        joinedPhotos += result.joinedPhotos
        wrongPhotos += result.wrongPhotos
        newChapters += sample.new.count
        newPhotos += sample.newPhotoCount
    }

    func line(label: String) -> String {
        String(
            format: "SCORE twobatch %@ trips=%.4f together=%.4f agreement=%.4f newChapters=%d newPhotos=%d joins=%d wrongJoins=%d joinedPhotos=%d wrongPhotos=%d",
            label, scores.meanTrips, together, scores.meanAgreement, newChapters, newPhotos, joins, wrongJoins, joinedPhotos, wrongPhotos
        )
    }
}

private extension String {
    /// A hash that is the same in every run (`hashValue` is seeded per process).
    var hashValueStable: Int {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return Int(truncatingIfNeeded: hash >> 1)
    }
}
