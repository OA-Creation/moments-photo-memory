import Foundation
@testable import MomentsCore

/// What a hold-out exam library holds, for the per-ingredient scores.
enum HoldoutIngredient: String, CaseIterable {
    case normalTrip = "normal-trip"
    case weekendTrip = "weekend-trip"
    case frequentPlace = "frequent-place"
    case frequentEdge = "frequent-edge"
    case frequentTwoVisits = "frequent-two-visits"
    case frequentAdjacent = "frequent-adjacent"
    case roadTrip = "road-trip"
    case longFarTrip = "long-far-trip"
    case longStay = "long-stay"
    case longStayOuting = "long-stay-outing"
    case slowTravel = "slow-travel"
    case shortDenseStay = "short-dense-stay"
    case shortSparseStay = "short-sparse-stay"
    case twoHomes = "two-homes"
    case movedHome = "moved-home"
    case layover = "layover"
    case gpslessBurst = "gpsless-burst"
}

/// One library of the hold-out exam with its answer key.
struct HoldoutExamLibrary {
    let place: SyntheticPlaceScenario
    let ingredients: Set<HoldoutIngredient>
    /// The homes of the library: one, two for a person with two homes, or the
    /// old and the new home of a person who moved.
    let homes: [GeoPoint]
    /// Where each photo that lost its location was taken (the place of its
    /// day, without the jitter a located photo gets), by photo id.
    let lostLocations: [String: GeoPoint]

    var scenario: SyntheticScenario { place.scenario }
    var isQuiet: Bool { scenario.truthTrips.isEmpty }
}

/// The hold-out exam (E5): randomized libraries of one to two years, written
/// from the owner's rules only, with no look at how `TripSegmenter` decides.
/// It replaces the sealed exam E4, whose generator was not kept, and follows
/// the rules as they stand since #195 and #203:
///
/// - Daily life: photos within 50 km of a home. Trips: time away from home.
/// - Frequent place: more than 50 km from home, 3+ separate visits within 12
///   months, each shorter than 21 days. Each visit is a trip and together
///   they are one frequent group. Exactly two visits: no group. A road trip
///   that spends one night there is one trip and no visit.
/// - A stay of 30 days or more in one city is living there, daily life,
///   whatever its photos (`livedThereDays`): long stays, slow travel and the
///   last leg of a long far trip when it reaches 30 days. Outings from such a
///   stay, 150+ km away, are trips.
/// - A stay of 3 to 4 weeks in one city is judged by its photos: photos on
///   most days and many a day is one trip; few photos is daily life.
/// - A single home day inside a trip leaves the trip one trip; that day's
///   photos are daily life.
/// - Photos without GPS share the truth of their day; a burst of 1–4 of them
///   on a home day is daily life.
/// - Two homes, alternating every 1–3 weeks: both are daily life.
/// - A person who moved: the old home stays home, so going back is no trip.
enum HoldoutExam {
    static let librariesPerSeed = 40
    static let examSeeds: [UInt64] = [5001, 5002, 5003]
    static let checkSeeds: [UInt64] = [5101, 5102, 5103]

    static func libraries(seed: UInt64) -> [HoldoutExamLibrary] {
        (0..<librariesPerSeed).map { (index: Int) -> HoldoutExamLibrary in
            var rng = SeededRandom(seed: seed &* 1_000 &+ UInt64(index) &+ 17)
            let name: String = "holdout-" + String(seed) + "-" + String(format: "%02d", index)
            var builder = HoldoutBuilder(name: name, rng: &rng)
            return builder.build()
        }
    }

    /// Public city coordinates for the homes.
    static let homeCities: [GeoPoint] = [
        GeoPoint(latitude: 35.68, longitude: 139.69), // Tokyo
        GeoPoint(latitude: -23.55, longitude: -46.63), // São Paulo
        GeoPoint(latitude: -33.92, longitude: 18.42), // Cape Town
        GeoPoint(latitude: 51.51, longitude: -0.13), // London
        GeoPoint(latitude: 49.28, longitude: -123.12), // Vancouver
        GeoPoint(latitude: 31.23, longitude: 121.47), // Shanghai
        GeoPoint(latitude: 19.43, longitude: -99.13), // Mexico City
        GeoPoint(latitude: 41.01, longitude: 28.98), // Istanbul
    ]

