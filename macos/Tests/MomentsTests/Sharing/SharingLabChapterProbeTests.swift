import CloudKit
import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// The sharing lab's own look at chapter zones and at the disk, without
/// iCloud: records made here and a temporary folder.
@MainActor
final class SharingLabChapterProbeTests: XCTestCase {
    private var root: URL!
    private let picture = Data([0xFF, 0xD8, 1, 2, 3])

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "lab-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ data: Data, _ path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private func search() throws -> SharingLabChapterProbe.Leftovers {
        try SharingLabChapterProbe.leftovers(
            texts: ["Synthetic words"], hashes: [SharingLabChapterProbe.hash(picture)],
            app: [root.appending(path: "app"), root.appending(path: "not there")], system: [root.appending(path: "system")]
        )
    }

    func testNothingLeftIsFoundAsNothing() throws {
        try write(Data("other words".utf8), "app/cache/words.json")
        try write(Data([0xFF, 0xD8, 9]), "app/cache/other.jpg")
        XCTAssertEqual(try search(), SharingLabChapterProbe.Leftovers())
    }

    func testLeftoversAreFoundByContentWhereverTheyAre() throws {
        try write(picture, "app/Backups/one/renamed")
        try write(picture, "app/.hidden/two.jpg")
        try write(Data(#"{"text":"Synthetic words"}"#.utf8), "app/cache/words.json")
        try write(Data("SQLite format 3\u{0}…Synthetic words".utf8), "app/Moments.store")
        try write(Data("Synthetic words".utf8), "app/Moments.store-wal")
        try write(picture, "system/asset")

        let found = try search()
        XCTAssertEqual(found.pictures, 2)
        XCTAssertEqual(found.texts, 1)
        XCTAssertEqual(found.databaseTraces, 2)
        XCTAssertEqual(found.systemCopies, 1)
        XCTAssertEqual(found.unread, 0)
        XCTAssertEqual(found.kinds, ["jpg", "json", "no extension"])
    }

    func testARecordIsDescribedByFieldsTextsAndPictureHash() throws {
        try write(picture, "asset.jpg")
        let zone = CKRecordZone.ID(zoneName: "moments-chapter-lab", ownerName: "_synthetic_account")
        let record = CKRecord(recordType: "PreviewAsset", recordID: CKRecord.ID(recordName: "opaque", zoneID: zone))
        record["preview"] = CKAsset(fileURL: root.appending(path: "asset.jpg"))
        record["latitude"] = 0.0125
        record.encryptedValues["text"] = "Synthetic words"

        guard case .object(let zoneValue) = SharingLabChapterProbe.describe(zone, mine: true, records: [record]),
              case .array(let records)? = zoneValue["records"], case .object(let value)? = records.first else {
            return XCTFail("no description")
        }
        XCTAssertEqual(zoneValue["chapter"], .string("lab"))
        XCTAssertEqual(zoneValue["others"], .int(0))
        XCTAssertEqual(zoneValue["publicPermission"], .string("no share"))
        XCTAssertEqual(value["fields"], .array([.string("latitude"), .string("preview"), .string("text")]))
        XCTAssertEqual(value["strings"], .array([.string("Synthetic words")]))
        XCTAssertEqual(value["hash"], .string(SharingLabChapterProbe.hash(picture)))
        XCTAssertEqual(value["takenOut"], .bool(false))

        let json = String(decoding: try JSONEncoder().encode(SharingLabValue.object(zoneValue)), as: UTF8.self)
        XCTAssertFalse(json.contains("_synthetic_account"), "an account's ID must not reach the results")
        XCTAssertFalse(json.contains("0.0125"), "a coordinate must not reach the results")
    }

    func testEveryOperationIsRefusedOutsideTheDevelopmentEnvironment() async throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        for environment in ["production", "none"] {
            let remote = SharingLabRemote(
                mailbox: SharingLabMailbox(folder: root.appending(path: "mailbox")), sharing: SharingController(),
                container: container, originals: root, previews: nil, environment: { environment }
            )
            for op in SharingLabChapterProbe.operations {
                do {
                    _ = try await remote.perform(SharingLabCommand(id: "1", op: op))
                    XCTFail("\(op) ran in \(environment)")
                } catch let error as SharingLabError {
                    XCTAssertTrue("\(error)".contains("development"), "\(op): \(error)")
                }
            }
        }
    }
}
