import Foundation
@testable import MomentsCore

/// The test server as one person's device reaches it.
@MainActor
final class FriendTestCloud: FriendChapterSource, FriendChapterSink, FriendChapterHost {
    typealias Server = FriendTestServer

    let server: Server
    var me: String
    /// How the next requests travel; `.now` once it is empty.
    var deliveries: [Server.Delivery] = []
    /// iCloud answers for an account that has no such zone.
    var isElsewhere = false
    /// Changes the next answer on its way.
    var answering: ((FriendAnswer) -> FriendAnswer)?
    /// Runs while a request is under way.
    var meanwhile: () async -> Void = {}
    /// Runs right before a request reaches iCloud.
    var beforeSend: () async -> Void = {}
    var unread: Set<String> = []
    /// Nor does iCloud say who made them.
    var unreadHaveNoCreator = false
    /// Runs when a page is asked for, after the account was checked.
    var beforePage: () -> Void = {}
    /// A page takes time to arrive.
    var onPage: () async -> Void = {}
    var sent: [[FriendSave]] = []
    var tickets: [Int] = []
    var reads = 0

    init(_ server: Server, me: String) {
        self.server = server
        self.me = me
    }

    func account() async throws -> String { me }

    func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
        beforePage()
        await onPage()
        reads += 1
        let page: Server.Page
        do { page = try (isElsewhere ? Server(owner: me) : server).page(for: me, after: token ?? 0, limit: 2) } catch {
            throw error as? Server.ReadFailure == .offline ? FriendReadFailure.wait(seconds: 0) : .notThere
        }
        try check()
        let items = page.records.map { version in
            var record = version.record
            record.isRead = !unread.contains(record.name)
            if !record.isRead, unreadHaveNoCreator { record.creator = nil }
            return FriendReadPage<Int>.Item(record: record, systemFields: Data("\(version.tag)".utf8))
        }
        return FriendReadPage(items: items, deleted: page.deleted, members: nil, token: page.token, moreComing: page.moreComing)
    }

    /// Deletions stand in a request under this type.
    static let deletion = "deleted"

    func request(_ saves: [FriendSave], deleting names: [String]) throws -> [FriendSave] {
        saves + names.map { FriendSave(type: Self.deletion, name: $0, systemFields: nil, fields: [:]) }
    }

    func request(_ saves: [FriendSave]) throws -> [FriendSave] { saves }

    func send(_ saves: [FriendSave]) async -> FriendAnswer {
        FriendRequestCheck.check(saves)
        sent.append(saves)
        await beforeSend()
        let result = server.send(.init(sender: me, saves: saves.filter { $0.type != Self.deletion }.map { save in
            .init(type: save.type, name: save.name, tag: save.systemFields.flatMap { Int(String(decoding: $0, as: UTF8.self)) },
                  fields: save.fields)
        }, deletes: saves.filter { $0.type == Self.deletion }.map(\.name)), deliveries.isEmpty ? .now : deliveries.removeFirst())
        tickets.append(result.ticket)
        var answer = FriendAnswer(records: [:], whole: nil)
        switch result.answer {
        case .done: for save in saves { answer.records[save.name] = .saved }
        case .unknown: answer.whole = .wait(seconds: 0)
        case .refused(let why):
            // Without all or nothing, what isn't refused was taken.
            for save in saves where why[save.name] == nil && !server.facts.isAtomic { answer.records[save.name] = .saved }
            for save in saves where answer.records[save.name] == nil {
                let trouble: FriendSendTrouble = switch why[save.name] {
                case .conflict: .conflict
                case .gone: .gone
                case .storageFull: .storageFull
                case .notAllowed, .zoneGone: .noAccess
                case .tooMany: .tooLarge
                case nil: .together
                default: .other("\(String(describing: why[save.name]))")
                }
                answer.records[save.name] = .refused(trouble)
            }
        }
        if let change = answering { answer = change(answer); answering = nil }
        await meanwhile()
        return answer
    }

    // MARK: The starter's side

    var canTakeRequests = true
    /// iCloud doesn't say who somebody is.
    var hidesAccounts = false
    /// People on the list who aren't in, as iCloud shows whoever left.
    var namelessOutside = 0
    /// iCloud doesn't change the share's version.
    var fixedVersion: String?
    /// What reached iCloud's door, in order.
    var steps: [String] = []

    private func step(_ name: String, _ work: () -> FriendTestServer.Answer) async throws {
        steps.append(name)
        let delivery = deliveries.isEmpty ? Server.Delivery.now : deliveries.removeFirst()
        if case .held = delivery { throw FriendSendTrouble.wait(seconds: 0) }
        if case .never = delivery { throw FriendSendTrouble.wait(seconds: 0) }
        guard server.isReachable else { throw FriendSendTrouble.wait(seconds: 0) }
        let answer = work()
        await meanwhile()
        if case .answerLost = delivery { throw FriendSendTrouble.wait(seconds: 0) }
        guard case .done = answer else { throw FriendSendTrouble.other("\(answer)") }
    }

    func createZone() async throws {
        try await step("zone") { server.createZone(); return .done([:]) }
    }

    func createShare(with saves: [FriendSave]) async throws {
        FriendRequestCheck.check(saves)
        try await step("share") {
            server.send(.init(sender: me, saves: [Server.share([], tag: nil)] + saves.map {
                .init(type: $0.type, name: $0.name, tag: nil, fields: $0.fields)
            })).answer
        }
    }

    func allowRequests() async throws {
        try await step("requests") { server.allowRequests(); return .done([:]) }
    }

    func isShareReady() async throws -> Bool { server.takesRequests }

    func deleteZone() async throws {
        try await step("delete") { server.stop(); return .done([:]) }
    }
}

