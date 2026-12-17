#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import SwiftData

struct DemoPayload: Decodable {
    let kind: String
    let assets: [DemoAsset]
}

struct DemoAsset: Decodable {
    let id: String
    let date: String?
    let trip: String
    let place: String
    let scene: String
    let titleLabels: [String: String]
    let tags: [String]
    let width: Int
    let height: Int
    let geo: DemoGeo?
}

struct DemoGeo: Decodable {
    let latitude: Double
    let longitude: Double
}

public enum DemoSeeder {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    public static func seedIfNeeded(context: ModelContext, data: Data) throws {
        #if DEBUG
        try seedIfNeeded(context: context, data: data, dailyCirclesEnabled: DailyCirclesFlag.isEnabled)
        #else
        try seedIfNeeded(context: context, data: data, dailyCirclesEnabled: false)
        #endif
    }

    static func seedIfNeeded(context: ModelContext, data: Data, dailyCirclesEnabled: Bool) throws {
        let existing = try context.fetch(FetchDescriptor<MediaItem>())
        guard existing.isEmpty else { return }
        let payload = try JSONDecoder().decode(DemoPayload.self, from: data)
        guard payload.kind == "synthetic-demo-only" else { return }
        var places: [String: Place] = [:]
        var trips: [String: Trip] = [:]
        var tags: [String: Tag] = [:]
        var items: [String: MediaItem] = [:]

        for asset in payload.assets {
            let areaName = asset.place
            let place = places[areaName] ?? Place(id: "demo-\(safeID(areaName))", name: areaName, kind: .spot, latitude: asset.geo?.latitude, longitude: asset.geo?.longitude)
            if places[areaName] == nil {
                places[areaName] = place
                context.insert(place)
            }
            let trip = trips[asset.trip] ?? Trip(id: asset.trip, name: asset.trip)
            if trips[asset.trip] == nil {
                trips[asset.trip] = trip
                context.insert(trip)
            }
            let title = asset.titleLabels["en"] ?? asset.scene
            let item = MediaItem(
                id: asset.id,
                captureDate: asset.date.flatMap { dateFormatter.date(from: $0) },
                latitude: asset.geo?.latitude,
                longitude: asset.geo?.longitude,
                kind: .photo,
                width: asset.width,
                height: asset.height,
                source: .demo,
                title: title,
                tripID: asset.trip,
                trip: trip
            )
            context.insert(item)
            items[asset.id] = item
            item.place = place
            trip.items.append(item)
            for tagName in asset.tags {
                let normalizedName = Tag.normalize(tagName)
                let tag = tags[normalizedName] ?? Tag(displayName: tagName)
                if tags[normalizedName] == nil {
                    tags[normalizedName] = tag
                    context.insert(tag)
                }
                item.addTag(tag, context: context)
            }
        }

        if let first = payload.assets.first,
           let item = items[first.id] {
            let memory = Memory(text: "Synthetic demonstration data", author: .me, mediaItem: item)
            context.insert(memory)
        }
        try context.save()
        #if DEBUG
        try seedSyntheticDailyMomentsIfEnabled(context: context, dailyCirclesEnabled: dailyCirclesEnabled)
        #endif
    }

    #if DEBUG
    /// Inserts a deterministic, local-only stress fixture for scrolling checks.
    /// The generator never reads files or Photos and keeps all coordinates near 0,0.
    /// With `inTrip` off the photos belong to no chapter, so the Library lists
    /// them by month.
    @discardableResult
    public static func generateSyntheticLibrary(count: Int = 5_000, spacing: TimeInterval = 120, inTrip: Bool = true, context: ModelContext) throws -> Int {
        guard count > 0 else { return 0 }
        let existingItems = try context.fetch(FetchDescriptor<MediaItem>())
        let existingIDs = Set(existingItems.map(\.id))
        let placeID = "stress-demo-place"
        let tripID = "stress-demo-trip"
        let place = try context.fetch(FetchDescriptor<Place>()).first(where: { $0.id == placeID })
            ?? Place(id: placeID, name: "Synthetic stress place", kind: .spot, latitude: 0.01, longitude: 0.01)
        if place.modelContext == nil { context.insert(place) }
        let trip = try context.fetch(FetchDescriptor<Trip>()).first(where: { $0.id == tripID })
            ?? Trip(id: tripID, name: "Synthetic stress trip")
        if trip.modelContext == nil { context.insert(trip) }

        let baseDate = Date(timeIntervalSince1970: 946_684_800)
        var newItems: [MediaItem] = []
        for index in 0..<count {
            let id = String(format: "stress-%05d", index)
            guard !existingIDs.contains(id) else { continue }
            let isPossibleScreenshot = index % 43 == 0
            let item = MediaItem(
                id: id,
                captureDate: baseDate.addingTimeInterval(Double(index) * spacing),
                latitude: Double(index % 20) / 1_000,
                longitude: Double((index * 7) % 20) / 1_000,
                kind: index % 19 == 0 ? .video : .photo,
                width: isPossibleScreenshot ? 1_170 : 1_600 + (index % 5) * 100,
                height: isPossibleScreenshot ? 2_532 : 1_000 + (index % 4) * 100,
                isScreenshot: index % 97 == 0,
                source: .demo,
                title: "Synthetic stress item \(index + 1)",
                tripID: inTrip ? tripID : nil,
                place: place
            )
            context.insert(item)
            newItems.append(item)
        }
        // One relationship update instead of 5,000 (each append re-observes the array).
        if inTrip { trip.items.append(contentsOf: newItems) }
        if !newItems.isEmpty { try context.save() }
        return newItems.count
    }
    #endif

