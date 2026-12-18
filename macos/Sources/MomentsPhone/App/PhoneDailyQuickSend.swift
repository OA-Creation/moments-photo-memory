import CoreGraphics
import Foundation
import MomentsCore
import Observation
import SwiftData

/// Plain-value circle summary for iPhone pages (`phone-data` rule).
struct PhoneDailyCircleInfo: Identifiable, Equatable, Hashable, Sendable {
    struct Member: Identifiable, Equatable, Hashable, Sendable {
        let accountID: String; let displayName: String; let isSelf: Bool
        var id: String { accountID }

        init(accountID: String, displayName: String, isSelf: Bool = false) {
            self.accountID = accountID; self.displayName = displayName; self.isSelf = isSelf
        }
    }
    let id: String; let name: String; let kind: DailyCircle.Kind; let iconGlyph: String
    let isOwnedByMe: Bool; let members: [Member]; let lastSentAt: Date?
    var memberCount: Int { max(1, members.count) }

    var asOption: DailyRecipientOption {
        let initials = members.prefix(2).compactMap { $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) }
        let fallback = name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { [String($0)] } ?? []
        return DailyRecipientOption(
            recipient: .circle(id: id), name: name, kind: kind == .direct ? .direct : .group,
            memberCount: memberCount, avatarInitials: initials.isEmpty ? fallback : initials,
            lastSentAt: lastSentAt, isOwnedByMe: isOwnedByMe
        )
    }
}

/// Bridges iPhone quick-send UI to `DailySendQueue`, `SharingController` circle
/// lifecycle, `OnDemandFaceMatcher` + `PersonBindingStore`, and `DailyShareCardRenderer`,
/// gated behind `DailyCirclesFlag`.
@MainActor @Observable
final class PhoneDailyQuickSend {
    private(set) var circles: [PhoneDailyCircleInfo] = []; private(set) var lastSendMemory: DailyRecipientPolicy.Memory?
    private(set) var isColdLaunchSession = true; private(set) var activeUndoBanner: UndoSendBannerState?
    private(set) var lastRestoredDraft: DailySendDraft?; private(set) var pendingInvitation: CircleInvitation?

    var isDailyCirclesEnabled: Bool { dailyCirclesEnabledProvider() }

    @ObservationIgnored private let container: ModelContainer; @ObservationIgnored private let sharing: SharingController?
    @ObservationIgnored private let previews: SharedPreviewFiles?; @ObservationIgnored private let dailyCirclesEnabledProvider: @MainActor () -> Bool
    @ObservationIgnored private let onMomentsChanged: (@MainActor () -> Void)?; @ObservationIgnored private let sendQueue: DailySendQueue
    @ObservationIgnored private let faceMatcher: OnDemandFaceMatcher; @ObservationIgnored private var activeBannerMeta: (draftID: String, names: [String], initials: [String])?
    @ObservationIgnored private var bannerMirrorTask: Task<Void, Never>?
    @ObservationIgnored private let shareCardRenderer: @Sendable (Data, DailyShareCardContent, Bool) -> Data?
    @ObservationIgnored private let currentAccountMarkProvider: @MainActor () -> String?

    init(
        container: ModelContainer, sharing: SharingController? = nil, previews: SharedPreviewFiles? = nil,
        pendingStoreURL: URL? = nil,
        currentAccountMark: @escaping @MainActor () -> String? = { nil },
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        sendQueue: DailySendQueue? = nil, faceMatcher: OnDemandFaceMatcher? = nil,
        shareCardRenderer: @escaping @Sendable (Data, DailyShareCardContent, Bool) -> Data? = { data, content, enabled in
            DailyShareCardRenderer.render(imageData: data, content: content, dailyCirclesEnabled: enabled)?.jpegData
        },
        onMomentsChanged: (@MainActor () -> Void)? = nil
    ) {
        self.container = container; self.sharing = sharing; self.previews = previews
        self.currentAccountMarkProvider = currentAccountMark
        self.dailyCirclesEnabledProvider = dailyCirclesEnabled; self.onMomentsChanged = onMomentsChanged
        self.shareCardRenderer = shareCardRenderer
        self.sendQueue = sendQueue ?? DailySendQueue(
            dispatcher: Self.makeDispatcher(container: container, sharing: sharing, previews: previews),
            pendingStoreURL: pendingStoreURL ?? sharing?.dailySendPendingStoreURL,
            isAlreadyCommitted: { LiveDailySendDispatcher.isAlreadyCommitted($0, in: ModelContext(container)) },
            isDailyCirclesEnabled: dailyCirclesEnabled,
            onCommitted: { _, _ in onMomentsChanged?() }
        )
        self.faceMatcher = faceMatcher ?? OnDemandFaceMatcher(prototypeCache: BoundPersonPrototypeCache())
    }