    /// The point `meters` from `start` towards `bearing` degrees.
    static func destination(from start: GeoPoint, bearing: Double, meters: Double) -> GeoPoint {
        let radians: Double = Double.pi / 180
        let angle: Double = meters / 6_371_000
        let theta: Double = bearing * radians
        let phi1: Double = start.latitude * radians
        let lambda1: Double = start.longitude * radians
        let sinPhi2: Double = sin(phi1) * cos(angle) + cos(phi1) * sin(angle) * cos(theta)
        let phi2: Double = asin(max(-1, min(1, sinPhi2)))
        let y: Double = sin(theta) * sin(angle) * cos(phi1)
        let x: Double = cos(angle) - sin(phi1) * sinPhi2
        let lambda2: Double = lambda1 + atan2(y, x)
        return GeoPoint(latitude: phi2 / radians, longitude: lambda2 / radians)
    }
}

/// How often someone takes photos at home and away.
private enum Photographer {
    case sparse, normal, heavy
}

/// One photo before it gets its id.
private struct HoldoutDraft {
    let day: Int
    let seconds: Int
    let coordinate: GeoPoint?
    let truthTrip: String?
    /// Where a photo without a location was taken.
    var lostLocation: GeoPoint?
}

/// Builds one library: a day plan first, then the photos of every day.
private struct HoldoutBuilder {
    let name: String
    var rng: SeededRandom
    let length: Int
    let photographer: Photographer
    let homePhotoDay: Double
    let gpsLoss: Double
    let home: GeoPoint

    /// What each day is: nil for a day at home, otherwise the place and the
    /// truth trip (nil for daily life away from the main home).
    var plan: [HoldoutDay?]
    /// Days kept free around reserved stretches, so trips are apart.
    var busy: [Bool]
    var ingredients: Set<HoldoutIngredient> = []
    var frequentGroups: [[String]] = []
    var homes: [GeoPoint]
    var secondHome: GeoPoint?
    var secondHomeWeeks: [Bool] = []
    var movedHome: (day: Int, home: GeoPoint)?
    var layoverDays: [Int] = []
    var burstDays: [Int] = []
    var tripCount = 0

    init(name: String, rng: inout SeededRandom) {
        self.name = name
        length = rng.int(in: 300...730)
        let kind: Double = rng.unit()
        if kind < 0.25 {
            photographer = .sparse
            homePhotoDay = rng.double(in: 0.03..<0.15)
        } else if kind < 0.75 {
            photographer = .normal
            homePhotoDay = rng.double(in: 0.2..<0.6)
        } else {
            photographer = .heavy
            homePhotoDay = rng.double(in: 0.7..<0.95)
        }
        gpsLoss = rng.double(in: 0..<0.5)
        home = HoldoutExam.homeCities[rng.int(in: 0...(HoldoutExam.homeCities.count - 1))]
        homes = [home]
        plan = [HoldoutDay?](repeating: nil, count: length)
        busy = [Bool](repeating: false, count: length)
        self.rng = rng
    }

    // MARK: Building

