import Foundation

/// Who is waiting for an AI service's answer.
public enum AIPriority: Sendable {
    /// A person who just did something: Settings' connection test, a memory
    /// just written. Never waits for a lane.
    case person
    /// Work that goes on by itself: chapter kinds, chapter covers, kept words
    /// tried again.
    case background
}

/// How many requests one AI service is sent at once, and the background
/// requests waiting in line for a lane, oldest first (the throttling plan the
/// owner chose on 12-06):
///
/// - 20 lanes to start. Background work uses all but two, which stay free for
///   what a person is waiting on; a person's request never waits.
/// - Until the service has answered once (first asked, set up anew, or after
///   a failure only the person can put right, or no way to it), background
///   requests go one at a time: a wrong key costs one request, not one for
///   each lane.
/// - Every background lane busy for a minute, with no slow-down that minute: a
///   quarter more (at least one, once a minute), up to 64. A service the work
///   doesn't fill is never sent more.
/// - The service asks to slow down (too many requests, too busy): half the
///   lanes (at least one), once for all the requests that were out together,
///   and background requests wait as long as it asked, or 10 seconds doubling
///   to 5 minutes when it named no time. Those let go after the wait spread
///   over a moment, so they don't all meet the same refusal again.
/// - What was learned is used for a day, then the service starts over.
///
/// A value that `AIThrottle` tells the time, so every rule is tested without
/// a clock.
public struct AILanes: Equatable, Sendable {
    public typealias Ticket = UInt64

    /// Lanes a service starts with, and comes back to after a day.
    public static let start = 20
    public static let most = 64
    /// Lanes background work leaves for a person's requests.
    public static let forPeople = 2
    /// How long what was learned about a service is used.
    public static let kept: TimeInterval = 24 * 60 * 60
    /// How long every background lane must be busy, with no slow-down,
    /// before there are more.
    public static let growAfter: TimeInterval = 60
    /// The longest wait when the service names none.
    public static let longestQuietWait: TimeInterval = 5 * 60
    /// The pause after which the line is let go at once: longer ones spread
    /// it over a fifth of the pause, up to `longestSpread`.
    public static let longestSpread: TimeInterval = 5

    /// Lanes for this service now.
    public private(set) var lanes: Int
    /// The service answered since it was first asked, set up anew, or last
    /// failed in a way only the person can put right; until then background
    /// requests go one at a time.
    public private(set) var proven = false
    /// When `lanes` was learned; nil while it is the start.
    public private(set) var learnedAt: Date?
    /// Requests out now.
    public private(set) var background = 0
    public private(set) var person = 0
    /// Background requests waiting for a lane: those going again after a
    /// slow-down or the service's trouble first, then the rest, oldest first.
    public var line: [Ticket] { again + fresh }
    private var again: [Ticket] = []
    private var fresh: [Ticket] = []
    /// Background requests wait until then: the service asked to slow down.
    public private(set) var pausedUntil: Date?
    /// How long the last pause was.
    public private(set) var lastPause: TimeInterval = 0
    /// Slow-downs since the last answer, counting the requests out together
    /// once: the wait doubles with each when the service names none.
    public private(set) var slowDowns = 0
    /// Asked to slow down again while down to one lane: the plain "too many
    /// requests" words, rather than a word that it slowed down.
    public private(set) var refusedAtOneLane = false
    /// Since when every background lane has been busy.
    private var fullSince: Date?
    /// The last halving or growth: a slow-down for a request sent before it
    /// was counted in it already.
    private var changedAt: Date = .distantPast
    /// The last slow-down.
    private var slowedAt: Date?
    /// The setup now, counted up each time it starts over: a request asked
    /// under an earlier one (sent with the key it was asked with) says
    /// nothing of the setup now.
    public private(set) var setup = 0

    /// A service first asked: the lanes learned for it within a day, or the
    /// start.
    public init(now: Date, learned: Int? = nil, learnedAt: Date? = nil) {
        if let learned, let learnedAt, now.timeIntervalSince(learnedAt) < Self.kept {
            lanes = min(max(learned, 1), Self.most)
            self.learnedAt = learnedAt
        } else {
            lanes = Self.start
        }
    }

    /// Lanes background work may use: all but two, at least one.
    public var backgroundLanes: Int { max(1, lanes - Self.forPeople) }

    /// Lanes background work may use now: one until the service is proven.
    public var openLanes: Int { proven ? backgroundLanes : 1 }

    public func isPaused(now: Date) -> Bool { pausedUntil.map { $0 > now } ?? false }

    /// A background request gets in line; `serve` lets it go. One going
    /// `again` (it was sent already) goes before those never sent.
    public mutating func enter(_ ticket: Ticket, now: Date, again: Bool = false) {
        startOverIfOld(now: now)
        if again {
            self.again.append(ticket)
        } else {
            fresh.append(ticket)
        }
    }

    /// A request in line stops waiting (its work was cancelled).
    public mutating func leave(_ ticket: Ticket) {
        again.removeAll { $0 == ticket }
        fresh.removeAll { $0 == ticket }
    }

    /// What `serve` lets go.
    public struct Served: Equatable, Sendable {
        /// Oldest first, each now holding a lane.
        public var tickets: [Ticket] = []
        /// Seconds over which to spread them: more than 0 just after a pause.
        public var spread: TimeInterval = 0
    }

