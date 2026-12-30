import Foundation
@testable import MomentsCore

/// A stand-in for the iCloud zone of one chapter shared with friends, for
/// tests. A request can arrive now, later, twice or never, and its answer can
/// get lost. What iCloud does in the open questions is a switch in `Facts`.
final class FriendTestServer {
    /// How iCloud behaves. The defaults are what the design counts on; most
    /// are not measured yet. A test turns one round to see what breaks.
    struct Facts {
        /// A save quoting an old change tag is refused.
        var checksTags = true
        /// One refused part refuses the whole request.
        var isAtomic = true
        /// An edit of a record that was deleted meanwhile creates it again.
        var oldEditRevivesDeleted = false
        /// A new record may take the name of a deleted one.
        var deletedNameIsFree = true
        /// Deleting what is already gone counts as done.
        var deletingTwiceIsFine = true
        /// The share can change in one request with other records.
        var shareGoesWithRecords = true
        /// A request sent before its sender was removed is refused after it.
        var accessIsCheckedOnArrival = true
        /// Records in one request, saves and deletes together.
        var mostRecords = 400
        /// How many of the latest changes a read may miss: new records,
        /// edits and deletions.
        var readsMissLatest = 0
    }

    enum Delivery {
        case now
        /// It lands, but the sender never hears of it.
        case answerLost
        /// It lands when `arrive` is called, perhaps more than once; the
        /// sender hears nothing.
        case held
        /// It never lands. The sender can't tell this from `held`.
        case never
    }

    enum Refusal: Equatable {
        case conflict, gone, notAllowed, notTogether, storageFull, zoneGone, tooMany, sameRecordTwice
    }

    enum Answer: Equatable {
        /// The new change tags by record name.
        case done([String: Int])
        case refused([String: Refusal])
        /// The connection broke: it may have landed, or still land.
        case unknown
    }

    struct Request {
        struct Save {
            var type: String
            var name: String
            /// The change tag last seen; nil for a new record.
            var tag: Int?
            var fields: [String: SyncValue]
        }

        var sender: String
        var saves: [Save] = []
        var deletes: [String] = []
    }

    typealias Version = (record: FriendStoredRecord, tag: Int)

    enum ReadFailure: Error { case offline, notAllowed, zoneGone }

    struct Page {
        var records: [Version]
        var deleted: [String]
        var token: Int
        var moreComing: Bool
    }

    static let shareName = "cloudkit.zoneshare"

