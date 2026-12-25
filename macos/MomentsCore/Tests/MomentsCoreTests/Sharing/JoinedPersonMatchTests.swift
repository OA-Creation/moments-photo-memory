import XCTest
@testable import MomentsCore

/// Who somebody who joined is among one's own people. The vectors are made up.
final class JoinedPersonMatchTests: XCTestCase {
    private typealias Candidate = JoinedPersonCandidate
    private let people = [
        Candidate(id: "lin", name: "小林"), Candidate(id: "anna", name: "Anna"),
        Candidate(id: "max", name: "Max"), Candidate(id: "jo", name: "Jo"),
    ]

    /// Each person looks along one axis of their own.
    private func vector(_ weights: [String: Float]) -> [Float] {
        let axes: [String] = ["lin", "anna", "max", "jo", "me", "hidden", "nameless", "sweet"]
        var vector: [Float] = axes.map { (axis: String) -> Float in weights[axis] ?? 0 }
        vector.append(0.01)
        return vector
    }
    private func face(_ weights: [String: Float], quality: Double = 0.9) -> FaceMatchObservation {
        FaceMatchObservation(quality: quality, embedding: vector(weights))
    }

    private func answer(
        account: String = "new", partner: String? = nil, link: String? = nil, name: String? = nil, face: FaceMatchObservation? = nil,
        extra: [Candidate] = [], matches: JoinedPersonMatches = JoinedPersonMatches()
    ) -> JoinedPersonAnswer {
        let all: [Candidate] = people + extra
        let prototypes: [BoundPersonPrototype] = all.map { (one: Candidate) -> BoundPersonPrototype in
            BoundPersonPrototype(personID: one.id, centroid: vector([one.id: 1]), sampleCount: 5, source: .confirmedPhotos)
        }
        return JoinedPersonAnswer(
            account: account, partnerAccount: partner, linkSentFrom: link, chosenName: name, face: face, people: all,
            prototypes: prototypes,
            matches: matches
        )
    }

    // MARK: The order

    func testTheLinkThenThePictureThenTheName() {
        XCTAssertEqual(answer(link: "max", name: "Anna", face: face(["lin": 1])), .matched(personID: "max", because: .link))
        XCTAssertEqual(answer(name: "Somebody", face: face(["lin": 1])), .matched(personID: "lin", because: .picture))
        XCTAssertEqual(answer(name: "小林", face: face(["lin": 1])), .matched(personID: "lin", because: .picture))
        XCTAssertEqual(answer(name: " ANNA "), .matched(personID: "anna", because: .name))
        // A picture without a usable face says nothing; the name still does.
        XCTAssertEqual(answer(name: "Anna", face: face(["lin": 1], quality: 0.2)), .matched(personID: "anna", because: .name))
        XCTAssertEqual(answer(), .ask(people: ["lin", "anna", "max"], mostSimilar: nil))
    }

    func testPictureAndNameThatPointToDifferentPeopleAsk() {
        XCTAssertEqual(answer(name: "Jo", face: face(["lin": 1, "max": 0.2])), .ask(people: ["lin", "jo", "max"], mostSimilar: "lin"))
        // Close to two others, so not clearly one of them, and not to the name.
        XCTAssertEqual(answer(name: "Jo", face: face(["lin": 1, "max": 0.98])), .ask(people: ["lin", "jo", "max"], mostSimilar: "lin"))
        // The name decides between two who look alike.
        XCTAssertEqual(answer(name: "Max", face: face(["lin": 1, "max": 0.98])), .matched(personID: "max", because: .name))
    }

    func testAnUnclearPictureOrNameAsksWithTheMostSimilarFirst() {
        XCTAssertEqual(answer(face: face(["max": 1, "lin": 0.98, "jo": 0.5])), .ask(people: ["max", "lin", "jo"], mostSimilar: "max"))
        XCTAssertEqual(answer(name: "Anna", extra: [Candidate(id: "anna2", name: "anna")]), .ask(people: ["anna", "anna2", "lin"], mostSimilar: nil))
        // Looks like nobody here, and the name is nobody's.
        guard case .ask = answer(name: "Somebody", face: face(["lin": 0.45, "anna": 0.45, "max": 0.45, "jo": 0.45, "me": 1])) else { return XCTFail() }
    }

