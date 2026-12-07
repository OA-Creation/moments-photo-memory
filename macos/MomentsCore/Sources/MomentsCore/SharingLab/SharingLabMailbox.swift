// not-high-risk: the sharing lab's mailbox between its test script and a debug build
import Foundation

// The sharing lab drives a debug build of the app from a script, so two
// test Apple accounts can run the whole sharing flow (invite, accept,
// share a trip, write, rename, unshare, leave) with nobody at either Mac.
// See docs/sharing-lab.md. This file is only the mailbox the script and
// the app talk through: plain files in a folder both can see.
//
//   <folder>/inbox/<n>.json   a command the script wrote
//   <folder>/outbox/<n>.json  the app's answer to it
//   <folder>/hello.json       written once the app is listening
//
// A command is answered once: its answer is written (atomically) before
// the command file is removed, so an app that quits halfway answers it
// again at the next launch rather than never.

/// A JSON value: what a lab answer carries.
public enum SharingLabValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([SharingLabValue])
    case object([String: SharingLabValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SharingLabValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: SharingLabValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public static func int(_ value: Int) -> SharingLabValue { .number(Double(value)) }

    public static func optional(_ value: String?) -> SharingLabValue {
        value.map { .string($0) } ?? .null
    }
}

public struct SharingLabCommand: Equatable, Sendable, Codable {
    public var id: String
    public var op: String
    public var args: [String: String]

    public init(id: String, op: String, args: [String: String] = [:]) {
        self.id = id
        self.op = op
        self.args = args
    }

    public func argument(_ name: String) throws -> String {
        guard let value = args[name], !value.isEmpty else { throw SharingLabError.missingArgument(name) }
        return value
    }
}

public struct SharingLabAnswer: Equatable, Sendable, Codable {
    public var id: String
    public var op: String
    public var ok: Bool
    public var error: String?
    public var seconds: Double
    public var result: [String: SharingLabValue]

    public init(id: String, op: String, ok: Bool, error: String? = nil, seconds: Double, result: [String: SharingLabValue] = [:]) {
        self.id = id
        self.op = op
        self.ok = ok
        self.error = error
        self.seconds = seconds
        self.result = result
    }
}

public enum SharingLabError: Error, Equatable, CustomStringConvertible {
    case missingArgument(String)
    case unknownOperation(String)
    case notFound(String)
    case refused(String)

    public var description: String {
        switch self {
        case .missingArgument(let name): return "missing argument '\(name)'"
        case .unknownOperation(let op): return "unknown operation '\(op)'"
        case .notFound(let what): return "not found: \(what)"
        case .refused(let why): return "refused: \(why)"
        }
    }
}

/// The folder the script and the app share.
public struct SharingLabMailbox: Sendable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    public var inbox: URL { folder.appending(path: "inbox", directoryHint: .isDirectory) }
    public var outbox: URL { folder.appending(path: "outbox", directoryHint: .isDirectory) }
    public var hello: URL { folder.appending(path: "hello.json") }

    public func prepare() throws {
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
    }

    /// Says the app is listening, with whatever the script should know
    /// before its first command.
    public func sayHello(_ values: [String: SharingLabValue]) throws {
        try prepare()
        try Self.encoder.encode(values).write(to: hello, options: .atomic)
    }

    /// The commands waiting, oldest first. A file that is not (yet) a whole
    /// command is left for the next look: the script may still be writing it.
    /// A command's id is its file's name, whatever the file says, so the
    /// answer goes under that name and that file is the one removed.
    public func waiting() -> [SharingLabCommand] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []
        return names
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted { Self.order($0) < Self.order($1) }
            .compactMap { name in
                guard let data = try? Data(contentsOf: inbox.appending(path: name)),
                      var command = try? JSONDecoder().decode(SharingLabCommand.self, from: data) else { return nil }
                command.id = String(name.dropLast(5))
                return command
            }
    }

    /// Writes the answer, then removes the command it answers.
    public func answer(_ answer: SharingLabAnswer) throws {
        try prepare()
        try Self.encoder.encode(answer).write(to: outbox.appending(path: "\(answer.id).json"), options: .atomic)
        try? FileManager.default.removeItem(at: inbox.appending(path: "\(answer.id).json"))
    }

    /// Answers every waiting command in order with `handler`; a thrown
    /// error becomes a failed answer carrying its description. Returns how
    /// many were answered.
    @discardableResult
    public func process(
        clock: () -> Double = { ProcessInfo.processInfo.systemUptime },
        _ handler: (SharingLabCommand) async throws -> [String: SharingLabValue]
    ) async -> Int {
        var answered = 0
        for command in waiting() {
            let started = clock()
            var answer = SharingLabAnswer(id: command.id, op: command.op, ok: true, seconds: 0)
            do {
                answer.result = try await handler(command)
            } catch {
                answer.ok = false
                answer.error = String(describing: error)
            }
            answer.seconds = max(0, clock() - started)
            if (try? self.answer(answer)) != nil { answered += 1 }
        }
        return answered
    }

    /// Numbered files in number order (2 before 10), anything else by name.
    static func order(_ name: String) -> (Int, String) {
        (Int(name.dropLast(5)) ?? Int.max, name)
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