    var facts = Facts()
    var isStorageFull = false
    /// While false, nothing is sent and nothing can be read.
    var isReachable = true
    let owner: String
    private(set) var isStopped = false
    private var records: [String: Version] = [:]
    private var deleted: Set<String> = []
    /// Every change with what it left, nil for a deletion.
    private var log: [(name: String, left: Version?)] = []
    private var lastTag = 0
    private var held: [Int: (request: Request, wasMember: Bool)] = [:]
    private var lastTicket = 0
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)

    init(owner: String, members: Set<String>) {
        self.owner = owner
        putShare(members)
    }

    /// Before its zone was made.
    init(owner: String) {
        self.owner = owner
        isStopped = true
    }

    // MARK: Requests

    /// The ticket is for `arrive`.
    @discardableResult
    func send(_ request: Request, _ delivery: Delivery = .now) -> (answer: Answer, ticket: Int) {
        lastTicket += 1
        guard isReachable else { return (.unknown, lastTicket) }
        if case .never = delivery { return (.unknown, lastTicket) }
        held[lastTicket] = (request, mayWrite(request.sender))
        switch delivery {
        case .now: return (arrive(lastTicket), lastTicket)
        case .answerLost: _ = arrive(lastTicket)
        case .held, .never: break
        }
        return (.unknown, lastTicket)
    }

    /// The request of that ticket lands, whatever happened since. Again and
    /// again if asked. Gives what its sender would hear.
    @discardableResult
    func arrive(_ ticket: Int) -> Answer {
        guard let (request, wasMember) = held[ticket] else { return .unknown }
        let names = request.saves.map(\.name) + request.deletes
        func refuseAll(_ why: Refusal) -> Answer { .refused(Dictionary(names.map { ($0, why) }, uniquingKeysWith: { a, _ in a })) }
        guard names.count <= facts.mostRecords else { return refuseAll(.tooMany) }
        guard Set(names).count == names.count else { return refuseAll(.sameRecordTwice) }
        guard !isStopped else { return refuseAll(.zoneGone) }
        guard facts.accessIsCheckedOnArrival ? mayWrite(request.sender) : wasMember else { return refuseAll(.notAllowed) }
        if names.contains(Self.shareName) {
            // A guest can only take themselves out, by deleting the share.
            guard request.sender == owner || request.deletes.contains(Self.shareName) else { return refuseAll(.notAllowed) }
            guard facts.shareGoesWithRecords || names.count == 1 else { return refuseAll(.notTogether) }
        }
        var refused: [String: Refusal] = [:]
        for save in request.saves { refused[save.name] = refusal(of: save) }
        for name in request.deletes where records[name] == nil && !facts.deletingTwiceIsFine { refused[name] = .gone }
        guard refused.isEmpty || !facts.isAtomic else { return .refused(refused) }

        var tags: [String: Int] = [:]
        for save in request.saves where refused[save.name] == nil {
            let before = records[save.name]?.record
            put(FriendStoredRecord(
                type: before?.type ?? save.type, name: save.name, creator: before?.creator ?? request.sender,
                modifier: request.sender, created: before?.created ?? clock.addingTimeInterval(Double(log.count)), fields: save.fields
            ))
            tags[save.name] = lastTag
        }
        for name in request.deletes where records[name] != nil {
            if name == Self.shareName, request.sender != owner {
                putShare(members.subtracting([request.sender]))
                continue
            }
            records[name] = nil
            deleted.insert(name)
            log.append((name, nil))
        }
        return refused.isEmpty ? .done(tags) : .refused(refused)
    }

    private func refusal(of save: Request.Save) -> Refusal? {
        if isStorageFull { return .storageFull }
        if let current = records[save.name] {
            return facts.checksTags || save.tag == nil ? (save.tag == current.tag ? nil : .conflict) : nil
        }
        if save.tag != nil { return facts.oldEditRevivesDeleted ? nil : .gone }
        return deleted.contains(save.name) && !facts.deletedNameIsFree ? .conflict : nil
    }

    private func put(_ record: FriendStoredRecord) {
        lastTag += 1
        records[record.name] = (record, lastTag)
        deleted.remove(record.name)
        log.append((record.name, records[record.name]))
    }

    // MARK: The share and the zone

    /// Who may write besides the owner: what the share says now.
    var members: Set<String> {
        guard let names = records[Self.shareName]?.record.fields["members"]?.stringValue else { return [] }
        return Set(names.split(separator: " ").map(String.init))
    }

    /// The share as the owner saves it to let people in or out.
    static func share(_ members: Set<String>, tag: Int?) -> Request.Save {
        .init(type: "cloudkit.share", name: shareName, tag: tag, fields: ["members": .string(members.sorted().joined(separator: " "))])
    }

    private func putShare(_ members: Set<String>) {
        var fields = records[Self.shareName]?.record.fields ?? [:]
        fields.merge(Self.share(members, tag: nil).fields) { $1 }
        putShare(fields)
    }

    private func putShare(_ fields: [String: SyncValue]) {
        put(FriendStoredRecord(type: "cloudkit.share", name: Self.shareName, creator: owner, modifier: owner, created: nil, fields: fields))
    }

    private func mayWrite(_ account: String) -> Bool { account == owner || members.contains(account) }

    /// Changes the share behind everybody's back, as another device would.
    func add(_ account: String) { putShare(members.union([account])) }
    func remove(_ account: String) { putShare(members.subtracting([account])) }

    /// Deletes the zone. What is under way finds none when it lands.
    func stop() {
        isStopped = true
        records = [:]
    }

    /// An empty zone, also under a name that was deleted. Nothing changes if
    /// it is there.
    func createZone() {
        guard isStopped else { return }
        isStopped = false
        (records, deleted, log) = ([:], [], [])
    }

    var takesRequests: Bool { records[Self.shareName]?.record.fields["takesRequests"] != nil }

    func allowRequests() {
        guard var fields = records[Self.shareName]?.record.fields else { return }
        fields["takesRequests"] = .string("yes")
        putShare(fields)
    }

    /// Somebody asks with the link. The share changes with it.
    func ask(_ account: String) {
        guard takesRequests, !members.contains(account), var fields = records[Self.shareName]?.record.fields else { return }
        fields["askers"] = .string(Self.names(fields["askers"]).union([account]).sorted().joined(separator: " "))
        putShare(fields)
    }

    static func names(_ field: SyncValue?) -> Set<String> {
        Set((field?.stringValue ?? "").split(separator: " ").map(String.init))
    }

    // MARK: Reading

    /// Every record as it is, for a test to look at.
    var contents: [String: Version] { records }

    /// Changes after `token` as `account` sees them. One's own account comes
    /// under iCloud's placeholder.
    func page(for account: String, after token: Int = 0, limit: Int = .max) throws -> Page {
        guard isReachable else { throw ReadFailure.offline }
        guard !isStopped else { throw ReadFailure.zoneGone }
        guard mayWrite(account) else { throw ReadFailure.notAllowed }
        let end = max(token, log.count - facts.readsMissLatest)
        var latest: [String: Int] = [:]
        for step in token..<end { latest[log[step].name] = step }
        let steps = latest.sorted { $0.value < $1.value }
        let part = steps.prefix(limit)
        func seen(_ raw: String?) -> String? { raw == account ? FriendWriting.currentUser : raw }
        var page = Page(records: [], deleted: [], token: end, moreComing: part.count < steps.count)
        if page.moreComing { page.token = (part.last?.value ?? token - 1) + 1 }
        for (name, step) in part {
            guard var (record, tag) = log[step].left else { page.deleted.append(name); continue }
            record.creator = seen(record.creator)
            record.modifier = seen(record.modifier)
            page.records.append((record, tag))
        }
        return page
    }

    /// The whole chapter, page by page, folded by name.
    func read(for account: String, limit: Int = .max, betweenPages: () -> Void = {}) throws -> [String: Version] {
        var all: [String: Version] = [:]
        var token = 0
        while true {
            let page = try page(for: account, after: token, limit: limit)
            for entry in page.records { all[entry.record.name] = entry }
            for name in page.deleted { all[name] = nil }
            guard page.moreComing else { return all }
            token = page.token
            betweenPages()
        }
    }
}
