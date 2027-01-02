// not-high-risk: Mac voice UI session coordinating VoiceRecorder, VoicePlayer, VoiceTranscriber, and VoiceAudioStore
import AVFoundation
import Foundation
import MomentsCore
import Observation
import SwiftData
import SwiftUI

enum MacMicrophonePermissionStatus: Equatable, Sendable { case notDetermined, authorized, denied, restricted }
protocol MacMicrophoneAuthorizer: Sendable {
    func authorizationStatus() -> MacMicrophonePermissionStatus
    func requestAccess() async -> Bool
}
struct AVFoundationMicrophoneAuthorizer: MacMicrophoneAuthorizer {
    func authorizationStatus() -> MacMicrophonePermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }
    func requestAccess() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }
}
struct VoiceNotice: Equatable, Sendable { let mediaID: String; let kind: PaperStatus.Kind; let text: String }

/// Coordinates Mac voice recording, exclusive playback, on-device transcription,
/// and inline transcript editing over the shared V14 voice engine APIs.
@MainActor
@Observable
final class MacVoiceSession {
    private struct VoiceQueryCacheKey: Hashable { let mediaIDs: [String]; let revision: Int; let contextID: ObjectIdentifier }

    static let shared = MacVoiceSession()
    let recorder: VoiceRecorder; let player: VoicePlayer; let audioStore: VoiceAudioStore; let transcriber: VoiceTranscriber
    private let microphoneAuthorizer: any MacMicrophoneAuthorizer; private let isEnabled: @Sendable () -> Bool

    private(set) var recordingMediaID: String?; private(set) var isRequestingMicrophonePermission = false
    private(set) var activePlaybackTime: TimeInterval = 0
    private(set) var audioAvailabilityByID: [String: VoiceStripAudioAvailability] = [:]
    private(set) var modelDownloadLocaleByID: [String: String] = [:]
    private(set) var modelDownloadProgressByID: [String: Double] = [:]
    private(set) var failedTranscriptionIDs: Set<String> = []; private(set) var osUnsupportedIDs: Set<String> = []
    private(set) var mediaIDsWithVoice: Set<String> = []; private(set) var notice: VoiceNotice?; private(set) var dataRevision: Int = 0
    @ObservationIgnored private(set) var voiceFetchCount: Int = 0
    @ObservationIgnored private var voiceQueryCache: [VoiceQueryCacheKey: [VoiceMemory]] = [:]
    @ObservationIgnored private var playbackTickTask: Task<Void, Never>?; @ObservationIgnored private var playbackLoadTask: Task<Void, Never>?
    @ObservationIgnored private var playbackRequestToken: UInt64 = 0; @ObservationIgnored private var loadingVoiceID: String?
    @ObservationIgnored private var pinnedPlaybackVoiceID: String?; @ObservationIgnored private var playbackStartedAt: Date = .now
    @ObservationIgnored private var playbackBaseOffset: TimeInterval = 0; @ObservationIgnored private var activeRecordingContext: ModelContext?
    @ObservationIgnored private var pendingRecordingMediaID: String?; @ObservationIgnored private var recordingAttemptToken: UInt64 = 0

    init(
        recorder: VoiceRecorder? = nil, player: VoicePlayer? = nil, audioStore: VoiceAudioStore = .shared,
        transcriber: VoiceTranscriber? = nil, microphoneAuthorizer: (any MacMicrophoneAuthorizer)? = nil,
        isEnabled: @escaping @Sendable () -> Bool = { VoiceMemoriesFlag.isEnabled }
    ) {
        self.isEnabled = isEnabled; self.audioStore = audioStore
        #if DEBUG
        let uiTest = ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") && recorder == nil && player == nil && transcriber == nil
        self.recorder = uiTest ? VoiceRecorder(backend: MacVoiceUITestRecordingBackend(), isEnabled: isEnabled, meterIntervalSeconds: 0.08) : (recorder ?? VoiceRecorder(isEnabled: isEnabled))
        self.player = uiTest ? VoicePlayer(backend: MacVoiceUITestPlaybackBackend(), isEnabled: isEnabled) : (player ?? VoicePlayer(isEnabled: isEnabled))
        self.transcriber = uiTest ? VoiceTranscriber(backend: MacVoiceUITestTranscriptionBackend(), isEnabled: isEnabled) : (transcriber ?? VoiceTranscriber(isEnabled: isEnabled))
        self.microphoneAuthorizer = microphoneAuthorizer ?? (uiTest ? AlwaysAuthorizedMicrophoneAuthorizer() : AVFoundationMicrophoneAuthorizer())
        #else
        self.recorder = recorder ?? VoiceRecorder(isEnabled: isEnabled); self.player = player ?? VoicePlayer(isEnabled: isEnabled)
        self.transcriber = transcriber ?? VoiceTranscriber(isEnabled: isEnabled); self.microphoneAuthorizer = microphoneAuthorizer ?? AVFoundationMicrophoneAuthorizer()
        #endif
        self.recorder.onAutoFinalized = { [weak self] finished in
            guard let self, let mediaID = self.recordingMediaID, let ctx = self.activeRecordingContext else { return }
            self.recordingMediaID = nil; self.activeRecordingContext = nil
            Task { @MainActor in await self.persistFinished(finished, mediaID: mediaID, context: ctx) }
        }
        self.recorder.onAutoDiscarded = { [weak self] _ in
            guard let self else { return }
            let mediaID = self.recordingMediaID; self.recordingMediaID = nil; self.activeRecordingContext = nil
            if let mediaID { self.notice = VoiceNotice(mediaID: mediaID, kind: .problem, text: String(localized: "Recording was too short to keep.", table: "Voice")) }
        }
        self.player.onActiveVoiceChanged = { [weak self] id in
            guard let self else { return }
            if let prev = self.pinnedPlaybackVoiceID, prev != id { self.pinnedPlaybackVoiceID = nil; Task { await self.audioStore.unpin(voiceID: prev) } }
            if let id { self.pinnedPlaybackVoiceID = id; Task { await self.audioStore.pin(voiceID: id) } } else { self.stopPlaybackTicker() }
        }
    }

