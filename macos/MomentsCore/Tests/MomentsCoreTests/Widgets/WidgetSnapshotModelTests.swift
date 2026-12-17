import Foundation
import MomentsCore
import XCTest

final class WidgetSnapshotModelTests: XCTestCase {
    func testAppGroupIdentifierResolutionCoversProductionDevExtensionsAndOverrides() {
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments"),
            WidgetAppGroupChannel.productionGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments.MacWidgets"),
            WidgetAppGroupChannel.productionGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments.PhoneWidgets"),
            WidgetAppGroupChannel.productionGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments.ShareExtension"),
            WidgetAppGroupChannel.productionGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments.dev"),
            WidgetAppGroupChannel.devGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments.dev.PhoneWidgets"),
            WidgetAppGroupChannel.devGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(forBundleIdentifier: "com.momentsphotomemory.Moments.dev.ShareExtension"),
            WidgetAppGroupChannel.devGroupID
        )
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(
                forBundleIdentifier: "org.example.MomentsTests",
                infoPlistOverride: "group.com.momentsphotomemory.Moments"
            ),
            WidgetAppGroupChannel.productionGroupID
        )
        // Unexpanded build-setting placeholder must not be accepted as a real group ID.
        XCTAssertEqual(
            WidgetAppGroupChannel.identifier(
                forBundleIdentifier: "com.momentsphotomemory.Moments",
                infoPlistOverride: "$(MOMENTS_APP_GROUP)"
            ),
            WidgetAppGroupChannel.productionGroupID
        )
        XCTAssertNil(WidgetAppGroupChannel.identifier(forBundleIdentifier: "org.example.MomentsTests"))
    }

    func testLockScreenRedactedSnapshotContainsZeroPrivateTextOrPartnerNames() throws {
        let secretOwnProse = "SUPER_PRIVATE_OWN_MEMORY_DIARY_SECRET"
        let secretPartnerProse = "SUPER_PRIVATE_PARTNER_LETTER_CONFIDENTIAL"
        let secretPartnerName = "INTIMATE_PET_NAME_42"
        let secretInitial = "X"
        let generatedAt = Date(timeIntervalSince1970: 1_765_880_000)

        let snapshot = WidgetSnapshot(
            generatedAt: generatedAt,
            calendarDayKey: "2026-12-17",
            privacyPolicy: .default,
            onThisDay: [
                WidgetOnThisDayItem(
                    id: "otd-1",
                    photoID: "photo-1",
                    tripID: "trip-kyoto",
                    year: 2024,
                    yearsAgo: 2,
                    placeTitle: "Kyoto · Kiyomizu",
                    coarseCity: "Kyoto",
                    dateDisplay: "2024-11-14",
                    thumbnailFilename: "otd-1.jpg",
                    ownMemory: WidgetMemoryLine(authorInitial: "M", snippet: secretOwnProse, isOwn: true),
                    partnerMemory: WidgetMemoryLine(authorInitial: secretInitial, snippet: secretPartnerProse, isOwn: false),
                    isFavorite: true
                ),
            ],
            latestFromPartner: WidgetPartnerMomentItem(
                id: "partner-1",
                photoID: "photo-2",
                memoryID: "mem-2",
                tripID: "trip-otaru",
                authorInitial: secretInitial,
                partnerDisplayName: secretPartnerName,
                memorySnippet: secretPartnerProse,
                placeTitle: "Otaru Canal",
                writtenAt: generatedAt.addingTimeInterval(-720),
                thumbnailFilename: "partner-1.jpg"
            )
        )

        let redacted = snapshot.lockScreenRedacted()
        let encoded = try WidgetSnapshotStoreReader.makeEncoder().encode(redacted)
        let rawJSON = try XCTUnwrap(String(data: encoded, encoding: .utf8))

        XCTAssertFalse(rawJSON.contains(secretOwnProse), "Lock-screen snapshot must never include own memory text")
        XCTAssertFalse(rawJSON.contains(secretPartnerProse), "Lock-screen snapshot must never include partner memory text")
        XCTAssertFalse(rawJSON.contains(secretPartnerName), "Lock-screen snapshot must never include partner display name")
        XCTAssertFalse(rawJSON.contains("Otaru Canal"), "Lock-screen partner summary must not leak place details")
        XCTAssertEqual(redacted.onThisDay?.yearsAgo, 2)
        XCTAssertEqual(redacted.onThisDay?.coarseCity, "Kyoto")
        XCTAssertEqual(redacted.latestFromPartner?.hasNewMemory, true)
        XCTAssertEqual(redacted.latestFromPartner?.deepLinkPath, "memory/mem-2")
    }

    func testLockScreenResolutionHonoursDefaultAndAlwaysHidePolicies() {
        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let partner = WidgetPartnerMomentItem(
            id: "p1",
            photoID: "photo-2",
            memoryID: "mem-2",
            authorInitial: "S",
            partnerDisplayName: "Partner",
            memorySnippet: "Warm snow outside the window.",
            placeTitle: "Otaru",
            writtenAt: now
        )
        let defaultSnapshot = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-17",
            privacyPolicy: .default,
            latestFromPartner: partner
        )

        // Default policy: locked screen is redacted; unlocked screen reveals content.
        if case .redacted(let summary) = defaultSnapshot.resolvedForLockScreen(isSystemRedacted: true) {
            XCTAssertEqual(summary.latestFromPartner?.hasNewMemory, true)
        } else {
            XCTFail("Expected redacted display while device is locked")
        }
        if case .unlocked(_, let revealed) = defaultSnapshot.resolvedForLockScreen(isSystemRedacted: false) {
            XCTAssertEqual(revealed?.memorySnippet, "Warm snow outside the window.")
        } else {
            XCTFail("Expected unlocked display once Face ID unlocks")
        }

        // Strict toggle ("Always hide text on Lock Screen"): stays redacted even when unlocked.
        let strictSnapshot = defaultSnapshot.withPrivacyPolicy(
            WidgetPrivacyPolicy(hidePrivateTextOnLockScreen: true, alwaysHideTextOnLockScreen: true)
        )
        if case .redacted(let summary) = strictSnapshot.resolvedForLockScreen(isSystemRedacted: false) {
            XCTAssertEqual(summary.latestFromPartner?.hasNewMemory, true)
        } else {
            XCTFail("Expected redacted display when alwaysHideTextOnLockScreen is enabled")
        }
    }

    func testSanitizationStripsBlindBoxTextTraversalFilenamesAndOverlongSnippets() {
        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let longText = String(repeating: "a", count: 220)
        let items = (0..<7).map { index in
            WidgetOnThisDayItem(
                id: "otd-\(index)",
                photoID: "photo-\(index)",
                year: 2020 + index,
                yearsAgo: index == 0 ? 0 : index,
                placeTitle: "Place\nLine \(index)",
                coarseCity: "City \(index)",
                dateDisplay: "2024-12-17",
                thumbnailFilename: index == 1 ? "../escape.jpg" : "thumb-\(index).jpg",
                ownMemory: WidgetMemoryLine(authorInitial: "Maple", snippet: longText, isOwn: true)
            )
        }
        let blindBoxPartner = WidgetPartnerMomentItem(
            id: "partner-masked",
            photoID: "photo-99",
            authorInitial: "Suhe",
            partnerDisplayName: "Suhe",
            memorySnippet: "Do not spoil before both write",
            writtenAt: now,
            thumbnailFilename: "/etc/passwd",
            isBlindBoxMasked: true
        )

        let clean = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-17",
            onThisDay: items,
            latestFromPartner: blindBoxPartner
        ).sanitized()

        // yearsAgo == 0 filtered out; remaining capped to maxOnThisDayCount (5).
        XCTAssertEqual(clean.onThisDay.count, WidgetSnapshot.maxOnThisDayCount)
        XCTAssertNil(clean.onThisDay[0].thumbnailFilename, "Traversal filename must be rejected")
        XCTAssertEqual(clean.onThisDay[1].thumbnailFilename, "thumb-2.jpg")
        XCTAssertEqual(clean.onThisDay[0].ownMemory?.authorInitial, "M")
        XCTAssertEqual(clean.onThisDay[0].ownMemory?.snippet.count, WidgetSnapshot.maxSnippetLength)
        XCTAssertTrue(clean.onThisDay[0].ownMemory?.snippet.hasSuffix("…") == true)
        XCTAssertNil(clean.latestFromPartner?.memorySnippet, "Blind-box masked memory text must be stripped")
        XCTAssertNil(clean.latestFromPartner?.thumbnailFilename, "Absolute path filename must be rejected")
    }

    func testDeepLinkRoundTripAndTestDataIsolationGuardAppGroupSuites() throws {
        let links: [PageLink] = [.photo("p-123"), .memory("m-456"), .chapter("c-789")]
        for link in links {
            let url = try XCTUnwrap(WidgetDeepLink.url(for: link))
            XCTAssertEqual(WidgetDeepLink.pageLink(from: url), link)
        }
        XCTAssertNil(WidgetDeepLink.pageLink(from: URL(string: "https://example.com/photo/p-123")!))

        let suite = try XCTUnwrap(UserDefaults(suiteName: "moments-widget-guard-\(UUID().uuidString)"))
        XCTAssertTrue(TestDataIsolationGuard.isRealUserDefaults(suite, suiteName: WidgetAppGroupChannel.productionGroupID))
        XCTAssertTrue(TestDataIsolationGuard.isRealUserDefaults(suite, suiteName: WidgetAppGroupChannel.devGroupID))
    }

    func testBlindBoxOnThisDayMemoriesDotfilesAndLimitEdgeCasesAreStrippedByConstruction() throws {
        let now = Date(timeIntervalSince1970: 1_765_880_000)
        let sealedPartnerSecret = "SEALED_ON_THIS_DAY_PARTNER_BLIND_BOX_SECRET"
        let sealedOwnSecret = "SEALED_ON_THIS_DAY_OWN_BLIND_BOX_SECRET"
        let snapshot = WidgetSnapshot(
            generatedAt: now,
            calendarDayKey: "2026-12-17",
            onThisDay: [
                WidgetOnThisDayItem(
                    id: "otd-sealed",
                    photoID: "photo-sealed",
                    year: 2024,
                    yearsAgo: 2,
                    placeTitle: "Kyoto",
                    coarseCity: "Kyoto",
                    dateDisplay: "2024-11-14",
                    thumbnailFilename: ".hidden.jpg",
                    ownMemory: WidgetMemoryLine(authorInitial: "M", snippet: sealedOwnSecret, isOwn: true, isBlindBoxMasked: true),
                    partnerMemory: WidgetMemoryLine(authorInitial: "S", snippet: sealedPartnerSecret, isOwn: false, isBlindBoxMasked: true)
                ),
            ],
            latestFromPartner: WidgetPartnerMomentItem(
                id: "p-link",
                photoID: "photo-9",
                memoryID: "mem-9",
                authorInitial: "S",
                partnerDisplayName: "Partner",
                memorySnippet: "Visible line",
                writtenAt: now,
                deepLinkPath: "invalid-path"
            )
        )

        let clean = snapshot.sanitized()
        let rawJSON = try XCTUnwrap(String(data: WidgetSnapshotStoreReader.makeEncoder().encode(clean), encoding: .utf8))
        XCTAssertNil(clean.onThisDay.first?.ownMemory)
        XCTAssertNil(clean.onThisDay.first?.partnerMemory)
        XCTAssertNil(clean.onThisDay.first?.thumbnailFilename, "Leading-dot thumbnail filename must be rejected")
        XCTAssertFalse(rawJSON.contains(sealedPartnerSecret))
        XCTAssertFalse(rawJSON.contains(sealedOwnSecret))
        XCTAssertEqual(clean.latestFromPartner?.deepLinkPath, "memory/mem-9")
        XCTAssertEqual(WidgetSnapshot.sanitizeText("hello", limit: 1), "…")
        XCTAssertNil(WidgetSnapshot.sanitizeText("hello", limit: 0))
    }
}
