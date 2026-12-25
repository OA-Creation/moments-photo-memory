import XCTest
@testable import MomentsCore

/// The picture and name a person chose: what may be in the payload, whose it
/// may be, and who may receive it. The picture is a drawn pattern.
final class ChosenPersonTests: XCTestCase {
    private let me = "_account-me", friend = "_account-friend", third = "_account-third"

    /// 24 x 16 pixels, with a made-up EXIF note and a comment.
    private let drawn = Data(base64Encoded: """
    /9j/4AAQSkZJRgABAQAAAQABAAD/4QAwRXhpZgAATU0AKgAAAAgAAQEOAAIAAAANAAAAGgAAAABtYWRlLXVwIG5vdGUAAP/+ABFtYWRlLXVwIGNv
    bW1lbnT/2wBDABsSFBcUERsXFhceHBsgKEIrKCUlKFE6PTBCYFVlZF9VXVtqeJmBanGQc1tdhbWGkJ6jq62rZ4C8ybqmx5moq6T/2wBDARweHigj
    KE4rK06kbl1upKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKT/wAARCAAQABgDASIAAhEBAxEB/8QAFgAB
    AQEAAAAAAAAAAAAAAAAABAUA/8QAGxAAAQUBAQAAAAAAAAAAAAAAAAECAwRhEUH/xAAWAQEBAQAAAAAAAAAAAAAAAAADAQX/xAAaEQACAwEBAAAA
    AAAAAAAAAAAAAQIDBBES/9oADAMBAAIRAxEAPwCMyvghlbB0dfBUdbAYP0HVoJ7KuGLDYETzqmK5VJ8bNKGh8P/Z
    """, options: .ignoreUnknownCharacters)!

    private func sent(_ name: String = "小林") throws -> ChosenPerson {
        try XCTUnwrap(ChosenPerson(account: friend, name: name, picture: drawn, changedAt: SyncFixtures.t0))
    }

    private func read(_ data: Data, recordID: String? = nil, creator: String? = "_account-friend", other: String? = "_account-friend") -> ChosenPerson? {
        ChosenPerson.read(data, recordID: recordID ?? ChosenPerson.recordID(account: friend), creator: creator, other: other)
    }

    /// The payload with one thing changed.
    private func payload(_ change: (inout [String: Any]) -> Void) throws -> Data {
        let data = try XCTUnwrap(try sent().encoded())
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testArrivesAsItWasSentWithoutMetadata() throws {
        let person = try sent()
        XCTAssertEqual(read(try XCTUnwrap(person.encoded())), person)
        let picture = try XCTUnwrap(person.picture)
        XCTAssertNotNil(drawn.range(of: Data("made-up".utf8)))
        XCTAssertNil(picture.range(of: Data("made-up".utf8)))
        XCTAssertNil(picture.range(of: Data("Exif".utf8)))
        XCTAssertLessThan(picture.count, drawn.count)

        let plain = try XCTUnwrap(ChosenPerson(account: friend, name: " 小林\n", picture: nil, changedAt: SyncFixtures.t0))
        XCTAssertEqual(plain.name, "小林")
        XCTAssertEqual(read(try XCTUnwrap(plain.encoded())), plain)
    }

    func testAPayloadHoldsOnlyThePictureTheNameAndWhoseTheyAre() throws {
        let data = try XCTUnwrap(try sent().encoded())
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["type", "version", "account", "name", "picture", "changedAt"])
        // Anything worked out from a face beside them, and the whole is refused.
        for key in ["embedding", "distance", "personID", "match", "faces"] {
            XCTAssertNil(read(try payload { $0[key] = [0.1, 0.2] }), key)
        }
        // The list of matches says whose face is whose: own zone only.
        XCTAssertEqual(SyncRecordType.peopleGroup.spaces, [.own])
    }

    func testRefusesWhatIsTooBigOrOfAnotherType() throws {
        XCTAssertNotNil(read(try payload { _ in }))
        XCTAssertNil(read(try payload { $0["type"] = FilmInvite.type }))
        XCTAssertNil(read(try payload { $0["version"] = 2 }))
        XCTAssertNil(read(try payload { $0["name"] = nil }))
        XCTAssertNil(read(try payload { $0["name"] = 7 }))
        XCTAssertNil(read(Data("not JSON".utf8)))
        XCTAssertNil(read(Data()))
        var padded = try payload { _ in }
        padded.append(Data(repeating: 0x20, count: ChosenPerson.maxPayloadBytes))
        XCTAssertNil(read(padded))
        for name in ["", "  ", "\u{2060}", "a\nb", "a\u{202E}b", String(repeating: "a", count: 81), "a" + String(repeating: "\u{301}", count: 300)] {
            XCTAssertNil(read(try payload { $0["name"] = name }))
            XCTAssertNil(ChosenPerson(account: friend, name: name, picture: nil, changedAt: SyncFixtures.t0))
        }
        // The other way round: what reads a film invite takes nothing from it.
        XCTAssertEqual(FilmInvite.parse(try XCTUnwrap(try sent().encoded())), .failure(.notAnInvite))
    }

