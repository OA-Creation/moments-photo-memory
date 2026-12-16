import CoreGraphics
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Dual-plan matrix tests for Item 49 A (P49):
/// - Personal coding subscriptions (`AIProviderTermsNotice.codingPlanPersonalUse`)
///   block all 3 automatic/background AI paths (chapter judging + timed retries,
///   cloud AI cover picking, and unattended background memory retries) while
///   keeping on-device Vision cover shortlisting and user-clicked triggers working.
/// - Pay-as-you-go API keys (and unknown custom endpoints / on-device models)
///   keep full automation unchanged.
@MainActor
final class PersonalPlanManualAITests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "PersonalPlanManualAITests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        container = nil
        super.tearDown()
    }

    // MARK: - Policy Matrix

    func testAISettingsManualTriggerPolicyMatrix() {
        // Every personal coding plan on `.cloud` requires manual triggers.
        for presetID in [
            "dashscope-coding-cn",
            "dashscope-coding-intl",
            "volcengine-ark-coding",
            "kimi-code",
            "tencent-coding",
            "qianfan-coding",
        ] {
            guard let preset = AIProviderCatalog.preset(id: presetID) else {
                XCTFail("Missing preset \(presetID)")
                continue
            }
            var cloudSettings = AISettings()
            cloudSettings.engine = .cloud
            cloudSettings.providerID = preset.providerID
            cloudSettings.presetID = preset.id
            cloudSettings.baseURL = preset.baseURL
            XCTAssertTrue(
                cloudSettings.requiresManualTriggerForAutomaticAI,
                "\(presetID) on cloud must require manual triggers"
            )
            XCTAssertTrue(
                AISettings.requiresManualTrigger(
                    engineRaw: AIEngine.cloud.rawValue,
                    providerID: preset.providerID,
                    presetID: preset.id,
                    baseURL: preset.baseURL
                )
            )

            // Legacy record with empty presetID still resolves via baseURL.
            var legacySettings = AISettings()
            legacySettings.engine = .cloud
            legacySettings.baseURL = preset.baseURL
            XCTAssertTrue(
                legacySettings.requiresManualTriggerForAutomaticAI,
                "\(presetID) resolved via baseURL must require manual triggers"
            )

            // On-device model always keeps full local automation.
            var onDeviceSettings = cloudSettings
            onDeviceSettings.engine = .onDevice
            XCTAssertFalse(
                onDeviceSettings.requiresManualTriggerForAutomaticAI,
                "On-device engine must not be gated by cloud coding-plan policy"
            )
        }

        // Pay-as-you-go presets, period-quota presets, and unknown custom URLs stay fully automatic.
        for paygID in [
            "dashscope-payg",
            "volcengine-ark-payg",
            "zhipu-payg",
            "zhipu-coding",
            "kimi-payg-cn",
            "openai-api",
            "anthropic-api",
            "gemini-openai",
            "openrouter-api",
            "deepseek-api",
        ] {
            guard let preset = AIProviderCatalog.preset(id: paygID) else {
                XCTFail("Missing preset \(paygID)")
                continue
            }
            var settings = AISettings()
            settings.engine = .cloud
            settings.providerID = preset.providerID
            settings.presetID = preset.id
            settings.baseURL = preset.baseURL
            XCTAssertFalse(
                settings.requiresManualTriggerForAutomaticAI,
                "\(paygID) must keep full automatic AI"
            )
        }

        var custom = AISettings()
        custom.engine = .cloud
        custom.baseURL = "https://my-private-gateway.example.com/v1"
        XCTAssertFalse(custom.requiresManualTriggerForAutomaticAI, "Custom gateway URL must stay automatic")
    }

    // MARK: - Path 1: Chapter Type Judging + Retries

    func testChapterJudgingBlockedAutomaticallyOnPersonalPlanAllowedManuallyAndAutomaticOnPayg() async throws {
        let trips = try makeTrips(count: 2)
        let answer = #"{"kind":"trip","confidence":"high","reason":"Synthetic trip."}"#

        // 1. Personal plan: automatic pass makes zero AI calls.
        var personalCalls = 0
        var personalTools = makeJudgeTools(requiresManual: true) { _ in
            personalCalls += 1
            return answer
        }
        let personalRunner = ChapterJudgeRunner(tools: personalTools)
        await personalRunner.run(trips: trips, places: KnownPlaceBook(), found: [])
        XCTAssertEqual(personalCalls, 0, "Personal plan must block automatic chapter judging")
        XCTAssertTrue(ChapterJudgeStore.book(defaults: defaults).verdicts.isEmpty)

        // 2. Personal plan: manual trigger runs on target chapter without pruning other verdicts.
        var preSeeded = ChapterJudgeStore.book(defaults: defaults)
        preSeeded.record(
            ChapterVerdict(kind: .homeVisit, confidence: .high, source: .person),
            for: trips[1].id,
            signature: "keep-me",
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        ChapterJudgeStore.save(preSeeded, defaults: defaults)

        await personalRunner.run(
            trips: [trips[0]],
            places: KnownPlaceBook(),
            found: [],
            manual: true,
            pruneMissing: false
        )
        XCTAssertEqual(personalCalls, 1, "Manual trigger on personal plan must call AI once")
        let afterManual = ChapterJudgeStore.book(defaults: defaults)
        XCTAssertEqual(afterManual.verdict(for: trips[0].id)?.source, .model)
        XCTAssertEqual(afterManual.verdict(for: trips[1].id)?.kind, .homeVisit, "Single-chapter manual run must not prune other chapters")

        // 3. Personal plan: a failing manual pass must NOT record automatic retry schedules
        //    and must preserve the existing `.model` verdict instead of overwriting with `.rules`.
        personalTools.answer = { _, _ in
            personalCalls += 1
            throw AIFailure.http(status: 503)
        }
        let failingPersonalRunner = ChapterJudgeRunner(tools: personalTools)
        await failingPersonalRunner.run(
            trips: [trips[0]],
            places: KnownPlaceBook(),
            found: [],
            manual: true,
            pruneMissing: false
        )
        XCTAssertEqual(personalCalls, 2)
        let afterFailedManual = ChapterJudgeStore.book(defaults: defaults)
        XCTAssertEqual(
            afterFailedManual.verdict(for: trips[0].id)?.source,
            .model,
            "Failed manual judging must not overwrite an existing .model verdict with .rules"
        )
        XCTAssertEqual(afterFailedManual.verdict(for: trips[0].id)?.kind, .trip)
        XCTAssertTrue(afterFailedManual.misses(among: trips.map(\.id)).isEmpty, "Personal plan must not record automatic retry misses")
        XCTAssertTrue(afterFailedManual.askAgainTimes(among: trips.map(\.id)).isEmpty, "Personal plan must not schedule timed retries")

        // 4. PAYG plan: automatic pass runs immediately and records retry misses on failure.
        defaults.removeObject(forKey: ChapterJudgeStore.key)
        var paygCalls = 0
        let paygTools = makeJudgeTools(requiresManual: false) { _ in
            paygCalls += 1
            throw AIFailure.http(status: 401)
        }
        let paygRunner = ChapterJudgeRunner(tools: paygTools)
        await paygRunner.run(trips: trips, places: KnownPlaceBook(), found: [])
        XCTAssertEqual(paygCalls, 1, "PAYG plan must keep automatic chapter judging")
        XCTAssertEqual(
            Set(ChapterJudgeStore.book(defaults: defaults).misses(among: trips.map(\.id)).keys),
            Set(trips.map(\.id)),
            "PAYG plan must keep miss tracking for automatic retries"
        )
    }

    func testManualBatchJudgingShortCircuitsOnServiceErrorsAndPreservesModelVerdicts() async throws {
        let trips = try makeTrips(count: 3)
        let failures: [(label: String, error: AIFailure)] = [
            ("401", AIFailure.http(status: 401)),
            ("402", AIFailure.http(status: 402)),
            ("503", AIFailure.http(status: 503)),
            ("offline", AIFailure.network(code: -1009)),
        ]

        for (label, failure) in failures {
            defaults.removeObject(forKey: ChapterJudgeStore.key)
            // Seed newest chapter (asked first) and another chapter with existing `.model` verdicts.
            var seeded = ChapterJudgeStore.book(defaults: defaults)
            seeded.record(
                ChapterVerdict(kind: .businessTrip, confidence: .high, source: .model, modelReason: "Earlier AI"),
                for: trips[2].id,
                signature: "old-sig-2",
                now: Date(timeIntervalSince1970: 1_799_000_000)
            )
            seeded.record(
                ChapterVerdict(kind: .homeVisit, confidence: .high, source: .model, modelReason: "Earlier AI"),
                for: trips[0].id,
                signature: "old-sig-0",
                now: Date(timeIntervalSince1970: 1_799_000_000)
            )
            ChapterJudgeStore.save(seeded, defaults: defaults)

            var calls = 0
            let tools = makeJudgeTools(requiresManual: true) { _ in
                calls += 1
                throw failure
            }
            let runner = ChapterJudgeRunner(tools: tools)
            await runner.run(trips: trips, places: KnownPlaceBook(), found: [], manual: true)

            XCTAssertEqual(calls, 1, "Manual batch judging must stop after the first \(label) failure instead of requesting every chapter")
            let after = ChapterJudgeStore.book(defaults: defaults)
            XCTAssertEqual(after.verdict(for: trips[2].id)?.source, .model, "\(label): failed chapter must keep its existing .model verdict")
            XCTAssertEqual(after.verdict(for: trips[2].id)?.kind, .businessTrip, "\(label): failed chapter must keep its .model kind")
            XCTAssertEqual(after.verdict(for: trips[0].id)?.source, .model, "\(label): unasked chapter must keep its existing .model verdict")
            XCTAssertNil(after.verdict(for: trips[1].id), "\(label): unasked chapter without prior verdict must stay untouched")
            XCTAssertTrue(after.misses(among: trips.map(\.id)).isEmpty, "\(label): personal plan must not record automatic retry misses")
            XCTAssertTrue(after.askAgainTimes(among: trips.map(\.id)).isEmpty, "\(label): personal plan must not schedule timed retries")
        }
    }

    // MARK: - Path 2: Cloud Cover Picking (On-Device Vision Stays Automatic)

    func testCoverPickingKeepsVisionAutomaticBlocksCloudOnPersonalPlanAllowsManualAndAutomaticOnPayg() async throws {
        let (trip, items) = try makeCoverChapter(id: "trip-personal")

        // 1. Personal plan: automatic pass runs Vision shortlist + focus, makes ZERO cloud AI calls.
        var personalAICalls = 0
        let personalRunner = makeCoverRunner(requiresManual: true) { _, _ in
            personalAICalls += 1
            return "2"
        }
        await personalRunner.run(
            chapters: [trip],
            chosen: [:],
            itemByID: items,
            memories: [],
            context: nil,
            askAI: true
        )
        XCTAssertEqual(personalAICalls, 0, "Personal plan must block automatic cloud cover picking")
        let afterVision = try XCTUnwrap(ChapterCoverStore.book(defaults: defaults).picks[trip.id])
        XCTAssertEqual(afterVision.shortlist.count, 12, "On-device Vision shortlisting must remain automatic")
        XCTAssertEqual(afterVision.itemID, afterVision.shortlist.first)
        XCTAssertFalse(afterVision.byAI)
        XCTAssertFalse(afterVision.askedAI)
        XCTAssertNotNil(ChapterCoverStore.book(defaults: defaults).focus[afterVision.itemID], "On-device Vision saliency focus must remain automatic")

        // 2. Personal plan: explicit manual trigger (`manualAI: true`) calls cloud AI and records its choice.
        let pickedIDs = await personalRunner.run(
            chapters: [trip],
            chosen: [:],
            itemByID: items,
            memories: [],
            context: nil,
            askAI: true,
            manualAI: true
        )
        XCTAssertEqual(personalAICalls, 1, "Manual cover pick button on personal plan must invoke cloud AI")
        XCTAssertEqual(pickedIDs, [trip.id])
        let afterManualAI = try XCTUnwrap(ChapterCoverStore.book(defaults: defaults).picks[trip.id])
        XCTAssertTrue(afterManualAI.byAI)
        XCTAssertTrue(afterManualAI.askedAI)
        XCTAssertEqual(afterManualAI.itemID, afterManualAI.shortlist[1])

        // 3. PAYG plan: automatic pass calls cloud AI right away as before.
        let (paygTrip, paygItems) = try makeCoverChapter(id: "trip-payg")
        var paygAICalls = 0
        let paygRunner = makeCoverRunner(requiresManual: false) { _, _ in
            paygAICalls += 1
            return "2"
        }
        let paygPickedIDs = await paygRunner.run(
            chapters: [paygTrip],
            chosen: [:],
            itemByID: paygItems,
            memories: [],
            context: nil,
            askAI: true
        )
        XCTAssertEqual(paygAICalls, 1, "PAYG plan must keep automatic cloud cover picking")
        XCTAssertEqual(paygPickedIDs, [paygTrip.id])
        let paygPick = try XCTUnwrap(ChapterCoverStore.book(defaults: defaults).picks[paygTrip.id])
        XCTAssertTrue(paygPick.byAI)
        XCTAssertEqual(paygPick.itemID, paygPick.shortlist[1])
    }

    func testManualShelfAndSingleChapterCoverPickRespectManualCoversAndFailures() async throws {
        let (manualTrip, manualItems) = try makeCoverChapter(id: "trip-manual")
        let (alreadyAITrip, alreadyAIItems) = try makeCoverChapter(id: "trip-already-ai")
        let (freshTrip, freshItems) = try makeCoverChapter(id: "trip-fresh")
        let allItems = manualItems
            .merging(alreadyAIItems) { first, _ in first }
            .merging(freshItems) { first, _ in first }

        // Seed `alreadyAITrip` as already picked by AI in an earlier pass.
        var seedCalls = 0
        let seedRunner = makeCoverRunner(requiresManual: true) { _, _ in
            seedCalls += 1
            return "2"
        }
        let seeded = await seedRunner.run(
            chapters: [alreadyAITrip],
            chosen: [:],
            itemByID: allItems,
            memories: [],
            context: nil,
            askAI: true,
            manualAI: true
        )
        XCTAssertEqual(seedCalls, 1)
        XCTAssertEqual(seeded, [alreadyAITrip.id])

        // 1. Shelf-wide manual organize (`manualAI: true`, `forceReaskAI: false`):
        //    skips user-chosen cover AND already-AI-picked chapter; only asks `freshTrip`.
        var shelfCalls = 0
        let shelfRunner = makeCoverRunner(requiresManual: true) { _, _ in
            shelfCalls += 1
            return "2"
        }
        let manualChoice = [manualTrip.id: "\(manualTrip.id)-p0"]
        let shelfUpdated = await shelfRunner.run(
            chapters: [manualTrip, alreadyAITrip, freshTrip],
            chosen: manualChoice,
            itemByID: allItems,
            memories: [],
            context: nil,
            askAI: true,
            manualAI: true
        )
        XCTAssertEqual(shelfCalls, 1, "Shelf manual organize must skip hand-chosen and already-AI-picked chapters")
        XCTAssertEqual(shelfUpdated, [freshTrip.id])
        XCTAssertNil(ChapterCoverStore.book(defaults: defaults).picks[manualTrip.id], "Hand-chosen chapter must not be overwritten")

        // 2. Single-chapter organize with a hand-chosen cover passed in `chosen` must also never call AI.
        var singleWithManualCalls = 0
        let singleRunner = makeCoverRunner(requiresManual: true) { _, _ in
            singleWithManualCalls += 1
            return "2"
        }
        let singleWithManualUpdated = await singleRunner.run(
            chapters: [manualTrip],
            chosen: manualChoice,
            itemByID: allItems,
            memories: [],
            context: nil,
            askAI: true,
            shelfIsComplete: false,
            manualAI: true,
            forceReaskAI: true
        )
        XCTAssertEqual(singleWithManualCalls, 0, "Hand-chosen cover must never be overwritten when passed in chosen")
        XCTAssertTrue(singleWithManualUpdated.isEmpty)

        // 3. Single-chapter "Let AI pick a cover" (`chosen: [:]`, `forceReaskAI: true`) when AI fails
        //    on a chapter that had an older `byAI == true` record must return empty so the caller
        //    keeps the user's current manual cover instead of calling resetCover.
        var failCalls = 0
        let failingRunner = makeCoverRunner(requiresManual: true) { _, _ in
            failCalls += 1
            throw ChapterCoverAI.Failure.later
        }
        XCTAssertEqual(ChapterCoverStore.book(defaults: defaults).picks[alreadyAITrip.id]?.byAI, true)
        let failedUpdate = await failingRunner.run(
            chapters: [alreadyAITrip],
            chosen: [:],
            itemByID: allItems,
            memories: [],
            context: nil,
            askAI: true,
            shelfIsComplete: false,
            manualAI: true,
            forceReaskAI: true
        )
        XCTAssertEqual(failCalls, 1)
        XCTAssertTrue(failedUpdate.isEmpty, "Failed manual AI cover pick must not report chapter as updated even with older byAI == true")

        // Same when AI responds with no valid choice (`.chose(nil)`).
        let emptyChoiceRunner = makeCoverRunner(requiresManual: true) { _, _ in "" }
        let emptyChoiceUpdate = await emptyChoiceRunner.run(
            chapters: [alreadyAITrip],
            chosen: [:],
            itemByID: allItems,
            memories: [],
            context: nil,
            askAI: true,
            shelfIsComplete: false,
            manualAI: true,
            forceReaskAI: true
        )
        XCTAssertTrue(emptyChoiceUpdate.isEmpty, "No-choice AI response must not clear the user's manual cover")

        // When AI DOES succeed on forced re-pick (`forceReaskAI: true`), it returns the chapter ID and updates the pick.
        var forceSuccessCalls = 0
        let forceSuccessRunner = makeCoverRunner(requiresManual: true) { _, _ in
            forceSuccessCalls += 1
            return "3"
        }
        let forcedUpdate = await forceSuccessRunner.run(
            chapters: [alreadyAITrip],
            chosen: [:],
            itemByID: allItems,
            memories: [],
            context: nil,
            askAI: true,
            shelfIsComplete: false,
            manualAI: true,
            forceReaskAI: true
        )
        XCTAssertEqual(forceSuccessCalls, 1)
        XCTAssertEqual(forcedUpdate, [alreadyAITrip.id])
        let updatedPick = try XCTUnwrap(ChapterCoverStore.book(defaults: defaults).picks[alreadyAITrip.id])
        XCTAssertEqual(updatedPick.itemID, updatedPick.shortlist[2])
    }

    // MARK: - Path 3: Memory Organizing & Background Retries

    func testBackgroundMemoryRetriesBlockedOnPersonalPlanAllowedManuallyAndAutomaticOnPayg() async throws {
        let context = try makeContext()
        let photoA = MediaItem(id: "p-a", captureDate: Date(timeIntervalSince1970: 1_700_000_000), title: "A")
        let photoB = MediaItem(id: "p-b", captureDate: Date(timeIntervalSince1970: 1_700_000_100), title: "B")
        let photoLocal = MediaItem(id: "p-local", captureDate: Date(timeIntervalSince1970: 1_700_000_200), title: "Local")
        for item in [photoA, photoB, photoLocal] { context.insert(item) }
        context.insert(Memory(text: "Morning coffee by the harbor", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photoA))
        context.insert(Memory(text: "Sunset walk across the bridge", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photoB))
        context.insert(Memory(text: "Quiet local note", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photoLocal))
        try context.save()

        // 1. Personal plan: interactive organize fails with transient 503 -> shown immediately, no timer.
        let cloudStub = MatrixOrganizer(staysOnDevice: false, outcome: .failure(AIFailure.http(status: 503)))
        let onDeviceStub = MatrixOrganizer(staysOnDevice: true, outcome: .success(NoteOrganizerResult(placeName: "Harbor")))
        let personalDefaults = try makeThrowawayDefaults()
        let personalService = PhotoNoteService(
            makeOrganizers: { [cloudStub] },
            defaults: personalDefaults,
            now: { Date(timeIntervalSince1970: 1_700_000_500) },
            requiresManualTrigger: { true }
        )
        personalService.start(context: context, watchingNetwork: false, firstRoundAfter: nil)

        let noteA = try XCTUnwrap(personalService.organize("Morning coffee by the harbor", for: photoA, context: context))
        let noteB = try XCTUnwrap(personalService.organize("Sunset walk across the bridge", for: photoB, context: context))
        await eventually("both interactive attempts finish") {
            !personalService.isOrganizing(photoA) && !personalService.isOrganizing(photoB)
        }
        XCTAssertEqual(cloudStub.priorities, [.person, .person], "Interactive write after finishing memory must run")
        XCTAssertNotNil(personalService.reminder(for: photoA), "Personal plan must surface transient failure immediately for Retry UI")
        XCTAssertNotNil(personalService.reminder(for: photoB), "Personal plan must surface each failed memory's Retry UI")
        XCTAssertNil(personalService.reopensAfter, "Personal plan must not schedule a background retry timer")
        XCTAssertEqual(noteA.status, .failed)
        XCTAssertEqual(noteB.status, .failed)

        // Now cloud recovers; ALL background retry triggers must make ZERO cloud calls.
        cloudStub.outcome = .success(NoteOrganizerResult(placeName: "Old Harbor"))
        personalService.tryKeptNotes()
        await personalService.roundFinished()
        personalService.setupWorks()
        await personalService.roundFinished()
        personalService.networkChanged(online: false)
        personalService.networkChanged(online: true)
        await personalService.roundFinished()
        personalService.pauseEnded()
        await personalService.roundFinished()
        XCTAssertEqual(cloudStub.priorities.count, 2, "Personal plan must block all unattended background cloud retries")

        // An on-device (`staysOnDevice`) note STILL catches up automatically even while cloud background retries are blocked.
        let localNote = PhotoNote(mediaID: photoLocal.id, text: "Quiet local note", createdAt: Date(timeIntervalSince1970: 1_700_000_400), status: .waiting)
        localNote.staysOnDevice = true
        context.insert(localNote)
        try context.save()
        let mixedService = PhotoNoteService(
            makeOrganizers: { [onDeviceStub, cloudStub] },
            defaults: try makeThrowawayDefaults(),
            now: { Date(timeIntervalSince1970: 1_700_000_500) },
            requiresManualTrigger: { true }
        )
        mixedService.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        mixedService.tryKeptNotes()
        await mixedService.roundFinished()
        XCTAssertEqual(onDeviceStub.priorities, [.background], "staysOnDevice notes must keep automatic background catch-up")
        XCTAssertEqual(cloudStub.priorities.count, 2, "Cloud notes must still be skipped during background catch-up")

        // Explicit user-clicked Retry on photoA succeeds at `.person` priority and does NOT auto-retry photoB.
        XCTAssertTrue(personalService.retry(for: photoA, context: context))
        await eventually("manual retry finishes") { !personalService.isOrganizing(photoA) }
        await personalService.roundFinished()
        XCTAssertEqual(cloudStub.priorities, [.person, .person, .person])
        XCTAssertNil(personalService.reminder(for: photoA))
        XCTAssertEqual(photoA.effectivePlaceName, "Old Harbor")
        XCTAssertNotNil(personalService.reminder(for: photoB), "Retrying photo A must not trigger background retry on photo B")

        // 2. PAYG plan: background catch-up retries photoB automatically as before.
        let paygStub = MatrixOrganizer(staysOnDevice: false, outcome: .success(NoteOrganizerResult(placeName: "River Bridge")))
        let paygService = PhotoNoteService(
            makeOrganizers: { [paygStub] },
            defaults: try makeThrowawayDefaults(),
            now: { Date(timeIntervalSince1970: 1_700_000_500) },
            requiresManualTrigger: { false }
        )
        paygService.start(context: context, watchingNetwork: false, firstRoundAfter: nil)
        paygService.tryKeptNotes()
        await paygService.roundFinished()
        XCTAssertEqual(paygStub.priorities, [.background], "PAYG plan must keep automatic background retries")
        XCTAssertEqual(photoB.effectivePlaceName, "River Bridge")
    }

    // MARK: - Updated #607 Terms Notice Copy

    func testPersonalCodingPlanTermsNoticeMatchesUpdatedManualBehavior() {
        let message = AIProviderTermsNotice.codingPlanPersonalUse.localizedMessage
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(
            message.contains("automatically judges chapter types"),
            "Terms notice must no longer claim automatic chapter judging"
        )
    }

    // MARK: - Helpers

    private func makeContext() throws -> ModelContext {
        let container = try self.container ?? MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        return container.mainContext
    }

    private func makeThrowawayDefaults() throws -> UserDefaults {
        let name = "PersonalPlanManualAITests.sub.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { suite.removePersistentDomain(forName: name) }
        return suite
    }

    private func makeTrips(count: Int) throws -> [Trip] {
        let context = try makeContext()
        var made: [Trip] = []
        for index in 0..<count {
            let start = 1_700_000_000.0 + Double(index) * 604_800
            let trip = Trip(
                id: "p49-trip-\(index)",
                name: "Synthetic \(index)",
                startDate: Date(timeIntervalSince1970: start),
                endDate: Date(timeIntervalSince1970: start + 2 * 86_400)
            )
            context.insert(trip)
            for photo in 0..<3 {
                let date = Date(timeIntervalSince1970: start + Double(photo) * 86_400)
                context.insert(MediaItem(id: "p49-\(index)-\(photo)", captureDate: date, kind: .photo, trip: trip))
            }
            made.append(trip)
        }
        try context.save()
        return made
    }

    private func makeJudgeTools(
        requiresManual: Bool,
        answer: @escaping @MainActor (JudgePrompt) async throws -> String
    ) -> ChapterJudgeRunner.Tools {
        var tools = ChapterJudgeRunner.Tools()
        tools.engine = { .cloud }
        tools.answer = { prompt, _ in try await answer(prompt) }
        tools.oneAtATime = { _ in true }
        let store = self.defaults!
        tools.decisions = { store }
        tools.asksAgain = { true }
        tools.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        tools.requiresManualTrigger = { requiresManual }
        return tools
    }

    private func makeCoverChapter(id: String) throws -> (TimelineTrip, [String: MediaItem]) {
        let context = try makeContext()
        var snapshots: [TimelineItemSnapshot] = []
        var items: [String: MediaItem] = [:]
        for index in 0..<15 {
            let photoID = "\(id)-p\(index)"
            let item = MediaItem(id: photoID, kind: .photo, width: 4_000, height: 3_000)
            context.insert(item)
            items[photoID] = item
            snapshots.append(TimelineItemSnapshot(id: photoID, kindRaw: MediaKind.photo.rawValue, tripID: id, memories: [], dayKey: "2026-05-01"))
        }
        let place = TimelinePlace(id: "\(id)-place", date: nil, name: nil, cityName: nil, items: snapshots)
        let day = TimelineDay(id: "\(id)-day", date: nil, events: [.place(place)], memoryKey: "2026-05-01")
        return (TimelineTrip(id: id, name: "", days: [day], startDate: nil), items)
    }

    private func makeCoverRunner(
        requiresManual: Bool,
        ask: @escaping (CoverPrompt, [Data]) async throws -> String
    ) -> ChapterCoverRunner {
        var tools = ChapterCoverRunner.Tools { (item: MediaItem) async -> CGImage? in
            let suffix = Int(item.id.split(separator: "p").last ?? "0") ?? 0
            let width = 100 + suffix
            let ctx = CGContext(
                data: nil, width: width, height: 75, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            return ctx.makeImage()
        }
        tools.decisions = defaults
        tools.look = { image in CoverLook(aesthetics: Double(image.width - 100) / 20, isUtility: false, sharpness: 500) }
        tools.focus = { _ in CoverFocus(x: 0.4, y: 0.6) }
        tools.today = { 200 }
        tools.requiresManualTrigger = { requiresManual }
        tools.asker = {
            ChapterCoverAI.Asker(setup: "matrix-stub", ask: ask)
        }
        return ChapterCoverRunner(tools: tools)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for: \(what)")
    }
}

private final class MatrixOrganizer: NoteOrganizing, @unchecked Sendable {
    var label: String { staysOnDevice ? "MatrixOnDevice" : "MatrixCloud" }
    let staysOnDevice: Bool
    var outcome: Result<NoteOrganizerResult, AIFailure>
    private(set) var priorities: [AIPriority] = []

    init(staysOnDevice: Bool, outcome: Result<NoteOrganizerResult, AIFailure>) {
        self.staysOnDevice = staysOnDevice
        self.outcome = outcome
    }

    func organize(_ context: NoteOrganizerContext) async throws -> NoteOrganizerResult {
        try await organize(context, for: .person)
    }

    func organize(_ context: NoteOrganizerContext, for priority: AIPriority) async throws -> NoteOrganizerResult {
        priorities.append(priority)
        return try outcome.get()
    }
}
