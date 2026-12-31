// high-risk: sharing: decides when a friend chapter counts as read to its end
import Foundation

/// One page of what iCloud says changed in a chapter since a token.
public struct FriendReadPage<Token> {
    public struct Item: Sendable {
        public var record: FriendStoredRecord
        /// iCloud's part of the record, with its version. A change quotes it.
        public var systemFields: Data?

        public init(record: FriendStoredRecord, systemFields: Data?) {
            self.record = record
            self.systemFields = systemFields
        }
    }

    /// Every record the page names as present, also those not read.
    public var items: [Item]
    public var deleted: [String]
    /// The accounts in the share that iCloud names, if the page holds the share.
    public var members: Set<String>?
    public var token: Token
    public var moreComing: Bool

    public init(items: [Item], deleted: [String], members: Set<String>?, token: Token, moreComing: Bool) {
        self.items = items
        self.deleted = deleted
        self.members = members
        self.token = token
        self.moreComing = moreComing
    }
}

/// Why a chapter wasn't read. None of them says anything about what is in it.
public enum FriendReadFailure: Error, Equatable, Sendable {
    /// Stopped, or this person isn't in it (any more). iCloud says the same
    /// for both.
    case notThere
    /// Offline or busy. Nothing is tried again by itself.
    case wait(seconds: TimeInterval)
    /// Nobody, or somebody else, is signed in, or the zone isn't theirs.
    case wrongAccount
    /// A newer read began, or the reader was closed: drop it silently.
    case outdated
    /// iCloud refused the place where the read stood. `read` starts again
    /// once by itself.
    case tokenExpired
    /// iCloud promised more and gave nothing new.
    case stuck
    /// The read came to its end and found not one record. A chapter always
    /// has some, so this isn't a chapter with nothing in it.
    case nothingThere
    /// A text for logs, from `FriendErrorLog`.
    case other(String)
}

/// Where a chapter is read from: iCloud, or a test server. Both throw
/// `FriendReadFailure`.
@MainActor
public protocol FriendChapterSource {
    associatedtype Token: Equatable

    /// The account that iCloud says is signed in now.
    func account() async throws -> String

    /// The changes after `token`, or from the start. Calls `check` after
    /// waiting for iCloud and before it keeps anything, such as a picture.
    func page(after token: Token?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Token>
}

/// A chapter read from its start to its end.
public struct FriendWholeChapter: Equatable, Sendable {
    public let reading: FriendChapterReading
    /// By record name, without the records that weren't read.
    public let systemFields: [String: Data]

    public init(reading: FriendChapterReading, systemFields: [String: Data]) {
        self.reading = reading
        self.systemFields = systemFields
    }
}

/// Reads one chapter whole, or not at all. Every page is followed; a record
/// that changes meanwhile comes again on a later page, so the result is what
/// the chapter held at the last page. A single record that can't be read is
/// in the result as unavailable; anything else that fails throws.
///
/// Only the newest read of a reader counts. So a screen has one reader, and
/// whoever must know what became of a request has another, or a refresh would
/// drop that answer. `close` it when the account changes.
@MainActor
public final class FriendChapterReader<Source: FriendChapterSource> {
    public let zone: FriendChapterZone
    public let account: String
    private let source: Source
    private var newest = 0
    public private(set) var isOpen = true

    /// - Parameter account: the verified account this chapter was opened for.
    public init(zone: FriendChapterZone, account: String, source: Source) {
        self.zone = zone
        self.account = account
        self.source = source
    }

    public func close() { isOpen = false }

    /// - Parameter others: accounts known from elsewhere, such as somebody
    ///   who left and posted nothing.
    public func read(withPictures: Bool = false, others: Set<String> = []) async throws -> FriendWholeChapter {
        newest += 1
        let mine = newest
        try check(mine)
        guard isMine else { throw FriendReadFailure.wrongAccount }
        try await checkAccount(mine)
        let whole: Folded
        do {
            whole = try await fold(withPictures, mine)
        } catch FriendReadFailure.tokenExpired {
            // Nothing of the first try is kept: what was deleted since may
            // never be named again.
            whole = try await fold(withPictures, mine)
        }
        try await checkAccount(mine)
        guard !whole.items.isEmpty else { throw FriendReadFailure.nothingThere }
        return FriendWholeChapter(
            reading: FriendChapterReading(
                records: whole.items.values.map(\.record), zoneName: zone.zoneName, me: account,
                starter: zone.zoneOwnerName, others: others.union(whole.members), withPictures: withPictures
            ),
            systemFields: whole.items.compactMapValues { $0.record.isRead ? $0.systemFields : nil }
        )
    }

    private func check(_ mine: Int) throws {
        guard isOpen, mine == newest else { throw FriendReadFailure.outdated }
        try Task.checkCancellation()
    }

    /// After every wait, also after an error: what came is no longer
    /// anybody's if the account or the screen changed meanwhile.
    private func waiting<Value>(_ mine: Int, _ work: () async throws -> Value) async throws -> Value {
        try check(mine)
        let result: Result<Value, any Error>
        do { result = .success(try await work()) } catch { result = .failure(error) }
        try check(mine)
        return try result.get()
    }

    private func checkAccount(_ mine: Int) async throws {
        guard try await waiting(mine, { try await source.account() }) == account else { throw FriendReadFailure.wrongAccount }
    }

    /// The starter reads in their own database, everybody else in the shared
    /// one. In the wrong one, the reader would be taken for the starter.
    private var isMine: Bool {
        guard !account.isEmpty, account != FriendWriting.currentUser else { return false }
        let isOwner = [account, FriendWriting.currentUser].contains(zone.zoneOwnerName)
        return isOwner == (zone.database == .privateDatabase)
    }

    private struct Folded {
        var items: [String: FriendReadPage<Source.Token>.Item] = [:]
        var members: Set<String> = []
    }

    private func fold(_ withPictures: Bool, _ mine: Int) async throws -> Folded {
        var folded = Folded()
        var token: Source.Token?
        while true {
            let page = try await waiting(mine) {
                try await source.page(after: token, withPictures: withPictures) { try check(mine) }
            }
            // Also one that wasn't read replaces an older version: that one
            // isn't what the chapter holds now.
            for item in page.items { folded.items[item.record.name] = item }
            for name in page.deleted { folded.items[name] = nil }
            if let members = page.members { folded.members = members }
            guard page.moreComing else { return folded }
            guard page.token != token else { throw FriendReadFailure.stuck }
            token = page.token
        }
    }
}