    mutating func build() -> HoldoutExamLibrary {
        // Who someone is decides the homes first.
        if rng.chance(0.15) {
            addTwoHomes()
        } else if rng.chance(0.2) {
            addMove()
        }
        if secondHome == nil {
            if rng.chance(0.25) { addLongStay() }
            if rng.chance(0.15) { addSlowTravel() }
        }
        if rng.chance(0.3) { addLongFarTrip() }
        if rng.chance(0.2) { addShortStay(dense: true) }
        if rng.chance(0.15) { addShortStay(dense: false) }
        var frequentPlace: GeoPoint?
        if rng.chance(0.45) { frequentPlace = addFrequentPlace() }
        if let frequentPlace, rng.chance(0.25) { addRoadTrip(through: frequentPlace) }
        let normalTrips: Int = rng.int(in: 0...5)
        let weekendIndex: Int? = normalTrips > 0 && rng.chance(0.3) ? rng.int(in: 0...(normalTrips - 1)) : nil
        for index in 0..<normalTrips {
            addNormalTrip(weekend: index == weekendIndex)
        }
        if rng.chance(0.3) { addLayover() }
        let drafts: [HoldoutDraft] = photos()
        let (scenario, lostLocations) = Self.scenario(name: name, drafts: drafts)
        let names: Set<String> = Set(scenario.truthTrips.compactMap { (trip: [String]) -> String? in
            scenario.photos.first { (photo: SyntheticPhoto) -> Bool in photo.id == trip.first }?.truthTrip
        })
        // A visit whose photos all lost the day (no photo day) is no visit.
        let groups: [[String]] = frequentGroups
            .map { (group: [String]) -> [String] in group.filter { (trip: String) -> Bool in names.contains(trip) } }
            .filter { (group: [String]) -> Bool in group.count >= 3 }
        return HoldoutExamLibrary(
            place: SyntheticPlaceScenario(scenario: scenario, frequentGroups: groups),
            ingredients: ingredients,
            homes: homes,
            lostLocations: lostLocations
        )
    }

    /// The home on `day`: the second home in its weeks, the new home after a move.
    func homeOn(_ day: Int) -> GeoPoint {
        if let movedHome, day >= movedHome.day { return movedHome.home }
        if let secondHome, secondHomeWeeks.indices.contains(day / 7), secondHomeWeeks[day / 7] { return secondHome }
        return home
    }

    // MARK: Reserving days

    /// A free stretch of `days` days, with `margin` free days on either side,
    /// starting within `range`. Nil when none is found.
    mutating func reserve(_ days: Int, margin: Int = 3, in range: ClosedRange<Int>? = nil, weekday: Int? = nil) -> Int? {
        let lowest: Int = max(margin, range?.lowerBound ?? margin)
        let highest: Int = min(length - days - margin, range?.upperBound ?? (length - days - margin))
        guard lowest <= highest else { return nil }
        for _ in 0..<200 {
            var start: Int = rng.int(in: lowest...highest)
            if let weekday {
                start += (weekday - start % 7 + 7) % 7
                guard start <= highest else { continue }
            }
            let from: Int = start - margin
            let to: Int = start + days + margin
            guard from >= 0, to <= length else { continue }
            if (from..<to).allSatisfy({ (day: Int) -> Bool in !busy[day] }) {
                for day in start..<(start + days) { busy[day] = true }
                return start
            }
        }
        return nil
    }

    /// A place `minimum`–`maximum` km from home, at least `clear` km from every home.
    mutating func place(km minimum: Double, _ maximum: Double, from origin: GeoPoint? = nil, clear: Double = 0) -> GeoPoint {
        let centre: GeoPoint = origin ?? home
        var candidate: GeoPoint = centre
        for _ in 0..<60 {
            let bearing: Double = rng.double(in: 0..<360)
            let meters: Double = rng.double(in: minimum..<maximum) * 1_000
            candidate = HoldoutExam.destination(from: centre, bearing: bearing, meters: meters)
            let clearOfHomes: Bool = homes.allSatisfy { (known: GeoPoint) -> Bool in
                known.distance(to: candidate) > max(clear, 60) * 1_000
            }
            if clearOfHomes { return candidate }
        }
        return candidate
    }

    mutating func nextTripName(_ prefix: String) -> String {
        tripCount += 1
        return prefix + "-" + String(tripCount)
    }

    // MARK: Ingredients

    mutating func addTwoHomes() {
        let other: GeoPoint = place(km: 120, 600)
        secondHome = other
        homes.append(other)
        var weeks: [Bool] = []
        var atSecond = false
        while weeks.count * 7 < length + 7 {
            let stretch: Int = rng.int(in: 1...3)
            for _ in 0..<stretch { weeks.append(atSecond) }
            atSecond.toggle()
        }
        secondHomeWeeks = weeks
        ingredients.insert(.twoHomes)
    }

