import Foundation
import XCTest
@testable import MomentsCore

final class InvitationPageTests: XCTestCase {
    private let page = URL(string: "https://example.invalid/m/")!

    /// Turning this on sends people to the page: only once its button is tested.
    func testNoCardPointsToThePageYet() {
        XCTAssertNil(InvitationPage.address)
    }

    func testTheInvitationGoesAfterTheHashWithoutTheTitle() throws {
        for text in ["https://www.icloud.com/share/0a1B-2c3_D4", "https://www.icloud.com/share/0a1B-2c3_D4#Our_memories"] {
            let link = InvitationPage.link(for: try XCTUnwrap(URL(string: text)), page: page)
            XCTAssertEqual(link?.absoluteString, "https://example.invalid/m/#0a1B-2c3_D4")
        }
    }

    func testAnythingButAnICloudShareLinkIsRefused() throws {
        for text in [
            "http://www.icloud.com/share/abc", "https://icloud.com/share/abc", "https://www.icloud.com.example.invalid/share/abc",
            "https://someone@www.icloud.com/share/abc", "https://www.icloud.com:8443/share/abc",
            "https://www.icloud.com/share/abc?next=x", "https://www.icloud.com/share/", "https://www.icloud.com/share/abc/def",
            "https://www.icloud.com/share/a%2Fb", "https://www.icloud.com/photos/abc", "https://example.invalid/share/abc",
        ] {
            XCTAssertNil(InvitationPage.link(for: try XCTUnwrap(URL(string: text)), page: page), text)
        }
    }

    func testThePageItselfMustBeAPlainHTTPSAddress() throws {
        let invitation = try XCTUnwrap(URL(string: "https://www.icloud.com/share/abc"))
        for text in ["http://example.invalid/m/", "https://example.invalid/m/#x", "moments://open"] {
            XCTAssertNil(InvitationPage.link(for: invitation, page: try XCTUnwrap(URL(string: text))), text)
        }
    }
}
