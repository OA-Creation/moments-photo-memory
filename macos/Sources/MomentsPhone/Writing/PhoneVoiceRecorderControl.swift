import MomentsCore
import SwiftUI
import UIKit

/// Pure gesture & blind-box visibility rules for iPhone hybrid voice recording (V14-7, Q1 A).
enum PhoneVoiceGestureRule {
    static let holdThresholdSeconds: TimeInterval = 0.20
    static let cancelSlideDistance: CGFloat = 60
    static let lockSlideDistance: CGFloat = 48
    static let tapMaxMovement: CGFloat = 20
    static let cancelConfirmMinimumSeconds: TimeInterval = 5.0

    enum Phase: Equatable, Sendable { case idle, holding(cancelArmed: Bool, lockArmed: Bool), handsFree }
    enum ReleaseOutcome: Equatable, Sendable { case enterHandsFree, cancel, finish }

    static func phaseForDrag(translation: CGSize, current: Phase) -> Phase {
        guard case .holding = current else { return current }
        if translation.height <= -lockSlideDistance { return .handsFree }
        if translation.width <= -cancelSlideDistance { return .holding(cancelArmed: true, lockArmed: false) }
        return .holding(cancelArmed: false, lockArmed: translation.height <= -(lockSlideDistance * 0.6))
    }

    static func releaseOutcome(pressDuration: TimeInterval, translation: CGSize, voiceOverRunning: Bool) -> ReleaseOutcome {
        if voiceOverRunning || translation.height <= -lockSlideDistance { return .enterHandsFree }
        if translation.width <= -cancelSlideDistance { return .cancel }
        if pressDuration < holdThresholdSeconds && hypot(translation.width, translation.height) < tapMaxMovement { return .enterHandsFree }
        return .finish
    }

    static func visibleVoices(_ all: [VoiceStripItem], masksPartner: Bool) -> (partner: [VoiceStripItem], own: [VoiceStripItem]) {
        (masksPartner ? [] : all.filter { !$0.isOwn }, all.filter(\.isOwn))
    }
}

/// Hybrid hold-to-talk (slide left cancels, slide up locks) + short-tap hands-free
/// voice recorder bar for iPhone `WritingPage` (mockups I1–I3, Q1 A / Q4 / Q7).
struct PhoneVoiceRecorderControl<IdleLeading: View>: View {
    let photoID: String
    var onWillStartRecording: (() -> Void)? = nil
    @ViewBuilder let idleLeading: () -> IdleLeading

    @Environment(PhoneActions.self) private var actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: PhoneVoiceGestureRule.Phase = .idle
    @State private var pressStartedAt: Date?
    @State private var didReachHoldThreshold = false
    @State private var gestureStartAttempted = false
    @State private var hapticTick = 0
    @State private var announcedWarning = false
    @State private var showingDiscardConfirm = false

    private var isRecordingThisPhoto: Bool { actions.voiceRecordingPhotoID == photoID && actions.voiceRecorderState != .idle }
    private var elapsedSeconds: Double { if case .recording(let e, _) = actions.voiceRecorderState { return e }; return 0 }
    private var inWarningWindow: Bool { if case .recording(_, let w) = actions.voiceRecorderState { return w }; return false }

