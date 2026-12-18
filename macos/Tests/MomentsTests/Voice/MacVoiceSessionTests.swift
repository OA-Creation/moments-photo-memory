import CloudKit
import Foundation
import MomentsCore
import os
import SwiftData
import XCTest
@testable import Moments

@MainActor
private final class FakeSessionRecordingBackend: VoiceRecordingBackend {
    var simulatedElapsed: TimeInterval = 3.0
    var shouldThrowOnStart = false
    var startCalls = 0
    var cancelCalls = 0
    private var outputURL: URL?

    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws {
        startCalls += 1
        if shouldThrowOnStart { throw VoiceRecorderError.backendFailed }
        self.outputURL = outputURL
    }
    func currentTime() -> TimeInterval { simulatedElapsed }
    func sampleNormalizedPeak() -> Float { 0.65 }
    func finishRecording() -> TimeInterval {
        if let outputURL { _ = try? SyntheticAudioFixture.writeM4A(to: outputURL, durationSeconds: 0.6) }
        return simulatedElapsed
    }
    func cancelRecording() {
        cancelCalls += 1
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }
}

@MainActor
private final class FakeSessionPlaybackBackend: VoicePlaybackBackend {
    var loadCalls = 0
    var pauseCalls = 0
    var resumeCalls = 0
    var stopCalls = 0
    var lastSeek: TimeInterval?
    var lastRate: Float?
    var simulatedDuration: TimeInterval = 38.0
    private var position: TimeInterval = 0

    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval {
        loadCalls += 1; lastRate = rate; position = 0; return simulatedDuration
    }
    func pause() { pauseCalls += 1 }
    func resume() -> Bool { resumeCalls += 1; return true }
    func seek(to time: TimeInterval) { position = max(0, time); lastSeek = position }
    func setRate(_ rate: Float) { lastRate = rate }
    func currentTime() -> TimeInterval { position }
    func stop() { stopCalls += 1; position = 0 }
}

private final class FakeSessionTranscriptionBackend: VoiceTranscriptionBackend, @unchecked Sendable {
    var status: VoiceTranscriptionModelStatus = .installed
    var resultText: String? = "Warm wind over the bridge."
    var shouldThrow = false
    var downloadCalls = 0

    var isPlatformSupported: Bool { status != .osUnsupported }
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { status }
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        downloadCalls += 1; onProgress?(1.0); status = .installed; return true
    }
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? {
        if shouldThrow { throw VoiceTranscriptionBackendError.unreadableAudio }
        return resultText
    }
}

private final class FakeMicrophoneAuthorizer: MacMicrophoneAuthorizer, @unchecked Sendable {
    struct State {
        var status: MacMicrophonePermissionStatus
        var grantOnRequest: Bool
        var statusCalls = 0
        var requestCalls = 0
        var suspendRequest = false
        var continuation: CheckedContinuation<Bool, Never>?
        var requestStartedContinuation: CheckedContinuation<Void, Never>?
    }
    private let lock: OSAllocatedUnfairLock<State>

    init(status: MacMicrophonePermissionStatus = .authorized, grantOnRequest: Bool = true, suspendRequest: Bool = false) {
        self.lock = OSAllocatedUnfairLock(initialState: State(status: status, grantOnRequest: grantOnRequest, suspendRequest: suspendRequest))
    }

    var statusCalls: Int { lock.withLock { $0.statusCalls } }
    var requestCalls: Int { lock.withLock { $0.requestCalls } }

    func authorizationStatus() -> MacMicrophonePermissionStatus {
        lock.withLock {
            $0.statusCalls += 1
            return $0.status
        }
    }

