import XCTest
@testable import MomentsCore

/// Which part of a photo stays visible when it fills a frame of another
/// shape: whole faces first.
final class CoverCropFacesTests: XCTestCase {
    private typealias Rect = CoverCrop.Rect
    private typealias Size = CoverCrop.Size

    private func shown(_ faces: [Rect], _ image: Size, _ box: Size) throws -> Rect {
        let focus = try XCTUnwrap(CoverCrop.focus(keeping: faces, imageSize: image, boxSize: box))
        return CoverCrop.visibleNormalizedRect(imageSize: image, boxSize: box, focus: focus)
    }

    private func holds(_ shown: Rect, _ face: Rect) -> Bool {
        shown.x <= face.x + 1e-9 && shown.y <= face.y + 1e-9 && shown.maxX >= face.maxX - 1e-9 && shown.maxY >= face.maxY - 1e-9
    }

    func testAFaceAnywhereStaysWholeInEveryShape() throws {
        let images = [Size(width: 1500, height: 1000), Size(width: 1000, height: 1500), Size(width: 4000, height: 1000), Size(width: 1000, height: 1000)]
        let boxes = [Size(width: 170, height: 260), Size(width: 340, height: 200), Size(width: 420, height: 595)]
        for image in images {
            for box in boxes {
                for x in [0.0, 0.2, 0.45, 0.7, 0.92] {
                    for y in [0.0, 0.3, 0.6, 0.9] {
                        let face = Rect(x: x, y: y, width: 0.08, height: 0.1)
                        XCTAssertTrue(holds(try shown([face], image, box), face), "\(image) in \(box), face at \(x), \(y)")
                    }
                }
            }
        }
    }

    func testSeveralFacesStayTogetherWhenTheyFit() throws {
        let image = Size(width: 1500, height: 1000), box = Size(width: 300, height: 300)
        let faces = (0..<5).map { Rect(x: 0.02 + Double($0) * 0.12, y: 0.3, width: 0.08, height: 0.12) }
        let visible = try shown(faces, image, box)
        for face in faces { XCTAssertTrue(holds(visible, face), "\(face)") }
    }

    func testFacesThatFitWithoutTheirHairStayWhole() throws {
        // Two people side by side, 3:4, next to a 9:16 photo in a pair.
        let two = [Rect(x: 0.08, y: 0.30, width: 0.35, height: 0.27), Rect(x: 0.56, y: 0.32, width: 0.34, height: 0.26)]
        let pair = try shown(two, Size(width: 750, height: 1000), Size(width: 160, height: 244))
        for face in two { XCTAssertTrue(holds(pair, face), "\(face) in \(pair)") }
        // One large face in a landscape photo made lower for its words.
        let one = Rect(x: 0.3, y: 0.25, width: 0.36, height: 0.5)
        let low = try shown([one], Size(width: 1333, height: 1000), Size(width: 338, height: 152))
        XCTAssertTrue(holds(low, one), "\(low)")
    }

    func testTheLargestFaceWinsWhenTheyDoNotFit() throws {
        let image = Size(width: 1500, height: 1000), box = Size(width: 170, height: 260)
        let small = Rect(x: 0.02, y: 0.3, width: 0.06, height: 0.09), large = Rect(x: 0.75, y: 0.3, width: 0.15, height: 0.22)
        let visible = try shown([small, large], image, box)
        XCTAssertTrue(holds(visible, large))
        XCTAssertFalse(holds(visible, small))
    }

    func testAFaceLargerThanTheFrameKeepsItsEyes() throws {
        let face = Rect(x: 0.2, y: 0.1, width: 0.6, height: 0.8)
        let visible = try shown([face], Size(width: 1000, height: 1500), Size(width: 340, height: 160))
        let eyes = face.y + face.height * 0.35
        XCTAssertTrue(visible.y < eyes && visible.maxY > eyes)
    }

    func testNoFacesGiveNoFocusAndAnUncroppedPhotoNeedsNone() {
        let image = Size(width: 1500, height: 1000)
        XCTAssertNil(CoverCrop.focus(keeping: [], imageSize: image, boxSize: Size(width: 100, height: 300)))
        XCTAssertFalse(CoverCrop.hidesPart(imageSize: image, boxSize: Size(width: 300, height: 200)))
        XCTAssertTrue(CoverCrop.hidesPart(imageSize: image, boxSize: Size(width: 170, height: 260)))
    }
}
