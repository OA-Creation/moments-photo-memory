import Foundation

/// Pure, Foundation-only builder turning photo and memory inputs into a
/// sanitized ``WidgetSnapshot`` via ``OnThisDayPicker`` and ``BlindBoxRules``.
public enum WidgetSnapshotBuilder {
    public struct MemoryInput: Equatable, Hashable, Sendable {
        public let id, text: String; public let isOwn, isSealedUntilBothWritten: Bool
        public let createdAt, updatedAt: Date
        public init(id: String, text: String, isOwn: Bool, createdAt: Date, updatedAt: Date? = nil, isSealedUntilBothWritten: Bool = false) {
            self.id = id; self.text = text; self.isOwn = isOwn
            self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt; self.isSealedUntilBothWritten = isSealedUntilBothWritten
        }
    }

    public struct PhotoInput: Equatable, Hashable, Sendable {
        public let photoID: String; public let tripID, chapterName, placeName, coarseCity, localDayKey: String?
        public let captureDate: Date?; public let isFavorite, isScreenshot: Bool; public let memories: [MemoryInput]
        public init(photoID: String, tripID: String? = nil, chapterName: String? = nil, placeName: String? = nil,
                    coarseCity: String? = nil, captureDate: Date? = nil, localDayKey: String? = nil,
                    isFavorite: Bool = false, isScreenshot: Bool = false, memories: [MemoryInput] = []) {
            self.photoID = photoID; self.tripID = tripID; self.chapterName = chapterName; self.placeName = placeName
            self.coarseCity = coarseCity; self.captureDate = captureDate; self.localDayKey = localDayKey
            self.isFavorite = isFavorite; self.isScreenshot = isScreenshot; self.memories = memories
        }
    }

    /// Deterministic flat filename (`thumb-<16hex>.jpg`) safe for any photo ID (including `/` in PhotoKit IDs).
    public static func thumbnailFilename(forPhotoID photoID: String) -> String? {
        let trimmed = photoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in trimmed.utf8 { hash ^= UInt64(byte); hash &*= 1_099_511_628_211 }
        return String(format: "thumb-%016llx.jpg", hash)
    }

    public static func resolvedDisplayName(_ raw: String?, fallback: String, ultimate: String) -> String {
        WidgetSnapshot.sanitizeText(raw, limit: WidgetSnapshot.maxNameLength)
            ?? WidgetSnapshot.sanitizeText(fallback, limit: WidgetSnapshot.maxNameLength) ?? ultimate
    }

    /// True when the partner's memory on `photo` is blind-box sealed and the viewer has no saved own memory yet.
    public static func isPartnerMemoryBlindBoxMasked(for photo: PhotoInput) -> Bool {
        BlindBoxRules.evaluate(BlindBoxInput(
            ownText: latestMemory(in: photo.memories, isOwn: true)?.text,
            partnerText: latestMemory(in: photo.memories, isOwn: false)?.text,
            ownSealed: photo.memories.contains { $0.isOwn && $0.isSealedUntilBothWritten },
            partnerSealed: photo.memories.contains { !$0.isOwn && $0.isSealedUntilBothWritten }
        )) == .maskedWaitingForMe
    }

    public static func build(
        photos: [PhotoInput], myDisplayName: String? = nil, partnerDisplayName: String? = nil,
        defaultMyName: String = "Me", defaultPartnerName: String = "Partner",
        now: Date, calendar: Calendar = .autoupdatingCurrent, privacyPolicy: WidgetPrivacyPolicy = .default,
        thumbnailFilenameForPhotoID: (String) -> String? = { thumbnailFilename(forPhotoID: $0) }
    ) -> WidgetSnapshot {
        let dayKey = TodayCardPolicy.dayKey(for: now, calendar: calendar)
        let partnerName = resolvedDisplayName(partnerDisplayName, fallback: defaultPartnerName, ultimate: "Partner")
        let myName = resolvedDisplayName(myDisplayName, fallback: defaultMyName, ultimate: "Me")
        let partnerInit = WidgetSnapshot.singleInitial(partnerName), myInit = WidgetSnapshot.singleInitial(myName)

        var photoByID: [String: PhotoInput] = [:]; var candidates: [OnThisDayPicker.Candidate] = []
        var latestPartner: (photo: PhotoInput, memory: MemoryInput, isMasked: Bool)?
        for photo in photos where !photo.photoID.isEmpty {
            if photoByID[photo.photoID] == nil { photoByID[photo.photoID] = photo }
            let masked = isPartnerMemoryBlindBoxMasked(for: photo)
            var lines: [OnThisDayPicker.MemoryLine] = []
            if let pm = latestMemory(in: photo.memories, isOwn: false), !masked { lines.append(.init(text: pm.text, isOwn: false)) }
            if let om = latestMemory(in: photo.memories, isOwn: true) { lines.append(.init(text: om.text, isOwn: true)) }
            candidates.append(.init(
                photoID: photo.photoID, chapterID: photo.tripID, chapterName: photo.chapterName, placeName: photo.placeName,
                captureDate: photo.captureDate, localDayKey: photo.localDayKey,
                memoryLines: lines, isFavorite: photo.isFavorite, isScreenshot: photo.isScreenshot
            ))
            if let pm = latestMemory(in: photo.memories, isOwn: false),
               latestPartner == nil || isNewer(pm, than: latestPartner!.memory) {
                latestPartner = (photo, pm, masked)
            }
        }

        let onThisDay = OnThisDayPicker.highlights(from: candidates, now: now, calendar: calendar)
            .prefix(WidgetSnapshot.maxOnThisDayCount).map { h -> WidgetOnThisDayItem in
                let p = photoByID[h.photoID]
                let dateDisplay = p?.localDayKey ?? p?.captureDate.map { TodayCardPolicy.dayKey(for: $0, calendar: calendar) } ?? String(h.year)
                return WidgetOnThisDayItem(
                    id: h.id, photoID: h.photoID, tripID: h.chapterID, year: h.year, yearsAgo: h.yearsAgo,
                    placeTitle: h.title, coarseCity: p?.coarseCity, dateDisplay: dateDisplay,
                    thumbnailFilename: thumbnailFilenameForPhotoID(h.photoID),
                    ownMemory: h.memoryLines.first(where: \.isOwn).map { .init(authorInitial: myInit, snippet: $0.text, isOwn: true) },
                    partnerMemory: h.memoryLines.first(where: { !$0.isOwn }).map { .init(authorInitial: partnerInit, snippet: $0.text, isOwn: false) },
                    isFavorite: h.isFavorite, deepLinkPath: PageLink.photo(h.photoID).path
                )
            }

        let partnerItem = latestPartner.map { best -> WidgetPartnerMomentItem in
            let place = [best.photo.chapterName, best.photo.placeName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            let rawID = best.memory.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let memID: String? = rawID.isEmpty ? nil : rawID
            return WidgetPartnerMomentItem(
                id: memID ?? best.photo.photoID, photoID: best.photo.photoID, memoryID: memID, tripID: best.photo.tripID,
                authorInitial: partnerInit, partnerDisplayName: partnerName,
                memorySnippet: best.isMasked ? nil : best.memory.text, placeTitle: place,
                writtenAt: best.memory.updatedAt, thumbnailFilename: thumbnailFilenameForPhotoID(best.photo.photoID),
                isBlindBoxMasked: best.isMasked,
                deepLinkPath: memID.map { PageLink.memory($0).path } ?? PageLink.photo(best.photo.photoID).path
            )
        }

        return WidgetSnapshot(generatedAt: now, calendarDayKey: dayKey, privacyPolicy: privacyPolicy,
                              onThisDay: onThisDay, latestFromPartner: partnerItem).sanitized()
    }

    private static func latestMemory(in memories: [MemoryInput], isOwn: Bool) -> MemoryInput? {
        var best: MemoryInput?
        for m in memories where m.isOwn == isOwn && !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if best == nil || isNewer(m, than: best!) { best = m }
        }
        return best
    }