    mutating func addMove() {
        let newHome: GeoPoint = place(km: 300, 3_000)
        let day: Int = rng.int(in: 120...(length - 120))
        movedHome = (day: day, home: newHome)
        homes.append(newHome)
        ingredients.insert(.movedHome)
        // Going back to the old home for a few days is no trip.
        let visits: Int = rng.int(in: 0...2)
        for _ in 0..<visits {
            let days: Int = rng.int(in: 3...10)
            guard let start = reserve(days, in: (day + 14)...(length - 1)) else { continue }
            for offset in 0..<days {
                plan[start + offset] = HoldoutDay(place: home, trip: nil, photoDay: tripPhotoDay, perDay: tripPerDay)
            }
        }
    }

    mutating func addLongStay() {
        let days: Int = rng.int(in: 60...120)
        guard let start = reserve(days, margin: 7) else { return }
        let city: GeoPoint = place(km: 300, 9_000, clear: 300)
        let weekdayRate: Double = rng.double(in: 0.08..<0.2)
        let weekendRate: Double = rng.double(in: 0.68..<0.9)
        for offset in 0..<days {
            let day: Int = start + offset
            let weekend: Bool = day % 7 == 0 || day % 7 == 6
            plan[day] = HoldoutDay(place: city, trip: nil, photoDay: weekend ? weekendRate : weekdayRate, perDay: 1...4)
        }
        ingredients.insert(.longStay)
        // Outings from the stay, 150+ km from the stay city.
        let outings: Int = rng.int(in: 0...3)
        for _ in 0..<outings {
            let length: Int = rng.int(in: 2...4)
            guard let first = reserveInside(start + 3, start + days - 4 - length, length: length) else { continue }
            let outing: GeoPoint = place(km: 150, 800, from: city, clear: 300)
            let trip: String = nextTripName("outing")
            for offset in 0..<length {
                plan[first + offset] = HoldoutDay(place: outing, trip: trip, photoDay: 1, perDay: tripPerDay)
            }
            ingredients.insert(.longStayOuting)
        }
    }

    /// Days inside a stay already planned: they must sit between stay days.
    mutating func reserveInside(_ lowest: Int, _ highest: Int, length: Int) -> Int? {
        guard lowest <= highest else { return nil }
        for _ in 0..<60 {
            let start: Int = rng.int(in: lowest...highest)
            let from: Int = start - 3
            let to: Int = start + length + 3
            let free: Bool = (from..<to).allSatisfy { (day: Int) -> Bool in plan[day]?.trip == nil }
            if free { return start }
        }
        return nil
    }

    mutating func addSlowTravel() {
        let days: Int = rng.int(in: 60...120)
        guard let start = reserve(days, margin: 7) else { return }
        let city: GeoPoint = place(km: 300, 12_000, clear: 300)
        let rate: Double = rng.double(in: 0.85..<0.97)
        for offset in 0..<days {
            plan[start + offset] = HoldoutDay(place: city, trip: nil, photoDay: rate, perDay: 8...20)
        }
        ingredients.insert(.slowTravel)
    }

    /// 3 to 4 weeks in one city: one trip when photographed densely, daily
    /// life when photographed sparsely.
    mutating func addShortStay(dense: Bool) {
        let days: Int = rng.int(in: 22...29)
        guard let start = reserve(days, margin: 5) else { return }
        let city: GeoPoint = place(km: 300, 9_000, clear: 300)
        let trip: String? = dense ? nextTripName("short-stay") : nil
        for offset in 0..<days {
            let day: Int = start + offset
            let weekend: Bool = day % 7 == 0 || day % 7 == 6
            let edgeDay: Bool = offset == 0 || offset == days - 1
            let photoDay: Double = edgeDay ? 1 : (dense ? 0.92 : (weekend ? 0.7 : 0.15))
            let perDay: ClosedRange<Int> = dense ? 8...20 : 1...3
            plan[day] = HoldoutDay(place: city, trip: trip, photoDay: photoDay, perDay: perDay)
        }
        ingredients.insert(dense ? .shortDenseStay : .shortSparseStay)
    }

