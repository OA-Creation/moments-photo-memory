// high-risk: privacy: the connection small pictures and words of a chapter go out through
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The connection a drawn film is written over. It follows no redirect: the
/// chapter goes only to the address in Settings › AI. Letting go of the answer
/// (the person stops, or the reader is done) closes the connection at once, so
/// the service stops writing, and charging, too.
///
/// Known limit: when a relay leaves out `Content-Type`, Apple's network code
/// holds the first few hundred bytes back until more has come. No shorter time
/// limit is set for that: a model may rightly think for minutes before its first word.
public enum DrawnFilmConnection {
    /// The longest one answer may take. The trial films took under seven minutes.
    static let longest: Double = 60 * 60
    /// More than this without a line break is no answer.
    static let longestLine = 4 * 1024 * 1024

    public static func open(_ request: URLRequest) async throws -> AIStreamedReply {
        try await open(request, silence: DrawnFilmRequest.longestSilence)
    }

    static func open(_ request: URLRequest, silence: Double) async throws -> AIStreamedReply {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = silence
        configuration.timeoutIntervalForResource = longest
        var request = request
        request.timeoutInterval = silence
        let wire = Wire()
        let session = URLSession(configuration: configuration, delegate: wire, delegateQueue: nil)
        let task = session.dataTask(with: request)
        // The session holds its delegate until its last task has ended.
        session.finishTasksAndInvalidate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                wire.begin(task, continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// The system calls it on one queue, one call after the other. Only
    /// `begin` comes from elsewhere, and a task that was stopped before it
    /// began may be reported as ended before, or while, `begin` runs.
    private final class Wire: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        /// Both only under the lock.
        private var opening: CheckedContinuation<AIStreamedReply, any Error>?
        private var hasEnded = false
        private var lines: AsyncThrowingStream<String, any Error>.Continuation?
        private var rest = Data()

        func begin(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<AIStreamedReply, any Error>) {
            let isLate: Bool = lock.withLock {
                if !hasEnded { opening = continuation }
                return hasEnded
            }
            // Nobody would answer any more: the person would wait for ever.
            if isLate { return continuation.resume(throwing: URLError(.cancelled)) }
            task.resume()
        }

        /// Whoever takes it answers it, so it is answered once.
        private func takeOpening(atEnd: Bool = false) -> CheckedContinuation<AIStreamedReply, any Error>? {
            lock.withLock {
                if atEnd { hasEnded = true }
                defer { opening = nil }
                return opening
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            answer(response, of: task)
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            if let response = response as? HTTPURLResponse { answer(response, of: dataTask) }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard lines != nil else { return }
            rest.append(data)
            var start: Data.Index = rest.startIndex
            while let end = rest[start...].firstIndex(of: 0x0A) {
                hand(rest[start..<end])
                start = rest.index(after: end)
            }
            rest = Data(rest[start...])
            if rest.count > DrawnFilmConnection.longestLine {
                lines?.finish(throwing: URLError(.dataLengthExceedsMaximum))
                lines = nil
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if !rest.isEmpty { hand(rest) }
            rest = Data()
            takeOpening(atEnd: true)?.resume(throwing: error ?? URLError(.badServerResponse))
            lines?.finish(throwing: error)
            lines = nil
        }

        private func answer(_ response: HTTPURLResponse, of task: URLSessionTask) {
            guard let opening = takeOpening() else { return }
            var headers: [String: String] = [:]
            for (name, value) in response.allHeaderFields { headers["\(name)"] = "\(value)" }
            let (stream, continuation) = AsyncThrowingStream<String, any Error>.makeStream()
            continuation.onTermination = { _ in task.cancel() }
            lines = continuation
            opening.resume(returning: AIStreamedReply(status: response.statusCode, headers: headers, lines: stream))
        }

        private func hand(_ line: Data) {
            let text = String(decoding: line, as: UTF8.self)
            lines?.yield(text.hasSuffix("\r") ? String(text.dropLast()) : text)
        }
    }
}