    /// The requests that go now, oldest first: as many as there are free
    /// open lanes, none while paused.
    public mutating func serve(now: Date) -> Served {
        var served = Served()
        if let pausedUntil {
            guard !(now < pausedUntil) else { return served }
            self.pausedUntil = nil
            served.spread = min(Self.longestSpread, lastPause / 5)
        }
        while background < openLanes, !again.isEmpty || !fresh.isEmpty {
            served.tickets.append(again.isEmpty ? fresh.removeFirst() : again.removeFirst())
            background += 1
        }
        // Busy since: kept while a lane given back went straight to the next
        // in line, lost once one stays free.
        if proven, background >= backgroundLanes {
            if fullSince == nil { fullSince = now }
        } else {
            fullSince = nil
        }
        return served
    }

    /// A person's request goes out at once.
    public mutating func personStarted(now: Date) {
        startOverIfOld(now: now)
        person += 1
    }

    /// What came back.
    public enum Outcome: Equatable, Sendable {
        /// The model's answer.
        case answered
        /// The service asked to slow down (too many requests, too busy),
        /// naming how long to wait, or not.
        case slowDown(wait: TimeInterval?)
        /// What only the person can put right (a key, a balance, a model, an
        /// address), or no way to the service: background requests go one
        /// at a time again until one is answered.
        case setupTrouble
        /// Anything else: a failure that says nothing of the pace, or a
        /// request that never went.
        case other
    }

    /// A request came back, or went nowhere. Returns the wait a slow-down
    /// asks of background requests. A request asked under an earlier setup
    /// (`setup`; nil: the setup now) says nothing of the setup now: it
    /// proves nothing, and its slow-down neither halves nor pauses.
    @discardableResult
    public mutating func ended(_ priority: AIPriority, sentAt: Date, setup asked: Int? = nil, outcome: Outcome, now: Date) -> TimeInterval? {
        switch priority {
        case .person: person = max(0, person - 1)
        case .background: background = max(0, background - 1)
        }
        let current = (asked ?? setup) == setup
        switch outcome {
        case .other:
            return nil
        case .setupTrouble:
            if current {
                proven = false
                fullSince = nil
            }
            return nil
        case .answered:
            guard current else { return nil }
            proven = true
            slowDowns = 0
            refusedAtOneLane = false
            grow(now: now)
            return nil
        case .slowDown(let named):
            guard current else { return nil }
            slowedAt = now
            fullSince = nil
            // It took the setup; only the pace was wrong. Requests sent
            // before the last change were counted in it.
            proven = true
            if !(sentAt < changedAt) {
                if lanes == 1 { refusedAtOneLane = true }
                slowDowns += 1
                lanes = max(1, lanes / 2)
                changedAt = now
                learnedAt = now
            }
            let wait = max(0, named ?? Self.quietWait(after: slowDowns))
            let until = now.addingTimeInterval(wait)
            if pausedUntil.map({ until > $0 }) ?? true {
                pausedUntil = until
                lastPause = wait
            }
            return wait
        }
    }

    /// The wait after slow-downs in a row with no time named: 10 seconds,
    /// doubling, at most 5 minutes.
    public static func quietWait(after slowDowns: Int) -> TimeInterval {
        min(longestQuietWait, 10 * pow(2, Double(max(1, slowDowns) - 1)))
    }

    /// Every background request waits, and for 10 seconds or more: until
    /// when, for the chapters page's word that the service asked to slow down.
    public func waitingUntil(now: Date) -> Date? {
        guard background == 0, !again.isEmpty || !fresh.isEmpty, let pausedUntil,
              pausedUntil.timeIntervalSince(now) >= 10 else { return nil }
        return pausedUntil
    }

    /// The person changed the address, the model or the key: back to the
    /// start, with no pause, to be proven again. What is out stays counted,
    /// and says nothing of the new setup when it comes back.
    public mutating func startOver(now: Date) {
        setup += 1
        forgetPace()
    }

    /// The same setup from the start (Settings set it up again as it was):
    /// no pause, to be proven again, and what is out still counts.
    public mutating func startPaceOver() {
        forgetPace()
    }

    /// Back to the start, to be proven again.
    private mutating func forgetPace() {
        lanes = Self.start
        proven = false
        learnedAt = nil
        pausedUntil = nil
        lastPause = 0
        slowDowns = 0
        refusedAtOneLane = false
        fullSince = nil
        changedAt = .distantPast
        slowedAt = nil
    }

    /// What was learned a day ago or more is forgotten. The setup is the
    /// same, and nothing is out, so nothing asked before can come back: the
    /// request that comes now counts.
    private mutating func startOverIfOld(now: Date) {
        guard let learnedAt, now.timeIntervalSince(learnedAt) >= Self.kept,
              background == 0, person == 0, !isPaused(now: now) else { return }
        forgetPace()
    }

    /// A quarter more, once every background lane has been busy for a
    /// minute with no slow-down, at most once a minute.
    private mutating func grow(now: Date) {
        guard lanes < Self.most,
              let fullSince, now.timeIntervalSince(fullSince) >= Self.growAfter,
              now.timeIntervalSince(changedAt) >= Self.growAfter,
              slowedAt.map({ now.timeIntervalSince($0) >= Self.growAfter }) ?? true
        else { return }
        lanes = min(Self.most, lanes + max(1, lanes / 4))
        changedAt = now
        learnedAt = now
        // The next quarter needs another full minute.
        self.fullSince = nil
    }
}
