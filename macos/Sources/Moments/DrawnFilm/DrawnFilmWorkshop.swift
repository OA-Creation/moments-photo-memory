// high-risk: privacy: puts together what sends a chapter to the person's own AI
import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Makes the `DrawnFilmMaker` of the app: the AI of Settings › AI, the chapter
/// read afresh before everything that is sent, the shut-in page that tries out
/// what comes back, and the notification at the end.
@MainActor
enum DrawnFilmWorkshop {
    static func maker(container: ModelContainer, library: URL, defaults: UserDefaults = .standard) -> DrawnFilmMaker {
        let app = DrawnFilmMaker.App(
            endpoint: { connectedAI() },
            packet: { (chapterID: String) async throws -> DrawnFilmPacket in
                do {
                    let given: DrawnFilmGathering.Packed = try await packed(chapterID, keeping: nil, container: container)
                    if let obstacle = given.obstacle { throw obstacle }
                    return given.packet
                } catch {
                    if !Task.isCancelled { MomentsLog.error(.app, "drawnFilmNothingToDraw", error: error) }
                    throw error
                }
            },
            tools: { (chapterID: String, endpoint: AIEndpoint) -> DrawnFilmDrawing.Tools in
                // Without a named model, the next one when the key cannot use this one.
                let all: [AIEndpoint] = connectedAIs(startingAt: usable)
                let endpoints: [AIEndpoint] = all.first == endpoint ? all : [endpoint]
                return DrawnFilmDrawing.Tools(
                    gather: { known in try await material(chapterID, keeping: known, container: container) },
                    ask: { request, used, text in
                        try await request.ask(firstOf: startingFromRemembered(endpoints), throttle: AIThrottle.shared, open: { (sent: URLRequest) async throws -> AIStreamedReply in
                            try await send(sent, to: endpoint, connected: connectedAI(), open: { try await DrawnFilmConnection.open($0) })
                        }, switched: { (next: AIEndpoint) in await remember(next) }, used: used, text: text)
                    },
                    look: { ids, film, folder in try await look(at: ids, of: film, in: folder) },
                    changed: { _, _ in }
                )
            },
            ended: { (chapterID: String, status: DrawnFilmStatus) in tell(chapterID, status) },
            defaults: defaults
        )
        let shelf = DrawnFilmShelf(library: library)
        Task.detached(priority: .utility) { letGo(shelf, container: container) }
        let maker = DrawnFilmMaker(shelf: shelf, app: app)
        #if !os(macOS)
        pauseInBackground(maker)
        #endif
        return maker
    }

    /// The AI of Settings › AI, only while AI is on and the custom model is
    /// chosen: a key kept from before is not a yes. The same rule as for
    /// covers, chapters and translations.
    static func connectedAI(settings: AISettings = .load(), apiKey: (CloudProvider) -> String? = AIKeychain.key(for:)) -> AIEndpoint? {
        connectedAIs(settings: settings, apiKey: apiKey, startingAt: usable).first
    }

    /// The same AI, and while no model is named for Claude the models to try
    /// in turn (`DrawnFilmRequest.claudeModels`), from the one the key could
    /// use last.
    static func connectedAIs(
        settings: AISettings = .load(), apiKey: (CloudProvider) -> String? = AIKeychain.key(for:), startingAt usable: AIEndpoint?
    ) -> [AIEndpoint] {
        guard settings.enabled, settings.engine == .cloud else { return [] }
        let isNamed: Bool = !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isClaude: Bool = settings.provider == .claude || AIService.isAnthropic(settings.baseURL)
        let models: [String] = isNamed || !isClaude ? [settings.model] : DrawnFilmRequest.claudeModels
        let endpoints: [AIEndpoint] = models.compactMap { (model: String) -> AIEndpoint? in
            var film: AISettings = settings
            film.model = model
            // The effort in Settings was set for Haiku and the notes.
            if !isNamed, isClaude { film.reasoningEffort = AIReasoningEffort.low.rawValue }
            return try? NoteOrganizerFactory.cloudEndpoint(settings: film, apiKey: apiKey).get()
        }
        return isNamed ? endpoints : startingFromUsable(endpoints, usable: usable)
    }

    private static func startingFromRemembered(_ endpoints: [AIEndpoint]) -> [AIEndpoint] {
        startingFromUsable(endpoints, usable: usable)
    }

    private static func startingFromUsable(_ endpoints: [AIEndpoint], usable: AIEndpoint?) -> [AIEndpoint] {
        guard let usable, let from = endpoints.firstIndex(where: { $0.apiKey == usable.apiKey && $0.model == usable.model }) else { return endpoints }
        return Array(endpoints[from...])
    }

    /// The model the key fell back to, until the app closes: the next request
    /// and the cost on the page start from it.
    private static var usable: AIEndpoint?
    private static func remember(_ endpoint: AIEndpoint) { usable = endpoint }

