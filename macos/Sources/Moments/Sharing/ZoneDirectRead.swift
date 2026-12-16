// high-risk: sharing: reads the shared zone straight from CloudKit when no push came, with a change token of its own
import CloudKit
import Foundation

/// Reading the shared zone straight from CloudKit, beside `CKSyncEngine`.
///
/// The engine fetches only when a push says something changed, when it is
/// created and when the app comes to the front. Its `fetchChanges()` (the
/// Sync now button) asks the server nothing when no push came: the system
/// log says "no zone IDs needing to be fetched". Development pushes to a
/// second account can take minutes or never come, so Sync now showed
/// nothing new. Apps built on the engine (meh.md, crossmate) read the zone
/// themselves at such moments, with a change token of their own, and hand
/// what comes to the same code the engine's fetches go through; the engine
/// keeps relying on pushes and brings the same changes again later, which
/// the sync layer takes as echoes.
enum ZoneDirectRead {
    /// One page of a zone's changes since a token.
    struct Page {
        var modifications: [CKRecord]
        /// Every record the page names as present, including any that could
        /// not be read: a list of the zone must not take those as deleted.
        var presentIDs: [CKRecord.ID]
        var deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)]
        var token: CKServerChangeToken
        var moreComing: Bool
    }

    /// Reads one page of `zoneID`'s changes since `token` (nil: from the
    /// zone's start). `desiredKeys` empty brings only each record's system
    /// fields, for a token without downloading the previews.
    static func page(
        in database: CKDatabase,
        zoneID: CKRecordZone.ID,
        since token: CKServerChangeToken?,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> Page {
        let result = try await database.recordZoneChanges(inZoneWith: zoneID, since: token, desiredKeys: desiredKeys)
        // A record that could not be read is left to the engine, as its
        // fetches leave it.
        let records = result.modificationResultsByID.values.compactMap { try? $0.get().record }
        let deletions = result.deletions.map { (id: $0.recordID, type: $0.recordType) }
        return Page(
            modifications: records,
            presentIDs: Array(result.modificationResultsByID.keys),
            deletions: deletions,
            token: result.changeToken,
            moreComing: result.moreComing
        )
    }

    /// Lists every record name currently present in `zoneID` using system
    /// fields only (`desiredKeys: []`), never downloading assets.
    static func listPresentRecordNames(
        in database: CKDatabase,
        zoneID: CKRecordZone.ID
    ) async throws -> Set<String> {
        var token: CKServerChangeToken?
        var present = Set<String>()
        while true {
            let page = try await page(in: database, zoneID: zoneID, since: token, desiredKeys: [])
            present.formUnion(page.presentIDs.map(\.recordName))
            token = page.token
            if !page.moreComing { break }
        }
        return present
    }

    /// What a failed read means.
    enum Failure: Equatable, Sendable {
        /// The zone is gone: on the partner's Mac, the owner stopped sharing
        /// or took her out.
        case zoneGone
        /// The token is too old: start again from a new one.
        case tokenExpired
        /// CloudKit asked to wait (rate limit, busy zone, offline).
        case wait(seconds: TimeInterval)
        case other
    }

    static func failure(of error: Error) -> Failure {
        guard let error = error as? CKError else { return .other }
        switch error.code {
        case .zoneNotFound, .userDeletedZone:
            return .zoneGone
        case .changeTokenExpired:
            return .tokenExpired
        case .requestRateLimited, .zoneBusy, .serviceUnavailable, .networkFailure, .networkUnavailable:
            return .wait(seconds: finitePositive(error.retryAfterSeconds) ?? 0)
        case .partialFailure:
            // A read of one zone reports its zone's error inside.
            let inner = error.partialErrorsByItemID?.values.first
            return inner.map(failure(of:)) ?? .other
        default:
            return .other
        }
    }

    private static func finitePositive(_ seconds: TimeInterval?) -> TimeInterval? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// Rate-limit or transient busy error that calls for retry-after backoff
    /// during multi-zone batched direct reads.
    enum ThrottleKind: Equatable, Sendable {
        case requestRateLimited(retryAfter: TimeInterval?)
        case zoneBusy(retryAfter: TimeInterval?)
    }

    static func throttleKind(of error: Error) -> ThrottleKind? {
        guard let ckError = error as? CKError else { return nil }
        switch ckError.code {
        case .requestRateLimited: return .requestRateLimited(retryAfter: finitePositive(ckError.retryAfterSeconds))
        case .zoneBusy: return .zoneBusy(retryAfter: finitePositive(ckError.retryAfterSeconds))
        case .partialFailure:
            guard let partial = ckError.partialErrorsByItemID?.values else { return nil }
            var rateLimit: TimeInterval?
            var sawRateLimit = false
            var zoneBusy: TimeInterval?
            var sawZoneBusy = false
            for inner in partial {
                switch throttleKind(of: inner) {
                case .requestRateLimited(let retry):
                    sawRateLimit = true
                    if let retry { rateLimit = max(rateLimit ?? 0, retry) }
                case .zoneBusy(let retry):
                    sawZoneBusy = true
                    if let retry { zoneBusy = max(zoneBusy ?? 0, retry) }
                case nil: break
                }
            }
            if sawRateLimit { return .requestRateLimited(retryAfter: rateLimit) }
            if sawZoneBusy { return .zoneBusy(retryAfter: zoneBusy) }
            return nil
        default: return nil
        }
    }

    /// Batching and retry-after backoff policy for multi-zone direct reads
    /// when ``DailyCirclesFlag`` is enabled.
    struct BatchThrottlePolicy: Equatable, Sendable {
        var maxZonesPerBatch: Int = 3
        var interBatchDelay: TimeInterval = 0.5
        var defaultRetryAfter: TimeInterval = 5
        var maxRetriesPerZone: Int = 2
        var maxSingleBackoff: TimeInterval = 60
        var maxSharedGateBackoff: TimeInterval = ZoneDirectReadGate.maxWaitSeconds

        init(
            maxZonesPerBatch: Int = 3,
            interBatchDelay: TimeInterval = 0.5,
            defaultRetryAfter: TimeInterval = 5,
            maxRetriesPerZone: Int = 2,
            maxSingleBackoff: TimeInterval = 60,
            maxSharedGateBackoff: TimeInterval = ZoneDirectReadGate.maxWaitSeconds
        ) {
            self.maxZonesPerBatch = maxZonesPerBatch
            self.interBatchDelay = interBatchDelay
            self.defaultRetryAfter = defaultRetryAfter
            self.maxRetriesPerZone = maxRetriesPerZone
            self.maxSingleBackoff = maxSingleBackoff
            self.maxSharedGateBackoff = maxSharedGateBackoff
        }

        var effectiveMaxSharedGateBackoff: TimeInterval {
            let inlineCap = maxSingleBackoff.isFinite ? max(0, maxSingleBackoff) : 60
            let sharedCap = maxSharedGateBackoff.isFinite ? max(0, maxSharedGateBackoff) : ZoneDirectReadGate.maxWaitSeconds
            return max(inlineCap, sharedCap)
        }

        var effectiveMaxSingleBackoff: TimeInterval {
            let inlineCap = maxSingleBackoff.isFinite ? max(0, maxSingleBackoff) : 60
            return min(inlineCap, effectiveMaxSharedGateBackoff)
        }

        func backoffSeconds(for throttle: ThrottleKind) -> TimeInterval {
            let raw: TimeInterval
            switch throttle {
            case .requestRateLimited(let seconds), .zoneBusy(let seconds):
                if let seconds, seconds.isFinite, seconds > 0 {
                    raw = seconds
                } else {
                    raw = defaultRetryAfter.isFinite ? max(0, defaultRetryAfter) : 0
                }
            }
            return min(raw, effectiveMaxSharedGateBackoff)
        }
    }

    struct BatchRunReport: Equatable, Sendable {
        var batchesRun: Int = 0
        var batches: [[CKRecordZone.ID]] = []
        var interBatchSleeps: [TimeInterval] = []
        var backoffSleeps: [TimeInterval] = []
        var stoppedEarlyForRateLimit: Bool = false
        var rateLimitWaitSeconds: TimeInterval = 0
    }

    /// Reads `zoneIDs` sequentially when `dailyCirclesEnabled` is `false`
    /// (legacy behavior unchanged), or in throttled batches with
    /// `.requestRateLimited` / `.zoneBusy` retry-after backoff when `true`.
    @discardableResult
    static func runBatched(
        zoneIDs: [CKRecordZone.ID],
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        policy: BatchThrottlePolicy = BatchThrottlePolicy(),
        shouldContinue: () async -> Bool = { true },
        sleep: (TimeInterval) async -> Void = { seconds in
            guard seconds.isFinite, seconds > 0, !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(seconds))
        },
        readZone: (CKRecordZone.ID, Int) async -> Error?,
        onFinalFailure: (CKRecordZone.ID, Error) async -> Void = { _, _ in }
    ) async -> BatchRunReport {
        var report = BatchRunReport()
        guard !zoneIDs.isEmpty else { return report }
        if !dailyCirclesEnabled {
            var attempted: [CKRecordZone.ID] = []
            for zoneID in zoneIDs {
                guard !Task.isCancelled, await shouldContinue() else { break }
                attempted.append(zoneID)
                let error = await readZone(zoneID, 0)
                guard !Task.isCancelled else { break }
                if let error { await onFinalFailure(zoneID, error) }
            }
            if !attempted.isEmpty { report.batches = [attempted]; report.batchesRun = 1 }
            return report
        }

        let batchSize = max(1, policy.maxZonesPerBatch)
        let maxInline = policy.effectiveMaxSingleBackoff
        let interBatch = policy.interBatchDelay.isFinite ? max(0, policy.interBatchDelay) : 0
        for (batchIndex, start) in stride(from: 0, to: zoneIDs.count, by: batchSize).enumerated() {
            guard !Task.isCancelled, await shouldContinue() else { break }
            if batchIndex > 0, interBatch > 0 {
                report.interBatchSleeps.append(interBatch)
                await sleep(interBatch)
                guard !Task.isCancelled, await shouldContinue() else { break }
            }
            var batchAttempted: [CKRecordZone.ID] = []
            var stopPass = false
            for zoneID in zoneIDs[start..<min(start + batchSize, zoneIDs.count)] {
                guard !Task.isCancelled, await shouldContinue() else { stopPass = true; break }
                batchAttempted.append(zoneID)
                var attempt = 0
                while true {
                    let error = await readZone(zoneID, attempt)
                    guard !Task.isCancelled else { stopPass = true; break }
                    guard let error else { break }
                    guard let throttle = throttleKind(of: error) else {
                        await onFinalFailure(zoneID, error)
                        break
                    }
                    let wait = policy.backoffSeconds(for: throttle)
                    if attempt < policy.maxRetriesPerZone, wait <= maxInline {
                        attempt += 1
                        report.backoffSleeps.append(wait)
                        await sleep(wait)
                        guard !Task.isCancelled, await shouldContinue() else { stopPass = true; break }
                        continue
                    }
                    await onFinalFailure(zoneID, error)
                    if case .requestRateLimited = throttle {
                        report.stoppedEarlyForRateLimit = true
                        report.rateLimitWaitSeconds = wait
                        stopPass = true
                    }
                    break
                }
                if stopPass { break }
            }
            if !batchAttempted.isEmpty { report.batches.append(batchAttempted); report.batchesRun += 1 }
            if stopPass { break }
        }
        return report
    }
}