    var isRecording: Bool { recordingMediaID != nil }
    func isRecording(for mediaID: String) -> Bool { recordingMediaID == mediaID }
    func hasVoiceMemory(for mediaID: String) -> Bool { isEnabled() && mediaIDsWithVoice.contains(mediaID) }
    func notice(for mediaIDs: [String]) -> VoiceNotice? { guard let notice, mediaIDs.contains(notice.mediaID) else { return nil }; return notice }
    func clearNotice(for mediaID: String) { if notice?.mediaID == mediaID { notice = nil } }
    var shouldConfirmCancel: Bool { if case .recording(let s, _) = recorder.state { return s > 5 }; return false }

    func refreshVoicePresence(in context: ModelContext) {
        guard isEnabled() else { return }
        mediaIDsWithVoice = Set(((try? context.fetch(FetchDescriptor<VoiceMemory>())) ?? []).map(\.mediaID)); bumpDataRevision()
    }
    func fetchVoiceMemories(for mediaIDs: [String], in context: ModelContext) -> [VoiceMemory] {
        guard isEnabled(), !mediaIDs.isEmpty else { return [] }
        let unique = Array(Set(mediaIDs))
        let predicate: Predicate<VoiceMemory> = (unique.count == 1 ? unique.first.map { single in #Predicate<VoiceMemory> { $0.mediaID == single } } : nil)
            ?? #Predicate<VoiceMemory> { unique.contains($0.mediaID) }
        voiceFetchCount &+= 1
        return (try? context.fetch(FetchDescriptor<VoiceMemory>(predicate: predicate, sortBy: [SortDescriptor(\VoiceMemory.createdAt)]))) ?? []
    }
    func cachedVoiceMemories(for mediaIDs: [String], in context: ModelContext) -> [VoiceMemory] {
        guard isEnabled(), !mediaIDs.isEmpty else { return [] }
        let key = VoiceQueryCacheKey(mediaIDs: mediaIDs, revision: dataRevision, contextID: ObjectIdentifier(context))
        if let cached = voiceQueryCache[key] { return cached }
        let fetched = fetchVoiceMemories(for: mediaIDs, in: context); voiceQueryCache[key] = fetched; return fetched
    }

    @discardableResult
    func startRecording(for mediaID: String, existingOwnCount: Int, context: ModelContext) async -> Bool {
        guard isEnabled(), VoiceMemoryRules.canRecordMore(existingCountForAuthor: existingOwnCount), !isRecording, !isRequestingMicrophonePermission else { return false }
        clearNotice(for: mediaID)
        let micDeniedText = String(localized: "Couldn’t start recording. Check microphone access in System Settings.", table: "Voice")
        switch microphoneAuthorizer.authorizationStatus() {
        case .denied, .restricted: notice = VoiceNotice(mediaID: mediaID, kind: .problem, text: micDeniedText); return false
        case .notDetermined:
            isRequestingMicrophonePermission = true; pendingRecordingMediaID = mediaID; recordingAttemptToken &+= 1
            let attempt = recordingAttemptToken
            defer { isRequestingMicrophonePermission = false; if pendingRecordingMediaID == mediaID { pendingRecordingMediaID = nil } }
            guard await microphoneAuthorizer.requestAccess() else { notice = VoiceNotice(mediaID: mediaID, kind: .problem, text: micDeniedText); return false }
            guard recordingAttemptToken == attempt, pendingRecordingMediaID == mediaID, isEnabled(), !isRecording else { return false }
        case .authorized: break
        }
        invalidatePendingPlaybackLoad()
        do { try await recorder.startRecordingAsync(); recordingMediaID = mediaID; activeRecordingContext = context; return true }
        catch { notice = VoiceNotice(mediaID: mediaID, kind: .problem, text: micDeniedText); return false }
    }

    func stopAndSaveRecording(context: ModelContext) async -> VoiceMemory? {
        guard let mediaID = recordingMediaID else { return nil }
        recordingMediaID = nil; activeRecordingContext = nil
        do { return await persistFinished(try await recorder.stopRecordingAsync(), mediaID: mediaID, context: context) }
        catch VoiceRecorderError.tooShort { notice = VoiceNotice(mediaID: mediaID, kind: .problem, text: String(localized: "Recording was too short to keep.", table: "Voice")); return nil }
        catch { notice = VoiceNotice(mediaID: mediaID, kind: .problem, text: String(localized: "Couldn’t start recording. Check microphone access in System Settings.", table: "Voice")); return nil }
    }

    func cancelRecording() {
        recordingAttemptToken &+= 1; pendingRecordingMediaID = nil; recordingMediaID = nil; activeRecordingContext = nil
        recorder.cancelRecordingDetached()
    }
    func handleRecordingDisappear(for mediaID: String, context: ModelContext) {
        if pendingRecordingMediaID == mediaID { pendingRecordingMediaID = nil; recordingAttemptToken &+= 1 }
        guard recordingMediaID == mediaID else { return }
        activeRecordingContext = context
        Task { @MainActor [weak self] in _ = await self?.recorder.handleSceneEnteredBackgroundAsync() }
    }
    func handleViewDisappear(for mediaID: String, context: ModelContext) { clearNotice(for: mediaID); handleRecordingDisappear(for: mediaID, context: context) }

    @discardableResult
    private func persistFinished(_ finished: FinishedVoiceRecording, mediaID: String, context: ModelContext) async -> VoiceMemory? {
        let stagingURL = finished.fileURL, voiceID = UUID().uuidString; let savedVoice: VoiceMemory?
        do {
            let stored = try await audioStore.storeAudio(from: stagingURL, voiceID: voiceID, bucket: .own, durationSeconds: finished.durationSeconds, expectedSHA256: finished.sha256)
            let voice = VoiceMemory(
                id: voiceID, mediaID: mediaID, authorAccountID: MomentsAccount.localID, durationSeconds: finished.durationSeconds,
                byteCount: stored.byteCount, audioSHA256: stored.sha256, waveformBins: finished.waveformBins, transcriptStatusRaw: VoiceTranscriptState.pending.rawValue
            )
            context.insert(voice)
            if context.saveOrReport() {
                mediaIDsWithVoice.insert(mediaID); bumpDataRevision()
                if finished.hitMaximumCap { notice = VoiceNotice(mediaID: mediaID, kind: .done, text: String(localized: "Voice memory saved at the 3-minute limit.", table: "Voice")) }
                Task { @MainActor [weak self] in await self?.runTranscription(for: voice, forceOverwrite: false, context: context) }
                savedVoice = voice
            } else { await audioStore.removeAudio(voiceID: voiceID); savedVoice = nil }
        } catch { MomentsLog.error(.app, "voiceSaveFailed", error: error); savedVoice = nil }
        await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stagingURL) }.value
        return savedVoice
    }

