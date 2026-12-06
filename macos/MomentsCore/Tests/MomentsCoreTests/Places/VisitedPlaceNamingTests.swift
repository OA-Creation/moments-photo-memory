import Foundation
import XCTest
@testable import MomentsCore

final class PlaceProbesTests: XCTestCase {
    func testThePhotoNearestTheCentreComesFirstNotTheCentre() {
        // Photos on both shores of a bay: their average lies on the water.
        let west: GeoPoint = GeoPoint(latitude: 0.300, longitude: 0.100)
        let east: GeoPoint = GeoPoint(latitude: 0.300, longitude: 0.180)
        let eastAgain: GeoPoint = GeoPoint(latitude: 0.301, longitude: 0.181)
        let centre: GeoPoint = GeoPoint(latitude: 0.300, longitude: 0.150)

        let probes: [GeoPoint] = PlaceProbes.points(center: centre, photos: [west, east, eastAgain])

        XCTAssertEqual(probes.first, east, "The east shore is nearer the centre; the centre itself is never asked")
        XCTAssertFalse(probes.contains(centre))
        XCTAssertEqual(probes, [east, west], "The second east photo is within 1 km of the first and is not asked again")
    }

    func testAtMostThreePointsEachAKilometreApart() {
        let photos: [GeoPoint] = (0..<10).map { (step: Int) in
            GeoPoint(latitude: 0.5 + Double(step) * 0.02, longitude: 0.5)
        }
        let probes: [GeoPoint] = PlaceProbes.points(center: GeoPoint(latitude: 0.5, longitude: 0.5), photos: photos)

        XCTAssertEqual(probes.count, 3)
        XCTAssertEqual(probes, Array(photos.prefix(3)), "Nearest first; each about 2.2 km from the one before")
        for (index, probe) in probes.enumerated() {
            for other in probes[(index + 1)...] {
                XCTAssertGreaterThanOrEqual(probe.distance(to: other), PlaceProbes.separationMeters)
            }
        }
    }

    func testWithoutPhotosTheCentreIsTheOnlyPoint() {
        let centre: GeoPoint = GeoPoint(latitude: 0.2, longitude: 0.2)
        XCTAssertEqual(PlaceProbes.points(center: centre, photos: []), [centre])
        XCTAssertEqual(PlaceProbes.points(center: nil, photos: []), [])
        XCTAssertEqual(PlaceProbes.points(center: centre, photos: [centre], limit: 0), [])
    }

    func testOnePhotoSpotIsAskedOnce() {
        let spot: GeoPoint = GeoPoint(latitude: 0.4, longitude: 0.4)
        let photos: [GeoPoint] = [spot, GeoPoint(latitude: 0.4001, longitude: 0.4), GeoPoint(latitude: 0.4, longitude: 0.4001)]
        XCTAssertEqual(PlaceProbes.points(center: spot, photos: photos).count, 1)
    }
}

final class VisitedPlaceNamingTests: XCTestCase {
    private struct Failed: Error {}

    /// A geocoder that answers from a script, one entry per request to a
    /// point; a point without a script names itself.
    private final class FakeGeocoder {
        enum Reply {
            case name(String)
            case nothing
            case failure
        }

        var script: [GeoPoint: [Reply]] = [:]
        private(set) var asked: [GeoPoint] = []

        func ask(_ point: GeoPoint) throws -> VisitedPlaceNaming<String>.Answer {
            asked.append(point)
            var replies: [Reply] = script[point] ?? []
            let reply: Reply = replies.isEmpty ? .name("\(point.latitude)") : replies.removeFirst()
            script[point] = replies
            switch reply {
            case .name(let name): return .named(name)
            case .nothing: return .nothingHere
            case .failure: throw Failed()
            }
        }
    }

    private func point(_ index: Int, probe: Int = 0) -> GeoPoint {
        GeoPoint(latitude: Double(index), longitude: Double(probe) * 0.1)
    }

