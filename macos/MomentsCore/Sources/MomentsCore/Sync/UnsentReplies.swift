// high-risk: sharing: words written on a notification that were not sent, and who may see them
import Foundation
import Observation

/// The system's notices about words that were not sent. A notice carries the
/// words only when nothing else that outlives the app holds them.
@MainActor
public protocol UnsentReplyNotices {
    /// Returns once the system has the notice. With nil it only says that
    /// there are such words. The same reply again replaces its notice.
    func post(_ carrying: NotificationReply?) async
    /// Takes back the notice that carries this reply.
    func withdraw(carrying id: String)
    /// Takes back the notice that carries nothing.
    func withdrawPlain()
    /// The replies travelling in notices now.
    func carried() async -> [NotificationReply]
}

/// Takes what was written on notifications to the library, and shows what
/// will not be sent, one at a time.
///
/// From the moment they arrive until their person copies them or lets them
/// go, the words are in at least one place that outlives the app: the small
/// file, the library, or a notice that carries them. What is on show is only
/// a copy, so closing, replacing or losing it costs nothing.
@MainActor
@Observable
public final class UnsentReplies {
    private var current: NotificationReply?
    /// Closed on this visit: shown again on the next one.
    @ObservationIgnored private var isClosed = false
    /// Replies the disk would not take as they are now.
    @ObservationIgnored private var refused: [String: NotificationReply] = [:]
    /// In the library or let go during this launch: a notice read a moment
    /// earlier must not bring them back.
    @ObservationIgnored private var settled: Set<String> = []
    /// Announced during this launch, once each.
    @ObservationIgnored private var told: Set<String> = []

    @ObservationIgnored public var notices: any UnsentReplyNotices
    @ObservationIgnored private let inbox: @MainActor () -> NotificationReplyInbox?
    @ObservationIgnored private let library: @MainActor () -> String?
    @ObservationIgnored private let mayShow: @MainActor () -> Bool

    /// `library` is the mark of the open library; `mayShow` is false while
    /// another account is signed in than the one it belongs to.
    public init(
        notices: any UnsentReplyNotices,
        inbox: @escaping @MainActor () -> NotificationReplyInbox?,
        library: @escaping @MainActor () -> String?,
        mayShow: @escaping @MainActor () -> Bool
    ) {
        self.notices = notices
        self.inbox = inbox
        self.library = library
        self.mayShow = mayShow
    }

    // MARK: Keeping

    /// Puts words that are only in the caller's hands where they outlive the
    /// app. Needs no open library.
    public static func putAway(_ reply: NotificationReply, in inbox: NotificationReplyInbox, notices: any UnsentReplyNotices) async {
        if inbox.restore(reply) {
            notices.withdraw(carrying: reply.id)
        } else {
            await notices.post(reply)
        }
    }

    /// Takes note of a reply the disk refused, so that the next pass has it
    /// even if the system took no notice of it.
    public func hold(_ reply: NotificationReply) {
        guard !settled.contains(reply.id), inbox()?.holds(id: reply.id) != true else { return }
        refused[reply.id] = reply
    }

    /// In the library or let go already: a notice left over says nothing new.
    public func isSettled(_ id: String) -> Bool { settled.contains(id) }

    /// Goes through everything not in the library yet. Safe at every launch,
    /// return and answer, also several at once: `file` runs without a pause
    /// and must find a row that already has the reply's id.
    public func pass(
        now: @MainActor () -> Date = { Date() },
        waitUntilReady: @MainActor () async -> Void,
        file: @MainActor (NotificationReply) -> NotificationReplyInbox.Outcome
    ) async {
        guard let inbox = inbox() else { return offer() }
        // Whoever's they are, the disk is the better place, if it has room again.
        let carried: [NotificationReply] = await notices.carried()
        var hasNews = false
        for reply in carried where !settled.contains(reply.id) {
            let latest: NotificationReply = refused[reply.id] ?? reply
            guard inbox.restore(latest) else {
                refused[reply.id] = latest
                continue
            }
            notices.withdraw(carrying: reply.id)
            // Its notice went, so the plain one takes over.
            if latest.isUndeliverable, latest.library == library() { hasNews = true }
        }
        for reply in refused.values where inbox.restore(reply) && inbox.all().contains(reply) { refused[reply.id] = nil }

        let waits: Bool = (inbox.all() + refused.values).contains { $0.state == .waiting }
        if waits { await waitUntilReady() }
        // Another account signed in: the words wait for their own library.
        guard mayShow() else { return }

        let owner: String? = library()
        let inHand: [NotificationReply] = refused.values.filter { !inbox.holds(id: $0.id) }
        let changed: [NotificationReply] = inbox.replay(inHand: inHand, library: owner, now: now(), file: file)
            + inbox.replay(library: owner, now: now(), file: file)
        let onDisk: [NotificationReply] = inbox.all()
        var toCarry: [NotificationReply] = []
        for reply in changed {
            guard reply.isUndeliverable else {
                settle(reply.id)
                continue
            }
            refused[reply.id] = onDisk.contains(reply) ? nil : reply
            if onDisk.contains(where: { $0.id == reply.id }) {
                notices.withdraw(carrying: reply.id)
                if told.insert(reply.id).inserted { hasNews = true }
            } else if !carried.contains(reply) {
                toCarry.append(reply)
            }
        }
        offer()
        for reply in toCarry {
            await notices.post(reply)
            if settled.contains(reply.id) { notices.withdraw(carrying: reply.id) }
        }
        if hasNews, !unsent.isEmpty { await notices.post(nil) }
        if unsent.isEmpty { notices.withdrawPlain() }
    }

    // MARK: Showing

    /// The reply on show; nil while another account is signed in.
    public var shown: NotificationReply? {
        guard let current, mayShow(), current.library == library() else { return nil }
        return current
    }

    /// What this library's person wrote that will not be sent, oldest first.
    private var unsent: [NotificationReply] {
        let owner: String? = library()
        let inHand = refused.values.filter { $0.isUndeliverable && $0.library == owner }
        let onDisk = (inbox()?.unsent(library: owner) ?? []).filter { refused[$0.id] == nil }
        return (inHand + onDisk)
            .filter { !settled.contains($0.id) }
            .sorted { ($0.writtenAt, $0.id) < ($1.writtenAt, $1.id) }
    }

    /// Shows the oldest, unless one is open or was closed on this visit.
    public func offer() {
        guard mayShow() else { return }
        // Shown before the library had its mark: offered again with it.
        if current?.library != library() { current = nil }
        guard !isClosed, current == nil else { return }
        current = unsent.first
    }

    /// A notice was tapped: the reply it carried, else the oldest.
    public func show(_ id: String?) {
        guard mayShow() else { return }
        isClosed = false
        let unsent = unsent
        current = unsent.first { $0.id == id } ?? current ?? unsent.first
    }

    /// Only closed: it comes back on the next visit.
    public func close() {
        isClosed = true
        current = nil
    }

    /// Copied, or not wanted any more: the only way the words go.
    public func letGo(_ reply: NotificationReply) {
        guard shown?.id == reply.id else { return }
        inbox()?.discard(id: reply.id)
        settle(reply.id)
        if unsent.isEmpty { notices.withdrawPlain() }
    }

    /// The app left the screen.
    public func cameBackLater() {
        isClosed = false
    }

    private func settle(_ id: String) {
        settled.insert(id)
        refused[id] = nil
        notices.withdraw(carrying: id)
        // Sent after all while it was on show: not to be sent again by hand.
        if current?.id == id { current = nil }
    }
}
