import Foundation

/// What the chapters page says about a service's pace.
public struct AIThrottleStatus: Equatable, Sendable {
    /// Every background request waits, for 10 seconds or more, until then:
    /// the service asked to slow down.
    public var waitingUntil: Date?
    /// Down to one lane and asked to slow down again: the plain "too many
    /// requests" words rather than a word that it slowed down.
    public var refusedAtOneLane: Bool

    public init(waitingUntil: Date? = nil, refusedAtOneLane: Bool = false) {
        self.waitingUntil = waitingUntil
        self.refusedAtOneLane = refusedAtOneLane
    }
}

/// Shares each AI service's lanes (`AILanes`) between everything that asks
/// it: chapter kinds, chapter covers, kept words tried again, and what a
/// person is waiting on (the throttling plan the owner chose on 12-06).
///
/// A background request waits in line for a lane. When the service asks to
/// slow down (too many requests, too busy) it waits as long as asked and
/// goes again as it was, which is no failure; after trouble at the service's
/// end (an error, no answer in time, an answer in the wrong form) it goes
/// again after 2, 4 and 8 seconds. Anything else is its caller's to handle:
/// what only the person can put right, a refusal, the network. A service
/// that hasn't answered yet gets one background request at a time
/// (`AILanes.proven`). A person's request goes at once, and only teaches the
/// lanes what the service said.
///
/// A service is its address and its model. Its key is never kept: a new key
/// (told apart by its hash, in memory only) starts the service over, as
/// `forget(setUp:)` does when the person changes the setup. A request is
/// counted under the setup it was asked with: one asked before a change (a
/// key since replaced, say) goes once, as asked, says nothing of the setup
/// now, and what it meets is its caller's.
public actor AIThrottle {
    /// The lanes learned for each service, and when, kept between launches.
    public struct Memory: Sendable {
        public var load: @Sendable (_ service: String) -> (lanes: Int, at: Date)?
        public var save: @Sendable (_ service: String, _ lanes: Int, _ at: Date) -> Void
        public var forgetAll: @Sendable () -> Void

        public init(
            load: @escaping @Sendable (_ service: String) -> (lanes: Int, at: Date)?,
            save: @escaping @Sendable (_ service: String, _ lanes: Int, _ at: Date) -> Void,
            forgetAll: @escaping @Sendable () -> Void
        ) {
            self.load = load
            self.save = save
            self.forgetAll = forgetAll
        }

        /// Kept in `defaults` under `key`: each service's lanes and the
        /// time they were learned, under a fingerprint of the service, so
        /// its address is not written down a second time.
        public static func defaults(_ defaults: UserDefaults, key: String) -> Memory {
            let box = DefaultsBox(defaults)
            return Memory(
                load: { service in
                    let name = fingerprint(service)
                    guard let entry = (box.defaults.dictionary(forKey: key)?[name] as? [Double]), entry.count == 2 else { return nil }
                    return (Int(entry[0]), Date(timeIntervalSince1970: entry[1]))
                },
                save: { service, lanes, at in
                    var all = box.defaults.dictionary(forKey: key) ?? [:]
                    all[fingerprint(service)] = [Double(lanes), at.timeIntervalSince1970]
                    // A day's lanes are all that is ever read.
                    for (name, value) in all {
                        guard let entry = value as? [Double], entry.count == 2,
                              at.timeIntervalSince1970 - entry[1] < AILanes.kept else {
                            all[name] = nil
                            continue
                        }
                    }
                    box.defaults.set(all, forKey: key)
                },
                forgetAll: { box.defaults.removeObject(forKey: key) }
            )
        }

        /// The same for the same service on every launch (FNV-1a), and
        /// nothing of the address to read back.
        static func fingerprint(_ service: String) -> String {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in service.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            return String(hash, radix: 16)
        }
    }

    /// The longest wait a service may name: a background request asked to
    /// wait longer gives up, and its caller asks again later.
    public static let longestWait: TimeInterval = 15 * 60
    /// How long one background request waits out slow-downs in all before
    /// it gives up.
    public static let patience: TimeInterval = 30 * 60
    /// After trouble at the service's end, a background request goes again
    /// after these many seconds (a little more, at random), then gives up.
    public static let troubleWaits: [TimeInterval] = [2, 4, 8]

    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let random: @Sendable () -> Double
    private let memory: Memory?
    private var services: [String: AILanes] = [:]
    private var keys: [String: Int] = [:]
    /// Keys each service had before its key now: a request still asked with
    /// one of them (made before the change) is an old one, not a new setup.
    private var retired: [String: Set<Int>] = [:]
    /// Services whose key now Settings set up (`forget(setUp:)`): any other
    /// key is an old one, until Settings sets up another.
    private var pinned: Set<String> = []
    private var waiting: [AILanes.Ticket: CheckedContinuation<TimeInterval, Error>] = [:]
    private var lastTicket: AILanes.Ticket = 0
    private var wakeAt: [String: Date] = [:]
    private var observer: (@Sendable (String, AIThrottleStatus) -> Void)?
    private var told: [String: AIThrottleStatus] = [:]
    /// A refusal that made the service's pause longer than `longestWait`:
    /// background requests meet it at once while more than that is left.
    private var held: [String: AIFailure] = [:]

    public init(
        memory: Memory? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.memory = memory
        self.now = now
        self.sleep = sleep
        self.random = random
    }

    /// A service, as the throttle knows it: its address and its model.
    public static func service(of endpoint: AIEndpoint) -> String {
        "\(endpoint.url.absoluteString) \(endpoint.model)"
    }

    /// Asks `endpoint`'s service through `send`, which sends the request and
    /// reads the answer (`AIService.ask`, say), when a lane is free. `send`
    /// may throw anything that is no `AIFailure` (cancelled, or no longer
    /// wanted) to give the lane back without a word to the lanes.
    public func ask(
        _ endpoint: AIEndpoint,
        _ priority: AIPriority,
        send: @Sendable () async throws -> String
    ) async throws -> String {
        let (id, setup) = enter(endpoint)
        switch priority {
        case .person: return try await askNow(id, setup: setup, send: send)
        case .background: return try await askInLine(id, setup: setup, send: send)
        }
    }

    /// Settings set up `endpoint` (as it saves a key, and when it tests a
    /// change or closes first): its key is its service's from here on, and
    /// any other an old one, however long something made before goes on
    /// asking with it. Every service starts over, and what it has out says
    /// nothing of the setup now; only the service set up again with the key
    /// it had (AI turned off and on, say) starts just its pace over, and
    /// what it has out still counts. Without `endpoint` (nothing set up in
    /// full), every service starts over.
    public func forget(setUp endpoint: AIEndpoint? = nil) {
        held = [:]
        let setUp = endpoint.map { (id: Self.service(of: $0), key: $0.apiKey.hashValue) }
        for id in services.keys {
            if let setUp, id == setUp.id, keys[id] == setUp.key {
                services[id]?.startPaceOver()
            } else {
                services[id]?.startOver(now: now())
            }
            serve(id)
        }
        if let setUp {
            if let known = keys[setUp.id], known != setUp.key { retired[setUp.id, default: []].insert(known) }
            retired[setUp.id]?.remove(setUp.key)
            keys[setUp.id] = setUp.key
            pinned.insert(setUp.id)
        }
        memory?.forgetAll()
    }

    /// The lanes of `endpoint`'s service, if it was asked.
    public func lanes(of endpoint: AIEndpoint) -> AILanes? {
        services[Self.service(of: endpoint)]
    }

    public func status(of endpoint: AIEndpoint) -> AIThrottleStatus {
        status(Self.service(of: endpoint))
    }

    /// Told each time a service's status changes, and at once of every
    /// service asked so far.
    public func observe(_ observer: @escaping @Sendable (_ service: String, _ status: AIThrottleStatus) -> Void) {
        self.observer = observer
        told = [:]
        for id in services.keys.sorted() { publish(id) }
    }

    // MARK: - Asking

    /// The service a request is for, and the setup it is asked under: a key
    /// new to the service starts it over; one it had before the key now, or
    /// any but the one Settings set up (a request made before the change),
    /// is no setup of now (-1).
    private func enter(_ endpoint: AIEndpoint) -> (id: String, setup: Int) {
        let id = Self.service(of: endpoint)
        let key = endpoint.apiKey.hashValue
        if services[id] == nil {
            let learned = memory?.load(id)
            services[id] = AILanes(now: now(), learned: learned?.lanes, learnedAt: learned?.at)
        }
        if let known = keys[id], known != key {
            if pinned.contains(id) || retired[id]?.contains(key) == true { return (id, -1) }
            retired[id, default: []].insert(known)
            services[id]?.startOver(now: now())
            held[id] = nil
        }
        keys[id] = key
        return (id, services[id]?.setup ?? 0)
    }

    private func askNow(_ id: String, setup: Int, send: @Sendable () async throws -> String) async throws -> String {
        services[id]?.personStarted(now: now())
        let sentAt = now()
        do {
            let answer = try await send()
            finish(id, .person, sentAt: sentAt, setup: setup, outcome: .answered)
            return answer
        } catch {
            finish(id, .person, sentAt: sentAt, setup: setup, outcome: Self.outcome(of: error), failure: error as? AIFailure)
            throw error
        }
    }

    private func askInLine(_ id: String, setup: Int, send: @Sendable () async throws -> String) async throws -> String {
        var troubles = 0
        var waited: TimeInterval = 0
        var again = false
        // The batch's leave to send this question, if a batch asks it (`AIBatch`).
        let permit = AIBatchPermit.current
        while true {
            if let failure = heldFailure(id) { throw failure }
            let spread = try await lane(id, again: again)
            again = true
            if spread > 0 || Task.isCancelled {
                do {
                    try Task.checkCancellation()
                    try await sleep(spread)
                } catch {
                    finish(id, .background, sentAt: now(), setup: setup, outcome: .other)
                    throw error
                }
            }
            let sentAt = now()
            do {
                // A batch that stopped sends nothing more.
                try permit?.use()
                let answer: String
                do {
                    answer = try await send()
                } catch {
                    // Back, and off the wire: a stopped batch may call it off.
                    permit?.sent()
                    throw error
                }
                permit?.sent()
                finish(id, .background, sentAt: sentAt, setup: setup, outcome: .answered)
                return answer
            } catch let failure as AIFailure {
                let wait = finish(id, .background, sentAt: sentAt, setup: setup, outcome: Self.outcome(of: failure), failure: failure)
                let slowDown: Bool
                switch failure.kind {
                case .rateLimited, .overloaded: slowDown = true
                case .serverError, .timedOut, .badAnswer: slowDown = false
                default: throw failure
                }
                // Asked under a setup since changed: it went once, as asked.
                guard setup == services[id]?.setup else { throw failure }
                // The batch stopped while it was on its way: called off.
                if permit?.isWithdrawn == true { throw CancellationError() }
                if slowDown {
                    // Waited out in line, then sent again as it was; not
                    // when the service asked for longer than `longestWait`.
                    waited += wait ?? 0
                    if let held = heldFailure(id) { throw held }
                    if waited > Self.patience { throw failure }
                } else {
                    guard troubles < Self.troubleWaits.count else { throw failure }
                    let pause = Self.troubleWaits[troubles] * (1 + random() / 4)
                    troubles += 1
                    try await sleep(pause)
                }
            } catch {
                finish(id, .background, sentAt: sentAt, setup: setup, outcome: .other)
                throw error
            }
        }
    }

    /// The refusal a background request meets at once while more than
    /// `longestWait` of the service's pause is left, with the wait still to go.
    private func heldFailure(_ id: String) -> AIFailure? {
        guard var failure = held[id], let until = services[id]?.pausedUntil else { return nil }
        let left = until.timeIntervalSince(now())
        guard left > Self.longestWait else { return nil }
        failure.retryAfter = left
        return failure
    }

    /// What the lanes learn from a failure: a slow-down, trouble with the
    /// setup or the way to the service, or nothing.
    static func outcome(of error: any Error) -> AILanes.Outcome {
        guard let failure = error as? AIFailure else { return .other }
        switch failure.kind {
        case .rateLimited, .overloaded:
            return .slowDown(wait: failure.retryAfter)
        case .periodQuotaExhausted:
            return .slowDown(wait: max(failure.retryAfter ?? OrganizeRetry.periodQuotaCooldown, OrganizeRetry.periodQuotaCooldown))
        case .notSetUp, .badKey, .noBalance, .quotaUsedUp, .regionNotServed, .forbidden, .modelNotFound,
             .addressNotFound, .insecureAddress, .cannotConnect, .offline:
            return .setupTrouble
        case .unavailable, .badRequest, .badAnswer, .refused, .timedOut, .serverError, .other:
            return .other
        }
    }

    /// Waits in line for a background lane, and returns holding one, with
    /// the moment to wait before sending when it was let go after a pause.
    /// A request going `again` goes before those never sent.
    private func lane(_ id: String, again: Bool) async throws -> TimeInterval {
        try Task.checkCancellation()
        lastTicket += 1
        let ticket = lastTicket
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TimeInterval, Error>) in
                waiting[ticket] = continuation
                services[id]?.enter(ticket, now: now(), again: again)
                serve(id)
            }
        } onCancel: {
            Task { await self.leave(id, ticket) }
        }
    }

    /// A request cancelled while in line leaves it.
    private func leave(_ id: String, _ ticket: AILanes.Ticket) {
        guard let continuation = waiting.removeValue(forKey: ticket) else { return }
        services[id]?.leave(ticket)
        continuation.resume(throwing: CancellationError())
        publish(id)
    }

    /// Lets go whoever may go now, and wakes the line when a pause ends.
    private func serve(_ id: String) {
        guard var lanes = services[id] else { return }
        let current = now()
        let served = lanes.serve(now: current)
        services[id] = lanes
        for ticket in served.tickets {
            let spread = served.spread > 0 ? random() * served.spread : 0
            waiting.removeValue(forKey: ticket)?.resume(returning: spread)
        }
        // A wake-up already set for a later time (a pause since cut short by
        // a new setup) would keep the line waiting too long: one more, sooner.
        if let until = lanes.pausedUntil, until > current, !lanes.line.isEmpty, wakeAt[id].map({ $0 > until }) ?? true {
            wakeAt[id] = until
            // A moment past the end, so the pause has surely ended.
            let seconds = until.timeIntervalSince(current) + 0.05
            let sleep = self.sleep
            Task.detached {
                try? await sleep(seconds)
                await self.woke(id, for: until)
            }
        }
        // Told as of the moment it served.
        publish(id, at: current)
    }

    private func woke(_ id: String, for until: Date) {
        if wakeAt[id] == until { wakeAt[id] = nil }
        serve(id)
    }

    /// The service asked for longer than `longestWait`: every background
    /// request in its line meets that at once, as each that comes while
    /// more than that is left; their callers ask again later.
    private func hold(_ id: String, _ failure: AIFailure) {
        held[id] = failure
        guard var lanes = services[id], let refusal = heldFailure(id) else { return }
        let line = lanes.line
        for ticket in line { lanes.leave(ticket) }
        services[id] = lanes
        for ticket in line {
            waiting.removeValue(forKey: ticket)?.resume(throwing: refusal)
        }
    }

    @discardableResult
    private func finish(
        _ id: String,
        _ priority: AIPriority,
        sentAt: Date,
        setup: Int,
        outcome: AILanes.Outcome,
        failure: AIFailure? = nil
    ) -> TimeInterval? {
        guard var lanes = services[id] else { return nil }
        let before = lanes.lanes
        let current = now()
        let wait = lanes.ended(priority, sentAt: sentAt, setup: setup, outcome: outcome, now: current)
        services[id] = lanes
        if lanes.lanes != before, let at = lanes.learnedAt { memory?.save(id, lanes.lanes, at) }
        if let failure, case .slowDown = outcome, setup == lanes.setup, let until = lanes.pausedUntil,
           until.timeIntervalSince(current) > Self.longestWait {
            // Whoever met it with the setup now, a person's request too.
            hold(id, failure)
        } else if held[id] != nil, !lanes.isPaused(now: current) {
            held[id] = nil
        }
        serve(id)
        return wait
    }

    private func status(_ id: String, at time: Date? = nil) -> AIThrottleStatus {
        guard let lanes = services[id] else { return AIThrottleStatus() }
        return AIThrottleStatus(waitingUntil: lanes.waitingUntil(now: time ?? now()), refusedAtOneLane: lanes.refusedAtOneLane)
    }

    private func publish(_ id: String, at time: Date? = nil) {
        guard let observer else { return }
        let current = status(id, at: time)
        guard told[id] != current else { return }
        told[id] = current
        observer(id, current)
    }
}

/// `UserDefaults` is safe to use from any thread; this says so to the
/// compiler where its SDK does not.
private final class DefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
}
