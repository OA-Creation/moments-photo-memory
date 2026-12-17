import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Line 2-C PR C3 (`ChapterReadFilterSheet` native grouped list
/// and Mac parity memory filters: "Partner wrote a few words" / "Both wrote").
@MainActor
final class ChapterReadFilterTests: XCTestCase {
    func testMemoryFilterMatchesMacSemanticsForPartnerWroteAndBothWrote() {
        let photos: [ChapterReadPhotoInput] = [
            ChapterReadPhotoInput(id: "empty"),
            ChapterReadPhotoInput(id: "own", hasOwnMemory: true),
            ChapterReadPhotoInput(id: "partner", hasPartnerMemory: true),
            ChapterReadPhotoInput(id: "both", hasOwnMemory: true, hasPartnerMemory: true),
        ]

        XCTAssertEqual(ChapterReadFilter(memory: .all).matchingIDs(in: photos), ["empty", "own", "partner", "both"])
        XCTAssertEqual(ChapterReadFilter(memory: .written).matchingIDs(in: photos), ["own", "partner", "both"])
        XCTAssertEqual(ChapterReadFilter(memory: .notWrittenYet).matchingIDs(in: photos), ["empty"])
        XCTAssertEqual(ChapterReadFilter(memory: .partnerWrote).matchingIDs(in: photos), ["partner"])
        XCTAssertEqual(ChapterReadFilter(memory: .bothWrote).matchingIDs(in: photos), ["both"])
    }

    func testMemoryLabelsCoverAllFiveModesAndMatchMainWindowTranslations() throws {
        XCTAssertEqual(
            ChapterReadFilter.MemoryMode.allCases,
            [.all, .written, .notWrittenYet, .partnerWrote, .bothWrote]
        )
        for mode in ChapterReadFilter.MemoryMode.allCases {
            XCTAssertFalse(ChapterReadFilterSheet.memoryLabel(for: mode).isEmpty)
        }

        let appBundle = Bundle.main
        let expected: [(key: String, zh: String, de: String)] = [
            ("Partner wrote a few words", "对方写了几句", "Partner hat etwas geschrieben"),
            ("Both wrote", "两个人都写了", "Beide haben geschrieben"),
        ]
        for (lang, pick): (String, ((key: String, zh: String, de: String)) -> String) in [
            ("en", { $0.key }),
            ("zh-Hans", { $0.zh }),
            ("de", { $0.de }),
        ] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            for item in expected {
                let resolved = L10nTable.mainWindow.localized(item.key, bundle: langBundle)
                XCTAssertEqual(resolved, pick(item), "Unexpected \(lang) value for \(item.key)")
            }
        }
    }

    func testGroupedFilterSheetConstructsForPartnerAndBothFilterStates() {
        let photos: [ChapterReadPhotoInput] = [
            ChapterReadPhotoInput(id: "p1", dayKey: "2026-05-01", placeName: "Kyoto", hasPartnerMemory: true),
            ChapterReadPhotoInput(id: "p2", dayKey: "2026-05-02", placeName: "Osaka", hasOwnMemory: true, hasPartnerMemory: true),
        ]
        let days: [ChapterReadFilterSheet.DayOption] = [
            ChapterReadFilterSheet.DayOption(key: "2026-05-01", date: Date(timeIntervalSince1970: 1_777_593_600)),
            ChapterReadFilterSheet.DayOption(key: "2026-05-02", date: Date(timeIntervalSince1970: 1_777_680_000)),
        ]
        let people: [PhonePeople.Entry] = [
            PhonePeople.Entry(id: "person-1", name: "Alex", photoCount: 2, relation: nil, avatarFileURL: nil),
        ]

        for mode in [ChapterReadFilter.MemoryMode.all, .partnerWrote, .bothWrote] {
            let host = UIHostingController(
                rootView: ChapterReadFilterSheet(
                    initialFilter: ChapterReadFilter(memory: mode),
                    photos: photos,
                    people: people,
                    dayOptions: days,
                    placeOptions: ["Kyoto", "Osaka"],
                    onApply: { _ in }
                )
            )
            XCTAssertNotNil(host.view)
        }
    }
}