    /// Moving first through a few cities, then one city. The whole of it is
    /// one trip, unless the last city reaches 30 days: then that is living
    /// there and only the moving part is the trip.
    mutating func addLongFarTrip() {
        let moving: Int = rng.int(in: 5...14)
        // The last leg stays clear of the 30-day line: a leg photographed on
        // most but not all days must not be judged by a missing first day.
        let staying: Int = rng.chance(0.5) ? rng.int(in: 10...25) : rng.int(in: 34...45)
        let days: Int = moving + staying
        guard let start = reserve(days, margin: 5) else { return }
        let trip: String = nextTripName("long-far")
        let cities: Int = rng.int(in: 2...4)
        var city: GeoPoint = place(km: 1_000, 12_000, clear: 400)
        var cityDays: Int = 0
        let perCity: Int = max(1, moving / cities)
        for offset in 0..<moving {
            if offset > 0 && cityDays >= perCity {
                city = place(km: 150, 700, from: city, clear: 400)
                cityDays = 0
            }
            plan[start + offset] = HoldoutDay(place: city, trip: trip, photoDay: 0.95, perDay: 6...20)
            cityDays += 1
        }
        let last: GeoPoint = place(km: 200, 800, from: city, clear: 400)
        let lastTrip: String? = staying >= 30 ? nil : trip
        for offset in 0..<staying {
            let edgeDay: Bool = offset == 0 || offset == staying - 1
            plan[start + moving + offset] = HoldoutDay(place: last, trip: lastTrip, photoDay: edgeDay ? 1 : 0.9, perDay: 6...20)
        }
        ingredients.insert(.longFarTrip)
    }

    mutating func addFrequentPlace() -> GeoPoint? {
        let edge: Bool = rng.chance(0.2)
        let city: GeoPoint = edge ? place(km: 56, 80, clear: 55) : place(km: 80, 400, clear: 55)
        let twoVisits: Bool = rng.chance(0.25)
        let visits: Int = twoVisits ? 2 : rng.int(in: 3...8)
        let windowLength: Int = min(length - 10, rng.int(in: 150...330))
        let windowStart: Int = rng.int(in: 5...(length - windowLength - 5))
        var placed: [(start: Int, trip: String)] = []
        for _ in 0..<visits {
            let days: Int = rng.int(in: 1...6)
            guard let start = reserve(days, margin: 3, in: windowStart...(windowStart + windowLength - days)) else { continue }
            let trip: String = nextTripName("frequent")
            for offset in 0..<days {
                plan[start + offset] = HoldoutDay(place: city, trip: trip, photoDay: 0.95, perDay: tripPerDay)
            }
            placed.append((start: start, trip: trip))
        }
        // Visits in date order, the order the answer key uses.
        placed.sort { (left: (start: Int, trip: String), right: (start: Int, trip: String)) -> Bool in left.start < right.start }
        let ordered: [String] = placed.map { (entry: (start: Int, trip: String)) -> String in entry.trip }
        if ordered.count >= 3 {
            frequentGroups.append(ordered)
            ingredients.insert(edge ? .frequentEdge : .frequentPlace)
        } else if ordered.count == 2 {
            ingredients.insert(.frequentTwoVisits)
        }
        // One visit right next to a normal trip, 0–2 days apart.
        if ordered.count >= 3, rng.chance(0.3) {
            let visit: Int = placed[rng.int(in: 0...(placed.count - 1))].start
            addAdjacentTrip(before: visit)
        }
        return city
    }

    /// A normal trip that ends 0–2 days before the visit on `day`.
    mutating func addAdjacentTrip(before day: Int) {
        let days: Int = rng.int(in: 2...6)
        let gap: Int = rng.int(in: 0...2)
        let start: Int = day - gap - days
        guard start >= 4 else { return }
        let range: Range<Int> = (start - 3)..<(day - gap)
        guard range.allSatisfy({ (index: Int) -> Bool in !busy[index] }) else { return }
        let city: GeoPoint = place(km: 600, 6_000, clear: 300)
        let trip: String = nextTripName("trip")
        for offset in 0..<days {
            busy[start + offset] = true
            plan[start + offset] = HoldoutDay(place: city, trip: trip, photoDay: 1, perDay: tripPerDay)
        }
        ingredients.insert(.frequentAdjacent)
        ingredients.insert(.normalTrip)
    }