    func testTodaysPartnerKeepsThePersonMarkedSo() {
        let sweet = Candidate(id: "sweet", name: "小雨", relation: .kind(.partner))
        XCTAssertEqual(answer(account: "p", partner: "p", name: "Anna", face: face(["lin": 1]), extra: [sweet]), .matched(personID: "sweet", because: .partner))
        // And is nobody else's, even before that match was noted.
        guard case .ask(let asked, _) = answer(partner: "p", name: "小雨", face: face(["sweet": 1]), extra: [sweet]) else { return XCTFail() }
        XCTAssertFalse(asked.contains("sweet"))
        guard case .ask = answer(partner: "p", link: "sweet", extra: [sweet]) else { return XCTFail() }

        // The mark counts, not a name that sounds like it.
        let old = Candidate(id: "old", name: "老婆")
        XCTAssertEqual(answer(account: "p", partner: "p", name: "Anna", extra: [old, sweet]), .matched(personID: "sweet", because: .partner))
        XCTAssertEqual(answer(account: "p", partner: "p", extra: [old]), .matched(personID: "old", because: .partner))
        // Marked but hidden: nobody else instead.
        let hidden = Candidate(id: "sweet", name: "小雨", relation: .kind(.partner), isHidden: true)
        guard case .ask(let others, _) = answer(account: "p", partner: "p", link: "max", name: "Anna", face: face(["anna": 1]), extra: [hidden]) else { return XCTFail() }
        XCTAssertFalse(others.contains("sweet"))

        // Marked after both the partner and a guest were matched by themselves.
        var matches = JoinedPersonMatches()
        matches.note("anna", for: "p", at: SyncFixtures.at(1))
        matches.note("sweet", for: "guest", at: SyncFixtures.at(9))
        XCTAssertEqual(answer(account: "p", partner: "p", extra: [sweet], matches: matches), .matched(personID: "sweet", because: .partner))
        matches.note("sweet", for: "p", at: SyncFixtures.at(2))
        XCTAssertEqual(answer(account: "p", partner: "p", extra: [sweet], matches: matches), .known(personID: "sweet"))
        guard case .ask(let left, _) = answer(account: "guest", partner: "p", name: "小雨", extra: [sweet], matches: matches) else { return XCTFail() }
        XCTAssertFalse(left.contains("sweet"))
        // By hand the partner is somebody else, and stays so.
        matches.choose("anna", for: "p", at: SyncFixtures.at(3))
        XCTAssertEqual(answer(account: "p", partner: "p", extra: [sweet], matches: matches), .known(personID: "anna"))
    }

    // MARK: Never proposed

    func testHiddenPeopleMeAndPeopleAlreadyMatchedAreNeverProposed() {
        var matches = JoinedPersonMatches()
        matches.choose("jo", for: "someone else", at: SyncFixtures.t0)
        let extra = [
            Candidate(id: "me", name: "Maple", relation: .kind(.me)), Candidate(id: "hidden", name: "Hidden", isHidden: true),
        ]
        for (id, name) in [("me", "Maple"), ("hidden", "Hidden"), ("jo", "Jo")] {
            // Each way that could lead to them, and the next best isn't taken instead.
            for result in [
                answer(link: id, extra: extra, matches: matches), answer(name: name, extra: extra, matches: matches),
                answer(face: face([id: 1, "lin": 0.6]), extra: extra, matches: matches),
                answer(name: name, face: face([id: 1]), extra: extra, matches: matches),
                answer(name: "小林", face: face([id: 1]), extra: extra, matches: matches),
            ] {
                guard case .ask(let asked, let similar) = result else { XCTFail("\(id): \(result)"); continue }
                XCTAssertTrue(Set(asked).isDisjoint(with: ["me", "hidden", "jo"]), id)
                XCTAssertFalse(["me", "hidden", "jo"].contains(similar ?? ""), id)
            }
        }
        // Someone named 「我」 is me without a relation too.
        guard case .ask(let asked, _) = answer(name: "我", extra: [Candidate(id: "me", name: "我")]) else { return XCTFail() }
        XCTAssertFalse(asked.contains("me"))
        // Without a name: asked about, not matched by itself.
        let nameless = [Candidate(id: "nameless", name: " ")]
        XCTAssertEqual(answer(face: face(["nameless": 1]), extra: nameless), .ask(people: ["nameless", "anna", "jo"], mostSimilar: "nameless"))
    }

    // MARK: Settled before

    func testWhatIsSettledIsNotWorkedOutAgain() {
        var matches = JoinedPersonMatches()
        XCTAssertTrue(matches.note("anna", for: "new", at: SyncFixtures.t0))
        XCTAssertEqual(answer(link: "max", matches: matches), .known(personID: "anna"))
        // Someone this device has not received yet.
        matches.note("later", for: "new", at: SyncFixtures.t0)
        XCTAssertEqual(answer(link: "max", matches: matches), .known(personID: "later"))
        // Hidden since: worked out again. By hand it stays all the same.
        let hidden = [Candidate(id: "hidden", name: "H", isHidden: true)]
        matches.note("hidden", for: "new", at: SyncFixtures.t0)
        XCTAssertEqual(answer(link: "max", extra: hidden, matches: matches), .matched(personID: "max", because: .link))
        matches.choose("hidden", for: "new", at: SyncFixtures.t0)
        XCTAssertEqual(answer(link: "max", extra: hidden, matches: matches), .known(personID: "hidden"))
        // None of mine: not asked again.
        matches.choose(nil, for: "new", at: SyncFixtures.t0)
        XCTAssertEqual(answer(link: "max", face: face(["lin": 1]), matches: matches), .known(personID: nil))
    }

