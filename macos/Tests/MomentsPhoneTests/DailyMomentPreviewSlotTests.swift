import SwiftUI
import XCTest
@testable import MomentsPhone

/// A daily photo stays inside its slot, whatever its shape: 48 by 48 in "Keep
/// in Chapter", 52 by 52 on Recent, 4 to 3 in the feed.
@MainActor
final class DailyMomentPreviewSlotTests: XCTestCase {
    func testThePreviewIsNeverLargerThanItsSlot() {
        let slots: [CGSize] = [CGSize(width: 48, height: 48), CGSize(width: 52, height: 52), CGSize(width: 320, height: 240)]
        let photos: [CGSize] = [CGSize(width: 180, height: 120), CGSize(width: 120, height: 180), CGSize(width: 150, height: 150)]
        for slot in slots {
            XCTAssertEqual(size(of: nil, in: slot), slot, "no photo yet")
            for photo in photos {
                XCTAssertEqual(size(of: photo, in: slot), slot, "a photo of \(photo)")
            }
        }
    }

    private func size(of photo: CGSize?, in slot: CGSize) -> CGSize {
        let image: UIImage? = photo.map { (size: CGSize) -> UIImage in
            UIGraphicsImageRenderer(size: size).image { (context: UIGraphicsImageRendererContext) -> Void in
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        return UIHostingController(rootView: DailyMomentPreviewSlot(image: image)).sizeThatFits(in: slot)
    }
}