/// How often the app reads the zone itself: at most once per `minimumGap`,
/// and not before a wait CloudKit asked for is over. The sharing lab asks
/// for a sync every few seconds on both Macs; without this, the reads ran
/// into CloudKit's rate limit (which the engine's own sends then share).
struct ZoneDirectReadGate {
    /// Upper bound on any single gate hold so malformed `retryAfter` values or
    /// backward wall-clock jumps can never lock reads permanently.
    static let maxWaitSeconds: TimeInterval = 300

    var minimumGap: TimeInterval = 15
    var maxHold: TimeInterval = ZoneDirectReadGate.maxWaitSeconds
    private(set) var notBefore: Date = .distantPast
    private var lastObservedNow: Date?

    init(minimumGap: TimeInterval = 15, maxHold: TimeInterval = ZoneDirectReadGate.maxWaitSeconds) {
        self.minimumGap = minimumGap
        self.maxHold = maxHold
    }

    private var effectiveGap: TimeInterval {
        minimumGap.isFinite ? max(0, minimumGap) : 15
    }

    private var effectiveMaxHold: TimeInterval {
        let gap = effectiveGap
        let cap = maxHold.isFinite ? max(gap, maxHold) : max(gap, Self.maxWaitSeconds)
        return cap
    }

    /// Heals `notBefore` if the wall clock moved backward or `notBefore` sits
    /// further ahead than `effectiveMaxHold`.
    mutating func healClockRollbackIfNeeded(now: Date) {
        if let last = lastObservedNow, now < last {
            notBefore = .distantPast
        } else if notBefore.timeIntervalSince(now) > effectiveMaxHold {
            notBefore = .distantPast
        }
        lastObservedNow = now
    }

