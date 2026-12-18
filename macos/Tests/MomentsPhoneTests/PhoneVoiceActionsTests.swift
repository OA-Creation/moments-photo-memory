import AVFoundation
import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

@MainActor
private final class FakePhoneVoiceRecordingBackend: VoiceRecordingBackend {
    var simulatedElapsed: TimeInterval = 2.4
    var shouldFailStart = false
    private(set) var startCalls = 0
    private(set) var cancelCalls = 0
    private var outputURL: URL?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        startCalls += 1
        if shouldFailStart { throw VoiceRecorderError.backendFailed }
        self.outputURL = outputURL
    }
    func currentTime() -> TimeInterval { simulatedElapsed }
    func sampleNormalizedPeak() -> Float { 0.55 }
    func finishRecording() -> TimeInterval {
        if let url = outputURL { _ = try? Self.writeSyntheticM4A(to: url) }
        outputURL = nil
        return simulatedElapsed
    }
    func cancelRecording() {
        cancelCalls += 1
        if let url = outputURL { try? FileManager.default.removeItem(at: url) }
        outputURL = nil
    }

    static func writeSyntheticM4A(to url: URL) throws -> Data {
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "PhoneVoiceActionsTests.m4a")
        let sr = VoiceMemoryRules.sampleRateHz, frames = AVAudioFrameCount(sr * 0.6)
        let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!; buf.frameLength = frames
        if let ch = buf.floatChannelData?[0] { for i in 0..<Int(frames) { ch[i] = Float(sin(2 * .pi * 440 * Double(i) / sr) * 0.15) } }
        do {
            let file = try AVAudioFile(forWriting: url, settings: VoiceRecorder.encodingSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buf)
        }
        return try Data(contentsOf: url)
    }
}

@MainActor
private final class FakePhoneVoicePlaybackBackend: VoicePlaybackBackend {
    var durationToReturn: TimeInterval = 18.0
    private(set) var loadedURLs: [URL] = []
    private(set) var rates: [Float] = []
    private(set) var soughtTimes: [TimeInterval] = []
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var stopCount = 0
    private var pos: TimeInterval = 0

    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval {
        loadedURLs.append(fileURL); rates.append(rate); pos = 0; return durationToReturn
    }
    func pause() { pauseCount += 1 }
    func resume() -> Bool { resumeCount += 1; return true }
    func seek(to time: TimeInterval) { pos = time; soughtTimes.append(time) }
    func setRate(_ rate: Float) { rates.append(rate) }
    func currentTime() -> TimeInterval { pos }
    func stop() { stopCount += 1; pos = 0 }
}

private actor FakePhoneVoiceTranscriptionBackend: VoiceTranscriptionBackend {
    nonisolated let isPlatformSupported = true
    var status: VoiceTranscriptionModelStatus = .installed
    var resultText: String? = "Warm river breeze at dusk."
    var downloadCalls = 0
    var transcribeCalls = 0

    func setStatus(_ next: VoiceTranscriptionModelStatus) { status = next }
    func setResult(_ next: String?) { resultText = next }
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { status }
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        downloadCalls += 1; onProgress?(0.5); status = .installed; onProgress?(1.0); return true
    }
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? {
        transcribeCalls += 1; return resultText
    }
}

@MainActor
final class PhoneVoiceActionsTests: XCTestCase {
    private var tempDir: URL!
    private var wasReplicaEnabled = false
    private var activeContainers: [ModelContainer] = []

