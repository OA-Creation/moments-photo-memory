import MomentsCore
import SwiftUI

/// Snapshot of a `VoiceMemory` for shared Mac & iPhone playback/transcript UI.
struct VoiceStripItem: Identifiable, Equatable, Sendable {
    let id, mediaID, authorDisplayName: String
    let isOwn: Bool
    let durationSeconds: Double
    let waveformBins: Data
    let transcript, transcriptLocale: String?
    let transcriptStatus: VoiceTranscriptState

    init(voice: VoiceMemory, isOwn: Bool, authorDisplayName: String) {
        self.id = voice.id; self.mediaID = voice.mediaID; self.isOwn = isOwn
        self.authorDisplayName = authorDisplayName; self.durationSeconds = voice.durationSeconds
        self.waveformBins = voice.waveformBins; self.transcript = voice.transcript
        self.transcriptLocale = voice.transcriptLocale; self.transcriptStatus = voice.transcriptStatus
    }

    init(id: String, mediaID: String, isOwn: Bool, authorDisplayName: String, durationSeconds: Double,
         waveformBins: Data, transcript: String?, transcriptLocale: String?, transcriptStatus: VoiceTranscriptState) {
        self.id = id; self.mediaID = mediaID; self.isOwn = isOwn; self.authorDisplayName = authorDisplayName
        self.durationSeconds = durationSeconds; self.waveformBins = waveformBins
        self.transcript = transcript; self.transcriptLocale = transcriptLocale; self.transcriptStatus = transcriptStatus
    }
}

enum VoiceStripAudioAvailability: Equatable, Sendable { case localReady, fetching, offlineUnavailable }

enum VoiceStripTranscriptDisplay: Equatable, Sendable {
    case text(String), transcribing, failed, osUnsupported, ambient
    case needsModelDownload(localeIdentifier: String, progress: Double?)
}

enum VoiceStripLayoutMode: Equatable, Sendable {
    case inline, wrappedAccessibility
    static func resolve(for size: DynamicTypeSize) -> VoiceStripLayoutMode { size.isAccessibilitySize ? .wrappedAccessibility : .inline }
    var wrapsPlaybackMetadata: Bool { self == .wrappedAccessibility }
    var stacksErrorActionsVertically: Bool { self == .wrappedAccessibility }
}

enum VoiceTranscriptSaveDecision: Equatable, Sendable { case unchanged, save(String?) }

struct VoiceTranscriptEditSession: Equatable, Sendable {
    private(set) var lastSavedNormalized: String?
    init(initialTranscript: String?) { self.lastSavedNormalized = Self.normalize(initialTranscript) }
    static func normalize(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
    mutating func decideSave(for draft: String) -> VoiceTranscriptSaveDecision {
        let candidate = Self.normalize(draft)
        guard candidate != lastSavedNormalized else { return .unchanged }
        lastSavedNormalized = candidate
        return .save(candidate)
    }
}

struct VoiceStripDisplayModel: Equatable, Sendable {
    let isOwn, isPlaying, isPaused, isPlayDimmed, isCompact: Bool
    let progress: Double
    let durationLabel: String
    let speedLabel: String?
    let transcriptDisplay: VoiceStripTranscriptDisplay
    var isActive: Bool { isPlaying || isPaused }
    var showsMoreMenu: Bool { isOwn && !isCompact }

    static func speedDisplayText(_ rate: VoicePlaybackRate) -> String {
        rate == .normal ? "1×" : (rate == .fast ? "1.5×" : "2×")
    }

