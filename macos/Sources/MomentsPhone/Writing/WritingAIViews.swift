import MomentsCore
import SwiftUI

/// Optional per-photo data that `PhoneActions` does not expose yet (exact
/// pre-override place name, `PlaceNote` place description, and `MemoryRevision`
/// earlier versions). `PhoneRootView` can inject a live provider once App
/// wiring adds those accessors to `PhoneActions`, while tests can inject
/// synthetic data directly.
struct WritingSupplementaryData: Equatable, Sendable {
    var correctedFrom: String?
    var placeDescription: WritingPlaceDescription?
    var versionsByMemoryID: [String: WritingMemoryVersionHistory]

    static let empty = WritingSupplementaryData(
        correctedFrom: nil,
        placeDescription: nil,
        versionsByMemoryID: [:]
    )
}

extension EnvironmentValues {
    /// Looks up supplementary read-only data for a photo on `WritingPage`.
    @Entry var writingSupplementary: (String) -> WritingSupplementaryData = { _ in .empty }
}

/// Top metadata line on `WritingPage` (mock-ups B1–B3, motion E4):
/// place name (with ink reveal or crossfade when AI settles, immediate swap on
/// Undo), capture date/time, the "AI · was …" + "Undo" badge, and the quote
/// icon button that expands or collapses "About this place".
struct WritingPlaceMetadataRow: View {
    let placeState: WritingPlaceBannerState
    let dateText: String
    var dayWeather: DayWeatherSnapshot? = nil
    let isShowingDescription: Bool
    let skipPlaceAnimation: Bool
    let badgeNamespace: Namespace.ID
    let onToggleDescription: () -> Void
    let onUndoPlaceFix: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .footnote) private var metadataLineMinHeight: CGFloat = 22

    var body: some View {
        let place: String = placeState.displayedPlace ?? ""
        if !place.isEmpty || !dateText.isEmpty || dayWeather != nil || placeState.isAICorrected || placeState.description != nil {
            VStack(alignment: .leading, spacing: 6) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .center, spacing: 8) {
                            if !place.isEmpty {
                                placeNameView(place, lineLimit: nil)
                            }
                            if placeState.description != nil {
                                aboutToggleButton
                            }
                        }
                        if !dateText.isEmpty {
                            dateView(lineLimit: nil)
                        }
                        if let dayWeather {
                            WeatherBadge(snapshot: dayWeather, font: .footnote, accessibilityID: "writing.weather")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: dayWeather)
                } else {
                    HStack(alignment: .center, spacing: 8) {
                        if !place.isEmpty {
                            placeNameView(place, lineLimit: 1)
                                .layoutPriority(1)
                        }
                        if !dateText.isEmpty {
                            dateView(lineLimit: 1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let dayWeather {
                            WeatherBadge(snapshot: dayWeather, font: .footnote, accessibilityID: "writing.weather")
                                .lineLimit(1)
                                .transition(.opacity)
                        }
                        if placeState.description != nil {
                            aboutToggleButton
                        }
                    }
                    .frame(minHeight: metadataLineMinHeight, alignment: .leading)
                    .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: dayWeather)
                }

                if let noteID = placeState.fixNoteID {
                    WritingAIPlaceFixBadge(
                        correctedFrom: placeState.correctedFrom,
                        badgeNamespace: badgeNamespace,
                        onUndo: { onUndoPlaceFix(noteID) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func placeNameView(_ place: String, lineLimit: Int?) -> some View {
        let transitionKind: WritingAIMotion.PlaceNameTransition = WritingAIMotion.placeNameTransition(
            isUndo: skipPlaceAnimation,
            reduceMotion: reduceMotion
        )
        Group {
            if transitionKind == .inkReveal, let revealKey = placeState.revealKey {
                InkRevealText(text: place, once: revealKey)
                    .id(revealKey)
            } else {
                Text(place)
                    .id(place)
                    .transition(transitionKind == .immediate ? .identity : .opacity)
            }
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Paper.ink)
        .lineLimit(lineLimit)
        .fixedSize(horizontal: false, vertical: lineLimit == nil)
        .accessibilityIdentifier("writing.place")
    }

    private func dateView(lineLimit: Int?) -> some View {
        Text(dateText)
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(Paper.muted)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: lineLimit == nil)
            .accessibilityIdentifier("writing.date")
    }

    private var aboutToggleButton: some View {
        CompactInlineHitArea(visualMinHeight: 24, alignment: .center) {
            Image(systemName: "text.quote")
                .font(.footnote.weight(.semibold))
                .frame(width: 24, height: 24)
        } control: {
            Button(action: onToggleDescription) {
                Image(systemName: "text.quote")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isShowingDescription ? Paper.ink : Paper.accent)
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("About this place")
            .accessibilityAddTraits(isShowingDescription ? .isSelected : [])
            .accessibilityIdentifier("writing.place.aboutToggle")
        }
    }
}

/// Quiet pill shown under the memories while a model reads newly written words
/// (mock-up B2, motion E4): a gently breathing sparkle without any spinner.
struct WritingAIOrganizingBadge: View {
    let badgeNamespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let transitionKind: WritingAIMotion.BadgeTransition = WritingAIMotion.badgeTransition(reduceMotion: reduceMotion)
        let content = HStack(spacing: 6) {
            sparkleIcon
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)
            Text("AI is organizing…")
                .foregroundStyle(Paper.muted)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Paper.well.opacity(colorScheme == .dark ? 0.85 : 0.90),
            in: Capsule()
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("writing.ai.organizing")

        if transitionKind == .morphAndFade {
            content
                .matchedGeometryEffect(id: "writing.ai.badge", in: badgeNamespace)
                .transition(.opacity)
        } else {
            content
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var sparkleIcon: some View {
        if reduceMotion {
            Image(systemName: "sparkles")
        } else {
            Image(systemName: "sparkles")
                .phaseAnimator([false, true]) { (star: PlaceholderContentView<Image>, breathing: Bool) in
                    star
                        .scaleEffect(breathing ? 1.14 : 1)
                        .opacity(breathing ? 1 : 0.72)
                } animation: { _ in
                    Motion.breath
                }
        }
    }
}

/// Settled AI badge shown beside/below the corrected place name (mock-up B3,
/// motion E4): sparkles + "AI · was <old>" + underlined "Undo".
struct WritingAIPlaceFixBadge: View {
    let correctedFrom: String?
    let badgeNamespace: Namespace.ID
    let onUndo: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let transitionKind: WritingAIMotion.BadgeTransition = WritingAIMotion.badgeTransition(reduceMotion: reduceMotion)
        let fill: Color = Paper.well.opacity(colorScheme == .dark ? 0.85 : 0.90)
        let content = ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                badgeLabel(lineLimit: 1)
                undoButton
            }
            .padding(.horizontal, 10)
            .background(fill, in: Capsule())

            VStack(alignment: .leading, spacing: 4) {
                badgeLabel(lineLimit: nil)
                undoButton
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
        }
        .font(.caption.weight(.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.ai.placeFix")

        if transitionKind == .morphAndFade {
            content
                .matchedGeometryEffect(id: "writing.ai.badge", in: badgeNamespace)
                .transition(.opacity)
        } else {
            content
                .transition(.opacity)
        }
    }

    private func badgeLabel(lineLimit: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "sparkles")
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)

            if let correctedFrom, !correctedFrom.isEmpty {
                Text("AI · was \(correctedFrom)")
                    .foregroundStyle(Paper.muted)
                    .lineLimit(lineLimit)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: "AI")
                    .foregroundStyle(Paper.muted)
            }
        }
    }

    private var undoButton: some View {
        CompactInlineHitArea(visualMinHeight: PhoneMetrics.smallChip, alignment: .center) {
            Text("Undo")
                .underline()
                .fixedSize()
        } control: {
            Button("Undo", action: onUndo)
                .buttonStyle(.plain)
                .underline()
                .foregroundStyle(Paper.accent)
                .fixedSize()
                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                .contentShape(Rectangle())
                .accessibilityHint("Take back what AI added from this memory")
                .accessibilityIdentifier("writing.ai.placeFix.undo")
        }
    }
}