    func testRefusesAPictureThatIsNotSmallAndBare() throws {
        let bare = try XCTUnwrap(try sent().picture)
        func arrives(_ picture: Data) throws -> Bool { try read(payload { $0["picture"] = picture.base64EncodedString() }) != nil }
        XCTAssertTrue(try arrives(bare))
        XCTAssertFalse(try arrives(drawn), "metadata")
        var longer = bare
        longer.append(contentsOf: [1, 2, 3])
        XCTAssertFalse(try arrives(longer), "something after the end")
        XCTAssertFalse(try arrives(Data(bare[0..<(bare.count - 2)])), "cut off")
        XCTAssertFalse(try arrives(Data([0x89, 0x50, 0x4E, 0x47])), "a PNG")
        XCTAssertFalse(try arrives(Data()))

        // The size as the picture itself states it: height, then width.
        let size = try XCTUnwrap(bare.range(of: Data([0xFF, 0xC0, 0, 17, 8]))).upperBound
        for (offset, fits) in [(0, false), (2, false)] {
            var changed = bare
            changed[size + offset] = 1
            XCTAssertEqual(try arrives(changed), fits)
        }
        var edge = bare
        edge.replaceSubrange(size..<(size + 4), with: [1, 0, 1, 0])
        XCTAssertTrue(try arrives(edge), "256 x 256")

        let end = bare.count - 2
        var large = Data(bare[0..<end])
        large.append(Data(repeating: 1, count: ChosenPerson.maxPictureBytes))
        large.append(contentsOf: [0xFF, 0xD9])
        XCTAssertNil(ChosenPerson(account: friend, name: "小林", picture: large, changedAt: SyncFixtures.t0))
    }

    func testAPayloadSpeaksOnlyForTheOneWhoWroteIt() throws {
        let data = try XCTUnwrap(try sent().encoded())
        XCTAssertNotNil(read(data))
        XCTAssertNil(read(data, creator: third))
        XCTAssertNil(read(data, creator: nil))
        XCTAssertNil(read(data, other: nil))
        XCTAssertNil(read(data, creator: third, other: third))
        XCTAssertNil(read(data, recordID: ChosenPerson.recordID(account: third)))
        XCTAssertNil(read(try payload { $0["account"] = third }))
        XCTAssertNil(ChosenPerson(account: SyncAccountMap.localAlias, name: "小林", picture: nil, changedAt: SyncFixtures.t0))
        XCTAssertFalse(ChosenPerson.recordID(account: friend).contains(friend))
    }

    func testOnlyTheOneOtherPersonOfAZoneReceivesIt() {
        let guestZone = GuestZone.zoneName(for: GuestZone.newID())
        func member(_ account: String?, owner: Bool = false, joined: Bool = true) -> ChosenPerson.Member {
            ChosenPerson.Member(account: account, isOwner: owner, hasJoined: joined)
        }
        var ledger = GuestLedger()
        ledger.join(accountID: friend, at: SyncFixtures.t0)
        func receiver(_ zone: String, _ members: [ChosenPerson.Member], _ ledger: GuestLedger?) -> String? {
            ChosenPerson.receiver(zoneName: zone, me: me, members: members, ledger: ledger)
        }
        let two = [member(me, owner: true), member(friend)]
        XCTAssertEqual(receiver(guestZone, two, ledger), friend)
        XCTAssertEqual(receiver("moments-shared", two, nil), friend)
        // The guest sends theirs to the owner.
        let asGuest = [member(friend, owner: true), member(me)]
        XCTAssertEqual(receiver(guestZone, asGuest, nil), friend)
        XCTAssertEqual(receiver("moments-shared", asGuest, nil), friend)

        // Nobody joined, a third person, or one who may still come in.
        XCTAssertNil(receiver(guestZone, [member(me, owner: true)], ledger))
        XCTAssertNil(receiver(guestZone, [member(me, owner: true), member(friend, joined: false)], ledger))
        XCTAssertNil(receiver(guestZone, two + [member(third)], ledger))
        XCTAssertNil(receiver("moments-shared", two + [member(nil, joined: false)], nil))
        XCTAssertNil(receiver("moments-shared", [member(me, joined: false), member(friend, owner: true)], nil))
        // Someone else than the zone's guest, a zone without its note, a closed one.
        XCTAssertNil(receiver(guestZone, [member(me, owner: true), member(third)], ledger))
        XCTAssertNil(receiver(guestZone, two, nil))
        ledger.close(at: SyncFixtures.at(1))
        XCTAssertNil(receiver(guestZone, two, ledger))
        // Small groups and one's own zones, whoever is in them.
        for zone in ["moments-own", "moments-own-previews", "moments-circle-" + GuestZone.newID(), "moments-with-x"] {
            XCTAssertNil(receiver(zone, two, nil), zone)
        }
    }
}
