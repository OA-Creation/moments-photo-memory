#if DEBUG
import Foundation
import MomentsCore
import SwiftData

/// The synthetic library behind the iPhone app's demo states
/// (`DemoScenario`) and its tests: the two demo trips of
/// `demo/sample-data.json`, a third made here, and memories and comments
/// from both people, as a share would bring them. Pictures are drawn at run
/// time (`ThumbnailCache`); nothing here is a real photo, place or memory.
extension DemoSeeder {
    /// What the seed made that a state or a test points at.
    struct SharedChapters: Equatable {
        /// Every chapter, newest first.
        let chapterIDs: [String]
        /// This person's memories, newest first.
        let ownMemoryIDs: [String]
        /// The other person's memories, newest first.
        let partnerMemoryIDs: [String]
        /// The other person's comments on this person's memories, and this
        /// person's replies.
        let commentIDs: [String]
        /// This person's newest memories that have not gone to iCloud yet,
        /// as many as asked for.
        let unsentMemoryIDs: [String]
        /// Synthetic own daily moments seeded when `-MomentsDailyCircles YES`
        /// is active, newest first; empty when the flag is off.
        let ownDailyMomentIDs: [String]
    }

    /// The other person's account in the synthetic library.
    static let demoPartnerAccountID = "demo-partner"
    /// The chapter the seed adds to the two of the sample data.
    static let thirdDemoTripID = "journeyC"
    /// Second synthetic own `DailyMoment` aligned to `thirdDemoTripID` (`journeyC`).
    static let demoOwnThirdTripDailyMomentID = "demo-daily-own-2"

    /// Seeds the sample data (once), then the third chapter and the words
    /// on all three (once). `unsent`: how many of this person's newest
    /// memories to report as not sent yet.
    @discardableResult
    static func seedSharedChapters(context: ModelContext, data: Data, unsent: Int = 0, dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled) throws -> SharedChapters {
        try seedIfNeeded(context: context, data: data, dailyCirclesEnabled: dailyCirclesEnabled)
        let existingTrips: [Trip] = try context.fetch(FetchDescriptor<Trip>())
        if !existingTrips.contains(where: { (trip: Trip) -> Bool in trip.id == thirdDemoTripID }) {
            try addThirdTrip(context: context)
            try addWords(context: context)
            try context.save()
        }
        if dailyCirclesEnabled {
            try seedSyntheticDailyMomentsIfEnabled(context: context, dailyCirclesEnabled: true)
            try addThirdTripDailyMomentIfNeeded(context: context)
        }
        return try sharedChapters(context: context, unsent: unsent)
    }

    /// The same, reading the sample data from the app's bundle (Debug
    /// builds carry it). Nil when the bundle has none.
    @discardableResult
    static func seedSharedChapters(context: ModelContext, bundle: Bundle = .main, unsent: Int = 0, dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled) throws -> SharedChapters? {
        guard let url = bundle.url(forResource: "sample-data", withExtension: "json") else { return nil }
        return try seedSharedChapters(context: context, data: Data(contentsOf: url), unsent: unsent, dailyCirclesEnabled: dailyCirclesEnabled)
    }

    /// The launch argument that adds a large synthetic library on top of
    /// the demo chapters (`-MomentsPhoneBulkPhotos 4000`), for measuring
    /// the grid at scale. Debug builds only; nothing here is real.
    static let bulkPhotosArgument = "-MomentsPhoneBulkPhotos"

    /// How many bulk photos a launch asks for, if any.
    static func requestedBulkPhotos(in arguments: [String]) -> Int? {
        guard let index = arguments.firstIndex(of: bulkPhotosArgument), index + 1 < arguments.count,
              let count = Int(arguments[index + 1]), count > 0 else { return nil }
        return min(count, 50_000)
    }

    /// Adds `count` synthetic photos in chapters of 120, a week apart and
    /// before the demo chapters, all near 0,0.
    static func seedBulkPhotos(context: ModelContext, count: Int) throws {
        let perChapter = 120
        var made = 0
        var chapter = 0
        while made < count {
            let tripID = String(format: "bulk-%03d", chapter)
            let trip = Trip(id: tripID, name: "Bulk chapter \(chapter + 1)")
            context.insert(trip)
            let start: Date = demoStart.addingTimeInterval(-Double(chapter + 1) * 7 * 86_400)
            var photos: [MediaItem] = []
            for index in 0..<min(perChapter, count - made) {
                let number: Int = made + index
                let photo = MediaItem(
                    id: String(format: "B%05d", number),
                    captureDate: start.addingTimeInterval(Double(index) * 1_800),
                    latitude: 0.01 + Double(chapter % 10) * 0.001,
                    longitude: 0.0,
                    kind: .photo,
                    width: number % 3 == 0 ? 600 : 720,
                    height: number % 3 == 0 ? 720 : 540,
                    source: .demo,
                    title: "Bulk moment \(number)",
                    tripID: tripID,
                    trip: trip
                )
                context.insert(photo)
                photos.append(photo)
            }
            trip.items.append(contentsOf: photos)
            made += photos.count
            chapter += 1
        }
        try context.save()
    }