    func togglePlay(voice: VoiceMemory) {
        guard isEnabled() else { return }
        switch player.state {
        case .playing(let id, _, _, _) where id == voice.id: invalidatePendingPlaybackLoad(); player.pause(); stopPlaybackTicker(); return
        case .paused(let id, let t, _, _) where id == voice.id: invalidatePendingPlaybackLoad(); if player.resume() { startPlaybackTicker(from: t) }; return
        default: break
        }
        invalidatePendingPlaybackLoad()
        let token = playbackRequestToken, voiceID = voice.id, sha = voice.audioSHA256, isOwn = AuthorNames.isLocal(voice.authorAccountID)
        loadingVoiceID = voiceID
        playbackLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var url = await self.audioStore.verifyStoredAudio(voiceID: voiceID, expectedSHA256: sha)
            guard !Task.isCancelled, self.playbackRequestToken == token, self.isEnabled() else { return }
            if url == nil {
                self.audioAvailabilityByID[voiceID] = .fetching
                url = await self.audioStore.fetchAudioOnDemand(voiceID: voiceID, expectedSHA256: sha, isOwn: isOwn)
                guard !Task.isCancelled, self.playbackRequestToken == token, self.isEnabled() else { return }
            }
            if self.loadingVoiceID == voiceID { self.loadingVoiceID = nil }
            guard let fileURL = url else { self.audioAvailabilityByID[voiceID] = .offlineUnavailable; return }
            self.audioAvailabilityByID[voiceID] = .localReady; await self.audioStore.touchAccessDate(for: voiceID)
            guard !Task.isCancelled, self.playbackRequestToken == token, self.isEnabled() else { return }
            do {
                try await self.player.playAsync(voiceID: voiceID, fileURL: fileURL)
                guard !Task.isCancelled, self.playbackRequestToken == token else { return }
                self.startPlaybackTicker(from: 0)
            } catch { MomentsLog.error(.app, "voicePlayFailed", error: error, id: voiceID) }
        }
    }

    func seek(voiceID: String, fraction: Double, duration: Double) {
        guard player.state.activeVoiceID == voiceID else { return }
        let target = min(duration, max(0, duration * fraction))
        player.seek(to: target); activePlaybackTime = target; playbackBaseOffset = target; playbackStartedAt = .now
    }
    func cycleSpeed() {
        let next: VoicePlaybackRate = { switch player.state { case .playing(_, _, _, let r), .paused(_, _, _, let r): return r.next; case .idle: return .normal } }()
        playbackBaseOffset = activePlaybackTime; playbackStartedAt = .now; player.setRate(next)
    }
    func saveEditedTranscript(voice: VoiceMemory, text: String?, context: ModelContext) {
        let u = VoiceTranscriptState.applyUserEdit(text: text, currentLocale: voice.transcriptLocale)
        voice.transcript = u.transcript; voice.transcriptLocale = u.locale; voice.transcriptStatus = u.state; voice.updatedAt = .edited(after: voice.updatedAt)
        failedTranscriptionIDs.remove(voice.id); osUnsupportedIDs.remove(voice.id); modelDownloadLocaleByID.removeValue(forKey: voice.id)
        _ = context.saveOrReport(); bumpDataRevision()
    }
    func retranscribe(voice: VoiceMemory, context: ModelContext) { Task { @MainActor [weak self] in await self?.runTranscription(for: voice, forceOverwrite: true, context: context) } }

    func downloadModel(for voice: VoiceMemory, localeIdentifier: String, context: ModelContext) {
        let id = voice.id; modelDownloadProgressByID[id] = 0.05
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.transcriber.downloadModel(for: Locale(identifier: localeIdentifier)) { p in Task { @MainActor [weak self] in self?.modelDownloadProgressByID[id] = p } }
                self.modelDownloadLocaleByID.removeValue(forKey: id); self.modelDownloadProgressByID.removeValue(forKey: id)
                await self.runTranscription(for: voice, forceOverwrite: true, context: context)
            } catch { self.modelDownloadProgressByID.removeValue(forKey: id); self.failedTranscriptionIDs.insert(id) }
        }
    }

    func runTranscription(for voice: VoiceMemory, forceOverwrite: Bool, context: ModelContext) async {
        guard isEnabled(), let fileURL = await audioStore.verifyStoredAudio(voiceID: voice.id, expectedSHA256: voice.audioSHA256) else { return }
        let voiceID = voice.id, store = audioStore; await store.pin(voiceID: voiceID); defer { Task { await store.unpin(voiceID: voiceID) } }
        failedTranscriptionIDs.remove(voiceID); osUnsupportedIDs.remove(voiceID)
        let locale = voice.transcriptLocale.map(Locale.init(identifier:)) ?? Locale.current, priorState = voice.transcriptStatus
        if forceOverwrite { voice.transcriptStatus = .pending; _ = context.saveOrReport(); bumpDataRevision() }
        switch await transcriber.transcribe(fileURL: fileURL, locale: locale, currentState: priorState, currentTranscript: voice.transcript, currentLocale: voice.transcriptLocale, forceOverwrite: forceOverwrite) {
        case .disabled: break
        case .completed(let u): applyTranscript(u, to: voice, context: context); if u.state == .ready, u.transcript != nil { InkReveal.arm("voice.\(voiceID)") }
        case .modelDownloadRequired(let loc, let u): modelDownloadLocaleByID[voiceID] = loc; applyTranscript(u, to: voice, context: context)
        case .unavailable(let u): osUnsupportedIDs.insert(voiceID); applyTranscript(u, to: voice, context: context)
        case .failed(let u): failedTranscriptionIDs.insert(voiceID); applyTranscript(u, to: voice, context: context)
        }
    }

    private func applyTranscript(_ u: VoiceTranscriptState.Update, to voice: VoiceMemory, context: ModelContext) {
        voice.transcript = u.transcript; voice.transcriptLocale = u.locale; voice.transcriptStatus = u.state; voice.updatedAt = .touched(after: voice.updatedAt); _ = context.saveOrReport(); bumpDataRevision()
    }
    func deleteVoiceMemory(_ voice: VoiceMemory, context: ModelContext) {
        let id = voice.id
        if loadingVoiceID == id || player.state.activeVoiceID == id { invalidatePendingPlaybackLoad() }
        if player.state.activeVoiceID == id { player.stop() }
        audioAvailabilityByID.removeValue(forKey: id); failedTranscriptionIDs.remove(id); osUnsupportedIDs.remove(id)
        context.delete(voice); guard context.saveOrReport() else { return }
        Task { await audioStore.removeAudio(voiceID: id) }; refreshVoicePresence(in: context)
    }

    private func invalidatePendingPlaybackLoad() {
        playbackRequestToken &+= 1; playbackLoadTask?.cancel(); playbackLoadTask = nil
        if let prev = loadingVoiceID { loadingVoiceID = nil; if audioAvailabilityByID[prev] == .fetching { audioAvailabilityByID.removeValue(forKey: prev) } }
    }
    private func bumpDataRevision() { voiceQueryCache.removeAll(keepingCapacity: true); dataRevision &+= 1 }
    private func startPlaybackTicker(from offset: TimeInterval) {
        stopPlaybackTicker(); activePlaybackTime = offset; playbackBaseOffset = offset; playbackStartedAt = .now
        playbackTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, case .playing(_, _, let dur, let rate) = self.player.state else { break }
                self.activePlaybackTime = min(dur, max(0, self.playbackBaseOffset + Date().timeIntervalSince(self.playbackStartedAt) * Double(rate.rawValue)))
            }
        }
    }
    private func stopPlaybackTicker() { playbackTickTask?.cancel(); playbackTickTask = nil; activePlaybackTime = 0 }
}

