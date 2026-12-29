import XCTest
@testable import MomentsCore

final class FriendSavedPictureTests: XCTestCase {
    private typealias Names = FriendSavedPicture.Known<[String]>
    private typealias CloudID = FriendSavedPicture.Known<String>
    private let random = "0123456789abcdef0123456789abcdef"

    private func answer(
        here: Bool = false, _ names: Names, _ cloudID: CloudID, list: Set<String>? = ["cloud-saved"]
    ) -> FriendSavedPicture.Answer {
        FriendSavedPicture.answer(
            savedOnThisDevice: here, fileNames: names, cloudIdentifier: cloudID, markedCloudIdentifiers: list
        )
    }

    func testEachMarkAloneIsEnough() {
        let marked = FriendSavedPicture.newFileName()
        XCTAssertEqual(answer(here: true, .notAskedYet, .notAskedYet, list: nil), .yes)
        XCTAssertEqual(answer(.known([marked]), .notAskedYet, list: nil), .yes)
        XCTAssertEqual(answer(.notAskedYet, .known("cloud-saved")), .yes)
        XCTAssertEqual(answer(.known(["IMG_1.JPG"]), .known("cloud-saved")), .yes, "a renamed copy")
    }

    func testTheMarkCountsOnAnyResource() {
        let edited = ["FullSizeRender.jpg", "Adjustments.plist", FriendSavedPicture.newFileName()]
        XCTAssertEqual(answer(.known(edited), .hasNone), .yes)
    }

    func testAnOrdinaryPhotoIsNeverHeldBackOnceAsked() {
        XCTAssertEqual(answer(.known(["IMG_0001.HEIC"]), .known("cloud-own")), .no)
        XCTAssertEqual(answer(.known(["IMG_0001.HEIC"]), .hasNone, list: nil), .no, "iCloud Photos is off")
        XCTAssertEqual(answer(.known(["IMG_0001.HEIC"]), .known("cloud-own"), list: []), .no)
    }

    func testAMissingFileNameDoesNotBlockForEver() {
        XCTAssertEqual(answer(.hasNone, .known("cloud-own")), .no)
        XCTAssertEqual(answer(.known([]), .hasNone), .no)
    }

    func testWhatIsNotKnownYetIsNotTakenForOrdinary() {
        XCTAssertEqual(answer(.notAskedYet, .notAskedYet), .notKnownYet, "the light scan knows neither")
        XCTAssertEqual(answer(.notAskedYet, .hasNone), .notKnownYet)
        XCTAssertEqual(answer(.known(["IMG_0001.HEIC"]), .notAskedYet), .notKnownYet)
        XCTAssertEqual(answer(.hasNone, .known("cloud-own"), list: nil), .notKnownYet, "the list could not be read")
    }

    func testNewNamesAreMarkedAndSayNothing() {
        let names = Set((0..<50).map { _ in FriendSavedPicture.newFileName() })
        XCTAssertEqual(names.count, 50)
        XCTAssertTrue(names.allSatisfy(FriendSavedPicture.isMarked(fileName:)))
    }

    func testCopiesOfAMarkedFileStayMarked() {
        let copies = [
            "MomentsSaved1-\(random).jpg", "MomentsSaved1-\(random) 2.jpg", "MomentsSaved1-\(random) (1).jpg",
            "MomentsSaved1-\(random)(1).jpg", "MomentsSaved1-\(random) copy.jpg", "MomentsSaved1-\(random) copy 3.jpg",
            "MomentsSaved1-\(random) Kopie 2.jpg", "MomentsSaved1-\(random)的副本.jpg", "MomentsSaved1-\(random) 拷贝 2.jpg",
            "MomentsSaved1-\(random).HEIC", "MOMENTSSAVED1-\(random.uppercased()).JPEG", "MomentsSaved1-\(random)",
            " MomentsSaved1-\(random).jpg\n", "MomentsSaved12-\(random).png",
        ]
        for name in copies { XCTAssertTrue(FriendSavedPicture.isMarked(fileName: name), name) }
    }

    func testOtherNamesAreNot() {
        let others = [
            "", ".jpg", "IMG_0001.HEIC", "MomentsSaved.jpg", "MomentsSaved1-.jpg", "MomentsSaved1-holiday.jpg",
            "MomentsSaved1-\(random.dropLast()).jpg", "MomentsSaved1-\(random)0.jpg", "MomentsSaved-\(random).jpg",
            "My MomentsSaved1-\(random).jpg", "MomentsSaved1-\(random) at the sea.jpg", "MomentsSaved1-\(random).jpg.zip.old",
            "\(random).jpg",
        ]
        for name in others { XCTAssertFalse(FriendSavedPicture.isMarked(fileName: name), name) }
    }
}
