// high-risk: sharing: the way in by a link, step by step, for the join page of both apps
import Foundation
import Observation

/// One opening of the join page: what is in the field, which page shows, and
/// when it is done. A new one each time, so nothing of the last link stays.
@MainActor
@Observable
public final class FriendJoinFlow: Identifiable {
    public enum Page: Equatable, Sendable {
        /// Paste a link and ask.
        case paste
        /// They may go in; what that means, and their yes.
        case beforeGoingIn
    }

    public private(set) var page = Page.paste
    /// The page can close; the list shows the rest.
    public private(set) var isDone = false
    public var text: String

    private let model: FriendChaptersModel
    /// What `model.notice` is about: never shown for another text.
    private var tried: String?
    private var mayAccept: FriendChapterLink?
    private let work = FriendPageWork()

    public init(model: FriendChaptersModel, text: String = "") {
        self.model = model
        self.text = text
    }

    /// The page went away. What was not sent yet is not sent any more, and
    /// nobody goes in; what was sent stands, and the list shows it.
    public func close() {
        guard !work.isClosed else { return }
        if work.hasUnfinished { model.letGo() }
        work.close()
    }

    /// Under the field, about what is in it.
    public var notice: FriendChaptersModel.JoinNotice? { tried == text ? model.notice : nil }
    public var isWaiting: Bool { work.isWorking }

    /// Whether "Ask to join" can be tapped.
    public var mayAsk: Bool {
        model.canAsk && !isDone && !isWaiting && notice != .notALink && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The page said before what the starter will see. One tap, one request.
    public func ask() async {
        guard page == .paste, mayAsk else { return }
        let text = text
        await follow { await self.model.askToJoin(text) }
    }

    /// A link the system handed over goes into the field. Sends nothing, and
    /// doesn't wait for what is still running about another link.
    public func look(at link: FriendChapterLink) async {
        guard !work.isClosed else { return }
        if work.hasUnfinished { model.letGo() }
        text = link.url.absoluteString
        page = .paste
        // The page is about this link now, if it was still there to take it.
        isDone = false
        mayAccept = nil
        await follow(displacing: true) { await self.model.look(at: link) }
    }

    /// The person's yes to going in.
    public func goIn() async {
        guard let mayAccept, !isDone, !isWaiting else { return }
        await follow { await self.model.accept(mayAccept) }
    }

    private func follow(
        displacing: Bool = false, _ ask: @escaping @MainActor () async -> FriendChaptersModel.JoinStep
    ) async {
        let text = text
        let step = await work.run(displacing: displacing, {
            self.tried = text
            return await ask()
        }, end: { self.show($0) })
        guard let step else { return }
        // Closed on the way in: whether they are in, only the list can tell.
        // Not part of the work, which `close` may have called off.
        if step == .isIn || work.isClosed { await model.refresh() }
    }

    private func show(_ step: FriendChaptersModel.JoinStep) {
        switch step {
        case .stay:
            // Not let in any more, and no reason to say: asking helps.
            if model.notice == nil { page = .paste; mayAccept = nil }
        case .asked, .isIn: isDone = true
        case .mayAccept(let link):
            mayAccept = link
            page = .beforeGoingIn
        }
    }
}