    private static let demoStart: Date = Date(timeIntervalSince1970: 952_646_400) // 2000-03-10 00:00 UTC

    /// Six photos over three days a month after the second trip, near 0,0.
    private static func addThirdTrip(context: ModelContext) throws {
        let trip: Trip = Trip(id: thirdDemoTripID, name: thirdDemoTripID)
        context.insert(trip)
        let place: Place = Place(id: "demo-demo-place-8", name: "Demo place 8", kind: .spot, latitude: 0.02, longitude: 0.0)
        context.insert(place)
        var photos: [MediaItem] = []
        for index in 0..<6 {
            let photo: MediaItem = MediaItem(
                id: String(format: "D%04d", 28 + index),
                captureDate: demoStart.addingTimeInterval(Double(index / 2) * 86_400 + Double(9 + index) * 3_600),
                latitude: 0.02 + Double(index) * 0.001,
                longitude: 0.0,
                kind: .photo,
                width: index % 2 == 0 ? 720 : 600,
                height: index % 2 == 0 ? 540 : 720,
                source: .demo,
                title: "Demo moment \(28 + index)",
                tripID: thirdDemoTripID,
                trip: trip
            )
            photo.place = place
            context.insert(photo)
            photos.append(photo)
        }
        trip.items.append(contentsOf: photos)
    }

    /// Two memories per chapter from each person, a day after their
    /// photos, and comments under two of this person's memories.
    private static func addWords(context: ModelContext) throws {
        let photos: [String: MediaItem] = Dictionary(
            try context.fetch(FetchDescriptor<MediaItem>()).map { (photo: MediaItem) -> (String, MediaItem) in (photo.id, photo) },
            uniquingKeysWith: { (first: MediaItem, _: MediaItem) -> MediaItem in first }
        )
        // (photo, whose, words): synthetic sentences only.
        let lines: [(photo: String, own: Bool, text: String)] = [
            ("D0003", true, "Synthetic memory: the first morning."),
            ("D0003", false, "Synthetic memory: the other side of the same morning."),
            ("D0011", false, "Synthetic memory: a long walk."),
            ("D0017", true, "Synthetic memory: rain all afternoon."),
            ("D0017", false, "Synthetic memory: we waited it out."),
            ("D0024", true, "Synthetic memory: the last evening."),
            ("D0029", true, "Synthetic memory: a new place."),
            ("D0029", false, "Synthetic memory: I remember the light."),
            ("D0031", true, "Synthetic memory: the way back."),
            ("D0032", false, "Synthetic memory: one more photo.")
        ]
        #if DEBUG
        let seedBlindBox: Bool = ProcessInfo.processInfo.arguments.contains("-MomentsUITestBlindBoxSeed")
        let seedStamps: Bool = ProcessInfo.processInfo.arguments.contains("-MomentsUITestCoupleStamps")
        #else
        let seedBlindBox = false
        let seedStamps = false
        #endif
        for (index, line) in lines.enumerated() {
            guard let photo = photos[line.photo], let taken = photo.captureDate else { continue }
            let written: Date = taken.addingTimeInterval(86_400 + Double(index) * 60)
            let isSealedPartner: Bool = seedBlindBox && !line.own && (line.photo == "D0011" || line.photo == "D0029" || line.photo == "D0032")
            let memory = Memory(
                id: "demo-memory-\(line.photo)-\(line.own ? "me" : "partner")",
                text: line.text,
                author: line.own ? .me : .partner,
                authorAccountID: line.own ? MomentsAccount.localID : demoPartnerAccountID,
                createdAt: written,
                updatedAt: written,
                mediaItem: photo,
                sealedUntilBothWritten: isSealedPartner ? true : nil
            )
            context.insert(memory)
            if seedStamps, line.own, let kind: MemoryStampKind = line.photo == "D0017" ? .love : (line.photo == "D0029" ? .hug : nil) {
                context.insert(MemoryStamp(memoryID: memory.id, accountID: demoPartnerAccountID, stampKindRaw: kind.rawValue, changedAt: written.addingTimeInterval(120)))
            }
            // Synthetic conflict revision on D0003 for C10 ("Earlier versions")
            // tests and the release tour.
            if line.photo == "D0003", line.own {
                context.insert(MemoryRevision(
                    id: "demo-revision-D0003-me-1",
                    text: "Synthetic memory: the first morning from another device.",
                    editedBy: MomentsAccount.localID,
                    editedAt: written.addingTimeInterval(-240),
                    baseRevision: 1,
                    reason: "conflict",
                    memory: memory
                ))
            }
        }
        // Synthetic settled AI place fix and "About this place" description on
        // D0024 for B3 tests and the release tour.
        if let photo = photos["D0024"], let taken = photo.captureDate {
            let noteID = "demo-note-D0024-ai"
            let placeNoteID = "demo-place-note-D0024"
            let correctedPlace = "Demo riverside"
            let descriptionText = "Synthetic place description: a quiet riverside walk after dusk."
            let written: Date = taken.addingTimeInterval(86_400 + 600)
            context.insert(PlaceOverride(
                mediaID: photo.id,
                nameOverride: correctedPlace,
                updatedAt: written,
                updatedBy: MomentsAccount.localID,
                mediaItem: photo
            ))
            context.insert(PlaceNote(
                id: placeNoteID,
                placeName: correctedPlace,
                text: descriptionText,
                authorAccountID: MomentsAccount.localID,
                updatedAt: written,
                sourceNoteID: noteID
            ))
            let aiNote = PhotoNote(
                id: noteID,
                mediaID: photo.id,
                authorAccountID: MomentsAccount.localID,
                text: "Synthetic memory: the last evening.",
                createdAt: written,
                status: .done
            )
            var undoRecord = PhotoNoteUndoRecord()
            undoRecord.overrides = [
                PhotoNoteUndoRecord.OverrideChange(
                    mediaID: photo.id,
                    previousName: nil,
                    created: true,
                    writtenName: correctedPlace
                )
            ]
            undoRecord.placeNotes = [
                PhotoNoteUndoRecord.TextChange(
                    recordID: placeNoteID,
                    previousText: nil,
                    created: true,
                    writtenText: descriptionText
                )
            ]
            aiNote.undoRecord = undoRecord
            context.insert(aiNote)
        }
        var comments: [(id: String, memory: String, parent: String?, own: Bool, text: String)] = [
            ("demo-comment-1", "demo-memory-D0017-me", nil, false, "Synthetic comment: and then the sun came out."),
            ("demo-comment-2", "demo-memory-D0017-me", "demo-comment-1", true, "Synthetic reply: just in time."),
            ("demo-comment-3", "demo-memory-D0031-me", nil, false, "Synthetic comment: I would go back.")
        ]
        if seedBlindBox {
            comments.append(
                ("demo-comment-blindbox-D0032", "demo-memory-D0032-partner", nil, false, "Synthetic blind-box comment: hidden until both write.")
            )
        }
        for (index, comment) in comments.enumerated() {
            let written: Date = demoStart.addingTimeInterval(5 * 86_400 + Double(index) * 600)
            context.insert(Comment(
                id: comment.id,
                memoryID: comment.memory,
                parentCommentID: comment.parent,
                text: comment.text,
                authorAccountID: comment.own ? MomentsAccount.localID : demoPartnerAccountID,
                createdAt: written,
                updatedAt: written
            ))
        }
    }