/// Collapsible "About this place" card inside the writing panel (mock-up B3):
/// leading quote mark, title, serif place description, and optional Undo when
/// AI added it.
struct WritingPlaceDescriptionCard: View {
    let description: WritingPlaceDescription
    let onUndo: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 6) {
                    aboutTitleLabel(lineLimit: 1)
                    Spacer(minLength: 8)
                    aboutUndoButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    aboutTitleLabel(lineLimit: nil)
                    aboutUndoButton
                }
            }

            Text(description.text)
                .font(PaperType.comment)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.well.opacity(colorScheme == .dark ? 0.55 : 0.72), in: shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.place.aboutCard")
    }

    private func aboutTitleLabel(lineLimit: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "quote.opening")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)

            Text("About this place")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var aboutUndoButton: some View {
        if let noteID = description.undoNoteID {
            CompactInlineHitArea(visualMinHeight: 24, alignment: .trailing) {
                Text("Undo")
                    .underline()
                    .font(.caption.weight(.medium))
                    .fixedSize()
            } control: {
                Button("Undo") {
                    onUndo(noteID)
                }
                .buttonStyle(.plain)
                .underline()
                .font(.caption.weight(.medium))
                .foregroundStyle(Paper.accent)
                .fixedSize()
                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .trailing)
                .contentShape(Rectangle())
                .accessibilityHint("Take back what AI added from this memory")
                .accessibilityIdentifier("writing.place.aboutUndo")
            }
        }
    }
}