/// The starter at the door.
extension FriendTestCloud: FriendDoorCloud {
    func people() async throws -> FriendPeople<Server.Version> {
        guard server.isReachable else { throw FriendSendTrouble.wait(seconds: 0) }
        guard let share = server.contents[Server.shareName] else { throw FriendSendTrouble.noAccess }
        return FriendPeople(
            share: share, version: fixedVersion ?? "\(share.tag)",
            askers: Server.names(share.record.fields["askers"]).sorted().enumerated().map {
                FriendAsker(id: $0, account: hidesAccounts ? nil : $1, name: "Name of \($1)", contact: nil)
            },
            members: Server.names(share.record.fields["members"]).sorted().enumerated().map {
                FriendMember(id: $0, account: hidesAccounts ? nil : $1, name: nil, isIn: true)
            } + (0..<namelessOutside).map { FriendMember(id: 100 + $0, account: nil, name: nil, isIn: false) }
        )
    }

    func approval(of asker: FriendAsker, in share: Server.Version, saving writer: FriendSave?) async throws -> [FriendSave] {
        let person = Self.person(asker, in: share)
        let members = Server.names(share.record.fields["members"]).union([person])
        return [Self.answer(person, in: share, members: members)] + [writer].compactMap { $0 }
    }

    func refusal(of asker: FriendAsker, in share: Server.Version) throws -> [FriendSave] {
        [Self.answer(Self.person(asker, in: share), in: share, members: Server.names(share.record.fields["members"]))]
    }

    func removal(of member: FriendMember, in share: Server.Version, saving writer: FriendSave?) throws -> [FriendSave] {
        let members = Server.names(share.record.fields["members"])
        return [Self.answer("", in: share, members: members.subtracting([members.sorted()[member.id]]))] + [writer].compactMap { $0 }
    }

    private static func person(_ asker: FriendAsker, in share: Server.Version) -> String {
        Server.names(share.record.fields["askers"]).sorted()[asker.id]
    }

    private static func answer(_ person: String, in share: Server.Version, members: Set<String>) -> FriendSave {
        var fields = share.record.fields
        fields["askers"] = .string(Server.names(fields["askers"]).subtracting([person]).sorted().joined(separator: " "))
        fields["members"] = .string(members.sorted().joined(separator: " "))
        return FriendSave(type: "cloudkit.share", name: Server.shareName, systemFields: Data("\(share.tag)".utf8), fields: fields)
    }
}