    private static func isNewer(_ lhs: MemoryInput, than rhs: MemoryInput) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return rhs.updatedAt < lhs.updatedAt }
        if lhs.createdAt != rhs.createdAt { return rhs.createdAt < lhs.createdAt }
        return lhs.id < rhs.id
    }
}

/// Coalesced leading-and-trailing debouncer: runs at most once per `minimumInterval` (~30 s)
/// while guaranteeing the latest update in a burst is never dropped.
public actor WidgetRefreshDebouncer {
    public static let defaultMinimumInterval: TimeInterval = 30
    private let minimumInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let action: @Sendable () async -> Void
    private var lastRunAt: Date?; private var hasPending = false, isCancelled = false
    private var activeToken: UInt64 = 0, pendingToken: UInt64 = 0
    private var activeTask: Task<Void, Never>?, pendingTask: Task<Void, Never>?

    public init(
        minimumInterval: TimeInterval = defaultMinimumInterval,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { if $0 > 0 { try await Task.sleep(for: .seconds($0)) } },
        action: @escaping @Sendable () async -> Void
    ) {
        self.minimumInterval = max(0, minimumInterval); self.now = now; self.sleep = sleep; self.action = action
    }

    public func request() {
        guard !isCancelled else { return }
        if activeTask != nil { hasPending = true; return }
        let current = now()
        let remaining = remainingInterval(at: current)
        if remaining > 0 {
            hasPending = true; schedulePending(after: remaining); return
        }
        cancelPending(); hasPending = false; startRun(at: current)
    }

    public func cancel() {
        isCancelled = true; hasPending = false
        cancelPending()
        activeToken &+= 1; activeTask?.cancel(); activeTask = nil
    }

    public func waitUntilIdle() async {
        while true {
            if let t = activeTask { await t.value; continue }
            if let t = pendingTask { await t.value; continue }
            break
        }
    }

    private func remainingInterval(at current: Date) -> TimeInterval {
        guard let lastRunAt else { return 0 }
        let elapsed = current.timeIntervalSince(lastRunAt)
        guard elapsed >= 0 else { return 0 }
        return max(0, minimumInterval - elapsed)
    }

    private func startRun(at timestamp: Date) {
        lastRunAt = timestamp; activeToken &+= 1; let token = activeToken; let work = action
        activeTask = Task { [weak self] in await work(); await self?.finishRun(token: token) }
    }

    private func finishRun(token: UInt64) {
        guard token == activeToken else { return }
        activeTask = nil
        guard !isCancelled, hasPending else { return }
        let current = now()
        let delay = remainingInterval(at: current)
        if delay <= 0 { hasPending = false; startRun(at: current) } else { schedulePending(after: delay) }
    }

    private func cancelPending() {
        pendingToken &+= 1; pendingTask?.cancel(); pendingTask = nil
    }

    private func schedulePending(after delay: TimeInterval) {
        guard pendingTask == nil, !isCancelled else { return }
        pendingToken &+= 1; let token = pendingToken; let sleeper = sleep
        pendingTask = Task { [weak self] in
            let completed = (try? await sleeper(delay)) != nil
            await self?.firePending(token: token, completed: completed)
        }
    }

    private func firePending(token: UInt64, completed: Bool) {
        guard token == pendingToken else { return }
        pendingTask = nil
        guard completed, !isCancelled, hasPending, activeTask == nil else { return }
        hasPending = false; startRun(at: now())
    }
}
