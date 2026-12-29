import AppKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import UniformTypeIdentifiers
import XCTest
@testable import Moments

/// The invitation picture must hand on exactly the one-time link, also after
/// a chat app made it smaller and packed it again.
@MainActor
final class InvitationCardTests: XCTestCase {
    private let shortLink = "https://www.example.com/share/0a1B2c3D4e5F6g7H8i9J0kLmN#Our_memories"
    private var longLink: String { "https://www.example.com/share/" + String(repeating: "aB3-_xY9", count: 16) + "#%E6%88%91%E4%BB%AC" }

    func testTheCodeInTheFinishedPictureIsExactlyTheLink() throws {
        for style in InvitationCardStyle.allCases {
            for text in [shortLink, longLink] {
                let link: URL = try XCTUnwrap(URL(string: text))
                let picture: CGImage = try XCTUnwrap(InvitationCard.picture(for: link, style: style, page: nil), style.rawValue)
                XCTAssertEqual(picture.width, 1080)
                XCTAssertEqual(picture.height, 1440)
                XCTAssertEqual(InvitationCard.read(picture), text, style.rawValue)
            }
        }
    }

    func testTheCodeSurvivesAChatAppsSmallerPicture() throws {
        for style in InvitationCardStyle.allCases {
            for text in [shortLink, longLink] {
                let link: URL = try XCTUnwrap(URL(string: text))
                let picture: CGImage = try XCTUnwrap(InvitationCard.picture(for: link, style: style, page: nil), style.rawValue)
                let repacked: CGImage = try smallerJPEG(picture, width: 720, quality: 0.5)
                XCTAssertEqual(InvitationCard.read(repacked), text, style.rawValue)
            }
        }
    }

    /// With the page switched on: the code holds the page and the invitation,
    /// also in the smallest copy a chat app was seen to make. The finished
    /// cards are attached for the comparison with the approved pictures.
    func testTheCodeOfAPageCardSurvivesAChatApp() throws {
        let page: URL = try XCTUnwrap(URL(string: "https://example.invalid/moments-photo-memory/"))
        let token: String = "0a1B2c3D4e5F6g7H8i9J0kLmN-_p3Q4r5S6t7U8v9W0xYz"
        let link: URL = try XCTUnwrap(URL(string: "https://www.icloud.com/share/" + token + "#Our_memories"))
        for style in InvitationCardStyle.allCases {
            let picture: CGImage = try XCTUnwrap(InvitationCard.picture(for: link, style: style, page: page), style.rawValue)
            let expected: String = page.absoluteString + "#" + token
            XCTAssertEqual(InvitationCard.read(picture), expected, style.rawValue)
            let repacked: CGImage = try smallerJPEG(picture, width: 540, quality: 0.6)
            XCTAssertEqual(InvitationCard.read(repacked), expected, style.rawValue)
            let attachment = XCTAttachment(image: NSImage(cgImage: picture, size: InvitationCard.size))
            attachment.name = "page-card-" + style.rawValue
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// No card, so the plain link goes out.
    func testALinkThePageWouldRefuseMakesNoPageCard() throws {
        let page: URL = try XCTUnwrap(URL(string: "https://example.invalid/m/"))
        let link: URL = try XCTUnwrap(URL(string: shortLink))
        XCTAssertNil(InvitationCard.picture(for: link, page: page))
        XCTAssertNotNil(InvitationCard.picture(for: link, page: nil))
    }

    /// A missing drawing would leave an empty card without any error.
    func testEveryCardHasItsDrawing() {
        XCTAssertEqual(InvitationCardStyle.allCases.first, .first, "the first card in the row is the one chosen for you")
        for style in InvitationCardStyle.allCases {
            XCTAssertNotNil(NSImage(named: style.artwork), style.artwork)
        }
        var handwriting: Set<String> = []
        for language in ["zh-Hans", "en", "de", nil] {
            let name: String = InvitationCardStyle.fridgeWords(language: language)
            XCTAssertNotNil(NSImage(named: name), name)
            handwriting.insert(name)
        }
        XCTAssertEqual(handwriting.count, 3)
    }

    func testTheMacOffersTheCardOnlyWhileTheInvitationWaits() {
        XCTAssertTrue(InvitationToSend.isOffered(in: .invited))
        for phase: SharingController.Phase in [.notShared, .shared(isOwner: true), .shared(isOwner: false), .signedOut, .checking, .unavailable] {
            XCTAssertFalse(InvitationToSend.isOffered(in: phase))
        }
    }

    func testAPictureWithoutACodeReadsAsNothing() throws {
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let blank: CGImage = try XCTUnwrap(context.makeImage())
        XCTAssertNil(InvitationCard.read(blank))
    }

    private func smallerJPEG(_ image: CGImage, width: Int, quality: Double) throws -> CGImage {
        let height: Int = image.height * width / image.width
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let small: CGImage = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let out: CGImageDestination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, small, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        let source: CGImageSource = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }
}
