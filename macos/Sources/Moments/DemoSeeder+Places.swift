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
    public static func addSyntheticPlaceSamples(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id.hasPrefix("demo-place-") }) else { return }
        // 2001-03-10 00:00 UTC.
        let day = Date(timeIntervalSince1970: 984_182_400)
        let samples: [(name: String, hours: Double, latitude: Double, longitude: Double)] = [
            (name: "shanghai-1", hours: 9, latitude: 31.23, longitude: 121.47),
            (name: "shanghai-2", hours: 9 + 20.0 / 60, latitude: 31.232, longitude: 121.474),
            (name: "sea", hours: 11, latitude: 31.0, longitude: 127.5),
            (name: "tokyo-1", hours: 13.5, latitude: 35.68, longitude: 139.77),
            (name: "tokyo-2", hours: 14, latitude: 35.682, longitude: 139.774),
            (name: "kyoto-1", hours: 58, latitude: 35.0, longitude: 135.76),
            (name: "kyoto-2", hours: 58.5, latitude: 35.002, longitude: 135.764)
        ]
        let markKyotoTogether = ProcessInfo.processInfo.arguments.contains("-MomentsUITestTogetherPlaceSamples")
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
        try context.save()
    }
}
#endif