    var body: some View {
        let canRecord = actions.canRecordVoice(for: photoID)
        let activePhase: PhoneVoiceGestureRule.Phase = isRecordingThisPhoto ? (phase == .idle ? .handsFree : phase) : .idle
        VStack(alignment: .leading, spacing: 6) {
            if activePhase == .handsFree { handsFreeBar } else { idleAndHoldingRow(phase: activePhase, canRecord: canRecord) }
            if let error = actions.voiceErrorNotice, !error.isEmpty {
                PaperStatus(.problem, error).font(.caption).accessibilityIdentifier("writing.voice.error")
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: hapticTick)
        .onChange(of: actions.voiceRecorderState) { _, next in
            if case .idle = next {
                if phase != .idle { phase = .idle; pressStartedAt = nil; announcedWarning = false }
            } else if case .recording(_, true) = next, !announcedWarning {
                announcedWarning = true
                PaperAnnouncement.post(String(localized: "Near the 3-minute limit", table: "Voice"))
            }
        }
        .confirmationDialog(String(localized: "Discard this recording?", table: "Voice"), isPresented: $showingDiscardConfirm, titleVisibility: .visible) {
            Button(String(localized: "Discard recording", table: "Voice"), role: .destructive) { cancelNow() }.accessibilityIdentifier("writing.voice.discardConfirm")
            Button(String(localized: "Keep recording", table: "Voice"), role: .cancel) {}
        } message: {
            Text(String(localized: "You have recorded \(VoiceMemoryRules.formatDuration(elapsedSeconds)) so far.", table: "Voice"))
        }
    }

    private func idleAndHoldingRow(phase: PhoneVoiceGestureRule.Phase, canRecord: Bool) -> some View {
        let (isHolding, cancelArmed, lockArmed): (Bool, Bool, Bool) = {
            if case .holding(let c, let l) = phase { return (true, c, l) }
            return (false, false, false)
        }()
        return HStack(spacing: 8) {
            if isHolding { holdingContent(cancelArmed: cancelArmed) } else { idleLeading() }
            micCircle(isHolding: isHolding, canRecord: canRecord).overlay(alignment: .top) {
                if isHolding { lockHintPill(armed: lockArmed).offset(y: -68).transition(.opacity) }
            }
        }
        .background {
            if isHolding {
                RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous).fill(Paper.well)
                    .overlay(RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous).strokeBorder(Paper.accent.opacity(0.24)))
            }
        }
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: isHolding)
    }

    private func holdingContent(cancelArmed: Bool) -> some View {
        HStack(spacing: 8) {
            recordingDot
            Text(verbatim: VoiceMemoryRules.formatDuration(elapsedSeconds)).font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(inWarningWindow ? Paper.accent : Paper.ink).fixedSize().accessibilityIdentifier("writing.voice.time")
            VoiceWaveformView(amplitudes: actions.voiceLivePeaks.map(Double.init), progress: 0, tint: Paper.accent, isLive: true, barHeight: 22)
            Text(cancelArmed ? String(localized: "Release to cancel", table: "Voice") : String(localized: "Slide to cancel", table: "Voice"))
                .font(.caption.weight(.semibold)).foregroundStyle(cancelArmed ? Paper.accent : Paper.muted)
                .padding(.horizontal, 7).padding(.vertical, 3).background(cancelArmed ? Paper.accent.opacity(0.12) : .clear, in: Capsule())
                .lineLimit(1).fixedSize().accessibilityIdentifier("writing.voice.slideCancel")
        }.padding(.leading, 10).accessibilityElement(children: .contain).accessibilityIdentifier("writing.voice.holding")
    }

    private func micCircle(isHolding: Bool, canRecord: Bool) -> some View {
        let count = actions.ownVoiceCount(for: photoID), disabled = !canRecord && !isHolding
        let label = disabled ? String(localized: "Up to 3 voice memories per person on a photo", table: "Voice") : String(localized: "Record a voice memory", table: "Voice")
        let hint = isHolding ? String(localized: "Release to save, slide left to cancel, slide up to lock", table: "Voice")
            : String(localized: "Tap for hands-free recording, or press and hold to talk", table: "Voice")
        return ZStack {
            Circle().fill(isHolding ? Paper.accent : Paper.accent.opacity(disabled ? 0.06 : 0.12)).frame(width: 38, height: 38)
                .overlay(Circle().strokeBorder(Paper.accent.opacity(isHolding ? 0.25 : 0), lineWidth: 5))
            Image(systemName: isHolding ? "mic.fill" : "mic").font(.subheadline.weight(.semibold))
                .foregroundStyle(isHolding ? .white : (disabled ? Paper.muted.opacity(0.55) : Paper.accent))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control).contentShape(Circle())
        .highPriorityGesture(
            LongPressGesture(minimumDuration: PhoneVoiceGestureRule.holdThresholdSeconds)
                .onEnded { _ in
                    didReachHoldThreshold = true
                    beginHoldIfNeeded(canRecord: canRecord)
                }
                .simultaneously(
                    with: DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { handleDragChanged($0, canRecord: canRecord) }
                        .onEnded { handleDragEnded($0) }
                ),
            including: disabled ? .none : .all
        )
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        .accessibilityLabel(label).accessibilityHint(disabled ? "" : hint)
        .accessibilityValue(disabled ? String(localized: "\(count) / \(VoiceMemoryRules.maxPerPhotoPerAuthor) clips", table: "Voice") : "")
        .accessibilityAction { if canRecord { enterHandsFree() } }
        .accessibilityIdentifier("writing.voice.mic")
    }

    private func lockHintPill(armed: Bool) -> some View {
        VStack(spacing: 2) {
            Image(systemName: "lock.fill").font(.caption2.weight(.semibold)).foregroundStyle(armed ? Paper.accent : Paper.ink)
            Image(systemName: "arrow.up").font(.caption2.weight(.bold)).foregroundStyle(Paper.accent)
            Text("Lock", tableName: "Voice").font(.caption2.weight(.semibold)).foregroundStyle(armed ? Paper.accent : Paper.ink)
        }
        .padding(.horizontal, 10).padding(.vertical, 8).background(Paper.raised, in: Capsule())
        .shadow(color: Paper.shadow.opacity(0.14), radius: 8, y: 3).accessibilityHidden(true).accessibilityIdentifier("writing.voice.lockHint")
    }

    private var handsFreeBar: some View {
        let remaining = Int(VoiceMemoryRules.remainingSeconds(elapsed: elapsedSeconds).rounded(.up))
        let statusTag = Group {
            if inWarningWindow {
                Text(String(localized: "\(remaining) s left", table: "Voice")).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(Paper.accent).lineLimit(1)
            } else {
                Text("Locked · Hands-free", tableName: "Voice").font(.caption2.weight(.semibold)).foregroundStyle(Paper.muted)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Paper.raised, in: Capsule()).lineLimit(1)
            }
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                recordingDot
                VoiceWaveformView(amplitudes: actions.voiceLivePeaks.map(Double.init), progress: 0, tint: Paper.accent, isLive: true, barHeight: 28)
                Text(verbatim: VoiceMemoryRules.formatDuration(elapsedSeconds)).font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(inWarningWindow ? Paper.accent : Paper.ink).fixedSize().accessibilityIdentifier("writing.voice.time")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { cancelButton; Spacer(minLength: 4); statusTag; Spacer(minLength: 4); doneButton }
                VStack(alignment: .leading, spacing: 8) { statusTag; HStack(spacing: 10) { cancelButton; Spacer(minLength: 4); doneButton } }
            }
        }
        .padding(12).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous).strokeBorder(Paper.accent.opacity(0.24)))
        .accessibilityElement(children: .contain).accessibilityIdentifier("writing.voice.handsFree")
    }

    private var cancelButton: some View {
        Button { if elapsedSeconds >= PhoneVoiceGestureRule.cancelConfirmMinimumSeconds { showingDiscardConfirm = true } else { cancelNow() } } label: {
            Label(String(localized: "Cancel", table: "Voice"), systemImage: "xmark").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.muted)
                .padding(.horizontal, 14).frame(minHeight: 36).background(Paper.raised, in: Capsule())
                .frame(minHeight: PhoneMetrics.control).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityLabel(String(localized: "Cancel recording", table: "Voice")).accessibilityIdentifier("writing.voice.cancel")
    }

    private var doneButton: some View {
        Button { finishNow() } label: {
            Label(String(localized: "Done", table: "Voice"), systemImage: "checkmark").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 16).frame(minHeight: 36).background(Paper.accent, in: Capsule())
                .frame(minHeight: PhoneMetrics.control).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityLabel(String(localized: "Stop and save voice memory", table: "Voice")).accessibilityIdentifier("writing.voice.done")
    }

    private var recordingDot: some View {
        Circle().fill(Paper.accent).frame(width: 9, height: 9).overlay(Circle().stroke(Paper.accent.opacity(0.22), lineWidth: 3)).accessibilityHidden(true)
    }

    private func beginHoldIfNeeded(canRecord: Bool) {
        guard pressStartedAt == nil, !gestureStartAttempted, canRecord else { return }
        gestureStartAttempted = true
        onWillStartRecording?()
        if actions.currentVoiceMicPermission == .undetermined {
            Task { @MainActor in
                if await actions.requestVoiceRecording(for: photoID) {
                    phase = .handsFree; announcedWarning = false; hapticTick &+= 1
                    PaperAnnouncement.post(String(localized: "Recording, \(VoiceMemoryRules.formatDuration(0))", table: "Voice"))
                }
            }
            return
        }
        guard actions.startVoiceRecording(for: photoID) else { return }
        pressStartedAt = Date(); announcedWarning = false; hapticTick &+= 1
        phase = UIAccessibility.isVoiceOverRunning ? .handsFree : .holding(cancelArmed: false, lockArmed: false)
        PaperAnnouncement.post(String(localized: "Recording, \(VoiceMemoryRules.formatDuration(0))", table: "Voice"))
    }

    private func handleDragChanged(_ value: DragGesture.Value, canRecord: Bool) {
        if pressStartedAt == nil { beginHoldIfNeeded(canRecord: canRecord); return }
        let next = PhoneVoiceGestureRule.phaseForDrag(translation: value.translation, current: phase)
        if next == .handsFree && phase != .handsFree { hapticTick &+= 1 }
        phase = next
    }

    private func handleDragEnded(_ value: DragGesture.Value) {
        gestureStartAttempted = false
        guard let started = pressStartedAt else { didReachHoldThreshold = false; return }
        let heldLongEnough = didReachHoldThreshold
        pressStartedAt = nil; didReachHoldThreshold = false
        guard case .holding = phase else { return }
        let duration = heldLongEnough ? max(PhoneVoiceGestureRule.holdThresholdSeconds, Date().timeIntervalSince(started)) : Date().timeIntervalSince(started)
        switch PhoneVoiceGestureRule.releaseOutcome(pressDuration: duration, translation: value.translation, voiceOverRunning: UIAccessibility.isVoiceOverRunning) {
        case .enterHandsFree: phase = .handsFree; hapticTick &+= 1
        case .cancel: cancelNow()
        case .finish: finishNow()
        }
    }

    private func enterHandsFree() {
        guard actions.canRecordVoice(for: photoID) else { return }
        onWillStartRecording?()
        if actions.currentVoiceMicPermission == .undetermined {
            Task { @MainActor in
                if await actions.requestVoiceRecording(for: photoID) {
                    phase = .handsFree; pressStartedAt = nil; didReachHoldThreshold = false; announcedWarning = false; hapticTick &+= 1
                    PaperAnnouncement.post(String(localized: "Recording, \(VoiceMemoryRules.formatDuration(0))", table: "Voice"))
                }
            }
            return
        }
        guard actions.startVoiceRecording(for: photoID) else { return }
        phase = .handsFree; pressStartedAt = nil; didReachHoldThreshold = false; announcedWarning = false; hapticTick &+= 1
        PaperAnnouncement.post(String(localized: "Recording, \(VoiceMemoryRules.formatDuration(0))", table: "Voice"))
    }
    private func cancelNow() { phase = .idle; pressStartedAt = nil; didReachHoldThreshold = false; gestureStartAttempted = false; announcedWarning = false; actions.cancelVoiceRecording() }
    private func finishNow() { phase = .idle; pressStartedAt = nil; didReachHoldThreshold = false; gestureStartAttempted = false; announcedWarning = false; if actions.finishVoiceRecording() { hapticTick &+= 1 } }
}

