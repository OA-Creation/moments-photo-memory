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
            return .wait(seconds: error.retryAfterSeconds ?? 0)
        case .partialFailure:
            // A read of one zone reports its zone's error inside.
            let inner = error.partialErrorsByItemID?.values.first
            return inner.map(failure(of:)) ?? .other
        default:
            return .other
        }
    }
}

/// How often the app reads the zone itself: at most once per `minimumGap`,
/// and not before a wait CloudKit asked for is over. The sharing lab asks
/// for a sync every few seconds on both Macs; without this, the reads ran
/// into CloudKit's rate limit (which the engine's own sends then share).
struct ZoneDirectReadGate {
    var minimumGap: TimeInterval = 15
    private(set) var notBefore: Date = .distantPast

    /// Whether a read may start now; if so, the next waits `minimumGap`.
    mutating func take(now: Date) -> Bool {
        guard !(now < notBefore) else { return false }
        notBefore = now.addingTimeInterval(minimumGap)
        return true
    }

    /// CloudKit asked to wait `seconds` before asking again.
    mutating func wait(_ seconds: TimeInterval, now: Date) {
        let until = now.addingTimeInterval(max(seconds, minimumGap))
        if notBefore < until { notBefore = until }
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