/// Leaf row observing 10 Hz playback ticks and audio availability so parent
/// sections never re-query SwiftData while playing audio.
private struct MacVoiceStripRow: View {
    let voice: VoiceMemory; let isOwn: Bool; let authorDisplayName: String
    let glossary: TranslationGlossary; let session: MacVoiceSession; let columnWidth: CGFloat; var onEditingChanged: ((Bool) -> Void)? = nil
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        VoiceMemoryStrip(
            item: VoiceStripItem(voice: voice, isOwn: isOwn, authorDisplayName: authorDisplayName),
            playbackState: session.player.state, activePlaybackTime: session.activePlaybackTime,
            audioAvailability: session.audioAvailabilityByID[voice.id] ?? .localReady,
            modelDownloadLocale: isOwn ? session.modelDownloadLocaleByID[voice.id] : nil,
            modelDownloadProgress: isOwn ? session.modelDownloadProgressByID[voice.id] : nil,
            transcriptionFailed: isOwn && session.failedTranscriptionIDs.contains(voice.id),
            isOSUnsupported: isOwn && session.osUnsupportedIDs.contains(voice.id), glossary: glossary,
            onTogglePlay: { session.togglePlay(voice: voice) }, onSeek: { session.seek(voiceID: voice.id, fraction: $0, duration: voice.durationSeconds) },
            onCycleSpeed: { session.cycleSpeed() }, onSaveTranscript: isOwn ? { session.saveEditedTranscript(voice: voice, text: $0, context: modelContext) } : nil,
            onRetranscribe: isOwn ? { session.retranscribe(voice: voice, context: modelContext) } : nil,
            onDownloadModel: isOwn ? { session.downloadModel(for: voice, localeIdentifier: $0, context: modelContext) } : nil,
            onDelete: isOwn ? { session.deleteVoiceMemory(voice, context: modelContext) } : nil, onEditingChanged: onEditingChanged
        ).frame(width: columnWidth > 0 ? columnWidth : nil, alignment: .leading)
    }
}