    func requestAccess() async -> Bool {
        let shouldSuspend = lock.withLock { state -> Bool in
            state.requestCalls += 1
            return state.suspendRequest
        }
        if shouldSuspend {
            return await withCheckedContinuation { cont in
                let waiter = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                    state.continuation = cont
                    let started = state.requestStartedContinuation
                    state.requestStartedContinuation = nil
                    return started
                }
                waiter?.resume()
            }
        }
        return lock.withLock { state in
            state.status = state.grantOnRequest ? .authorized : .denied
            return state.grantOnRequest
        }
    }

    func waitUntilRequestStarted() async {
        await withCheckedContinuation { cont in
            let alreadyStarted = lock.withLock { state -> Bool in
                if state.continuation != nil { return true }
                state.requestStartedContinuation = cont
                return false
            }
            if alreadyStarted { cont.resume() }
        }
    }

    func resumeRequest(granted: Bool) {
        let cont = lock.withLock { state -> CheckedContinuation<Bool, Never>? in
            state.status = granted ? .authorized : .denied
            let c = state.continuation
            state.continuation = nil
            return c
        }
        cont?.resume(returning: granted)
    }
}

private final class DelayedVoiceAudioCloudBackend: VoiceAudioCloudBackend, @unchecked Sendable {
    private struct Box {
        var continuation: CheckedContinuation<CKRecord?, any Error>?
        var startedWaiter: CheckedContinuation<Void, Never>?
        var fetchCount = 0
    }
    private let lock = OSAllocatedUnfairLock(initialState: Box())

    var fetchCount: Int { lock.withLock { $0.fetchCount } }

    func fetchVoiceAudioRecord(with id: CKRecord.ID, desiredKeys: [CKRecord.FieldKey]) async throws -> CKRecord? {
        try await withCheckedThrowingContinuation { cont in
            let waiter = lock.withLock { box -> CheckedContinuation<Void, Never>? in
                box.fetchCount += 1
                box.continuation = cont
                let w = box.startedWaiter
                box.startedWaiter = nil
                return w
            }
            waiter?.resume()
        }
    }

    func waitUntilFetchStarted() async {
        await withCheckedContinuation { cont in
            let alreadyStarted = lock.withLock { box -> Bool in
                if box.continuation != nil { return true }
                box.startedWaiter = cont
                return false
            }
            if alreadyStarted { cont.resume() }
        }
    }

    func resumeFetch(record: CKRecord?) {
        let cont = lock.withLock { box -> CheckedContinuation<CKRecord?, any Error>? in
            let c = box.continuation
            box.continuation = nil
            return c
        }
        cont?.resume(returning: record)
    }
}