    override func setUpWithError() throws {
        wasReplicaEnabled = PhotoReplica.isEnabled
        PhotoReplica.isEnabled = true
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let dir = tempRoot.appendingPathComponent("PhoneVoiceActionsTests-\(UUID().uuidString)", isDirectory: true)
        guard dir.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(tempRoot.path + "/") else {
            XCTFail("Refusing to run test outside temporary directory")
            throw NSError(domain: "PhoneVoiceActionsTests", code: 1)
        }
        TestDataIsolationGuard.assertSafeFileURL(dir, purpose: "PhoneVoiceActionsTests")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        activeContainers.removeAll()
        PhotoReplica.isEnabled = wasReplicaEnabled
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func makeHarness(
        enabled: Bool = true,
        txStatus: VoiceTranscriptionModelStatus = .installed,
        micPermission: PhoneMicrophonePermissionClient = .alwaysGranted
    ) async throws -> (
        actions: PhoneActions,
        store: LibraryStore,
        shelf: ChapterShelf,
        context: ModelContext,
        audioStore: VoiceAudioStore,
        recBackend: FakePhoneVoiceRecordingBackend,
        playBackend: FakePhoneVoicePlaybackBackend,
        txBackend: FakePhoneVoiceTranscriptionBackend,
        recorder: VoiceRecorder,
        savedLog: () -> [Set<SyncRecordKey>],
        deletedLog: () -> [Set<SyncRecordKey>]
    ) {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        activeContainers.append(container)
        let context = container.mainContext
        let store = LibraryStore(); store.start(context: context)
        let now = Date(timeIntervalSince1970: 1_732_300_000)
        let trip = Trip(id: "T1", name: "River Trip", startDate: now, endDate: now)
        let photo = MediaItem(id: "P1", captureDate: now, kind: .photo, width: 600, height: 450, source: .demo, title: "Demo P1", tripID: "T1", trip: trip)
        let handwritten = Memory(id: "M1", text: "Handwritten memory stays untouched.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        let sealedPhoto = MediaItem(id: "P2", captureDate: now.addingTimeInterval(60), kind: .photo, width: 600, height: 450, source: .demo, title: "Demo P2", tripID: "T1", trip: trip)
        let sealedPartner = Memory(id: "M2", text: "Sealed partner memory.", author: .partner, authorAccountID: "partner-acc", mediaItem: sealedPhoto, sealedUntilBothWritten: true)
        trip.items = [photo, sealedPhoto]
        context.insert(trip); context.insert(photo); context.insert(handwritten); context.insert(sealedPhoto); context.insert(sealedPartner)
        try context.save()

        let shelf = ChapterShelf(store: store)
        let notes = PhotoNoteService()
        let audioStore = VoiceAudioStore(storeFolder: tempDir, platform: .iOS, isEnabled: { enabled })
        let recBackend = FakePhoneVoiceRecordingBackend()
        let coordinator = VoicePlaybackCoordinator()
        let recorder = VoiceRecorder(
            backend: recBackend, stagingDirectory: tempDir.appendingPathComponent("staging"),
            isEnabled: { enabled }, onWillStartRecording: { coordinator.stopActivePlayer() },
            meterIntervalSeconds: 10.0, observeSystemInterruptions: false
        )
        let playBackend = FakePhoneVoicePlaybackBackend()
        let player = VoicePlayer(backend: playBackend, coordinator: coordinator, isEnabled: { enabled })
        let txBackend = FakePhoneVoiceTranscriptionBackend()
        await txBackend.setStatus(txStatus)
        let transcriber = VoiceTranscriber(backend: txBackend, isEnabled: { enabled })

        var savedHistory: [Set<SyncRecordKey>] = []
        var deletedHistory: [Set<SyncRecordKey>] = []
        let actions = PhoneActions(
            store: store, context: context, notes: notes,
            voiceAudioStore: audioStore, voiceRecorder: recorder, voicePlayer: player, voiceTranscriber: transcriber,
            voiceMemoriesEnabled: { enabled }, voiceMicPermission: micPermission,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty { savedHistory.append(saved) }
                if !deleted.isEmpty { deletedHistory.append(deleted) }
            }
        )
        return (actions, store, shelf, context, audioStore, recBackend, playBackend, txBackend, recorder, { savedHistory }, { deletedHistory })
    }

    func testFlagOffBlocksEveryVoiceEntryPointAndRead() async throws {
        let h = try await makeHarness(enabled: false)
        XCTAssertFalse(h.actions.isVoiceMemoriesEnabled)
        XCTAssertFalse(h.actions.canRecordVoice(for: "P1"))
        XCTAssertFalse(h.actions.startVoiceRecording(for: "P1"))
        XCTAssertEqual(h.recBackend.startCalls, 0)
        XCTAssertEqual(h.actions.voiceMemories(for: "P1"), [])
        XCTAssertEqual(h.savedLog().count, 0)
    }

    func testRecordTranscribePlayEditPreservesHandwrittenMemoryAndDelete() async throws {
        let h = try await makeHarness(enabled: true, txStatus: .installed)
        XCTAssertTrue(h.actions.startVoiceRecording(for: "P1"))
        XCTAssertTrue(h.actions.finishVoiceRecording())
        let savedValue = await h.actions.lastVoiceCommitTask?.value
        let saved = try XCTUnwrap(savedValue)
        XCTAssertEqual(saved.mediaID, "P1")
        XCTAssertTrue(saved.isOwn)
        XCTAssertEqual(h.actions.ownVoiceCount(for: "P1"), 1)
        XCTAssertTrue(h.savedLog().contains { $0.contains(SyncRecordKey(.voiceMemory, saved.id)) })

        // Wait for async on-device transcription to settle.
        for _ in 0..<30 {
            if h.actions.voiceMemories(for: "P1").first?.transcript == "Warm river breeze at dusk." { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(h.actions.voiceMemories(for: "P1").first?.transcript, "Warm river breeze at dusk.")

        // Playback (actor-isolated lookup off main thread): play -> pause -> resume -> seek -> cycle speed.
        let stripItem = try XCTUnwrap(h.actions.voiceMemories(for: "P1").first)
        h.actions.toggleVoicePlayback(for: stripItem)
        await h.actions.lastVoicePlaybackTask?.value
        XCTAssertEqual(h.playBackend.loadedURLs.count, 1)
        h.actions.toggleVoicePlayback(for: stripItem)
        XCTAssertEqual(h.playBackend.pauseCount, 1)
        h.actions.toggleVoicePlayback(for: stripItem)
        XCTAssertEqual(h.playBackend.resumeCount, 1)
        h.actions.seekVoicePlayback(for: stripItem, progress: 0.5)
        XCTAssertEqual(h.playBackend.soughtTimes.last ?? -1, stripItem.durationSeconds * 0.5, accuracy: 0.05)
        h.actions.cycleVoicePlaybackSpeed()
        XCTAssertEqual(h.playBackend.rates.last, 1.5)
        h.actions.cycleVoicePlaybackSpeed()
        XCTAssertEqual(h.playBackend.rates.last, 2.0)

        // Inline edit transcript (Q5): updates VoiceMemory.transcript only; handwritten Memory.text stays intact.
        h.actions.saveVoiceTranscript("Edited transcript text.", for: saved.id)
        let edited = try XCTUnwrap(h.actions.voiceMemories(for: "P1").first)
        XCTAssertEqual(edited.transcript, "Edited transcript text.")
        XCTAssertEqual(edited.transcriptStatus, .edited)
        XCTAssertEqual(h.actions.savedOwnMemoryText(for: "P1"), "Handwritten memory stays untouched.")

        // Clearing transcript keeps audio file intact.
        h.actions.saveVoiceTranscript("   ", for: saved.id)
        XCTAssertNil(h.actions.voiceMemories(for: "P1").first?.transcript)
        let stillExists = await h.audioStore.existingAudio(for: saved.id)
        XCTAssertNotNil(stillExists)

        // Delete removes SwiftData row, deletes .m4a file off main thread via actor, stops playback, and queues sync deletion.
        XCTAssertTrue(h.actions.deleteVoiceMemory(id: saved.id))
        await h.actions.lastVoiceDeleteTask?.value
        XCTAssertEqual(h.actions.voiceMemories(for: "P1"), [])
        let afterDelete = await h.audioStore.existingAudio(for: saved.id)
        XCTAssertNil(afterDelete)
        XCTAssertEqual(h.actions.voicePlaybackState, .idle)
        XCTAssertTrue(h.deletedLog().contains { $0.contains(SyncRecordKey(.voiceMemory, saved.id)) })
        XCTAssertEqual(h.actions.savedOwnMemoryText(for: "P1"), "Handwritten memory stays untouched.")
    }

    func testTooShortCapThreePerAuthorPartnerReadOnlyAndInterruptionAutosave() async throws {
        let h = try await makeHarness(enabled: true, txStatus: .supported)

        // Too short (< 0.5 s) discarded with gentle notice.
        h.recBackend.simulatedElapsed = 0.2
        XCTAssertTrue(h.actions.startVoiceRecording(for: "P1"))
        XCTAssertFalse(h.actions.finishVoiceRecording())
        XCTAssertNotNil(h.actions.voiceErrorNotice)
        XCTAssertEqual(h.actions.ownVoiceCount(for: "P1"), 0)

        // Partner voice does not consume own 3-clip quota and cannot be edited or deleted locally.
        let partnerVoice = VoiceMemory(
            id: "partner-v1", mediaID: "P1", authorAccountID: "partner-acc",
            durationSeconds: 15, byteCount: 1024, audioSHA256: String(repeating: "a", count: 64),
            waveformBins: WaveformBins.silent, transcript: "Partner original", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue
        )
        h.context.insert(partnerVoice); try h.context.save()
        XCTAssertEqual(h.actions.ownVoiceCount(for: "P1"), 0)
        h.actions.saveVoiceTranscript("Hacked", for: "partner-v1")
        XCTAssertEqual(h.actions.voiceMemories(for: "P1").first(where: { $0.id == "partner-v1" })?.transcript, "Partner original")
        XCTAssertFalse(h.actions.deleteVoiceMemory(id: "partner-v1"))

        // Q4: up to 3 own clips per photo; 3rd clip auto-finalized via audio interruption saves with notice.
        h.recBackend.simulatedElapsed = 2.0
        for idx in 1...3 {
            XCTAssertTrue(h.actions.canRecordVoice(for: "P1"))
            XCTAssertTrue(h.actions.startVoiceRecording(for: "P1"))
            if idx == 3 {
                _ = h.recorder.handleAudioInterruption()
            } else {
                XCTAssertTrue(h.actions.finishVoiceRecording())
            }
            _ = await h.actions.lastVoiceCommitTask?.value
        }
        XCTAssertEqual(h.actions.ownVoiceCount(for: "P1"), 3)
        XCTAssertFalse(h.actions.canRecordVoice(for: "P1"))
        XCTAssertFalse(h.actions.startVoiceRecording(for: "P1"))
        XCTAssertNotNil(h.actions.voiceInterruptionNotice)

        // Transcription status .supported must NEVER silently download; explicit user download triggers retranscribe.
        let ownID = try XCTUnwrap(h.actions.voiceMemories(for: "P1").first(where: \.isOwn)?.id)
        for _ in 0..<25 {
            if h.actions.voiceModelDownloadByID[ownID] != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let silentDownloads = await h.txBackend.downloadCalls
        XCTAssertEqual(silentDownloads, 0, "Transcription model must never download silently")
        XCTAssertNotNil(h.actions.voiceModelDownloadByID[ownID])

        h.actions.downloadVoiceTranscriptionModel(voiceID: ownID, localeIdentifier: "en-US")
        for _ in 0..<30 {
            if h.actions.voiceMemories(for: "P1").first(where: { $0.id == ownID })?.transcript == "Warm river breeze at dusk." { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let explicitDownloads = await h.txBackend.downloadCalls
        XCTAssertEqual(explicitDownloads, 1)
        XCTAssertEqual(h.actions.voiceMemories(for: "P1").first(where: { $0.id == ownID })?.transcript, "Warm river breeze at dusk.")
    }

    func testHybridGestureRulesAndBlindBoxVoiceMasking() {
        // Short tap (< 0.20s, small movement) -> hands-free.
        XCTAssertEqual(
            PhoneVoiceGestureRule.releaseOutcome(pressDuration: 0.08, translation: .zero, voiceOverRunning: false),
            .enterHandsFree
        )
        // Press-and-hold (>= 0.20s) -> finish & save.
        XCTAssertEqual(
            PhoneVoiceGestureRule.releaseOutcome(pressDuration: 0.65, translation: CGSize(width: -10, height: 0), voiceOverRunning: false),
            .finish
        )
        // Slide left > 60 pt -> cancel armed & cancel on release.
        XCTAssertEqual(
            PhoneVoiceGestureRule.phaseForDrag(translation: CGSize(width: -65, height: 0), current: .holding(cancelArmed: false, lockArmed: false)),
            .holding(cancelArmed: true, lockArmed: false)
        )
        XCTAssertEqual(
            PhoneVoiceGestureRule.releaseOutcome(pressDuration: 0.5, translation: CGSize(width: -65, height: 0), voiceOverRunning: false),
            .cancel
        )
        // Slide up > 48 pt -> locks directly to hands-free.
        XCTAssertEqual(
            PhoneVoiceGestureRule.phaseForDrag(translation: CGSize(width: 0, height: -52), current: .holding(cancelArmed: false, lockArmed: false)),
            .handsFree
        )
        // VoiceOver always enters hands-free regardless of press duration.
        XCTAssertEqual(
            PhoneVoiceGestureRule.releaseOutcome(pressDuration: 1.0, translation: .zero, voiceOverRunning: true),
            .enterHandsFree
        )

        // Blind-box masking strips partner voices completely while keeping own voices visible.
        let own = VoiceStripItem(id: "o1", mediaID: "P1", isOwn: true, authorDisplayName: "Me", durationSeconds: 10, waveformBins: WaveformBins.silent, transcript: "Own", transcriptLocale: "en", transcriptStatus: .ready)
        let partner = VoiceStripItem(id: "p1", mediaID: "P1", isOwn: false, authorDisplayName: "Alex", durationSeconds: 12, waveformBins: WaveformBins.silent, transcript: "Secret partner", transcriptLocale: "en", transcriptStatus: .ready)
        let masked = PhoneVoiceGestureRule.visibleVoices([partner, own], masksPartner: true)
        XCTAssertEqual(masked.partner, [])
        XCTAssertEqual(masked.own, [own])
        let unmasked = PhoneVoiceGestureRule.visibleVoices([partner, own], masksPartner: false)
        XCTAssertEqual(unmasked.partner, [partner])
        XCTAssertEqual(unmasked.own, [own])
    }

    func testMicrophonePermissionDeniedAndUndeterminedTransitions() async throws {
        let expectedDenial = String(localized: "Couldn’t start recording. Check microphone access in Settings.", table: "Voice")

        // 1. Denied: never calls recording backend and surfaces approved denial copy.
        let deniedHarness = try await makeHarness(
            enabled: true,
            micPermission: PhoneMicrophonePermissionClient(status: { .denied }, request: { false })
        )
        XCTAssertFalse(deniedHarness.actions.startVoiceRecording(for: "P1"))
        XCTAssertEqual(deniedHarness.recBackend.startCalls, 0, "Denied permission must never record silence")
        XCTAssertEqual(deniedHarness.actions.voiceErrorNotice, expectedDenial)
        let deniedAsync = await deniedHarness.actions.requestVoiceRecording(for: "P1")
        XCTAssertFalse(deniedAsync)
        XCTAssertEqual(deniedHarness.recBackend.startCalls, 0)
        XCTAssertEqual(deniedHarness.actions.voiceErrorNotice, expectedDenial)

        // 2. Undetermined -> denied: sync start refuses without recording silence; async request asks once and sets denial copy.
        final class PermBox: @unchecked Sendable {
            var state: PhoneMicrophonePermission = .undetermined
            var requestCount = 0
            let grantOnRequest: Bool
            init(grantOnRequest: Bool) { self.grantOnRequest = grantOnRequest }
        }
        let denyBox = PermBox(grantOnRequest: false)
        let undeterminedDeny = try await makeHarness(
            enabled: true,
            micPermission: PhoneMicrophonePermissionClient(
                status: { denyBox.state },
                request: {
                    denyBox.requestCount += 1
                    denyBox.state = denyBox.grantOnRequest ? .granted : .denied
                    return denyBox.grantOnRequest
                }
            )
        )
        XCTAssertFalse(undeterminedDeny.actions.startVoiceRecording(for: "P1"))
        XCTAssertEqual(undeterminedDeny.recBackend.startCalls, 0)
        let denyResult = await undeterminedDeny.actions.requestVoiceRecording(for: "P1")
        XCTAssertFalse(denyResult)
        XCTAssertEqual(denyBox.requestCount, 1)
        XCTAssertEqual(undeterminedDeny.recBackend.startCalls, 0)
        XCTAssertEqual(undeterminedDeny.actions.voiceErrorNotice, expectedDenial)

        // 3. Undetermined -> granted: async request prompts once and starts recording only after grant.
        let grantBox = PermBox(grantOnRequest: true)
        let undeterminedGrant = try await makeHarness(
            enabled: true,
            micPermission: PhoneMicrophonePermissionClient(
                status: { grantBox.state },
                request: {
                    grantBox.requestCount += 1
                    grantBox.state = .granted
                    return true
                }
            )
        )
        XCTAssertEqual(undeterminedGrant.recBackend.startCalls, 0)
        let grantResult = await undeterminedGrant.actions.requestVoiceRecording(for: "P1")
        XCTAssertTrue(grantResult)
        XCTAssertEqual(grantBox.requestCount, 1)
        XCTAssertEqual(undeterminedGrant.recBackend.startCalls, 1)
        XCTAssertEqual(undeterminedGrant.actions.voiceRecordingPhotoID, "P1")
        undeterminedGrant.actions.cancelVoiceRecording()
    }

    func testSearchIndexesVoiceTranscriptReindexesOnEditAndDeleteAndMasksBlindBox() async throws {
        func waitForShelf(_ shelf: ChapterShelf) async {
            for _ in 0..<80 {
                if await shelf.refresh(), shelf.photo(id: "P1") != nil, shelf.photo(id: "P2") != nil { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertNotNil(shelf.photo(id: "P1"))
            XCTAssertNotNil(shelf.photo(id: "P2"))
        }

        // Flag OFF: voice transcripts never enter iPhone search index (handwritten memory still matches).
        let offHarness = try await makeHarness(enabled: false)
        await waitForShelf(offHarness.shelf)
        let offVoice = VoiceMemory(
            id: "v-off", mediaID: "P1", authorAccountID: MomentsAccount.localID, durationSeconds: 10,
            byteCount: 512, audioSHA256: String(repeating: "b", count: 64),
            transcript: "Lanterns along the river", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue
        )
        offHarness.context.insert(offVoice); try offHarness.context.save()
        let offSnap = MomentsGridProjection.captureSourceSnapshot(from: offHarness.shelf, actions: offHarness.actions)
        let offInputs = MomentsGridProjection.buildInputs(from: offSnap)
        let offIndex = MomentsGridProjection.buildSearchIndex(from: offInputs)
        XCTAssertEqual(
            MomentsGridProjection.sections(from: offInputs, filter: .none, searchQuery: "Handwritten", searchIndex: offIndex).flatMap(\.photos).map(\.id),
            ["P1"]
        )
        XCTAssertTrue(MomentsGridProjection.sections(from: offInputs, filter: .none, searchQuery: "Lanterns", searchIndex: offIndex).isEmpty)

        // Flag ON: indexes own voice transcript, masks sealed partner blind-box voice transcript,
        // and bumps voiceRevision (invalidating MomentsInputsCacheKey) on edit & delete.
        let h = try await makeHarness(enabled: true)
        await waitForShelf(h.shelf)
        let ownVoice = VoiceMemory(
            id: "v-own", mediaID: "P1", authorAccountID: MomentsAccount.localID, durationSeconds: 12,
            byteCount: 512, audioSHA256: String(repeating: "c", count: 64),
            transcript: "Lanterns along the river", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue
        )
        let sealedPartnerVoice = VoiceMemory(
            id: "v-sealed", mediaID: "P2", authorAccountID: "partner-acc", durationSeconds: 14,
            byteCount: 512, audioSHA256: String(repeating: "d", count: 64),
            transcript: "Secret partner waterfall", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue
        )
        h.context.insert(ownVoice); h.context.insert(sealedPartnerVoice); try h.context.save()

        func searchIDs(_ query: String) -> [String] {
            let snap = MomentsGridProjection.captureSourceSnapshot(from: h.shelf, actions: h.actions)
            let inputs = MomentsGridProjection.buildInputs(from: snap)
            let index = MomentsGridProjection.buildSearchIndex(from: inputs)
            return MomentsGridProjection.sections(from: inputs, filter: .none, searchQuery: query, searchIndex: index).flatMap(\.photos).map(\.id)
        }

        func makeCacheKey() -> MomentsInputsCacheKey {
            MomentsInputsCacheKey(
                shelfRevision: h.shelf.revision,
                collectionMemoriesRevision: h.shelf.collectionMemoriesRevision,
                cardCount: h.shelf.cards.count,
                commentsRevision: h.actions.commentsRevision,
                favoritesRevision: h.actions.favoritesRevision,
                recentDayDraftVersion: h.actions.recentDayDraftVersion,
                mediaIndexVersion: h.actions.mediaIndexVersion,
                peopleRevision: 0,
                translationRevision: 0,
                voiceRevision: h.actions.isVoiceMemoriesEnabled ? h.actions.voiceRevision : 0,
                noSharedChapters: true,
                calendarKey: MomentsGridCalendarKey(.autoupdatingCurrent)
            )
        }

        XCTAssertEqual(searchIDs("Lanterns"), ["P1"], "Own voice transcript must be searchable")
        XCTAssertEqual(searchIDs("waterfall"), [], "Partner voice transcript under sealed blind box must never match search")

        // Edit transcript -> voiceRevision bumps (invalidating MomentsInputsCacheKey) and search matches new text only.
        let keyBeforeEdit = makeCacheKey()
        h.actions.saveVoiceTranscript("Moonlight harbor walk", for: "v-own")
        let keyAfterEdit = makeCacheKey()
        XCTAssertNotEqual(keyBeforeEdit, keyAfterEdit, "Editing transcript must invalidate MomentsInputsCacheKey via voiceRevision")
        XCTAssertEqual(searchIDs("Moonlight"), ["P1"])
        XCTAssertEqual(searchIDs("Lanterns"), [], "Old transcript text must no longer match after edit")

        // Delete voice memory -> voiceRevision bumps and search no longer matches deleted transcript.
        let keyBeforeDelete = makeCacheKey()
        XCTAssertTrue(h.actions.deleteVoiceMemory(id: "v-own"))
        await h.actions.lastVoiceDeleteTask?.value
        let keyAfterDelete = makeCacheKey()
        XCTAssertNotEqual(keyBeforeDelete, keyAfterDelete, "Deleting voice memory must invalidate MomentsInputsCacheKey via voiceRevision")
        XCTAssertEqual(searchIDs("Moonlight"), [], "Deleted voice transcript must be removed from search")
    }
}
