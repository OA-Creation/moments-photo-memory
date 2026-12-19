import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class FilmRaceTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard root.resolvingSymlinksInPath().deletingLastPathComponent().path == temp.path,
              temp.path != "/" else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testUnsharingDuringPrivateUploadPreventsSharedWrite() async throws {
        try await revokeDuringUpload(sharedSave: false)
    }

    func testRevocationDuringSharedSaveRemovesAcceptedWrite() async throws {
        try await revokeDuringUpload(sharedSave: true)
    }

    private func revokeDuringUpload(sharedSave: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        _ = try folder.addVersion(.init(id: "render", style: "ink", madeAt: .now),
                                  files: ["film.mp4": Data([1])],
                                  to: FilmChapterRecord(chapterID: "a", title: "A", style: "ink"))
        let membership = OSAllocatedUnfairLock(initialState: Set(["a", "b"]))
        let revoke: @Sendable () -> Void = { membership.withLock { _ = $0.remove("a") } }
        let own = RecordingZone { if !sharedSave { revoke() } }
        let shared = RecordingZone { if sharedSave { revoke() } }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = OnDemandCloudMediaStore(
            cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName), ownNameKey: Data(repeating: 1, count: 32),
            sharedBackend: shared, sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        )
        let director = FilmDirector(studio: FilmStudio(store: FilmStandInStore(relay: FilmRelayStandIn())),
                                    folder: folder, cloudMediaStore: cloud)
        let count = await director.syncUnsyncedFilmsToCloud { chapter in membership.withLock { $0.contains(chapter) } }
        XCTAssertEqual(count, 1)
        let ownIDs = await own.saved
        let sharedIDs = await shared.saved
        XCTAssertEqual(ownIDs.count, 1)
        let deleted = await shared.deleted
        XCTAssertEqual(sharedIDs.count, sharedSave ? 1 : 0)
        XCTAssertEqual(deleted, sharedIDs)
        if sharedSave {
            let retried = await director.syncUnsyncedFilmsToCloud { _ in true }
            XCTAssertEqual(retried, 1, "The removed write must not have an uploaded marker")
        }
    }

    func testPrivateSaveCannotContinueIntoReplacementBackend() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("film.mp4")
        try Data([1]).write(to: file)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = RecordingZone()
        let new = RecordingZone()
        let sharedID = CKRecordZone.ID(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        let cloud = OnDemandCloudMediaStore(cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults)
        let own = RecordingZone {
            await cloud.configure(sharedBackend: new, sharedZoneID: sharedID)
        }
        await cloud.configure(
            ownBackend: own, ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32), sharedBackend: old, sharedZoneID: sharedID
        )
        do {
            try await cloud.uploadChapterFilm(chapterID: "a", version: "render", filmURL: file) { _ in .shared }
            XCTFail("Reconfiguration should cancel the old upload")
        } catch is CancellationError {}
        let oldWrites = await old.saved
        let newWrites = await new.saved
        XCTAssertTrue(oldWrites.isEmpty)
        XCTAssertTrue(newWrites.isEmpty)
    }

    func testAuthorizationCannotFollowANewAccountOrShare() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let store = try SyncStateStore(folder: root)
        let previous = SharingController.current
        let controller = SharingController()
        SharingController.current = controller
        defer { SharingController.current = previous }
        func configure(_ account: String, _ epoch: TimeInterval) {
            controller.testConfigureAccountSwitchState(
                container: container, accountID: account, settingsStore: store,
                settings: .init(scope: .selectedTrips(["a"]), partnerAccountID: "partner", role: .owner,
                                sharingSince: Date(timeIntervalSince1970: epoch))
            )
        }
        configure("owner", 10)
        let authorize = try XCTUnwrap(SharingController.filmAuthorization())
        let allowed = await authorize("a")
        XCTAssertEqual(allowed, .shared)
        configure("owner", 20)
        let newShare = await authorize("a")
        XCTAssertEqual(newShare, .own)
        configure("other", 10)
        let newAccount = await authorize("a")
        XCTAssertEqual(newAccount, .unavailable)
    }

    func testUnsharedBeforeRenderReturnsKeepsOnlyPrivateCopy() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let settings = try SyncStateStore(folder: root.appendingPathComponent("sync"))
        let previous = SharingController.current
        let controller = SharingController()
        SharingController.current = controller
        defer { SharingController.current = previous }
        func select(_ ids: Set<String>) {
            controller.testConfigureAccountSwitchState(
                container: container, accountID: "owner", settingsStore: settings,
                settings: .init(scope: .selectedTrips(ids), partnerAccountID: "partner", role: .owner)
            )
        }
        select(["a", "b"])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = expectation(description: "private copy saved")
        let leaked = expectation(description: "no shared copy")
        leaked.isInverted = true
        let cloud = OnDemandCloudMediaStore(
            cacheFolder: root, thumbnailCacheFolder: nil, defaults: defaults,
            ownBackend: RecordingZone { saved.fulfill() },
            ownZoneID: .init(zoneName: "own", ownerName: CKCurrentUserDefaultName),
            ownNameKey: Data(repeating: 1, count: 32),
            sharedBackend: RecordingZone { leaked.fulfill() },
            sharedZoneID: .init(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        )
        let folder = FilmFolder(root: root)
        let relay = FilmRelayStandIn()
        relay.outputs = [.draw: ["film.mp4": Data([1])]]
        let gate = ResponseGate(component: "film.mp4")
        let studio = FilmStudio(store: DelayedStore(base: FilmStandInStore(relay: relay), gate: gate))
        try await studio.join(relay.invite(owner: true))
        let client = try XCTUnwrap(studio.client())
        let job = try await client.createJob(.init(kind: .draw, chapter: "a", share: true))
        _ = try await client.uploadPackage(job: job.id, package: Data([1]))
        for _ in 0..<6 { _ = try await client.job(job.id) }
        try folder.save(FilmChapterRecord(chapterID: "a", title: "A", style: "ink", jobID: job.id, jobKind: .draw))
        let director = FilmDirector(studio: studio, folder: folder, cloudMediaStore: cloud)
        let check = Task { await director.check() }
        await fulfillment(of: [gate.entered], timeout: 5)
        select(["b"])
        await gate.release.signal()
        await check.value
        await fulfillment(of: [saved], timeout: 5)
        await fulfillment(of: [leaked], timeout: 0.2)
    }

    func testLate404DoesNotRetireReplacement() async throws {
        try await replaceWhileChecking(delaying: "obsolete")
    }

    func testLateScriptDoesNotOverwriteReplacementFiles() async throws {
        try await replaceWhileChecking(delaying: "script.json")
    }

    private func replaceWhileChecking(delaying component: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        let relay = FilmRelayStandIn()
        relay.outputs = [.script: ["script.json": Data(FilmStandInSamples.script.utf8)]]
        let gate = ResponseGate(component: component)
        let studio = FilmStudio(store: DelayedStore(base: FilmStandInStore(relay: relay), gate: gate))
        try await studio.join(relay.invite(owner: false))
        let owner = FilmStudio(store: FilmStandInStore(relay: relay))
        try await owner.join(relay.invite(owner: true))
        let client = try XCTUnwrap(owner.client())
        let next = try await client.createJob(.init(kind: .draw, title: "A", chapter: "a", share: true))
        _ = try await client.uploadPackage(job: next.id, package: Data([1]))
        var original = "obsolete"
        if component == "script.json" {
            let local = try XCTUnwrap(studio.client())
            relay.ownerConfirm = false
            original = try await local.createJob(.init(kind: .script, chapter: "a")).id
            _ = try await local.uploadPackage(job: original, package: Data([1]))
            for _ in 0..<3 { _ = try await local.job(original) }
        }
        try folder.save(FilmChapterRecord(chapterID: "a", title: "A", style: "ink", jobID: original, jobKind: .script))
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(60))
        defer { director.handleDisconnect() }
        let old = Task { await director.check() }
        await fulfillment(of: [gate.entered], timeout: 5)
        await director.check()
        XCTAssertEqual(gate.requests.withLock { $0 }, 1, "Manual and automatic checks must share a single request")
        await director.stopWaiting(for: "a")
        await director.lookForPartnersFilms()
        XCTAssertEqual(director.records["a"]?.jobID, next.id)
        let replacement = Data("replacement".utf8)
        try replacement.write(to: folder.scriptURL("a"))
        await gate.release.signal()
        await old.value
        XCTAssertEqual(director.records["a"]?.jobID, next.id)
        XCTAssertEqual(folder.record("a")?.jobID, next.id)
        XCTAssertNil(director.records["a"]?.failed)
        XCTAssertEqual(try Data(contentsOf: folder.scriptURL("a")), replacement)
        XCTAssertEqual(director.revision, 0)
    }
}

