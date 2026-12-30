import CloudKit
import Foundation
import ImageIO
import MomentsCore
import XCTest
@testable import Moments

/// The sharing lab's own look at chapter zones and at the disk, without
/// iCloud: records made here and a temporary folder.
@MainActor
final class SharingLabChapterProbeTests: XCTestCase {
    private var root: URL!
    private var picture = Data()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "lab-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "library"), withIntermediateDirectories: true)
        picture = try gradient(hue: 0)
    }

    private func gradient(hue: Double) throws -> Data {
        let file = root.appending(path: "gradient.jpg")
        try SharingLabRemote.writeImage(to: file, hue: hue)
        return try Data(contentsOf: file)
    }

    /// The same picture as the app's thumbnails are: smaller, encoded again.
    private func thumbnail() throws -> Data {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture as CFData, nil))
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary
        let image = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options))
        let data = NSMutableData()
        let out = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(out, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        return data as Data
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ data: Data, _ path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private func search(
        texts: [String] = ["Synthetic words"], pictures: [SharingLabChapterProbe.Picture]? = nil
    ) throws -> SharingLabChapterProbe.Leftovers {
        try SharingLabChapterProbe.leftovers(
            texts: texts, pictures: pictures ?? [XCTUnwrap(SharingLabChapterProbe.Picture(picture))],
            library: root.appending(path: "library"),
            app: [root.appending(path: "app"), root.appending(path: "not there")], system: [root.appending(path: "system")]
        )
    }

    func testNothingLeftIsFoundAsNothing() throws {
        try write(Data("other words".utf8), "library/words.json")
        for step in 1..<12 { try write(gradient(hue: Double(step) / 12), "library/\(step).jpg") }
        XCTAssertEqual(try search(), SharingLabChapterProbe.Leftovers())
    }

    func testLeftoversAreFoundByContentWhereverTheyAre() throws {
        try write(picture, "library/Backups/one/renamed")
        try write(thumbnail(), "app/.hidden/two.jpg")
        try write(Data(#"{"text":"Synthetic words"}"#.utf8), "app/words.json")
        try write(Data("SQLite format 3\u{0} Synthetic words".utf8), "library/Moments.store")
        try write(Data("page".utf8) + picture, "library/Moments.store-wal")
        try write(picture, "system/asset")

        let found = try search()
        XCTAssertEqual(found.pictures, 2)
        XCTAssertEqual(found.texts, 1)
        XCTAssertEqual(found.databaseTraces, 2)
        XCTAssertEqual(found.systemCopies, 1)
        XCTAssertEqual(found.unread, 0)
        XCTAssertEqual(found.kinds, ["jpg", "json", "no extension"])
    }

    func testAnUnreadableFileIsCountedAndAnEmptySearchIsRefused() throws {
        try write(picture, "library/locked/one.jpg")
        let locked = root.appending(path: "library/locked").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked) }
        XCTAssertEqual(try search().unread, 1)

        XCTAssertThrowsError(try search(texts: [], pictures: []))
        XCTAssertThrowsError(try search(texts: [""]))
        XCTAssertThrowsError(try search(texts: ["Words with \"quotes\""]))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked)
        try FileManager.default.removeItem(at: root.appending(path: "library"))
        XCTAssertThrowsError(try search(), "a missing library folder proves nothing")
    }

    func testARecordIsDescribedByFieldsTextsAndPictureHash() throws {
        try write(picture, "asset.jpg")
        let zone = CKRecordZone.ID(zoneName: "moments-chapter-lab", ownerName: "_synthetic_account")
        let record = CKRecord(recordType: "PreviewAsset", recordID: CKRecord.ID(recordName: "opaque", zoneID: zone))
        record["preview"] = CKAsset(fileURL: root.appending(path: "asset.jpg"))
        record["latitude"] = 0.0125
        record["updatedBy"] = "_synthetic_account"
        record.encryptedValues["text"] = "Synthetic words"

        guard case .object(let zoneValue) = SharingLabChapterProbe.describe(zone, mine: true, records: [record]),
              case .array(let records)? = zoneValue["records"], case .object(let value)? = records.first else {
            return XCTFail("no description")
        }
        XCTAssertEqual(zoneValue["chapter"], .string("moments-chapter-lab"))
        XCTAssertEqual(zoneValue["others"], .int(0))
        XCTAssertEqual(zoneValue["publicPermission"], .string("no share"))
        XCTAssertEqual(value["fields"], .array([.string("latitude"), .string("preview"), .string("text"), .string("updatedBy")]))
        XCTAssertEqual(value["strings"], .array([.string("Synthetic words")]))
        guard case .string(let known)? = value["picture"] else { return XCTFail("no picture") }
        let decoded = try JSONDecoder().decode(SharingLabChapterProbe.Picture.self, from: Data(known.utf8))
        XCTAssertEqual(decoded, SharingLabChapterProbe.Picture(picture))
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
                container: container, originals: root, previews: nil, environment: { () -> String in environment }
            )
            let probes = [
                SharingLabChapterProbe.operations, SharingLabGateProbe.operations, SharingLabRequestProbe.operations,
                SharingLabStopProbe.operations, SharingLabSpellingProbe.operations, SharingLabEngineProbe.operations,
            ]
            for op in probes.reduce(Set<String>(), { (all: Set<String>, one: Set<String>) -> Set<String> in all.union(one) }) {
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
