#if DEBUG
import AVFoundation
#endif
import CloudKit
import CoreGraphics
import Foundation
import MomentsCore
import Observation
import SwiftData
import SwiftUI
import UserNotifications

/// Everything the iPhone's pages read, opened once per launch and wired the
/// same way as on the Mac: the store and its models (`MomentsPersistence`),
/// the decisions kept in it, the memory service, `LibraryStore` with its
/// photo replica, sharing with its sync, and the chapters built from the
/// replica (`ChapterShelf`). Pages get the products (the shelf, the status,
/// thumbnails, actions, the router), never the store.
@MainActor
final class PhoneSession {
    let container: ModelContainer
    let store: LibraryStore
    let shelf: ChapterShelf
    let notes: PhotoNoteService
    let status: PhoneStatus
    let thumbnails: PhoneThumbnails
    let actions: PhoneActions
    let people: PhonePeople
    let daily: PhoneDailyStore
    let exportService: PhoneExportService
    let translationSessionHost: TranslationSessionHostController
    let translationCoordinator: TranslationCoordinator
    /// Sharing and sync; nil for an in-memory library, which never reaches
    /// iCloud.
    let sharing: SharingController?
    #if DEBUG
    /// What the demo seed made, for tests and links; nil for the person's
    /// own library and the unit-test host.
    let demo: DemoSeeder.SharedChapters?
    #endif

    /// Outcome of accepting a CloudKit share invitation.
    enum AcceptOutcome: Equatable {
        case accepted
        case failed(String?)
        case unavailable
        /// A friend chapter's link; its own page goes on with it.
        case handedOn
    }

    typealias AcceptShare = @MainActor (ShareInvitation, SharingController) async -> AcceptOutcome

    private var library: PhoneLibrary?
    private var defaults: UserDefaults = .standard
    var shareInbox: ShareExtensionInbox?
    /// Lines written on notifications, waiting for the library; nil for an
    /// in-memory library.
    var notificationReplies: NotificationReplyInbox?
    /// Takes them there, and shows those that were not sent.
    private(set) lazy var unsentReplies = UnsentReplies(
        notices: UnsentReplyCenter(),
        inbox: { [weak self] in self?.notificationReplies },
        library: { [weak self] in self?.libraryOwner },
        mayShow: { [weak self] in self?.allowsWidgetSnapshots == true }
    )
    #if DEBUG
    var offeredDebugUnsentReply = false
    #endif
    /// The account mark the open library carries, if any.
    var libraryOwner: String? { library?.owner }
    var isOffline: Bool { network?.isOnline == false }
    private var inboxLibraryGeneration: String?
    private var inboxNeedsAccountConfirmation = false
    private var sharePreviews: SharedPreviewFiles?
    private var network: NetworkWatch?
    private var accountObserver: NSObjectProtocol?
    private var widgetSnapshotCoordinator: WidgetSnapshotCoordinator = .shared
    private var lookUp: @MainActor () async -> PhoneAccount.Check = { await PhoneAccount.lookUp() }
    private var acceptShare: AcceptShare = PhoneSession.acceptWithSharing
    /// True only when a unit test supplied a stand-in acceptor instead of
    /// CloudKit's `SharingController.accept`.
    private var usesCustomAcceptor = false
    /// An invitation link waiting for the iCloud account and sharing check
    /// to finish before accepting.
    private var pendingInvitation: ShareInvitation?
    /// The last invitation handed to this session, kept for `retryJoining()`.
    private(set) var lastInvitation: ShareInvitation?
    private(set) var isAcceptingInvitation = false
    private var acceptTask: Task<Void, Never>?
    /// A question to iCloud is out.
    private(set) var isAsking = false
    /// Something asked again while a question was out, whose answer may
    /// predate it (a sign-in in Settings): ask once more after that answer.
    private var asksOnceMore = false
    private var isRunningSharingExit = false