    private func place(_ index: Int, probes: Int = 1) -> VisitedPlaceNaming<String>.Place {
        VisitedPlaceNaming<String>.Place(id: "place-\(index)", probes: (0..<probes).map { (probe: Int) in point(index, probe: probe) })
    }

    private func naming(
        _ geocoder: FakeGeocoder,
        online: Bool = true,
        paces: Counter = Counter(),
        waits: Counter = Counter()
    ) -> VisitedPlaceNaming<String> {
        VisitedPlaceNaming<String>(
            ask: { (point: GeoPoint) in try geocoder.ask(point) },
            pace: { paces.count += 1 },
            isOnline: { online },
            waitAfterFailure: {
                waits.count += 1
                return true
            }
        )
    }

    private final class Counter {
        var count: Int = 0
    }

    private final class Reports {
        var named: [String: String] = [:]
        var probes: [String: GeoPoint] = [:]
        var nothing: [String] = []
        var order: [String] = []

        func take(_ place: VisitedPlaceNaming<String>.Place, _ outcome: VisitedPlaceNaming<String>.Outcome) {
            order.append(place.id)
            switch outcome {
            case .named(let name, let probe):
                named[place.id] = name
                probes[place.id] = probe
            case .nothingFound:
                nothing.append(place.id)
            }
        }
    }

    /// Five places: the second is open water at all three probes, the fifth
    /// is refused once (the rate limit, the Mac online) and then named.
    func testNothingAtTheSecondAndARefusalAtTheFifthDoNotStopTheRun() async {
        let geocoder: FakeGeocoder = FakeGeocoder()
        geocoder.script[point(2, probe: 0)] = [.nothing]
        geocoder.script[point(2, probe: 1)] = [.nothing]
        geocoder.script[point(2, probe: 2)] = [.nothing]
        geocoder.script[point(5, probe: 0)] = [.failure, .name("Fifth")]
        let paces: Counter = Counter()
        let waits: Counter = Counter()
        let reports: Reports = Reports()
        let places: [VisitedPlaceNaming<String>.Place] = (1...5).map { (index: Int) in place(index, probes: 3) }

        let ending = await naming(geocoder, paces: paces, waits: waits).run(places) { (place, outcome) in
            reports.take(place, outcome)
        }

        XCTAssertEqual(ending, .finished)
        XCTAssertEqual(reports.order, ["place-1", "place-2", "place-3", "place-4", "place-5"])
        XCTAssertEqual(reports.nothing, ["place-2"])
        XCTAssertEqual(reports.named["place-5"], "Fifth")
        XCTAssertEqual(reports.named.count, 4)
        XCTAssertEqual(waits.count, 1, "One wait for the one refusal")
        // 1 + 3 (all of the second's probes) + 1 + 1 + 2 (the fifth twice).
        XCTAssertEqual(geocoder.asked.count, 8)
        XCTAssertEqual(paces.count, 8, "Every request waits its turn in the app-wide pace")
        XCTAssertEqual(geocoder.asked.suffix(2), [point(5, probe: 0), point(5, probe: 0)], "After the wait the same probe is asked again")
    }

    func testTheNextProbeIsAskedWhenTheFirstIsOnTheWater() async {
        let geocoder: FakeGeocoder = FakeGeocoder()
        geocoder.script[point(1, probe: 0)] = [.nothing]
        geocoder.script[point(1, probe: 1)] = [.name("Harbour town")]
        let reports: Reports = Reports()

        _ = await naming(geocoder).run([place(1, probes: 3)]) { (place, outcome) in
            reports.take(place, outcome)
        }

        XCTAssertEqual(reports.named["place-1"], "Harbour town")
        XCTAssertEqual(reports.probes["place-1"], point(1, probe: 1))
        XCTAssertEqual(geocoder.asked, [point(1, probe: 0), point(1, probe: 1)], "The third probe is not asked once the second named it")
    }

