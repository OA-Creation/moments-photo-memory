import Foundation

/// The work behind a button of a page, as a task of its own, so that the page
/// can call it off. `end` takes the answer in the same turn in which the work
/// ends: what the page shows and whether it can be clicked change together.
/// Never do that after awaiting the task. A click may come first, and then it
/// is lost or does the same thing twice.
@MainActor
func friendPageWork<Answer: Sendable>(
    _ work: @escaping @MainActor () async -> Answer, end: @escaping @MainActor (Answer) -> Void
) -> Task<Answer, Never> {
    Task {
        let answer = await work()
        end(answer)
        return answer
    }
}