    #if DEBUG
    private init(
        container: ModelContainer,
        store: LibraryStore,
        notes: PhotoNoteService,
        status: PhoneStatus,
        sharing: SharingController?,
        thumbnailCache: ThumbnailCache,
        avatars: PersonAvatarFiles? = nil,
        authorNamesDefaults: UserDefaults? = nil,
        commentDraftsDefaults: UserDefaults? = nil,
        autosaveDelay: Duration = PhoneActions.defaultAutosaveDelay,
        onLocalSave: ((Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void)? = nil,
        dailyPreviews: SharedPreviewFiles? = nil,
        dailySendPendingStoreURL: URL? = nil,
        dailyDefaults: UserDefaults = .standard,
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        translationSessionHost: TranslationSessionHostController,
        translationCoordinator: TranslationCoordinator,
        voiceAudioStore: VoiceAudioStore? = nil,
        voiceRecorder: VoiceRecorder? = nil,
        voicePlayer: VoicePlayer? = nil,
        voiceTranscriber: VoiceTranscriber? = nil,
        voiceMicPermission: PhoneMicrophonePermissionClient = .live,
        demo: DemoSeeder.SharedChapters?
    ) {
        self.container = container
        self.store = store
        self.notes = notes
        self.status = status
        self.sharing = sharing
        self.translationSessionHost = translationSessionHost
        self.translationCoordinator = translationCoordinator
        self.demo = demo
        shelf = ChapterShelf(store: store)
        shelf.privateChapterNames = sharing.map(ChapterShelf.PrivateChapterNameBridge.live)
        people = PhonePeople(
            store: store,
            context: container.mainContext,
            avatars: avatars,
            authorNamesDefaults: authorNamesDefaults
        )
        let ownPreviewFetcher: (@Sendable (String) async -> URL?)? = sharing.map { controller in
            { @Sendable mediaID in
                let transport = await MainActor.run { controller.ownPreviewTransport }
                return await transport?.fetchPreview(mediaID: mediaID)
            }
        }
        thumbnails = PhoneThumbnails(
            store: store,
            context: container.mainContext,
            cache: thumbnailCache,
            fetchOwnPreview: ownPreviewFetcher
        )
        let reportSave: (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void = onLocalSave ?? { [weak sharing] (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) in
            sharing?.notePhoneSave(saved: saved, deleted: deleted)
        }
        actions = PhoneActions(
            store: store,
            context: container.mainContext,
            notes: notes,
            autosaveDelay: autosaveDelay,
            commentDraftsDefaults: commentDraftsDefaults,
            voiceAudioStore: voiceAudioStore,
            voiceRecorder: voiceRecorder,
            voicePlayer: voicePlayer,
            voiceTranscriber: voiceTranscriber,
            voiceMicPermission: voiceMicPermission,
            onLocalSave: reportSave
        )
        daily = Self.makeDailyStore(
            library: store, container: container, shelf: shelf, actions: actions, status: status, sharing: sharing,
            previews: dailyPreviews, pendingStoreURL: dailySendPendingStoreURL,
            defaults: dailyDefaults, dailyCirclesEnabled: dailyCirclesEnabled,
            onLocalSave: reportSave
        )
        exportService = PhoneExportService(container: container, store: store, shelf: shelf, thumbnails: thumbnails)
        wireSharingStatus()
    }
    #else
    private init(
        container: ModelContainer,
        store: LibraryStore,
        notes: PhotoNoteService,
        status: PhoneStatus,
        sharing: SharingController?,
        thumbnailCache: ThumbnailCache,
        avatars: PersonAvatarFiles? = nil,
        authorNamesDefaults: UserDefaults? = nil,
        commentDraftsDefaults: UserDefaults? = nil,
        autosaveDelay: Duration = PhoneActions.defaultAutosaveDelay,
        dailyPreviews: SharedPreviewFiles? = nil,
        dailySendPendingStoreURL: URL? = nil,
        dailyDefaults: UserDefaults = .standard,
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        translationSessionHost: TranslationSessionHostController,
        translationCoordinator: TranslationCoordinator,
        voiceAudioStore: VoiceAudioStore? = nil
    ) {
        self.container = container
        self.store = store
        self.notes = notes
        self.status = status
        self.sharing = sharing
        self.translationSessionHost = translationSessionHost
        self.translationCoordinator = translationCoordinator
        shelf = ChapterShelf(store: store)
        shelf.privateChapterNames = sharing.map(ChapterShelf.PrivateChapterNameBridge.live)
        people = PhonePeople(
            store: store,
            context: container.mainContext,
            avatars: avatars,
            authorNamesDefaults: authorNamesDefaults
        )
        let ownPreviewFetcher: (@Sendable (String) async -> URL?)? = sharing.map { controller in
            { @Sendable mediaID in
                let transport = await MainActor.run { controller.ownPreviewTransport }
                return await transport?.fetchPreview(mediaID: mediaID)
            }
        }
        thumbnails = PhoneThumbnails(
            store: store,
            context: container.mainContext,
            cache: thumbnailCache,
            fetchOwnPreview: ownPreviewFetcher
        )
        let reportSave: (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void = { [weak sharing] (saved: Set<SyncRecordKey>, deleted: Set<SyncRecordKey>) in
            sharing?.notePhoneSave(saved: saved, deleted: deleted)
        }
        actions = PhoneActions(
            store: store,
            context: container.mainContext,
            notes: notes,
            autosaveDelay: autosaveDelay,
            commentDraftsDefaults: commentDraftsDefaults,
            voiceAudioStore: voiceAudioStore,
            onLocalSave: reportSave
        )
        daily = Self.makeDailyStore(
            library: store, container: container, shelf: shelf, actions: actions, status: status, sharing: sharing,
            previews: dailyPreviews, pendingStoreURL: dailySendPendingStoreURL,
            defaults: dailyDefaults, dailyCirclesEnabled: dailyCirclesEnabled,
            onLocalSave: reportSave
        )
        exportService = PhoneExportService(container: container, store: store, shelf: shelf, thumbnails: thumbnails)
        wireSharingStatus()
    }
    #endif


    private func wireSharingStatus() {
        status.onRetryJoining = { [weak self] in await self?.retryJoining() }
        guard let sharing else { return }
        status.onUnsentChanges = { [weak sharing] in await sharing?.unsentChanges() ?? 0 }
        status.onLeave = { [weak self, weak sharing] sendingFirst in
            guard let self, let sharing, !self.isRunningSharingExit else { return }
            self.isRunningSharingExit = true
            defer { self.isRunningSharingExit = false }
            await sharing.leave(sendingFirst: sendingFirst)
            self.syncSharedChapterIDs()
            await self.shelf.refresh()
        }
        status.onStopSharing = { [weak self, weak sharing] in
            guard let self, let sharing, !self.isRunningSharingExit else { return }
            self.isRunningSharingExit = true
            defer { self.isRunningSharingExit = false }
            await sharing.stopSharing()
            self.syncSharedChapterIDs()
            await self.shelf.refresh()
        }
        status.onSetTripShared = { [weak self, weak sharing] tripID, shared in
            guard let self, let sharing, !self.isRunningSharingExit else { return }
            if !shared, !sharing.sharedTripIDs.contains(tripID) { return }
            sharing.setTrip(tripID, shared: shared)
            self.syncSharedChapterIDs()
        }
        status.onPrepareShareInvitation = { [weak self, weak sharing] tripIDs in
            guard let self, let sharing, !self.isRunningSharingExit else { return }
            _ = await sharing.invitationLink(tripIDs: tripIDs)
            self.syncSharedChapterIDs()
        }
        status.onPrepareShareInvitationItem = { [weak self, weak sharing] tripIDs in
            guard let self, let sharing, !self.isRunningSharingExit,
                  let link = await sharing.invitationLink(tripIDs: tripIDs) else { return nil }
            self.syncSharedChapterIDs()
            return PhoneShareInvitationPayload(link: link, tripIDs: tripIDs, isSimulatedForTesting: false)
        }
    }

    private static func makeDailyStore(
        library: LibraryStore, container: ModelContainer, shelf: ChapterShelf, actions: PhoneActions, status: PhoneStatus, sharing: SharingController?,
        previews: SharedPreviewFiles?, pendingStoreURL: URL? = nil, defaults: UserDefaults = .standard,
        dailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled },
        onLocalSave: @escaping (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void = { _, _ in }
    ) -> PhoneDailyStore {
        let store = PhoneDailyStore(
            container: container, shelf: shelf, previews: previews, defaults: defaults,
            sharingScope: { [weak sharing, weak shelf] in
                if let sharing { return .selectedTrips(sharing.effectiveSharedTripIDs) }
                return shelf?.sharedChapterIDs.map(SharingScope.selectedTrips) ?? .wholeLibrary
            },
            dailyCirclesEnabled: dailyCirclesEnabled,
            isAccountLocked: { [weak status] in status?.connection == .otherAccount },
            onLocalSave: onLocalSave
        )
        store.dailyMomentRevision = { [weak library] in library?.dailyMomentRevision ?? 0 }
        store.quickSend = PhoneDailyQuickSend(
            container: container, sharing: sharing, previews: previews,
            pendingStoreURL: pendingStoreURL,
            currentAccountMark: { PhoneAccount.lastSeen(in: defaults) },
            dailyCirclesEnabled: dailyCirclesEnabled,
            onMomentsChanged: { [weak store] in store?.refresh() }
        )
        actions.onUnsentWordsSettled = { [weak store] in store?.quickSend?.discardUnsentWords(draftIDs: $0) }
        return store
    }

    /// Opens what this launch asks for.
    static func open(_ launch: PhoneLaunch) async throws -> PhoneSession {
        switch launch.library {
        case .own:
            return try await openOwn(library: .live())
        case .inMemory:
            #if DEBUG
            return try openInMemory(scenario: launch.scenario, startsStore: !launch.isUnitTestHost)
            #else
            return try await openOwn(library: .live())
            #endif
        }
    }

    // MARK: The person's own library

    /// How long the first screen waits for iCloud to say who is signed in
    /// before the library opens as it is.
    static let accountWait: Duration = .seconds(1)
    /// How much longer it waits when the last account seen is not the
    /// library's (`LibraryOwnership.waitsLonger`).
    static let switchWait: Duration = .seconds(8)

    /// Uses `TranslationCache.shared` when opening the live library folder so
    /// `TranslationCoordinator`, `TranslationSyncBridge.shared`,
    /// `PartnerNotifier`, and `TranslationSearchFeeder.shared` share one L0
    /// in-memory cache and one observer bus; falls back to an isolated cache
    /// for temporary test library folders.
    static func resolveTranslationCache(
        forStoreFolder storeFolder: URL,
        liveDirectoryURL: URL = TranslationCache.liveDirectoryURL(),
        sharedCache: () -> TranslationCache = { .shared }
    ) -> TranslationCache {
        let requestedDirectory = TranslationCache.directoryURL(storeFolder: storeFolder).standardizedFileURL
        if requestedDirectory == liveDirectoryURL.standardizedFileURL {
            return sharedCache()
        }
        return TranslationCache(directoryURL: requestedDirectory)
    }

    /// Opens the library on this phone. Before it opens, a library iCloud
    /// says belongs to another account is moved aside and a new one starts;
    /// without an answer in time it opens as it is. Sharing connects only
    /// once iCloud confirms the library is the signed-in account's
    /// (`LibraryOwnership`). `lookUp` stands in for iCloud in tests.
    static func openOwn(
        library: PhoneLibrary,
        defaults: UserDefaults = .standard,
        lookUp: (@MainActor () async -> PhoneAccount.Check)? = nil,
        acceptShare: AcceptShare? = nil,
        shareInbox: ShareExtensionInbox? = nil,
        sharePreviews: SharedPreviewFiles? = nil,
        dailyCirclesEnabled: (@MainActor () -> Bool)? = nil,
        translationCacheDirectoryMatch: URL = TranslationCache.liveDirectoryURL(),
        sharedTranslationCache: () -> TranslationCache = { .shared },
        widgetSnapshotCoordinator: WidgetSnapshotCoordinator? = nil
    ) async throws -> PhoneSession {
        let widgetCoordinator = widgetSnapshotCoordinator ?? .shared
        let inbox = shareInbox ?? ShareExtensionInbox.live()
        inbox?.queue.invalidateContext()
        try library.prepare()
        let ask: @MainActor () async -> PhoneAccount.Check = lookUp ?? { await PhoneAccount.lookUp(defaults: defaults) }
        let lookup: Task<PhoneAccount.Check, Never> = Task { @MainActor in await ask() }
        let lastSeen: String? = PhoneAccount.lastSeen(in: defaults)
        let isKnownSameAccount: Bool = library.owner != nil && library.owner == lastSeen
        var answer: PhoneAccount.Check
        if isKnownSameAccount {
            // Daily same-account launch: open the local library right away
            // without blocking cold start on a 1s CloudKit round-trip.
            // `connectSharing(after: lookup)` verifies the account in parallel
            // and freezes sync at `.otherAccount` if another account answers.
            answer = .unknown
        } else {
            answer = await PhoneAccount.first(of: lookup, within: accountWait)
            if answer == .unknown, LibraryOwnership.waitsLonger(owner: library.owner, lastSeen: lastSeen) {
                answer = await PhoneAccount.first(of: lookup, within: switchWait)
            }
        }
        var account: String?
        if case .signedIn(let mark) = answer { account = mark }
        let decision: LibraryOwnership.Decision = LibraryOwnership.decide(owner: library.owner, account: account)
        if try library.apply(decision) != nil {
            widgetCoordinator.stop(clearSnapshot: true)
            MomentsLog.notice(.backup, "phone-library-moved-aside")
        }
        let container: ModelContainer = try library.open(notices: defaults)
        let translationSessionHost = TranslationSessionHostController()
        let translationCache = Self.resolveTranslationCache(
            forStoreFolder: library.folder,
            liveDirectoryURL: translationCacheDirectoryMatch,
            sharedCache: sharedTranslationCache
        )
        _ = translationCache.reconcileLibraryIdentity(storeFolder: library.folder, defaults: defaults)
        let translationCoordinator = TranslationCoordinator(
            engine: AppleTranslationEngine(hostBridge: translationSessionHost),
            cache: translationCache
        )
        // The phone's library starts empty: no decisions to bring over from
        // settings, and no words saved before memories existed.
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)
        let notes = PhotoNoteService()
        notes.loadPlaceFixes(context: container.mainContext)
        notes.start(context: container.mainContext)
        DrawnFilmDesk.openOwn(container: container, folder: library.folder)
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let sharing = SharingController()
        FriendChaptersHost.shared.attach(to: sharing)
        let network = NetworkWatch()
        network.start()
        let status = PhoneStatus(sharing: sharing, network: network)
        status.accountHint = PhoneSession.hint(answer)
        let avatarFiles = PersonAvatarFiles(folder: library.folder.appending(path: "PersonAvatars", directoryHint: .isDirectory))
        let resolvedDailyCirclesEnabled: @MainActor () -> Bool = dailyCirclesEnabled ?? { DailyCirclesFlag.isEnabled }
        let dailySendPendingURL = DailySendQueue.pendingStoreURL(
            accountFolder: library.folder.appending(path: "Sync", directoryHint: .isDirectory)
        )
        let resolvedVoiceAudioStore: VoiceAudioStore = library.folder.standardizedFileURL == MomentsPersistence.defaultStoreFolder().standardizedFileURL
            ? .shared : VoiceAudioStore(storeFolder: library.folder, platform: .iOS)
        #if DEBUG
        let session = PhoneSession(
            container: container,
            store: store,
            notes: notes,
            status: status,
            sharing: sharing,
            thumbnailCache: .shared,
            avatars: avatarFiles,
            authorNamesDefaults: defaults,
            commentDraftsDefaults: defaults,
            dailyPreviews: SharedPreviewFiles.standard,
            dailySendPendingStoreURL: dailySendPendingURL,
            dailyDefaults: defaults,
            dailyCirclesEnabled: resolvedDailyCirclesEnabled,
            translationSessionHost: translationSessionHost,
            translationCoordinator: translationCoordinator,
            voiceAudioStore: resolvedVoiceAudioStore,
            demo: nil
        )
        #else
        let session = PhoneSession(
            container: container,
            store: store,
            notes: notes,
            status: status,
            sharing: sharing,
            thumbnailCache: .shared,
            avatars: avatarFiles,
            authorNamesDefaults: defaults,
            commentDraftsDefaults: defaults,
            dailyPreviews: SharedPreviewFiles.standard,
            dailySendPendingStoreURL: dailySendPendingURL,
            dailyDefaults: defaults,
            dailyCirclesEnabled: resolvedDailyCirclesEnabled,
            translationSessionHost: translationSessionHost,
            translationCoordinator: translationCoordinator,
            voiceAudioStore: resolvedVoiceAudioStore
        )
        #endif
        session.library = library
        session.defaults = defaults
        session.notificationReplies = NotificationReplyInbox(library: library)
        session.shareInbox = inbox
        if inbox != nil {
            sharing.onInboxVerification = { [weak session] token in
                guard let session else { return }
                session.publishShareInboxContext()
                guard let identity = session.inboxIdentity, identity.share == "local" || token != nil else { return }
                Task { @MainActor [weak session] in
                    guard let session, session.inboxIdentity == identity else { return }
                    await session.drainVerifiedInbox()
                }
            }
        }
        session.sharePreviews = sharePreviews ?? SharedPreviewFiles.standard
        session.network = network
        session.lookUp = ask
        session.widgetSnapshotCoordinator = widgetCoordinator
        sharing.onForeignAccountDetected = { [weak session] foreignAccountID in
            session?.handleForeignAccountDetected(mark: PhoneAccount.mark(of: foreignAccountID))
        }
        if let acceptShare {
            session.acceptShare = acceptShare
            session.usesCustomAcceptor = true
        }
        session.syncSharedChapterIDs()
        if !store.isInitialLoadInProgress {
            session.people.refresh()
        }
        session.daily.refresh()
        session.connectSharing(after: lookup)
        return session
    }

    /// Connects sharing once the launch's question to iCloud is answered,
    /// and asks again when the account or the network changes while it
    /// could not connect (and when the app comes back to the front,
    /// `askAgain`).
    private func connectSharing(after lookup: Task<PhoneAccount.Check, Never>) {
        isAsking = true
        Task { @MainActor [weak self] in
            let check: PhoneAccount.Check = await lookup.value
            self?.answered(check)
        }
        accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] (_: Notification) in
            Task { @MainActor in self?.accountDidChange() }
        }
        network?.onReturn = { [weak self] in self?.askAgain() }
    }