    static func make(
        item: VoiceStripItem, playbackState: VoicePlaybackState, activePlaybackTime: TimeInterval? = nil,
        audioAvailability: VoiceStripAudioAvailability, modelDownloadLocale: String? = nil,
        modelDownloadProgress: Double? = nil, transcriptionFailed: Bool = false, isOSUnsupported: Bool = false,
        compact: Bool = false
    ) -> VoiceStripDisplayModel {
        var isPlaying = false, isPaused = false, current: TimeInterval = 0
        var dur = max(0, item.durationSeconds), rate: VoicePlaybackRate?
        switch playbackState {
        case .playing(let id, let time, let d, let r) where id == item.id:
            let resolved = activePlaybackTime ?? time
            isPlaying = true; dur = max(dur, d); current = min(dur, max(0, resolved.isFinite ? resolved : 0)); rate = r
        case .paused(let id, let time, let d, let r) where id == item.id:
            isPaused = true; dur = max(dur, d); current = min(dur, max(0, time.isFinite ? time : 0)); rate = r
        default: break
        }
        let active = isPlaying || isPaused, total = VoiceMemoryRules.formatDuration(dur)
        let label = active ? "\(VoiceMemoryRules.formatDuration(current)) / \(total)" : total
        let cleaned = item.transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tx: VoiceStripTranscriptDisplay
        if let cleaned, !cleaned.isEmpty { tx = .text(cleaned) }
        else if !item.isOwn { tx = .ambient }
        else if let loc = modelDownloadLocale { tx = .needsModelDownload(localeIdentifier: loc, progress: modelDownloadProgress) }
        else if transcriptionFailed { tx = .failed }
        else if isOSUnsupported { tx = .osUnsupported }
        else if item.transcriptStatus == .pending { tx = .transcribing }
        else { tx = .ambient }
        return VoiceStripDisplayModel(
            isOwn: item.isOwn, isPlaying: isPlaying, isPaused: isPaused,
            isPlayDimmed: audioAvailability == .offlineUnavailable, isCompact: compact,
            progress: active && dur > 0 ? min(1, max(0, current / dur)) : 0,
            durationLabel: label, speedLabel: rate.map(Self.speedDisplayText), transcriptDisplay: tx
        )
    }
}

/// Shared warm-paper voice strip (own terracotta, partner plum) with 48-bar
/// waveform scrubbing, speed toggle, inline own transcript editing, partner
/// `TranslatedTextBlock`, and native `.confirmationDialog` deletion.
struct VoiceMemoryStrip: View {
    let item: VoiceStripItem
    let playbackState: VoicePlaybackState
    var activePlaybackTime: TimeInterval? = nil
    var audioAvailability: VoiceStripAudioAvailability = .localReady
    var modelDownloadLocale: String? = nil
    var modelDownloadProgress: Double? = nil
    var transcriptionFailed: Bool = false
    var isOSUnsupported: Bool = false
    var compact: Bool = false
    var glossary: TranslationGlossary = .empty
    let onTogglePlay: () -> Void
    let onSeek: (Double) -> Void
    let onCycleSpeed: () -> Void
    var onSaveTranscript: ((String?) -> Void)? = nil
    var onRetranscribe: (() -> Void)? = nil
    var onDownloadModel: ((String) -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onEditingChanged: ((Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isEditingTranscript = false
    @State private var draftTranscript = ""
    @State private var editSession = VoiceTranscriptEditSession(initialTranscript: nil)
    @State private var autosaveTask: Task<Void, Never>?
    @State private var showingDeleteConfirm = false
    @FocusState private var isEditorFocused: Bool

    private var tint: Color { item.isOwn ? Paper.accent : Paper.partner }
    private var playSize: CGFloat {
        #if os(iOS)
        return compact ? 32 : 38
        #else
        return compact ? 28 : 32
        #endif
    }

    var body: some View {
        let model = VoiceStripDisplayModel.make(
            item: item, playbackState: playbackState, activePlaybackTime: activePlaybackTime,
            audioAvailability: audioAvailability, modelDownloadLocale: modelDownloadLocale,
            modelDownloadProgress: modelDownloadProgress, transcriptionFailed: transcriptionFailed,
            isOSUnsupported: isOSUnsupported, compact: compact
        )
        let layoutMode = VoiceStripLayoutMode.resolve(for: dynamicTypeSize)
        VStack(alignment: .leading, spacing: 8) {
            if layoutMode.wrapsPlaybackMetadata {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { playButton(model); waveformView(model); if model.showsMoreMenu { moreMenu } }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            durationLabel(model).fixedSize()
                            if let speed = model.speedLabel { Spacer(minLength: 4); speedButton(speed).fixedSize() }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            durationLabel(model).fixedSize(horizontal: false, vertical: true)
                            if let speed = model.speedLabel { speedButton(speed) }
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    playButton(model); waveformView(model); durationLabel(model).fixedSize()
                    if let speed = model.speedLabel { speedButton(speed) }
                    if model.showsMoreMenu { moreMenu }
                }
            }
            if !compact { statusAndTranscript(model, layoutMode: layoutMode) }
        }
        .padding(10)
        .background(item.isOwn ? Paper.well : Paper.partner.opacity(0.11), in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: isEditingTranscript)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice.strip.\(item.id)")
        .confirmationDialog(String(localized: "Delete this voice memory?", table: "Voice"), isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button(String(localized: "Delete voice memory", table: "Voice"), role: .destructive) { onDelete?() }
                .accessibilityIdentifier("voice.strip.\(item.id).deleteConfirm")
            Button(String(localized: "Cancel", table: "Voice"), role: .cancel) {}
        } message: {
            Text("It will also be removed from shared chapters. Your photo and handwritten memory will stay intact.", tableName: "Voice")
        }
        .onChange(of: isEditorFocused) { _, focused in if !focused, isEditingTranscript { commitEdit() } }
        .onDisappear { if isEditingTranscript { commitEdit() }; autosaveTask?.cancel() }
    }

    private func waveformView(_ model: VoiceStripDisplayModel) -> some View {
        VoiceWaveformView(
            amplitudes: WaveformBins.unitAmplitudes(from: item.waveformBins),
            progress: model.progress, tint: tint, barHeight: compact ? 20 : 26,
            durationSeconds: item.durationSeconds, onSeek: onSeek
        ).accessibilityIdentifier("voice.strip.\(item.id).wave")
    }
    private func durationLabel(_ model: VoiceStripDisplayModel) -> some View {
        Text(verbatim: model.durationLabel).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
            .accessibilityIdentifier("voice.strip.\(item.id).time")
    }
    private func speedButton(_ speed: String) -> some View {
        Button(action: onCycleSpeed) {
            Text(verbatim: speed).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
                .padding(.horizontal, 6).padding(.vertical, 2).background(tint.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Playback speed \(speed)", table: "Voice"))
        .accessibilityIdentifier("voice.strip.\(item.id).speed")
    }

    private func playButton(_ model: VoiceStripDisplayModel) -> some View {
        let total = VoiceMemoryRules.formatDuration(item.durationSeconds)
        let label = model.isPlaying ? String(localized: "Pause playback", table: "Voice")
            : (item.isOwn ? String(localized: "Play my voice memory, \(total)", table: "Voice")
               : String(localized: "Play \(item.authorDisplayName)’s voice memory, \(total)", table: "Voice"))
        return Button(action: onTogglePlay) {
            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                .font(.caption.weight(.bold)).foregroundStyle(.white)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: playSize, height: playSize).background(tint, in: Circle())
                .opacity(model.isPlayDimmed ? 0.48 : 1)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #endif
                .contentShape(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityIdentifier("voice.strip.\(item.id).play")
    }

    private var moreMenu: some View {
        Menu {
            Button { beginEdit() } label: { Label(String(localized: "Edit text", table: "Voice"), systemImage: "square.and.pencil") }
                .accessibilityIdentifier("voice.strip.\(item.id).menu.edit")
            Button { onRetranscribe?() } label: { Label(String(localized: "Transcribe again…", table: "Voice"), systemImage: "arrow.clockwise") }
                .accessibilityIdentifier("voice.strip.\(item.id).menu.retranscribe")
            Divider()
            Button(role: .destructive) { showingDeleteConfirm = true } label: { Label(String(localized: "Delete voice memory", table: "Voice"), systemImage: "trash") }
                .accessibilityIdentifier("voice.strip.\(item.id).menu.delete")
        } label: {
            Image(systemName: "ellipsis").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        #endif
        .fixedSize()
        .accessibilityLabel(String(localized: "More voice memory options", table: "Voice"))
        .accessibilityIdentifier("voice.strip.\(item.id).more")
    }

    @ViewBuilder
    private func statusAndTranscript(_ model: VoiceStripDisplayModel, layoutMode: VoiceStripLayoutMode) -> some View {
        if audioAvailability == .fetching {
            WaitingLine(text: String(localized: "Loading voice memory…", table: "Voice")).font(.caption)
        } else if audioAvailability == .offlineUnavailable {
            PaperStatus(.waiting, String(localized: "Connect to the internet to play.", table: "Voice")).font(.caption)
        }
        if item.isOwn, isEditingTranscript {
            TextField("", text: $draftTranscript, prompt: Text("Add a transcript…", tableName: "Voice"), axis: .vertical)
                .textFieldStyle(.plain).font(PaperType.memory).foregroundStyle(Paper.ink).lineLimit(2...10)
                .focused($isEditorFocused).padding(8)
                .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous).strokeBorder(Paper.accent.opacity(0.55)))
                .onSubmit { commitEdit() }
                #if os(macOS)
                .onExitCommand { commitEdit() }
                #endif
                .onChange(of: draftTranscript) { _, text in scheduleAutosave(text) }
                .accessibilityIdentifier("voice.strip.\(item.id).editor")
        } else {
            switch model.transcriptDisplay {
            case .text(let text) where item.isOwn:
                Button { beginEdit() } label: {
                    InkRevealText(text: text, once: "voice.\(item.id)").font(PaperType.memory).foregroundStyle(Paper.ink)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(String(localized: "Click to edit transcript", table: "Voice"))
                .accessibilityLabel(String(localized: "Voice transcript: \(text)", table: "Voice"))
                .accessibilityIdentifier("voice.strip.\(item.id).transcript")
            case .text(let text):
                Self.partnerTranscript(id: item.id, text: text, glossary: glossary)
            case .transcribing:
                WaitingLine(text: String(localized: "Transcribing on this device…", table: "Voice")).font(.caption)
            case .needsModelDownload(let loc, let progress):
                if let progress {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Downloading transcription model…", tableName: "Voice").font(.caption).foregroundStyle(Paper.muted)
                        ProgressView(value: progress).tint(Paper.accent)
                    }
                } else {
                    Button { onDownloadModel?(loc) } label: {
                        Label(String(localized: "Download offline transcription model", table: "Voice"), systemImage: "arrow.down.circle")
                            .font(.caption).foregroundStyle(Paper.accent)
                    }.buttonStyle(.plain).accessibilityIdentifier("voice.strip.\(item.id).downloadModel")
                }
            case .failed:
                VStack(alignment: .leading, spacing: 4) {
                    PaperStatus(.problem, String(localized: "Couldn’t transcribe on this device. Your recording is safe.", table: "Voice")).font(.caption)
                    if layoutMode.stacksErrorActionsVertically {
                        VStack(alignment: .leading, spacing: 6) { failedActionButtons }
                    } else {
                        HStack(spacing: 10) { failedActionButtons }
                    }
                }
            case .osUnsupported:
                VStack(alignment: .leading, spacing: 4) {
                    PaperStatus(.info, String(localized: "Automatic offline transcription needs macOS 26 or later.", table: "Voice")).font(.caption)
                    Button(String(localized: "Add a note", table: "Voice")) { beginEdit() }.buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Paper.accent)
                }
            case .ambient: EmptyView()
            }
        }
    }

    @ViewBuilder
    private var failedActionButtons: some View {
        Button(String(localized: "Try again", table: "Voice")) { onRetranscribe?() }.buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Paper.accent)
        Button(String(localized: "Write manually", table: "Voice")) { beginEdit() }.buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Paper.accent)
    }

    static func partnerTranscript(id: String, text: String, glossary: TranslationGlossary) -> TranslatedTextBlock {
        TranslatedTextBlock(
            itemID: "voice.\(id)", text: text, author: .partner, glossary: glossary,
            requiresExplicitCloudApproval: true,
            presentation: .expanded, font: PaperType.memory, foregroundStyle: Paper.ink,
            footnoteAccentStyle: Paper.partner, inkRevealKey: "voice.\(id)",
            textSelectionEnabled: true, accessibilityIDPrefix: "voice.strip.\(id).transcript"
        )
    }

    private func beginEdit() {
        guard item.isOwn else { return }
        editSession = VoiceTranscriptEditSession(initialTranscript: item.transcript)
        draftTranscript = item.transcript ?? ""; isEditingTranscript = true; isEditorFocused = true; onEditingChanged?(true)
    }
    private func scheduleAutosave(_ text: String) {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, isEditingTranscript else { return }
            if case .save(let value) = editSession.decideSave(for: text) { onSaveTranscript?(value) }
        }
    }
    private func commitEdit() {
        autosaveTask?.cancel(); autosaveTask = nil
        let finalText = draftTranscript; isEditingTranscript = false; isEditorFocused = false
        if case .save(let value) = editSession.decideSave(for: finalText) { onSaveTranscript?(value) }
        onEditingChanged?(false)
    }
}
