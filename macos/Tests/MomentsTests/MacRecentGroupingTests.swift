import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

final class MacRecentGroupingTests: XCTestCase {
    private typealias Builder = MacRecentSectionBuilder
    private typealias Photo = Builder.PhotoSummary

    // Preserve the old copy-and-write-back loop as an independent reference.
    // The fixtures supply the expected anniversary candidates separately.
    private func originalOutput(
        _ photos: [Photo], names: [String: String] = [:],
        candidates: [OnThisDayEngine.Candidate] = []
    ) -> Builder.Output {
        var grouped: [String: (latest: Date, photos: [Photo])] = [:]
        for photo in photos {
            guard let id = photo.tripID, !id.isEmpty, id != TimelineBuilder.unassignedTripID else { continue }
            let date = photo.effectiveCaptureDate ?? .distantPast
            if var existing = grouped[id] {
                if existing.latest < date { existing.latest = date }
                existing.photos.append(photo)
                grouped[id] = existing
            } else {
                grouped[id] = (date, [photo])
            }
        }
        let sorted = grouped.sorted { lhs, rhs in
            if lhs.value.latest != rhs.value.latest { return lhs.value.latest > rhs.value.latest }
            return lhs.key < rhs.key
        }
        var chapters: [RecentChapterInput] = []
        for (id, bucket) in sorted {
            if chapters.count == 12 { break }
            guard bucket.photos.contains(where: { !$0.hasWrittenMemory }) else { continue }
            let name = names[id] ?? bucket.photos.compactMap(\.namedPlace).first ?? "Fallback"
            let ordered = bucket.photos.sorted { lhs, rhs in
                let left = lhs.effectiveCaptureDate ?? .distantPast
                let right = rhs.effectiveCaptureDate ?? .distantPast
                return left == right ? lhs.id < rhs.id : left < right
            }
            chapters.append(RecentChapterInput(chapterID: id, chapterName: name, photos: ordered.map {
                RecentPhotoInput(id: $0.id, hasWrittenMemory: $0.hasWrittenMemory)
            }))
        }
        return Builder.Output(
            onThisDayEntries: OnThisDayEngine.select(candidates: candidates, currentYear: 2026, month: 6, day: 15),
            unwrittenChapters: RecentFeed.build(activities: [], chapters: chapters).unwritten
        )
    }

    private func compare(_ photos: [Photo], names: [String: String] = [:]) {
        let actual = Builder.build(
            photos: photos, tripNames: names, dayMemoriesByKey: [:], tripMemoriesByID: [:],
            onThisDayMemoryByPhotoID: [:], currentYear: 2026, month: 6, day: 15,
            onThisDayDismissed: false, fallbackChapterName: "Fallback"
        )
        XCTAssertEqual(actual, originalOutput(photos, names: names))
    }

    func testTiesNilDatesAndMissingNames() {
        let date = Date(timeIntervalSince1970: 100)
        func photo(_ id: String, _ trip: String?, _ date: Date?, _ place: String? = nil, written: Bool = false) -> Photo {
            Photo(id: id, localDayKey: nil, tripID: trip, effectiveCaptureDate: date,
                  isFavorite: false, hasWrittenMemory: written, namedPlace: place)
        }
        compare([
            photo("z", "b", date, "First"), photo("a", "b", date, "Second"),
            photo("2", "a", nil), photo("1", "a", nil), photo("3", "a", date, written: true),
            photo("4", "c", nil), photo("5", "d", date, written: true),
            photo("6", nil, date), photo("7", "", date), photo("8", TimelineBuilder.unassignedTripID, date)
        ], names: ["a": "Named"])
    }

    func testOneHugeChapterAndFiveHundredChapters() {
        for count in [1, 500] {
            let photos = (0..<20_000).map { i in
                Photo(id: "p\(i)", localDayKey: nil, tripID: "t\(i % count)",
                      effectiveCaptureDate: Date(timeIntervalSince1970: Double(i)),
                      isFavorite: false, hasWrittenMemory: false, namedPlace: nil)
            }
            compare(photos)
        }
    }

    @MainActor
    func testPartnerPhotoAndSealedMemoryFromReplica() async throws {
        let enabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        defer { PhotoReplica.isEnabled = enabled }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let sealed = MediaItem(id: "sealed", captureDate: date, tripID: "trip", localDayKey: "2025-06-15")
        let unwritten = MediaItem(id: "unwritten", captureDate: date, tripID: "trip")
        for photo in [sealed, unwritten] {
            photo.ownerAccountID = "partner"
            context.insert(photo)
        }
        context.insert(Memory(id: "note", text: "Private surprise", author: .partner,
                              authorAccountID: "partner", createdAt: date, mediaItem: sealed,
                              sealedUntilBothWritten: true))
        try context.save()
        let store = LibraryStore()
        store.start(context: context)
        let deadline = Date().addingTimeInterval(5)
        while !store.photoReplica.isReady, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let tables = try XCTUnwrap(store.photoReplica.photosSnapshot()?.tables)
        let actual = Builder.buildFromReplica(
            regularIDs: [sealed.id, unwritten.id], tables: tables, tripNames: [:],
            dayMemoriesByKey: [:], tripMemoriesByID: [:], currentYear: 2026, month: 6, day: 15,
            onThisDayDismissed: false, fallbackChapterName: "Fallback", ritualsEnabled: true
        )
        let photos = [sealed, unwritten].map {
            Photo(id: $0.id, localDayKey: $0.localDayKey, tripID: $0.tripID, effectiveCaptureDate: date,
                  isFavorite: false, hasWrittenMemory: $0.id == sealed.id, namedPlace: nil)
        }
        let masked = OnThisDayEngine.Candidate(
            photoID: sealed.id, dayKey: "2025-06-15", year: 2025, title: "",
            memoryText: BlindBoxVisibility.sealedPartnerPlaceholder, isOwnMemory: false,
            isFavorite: false, tripID: "trip"
        )
        XCTAssertEqual(actual, originalOutput(photos, candidates: [masked]))
        XCTAssertEqual(actual.onThisDayEntries.first?.snippet, BlindBoxVisibility.sealedPartnerPlaceholder)
    }
}