private actor RecordingZone: OnDemandCloudMediaBackend {
    private(set) var saved: [CKRecord.ID] = []
    private(set) var deleted: [CKRecord.ID] = []
    func deleteRecord(with id: CKRecord.ID) { deleted.append(id) }
    let onSave: @Sendable () async -> Void
    init(onSave: @escaping @Sendable () async -> Void = {}) { self.onSave = onSave }
    func ensureZone(_ zoneID: CKRecordZone.ID) {}
    func saveRecord(_ record: CKRecord) async {
        saved.append(record.recordID)
        await onSave()
    }
    func fetchRecord(with id: CKRecord.ID) -> CKRecord? { nil }
}

private actor Signal {
    private var signalled = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if !signalled { await withCheckedContinuation { continuation = $0 } }
    }
    func signal() {
        signalled = true
        continuation?.resume()
        continuation = nil
    }
}

private struct ResponseGate: Sendable {
    let component: String
    let requests = OSAllocatedUnfairLock(initialState: 0)
    let entered = XCTestExpectation(description: "relay response held")
    let release = Signal()
}

private struct DelayedStore: FilmLinkStore {
    let base: FilmStandInStore
    let gate: ResponseGate
    var deviceName: String { base.deviceName }
    var transport: FilmRelayClient.Transport {
        { request in
            let response = try await base.transport(request)
            if request.httpMethod == "GET", request.url?.lastPathComponent == gate.component {
                let first = gate.requests.withLock { count in
                    count += 1
                    return count == 1
                }
                if first {
                    gate.entered.fulfill()
                    await gate.release.wait()
                }
            }
            return response
        }
    }
    func loadLink() -> FilmStudio.Link? { base.loadLink() }
    func saveLink(_ link: FilmStudio.Link) { base.saveLink(link) }
    func removeLink() { base.removeLink() }
    func loadSelectedModel() -> String? { base.loadSelectedModel() }
    func saveSelectedModel(_ id: String?) { base.saveSelectedModel(id) }
    func privateKey() -> Data? { base.privateKey() }
    func setPrivateKey(_ key: Data?) -> Bool { base.setPrivateKey(key) }
}