    /// Responds to live `CKAccountChanged` notifications even after sharing
    /// has connected, so `PhoneAccount.lastSeenKey` stays accurate and a
    /// mid-session Apple Account switch immediately locks sync and freezes
    /// the open library at `.otherAccount`.
    func accountDidChange() {
        sharing?.invalidateInboxVerification()
        inboxNeedsAccountConfirmation = true
        shareInbox?.queue.invalidateContext()
        guard sharing != nil else { return }
        if status.connection != .connected {
            askAgain()
            return
        }
        guard !isAsking else {
            asksOnceMore = true
            return
        }
        isAsking = true
        let ask: @MainActor () async -> PhoneAccount.Check = self.lookUp
        Task { @MainActor [weak self] in
            let check: PhoneAccount.Check = await ask()
            self?.answered(check)
        }
    }

    /// True when this session belongs to the active account (not frozen at
    /// `.otherAccount` or locked after a foreign account switch) and may write
    /// snapshots into the shared App Group widget container.
    var allowsWidgetSnapshots: Bool {
        guard status.connection != .otherAccount, sharing?.lockedForAccountSwitch != true else { return false }
        if let owner = library?.owner, !owner.isEmpty,
           let lastSeen = PhoneAccount.lastSeen(in: defaults), !lastSeen.isEmpty,
           !LibraryOwnership.maySync(owner: owner, account: lastSeen) {
            return false
        }
        return true
    }

    /// Starts the shared widget snapshot coordinator for this session's store,
    /// or stops and clears snapshots when this session is locked to another account.
    func configureWidgetSnapshots() {
        guard allowsWidgetSnapshots else {
            widgetSnapshotCoordinator.stop(clearSnapshot: true)
            return
        }
        widgetSnapshotCoordinator.configure(container: container, authorNamesDefaults: defaults)
    }

    func requestWidgetSnapshotRefresh() {
        guard allowsWidgetSnapshots else {
            widgetSnapshotCoordinator.stop(clearSnapshot: true)
            return
        }
        widgetSnapshotCoordinator.requestRefresh()
    }

    @discardableResult
    func refreshWidgetSnapshotNow() async -> Bool {
        guard allowsWidgetSnapshots else {
            widgetSnapshotCoordinator.stop(clearSnapshot: true)
            return false
        }
        return await widgetSnapshotCoordinator.refreshNow()
    }

    /// Asks iCloud again while sharing is not connected: the account
    /// changing, the network returning, or the app coming back to the
    /// front, where a sign-in made in Settings meanwhile may not have
    /// reached it as `CKAccountChanged`.
    func askAgain() {
        if status.connection == .connected, inboxNeedsAccountConfirmation {
            accountDidChange()
            return
        }
        guard sharing != nil, status.connection != .connected else { return }
        guard !isAsking else {
            asksOnceMore = true
            return
        }
        isAsking = true
        let ask: @MainActor () async -> PhoneAccount.Check = self.lookUp
        Task { @MainActor [weak self] in
            let check: PhoneAccount.Check = await ask()
            self?.answered(check)
        }
    }

    private func answered(_ check: PhoneAccount.Check) {
        isAsking = false
        if status.connection == .connected {
            recheckConnectedAccount(check)
        } else {
            settle(check)
        }
        if asksOnceMore {
            asksOnceMore = false
            if status.connection == .connected {
                accountDidChange()
            } else {
                askAgain()
            }
        }
    }

    private func recheckConnectedAccount(_ check: PhoneAccount.Check) {
        switch check {
        case .signedIn(let mark):
            status.accountHint = .signedIn
            defaults.set(mark, forKey: PhoneAccount.lastSeenKey)
            if let library, !LibraryOwnership.maySync(owner: library.owner, account: mark) {
                handleForeignAccountDetected(mark: mark)
                if let sharing {
                    Task { @MainActor in
                        await sharing.lockForForeignAccountSwitch()
                    }
                }
            } else {
                inboxNeedsAccountConfirmation = false
                publishShareInboxContext()
                Task { @MainActor [weak self] in await self?.drainShareInbox() }
            }
        case .signedOut:
            shareInbox?.queue.invalidateContext()
            status.accountHint = .signedOut
        case .noICloudInThisBuild, .unknown:
            break
        }
    }

    /// Records a newly observed foreign account mark so the next launch
    /// extends its wait and safely moves the previous account's library aside,
    /// and freezes this session at `.otherAccount`.
    func handleForeignAccountDetected(mark: String) {
        defaults.set(mark, forKey: PhoneAccount.lastSeenKey)
        guard let library else { return }
        if !LibraryOwnership.maySync(owner: library.owner, account: mark) {
            if status.connection != .otherAccount {
                shareInbox?.queue.invalidateContext()
                status.connection = .otherAccount
                daily.lockForForeignAccountSwitch()
                if status.invitationState == .pending { status.invitationState = .idle }
                translationCoordinator.resetCache()
                TranslationSyncBridge.invalidateSharedForShareOrAccountReset()
                daily.quickSend?.clearForAccountSwitch()
                Task { await VoiceAudioStore.shared.configure() }
                MomentsLog.notice(.sharing, "phone-library-of-another-account")
            }
            widgetSnapshotCoordinator.stop(clearSnapshot: true)
        }
    }

    /// Sharing connects once and stays: when the account changes later, the
    /// sync engine stops and locks on a foreign account, and a launch that
    /// hears iCloud in time moves the library aside. Signed out, it waits for
    /// a sign-in (the account changing asks again), so the welcome gives way
    /// to the library without a relaunch.
    func settle(_ check: PhoneAccount.Check) {
        guard let sharing, let library, status.connection != .connected else { return }
        if sharing.lockedForAccountSwitch {
            if case .signedIn(let mark) = check {
                defaults.set(mark, forKey: PhoneAccount.lastSeenKey)
            }
            return
        }
        // An answer that says nothing keeps what the last one said.
        if check != .unknown {
            status.accountHint = Self.hint(check)
            inboxNeedsAccountConfirmation = false
        }
        switch check {
        case .noICloudInThisBuild:
            // Nothing can sync: sharing only says so.
            inboxLibraryGeneration = library.inboxGeneration(defaults: defaults)
            status.connection = .connected
            sharing.configure(container: container)
            drainPendingInvitation()
            publishShareInboxContext()
            Task { @MainActor [weak self] in
                await self?.drainShareInbox()
            }
        case .signedIn(let mark):
            defaults.set(mark, forKey: PhoneAccount.lastSeenKey)
            if library.owner == nil {
                do {
                    try library.mark(owner: mark)
                } catch {
                    MomentsLog.error(.backup, "phone-library-owner-not-marked", error: error)
                    return
                }
            }
            if LibraryOwnership.maySync(owner: library.owner, account: mark) {
                inboxLibraryGeneration = library.inboxGeneration(defaults: defaults)
                status.connection = .connected
                sharing.configure(container: container, expectedAccountMark: library.owner)
                drainPendingInvitation()
                publishShareInboxContext()
                Task { @MainActor [weak self] in
                    await self?.drainShareInbox()
                }
            } else {
                if status.connection != .otherAccount {
                    shareInbox?.queue.invalidateContext()
                    status.connection = .otherAccount
                    daily.lockForForeignAccountSwitch()
                    if status.invitationState == .pending { status.invitationState = .idle }
                    MomentsLog.notice(.sharing, "phone-library-of-another-account")
                }
                widgetSnapshotCoordinator.stop(clearSnapshot: true)
            }
        case .signedOut:
            // Another account's library stays aside from sync either way
            // until a launch moves it; signed out, the welcome shows.
            if status.connection == .otherAccount { status.connection = .unknown }
            // A library that never had an account is in no zone.
            if library.owner == nil { PhoneDeletions.remove(PhoneDeletions.open(in: container), in: container) }
        case .unknown:
            break
        }
    }

    // MARK: Accepting share invitations

    /// Accepts a CloudKit share invitation opened on this phone. If the
    /// iCloud account or initial share check is still running, holds the
    /// invitation until sharing connects so `SharingController.accept` never
    /// runs before `configure(container:)` or into another account's library.
    func acceptInvitation(_ invitation: ShareInvitation) {
        guard sharing != nil else { return }
        pendingInvitation = invitation
        lastInvitation = invitation
        if status.connection != .otherAccount, status.facts.account != .signedOut {
            status.invitationState = .pending
        }
        askAgain()
        drainPendingInvitation()
    }

    /// Retries accepting the last invitation after a failure.
    func retryJoining() async {
        if let lastInvitation {
            acceptInvitation(lastInvitation)
            await waitForInvitation()
        } else {
            await sharing?.retryJoining()
        }
    }

    /// Waits for any invitation acceptance currently running to finish.
    func waitForInvitation() async {
        while let task = acceptTask {
            await task.value
            if acceptTask == nil { break }
        }
    }

    /// Keeps `ChapterShelf.sharedChapterIDs` aligned with `moments-shared` so
    /// personal own-zone chapters stay unbadged while genuinely shared chapters
    /// keep the "Shared" glass mark. Demo sessions (`sharing == nil`) keep
    /// `sharedChapterIDs == nil` so every demo chapter shows as shared.
    func syncSharedChapterIDs() {
        guard sharing != nil else { return }
        let sharedIDs = status.sharedTripIDs
        if shelf.sharedChapterIDs != sharedIDs {
            shelf.sharedChapterIDs = sharedIDs
        } else {
            shelf.reapplyPrivateChapterNames()
        }
    }

