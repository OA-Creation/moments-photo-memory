import Foundation
import MomentsCore
import XCTest
@testable import Moments

/// This Mac's link to a film relay, against the in-memory relay.
@MainActor
final class FilmStudioTests: XCTestCase {
    func testJoiningKeepsTheLinkAndAKeyThatSigns() async throws {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        XCTAssertNil(studio.link)
        try await studio.join(relay.invite(owner: true))
        let link = try XCTUnwrap(studio.link)
        XCTAssertTrue(link.isOwner)
        XCTAssertEqual(store.loadLink(), link)
        XCTAssertEqual(store.privateKey()?.count, 32)
        XCTAssertEqual(studio.status?.paused, false)
        XCTAssertEqual(studio.devices.map(\.id), [link.deviceID])
        // The key really signs, and the relay is given only the public half.
        let key = try FilmDeviceKey(deviceID: link.deviceID, privateKeyData: XCTUnwrap(store.privateKey()))
        XCTAssertEqual(try key.signature(for: Data("x".utf8)).count, 64)
    }

    func testAUsedInviteLeavesThisMacAsItWas() async throws {
        let relay = FilmRelayStandIn()
        let studio = FilmStudio(store: FilmStandInStore(relay: relay))
        let invite = relay.invite(owner: false)
        try await studio.join(invite)
        let first = studio.link
        do {
            try await studio.join(invite)
            XCTFail("an invite works once")
        } catch {
            XCTAssertEqual(error as? FilmRelayError, .refused(status: 403, code: "bad-invite"))
        }
        XCTAssertEqual(studio.link, first)
        XCTAssertEqual(FilmStudio.message(for: .refused(status: 403, code: "bad-invite")), String(localized: "This invite was already used or has expired. Ask for a new one."))
    }

    func testTheOwnerWritesAnInviteFileThePartnerCanJoinWith() async throws {
        let relay = FilmRelayStandIn()
        let owner = FilmStudio(store: FilmStandInStore(relay: relay))
        try await owner.join(relay.invite(owner: true))
        let file = try await owner.makeInviteFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        XCTAssertEqual(file.pathExtension, "json")
        let invite = try FilmInvite.parse(Data(contentsOf: file)).get()
        let partner = FilmStudio(store: FilmStandInStore(relay: relay))
        try await partner.join(invite)
        XCTAssertEqual(partner.link?.isOwner, false)
        await owner.refresh()
        XCTAssertEqual(owner.devices.count, 2)
        let theirs = try XCTUnwrap(owner.devices.first { !$0.isOwner })
        await owner.remove(theirs)
        XCTAssertEqual(owner.devices.count, 1)
        await partner.refresh()
        XCTAssertEqual(partner.problem, .refused(status: 401, code: "unknown-device"))
    }

