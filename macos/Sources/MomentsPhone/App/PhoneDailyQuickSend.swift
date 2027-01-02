import CoreGraphics
import Foundation
import MomentsCore
import Observation
import os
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
    private struct SendDedupeKey: Hashable {
        let photoKey: String; let recipients: [DailyRecipient]; let remarkText: String
    }

    private(set) var circles: [PhoneDailyCircleInfo] = []; private(set) var lastSendMemory: DailyRecipientPolicy.Memory?
    private(set) var isColdLaunchSession = true; private(set) var activeUndoBanner: UndoSendBannerState?
    private(set) var lastRestoredDraft: DailySendDraft?; private(set) var pendingInvitation: CircleInvitation?

    var isDailyCirclesEnabled: Bool { dailyCirclesEnabledProvider() }
    var unsentDrafts: [DailySendItem] { sendQueue.unsentItems }
    /// Sends that did not go out and that the person has not closed, oldest first.
    var failedSends: [DailySendItem] { sendQueue.failedItems }

    @ObservationIgnored private let container: ModelContainer; @ObservationIgnored private let sharing: SharingController?
    @ObservationIgnored private let previews: SharedPreviewFiles?; @ObservationIgnored private let dailyCirclesEnabledProvider: @MainActor () -> Bool
    @ObservationIgnored private let onMomentsChanged: (@MainActor () -> Void)?; @ObservationIgnored private var sendQueue: DailySendQueue!
    @ObservationIgnored private let faceMatcher: OnDemandFaceMatcher; @ObservationIgnored private var activeBannerMeta: (draftID: String, names: [String], initials: [String], isCoupleOnly: Bool)?
    @ObservationIgnored private var bannerMirrorTask: Task<Void, Never>?
    @ObservationIgnored private var rejectedBannerDismissTask: Task<Void, Never>?
    @ObservationIgnored private let rejectedBannerDismissDelay: Duration
    @ObservationIgnored private let shareCardRenderer: @Sendable (Data, DailyShareCardContent, Bool) -> Data?
    @ObservationIgnored private let currentAccountMarkProvider: @MainActor () -> String?
    @ObservationIgnored private var sendKeysByDraftID: [String: SendDedupeKey] = [:]
    @ObservationIgnored private var committedDraftIDs: Set<String> = []
    @ObservationIgnored private var memorySnapshotByDraftID: [String: (memory: DailyRecipientPolicy.Memory?, cold: Bool)] = [:]

    init(
        container: ModelContainer, sharing: SharingController? = nil, previews: SharedPreviewFiles? = nil,
        pendingStoreURL: URL? = nil,
        currentAccountMark: @escaping @MainActor () -> String? = { nil },
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        sendQueue: DailySendQueue? = nil, faceMatcher: OnDemandFaceMatcher? = nil,
        rejectedBannerDismissDelay: Duration = .seconds(2.5),
        shareCardRenderer: @escaping @Sendable (Data, DailyShareCardContent, Bool) -> Data? = { data, content, enabled in
            DailyShareCardRenderer.render(imageData: data, content: content, dailyCirclesEnabled: enabled)?.jpegData
        },
        onMomentsChanged: (@MainActor () -> Void)? = nil
    ) {
        self.container = container; self.sharing = sharing; self.previews = previews
        self.currentAccountMarkProvider = currentAccountMark
        self.dailyCirclesEnabledProvider = dailyCirclesEnabled; self.onMomentsChanged = onMomentsChanged
        self.rejectedBannerDismissDelay = rejectedBannerDismissDelay
        self.shareCardRenderer = shareCardRenderer
        self.faceMatcher = faceMatcher ?? OnDemandFaceMatcher(prototypeCache: BoundPersonPrototypeCache())
        if let sendQueue {
            self.sendQueue = sendQueue
        } else {
            self.sendQueue = DailySendQueue(
                dispatcher: Self.makeDispatcher(container: container, sharing: sharing, previews: previews),
                pendingStoreURL: pendingStoreURL ?? sharing?.dailySendPendingStoreURL,
                isAlreadyCommitted: { LiveDailySendDispatcher.isAlreadyCommitted($0, in: ModelContext(container)) },
                isDailyCirclesEnabled: dailyCirclesEnabled,
                onCommitted: { [weak self] draft, _ in
                    self?.handleDraftCommitted(draft)
                    onMomentsChanged?()
                }
            )
        }
    }

    func clearForAccountSwitch() {
        bannerMirrorTask?.cancel(); bannerMirrorTask = nil
        rejectedBannerDismissTask?.cancel(); rejectedBannerDismissTask = nil
        sendQueue.clearForAccountSwitch()
        cancelFaceMatch()
        circles = []; lastSendMemory = nil; isColdLaunchSession = true
        activeUndoBanner = nil; activeBannerMeta = nil; lastRestoredDraft = nil; pendingInvitation = nil
        sendKeysByDraftID.removeAll(); committedDraftIDs.removeAll()
        memorySnapshotByDraftID.removeAll()
    }

    func refreshCircles() {
        guard isDailyCirclesEnabled else { if !circles.isEmpty { circles = [] }; return }
        let fetched = (try? ModelContext(container).fetch(FetchDescriptor<DailyCircle>())) ?? []
        let currentMark = currentAccountMarkProvider()
        circles = fetched.compactMap { c -> PhoneDailyCircleInfo? in
            guard c.id != SyncModelCoding.coupleCircleID else { return nil }
            let map = CircleMemberMap.decodeMemberNames(c.memberNamesJSON)
            let members = map.keys.sorted().map { key in
                let isSelf = key == SyncAccountMap.localAlias || key == c.ownerAccountID || (currentMark != nil && PhoneAccount.mark(of: key) == currentMark)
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
    func enqueueSend(
        draft: DailySendDraft, imageSource: DailySendImageSource,
        recipientNames: [String], avatarInitials: [String] = [], hasPartnerShare: Bool = true
    ) -> Result<DailySendItem, DailySendError> {
        guard isDailyCirclesEnabled else { return .failure(.featureDisabled) }
        if sharing?.lockedForAccountSwitch == true { return .failure(.targetSlotUnavailable) }
        guard areRecipientsAllowed(draft.recipients, hasPartnerShare: hasPartnerShare) else {
            return .failure(.invalidRecipients)
        }
        let dedupeKey = makeDedupeKey(for: draft)
        if isDuplicateDraft(id: draft.id, key: dedupeKey) {
            return .failure(.duplicateDraftID)
        }
        let snapshot = (memory: lastSendMemory, cold: isColdLaunchSession)
        let result = sendQueue.enqueue(draft, imageSource: imageSource, dailyCirclesEnabled: isDailyCirclesEnabled)
        if case .success(let item) = result {
            forgetFailedPicture(replacedBy: item.draft)
            memorySnapshotByDraftID[item.id] = snapshot
            sendKeysByDraftID[item.id] = dedupeKey
            isColdLaunchSession = false; lastRestoredDraft = nil
            lastSendMemory = DailyRecipientPolicy.Memory(recipients: item.draft.recipients, sentAt: item.draft.queuedAt)
            activeBannerMeta = (item.id, recipientNames, avatarInitials, item.draft.recipients == [.couple])
            rejectedBannerDismissTask?.cancel(); rejectedBannerDismissTask = nil
            syncUndoBanner(); startBannerMirrorLoop()
        }
        return result
    }

    /// False when a recipient of the draft is gone (sharing ended, a circle left).
    func canSendAgain(_ draft: DailySendDraft, hasPartnerShare: Bool) -> Bool {
        areRecipientsAllowed(draft.recipients, hasPartnerShare: hasPartnerShare)
    }

    /// Sends a failed draft once more under its own ID, so it can never arrive
    /// twice, and with the five seconds to undo it.
    @discardableResult
    func sendAgain(
        draftID: String, imageSource: DailySendImageSource,
        hasPartnerShare: Bool, myInitial: String = "", partnerInitial: String = ""
    ) -> Result<DailySendItem, DailySendError> {
        guard let draft = failedSends.first(where: { $0.id == draftID })?.draft else { return .failure(.invalidDraftID) }
        refreshCircles()
        let options = makeQuickSendState(hasPartnerShare: hasPartnerShare, myInitial: myInitial, partnerInitial: partnerInitial)
            .availableOptions.filter { draft.recipients.contains($0.recipient) }
        return enqueueSend(
            draft: draft, imageSource: imageSource, recipientNames: options.map(\.name),
            avatarInitials: WritingQuickSendActions.bannerAvatarInitials(for: options), hasPartnerShare: hasPartnerShare
        )
    }

    func discardUnsent(draftID: String) {
        sendQueue.discardUnsent(draftID: draftID)
        sendKeysByDraftID.removeValue(forKey: draftID)
        memorySnapshotByDraftID.removeValue(forKey: draftID)
    }

    /// Words sent from any of `photoIDs` that never went out.
    func unsentWords(forPhotoIDs photoIDs: Set<String>) -> [(id: String, text: String, recipients: [DailyRecipient])] {
        sendQueue.undeliveredItems.compactMap { item in
            let draftPhotoIDs: [String] = [item.draft.photosLocalIdentifier].compactMap { $0 } + (item.draft.otherPhotoIDs ?? [])
            guard !photoIDs.isDisjoint(with: draftPhotoIDs),
                  !item.draft.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return (id: item.id, text: item.draft.remarkText, recipients: item.draft.recipients)
        }
    }

    /// Words typed in a box whose send went out without them wait on this phone
    /// like an unsent send. They are for nobody yet, so the person must choose.
    func keepWordsLeftOut(_ words: String, photoID: String, otherPhotoIDs: Set<String>) {
        sendQueue.keepUndone(DailySendDraft(
            recipients: [], remarkText: words, photosLocalIdentifier: photoID,
            otherPhotoIDs: otherPhotoIDs.subtracting([photoID]).sorted()
        ))
    }

    /// The same photo goes to the same people again: an earlier failure without
    /// words is settled, or "Try again" would send it twice.
    private func forgetFailedPicture(replacedBy draft: DailySendDraft) {
        let photoIDs: Set<String> = Self.photoIDs(of: draft)
        let replaced: [DailySendItem] = failedSends.filter { (item: DailySendItem) in
            item.id != draft.id && Set(item.draft.recipients) == Set(draft.recipients)
                && item.draft.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !photoIDs.isDisjoint(with: Self.photoIDs(of: item.draft))
        }
        sendQueue.discardUndelivered(draftIDs: Set(replaced.map(\.id)))
    }

    private static func photoIDs(of draft: DailySendDraft) -> Set<String> {
        Set([draft.photosLocalIdentifier].compactMap { $0 } + (draft.otherPhotoIDs ?? []))
    }

    func discardUnsentWords(draftIDs: Set<String>) { sendQueue.discardUndelivered(draftIDs: draftIDs) }

    func dismissFailedSend(draftID: String) { sendQueue.closeFailure(draftID: draftID) }

    @discardableResult
    func undoActiveSend() -> DailySendDraft? {
        guard let draftID = activeBannerMeta?.draftID ?? sendQueue.activeCountdownItem?.id else { return nil }
        if let restored = sendQueue.undo(draftID: draftID) {
            if let snapshot = memorySnapshotByDraftID.removeValue(forKey: draftID) {
                lastSendMemory = snapshot.memory; isColdLaunchSession = snapshot.cold
            }
            sendKeysByDraftID.removeValue(forKey: draftID)
            sendQueue.keepUndone(restored)
            lastRestoredDraft = restored; dismissUndoBanner(); return restored
        }
        if sendQueue.lastUndoRejectionDraftID == draftID, let meta = activeBannerMeta {
            bannerMirrorTask?.cancel(); bannerMirrorTask = nil
            activeUndoBanner = UndoSendBannerState(draftID: meta.draftID, recipientNames: meta.names, avatarInitials: meta.initials, isCoupleOnly: meta.isCoupleOnly, remainingSeconds: 0, progress: 0, undoRejected: true)
            scheduleRejectedBannerDismiss(for: meta.draftID)
        }
        return nil
    }

    func dismissUndoBanner() {
        activeUndoBanner = nil; activeBannerMeta = nil
        bannerMirrorTask?.cancel(); bannerMirrorTask = nil
        rejectedBannerDismissTask?.cancel(); rejectedBannerDismissTask = nil
    }

    func createCircle(name: String, ownerDisplayName: String = "") async throws -> PhoneDailyCircleInfo {
        guard isDailyCirclesEnabled else { throw CircleSharingError.featureDisabled }
        guard case .valid(let trimmed) = DailyCircleNameValidator.validate(name) else { throw CircleSharingError.invalidCircleID }
        let createdID: String
        if let sharing {
            createdID = try await sharing.createCircle(name: trimmed, kind: .group, ownerDisplayName: ownerDisplayName, dailyCirclesEnabled: true).circleID
        } else {
            #if DEBUG
            createdID = UUID().uuidString
            let context = ModelContext(container), now = Date.now, owner = ownerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let members = owner.isEmpty ? "{}" : CircleMemberMap.encodeMemberNames([SyncAccountMap.localAlias: owner])
            context.insert(DailyCircle(id: createdID, zoneName: SyncStateStore.circleZoneName(for: createdID), zoneOwnerName: "", isSharedDatabase: false, name: trimmed, kind: .group, ownerAccountID: SyncAccountMap.localAlias, memberNamesJSON: members, createdAt: now, updatedAt: now))
            try context.save()
            #else
            throw CircleSharingError.notReady
            #endif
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
            #if DEBUG
            let context = ModelContext(container)
            guard let circle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == circleID }, in: context) else { throw CircleSharingError.circleNotFound }
            var names = CircleMemberMap.decodeMemberNames(circle.memberNamesJSON); names.removeValue(forKey: accountID)
            circle.memberNamesJSON = CircleMemberMap.encodeMemberNames(names); try context.save()
            #else
            throw CircleSharingError.notReady
            #endif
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
            #if DEBUG
            try CircleSharingManager.purgeLocalCircleData(circleID: circleID, in: container, previews: previews)
            #else
            throw CircleSharingError.notReady
            #endif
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
        return await Task.detached(priority: .userInitiated) { renderer(imageData, content, enabled) }.value
    }

    func waitForInFlightSends() async { await sendQueue.waitForInFlightCommits(); reconcileCompletedItems() }

    private func handleDraftCommitted(_ draft: DailySendDraft) {
        committedDraftIDs.insert(draft.id)
        memorySnapshotByDraftID.removeValue(forKey: draft.id)
        sendKeysByDraftID.removeValue(forKey: draft.id)
        isColdLaunchSession = false
        lastSendMemory = DailyRecipientPolicy.Memory(recipients: draft.recipients, sentAt: draft.queuedAt)
        refreshCircles()
    }

    private func areRecipientsAllowed(_ recipients: [DailyRecipient], hasPartnerShare: Bool) -> Bool {
        let shared = recipients.filter { $0 != .onlyMe }
        guard !shared.isEmpty else { return false }
        let knownIDs = knownCircleIDs()
        for target in shared {
            switch target {
            case .couple: if !hasPartnerShare { return false }
            case .circle(let id): if !knownIDs.contains(id) { return false }
            case .onlyMe: break
            }
        }
        return true
    }

    private func knownCircleIDs() -> Set<String> {
        var ids = Set(circles.map(\.id))
        if let stored = try? ModelContext(container).fetch(FetchDescriptor<DailyCircle>()) {
            for circle in stored where circle.id != SyncModelCoding.coupleCircleID { ids.insert(circle.id) }
        }
        return ids
    }

    private func makeDedupeKey(for draft: DailySendDraft) -> SendDedupeKey {
        let photoKey = draft.photosLocalIdentifier ?? draft.originalContentHash ?? ""
        return SendDedupeKey(photoKey: photoKey, recipients: draft.recipients, remarkText: draft.remarkText)
    }

    private func isDuplicateDraft(id: String, key: SendDedupeKey) -> Bool {
        if committedDraftIDs.contains(id) { return true }
        for item in sendQueue.items {
            switch item.status {
            case .queued, .sending:
                if item.id == id { return true }
                if !key.photoKey.isEmpty, sendKeysByDraftID[item.id] == key { return true }
            case .sent:
                if item.id == id { return true }
            case .cancelled, .failed, .unsent:
                break
            }
        }
        return false
    }

    private func scheduleRejectedBannerDismiss(for draftID: String) {
        rejectedBannerDismissTask?.cancel()
        let delay = rejectedBannerDismissDelay
        rejectedBannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            if self.activeUndoBanner?.draftID == draftID, self.activeUndoBanner?.undoRejected == true {
                self.dismissUndoBanner()
            }
        }
    }

    private func startBannerMirrorLoop() {
        bannerMirrorTask?.cancel()
        bannerMirrorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.reconcileCompletedItems()
                self.syncUndoBanner()
                if self.sendQueue.activeCountdownItem == nil { return }
            }
        }
    }

    private func reconcileCompletedItems() {
        for item in sendQueue.items {
            if case .failed = item.status, let snapshot = memorySnapshotByDraftID.removeValue(forKey: item.id) {
                lastSendMemory = snapshot.memory; isColdLaunchSession = snapshot.cold
                sendKeysByDraftID.removeValue(forKey: item.id)
            }
        }
    }

    private func syncUndoBanner() {
        guard let active = sendQueue.activeCountdownItem, let meta = activeBannerMeta, active.id == meta.draftID else {
            if activeUndoBanner?.undoRejected != true { activeUndoBanner = nil }; return
        }
        activeUndoBanner = UndoSendBannerState(draftID: active.id, recipientNames: meta.names, avatarInitials: meta.initials, isCoupleOnly: meta.isCoupleOnly, remainingSeconds: sendQueue.remainingUndoSeconds, progress: sendQueue.remainingUndoProgress)
    }

    private static func makeDispatcher(container: ModelContainer, sharing: SharingController?, previews: SharedPreviewFiles?) -> any DailySendDispatcher {
        if let sharing, let previews {
            return LiveDailySendDispatcher(modelContainer: container, previews: previews, hasSlot: { await sharing.hasDailySyncSlot(for: $0) }, enqueueInSlot: { try await sharing.enqueueDailyMoment(id: $0, target: $1, scheduleSync: false) }, discardInSlot: { _ = await sharing.discardPendingDailyMoment(id: $0, target: $1) }, scheduleSync: { await MainActor.run { _ = sharing.scheduleSync(after: 0, readZone: false) } })
        }
        #if DEBUG
        return LocalSyntheticDailySendDispatcher(modelContainer: container, previews: previews)
        #else
        return UnavailableDailySendDispatcher()
        #endif
    }
}

