import Foundation
import MomentsCore
import Observation

/// A page pushed onto a tab's stack.
enum PhoneRoute: Hashable {
    /// The reading page of a chapter. `searchQuery` carries an active chapter
    /// search keyword so the chapter opens on its keyword locate bar and
    /// highlighted hit photos (Product #18).
    case chapter(String, searchQuery: String? = nil)
    /// The photo page; `memoryID` names the memory to show first, as a
    /// notification about it opens it. `opensForWriting` is true only for
    /// explicit write entry points (such as Recent's "Not written yet" strip)
    /// that open directly in typing mode with the keyboard focused.
    case photo(String, memoryID: String?, opensForWriting: Bool = false)
    /// The Daily feed pushed from the Recent tab's top preview card (or a daily
    /// notification deep link); `momentID` optionally scrolls to one post.
    case dailyFeed(momentID: String? = nil)
    /// A full-screen recent local photo deck entry from Recent's day-grouped
    /// collage (Product #19), paging across local-only and library-backed
    /// recent photos inside `WritingPage`. `opensForWriting` opens directly
    /// in typing mode (used when restoring a quick-sent local photo via 5 s undo).
    case recentLocalPhoto(String, opensForWriting: Bool = false)
    /// A chapter with friends, which `FriendChaptersHost.reading` holds.
    case friendChapter(FriendChapterZone)
}

extension PhoneRoute {
    var isFriendChapter: Bool {
        if case .friendChapter = self { return true }
        return false
    }
}

/// Which tab shows, each tab's independent navigation stack inside the native
/// `TabView`, and the settings sheet. Links from notifications and launch
/// arguments go through `open(_:in:)`, which finds the chapter around a photo
/// or a memory; a link the library cannot place yet waits for the next builds
/// of the chapters, for a minute at most, so it never takes over a page the
/// person has moved on to.
@MainActor
@Observable
final class PhoneRouter {
    /// One-shot request for the Moments tab to present its filter sheet on a
    /// specific subpage (Product #35, Question 4 option A).
    enum MomentsFilterSheetRequest: Equatable, Hashable, Sendable {
        case people
    }

    /// One-shot request for Settings to push a specific subpage on open.
    enum SettingsSubpageRequest: Equatable, Hashable, Sendable {
        case personBindings
        case sharingManage(preselectedTripID: String? = nil)
    }

    var tab: PhoneTab = .recent
    var recentPath: [PhoneRoute] = [] {
        didSet {
            if recentLocalDeck != nil, !recentPath.contains(where: { route in
                if case .recentLocalPhoto = route { return true }
                return false
            }) {
                recentLocalDeck = nil
            }
        }
    }
    var chaptersPath: [PhoneRoute] = [] {
        didSet {
            // However the page goes away, nothing more is read for it.
            if FriendChaptersHost.shared.reading != nil, !chaptersPath.contains(where: \.isFriendChapter) {
                FriendChaptersHost.shared.reading = nil
            }
        }
    }
    var momentsPath: [PhoneRoute] = []
    /// Public request payload to present the Year Recap PDF sheet from any iPhone page
    /// (such as `PhoneYearRecapView`) without coupling to `ChaptersPage.swift`.
    struct YearRecapPDFRequest: Identifiable, Equatable, Sendable {
        let id = UUID()
        let initialYear: Int
        let availableYears: [Int]
        let coverIDs: Set<String>
    }

    var isShowingSettings = false
    var yearRecapPDFRequest: YearRecapPDFRequest?
    /// True while the Moments tab is in multi-selection mode so root chrome
    /// hides Settings and disables horizontal tab switching.
    var isSelectingMoments = false
    /// Active ordered recent-photos deck passed from `RecentPage` when opening
    /// a `.recentLocalPhoto` route inside full-screen `WritingPage`.
    @ObservationIgnored var recentLocalDeck: PhoneRecentPhotoDeck?
    /// Source recent-photos deck retained solely across an active 5-second daily
    /// undo window so tapping "Undo Send" after `dismiss()` can restore the draft
    /// and reopen full-screen `WritingPage` in typing mode even though `recentLocalDeck`
    /// was released when `.recentLocalPhoto` popped.
    @ObservationIgnored private(set) var undoRecentLocalDeck: (draftID: String, deck: PhoneRecentPhotoDeck)?
    /// Pending filter sheet subpage request consumed by `MomentsPage`.
    private(set) var pendingMomentsFilterRequest: MomentsFilterSheetRequest?
    /// Pending Settings subpage request consumed by `SettingsPage`.
    private(set) var pendingSettingsSubpageRequest: SettingsSubpageRequest?
    /// A link that could not be placed yet.
    private(set) var pending: PageLink?
    @ObservationIgnored private var pendingSince: Date?
    /// How long a link waits for the chapters to hold it.
    static let pendingLife: TimeInterval = 60

