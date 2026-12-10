import Foundation

/// One question's leave to go, for `AIBatch`: once the batch stops, a
/// question not on its way is called off (not sent yet, or waiting to go
/// again after a slow-down or the service's trouble), and none is sent
/// again. `AIBatch` asks each question with its permit as `current`, and
/// `AIThrottle` uses it right before the request goes and says when it is
/// back, so the code between them needs to know nothing of it.
public final class AIBatchPermit: @unchecked Sendable {
    /// The permit of the question being asked, if a batch asks it.
    @TaskLocal public static var current: AIBatchPermit?

    private let lock = NSLock()
    private var onItsWay = false
    private var withdrawn = false

    public init() {}

    /// Called right before the question goes: throws `CancellationError`
    /// once the batch has stopped.
    public func use() throws {
        lock.lock()
        defer { lock.unlock() }
        if withdrawn { throw CancellationError() }
        onItsWay = true
    }

    /// The request came back, answered or not: off the wire until it goes
    /// again, if it does.
    public func sent() {
        lock.lock()
        defer { lock.unlock() }
        onItsWay = false
    }

    /// The batch stopped: a question back from the service is not sent
    /// again (`AIThrottle`).
    public var isWithdrawn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return withdrawn
    }

    /// The batch stopped: true when the question is not on its way now
    /// (never sent, or waiting to go again), so it may be called off.
    func withdraw() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        withdrawn = true
        return !onItsWay
    }
}

/// Asks a model about many things, the chapter kinds after a big import
/// say: each is made ready in turn, in order (its photos looked at), and
/// asked as soon as it is ready while the next is made ready; the answers
/// are handled in turn as they come, on the caller's actor. How many
/// questions are out at once is the service's throttle's to say
/// (`AIThrottle`); `oneAtATime` asks the next only once the last is
/// answered (the on-device model).
///
/// Until a question comes back answered, the batch goes one at a time too,
/// with one made ready ahead: a wrong key or an empty balance costs one
/// request and next to no photos looked at, however open the service's
/// lanes were. An answer that is no answer to the caller (in the wrong form,
/// say) is a failure `ask` throws, so it is met a second time before the
/// rest are asked (the caller may take two in a row for the setup's).
public enum AIBatch {
    /// After an answer: go on, or stop asking (trouble with the setup or the
    /// service). Stopped, the questions not on their way are called off (not
    /// sent yet, or waiting to go again after a wait) and come to
    /// `notAsked`, with those never made ready; those on their way are
    /// answered as usual.
    public enum Next: Sendable { case goOn, stop }

    /// Questions made ready and not answered yet, at most, once one was
    /// answered: as many as a service ever has lanes, so the look ahead
    /// never holds the lanes back, and no more photos looked at for nothing
    /// when a batch stops early. One at a time, two.
    public static let mostAhead = AILanes.most

    private enum Event<Question: Sendable, Answer: Sendable>: Sendable {
        case ready(Int, Question?)
        case answered(Int, Question, Result<Answer, any Error>)
    }

    private struct Out<Answer: Sendable> {
        let permit: AIBatchPermit
        let task: Task<Answer, any Error>
    }

    /// Runs items `0..<count`, made ready in that order.
    ///
    /// - Parameters:
    ///   - prepare: makes item `index` ready to ask, one at a time; nil
    ///     leaves it out (it went meanwhile), and nothing more is said of it.
    ///   - ask: asks the question, through `AIThrottle` (which uses the
    ///     question's permit right before it goes) or one at a time; throws
    ///     for an answer that is none to the caller.
    ///   - answered: an answer or a failure, one at a time, as they come.
    ///   - notAsked: an item the batch stopped before it was answered (never
    ///     sent, or waiting to go again), with its question when it was made
    ///     ready, one at a time.
    ///
    /// Cancelled, it calls off every question out and says nothing more.
    public static func run<Question: Sendable, Answer: Sendable>(
        count: Int,
        oneAtATime: Bool = false,
        isolation: isolated (any Actor)? = #isolation,
        prepare: @escaping @Sendable (_ index: Int) async -> Question?,
        ask: @escaping @Sendable (_ question: Question) async throws -> Answer,
        answered: (_ index: Int, _ question: Question, _ result: Result<Answer, any Error>) async -> Next,
        notAsked: (_ index: Int, _ question: Question?) async -> Void
    ) async {
        guard count > 0 else { return }
        await withTaskGroup(of: Event<Question, Answer>.self) { group in
            var nextIndex = 0
            var preparing = false
            var stopped = false
            /// A question came back answered: the setup works, and the rest
            /// may go as the throttle lets them.
            var answeredOnce = false
            /// Made ready and not answered yet: out, or waiting for the one out.
            var unanswered = 0
            var out: [Int: Out<Answer>] = [:]
            var waiting: [(index: Int, question: Question)] = []

            /// One out at a time, the next made ready while the last is asked.
            func oneByOne() -> Bool { oneAtATime || !answeredOnce }
            func prepareNext() {
                let ahead = oneByOne() ? 2 : mostAhead
                guard !stopped, !preparing, nextIndex < count, unanswered < ahead else { return }
                preparing = true
                let index = nextIndex
                nextIndex += 1
                group.addTask { .ready(index, await prepare(index)) }
            }
            func send(_ index: Int, _ question: Question) {
                let permit = AIBatchPermit()
                // Its own task, so stopping can call off one question and
                // leave the others: the group's tasks are cancelled together.
                let task = Task {
                    try await AIBatchPermit.$current.withValue(permit) { try await ask(question) }
                }
                out[index] = Out(permit: permit, task: task)
                group.addTask {
                    let result = await withTaskCancellationHandler {
                        await task.result
                    } onCancel: {
                        task.cancel()
                    }
                    return .answered(index, question, result)
                }
            }

            prepareNext()
            while let event = await group.next() {
                // Called off as a whole: the group's tasks, and with them the
                // questions out, are cancelled; nothing more is said.
                guard !Task.isCancelled else { continue }
                switch event {
                case let .ready(index, question):
                    preparing = false
                    guard let question else { break }
                    if stopped {
                        await notAsked(index, question)
                    } else {
                        unanswered += 1
                        if oneByOne(), !out.isEmpty {
                            waiting.append((index, question))
                        } else {
                            send(index, question)
                        }
                    }
                case let .answered(index, question, result):
                    out[index] = nil
                    unanswered -= 1
                    if case .success = result { answeredOnce = true }
                    if stopped, case .failure(let error) = result, error is CancellationError {
                        await notAsked(index, question)
                    } else if await answered(index, question, result) == .stop, !stopped {
                        stopped = true
                        for question in out.values where question.permit.withdraw() {
                            question.task.cancel()
                        }
                        // Said at once, while what was sent comes back: what
                        // waited to be asked, then what was never made ready.
                        let held = waiting
                        waiting = []
                        for (index, question) in held where !Task.isCancelled {
                            await notAsked(index, question)
                        }
                        let rest = nextIndex..<count
                        nextIndex = count
                        for index in rest where !Task.isCancelled {
                            await notAsked(index, nil)
                        }
                    }
                    // One at a time, the next once none is out; else all
                    // that waited for the first answer.
                    while !stopped, !waiting.isEmpty, out.isEmpty || !oneByOne() {
                        let next = waiting.removeFirst()
                        send(next.index, next.question)
                    }
                }
                prepareNext()
            }
        }
    }
}
