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
    /// Goes up with a link the system hands over, so that an older answer
    /// doesn't close the page.
    @ObservationIgnored private var turn = 0

    public init(model: FriendChaptersModel, text: String = "") {
        self.model = model
        self.text = text
    }

    /// Under the field, about what is in it.
    public var notice: FriendChaptersModel.JoinNotice? { tried == text ? model.notice : nil }
    public var isWaiting: Bool { model.isJoining }

    /// Whether "Ask to join" can be tapped.
    public var mayAsk: Bool {
        model.canAsk && !model.isJoining && notice != .notALink && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The page said before what the starter will see. One tap, one request.
    public func ask() async {
        guard mayAsk else { return }
        let text = text
        await follow { await self.model.askToJoin(text) }
    }

    /// A link the system handed over goes into the field. Sends nothing.
    public func look(at link: FriendChapterLink) async {
        turn += 1
        text = link.url.absoluteString
        page = .paste
        mayAccept = nil
        await follow { await self.model.look(at: link) }
    }

    /// The person's yes to going in.
    public func goIn() async {
        guard let mayAccept, !model.isJoining else { return }
        await follow { await self.model.accept(mayAccept) }
    }

    private func follow(_ work: () async -> FriendChaptersModel.JoinStep) async {
        // A second tap sends nothing and changes nothing here.
        guard !model.isJoining else { return }
        turn += 1
        let mine = turn
        tried = text
        let step = await work()
        if mine == turn {
            switch step {
            case .stay:
                // Not let in any more, and no reason to say: asking helps.
                if model.notice == nil { page = .paste; mayAccept = nil }
            case .asked: isDone = true
            case .isIn: isDone = true
            case .mayAccept(let link):
                mayAccept = link
                page = .beforeGoingIn
            }
        }
        if step == .isIn { await model.refresh() }
    }
}