    /// True when the currently selected tab has no pushed destination.
    var isAtRoot: Bool {
        isAtRoot(of: tab)
    }

    /// The tab owning the currently active non-empty navigation stack, or `nil`
    /// when the active tab is at root.
    var pathOwnerTab: PhoneTab? {
        isAtRoot(of: tab) ? nil : tab
    }

    /// Convenience bridge reading or writing the currently active tab's path.
    var rootPath: [PhoneRoute] {
        get {
            switch tab {
            case .recent: recentPath
            case .chapters: chaptersPath
            case .moments: momentsPath
            }
        }
        set {
            switch tab {
            case .recent: recentPath = newValue
            case .chapters: chaptersPath = newValue
            case .moments: momentsPath = newValue
            }
        }
    }

    /// Opens a chapter from a photo's page: back to it when the photo was
    /// opened from it, else on top of the photo.
    func showChapter(_ chapterID: String) {
        let opened: Int? = rootPath.lastIndex { (route: PhoneRoute) -> Bool in
            if case .chapter(let id, _) = route { return id == chapterID }
            return false
        }
        if let opened {
            rootPath = Array(rootPath.prefix(through: opened))
        } else {
            rootPath.append(.chapter(chapterID))
        }
    }

    /// Opens a link on the appropriate tab: `.daily` opens `DailyFeedPage` on
    /// the Recent tab when `dailyCirclesEnabled` is true (dropped when off);
    /// chapter/photo/memory links open on the Chapters tab once `shelf` holds
    /// them (else retained as `pending`).
    @discardableResult
    func open(
        _ link: PageLink,
        in shelf: ChapterShelf,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        now: Date = Date()
    ) -> Bool {
        if case .daily(let rawMomentID) = link {
            pending = nil
            pendingSince = nil
            guard dailyCirclesEnabled else { return false }
            let momentID = rawMomentID.flatMap(PageLink.validatedDailyMomentID)
            isShowingSettings = false
            yearRecapPDFRequest = nil
            isSelectingMoments = false
            pendingMomentsFilterRequest = nil
            tab = .recent
            recentPath = [.dailyFeed(momentID: momentID)]
            return true
        }
        guard let path: [PhoneRoute] = Self.path(to: link, in: shelf) else {
            hold(link, now: now)
            return false
        }
        pending = nil
        pendingSince = nil
        isShowingSettings = false
        yearRecapPDFRequest = nil
        isSelectingMoments = false
        pendingMomentsFilterRequest = nil
        tab = .chapters
        chaptersPath = path
        return true
    }

    /// Keeps a link until there is a shelf to place it in.
    func hold(_ link: PageLink, now: Date = Date()) {
        if pending != link { pendingSince = now }
        pending = link
    }

    /// Tries the waiting link again, after the chapters were built again;
    /// drops it once it has waited `pendingLife`.
    func retryPending(
        in shelf: ChapterShelf,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled,
        now: Date = Date()
    ) {
        guard let pending else { return }
        if let pendingSince, now.timeIntervalSince(pendingSince) > Self.pendingLife {
            self.pending = nil
            self.pendingSince = nil
            return
        }
        open(pending, in: shelf, dailyCirclesEnabled: dailyCirclesEnabled, now: now)
    }

    func showYearRecapPDF(initialYear: Int, availableYears: [Int], coverIDs: Set<String> = []) {
        isShowingSettings = false
        let years = Array(Set(availableYears + [initialYear])).sorted(by: >)
        yearRecapPDFRequest = YearRecapPDFRequest(initialYear: initialYear, availableYears: years, coverIDs: coverIDs)
    }

    func showSettings() {
        yearRecapPDFRequest = nil
        pendingSettingsSubpageRequest = nil
        isShowingSettings = true
    }