    func testAQuestionClosedWithoutAnAnswerIsNoChoiceAndDoesNotComeBack() {
        var matches = JoinedPersonMatches()
        matches.markAsked("new")
        XCTAssertNil(matches.personID(for: "new"))
        XCTAssertEqual(answer(name: "Somebody", matches: matches), .unanswered)
        // A later picture or name may still match by itself, and a choice by hand works.
        XCTAssertEqual(answer(name: "Anna", matches: matches), .matched(personID: "anna", because: .name))
        XCTAssertTrue(matches.note("anna", for: "new", at: SyncFixtures.t0))
        // The other device, where nobody was asked, does not ask either.
        var other = JoinedPersonMatches()
        other.note("max", for: "new", at: SyncFixtures.at(5))
        let both = JoinedPersonMatches.merge(matches, other)
        XCTAssertEqual(both, .merge(other, matches))
        XCTAssertEqual(both.personID(for: "new"), "max")
        XCTAssertEqual(answer(extra: [Candidate(id: "x", name: "X")], matches: .merge(other, matches)), .known(personID: "max"))
        XCTAssertEqual(both.choices["new"]?.wasAsked, true)
    }

    // MARK: Between one's own devices

    func testWhenSharingEndsTheMatchGoesOnEveryDevice() {
        for person in ["anna", nil] {
            var mac = JoinedPersonMatches()
            mac.markAsked("new")
            mac.choose(person, for: "new", at: SyncFixtures.at(900))
            let offline = mac
            mac.end("new")
            let once = mac
            mac.end("new")
            XCTAssertEqual(mac, once)
            for merged in [JoinedPersonMatches.merge(mac, offline), .merge(offline, mac)] {
                XCTAssertNil(merged.personID(for: "new"))
                guard case .ask = answer(matches: merged) else { return XCTFail("asked anew") }
                // Joined again: matched anew, and the old choice stays gone.
                var again = merged
                XCTAssertTrue(again.note("max", for: "new", at: SyncFixtures.at(1)))
                XCTAssertEqual(JoinedPersonMatches.merge(again, offline).personID(for: "new"), "max")
                XCTAssertEqual(JoinedPersonMatches.merge(offline, again).personID(for: "new"), "max")
                XCTAssertEqual(JoinedPersonMatches.merge(again, mac).personID(for: "new"), "max")
            }
        }
    }

    func testAChoiceByHandWinsOnEveryDeviceInAnyOrder() {
        var hand = JoinedPersonMatches(), automatic = JoinedPersonMatches(), later = JoinedPersonMatches()
        hand.choose("anna", for: "new", at: SyncFixtures.at(1))
        automatic.note("max", for: "new", at: SyncFixtures.at(500))
        later.note("jo", for: "new", at: SyncFixtures.at(900))
        let orders: [[JoinedPersonMatches]] = [[hand, automatic, later], [automatic, hand, later], [later, automatic, hand], [automatic, later, hand]]
        for order in orders {
            var merged = JoinedPersonMatches()
            for one in order { merged = JoinedPersonMatches.merge(merged, one) }
            XCTAssertEqual(merged.personID(for: "new"), "anna")
        }
        XCTAssertFalse(hand.note("max", for: "new", at: SyncFixtures.at(900)))
        XCTAssertEqual(hand.personID(for: "new"), "anna")

        // Corrected on a device whose clock is behind.
        var corrected = hand
        corrected.choose("lin", for: "new", at: SyncFixtures.at(-300))
        XCTAssertEqual(JoinedPersonMatches.merge(hand, corrected).personID(for: "new"), "lin")
        XCTAssertEqual(JoinedPersonMatches.merge(corrected, hand).personID(for: "new"), "lin")
    }

    func testTwoAccountsNeverKeepOnePersonByThemselves() {
        var mac = JoinedPersonMatches(), phone = JoinedPersonMatches()
        mac.note("anna", for: "a", at: SyncFixtures.at(2))
        phone.note("anna", for: "b", at: SyncFixtures.at(1))
        var both = JoinedPersonMatches.merge(mac, phone)
        XCTAssertEqual(both.personID(for: "a"), "anna")
        XCTAssertNil(both.personID(for: "b"))
        guard case .ask(let asked, _) = answer(account: "b", name: "Anna", matches: both) else { return XCTFail() }
        XCTAssertFalse(asked.contains("anna"))
        both.choose("anna", for: "b", at: SyncFixtures.at(0))
        XCTAssertEqual(both.personID(for: "b"), "anna")
        XCTAssertNil(both.personID(for: "a"))
    }