private struct UnavailableDailySendDispatcher: DailySendDispatcher {
    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        throw DailySendError.targetSlotUnavailable
    }
}

#if DEBUG
private struct LocalSyntheticDailySendDispatcher: DailySendDispatcher {
    let modelContainer: ModelContainer; let previews: SharedPreviewFiles?
    /// `-MomentsDailyFirstSendFails`: UI tests see a failed send and send it again.
    private let failsNext = OSAllocatedUnfairLock(
        initialState: ProcessInfo.processInfo.arguments.contains("-MomentsDailyFirstSendFails")
    )

    init(modelContainer: ModelContainer, previews: SharedPreviewFiles?) {
        self.modelContainer = modelContainer; self.previews = previews
    }

    func dispatch(draft: DailySendDraft, renderedPreview: SharedPreview.Rendered, targets: [DailyRecipient]) async throws -> [DailyRecipient: String] {
        let fails: Bool = failsNext.withLock { (next: inout Bool) in defer { next = false }; return next }
        if fails { throw DailySendError.targetSlotUnavailable }
        var result: [DailyRecipient: String] = [:]; let context = ModelContext(modelContainer), now = Date.now
        for target in targets where target != .onlyMe {
            guard let circleID = LiveDailySendDispatcher.circleID(for: target) else { throw DailySendError.invalidRecipients }
            if case .circle(let id) = target {
                guard let circle = try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == id }, in: context) else {
                    throw DailySendError.invalidRecipients
                }
                circle.lastSentAt = now
            }
            let momentID = LiveDailySendDispatcher.momentID(for: draft.id, target: target, fanOutCount: targets.count)
            if let previews { _ = try? previews.write(renderedPreview.data, mediaID: SharedPreview.dailyMomentPreviewKey(momentID: momentID)) }
            context.insert(DailyMoment(id: momentID, circleID: circleID, authorAccountID: draft.authorAccountID, authorDisplayName: draft.authorDisplayName, captureDate: draft.captureDate, createdAt: draft.queuedAt, updatedAt: now, mediaKind: draft.mediaKind, originalContentHash: draft.originalContentHash, photosLocalIdentifier: draft.photosLocalIdentifier, placeName: draft.placeName, remarkText: draft.remarkText))
            result[target] = momentID
        }
        try context.save(); return result
    }
}
#endif
