import CoreGraphics
import CryptoKit
import Foundation
import MomentsCore
import os
import SwiftData

// MARK: - Storage

/// The cover picker's book (`ChapterCoverBook`): the cover it picked for
/// each chapter and what it needs to pick again only when it should. Kept
/// with the library's decisions on this Mac, so it travels with backups;
/// never synced (each Mac picks its own).
enum ChapterCoverStore {
    static let key = "moments.chapters.coverPicks"

    private static let cachedBook = OSAllocatedUnfairLock<(stored: String, book: ChapterCoverBook)?>(initialState: nil)

    static func book(defaults: any DecisionStore = TripAssignmentLocks.store) -> ChapterCoverBook {
        let stored: String = defaults.string(forKey: key) ?? ""
        if let hit: ChapterCoverBook = cachedBook.withLock({ $0?.stored == stored ? $0?.book : nil }) {
            return hit
        }
        let decoded: ChapterCoverBook = ChapterCoverBook.decode(stored.isEmpty ? nil : stored)
        cachedBook.withLock { $0 = (stored, decoded) }
        return decoded
    }

    static func save(_ book: ChapterCoverBook, defaults: any DecisionStore = TripAssignmentLocks.store) {
        defaults.set(book.encoded(), forKey: key)
    }

    /// The Vision-ranked shortlist of candidate cover photo IDs for a chapter.
    static func shortlist(for chapterID: String, defaults: any DecisionStore = TripAssignmentLocks.store) -> [String] {
        book(defaults: defaults).picks[chapterID]?.shortlist ?? []
    }

    /// Saves a freshly computed saliency focus for a photo in the cover book.
    static func recordFocus(_ focus: CoverFocus, for itemID: String, defaults: any DecisionStore = TripAssignmentLocks.store) {
        var current = book(defaults: defaults)
        guard current.focus[itemID] != focus else { return }
        current.focus[itemID] = focus
        save(current, defaults: defaults)
    }

    @MainActor private static var lastPicked: (stored: String, picked: [String: String])?

    /// The picked covers by chapter id, decoded once for each version of
    /// the book, so a page built often reads them cheaply.
    @MainActor static func picked(defaults: any DecisionStore = TripAssignmentLocks.store) -> [String: String] {
        let stored: String = defaults.string(forKey: key) ?? ""
        if let lastPicked, lastPicked.stored == stored { return lastPicked.picked }
        let picked: [String: String] = ChapterCoverBook.decode(stored).picks.mapValues(\.itemID)
        lastPicked = (stored, picked)
        return picked
    }

    /// Each chapter's cover by chapter id: the one chosen by hand while it
    /// is still in its chapter, else the one picked. The card and the
    /// opened chapter both show this one.
    static func covers(chosen: [String: String], picked: [String: String], chapters: [TimelineTrip]) -> [String: String] {
        guard !chosen.isEmpty else { return picked }
        var covers: [String: String] = picked
        for chapter in chapters {
            guard let hand = chosen[chapter.id] else { continue }
            // A hand choice that has left its chapter gives way to the pick.
            if chapter.orderedItems.contains(where: { (item: TimelineItemSnapshot) -> Bool in item.id == hand }) {
                covers[chapter.id] = hand
            }
        }
        return covers
    }
}

// MARK: - Asking the person's AI

/// The cloud model the person set up, asked once per chapter which of the
/// short-listed photos should be its cover (AGENTS.md › Privacy › Chapter
/// covers). Only when AI is on and set to a cloud model: Apple's on-device
/// model reads no pictures, and choosing it means nothing goes out.
enum ChapterCoverAI {
    struct Asker {
        /// Which setup answers, without its key: a setup that turned cover
        /// requests down is not asked again until it changes.
        let setup: String
        let ask: (CoverPrompt, [Data]) async throws -> String
    }

    enum Failure: Error, Equatable {
        /// The setup turned the request down for good: a refused key, a
        /// model that takes no pictures, an address that is not there.
        case refused
        /// Offline, busy, a passing fault or a spent balance: try again on
        /// a later pass.
        case later
    }

