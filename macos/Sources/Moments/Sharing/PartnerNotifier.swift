// high-risk: sharing: notifications for what the other person wrote
import Foundation
import MomentsCore
import SwiftData
import UserNotifications

/// Mac notifications for what the other person wrote (issue #28): a new
/// memory, a comment on this person's memory, a reply to this person's
/// comment. Edits, words from this person's other Mac and the first download
/// of a share never notify (`SyncArrivalNotices`, `CloudSyncEngine`).
/// They are on by default; System Settings › Notifications turns them off,
/// so the app has no switch of its own.
@MainActor
enum PartnerNotifier {
    /// Notifications longer than this are cut with an ellipsis.
    static let bodyLimit = 140
    /// Maximum wait for on-device translation before posting the original text.
    static let translationTimeout: Duration = .seconds(1)
    /// Short coalescing window to merge arrivals from private + shared engines
    /// or consecutive fetch pages into one rate-limited delivery.
    static let burstCoalesceDelay: Duration = .milliseconds(400)

    private static var burstLimiter = SyncArrivalBurstLimiter()
    private static var pendingArrivals: [SyncArrival] = []
    private static var drainTask: Task<Void, Never>?
    #if DEBUG
    typealias DeliverySink = @MainActor (_ identifier: String, _ content: Content, _ isQuietUpdate: Bool) async -> Void
    static var testDeliverySink: DeliverySink?
    static var testNowProvider: (@MainActor () -> Date)?
    #endif

    struct Content: Equatable {
        var title: String
        var body: String
        /// The memory a click should open, when there is one.
        var memoryID: String?
        /// The daily moment a click/tap should open, when there is one.
        var dailyMomentID: String? = nil
        /// True for `.dailySummary` notices that open DailyFeedPage without targeting one card.
        var isDailySummary: Bool = false

        var opensDailyFeed: Bool { isDailySummary || dailyMomentID != nil }
    }