    var unsentDrafts: [DailySendItem] { sendQueue.unsentItems }

    /// Clears all in-memory quick-send state, active countdowns, and pending face
    /// matching when switching or locking on a foreign iCloud account.
    func clearForAccountSwitch() {
        bannerMirrorTask?.cancel(); bannerMirrorTask = nil
        sendQueue.clearForAccountSwitch()
        cancelFaceMatch()
        circles = []
        lastSendMemory = nil
        isColdLaunchSession = true
        activeUndoBanner = nil
        activeBannerMeta = nil
        lastRestoredDraft = nil
        pendingInvitation = nil
    }

    func refreshCircles() {
        guard isDailyCirclesEnabled else { if !circles.isEmpty { circles = [] }; return }
        let fetched = (try? ModelContext(container).fetch(FetchDescriptor<DailyCircle>())) ?? []
        let currentMark = currentAccountMarkProvider()
        circles = fetched.compactMap { c -> PhoneDailyCircleInfo? in
            guard c.id != SyncModelCoding.coupleCircleID else { return nil }
            let map = CircleMemberMap.decodeMemberNames(c.memberNamesJSON)
            let members = map.keys.sorted().map { key in
                let isSelf = key == SyncAccountMap.localAlias
                    || key == c.ownerAccountID
                    || (currentMark != nil && PhoneAccount.mark(of: key) == currentMark)
                return PhoneDailyCircleInfo.Member(accountID: key, displayName: map[key] ?? "", isSelf: isSelf)
            }
            return PhoneDailyCircleInfo(id: c.id, name: c.name, kind: c.kind, iconGlyph: c.iconGlyph, isOwnedByMe: !c.isSharedDatabase, members: members, lastSentAt: c.lastSentAt)
        }.sorted { ($0.lastSentAt ?? .distantPast) != ($1.lastSentAt ?? .distantPast) ? ($1.lastSentAt ?? .distantPast) < ($0.lastSentAt ?? .distantPast) : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func makeQuickSendState(hasPartnerShare: Bool, coupleName: String = String(localized: "Us", table: "Recent"), myInitial: String = "", partnerInitial: String = "", now: Date = .now) -> DailyQuickSendState {
        let couple = DailyRecipientOption(recipient: .couple, name: coupleName, kind: .couple, memberCount: 2, avatarInitials: [myInitial, partnerInitial].filter { !$0.isEmpty })
        return DailyQuickSendState(hasPartnerShare: hasPartnerShare, circles: circles.map(\.asOption), coupleOption: couple, isColdLaunch: isColdLaunchSession, lastSend: lastSendMemory, now: now)
    }

    @discardableResult
    func enqueueSend(draft: DailySendDraft, imageSource: DailySendImageSource, recipientNames: [String], avatarInitials: [String] = []) -> Result<DailySendItem, DailySendError> {
        let result = sendQueue.enqueue(draft, imageSource: imageSource, dailyCirclesEnabled: isDailyCirclesEnabled)
        if case .success(let item) = result {
            isColdLaunchSession = false; lastRestoredDraft = nil
            lastSendMemory = DailyRecipientPolicy.Memory(recipients: item.draft.recipients, sentAt: item.draft.queuedAt)
            activeBannerMeta = (item.id, recipientNames, avatarInitials)
            syncUndoBanner(); startBannerMirrorLoop()
        }
        return result
    }

    @discardableResult
    func undoActiveSend() -> DailySendDraft? {
        guard let draftID = activeBannerMeta?.draftID ?? sendQueue.activeCountdownItem?.id else { return nil }
        if let restored = sendQueue.undo(draftID: draftID) {
            lastRestoredDraft = restored; dismissUndoBanner(); return restored
        }
        if sendQueue.lastUndoRejectionDraftID == draftID, let meta = activeBannerMeta {
            bannerMirrorTask?.cancel(); bannerMirrorTask = nil
            activeUndoBanner = UndoSendBannerState(draftID: meta.draftID, recipientNames: meta.names, avatarInitials: meta.initials, remainingSeconds: 0, progress: 0, undoRejected: true)
        }
        return nil
    }

    func dismissUndoBanner() { activeUndoBanner = nil; activeBannerMeta = nil; bannerMirrorTask?.cancel(); bannerMirrorTask = nil }

    func createCircle(name: String, ownerDisplayName: String = "") async throws -> PhoneDailyCircleInfo {
        guard isDailyCirclesEnabled else { throw CircleSharingError.featureDisabled }
        guard case .valid(let trimmed) = DailyCircleNameValidator.validate(name) else { throw CircleSharingError.invalidCircleID }
        let createdID: String
        if let sharing {
            createdID = try await sharing.createCircle(name: trimmed, kind: .group, ownerDisplayName: ownerDisplayName, dailyCirclesEnabled: true).circleID
        } else {
            createdID = UUID().uuidString
            let context = ModelContext(container), now = Date.now, owner = ownerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let members = owner.isEmpty ? "{}" : CircleMemberMap.encodeMemberNames([SyncAccountMap.localAlias: owner])
            context.insert(DailyCircle(id: createdID, zoneName: SyncStateStore.circleZoneName(for: createdID), zoneOwnerName: "", isSharedDatabase: false, name: trimmed, kind: .group, ownerAccountID: SyncAccountMap.localAlias, memberNamesJSON: members, createdAt: now, updatedAt: now))
            try context.save()
        }
        refreshCircles()
        guard let info = circles.first(where: { $0.id == createdID }) else { throw CircleSharingError.circleNotFound }
        return info
    }

    func prepareInvitation(forCircleID circleID: String) async throws -> CircleInvitation? {
        guard isDailyCirclesEnabled, let sharing else { return nil }
        let invitation = try await sharing.prepareCircleInvitation(forCircleID: circleID, dailyCirclesEnabled: true)
        pendingInvitation = invitation; return invitation
    }

    func removeMember(accountID: String, fromCircleID circleID: String) async throws {
        guard isDailyCirclesEnabled else { throw CircleSharingError.featureDisabled }
        if let sharing {
            try await sharing.removeCircleMember(accountID: accountID, fromCircleID: circleID, dailyCirclesEnabled: true)
        } else {
            let context = ModelContext(container)
            guard let circle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context) else { throw CircleSharingError.circleNotFound }
            var names = CircleMemberMap.decodeMemberNames(circle.memberNamesJSON); names.removeValue(forKey: accountID)
            circle.memberNamesJSON = CircleMemberMap.encodeMemberNames(names); try context.save()
        }
        refreshCircles()
    }

    func leaveCircle(id circleID: String) async throws { try await removeCircle(id: circleID, dissolve: false) }
    func dissolveCircle(id circleID: String) async throws { try await removeCircle(id: circleID, dissolve: true) }

    private func removeCircle(id circleID: String, dissolve: Bool) async throws {
        guard isDailyCirclesEnabled else { throw CircleSharingError.featureDisabled }
        if let sharing {
            if dissolve { try await sharing.dissolveCircle(circleID: circleID, dailyCirclesEnabled: true) }
            else { try await sharing.leaveCircle(circleID: circleID, dailyCirclesEnabled: true) }
        } else {
            try CircleSharingManager.purgeLocalCircleData(circleID: circleID, in: container)
        }
        refreshCircles(); onMomentsChanged?()
    }

    func matchBoundPeople(knownPersonIDs: Set<String>, loadImage: @escaping @Sendable () async -> CGImage?, isManualSelectionActive: @escaping @Sendable () -> Bool) async -> OnDemandFaceMatchOutcome {
        let enabled = isDailyCirclesEnabled
        guard enabled else { return OnDemandFaceMatchOutcome(source: .skippedFeatureDisabled, resolution: nil) }
        return await faceMatcher.matchPhoto(knownPersonIDs: knownPersonIDs, loadImage: loadImage, bindings: PersonBindingStore.activeBindings(dailyCirclesEnabled: enabled), relations: PeopleRelationStore.relations(), dailyCirclesEnabled: enabled, isManualSelectionActive: isManualSelectionActive)
    }

    func cancelFaceMatch() { Task { await faceMatcher.cancelCurrent() } }
    func renderExternalShareCard(imageData: Data, content: DailyShareCardContent) async -> Data? {
        let enabled = isDailyCirclesEnabled
        guard enabled else { return nil }
        let renderer = shareCardRenderer
        return await Task.detached(priority: .userInitiated) {
            renderer(imageData, content, enabled)
        }.value
    }
    func waitForInFlightSends() async { await sendQueue.waitForInFlightCommits() }

    private func startBannerMirrorLoop() {
        bannerMirrorTask?.cancel()
        bannerMirrorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.syncUndoBanner()
                if self.sendQueue.activeCountdownItem == nil { return }
            }
        }
    }

    private func syncUndoBanner() {
        guard let active = sendQueue.activeCountdownItem, let meta = activeBannerMeta, active.id == meta.draftID else {
            if activeUndoBanner?.undoRejected != true { activeUndoBanner = nil }; return
        }
        activeUndoBanner = UndoSendBannerState(draftID: active.id, recipientNames: meta.names, avatarInitials: meta.initials, remainingSeconds: sendQueue.remainingUndoSeconds, progress: sendQueue.remainingUndoProgress)
    }

    private static func makeDispatcher(container: ModelContainer, sharing: SharingController?, previews: SharedPreviewFiles?) -> any DailySendDispatcher {
        guard let sharing, let previews else { return LocalSyntheticDailySendDispatcher(modelContainer: container, previews: previews) }
        return LiveDailySendDispatcher(modelContainer: container, previews: previews, hasSlot: { await sharing.hasDailySyncSlot(for: $0) }, enqueueInSlot: { try await sharing.enqueueDailyMoment(id: $0, target: $1, scheduleSync: false) }, discardInSlot: { _ = await sharing.discardPendingDailyMoment(id: $0, target: $1) }, scheduleSync: { await MainActor.run { _ = sharing.scheduleSync(after: 0, readZone: false) } })
    }
}

private struct LocalSyntheticDailySendDispatcher: DailySendDispatcher {
    let modelContainer: ModelContainer; let previews: SharedPreviewFiles?

    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        var result: [DailyRecipient: String] = [:]; let context = ModelContext(modelContainer), now = Date.now
        for target in targets where target != .onlyMe {
            guard let circleID = LiveDailySendDispatcher.circleID(for: target) else { continue }
            let momentID = LiveDailySendDispatcher.momentID(for: draft.id, target: target, fanOutCount: targets.count)
            if let previews { _ = try? previews.write(renderedPreview.data, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: momentID)) }
            context.insert(DailyMoment(id: momentID, circleID: circleID, authorAccountID: draft.authorAccountID, authorDisplayName: draft.authorDisplayName, captureDate: draft.captureDate, createdAt: draft.queuedAt, updatedAt: now, mediaKind: draft.mediaKind, originalContentHash: draft.originalContentHash, photosLocalIdentifier: draft.photosLocalIdentifier, placeName: draft.placeName, remarkText: draft.remarkText))
            result[target] = momentID
        }
        try context.save(); return result
    }
}