    func testDisconnectingForgetsTheRelayAndTheKey() async throws {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))
        studio.disconnect()
        XCTAssertNil(studio.link)
        XCTAssertNil(store.loadLink())
        XCTAssertNil(store.privateKey())
        XCTAssertNil(studio.client())
    }

    func testModelSelectionPersistsAndFallsBackWhenUnavailable() async throws {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))
        XCTAssertFalse(studio.hasMultipleModels, "single-model relay hides model pickers")
        XCTAssertEqual(studio.effectiveModelID, "standin")
        XCTAssertEqual(studio.modelLabel(for: "standin"), "Opus 5.5")

        relay.models = [
            FilmRelayStatus.Model(id: "opus", label: "Opus 5.5"),
            FilmRelayStatus.Model(id: "gemini-4-neon", label: "Gemini 4 Neon"),
        ]
        relay.defaultModel = "opus"
        await studio.refresh()
        XCTAssertTrue(studio.hasMultipleModels)
        XCTAssertEqual(studio.effectiveModelID, "opus")
        XCTAssertEqual(studio.modelLabel(for: "gemini-4-neon"), "Gemini 4 Neon")

        studio.selectModel("gemini-4-neon")
        XCTAssertEqual(store.loadSelectedModel(), "gemini-4-neon")
        XCTAssertEqual(studio.effectiveModelID, "gemini-4-neon")

        // A relaunched FilmStudio reloads the saved preference.
        let reloaded = FilmStudio(store: store)
        await reloaded.refresh()
        XCTAssertEqual(reloaded.selectedModelID, "gemini-4-neon")
        XCTAssertEqual(reloaded.effectiveModelID, "gemini-4-neon")

        // If the saved model disappears from the relay, fall back to defaultModel, then first model.
        relay.models = [FilmRelayStatus.Model(id: "opus", label: "Opus 5.5")]
        relay.defaultModel = "opus"
        await reloaded.refresh()
        XCTAssertFalse(reloaded.hasMultipleModels)
        XCTAssertEqual(reloaded.effectiveModelID, "opus")

        relay.models = [FilmRelayStatus.Model(id: "gemini-4-neon", label: "Gemini 4 Neon")]
        relay.defaultModel = "missing-default"
        await reloaded.refresh()
        XCTAssertEqual(reloaded.effectiveModelID, "gemini-4-neon")
    }

    func testDirectorPassesPerRunModelAndCollectsVersionModelLabelsForABComparison() async throws {
        let relay = FilmRelayStandIn()
        relay.models = [
            FilmRelayStatus.Model(id: "opus", label: "Opus 5.5"),
            FilmRelayStatus.Model(id: "gemini-4-neon", label: "Gemini 4 Neon"),
        ]
        relay.defaultModel = "opus"
        relay.outputs[.draw] = ["film.mp4": Data([1, 2]), "poster.jpg": Data([3, 4]), "source.zip": Data([5])]

        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))
        let root = FileManager.default.temporaryDirectory.appending(path: "FilmAB \(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root, keptVersions: FilmFolder.multiModelKeptVersions)
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10))

        let script = try FilmScript(data: Data(FilmStandInSamples.script.utf8))
        try folder.saveScript(script, for: "c-ab")
        let initial = FilmChapterRecord(chapterID: "c-ab", title: "Rain", style: "water")
        try folder.save(initial)
        let refreshedDirector = FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10))

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = TimelineTrip(id: "c-ab", name: "Rain", days: [], startDate: nil)

        // Run 1: default model (Opus 5.5)
        await refreshedDirector.draw(trip, container: container)
        let job1 = try XCTUnwrap(refreshedDirector.records["c-ab"]?.jobID)
        XCTAssertEqual(relay.model(of: job1), "opus")
        for _ in 0..<12 where refreshedDirector.records["c-ab"]?.versions.count != 1 { await refreshedDirector.check() }
        XCTAssertEqual(refreshedDirector.records["c-ab"]?.versions.first?.model, "opus")
        XCTAssertEqual(refreshedDirector.records["c-ab"]?.versions.first?.modelLabel, "Opus 5.5")

        // Run 2: same script & same style, one-shot override to Gemini 4 Neon (does not mutate Settings default)
        await refreshedDirector.restyle(trip, style: "water", model: "gemini-4-neon", container: container)
        let job2 = try XCTUnwrap(refreshedDirector.records["c-ab"]?.jobID)
        XCTAssertEqual(relay.model(of: job2), "gemini-4-neon")
        XCTAssertNil(studio.selectedModelID, "one-shot model override must not alter Settings default")
        for _ in 0..<12 where refreshedDirector.records["c-ab"]?.versions.count != 2 { await refreshedDirector.check() }

        let versions = try XCTUnwrap(refreshedDirector.records["c-ab"]?.versions)
        XCTAssertEqual(versions.count, 2)
        XCTAssertEqual(versions[0].modelLabel, "Gemini 4 Neon")
        XCTAssertEqual(versions[0].number, 2)
        XCTAssertEqual(versions[1].modelLabel, "Opus 5.5")
        XCTAssertEqual(versions[1].number, 1)

        // Switching between versions in the player compares both models cleanly.
        refreshedDirector.show(versions[1].id, of: "c-ab")
        XCTAssertEqual(refreshedDirector.latestFilm("c-ab")?.version.modelLabel, "Opus 5.5")
        refreshedDirector.show(versions[0].id, of: "c-ab")
        XCTAssertEqual(refreshedDirector.latestFilm("c-ab")?.version.modelLabel, "Gemini 4 Neon")
        _ = director
    }
}

/// The owner's Mac and a film the partner asked for.
@MainActor
final class FilmPartnerAskTests: XCTestCase {
    private struct Key: FilmRelaySigner {
        let deviceID: String
        func signature(for message: Data) throws -> Data { Data() }
    }

