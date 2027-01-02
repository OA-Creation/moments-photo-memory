import XCTest
@testable import MomentsCore

final class EditedLookTests: XCTestCase {
    private func look() -> EditedLook { EditedLook(mediaID: "synthetic", width: 400, height: 400) }

    private func take(_ look: inout EditedLook, _ made: String, over old: String?, isCurrent: Bool = true, differs: Bool? = true) -> Bool {
        look.takes(made, width: 400, height: 400, isCurrent: isCurrent, replacing: old, differs: differs)
    }

    func testEveryCopyIsOldUntilTheEditedOneIsMade() {
        var photo = look()
        XCTAssertTrue(photo.isOld("full"))
        XCTAssertTrue(take(&photo, "cropped", over: "full"))
        XCTAssertFalse(photo.isOld("cropped"))
        XCTAssertTrue(photo.isOld("full"), "another device may still send it")
    }

    /// Photos keeps a small version of a picture in iCloud; it may be old.
    func testASmallVersionIsTakenOnlyWhenItsShapeShowsTheEdit() {
        var photo = look()
        photo.edited(width: 400, height: 400, isNewShape: false)
        XCTAssertFalse(take(&photo, "small", over: "full", isCurrent: false, differs: false))
        XCTAssertFalse(take(&photo, "small", over: "edited-by-the-other-mac", isCurrent: false, differs: true))
        XCTAssertTrue(photo.owed)
        XCTAssertTrue(take(&photo, "edited", over: "full"))

        photo.edited(width: 300, height: 400, isNewShape: true)
        photo.edited(width: 300, height: 400, isNewShape: false)
        XCTAssertFalse(photo.takes("small", width: 200, height: 200, isCurrent: false, replacing: "edited", differs: true))
        XCTAssertTrue(photo.takes("cropped", width: 150, height: 200, isCurrent: false, replacing: "edited", differs: true))
        XCTAssertFalse(photo.owed)
    }

    func testASmallVersionFillsAGapAndANewCopyStaysOwed() {
        var photo = look()
        photo.edited(width: 400, height: 400, isNewShape: false)
        XCTAssertTrue(take(&photo, "small", over: nil, isCurrent: false, differs: nil))
        XCTAssertTrue(photo.owed)
        XCTAssertTrue(take(&photo, "small", over: "small", isCurrent: false, differs: false), "again, when it was not sent")
        XCTAssertFalse(take(&photo, "small", over: "arrived", isCurrent: false))
        XCTAssertTrue(take(&photo, "edited", over: "small"))
        XCTAssertFalse(photo.owed)
    }

    func testAnotherShapeIsNotTheEditedPicture() {
        var photo = look()
        XCTAssertFalse(photo.takes("full", width: 360, height: 270, isCurrent: true, replacing: nil, differs: nil))
        XCTAssertTrue(EditedLook.sameShape(4032, 3024, 2048, 1536))
        XCTAssertTrue(EditedLook.sameShape(16_382, 302, 2048, 38))
        XCTAssertTrue(EditedLook.sameShape(0, 0, 2048, 38))
        XCTAssertFalse(EditedLook.sameShape(4032, 3024, 3024, 4032))
    }

    func testBackToTheOriginalAndCroppedAgain() {
        var photo = look()
        XCTAssertTrue(take(&photo, "cropped", over: "full"))
        photo.edited(width: 400, height: 400, isNewShape: true)
        XCTAssertTrue(take(&photo, "full", over: "cropped"))
        XCTAssertFalse(photo.isOld("full"))
        XCTAssertTrue(photo.isOld("cropped"))
        photo.edited(width: 400, height: 400, isNewShape: true)
        XCTAssertTrue(take(&photo, "cropped", over: "full"))
        XCTAssertFalse(photo.isOld("cropped"))
    }

    /// Both Macs make their own copy of one edit, with other bytes.
    func testTwoMacsSettle() {
        var one = look(), two = look()
        XCTAssertTrue(take(&one, "one", over: "full"))
        XCTAssertTrue(take(&two, "two", over: "one", differs: false))
        XCTAssertFalse(one.isOld("two"))
        XCTAssertFalse(two.isOld("one"))

        // Even when each takes the other's for an earlier look.
        one = look(); two = look()
        XCTAssertTrue(take(&one, "one", over: "two"))
        XCTAssertTrue(take(&two, "two", over: "one"))
        var shared = "two", rounds = 0
        while rounds < 20, one.isOld(shared) || two.isOld(shared) {
            rounds += 1
            if shared == "two" { XCTAssertTrue(take(&one, "one", over: shared)); shared = "one" }
            else { XCTAssertTrue(take(&two, "two", over: shared)); shared = "two" }
        }
        XCTAssertLessThan(rounds, 20)
    }

    func testTheOwnZoneIsOwedOnlyTheNewCopy() {
        var photo = look()
        XCTAssertFalse(photo.owesOwnZone("full"))
        XCTAssertTrue(take(&photo, "cropped", over: "full"))
        XCTAssertTrue(photo.owesOwnZone("cropped"))
        photo.ownZoneHas("cropped")
        XCTAssertFalse(photo.owesOwnZone("cropped"))
    }

    func testSketches() {
        let side = EditedLook.sketchSide
        let plain = [UInt8](repeating: 120, count: side * side * 4)
        var noisy = plain
        for index in stride(from: 0, to: noisy.count, by: 3) { noisy[index] = index % 2 == 0 ? 130 : 110 }
        XCTAssertFalse(EditedLook.showsAnother(plain, noisy))
        var covered = plain
        for y in 100..<110 { for x in 60..<90 { for c in 0..<3 { covered[(y * side + x) * 4 + c] = 0 } } }
        XCTAssertTrue(EditedLook.showsAnother(plain, covered))
    }
}