/// Mac tap-to-record inline bar in `PhotoInfoPanel` (`Paper.well`, 8 pt radius,
/// terracotta pulse dot — never `.red`, 48-bar live waveform, Cancel / Done).
struct MacVoiceRecorderBar: View {
    let mediaID: String; let session: MacVoiceSession; var onDismissed: () -> Void = {}
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingCancelConfirm = false; @State private var pulseDimmed = false

    private var effectiveReduceMotion: Bool {
        #if DEBUG
        return reduceMotion || ProcessInfo.processInfo.arguments.contains("-MomentsUITestReduceMotion")
        #else
        return reduceMotion
        #endif
    }
    private var elapsed: Double { if case .recording(let s, _) = session.recorder.state { return s }; return 0 }
    private var warning: Bool { if case .recording(_, let w) = session.recorder.state { return w }; return false }

    var body: some View {
        let peaks = session.recorder.livePeaks.map(Double.init)
        let timeText = warning ? "\(VoiceMemoryRules.formatDuration(elapsed)) / \(VoiceMemoryRules.formatDuration(VoiceMemoryRules.maximumDurationSeconds))" : VoiceMemoryRules.formatDuration(elapsed)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(Paper.accent).frame(width: 9, height: 9).opacity(effectiveReduceMotion ? 1 : (pulseDimmed ? 0.45 : 1)).accessibilityHidden(true)
                Text(warning ? String(localized: "Near the 3-minute limit", table: "Voice") : String(localized: "Recording…", table: "Voice"))
                    .font(.caption.weight(.semibold)).foregroundStyle(warning ? Paper.accent : Paper.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Text(verbatim: timeText).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(warning ? Paper.accent : Paper.ink).fixedSize().accessibilityIdentifier("voice.recorder.timer")
            }
            VoiceWaveformView(amplitudes: peaks.isEmpty ? Array(repeating: 0.18, count: WaveformBins.binCount) : peaks, progress: 0, tint: Paper.accent, isLive: true, barHeight: 22).accessibilityHidden(true)
            HStack {
                Spacer(minLength: 0)
                Button(String(localized: "Cancel", table: "Voice")) {
                    if session.shouldConfirmCancel { showingCancelConfirm = true } else { session.cancelRecording(); onDismissed() }
                }.keyboardShortcut(.cancelAction).accessibilityLabel(String(localized: "Cancel recording", table: "Voice")).accessibilityIdentifier("voice.recorder.cancel")
                Button { Task { _ = await session.stopAndSaveRecording(context: modelContext); onDismissed() } } label: {
                    Label(String(localized: "Done", table: "Voice"), systemImage: "checkmark")
                }.buttonStyle(.borderedProminent).tint(Paper.accent).keyboardShortcut(.return, modifiers: [])
                    .accessibilityLabel(String(localized: "Stop and save voice memory", table: "Voice")).accessibilityIdentifier("voice.recorder.done")
            }
        }
        .padding(10)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous).strokeBorder(Paper.accent.opacity(0.24)))
        .accessibilityElement(children: .contain).accessibilityIdentifier("voice.recorder.bar")
        .confirmationDialog(String(localized: "Discard this recording?", table: "Voice"), isPresented: $showingCancelConfirm, titleVisibility: .visible) {
            Button(String(localized: "Discard recording", table: "Voice"), role: .destructive) { session.cancelRecording(); onDismissed() }.accessibilityIdentifier("voice.recorder.discardConfirm")
            Button(String(localized: "Keep recording", table: "Voice"), role: .cancel) {}
        } message: { Text(String(localized: "You have recorded \(VoiceMemoryRules.formatDuration(elapsed)) so far.", table: "Voice")) }
        .task(id: effectiveReduceMotion) {
            guard !effectiveReduceMotion else { pulseDimmed = false; return }
            while !Task.isCancelled { withAnimation(Motion.animation(Motion.breath, reduceMotion: effectiveReduceMotion)) { pulseDimmed.toggle() }; try? await Task.sleep(for: .milliseconds(700)) }
        }
        .onDisappear { session.handleRecordingDisappear(for: mediaID, context: modelContext) }
    }
}