    private func setUp(autoConfirm: Bool = false) async throws -> (director: FilmDirector, relay: FilmRelayStandIn, partner: FilmRelayClient) {
        let relay = FilmRelayStandIn()
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))
        let partnerDevice = relay.addDevice(name: "her Mac", owner: false)
        if autoConfirm, let owner = studio.client() { try await owner.setAutoConfirm(device: partnerDevice.id, true) }
        let partner = FilmRelayClient(base: relay.address, signer: Key(deviceID: partnerDevice.id), transport: relay.transport)
        let folder = FilmFolder(root: FileManager.default.temporaryDirectory.appending(path: "FilmAsk \(UUID().uuidString)", directoryHint: .isDirectory))
        return (FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10)), relay, partner)
    }

    func testTheOwnerSeesTheAskOnItsChapterAndConfirms() async throws {
        let (director, relay, partner) = try await setUp()
        let job = try await partner.createJob(.init(kind: .script, title: "Rain", style: "water", chapter: "c1"))
        _ = try await partner.uploadPackage(job: job.id, package: Data([1]))
        await director.lookForPartnersFilms()
        XCTAssertEqual(director.asks["c1"]?.id, job.id)
        await director.confirm(job: job.id)
        XCTAssertNil(director.asks["c1"])
        XCTAssertEqual(relay.status(of: job.id), .running)
    }

    func testCancellingReadsLikeAnOrdinaryFailureToThePartner() async throws {
        let (director, _, partner) = try await setUp()
        let job = try await partner.createJob(.init(kind: .script, chapter: "c1"))
        _ = try await partner.uploadPackage(job: job.id, package: Data([1]))
        await director.lookForPartnersFilms()
        await director.decline(job: job.id)
        XCTAssertTrue(director.asks.isEmpty)
        let seen = try await partner.job(job.id)
        XCTAssertEqual(seen.status, .failed)
        XCTAssertEqual(seen.error, "try-again")
    }

    func testAnAutoConfirmedFilmIsNotAnAsk() async throws {
        let (director, relay, partner) = try await setUp(autoConfirm: true)
        let job = try await partner.createJob(.init(kind: .script, chapter: "c1"))
        _ = try await partner.uploadPackage(job: job.id, package: Data([1]))
        await director.lookForPartnersFilms()
        XCTAssertTrue(director.asks.isEmpty)
        XCTAssertEqual(relay.status(of: job.id), .running)
    }

    func testASharedChaptersFilmFromThePartnerIsFollowedHereToo() async throws {
        let (director, relay, partner) = try await setUp(autoConfirm: true)
        relay.outputs[.script] = ["script.json": Data(FilmStandInSamples.script.utf8)]
        let job = try await partner.createJob(.init(kind: .script, title: "Rain", style: "water", chapter: "c1", share: true))
        _ = try await partner.uploadPackage(job: job.id, package: Data([1]))
        await director.lookForPartnersFilms()
        XCTAssertEqual(director.records["c1"]?.jobID, job.id)
        XCTAssertEqual(director.records["c1"]?.byPartner, true)
        for _ in 0..<10 where director.records["c1"]?.scriptReady != true { await director.check() }
        XCTAssertEqual(director.records["c1"]?.scriptReady, true, "the partner's script reaches this Mac too")
        XCTAssertNotNil(director.folder.script("c1"))
        await director.lookForPartnersFilms()
        XCTAssertNil(director.records["c1"]?.jobID, "a collected run is not taken up again")
    }

    func testAnUnsharedChaptersFilmStaysOnThePartnersMac() async throws {
        let (director, _, partner) = try await setUp(autoConfirm: true)
        let job = try await partner.createJob(.init(kind: .script, chapter: "c2"))
        _ = try await partner.uploadPackage(job: job.id, package: Data([1]))
        await director.lookForPartnersFilms()
        XCTAssertNil(director.records["c2"])
    }

    // MARK: Change it, change back

    /// A director that finds two films of chapter c1 on this Mac, as after a relaunch.
    private func withTwoVersions(_ director: FilmDirector) throws -> FilmDirector {
        var record = FilmChapterRecord(chapterID: "c1", title: "Rain", style: "flat")
        for (index, id) in ["j1", "j2"].enumerated() {
            let version = FilmChapterRecord.Version(id: id, style: "flat", madeAt: Date(timeIntervalSince1970: Double(index)))
            record = try director.folder.addVersion(version, files: ["film.mp4": Data([UInt8(index)])], to: record)
        }
        return FilmDirector(studio: director.studio, folder: director.folder, pollInterval: .milliseconds(10))
    }

    func testAnEarlierVersionPlaysAgainAndTheNewestIsTheDefault() async throws {
        let director = try withTwoVersions(try await setUp().director)
        XCTAssertEqual(director.latestFilm("c1")?.version.id, "j2")
        director.show("j1", of: "c1")
        XCTAssertEqual(director.latestFilm("c1")?.version.number, 1)
        XCTAssertEqual(director.folder.record("c1")?.shown, "j1", "the pick is kept between launches")
        director.show("j2", of: "c1")
        XCTAssertNil(director.records["c1"]?.shown)
        director.show("gone", of: "c1")
        XCTAssertEqual(director.latestFilm("c1")?.version.id, "j2")
    }

    func testChangingAFilmWhoseSourcesAreGoneSaysSoAndStartsNothing() async throws {
        let fresh = try await setUp().director
        let director = try withTwoVersions(fresh)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = TimelineTrip(id: "c1", name: "Rain", days: [], startDate: nil)
        await director.revise(trip, wish: "猫再胖一点。", shots: [], container: container)
        XCTAssertNotNil(director.problems["c1"])
        XCTAssertNil(director.records["c1"]?.jobID, "nothing started")
        XCTAssertNil(director.records["c1"]?.jobKind)
    }
}