/// Under a memory when AI could not organize it (not set up, bad key, offline
/// after retries, etc.): uses the Mac's exact wording (`AINotOrganizedLine`)
/// with a link to Settings. Hidden when AI is turned off.
struct WritingAIReminderLine: View {
    let reminder: WritingAIReminderPresentation
    let onOpenSettings: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                statusLine(lines: 1)
                settingsButton
            }
            VStack(alignment: .leading, spacing: 4) {
                statusLine(lines: 2)
                settingsButton
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.ai.reminder")
        .transition(.opacity)
    }

    private func statusLine(lines: Int) -> some View {
        let reason: String = Self.localizedShortReason(for: reminder.kind)
        return PaperStatus(
            reminder.fixesItself ? .waiting : .problem,
            String(localized: "AI couldn't organize this: \(reason)")
        )
        .lineLimit(lines)
        .fixedSize(horizontal: false, vertical: lines > 1)
    }

    private var settingsButton: some View {
        CompactInlineHitArea(visualMinHeight: 24, alignment: .leading) {
            Text("Go to Settings")
                .underline()
                .lineLimit(1)
                .fixedSize()
        } control: {
            Button("Go to Settings", action: onOpenSettings)
                .buttonStyle(.plain)
                .underline()
                .foregroundStyle(Paper.accent)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityIdentifier("writing.ai.reminder.settings")
        }
    }

    /// Mirrors `AIFailure.shortReason` on the Mac using existing String Catalog
    /// entries so iPhone and Mac report the exact same failure reasons.
    static func localizedShortReason(for kind: AIFailure.Kind) -> String {
        switch kind {
        case .notSetUp:
            return String(localized: "not set up yet")
        case .unavailable:
            return String(localized: "the model couldn't answer")
        case .badKey:
            return String(localized: "wrong API key")
        case .noBalance:
            return String(localized: "out of credit")
        case .quotaUsedUp:
            return String(localized: "quota used up")
        case .periodQuotaExhausted:
            return String(localized: "plan quota cooling down")
        case .regionNotServed:
            return String(localized: "regional limit")
        case .forbidden:
            return String(localized: "key not allowed to use this model")
        case .modelNotFound:
            return String(localized: "no such model")
        case .addressNotFound:
            return String(localized: "no AI service at this address")
        case .badRequest:
            return String(localized: "request not accepted")
        case .badAnswer:
            return String(localized: "answer not in the form needed")
        case .refused:
            return String(localized: "the model declined")
        case .insecureAddress:
            return String(localized: "needs an https:// address")
        case .cannotConnect:
            return String(localized: "can't reach the address")
        case .offline:
            return String(localized: "No connection")
        case .timedOut:
            return String(localized: "no answer in time")
        case .rateLimited:
            return String(localized: "too many requests")
        case .serverError:
            return String(localized: "trouble at the service's end")
        case .overloaded:
            return String(localized: "the service is too busy")
        case .other:
            return String(localized: "the model couldn't answer")
        }
    }
}

