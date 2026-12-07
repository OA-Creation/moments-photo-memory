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
/// `forget()` does when the person changes the setup.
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
    private var waiting: [AILanes.Ticket: CheckedContinuation<TimeInterval, Error>] = [:]
    private var lastTicket: AILanes.Ticket = 0
    private var wakeAt: [String: Date] = [:]
    private var observer: (@Sendable (String, AIThrottleStatus) -> Void)?
    private var told: [String: AIThrottleStatus] = [:]
    /// A refusal that named a wait longer than `longestWait`: background
    /// requests meet it at once while that pause lasts.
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
        let id = enter(endpoint)
        switch priority {
        case .person: return try await askNow(id, send: send)
        case .background: return try await askInLine(id, send: send)
        }
    }

    /// Every service starts over: the person changed the address, the model
    /// or the key.
    public func forget() {
        held = [:]
        for id in services.keys {
            services[id]?.startOver(now: now())
            serve(id)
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

    private func enter(_ endpoint: AIEndpoint) -> String {
        let id = Self.service(of: endpoint)
        let key = endpoint.apiKey.hashValue
        if services[id] == nil {
            let learned = memory?.load(id)
            services[id] = AILanes(now: now(), learned: learned?.lanes, learnedAt: learned?.at)
        } else if let known = keys[id], known != key {
            services[id]?.startOver(now: now())
            held[id] = nil
        }
        keys[id] = key
        return id
    }

    private func askNow(_ id: String, send: @Sendable () async throws -> String) async throws -> String {
        services[id]?.personStarted(now: now())
        let sentAt = now()
        do {
            let answer = try await send()
            finish(id, .person, sentAt: sentAt, outcome: .answered)
            return answer
        } catch {
            finish(id, .person, sentAt: sentAt, outcome: Self.outcome(of: error))
            throw error
        }
    }

    private func askInLine(_ id: String, send: @Sendable () async throws -> String) async throws -> String {
        var troubles = 0
        var waited: TimeInterval = 0
        var again = false
        while true {
            if let failure = held[id], let until = services[id]?.pausedUntil,
               until.timeIntervalSince(now()) > Self.longestWait {
                throw failure
            }
            let spread = try await lane(id, again: again)
            again = true
            if spread > 0 || Task.isCancelled {
                do {
                    try Task.checkCancellation()
                    try await sleep(spread)
                } catch {
                    finish(id, .background, sentAt: now(), outcome: .other)
                    throw error
                }
            }
            let sentAt = now()
            do {
                // A batch that stopped sends nothing more (`AIBatch`).
                try AIBatchPermit.current?.use()
                let answer = try await send()
                finish(id, .background, sentAt: sentAt, outcome: .answered)
                return answer
            } catch let failure as AIFailure {
                let wait = finish(id, .background, sentAt: sentAt, outcome: Self.outcome(of: failure))
                switch failure.kind {
                case .rateLimited, .overloaded:
                    // Waited out in line, then sent again as it was.
                    waited += wait ?? 0
                    if (failure.retryAfter ?? 0) > Self.longestWait {
                        held[id] = failure
                        throw failure
                    }
                    if waited > Self.patience { throw failure }
                case .serverError, .timedOut, .badAnswer:
                    guard troubles < Self.troubleWaits.count else { throw failure }
                    let pause = Self.troubleWaits[troubles] * (1 + random() / 4)
                    troubles += 1
                    try await sleep(pause)
                default:
                    throw failure
                }
            } catch {
                finish(id, .background, sentAt: sentAt, outcome: .other)
                throw error
            }
        }
    }

    /// What the lanes learn from a failure: a slow-down, trouble with the
    /// setup or the way to the service, or nothing.
    static func outcome(of error: any Error) -> AILanes.Outcome {
        guard let failure = error as? AIFailure else { return .other }
        switch failure.kind {
        case .rateLimited, .overloaded:
            return .slowDown(wait: failure.retryAfter)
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
        if let until = lanes.pausedUntil, until > current, !lanes.line.isEmpty, wakeAt[id] == nil {
            wakeAt[id] = until
            // A moment past the end, so the pause has surely ended.
            let seconds = until.timeIntervalSince(current) + 0.05
            let sleep = self.sleep
            Task.detached {
                try? await sleep(seconds)
                await self.woke(id)
            }
        }
        // Told as of the moment it served.
        publish(id, at: current)
    }

    private func woke(_ id: String) {
        wakeAt[id] = nil
        serve(id)
    }

    @discardableResult
    private func finish(_ id: String, _ priority: AIPriority, sentAt: Date, outcome: AILanes.Outcome) -> TimeInterval? {
        guard var lanes = services[id] else { return nil }
        let before = lanes.lanes
        let wait = lanes.ended(priority, sentAt: sentAt, outcome: outcome, now: now())
        services[id] = lanes
        if lanes.lanes != before, let at = lanes.learnedAt { memory?.save(id, lanes.lanes, at) }
        if held[id] != nil, !lanes.isPaused(now: now()) { held[id] = nil }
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