    /// Clears the post-accept joining state once shared chapters have
    /// arrived and no sync pass is currently running.
    func noteChaptersLoaded() {
        publishShareInboxContext()
        guard case .awaitingFirstChapters = status.invitationState else { return }
        let isSyncing: Bool = sharing?.sync.isSyncing ?? false
        if shelf.mayHoldChapters && !isSyncing {
            status.invitationState = .idle
        }
    }

    /// True when this session owns the open library and is allowed to drain
    /// staged Share Extension batches into SwiftData.
    var canDrainShareInbox: Bool {
        guard !inboxNeedsAccountConfirmation, !isAsking, status.accountHint != .signedOut, status.connection != .otherAccount else { return false }
        if let sharing {
            guard !sharing.isExiting, !sharing.lockedForAccountSwitch, status.connection == .connected else { return false }
        }
        return true
    }

    private var inboxIdentity: ShareExtensionIdentity? {
        guard canDrainShareInbox, let generation = inboxLibraryGeneration else { return nil }
        let local = sharing?.phase == .notShared || sharing?.phase == .unavailable
        return ShareExtensionIdentity(library: generation, share: local ? "local" : sharing?.inboxShareGeneration)
    }

    /// Drains any pending batches staged by the iOS Share Extension into
    /// SwiftData, scrubbed previews and daily sync.
    @discardableResult
    func drainShareInbox() async -> ShareExtensionDrainResult {
        guard canDrainShareInbox, shareInbox != nil else { return ShareExtensionDrainResult() }
        sharing?.requestInboxVerification()
        // A private save needs only a verified library. Partner-bound work
        // resumes from the verification callback, even without a mounted view.
        return await drainVerifiedInbox(privateOnly: true)
    }

    /// Called by the Recent banner. The inbox's existing identity gate remains
    /// authoritative, so a batch that is still ineligible stays on disk.
    func importHeldShareBatches() async {
        guard canDrainShareInbox else { return }
        sharing?.requestInboxVerification()
        _ = await drainVerifiedInbox()
        refreshHeldShareBatches()
    }

    func refreshHeldShareBatches() {
        shareInbox?.refreshHeldBatches(currentIdentity: inboxIdentity)
    }

    func discardHeldShareBatches(ids: Set<String>) {
        shareInbox?.discardHeldBatches(ids: ids, currentIdentity: inboxIdentity)
    }

    @discardableResult
    private func drainVerifiedInbox(privateOnly: Bool = false) async -> ShareExtensionDrainResult {
        guard canDrainShareInbox, let shareInbox, let previews = sharePreviews else {
            return ShareExtensionDrainResult()
        }
        let myName = AuthorNames.label(
            isOwn: true,
            myName: defaults.string(forKey: AuthorNames.myNameKey) ?? "",
            partnerName: ""
        )
        let result = await shareInbox.drain(
            currentIdentity: {
                guard let identity = self.inboxIdentity else { return nil }
                return privateOnly && identity.share != "local" ? .init(library: identity.library, share: nil) : identity
            },
            container: container,
            previews: previews,
            sharing: sharing,
            authorDisplayName: myName
        )
        shareInbox.refreshHeldBatches(currentIdentity: inboxIdentity)
        if result.didImportAnything {
            daily.refresh()
            await shelf.refresh()
        }
        return result
    }

    /// Publishes lightweight chapter summaries into the App Group inbox so the
    /// Share Extension can show chapters without opening SwiftData.
    func publishShareInboxContext() {
        let identity = inboxIdentity
        shareInbox?.refreshHeldBatches(currentIdentity: identity)
        guard let identity else { return }
        let partnerName = defaults.string(forKey: AuthorNames.partnerNameKey) ?? ""
        shareInbox?.publishContextSnapshot(identity: identity, chapters: shelf.cards, partnerDisplayName: partnerName)
    }

    private func drainPendingInvitation() {
        guard let sharing, status.connection == .connected, pendingInvitation != nil, !isAcceptingInvitation else { return }
        isAcceptingInvitation = true
        acceptTask = Task { @MainActor [weak self] in
            defer {
                self?.isAcceptingInvitation = false
                self?.acceptTask = nil
            }
            guard let self else { return }
            while let invitation = self.pendingInvitation {
                if !self.usesCustomAcceptor {
                    let ready: Bool = await self.waitForInitialShareCheck(sharing: sharing)
                    guard ready else {
                        self.pendingInvitation = nil
                        self.status.invitationState = .idle
                        return
                    }
                    if sharing.phase == .unavailable {
                        self.pendingInvitation = nil
                        self.status.invitationState = .idle
                        return
                    }
                    if sharing.phase == .signedOut {
                        self.status.invitationState = .idle
                        return
                    }
                }
                self.pendingInvitation = nil
                self.lastInvitation = invitation
                self.status.invitationState = .inProgress
                let syncBefore: Date? = sharing.sync.lastSync
                let outcome: AcceptOutcome = await self.acceptShare(invitation, sharing)
                switch outcome {
                case .accepted:
                    self.status.invitationState = .awaitingFirstChapters(syncBefore: syncBefore)
                case .failed(let reason):
                    self.status.invitationState = .failed(reason)
                case .unavailable:
                    self.status.invitationState = .idle
                case .handedOn:
                    // Try Again after a failed partner link must not open this one.
                    self.lastInvitation = nil
                    self.status.invitationState = .idle
                }
            }
        }
    }

