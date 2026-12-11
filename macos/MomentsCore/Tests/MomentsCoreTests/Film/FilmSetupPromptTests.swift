import Foundation
import XCTest
@testable import MomentsCore

final class FilmSetupPromptTests: XCTestCase {
    func testClaudeSetupPromptCoversRelaySetupProtocolAndPrivacyCleanlinessInAllLanguages() throws {
        let requiredTokens = [
            "moments-film-studio/relay",
            "node admin.js set-model",
            "node admin.js invite --owner",
            "claude.ai/code",
            "Node.js 22",
            "POST /v1/join",
            "302a300506032b6570032100",
            "X-Device",
            "X-Time",
            "X-Sig",
            "METHOD\\nPATH\\nTIME\\nsha256Hex(body)",
            "GET /v1/me",
            "POST /v1/invites",
            "GET /v1/devices",
            "PATCH /v1/devices/:id",
            "DELETE /v1/devices/:id",
            "POST /v1/resume",
            "POST /v1/jobs",
            "PUT /v1/jobs/:id/package",
            "GET /v1/jobs/:id",
            "DELETE /v1/jobs/:id",
            "/w/:job/",
            "https://film.example.org",
            "moments-film-invite",
        ]

        let forbiddenPatterns = [
            #"/(?:Users|home)/(?!Shared/)[^/\s]+/"#,
            #"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{24,})"#,
            #"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----"#,
            #"\bP\d{4}\b"#,
        ]

        let referenceNow = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:00:00Z

        for language in FilmSetupPrompt.Language.allCases {
            let prompt = FilmSetupPrompt.claudeSetupPrompt(language: language)
            for token in requiredTokens {
                XCTAssertTrue(prompt.contains(token), "Missing \(token) in \(language.rawValue) prompt")
            }
            for pattern in forbiddenPatterns {
                let regex = try NSRegularExpression(pattern: pattern)
                let range = NSRange(prompt.startIndex..., in: prompt)
                XCTAssertNil(regex.firstMatch(in: prompt, range: range), "Privacy pattern \(pattern) matched in \(language.rawValue) prompt")
            }
            // The prompt's example JSON block must be directly parseable by FilmInvite.parse(text:).
            let parsed = FilmInvite.parse(text: prompt, now: referenceNow)
            switch parsed {
            case .success(let invite):
                XCTAssertEqual(invite.relay.absoluteString, "https://film.example.org")
                XCTAssertFalse(invite.code.isEmpty)
            case .failure(let problem):
                XCTFail("Example invite block in \(language.rawValue) prompt failed to parse: \(problem)")
            }
        }
    }

    func testPromptLanguageResolutionMapsPreferredLocaleTags() {
        XCTAssertEqual(FilmSetupPrompt.language(for: ["zh-Hans-CN", "en-US"]), .zh)
        XCTAssertEqual(FilmSetupPrompt.language(for: ["de-DE", "en-US"]), .de)
        XCTAssertEqual(FilmSetupPrompt.language(for: ["en-GB"]), .en)
        XCTAssertEqual(FilmSetupPrompt.language(for: ["fr-FR", "zh-Hant-TW"]), .zh)
        XCTAssertEqual(FilmSetupPrompt.language(for: ["ja-JP"]), .en)
        XCTAssertEqual(FilmSetupPrompt.language(for: []), .en)
    }

    func testContainsInvitePayloadDetectsValidInvitesAndRejectsNoiseOrExpired() {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let futureISO = "2026-12-12T00:00:00Z"
        let pastISO = "2026-01-01T00:00:00Z"

        let rawJSON = #"{"type":"moments-film-invite","relay":"https://film.example.org","code":"abc123","expires":"\#(futureISO)"}"#
        let fenced = "Here is your code:\n```json\n\(rawJSON)\n```"
        let expired = #"{"type":"moments-film-invite","relay":"https://film.example.org","code":"abc123","expires":"\#(pastISO)"}"#
        let badScheme = #"{"type":"moments-film-invite","relay":"http://film.example.org","code":"abc123"}"#

        XCTAssertTrue(FilmInvite.containsInvitePayload(rawJSON, now: now))
        XCTAssertTrue(FilmInvite.containsInvitePayload(fenced, now: now))
        XCTAssertFalse(FilmInvite.containsInvitePayload(expired, now: now))
        XCTAssertFalse(FilmInvite.containsInvitePayload(badScheme, now: now))
        XCTAssertFalse(FilmInvite.containsInvitePayload("plain clipboard note", now: now))
        XCTAssertFalse(FilmInvite.containsInvitePayload("", now: now))
    }
}