    static func asker(settings: AISettings = .load(), apiKey: (CloudProvider) -> String? = AIKeychain.key(for:)) -> Asker? {
        guard settings.enabled, settings.engine == .cloud,
              let endpoint = try? NoteOrganizerFactory.cloudEndpoint(settings: settings, apiKey: apiKey).get() else { return nil }
        return Asker(setup: setup(of: endpoint)) { (prompt: CoverPrompt, jpegs: [Data]) async throws -> String in
            try await send(prompt, jpegs: jpegs, to: endpoint)
        }
    }

    /// Tells setups apart, so a new key, model or address is asked again
    /// after an old one was refused. Holds a one-way hash of the key, never
    /// the key.
    static func setup(of endpoint: AIEndpoint) -> String {
        let key: String = SHA256.hash(data: Data(endpoint.apiKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return ChapterCoverBook.digest(of: [endpoint.style == .anthropic ? "anthropic" : "openai", endpoint.url.absoluteString, endpoint.model, key])
    }

    /// The request for `endpoint`, carrying the prompt and the thumbnails.
    static func request(_ prompt: CoverPrompt, jpegs: [Data], endpoint: AIEndpoint) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        let body: [String: Any]
        switch endpoint.style {
        case .anthropic:
            let known: ClaudeModel? = ClaudeModel(rawValue: endpoint.model)
            let fallbacks: Bool = known?.supportsServerFallback == true
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(AIService.anthropicVersion, forHTTPHeaderField: "anthropic-version")
            if fallbacks { request.setValue(AIService.fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
            body = prompt.anthropicBody(model: endpoint.model, jpegs: jpegs, effortLow: known != nil, fallbacks: fallbacks)
        case .openAICompatible:
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
            body = prompt.openAIBody(model: endpoint.model, jpegs: jpegs)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// The model's text, read the way every question's answer is
    /// (`AIService`), asked as background work through the app's throttle
    /// (`AIThrottle`): a slow-down is waited out and the request sent again.
    /// An answer without a choice in it comes back empty, at once, so the
    /// chapter keeps the device's pick: asked again, the model would say the
    /// same, and each question carries the thumbnails.
    static func send(
        _ prompt: CoverPrompt,
        jpegs: [Data],
        to endpoint: AIEndpoint,
        throttle: AIThrottle = .shared,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { (request: URLRequest) async throws -> (Data, URLResponse) in
            try await AIConnection.judging.data(for: request)
        }
    ) async throws -> String {
        do {
            let written: URLRequest = try Self.request(prompt, jpegs: jpegs, endpoint: endpoint)
            return try await throttle.ask(endpoint, .background) {
                try await AILeave.check()
                do {
                    return try await AIService.answer(to: written, of: endpoint, send: transport)
                } catch let error as AIFailure where failure(error) == nil {
                    return ""
                }
            }
        } catch let error as AIFailure {
            guard let meaning = failure(error) else { return "" }
            throw meaning
        }
    }

    /// What a failure means here. Nil when the model did answer, with no
    /// choice in it: it declined, or its answer had no text. Asking the same
    /// setup again gets the same no to a wrong key, model or address, a
    /// region, a request not accepted (a model that takes no pictures) or an
    /// http:// address; anything else, a spent balance or a gateway's
    /// passing 5xx about the model too, waits for a later pass.
    static func failure(_ error: AIFailure) -> Failure? {
        switch error.kind {
        case .refused:
            return nil
        case .badAnswer:
            // The system's own trouble reading the answer passes.
            return error.networkCode == nil ? nil : .later
        case .modelNotFound:
            // A gateway also says so with a 5xx while its channels for the
            // model are down for a while: that passes.
            return (error.status ?? 0) >= 500 ? .later : .refused
        case .notSetUp, .unavailable, .badKey, .forbidden, .regionNotServed, .addressNotFound, .badRequest,
             .insecureAddress:
            return .refused
        case .noBalance, .quotaUsedUp, .periodQuotaExhausted, .cannotConnect, .offline, .timedOut, .rateLimited, .serverError,
             .overloaded, .other:
            return .later
        }
    }
}

// MARK: - Picking

/// Picks the cover of each chapter nobody chose one for (owner,
/// 2026-12-06): the device looks at up to `CoverRanking.lookLimit` of the
/// chapter's photos on thumbnails already here, keeps a short list, and
/// shows its first choice; with AI on and a cloud model set up, that model
/// then chooses from the list, once per chapter. Looks again only when
/// photos come into a chapter. Reads the chapter's photo models on the main
/// thread within the shared turn budget; thumbnails and Vision work off it.
/// Shared by the Mac and the iPhone: each passes its own thumbnails.
@MainActor
final class ChapterCoverRunner {
    /// Thumbnails are read at the size of the cards' prints, so the disk
    /// cache often has them already.
    static let lookWidth = 400
    static let lookHeight = 320

    /// UI tests keep the covers they expect, unless a test asks for this.
    /// Off in the unit-test host, which exists only in Debug builds.
    static var isOn: Bool {
        #if DEBUG
        if UnitTestHostDelegate.isUnitTestHost { return false }
        #endif
        let arguments: [String] = ProcessInfo.processInfo.arguments
        return !arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestCoverPicks")
    }

    /// What the runner reads and writes through; tests pass their own.
    struct Tools {
        /// A photo's thumbnail from images already on the device, at about
        /// `lookWidth` × `lookHeight`; never downloaded. Called on the main
        /// actor, where the photo's model may be read.
        var thumbnail: @MainActor (MediaItem) async -> CGImage?
        var decisions: any DecisionStore = TripAssignmentLocks.store
        var look: @Sendable (CGImage) -> CoverLook = { (image: CGImage) -> CoverLook in ChapterCoverLooks.look(at: image) }
        var focus: @Sendable (CGImage) -> CoverFocus? = { (image: CGImage) -> CoverFocus? in ChapterCoverLooks.focus(of: image) }
        var asker: () -> ChapterCoverAI.Asker? = { ChapterCoverAI.asker() }
        var today: () -> Int = { ChapterCoverBook.day(of: Date()) }
        /// True when the active cloud plan requires explicit user triggers for cloud AI cover picking.
        var requiresManualTrigger: () -> Bool = { AISettings.load().requiresManualTriggerForAutomaticAI }
    }

    private let tools: Tools
    /// Passes started, so a pass that was cancelled leaves the newer one alone.
    private var pass = 0
    /// The book every pass works on, in memory, so a pass cut short (the
    /// chapters changed) and the next one never write over each other.
    private var book: ChapterCoverBook? {
        didSet { changed = true }
    }
    /// The book differs from what was last written.
    private var changed = false
    /// What was last written or read, to notice a book changed elsewhere (a
    /// restored backup).
    private var saved: ChapterCoverBook?
    private var lastSave: ContinuousClock.Instant?
    /// Questions to the AI on their way, by chapter id. Not tied to a pass:
    /// a pass cut short leaves its question to finish and be kept, so the
    /// photos are sent once.
    private var asks: [String: Task<Answer?, Never>] = [:]
    /// Chapters with nothing to look at (no stills, or no thumbnail to be
    /// read), by chapter id, with their photos' digest: not read again
    /// until their photos change.
    private var nothingToLook: [String: String] = [:]

    init(tools: Tools) {
        self.tools = tools
    }

    /// The photos "me" and the sweetheart are in, from the people index.
    nonisolated static func ourPhotos(index: PeopleFaceIndex, relations: PersonRelations) -> (mine: Set<String>, theirs: Set<String>) {
        let mine: Set<String> = relations.personID(for: .me).map { index.photoIDs(personID: $0) } ?? []
        let theirs: Set<String> = relations.personID(for: .partner).map { index.photoIDs(personID: $0) } ?? []
        return (mine, theirs)
    }

    /// Writes the book when it changed: at once with `now`, otherwise at
    /// most every two seconds, so a first pass over many chapters redraws
    /// the cards now and then rather than after every chapter.
    private func save(now: Bool) {
        guard changed, let book else { return }
        let clock = ContinuousClock()
        if !now, let lastSave, clock.now - lastSave < .seconds(2) { return }
        changed = false
        guard book != saved else { return }
        ChapterCoverStore.save(book, defaults: tools.decisions)
        saved = book
        lastSave = clock.now
    }

    /// Picks what needs picking among `chapters` and asks the AI what needs
    /// asking. `chosen` are the covers chosen by hand, by chapter id;
    /// `ourPhotos` the photos "me" and the sweetheart are in (`ourPhotos(index:relations:)`);
    /// `askAI` is false while an import is still bringing photos in, so the
    /// one question is asked about the whole chapter. `shelfIsComplete`
    /// says every kind of chapter has been built: only then are chapters
    /// missing for a month forgotten.
    ///
    /// Returns the chapter IDs for which cloud AI chose a cover photo during
    /// this pass (empty when AI was not asked, failed, or returned no choice).
    @discardableResult
    func run(
        chapters: [TimelineTrip],
        chosen: [String: String],
        itemByID: [String: MediaItem],
        memories: [CollectionMemory],
        ourPhotos: (mine: Set<String>, theirs: Set<String>) = ([], []),
        stackIndex: PhotoStackIndex = .empty,
        context: ModelContext?,
        askAI: Bool,
        shelfIsComplete: Bool = false,
        manualAI: Bool = false,
        forceReaskAI: Bool = false
    ) async -> Set<String> {
        pass &+= 1
        let current: Int = pass
        let stored: ChapterCoverBook = ChapterCoverStore.book(defaults: tools.decisions)
        if book == nil || stored != saved {
            book = stored
            saved = stored
            changed = false
        }
        defer { save(now: true) }
        let live: [TimelineTrip] = chapters.filter { (trip: TimelineTrip) -> Bool in !trip.isUnsorted && !trip.orderedItems.isEmpty }
        let splitFavorites: (mine: Set<String>, partner: Set<String>) = context.map(Self.splitFavoriteIDs) ?? ([], [])
        // Personal coding plans keep on-device Vision shortlist automatic while
        // requiring an explicit manual click (`manualAI: true`) to ask cloud AI.
        let allowAI = askAI && (manualAI || !tools.requiresManualTrigger())
        // After the AI could not be reached, the rest waits for a later pass.
        var asker: ChapterCoverAI.Asker? = allowAI ? tools.asker() : nil
        let today: Int = tools.today()
        func stopped() -> Bool { Task.isCancelled || pass != current }

        var shownCovers: Set<String> = []
        var aiPickedChapters: Set<String> = []
        for trip in live {
            if MainThreadTurns.mustWait { await MainThreadTurns.waitForBudget() }
            guard !stopped(), var book else { break }
            let ids: [String] = trip.orderedItems.map(\.id)
            let idSet = Set(ids)
            let handID: String? = chosen[trip.id].flatMap { (id: String) -> String? in ids.contains(id) ? id : nil }
            let chapterFavs = splitFavorites.mine.intersection(idSet)
            let chapterPartnerFavs = splitFavorites.partner.intersection(idSet)
            let chapterMemIDs = Set(trip.orderedItems.compactMap { $0.memories.isEmpty ? nil : $0.id })
            let chapterOurIDs = ourPhotos.mine.union(ourPhotos.theirs).intersection(idSet)
            let signalDigest = ChapterCoverBook.signalDigest(
                favoriteIDs: chapterFavs,
                partnerFavoriteIDs: chapterPartnerFavs,
                memoryPhotoIDs: chapterMemIDs,
                ourPhotoIDs: chapterOurIDs
            )
            var images: [String: CGImage] = [:]
            if book.needsPick(
                trip.id,
                photoIDs: ids,
                chosenByHand: handID != nil,
                signalDigest: signalDigest,
                currentRulesVersion: CoverRanking.rulesVersion
            ),
               nothingToLook[trip.id] != ChapterCoverBook.digest(of: ids) {
                let photos: [CoverPhoto] = await Self.photos(
                    of: trip,
                    itemByID: itemByID,
                    mine: ourPhotos.mine,
                    theirs: ourPhotos.theirs,
                    ownFavorites: splitFavorites.mine,
                    partnerFavorites: splitFavorites.partner,
                    stackIndex: stackIndex
                )
                guard !stopped() else { break }
                let looked: [CoverPhoto] = CoverRanking.toLookAt(photos, limit: CoverRanking.lookBudget(for: photos.count))
                for photo in looked where !stopped() {
                    guard let item = itemByID[photo.id] else { continue }
                    if let image = await tools.thumbnail(item) { images[photo.id] = image }
                }
                guard !stopped() else { break }
                let look = tools.look
                // On Vision's lane, one photo at a time, so a waiting look
                // holds no task's thread (`VisionLane`).
                var looks: [String: CoverLook] = [:]
                for (id, image) in images where !stopped() {
                    looks[id] = await VisionLane.run { look(image) }
                }
                guard !stopped(), var latest = self.book else { break }
                let list: [String] = CoverRanking.shortlist(looked, looks: looks)
                if latest.record(
                    shortlist: list,
                    for: trip.id,
                    photoIDs: ids,
                    signalDigest: signalDigest,
                    rulesVersion: CoverRanking.rulesVersion
                ) == nil {
                    // Nothing to look at (no stills, or no thumbnail could
                    // be read): an earlier pick and whether the AI was asked
                    // stay as they are; the chapter is looked at again on a
                    // later launch, or in this one once its photos change.
                    nothingToLook[trip.id] = ChapterCoverBook.digest(of: ids)
                } else {
                    nothingToLook[trip.id] = nil
                }
                latest.markSeen(trip.id, day: today)
                self.book = latest
            } else if handID == nil, book.settle(trip.id, photoIDs: ids) {
                book.markSeen(trip.id, day: today)
                self.book = book
            } else if book.markSeen(trip.id, day: today) {
                self.book = book
            }

            if handID == nil, let asking = asker, let pick = self.book?.picks[trip.id],
               forceReaskAI ? pick.shortlist.count > 1 : (self.book?.needsAI(trip.id, setup: asking.setup) == true) {
                let reply: Answer? = await answer(from: asking, about: trip, pick: pick, photoIDs: Set(ids), images: images, itemByID: itemByID, memories: memories)
                if case .chose(let chosenID?) = reply, pick.shortlist.contains(chosenID) {
                    aiPickedChapters.insert(trip.id)
                }
                if reply == .later || reply == .refused { asker = nil }
                guard !stopped() else { break }
            }

            // Where to crop the cover shown, chosen by hand or picked.
            if let cover = handID ?? self.book?.picks[trip.id]?.itemID {
                shownCovers.insert(cover)
                if self.book?.focus[cover] == nil, let item = itemByID[cover] {
                    var image: CGImage? = images[cover]
                    if image == nil { image = await tools.thumbnail(item) }
                    if let image {
                        let focus = tools.focus
                        let found: CoverFocus? = await VisionLane.run { focus(image) }
                        // Nothing stands out: the middle, not looked for again.
                        self.book?.focus[cover] = found ?? CoverFocus(x: 0.5, y: 0.5)
                    }
                }
            }
            save(now: false)
        }
        // Chapters missing for a month are forgotten, and only by a pass
        // that saw the whole shelf (`ChapterCoverBook.prune`).
        if shelfIsComplete, !stopped(), !live.isEmpty, var latest = book,
           latest.prune(keeping: Set(live.map(\.id)), covers: shownCovers, today: today) {
            book = latest
        }
        return aiPickedChapters
    }

    enum Answer: Equatable {
        /// The AI answered: the photo it chose, nil when it named none of
        /// the list. Not asked about the chapter again.
        case chose(String?)
        /// The setup turned the request down: not asked again until it
        /// changes.
        case refused
        /// Could not be reached: asked again on a later pass.
        case later
        /// The short list's thumbnails could not all be read here (or
        /// fewer than two of its photos are left, or one was deleted since
        /// the pass began): nothing was sent, asked
        /// again on a later pass.
        case notSent
    }

    /// The AI's answer about one chapter, recorded in the book. The
    /// question goes out once: one already on its way is waited for, not
    /// sent again, and it is kept even when the pass that sent it is cut
    /// short.
    private func answer(
        from asker: ChapterCoverAI.Asker,
        about trip: TimelineTrip,
        pick: ChapterCoverBook.Pick,
        photoIDs: Set<String>,
        images: [String: CGImage],
        itemByID: [String: MediaItem],
        memories: [CollectionMemory]
    ) async -> Answer? {
        let chapterID: String = trip.id
        let task: Task<Answer?, Never>
        if let running = asks[chapterID] {
            task = running
        } else {
            task = Task { () -> Answer? in
                let reply: Answer? = await self.ask(asker, about: trip, pick: pick, photoIDs: photoIDs, images: images, itemByID: itemByID, memories: memories)
                switch reply {
                case .chose(let id)?:
                    self.book?.recordAI(choice: id, for: chapterID)
                case .refused?:
                    self.book?.refusedSetup = asker.setup
                case .later?, .notSent?, nil:
                    break
                }
                self.save(now: true)
                self.asks[chapterID] = nil
                return reply
            }
            asks[chapterID] = task
        }
        return await task.value
    }

    /// Asks the AI to choose from the chapter's short list: its thumbnails
    /// (from this pass, or read again) and the words written on the chapter.
    /// The whole list or nothing: photos that left the chapter are left
    /// out, and one that is still in it but cannot be read here sends
    /// nothing.
    private func ask(
        _ asker: ChapterCoverAI.Asker,
        about trip: TimelineTrip,
        pick: ChapterCoverBook.Pick,
        photoIDs: Set<String>,
        images: [String: CGImage],
        itemByID: [String: MediaItem],
        memories: [CollectionMemory]
    ) async -> Answer? {
        let listed: [String] = pick.shortlist.filter { (id: String) -> Bool in photoIDs.contains(id) && itemByID[id] != nil }
        guard listed.count > 1 else { return .notSent }
        var shown: [CGImage] = []
        for id in listed {
            var image: CGImage? = images[id]
            if image == nil, let item = itemByID[id] { image = await tools.thumbnail(item) }
            guard let image else { return .notSent }
            shown.append(image)
        }
        let pictures: [CGImage] = shown
        let jpegs: [Data] = await Task.detached(priority: .utility) { () -> [Data] in
            pictures.compactMap { (image: CGImage) -> Data? in ChapterCoverLooks.jpeg(image) }
        }.value
        guard jpegs.count == listed.count else { return .notSent }
        let number: [String: Int] = Dictionary(uniqueKeysWithValues: listed.enumerated().map { ($0.element, $0.offset + 1) })
        let written: [(text: String, photoID: String?)] = Self.words(on: trip, memories: memories)
        let words: [CoverPrompt.Memory] = written.map { (entry: (text: String, photoID: String?)) -> CoverPrompt.Memory in
            CoverPrompt.Memory(text: entry.text, photo: entry.photoID.flatMap { number[$0] })
        }
        let prompt = CoverPrompt.make(photoCount: listed.count, memories: words)
        // The pass read the chapter a while ago: nothing of a photo deleted
        // since goes, here or after a wait in line.
        let wordPhotoIDs: [String] = written.compactMap(\.photoID)
        let context: ModelContext? = itemByID[listed[0]]?.modelContext
        let leave: AILeave.Check = { Self.noneDeleted(pictures: listed, words: wordPhotoIDs, context: context) }
        guard leave() else { return .notSent }
        do {
            let text: String = try await AILeave.$current.withValue(leave) {
                try await asker.ask(prompt, jpegs)
            }
            return .chose(prompt.parse(text).map { listed[$0] })
        } catch ChapterCoverAI.Failure.refused {
            MomentsLog.notice(.trips, "cover-ai-refused")
            return .refused
        } catch ChapterCoverAI.Failure.later {
            MomentsLog.notice(.trips, "cover-ai-later")
            return .later
        } catch is CancellationError {
            return .notSent
        } catch {
            MomentsLog.error(.trips, "cover-ai-failed", error: error)
            return .later
        }
    }

    /// Whether every picture's photo is still in the library and no photo
    /// with words in the question is in Recently Deleted.
    private static func noneDeleted(pictures: [String], words: [String], context: ModelContext?) -> Bool {
        guard let context else { return false }
        let ids: [String] = Array(Set(pictures + words))
        guard let rows = try? context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { ids.contains($0.id) })) else { return false }
        let live: Set<String> = Set(rows.filter { $0.deletedAt == nil }.map(\.id))
        let deleted: Set<String> = Set(rows.filter { $0.deletedAt != nil }.map(\.id))
        return live.isSuperset(of: pictures) && deleted.isSubset(of: live)
    }

    /// The photos a chapter's cover may come from, as the ranking reads
    /// them. Their models are read on the main thread, a slice at a time.
    private static func photos(
        of trip: TimelineTrip,
        itemByID: [String: MediaItem],
        mine: Set<String>,
        theirs: Set<String>,
        ownFavorites: Set<String>,
        partnerFavorites: Set<String>,
        stackIndex: PhotoStackIndex
    ) async -> [CoverPhoto] {
        var photos: [CoverPhoto] = []
        for snapshot in trip.orderedItems {
            if MainThreadTurns.mustWait {
                await MainThreadTurns.waitForBudget()
                if Task.isCancelled { return [] }
            }
            guard let item = itemByID[snapshot.id] else { continue }
            let us: Int = (mine.contains(snapshot.id) ? 1 : 0) + (theirs.contains(snapshot.id) ? 1 : 0)
            let stackID: String? = stackIndex.stack(containing: snapshot.id)?.id
            photos.append(CoverPhoto(
                id: snapshot.id,
                width: item.width,
                height: item.height,
                isVideo: snapshot.kindRaw == MediaKind.video.rawValue,
                isScreenshot: item.isScreenshot,
                isFavorite: ownFavorites.contains(snapshot.id),
                partnerFavorite: partnerFavorites.contains(snapshot.id),
                hasMemory: !snapshot.memories.isEmpty,
                ourPeople: us,
                dayKey: snapshot.dayKey,
                stackKey: stackID
            ))
        }
        return photos
    }

    /// The words written on a chapter: on its photos (both people's, excluding
    /// sealed blind-box partner memories), its days and the chapter itself.
    static func words(
        on trip: TimelineTrip,
        memories: [CollectionMemory],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [(text: String, photoID: String?)] {
        var words: [(text: String, photoID: String?)] = []
        for snapshot in trip.orderedItems {
            for memory in snapshot.unmaskedMemories(surface: .chapterRead, enabled: ritualsEnabled) {
                words.append((memory.text, snapshot.id))
            }
        }
        let days: Set<String> = Set(trip.days.compactMap(\.memoryKey))
        for memory in memories {
            switch memory.scope {
            case .trip where memory.scopeKey == trip.id:
                words.append((memory.text, nil))
            case .day where days.contains(memory.scopeKey):
                words.append((memory.text, nil))
            default:
                break
            }
        }
        return words
    }

    /// The photos either person gave a heart, in one fetch.
    static func favoriteIDs(_ context: ModelContext) -> Set<String> {
        let split = splitFavoriteIDs(context)
        return split.mine.union(split.partner)
    }

    /// Favorites split by local person vs partner so both people's hearts
    /// boost cover ranking (and mutual hearts receive an extra bump).
    static func splitFavoriteIDs(_ context: ModelContext) -> (mine: Set<String>, partner: Set<String>) {
        let local: String = MomentsAccount.localID
        let descriptor = FetchDescriptor<Favorite>(predicate: #Predicate<Favorite> { $0.isFavorite })
        let rows: [Favorite] = (try? context.fetch(descriptor)) ?? []
        var mine = Set<String>()
        var partner = Set<String>()
        for row in rows {
            guard let mediaID = row.mediaID else { continue }
            if row.accountID == local {
                mine.insert(mediaID)
            } else {
                partner.insert(mediaID)
            }
        }
        return (mine, partner)
    }
}