/// Grouping shots in the script sheet: adjacent shots in the same day merge
/// under one header, while non-adjacent repeats stay distinct.
final class FilmScriptSheetTests: XCTestCase {
    func testAdjacentShotsOfTheSamePartMergeIntoOneGroup() throws {
        let json = """
        {
          "format": "moments-film-script/1",
          "days": [
            { "day": 1, "date": "2026-05-01", "card": "Harbor walk" },
            { "day": 2, "date": "2026-05-02", "card": "Morning train" }
          ],
          "shots": [
            { "id": "s1", "part": "opening", "seconds": 3.0, "draw": "Title" },
            { "id": "s2", "part": "day", "day": 1, "seconds": 4.5, "draw": "Pier" },
            { "id": "s3", "part": "day", "day": 1, "seconds": 3.5, "draw": "Ferry" },
            { "id": "s4", "part": "day", "day": 2, "seconds": 5.0, "draw": "Station" },
            { "id": "s5", "part": "day", "day": 1, "seconds": 2.0, "draw": "Flashback" },
            { "id": "s6", "part": "ending", "seconds": 4.0, "draw": "Sunset" }
          ]
        }
        """
        let script = try FilmScript(data: Data(json.utf8))
        let groups = FilmScriptSheet.groups(script)

        XCTAssertEqual(groups.map(\.key), ["opening", "day-1", "day-2", "day-1", "ending"])
        XCTAssertEqual(groups.map { $0.shots.map(\.id) }, [["s1"], ["s2", "s3"], ["s4"], ["s5"], ["s6"]])
        XCTAssertEqual(groups.map(\.start), [0, 1, 3, 4, 5])
        XCTAssertEqual(groups[1].detail, "Harbor walk")
        XCTAssertEqual(groups[1].totalSeconds, 8.0, accuracy: 0.001)
        XCTAssertEqual(Set(groups.map(\.id)).count, groups.count, "non-adjacent groups keep distinct IDs")
    }
}

