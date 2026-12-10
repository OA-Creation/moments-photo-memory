import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Signs requests for the film relay with this device's key. The key itself
/// lives in the Keychain on the Mac; the package only needs a signature.
public protocol FilmRelaySigner: Sendable {
    var deviceID: String { get }
    func signature(for message: Data) throws -> Data
}

/// What a device signs: `METHOD\nPATH\nTIME\nsha256(body)` (the relay's
/// `verifyDevice`). TIME is milliseconds and grows with every request, so a
/// request can never be sent twice.
public enum FilmRelaySignature {
    public static func message(method: String, path: String, time: Int64, body: Data) -> Data {
        Data("\(method)\n\(path)\n\(time)\n\(FilmHash.sha256Hex(body))".utf8)
    }
}

/// Hands out request times: now in milliseconds, but always later than the
/// previous one.
public final class FilmRelayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Int64 = 0
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    public func next() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        last = max(Int64((now().timeIntervalSince1970 * 1000).rounded(.down)), last + 1)
        return last
    }
}

/// The relay as this device sees it.
public struct FilmRelayStatus: Equatable, Sendable {
    public struct Model: Equatable, Sendable, Identifiable {
        public var id: String
        public var label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public var deviceID: String
    public var deviceName: String
    /// The device that set the relay up (the owner's), as opposed to one invited by it.
    public var isOwner: Bool
    /// Why the relay stopped waking the cloud task, owner only: it pauses
    /// itself when it is woken too often or runs keep failing, and holds
    /// new jobs until the owner resumes it. The partner never sees this.
    public struct Pause: Equatable, Sendable {
        /// `too-many-wakes`, `repeated-failures` or `admin` (paused on the server).
        public var reason: String
        public var since: Date?
    }

    public var pause: Pause?
    public var models: [Model]
    public var defaultModel: String?

    public var paused: Bool { pause != nil }
}

public struct FilmRelayDevice: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var isOwner: Bool
    public var added: Date?
    /// Jobs this (partner) device asks for start without the owner's yes.
    public var autoConfirm: Bool = false
}

/// One job on the relay: a character sheet, a script, a film, a change.
public struct FilmJob: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case character, sample, script, draw, revise
    }

    public enum Status: String, Sendable {
        /// Created, package not uploaded yet.
        case new
        /// Waits for the owner to say yes (shown to the owner only).
        case waiting
        /// What the partner sees while it waits or is held.
        case preparing
        /// Waiting for its turn (a busy task, or the relay paused itself; owner only).
        case queued
        case running
        case done
        case failed
    }

    public struct Request: Equatable, Sendable {
        /// A file name the run asked for, such as `p012.jpg`.
        public var name: String
        public var reason: String
    }

    public var id: String
    public var kind: Kind?
    public var status: Status?
    /// `preparing`, `script`, `drawing`, `checking`, `encoding`.
    public var step: String?
    /// One short line from the run, for the progress row.
    public var text: String?
    public var outputs: [String]
    public var requests: [Request]
    public var createdAt: Date?
    public var finishedAt: Date?
    /// The relay's error code when it failed (`try-again` for the partner when it was never confirmed).
    public var error: String?
    /// The claude.ai session, owner only.
    public var sessionURL: URL?
    /// `owner` or `partner`: who asked for it (owner only).
    public var by: String?
    /// What the app sent when it made the job; an older relay leaves them out.
    public var title: String?
    public var style: String?
    /// The model ID the relay used (or will use) for this job; nil on older relays.
    public var model: String? = nil
    /// The chapter's id, so the other Mac knows which chapter a job is for.
    public var chapter: String?
    /// Started without the owner's yes, because the partner's device is set
    /// to auto-confirm (owner only).
    public var autoConfirmed: Bool = false
    /// Asked for by this device (false: the other person's, shared with it).
    public var mine: Bool = true
    /// A shared chapter's job: both people's Macs see it and fetch what it
    /// makes; the relay deletes it once each side has.
    public var share: Bool = false
}

public enum FilmRelayError: Error, Equatable, Sendable {
    /// No connection, or it timed out.
    case offline
    /// The relay answered with an error code (`bad-invite`, `paused-by-admin`, `unknown-device`…).
    case refused(status: Int, code: String)
    /// An answer that isn't what the relay sends.
    case badAnswer
    /// No device key yet.
    case notJoined
}

/// The app's side of the film relay (`relay/server.js` in the film studio).
/// Everything but joining is signed by the device key.
public struct FilmRelayClient: Sendable {
    /// Sends a request; answers the body and the HTTP status.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    public var base: URL
    public var signer: (any FilmRelaySigner)?
    public var clock: FilmRelayClock
    public var transport: Transport

    public init(base: URL, signer: (any FilmRelaySigner)?, clock: FilmRelayClock = FilmRelayClock(), transport: @escaping Transport = FilmRelayClient.urlSession) {
        self.base = base
        self.signer = signer
        self.clock = clock
        self.transport = transport
    }

    public static let urlSession: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // MARK: Joining and the relay

