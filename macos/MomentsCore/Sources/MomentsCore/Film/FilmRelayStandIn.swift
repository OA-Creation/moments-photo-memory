import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A relay that lives in memory, for tests and the app's UI tests: it
/// answers the app's calls the way the film studio's `relay/server.js`
/// does (signatures are not checked) and moves each job one step further
/// every time it is read, so a whole film can be followed in seconds with
/// no network and no Claude.
public final class FilmRelayStandIn: @unchecked Sendable {
    public struct Device: Equatable, Sendable {
        public var id: String
        public var name: String
        public var isOwner: Bool
        public var autoConfirm = false
    }

    private struct Job {
        var id: String
        var kind: FilmJob.Kind
        var device: String
        var byOwner: Bool
        var status: FilmJob.Status
        var steps: [(String, String)]
        var outputs: [String] = []
        var requests: [String] = []
        var answered: Set<String> = []
        var package: Data?
        var created: Int64
        var finished: Int64?
        var title: String?
        var style: String?
        var model: String?
        var chapter: String?
        var note: String?
        var error: String?
        var autoConfirmed = false
        var share = false
        var fetchedBy: Set<String> = []
    }

    public let address: URL
    public var ownerConfirm = true
    /// Why the stand-in holds new jobs (`too-many-wakes`, `admin`…); nil runs them.
    public var pauseReason: String?
    /// The files a finished job hands back, by kind: name → contents.
    public var outputs: [FilmJob.Kind: [String: Data]] = [:]
    /// Asks the Mac for this file during the first drawing step of a `draw` job.
    public var requestDuringDraw: String?
    /// The next job that runs fails at its first step.
    public var failNextRun = false
    /// Models advertised by `GET /v1/me`. Defaults to one model so single-model UI tests stay unchanged.
    public var models: [FilmRelayStatus.Model] = [FilmRelayStatus.Model(id: "standin", label: "Opus 5.5")]
    /// Default model ID returned by `GET /v1/me` and used when a job omits `model`.
    public var defaultModel: String? = "standin"

    private let lock = NSLock()
    private var devices: [Device] = []
    private var codes: [String: (owner: Bool, autoConfirm: Bool)] = [:]
    private var jobs: [String: Job] = [:]
    private var counter = 0
    /// Job ids differ between stand-ins, as on a real relay.
    private let tag = String(UUID().uuidString.prefix(6)).lowercased()
    private var clock: Int64 = 1_780_000_000_000

    public init(address: URL = URL(string: "https://film.relay.invalid")!) {
        self.address = address
    }

    /// An invite the stand-in accepts once.
    public func invite(owner: Bool) -> FilmInvite {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        let code = "standin-\(counter)"
        codes[code] = (owner, false)
        return FilmInvite(relay: address, code: code, expires: nil)
    }

    /// Adds a device directly, as if it had joined.
    @discardableResult
    public func addDevice(name: String, owner: Bool) -> Device {
        lock.lock(); defer { lock.unlock() }
        return newDevice(name: name, owner: owner)
    }

    public var deviceList: [Device] {
        lock.lock(); defer { lock.unlock() }
        return devices
    }

    /// A job as if `device` had asked for it and uploaded its package: a
    /// partner's waits for the owner's yes (or starts, with auto-confirm).
    @discardableResult
    public func addUploadedJob(kind: FilmJob.Kind, by device: Device, chapter: String?, title: String?, style: String?, model: String? = nil) -> String {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        let auto = ownerConfirm && !device.isOwner && device.autoConfirm
        let waits = ownerConfirm && !device.isOwner && !device.autoConfirm
        var job = Job(id: "standinjob" + tag + String(format: "%06d", counter), kind: kind, device: device.id, byOwner: device.isOwner,
                      status: waits ? .waiting : .queued, steps: Self.steps(kind), package: Data([0]), created: clock,
                      title: title, style: style, model: model ?? defaultModel ?? models.first?.id, chapter: chapter)
        job.autoConfirmed = auto
        jobs[job.id] = job
        if !waits { start(job.id) }
        return job.id
    }

    public func package(of jobID: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return jobs[jobID]?.package
    }

    /// What a job was asked for: its kind, style and note.
    public func request(of jobID: String) -> (kind: FilmJob.Kind, style: String?, note: String?)? {
        lock.lock(); defer { lock.unlock() }
        return jobs[jobID].map { ($0.kind, $0.style, $0.note) }
    }

    /// The model ID recorded on a job.
    public func model(of jobID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return jobs[jobID]?.model
    }

    public func status(of jobID: String) -> FilmJob.Status? {
        lock.lock(); defer { lock.unlock() }
        return jobs[jobID]?.status
    }

    public func answeredFiles(of jobID: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return jobs[jobID]?.answered ?? []
    }

    public var transport: FilmRelayClient.Transport {
        { [self] request in self.answer(request) }
    }

    // MARK: Answers