    func showPersonBindingsSettings() {
        yearRecapPDFRequest = nil
        pendingSettingsSubpageRequest = .personBindings
        isShowingSettings = true
    }

    func showSharingSettings(preselectedTripID: String? = nil) {
        yearRecapPDFRequest = nil
        pendingSettingsSubpageRequest = .sharingManage(preselectedTripID: preselectedTripID)
        isShowingSettings = true
    }

    @discardableResult
    func consumePendingSettingsSubpageRequest() -> SettingsSubpageRequest? {
        defer { pendingSettingsSubpageRequest = nil }
        return pendingSettingsSubpageRequest
    }

    /// Pushes a full-screen `WritingPage` backed by `deck` on the Recent tab's
    /// navigation stack (Product #19).
    func openRecentLocalPhoto(
        _ photoID: String,
        deck: PhoneRecentPhotoDeck,
        opensForWriting: Bool = false
    ) {
        recentLocalDeck = deck
        tab = .recent
        recentPath.append(.recentLocalPhoto(photoID, opensForWriting: opensForWriting))
    }

    /// Retains `deck` while `draftID` is inside its 5-second daily undo window.
    func retainRecentLocalDeckForUndo(_ deck: PhoneRecentPhotoDeck, draftID: String) {
        undoRecentLocalDeck = (draftID: draftID, deck: deck)
    }

    /// Consumes and returns the retained deck when undoing `draftID`.
    func consumeRecentLocalDeckForUndo(draftID: String) -> PhoneRecentPhotoDeck? {
        guard let retained = undoRecentLocalDeck, retained.draftID == draftID else {
            return nil
        }
        undoRecentLocalDeck = nil
        return retained.deck
    }

    /// Releases any retained undo deck once the undo window commits, expires,
    /// dismisses, or clears on account switch.
    func clearUndoRecentLocalDeck(ifDraftIDMatches draftID: String? = nil) {
        if let draftID {
            if undoRecentLocalDeck?.draftID == draftID {
                undoRecentLocalDeck = nil
            }
        } else {
            undoRecentLocalDeck = nil
        }
    }

    /// True when `tab` has no pushed destinations on its `NavigationStack`.
    func isAtRoot(of tab: PhoneTab) -> Bool {
        switch tab {
        case .recent: recentPath.isEmpty
        case .chapters: chaptersPath.isEmpty
        case .moments: momentsPath.isEmpty
        }
    }

    /// Moves to the root of the Chapters tab so the joining banner and
    /// arriving shared chapters appear right away.
    func showChaptersForJoining() {
        isShowingSettings = false
        yearRecapPDFRequest = nil
        isSelectingMoments = false
        pendingMomentsFilterRequest = nil
        tab = .chapters
        chaptersPath = []
    }

    /// Switches to the Moments tab at root and opens its filter sheet on the
    /// People subpage (Product #35, Question 4 option A).
    func showMomentsPeopleFilter() {
        isShowingSettings = false
        yearRecapPDFRequest = nil
        isSelectingMoments = false
        momentsPath = []
        pendingMomentsFilterRequest = .people
        tab = .moments
    }

    /// Consumes and returns any pending Moments filter sheet request.
    @discardableResult
    func consumePendingMomentsFilterRequest() -> MomentsFilterSheetRequest? {
        defer { pendingMomentsFilterRequest = nil }
        return pendingMomentsFilterRequest
    }

    static func path(to link: PageLink, in shelf: ChapterShelf) -> [PhoneRoute]? {
        switch link {
        case .chapter(let chapterID):
            guard shelf.chapter(id: chapterID) != nil else { return nil }
            return [.chapter(chapterID)]
        case .photo(let photoID):
            guard let chapterID = shelf.chapterID(containingPhoto: photoID) else { return nil }
            return [.chapter(chapterID), .photo(photoID, memoryID: nil)]
        case .memory(let memoryID):
            guard let photoID = shelf.photoID(ofMemory: memoryID),
                  let chapterID = shelf.chapterID(containingPhoto: photoID) else { return nil }
            return [.chapter(chapterID), .photo(photoID, memoryID: memoryID)]
        case .daily(let momentID):
            return [.dailyFeed(momentID: momentID)]
        }
    }
}
