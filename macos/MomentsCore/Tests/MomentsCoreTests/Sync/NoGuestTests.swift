import XCTest
@testable import MomentsCore

/// Without a guest nothing changes against version 1.2.1.
///
/// `ends` are the digests v1.2.1's own package gives for the same days: put
/// `TwoPeopleDay.swift` into a checkout of the tag `v1.2.1` and print
/// `TwoPeopleDay.digest(try TwoPeopleDay(seed: seed).play())`. The numbers left
/// out are days that meet a fault v1.2.1 fixed after this code was begun; with
/// v1.2.1 merged in, all of 1...200 are the same.
final class NoGuestTests: XCTestCase {
    private static let ends: [UInt64: String] = [
        1: "8ea725839d986d95", 2: "f094034c1a8a9860", 3: "c281a57aaf9012d", 4: "8502c21915fc610b", 5: "c20bb3344d8cd204",
        6: "79f9ad9e12e1085a", 7: "9b28b9f307d2b38a", 9: "69c04328ab28d275", 12: "a250354e7b66be0b", 13: "da884bc4e0e6a63a",
        14: "a401609403b7182b", 15: "a5f19eb122b7a3ed", 16: "7e700e729023ef5b", 17: "67a64f12c8836584", 18: "d482a5f6612463f0",
        19: "61a7ea1864636dad", 20: "5c525bc0608e876a", 21: "40dc958299b5d8d2", 22: "51ce674fbe8fe7e9", 23: "5fd3a71a673365e3",
        24: "3f33793e45443379", 25: "f3a38c4192e98970", 29: "4c8c3ac867b22c01", 30: "32219a89f331ca00", 31: "cd2341e09210494d",
        32: "94c0ea9df99f1780", 34: "c1e7025155eaed75", 36: "c896d3c9d21fafa", 37: "d58186e385b3b219", 38: "47b47ec41d83fed4",
        39: "2b33484463994828", 40: "dd157864c80b1a24", 42: "c6af5ce1995552ff", 43: "c4cfb9f8f084051", 44: "5c7ccba771a7a33f",
        45: "e09a204499e72849", 46: "6bcc7fd26c5d62f8", 47: "b514ae1441061536", 48: "468ec805bc61d4b5", 49: "cd8d2686420c5fad"
    ]

    /// What a device of this version has: the list, the marks, the view of
    /// the partner's zone and the newer format.
    private static func additions() -> TwoPeopleDay.Additions {
        var lists: [String: BroughtByOthers] = [:]
        func list(_ device: TwoPeopleDay.Device) -> BroughtByOthers { lists[device.id]! }
        var all = TwoPeopleDay.Additions()
        all.begin = {
            lists[$0.id] = BroughtByOthers(file: $0.folder.appendingPathComponent(BroughtByOthers.fileName))
            list($0).begin([], me: $0.account, everHadGuests: false)
        }
        all.sharedStore = { device in
            try PartnerZoneView(library: device.library, currentAccountID: device.account, partnerAccountID: device.other, guests: .none, brought: list(device), everything: { [weak device] in device?.rows ?? [] })
        }
        all.ownRegistry = { SyncDeviceRegistry(file: $1, deviceID: $0.id, platform: "macOS", appVersion: "x", reads: SyncFormat.newest(in: .own), wants: SyncFormat.current) }
        all.connect = { $0.own.coordinator.marks = list($0) }
        all.wrote = { device, row in list(device).wrote(row, me: device.account) { device.library.record(for: $0) } }
        all.look = { _ = list($0).look($0.rows, me: $0.account) }
        return all
    }

    func testTheSameDayEndsAsInVersion121() throws {
        for (seed, end) in Self.ends {
            XCTAssertEqual(TwoPeopleDay.digest(try TwoPeopleDay(seed: seed).play()), end, "day \(seed), before anything is switched on")
            XCTAssertEqual(TwoPeopleDay.digest(try TwoPeopleDay(seed: seed, additions: Self.additions()).play()), end, "day \(seed)")
        }
    }
}
