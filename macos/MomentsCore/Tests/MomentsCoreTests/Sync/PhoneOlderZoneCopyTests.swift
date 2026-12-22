import Foundation
import XCTest
@testable import MomentsCore

/// The zone's first copy of a memory can be older than an edit made on the
/// phone. The edit stays. All records are synthetic.
final class PhoneOlderZoneCopyTests: XCTestCase {
    typealias F = SyncFixtures
    /// `startShared` false: the photo was never shared before.
    func run(_ startShared: Bool) throws -> String? {
        let shared = InMemorySyncServer(), mine = InMemorySyncServer()
        let mac = try ModelDevice(kind: .mac, isOwner: true, sharedZone: shared, ownZone: mine, records: [F.trip("open"), F.trip("secret"), F.media("photo", trip: startShared ? "open" : "secret")])
        let phone = try ModelDevice(kind: .phone, isOwner: true, sharedZone: shared, ownZone: mine)
        mac.sharedTrips = ["open"]
        for _ in 0..<3 { mac.macSync(); phone.phoneSync(); phone.phoneCatchUp() }
        func move(_ t: String, _ s: Double) { var p = mac.local.record(for: SyncRecordKey(.mediaItem, "photo"))!; p["tripID"] = .reference(t); p["updatedAt"] = .date(F.at(s)); mac.macEdit(p) }
        if startShared { move("secret", 100); mac.syncOwnZone(); phone.phoneSync() }
        phone.phoneWrite(F.memory("w", media: "photo", text: "first", at: 110))
        phone.phoneSync(); phone.phoneCatchUp(); mac.macSync()
        // offline edit on the phone, while the Mac shares the photo
        phone.phoneWrite(F.memory("w", media: "photo", text: "second", at: 200))
        move("open", 210); mac.macSync(); mac.macSync()
        for _ in 0..<4 { phone.phoneSync(); phone.phoneCatchUp(); phone.phoneSync(); mac.macSync() }
        let texts = (Array(phone.local.records.values) + Array(mac.local.records.values)).filter { $0.type == .memory || $0.type == .memoryRevision }.compactMap { $0.string("text") }
        return "startShared \(startShared): phone=\(phone.text(of: "w") ?? "nil") mac=\(mac.text(of: "w") ?? "nil") kept=\(texts.contains("second"))"
    }
    func testALaterEditSurvivesTheZonesFirstOlderCopy() throws {
        for startShared in [false, true] {
            XCTAssertEqual(try run(startShared), "startShared \(startShared): phone=second mac=second kept=true")
        }
    }
}