    /// Everything a film sends passes here, a second try too. Once AI is
    /// turned off, or another service or key is connected, nothing more goes
    /// out. Another model at the same service is for the next press.
    static func send(
        _ request: URLRequest, to endpoint: AIEndpoint, connected: AIEndpoint?,
        open: @Sendable (URLRequest) async throws -> AIStreamedReply
    ) async throws -> AIStreamedReply {
        guard connected?.url == endpoint.url, connected?.apiKey == endpoint.apiKey else { throw AIFailure(.notSetUp) }
        return try await open(request)
    }

    #if !os(macOS)
    /// An iPhone app that leaves the screen is soon suspended, and its
    /// connection with it: the film stops in good order and can go on later.
    private static func pauseInBackground(_ maker: DrawnFilmMaker) {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak maker] _ in
            MainActor.assumeIsolated {
                guard let maker else { return }
                let time: UIBackgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask()
                maker.interrupt()
                Task {
                    // Enough to write down what has arrived.
                    try? await Task.sleep(for: .seconds(3))
                    UIApplication.shared.endBackgroundTask(time)
                }
            }
        }
    }
    #endif

    /// Removes the films of chapters deleted for good. That is after the 30
    /// days a deleted photo has too, or later when the app is seldom opened:
    /// until then a chapter may come back.
    @discardableResult
    nonisolated static func letGo(_ shelf: DrawnFilmShelf, container: ModelContainer, now: Date = .now) -> [String] {
        // A library that cannot be read is no library without chapters.
        guard let present = try? chapterIDs(container: container) else { return [] }
        return shelf.removeFilms(ofChaptersNotIn: present, goneFor: RecentlyDeleted.retention, now: now)
    }

    /// The ids `trip(_:container:)` finds.
    private nonisolated static func chapterIDs(container: ModelContainer) throws -> Set<String> {
        let context = ModelContext(container)
        let kind: String = UserGroup.Kind.chapter.rawValue
        let trips: [String] = try context.fetch(FetchDescriptor<Trip>()).map(\.id)
        let groups: [String] = try context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == kind })).map(\.chapterPageID)
        return Set(trips + groups)
    }

    // MARK: What goes out

    /// Read from the store and from the share as they are now, so a photo
    /// deleted, moved out of the chapter or no longer shared is not sent again.
    private static func material(_ chapterID: String, keeping known: [String: String]?, container: ModelContainer) async throws -> DrawnFilmDrawing.Material {
        let packed: DrawnFilmGathering.Packed = try await self.packed(chapterID, keeping: known, container: container)
        return DrawnFilmDrawing.Material(packet: packed.packet, pictures: packed.pictures)
    }

    private static func packed(_ chapterID: String, keeping known: [String: String]?, container: ModelContainer) async throws -> DrawnFilmGathering.Packed {
        let isShared: Bool = isCertainlyShared(chapterID, sharing: SharingController.current)
        let given: DrawnFilmGathering.Packed = try await packed(chapterID, isShared: isShared, keeping: known, container: container)
        // Sharing may have ended while the pictures were made.
        guard isShared == isCertainlyShared(chapterID, sharing: SharingController.current) else {
            return try await packed(chapterID, keeping: known, container: container)
        }
        return given
    }

    /// Fetching the pictures can take a while, so the chapter is read once
    /// more after it: only what is in it then goes, with the words of then.
    nonisolated static func packed(
        _ chapterID: String, isShared: Bool, keeping known: [String: String]?, container: ModelContainer,
        thumbnail: @escaping @Sendable (ThumbnailSource) async -> CGImage? = DrawnFilmGathering.thumbnails()
    ) async throws -> DrawnFilmGathering.Packed {
        let read: @Sendable () async throws -> DrawnFilmGathering.Chapter = {
            try await Task.detached(priority: .userInitiated) { () throws -> DrawnFilmGathering.Chapter in
                guard let trip = try trip(chapterID, container: container) else { throw CocoaError(.fileNoSuchFile) }
                return try DrawnFilmGathering.chapter(trip, isShared: isShared, container: container)
            }.value
        }
        let before: DrawnFilmGathering.Packed = try await DrawnFilmGathering.pack(try await read(), keeping: known, thumbnail: thumbnail)
        return DrawnFilmGathering.packed(try await read(), from: before, keeping: known)
    }

    /// The other person's photos and words go out only while the chapter is
    /// in the share for sure. The owner's own choice counts, not what is
    /// still on its way out of the share.
    static func isCertainlyShared(_ chapterID: String, sharing: SharingController?) -> Bool {
        guard let sharing else { return false }
        return isCertainlyShared(chapterID, phase: sharing.phase, chosen: sharing.sharedTripIDs, received: sharing.effectiveSharedTripIDs)
    }

    static func isCertainlyShared(_ chapterID: String, phase: SharingController.Phase, chosen: Set<String>, received: Set<String>) -> Bool {
        switch phase {
        case .invited, .shared(isOwner: true): chosen.contains(chapterID)
        case .shared(isOwner: false): received.contains(chapterID)
        case .unavailable, .checking, .signedOut, .notShared: false
        }
    }

    /// The chapter by its page's id, with the photos that are in it now: a
    /// trip, or a chapter made from an event or picked by hand.
    nonisolated static func trip(_ id: String, container: ModelContainer) throws -> TimelineTrip? {
        let context = ModelContext(container)
        let source: TimelineSourceTrip
        var items: [MediaItem] = []
        if let trip = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first {
            items = trip.items
            source = TimelineSourceTrip(id: id, name: trip.effectiveName, itemIDs: items.map(\.id), startDate: trip.startDate, endDate: trip.endDate)
        } else {
            let kind: String = UserGroup.Kind.chapter.rawValue
            guard let group = try context.fetch(FetchDescriptor<UserGroup>(predicate: #Predicate { $0.kindRaw == kind })).first(where: { $0.chapterPageID == id }) else { return nil }
            let groupID: String = group.id
            let members: [String] = try context.fetch(FetchDescriptor<UserGroupItem>(predicate: #Predicate { $0.groupID == groupID && !$0.excluded })).map(\.mediaID)
            for start in stride(from: 0, to: members.count, by: 400) {
                let chunk: [String] = Array(members[start..<min(members.count, start + 400)])
                items += try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { chunk.contains($0.id) }))
            }
            let info: ChapterInfo = group.chapterInfo
            source = TimelineSourceTrip(id: id, name: group.name, itemIDs: items.map(\.id), startDate: info.startDate, endDate: info.endDate)
        }
        let snapshots: [TimelineItemSnapshot] = items.filter { $0.deletedAt == nil }.map { TimelineItemSnapshot(item: $0) }
        return TimelineBuilder(calendar: .current).build(items: snapshots, trips: [source]).trips.first { $0.id == id }
    }

    // MARK: Trying out what came back

    /// Runs these shots and takes two stills of each, with blank prints where
    /// the photos go: the AI looks at its drawing, not at the photos again.
    /// No photo is handed to the page, so none can be in a still.
    static func look(at ids: [String], of film: DrawnFilm, in folder: DrawnFilmFolder) async throws -> (faults: [DrawnFilmFault], pictures: [DrawnFilmPicture]) {
        let reading = Task.detached { () throws -> (cast: String, codes: [String: String]) in
            var codes: [String: String] = [:]
            for segment in film.segments where segment.state == .ready { codes[segment.id] = try? folder.code(of: segment) }
            return (film.cast == nil ? "" : try folder.castCode(of: film), codes)
        }
        let kept: (cast: String, codes: [String: String]) = try await reading.value
        let segments: [DrawnFilm.Segment] = film.segments.filter { ids.contains($0.id) }
        let shots: [DrawnFilmStage.Shot] = segments.compactMap { segment in
            kept.codes[segment.id].map { DrawnFilmStage.Shot(id: segment.id, start: segment.start, end: segment.end, code: $0) }
        }
        let stage = DrawnFilmStage()
        defer { stage.close() }
        try await stage.show(cast: kept.cast, shots: shots, pictures: film.photos.map { DrawnFilmStage.Picture(id: $0, jpeg: nil) })

        var faults: [DrawnFilmFault] = segments.filter { kept.codes[$0.id] == nil }.map { DrawnFilmFault(.damaged, segment: $0.id) }
        var stills: [Data] = []
        for shot in shots {
            try Task.checkCancellation()
            if let fault = await stage.check(shot: shot.id).fault {
                faults.append(fault)
                continue
            }
            for part in [0.25, 0.8] where stills.count < DrawnFilmSheet.cells * DrawnFilmSheet.most {
                let time: Double = shot.start + (shot.end - shot.start) * part
                if let still = try? await stage.still(shot: shot.id, at: time, width: DrawnFilmSheet.cellWidth, style: film.style.base, blanks: true) { stills.append(still) }
            }
        }
        try Task.checkCancellation()
        let taken: [Data] = stills
        return (faults, await Task.detached { DrawnFilmSheet.sheets(of: taken) }.value)
    }

    // MARK: At the end

    /// Only while nobody is looking at the app; the chapter's own page shows
    /// it otherwise. A film paused because the app went away needs no telling.
    private static func tell(_ chapterID: String, _ status: DrawnFilmStatus) {
        if TestDataIsolationGuard.isTestProcess { return }
        #if os(macOS)
        guard !NSApplication.shared.isActive else { return }
        #else
        guard UIApplication.shared.applicationState != .active else { return }
        #endif
        guard let words = DrawnFilmWords.notification(status.phase) else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false else { return }
            let note = UNMutableNotificationContent()
            note.title = words.title
            note.body = words.body
            note.sound = .default
            note.threadIdentifier = "moments.film"
            note.userInfo = [PageLink.notificationChapterKey: chapterID]
            try? await center.add(UNNotificationRequest(identifier: "drawn-film-\(chapterID)", content: note, trigger: nil))
        }
    }
}