/// Renders a stack of shared `VoiceMemoryStrip` cards wired to `PhoneActions`.
struct PhoneVoiceStripsList: View {
    let items: [VoiceStripItem]
    var compact: Bool = false
    var glossary: TranslationGlossary = .empty
    var onEditingChanged: ((Bool) -> Void)? = nil
    @Environment(PhoneActions.self) private var actions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                let dl = actions.voiceModelDownloadByID[item.id]
                VoiceMemoryStrip(
                    item: item, playbackState: actions.voicePlaybackState, activePlaybackTime: actions.voiceActivePlaybackTime,
                    audioAvailability: actions.voiceAvailabilityByID[item.id] ?? .localReady, modelDownloadLocale: dl?.locale, modelDownloadProgress: dl?.progress,
                    transcriptionFailed: actions.voiceTranscriptionFailedIDs.contains(item.id), compact: compact, glossary: glossary,
                    onTogglePlay: { actions.toggleVoicePlayback(for: item) }, onSeek: { actions.seekVoicePlayback(for: item, progress: $0) },
                    onCycleSpeed: { actions.cycleVoicePlaybackSpeed() },
                    onSaveTranscript: item.isOwn ? { actions.saveVoiceTranscript($0, for: item.id) } : nil,
                    onRetranscribe: item.isOwn ? { actions.retranscribeVoice(voiceID: item.id) } : nil,
                    onDownloadModel: item.isOwn ? { actions.downloadVoiceTranscriptionModel(voiceID: item.id, localeIdentifier: $0) } : nil,
                    onDelete: item.isOwn ? { _ = actions.deleteVoiceMemory(id: item.id) } : nil, onEditingChanged: onEditingChanged
                )
            }
        }
    }
}

/// Quiet warm-paper confirmation toast after interruption/background/3-min auto-save (mockup I3).
struct PhoneVoiceInterruptionToast: View {
    let message: String; let onDismiss: () -> Void
    var body: some View {
        Button(action: onDismiss) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.positive).accessibilityHidden(true)
                Text(verbatim: message).font(.caption).foregroundStyle(Paper.ink).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .glassEffect(.regular.tint(Paper.raised.opacity(0.92)), in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.12), radius: 10, y: 4)
        }.buttonStyle(.plain).accessibilityLabel(message).accessibilityIdentifier("writing.voice.interruptionToast")
    }
}