    /// Whether a read may start at `now` without advancing `notBefore`.
    func isReady(now: Date) -> Bool {
        if let last = lastObservedNow, now < last { return true }
        if notBefore.timeIntervalSince(now) > effectiveMaxHold { return true }
        return !(now < notBefore)
    }

    /// Whether a read may start now; if so, the next waits `minimumGap`.
    mutating func take(now: Date) -> Bool {
        healClockRollbackIfNeeded(now: now)
        guard !(now < notBefore) else { return false }
        notBefore = now.addingTimeInterval(effectiveGap)
        return true
    }

    /// CloudKit asked to wait `seconds` before asking again.
    mutating func wait(_ seconds: TimeInterval, now: Date) {
        healClockRollbackIfNeeded(now: now)
        let sanitized = (seconds.isFinite && seconds > 0) ? min(seconds, effectiveMaxHold) : 0
        let until = now.addingTimeInterval(max(sanitized, effectiveGap))
        if notBefore < until { notBefore = until }
    }

    /// Clears any pending hold (for example when the sync engine restarts).
    mutating func reset() {
        notBefore = .distantPast
        lastObservedNow = nil
    }
}

/// Where the direct read keeps its change token: a file in the engine's
/// state folder, so forgetting sync state (signing out, a share that ended,
/// a restored backup) forgets it with the rest.
struct ZoneChangeTokenFile {
    let url: URL
    /// Set when CloudKit refused the token as too old: the zone may have
    /// been deleted and made again, so the next list of it must not read a
    /// record it lacks as deleted. Gone once a new token is saved.
    let expiredURL: URL

    init(stateFolder: URL, scope: String) {
        url = stateFolder.appending(path: "direct-read-\(scope).token")
        expiredURL = stateFolder.appending(path: "direct-read-\(scope).expired")
    }

    var expired: Bool {
        FileManager.default.fileExists(atPath: expiredURL.path)
    }

    /// Forgets the token and marks it expired.
    func noteExpired() {
        try? FileManager.default.createDirectory(at: expiredURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: expiredURL, options: .atomic)
        remove()
    }

    /// Nil when there is none or it cannot be read: the next read takes a
    /// new one.
    func load() -> CKServerChangeToken? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    func save(_ token: CKServerChangeToken) throws {
        let data = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.removeItem(at: expiredURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