    /// A road trip of 4–8 days that spends one night at the frequent place.
    mutating func addRoadTrip(through frequent: GeoPoint) {
        let days: Int = rng.int(in: 4...8)
        guard let start = reserve(days, margin: 4) else { return }
        let trip: String = nextTripName("road-trip")
        let night: Int = rng.int(in: 1...(days - 2))
        var stop: GeoPoint = place(km: 150, 300, from: frequent, clear: 120)
        for offset in 0..<days {
            if offset == night {
                plan[start + offset] = HoldoutDay(place: frequent, trip: trip, photoDay: 1, perDay: tripPerDay)
                stop = place(km: 150, 300, from: frequent, clear: 120)
                continue
            }
            plan[start + offset] = HoldoutDay(place: stop, trip: trip, photoDay: 1, perDay: tripPerDay)
        }
        ingredients.insert(.roadTrip)
    }

    mutating func addNormalTrip(weekend: Bool) {
        if weekend {
            let days: Int = rng.int(in: 1...2)
            guard let start = reserve(days, margin: 3, weekday: 6) else { return }
            let city: GeoPoint = place(km: 60, 200, clear: 60)
            let trip: String = nextTripName("weekend")
            for offset in 0..<days {
                plan[start + offset] = HoldoutDay(place: city, trip: trip, photoDay: 1, perDay: tripPerDay)
            }
            ingredients.insert(.weekendTrip)
            return
        }
        let days: Int = rng.int(in: 1...21)
        guard let start = reserve(days, margin: 3) else { return }
        let trip: String = nextTripName("trip")
        let cities: Int = min(rng.int(in: 1...4), max(1, days / 2))
        var city: GeoPoint = place(km: 300, 12_000, clear: 300)
        let perCity: Int = max(1, days / cities)
        var cityDays = 0
        for offset in 0..<days {
            if offset > 0 && cityDays >= perCity {
                city = place(km: 100, 600, from: city, clear: 300)
                cityDays = 0
            }
            plan[start + offset] = HoldoutDay(place: city, trip: trip, photoDay: 1, perDay: tripPerDay)
            cityDays += 1
        }
        ingredients.insert(.normalTrip)
    }

    /// One home day inside a trip of 8 days or more.
    mutating func addLayover() {
        var candidates: [(start: Int, length: Int)] = []
        var day = 0
        while day < length {
            guard let trip = plan[day]?.trip, trip.hasPrefix("trip-") else { day += 1; continue }
            var end: Int = day
            while end + 1 < length && plan[end + 1]?.trip == trip { end += 1 }
            if end - day + 1 >= 8 { candidates.append((start: day, length: end - day + 1)) }
            day = end + 1
        }
        guard !candidates.isEmpty else { return }
        let chosen = candidates[rng.int(in: 0...(candidates.count - 1))]
        let layover: Int = chosen.start + rng.int(in: 3...(chosen.length - 4))
        plan[layover] = nil
        layoverDays.append(layover)
        ingredients.insert(.layover)
    }

    // MARK: Photos

    var tripPhotoDay: Double { 1 }

    var tripPerDay: ClosedRange<Int> {
        switch photographer {
        case .sparse: return 2...8
        case .normal: return 4...20
        case .heavy: return 10...40
        }
    }

    var homePerDay: ClosedRange<Int> {
        switch photographer {
        case .sparse: return 1...4
        case .normal: return 1...8
        case .heavy: return 5...40
        }
    }