    /// Waits for `SharingController.configure(container:)`'s initial
    /// `refresh()` to finish so `accept` never races with it.
    private func waitForInitialShareCheck(sharing: SharingController, limit: Duration = .seconds(30)) async -> Bool {
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        while clock.now < deadline, sharing.phase == .checking && sharing.lastErrorCode == nil && sharing.accountProblem == nil {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return false
            }
        }
        return true
    }

    static func outcome(of route: SharingController.AcceptRouteOutcome?, sharing: SharingController) -> AcceptOutcome {
        switch route {
        case .ownInvitation?, .refusedWhileOwner?:
            // Nothing to join or to wait for. Why a link was refused is told by
            // `sharing.joining` alone, which ends with the own share.
            return .unavailable
        case .handedToFriends?:
            return .handedOn
        default:
            if case .failed(let reason) = sharing.joining { return .failed(reason) }
            return sharing.phase == .unavailable ? .unavailable : .accepted
        }
    }

    private static func acceptWithSharing(_ invitation: ShareInvitation, sharing: SharingController) async -> AcceptOutcome {
        switch invitation {
        case .cloudKit(let metadata):
            guard sharing.phase != .unavailable else { return .unavailable }
            return outcome(of: await sharing.accept(metadata), sharing: sharing)
        #if DEBUG
        case .synthetic:
            return .unavailable
        #endif
        }
    }

    // MARK: In the background, and notifications

    /// Has one sync pass run and waits for it, up to `limit`: what a
    /// background refresh or a launch for iCloud's push has time for. A
    /// launch made for it may still be asking iCloud or reading its share,
    /// so it waits for that first. The pass is asked for the way a save
    /// asks (`scheduleSync`), so a full iCloud's back-off holds, and
    /// callers at the same time get one pass. `readsZone`: also read the
    /// zone directly, as Sync now does. The engine's own fetch asks the
    /// server nothing unless a push came, and a refresh runs because no
    /// push may have come. False at once when nothing is shared here, the
    /// phone is offline or sharing could not be read; false when the pass
    /// did not end in time or the task was cancelled (the system's time
    /// ran out).
    @discardableResult
    func syncOnce(within limit: Duration, readsZone: Bool = false) async -> Bool {
        guard let sharing, network?.isOnline != false else { return false }
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        while clock.now < deadline, isAsking || (status.connection == .connected && sharing.phase == .checking && sharing.lastErrorCode == nil) {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return false
            }
        }
        guard status.connection == .connected, clock.now < deadline else { return false }
        switch sharing.phase {
        case .shared, .invited: break
        case .notShared:
            guard sharing.isOwnZoneActive else { return false }
        case .unavailable, .checking, .signedOut: return false
        }
        return await Self.runSyncPass(
            within: deadline - clock.now,
            readsZone: readsZone,
            start: { sharing.scheduleSync(readZone: readsZone) },
            passes: { (started: sharing.syncPassesStarted, ended: sharing.syncPassesEnded, lastRan: sharing.lastSyncPassRan) },
            readZoneAfterPass: { await sharing.appBecameActive() }
        )
    }

    /// Runs one sync pass and requires an active engine to have run it (an
    /// immediate no-engine return from `syncNow` does not count as a finished
    /// pass). When `readsZone` is true and time remains, asks the engine to
    /// read the zone directly once more after the pass: on a cold launch the
    /// engine's startup fetch can cause the pre-pass direct read to skip
    /// without consuming the rate-limit gate, whereas a warm refresh that
    /// already read the zone returns at once from the gate.
    static func runSyncPass(
        within limit: Duration,
        poll: Duration = .milliseconds(100),
        readsZone: Bool,
        start: () -> Bool,
        passes: () -> (started: Int, ended: Int, lastRan: Bool),
        readZoneAfterPass: @MainActor () async -> Void
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        let ran: Bool = await waitForPass(
            within: limit,
            poll: poll,
            start: start,
            passes: passes
        )
        if ran, readsZone, clock.now < deadline, !Task.isCancelled {
            await readZoneAfterPass()
        }
        return ran
    }

    /// Like `waitForPass`, also checking that the finished pass actually ran
    /// on an active engine (`lastRan == true`) rather than returning at once
    /// with no engine.
    static func waitForPass(
        within limit: Duration,
        poll: Duration = .milliseconds(100),
        start: () -> Bool,
        passes: () -> (started: Int, ended: Int, lastRan: Bool)
    ) async -> Bool {
        let ended: Bool = await waitForPass(
            within: limit,
            poll: poll,
            start: start,
            passes: {
                let current = passes()
                return (started: current.started, ended: current.ended)
            }
        )
        return ended && passes().lastRan
    }

    /// Asks for a pass and waits until it has ended. Passes run one after
    /// another and are numbered as they start, so the one asked for (or a
    /// later one it was folded into) is past every pass started before the
    /// ask: it has ended once that many and one more have. False when
    /// there is nothing to sync with, `limit` passed or the task was
    /// cancelled.
    static func waitForPass(
        within limit: Duration,
        poll: Duration = .milliseconds(100),
        start: () -> Bool,
        passes: () -> (started: Int, ended: Int)
    ) async -> Bool {
        let target: Int = passes().started + 1
        guard start() else { return false }
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now + limit
        while passes().ended < target {
            guard clock.now < deadline else { return false }
            do {
                try await Task.sleep(for: poll)
            } catch {
                return false
            }
        }
        return true
    }

    /// Asks once to send notifications, when the first shared chapter is
    /// here (`PhoneStatusRule.asksForNotifications`); the system shows its
    /// question only while the answer is undecided. Only the person's own
    /// library asks: the demo states and tests never put the question up.
    func askForNotificationsIfUndecided() async {
        guard sharing != nil else { return }
        let center: UNUserNotificationCenter = .current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        do {
            let granted: Bool = try await center.requestAuthorization(options: [.alert, .sound])
            MomentsLog.notice(.sharing, granted ? "phone-notifications-allowed" : "phone-notifications-declined")
        } catch {
            MomentsLog.error(.sharing, "phone-notifications-not-asked", error: error)
        }
    }

    /// How the account shows while sharing has not read it: a phone iCloud
    /// could not answer for shows its library.
    static func hint(_ check: PhoneAccount.Check) -> SyncStatusFacts.Account {
        switch check {
        case .noICloudInThisBuild: .unavailableInThisBuild
        case .signedOut: .signedOut
        case .signedIn, .unknown: .signedIn
        }
    }

    // MARK: Demo states and tests

    #if DEBUG
    /// An in-memory library: empty for the unit-test host, else seeded for
    /// `scenario` from the synthetic demo data. Nothing here reaches iCloud
    /// or the phone's own library.
    static func openInMemory(
        scenario: DemoScenario?,
        startsStore: Bool = true,
        notes: PhotoNoteService? = nil,
        autosaveDelay: Duration = PhoneActions.defaultAutosaveDelay,
        onLocalSave: ((Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void)? = nil,
        dailyPreviews: SharedPreviewFiles? = nil,
        dailyDefaults: UserDefaults? = nil,
        dailyCirclesEnabled: (@MainActor () -> Bool)? = nil
    ) throws -> PhoneSession {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        LibraryDecisions.shared.configure(container: container, importingFrom: nil)
        let isDailyEnabled: @MainActor () -> Bool = dailyCirclesEnabled ?? { DailyCirclesFlag.isEnabled }
        let arguments = ProcessInfo.processInfo.arguments
        let resolvedDailyDefaults: UserDefaults = dailyDefaults
            ?? UserDefaults(suiteName: "moments.inMemory.daily.\(UUID().uuidString)")
            ?? .standard
        var resolvedDailyPreviews: SharedPreviewFiles? = dailyPreviews
        var demo: DemoSeeder.SharedChapters?
        if let scenario, scenario.hasChapters {
            demo = try DemoSeeder.seedSharedChapters(
                context: container.mainContext,
                unsent: scenario.unsentMemories,
                dailyCirclesEnabled: isDailyEnabled()
            )
            if isDailyEnabled() && arguments.contains("-MomentsDailyFeedDemo") {
                let previewStore: SharedPreviewFiles = resolvedDailyPreviews ?? {
                    let dir = FileManager.default.temporaryDirectory
                        .appending(path: "MomentsPhone-UITest-DailyPreviews", directoryHint: .isDirectory)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    return SharedPreviewFiles(folder: dir)
                }()
                resolvedDailyPreviews = previewStore
                try Self.seedDailyFeedDemo(context: container.mainContext, previews: previewStore)
            }
            if let bulk = DemoSeeder.requestedBulkPhotos(in: arguments) {
                try DemoSeeder.seedBulkPhotos(context: container.mainContext, count: bulk)
            }
        }
        // Demo memories never go to a model unless a test supplies its own
        // (or UI tests pass `-MomentsPhoneTestAI <mode>` for synthetic states).
        let noteService: PhotoNoteService = notes ?? Self.makeDebugNoteService(arguments: ProcessInfo.processInfo.arguments)
        noteService.loadPlaceFixes(context: container.mainContext)
        let sharingDemoMode: String? = Self.requestedSharingDemoMode(in: arguments)
        if sharingDemoMode == "ownerMixedChapters", let partnerTripID = demo?.chapterIDs.last {
            let items = try container.mainContext.fetch(FetchDescriptor<MediaItem>())
            for item in items where (item.trip?.id ?? item.tripID) == partnerTripID {
                item.ownerAccountID = DemoSeeder.demoPartnerAccountID
            }
            try container.mainContext.save()
        }
        let store = LibraryStore()
        if startsStore { store.start(context: container.mainContext) }
        let facts: SyncStatusFacts = scenario?.facts ?? SyncStatusFacts(account: .unavailableInThisBuild)
        let initialSync: Bool? = arguments.contains("-MomentsPhoneDebugInitialSync") ? true : nil
        let status = PhoneStatus(
            fixed: facts,
            unsentMemoryIDs: Set(demo?.unsentMemoryIDs ?? []),
            unsentCommentIDs: demo?.unsentMemoryIDs.isEmpty == false ? ["demo-comment-2"] : [],
            ownZoneActive: sharingDemoMode == "ownerSharing"
                || sharingDemoMode == "ownerPartialSharing"
                || sharingDemoMode == "ownerMixedChapters"
                || sharingDemoMode == "invitedWaiting"
                || sharingDemoMode == "notSharedOwnChapters",
            initialSyncInProgress: initialSync
        )
        let cache = ThumbnailCache(directory: nil, photos: nil)
        DrawnFilmTrial.openDeskIfAsked(container: container, thumbnails: cache)
        FriendChaptersDemo.startIfAsked()
        let translationSessionHost = TranslationSessionHostController()
        let translationCoordinator: TranslationCoordinator
        if arguments.contains("-MomentsPhoneUITestTranslation") {
            let isolatedTranslationCache = TranslationCache(
                directoryURL: FileManager.default.temporaryDirectory
                    .appending(path: "MomentsPhone-UITest-Translation", directoryHint: .isDirectory)
            )
            isolatedTranslationCache.clearAll()
            try Self.seedTranslationSamples(context: container.mainContext)
            if startsStore { store.start(context: container.mainContext) }
            let missingPack = arguments.contains("-MomentsPhoneUITestTranslationMissingPack")
            let stubEngine = PhoneUITestTranslationEngine(missingPack: missingPack)
            translationCoordinator = TranslationCoordinator(
                engine: stubEngine,
                cache: isolatedTranslationCache,
                languagePackPreparer: { _, _ in stubEngine.markInstalled() },
                cloudEngineProvider: { PhoneIsolatedUnavailableCloudEngine() },
                transitionGate: nil
            )
        } else {
            // Non-translation UI tests and unit-test hosts MUST NEVER construct
            // a live `AppleTranslationEngine` or `CloudAITranslationEngine`, nor
            // leak per-launch UUID cache folders under /tmp.
            let noOpCache = TranslationCache(
                directoryURL: FileManager.default.temporaryDirectory
                    .appending(path: "MomentsPhone-NoOp-Translation", directoryHint: .isDirectory)
            )
            translationCoordinator = TranslationCoordinator(
                engine: PhoneUITestNoOpTranslationEngine(),
                cache: noOpCache,
                cloudEngineProvider: { PhoneIsolatedUnavailableCloudEngine() },
                transitionGate: nil
            )
        }
        if arguments.contains("-MomentsPhoneUITestPersonBindings") {
            try Self.seedPersonBindingSamples(context: container.mainContext, includeDailyBindings: isDailyEnabled())
        }
        let voiceTempDir = FileManager.default.temporaryDirectory.appending(path: "MomentsPhone-UITest-Voice", directoryHint: .isDirectory)
        let uiVoiceStore = VoiceAudioStore(storeFolder: voiceTempDir, platform: .iOS)
        let uiVoiceRecorder = VoiceRecorder(
            backend: PhoneUITestVoiceRecordingBackend(),
            stagingDirectory: voiceTempDir.appending(path: "Staging", directoryHint: .isDirectory),
            meterIntervalSeconds: 0.1, observeSystemInterruptions: false
        )
        let uiVoicePlayer = VoicePlayer(backend: PhoneUITestVoicePlaybackBackend())
        let uiVoiceTranscriber = VoiceTranscriber(backend: PhoneUITestVoiceTranscriptionBackend())
        if VoiceMemoriesFlag.isEnabled && arguments.contains("-MomentsUITestVoiceSeed") {
            try Self.seedVoiceMemorySamples(context: container.mainContext, voiceRoot: uiVoiceStore.rootFolder)
        }
        let session = PhoneSession(
            container: container,
            store: store,
            notes: noteService,
            status: status,
            sharing: nil,
            thumbnailCache: cache,
            autosaveDelay: autosaveDelay,
            onLocalSave: onLocalSave,
            dailyPreviews: resolvedDailyPreviews,
            dailyDefaults: resolvedDailyDefaults,
            dailyCirclesEnabled: isDailyEnabled,
            translationSessionHost: translationSessionHost,
            translationCoordinator: translationCoordinator,
            voiceAudioStore: uiVoiceStore,
            voiceRecorder: uiVoiceRecorder,
            voicePlayer: uiVoicePlayer,
            voiceTranscriber: uiVoiceTranscriber,
            voiceMicPermission: .alwaysGranted,
            demo: demo
        )
        if arguments.contains("-MomentsPhoneUITestPartnerAlias") {
            let receivedTripIDs = Set(demo?.chapterIDs ?? [])
            if let aliasIdx = arguments.firstIndex(of: "-MomentsPhoneUITestPartnerAliasSeed"),
               arguments.indices.contains(aliasIdx + 2) {
                let tripID = arguments[aliasIdx + 1]
                let seededAlias = arguments[aliasIdx + 2]
                if let encoded = try? CrossDeviceSyncKeys.setPrivateChapterName(
                    seededAlias, for: tripID, viewerIsOwner: false, in: container.mainContext
                ) {
                    _ = container.mainContext.saveOrReport()
                    LibraryDecisions.shared.applyPersistedValue(
                        encoded, forKey: CrossDeviceSyncKeys.privateChapterNamesKey,
                        container: container, postNotification: false
                    )
                }
            }
            session.shelf.privateChapterNames = ChapterShelf.PrivateChapterNameBridge(
                canSetAlias: { tripID in receivedTripIDs.contains(tripID) },
                ledger: { CrossDeviceSyncKeys.loadPrivateChapterNames(in: ModelContext(container)) },
                setAlias: { alias, tripID, realName in
                    guard receivedTripIDs.contains(tripID) else { return false }
                    let ctx = ModelContext(container)
                    guard let encoded = try? CrossDeviceSyncKeys.setPrivateChapterName(
                        alias, for: tripID, realName: realName, viewerIsOwner: false, in: ctx
                    ), ctx.saveOrReport() else { return false }
                    LibraryDecisions.shared.applyPersistedValue(
                        encoded, forKey: CrossDeviceSyncKeys.privateChapterNamesKey,
                        container: container, postNotification: true
                    )
                    return true
                }
            )
        }
        if let sharingDemoMode {
            Self.configureSharingDemo(mode: sharingDemoMode, session: session, chapterIDs: demo?.chapterIDs ?? [])
        }
        if arguments.contains("-MomentsPhoneHeldShareInboxUITest") {
            let root = FileManager.default.temporaryDirectory.appending(
                path: "MomentsPhone-UITest-HeldInbox-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory
            )
            try? FileManager.default.removeItem(at: root)
            let inbox = ShareExtensionInbox(rootURL: root)
            _ = try? inbox.queue.stageBatch(
                identity: ShareExtensionIdentity(library: "previous-test-library", share: "previous-test-share"),
                id: "held-ui-test-batch", destination: .onlyMe, memoryText: "Synthetic held photo",
                images: [ShareExtensionStagedImage(jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]))]
            )
            session.shareInbox = inbox
            session.refreshHeldShareBatches()
        }
        if startsStore {
            if arguments.contains("-MomentsPhoneUITestPersonBindings") {
                session.people.refresh()
            }
            session.daily.refresh()
        }
        return session
    }

    static let sharingDemoLaunchArgument = "-MomentsPhoneSharingDemo"

    static func requestedSharingDemoMode(in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: sharingDemoLaunchArgument), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    static func configureSharingDemo(mode: String, session: PhoneSession, chapterIDs: [String]) {
        let status = session.status
        let allIDs = Set(chapterIDs)
        let config: (SyncStatusFacts, PhoneSharingManageModel.Role, Date?, Set<String>)? = switch mode {
        case "notSharedOwnChapters": (SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true), .none, nil, [])
        // An invitation being accepted: the phone has no role yet, but must not start a share of its own.
        case "notSharedJoining": (SyncStatusFacts(account: .signedIn, sharing: .joining, isOnline: true), .none, nil, [])
        case "ownerSharing": (SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true), .owner, Date(timeIntervalSince1970: 1_778_000_000), allIDs)
        case "ownerPartialSharing": (SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true), .owner, Date(timeIntervalSince1970: 1_778_000_000), Set(chapterIDs.prefix(2)))
        case "ownerMixedChapters": (SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true), .owner, Date(timeIntervalSince1970: 1_778_000_000), Set(chapterIDs.prefix(1)))
        case "invitedWaiting", "invitationCard": (SyncStatusFacts(account: .signedIn, sharing: .invited, isOnline: true), .owner, nil, Set(chapterIDs.prefix(2)))
        case "partnerOfflineUnsent": (SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: false, unsent: 3), .partner, nil, allIDs)
        case "partnerUnsent": (SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, unsent: 3), .partner, nil, allIDs)
        case "partnerClean": (SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: true, unsent: 0), .partner, nil, allIDs)
        default: nil
        }
        guard let (facts, role, joinedAt, ids) = config else { return }
        status.updateFixedSharing(facts: facts, role: role, partnerJoinedAt: .some(joinedAt), sharedTripIDs: ids)
        if mode == "invitationCard", let link = URL(string: "https://example.invalid/share/synthetic") {
            status.pendingInvitation = PhoneShareInvitationPayload(link: link, tripIDs: ids, card: InvitationCard.picture(for: link))
        }
        if mode == "notSharedJoining" { status.invitationState = .inProgress }
        session.shelf.sharedChapterIDs = ids
        status.onUnsentChanges = { [weak status] in status?.facts.unsent ?? 0 }
        status.onSetTripShared = { [weak session, weak status] tripID, shared in
            guard let session, let status else { return }
            var updated = status.sharedTripIDs
            if shared { updated.insert(tripID) } else { updated.remove(tripID) }
            status.updateFixedSharing(sharedTripIDs: updated)
            session.shelf.sharedChapterIDs = updated
            Task { @MainActor in await session.shelf.refresh() }
        }
        let exitHandler: @MainActor (String) async -> Void = { [weak session, weak status] offlineMessage in
            guard let session, let status else { return }
            guard status.facts.isOnline else {
                status.updateFixedSharing(exitProblem: .some(.offline), lastSharingError: .some(offlineMessage))
                return
            }
            status.updateFixedSharing(
                facts: SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: true),
                role: PhoneSharingManageModel.Role.none, partnerJoinedAt: .some(nil), sharedTripIDs: [],
                exitProblem: .some(nil), lastSharingError: .some(nil)
            )
            session.shelf.sharedChapterIDs = []
            await session.shelf.refresh()
        }
        status.onStopSharing = { await exitHandler(String(localized: "You need to be online to stop sharing")) }
        status.onLeave = { _ in await exitHandler(String(localized: "You need to be online to leave the share")) }
        status.onPrepareShareInvitationItem = { [weak session, weak status] tripIDs in
            guard let session, let status else { return nil }
            // Reports the IDs it was handed, so tests see what the page asked for.
            if status.facts.sharing == .none {
                status.updateFixedSharing(
                    facts: SyncStatusFacts(account: .signedIn, sharing: .invited, isOnline: status.facts.isOnline),
                    role: .owner, partnerJoinedAt: .some(nil), sharedTripIDs: tripIDs,
                    exitProblem: .some(nil), lastSharingError: .some(nil)
                )
                session.shelf.sharedChapterIDs = tripIDs
                await session.shelf.refresh()
            }
            return PhoneShareInvitationPayload(link: nil, tripIDs: tripIDs, isSimulatedForTesting: true)
        }
    }

    private static func seedPersonBindingSamples(context: ModelContext, includeDailyBindings: Bool) throws {
        if try context.fetch(FetchDescriptor<Person>()).isEmpty {
            let items = try context.fetch(FetchDescriptor<MediaItem>(sortBy: [SortDescriptor(\.id)]))
            for (index, spec) in [("demo-person-me", "Taylor"), ("demo-person-alex", "Alex"), ("demo-person-sam", "Sam"), ("demo-person-robin", "Robin")].enumerated() {
                context.insert(Person(id: spec.0, name: spec.1))
                if index < items.count {
                    context.insert(FaceObservation(id: "demo-binding-face-\(index + 1)", mediaID: items[index].id, rect: (0.35, 0.3, 0.3, 0.3), embedding: Data(), cropData: Data(), quality: 1, personID: spec.0, confirmed: true))
                }
            }
        }
        let relationMap: [String: String] = [
            "demo-person-me": PersonRelation.kind(.me).storedValue,
            "demo-person-alex": PersonRelation.kind(.partner).storedValue,
            "demo-person-sam": PersonRelation.kind(.friend).storedValue,
            "demo-person-robin": PersonRelation.kind(.mother).storedValue,
        ]
        if let encoded = LibraryDecisions.encode(relationMap) {
            let relKey = PeopleDecisionKeys.relations
            var d = FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == relKey }); d.fetchLimit = 1
            if let existing = try context.fetch(d).first { existing.value = encoded; existing.updatedAt = .now }
            else { context.insert(LocalDecision(key: relKey, value: encoded, updatedAt: .now)) }
        }
        if includeDailyBindings {
            let existingCircles = Set(try context.fetch(FetchDescriptor<DailyCircle>()).map(\.id))
            for (id, name) in [("demo-circle-friends", "Friends"), ("demo-circle-family", "Family")] where !existingCircles.contains(id) {
                context.insert(DailyCircle(id: id, zoneName: "moments-circle-\(id)", name: name, kind: .group))
            }
            let relations = PersonRelations(stored: relationMap), now = Date(timeIntervalSince1970: 1_750_000_000)
            var initial = try PersonRecipientBindings().setting(.partner, autoSend: true, for: "demo-person-alex", relation: relations.relation(of: "demo-person-alex"), updatedAt: now)
            initial = try initial.setting(.circle("demo-circle-friends"), autoSend: false, for: "demo-person-sam", relation: relations.relation(of: "demo-person-sam"), updatedAt: now)
            PersonBindingStore.write(initial, in: context, now: now)
        }
        try context.save()
        LibraryDecisions.shared.applyPersistedValue(relationMap, forKey: PeopleDecisionKeys.relations, container: context.container)
    }

    private static func seedVoiceMemorySamples(context: ModelContext, voiceRoot: URL) throws {
        TestDataIsolationGuard.assertSafeFileURL(voiceRoot, purpose: "PhoneSession.seedVoice")
        let tempM4A = FileManager.default.temporaryDirectory.appending(path: "MomentsPhone-UITest-Voice-Seed.m4a")
        let data = try PhoneUITestVoiceRecordingBackend.writeSyntheticM4A(to: tempM4A)
        defer { try? FileManager.default.removeItem(at: tempM4A) }
        let sha = VoiceMemoryRules.sha256Hex(of: data)
        let bins = WaveformBins.normalize(samples: (0..<48).map { Float(0.25 + 0.65 * abs(sin(Double($0) * 0.45))) })
        let now = Date()
        let samples: [(String, String, Bool, Double, String?, String?, TimeInterval)] = [
            ("demo-voice-D0017-partner", "D0017", false, 27, "Evening breeze by the river and warm lights along the bridge.", "en-US", -720),
            ("demo-voice-D0017-me", "D0017", true, 38, "Sweet roasted chestnuts in the evening air.", "en-US", -360),
            ("demo-voice-D0029-me", "D0029", true, 38, "Golden light across the old bridge.", "en-US", -540),
            ("demo-voice-D0029-partner", "D0029", false, 27, "We stayed until the lanterns came on.", "en-US", -300),
            ("demo-voice-D0032-partner", "D0032", false, 21, "Secret partner voice note under blind box.", "en-US", -180),
        ]
        for (id, mediaID, isOwn, dur, text, loc, offset) in samples {
            _ = try VoiceAudioStore.storeSyncedAudio(from: tempM4A, voiceID: id, bucket: isOwn ? .own : .cache, durationSeconds: dur, expectedSHA256: sha, in: voiceRoot, platform: .iOS)
            let created = now.addingTimeInterval(offset)
            context.insert(VoiceMemory(
                id: id, mediaID: mediaID, authorAccountID: isOwn ? MomentsAccount.localID : DemoSeeder.demoPartnerAccountID,
                durationSeconds: dur, byteCount: data.count, audioSHA256: sha, waveformBins: bins,
                transcript: text, transcriptLocale: loc, transcriptStatusRaw: VoiceTranscriptState.ready.rawValue,
                createdAt: created, updatedAt: created
            ))
        }
        try context.save()
    }

    private static func seedTranslationSamples(context: ModelContext) throws {
        let trips: [Trip] = try context.fetch(FetchDescriptor<Trip>())
        guard let trip = trips.first(where: { $0.id == "journeyB" }) ?? trips.first else {
            return
        }
        trip.overrideName = "Herbst in Kyoto"
        trip.updatedBy = DemoSeeder.demoPartnerAccountID

        let tripID = trip.id
        let items: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>())
            .filter { $0.tripID == tripID }
            .sorted { ($0.captureDate ?? .distantPast, $0.id) < ($1.captureDate ?? .distantPast, $1.id) }
        guard let item0 = items.first else {
            try context.save()
            return
        }

        for existing in item0.memories {
            context.delete(existing)
        }

        let now = Date()
        let partnerMemory = Memory(
            id: "translation-sample-partner-0",
            text: "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.",
            author: .partner,
            authorAccountID: DemoSeeder.demoPartnerAccountID,
            updatedBy: DemoSeeder.demoPartnerAccountID,
            mediaItem: item0
        )
        partnerMemory.createdAt = now
        partnerMemory.updatedAt = now
        context.insert(partnerMemory)

        let partnerComment = Comment(
            id: "translation-sample-comment-0",
            memoryID: partnerMemory.id,
            text: "Nächsten Herbst kommen wir wieder und essen Udon an der Ecke.",
            authorAccountID: DemoSeeder.demoPartnerAccountID
        )
        partnerComment.createdAt = now.addingTimeInterval(30)
        partnerComment.updatedAt = now.addingTimeInterval(30)
        context.insert(partnerComment)

        let ownMemory = Memory(
            id: "translation-sample-own-0",
            text: "Best hot cocoa by the river!",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: item0
        )
        ownMemory.createdAt = now.addingTimeInterval(-60)
        ownMemory.updatedAt = now.addingTimeInterval(-60)
        context.insert(ownMemory)

        let tripMemory = CollectionMemory(
            id: "translation-sample-trip-0",
            scope: .trip,
            scopeKey: tripID,
            text: "Fünf ganze Tage kaum aufs Handy geschaut, nur am Fluss spazieren und heiße Nudelsuppe essen.",
            authorAccountID: DemoSeeder.demoPartnerAccountID
        )
        context.insert(tripMemory)

        try context.save()
    }

    /// Seeds synthetic multi-circle partner and friend daily moments (+ temp-dir
    /// synthetic previews) for Daily feed UI tests and tour captures.
    private static func seedDailyFeedDemo(context: ModelContext, previews: SharedPreviewFiles) throws {
        let now = Date(), friendsCircleID = "demo-circle-friends", partnerMomentID = "demo-daily-partner-1", friendMomentID = "demo-daily-friend-1"
        if try SyncModelCoding.find(DailyCircle.self, #Predicate { $0.id == friendsCircleID }, in: context) == nil {
            context.insert(DailyCircle(
                id: friendsCircleID, zoneName: "moments-circle-\(friendsCircleID)", name: "Good Friends",
                kind: .group, ownerAccountID: MomentsAccount.localID,
                createdAt: now.addingTimeInterval(-86_400), updatedAt: now.addingTimeInterval(-3_600)
            ))
        }
        if try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == partnerMomentID }, in: context) == nil {
            let posted = now.addingTimeInterval(-720)
            context.insert(DailyMoment(
                id: partnerMomentID, circleID: SyncModelCoding.coupleCircleID, authorAccountID: DemoSeeder.demoPartnerAccountID,
                authorDisplayName: "Lina", captureDate: posted, createdAt: posted, updatedAt: posted, mediaKind: .photo,
                placeName: "Harbor walk",
                remarkText: "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.",
                aiPlaceName: "Harbor overlook"
            ))
            context.insert(DailyReply(
                id: "demo-daily-reply-partner-1", dailyMomentID: partnerMomentID, authorAccountID: MomentsAccount.localID,
                authorDisplayName: "Me", text: "I will meet you for dinner right after work.",
                createdAt: posted.addingTimeInterval(180), updatedAt: posted.addingTimeInterval(180)
            ))
            context.insert(DailyReaction(dailyMomentID: partnerMomentID, accountID: MomentsAccount.localID, isLiked: true, changedAt: posted.addingTimeInterval(120)))
        }
        if try SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == friendMomentID }, in: context) == nil {
            let posted = now.addingTimeInterval(-10_800)
            context.insert(DailyMoment(
                id: friendMomentID, circleID: friendsCircleID, authorAccountID: "demo-friend-ajie",
                authorDisplayName: "Ajie", captureDate: posted, createdAt: posted, updatedAt: posted, mediaKind: .photo,
                placeName: "Corner flower shop", remarkText: "Spotted an orange cat napping in the warm sun outside the flower shop."
            ))
            context.insert(DailyReply(
                id: "demo-daily-reply-friend-1", dailyMomentID: friendMomentID, authorAccountID: "demo-friend-mia",
                authorDisplayName: "Mia", text: "That cat owns the whole street.",
                createdAt: posted.addingTimeInterval(600), updatedAt: posted.addingTimeInterval(600)
            ))
        }
        try context.save()
        for (id, base, hi) in [(partnerMomentID, Paper.accent, Paper.well), (friendMomentID, Paper.positive, Paper.raised), (DemoSeeder.demoOwnDailyMomentID, Paper.partner, Paper.well)] {
            let key = SharedPreview.dailyMomentPreviewKey(momentID: id)
            guard !SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: key)),
                  let data = Self.makeSyntheticDailyPreview(base: base, highlight: hi) else { continue }
            _ = try? previews.write(data, mediaID: key)
        }
    }

    private static func makeSyntheticDailyPreview(base: Color, highlight: Color) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 480, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(Paper.cgColor(base, opacity: 0.72)); ctx.fill(CGRect(x: 0, y: 0, width: 480, height: 360))
        ctx.setFillColor(Paper.cgColor(highlight, opacity: 0.85)); ctx.fillEllipse(in: CGRect(x: 170, y: 150, width: 140, height: 140))
        return ctx.makeImage().flatMap { SharedPreview.render($0, maxPixelSize: 512, stripMetadata: true)?.data }
    }

    private static func makeDebugNoteService(arguments: [String]) -> PhotoNoteService {
        guard let flagIndex = arguments.firstIndex(of: "-MomentsPhoneTestAI"),
              arguments.indices.contains(flagIndex + 1) else {
            return PhotoNoteService(makeOrganizers: { [] })
        }
        let mode: String = arguments[flagIndex + 1]
        let organizer = SyntheticUITestOrganizer(mode: mode)
        return PhotoNoteService(makeOrganizers: { [organizer] })
    }
    #endif
}

