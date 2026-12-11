import Foundation
import XCTest
@testable import MomentsCore

/// Regression tests for VM2-BUG-1: pasting full chat messages containing prose,
/// markdown code fences, or stray braces around a film invite JSON payload.
final class FilmInviteChatPasteTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)
    private let validJSON = #"{"type":"moments-film-invite","relay":"https://film.example.org/","code":"chat-code-99","expires":"2026-12-12T00:00:00Z"}"#

    func testExtractsInviteFromChatMessageWithProseAndMarkdownFence() throws {
        let pasted = """
        Here is your invite for our chapter films:
        ```json
        \(validJSON)
        ```
        Paste this into Moments when you get home!
        """
        let invite = try FilmInvite.parse(text: pasted, now: now).get()
        XCTAssertEqual(invite.relay.absoluteString, "https://film.example.org")
        XCTAssertEqual(invite.code, "chat-code-99")
    }

    func testExtractsInviteWhenEarlierProseHasUnmatchedBraceOrOtherJSONObject() throws {
        let withStrayBrace = """
        Hey {friend, copy this block:
        ```json
        \(validJSON)
        ```
        """
        let first = try FilmInvite.parse(text: withStrayBrace, now: now).get()
        XCTAssertEqual(first.code, "chat-code-99")

        let withEarlierJSON = """
        Status: {"ok": true, "note": "contains } brace"}
        Invite: \(validJSON)
        """
        let second = try FilmInvite.parse(text: withEarlierJSON, now: now).get()
        XCTAssertEqual(second.code, "chat-code-99")
    }

    func testPreservesSpecificExpiredAndBadAddressProblemsInsideChatProse() {
        let expiredChat = """
        Old invite:
        ```json
        {"type":"moments-film-invite","relay":"https://film.example.org","code":"old","expires":1000000}
        ```
        """
        XCTAssertEqual(FilmInvite.parse(text: expiredChat, now: Date(timeIntervalSince1970: 1000)), .failure(.expired))

        let badAddressChat = """
        Try this:
        ```json
        {"type":"moments-film-invite","relay":"http://film.example.org","code":"bad"}
        ```
        """
        XCTAssertEqual(FilmInvite.parse(text: badAddressChat, now: now), .failure(.badAddress))

        XCTAssertEqual(FilmInvite.parse(text: "Just a normal chat message without any invite.", now: now), .failure(.notAnInvite))
    }
}