/// Unlinked vs linked Film toolbar state, inline setup popover joining via
/// pasted invite text or file, and immediate transition into the film panel.
@MainActor
final class FilmToolbarSetupTests: XCTestCase {
    func testToolbarStateReflectsUnlinkedLinkedAndBusyStates() {
        let unlinked = FilmToolbarState(isConnected: false, isBusy: false)
        XCTAssertEqual(unlinked.contentOpacity, 0.62, accuracy: 0.001)
        XCTAssertEqual(unlinked.symbolName, "play.rectangle")
        XCTAssertEqual(unlinked.helpText, String(localized: "Chapter Films not connected — click to set up"))

        // Even if local state were busy, an unlinked button keeps its setup guidance.
        let unlinkedBusy = FilmToolbarState(isConnected: false, isBusy: true)
        XCTAssertEqual(unlinkedBusy.contentOpacity, 0.62, accuracy: 0.001)
        XCTAssertEqual(unlinkedBusy.symbolName, "play.rectangle")
        XCTAssertEqual(unlinkedBusy.helpText, String(localized: "Chapter Films not connected — click to set up"))

        let linked = FilmToolbarState(isConnected: true, isBusy: false)
        XCTAssertEqual(linked.contentOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(linked.symbolName, "play.rectangle")
        XCTAssertEqual(linked.helpText, String(localized: "Make this chapter into a short animated film"))

        let linkedBusy = FilmToolbarState(isConnected: true, isBusy: true)
        XCTAssertEqual(linkedBusy.contentOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(linkedBusy.symbolName, "hourglass")
        XCTAssertEqual(linkedBusy.helpText, String(localized: "AI is working on it"))
    }

    func testSetupSessionParsesPastedCodeAndAdvancesToFilmPanelImmediately() async throws {
        let relay = FilmRelayStandIn()
        let studio = FilmStudio(store: FilmStandInStore(relay: relay))
        let root = FileManager.default.temporaryDirectory.appending(path: "FilmSetup \(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FilmFolder(root: root)
        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10))
        let session = FilmSetupSession(studio: studio)

        XCTAssertNil(studio.link)
        XCTAssertFalse(session.canConnect)

        session.inviteText = "   \n  "
        XCTAssertFalse(session.canConnect)

        // Invalid pasted text shows an inline error and keeps the relay unlinked.
        session.inviteText = "not valid json"
        XCTAssertTrue(session.canConnect)
        let badOK = await session.connectPastedInvite()
        XCTAssertFalse(badOK)
        XCTAssertEqual(session.problem, FilmStudio.message(for: FilmInvite.Problem.notAnInvite))
        XCTAssertNil(studio.link)

        // Valid invite JSON wrapped in Markdown code fences connects cleanly.
        let inviteJSON = try XCTUnwrap(String(data: relay.invite(owner: true).fileData(), encoding: .utf8))
        session.inviteText = "```json\n\(inviteJSON)\n```"
        let ok = await session.connectPastedInvite()
        XCTAssertTrue(ok)
        XCTAssertNil(session.problem)
        XCTAssertTrue(session.inviteText.isEmpty)
        XCTAssertNotNil(studio.link)

        // Right after linking, the toolbar flips to full opacity and advances
        // straight into the next film panel (.cast before characters are approved).
        let afterLinkState = FilmToolbarState(isConnected: studio.link != nil, isBusy: false)
        XCTAssertEqual(afterLinkState.contentOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(FilmToolbarButton.nextPanel(stage: director.stage(for: "c-setup"), director: director), .cast)

        // Once characters are approved, nextPanel advances straight to .start.
        var approved = folder.characters
        approved.approved = true
        try folder.save(approved)
        let approvedDirector = FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10))
        XCTAssertEqual(FilmToolbarButton.nextPanel(stage: approvedDirector.stage(for: "c-setup"), director: approvedDirector), .start)
    }

    func testSetupSessionConnectsViaInviteFileAndReportsInvalidFile() async throws {
        let relay = FilmRelayStandIn()
        let studio = FilmStudio(store: FilmStandInStore(relay: relay))
        let session = FilmSetupSession(studio: studio)
        let folder = FileManager.default.temporaryDirectory.appending(path: "FilmInviteFile \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let badFile = folder.appending(path: "bad.json")
        try Data("{}".utf8).write(to: badFile)
        let badOK = await session.connectInviteFile(badFile)
        XCTAssertFalse(badOK)
        XCTAssertEqual(session.problem, FilmStudio.message(for: FilmInvite.Problem.notAnInvite))
        XCTAssertNil(studio.link)

        let goodFile = folder.appending(path: "invite.json")
        try relay.invite(owner: false).fileData().write(to: goodFile)
        let goodOK = await session.connectInviteFile(goodFile)
        XCTAssertTrue(goodOK)
        XCTAssertNil(session.problem)
        XCTAssertEqual(studio.link?.isOwner, false)
    }
}