/// Unobtrusive compact status mark placed beside the iPhone photo memory area:
/// - `.sending`: small inline spinner (`WaitingLine`)
/// - `.organized`: sage-green checkmark that pops in and fades out after 2.5 s
/// Failures render in `WritingAIFailureRow` so the clear reason and Retry button
/// have room to breathe without crowding the author line.
struct WritingAIStatusMark: View {
    let state: WritingAIStatusMarkState
    let lastOrganizedAt: Date?

    @State private var checkmarkVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var organizedTrigger: Int {
        if case .organized(let count) = state { return count }
        return 0
    }

    var body: some View {
        Group {
            switch state {
            case .sending:
                WaitingLine()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Sending…"))
                    .accessibilityIdentifier("writing.ai.status.sending")
                    .transition(.opacity)
            case .organized:
                if checkmarkVisible {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .accessibilityHidden(true)
                        Text("Organized")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Paper.positive)
                    .fixedSize()
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.6).combined(with: .opacity)
                    )
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("writing.ai.status.organized")
                }
            case .failed, .hidden:
                EmptyView()
            }
        }
        .task(id: organizedTrigger) {
            guard organizedTrigger > 0 else {
                checkmarkVisible = false
                return
            }
            if let lastOrganizedAt,
               Date().timeIntervalSince(lastOrganizedAt) >= MotionTiming.confirmationLifetime {
                checkmarkVisible = false
                return
            }
            withAnimation(Motion.animation(Motion.pop, reduceMotion: reduceMotion)) {
                checkmarkVisible = true
            }
            try? await Task.sleep(for: Motion.confirmationLifetime)
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) {
                checkmarkVisible = false
            }
        }
    }
}

/// Compact failure line beside the iPhone memory area: small exclamation mark,
/// concise localized reason (offline + auto-retry, quota used up, wrong API
/// key, etc.), and a "Retry" button (plus "Go to Settings" when settings need
/// attention).
struct WritingAIFailureRow: View {
    let reason: WritingAIFailureReason
    let onRetry: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                reasonLabel(lineLimit: 1)
                actionButtons
            }
            VStack(alignment: .leading, spacing: 4) {
                reasonLabel(lineLimit: 2)
                actionButtons
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.ai.status.failed")
        .transition(.opacity)
    }

    private func reasonLabel(lineLimit: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)
            Text(Self.localizedReason(for: reason.kind))
                .foregroundStyle(Paper.muted)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit > 1)
                .accessibilityIdentifier("writing.ai.status.reason")
        }
    }

    private var actionButtons: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 24, alignment: .leading) {
                Text("Retry")
                    .underline()
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .fixedSize()
            } control: {
                Button("Retry", action: onRetry)
                    .buttonStyle(.plain)
                    .underline()
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Paper.accent)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("writing.ai.retry")
            }

            if !reason.fixesItself {
                CompactInlineHitArea(visualMinWidth: PhoneMetrics.control, visualMinHeight: 24, alignment: .leading) {
                    Text("Go to Settings")
                        .underline()
                        .lineLimit(1)
                        .fixedSize()
                } control: {
                    Button("Go to Settings", action: onOpenSettings)
                        .buttonStyle(.plain)
                        .underline()
                        .foregroundStyle(Paper.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control, alignment: .leading)
                        .contentShape(Rectangle())
                        .accessibilityIdentifier("writing.ai.reminder.settings")
                }
            }
        }
    }

    /// Maps every `AIFailure.Kind` to a concise iPhone-friendly localized
    /// reason without referencing Mac.
    static func localizedReason(for kind: AIFailure.Kind) -> String {
        switch kind {
        case .offline:
            return String(localized: "No connection · will retry")
        case .unavailable:
            return String(localized: "the model couldn't answer")
        case .notSetUp, .badKey, .noBalance, .quotaUsedUp, .periodQuotaExhausted, .regionNotServed, .forbidden,
             .modelNotFound, .addressNotFound, .badRequest, .badAnswer, .refused,
             .insecureAddress, .cannotConnect, .timedOut, .rateLimited, .serverError,
             .overloaded, .other:
            return WritingAIReminderLine.localizedShortReason(for: kind)
        }
    }
}
