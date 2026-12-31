// high-risk: sharing: one state for all pages of chapters with friends, for the account that is signed in
import CloudKit
import Foundation
import MomentsCore
import Observation

/// What the pages of both apps share. One in the whole app. With the switch
/// off it only clears away photo copies an ended app left behind.
@MainActor
@Observable
final class FriendChaptersHost {
    static let shared = FriendChaptersHost()

    let model = FriendChaptersModel()
    /// A link the system handed over, until the join page took it.
    private(set) var openedLink: FriendChapterLink?
    /// The join page while it is open, over the Chapters page. However it
    /// goes away, what it had not sent yet is not sent any more.
    var join: FriendJoinFlow? {
        didSet { if oldValue !== join { oldValue?.close() } }
    }

    @ObservationIgnored private weak var sharing: SharingController?
    private var account: String?
    @ObservationIgnored private var notes: FriendRequestNotes?

    /// Who is signed in, with the one journal of that account.
    struct Account {
        let container: CKContainer
        let id: String
        let journal: FriendJournal
    }
    @ObservationIgnored private(set) var signedIn: Account?
    /// Somebody else, or nobody, is signed in now.
    @ObservationIgnored var accountChanged: () -> Void = {}

    /// As soon as the app has its `SharingController`, before any link can
    /// arrive.
    func attach(to sharing: SharingController) {
        _ = FriendStepPictures.shared
        guard FriendChapterFlag.isEnabled else { return }
        self.sharing = sharing
        sharing.openFriendLink = { [weak self] (link: FriendChapterLink) in self?.open(link) }
    }

    func open(_ link: FriendChapterLink) { openedLink = link }

    /// Whether there is anything of this account to show. Always false with
    /// the switch off, and until `follow` ran for whoever is signed in now.
    var isShown: Bool { model.isReady && account == accountID }

    var canTakeLink: Bool { openedLink != nil && isShown }

    /// Opens the join page with the link that was handed over, or puts it
    /// into the page that is open.
    func takeLink() {
        guard canTakeLink, let link = openedLink else { return }
        openedLink = nil
        let flow: FriendJoinFlow = join ?? FriendJoinFlow(model: model)
        join = flow
        Task { await flow.look(at: link) }
    }

    func openJoin() { join = FriendJoinFlow(model: model) }

    /// Changes when somebody else, or nobody, is signed in: the pages call
    /// `follow` then.
    var accountID: String? { sharing?.friendAccount?.id }

    func follow() {
        let now = sharing?.friendAccount
        guard now?.id != account else { return }
        notes?.close()
        signedIn?.journal.close()
        account = now?.id
        notes = nil
        signedIn = nil
        join = nil
        defer { accountChanged() }
        guard let now else { model.use(nil); return }
        let library = MomentsPersistence.defaultStoreFolder()
        let notes = FriendRequestNotes(root: FriendRequestNotes.root(besideLibrary: library), accountID: now.id)
        let journal = FriendJournal(root: FriendJournal.root(besideLibrary: library), accountID: now.id)
        self.notes = notes
        signedIn = Account(container: now.container, id: now.id, journal: journal)
        model.use(Self.tools(container: now.container, account: now.id, notes: notes, journal: journal))
    }

    private static func tools(
        container: CKContainer, account: String, notes: FriendRequestNotes, journal: FriendJournal
    ) -> FriendChaptersTools {
        let cloud = FriendShelfCloudKit(container: container), link = FriendLinkCloudKit(container: container)
        let covers = FriendCoverFiles(caches: .cachesDirectory, account: account)
        covers.keepOnly(nil)
        let shelf = FriendShelf(account: account, notes: notes, cloud: cloud)
        let asking = FriendAsking(account: account, notes: notes, cloud: link)
        let entering = FriendEntering(account: account, journal: journal, cloud: link, source: { cloud.source(of: $0) })
        return FriendChaptersTools(
            canAsk: link.canAsk,
            read: { (before: [FriendShelfCard]) async throws -> FriendShelfRead in
                let read = try await shelf.read(before: before)
                if read.isWhole { covers.keepOnly(Set(read.cards.compactMap(\.cover))) }
                return read
            },
            requests: { try notes.all() },
            forget: { try notes.forget($0) },
            open: { await entering.open($0) },
            accept: { await entering.accept($0) },
            ask: { try await asking.ask(with: $0) },
            picture: { await covers.picture($1, of: $0, from: cloud) }
        )
    }
}
