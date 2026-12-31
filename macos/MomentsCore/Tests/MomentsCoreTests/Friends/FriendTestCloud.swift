import Foundation
@testable import MomentsCore

/// The test server as one person's device reaches it.
@MainActor
final class FriendTestCloud: FriendChapterSource, FriendChapterSink {
    typealias Server = FriendTestServer

    let server: Server
    var me: String
    /// How the next requests travel; `.now` once it is empty.
    var deliveries: [Server.Delivery] = []
    /// Changes the next answer on its way.
    var answering: ((FriendAnswer) -> FriendAnswer)?
    /// Runs while a request is under way.
    var meanwhile: () async -> Void = {}
    var unread: Set<String> = []
    var sent: [[FriendSave]] = []
    var tickets: [Int] = []
    var reads = 0

    init(_ server: Server, me: String) {
        self.server = server
        self.me = me
    }

    func account() async throws -> String { me }

    func page(after token: Int?, withPictures: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
        reads += 1
        let page: Server.Page
        do { page = try server.page(for: me, after: token ?? 0, limit: 2) } catch {
            throw error as? Server.ReadFailure == .offline ? FriendReadFailure.wait(seconds: 0) : .notThere
        }
        try check()
        let items = page.records.map { version in
            var record = version.record
            record.isRead = !unread.contains(record.name)
            return FriendReadPage<Int>.Item(record: record, systemFields: Data("\(version.tag)".utf8))
        }
        return FriendReadPage(items: items, deleted: page.deleted, members: nil, token: page.token, moreComing: page.moreComing)
    }

    func request(_ saves: [FriendSave]) throws -> [FriendSave] { saves }

    func send(_ saves: [FriendSave]) async -> FriendAnswer {
        sent.append(saves)
        let result = server.send(.init(sender: me, saves: saves.map { save in
            .init(type: save.type, name: save.name, tag: save.systemFields.flatMap { Int(String(decoding: $0, as: UTF8.self)) },
                  fields: save.fields)
        }), deliveries.isEmpty ? .now : deliveries.removeFirst())
        tickets.append(result.ticket)
        var answer = FriendAnswer(records: [:], whole: nil)
        switch result.answer {
        case .done: for save in saves { answer.records[save.name] = .saved }
        case .unknown: answer.whole = .wait(seconds: 0)
        case .refused(let why):
            for save in saves {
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
}