/// Partner plum voice memories in `PhotoInfoPanel` (read-only + translated).
struct MacPartnerVoiceSection: View {
    let mediaIDs: [String]; let showsPartnerHeader: Bool; let partnerName: String; let glossary: TranslationGlossary; var session: MacVoiceSession? = nil
    /// The partner's written memory is still sealed: their voice says the same, so it waits with it.
    var isSealed = false
    @Environment(\.modelContext) private var modelContext; @State private var columnWidth: CGFloat = 0

    var body: some View {
        if VoiceMemoriesFlag.isEnabled {
            let activeSession = session ?? .shared; let _ = activeSession.dataRevision
            let voices = Self.visible(activeSession.cachedVoiceMemories(for: mediaIDs, in: modelContext), isSealed: isSealed)
            if !voices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if showsPartnerHeader { Text(partnerName).font(.caption).foregroundStyle(Paper.partner).lineLimit(1) }
                    ForEach(voices, id: \.id) { MacVoiceStripRow(voice: $0, isOwn: false, authorDisplayName: partnerName, glossary: glossary, session: activeSession, columnWidth: columnWidth) }
                }.frame(maxWidth: .infinity, alignment: .leading).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if $0 > 0 { columnWidth = $0 } }
            }
        }
    }

    /// The partner's voices to show, none while their memory is sealed (as on the iPhone).
    static func visible(_ voices: [VoiceMemory], isSealed: Bool) -> [VoiceMemory] {
        isSealed ? [] : voices.filter { !AuthorNames.isLocal($0.authorAccountID) }
    }
}

/// Attaches the bottom-trailing `.borderless` mic button (`⇧⌘R`), inline
/// `MacVoiceRecorderBar`, and saved own terracotta strips (max 3/photo) to a
/// large `MemoryEditor` when `VoiceMemoriesFlag.isEnabled` (byte-identical off).
struct MacOwnMemoryVoiceModifier: ViewModifier {
    let targetMediaID: String; let mediaIDs: [String]; var session: MacVoiceSession? = nil; var onInteractionChanged: ((Bool) -> Void)? = nil
    @Environment(\.modelContext) private var modelContext; @State private var editingVoiceIDs: Set<String> = []; @State private var columnWidth: CGFloat = 0