    mutating func photos() -> [HoldoutDraft] {
        var drafts: [HoldoutDraft] = []
        var lastTripEnd: Int?
        var burstPending = false
        for day in 0..<length {
            if let planned = plan[day] {
                let photoDay: Bool = rng.chance(planned.photoDay)
                guard photoDay else { continue }
                let count: Int = rng.int(in: planned.perDay)
                for _ in 0..<count {
                    drafts.append(draft(day: day, at: planned.place, jitterKm: 8, trip: planned.trip))
                }
                if planned.trip != nil { lastTripEnd = day }
                continue
            }
            let layover: Bool = layoverDays.contains(day)
            let at: GeoPoint = homeOn(day)
            // A burst without GPS on a home day soon after a trip.
            if !burstPending, let end = lastTripEnd, day - end >= 1, day - end <= 3, rng.chance(0.3) {
                burstPending = true
                let located: Int = rng.int(in: 1...3)
                for _ in 0..<located {
                    drafts.append(HoldoutDraft(day: day, seconds: rng.int(in: 8...10) * 3_600, coordinate: jittered(at, km: 5), truthTrip: nil))
                }
                let burst: Int = rng.int(in: 1...4)
                let second: Int = rng.int(in: 11...13) * 3_600
                for index in 0..<burst {
                    drafts.append(HoldoutDraft(day: day, seconds: second + index * 7, coordinate: nil, truthTrip: nil, lostLocation: at))
                }
                burstDays.append(day)
                ingredients.insert(.gpslessBurst)
                continue
            }
            guard layover || rng.chance(homePhotoDay) else { continue }
            let count: Int = rng.int(in: homePerDay)
            for _ in 0..<count {
                drafts.append(draft(day: day, at: at, jitterKm: 8, trip: nil))
            }
        }
        return drafts
    }

    mutating func draft(day: Int, at place: GeoPoint, jitterKm: Double, trip: String?) -> HoldoutDraft {
        let seconds: Int = rng.int(in: (7 * 3_600)...(22 * 3_600))
        let coordinate: GeoPoint? = rng.chance(gpsLoss) ? nil : jittered(place, km: jitterKm)
        return HoldoutDraft(day: day, seconds: seconds, coordinate: coordinate, truthTrip: trip, lostLocation: coordinate == nil ? place : nil)
    }

    mutating func jittered(_ point: GeoPoint, km: Double) -> GeoPoint {
        HoldoutExam.destination(from: point, bearing: rng.double(in: 0..<360), meters: rng.double(in: 0..<km) * 1_000)
    }

    static func scenario(name: String, drafts: [HoldoutDraft]) -> (SyntheticScenario, [String: GeoPoint]) {
        let ordered: [HoldoutDraft] = drafts.enumerated()
            .sorted { (left: (offset: Int, element: HoldoutDraft), right: (offset: Int, element: HoldoutDraft)) -> Bool in
                let leftTime: Int = left.element.day * 86_400 + left.element.seconds
                let rightTime: Int = right.element.day * 86_400 + right.element.seconds
                return leftTime == rightTime ? left.offset < right.offset : leftTime < rightTime
            }
            .map { (entry: (offset: Int, element: HoldoutDraft)) -> HoldoutDraft in entry.element }
        var photos: [SyntheticPhoto] = []
        var lostLocations: [String: GeoPoint] = [:]
        photos.reserveCapacity(ordered.count)
        for (index, draft) in ordered.enumerated() {
            let offset: TimeInterval = TimeInterval(draft.day * 86_400 + draft.seconds)
            let id: String = String(format: "%@-%05d", name, index)
            if draft.coordinate == nil, let lostLocation: GeoPoint = draft.lostLocation { lostLocations[id] = lostLocation }
            photos.append(SyntheticPhoto(
                id: id,
                date: SyntheticLibrary.baseDate.addingTimeInterval(offset),
                coordinate: draft.coordinate,
                perceptualHash: UInt64(index),
                truthTrip: draft.truthTrip,
                truthStack: nil
            ))
        }
        return (SyntheticScenario(name: name, photos: photos), lostLocations)
    }
}

/// One planned day away from the main home.
private struct HoldoutDay {
    let place: GeoPoint
    let trip: String?
    let photoDay: Double
    let perDay: ClosedRange<Int>
}