    #if DEBUG
    /// UI tests: four shots a second apart that look alike (same difference
    /// hash), right after the newest demo photo, so the Library shows a stack.
    public static func addSyntheticBurst(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id.hasPrefix("demo-burst-") }),
              let newest = items.filter({ $0.captureDate != nil }).max(by: { $0.captureDate! < $1.captureDate! }),
              let start = newest.captureDate?.addingTimeInterval(60) else { return }
        var burst: [MediaItem] = []
        for index in 0..<4 {
            let item = MediaItem(
                id: "demo-burst-\(index + 1)",
                captureDate: start.addingTimeInterval(Double(index)),
                latitude: newest.latitude,
                longitude: newest.longitude,
                kind: .photo,
                width: 1_600,
                height: 1_200,
                source: .demo,
                title: "Synthetic burst \(index + 1)",
                tripID: newest.tripID,
                trip: newest.trip,
                perceptualHash: String(format: "%016llx", UInt64(0x0F0F_0F0F_0F0F_0F00) | UInt64(index))
            )
            item.place = newest.place
            context.insert(item)
            burst.append(item)
        }
        newest.trip?.items.append(contentsOf: burst)
        try context.save()
    }
    #endif

    #if DEBUG
    /// UI tests: one photo the camera gave no location and no place, an
    /// hour after the newest demo photo and in its chapter (so it shows
    /// beside it), for Set Location.
    public static func addSyntheticUnlocatedPhoto(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id == "demo-unlocated-1" }),
              let newest = items.filter({ $0.captureDate != nil }).max(by: { $0.captureDate! < $1.captureDate! }),
              let date = newest.captureDate?.addingTimeInterval(3_600) else { return }
        let item = MediaItem(
            id: "demo-unlocated-1",
            captureDate: date,
            latitude: nil,
            longitude: nil,
            kind: .photo,
            width: 1_600,
            height: 1_200,
            source: .demo,
            title: "Synthetic photo without a location",
            tripID: newest.tripID,
            trip: newest.trip
        )
        context.insert(item)
        newest.trip?.items.append(item)
        try context.save()
    }

    /// UI tests: one synthetic video an hour after the newest demo photo, in
    /// its chapter and place, with no file and no Photos item behind it.
    public static func addSyntheticVideo(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id == "demo-video-1" }),
              let newest = items.filter({ $0.captureDate != nil }).max(by: { $0.captureDate! < $1.captureDate! }),
              let date = newest.captureDate?.addingTimeInterval(3_600) else { return }
        let item = MediaItem(
            id: "demo-video-1",
            captureDate: date,
            latitude: newest.latitude,
            longitude: newest.longitude,
            kind: .video,
            width: 1_920,
            height: 1_080,
            source: .demo,
            title: "Synthetic video",
            tripID: newest.tripID,
            trip: newest.trip
        )
        context.insert(item)
        item.place = newest.place
        newest.trip?.items.append(item)
        try context.save()
    }

    /// UI tests: one synthetic video two hours after the newest demo photo,
    /// in its chapter and place, whose file is on this Mac but isn't a movie
    /// (a few bytes of text in a temporary folder), so the player fails to
    /// load it as it would a damaged file.
    static func addSyntheticBrokenVideo(context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id == "demo-video-broken" }),
              let newest = items.filter({ $0.captureDate != nil }).max(by: { $0.captureDate! < $1.captureDate! }),
              let date = newest.captureDate?.addingTimeInterval(7_200) else { return }
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "moments-ui-broken-video-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "broken.mov")
        try Data("not a movie".utf8).write(to: file)
        let item = MediaItem(
            id: "demo-video-broken",
            captureDate: date,
            latitude: newest.latitude,
            longitude: newest.longitude,
            kind: .video,
            width: 1_920,
            height: 1_080,
            source: .file,
            title: "Synthetic video that won't play",
            tripID: newest.tripID,
            trip: newest.trip,
            originalBookmarkData: Data((OriginalMediaBookmark.pathFallbackPrefix + file.path).utf8),
            originalFileName: "broken.mov"
        )
        context.insert(item)
        item.place = newest.place
        newest.trip?.items.append(item)
        try context.save()
    }
    #endif

    #if DEBUG
    /// UI tests: one synthetic "order page" Moments hid on its own as a
    /// screenshot, an hour after the newest demo photo and in its chapter,
    /// for "Not a Screenshot" in Recently Deleted.
    static func addSyntheticHiddenScreenImage(context: ModelContext, decisions: any DecisionStore = TripAssignmentLocks.store) throws {
        let id = "demo-screen-image-1"
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        guard !items.contains(where: { $0.id == id }),
              let newest = items.filter({ $0.captureDate != nil && !$0.isScreenshot }).max(by: { $0.captureDate! < $1.captureDate! }),
              let date = newest.captureDate?.addingTimeInterval(3_600) else { return }
        let item = MediaItem(
            id: id,
            captureDate: date,
            latitude: nil,
            longitude: nil,
            kind: .photo,
            width: 1_170,
            height: 2_532,
            source: .demo,
            title: "Synthetic order page",
            tripID: newest.tripID,
            trip: newest.trip
        )
        item.isScreenshot = true
        context.insert(item)
        newest.trip?.items.append(item)
        try context.save()
        ScreenImageRecordStore.change(defaults: decisions) { $0.noteHidden([id]) }
    }
    #endif

    #if DEBUG
    /// UI tests (`-MomentsUITestChapters <count>`): `count` more chapters of
    /// three photos a day apart, a week apart from 2001 on, each at its own
    /// synthetic spot near 0,0, with no image files, so the chapter judge
    /// has many to ask the test's own AI service about.
    public static func addSyntheticChapters(count: Int, context: ModelContext) throws {
        guard count > 0 else { return }
        let existing = Set(try context.fetch(FetchDescriptor<Trip>()).map(\.id))
        let start = Date(timeIntervalSince1970: 978_307_200)
        for index in 0..<count {
            let tripID = String(format: "synthetic-chapter-%03d", index)
            guard !existing.contains(tripID) else { continue }
            let first = start.addingTimeInterval(Double(index) * 7 * 86_400 + 12 * 3_600)
            let trip = Trip(id: tripID, name: "Synthetic chapter \(index + 1)", startDate: first, endDate: first.addingTimeInterval(2 * 86_400))
            context.insert(trip)
            var photos: [MediaItem] = []
            for day in 0..<3 {
                let item = MediaItem(
                    id: "\(tripID)-\(day)",
                    captureDate: first.addingTimeInterval(Double(day) * 86_400),
                    latitude: 0.5 + Double(index % 20) / 100,
                    longitude: 0.5 + Double(index / 20) / 100,
                    kind: .photo,
                    width: 1_600,
                    height: 1_200,
                    source: .demo,
                    title: "Synthetic chapter \(index + 1) photo \(day + 1)",
                    tripID: tripID
                )
                context.insert(item)
                photos.append(item)
            }
            trip.items.append(contentsOf: photos)
        }
        try context.save()
    }
    #endif

    public static func seedIfNeeded(context: ModelContext, bundle: Bundle = .main) throws {
        guard let url = bundle.url(forResource: "sample-data", withExtension: "json") else { return }
        try seedIfNeeded(context: context, data: Data(contentsOf: url))
    }

    #if DEBUG
    /// UI tests: two named people with synthetic faces (flat coloured
    /// squares, no real faces) on the first demo photos, so People and the
    /// viewer have someone to correct.
    public static func seedPeopleForUITests(context: ModelContext) throws {
        guard try context.fetch(FetchDescriptor<Person>()).isEmpty else { return }
        let items = try context.fetch(FetchDescriptor<MediaItem>(sortBy: [SortDescriptor(\.id)])).filter { $0.source == .demo }
        guard items.count >= 3 else { return }
        let alex = Person(id: "demo-person-alex", name: "Alex")
        let sam = Person(id: "demo-person-sam", name: "Sam")
        context.insert(alex)
        context.insert(sam)
        let faces: [(item: MediaItem, person: Person, hue: Double)] = [
            (items[0], alex, 0.05), (items[1], alex, 0.08), (items[2], sam, 0.58)
        ]
        for (index, face) in faces.enumerated() {
            context.insert(FaceObservation(
                id: "demo-face-\(index + 1)",
                mediaID: face.item.id,
                rect: (0.35, 0.3, 0.3, 0.3),
                embedding: Data(),
                cropData: syntheticFaceCrop(hue: face.hue),
                quality: 1,
                personID: face.person.id,
                confirmed: true
            ))
            context.insert(FaceScanRecord(id: face.item.id))
        }
        // One group of faces nobody has named yet, in five more photos, so
        // the Library's row of faces has a "?" to name.
        if items.count >= 8 {
            for (offset, item) in items[3..<8].enumerated() {
                context.insert(FaceObservation(
                    id: "demo-face-unnamed-\(offset + 1)",
                    mediaID: item.id,
                    rect: (0.35, 0.3, 0.3, 0.3),
                    embedding: Data(),
                    cropData: syntheticFaceCrop(hue: 0.33),
                    quality: 1,
                    clusterID: "demo-cluster-1"
                ))
                context.insert(FaceScanRecord(id: item.id))
            }
        }
        try context.save()
    }

    /// UI tests: many more unnamed groups (five photos each, flat coloured
    /// squares), so the row of faces has more people than fit in the window.
    public static func addSyntheticCrowd(groups: Int = 24, context: ModelContext) throws {
        let items = try context.fetch(FetchDescriptor<MediaItem>(sortBy: [SortDescriptor(\.id)])).filter { $0.source == .demo }
        guard items.count >= 5, groups > 0 else { return }
        for group in 1...groups {
            let hue: Double = Double(group) / Double(groups + 1)
            for (offset, item) in items[0..<5].enumerated() {
                context.insert(FaceObservation(
                    id: "demo-face-crowd-\(group)-\(offset + 1)",
                    mediaID: item.id,
                    rect: (0.05 + 0.03 * Double(offset), 0.1, 0.2, 0.2),
                    embedding: Data(),
                    cropData: syntheticFaceCrop(hue: hue),
                    quality: 1,
                    clusterID: "demo-cluster-crowd-\(group)"
                ))
            }
        }
        try context.save()
    }

    private static func syntheticFaceCrop(hue: Double) -> Data {
        #if os(macOS)
        let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor(calibratedHue: hue, saturation: 0.35, brightness: 0.85, alpha: 1).setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else { return Data() }
        return jpeg
        #else
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        return renderer.jpegData(withCompressionQuality: 0.9) { (context: UIGraphicsImageRendererContext) in
            UIColor(hue: hue, saturation: 0.35, brightness: 0.85, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        #endif
    }
    #endif

    #if DEBUG
    public static let demoOwnDailyMomentID = "demo-daily-own-1"
    public static let demoOwnDailyReplyID = "demo-daily-reply-own-1"

    /// Seeds a deterministic synthetic own `DailyMoment` (+ own `DailyReply`) when `DailyCirclesFlag` is on.
    @discardableResult
    static func seedSyntheticDailyMomentsIfEnabled(
        context: ModelContext,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) throws -> [String] {
        guard dailyCirclesEnabled else { return [] }
        let existingIDs = Set(try context.fetch(FetchDescriptor<DailyMoment>()).map(\.id))
        guard !existingIDs.contains(demoOwnDailyMomentID) else { return [] }
        let captureDate = Date(timeIntervalSince1970: 949_590_000) // 2000-02-03 15:00 UTC (inside journeyB)
        let createdAt = Date(timeIntervalSince1970: 949_593_600)
        context.insert(DailyMoment(
            id: demoOwnDailyMomentID, circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: captureDate, createdAt: createdAt, updatedAt: createdAt, mediaKind: .photo,
            placeName: "Demo harbor", remarkText: "Synthetic daily moment: warm afternoon tea by the water."
        ))
        let replyTime = Date(timeIntervalSince1970: 949_594_200)
        context.insert(DailyReply(
            id: demoOwnDailyReplyID, dailyMomentID: demoOwnDailyMomentID, authorAccountID: MomentsAccount.localID,
            text: "Synthetic daily reply: stayed until sunset.", createdAt: replyTime, updatedAt: replyTime
        ))
        try context.save()
        return [demoOwnDailyMomentID]
    }
    #endif

    private static func safeID(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: " ", with: "-")
    }
}