    func testAnAutomaticMatchWorkedOutAgainReplacesOneFromAFastClock() {
        var fast = JoinedPersonMatches()
        fast.note("anna", for: "new", at: SyncFixtures.at(600))
        var again = fast
        again.note("max", for: "new", at: SyncFixtures.at(10))
        XCTAssertEqual(JoinedPersonMatches.merge(fast, again).personID(for: "new"), "max")
    }

    /// Through the merge the own zone uses, whichever side saved last.
    func testSyncKeepsAChoiceByHand() throws {
        func row(_ matches: JoinedPersonMatches, at seconds: Double) -> SyncRecord {
            var record = SyncRecord(type: .peopleGroup, id: JoinedPersonMatches.recordID)
            record.set("memberPersonIDs", matches.encoded())
            record.set("updatedAt", SyncFixtures.at(seconds))
            return record
        }
        var start = JoinedPersonMatches(), hand = JoinedPersonMatches(), automatic = JoinedPersonMatches()
        start.note("jo", for: "new", at: SyncFixtures.at(0))
        hand.choose("anna", for: "new", at: SyncFixtures.at(1))
        automatic.note("max", for: "new", at: SyncFixtures.at(500))
        automatic.note("lin", for: "other", at: SyncFixtures.at(500))
        let bases: [SyncRecord?] = [nil, row(start, at: 0), row(hand, at: 1), row(automatic, at: 1)]
        let times: [(Double, Double)] = [(1, 9), (9, 1)]
        for base in bases {
            for (first, second) in times {
                let sides: [(SyncRecord, SyncRecord)] = [
                    (row(hand, at: first), row(automatic, at: second)), (row(automatic, at: first), row(hand, at: second)),
                ]
                for (local, server) in sides {
                    let merged = SyncMerger.merge(base: base, local: local, server: server).merged
                    let matches = try XCTUnwrap(JoinedPersonMatches(encoded: merged.string("memberPersonIDs")))
                    XCTAssertEqual(matches.personID(for: "new"), "anna", "base \(base?.string("memberPersonIDs") ?? "none")")
                }
            }
        }
    }

    /// Three devices choose and match at random with clocks that differ, and
    /// pass what they know on in random order.
    func testDevicesAlwaysAgreeInTheEnd() throws {
        var random = SeededGenerator(seed: 20_261_225)
        for run in 0..<200 {
            var devices = Array(repeating: JoinedPersonMatches(), count: 3)
            var byHand = Set<String>(), ended = Set<String>()
            for _ in 0..<30 {
                let device = Int.random(in: 0..<3, using: &random), account = ["a", "b", "c"].randomElement(using: &random)!
                let person = people.randomElement(using: &random)!.id, date = SyncFixtures.at(Double(Int.random(in: 0..<20, using: &random)))
                switch Int.random(in: 0..<6, using: &random) {
                case 0:
                    devices[device].choose(Bool.random(using: &random) ? person : nil, for: account, at: date)
                    byHand.insert(account)
                case 1:
                    devices[device].markAsked(account)
                    if Int.random(in: 0..<6, using: &random) == 0 { devices[device].end(account); ended.insert(account) }
                case 2, 3: devices[device].note(person, for: account, at: date)
                default: devices[device] = .merge(devices[device], devices[Int.random(in: 0..<3, using: &random)])
                }
            }
            let orders: [[Int]] = [[0, 1, 2], [2, 1, 0], [1, 2, 0, 1]]
            let ends: [JoinedPersonMatches] = orders.map { (order: [Int]) -> JoinedPersonMatches in
                var merged = JoinedPersonMatches()
                for device in order { merged = JoinedPersonMatches.merge(merged, devices[device]) }
                return merged
            }
            XCTAssertEqual(ends[0], ends[1], "run \(run)")
            XCTAssertEqual(ends[0], ends[2], "run \(run)")
            // Where sharing never ended, a choice by hand is still there.
            var kept = Set<String>()
            for (account, choice) in ends[0].choices where choice.byHand && !ended.contains(account) { kept.insert(account) }
            XCTAssertEqual(kept, byHand.subtracting(ended), "run \(run)")
            XCTAssertEqual(JoinedPersonMatches(encoded: ends[0].encoded()), ends[0])
        }
        XCTAssertNil(JoinedPersonMatches(encoded: "{"))
        XCTAssertNil(JoinedPersonMatches(encoded: nil))
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    /// Not a multiple of the step below: the runs would then share one stream.
    init(seed: UInt64) { state = (seed &* 0xD134_2543_DE82_EF95) ^ (seed << 29) }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