#if DEBUG
/// Stub cloud engine injected into in-memory/test `PhoneSession` instances so
/// tests and demo scenarios never construct a real `CloudAITranslationEngine`
/// or touch `AIKeychain`.
private struct PhoneIsolatedUnavailableCloudEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .cloudAI(modelID: "")
    let providerDisplayName: String = "AI"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw TranslationEngineError.engineUnavailable(reason: "AI not configured in isolated PhoneSession")
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        throw TranslationEngineError.engineUnavailable(reason: "AI not configured in isolated PhoneSession")
    }
}

/// No-op translation engine used in non-translation UI tests and unit-test
/// hosts (`PhoneSession.openInMemory`) so tests never touch `Translation.framework`
/// or pollute unrelated screenshots with missing-pack download prompts.
private struct PhoneUITestNoOpTranslationEngine: TranslationEngine {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        .unsupported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        throw TranslationEngineError.engineUnavailable(reason: "Translation disabled in non-translation test host")
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        throw TranslationEngineError.engineUnavailable(reason: "Translation disabled in non-translation test host")
    }
}

/// Deterministic stub Apple translation engine used only in DEBUG UI tests
/// (`-MomentsPhoneUITestTranslation`) so iPhone translation UI tests and
/// screenshot captures never require real system language packs or network.
private final class PhoneUITestTranslationEngine: TranslationEngine, @unchecked Sendable {
    let engineTier: TranslationEngineTier = .appleHighFidelity
    let providerDisplayName: String = "Apple"
    private let lock = NSLock()
    private var isInstalled: Bool

