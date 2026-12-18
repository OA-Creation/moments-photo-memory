#if DEBUG
import Foundation
import MomentsCore
import SwiftData

extension DemoSeeder {
    /// UI tests, `-MomentsUITestPlaceSamples`: seven made-up photos in no
    /// chapter, for the visited lists (review item 14). Two in the middle of
    /// Shanghai one morning, one over the East China Sea at 11:00, two in
    /// the middle of Tokyo that afternoon (so the sea photo was taken on the
    /// way), and two in the middle of Kyoto two days later. Public city
    /// centres, never anyone's photos.
    public static func addSyntheticPlaceSamples(
        context: ModelContext,
        includeWishlistSamples: Bool = ProcessInfo.processInfo.arguments.contains("-MomentsUITestWishlistSamples"),
        markKyotoTogether: Bool = ProcessInfo.processInfo.arguments.contains("-MomentsUITestTogetherPlaceSamples")
    ) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id.hasPrefix("demo-place-") }) else { return }
        // 2001-03-10 00:00 UTC.
        let day = Date(timeIntervalSince1970: 984_182_400)
        var samples: [(name: String, hours: Double, latitude: Double, longitude: Double)] = [
            (name: "shanghai-1", hours: 9, latitude: 31.23, longitude: 121.47),
            (name: "shanghai-2", hours: 9 + 20.0 / 60, latitude: 31.232, longitude: 121.474),
            (name: "sea", hours: 11, latitude: 31.0, longitude: 127.5),
            (name: "tokyo-1", hours: 13.5, latitude: 35.68, longitude: 139.77),
            (name: "tokyo-2", hours: 14, latitude: 35.682, longitude: 139.774),
            (name: "kyoto-1", hours: 58, latitude: 35.0, longitude: 135.76),
            (name: "kyoto-2", hours: 58.5, latitude: 35.002, longitude: 135.764)
        ]
        if includeWishlistSamples {
            // Balance the East Asia samples with two public European city stops
            // so the Footprints globe overview frames Eurasia (~57°N, 62°E) and
            // keeps Lisbon, Chiang Mai, and Kyoto all inside the visible globe
            // hemisphere (each ~47–53° from centre vs the ~76° horizon).
            samples += [
                (name: "madrid-1", hours: 120, latitude: 40.4168, longitude: -3.7038),
                (name: "madrid-2", hours: 120.5, latitude: 40.419, longitude: -3.701),
                (name: "seville-1", hours: 168, latitude: 37.3891, longitude: -5.9845),
                (name: "seville-2", hours: 168.5, latitude: 37.391, longitude: -5.982)
            ]
        }
        for (index, sample) in samples.enumerated() {
            let item = MediaItem(
                id: "demo-place-\(sample.name)",
                captureDate: day.addingTimeInterval(sample.hours * 3_600),
                latitude: sample.latitude,
                longitude: sample.longitude,
                kind: .photo,
                width: 1_600,
                height: 1_200,
                source: .demo,
                title: "Synthetic place sample \(index + 1)"
            )
            if markKyotoTogether && sample.name == "kyoto-2" { item.ownerAccountID = "demo-partner" }
            context.insert(item)
        }
        if includeWishlistSamples {
            let created = day.addingTimeInterval(-86_400 * 10)
            let samples: [WishlistPlace] = [
                WishlistPlace(id: "demo-wish-kyoto", displayName: "Kyoto", cityName: nil, countryCode: "JP", latitude: 35.01, longitude: 135.76, proposedByAccountID: "demo-partner", reason: "Walk along the canal under autumn maples.", createdAt: created, updatedAt: created),
                WishlistPlace(id: "demo-wish-lisbon", displayName: "Lisbon", cityName: "Lisbon", countryCode: "PT", latitude: 38.7223, longitude: -9.1393, proposedByAccountID: MomentsAccount.localID, reason: "Ride the yellow tram and watch sunset over the Atlantic.", createdAt: created.addingTimeInterval(60), updatedAt: created),
                WishlistPlace(id: "demo-wish-chiangmai", displayName: "Chiang Mai", cityName: "Chiang Mai", countryCode: "TH", latitude: 18.7883, longitude: 98.9853, proposedByAccountID: "demo-partner", reason: "Spend a quiet afternoon in a wooden cafe.", createdAt: created.addingTimeInterval(120), updatedAt: created),
                WishlistPlace(id: "demo-wish-nara", displayName: "Nara", cityName: "Nara", countryCode: "JP", latitude: 34.6851, longitude: 135.8048, proposedByAccountID: MomentsAccount.localID, reason: "Feed deer in the morning park.", visitedAt: day, createdAt: created, updatedAt: day)
            ]
            for wish in samples { context.insert(wish) }
        }
        try context.save()
    }
}
#endif
