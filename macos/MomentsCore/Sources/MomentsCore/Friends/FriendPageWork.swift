// high-risk: sharing: that one click of a page about friends does its work once
import Foundation
import Observation

/// The work behind the buttons of one open page, one at a time. The one place
/// that says whether the page is working. That starts in the turn of the
/// click, and it ends in the turn in which the page takes the answer. A second
/// click before, between or after finds the page either working or showing the
/// answer: it is neither lost nor does it do the same thing twice.
@MainActor
@Observable
final class FriendPageWork {
    private(set) var isWorking = false
    /// The page went away: nothing begins any more, and no answer reaches it.
    private(set) var isClosed = false
    /// Goes up with each work, so that an older answer doesn't reach the page.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var cancels: [Int: () -> Void] = [:]
    @ObservationIgnored private var last: Task<Void, Never>?

    /// Whether anything still runs, also what another work displaced.
    var hasUnfinished: Bool { !cancels.isEmpty }

    /// Once nothing runs. What the caller begins in the same turn is the next.
    func idle() async {
        while isWorking, let last { await last.value }
    }

    /// Each work is a task of its own, so that it can be called off.
    /// - Parameters:
    ///   - displacing: begins although something runs. That goes on, unless it
    ///     had not begun yet, but its answer doesn't reach the page.
    ///   - end: shows the answer. Never do that after awaiting this.
    /// - Returns: nil if the work never began.
    @discardableResult
    func run<Answer: Sendable>(
        displacing: Bool = false, _ work: @escaping @MainActor () async -> Answer, end: @escaping @MainActor (Answer) -> Void = { _ in }
    ) async -> Answer? {
        guard !isClosed, displacing || !isWorking else { return nil }
        turn += 1
        let mine = turn
        isWorking = true
        let task = Task { () -> Answer? in
            defer { self.cancels[mine] = nil }
            guard !self.isClosed, mine == self.turn else { return nil }
            let answer = await work()
            if !self.isClosed, mine == self.turn {
                self.isWorking = false
                end(answer)
            }
            return answer
        }
        cancels[mine] = { task.cancel() }
        last = Task { _ = await task.value }
        return await task.value
    }

    func cancel() { cancels.values.forEach { $0() } }

    func close() {
        isClosed = true
        isWorking = false
        cancel()
    }
}