    init(missingPack: Bool) {
        self.isInstalled = !missingPack
    }

    func markInstalled() {
        lock.lock()
        isInstalled = true
        lock.unlock()
    }

    func availability(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationAvailability {
        lock.lock()
        let installed = isInstalled
        lock.unlock()
        return installed ? .installed : .supported
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await translateBatch([request])[0]
    }

    func translateBatch(_ requests: [TranslationRequest]) async throws -> [TranslationResult] {
        lock.lock()
        let installed = isInstalled
        lock.unlock()
        guard installed else {
            if let req = requests.first {
                throw TranslationEngineError.languagePackNotInstalled(source: req.sourceLanguage, target: req.targetLanguage)
            }
            return []
        }
        return requests.map { req in
            TranslationResult(
                id: req.id,
                translatedText: Self.translateSynthetic(req.text, to: req.targetLanguage),
                sourceLanguage: req.sourceLanguage,
                targetLanguage: req.targetLanguage,
                engineTier: engineTier,
                providerDisplayName: providerDisplayName
            )
        }
    }

    private static func translateSynthetic(_ text: String, to target: TranslationLanguage) -> String {
        let zhTable: [String: String] = [
            "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.":
                "鸭川旁边的风有点凉，但手里捧着热可可，走着走着就笑出声了。",
            "Nächsten Herbst kommen wir wieder und essen Udon an der Ecke.":
                "下次秋天再来，还去巷口那家热乌冬店。",
            "Fünf ganze Tage kaum aufs Handy geschaut, nur am Fluss spazieren und heiße Nudelsuppe essen.":
                "整整五天几乎没看手机，每天就是沿着河走、找热乎乎的汤面吃。",
            "Herbst in Kyoto":
                "京都秋日",
        ]
        let enTable: [String: String] = [
            "Am Kamogawa war der Wind etwas kühl, aber mit dem heißen Kakao in der Hand mussten wir einfach loslachen.":
                "The wind by the Kamogawa was a little cool, but with hot cocoa in our hands we just burst out laughing.",
            "Nächsten Herbst kommen wir wieder und essen Udon an der Ecke.":
                "Next autumn we’ll come back and eat udon at the corner shop.",
            "Fünf ganze Tage kaum aufs Handy geschaut, nur am Fluss spazieren und heiße Nudelsuppe essen.":
                "Five whole days barely looking at our phones, just walking by the river and eating hot noodle soup.",
            "Herbst in Kyoto":
                "Autumn in Kyoto",
        ]
        if target.isChinese, let hit = zhTable[text] { return hit }
        if target.primaryCode == "en", let hit = enTable[text] { return hit }
        return enTable[text] ?? "[\(target.canonicalCode)] \(text)"
    }
}

/// Synthetic, zero-network organizer used strictly by DEBUG UI tests via
/// `-MomentsPhoneTestAI <mode>` to verify sending, organized, failure, retry,
/// and non-blocking dismissal without touching any real AI service.
private final class SyntheticUITestOrganizer: NoteOrganizing, @unchecked Sendable {
    let label = "synthetic-ui-test"
    private let mode: String
    private let lock = NSLock()
    private var attempts = 0

