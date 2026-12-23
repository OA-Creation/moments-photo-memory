import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Testing
@testable import MomentsCore

/// Against a small server on this machine, so what is proven is the connection itself.
@Suite(.timeLimit(.minutes(1))) struct DrawnFilmConnectionTests {
    @Test func linesArriveAsTheyAreSent() async throws {
        let server = try LocalServer { client in
            client.send("HTTP/1.1 200 OK\r\nX-Kind: test\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: 第一\r\n\r\nda")
            client.send("ta: two\nlast")
        }
        let reply = try await DrawnFilmConnection.open(server.request)
        #expect(reply.status == 200)
        #expect(reply.headers["X-Kind"] == "test")
        var lines: [String] = []
        for try await line in reply.lines { lines.append(line) }
        #expect(lines == ["data: 第一", "", "data: two", "last"])
    }

    @Test(arguments: [301, 302, 303, 307, 308]) func redirectIsNotFollowed(_ status: Int) async throws {
        let elsewhere = try LocalServer { $0.send("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nstolen") }
        let server = try LocalServer { client in
            client.send("HTTP/1.1 \(status) Moved\r\nLocation: \(elsewhere.url)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let reply = try await DrawnFilmConnection.open(server.request)
        #expect(reply.status == status)
        var body = ""
        for try await line in reply.lines { body += line }
        #expect(body.isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        #expect(elsewhere.visits == 0)
    }

    @Test func stoppingCutsTheConnection() async throws {
        let server = try LocalServer { client in
            client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: one\n")
            client.waitUntilClosed()
        }
        let (task, heard) = reading(server, until: 1)
        #expect(await heard.value)
        #expect(!server.wasClosed)
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(await server.closes())
    }

    /// Apple's network code holds back the start of an answer that does not
    /// say what it is. An answer of any length still comes as it is written.
    @Test func anAnswerThatDoesNotSayWhatItIsArrivesToo() async throws {
        let server = try LocalServer { client in
            client.send("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + String(repeating: "data: a piece of the film\n", count: 200))
            client.waitUntilClosed()
        }
        let (task, heard) = reading(server, until: 100)
        #expect(await heard.value)
        task.cancel()
        _ = try? await task.value
        #expect(await server.closes())
    }

    /// Reads on until it is cancelled. `heard`: whether `count` lines came
    /// within ten seconds; false at once when the connection fails.
    private func reading(_ server: LocalServer, until count: Int) -> (task: Task<Void, any Error>, heard: Task<Bool, Never>) {
        let (lines, hear) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { hear.finish() }
            let reply = try await DrawnFilmConnection.open(server.request)
            for try await _ in reply.lines { hear.yield() }
            try Task.checkCancellation()
        }
        let heard = Task {
            let limit = Task {
                try await Task.sleep(for: .seconds(10))
                hear.finish()
            }
            defer { limit.cancel() }
            var got = 0
            for await _ in lines {
                got += 1
                if got == count { return true }
            }
            return false
        }
        return (task, heard)
    }

    @Test func stoppingBeforeTheAnswerCutsTheConnection() async throws {
        let server = try LocalServer { $0.waitUntilClosed() }
        let task = Task { _ = try await DrawnFilmConnection.open(server.request) }
        for _ in 0..<1000 where server.visits == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(server.visits == 1)
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(await server.closes())
    }

    /// Stopped in the very moment it begins, it still ends: a run that never
    /// ends would leave the page drawing for ever. Rare, so it is tried often.
    @Test func stoppingWhileItBeginsEndsIt() async throws {
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:9/")))
        request.httpMethod = "POST"
        for turn in 0..<4_000 {
            let (ends, end) = AsyncStream<Bool>.makeStream()
            let task = Task { [request] in
                _ = try? await DrawnFilmConnection.open(request)
                end.yield(true)
            }
            for _ in 0..<(turn % 400) { sched_yield() }
            task.cancel()
            let limit = Task {
                try await Task.sleep(for: .seconds(5))
                end.yield(false)
            }
            defer { limit.cancel() }
            var ended = ends.makeAsyncIterator()
            guard await ended.next() == true else {
                Issue.record("try \(turn) never ended")
                return
            }
        }
    }

    @Test func silenceEndsIt() async throws {
        let server = try LocalServer { $0.waitUntilClosed() }
        await #expect(throws: (any Error).self) { _ = try await DrawnFilmConnection.open(server.request, silence: 1) }
    }
}

/// Answers each visit on a thread of its own.
private final class LocalServer: @unchecked Sendable {
    struct Client {
        let socket: Int32
        let server: LocalServer

        func send(_ text: String) {
            let bytes = Array(text.utf8)
            _ = write(socket, bytes, bytes.count)
        }

        /// Returns when the other side has let go.
        func waitUntilClosed() {
            var byte: UInt8 = 0
            while read(socket, &byte, 1) > 0 {}
            server.lock.withLock { server.closed = true }
        }
    }

    private let socket: Int32
    private let port: UInt16
    fileprivate let lock = NSLock()
    fileprivate var closed = false
    private var visited = 0

    var url: String { "http://127.0.0.1:\(port)/v1/messages" }
    var visits: Int { lock.withLock { visited } }
    var wasClosed: Bool { lock.withLock { closed } }

    var request: URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        return request
    }

    init(_ answer: @escaping @Sendable (Client) -> Void) throws {
        #if canImport(Glibc)
        let listening = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let listening = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound: Int32 = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard bind(listening, address, size) == 0, listen(listening, 8) == 0 else { return -1 }
                return getsockname(listening, address, &size)
            }
        }
        guard listening >= 0, bound == 0 else { throw URLError(.cannotConnectToHost) }
        socket = listening
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(listening, nil, nil)
                guard client >= 0, let self else { return }
                #if !canImport(Glibc)
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                #endif
                self.lock.withLock { self.visited += 1 }
                Thread.detachNewThread {
                    // The request itself, up to the end of its two-byte body.
                    var got: [UInt8] = []
                    var byte: UInt8 = 0
                    while !got.suffix(6).elementsEqual(Array("\r\n\r\n{}".utf8)), read(client, &byte, 1) > 0 { got.append(byte) }
                    answer(Client(socket: client, server: self))
                    close(client)
                }
            }
        }
    }

    /// Whether the other side lets go within five seconds.
    func closes() async -> Bool {
        for _ in 0..<500 where !wasClosed { try? await Task.sleep(for: .milliseconds(10)) }
        return wasClosed
    }

    deinit { shutdown(socket, Int32(2)); close(socket) }
}
