import Foundation
import MomentsCore
import Network
import Observation

/// How iCloud and sharing stand on this phone, for every page: the first
/// screen, what the Chapters page holds besides its chapters, and the
/// notices over the pages. The facts come from sharing and the network (or
/// are fixed by a demo state); what they mean is `PhoneStatusRule`'s, so no
/// page works it out itself.
@MainActor
@Observable
final class PhoneStatus {
    /// Whether this launch could connect sharing yet (`PhoneSession`).
    enum Connection: Equatable {
        /// iCloud has not said who is signed in, or no one is: the library
        /// (or the welcome, signed out) shows, nothing syncs, and the
        /// question is asked again when the network or the account changes
        /// or the app comes back to the front.
        case unknown
        /// iCloud names an account the library here does not belong to
        /// (it answered late, after the library opened as it was): the
        /// library shows but nothing syncs, and a launch that hears iCloud
        /// in time moves it aside.
        case otherAccount
        /// Sharing is connected and says how things stand.
        case connected
    }

    /// Lifecycle of accepting a CloudKit share invitation on this phone,
    /// bridging launch/account lookup and the first sync pass so the Chapters
    /// page stays on "Joining" until the shared chapters settle.
    enum InvitationState: Equatable {
        case idle
        /// An invitation link was opened and is waiting for the iCloud
        /// account and initial share check to finish before accepting.
        case pending
        /// Accepting the invitation with CloudKit is in progress.
        case inProgress
        /// The invitation was accepted; waiting for the first sync pass
        /// after `syncBefore` (or arriving chapters) to finish.
        case awaitingFirstChapters(syncBefore: Date?)
        /// Accepting the invitation failed; the same invitation can be retried.
        case failed(String?)
    }

    var connection: Connection = .unknown
    /// What this launch's own question to iCloud said, shown until sharing
    /// has read the account itself, so the first screen does not change
    /// twice; until any answer, the library shows.
    var accountHint: SyncStatusFacts.Account = .signedIn
    /// Invitation-acceptance state tracked by `PhoneSession`.
    var invitationState: InvitationState = .idle {
        didSet {
            if invitationState != oldValue {
                isJoinFailureDismissed = false
            }
        }
    }
    /// Set when the user explicitly closes `JoinFailedBanner` (for example after
    /// an expired invitation link); cleared as soon as another invitation
    /// attempt begins or fails.
    private(set) var isJoinFailureDismissed = false
    /// This person's memories not sent yet across shared and own zones, for the
    /// unsent marks on them.
    var unsentMemoryIDs: Set<String> {
        if fixed != nil { return fixedUnsentMemoryIDs }
        guard let sharing else { return [] }
        return sharing.sync.pendingMemoryIDs.union(sharing.ownSync.pendingMemoryIDs)
    }

    /// This person's comments not sent yet, those written on a notification
    /// also after a restart. Without a network also those no sync pass has
    /// taken; with one they are on their way.
    var unsentCommentIDs: Set<String> {
        if fixed != nil { return fixedUnsentCommentIDs }
        guard let sharing else { return [] }
        let queued: Set<String> = sharing.sync.pendingCommentIDs
            .union(sharing.ownSync.pendingCommentIDs).union(RepliesOnTheWay.shared.commentIDs)
        return facts.isOnline ? queued : queued.union(sharing.savedCommentIDs)
    }

    /// True when the account's own private zone (`moments-own`) is active.
    var ownZoneActive: Bool {
        if fixed != nil { return fixedOwnZoneActive }
        return sharing?.isOwnZoneActive ?? false
    }