    private static func addThirdTripDailyMomentIfNeeded(context: ModelContext) throws {
        guard !Set(try context.fetch(FetchDescriptor<DailyMoment>()).map(\.id)).contains(demoOwnThirdTripDailyMomentID) else { return }
        let createdAt = demoStart.addingTimeInterval(15 * 3_600)
        context.insert(DailyMoment(
            id: demoOwnThirdTripDailyMomentID, circleID: "", authorAccountID: MomentsAccount.localID,
            captureDate: demoStart.addingTimeInterval(14 * 3_600), createdAt: createdAt, updatedAt: createdAt,
            mediaKind: .photo, placeName: "Demo place 8", remarkText: "Synthetic daily moment: quiet morning walk."
        ))
        try context.save()
    }

    private static func sharedChapters(context: ModelContext, unsent: Int) throws -> SharedChapters {
        let trips: [Trip] = try context.fetch(FetchDescriptor<Trip>())
        func newest(_ trip: Trip) -> Date { trip.items.compactMap(\.captureDate).max() ?? .distantPast }
        let chapterIDs: [String] = trips
            .filter { (trip: Trip) -> Bool in !trip.items.isEmpty }
            .sorted { (lhs: Trip, rhs: Trip) -> Bool in (newest(lhs), lhs.id) > (newest(rhs), rhs.id) }
            .map(\.id)
        let memories: [Memory] = try context.fetch(FetchDescriptor<Memory>())
            .filter { (memory: Memory) -> Bool in memory.id.hasPrefix("demo-memory-") }
            .sorted { (lhs: Memory, rhs: Memory) -> Bool in (lhs.createdAt, lhs.id) > (rhs.createdAt, rhs.id) }
        let own: [String] = memories.filter(\.isOwn).map(\.id)
        let partner: [String] = memories.filter { (memory: Memory) -> Bool in !memory.isOwn }.map(\.id)
        let comments: [String] = try context.fetch(FetchDescriptor<Comment>())
            .filter { (comment: Comment) -> Bool in comment.id.hasPrefix("demo-comment-") }
            .map(\.id)
            .sorted()
        let ownDailyMomentIDs: [String] = try context.fetch(FetchDescriptor<DailyMoment>())
            .filter { $0.deletedAt == nil && $0.id.hasPrefix("demo-daily-own-") }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return rhs.createdAt < lhs.createdAt }
                return lhs.id < rhs.id
            }
            .map(\.id)
        return SharedChapters(
            chapterIDs: chapterIDs,
            ownMemoryIDs: own,
            partnerMemoryIDs: partner,
            commentIDs: comments,
            unsentMemoryIDs: Array(own.prefix(max(0, unsent))),
            ownDailyMomentIDs: ownDailyMomentIDs
        )
    }
}
#endif
