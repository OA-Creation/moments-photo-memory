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

    /// The open page of one chapter. However it goes away, nothing more is
    /// read for it.
    var reading: FriendReadingModel? {
        didSet {
            guard let old = oldValue, old !== reading else { return }
            old.close()
            seen[old.card.zone] = old.seen
            if !way.isLeaving { openPage = nil }
            FriendReadingImages.shared.clear()
        }
    }
    /// "What I wrote" while it is open: over the page of a chapter, or over
    /// the Chapters page.
    var myWords: MyWordsModel? {
        didSet { if oldValue !== myWords { oldValue?.close() } }
    }
    /// The chapter the person wants to see from there, and what they want to
    /// go on with in it.
    private struct Wish {
        let card: FriendShelfCard
        let row: MyWordsModel.Row?
    }
    @ObservationIgnored private var wish: Wish?
    @ObservationIgnored private var wordsTools: MyWordsTools?

    /// A chapter that closed under its reader, until they were told.
    var closedTitle: String?
    /// The same page as `reading`, and after that until a closed one is gone.
    @ObservationIgnored private var openPage: FriendReadingModel?
    @ObservationIgnored private var way = FriendClosedPage()
    /// How each chapter looked when it was last read whole. Only in memory.
    @ObservationIgnored private var seen: [FriendChapterZone: FriendSeenChapter] = [:]
    @ObservationIgnored private var readingTools: ((FriendChapterZone) -> FriendReadingTools)?

    @ObservationIgnored private(set) weak var sharing: SharingController?
    /// The app's own caches folder.
    @ObservationIgnored private let caches: URL
    private var account: String?
    @ObservationIgnored private var notes: FriendRequestNotes?

    typealias Sender = FriendSender<FriendChapterCloud, FriendChapterCloudSink>

    /// Who is signed in, with the one journal of that account and what it
    /// wrote on this device.
    struct Account {
        let container: CKContainer
        let id: String
        let journal: FriendJournal
        let writing: MyWriting
    }
    /// One for a chapter in the whole app, or one page would settle what
    /// another is still sending.
    @ObservationIgnored private var senders: [FriendChapterZone: Sender] = [:]
    /// The same for the people of a chapter that this person started.
    @ObservationIgnored private var people: [FriendChapterZone: FriendPeopleModel] = [:]
    /// And for this person's own stay in a chapter of somebody else.
    @ObservationIgnored private var stays: [FriendChapterZone: FriendStayModel] = [:]
    @ObservationIgnored private var stops: [FriendChapterZone: FriendStopModel] = [:]
    /// Only the Mac can stop a chapter: `FriendStarting` sets it there.
    @ObservationIgnored var stopDoor: (FriendChapterZone) -> (any FriendStopDoor)? = { (_: FriendChapterZone) in nil }
    @ObservationIgnored private(set) var signedIn: Account?
    /// Somebody else, or nobody, is signed in now.
    @ObservationIgnored var accountChanged: () -> Void = {}

    init(caches: URL = .cachesDirectory) { self.caches = caches }

    /// As soon as the app has its `SharingController`, before any link can
    /// arrive.
    func attach(to sharing: SharingController) {
        _ = FriendStepPictures.shared
        FriendCoverFiles.removeArriving()
        guard FriendChapterFlag.isEnabled else { return }
        self.sharing = sharing
        sharing.openFriendLink = { [weak self] (link: FriendChapterLink) in self?.open(link) }
        sharing.friendAccountSettled = { [weak self] (id: String?) in self?.settle(id) }
    }

    /// iCloud said who is signed in now; nil for nobody. Pictures of anybody
    /// else go at once, whatever page is open.
    func settle(_ id: String?) {
        // What still loads for them must not be kept after that.
        if account != nil { follow() }
        FriendCoverFiles.removeOthers(in: caches, account: id)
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
        myWords = nil
        let flow: FriendJoinFlow = join ?? FriendJoinFlow(model: model)
        join = flow
        Task { await flow.look(at: link) }
    }

    func openJoin() { join = FriendJoinFlow(model: model) }

    func openMyWords() {
        guard isShown, let wordsTools else { return }
        closedTitle = nil
        wish = nil
        myWords = MyWordsModel(tools: wordsTools, shelf: model) { [weak self] () -> FriendReadingModel? in self?.reading }
    }

    /// Whether this person wrote anything that is kept here. Looks again when
    /// "What I wrote" closes.
    var hasMyWords: Bool { myWords != nil || isShown && wordsTools?.writing.hasAnything == true }

    /// From "What I wrote" to a chapter, once that page is gone.
    func leaveMyWords(for card: FriendShelfCard, goingOnWith row: MyWordsModel.Row? = nil) {
        guard myWords != nil else { return }
        wish = Wish(card: card, row: row)
        myWords = nil
    }

    /// "What I wrote" is gone.
    /// - Returns: whether another chapter was opened, for the iPhone to show.
    func grantWish() -> FriendShelfCard? {
        guard let wish, myWords == nil else { return nil }
        // It may have closed meanwhile.
        guard isShown, model.cards.contains(where: { $0.zone == wish.card.zone }) else { self.wish = nil; return nil }
        if let reading, reading.card.zone == wish.card.zone {
            self.wish = nil
            if let row = wish.row { reading.goOn(with: row) }
            return nil
        }
        // Its page takes the rest of the wish once it has arrived.
        openReading(wish.card)
        return wish.card
    }

    func openReading(_ card: FriendShelfCard) {
        guard isShown, let readingTools else { return }
        closedTitle = nil
        var now: () -> Date = Date.init
        #if DEBUG
        now = demoNow ?? now
        #endif
        let opened = FriendReadingModel(card: card, tools: readingTools(card.zone), earlier: seen[card.zone], now: now)
        reading = opened
        openPage = opened
        way = FriendClosedPage()
    }

    /// iCloud says that this chapter isn't there for this person any more.
    func chapterClosed(_ model: FriendReadingModel) {
        guard openPage === model else { return }
        take(way.closed())
    }

    func page(_ model: FriendReadingModel, isNow place: FriendClosedPage.Place) {
        guard openPage === model else { return }
        take(way.isNow(place))
        guard place == .open, let wish else { return }
        self.wish = nil
        if wish.card.zone == model.card.zone, let row = wish.row { model.goOn(with: row) }
    }

    private func take(_ step: FriendClosedPage.Step) {
        switch step {
        case .nothing: break
        case .leave:
            // The alert that says so couldn't come up over it.
            myWords = nil
            reading = nil
            Task { await model.refresh() }
        case .tell:
            // Whoever left or stopped it here knows why.
            closedTitle = openPage?.isEndedHere == true ? nil : openPage?.card.title
            openPage = nil
        }
    }

    /// Also for the made-up chapters of UI tests.
    func use(_ tools: FriendChaptersTools?, reading: ((FriendChapterZone) -> FriendReadingTools)?, words: MyWordsTools? = nil) {
        myWords = nil
        wish = nil
        wordsTools = words
        // A closed one may still be on the screen.
        openPage?.close(forgetting: true)
        self.reading = nil
        openPage = nil
        FriendReadingImages.shared.clear()
        closedTitle = nil
        seen = [:]
        readingTools = reading
        model.use(tools)
    }

    /// Changes when somebody else, or nobody, is signed in: the pages call
    /// `follow` then.
    var accountID: String? {
        #if DEBUG
        if let demoAccountID { return demoAccountID }
        #endif
        return sharing?.friendAccount?.id
    }

    #if DEBUG
    /// Somebody else signed in, for a UI test. Nothing is read for them.
    var demoAccountID: String?
    /// When a chapter of a UI test is read.
    @ObservationIgnored var demoNow: (() -> Date)?
    #endif

    func follow() {
        let now = sharing?.friendAccount
        guard accountID != account else { return }
        notes?.close()
        signedIn?.journal.close()
        signedIn?.writing.close()
        senders = [:]
        for model in people.values { model.close() }
        people = [:]
        for model in stays.values { model.close() }
        stays = [:]
        for model in stops.values { model.close() }
        stops = [:]
        account = accountID
        notes = nil
        signedIn = nil
        join = nil
        defer { accountChanged() }
        guard let now else { use(nil, reading: nil); return }
        let library = MomentsPersistence.defaultStoreFolder()
        let notes = FriendRequestNotes(root: FriendRequestNotes.root(besideLibrary: library), accountID: now.id)
        let journal = FriendJournal(root: FriendJournal.root(besideLibrary: library), accountID: now.id)
        self.notes = notes
        let writing = MyWriting(root: MyWriting.root(besideLibrary: library), accountID: now.id)
        let account = Account(container: now.container, id: now.id, journal: journal, writing: writing)
        signedIn = account
        let cloud = FriendShelfCloudKit(container: now.container)
        let pictures = FriendPictureFiles(caches: caches, account: now.id)
        FriendCoverFiles.removeOthers(in: caches, account: now.id)
        use(
            Self.tools(cloud: cloud, account: now.id, notes: notes, journal: journal, pictures: pictures, caches: caches),
            reading: { [weak self] (zone: FriendChapterZone) -> FriendReadingTools in
                cloud.readingTools(
                    for: zone, account: now.id, files: pictures, sender: self?.sender(of: zone, for: account),
                    people: self?.people(of: zone, for: account), stay: self?.stay(in: zone, for: account),
                    stop: self?.stop(of: zone, for: account)
                )
            },
            words: MyWordsTools(writing: writing, journal: journal) { [weak self] (zone: FriendChapterZone) -> (any FriendContributing)? in
                self?.sender(of: zone, for: account)
            }
        )
    }

    /// The chapter's one sender. Nil if somebody else is signed in by now.
    func sender(of zone: FriendChapterZone, for account: Account) -> Sender? {
        guard let signedIn, signedIn.journal === account.journal else { return nil }
        if let known = senders[zone] { return known }
        let container: CKContainer = account.container
        let sender = Sender(
            zone: zone, account: account.id, journal: account.journal, writing: account.writing,
            source: FriendShelfCloudKit(container: container).source(of: zone),
            sink: FriendChapterCloudSink(container: container, zone: zone, account: account.id) { (picture: SyncAssetRef) -> URL? in
                FriendStepPictures.shared.file(for: picture)
            }
        )
        senders[zone] = sender
        return sender
    }

    /// Nil in a chapter that somebody else started.
    private func people(of zone: FriendChapterZone, for account: Account) -> FriendPeopleModel? {
        guard zone.database == .privateDatabase, let signedIn, signedIn.journal === account.journal else { return nil }
        if let known = people[zone] { return known }
        let container: CKContainer = account.container
        let shelf = FriendShelfCloudKit(container: container)
        let door = FriendStarterCloudDoor(
            zone: zone, account: account.id, journal: account.journal, source: shelf.source(of: zone),
            cloud: FriendDoorCloudKit(container: container, zone: zone, account: account.id),
            sink: FriendChapterCloudSink(container: container, zone: zone, account: account.id) { (_: SyncAssetRef) -> URL? in nil }
        )
        let model = FriendPeopleModel(zone: zone, account: account.id, door: door, writing: account.writing) { () async -> URL? in
            try? await shelf.share(of: zone).link?.url
        }
        people[zone] = model
        return model
    }

    /// Nil in a chapter that this person started.
    private func stay(in zone: FriendChapterZone, for account: Account) -> FriendStayModel? {
        guard zone.database == .sharedDatabase, let sender = sender(of: zone, for: account) else { return nil }
        if let known = stays[zone] { return known }
        let door = FriendDeparture(
            zone: zone, account: account.id, journal: account.journal,
            source: FriendShelfCloudKit(container: account.container).source(of: zone),
            sink: FriendChapterCloudSink(container: account.container, zone: zone, account: account.id) { (_: SyncAssetRef) -> URL? in nil }
        )
        let model = FriendStayModel(door: door, words: sender)
        stays[zone] = model
        return model
    }

    private func stop(of zone: FriendChapterZone, for account: Account) -> FriendStopModel? {
        guard zone.database == .privateDatabase, let signedIn, signedIn.journal === account.journal else { return nil }
        if let known = stops[zone] { return known }
        guard let door = stopDoor(zone) else { return nil }
        let model = FriendStopModel(zone: zone, door: door, writing: account.writing)
        stops[zone] = model
        return model
    }

    private static func tools(
        cloud: FriendShelfCloudKit, account: String, notes: FriendRequestNotes, journal: FriendJournal, pictures: FriendPictureFiles,
        caches: URL
    ) -> FriendChaptersTools {
        let link = FriendLinkCloudKit(container: cloud.container)
        let covers = FriendCoverFiles(caches: caches, account: account)
        let shelf = FriendShelf(account: account, notes: notes, cloud: cloud)
        let asking = FriendAsking(account: account, notes: notes, cloud: link)
        let entering = FriendEntering(account: account, journal: journal, cloud: link, source: { cloud.source(of: $0) })
        return FriendChaptersTools(
            canAsk: link.canAsk,
            read: { (before: [FriendShelfCard]) async throws -> FriendShelfRead in
                let untold: Set<String> = journal.chaptersWithNotAdded()
                let read = try await shelf.read(before: before)
                if read.isWhole {
                    covers.keepPhotos(Set(read.cards.compactMap(\.cover)))
                    pictures.keepOnly(read.cards.map(\.zone))
                    // There is no page any more to tell it on. Only those from
                    // before the read: a chapter may have begun meanwhile.
                    journal.forgetNotAdded(inChapters: untold.subtracting(read.cards.map(\.zone.zoneName)))
                }
                return read
            },
            requests: { try notes.all() },
            forget: { try notes.forget($0) },
            open: { await entering.open($0) },
            accept: { await entering.accept($0) },
            ask: { try await asking.ask(with: $0) },
            picture: { await covers.picture($1, of: $0, from: cloud, isWanted: { notes.isOpen }) }
        )
    }
}