    init(mode: String) {
        self.mode = mode
    }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        let attempt: Int = nextAttempt()
        switch mode {
        case "succeed":
            try? await Task.sleep(for: .milliseconds(3_600))
            return Self.successResult
        case "slow":
            try? await Task.sleep(for: .milliseconds(10_000))
            return Self.successResult
        case "fail-offline":
            if attempt == 1 {
                try? await Task.sleep(for: .milliseconds(200))
                throw AIFailure(.offline)
            }
            try? await Task.sleep(for: .milliseconds(850))
            return Self.successResult
        case "fail-quota":
            if attempt == 1 {
                try? await Task.sleep(for: .milliseconds(200))
                throw AIFailure(.quotaUsedUp)
            }
            try? await Task.sleep(for: .milliseconds(850))
            return Self.successResult
        case "fail-key":
            if attempt == 1 {
                try? await Task.sleep(for: .milliseconds(200))
                throw AIFailure(.badKey, status: 401)
            }
            try? await Task.sleep(for: .milliseconds(850))
            return Self.successResult
        default:
            return Self.successResult
        }
    }

    private func nextAttempt() -> Int {
        lock.lock()
        defer { lock.unlock() }
        attempts += 1
        return attempts
    }

    private static let successResult = NoteOrganizerResult(
        placeName: "Demo harbor",
        placeDescription: "Synthetic quiet harbor walk.",
        memory: "",
        memoryScope: "photo"
    )
}

/// Synthetic zero-microphone voice backends for DEBUG in-memory sessions & UI tests.
@MainActor
private final class PhoneUITestVoiceRecordingBackend: VoiceRecordingBackend {
    private var outputURL: URL?; private var startedAt: Date?; private var tick = 0
    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws { self.outputURL = outputURL; startedAt = Date(); tick = 0 }
    func currentTime() -> TimeInterval { startedAt.map { max(0.05, Date().timeIntervalSince($0)) } ?? 0 }
    func sampleNormalizedPeak() -> Float { tick += 1; return Float(0.25 + 0.65 * abs(sin(Double(tick) * 0.5))) }
    func finishRecording() -> TimeInterval {
        let elapsed = max(1.2, currentTime())
        if let url = outputURL { _ = try? Self.writeSyntheticM4A(to: url) }
        outputURL = nil; startedAt = nil; return elapsed
    }
    func cancelRecording() { if let url = outputURL { try? FileManager.default.removeItem(at: url) }; outputURL = nil; startedAt = nil }
    static func writeSyntheticM4A(to url: URL) throws -> Data {
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "PhoneUITestVoice.m4a")
        let sr = VoiceMemoryRules.sampleRateHz, frames = AVAudioFrameCount(sr * 0.6)
        let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!; buf.frameLength = frames
        if let ch = buf.floatChannelData?[0] { for i in 0..<Int(frames) { ch[i] = Float(sin(2 * .pi * 440 * Double(i) / sr) * 0.15) } }
        do {
            let file = try AVAudioFile(forWriting: url, settings: VoiceRecorder.encodingSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buf)
        }
        return try Data(contentsOf: url)
    }
}

@MainActor
private final class PhoneUITestVoicePlaybackBackend: VoicePlaybackBackend {
    private var pos: TimeInterval = 0
    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval { pos = 0; return 38 }
    func pause() {}; func resume() -> Bool { true }; func seek(to time: TimeInterval) { pos = time }
    func setRate(_ rate: Float) {}; func currentTime() -> TimeInterval { pos }; func stop() { pos = 0 }
}

private struct PhoneUITestVoiceTranscriptionBackend: VoiceTranscriptionBackend {
    let isPlatformSupported = true
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { .installed }
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool { true }
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? { "Synthetic recorded voice memory." }
}
#endif

/// The app's state: opening, open, or the store could not open.
@MainActor
@Observable
final class PhoneApp {
    enum State {
        case opening
        case open(PhoneSession)
        case failed
    }

    private(set) var state: State = .opening
    /// Sanitized error chain from the last store open failure, for diagnostics.
    private(set) var lastOpenErrorCode: String?
    let router = PhoneRouter()
    @ObservationIgnored let launch: PhoneLaunch
    /// The one opening of this launch, which later callers wait for.
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// A share invitation received before the session finished opening.
    @ObservationIgnored private var pendingInvitation: ShareInvitation?
    /// Stand-in session opener for tests; nil opens the real `PhoneSession`.
    @ObservationIgnored private let openSession: (@MainActor (PhoneLaunch) async throws -> PhoneSession)?
    /// Optional widget snapshot refresh hook for tests; nil awaits `WidgetSnapshotCoordinator.shared.refreshNow()`.
    @ObservationIgnored private let refreshWidgetSnapshot: (@MainActor () async -> Bool)?
    /// The library a line written on a notification is kept beside, before
    /// it opens; nil when this launch has only one in memory.
    @ObservationIgnored let replyLibrary: PhoneLibrary?
    /// The notices about words that were not sent; replaced in tests.
    @ObservationIgnored var replyNotices: any UnsentReplyNotices = UnsentReplyCenter()
    /// Says that words are saved while they are not out.
    @ObservationIgnored private(set) lazy var savedReplies = SavedReplies(
        notices: .system,
        onTheWay: .shared,
        inbox: { [weak self] in self?.replyLibrary.map { NotificationReplyInbox(library: $0) } },
        library: { [weak self] in self?.replyLibrary?.owner },
        hasDelivered: { [weak self] in await self?.session?.hasDelivered($0) ?? false },
        stillGoesOut: { [weak self] in self?.session?.stillGoesOut($0) ?? true },
        recipient: { [weak self] in self?.session?.recipient(of: $0) }
    )
    @ObservationIgnored var isFollowingReplies = false

    init(
        launch: PhoneLaunch,
        replyLibrary: PhoneLibrary? = nil,
        openSession: (@MainActor (PhoneLaunch) async throws -> PhoneSession)? = nil,
        refreshWidgetSnapshot: (@MainActor () async -> Bool)? = nil
    ) {
        self.launch = launch
        self.openSession = openSession
        self.refreshWidgetSnapshot = refreshWidgetSnapshot
        self.replyLibrary = replyLibrary ?? (launch.library == .own ? .live() : nil)
        if let link = launch.link { router.hold(link) }
    }

    var session: PhoneSession? {
        if case .open(let session) = state { return session }
        return nil
    }

    /// Opens the session once. The unit-test host opens one too, empty and
    /// in memory, so nothing in it waits on a library.
    /// Started by the app delegate as the launch begins; the first page
    /// and a background refresh wait for the same opening.
    func start() async {
        if let opening {
            await opening.value
            return
        }
        let launch: PhoneLaunch = launch
        let opener: @MainActor (PhoneLaunch) async throws -> PhoneSession = openSession ?? { try await PhoneSession.open($0) }
        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            do {
                let session: PhoneSession = try await opener(launch)
                if let self { session.unsentReplies.notices = self.replyNotices }
                self?.state = .open(session)
                if !launch.isUnitTestHost {
                    session.configureWidgetSnapshots()
                }
                if let invitation = self?.pendingInvitation {
                    self?.pendingInvitation = nil
                    session.acceptInvitation(invitation)
                }
                // What an earlier launch was stopped over.
                Task { await session.fileNotificationReplies() }
            } catch {
                MomentsLog.error(.app, "phone-store-unavailable", error: error)
                self?.lastOpenErrorCode = DiagnosticSanitizer.errorChain(of: error)
                self?.state = .failed
            }
        }
        opening = task
        await task.value
    }

    /// Hands a CloudKit share invitation to the session (or holds it until
    /// the session finishes opening) and switches to the Chapters tab so the
    /// joining state appears right away.
    func acceptInvitation(_ invitation: ShareInvitation) {
        router.showChaptersForJoining()
        switch state {
        case .open(let session):
            session.acceptInvitation(invitation)
        case .opening:
            pendingInvitation = invitation
        case .failed:
            pendingInvitation = invitation
            Task { @MainActor [weak self] in
                await self?.reopenIfFailed()
            }
        }
    }

    /// A launch that could not open (in the background before the phone
    /// was first unlocked, say) opens again when the app comes to the
    /// front, instead of showing that the store is unavailable.
    func reopenIfFailed() async {
        guard case .failed = state else { return }
        lastOpenErrorCode = nil
        opening = nil
        state = .opening
        await start()
    }

    /// The app came to the front: opens again if this launch could not,
    /// and reads the zone directly, as the Mac's coming to the front does
    /// (a pass follows if it brought anything). With no engine (nothing
    /// shared, or the account not yet confirmed) nothing is asked.
    func cameToFront() async {
        await reopenIfFailed()
        await session?.drainShareInbox()
        await session?.fileNotificationReplies()
        await session?.sharing?.appBecameActive()
        if !launch.isUnitTestHost, let session {
            session.requestWidgetSnapshotRefresh()
        }
        await followUpReplies(syncingFirst: true)
    }

    /// Awaits a direct widget snapshot refresh when the session is active,
    /// allowed to write widgets (not locked to another account), and the
    /// enclosing task has not been cancelled.
    func refreshWidgetSnapshotIfAllowed() async {
        guard !Task.isCancelled, !launch.isUnitTestHost, let session else { return }
        guard session.allowsWidgetSnapshots else {
            _ = await session.refreshWidgetSnapshotNow()
            return
        }
        if let refreshWidgetSnapshot {
            _ = await refreshWidgetSnapshot()
        } else {
            _ = await session.refreshWidgetSnapshotNow()
        }
    }

    /// A background refresh the system grants now and then: books the
    /// next, opens the session if this launch has not yet, fetches and
    /// sends once (`PhoneBackground`), then awaits the widget snapshot write
    /// before returning (exiting promptly if the task expires/cancels).
    func refreshInBackground() async {
        PhoneBackground.bookRefresh()
        guard !Task.isCancelled else { return }
        await reopenIfFailed()
        guard !Task.isCancelled else { return }
        await start()
        guard !Task.isCancelled else { return }
        await session?.syncOnce(within: PhoneBackground.refreshBudget, readsZone: true)
        await followUpReplies()
        await refreshWidgetSnapshotIfAllowed()
    }

    /// Opens a link from a notification: now if the chapters hold it, else
    /// once they do.
    func open(_ link: PageLink) {
        guard let session else {
            router.hold(link)
            return
        }
        router.open(link, in: session.shelf, dailyCirclesEnabled: session.daily.isDailyCirclesEnabled)
    }

    /// Parses a `com.momentsphotomemory.moments://open/<PageLink path>` widget deep link and routes it.
    @discardableResult
    func handleDeepLinkURL(_ url: URL) -> Bool {
        guard let link = WidgetDeepLink.pageLink(from: url) else { return false }
        open(link)
        return true
    }
}