    /// Latest completed sync timestamp across shared and own zones.
    var combinedLastSync: Date? {
        guard let sharing else { return nil }
        switch (sharing.sync.lastSync, sharing.ownSync.lastSync) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    /// True when either shared or own zone reports iCloud storage full.
    var combinedStorageFull: Bool {
        guard let sharing else { return false }
        return sharing.sync.storageFull || sharing.ownSync.storageFull
    }

    /// True when either shared or own zone is actively syncing.
    var combinedIsSyncing: Bool {
        guard let sharing else { return false }
        return sharing.sync.isSyncing || sharing.ownSync.isSyncing
    }

    /// True when manual sync can be requested from Settings.
    var canSyncNow: Bool {
        sharing != nil
    }

    /// Requests an immediate sync pass across active iCloud zones.
    func syncNow() {
        sharing?.syncNow()
    }

    /// Sharing role on this phone (`PhoneSharingManageModel`).
    var sharingRole: PhoneSharingManageModel.Role {
        if let fixed {
            if fixed.sharing == .none { return .none }
            if let demoSharingRole { return demoSharingRole }
            switch fixed.sharing {
            case .none: return .none
            case .invited: return .owner
            case .joining, .joined: return .partner
            }
        }
        switch sharing?.phase {
        case .invited, .shared(isOwner: true): return .owner
        case .shared(isOwner: false): return .partner
        default: return .none
        }
    }

    /// True once iCloud has answered whether anything is shared. Until then
    /// `facts.sharing == .none` only means "not known yet".
    var isShareStateSettled: Bool {
        if fixed != nil { return true }
        guard sharing?.hasSharingChosenElsewhere != true else { return false }
        return Self.isShareStateSettled(phase: sharing?.phase ?? .checking, connection: connection)
    }
    static func isShareStateSettled(phase: SharingController.Phase, connection: Connection) -> Bool {
        guard connection == .connected else { return false }
        switch phase {
        case .notShared, .invited, .shared: return true
        case .unavailable, .checking, .signedOut: return false
        }
    }

    var isShareOwner: Bool { sharingRole == .owner }
    var partnerJoinedAt: Date? { fixed != nil ? demoPartnerJoinedAt : sharing?.partnerJoinedAt }
    var hasExplicitSharedTripIDs: Bool { fixed == nil || demoSharedTripIDs != nil }
    var sharedTripIDs: Set<String> {
        if fixed != nil { return demoSharedTripIDs ?? [] }
        guard let sharing else { return [] }
        return Self.resolvedSharedTripIDs(
            phase: sharing.phase,
            ownerIntentIDs: sharing.sharedTripIDs,
            effectiveIDs: sharing.effectiveSharedTripIDs
        )
    }
    /// The chapters the shared zone holds, whether or not they are (still)
    /// chosen for sharing: words on their photos may go out.
    var zoneTripIDs: Set<String> { fixed != nil ? [] : (sharing?.effectiveSharedTripIDs ?? []) }
    /// Whether the shared zone holds these photos; nil when this phone cannot
    /// tell. A demo state has no zone: a shared chapter's photos are in it.
    func sharedZoneHolds(photoIDs: Set<String>, isChapterShared: Bool) -> Bool? {
        fixed != nil ? isChapterShared : sharing?.sharedZoneHolds(photoIDs: photoIDs)
    }
    var isExiting: Bool { isRunningExitAction || (fixed != nil ? demoIsExiting : (sharing?.isExiting ?? false)) }
    /// The last invitation gave no link, as somebody was in this share before.
    var mustStopBeforeInviting: Bool { sharing?.mustStopBeforeInviting ?? false }
    var exitProblem: ShareExit.Reason? { fixed != nil ? demoExitProblem : sharing?.exitProblem }
    var lastSharingError: String? { fixed != nil ? demoLastSharingError : sharing?.lastError }
    var canOfferSharing: Bool { facts.account == .signedIn && sharingRole != .partner }
    /// True only in a settled not-shared state, so starting a new share can
    /// never race an invitation being accepted (or the launch check), which
    /// would leave an orphan owner share and zone in a joining partner's iCloud.
    var canStartSharing: Bool {
        Self.canStartSharing(
            facts: facts, role: sharingRole, livePhase: fixed == nil ? (sharing?.phase ?? .checking) : nil,
            liveJoining: fixed == nil ? sharing?.joining : nil, connection: fixed == nil ? connection : .connected,
            invitationState: invitationState, isPreparingInvitation: isPreparingInvitation
        )
    }
    static func canStartSharing(
        facts: SyncStatusFacts, role: PhoneSharingManageModel.Role, livePhase: SharingController.Phase?,
        liveJoining: SharingController.Joining?, connection: Connection, invitationState: InvitationState, isPreparingInvitation: Bool
    ) -> Bool {
        guard facts.account == .signedIn, facts.sharing == .none, role == .none,
              invitationState == .idle, !isPreparingInvitation else { return false }
        guard let livePhase else { return true }
        guard connection == .connected, case .notShared = livePhase, liveJoining == nil else { return false }
        return true
    }
    func isUnsharingTrip(_ tripID: String) -> Bool { unsharingTripIDs.contains(tripID) }

    /// Owner/invited uses the owner intent set (`sharedTripIDs`, not unioned with
    /// still-deleting `syncedSharedTripIDs`) so unshare drops chapters immediately;
    /// partner reads `effectiveSharedTripIDs`.
    static func resolvedSharedTripIDs(
        phase: SharingController.Phase,
        ownerIntentIDs: Set<String>,
        effectiveIDs: Set<String>
    ) -> Set<String> {
        switch phase {
        case .invited, .shared(isOwner: true): return ownerIntentIDs
        case .shared(isOwner: false): return effectiveIDs
        case .unavailable, .checking, .signedOut, .notShared: return []
        }
    }

    func unsentChanges() async -> Int {
        if let onUnsentChanges { return await onUnsentChanges() }
        return await sharing?.unsentChanges() ?? facts.unsent
    }
    func leave(sendingFirst: Bool = false) async {
        guard !isExiting else { return }
        isRunningExitAction = true
        defer { isRunningExitAction = false }
        if let onLeave { await onLeave(sendingFirst) } else { await sharing?.leave(sendingFirst: sendingFirst) }
    }
    func stopSharing() async {
        guard !isExiting else { return }
        isRunningExitAction = true
        defer { isRunningExitAction = false }
        if let onStopSharing { await onStopSharing() } else { await sharing?.stopSharing() }
    }
    func setTrip(_ tripID: String, shared: Bool) {
        guard !isExiting else { return }
        if shared {
            unsharingTripIDs.remove(tripID)
            if let onSetTripShared { onSetTripShared(tripID, true) } else { sharing?.setTrip(tripID, shared: true) }
            return
        }
        guard !unsharingTripIDs.contains(tripID) else { return }
        if hasExplicitSharedTripIDs, !sharedTripIDs.contains(tripID) { return }
        unsharingTripIDs.insert(tripID)
        if let onSetTripShared { onSetTripShared(tripID, false) } else { sharing?.setTrip(tripID, shared: false) }
        // The live controller finishes the ledger write synchronously.
        // A failed write leaves the trip selected and must allow retry.
        if fixed == nil || (hasExplicitSharedTripIDs && !sharedTripIDs.contains(tripID)) {
            unsharingTripIDs.remove(tripID)
        }
    }
    func prepareShareInvitation(tripIDs: Set<String>) async {
        guard !isExiting else { return }
        unsharingTripIDs.subtract(tripIDs)
        if let onPrepareShareInvitation { await onPrepareShareInvitation(tripIDs) } else { _ = await sharing?.invitationLink(tripIDs: tripIDs) }
    }
    /// Prepares the invitation and keeps what it made on this object, so the
    /// share survives leaving the page mid-save and a second tap cannot start
    /// a concurrent `invitationLink`.
    func startShareInvitation(tripIDs: Set<String>) async {
        guard var payload = await prepareShareInvitationPayload(tripIDs: tripIDs) else { return }
        if payload.isSimulatedForTesting {
            simulatedInvitationTripIDs = payload.tripIDs
            simulatedInvitationCount += 1
        } else if let link = payload.link {
            payload.card = InvitationCard.picture(for: link)
            pendingInvitation = payload
        }
    }
    func prepareShareInvitationPayload(tripIDs: Set<String>) async -> PhoneShareInvitationPayload? {
        guard !isExiting, !isPreparingInvitation, isShareOwner || canStartSharing else { return nil }
        isPreparingInvitation = true
        defer { isPreparingInvitation = false }
        unsharingTripIDs.subtract(tripIDs)
        if let onPrepareShareInvitationItem { return await onPrepareShareInvitationItem(tripIDs) }
        if fixed != nil {
            await onPrepareShareInvitation?(tripIDs)
            return PhoneShareInvitationPayload(link: nil, tripIDs: tripIDs, isSimulatedForTesting: true)
        }
        guard let sharing, let link = await sharing.invitationLink(tripIDs: tripIDs) else { return nil }
        return PhoneShareInvitationPayload(link: link, tripIDs: tripIDs, isSimulatedForTesting: false)
    }
    func updateFixedSharing(
        facts: SyncStatusFacts? = nil, role: PhoneSharingManageModel.Role? = nil, partnerJoinedAt: Date?? = nil,
        sharedTripIDs: Set<String>? = nil, isExiting: Bool? = nil, exitProblem: ShareExit.Reason?? = nil, lastSharingError: String?? = nil
    ) {
        if let facts { fixed = facts }; if let role { demoSharingRole = role }
        if let partnerJoinedAt { self.demoPartnerJoinedAt = partnerJoinedAt }
        if let sharedTripIDs { demoSharedTripIDs = sharedTripIDs; unsharingTripIDs.removeAll() }
        if let isExiting { demoIsExiting = isExiting }; if let exitProblem { demoExitProblem = exitProblem }
        if let lastSharingError { demoLastSharingError = lastSharingError }
    }

    /// Picks the more severe `SyncTrouble` across shared and own zones so a
    /// mild `.offline` on one zone never masks a severe `.notSavedHere` or
    /// `.signedOut` on the other.
    static func combinedTrouble(shared: SyncTrouble?, own: SyncTrouble?) -> SyncTrouble? {
        switch (shared, own) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    /// Formats the user-facing non-offline sync error from both zones'
    /// troubles, picking the higher severity.
    static func syncErrorMessage(shared: SyncTrouble?, own: SyncTrouble?) -> String? {
        guard let trouble = combinedTrouble(shared: shared, own: own) else { return nil }
        switch trouble {
        case .offline:
            return nil
        case .busy:
            return String(localized: "iCloud is busy right now. Moments tries again later.")
        case .signedOut:
            return String(localized: "Sign in to iCloud first")
        case .notSavedHere, .other:
            return String(localized: "Something went wrong while syncing, and some changes may not have synced. Send diagnostics so the cause can be found.")
        }
    }

    /// Picks the diagnostic error code matching the higher-severity problem
    /// across shared and own zones.
    static func combinedErrorCode(shared: CloudSyncEngine.Status, own: CloudSyncEngine.Status) -> String? {
        switch (shared.trouble, own.trouble) {
        case let (sharedTrouble?, ownTrouble?):
            if ownTrouble > sharedTrouble {
                return own.lastErrorCode ?? shared.lastErrorCode
            }
            return shared.lastErrorCode ?? own.lastErrorCode
        case (.some, nil):
            return shared.lastErrorCode ?? own.lastErrorCode
        case (nil, .some):
            return own.lastErrorCode ?? shared.lastErrorCode
        case (nil, nil):
            if own.storageFull && !shared.storageFull {
                return own.lastErrorCode ?? shared.lastErrorCode
            }
            return shared.lastErrorCode ?? own.lastErrorCode
        }
    }

    /// Non-offline sync error surfaced by either zone, if any.
    var combinedSyncError: String? {
        guard let sharing else { return nil }
        return Self.syncErrorMessage(shared: sharing.sync.trouble, own: sharing.ownSync.trouble)
    }

    /// Sanitized error code for the highest-severity sync error across zones.
    var combinedLastSyncError: String? {
        guard let sharing else { return nil }
        return Self.combinedErrorCode(shared: sharing.sync, own: sharing.ownSync)
    }

    /// Sanitized sharing-level error code, if any.
    var lastSharingErrorCode: String? {
        sharing?.lastErrorCode
    }

    /// Own-zone diagnostic snapshot for iPhone diagnostics reports.
    var ownSyncDiagnostics: SyncDiagnostics.OwnZone? {
        guard let sharing else { return nil }
        return SyncDiagnostics.OwnZone(
            isActive: sharing.isOwnZoneActive,
            changesWaiting: sharing.ownSync.pendingCount,
            isSyncing: sharing.ownSync.isSyncing,
            storageFull: sharing.ownSync.storageFull,
            lastSync: sharing.ownSync.lastSync,
            lastSyncError: sharing.ownSync.lastErrorCode,
            lastSyncErrorMessage: sharing.ownSync.lastErrorMessage
        )
    }

    private var fixed: SyncStatusFacts?
    private var demoSharingRole: PhoneSharingManageModel.Role?
    private var demoPartnerJoinedAt: Date?
    private var demoSharedTripIDs: Set<String>?
    private var demoIsExiting = false
    private var isRunningExitAction = false
    private(set) var unsharingTripIDs: Set<String> = []
    /// True while an invitation is being prepared (`startShareInvitation`).
    private(set) var isPreparingInvitation = false
    /// A prepared system share-sheet invitation not yet presented.
    var pendingInvitation: PhoneShareInvitationPayload?
    /// The same, only while the invitation waits for someone: withdrawn, taken
    /// or ended on another device, its link is dead.
    var offeredInvitation: PhoneShareInvitationPayload? { facts.sharing == .invited ? pendingInvitation : nil }
    /// Forgets an invitation that ended, so it can't come back with the next one.
    func dropEndedInvitation() {
        if facts.sharing != .invited { pendingInvitation = nil }
    }
    /// Demo and UI-test record of simulated invitations (no system sheet).
    private(set) var simulatedInvitationCount = 0
    private(set) var simulatedInvitationTripIDs: Set<String> = []
    private var demoExitProblem: ShareExit.Reason?
    private var demoLastSharingError: String?
    @ObservationIgnored private let fixedUnsentMemoryIDs: Set<String>
    @ObservationIgnored private let fixedUnsentCommentIDs: Set<String>
    @ObservationIgnored private let fixedOwnZoneActive: Bool
    @ObservationIgnored private let fixedInitialSyncInProgress: Bool?
    @ObservationIgnored private let sharing: SharingController?
    @ObservationIgnored private let network: NetworkWatch?
    /// Retries the last failed share invitation via `PhoneSession.retryJoining()`.
    @ObservationIgnored var onRetryJoining: (@MainActor () async -> Void)?
    /// Optional sharing action overrides for `PhoneSession` wiring, demo states, and unit tests.
    @ObservationIgnored var onUnsentChanges: (@MainActor () async -> Int)?
    @ObservationIgnored var onLeave: (@MainActor (_ sendingFirst: Bool) async -> Void)?
    @ObservationIgnored var onStopSharing: (@MainActor () async -> Void)?
    @ObservationIgnored var onSetTripShared: (@MainActor (_ tripID: String, _ shared: Bool) -> Void)?
    @ObservationIgnored var onPrepareShareInvitation: (@MainActor (_ tripIDs: Set<String>) async -> Void)?
    @ObservationIgnored var onPrepareShareInvitationItem: (@MainActor (_ tripIDs: Set<String>) async -> PhoneShareInvitationPayload?)?
    /// True while a user-initiated join retry is in flight.
    private(set) var isRetryingJoin = false

    /// A demo state's or a test's fixed facts.
    init(
        fixed facts: SyncStatusFacts,
        unsentMemoryIDs: Set<String> = [],
        unsentCommentIDs: Set<String> = [],
        ownZoneActive: Bool = false,
        connection: Connection = .connected,
        invitationState: InvitationState = .idle,
        initialSyncInProgress: Bool? = nil
    ) {
        fixed = facts
        fixedUnsentMemoryIDs = unsentMemoryIDs
        fixedUnsentCommentIDs = unsentCommentIDs
        fixedOwnZoneActive = ownZoneActive
        fixedInitialSyncInProgress = initialSyncInProgress
        sharing = nil
        network = nil
        self.connection = connection
        self.invitationState = invitationState
    }

    /// The facts as sharing and the network tell them.
    init(sharing: SharingController, network: NetworkWatch) {
        fixed = nil
        fixedUnsentMemoryIDs = []
        fixedUnsentCommentIDs = []
        fixedOwnZoneActive = false
        fixedInitialSyncInProgress = nil
        self.sharing = sharing
        self.network = network
    }

    /// True when the phone's Apple Account changed mid-session and sync is
    /// paused until Moments is closed and reopened.
    var isOtherAccount: Bool {
        connection == .otherAccount
    }

    /// True during a first-time sync, post-join sync, or catch-up sync while
    /// online (quiet during normal incremental syncs).
    var isInitialSyncInProgress: Bool {
        if let fixedInitialSyncInProgress { return fixedInitialSyncInProgress }
        if fixed != nil { return false }
        guard let sharing, let network else { return false }
        return Self.isInitialSyncInProgress(
            connection: connection,
            phase: sharing.phase,
            sync: sharing.sync,
            ownSync: sharing.ownSync,
            ownZoneActive: sharing.isOwnZoneActive,
            isOnline: network.isOnline,
            invitationState: invitationState
        )
    }

    /// Retries accepting the last failed share invitation.
    func retryJoining() async {
        guard !isRetryingJoin else { return }
        isJoinFailureDismissed = false
        isRetryingJoin = true
        defer { isRetryingJoin = false }
        if let onRetryJoining {
            await onRetryJoining()
        } else {
            await sharing?.retryJoining()
        }
    }

    /// Dismisses the join-failure banner (for example after an expired link)
    /// until another invitation attempt starts or fails.
    func dismissJoinFailure() {
        if case .failed = invitationState {
            invitationState = .idle
        }
        sharing?.dismissJoinFailure()
        isJoinFailureDismissed = true
    }

    private var isActivelyJoiningInvitation: Bool {
        switch invitationState {
        case .pending, .inProgress, .awaitingFirstChapters:
            return true
        case .idle, .failed:
            return false
        }
    }

    var facts: SyncStatusFacts {
        if let fixed { return fixed }
        guard let sharing, let network else { return SyncStatusFacts(account: .checking) }
        return Self.facts(
            connection: connection,
            accountHint: accountHint,
            phase: sharing.phase,
            joining: sharing.joining,
            sync: sharing.sync,
            ownSync: sharing.ownSync,
            isOnline: network.isOnline,
            invitationState: invitationState
        )
    }

    /// True when the last invitation acceptance failed and can be retried.
    /// Returns `false` while a retry or new invitation is already underway so
    /// `JoinFailedBanner` never overlaps `JoiningBanner`, or after dismissal.
    var isJoinFailed: Bool {
        guard !isJoinFailureDismissed, !isActivelyJoiningInvitation else { return false }
        if case .failed = invitationState { return true }
        if case .failed = sharing?.joining { return true }
        return false
    }

    /// Why accepting the last invitation failed, if known.
    var joinFailure: String? {
        guard !isJoinFailureDismissed, !isActivelyJoiningInvitation else { return nil }
        if case .failed(let reason) = invitationState { return reason }
        if case .failed(let reason) = sharing?.joining { return reason }
        return nil
    }

    var entry: PhoneEntry { PhoneStatusRule.entry(facts) }
    var notices: [StatusNotice] { PhoneStatusRule.notices(facts) }

    func shelf(hasChapters: Bool) -> ChaptersShelfState {
        PhoneStatusRule.shelf(facts, hasChapters: hasChapters)
    }

    /// Pure rule deciding whether the Chapters list should show an initial-sync
    /// progress notice when no exact remaining item count is supplied yet.
    static func isInitialSyncInProgress(
        connection: Connection,
        phase: SharingController.Phase,
        sync: CloudSyncEngine.Status,
        ownSync: CloudSyncEngine.Status = CloudSyncEngine.Status(),
        ownZoneActive: Bool = false,
        isOnline: Bool,
        invitationState: InvitationState = .idle
    ) -> Bool {
        guard connection == .connected, isOnline else { return false }
        let needsUpdate: Bool = sync.needsUpdate || ownSync.needsUpdate
        guard !needsUpdate else { return false }
        let hasSharedPhase: Bool
        let isShareOwner: Bool
        switch phase {
        case .unavailable, .checking, .signedOut:
            return false
        case .notShared:
            hasSharedPhase = false
            isShareOwner = false
        case .invited:
            hasSharedPhase = true
            isShareOwner = false
        case .shared(let owner):
            hasSharedPhase = true
            isShareOwner = owner
        }
        let awaitingFirstShared: Bool
        if !isShareOwner, case .awaitingFirstChapters(let syncBefore) = invitationState {
            let firstSyncDone: Bool = sync.lastSync != nil && sync.lastSync != syncBefore
            awaitingFirstShared = !firstSyncDone
        } else {
            awaitingFirstShared = false
        }
        let sharedInitial: Bool = hasSharedPhase && sync.isSyncing && (sync.isInitialFetch || sync.catchingUp || awaitingFirstShared)
        let ownInitial: Bool = ownZoneActive && ownSync.isSyncing && (ownSync.isInitialFetch || ownSync.catchingUp)
        return sharedInitial || ownInitial
    }

    /// Sharing's view, read as facts. When an exact incoming count is known it
    /// is passed through; otherwise `isInitialSyncInProgress` drives the
    /// indeterminate first-sync progress bar.
    static func facts(
        connection: Connection,
        accountHint: SyncStatusFacts.Account,
        phase: SharingController.Phase,
        joining: SharingController.Joining?,
        sync: CloudSyncEngine.Status,
        ownSync: CloudSyncEngine.Status = CloudSyncEngine.Status(),
        isOnline: Bool,
        invitationState: InvitationState = .idle,
        incoming: Int? = nil
    ) -> SyncStatusFacts {
        let isJoiningInvitation: Bool = invitationState == .pending || invitationState == .inProgress
        switch connection {
        case .unknown:
            let sharing: SyncStatusFacts.Sharing = isJoiningInvitation && accountHint == .signedIn ? .joining : .none
            return SyncStatusFacts(account: accountHint, sharing: sharing, isOnline: isOnline)
        case .otherAccount:
            return SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: isOnline)
        case .connected:
            break
        }
        let unsent: Int = sync.pendingCount + ownSync.pendingCount
        let needsUpdate: Bool = sync.needsUpdate || ownSync.needsUpdate
        let normalizedIncoming: Int? = (incoming ?? 0) > 0 ? incoming : nil
        switch phase {
        case .unavailable:
            return SyncStatusFacts(account: .unavailableInThisBuild, isOnline: isOnline)
        case .checking:
            let activeJoining: Bool = isJoiningInvitation || joining == .inProgress
            let sharing: SyncStatusFacts.Sharing = activeJoining && accountHint == .signedIn ? .joining : .none
            return SyncStatusFacts(account: accountHint, sharing: sharing, isOnline: isOnline)
        case .signedOut:
            return SyncStatusFacts(account: .signedOut, isOnline: isOnline)
        case .notShared:
            let sharing: SyncStatusFacts.Sharing = (isJoiningInvitation || joining == .inProgress) ? .joining : .none
            return SyncStatusFacts(account: .signedIn, sharing: sharing, isOnline: isOnline, unsent: unsent, incoming: normalizedIncoming, needsUpdate: needsUpdate)
        case .invited:
            let sharing: SyncStatusFacts.Sharing = (invitationState == .inProgress || joining == .inProgress) ? .joining : .invited
            return SyncStatusFacts(account: .signedIn, sharing: sharing, isOnline: isOnline, unsent: unsent, incoming: normalizedIncoming, needsUpdate: needsUpdate)
        case .shared(let isOwner):
            let awaitingChapters: Bool
            if !isOwner, case .awaitingFirstChapters(let syncBefore) = invitationState {
                let firstSyncDone: Bool = sync.lastSync != nil && sync.lastSync != syncBefore
                awaitingChapters = !firstSyncDone
            } else {
                awaitingChapters = false
            }
            let activeJoining: Bool = awaitingChapters || invitationState == .inProgress || joining == .inProgress
            let sharing: SyncStatusFacts.Sharing = activeJoining ? .joining : .joined
            return SyncStatusFacts(account: .signedIn, sharing: sharing, isOnline: isOnline, unsent: unsent, incoming: normalizedIncoming, needsUpdate: needsUpdate)
        }
    }
}

/// Whether the phone has a network path, kept up to date.
@MainActor
@Observable
final class NetworkWatch {
    private(set) var isOnline = true
    /// Called when the network comes back after being away.
    @ObservationIgnored var onReturn: (() -> Void)?
    @ObservationIgnored private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] (path: NWPath) in
            let online: Bool = path.status == .satisfied
            Task { @MainActor in self?.update(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "MomentsPhone.network"))
        self.monitor = monitor
    }

    private func update(online: Bool) {
        let returned: Bool = online && !isOnline
        isOnline = online
        if returned { onReturn?() }
    }
}