    public struct Joined: Equatable, Sendable {
        public var deviceID: String
        public var isOwner: Bool
    }

    /// Joins with an invite's one-time code and this device's public key
    /// (32 raw Ed25519 bytes). The only unsigned request.
    public func join(code: String, deviceName: String, publicKey: Data) async throws -> Joined {
        let body = try json(["code": code, "name": String(deviceName.prefix(60)), "publicKey": publicKey.base64EncodedString()])
        let object = try objectAnswer(try await send("POST", "/v1/join", body: body, signed: false))
        guard let id = object["deviceId"] as? String, !id.isEmpty else { throw FilmRelayError.badAnswer }
        return Joined(deviceID: id, isOwner: object["owner"] as? Bool ?? false)
    }

    public func status() async throws -> FilmRelayStatus {
        let object = try objectAnswer(try await send("GET", "/v1/me"))
        guard let device = object["device"] as? [String: Any], let id = device["id"] as? String else { throw FilmRelayError.badAnswer }
        let models = (object["models"] as? [[String: Any]] ?? []).compactMap { model -> FilmRelayStatus.Model? in
            guard let id = model["id"] as? String else { return nil }
            return FilmRelayStatus.Model(id: id, label: model["label"] as? String ?? id)
        }
        let pause = (object["paused"] as? [String: Any]).map {
            FilmRelayStatus.Pause(reason: $0["reason"] as? String ?? "", since: Self.date($0["since"]))
        }
        return FilmRelayStatus(
            deviceID: id,
            deviceName: device["name"] as? String ?? "",
            isOwner: device["owner"] as? Bool ?? false,
            pause: pause,
            models: models,
            defaultModel: object["defaultModel"] as? String
        )
    }

    /// The owner lifts a pause the relay put on itself; held jobs then start
    /// in the order they were made. A pause made on the server answers
    /// `paused-by-admin`.
    public func resume() async throws {
        _ = try await send("POST", "/v1/resume", body: Data("{}".utf8))
    }

    /// A one-time invite for the partner's device (owner only, 24 hours).
    /// With `autoConfirm`, the device that joins with it starts its jobs
    /// without the owner's yes (the owner can turn that off later).
    public func makeInvite(autoConfirm: Bool = false) async throws -> FilmInvite {
        let data = try await send("POST", "/v1/invites", body: try json(["autoConfirm": autoConfirm]))
        var object = try objectAnswer(data)
        object["type"] = FilmInvite.type
        guard object["relay"] is String, let fixed = try? JSONSerialization.data(withJSONObject: object),
              case .success(let invite) = FilmInvite.parse(fixed) else { throw FilmRelayError.badAnswer }
        return invite
    }

    public func devices() async throws -> [FilmRelayDevice] {
        let object = try objectAnswer(try await send("GET", "/v1/devices"))
        return (object["devices"] as? [[String: Any]] ?? []).compactMap { device in
            guard let id = device["id"] as? String else { return nil }
            return FilmRelayDevice(id: id, name: device["name"] as? String ?? "", isOwner: device["owner"] as? Bool ?? false, added: Self.date(device["added"]),
                                   autoConfirm: device["autoConfirm"] as? Bool ?? false)
        }
    }

    /// Turns auto-confirm on or off for a partner's device (owner only).
    public func setAutoConfirm(device id: String, _ on: Bool) async throws {
        _ = try await send("PATCH", "/v1/devices/\(try Self.pathPart(id))", body: try json(["autoConfirm": on]))
    }

    public func removeDevice(_ id: String) async throws {
        _ = try await send("DELETE", "/v1/devices/\(try Self.pathPart(id))")
    }

    // MARK: Jobs

    public struct NewJob: Equatable, Sendable {
        public var kind: FilmJob.Kind
        public var title: String?
        public var style: String?
        public var note: String?
        public var model: String?
        public var chapter: String?
        /// The chapter is shared: the other person's Mac gets the script and the film too.
        public var share: Bool

        public init(kind: FilmJob.Kind, title: String? = nil, style: String? = nil, note: String? = nil, model: String? = nil,
                    chapter: String? = nil, share: Bool = false) {
            self.kind = kind
            self.title = title
            self.style = style
            self.note = note
            self.model = model
            self.chapter = chapter
            self.share = share
        }
    }

    public func createJob(_ job: NewJob) async throws -> FilmJob {
        var object: [String: Any] = ["kind": job.kind.rawValue]
        if let title = job.title { object["title"] = title }
        if let style = job.style { object["style"] = style }
        if let note = job.note { object["note"] = note }
        if let model = job.model { object["model"] = model }
        if let chapter = job.chapter { object["chapter"] = chapter }
        object["share"] = job.share
        return try Self.job(try objectAnswer(try await send("POST", "/v1/jobs", body: try json(object))))
    }

    /// Uploads the chapter package; the relay then wakes the cloud task (or,
    /// for the partner, waits for the owner).
    public func uploadPackage(job id: String, package: Data) async throws -> FilmJob {
        let data = try await send("PUT", "/v1/jobs/\(try Self.pathPart(id))/package", body: package, contentType: "application/octet-stream")
        return try Self.job(try objectAnswer(data))
    }

