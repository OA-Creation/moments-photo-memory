import Foundation
import MomentsCore
import Photos
import XCTest
@testable import Moments

/// Where a photo's original is and what the large viewer says when a load
/// came back without it: made-up files in a temporary folder and made-up
/// answers from Photos, never the real library.
final class OriginalAvailabilityTests: XCTestCase {
    private func bookmark(_ url: URL) -> Data {
        Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(url.path.utf8)
    }

    private func noPhotos(_ identifier: String) -> Bool {
        XCTFail("only a Photos item asks Photos")
        return false
    }

    private func photosItem(access: OriginalWhereabouts.PhotosAccess, exists: Bool) -> OriginalWhereabouts {
        OriginalAvailability.whereabouts(bookmark: nil, photosLocalIdentifier: "synthetic-local", photosAccess: access) { (_: String) -> Bool in
            exists
        }
    }

    private func temporaryFile() throws -> URL {
        let file: URL = FileManager.default.temporaryDirectory.appending(path: "original-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8]).write(to: file)
        return file
    }

    func testAFileThatIsThereIsPresent() throws {
        let file: URL = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let found: OriginalWhereabouts = OriginalAvailability.whereabouts(bookmark: bookmark(file), photosLocalIdentifier: nil, photosAccess: .full, photosAssetExists: noPhotos)
        XCTAssertEqual(found, .file(.present))
    }

    func testADeletedFileIsMissing() throws {
        let file: URL = try temporaryFile()
        let data: Data = bookmark(file)
        try FileManager.default.removeItem(at: file)

        let found: OriginalWhereabouts = OriginalAvailability.whereabouts(bookmark: data, photosLocalIdentifier: nil, photosAccess: .full, photosAssetExists: noPhotos)
        XCTAssertEqual(found, .file(.missing))
    }

    func testAFileOnADiskThatIsNotConnectedSaysSo() {
        let file = URL(fileURLWithPath: "/Volumes/Synthetic Disk \(UUID().uuidString)/photo.jpg")

        let found: OriginalWhereabouts = OriginalAvailability.whereabouts(bookmark: bookmark(file), photosLocalIdentifier: nil, photosAccess: .full, photosAssetExists: noPhotos)
        XCTAssertEqual(found, .file(.diskNotConnected))
    }

    func testPhotosIsAskedOnlyWithAccess() {
        XCTAssertEqual(photosItem(access: .full, exists: true), .photos(access: .full, exists: true))
        XCTAssertEqual(photosItem(access: .full, exists: false), .photos(access: .full, exists: false))
        XCTAssertEqual(photosItem(access: .limited, exists: false), .photos(access: .limited, exists: false))
        let withoutAccess: OriginalWhereabouts = OriginalAvailability.whereabouts(
            bookmark: nil, photosLocalIdentifier: "synthetic-local", photosAccess: .notAllowed, photosAssetExists: noPhotos)
        XCTAssertEqual(withoutAccess, .photos(access: .notAllowed, exists: nil))
    }

    func testAPhotoWithoutAnOriginalHereIsNowhere() {
        let found: OriginalWhereabouts = OriginalAvailability.whereabouts(bookmark: nil, photosLocalIdentifier: nil, photosAccess: .full, photosAssetExists: noPhotos)
        XCTAssertEqual(found, .nowhere)
    }

    func testPhotosAccessFollowsWhatMacOSAllows() {
        XCTAssertEqual(OriginalAvailability.photosAccess(.authorized), .full)
        XCTAssertEqual(OriginalAvailability.photosAccess(.limited), .limited)
        XCTAssertEqual(OriginalAvailability.photosAccess(.denied), .notAllowed)
        XCTAssertEqual(OriginalAvailability.photosAccess(.restricted), .notAllowed)
        XCTAssertEqual(OriginalAvailability.photosAccess(.notDetermined), .notAllowed)
    }

    /// A load that came back empty, with what the file system, Photos and
    /// the network said, and the line the viewer shows for it.
    func testAFailedLoadSaysWhy() throws {
        let file: URL = try temporaryFile()
        let data: Data = bookmark(file)
        try FileManager.default.removeItem(at: file)
        let gone: OriginalWhereabouts = OriginalAvailability.whereabouts(bookmark: data, photosLocalIdentifier: nil, photosAccess: .full, photosAssetExists: noPhotos)

        XCTAssertEqual(OriginalProblem.diagnose(gone, isOnline: true), .gone)
        XCTAssertEqual(OriginalProblem.diagnose(photosItem(access: .full, exists: true), isOnline: false), .needsNetwork)
        XCTAssertEqual(OriginalProblem.diagnose(photosItem(access: .full, exists: true), isOnline: true), .couldNotOpen,
                       "online, the network is not why")
        XCTAssertEqual(OriginalProblem.diagnose(photosItem(access: .full, exists: false), isOnline: false), .gone)
        XCTAssertEqual(OriginalProblem.diagnose(.photos(access: .notAllowed, exists: nil), isOnline: true), .noPhotosAccess)
        XCTAssertNil(OriginalProblem.diagnose(.nowhere, isOnline: false), "a partner's photo only ever has its preview")

        let there: URL = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: there) }
        let present: OriginalWhereabouts = OriginalAvailability.whereabouts(bookmark: bookmark(there), photosLocalIdentifier: nil, photosAccess: .full, photosAssetExists: noPhotos)
        XCTAssertEqual(OriginalProblem.diagnose(present, isOnline: false), .couldNotOpen, "a file that is there but didn't open")
    }

    func testEachReasonHasItsOwnLine() {
        let lines: [ViewerOriginalNote] = OriginalProblem.allCases.map { (problem: OriginalProblem) -> ViewerOriginalNote in
            ViewerOriginalNote(problem)
        }
        XCTAssertEqual(Set(lines.map(\.identifier)).count, OriginalProblem.allCases.count)
        XCTAssertEqual(Set(lines.map(\.text)).count, OriginalProblem.allCases.count)
        // The two lines that were there before keep their names.
        XCTAssertEqual(ViewerOriginalNote(.diskNotConnected).identifier, "viewer.diskNotConnected")
        XCTAssertEqual(ViewerOriginalNote(.gone).identifier, "viewer.originalMissing")
        // The UI test finds the line with no named reason by this name.
        XCTAssertEqual(ViewerOriginalNote(.couldNotOpen).identifier, "viewer.originalCouldNotOpen")
    }
}
