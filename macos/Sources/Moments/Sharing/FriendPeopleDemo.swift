#if DEBUG
// high-risk: sharing: stands in for iCloud's list of people of a made-up chapter, never iCloud
import Foundation
import MomentsCore

/// Who is in the made-up chapter that I started, and who asks. The answers go
/// the same way as those for iCloud, and end here.
@MainActor
final class FriendPeopleDemo: FriendDoorCloud {
    enum State: String {
        /// Lena asks, Jonas is in.
        case asks
        /// Once let in, Lena has yet to come.
        case expected
        /// The answer to Lena never arrives.
        case unanswered
        /// Jonas left without the app.
        case gone
        /// As `gone`, but he comes back right before his photos go.
        case back
        /// Another Mac of mine put Jonas out and stopped halfway.
        case halfway
    }

    static let launchArgument = "-MomentsFriendPeopleDemo"

    struct Request {
        let quoted: Int?
        let change: (FriendPeopleDemo) -> Void
        let saves: [FriendSave]
    }

    private let state: State
    private let cloud: FriendWritingDemo
    private var version = 1
    private var askers: [FriendAsker] = []
    private var members: [FriendMember] = []

    init(_ state: String?, cloud: FriendWritingDemo, zone _: FriendChapterZone) {
        self.state = state.flatMap(State.init) ?? .asks
        self.cloud = cloud
        if [.asks, .expected, .unanswered].contains(self.state) {
            askers = [FriendAsker(id: 0, account: "_lena", name: FriendChaptersDemo.say("李梅", "Lena"), contact: "lena@example.com")]
        }
        if ![.gone, .back, .halfway].contains(self.state) { members = [Self.jonas] }
    }

    private static var jonas: FriendMember {
        FriendMember(id: 0, account: "_jonas", name: FriendChaptersDemo.say("阿哲", "Jonas"), isIn: true)
    }

    /// The state of his stay, as his record says it.
    var jonas: String { state == .halfway ? "closing-removed" : "open" }

    // MARK: FriendDoorCloud

    var canTakeRequests: Bool { true }

    func people() async throws -> FriendPeople<Int> {
        FriendPeople(share: version, version: String(version), askers: askers, members: members)
    }

    func approval(of asker: FriendAsker, in share: Int, saving writer: FriendSave?) async throws -> Request {
        Request(quoted: share, change: { (demo: FriendPeopleDemo) in
            demo.askers.removeAll { $0.id == asker.id }
            demo.members.append(FriendMember(id: demo.members.count, account: asker.account, name: asker.name, isIn: demo.state != .expected))
        }, saves: [writer].compactMap { $0 })
    }

    func refusal(of asker: FriendAsker, in share: Int) throws -> Request {
        Request(quoted: share, change: { (demo: FriendPeopleDemo) in demo.askers.removeAll { $0.id == asker.id } }, saves: [])
    }

    func removal(of member: FriendMember, in share: Int, saving writer: FriendSave?) throws -> Request {
        Request(quoted: share, change: { (demo: FriendPeopleDemo) in demo.members.removeAll { $0.id == member.id } }, saves: [writer].compactMap { $0 })
    }

    func request(_ saves: [FriendSave]) throws -> Request { Request(quoted: nil, change: { (_: FriendPeopleDemo) in }, saves: saves) }

    func send(_ request: Request) async -> FriendAnswer {
        if state == .unanswered {
            try? await Task.sleep(for: .milliseconds(300))
            return FriendAnswer(records: [:], whole: .wait(seconds: 1))
        }
        guard request.quoted == nil || request.quoted == version else {
            return FriendAnswer(records: [FriendRecordName.share: .refused(.conflict)], whole: nil)
        }
        var answer: FriendAnswer = await cloud.send(FriendWritingDemo.Request(saves: request.saves, deletes: []))
        guard request.quoted != nil else { return answer }
        request.change(self)
        version += 1
        answer.records[FriendRecordName.share] = .saved
        return answer
    }

    /// Lets Jonas in again at the moment when his photos are to go.
    @MainActor
    final class Door: FriendStarterDoor {
        private let door: any FriendStarterDoor
        private let demo: FriendPeopleDemo

        init(_ door: any FriendStarterDoor, _ demo: FriendPeopleDemo) {
            self.door = door
            self.demo = demo
        }

        func notes() throws -> [FriendAction] { try door.notes() }
        func look() async throws -> FriendPeopleLook { try await door.look() }

        func approve(_ asker: FriendAsker, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome {
            try await door.approve(asker, seen: look)
        }

        func refuse(_ asker: FriendAsker, seen look: FriendPeopleLook) async throws -> FriendDoorOutcome {
            try await door.refuse(asker, seen: look)
        }

        func remove(_ member: FriendMember, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome {
            try await door.remove(member, seen: look)
        }

        func takeOutPhotos(of person: FriendGone, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome {
            if demo.state == .back {
                demo.members = [FriendPeopleDemo.jonas]
                demo.version += 1
            }
            return try await door.takeOutPhotos(of: person, seen: look)
        }

        func tidy(after person: String, seen look: FriendPeopleLook) async throws -> FriendDepartureOutcome {
            try await door.tidy(after: person, seen: look)
        }

        func finish(_ note: FriendAction) async -> FriendDepartureOutcome? { await door.finish(note) }
    }
}
#endif
