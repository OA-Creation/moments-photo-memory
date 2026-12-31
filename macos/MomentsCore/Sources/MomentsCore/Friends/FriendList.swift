// high-risk: sharing: who is in a chapter with friends, as its share tells everybody
import Foundation

/// Who is in the share, to show and never to store.
public struct FriendList: Equatable, Sendable {
    public let starter: String?
    public let members: [FriendMember]

    /// - Parameter starter: the name of whoever started it.
    public init(starter: String?, members: [FriendMember]) {
        self.starter = starter
        self.members = members
    }

    /// Whoever started it first, and this person last (p25).
    func people(in reading: FriendChapterReading, me: String) -> [FriendPeopleModel.Person] {
        func person(_ account: String?, _ name: String?, _ id: String, isStarter: Bool) -> FriendPeopleModel.Person {
            FriendPeopleModel.Person(
                id: id, name: name, photos: account.map { (account: String) in reading.photos.count { $0.writer == account } },
                isMe: account == me, isStarter: isStarter, isExpected: false, member: nil
            )
        }
        let others = members.filter { $0.isIn && $0.account != reading.starter }.map {
            person($0.account, $0.name, $0.account ?? "#\($0.id)", isStarter: false)
        }
        return [person(reading.starter, starter, reading.starter, isStarter: true)] + others.filter { !$0.isMe } + others.filter(\.isMe)
    }
}
