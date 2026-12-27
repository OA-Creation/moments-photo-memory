// high-risk: privacy: hands a chapter's words and small pictures to the owner's relay, for a run on the owner's own subscription
import Foundation

/// One request of a drawn film, answered by a cloud run on the owner's Claude
/// subscription instead of by an AI service with a key: the request goes to
/// the owner's film relay as a package, the relay wakes the run, the run
/// writes the answer back there, and it is collected and deleted.
///
/// The answer comes whole at the end, not word by word. TRIAL: nothing in
/// the app calls it.
public struct DrawnFilmRelay: Sendable {
    /// What the run hands back.
    static let answerFile = "answer.txt"
    /// The relay gives a run up after three hours.
    public static let relaysLimit: Duration = .seconds(3 * 60 * 60)

    public enum Moment: Equatable, Sendable {
        /// The relay has the request, under this job.
        case sent(String)
        /// A new state or step of the run.
        case step(String)
        /// Where the run's record is on claude.ai.
        case session(URL)
        case collected
    }

    private let client: FilmRelayClient
    private let model: String?
    private let longest: Duration
    private let pause: @Sendable () async throws -> Void
    private let told: @Sendable (Moment) -> Void

    /// `model`: one the relay offers; nil for its own choice. `longest`: how
    /// long one answer may take, from the moment the relay has the request.
    public init(
        client: FilmRelayClient, model: String? = nil, longest: Duration = DrawnFilmRelay.relaysLimit,
        pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(15)) },
        told: @escaping @Sendable (Moment) -> Void = { _ in }
    ) {
        self.client = client
        self.model = model
        self.longest = longest
        self.pause = pause
        self.told = told
    }

    /// Asks once. Only the owner's own device may: a partner's request would
    /// run on somebody else's subscription.
    public func ask(_ request: DrawnFilmRequest) async throws -> String {
        let package = try Self.package(request)
        let id = try await failing { () async throws -> String in
            let status = try await client.status()
            guard status.isOwner else { throw AIFailure(.forbidden, detail: "only the owner's device may use the subscription") }
            guard !status.paused else { throw AIFailure(.overloaded, detail: "the relay is paused: \(status.pause?.reason ?? "")") }
            // No title and no chapter id: the relay's list says nothing about the chapter.
            return try await client.createJob(FilmRelayClient.NewJob(kind: .draw, note: Self.brief, model: model)).id
        }
        do {
            _ = try await failing { try await client.uploadPackage(job: id, package: package) }
            told(.sent(id))
            let end = ContinuousClock.now + longest
            try await wait(for: id, until: end)
            // Written and paid for: a lost connection must not lose it.
            let answer = try await patiently(until: end) { try await client.output(job: id, name: Self.answerFile) }
            guard let text = String(data: answer, encoding: .utf8), !text.isEmpty else { throw AIFailure(.badAnswer, detail: "the answer is no text") }
            told(.collected)
            await letGo(id)
            return text
        } catch {
            // Stopped or failed: nothing of the chapter stays there, and a
            // run still at work can no longer hand anything in.
            await letGo(id)
            try Task.checkCancellation()
            throw error
        }
    }

    private func wait(for id: String, until end: ContinuousClock.Instant) async throws {
        var last = ""
        var session: URL?
        while ContinuousClock.now < end {
            let job = try await patiently(until: end) { try await client.job(id) }
            let now = [job.status?.rawValue, job.step].compactMap { $0 }.joined(separator: " ")
            if now != last { told(.step(now)) }
            last = now
            if session == nil, let address = job.sessionURL {
                session = address
                told(.session(address))
            }
            if job.status == .done { return }
            if job.status == .failed { throw Self.failure(ofJob: job.error ?? "") }
            try await pause()
        }
        throw AIFailure(.timedOut)
    }

    /// Asks the relay again while there is no connection: the run goes on
    /// without this device.
    private func patiently<T: Sendable>(until end: ContinuousClock.Instant, _ step: () async throws -> T) async throws -> T {
        while true {
            try Task.checkCancellation()
            do {
                return try await step()
            } catch FilmRelayError.offline where ContinuousClock.now < end {
                try await pause()
            } catch { throw Self.failure(error) }
        }
    }

    /// Also when the person stopped: a cancelled task sends nothing by itself.
    private func letGo(_ id: String) async {
        let client = self.client
        await Task.detached { try? await client.deleteJob(id) }.value
    }

    private func failing<T: Sendable>(_ step: () async throws -> T) async throws -> T {
        do { return try await step() } catch { throw Self.failure(error) }
    }

    static func failure(_ error: any Error) -> any Error {
        switch error {
        case FilmRelayError.offline: AIFailure(.offline)
        case FilmRelayError.notJoined: AIFailure(.notSetUp)
        case FilmRelayError.refused(let status, let code): AIFailure(status == 401 || status == 403 ? .forbidden : .serverError, status: status, detail: code)
        case FilmRelayError.badAnswer: AIFailure(.badAnswer)
        default: error
        }
    }

    /// The relay's own words for why a run ended. `fire-401`: the trigger
    /// token is dead, which only the owner can put right.
    static func failure(ofJob code: String) -> AIFailure {
        switch code {
        case "fire-401", "fire-403", "fire-404", "model-not-set-up": AIFailure(.badKey, detail: code)
        case "timed-out": AIFailure(.timedOut, detail: code)
        default: AIFailure(.other, detail: code)
        }
    }

    // MARK: What goes

    /// `system.txt`, `talk.md` and the pictures the talk names: nothing that
    /// is not in the request.
    static func package(_ request: DrawnFilmRequest) throws -> Data {
        var pictures: [Data] = []
        var talk = ""
        for turn in request.turns {
            talk += turn.isModel ? "===== YOU, EARLIER =====\n" : "===== USER =====\n"
            for part in turn.parts {
                switch part {
                case .text(let text): talk += text + "\n"
                case .picture(let picture):
                    // One shown again is the same file.
                    let index = pictures.firstIndex(of: picture.jpeg) ?? pictures.count
                    if index == pictures.count { pictures.append(picture.jpeg) }
                    talk += "[picture-\(index + 1).jpg]\n"
                }
            }
        }
        // The owner's limit, as for a request to a service.
        guard pictures.count <= DrawnFilmPacket.photoLimit else { throw AIFailure(.badRequest, detail: "too many pictures") }
        var zip = FilmZipWriter()
        try zip.add("system.txt", Data(request.system.utf8))
        try zip.add("talk.md", Data(talk.utf8))
        for (index, jpeg) in pictures.enumerated() { try zip.add("picture-\(index + 1).jpg", jpeg) }
        return try zip.finished()
    }

    /// The job's note, which the relay cuts at 2,000 characters.
    static let brief = """
    This is not a film to render. The Moments app draws the film itself and needs one written answer. Skip the kit, the script and the rendering steps of STUDIO.md; its privacy rules and the way to talk to the relay stay as they are.

    The package is a zip with:
    - system.txt: the instructions for this answer.
    - talk.md: the talk so far. USER is the app. YOU, EARLIER, if there is one, is what you answered before. [picture-N.jpg] marks where a picture stands.
    - picture-N.jpg: the pictures.

    1. Unpack it in /tmp/job. Report progress with step "drawing".
    2. Read system.txt whole, talk.md whole, and look at every picture.
    3. Answer the last USER part exactly in the format system.txt asks for. Think, then write; do not run, test or render the code.
    4. Write the whole answer with the Write tool to /tmp/job/answer.txt: the answer and nothing else, no greeting, no explanation, no Markdown fence unless system.txt asks for one.
    5. PUT it to out/answer.txt, call done with ok true, and delete /tmp/job.

    If you cannot answer, call done with ok false and a short reason that names nothing from the chapter.
    """
}
