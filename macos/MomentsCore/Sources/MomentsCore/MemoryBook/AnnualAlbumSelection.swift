import Foundation

public struct AnnualAlbumSelection: Sendable {
    public let survivors: Set<String>
    private let reserveIDs: Set<String>
    private let months: [Int: [Candidate]]
    private let inspectedIDs: Set<String>

    public init(
        _ moments: [RecapMomentInput], stacks: [StackPhoto] = [], bursts: [String: String] = [:],
        looks: [String: CoverLook] = [:], couple: RecapCouplePeople = .init(), calendar: Calendar
    ) {
        let stackByID = Dictionary(stacks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = PhotoStackDetector().detect(stacks).stackIDByMember
        inspectedIDs = Set(looks.keys)
        var candidates: [Candidate] = [], reserve: [Candidate] = []
        for moment in moments where moment.isEligible {
            guard let date = moment.resolvedDay(in: calendar) else { continue }
            let quality = stackByID[moment.id]?.quality
            var look = looks[moment.id] ?? CoverLook()
            if look.sharpness == nil { look.sharpness = quality?.sharpness }
            if look.faceCount == 0, let quality, quality.faceCount > 0 {
                look.faceCount = quality.faceCount
                look.faceQuality = quality.faceQuality
                look.eyesOpen = quality.eyesOpen
            }
            let together = couple.containsBoth(moment.personIDs)
            let photo = CoverPhoto(id: moment.id, isFavorite: moment.isOwnFavorite,
                                   partnerFavorite: moment.isPartnerFavorite, hasMemory: moment.memoryCount > 0,
                                   ourPeople: together ? 2 : 0)
            let hearts = (moment.isOwnFavorite ? 1 : 0) + (moment.isPartnerFavorite ? 1 : 0)
            let priority = Priority(memories: moment.memoryCount, hearts: hearts, together: together,
                                    cover: moment.isChapterCover, inspected: looks[moment.id] != nil)
            let score = CoverRanking.score(photo: photo, look: look)
            let chapter = moment.chapterID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = Candidate(id: moment.id, month: date.month, day: date.day,
                                      chapter: chapter?.isEmpty == false ? chapter : nil,
                                      time: moment.captureDate ?? .distantFuture, priority: priority,
                                      score: score.isFinite ? score : 0, sharpness: look.sharpness,
                                      portrait: look.faceCount > 0 && look.faceQuality >= 0.45)
            if CoverRanking.effectiveIsUtility(photo: photo, look: look) {
                reserve.append(candidate)
            } else {
                candidates.append(candidate)
            }
        }

        var eligible: [Candidate] = []
        for month in Dictionary(grouping: candidates, by: \.month).values {
            let values = month.compactMap(\.sharpness).filter(\.isFinite).sorted()
            let median = values.isEmpty ? 0 : values[values.count / 2]
            let line = min(CoverRanking.blurMaximum, max(CoverRanking.blurMinimum, median * CoverRanking.blurShareOfMedian))
            for candidate in month {
                if let value = candidate.sharpness, value < (candidate.portrait ? CoverRanking.portraitBlurFloor : line) {
                    reserve.append(candidate)
                } else {
                    eligible.append(candidate)
                }
            }
        }

        // A burst can straddle midnight or the last day of a month. Resolve
        // both kinds of evidence once for the year, before applying any cap.
        var seenBursts = Set<String>(), seenStacks = Set<String>()
        var winners: [Candidate] = []
        var represented = Set<Int>()
        func admit(_ candidate: Candidate) {
            let burst = bursts[candidate.id].flatMap { $0.isEmpty ? nil : $0 }
            let stack = groups[candidate.id]
            if let burst, seenBursts.contains(burst) { return }
            if let stack, seenStacks.contains(stack) { return }
            if let burst { seenBursts.insert(burst) }
            if let stack { seenStacks.insert(stack) }
            winners.append(candidate)
            represented.insert(candidate.month)
        }
        for candidate in eligible.sorted(by: Candidate.better) { admit(candidate) }
        let ordinaryCount = winners.count
        // Rescue only empty months and never print a second frame from
        // a burst already represented elsewhere in the year.
        for candidate in reserve.sorted(by: Candidate.better) where !represented.contains(candidate.month) {
            admit(candidate)
        }
        reserveIDs = Set(winners.dropFirst(ordinaryCount).map(\.id))
        survivors = Set(winners.map(\.id))
        months = Dictionary(grouping: winners, by: \.month)
    }

    /// Each photo's place in its month's order, the best 0.
    public var ranks: [String: Int] {
        var result: [String: Int] = [:]
        for month in months.values {
            for (rank, candidate) in month.enumerated() { result[candidate.id] = rank }
        }
        return result
    }

    /// A month can need a reserve even when the year has a better cover.
    public func automaticCover(recap: String?, selected: [String]) -> String? {
        let onlyReserves = reserveIDs.count == survivors.count
        if let recap, survivors.contains(recap), onlyReserves || !reserveIDs.contains(recap) {
            return recap
        }
        return selected.first { survivors.contains($0) && (onlyReserves || !reserveIDs.contains($0)) }
    }

    /// Photos of one day, and of one chapter, that a month takes before it
    /// looks at its other days and chapters.
    static let photosPerDay = 2, photosPerChapter = 3

    /// The best photos first, at most `photosPerDay` of a day and
    /// `photosPerChapter` of a chapter. Only when the month has nothing else
    /// do the photos set aside fill the places left, again the best first.
    /// Break equal ranks by maximizing distance to the nearest chosen day.
    /// A smaller limit always picks a part of what a larger one picks.
    /// A few scans per pick, however many photos share a day or a rank.
    public func picks(month: Int, limit: Int = 5) -> [String] {
        guard limit > 0, var pool = months[month] else { return [] }
        var chosen: [Candidate] = [], setAside: [Candidate] = []
        var ofDay: [Int: Int] = [:], ofChapter: [String: Int] = [:]
        func take(spreading: Bool) {
            while let first = pool.first, chosen.count < limit {
                var best = 0, distance = -1
                if !chosen.isEmpty {
                    for i in pool.indices {
                        let candidate = pool[i]
                        guard candidate.priority == first.priority, candidate.score == first.score else { break }
                        let gap = chosen.reduce(Int.max) { min($0, abs(candidate.day - $1.day)) }
                        if gap > distance { best = i; distance = gap }
                    }
                }
                let pick = pool.remove(at: best)
                chosen.append(pick)
                guard spreading else { continue }
                ofDay[pick.day, default: 0] += 1
                let dayIsFull = ofDay[pick.day] == Self.photosPerDay
                var fullChapter: String?
                if let chapter = pick.chapter {
                    ofChapter[chapter, default: 0] += 1
                    if ofChapter[chapter] == Self.photosPerChapter { fullChapter = chapter }
                }
                guard dayIsFull || fullChapter != nil else { continue }
                // One pass per full day or chapter; both lists keep their order.
                var rest: [Candidate] = []
                for candidate in pool {
                    let full = dayIsFull && candidate.day == pick.day
                        || fullChapter != nil && candidate.chapter == fullChapter
                    if full { setAside.append(candidate) } else { rest.append(candidate) }
                }
                pool = rest
            }
        }
        take(spreading: true)
        if chosen.count < limit {
            pool = setAside.sorted(by: Candidate.better)
            take(spreading: false)
        }
        return chosen.sorted(by: Candidate.earlier).map(\.id)
    }

    /// The caller removes entries already printed or hidden by writing options.
    /// Retain collection order within the checked and unavailable groups.
    public func collectionPicks(_ ids: [String], limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var checked: [String] = [], unknown: [String] = []
        for id in ids where survivors.contains(id) {
            if inspectedIDs.contains(id) {
                checked.append(id)
                if checked.count == limit { break }
            } else if unknown.count < limit {
                unknown.append(id)
            }
        }
        return checked + unknown.prefix(limit - checked.count)
    }

    /// One shortlist and one bounded replacement pass. The injected reader
    /// returns nil for unavailable thumbnails. Even misses are tried only once.
    public static func inspected(
        _ candidates: [RecapMomentInput], stacks: [StackPhoto], bursts: [String: String],
        couple: RecapCouplePeople, calendar: Calendar, cover: String, collections: [[String]],
        monthLimit: Int, collectionLimit: Int, inspect: (String) async -> CoverLook?
    ) async -> Self? {
        var looks: [String: CoverLook] = [:]
        var attempted = Set(candidates.filter(\.isVideo).map(\.id))
        func rank() -> Self {
            Self(candidates, stacks: stacks, bursts: bursts, looks: looks, couple: couple, calendar: calendar)
        }
        func measure(_ ids: Set<String>) async {
            for id in ids.sorted() where attempted.insert(id).inserted {
                guard !Task.isCancelled else { return }
                looks[id] = await inspect(id)
            }
        }

        let initial = rank()
        var shortlist = Set((1...12).flatMap { initial.picks(month: $0, limit: CoverRanking.shortlistSize) })
        if initial.survivors.contains(cover) { shortlist.insert(cover) }
        await measure(shortlist)
        guard !Task.isCancelled else { return nil }
        let monthly = looks.isEmpty ? initial : rank()
        var used = Set<String>(), replacements = Set<String>()
        for month in 1...12 {
            used.formUnion(monthly.picks(month: month, limit: monthLimit))
            // Include promoted burst siblings and replacements for rejections.
            let next = monthly.picks(month: month, limit: CoverRanking.shortlistSize)
            replacements.formUnion(next.lazy.filter { !attempted.contains($0) }.prefix(max(0, monthLimit)))
        }
        // Inspect the actual overflow after monthly picks, with one spare
        // batch for unavailable or rejected images in each collection.
        for ids in collections {
            let pool = ids.lazy.filter { monthly.survivors.contains($0) && !used.contains($0) }
            let batch = Array(pool.prefix(max(0, collectionLimit) * 2))
            replacements.formUnion(batch)
            used.formUnion(batch.prefix(max(0, collectionLimit)))
        }
        let count = looks.count
        await measure(replacements)
        guard !Task.isCancelled else { return nil }
        return looks.count == count ? monthly : rank()
    }

    private struct Priority: Equatable, Sendable {
        let memories, hearts: Int
        let together, cover, inspected: Bool

        func precedes(_ other: Self) -> Bool {
            if memories != other.memories { return memories > other.memories }
            if hearts != other.hearts { return hearts > other.hearts }
            if together != other.together { return together }
            if cover != other.cover { return cover }
            // Within one tier an unknown score cannot beat a usable,
            // inspected photo just because its aesthetics were negative.
            return inspected && !other.inspected
        }
    }

    private struct Candidate: Sendable {
        let id: String
        let month, day: Int
        let chapter: String?
        let time: Date
        let priority: Priority
        let score: Double
        let sharpness: Double?
        let portrait: Bool

        static func earlier(_ a: Self, _ b: Self) -> Bool {
            if a.month != b.month { return a.month < b.month }
            if a.day != b.day { return a.day < b.day }
            return a.time == b.time ? a.id < b.id : a.time < b.time
        }

        static func better(_ a: Self, _ b: Self) -> Bool {
            if a.priority != b.priority { return a.priority.precedes(b.priority) }
            return a.score == b.score ? earlier(a, b) : a.score > b.score
        }
    }
}