    private func newDevice(name: String, owner: Bool, autoConfirm: Bool = false) -> Device {
        counter += 1
        let device = Device(id: "dstandin\(counter)", name: name, isOwner: owner, autoConfirm: autoConfirm)
        devices.append(device)
        return device
    }

    private func json(_ object: Any, _ status: Int = 200) -> (Data, Int) {
        ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data(), status)
    }

    private func refuse(_ status: Int, _ code: String) -> (Data, Int) { json(["error": code], status) }

    private func publicJob(_ job: Job, owner: Bool, device: String) -> [String: Any] {
        let held: Set<FilmJob.Status> = [.waiting, .queued]
        let status: FilmJob.Status = held.contains(job.status) && !owner ? .preparing : job.status
        var object: [String: Any] = [
            "id": job.id, "kind": job.kind.rawValue, "status": status.rawValue,
            "outputs": job.outputs, "requests": job.requests.filter { !job.answered.contains($0) }.map { ["name": $0, "reason": "a clearer look"] },
            "createdAt": job.created,
        ]
        if let model = job.model ?? defaultModel { object["model"] = model }
        if let step = job.steps.first { object["step"] = step.0; object["text"] = step.1 }
        if let finished = job.finished { object["finishedAt"] = finished }
        if let title = job.title { object["title"] = title }
        if let style = job.style { object["style"] = style }
        if let chapter = job.chapter { object["chapter"] = chapter }
        // The partner never learns the owner said no: it reads like any failure.
        if let error = job.error { object["error"] = error == "declined" && !owner ? "try-again" : error }
        if owner && job.autoConfirmed { object["autoConfirmed"] = true }
        object["mine"] = job.device == device
        object["share"] = job.share
        if owner { object["by"] = job.byOwner ? "owner" : "partner"; object["session"] = ["id": "standin", "url": "https://claude.ai/code/standin"] }
        return object
    }

    private static func steps(_ kind: FilmJob.Kind) -> [(String, String)] {
        switch kind {
        case .character: return [("preparing", ""), ("drawing", "A"), ("drawing", "B"), ("checking", "")]
        case .sample: return [("preparing", ""), ("drawing", ""), ("encoding", "")]
        case .script: return [("preparing", ""), ("script", "1"), ("script", "2")]
        case .draw, .revise: return [("preparing", ""), ("drawing", "1/3"), ("drawing", "2/3"), ("drawing", "3/3"), ("checking", ""), ("encoding", "")]
        }
    }

    /// One step further each time a job is read.
    private func advance(_ id: String) {
        guard var job = jobs[id], job.status == .running else { return }
        if job.kind == .draw, let wanted = requestDuringDraw, job.steps.first?.0 == "drawing", !job.requests.contains(wanted) {
            job.requests.append(wanted)
            jobs[id] = job
            return
        }
        if let wanted = job.requests.last, !job.answered.contains(wanted) { return }
        if failNextRun {
            failNextRun = false
            job.status = .failed
            job.error = "run-failed"
            jobs[id] = job
            return
        }
        job.steps.removeFirst()
        if job.steps.isEmpty {
            job.status = .done
            job.outputs = (outputs[job.kind] ?? [:]).keys.sorted()
            clock += 1000
            job.finished = clock
        }
        jobs[id] = job
    }

    private func start(_ id: String) {
        guard var job = jobs[id] else { return }
        job.status = pauseReason == nil ? .running : .queued
        jobs[id] = job
    }

    func answer(_ request: URLRequest) -> (Data, Int) {
        lock.lock(); defer { lock.unlock() }
        guard let url = request.url else { return refuse(400, "bad") }
        let method = request.httpMethod ?? "GET"
        let parts = url.path.split(separator: "/").map(String.init)
        let body = request.httpBody ?? Data()
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        clock += 1

        if method == "POST", url.path == "/v1/join" {
            guard let code = object["code"] as? String, let invite = codes.removeValue(forKey: code) else { return refuse(403, "bad-invite") }
            let device = newDevice(name: object["name"] as? String ?? "device", owner: invite.owner, autoConfirm: invite.autoConfirm)
            return json(["deviceId": device.id, "owner": device.isOwner])
        }
        guard let id = request.value(forHTTPHeaderField: "X-Device"), let device = devices.first(where: { $0.id == id }) else {
            return refuse(401, "unknown-device")
        }
        switch (method, parts) {
        case ("GET", ["v1", "me"]):
            var me: [String: Any] = [
                "device": ["id": device.id, "name": device.name, "owner": device.isOwner],
                "models": models.map { ["id": $0.id, "label": $0.label] },
            ]
            if let defaultModel { me["defaultModel"] = defaultModel }
            if device.isOwner {
                if let reason = pauseReason { me["paused"] = ["reason": reason, "since": clock] } else { me["paused"] = NSNull() }
            }
            return json(me)
        case ("POST", ["v1", "resume"]):
            guard device.isOwner else { return refuse(403, "owner-only") }
            if pauseReason == "admin" { return refuse(409, "paused-by-admin") }
            pauseReason = nil
            for held in jobs.values.filter({ $0.status == .queued }).sorted(by: { $0.created < $1.created }) { start(held.id) }
            return json(["ok": true])
        case ("POST", ["v1", "invites"]):
            guard device.isOwner else { return refuse(403, "owner-only") }
            counter += 1
            let code = "standin-\(counter)"
            let auto = object["autoConfirm"] as? Bool ?? false
            codes[code] = (false, auto)
            return json(["relay": address.absoluteString, "code": code, "autoConfirm": auto,
                         "expires": Int64(Date().timeIntervalSince1970 * 1000) + 86_400_000])
        case ("GET", ["v1", "devices"]):
            guard device.isOwner else { return refuse(403, "owner-only") }
            return json(["devices": devices.map { ["id": $0.id, "name": $0.name, "owner": $0.isOwner, "added": clock, "autoConfirm": $0.autoConfirm] }])
        case ("PATCH", let p) where p.count == 3 && p[1] == "devices":
            guard device.isOwner else { return refuse(403, "owner-only") }
            guard let index = devices.firstIndex(where: { $0.id == p[2] && !$0.isOwner }) else { return refuse(404, "no-such-device") }
            devices[index].autoConfirm = object["autoConfirm"] as? Bool ?? false
            return json(["ok": true])
        case ("DELETE", let p) where p.count == 3 && p[1] == "devices":
            guard device.isOwner else { return refuse(403, "owner-only") }
            guard p[2] != device.id else { return refuse(400, "cannot-remove-self") }
            devices.removeAll { $0.id == p[2] }
            return json(["ok": true])
        case ("POST", ["v1", "jobs"]):
            guard let kind = (object["kind"] as? String).flatMap(FilmJob.Kind.init(rawValue:)) else { return refuse(400, "bad-kind") }
            counter += 1
            let requestedModel = object["model"] as? String
            var job = Job(id: "standinjob" + tag + String(format: "%06d", counter), kind: kind, device: device.id, byOwner: device.isOwner,
                          status: .new, steps: Self.steps(kind), created: clock,
                          title: object["title"] as? String, style: object["style"] as? String,
                          model: requestedModel ?? defaultModel ?? models.first?.id,
                          chapter: object["chapter"] as? String)
            job.share = object["share"] as? Bool ?? false
            job.note = object["note"] as? String
            jobs[job.id] = job
            return json(publicJob(job, owner: device.isOwner, device: device.id))
        case ("GET", ["v1", "jobs"]):
            let mine = jobs.values.filter { device.isOwner || $0.device == device.id || $0.share }.sorted { $0.created > $1.created }
            return json(["jobs": mine.map { publicJob($0, owner: device.isOwner, device: device.id) }])
        default:
            break
        }
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "jobs", var job = jobs[parts[2]],
              device.isOwner || job.device == device.id || job.share else { return refuse(404, "no-such-job") }
        switch (method, Array(parts.dropFirst(3))) {
        case ("GET", []):
            advance(job.id)
            return json(publicJob(jobs[job.id] ?? job, owner: device.isOwner, device: device.id))
        case ("PUT", ["package"]):
            guard job.device == device.id else { return refuse(403, "not-yours") }
            guard job.package == nil else { return refuse(409, "already-uploaded") }
            job.package = body
            let waits = ownerConfirm && !device.isOwner && !device.autoConfirm
            job.autoConfirmed = ownerConfirm && !device.isOwner && device.autoConfirm
            job.status = waits ? .waiting : .queued
            jobs[job.id] = job
            if !waits { start(job.id) }
            return json(publicJob(jobs[job.id] ?? job, owner: device.isOwner, device: device.id))
        case ("PUT", let p) where p.count == 2 && p[0] == "files":
            job.answered.insert(p[1])
            jobs[job.id] = job
            return json(["ok": true])
        case ("POST", ["confirm"]):
            guard device.isOwner else { return refuse(403, "owner-only") }
            guard job.status == .waiting else { return refuse(409, "not-waiting") }
            start(job.id)
            return json(publicJob(jobs[job.id] ?? job, owner: true, device: device.id))
        case ("POST", ["decline"]):
            guard device.isOwner else { return refuse(403, "owner-only") }
            guard [.new, .waiting, .queued].contains(job.status) else { return refuse(409, "already-started") }
            job.status = .failed
            job.error = "declined"
            jobs[job.id] = job
            return json(publicJob(job, owner: true, device: device.id))
        case ("GET", let p) where p.count == 2 && p[0] == "out":
            guard job.outputs.contains(p[1]), let data = outputs[job.kind]?[p[1]] else { return refuse(404, "no-such-file") }
            return (data, 200)
        case ("DELETE", []):
            job.fetchedBy.insert(device.id)
            let sides = Set(job.fetchedBy.compactMap { id in devices.first { $0.id == id }?.isOwner })
            let gone = !job.share || sides.count == 2
            jobs[job.id] = gone ? nil : job
            return json(["ok": true, "deleted": gone])
        default:
            return refuse(404, "no-route")
        }
    }
}
