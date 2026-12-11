import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// The film relay as the app talks to it: invites, signatures, requests and
/// answers. The relay itself is the film studio's `relay/server.js`.
final class FilmRelayTests: XCTestCase {
    // MARK: Hashing

    func testSHA256MatchesTheStandardVectors() {
        XCTAssertEqual(FilmHash.sha256Hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(FilmHash.sha256Hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let long = Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        XCTAssertEqual(FilmHash.sha256Hex(long), "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    func testThePlainSHA256AgreesWithThePlatformOneOnEveryLength() {
        for length in [0, 1, 55, 56, 63, 64, 65, 119, 120, 1000] {
            let data = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            XCTAssertEqual(PlainSHA256.hash(data), FilmHash.sha256(data), "length \(length)")
        }
    }

    // MARK: Signing

    func testTheSignedMessageIsMethodPathTimeAndBodyHash() {
        let message = FilmRelaySignature.message(method: "POST", path: "/v1/jobs", time: 1_700_000_000_123, body: Data("{}".utf8))
        let expected = "POST\n/v1/jobs\n1700000000123\n44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"
        XCTAssertEqual(String(decoding: message, as: UTF8.self), expected)
    }

    func testRequestTimesAlwaysGrow() {
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = FilmRelayClock(now: { fixed })
        let times = (0..<5).map { _ in clock.next() }
        XCTAssertEqual(times.first, 1_700_000_000_000)
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(Set(times).count, 5)
    }

    // MARK: Invites

    func testAnInviteFromTheRelayAdminIsRead() throws {
        let file = Data(#"{"type":"moments-film-invite","relay":"https://film.example.org/","code":"abc_DEF-123","expires":"2026-12-07T00:30:00.000Z"}"#.utf8)
        let invite = try FilmInvite.parse(file, now: Date(timeIntervalSince1970: 1_796_000_000)).get()
        XCTAssertEqual(invite.relay.absoluteString, "https://film.example.org")
        XCTAssertEqual(invite.code, "abc_DEF-123")
        XCTAssertNotNil(invite.expires)
    }

    func testAnInviteWithMillisecondsExpiresOnTime() {
        let file = Data(#"{"type":"moments-film-invite","relay":"https://film.example.org","code":"c","expires":1000000}"#.utf8)
        XCTAssertEqual(FilmInvite.parse(file, now: Date(timeIntervalSince1970: 999)).map(\.code), .success("c"))
        XCTAssertEqual(FilmInvite.parse(file, now: Date(timeIntervalSince1970: 1000)), .failure(.expired))
    }

    func testOtherFilesAndUnsafeAddressesAreRefused() {
        XCTAssertEqual(FilmInvite.parse(Data("hello".utf8)), .failure(.notAnInvite))
        XCTAssertEqual(FilmInvite.parse(Data(#"{"type":"other","relay":"https://a.b","code":"c"}"#.utf8)), .failure(.notAnInvite))
        for relay in ["http://film.example.org", "https://film.example.org?x=1", "https://user@film.example.org", "ftp://a.b", "https://nodot", ""] {
            let file = Data(#"{"type":"moments-film-invite","relay":"\#(relay)","code":"c"}"#.utf8)
            XCTAssertEqual(FilmInvite.parse(file), .failure(.badAddress), relay)
        }
        XCTAssertNotNil(FilmInvite.relayAddress("http://127.0.0.1:8790"))
    }

    func testTheInviteWrittenForThePartnerReadsBack() throws {
        let invite = FilmInvite(relay: URL(string: "https://film.example.org")!, code: "xyz", expires: Date(timeIntervalSince1970: 1_900_000_000))
        let back = try FilmInvite.parse(invite.fileData(), now: Date(timeIntervalSince1970: 1_800_000_000)).get()
        XCTAssertEqual(back, invite)
    }

    func testPastedInviteTextTrimsWhitespaceAndMarkdownCodeFences() throws {
        let raw = #"{"type":"moments-film-invite","relay":"https://film.example.org/","code":"code-42","expires":"2026-12-12T00:00:00Z"}"#
        let now = Date(timeIntervalSince1970: 1_796_000_000)

        let plain = try FilmInvite.parse(text: "  \n\(raw)\n  ", now: now).get()
        XCTAssertEqual(plain.code, "code-42")
        XCTAssertEqual(plain.relay.absoluteString, "https://film.example.org")

        let fencedJSON = """
        ```json
        \(raw)
        ```
        """
        XCTAssertEqual(try FilmInvite.parse(text: fencedJSON, now: now).get(), plain)

        let fencedPlain = "```\n\(raw)\n```"
        XCTAssertEqual(try FilmInvite.parse(text: fencedPlain, now: now).get(), plain)

        let inlineTick = "`\(raw)`"
        XCTAssertEqual(try FilmInvite.parse(text: inlineTick, now: now).get(), plain)

        XCTAssertEqual(FilmInvite.parse(text: "   \n  ", now: now), .failure(.notAnInvite))
        XCTAssertEqual(FilmInvite.parse(text: "```json\nnot json\n```", now: now), .failure(.notAnInvite))
    }

    // MARK: Requests and answers

    private final class Recorder: @unchecked Sendable {
        var requests: [URLRequest] = []
        var answers: [(String, Int)] = []
        func transport() -> FilmRelayClient.Transport {
            { request in
                self.requests.append(request)
                let (body, status) = self.answers.isEmpty ? ("{}", 200) : self.answers.removeFirst()
                return (Data(body.utf8), status)
            }
        }
    }

    private struct FakeSigner: FilmRelaySigner {
        let deviceID = "dTEST"
        func signature(for message: Data) throws -> Data { FilmHash.sha256(message) }
    }

    private func client(_ recorder: Recorder, signed: Bool = true) -> FilmRelayClient {
        FilmRelayClient(base: URL(string: "https://film.example.org")!, signer: signed ? FakeSigner() : nil,
                        clock: FilmRelayClock(now: { Date(timeIntervalSince1970: 1_700_000_000) }), transport: recorder.transport())
    }

    func testJoiningSendsTheCodeAndPublicKeyUnsigned() async throws {
        let recorder = Recorder()
        recorder.answers = [(#"{"deviceId":"dABC","owner":true}"#, 200)]
        let joined = try await client(recorder, signed: false).join(code: "code1", deviceName: "Mac", publicKey: Data(repeating: 7, count: 32))
        XCTAssertEqual(joined, FilmRelayClient.Joined(deviceID: "dABC", isOwner: true))
        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://film.example.org/v1/join")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Sig"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body["code"], "code1")
        XCTAssertEqual(body["publicKey"], Data(repeating: 7, count: 32).base64EncodedString())
    }

    func testSignedRequestsCarryDeviceTimeAndASignatureOverTheBody() async throws {
        let recorder = Recorder()
        recorder.answers = [(#"{"id":"abcdefghij0123456789","kind":"script","status":"new","outputs":[],"requests":[],"createdAt":1700000000000}"#, 200)]
        let job = try await client(recorder).createJob(.init(kind: .script, title: "雨城三日", style: "flat"))
        XCTAssertEqual(job.id, "abcdefghij0123456789")
        XCTAssertEqual(job.kind, .script)
        XCTAssertEqual(job.status, .new)
        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device"), "dTEST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Time"), "1700000000000")
        let message = FilmRelaySignature.message(method: "POST", path: "/v1/jobs", time: 1_700_000_000_000, body: request.httpBody ?? Data())
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sig"), FilmHash.sha256(message).base64EncodedString())
    }

    func testTheRelayStatusIsRead() async throws {
        let recorder = Recorder()
        recorder.answers = [(#"{"device":{"id":"d1","name":"Mac","owner":false},"models":[{"id":"opus","label":"Opus 5.5"}],"defaultModel":"opus"}"#, 200)]
        let status = try await client(recorder).status()
        XCTAssertEqual(status.deviceID, "d1")
        XCTAssertFalse(status.isOwner)
        XCTAssertEqual(status.models, [.init(id: "opus", label: "Opus 5.5")])
        XCTAssertFalse(status.paused)
        XCTAssertEqual(recorder.requests.first?.httpMethod, "GET")
        XCTAssertNil(recorder.requests.first?.httpBody)
    }

    func testTheOwnerReadsWhyTheRelayPausedItself() async throws {
        let recorder = Recorder()
        recorder.answers = [(#"{"device":{"id":"d1","name":"Mac","owner":true},"paused":{"reason":"too-many-wakes","since":1700000000000},"models":[]}"#, 200)]
        let status = try await client(recorder).status()
        XCTAssertEqual(status.pause, .init(reason: "too-many-wakes", since: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertTrue(status.paused)
    }

    func testAutoConfirmIsAskedForInTheInviteAndChangedPerDevice() async throws {
        let recorder = Recorder()
        recorder.answers = [
            (#"{"relay":"https://film.example.org","code":"partner1","autoConfirm":true,"expires":4102444800000}"#, 200),
            (#"{"ok":true}"#, 200),
        ]
        let relay = client(recorder)
        _ = try await relay.makeInvite(autoConfirm: true)
        try await relay.setAutoConfirm(device: "d2", false)
        let invite = try XCTUnwrap(recorder.requests.first?.httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: invite) as? [String: Bool], ["autoConfirm": true])
        XCTAssertEqual(recorder.requests.last?.httpMethod, "PATCH")
        XCTAssertEqual(recorder.requests.last?.url?.path, "/v1/devices/d2")
        let patch = try XCTUnwrap(recorder.requests.last?.httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: patch) as? [String: Bool], ["autoConfirm": false])
    }

    func testAnInviteForThePartnerBecomesAnInviteFile() async throws {
        let recorder = Recorder()
        recorder.answers = [(#"{"relay":"https://film.example.org","code":"partner1","expires":4102444800000}"#, 200)]
        let invite = try await client(recorder).makeInvite()
        XCTAssertEqual(invite.code, "partner1")
        XCTAssertEqual(invite.relay.host, "film.example.org")
    }

    func testAJobFromTheRelayIsReadWithItsRequestsAndSession() throws {
        let object: [String: Any] = [
            "id": "j1", "kind": "draw", "status": "running", "step": "drawing", "text": "第 3 个镜头",
            "outputs": ["script.json"], "requests": [["name": "p012.jpg", "reason": "need the lantern"]],
            "createdAt": 1_700_000_000_000, "session": ["id": "s", "url": "https://claude.ai/code/session_x"], "by": "partner",
        ]
        let job = try FilmRelayClient.job(object)
        XCTAssertEqual(job.status, .running)
        XCTAssertEqual(job.requests, [.init(name: "p012.jpg", reason: "need the lantern")])
        XCTAssertEqual(job.sessionURL?.host, "claude.ai")
        XCTAssertEqual(job.by, "partner")
    }

    func testErrorsKeepTheRelaysCodeAndAFailedConnectionIsOffline() async {
        let recorder = Recorder()
        recorder.answers = [(#"{"error":"bad-invite"}"#, 403)]
        do {
            _ = try await client(recorder, signed: false).join(code: "x", deviceName: "Mac", publicKey: Data(count: 32))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 403, code: "bad-invite"))
        }
        let offline = FilmRelayClient(base: URL(string: "https://film.example.org")!, signer: FakeSigner(), transport: { _ in throw URLError(.notConnectedToInternet) })
        do {
            _ = try await offline.status()
            XCTFail("expected offline")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .offline)
        }
    }

    func testWithoutAKeyNothingSignedIsSent() async {
        let recorder = Recorder()
        do {
            _ = try await client(recorder, signed: false).status()
            XCTFail("expected notJoined")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .notJoined)
        }
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testNamesThatCouldLeaveThePathAreRefused() {
        XCTAssertNoThrow(try FilmRelayClient.pathPart("p012.jpg"))
        for name in ["../x", "a/b", "", ".hidden", "名字", "a b"] {
            XCTAssertThrowsError(try FilmRelayClient.pathPart(name), name)
        }
    }

    func testCreateJobSendsModelAndParsesReturnedModel() async throws {
        let recorder = Recorder()
        recorder.answers = [
            (#"{"id":"jmodel1","kind":"script","model":"gemini-4-neon","status":"new","outputs":[],"requests":[]}"#, 200),
            (#"{"id":"jlegacy1","kind":"script","status":"new","outputs":[],"requests":[]}"#, 200),
        ]
        let relay = client(recorder)
        let job = try await relay.createJob(.init(kind: .script, title: "雨城三日", style: "water", model: "gemini-4-neon"))
        XCTAssertEqual(job.model, "gemini-4-neon")
        let sentBody = try XCTUnwrap(recorder.requests.first?.httpBody)
        let sentJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: sentBody) as? [String: Any])
        XCTAssertEqual(sentJSON["model"] as? String, "gemini-4-neon")

        let legacy = try await relay.job("jlegacy1")
        XCTAssertNil(legacy.model)
    }
}

/// The in-memory relay the UI tests use answers like the real one.
final class FilmRelayStandInTests: XCTestCase {
    private struct Key: FilmRelaySigner {
        let deviceID: String
        func signature(for message: Data) throws -> Data { Data() }
    }

    func testAPartnersFilmWaitsForTheOwnerAndShowsOnlyPreparing() async throws {
        let relay = FilmRelayStandIn()
        relay.outputs[.script] = ["script.json": Data("{}".utf8)]
        let ownerJoin = try await FilmRelayClient(base: relay.address, signer: nil, transport: relay.transport)
            .join(code: relay.invite(owner: true).code, deviceName: "his Mac", publicKey: Data(count: 32))
        let owner = FilmRelayClient(base: relay.address, signer: Key(deviceID: ownerJoin.deviceID), transport: relay.transport)
        let partnerInvite = try await owner.makeInvite()
        let partnerJoin = try await FilmRelayClient(base: partnerInvite.relay, signer: nil, transport: relay.transport)
            .join(code: partnerInvite.code, deviceName: "her Mac", publicKey: Data(count: 32))
        XCTAssertFalse(partnerJoin.isOwner)
        let partner = FilmRelayClient(base: relay.address, signer: Key(deviceID: partnerJoin.deviceID), transport: relay.transport)

        let created = try await partner.createJob(.init(kind: .script))
        let uploaded = try await partner.uploadPackage(job: created.id, package: Data([1]))
        XCTAssertEqual(uploaded.status, .preparing)
        let seenByOwner = try await owner.jobs()
        XCTAssertEqual(seenByOwner.first?.status, .waiting)
        XCTAssertEqual(seenByOwner.first?.by, "partner")
        do {
            _ = try await partner.confirm(job: created.id)
            XCTFail("only the owner confirms")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 403, code: "owner-only"))
        }
        _ = try await owner.confirm(job: created.id)
        var job = try await partner.job(created.id)
        for _ in 0..<5 where job.status != .done { job = try await partner.job(created.id) }
        XCTAssertEqual(job.status, .done)
        XCTAssertEqual(job.outputs, ["script.json"])
        let script = try await partner.output(job: job.id, name: "script.json")
        XCTAssertEqual(script, Data("{}".utf8))
        try await owner.removeDevice(partnerJoin.deviceID)
        do {
            _ = try await partner.status()
            XCTFail("a removed device is unknown")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 401, code: "unknown-device"))
        }
    }

    func testADrawJobWaitsForTheClearerPhotoItAskedFor() async throws {
        let relay = FilmRelayStandIn()
        relay.requestDuringDraw = "p003.jpg"
        relay.outputs[.draw] = ["film.mp4": Data([0]), "poster.jpg": Data([1])]
        let device = relay.addDevice(name: "Mac", owner: true)
        let client = FilmRelayClient(base: relay.address, signer: Key(deviceID: device.id), transport: relay.transport)
        let job = try await client.createJob(.init(kind: .draw))
        _ = try await client.uploadPackage(job: job.id, package: Data([1]))
        var seen = try await client.job(job.id)
        for _ in 0..<3 where seen.requests.isEmpty { seen = try await client.job(job.id) }
        XCTAssertEqual(seen.requests.map(\.name), ["p003.jpg"])
        let stuck = try await client.job(job.id)
        XCTAssertEqual(stuck.step, seen.step, "waits for the photo")
        try await client.uploadFile(job: job.id, name: "p003.jpg", data: Data([2]))
        for _ in 0..<10 where seen.status != .done { seen = try await client.job(job.id) }
        XCTAssertEqual(seen.status, .done)
        XCTAssertEqual(seen.outputs, ["film.mp4", "poster.jpg"])
        XCTAssertEqual(relay.answeredFiles(of: job.id), ["p003.jpg"])
    }

    func testAPartnersChangeWaitsForTheOwnerAndCarriesItsSentence() async throws {
        let relay = FilmRelayStandIn()
        let (owner, partner, _) = try await pair(relay)
        let created = try await partner.createJob(.init(kind: .revise, title: "雨城三日", style: "flat",
                                                        note: "猫再胖一点。\n\nOnly the shots: s07"))
        _ = try await partner.uploadPackage(job: created.id, package: Data([1]))
        XCTAssertEqual(relay.status(of: created.id), .waiting)
        XCTAssertEqual(relay.request(of: created.id)?.kind, .revise)
        XCTAssertEqual(relay.request(of: created.id)?.note, "猫再胖一点。\n\nOnly the shots: s07")
        _ = try await owner.confirm(job: created.id)
        XCTAssertNotEqual(relay.status(of: created.id), .waiting)
    }

    private func pair(_ relay: FilmRelayStandIn, autoConfirm: Bool = false) async throws -> (owner: FilmRelayClient, partner: FilmRelayClient, partnerID: String) {
        let ownerJoin = try await FilmRelayClient(base: relay.address, signer: nil, transport: relay.transport)
            .join(code: relay.invite(owner: true).code, deviceName: "his Mac", publicKey: Data(count: 32))
        let owner = FilmRelayClient(base: relay.address, signer: Key(deviceID: ownerJoin.deviceID), transport: relay.transport)
        let invite = try await owner.makeInvite(autoConfirm: autoConfirm)
        let partnerJoin = try await FilmRelayClient(base: invite.relay, signer: nil, transport: relay.transport)
            .join(code: invite.code, deviceName: "her Mac", publicKey: Data(count: 32))
        return (owner, FilmRelayClient(base: relay.address, signer: Key(deviceID: partnerJoin.deviceID), transport: relay.transport), partnerJoin.deviceID)
    }

    func testAnAutoConfirmedPartnersFilmStartsAndTellsOnlyTheOwner() async throws {
        let relay = FilmRelayStandIn()
        let (owner, partner, partnerID) = try await pair(relay, autoConfirm: true)
        let devices = try await owner.devices()
        XCTAssertEqual(devices.first { $0.id == partnerID }?.autoConfirm, true)

        let created = try await partner.createJob(.init(kind: .script))
        let started = try await partner.uploadPackage(job: created.id, package: Data([1]))
        XCTAssertEqual(started.status, .running)
        XCTAssertFalse(started.autoConfirmed, "the partner doesn't see it")
        let seen = try await owner.job(created.id)
        XCTAssertTrue(seen.autoConfirmed)

        try await owner.setAutoConfirm(device: partnerID, false)
        let next = try await partner.createJob(.init(kind: .script))
        _ = try await partner.uploadPackage(job: next.id, package: Data([1]))
        XCTAssertEqual(relay.status(of: next.id), .waiting)
    }

    func testAPausedRelayHoldsJobsUntilTheOwnerResumesAndThePartnerNeverKnows() async throws {
        let relay = FilmRelayStandIn()
        let (owner, partner, _) = try await pair(relay, autoConfirm: true)
        relay.pauseReason = "too-many-wakes"
        let ownerStatus = try await owner.status()
        XCTAssertEqual(ownerStatus.pause?.reason, "too-many-wakes")
        let partnerStatus = try await partner.status()
        XCTAssertNil(partnerStatus.pause)

        let created = try await partner.createJob(.init(kind: .script))
        let held = try await partner.uploadPackage(job: created.id, package: Data([1]))
        XCTAssertEqual(held.status, .preparing)
        XCTAssertEqual(relay.status(of: created.id), .queued)
        do {
            try await partner.resume()
            XCTFail("only the owner resumes")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 403, code: "owner-only"))
        }
        try await owner.resume()
        XCTAssertEqual(relay.status(of: created.id), .running)
        let resumed = try await owner.status()
        XCTAssertNil(resumed.pause)

        relay.pauseReason = "admin"
        do {
            try await owner.resume()
            XCTFail("a pause made on the server is lifted there")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 409, code: "paused-by-admin"))
        }
    }

    func testTheOwnersNoReadsLikeAnyFailureToThePartner() async throws {
        let relay = FilmRelayStandIn()
        let (owner, partner, _) = try await pair(relay)
        let created = try await partner.createJob(.init(kind: .script))
        _ = try await partner.uploadPackage(job: created.id, package: Data([1]))
        let declined = try await owner.decline(job: created.id)
        XCTAssertEqual(declined.status, .failed)
        XCTAssertEqual(declined.error, "declined")
        let seen = try await partner.job(created.id)
        XCTAssertEqual(seen.status, .failed)
        XCTAssertEqual(seen.error, "try-again")
        do {
            _ = try await owner.decline(job: created.id)
            XCTFail("only before it starts")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 409, code: "already-started"))
        }
    }

    func testASharedFilmIsSeenAndCollectedOnBothMacs() async throws {
        let relay = FilmRelayStandIn()
        relay.outputs[.script] = ["script.json": Data("{}".utf8)]
        let (owner, partner, _) = try await pair(relay, autoConfirm: true)
        let shared = try await partner.createJob(.init(kind: .script, chapter: "c1", share: true))
        let own = try await partner.createJob(.init(kind: .script, chapter: "c2"))
        XCTAssertTrue(shared.mine)
        XCTAssertTrue(shared.share)
        let theirs = try await owner.jobs()
        XCTAssertEqual(theirs.first { $0.id == shared.id }?.mine, false)

        let ownersView = try await owner.createJob(.init(kind: .script, chapter: "c3", share: true))
        let partnersList = try await partner.jobs()
        XCTAssertEqual(Set(partnersList.map(\.id)), [shared.id, own.id, ownersView.id], "the partner sees the owner's shared job too")
        let ownersUnshared = try await owner.createJob(.init(kind: .script, chapter: "c4"))
        do {
            _ = try await partner.job(ownersUnshared.id)
            XCTFail("an unshared job stays the owner's")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 404, code: "no-such-job"))
        }
        do {
            _ = try await partner.uploadPackage(job: ownersView.id, package: Data([1]))
            XCTFail("only the Mac that asked uploads the package")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 403, code: "not-yours"))
        }

        try await partner.deleteJob(shared.id)
        let stillThere = try await owner.job(shared.id)
        XCTAssertEqual(stillThere.id, shared.id, "kept until the owner's Mac has it too")
        try await owner.deleteJob(shared.id)
        let after = try await owner.jobs()
        XCTAssertFalse(after.contains { $0.id == shared.id })
    }

    func testStandInAdvertisesMultipleModelsAndRecordsPerJobModel() async throws {
        let relay = FilmRelayStandIn()
        relay.models = [
            FilmRelayStatus.Model(id: "opus", label: "Opus 5.5"),
            FilmRelayStatus.Model(id: "gemini-4-neon", label: "Gemini 4 Neon"),
        ]
        relay.defaultModel = "opus"
        let device = relay.addDevice(name: "Mac", owner: true)
        let client = FilmRelayClient(base: relay.address, signer: Key(deviceID: device.id), transport: relay.transport)

        let status = try await client.status()
        XCTAssertEqual(status.models, relay.models)
        XCTAssertEqual(status.defaultModel, "opus")

        let explicit = try await client.createJob(.init(kind: .draw, style: "water", model: "gemini-4-neon"))
        XCTAssertEqual(explicit.model, "gemini-4-neon")
        XCTAssertEqual(relay.model(of: explicit.id), "gemini-4-neon")

        let defaulted = try await client.createJob(.init(kind: .draw, style: "water"))
        XCTAssertEqual(defaulted.model, "opus")
        XCTAssertEqual(relay.model(of: defaulted.id), "opus")
    }
}