    /// What each notice says. `partner` is the other person's label from
    /// Settings, or "Partner".
    static func content(
        for notice: SyncArrivalNotices.Notice,
        partner: String,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> Content {
        switch notice {
        case .summary(let count):
            return Content(
                title: String(localized: "\(partner) wrote \(count) memories and replies"),
                body: String(localized: "Open Moments to see them."),
                memoryID: nil
            )
        case .dailySummary(let count):
            return Content(
                title: String(localized: "\(count) new daily shares", table: "Recent"),
                body: String(localized: "Open Moments to see them."),
                memoryID: nil,
                dailyMomentID: nil,
                isDailySummary: true
            )
        case .single(let arrival):
            let title: String
            let memoryID: String?
            let dailyMomentID: String?
            let emptyFallbackBody: String
            switch arrival.kind {
            case .memory:
                title = String(localized: "\(partner) wrote a memory")
                memoryID = arrival.memoryID; dailyMomentID = nil; emptyFallbackBody = ""
            case .comment:
                title = String(localized: "\(partner) replied to your memory")
                memoryID = arrival.memoryID; dailyMomentID = nil; emptyFallbackBody = ""
            case .reply:
                title = String(localized: "\(partner) replied to you")
                memoryID = arrival.memoryID; dailyMomentID = nil; emptyFallbackBody = ""
            case .voiceMemory:
                title = String(localized: "\(partner) left a voice memory", table: "Recent")
                memoryID = arrival.memoryID; dailyMomentID = nil
                emptyFallbackBody = String(localized: "Open Moments to see it.", table: "Recent")
            case .dailyMoment:
                let circle = arrival.circleName.flatMap { $0.isEmpty ? nil : $0 }
                if arrival.isCircle {
                    if let sender = arrival.authorName, !sender.isEmpty {
                        title = if let circle {
                            String(localized: "\(sender) (\(circle)) shared a photo", table: "Recent")
                        } else {
                            String(localized: "\(sender) shared a photo", table: "Recent")
                        }
                    } else if let circle {
                        title = String(localized: "New photo in \(circle)", table: "Recent")
                    } else {
                        title = String(localized: "New photo in Daily", table: "Recent")
                    }
                } else {
                    let sender = arrival.authorName ?? partner
                    title = String(localized: "\(sender) shared a photo", table: "Recent")
                }
                memoryID = nil; dailyMomentID = arrival.dailyMomentID
                emptyFallbackBody = String(localized: "Open Moments to see it.", table: "Recent")
            case .dailyReply:
                let circle = arrival.circleName.flatMap { $0.isEmpty ? nil : $0 }
                if arrival.isCircle {
                    if let sender = arrival.authorName, !sender.isEmpty {
                        title = if let circle {
                            String(localized: "\(sender) (\(circle)) replied in Daily", table: "Recent")
                        } else {
                            String(localized: "\(sender) replied in Daily", table: "Recent")
                        }
                    } else if let circle {
                        title = String(localized: "New reply in \(circle)", table: "Recent")
                    } else {
                        title = String(localized: "New reply in Daily", table: "Recent")
                    }
                } else {
                    let sender = arrival.authorName ?? partner
                    title = String(localized: "\(sender) replied in Daily", table: "Recent")
                }
                memoryID = nil; dailyMomentID = arrival.dailyMomentID; emptyFallbackBody = ""
            }
            if arrival.isSealed {
                let body = coupleRitualsEnabled
                    ? String(localized: "Already written — yours and theirs open together", table: "Recent")
                    : ""
                return Content(title: title, body: body, memoryID: memoryID, dailyMomentID: dailyMomentID)
            }
            let body = arrival.text.isEmpty ? emptyFallbackBody : shortened(arrival.text)
            return Content(title: title, body: body, memoryID: memoryID, dailyMomentID: dailyMomentID)
        }
    }

    /// Her new memories come in like ink the first time they are seen. A
    /// batch (the summary) or a sealed blind-box memory does not.
    static func armInk(for notices: [SyncArrivalNotices.Notice]) {
        for notice in notices {
            guard case .single(let arrival) = notice,
                  arrival.kind == .memory,
                  !arrival.isSealed,
                  let memoryID = arrival.memoryID else { continue }
            InkReveal.arm(InkReveal.memoryKey(memoryID))
        }
    }

    static func shortened(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard flat.count > bodyLimit else { return flat }
        return String(flat.prefix(bodyLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Single reusable notification-body translation hook (also reused by S5b
    /// daily/circle notifications): translates only `.partner` text, protects
    /// person names/nicknames, hits L0 cache immediately, waits at most `timeout`
    /// (1 s), and falls back safely to the original text on timeout/off/error.
    static func translatedBody(
        for text: String,
        id: String = "",
        author: TranslationContentAuthor = .partner,
        partnerName: String? = nil,
        glossary: TranslationGlossary? = nil,
        defaults: UserDefaults = .standard,
        timeout: Duration = translationTimeout,
        bridge: TranslationSyncBridge = .shared
    ) async -> String {
        guard author == .partner else { return shortened(text) }
        let resolvedGlossary = bridge.effectiveGlossary(
            defaults: defaults,
            extraNicknames: partnerName.map { [$0] } ?? [],
            override: glossary
        )
        let resolved = await bridge.translateForNotification(
            text: text, id: id, author: author, glossary: resolvedGlossary, timeout: timeout
        )
        return shortened(resolved ?? text)
    }

    /// Resolves notification contents concurrently under a shared `timeout` budget.
    static func prepareContents(
        for notices: [SyncArrivalNotices.Notice],
        partner: String,
        glossary: TranslationGlossary? = nil,
        defaults: UserDefaults = .standard,
        timeout: Duration = translationTimeout,
        bridge: TranslationSyncBridge = .shared
    ) async -> [Content] {
        guard !notices.isEmpty else { return [] }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let coupleRitualsEnabled = CoupleRitualsFlag.isEnabled(in: defaults)
        return await withTaskGroup(of: (Int, Content).self) { group in
            for (index, notice) in notices.enumerated() {
                let base = content(for: notice, partner: partner, coupleRitualsEnabled: coupleRitualsEnabled)
                guard case .single(let arrival) = notice, !arrival.isSealed, !arrival.text.isEmpty else {
                    group.addTask { (index, base) }
                    continue
                }
                let remaining = ContinuousClock.now.duration(to: deadline)
                let itemTimeout: Duration = remaining > .zero ? remaining : .zero
                let senderName: String? = arrival.isCircle ? arrival.authorName : (arrival.authorName ?? partner)
                group.addTask { @MainActor in
                    let body = await translatedBody(
                        for: arrival.text, id: arrival.recordID, author: .partner,
                        partnerName: senderName, glossary: glossary, defaults: defaults,
                        timeout: itemTimeout, bridge: bridge
                    )
                    return (index, Content(title: base.title, body: body, memoryID: base.memoryID, dailyMomentID: base.dailyMomentID))
                }
            }
            var resolved = Array<Content?>(repeating: nil, count: notices.count)
            for await (index, item) in group { resolved[index] = item }
            return resolved.compactMap { $0 }
        }
    }

    /// Deterministic request identifier so repeated deliveries collapse cleanly
    /// in Notification Center instead of stacking duplicate banners.
    static func requestIdentifier(for notice: SyncArrivalNotices.Notice) -> String {
        switch notice {
        case .single(let arrival):
            "moments.arrival.\(arrival.kind.rawValue).\(arrival.recordID)"
        case .summary:
            "moments.summary.partner"
        case .dailySummary:
            "moments.summary.daily"
        }
    }

    /// Routing payload and thread grouping for a prepared notification.
    static func notificationPayload(for content: Content) -> (userInfo: [AnyHashable: Any], threadIdentifier: String) {
        if content.opensDailyFeed {
            if let dailyMomentID = content.dailyMomentID {
                return ([PageLink.notificationDailyMomentKey: dailyMomentID], "moments.daily")
            }
            return ([PageLink.notificationDailyFeedKey: true], "moments.daily")
        }
        var info: [AnyHashable: Any] = [:]
        if let memoryID = content.memoryID {
            info[PageLink.notificationMemoryKey] = memoryID
        }
        return (info, "moments.partner")
    }

    /// Takes the transcript out of a voice arrival while the other person's
    /// memory on the same photo still waits to open together. Call it once
    /// the fetch is saved: the voice and that memory can come in one fetch,
    /// in either order. A voice that cannot be looked up keeps its words back.
    static func sealingVoices(
        _ arrivals: [SyncArrival],
        in container: ModelContainer,
        coupleRitualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [SyncArrival] {
        guard coupleRitualsEnabled, arrivals.contains(where: { $0.kind == .voiceMemory }) else { return arrivals }
        let context = ModelContext(container)
        return arrivals.map { arrival in
            guard arrival.kind == .voiceMemory else { return arrival }
            let voiceID = arrival.recordID
            guard let voice = try? SyncModelCoding.find(VoiceMemory.self, #Predicate { $0.id == voiceID }, in: context) else {
                return arrival.sealed
            }
            let mediaID = voice.mediaID
            guard let item = try? SyncModelCoding.find(MediaItem.self, #Predicate { $0.id == mediaID }, in: context) else {
                return arrival.sealed
            }
            let waits = item.memories.contains { memory in
                BlindBoxVisibility.shouldMask(memory, among: item.memories, surface: .detail, enabled: true)
            }
            return waits ? arrival.sealed : arrival
        }
    }

    /// Posts the arrivals of one fetch, coalescing rapid bursts across engines
    /// without starving the timer and serializing deliveries so concurrent waves
    /// never race on `UNUserNotificationCenter.add`.
    static func post(
        _ arrivals: [SyncArrival],
        defaults: UserDefaults = .standard,
        timeout: Duration = translationTimeout,
        bridge: TranslationSyncBridge = .shared,
        coalesceDelay: Duration = burstCoalesceDelay
    ) {
        guard !arrivals.isEmpty else { return }
        pendingArrivals.append(contentsOf: arrivals)
        guard drainTask == nil else { return }
        drainTask = Task { @MainActor in
            defer { drainTask = nil }
            while !pendingArrivals.isEmpty {
                if coalesceDelay > .zero {
                    try? await Task.sleep(for: coalesceDelay)
                }
                let batch = pendingArrivals
                pendingArrivals.removeAll(keepingCapacity: true)
                guard !batch.isEmpty else { break }
                await deliver(batch, defaults: defaults, timeout: timeout, bridge: bridge)
            }
        }
    }

    #if DEBUG
    static func testWaitForDrain() async {
        while let task = drainTask {
            await task.value
        }
    }

    static func testResetBurstState() {
        drainTask?.cancel()
        drainTask = nil
        pendingArrivals.removeAll(keepingCapacity: false)
        burstLimiter.reset()
        testDeliverySink = nil
        testNowProvider = nil
    }
    #endif

    private static func deliver(
        _ arrivals: [SyncArrival],
        defaults: UserDefaults,
        timeout: Duration,
        bridge: TranslationSyncBridge
    ) async {
        #if DEBUG
        let now = testNowProvider?() ?? Date()
        #else
        let now = Date()
        #endif
        let emitted = burstLimiter.consumeDetailed(arrivals, now: now)
        guard !emitted.isEmpty else { return }
        let notices = emitted.map(\.notice)
        armInk(for: notices)
        let partner = AuthorNames.label(isOwn: false, defaults: defaults)
        let hasSingle = notices.contains { if case .single = $0 { return true }; return false }
        if !hasSingle { bridge.enqueuePrewarm(arrivals: arrivals, defaults: defaults) }
        #if DEBUG
        if let sink = testDeliverySink {
            let contents = await prepareContents(
                for: notices, partner: partner, defaults: defaults, timeout: timeout, bridge: bridge
            )
            if hasSingle { bridge.enqueuePrewarm(arrivals: arrivals, defaults: defaults) }
            for (item, content) in zip(emitted, contents) {
                await sink(requestIdentifier(for: item.notice), content, item.isQuietUpdate)
            }
            return
        }
        #endif
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else {
            if hasSingle { bridge.enqueuePrewarm(arrivals: arrivals, defaults: defaults) }
            return
        }
        let contents = await prepareContents(
            for: notices, partner: partner, defaults: defaults, timeout: timeout, bridge: bridge
        )
        if hasSingle { bridge.enqueuePrewarm(arrivals: arrivals, defaults: defaults) }
        for (item, content) in zip(emitted, contents) {
            let note = UNMutableNotificationContent()
            note.title = content.title
            note.body = content.body
            note.sound = item.isQuietUpdate ? nil : .default
            let payload = notificationPayload(for: content)
            note.userInfo = payload.userInfo
            note.threadIdentifier = payload.threadIdentifier
            NotificationCategories.apply(to: note, for: item.notice)
            try? await center.add(UNNotificationRequest(
                identifier: requestIdentifier(for: item.notice), content: note, trigger: nil
            ))
        }
    }
}