    /// Answers a run's request for one clearer photo.
    public func uploadFile(job id: String, name: String, data: Data) async throws {
        _ = try await send("PUT", "/v1/jobs/\(try Self.pathPart(id))/files/\(try Self.pathPart(name))", body: data, contentType: "application/octet-stream")
    }

    public func job(_ id: String) async throws -> FilmJob {
        try Self.job(try objectAnswer(try await send("GET", "/v1/jobs/\(try Self.pathPart(id))")))
    }

    public func jobs() async throws -> [FilmJob] {
        let object = try objectAnswer(try await send("GET", "/v1/jobs"))
        return try (object["jobs"] as? [[String: Any]] ?? []).map(Self.job)
    }

    /// The owner's yes to a job the partner asked for.
    public func confirm(job id: String) async throws -> FilmJob {
        try Self.job(try objectAnswer(try await send("POST", "/v1/jobs/\(try Self.pathPart(id))/confirm", body: Data("{}".utf8))))
    }

    /// The owner's no, before the run starts; the partner sees a plain
    /// failure (`try-again`) that doesn't say who declined.
    public func decline(job id: String) async throws -> FilmJob {
        try Self.job(try objectAnswer(try await send("POST", "/v1/jobs/\(try Self.pathPart(id))/decline", body: Data("{}".utf8))))
    }

    public func output(job id: String, name: String) async throws -> Data {
        try await send("GET", "/v1/jobs/\(try Self.pathPart(id))/out/\(try Self.pathPart(name))")
    }

    /// Tells the relay this device has collected everything. A job that is
    /// not shared goes at once; a shared one once each side has collected it
    /// (or after seven days).
    public func deleteJob(_ id: String) async throws {
        _ = try await send("DELETE", "/v1/jobs/\(try Self.pathPart(id))")
    }

    // MARK: Plumbing

    func send(_ method: String, _ path: String, body: Data = Data(), contentType: String = "application/json", signed: Bool = true) async throws -> Data {
        guard let url = URL(string: base.absoluteString + path) else { throw FilmRelayError.badAnswer }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: body.count > 1_000_000 ? 600 : 30)
        request.httpMethod = method
        request.setValue("Moments-Film", forHTTPHeaderField: "User-Agent")
        if !body.isEmpty {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if signed {
            guard let signer else { throw FilmRelayError.notJoined }
            // The relay checks the path it received, which includes the base's own path.
            let signedPath = (url.path.isEmpty ? "/" : url.path)
            let time = clock.next()
            let signature = try signer.signature(for: FilmRelaySignature.message(method: method, path: signedPath, time: time, body: body))
            request.setValue(signer.deviceID, forHTTPHeaderField: "X-Device")
            request.setValue(String(time), forHTTPHeaderField: "X-Time")
            request.setValue(signature.base64EncodedString(), forHTTPHeaderField: "X-Sig")
        }
        let data: Data
        let status: Int
        do {
            (data, status) = try await transport(request)
        } catch {
            throw FilmRelayError.offline
        }
        guard (200..<300).contains(status) else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw FilmRelayError.refused(status: status, code: code ?? "http-\(status)")
        }
        return data
    }

    private func objectAnswer(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FilmRelayError.badAnswer }
        return object
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Ids and file names go into the path as they are; anything else is refused.
    static func pathPart(_ text: String) throws -> String {
        guard !text.isEmpty, text.count <= 81, !text.hasPrefix("."),
              text.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) })
        else { throw FilmRelayError.badAnswer }
        return text
    }

    static func date(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber else { return nil }
        return Date(timeIntervalSince1970: number.doubleValue / 1000)
    }

    static func job(_ object: [String: Any]) throws -> FilmJob {
        guard let id = object["id"] as? String else { throw FilmRelayError.badAnswer }
        let session = object["session"] as? [String: Any]
        return FilmJob(
            id: id,
            kind: (object["kind"] as? String).flatMap(FilmJob.Kind.init(rawValue:)),
            status: (object["status"] as? String).flatMap(FilmJob.Status.init(rawValue:)),
            step: object["step"] as? String,
            text: object["text"] as? String,
            outputs: object["outputs"] as? [String] ?? [],
            requests: (object["requests"] as? [[String: Any]] ?? []).compactMap { request in
                (request["name"] as? String).map { FilmJob.Request(name: $0, reason: request["reason"] as? String ?? "") }
            },
            createdAt: date(object["createdAt"]),
            finishedAt: date(object["finishedAt"]),
            error: object["error"] as? String,
            sessionURL: (session?["url"] as? String).flatMap(URL.init(string:)),
            by: object["by"] as? String,
            title: object["title"] as? String,
            style: object["style"] as? String,
            model: object["model"] as? String,
            chapter: object["chapter"] as? String,
            autoConfirmed: object["autoConfirmed"] as? Bool ?? false,
            mine: object["mine"] as? Bool ?? true,
            share: object["share"] as? Bool ?? false
        )
    }
}
