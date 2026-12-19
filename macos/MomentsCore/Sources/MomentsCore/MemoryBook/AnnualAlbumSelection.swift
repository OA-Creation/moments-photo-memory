import Foundation

public struct AnnualAlbumSelection: Sendable {
    public let survivors: Set<String>
    private let months: [Int: [Candidate]]

    public init(
        _ moments: [RecapMomentInput], stacks: [StackPhoto] = [], bursts: [String: String] = [:],
        looks: [String: CoverLook] = [:], couple: RecapCouplePeople = .init(), calendar: Calendar
    ) {
        let stackByID = Dictionary(stacks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = PhotoStackDetector().detect(stacks).stackIDByMember
        var candidates: [Candidate] = []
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
            guard !CoverRanking.effectiveIsUtility(photo: photo, look: look) else { continue }
            let hearts = (moment.isOwnFavorite ? 1 : 0) + (moment.isPartnerFavorite ? 1 : 0)
            // Lexicographic priority: each level outweighs all lower levels.
            let priority = [moment.isVideo ? 0 : 1, moment.memoryCount, hearts, together ? 1 : 0,
                            moment.isChapterCover ? 1 : 0, min(3, moment.totalReplyCount)]
            let score = CoverRanking.score(photo: photo, look: look)
            candidates.append(Candidate(id: moment.id, month: date.month, day: date.day,
                                        time: moment.captureDate ?? .distantFuture, priority: priority,
                                        score: score.isFinite ? score : 0, look: look))
        }

        var eligible: [Candidate] = []
        for month in Dictionary(grouping: candidates, by: \.month).values {
            let values = month.compactMap(\.look.sharpness).filter(\.isFinite).sorted()
            let median = values.isEmpty ? 0 : values[values.count / 2]
            let line = min(CoverRanking.blurMaximum, max(CoverRanking.blurMinimum, median * CoverRanking.blurShareOfMedian))
            for candidate in month {
                let look = candidate.look
                let portrait = look.faceCount > 0 && look.faceQuality >= 0.45
                if let value = look.sharpness, value < (portrait ? CoverRanking.portraitBlurFloor : line) { continue }
                eligible.append(candidate)
            }
        }

        // A burst can straddle midnight or the last day of a month. Resolve
        // both kinds of evidence once for the year, before applying any cap.
        var seenBursts = Set<String>(), seenStacks = Set<String>()
        var winners: [Candidate] = []
        for candidate in eligible.sorted(by: Candidate.better) {
            let burst = bursts[candidate.id].flatMap { $0.isEmpty ? nil : $0 }
            let stack = groups[candidate.id]
            if let burst, seenBursts.contains(burst) { continue }
            if let stack, seenStacks.contains(stack) { continue }
            if let burst { seenBursts.insert(burst) }
            if let stack { seenStacks.insert(stack) }
            winners.append(candidate)
        }
        survivors = Set(winners.map(\.id))
        months = Dictionary(grouping: winners, by: \.month)
    }

    /// Break equal ranks by maximizing distance to the nearest chosen day.
    /// At most five scans for a default month, even for a single large tie.
    public func picks(month: Int, limit: Int = 5) -> [String] {
        guard limit > 0, var pool = months[month] else { return [] }
        var chosen: [Candidate] = []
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
            chosen.append(pool.remove(at: best))
        }
        return chosen.sorted(by: Candidate.earlier).map(\.id)
    }

    private struct Candidate: Sendable {
        let id: String
        let month, day: Int
        let time: Date
        let priority: [Int]
        let score: Double
        let look: CoverLook

        static func earlier(_ a: Self, _ b: Self) -> Bool {
            if a.month != b.month { return a.month < b.month }
            if a.day != b.day { return a.day < b.day }
            return a.time == b.time ? a.id < b.id : a.time < b.time
        }

        static func better(_ a: Self, _ b: Self) -> Bool {
            if a.priority != b.priority { return b.priority.lexicographicallyPrecedes(a.priority) }
            return a.score == b.score ? earlier(a, b) : a.score > b.score
        }
    }
}
