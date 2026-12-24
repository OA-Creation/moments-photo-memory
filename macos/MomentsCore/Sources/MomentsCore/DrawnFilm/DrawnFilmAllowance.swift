// high-risk: money: decides whether one more request may be paid for without asking the person
import Foundation

/// What one press may cost: no more than the page said. Each request is told
/// how long its answer may get, so even the longest one stays within what is
/// left; when too little is left, the film stops and the person decides.
/// Coming back to the app is no press: the film goes on with what is left.
public final class DrawnFilmAllowance: @unchecked Sendable {
    /// Requests for a service whose price nobody knows; the trial films took two or three.
    static let requests = 4
    /// An answer cut shorter than this is money for nothing: a film begins
    /// with its figures, which take the most writing.
    static let leastDrawing = 16_000
    static let leastChanging = 6_000
    /// More than a picture of a film's size counts for.
    static let pictureTokens = 1_600

    private let price: (input: Double, output: Double)?
    private let lock = NSLock()
    private var left: Double
    private var requestsLeft = DrawnFilmAllowance.requests

    /// `said`: the upper number the page showed, when it showed one.
    public init(endpoint: AIEndpoint, films: [DrawnFilmShelf.Making], said: Double? = nil) {
        price = DrawnFilmPrice.price(of: endpoint)
        let most: Double = DrawnFilmPrice.range(endpoint: endpoint, films: films)?.upperBound ?? 0
        // The page writes tens of cents: never more than it shows.
        left = (min(most, said ?? most) * 10).rounded(.down) / 10
    }

    /// Only the number of requests holds here, so even one that failed
    /// before its first word counts: it may have thought, and been paid, for
    /// minutes. (A setting refused at once and left out is still one request.)
    var countsEveryRequest: Bool { price == nil }

    /// How long the answer to this request may get; nil when it may not be sent.
    func longestAnswer(to request: DrawnFilmRequest, atLeast least: Int) -> Int? {
        lock.withLock {
            guard let price else { return requestsLeft > 0 ? DrawnFilmRequest.longestAnswer : nil }
            let rest: Double = left * 1_000_000 - Double(Self.tokens(in: request)) * price.input
            let longest = Int(max(0, min(Double(DrawnFilmRequest.longestAnswer), rest / price.output)))
            return longest >= least ? longest : nil
        }
    }

    /// `isCounted`: the service told at the end what the answer used. One
    /// that broke off may have cost all it was allowed to.
    func spend(_ request: DrawnFilmRequest, used: AIUsage, isCounted: Bool) {
        lock.withLock {
            requestsLeft -= 1
            guard let price else { return }
            let most = AIUsage(input: Self.tokens(in: request), output: request.longest)
            let usage: AIUsage = isCounted && used.output > 0 ? used : AIUsage(input: max(most.input, used.input), output: max(most.output, used.output))
            left -= (Double(usage.input) * price.input + Double(usage.output) * price.output) / 1_000_000
        }
    }

    /// Rather too many than too few: half a token for a byte is more than
    /// Chinese or code takes.
    static func tokens(in request: DrawnFilmRequest) -> Int {
        request.turns.flatMap(\.parts).reduce(request.system.utf8.count / 2 + 100) { sum, part in
            switch part {
            case .text(let text): sum + text.utf8.count / 2
            case .picture: sum + pictureTokens
            }
        }
    }
}
