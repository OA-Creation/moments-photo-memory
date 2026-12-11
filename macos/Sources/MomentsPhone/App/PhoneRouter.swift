import Foundation
import MomentsCore
import Observation

/// A page pushed onto a tab's stack.
enum PhoneRoute: Hashable {
    /// The reading page of a chapter.
    case chapter(String)
    /// The photo page; `memoryID` names the memory to show first, as a
    /// notification about it opens it.
    case photo(String, memoryID: String?)
}

/// Which tab shows, the single outer navigation path (`4A`), and the settings
/// sheet. Links from notifications and launch arguments go through
/// `open(_:in:)`, which finds the chapter around a photo or a memory; a link
/// the library cannot place yet waits for the next builds of the chapters, for
/// a minute at most, so it never takes over a page the person has moved on to.
@MainActor
@Observable
final class PhoneRouter {
    var tab: PhoneTab = .recent
    /// Single outer `NavigationStack` path shared across the 3-page root pager
    /// (`Recent ↔ Chapters ↔ Moments`, Item 111 · Approved `4A`).
    var rootPath: [PhoneRoute] = [] {
        didSet {
            if rootPath.isEmpty {
                pathOwnerTab = nil
            }
        }
    }
    /// Tracks which root tab owns the currently pushed `rootPath` (so zoom
    /// transitions and per-tab compatibility bridges stay exact).
    private(set) var pathOwnerTab: PhoneTab?
    var isShowingSettings = false
    /// A link that could not be placed yet.
    private(set) var pending: PageLink?
    @ObservationIgnored private var pendingSince: Date?
    /// How long a link waits for the chapters to hold it.
    static let pendingLife: TimeInterval = 60

    /// True when no destination is pushed onto the outer `NavigationStack`.
    var isAtRoot: Bool {
        rootPath.isEmpty
    }

    /// Backward-compatible per-tab path bridge backed by `rootPath`.
    var recentPath: [PhoneRoute] {
        get { path(for: .recent) }
        set { setPath(newValue, for: .recent) }
    }

    /// Backward-compatible per-tab path bridge backed by `rootPath`.
    var chaptersPath: [PhoneRoute] {
        get { path(for: .chapters) }
        set { setPath(newValue, for: .chapters) }
    }

    /// Backward-compatible per-tab path bridge backed by `rootPath`.
    var momentsPath: [PhoneRoute] {
        get { path(for: .moments) }
        set { setPath(newValue, for: .moments) }
    }

    /// Opens a link on the Chapters tab: the chapter, then the photo when
    /// the link names one. Returns false and keeps the link when the
    /// chapters built so far do not hold it.
    @discardableResult
    func open(_ link: PageLink, in shelf: ChapterShelf, now: Date = Date()) -> Bool {
        guard let path: [PhoneRoute] = Self.path(to: link, in: shelf) else {
            hold(link, now: now)
            return false
        }
        pending = nil
        pendingSince = nil
        isShowingSettings = false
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
    func retryPending(in shelf: ChapterShelf, now: Date = Date()) {
        guard let pending else { return }
        if let pendingSince, now.timeIntervalSince(pendingSince) > Self.pendingLife {
            self.pending = nil
            self.pendingSince = nil
            return
        }
        open(pending, in: shelf, now: now)
    }

    func showSettings() {
        isShowingSettings = true
    }

    /// True when `tab` has no pushed destinations on the outer `NavigationStack`.
    func isAtRoot(of tab: PhoneTab) -> Bool {
        path(for: tab).isEmpty
    }

    /// Moves to the root of the Chapters tab so the joining banner and
    /// arriving shared chapters appear right away.
    func showChaptersForJoining() {
        isShowingSettings = false
        tab = .chapters
        chaptersPath = []
    }

    private func path(for targetTab: PhoneTab) -> [PhoneRoute] {
        guard !rootPath.isEmpty else { return [] }
        let effectiveOwner: PhoneTab = pathOwnerTab ?? tab
        return effectiveOwner == targetTab ? rootPath : []
    }

    private func setPath(_ newValue: [PhoneRoute], for targetTab: PhoneTab) {
        if newValue.isEmpty {
            let effectiveOwner: PhoneTab = pathOwnerTab ?? tab
            if effectiveOwner == targetTab {
                rootPath = []
                pathOwnerTab = nil
            }
        } else {
            pathOwnerTab = targetTab
            rootPath = newValue
        }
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
        }
    }
}
