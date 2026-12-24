import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A tiny HTTP server on this computer's loopback address, for tests: it
/// keeps each request it gets, whole, and answers with the text it is given.
final class LoopbackServer: @unchecked Sendable {
    enum Failure: Error { case notListening }

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var kept: [String] = []

    var requests: [String] { lock.withLock { kept } }

    init(answer: @escaping @Sendable (String) -> String) throws {
        #if canImport(Glibc)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        let listener = socket(AF_INET, stream, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard listener >= 0, ready else { throw Failure.notListening }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                let request = Self.read(connection)
                self?.keep(request)
                let bytes = Array(answer(request).utf8)
                _ = send(connection, bytes, bytes.count, 0)
                close(connection)
            }
        }
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func keep(_ request: String) {
        lock.withLock { kept.append(request) }
    }

    /// The head and as much body as it announces.
    private static func read(_ connection: Int32) -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
            let length = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            if data.count - end.upperBound >= length { break }
        }
        return String(decoding: data, as: UTF8.self)
    }
}