    func testOfflineStopsTheRunAndKeepsWhatWasNamed() async {
        let geocoder: FakeGeocoder = FakeGeocoder()
        geocoder.script[point(3)] = [.failure]
        let waits: Counter = Counter()
        let reports: Reports = Reports()
        let places: [VisitedPlaceNaming<String>.Place] = (1...5).map { (index: Int) in place(index) }

        let ending = await naming(geocoder, online: false, waits: waits).run(places) { (place, outcome) in
            reports.take(place, outcome)
        }

        XCTAssertEqual(ending, .offline)
        XCTAssertEqual(reports.order, ["place-1", "place-2"], "The third was not named, and nothing after it was asked")
        XCTAssertEqual(geocoder.asked.count, 3)
        XCTAssertEqual(waits.count, 0, "Offline does not wait for the rate limit")
    }

    func testFiveFailuresInARowOnlineEndTheRun() async {
        // The geocoder is down, not just pacing this app: five refusals one
        // after another, four waits between them, and the run stops.
        let geocoder: FakeGeocoder = FakeGeocoder()
        geocoder.script[point(2)] = Array(repeating: .failure, count: 10)
        let waits: Counter = Counter()
        let reports: Reports = Reports()
        let places: [VisitedPlaceNaming<String>.Place] = (1...4).map { (index: Int) in place(index) }

        let ending = await naming(geocoder, waits: waits).run(places) { (place, outcome) in
            reports.take(place, outcome)
        }

        XCTAssertEqual(ending, .gaveUp)
        XCTAssertEqual(reports.order, ["place-1"], "The second was never named and nothing after it was asked")
        XCTAssertEqual(geocoder.asked.count, 6, "The first, then the second five times")
        XCTAssertEqual(waits.count, 4)
    }

    func testAnAnswerStartsTheCountOfFailuresAgain() async {
        // Four refusals at the first place, an answer, four at the second:
        // never five in a row, so the run goes on to the end.
        let geocoder: FakeGeocoder = FakeGeocoder()
        geocoder.script[point(1)] = Array(repeating: .failure, count: 4) + [.name("First")]
        geocoder.script[point(2)] = Array(repeating: .failure, count: 4) + [.nothing]
        let waits: Counter = Counter()
        let reports: Reports = Reports()

        let ending = await naming(geocoder, waits: waits).run([place(1), place(2), place(3)]) { (place, outcome) in
            reports.take(place, outcome)
        }

        XCTAssertEqual(ending, .finished)
        XCTAssertEqual(reports.named["place-1"], "First")
        XCTAssertEqual(reports.nothing, ["place-2"])
        XCTAssertNotNil(reports.named["place-3"])
        XCTAssertEqual(waits.count, 8)
    }

    func testACancelledWaitEndsTheRun() async {
        let geocoder: FakeGeocoder = FakeGeocoder()
        geocoder.script[point(1)] = [.failure]
        let reports: Reports = Reports()
        let naming: VisitedPlaceNaming<String> = VisitedPlaceNaming<String>(
            ask: { (point: GeoPoint) in try geocoder.ask(point) },
            pace: {},
            isOnline: { true },
            waitAfterFailure: { false }
        )

        let ending = await naming.run([place(1), place(2)]) { (place, outcome) in
            reports.take(place, outcome)
        }

        XCTAssertEqual(ending, .cancelled)
        XCTAssertTrue(reports.order.isEmpty)
        XCTAssertEqual(geocoder.asked, [point(1)])
    }

    func testACancelledTaskStopsBeforeTheNextRequest() async {
        let geocoder: FakeGeocoder = FakeGeocoder()
        let reports: Reports = Reports()
        let task = Task { () -> VisitedPlaceNaming<String>.Ending in
            withUnsafeCurrentTask { (current: UnsafeCurrentTask?) in current?.cancel() }
            return await naming(geocoder).run([place(1), place(2)]) { (place, outcome) in
                reports.take(place, outcome)
            }
        }

        let ending = await task.value

        XCTAssertEqual(ending, .cancelled)
        XCTAssertTrue(geocoder.asked.isEmpty)
    }
}