    func body(content: Content) -> some View {
        if VoiceMemoriesFlag.isEnabled {
            let activeSession = session ?? .shared; let _ = activeSession.dataRevision
            let voices = activeSession.cachedVoiceMemories(for: mediaIDs, in: modelContext).filter { AuthorNames.isLocal($0.authorAccountID) }
            let recordingHere = activeSession.isRecording(for: targetMediaID)
            let atClipCap = !VoiceMemoryRules.canRecordMore(existingCountForAuthor: voices.count)
            let canRecord = !atClipCap && !activeSession.isRecording && !activeSession.isRequestingMicrophonePermission
            let micHelp = canRecord ? String(localized: "Record a voice memory (⇧⌘R)", table: "Voice")
                : (atClipCap ? String(localized: "Up to 3 voice memories per person on a photo", table: "Voice") : String(localized: "Recording…", table: "Voice"))
            VStack(alignment: .leading, spacing: 6) {
                content.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if $0 > 0 { columnWidth = $0 } }
                .overlay(alignment: .bottomTrailing) {
                    Button { Task { if await activeSession.startRecording(for: targetMediaID, existingOwnCount: voices.count, context: modelContext) { onInteractionChanged?(true) } } } label: {
                        Image(systemName: "mic").font(.callout).foregroundStyle(canRecord ? Paper.muted : Paper.muted.opacity(0.4)).frame(width: 28, height: 28).contentShape(Rectangle())
                    }.buttonStyle(.borderless).disabled(!canRecord).keyboardShortcut("r", modifiers: [.command, .shift]).help(micHelp)
                        .accessibilityLabel(String(localized: "Record a voice memory", table: "Voice")).accessibilityIdentifier("voice.mic.\(targetMediaID)").padding(4)
                }
                if let notice = activeSession.notice(for: mediaIDs) { PaperStatus(notice.kind, notice.text).font(.caption) }
                if recordingHere { MacVoiceRecorderBar(mediaID: targetMediaID, session: activeSession) { onInteractionChanged?(!editingVoiceIDs.isEmpty) }.frame(width: columnWidth > 0 ? columnWidth : nil, alignment: .leading) }
                if !voices.isEmpty {
                    HStack {
                        Text("Voice memory", tableName: "Voice").font(.caption).foregroundStyle(Paper.accent); Spacer(minLength: 0)
                        Text(String(localized: "\(voices.count) / \(VoiceMemoryRules.maxPerPhotoPerAuthor) clips", table: "Voice")).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).accessibilityIdentifier("voice.own.count.\(targetMediaID)")
                    }.frame(width: columnWidth > 0 ? columnWidth : nil, alignment: .leading)
                    ForEach(voices, id: \.id) { voice in
                        MacVoiceStripRow(voice: voice, isOwn: true, authorDisplayName: "", glossary: .empty, session: activeSession, columnWidth: columnWidth) { editing in
                            if editing { editingVoiceIDs.insert(voice.id) } else { editingVoiceIDs.remove(voice.id) }
                            onInteractionChanged?(activeSession.isRecording(for: targetMediaID) || !editingVoiceIDs.isEmpty)
                        }
                    }
                }
            }
            .onChange(of: recordingHere) { _, active in onInteractionChanged?(active || !editingVoiceIDs.isEmpty) }
            .onChange(of: targetMediaID) { oldID, _ in activeSession.clearNotice(for: oldID) }
            .onDisappear { activeSession.handleViewDisappear(for: targetMediaID, context: modelContext) }
        } else { content }
    }
}

/// Tiny waveform badge beside `GridMemoryLine` on 4:3 cards when voice memories exist.
struct MacVoiceGridBadge: View {
    let mediaID: String; var session: MacVoiceSession? = nil
    var body: some View {
        if VoiceMemoriesFlag.isEnabled, (session ?? .shared).hasVoiceMemory(for: mediaID) {
            Image(systemName: "waveform").font(.caption).foregroundStyle(Paper.accent)
                .accessibilityLabel(String(localized: "Has a voice memory", table: "Voice"))
                .accessibilityIdentifier("library.voice.badge.\(mediaID)")
        }
    }
}