@MainActor
final class MacVoiceSessionTests: XCTestCase {
    private var tempDir: URL!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        tempDir = try SyntheticAudioFixture.makeVerifiedTempDirectory(name: "MacVoiceSessionTests")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Schema(versionedSchema: SchemaV14.self), configurations: [config])
        context = ModelContext(container)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func makeSession(
        enabled: Bool = true,
        componentsEnabled: Bool? = nil,
        rec: FakeSessionRecordingBackend? = nil,
        play: FakeSessionPlaybackBackend? = nil,
        tx: FakeSessionTranscriptionBackend? = nil,
        mic: FakeMicrophoneAuthorizer? = nil
    ) -> (MacVoiceSession, FakeSessionRecordingBackend, FakeSessionPlaybackBackend, FakeSessionTranscriptionBackend, VoiceAudioStore, FakeMicrophoneAuthorizer) {
        let engineEnabled = componentsEnabled ?? enabled
        let recBackend = rec ?? FakeSessionRecordingBackend()
        let playBackend = play ?? FakeSessionPlaybackBackend()
        let txBackend = tx ?? FakeSessionTranscriptionBackend()
        let micAuth = mic ?? FakeMicrophoneAuthorizer(status: .authorized)
        let store = VoiceAudioStore(storeFolder: tempDir, platform: .macOS, isEnabled: { engineEnabled })
        let recorder = VoiceRecorder(backend: recBackend, stagingDirectory: tempDir.appendingPathComponent("staging", isDirectory: true),
                                     isEnabled: { engineEnabled }, onWillStartRecording: nil, meterIntervalSeconds: 10.0, observeSystemInterruptions: false)
        let player = VoicePlayer(backend: playBackend, coordinator: VoicePlaybackCoordinator(), isEnabled: { engineEnabled })
        let transcriber = VoiceTranscriber(backend: txBackend, isEnabled: { engineEnabled })
        let session = MacVoiceSession(
            recorder: recorder, player: player, audioStore: store, transcriber: transcriber,
            microphoneAuthorizer: micAuth, isEnabled: { enabled }
        )
        return (session, recBackend, playBackend, txBackend, store, micAuth)
    }

    private func seedStoredVoice(id: String, mediaID: String, isOwn: Bool, store: VoiceAudioStore) async throws -> VoiceMemory {
        let tmp = tempDir.appendingPathComponent("seed-\(id).m4a")
        let data = try SyntheticAudioFixture.writeM4A(to: tmp, durationSeconds: 0.6)
        let sha = VoiceMemoryRules.sha256Hex(of: data)
        let stored = try await store.storeAudio(
            from: tmp, voiceID: id, bucket: isOwn ? .own : .cache, durationSeconds: 12.0, expectedSHA256: sha
        )
        try? FileManager.default.removeItem(at: tmp)
        let voice = VoiceMemory(
            id: id, mediaID: mediaID, authorAccountID: isOwn ? MomentsAccount.localID : "demo-partner",
            durationSeconds: 12.0, byteCount: stored.byteCount, audioSHA256: stored.sha256, waveformBins: WaveformBins.silent
        )
        context.insert(voice)
        try context.save()
        return voice
    }

    func testFlagOffBlocksRecordingAndFetching() async throws {
        // Seed a real VoiceMemory row AND real stored audio so removing any single `isEnabled()` gate
        // on MacVoiceSession (startRecording, refreshVoicePresence, hasVoiceMemory, fetchVoiceMemories,
        // cachedVoiceMemories, togglePlay) immediately fails this test.
        let (disabledSession, rec, play, _, store, mic) = makeSession(enabled: false, componentsEnabled: true)
        let seeded = try await seedStoredVoice(id: "v-flag-off", mediaID: "photo-1", isOwn: true, store: store)

        disabledSession.refreshVoicePresence(in: context)
        XCTAssertFalse(disabledSession.hasVoiceMemory(for: "photo-1"))
        XCTAssertTrue(disabledSession.fetchVoiceMemories(for: ["photo-1"], in: context).isEmpty)
        XCTAssertTrue(disabledSession.cachedVoiceMemories(for: ["photo-1"], in: context).isEmpty)

        let started = await disabledSession.startRecording(for: "photo-1", existingOwnCount: 0, context: context)
        XCTAssertFalse(started)
        XCTAssertEqual(rec.startCalls, 0)
        XCTAssertFalse(disabledSession.isRecording)
        XCTAssertNil(disabledSession.notice, "Flag-off startRecording must not fall through to recorder or set a notice")
        XCTAssertEqual(mic.statusCalls, 0, "Flag-off must never query microphone permission")
        XCTAssertEqual(mic.requestCalls, 0)

        disabledSession.togglePlay(voice: seeded)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(play.loadCalls, 0)
        XCTAssertEqual(disabledSession.player.state, .idle)
        XCTAssertTrue(disabledSession.audioAvailabilityByID.isEmpty)

        // Contrast: also verify when both session and engine are disabled, startRecording still sets no notice.
        let (fullyDisabled, rec2, _, _, _, mic2) = makeSession(enabled: false, componentsEnabled: false)
        let started2 = await fullyDisabled.startRecording(for: "photo-1", existingOwnCount: 0, context: context)
        XCTAssertFalse(started2)
        XCTAssertEqual(rec2.startCalls, 0)
        XCTAssertNil(fullyDisabled.notice)
        XCTAssertEqual(mic2.statusCalls, 0)

        // Contrast: an enabled session sees the seeded row for "photo-1" and not for "photo-other".
        let (enabledSession, _, _, _, _, _) = makeSession(enabled: true)
        enabledSession.refreshVoicePresence(in: context)
        XCTAssertTrue(enabledSession.hasVoiceMemory(for: "photo-1"))
        XCTAssertEqual(enabledSession.fetchVoiceMemories(for: ["photo-1"], in: context).map(\.id), ["v-flag-off"])
        XCTAssertTrue(enabledSession.fetchVoiceMemories(for: ["photo-other"], in: context).isEmpty)
    }

    func testMicrophonePermissionRequestedOnlyOnFirstTapAndDenialNeverRecords() async throws {
        let approvedDeniedCopy = String(localized: "Couldn’t start recording. Check microphone access in System Settings.", table: "Voice")
        let stagingDir = tempDir.appendingPathComponent("staging", isDirectory: true)

        // (a) Init / launch never queries or requests microphone permission.
        let micNotDeterminedDeny = FakeMicrophoneAuthorizer(status: .notDetermined, grantOnRequest: false)
        let (session1, rec1, _, _, _, _) = makeSession(enabled: true, mic: micNotDeterminedDeny)
        XCTAssertEqual(micNotDeterminedDeny.statusCalls, 0)
        XCTAssertEqual(micNotDeterminedDeny.requestCalls, 0)

        // (b) .notDetermined -> user declines: requests once, shows approved copy, never starts recorder or creates staging file.
        let deniedResult = await session1.startRecording(for: "photo-mic-1", existingOwnCount: 0, context: context)
        XCTAssertFalse(deniedResult)
        XCTAssertEqual(micNotDeterminedDeny.statusCalls, 1)
        XCTAssertEqual(micNotDeterminedDeny.requestCalls, 1)
        XCTAssertEqual(rec1.startCalls, 0)
        XCTAssertFalse(session1.isRecording)
        XCTAssertEqual(session1.notice(for: ["photo-mic-1"]), VoiceNotice(mediaID: "photo-mic-1", kind: .problem, text: approvedDeniedCopy))
        XCTAssertNil(session1.notice(for: ["photo-other"]))
        let stagingItems = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(stagingItems.isEmpty, "Denied permission must not create any staging audio file")

        // (c) .denied and .restricted: show approved copy without re-requesting system prompt or starting recorder.
        for status in [MacMicrophonePermissionStatus.denied, .restricted] {
            let micBlocked = FakeMicrophoneAuthorizer(status: status, grantOnRequest: false)
            let (blockedSession, recBlocked, _, _, _, _) = makeSession(enabled: true, mic: micBlocked)
            let ok = await blockedSession.startRecording(for: "photo-blocked", existingOwnCount: 0, context: context)
            XCTAssertFalse(ok)
            XCTAssertEqual(micBlocked.statusCalls, 1)
            XCTAssertEqual(micBlocked.requestCalls, 0, "Already denied/restricted status must not call requestAccess")
            XCTAssertEqual(recBlocked.startCalls, 0)
            XCTAssertFalse(blockedSession.isRecording)
            XCTAssertEqual(blockedSession.notice(for: ["photo-blocked"])?.text, approvedDeniedCopy)
        }

        // (d) .notDetermined -> granted: requests once and starts recording cleanly.
        let micGrant = FakeMicrophoneAuthorizer(status: .notDetermined, grantOnRequest: true)
        let (grantSession, recGrant, _, _, _, _) = makeSession(enabled: true, mic: micGrant)
        let grantedResult = await grantSession.startRecording(for: "photo-grant", existingOwnCount: 0, context: context)
        XCTAssertTrue(grantedResult)
        XCTAssertEqual(micGrant.requestCalls, 1)
        XCTAssertEqual(recGrant.startCalls, 1)
        XCTAssertTrue(grantSession.isRecording(for: "photo-grant"))
        XCTAssertNil(grantSession.notice)
        grantSession.cancelRecording()

        // (e) .notDetermined -> view disappears while TCC prompt is open: granting later must NOT start recording.
        let micSuspended = FakeMicrophoneAuthorizer(status: .notDetermined, grantOnRequest: true, suspendRequest: true)
        let (dismissSession, recDismiss, _, _, _, _) = makeSession(enabled: true, mic: micSuspended)
        let pendingTask = Task { @MainActor in
            await dismissSession.startRecording(for: "photo-dismiss", existingOwnCount: 0, context: context)
        }
        await micSuspended.waitUntilRequestStarted()
        XCTAssertTrue(dismissSession.isRequestingMicrophonePermission)
        dismissSession.handleViewDisappear(for: "photo-dismiss", context: context)
        micSuspended.resumeRequest(granted: true)
        let startedAfterDismiss = await pendingTask.value
        XCTAssertFalse(startedAfterDismiss)
        XCTAssertEqual(recDismiss.startCalls, 0)
        XCTAssertFalse(dismissSession.isRecording)
    }

    func testRecordCancelConfirmSaveEnforcesThreePerPhotoAndPreservesHandwrittenMemory() async throws {
        let photo = MediaItem(id: "photo-1", kind: .photo, width: 100, height: 100, source: .demo, title: "Bridge")
        let handwritten = Memory(id: "mem-1", text: "Handwritten words stay untouched.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        context.insert(photo)
        context.insert(handwritten)
        try context.save()

        let (session, rec, _, _, store, _) = makeSession(enabled: true)

        // Cancel confirmation threshold (> 5 s).
        rec.simulatedElapsed = 2.0
        let started1 = await session.startRecording(for: photo.id, existingOwnCount: 0, context: context)
        XCTAssertTrue(started1)
        session.recorder.pollMeterTick()
        XCTAssertFalse(session.shouldConfirmCancel)
        rec.simulatedElapsed = 6.2
        session.recorder.pollMeterTick()
        XCTAssertTrue(session.shouldConfirmCancel)
        session.cancelRecording()
        XCTAssertEqual(rec.cancelCalls, 1)
        XCTAssertFalse(session.isRecording)

        // Too-short recording (< 0.5 s) is discarded cleanly with photo-scoped notice.
        rec.simulatedElapsed = 0.2
        let started2 = await session.startRecording(for: photo.id, existingOwnCount: 0, context: context)
        XCTAssertTrue(started2)
        let tooShort = await session.stopAndSaveRecording(context: context)
        XCTAssertNil(tooShort)
        XCTAssertEqual(session.notice(for: [photo.id])?.kind, .problem)
        XCTAssertNil(session.notice(for: ["photo-unrelated"]))

        // Save valid recording -> persists VoiceMemory + Own audio + removes staging file + transcribes without touching Memory.text.
        rec.simulatedElapsed = 18.0
        let started3 = await session.startRecording(for: photo.id, existingOwnCount: 0, context: context)
        XCTAssertTrue(started3)
        let saved = await session.stopAndSaveRecording(context: context)
        XCTAssertNotNil(saved)
        let savedVoice = try XCTUnwrap(saved)
        XCTAssertEqual(savedVoice.mediaID, photo.id)
        XCTAssertEqual(savedVoice.durationSeconds, 18.0)
        XCTAssertTrue(session.hasVoiceMemory(for: photo.id))
        let storedAudio = await store.existingAudio(for: savedVoice.id)
        XCTAssertEqual(storedAudio?.bucket, .own)
        let stagingDir = tempDir.appendingPathComponent("staging", isDirectory: true)
        let remainingStaging = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(remainingStaging.isEmpty, "Staging file must be deleted off main thread after persistFinished")

        // Wait briefly for async transcription to complete.
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(savedVoice.transcript, "Warm wind over the bridge.")
        XCTAssertEqual(savedVoice.transcriptStatus, .ready)
        XCTAssertEqual(handwritten.text, "Handwritten words stay untouched.")

        // Inline edit updates VoiceMemory.transcript and marks .edited without altering handwritten Memory.
        session.saveEditedTranscript(voice: savedVoice, text: "Edited voice note.", context: context)
        XCTAssertEqual(savedVoice.transcript, "Edited voice note.")
        XCTAssertEqual(savedVoice.transcriptStatus, .edited)
        XCTAssertEqual(handwritten.text, "Handwritten words stay untouched.")

        // Clearing transcript sets nil while keeping audio file intact.
        session.saveEditedTranscript(voice: savedVoice, text: "   ", context: context)
        XCTAssertNil(savedVoice.transcript)
        XCTAssertEqual(savedVoice.transcriptStatus, .edited)
        let stillThere = await store.existingAudio(for: savedVoice.id)
        XCTAssertNotNil(stillThere)

        // Max 3 per person per photo enforced.
        let overCap = await session.startRecording(for: photo.id, existingOwnCount: VoiceMemoryRules.maxPerPhotoPerAuthor, context: context)
        XCTAssertFalse(overCap)
        XCTAssertFalse(session.isRecording)
    }

    func testPlayPauseResumeSeekSpeedOfflineAndDeleteFlow() async throws {
        let photo = MediaItem(id: "photo-2", kind: .photo, width: 100, height: 100, source: .demo, title: "Harbor")
        let handwritten = Memory(id: "mem-2", text: "Keep this handwritten memory.", author: .me, authorAccountID: MomentsAccount.localID, mediaItem: photo)
        context.insert(photo); context.insert(handwritten)
        try context.save()

        let (session, rec, play, _, store, _) = makeSession(enabled: true)
        rec.simulatedElapsed = 38.0
        let started = await session.startRecording(for: photo.id, existingOwnCount: 0, context: context)
        XCTAssertTrue(started)
        let savedVoice = await session.stopAndSaveRecording(context: context)
        let voice = try XCTUnwrap(savedVoice)
        // Wait for initial auto-transcription to settle before verifying playback-tick cache stability.
        try await Task.sleep(for: .milliseconds(120))

        // Cached voice query fetches once and stays cached across 10 Hz playback ticks.
        let initialCount = session.voiceFetchCount
        XCTAssertEqual(session.cachedVoiceMemories(for: [photo.id], in: context).map(\.id), [voice.id])
        XCTAssertEqual(session.voiceFetchCount, initialCount + 1)

        session.togglePlay(voice: voice)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(play.loadCalls, 1)
        XCTAssertEqual(session.player.state.activeVoiceID, voice.id)
        XCTAssertGreaterThan(session.activePlaybackTime, 0)
        _ = session.cachedVoiceMemories(for: [photo.id], in: context)
        _ = session.cachedVoiceMemories(for: [photo.id], in: context)
        XCTAssertEqual(session.voiceFetchCount, initialCount + 1, "Playback ticks must not re-query SwiftData")

        session.cycleSpeed()
        XCTAssertEqual(play.lastRate, VoicePlaybackRate.fast.rawValue)
        session.seek(voiceID: voice.id, fraction: 0.5, duration: 38.0)
        XCTAssertEqual(play.lastSeek ?? -1, 19.0, accuracy: 0.01)

        session.togglePlay(voice: voice) // pause
        XCTAssertEqual(play.pauseCalls, 1)
        session.togglePlay(voice: voice) // resume
        XCTAssertEqual(play.resumeCalls, 1)

        // Deleting voice stops playback, removes audio file, removes VoiceMemory, preserves Memory.
        session.deleteVoiceMemory(voice, context: context)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(play.stopCalls, 1)
        XCTAssertEqual(session.player.state, .idle)
        XCTAssertTrue(session.fetchVoiceMemories(for: [photo.id], in: context).isEmpty)
        let removedAudio = await store.existingAudio(for: voice.id)
        XCTAssertNil(removedAudio)
        XCTAssertEqual(handwritten.text, "Keep this handwritten memory.")

        // Missing local + no cloud backend -> offlineUnavailable state.
        let evicted = VoiceMemory(
            id: "v-evicted", mediaID: photo.id, authorAccountID: "demo-partner", durationSeconds: 20,
            byteCount: 1024, audioSHA256: String(repeating: "a", count: 64), waveformBins: WaveformBins.silent
        )
        context.insert(evicted); try context.save()
        session.togglePlay(voice: evicted)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(session.audioAvailabilityByID[evicted.id], .offlineUnavailable)
    }

    func testStaleTogglePlayDoesNotHijackAndNoticeClearsOnPhotoChange() async throws {
        let (session, _, play, _, store, _) = makeSession(enabled: true)
        let delayedCloud = DelayedVoiceAudioCloudBackend()
        let zoneID = CKRecordZone.ID(zoneName: "shared", ownerName: CKCurrentUserDefaultName)
        await store.configure(sharedBackend: delayedCloud, sharedZoneID: zoneID)

        // Prepare valid asset file for evicted clip A and local file for clip B.
        let assetFileA = tempDir.appendingPathComponent("cloud-clip-a.m4a")
        let dataA = try SyntheticAudioFixture.writeM4A(to: assetFileA, durationSeconds: 0.6)
        let shaA = VoiceMemoryRules.sha256Hex(of: dataA)
        let clipA = VoiceMemory(
            id: "v-slow-a", mediaID: "photo-a", authorAccountID: "demo-partner",
            durationSeconds: 20, byteCount: dataA.count, audioSHA256: shaA, waveformBins: WaveformBins.silent
        )
        context.insert(clipA)
        try context.save()
        let clipB = try await seedStoredVoice(id: "v-local-b", mediaID: "photo-b", isOwn: true, store: store)

        // Tap Play on evicted clip A -> suspends in on-demand fetch.
        session.togglePlay(voice: clipA)
        await delayedCloud.waitUntilFetchStarted()
        XCTAssertEqual(session.audioAvailabilityByID[clipA.id], .fetching)

        // Before clip A resolves, tap Play on local clip B -> clip B plays immediately.
        session.togglePlay(voice: clipB)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(session.player.state.activeVoiceID, clipB.id)
        XCTAssertEqual(play.loadCalls, 1)
        XCTAssertNotEqual(session.audioAvailabilityByID[clipA.id], .fetching)

        // Now clip A's slow CloudKit fetch finally returns a valid record: it must NOT hijack clip B.
        let recordID = CKRecord.ID(recordName: SyncRecordName.make(type: .voiceMemory, id: clipA.id), zoneID: zoneID)
        let record = CKRecord(recordType: "VoiceMemory", recordID: recordID)
        record[VoiceAudioStore.audioAssetFieldKey] = CKAsset(fileURL: assetFileA)
        delayedCloud.resumeFetch(record: record)
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(session.player.state.activeVoiceID, clipB.id, "Stale togglePlay fetch must not hijack active playback")
        XCTAssertEqual(play.loadCalls, 1)

        // Cross-photo notice isolation & cleanup on view disappear.
        let micDenied = FakeMicrophoneAuthorizer(status: .denied)
        let (noticeSession, _, _, _, _, _) = makeSession(enabled: true, mic: micDenied)
        _ = await noticeSession.startRecording(for: "photo-a", existingOwnCount: 0, context: context)
        XCTAssertNotNil(noticeSession.notice(for: ["photo-a"]))
        XCTAssertNil(noticeSession.notice(for: ["photo-b"]))
        noticeSession.handleViewDisappear(for: "photo-a", context: context)
        XCTAssertNil(noticeSession.notice(for: ["photo-a"]))
    }

    func testDisappearAutoSavesAndModelDownloadPath() async throws {
        let (session, rec, _, tx, _, _) = makeSession(enabled: true)
        tx.status = .supported
        rec.simulatedElapsed = 10.0
        let started = await session.startRecording(for: "photo-3", existingOwnCount: 0, context: context)
        XCTAssertTrue(started)
        session.handleRecordingDisappear(for: "photo-3", context: context)
        try await Task.sleep(for: .milliseconds(200))

        let fetched = session.fetchVoiceMemories(for: ["photo-3"], in: context)
        XCTAssertEqual(fetched.count, 1)
        let voice = try XCTUnwrap(fetched.first)
        XCTAssertNotNil(session.modelDownloadLocaleByID[voice.id])

        // Explicit user-triggered download installs model and completes transcription.
        session.downloadModel(for: voice, localeIdentifier: "en-US", context: context)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(tx.downloadCalls, 1)
        XCTAssertEqual(voice.transcript, "Warm wind over the bridge.")
        XCTAssertEqual(voice.transcriptStatus, .ready)
    }
}