#if DEBUG
private struct AlwaysAuthorizedMicrophoneAuthorizer: MacMicrophoneAuthorizer {
    func authorizationStatus() -> MacMicrophonePermissionStatus { .authorized }; func requestAccess() async -> Bool { true }
}
@MainActor private final class MacVoiceUITestRecordingBackend: VoiceRecordingBackend {
    private var url: URL?; private var started = Date.now; private var tick = 0
    func prepareAndStart(outputURL: URL, settings: [String: Any]) throws { url = outputURL; started = .now; tick = 0 }
    func currentTime() -> TimeInterval { max(1.2, Date().timeIntervalSince(started) + 1.2) }
    func sampleNormalizedPeak() -> Float { tick &+= 1; return Float(0.25 + 0.55 * abs(sin(Double(tick) * 0.6))) }
    func finishRecording() -> TimeInterval { let t = currentTime(); if let url { _ = try? MacVoiceUITestSeeder.writeSyntheticM4A(to: url) }; url = nil; return t }
    func cancelRecording() { url = nil }
}
@MainActor private final class MacVoiceUITestPlaybackBackend: VoicePlaybackBackend {
    private var pos: TimeInterval = 0
    func loadAndPlay(fileURL: URL, rate: Float, onDidFinish: @escaping @MainActor () -> Void) throws -> TimeInterval { pos = 0; return 27 }
    func pause() {}; func resume() -> Bool { true }; func seek(to t: TimeInterval) { pos = max(0, t) }
    func setRate(_ r: Float) {}; func currentTime() -> TimeInterval { pos }; func stop() { pos = 0 }
}
private struct MacVoiceUITestTranscriptionBackend: VoiceTranscriptionBackend {
    var isPlatformSupported: Bool { true }
    func modelStatus(for locale: Locale) async -> VoiceTranscriptionModelStatus { .installed }
    func downloadModel(for locale: Locale, onProgress: (@Sendable (Double) -> Void)?) async throws -> Bool { onProgress?(1); return true }
    func transcribeAudioFile(at fileURL: URL, locale: Locale) async throws -> String? { "Synthetic voice memory recorded at dusk." }
}
@MainActor enum MacVoiceUITestSeeder {
    private static var hasSeeded = false
    static func seedIfRequested(context: ModelContext) {
        guard VoiceMemoriesFlag.isEnabled, ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") else { return }
        if !hasSeeded, ProcessInfo.processInfo.arguments.contains("-MomentsUITestVoiceSeed") {
            hasSeeded = true
            let items = (try? context.fetch(FetchDescriptor<MediaItem>())) ?? []
            guard let photo = items.first(where: { $0.id == "D0021" }) ?? items.first else { return }
            let bins = WaveformBins.normalize(samples: (0..<48).map { Float(0.2 + 0.75 * abs(sin(Double($0) * 0.45))) })
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moments-ui-voice-\(UUID().uuidString).m4a")
            if let data = try? writeSyntheticM4A(to: tmp) {
                let sha = VoiceMemoryRules.sha256Hex(of: data), base = Date(timeIntervalSince1970: 1_763_112_000)
                _ = try? VoiceAudioStore.storeSyncedAudio(from: tmp, voiceID: "v14-seed-own", bucket: .own, durationSeconds: 38, expectedSHA256: sha, in: VoiceAudioStore.shared.rootFolder)
                _ = try? VoiceAudioStore.storeSyncedAudio(from: tmp, voiceID: "v14-seed-partner", bucket: .cache, durationSeconds: 27, expectedSHA256: sha, in: VoiceAudioStore.shared.rootFolder)
                try? FileManager.default.removeItem(at: tmp)
                if photo.memories.isEmpty { context.insert(Memory(id: "v14-seed-handwritten", text: "Handwritten evening memory on the river bridge.", author: .me, authorAccountID: MomentsAccount.localID, createdAt: base, updatedAt: base, mediaItem: photo)) }
                context.insert(VoiceMemory(id: "v14-seed-partner", mediaID: photo.id, authorAccountID: "demo-partner", durationSeconds: 27, byteCount: data.count, audioSHA256: sha, waveformBins: bins, transcript: "Am Abend wehte der Wind über den Fluss und die Lichter gingen an.", transcriptLocale: "de-DE", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue, createdAt: base, updatedAt: base))
                context.insert(VoiceMemory(id: "v14-seed-own", mediaID: photo.id, authorAccountID: MomentsAccount.localID, durationSeconds: 38, byteCount: data.count, audioSHA256: sha, waveformBins: bins, transcript: "A warm breeze came across the bridge just as the lanterns lit up.", transcriptLocale: "en-US", transcriptStatusRaw: VoiceTranscriptState.ready.rawValue, createdAt: base.addingTimeInterval(60), updatedAt: base.addingTimeInterval(60)))
                _ = context.saveOrReport()
            }
        }
        MacVoiceSession.shared.refreshVoicePresence(in: context)
    }
    static func writeSyntheticM4A(to url: URL) throws -> Data {
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "MacVoiceUITestSeeder.m4a")
        let sr = VoiceMemoryRules.sampleRateHz, frames = AVAudioFrameCount(Int(sr * 0.6))
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1), let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { throw VoiceRecorderError.backendFailed }
        buf.frameLength = frames
        if let ch = buf.floatChannelData?[0] { for i in 0..<Int(frames) { ch[i] = Float(sin(2 * Double.pi * 440 * Double(i) / sr) * 0.2) } }
        try? FileManager.default.removeItem(at: url)
        do { let f = try AVAudioFile(forWriting: url, settings: VoiceRecorder.encodingSettings, commonFormat: .pcmFormatFloat32, interleaved: false); try f.write(from: buf) }
        return try Data(contentsOf: url)
    }
}
#endif
