import Foundation
import MomentsCore
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Environment Keys

private struct TranslationCoordinatorKey: EnvironmentKey {
    static let defaultValue: TranslationCoordinator? = nil
}

private struct OpenTranslationAISettingsKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    /// Shared coordinator driving L0 cache lookup, L1 pre-warming, single-item
    /// translation, explicit language-pack downloads, and Cloud AI refinement.
    var translationCoordinator: TranslationCoordinator? {
        get { self[TranslationCoordinatorKey.self] }
        set { self[TranslationCoordinatorKey.self] = newValue }
    }

    /// Optional action invoked when the user taps "Open Settings › AI & Films"
    /// from the inline notice after choosing "Refine with my AI" before
    /// configuring a cloud model.
    var openTranslationAISettings: (@MainActor () -> Void)? {
        get { self[OpenTranslationAISettingsKey.self] }
        set { self[OpenTranslationAISettingsKey.self] = newValue }
    }
}

// MARK: - Presentation & Display Model

/// Layout mode for `TranslatedTextBlock`.
enum TranslatedTextPresentation: Equatable, Hashable, Sendable {
    /// Full reading surface (Mac viewer info panel, chapters, comments, daily
    /// feed, earlier versions; iPhone writing, chapter read, comments, daily
    /// feed). Shows translated text with a quiet `.caption` footnote below and
    /// a context menu for toggling original, Cloud AI refinement, and copying.
    case expanded

    /// Compact card surface (Mac 4:3 print card 2 lines, iPhone Recent 1 line).
    /// Renders translated text only with zero buttons, footnotes, or menus.
    case compact(lineLimit: Int?)
}

/// Pure, deterministic display snapshot derived from `TranslationItemState`,
/// user toggle state, download progress, and Cloud AI refinement state.
///
/// Exposed as an internal value type so both Mac (`MomentsTests`) and iPhone
/// (`MomentsPhoneTests`) unit tests can verify every state transition without
/// mounting a live window.
struct TranslatedTextDisplayModel: Equatable, Sendable {
    enum Footnote: Equatable, Sendable {
        /// No footnote shown (same language, own text on automatic trigger,
        /// auto-translate off, compact card, or non-translatable content).
        case none
        /// Showing translated text: `Translated by Apple · Show original`.
        case showingTranslation(providerDisplayName: String, sourceLanguage: TranslationLanguage)
        /// Toggled back to original: `German original · Show translation`.
        case showingOriginal(sourceLanguage: TranslationLanguage)
        /// Offline Apple pack not installed yet: `Tap to download language`.
        case needsLanguagePack(source: TranslationLanguage, target: TranslationLanguage, isDownloading: Bool)
        /// Explicit Cloud AI refinement is actively running.
        case refiningWithAI
    }

    enum InlineNotice: Equatable, Sendable {
        case none
        /// User tapped "Refine with my AI" before setting up a cloud AI model.
        case aiNotConfigured
        /// Cloud AI refinement failed or was rejected by `AITranslationGuard`.
        case aiRefinementFailed
        /// Explicit language-pack download failed.
        case downloadFailed
    }

    /// Text rendered on screen right now (translated or original).
    let renderedText: String
    /// `true` when `renderedText` is a translation rather than `originalText`.
    let isShowingTranslation: Bool
    /// Active translation result when available, even if toggled to original.
    let translationResult: TranslationResult?
    /// Footnote displayed below the text (always `.none` for `.compact`).
    let footnote: Footnote
    /// Inline status notice below the footnote (always `.none` for `.compact`).
    let notice: InlineNotice
    /// Whether "Show original / Show translation" can be toggled.
    let canToggleOriginal: Bool
    /// Whether "Refine with my AI" is offered in the context menu.
    /// Per product decision (2026-12-16), stays visible on partner foreign
    /// content even before cloud AI is configured; tapping shows an inline
    /// prompt with a Settings link.
    let showsRefineWithAIAction: Bool
    /// Whether any context menu should be attached to the block.
    var showsContextMenu: Bool {
        canToggleOriginal || showsRefineWithAIAction
    }

    /// Computes the display model deterministically from inputs.
    static func make(
        originalText: String,
        author: TranslationContentAuthor,
        presentation: TranslatedTextPresentation,
        state: TranslationItemState,
        isAutoTranslateEnabled: Bool,
        showingOriginal: Bool,
        isDownloadingPack: Bool,
        isRefiningWithAI: Bool,
        notice: InlineNotice,
        showsLanguagePackPrompt: Bool = true
    ) -> TranslatedTextDisplayModel {
        // Partner-only auto-translation: own text always stays on the stored
        // original with zero translation chrome.
        if author == .own {
            return TranslatedTextDisplayModel(
                renderedText: originalText,
                isShowingTranslation: false,
                translationResult: nil,
                footnote: .none,
                notice: .none,
                canToggleOriginal: false,
                showsRefineWithAIAction: false
            )
        }

        switch presentation {
        case .compact:
            if case .translated(let result) = state, isAutoTranslateEnabled {
                return TranslatedTextDisplayModel(
                    renderedText: result.translatedText,
                    isShowingTranslation: true,
                    translationResult: result,
                    footnote: .none,
                    notice: .none,
                    canToggleOriginal: false,
                    showsRefineWithAIAction: false
                )
            }
            return TranslatedTextDisplayModel(
                renderedText: originalText,
                isShowingTranslation: false,
                translationResult: nil,
                footnote: .none,
                notice: .none,
                canToggleOriginal: false,
                showsRefineWithAIAction: false
            )

        case .expanded:
            switch state {
            case .translated(let result):
                let showTranslation = !showingOriginal
                let footnote: Footnote
                if isRefiningWithAI {
                    footnote = .refiningWithAI
                } else if showTranslation {
                    footnote = .showingTranslation(
                        providerDisplayName: result.providerDisplayName,
                        sourceLanguage: result.sourceLanguage
                    )
                } else {
                    footnote = .showingOriginal(sourceLanguage: result.sourceLanguage)
                }
                return TranslatedTextDisplayModel(
                    renderedText: showTranslation ? result.translatedText : originalText,
                    isShowingTranslation: showTranslation,
                    translationResult: result,
                    footnote: footnote,
                    notice: notice,
                    canToggleOriginal: true,
                    showsRefineWithAIAction: true
                )

            case .needsLanguagePack(let source, let target):
                let footnote: Footnote
                if isRefiningWithAI {
                    footnote = .refiningWithAI
                } else if showsLanguagePackPrompt {
                    footnote = .needsLanguagePack(source: source, target: target, isDownloading: isDownloadingPack)
                } else {
                    footnote = .none
                }
                return TranslatedTextDisplayModel(
                    renderedText: originalText,
                    isShowingTranslation: false,
                    translationResult: nil,
                    footnote: footnote,
                    notice: notice,
                    canToggleOriginal: false,
                    showsRefineWithAIAction: true
                )

            case .unsupported, .failed:
                return TranslatedTextDisplayModel(
                    renderedText: originalText,
                    isShowingTranslation: false,
                    translationResult: nil,
                    footnote: isRefiningWithAI ? .refiningWithAI : .none,
                    notice: notice,
                    canToggleOriginal: false,
                    showsRefineWithAIAction: true
                )

            case .idle, .translating, .original:
                let allowsManualAIRefine = !isAutoTranslateEnabled
                    && LanguageDetectionRules.hasTranslatableContent(originalText)
                return TranslatedTextDisplayModel(
                    renderedText: originalText,
                    isShowingTranslation: false,
                    translationResult: nil,
                    footnote: isRefiningWithAI ? .refiningWithAI : .none,
                    notice: notice,
                    canToggleOriginal: false,
                    showsRefineWithAIAction: allowsManualAIRefine
                )
            }
        }
    }

    /// Decides whether `InkRevealText` should hold briefly (up to
    /// `TranslatedTextBlock.inkRevealWaitWindow`, 250 ms) so a freshly arrived
    /// partner memory can reveal directly in the reader's language when Apple
    /// translation finishes fast, without ever stalling on slow or cached items.
    static func shouldDeferInkReveal(
        inkRevealKey: String?,
        isInkArmed: Bool,
        author: TranslationContentAuthor,
        isAutoTranslateEnabled: Bool,
        state: TranslationItemState,
        hasTimedOut: Bool
    ) -> Bool {
        guard inkRevealKey != nil,
              isInkArmed,
              author == .partner,
              isAutoTranslateEnabled,
              !hasTimedOut
        else {
            return false
        }
        switch state {
        case .idle, .translating:
            return true
        case .original, .translated, .needsLanguagePack, .unsupported, .failed:
            return false
        }
    }
}

// MARK: - Formatting Helpers

enum TranslatedTextFormatting {
    /// Localized display name for a `TranslationLanguage` in the active UI
    /// locale (for example `"German"`, `"德语"`, `"Deutsch"`).
    static func localizedLanguageName(
        for language: TranslationLanguage,
        locale: Locale = activeDisplayLocale()
    ) -> String {
        let candidate = locale.localizedString(forIdentifier: language.canonicalCode)
            ?? locale.localizedString(forLanguageCode: language.primaryCode)
            ?? language.canonicalCode
        guard let first = candidate.first else { return candidate }
        return String(first).uppercased(with: locale) + candidate.dropFirst()
    }

    /// Active app localization locale (respecting per-app language selection).
    static func activeDisplayLocale(bundle: Bundle = .main) -> Locale {
        if let preferred = bundle.preferredLocalizations.first {
            return Locale(identifier: preferred)
        }
        return .current
    }
}

// MARK: - Shared View

/// Shared warm-paper text component for Mac and iPhone that displays partner
/// memories, replies, chapter notes, place notes, and daily posts with
/// automatic on-device translation.
///
/// Key invariants (2026-12-15 / 12-16 product decisions):
/// - **Partner-only auto-translation**: `author == .own` always stays on the
///   stored original text with zero translation chrome; editing always edits
///   the original stored text, never a translation.
/// - **Zero-latency L0 render**: synchronously reads `TranslationCoordinator`
///   state so cached translations draw on frame 0 without flashing original.
/// - **Quiet expanded footnote**: `.expanded` renders one `.caption` line
///   (`Translated by Apple · Show original` / `由 Apple 翻译 · 显示原文`),
///   switching in place with `Motion.fadeIn` (honoring Reduce Motion).
/// - **Zero-chrome compact cards**: `.compact(lineLimit:)` shows translated
///   text only with no buttons, footnotes, or context menus.
/// - **Explicit download only**: missing offline language packs show an inline
///   tap button that triggers `prepareTranslation()` only on explicit tap.
/// - **Right-click / long-press Cloud AI refinement**: exposes "Refine with my
///   AI" via context menu; custom `onRefineWithAI` overrides the default
///   `coordinator.refineWithCloudAI` path.
struct TranslatedTextBlock: View {
    /// Maximum time `InkRevealText` waits for a freshly-arrived partner memory
    /// to finish translating before revealing the original text instead.
    static let inkRevealWaitWindow: Duration = .milliseconds(250)

    /// Dwell debounce before issuing an automatic cloud AI translation for an
    /// uncached visible card, preventing off-screen/prefetched grid cards from
    /// spending cloud quota while scrolling past.
    static let cloudAutoTranslateDebounce: Duration = .milliseconds(180)

    /// Stable identifier of the content record (memory, comment, chapter note).
    let itemID: String
    /// Original stored text (read-only; never mutated by this view).
    let text: String
    /// Whether this text was written by the current person or their partner.
    let author: TranslationContentAuthor
    /// Optional author language prior used to disambiguate short words.
    let authorPrior: AuthorLanguagePrior?
    /// Protected names/nicknames glossary for this library.
    let glossary: TranslationGlossary
    /// Whether cloud AI requires an explicit per-item action for this text.
    let requiresExplicitCloudApproval: Bool
    /// Expanded reading surface vs. button-free compact card.
    let presentation: TranslatedTextPresentation
    /// Font tier (defaults to `PaperType.memory`).
    let font: Font
    /// Ink color (defaults to `Paper.ink`).
    let foregroundStyle: Color
    /// Muted ink for the quiet translation footnote (defaults to `Paper.muted`).
    let footnoteMutedStyle: Color
    /// Accent color for footnote toggle/download actions (defaults to `Paper.accent`).
    let footnoteAccentStyle: Color
    /// Line spacing for serif reading rhythm.
    let lineSpacing: CGFloat
    /// Optional `InkReveal` key for newly arrived partner memories.
    let inkRevealKey: String?
    /// Whether the rendered text supports native text selection.
    let textSelectionEnabled: Bool
    /// Optional explicit coordinator; falls back to `@Environment(\.translationCoordinator)`.
    let explicitCoordinator: TranslationCoordinator?
    /// Lazy builder for bounded Cloud AI refinement context (invoked ONLY on
    /// explicit user tap of "Refine with my AI").
    let translationContext: (() -> TranslationContext)?
    /// Optional custom handler for "Refine with my AI". When `nil`, delegates
    /// to `coordinator.refineWithCloudAI(_:context:)`.
    let onRefineWithAI: (@MainActor (TranslationItemInput, TranslationContext?) async throws -> TranslationResult)?
    /// Optional custom handler for explicit language-pack download tap. When
    /// `nil`, delegates to `coordinator.requestLanguagePackDownload(from:to:retryItems:)`.
    let onDownloadLanguagePack: (@MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void)?
    /// Optional callback when the user taps "Open Settings › AI & Films"
    /// from the unconfigured-AI inline notice.
    let onOpenAISettings: (@MainActor () -> Void)?
    /// Optional accessibility identifier prefix (`<prefix>.text`, `.footnote`,
    /// `.toggle`, `.download`, `.aiHint`).
    let accessibilityIDPrefix: String?
    /// Whether this block displays the inline "Tap to download language"
    /// prompt when an offline pack is missing (defaults to `true`; pass `false`
    /// on repeated rows in the same list so only the first item prompts).
    let showsLanguagePackPrompt: Bool
    /// Optional platform-specific inline guidance shown when the user taps
    /// "Refine with my AI" before configuring cloud AI.
    let aiNotConfiguredMessage: String?
    /// Optional platform-specific button title for opening AI settings from
    /// the unconfigured-AI inline guidance (Mac and iPhone use different
    /// Settings paths).
    let aiNotConfiguredActionTitle: String?

    @Environment(\.translationCoordinator) private var environmentCoordinator
    @Environment(\.openTranslationAISettings) private var environmentOpenAISettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showingOriginal = false
    @State private var isRefiningWithAI = false
    @State private var isDownloadingCustom = false
    @State private var inlineNotice: TranslatedTextDisplayModel.InlineNotice = .none
    @State private var inkWaitElapsed = false
    @State private var manualRefinedResult: TranslationResult?
    @State private var actionTask: Task<Void, Never>?

    init(
        itemID: String,
        text: String,
        author: TranslationContentAuthor,
        authorPrior: AuthorLanguagePrior? = nil,
        glossary: TranslationGlossary = .empty,
        requiresExplicitCloudApproval: Bool = false,
        presentation: TranslatedTextPresentation = .expanded,
        font: Font = PaperType.memory,
        foregroundStyle: Color = Paper.ink,
        footnoteMutedStyle: Color = Paper.muted,
        footnoteAccentStyle: Color = Paper.accent,
        lineSpacing: CGFloat = 2,
        inkRevealKey: String? = nil,
        textSelectionEnabled: Bool = false,
        coordinator: TranslationCoordinator? = nil,
        translationContext: (() -> TranslationContext)? = nil,
        onRefineWithAI: (@MainActor (TranslationItemInput, TranslationContext?) async throws -> TranslationResult)? = nil,
        onDownloadLanguagePack: (@MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void)? = nil,
        onOpenAISettings: (@MainActor () -> Void)? = nil,
        accessibilityIDPrefix: String? = nil,
        showsLanguagePackPrompt: Bool = true,
        aiNotConfiguredMessage: String? = nil,
        aiNotConfiguredActionTitle: String? = nil
    ) {
        self.itemID = itemID
        self.text = text
        self.author = author
        self.authorPrior = authorPrior
        self.glossary = glossary
        self.requiresExplicitCloudApproval = requiresExplicitCloudApproval
        self.presentation = presentation
        self.font = font
        self.foregroundStyle = foregroundStyle
        self.footnoteMutedStyle = footnoteMutedStyle
        self.footnoteAccentStyle = footnoteAccentStyle
        self.lineSpacing = lineSpacing
        self.inkRevealKey = inkRevealKey
        self.textSelectionEnabled = textSelectionEnabled
        self.explicitCoordinator = coordinator
        self.translationContext = translationContext
        self.onRefineWithAI = onRefineWithAI
        self.onDownloadLanguagePack = onDownloadLanguagePack
        self.onOpenAISettings = onOpenAISettings
        self.accessibilityIDPrefix = accessibilityIDPrefix
        self.showsLanguagePackPrompt = showsLanguagePackPrompt
        self.aiNotConfiguredMessage = aiNotConfiguredMessage
        self.aiNotConfiguredActionTitle = aiNotConfiguredActionTitle
    }

    private var coordinator: TranslationCoordinator? {
        explicitCoordinator ?? environmentCoordinator
    }

    private var openAISettingsAction: (@MainActor () -> Void)? {
        onOpenAISettings ?? environmentOpenAISettings
    }

    var automaticInput: TranslationItemInput {
        TranslationItemInput(
            id: itemID,
            text: text,
            author: author,
            authorPrior: authorPrior,
            glossary: glossary,
            trigger: .automatic,
            requiresExplicitCloudApproval: requiresExplicitCloudApproval
        )
    }

    var manualInput: TranslationItemInput {
        TranslationItemInput(
            id: itemID,
            text: text,
            author: author,
            authorPrior: authorPrior,
            glossary: glossary,
            trigger: .manual,
            requiresExplicitCloudApproval: requiresExplicitCloudApproval
        )
    }

    /// Resolves the active display state for a block. When automatic
    /// translation is off, `coordinator.state(for: automaticInput)` returns
    /// `.original`; an explicit manual "Refine with my AI" result must still
    /// display until the text/item changes.
    static func resolveDisplayState(
        coordinatorState: TranslationItemState,
        isAutoTranslateEnabled: Bool,
        manualRefinedResult: TranslationResult?
    ) -> TranslationItemState {
        if !isAutoTranslateEnabled, let manualRefinedResult {
            return .translated(manualRefinedResult)
        }
        return coordinatorState
    }

    static func acceptsRefinement(
        requestItemID: String,
        requestText: String,
        requestTarget: TranslationLanguage?,
        requestCacheGeneration: UUID?,
        currentItemID: String,
        currentText: String,
        currentTarget: TranslationLanguage?,
        currentCacheGeneration: UUID?
    ) -> Bool {
        requestItemID == currentItemID &&
        requestText == currentText &&
        requestTarget == currentTarget &&
        requestCacheGeneration == currentCacheGeneration
    }

    private var currentState: TranslationItemState {
        let baseState = coordinator?.state(for: automaticInput) ?? .original
        return Self.resolveDisplayState(
            coordinatorState: baseState,
            isAutoTranslateEnabled: isAutoTranslateEnabled,
            manualRefinedResult: manualRefinedResult
        )
    }

    private var isAutoTranslateEnabled: Bool {
        coordinator?.isAutoTranslateEnabled ?? false
    }

    private var isDownloadingPack: Bool {
        if isDownloadingCustom { return true }
        guard let coordinator,
              case .needsLanguagePack(let source, let target) = currentState
        else {
            return false
        }
        return coordinator.downloadingPairs.contains(
            TranslationLanguagePair(source: source, target: target)
        )
    }

    private var displayModel: TranslatedTextDisplayModel {
        TranslatedTextDisplayModel.make(
            originalText: text,
            author: author,
            presentation: presentation,
            state: currentState,
            isAutoTranslateEnabled: isAutoTranslateEnabled,
            showingOriginal: showingOriginal,
            isDownloadingPack: isDownloadingPack,
            isRefiningWithAI: isRefiningWithAI,
            notice: inlineNotice,
            showsLanguagePackPrompt: showsLanguagePackPrompt
        )
    }

    private var shouldDeferInk: Bool {
        let armed = inkRevealKey.map { InkReveal.isArmed($0) } ?? false
        return TranslatedTextDisplayModel.shouldDeferInkReveal(
            inkRevealKey: inkRevealKey,
            isInkArmed: armed,
            author: author,
            isAutoTranslateEnabled: isAutoTranslateEnabled,
            state: currentState,
            hasTimedOut: inkWaitElapsed
        )
    }

    private var translationTaskKey: String {
        let target = coordinator?.targetLanguage.canonicalCode ?? ""
        let packRevision = coordinator?.languagePackRevision ?? 0
        return "\(itemID)|\(requiresExplicitCloudApproval)|\(text)|\(author.rawValue)|\(target)|\(isAutoTranslateEnabled)|\(glossary.fingerprint)|\(packRevision)"
    }

    var body: some View {
        let model = displayModel
        VStack(alignment: .leading, spacing: 4) {
            bodyTextView(model: model)
            if model.footnote != .none {
                footnoteView(model.footnote)
            }
            if model.notice != .none {
                noticeView(model.notice)
            }
        }
        .accessibilityElement(children: .contain)
        .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix))
        .modifier(
            OptionalContextMenuModifier(isEnabled: presentation == .expanded && model.showsContextMenu) {
                contextMenuContent(model: model)
            }
        )
        .onChange(of: text) { _, _ in
            actionTask?.cancel()
            actionTask = nil
            showingOriginal = false
            inlineNotice = .none
            manualRefinedResult = nil
        }
        .onChange(of: itemID) { _, _ in
            actionTask?.cancel()
            actionTask = nil
            showingOriginal = false
            inlineNotice = .none
            manualRefinedResult = nil
            inkWaitElapsed = false
        }
        .onChange(of: inkRevealKey) { _, _ in
            inkWaitElapsed = false
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
        }
        .task(id: translationTaskKey) {
            guard let coordinator else { return }
            _ = await Self.runAutomaticTranslationIfNeeded(
                input: automaticInput,
                coordinator: coordinator
            )
        }
        .task(id: inkRevealKey) {
            guard shouldDeferInk else { return }
            try? await Task.sleep(for: Self.inkRevealWaitWindow)
            guard !Task.isCancelled else { return }
            inkWaitElapsed = true
        }
    }

    /// Starts or joins an automatic translation for a partner-authored item.
    /// Joining when already `.translating` attaches this view's task as a waiter on the
    /// coordinator's in-flight slot so a disappearing sibling view cannot cancel the shared work.
    @MainActor
    static func runAutomaticTranslationIfNeeded(
        input: TranslationItemInput,
        coordinator: TranslationCoordinator,
        cloudDebounce: Duration = cloudAutoTranslateDebounce
    ) async -> TranslationItemState? {
        guard input.author == .partner, coordinator.isAutoTranslateEnabled else {
            return nil
        }
        let state = coordinator.state(for: input)
        guard state == .idle || state == .translating else {
            return nil
        }
        if state == .idle && coordinator.defaultEngine == .cloudAI && !input.requiresExplicitCloudApproval {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return nil }
            if cloudDebounce > .zero {
                try? await Task.sleep(for: cloudDebounce)
                guard !Task.isCancelled else { return nil }
            }
        }
        return await coordinator.translate(input)
    }

    // MARK: - Subviews

    @ViewBuilder
    private func bodyTextView(model: TranslatedTextDisplayModel) -> some View {
        let lineLimit: Int? = {
            if case .compact(let limit) = presentation { return limit }
            return nil
        }()

        Group {
            if shouldDeferInk {
                Text(text)
                    .hidden()
            } else if let inkRevealKey, case .expanded = presentation {
                InkRevealText(text: model.renderedText, once: inkRevealKey)
                    .id(inkRevealKey)
            } else {
                Text(model.renderedText)
            }
        }
        .font(font)
        .foregroundStyle(foregroundStyle)
        .lineSpacing(lineSpacing)
        .lineLimit(lineLimit)
        .fixedSize(horizontal: false, vertical: lineLimit == nil)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(
            OptionalTextSelectionModifier(
                isEnabled: Self.allowsTextSelection(
                    requested: textSelectionEnabled,
                    presentation: presentation,
                    showsContextMenu: model.showsContextMenu
                )
            )
        )
        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: model.renderedText)
        .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).text" }))
    }

    @ViewBuilder
    private func footnoteView(_ footnote: TranslatedTextDisplayModel.Footnote) -> some View {
        Group {
            switch footnote {
            case .none:
                EmptyView()

            case .showingTranslation(let provider, _):
                HStack(spacing: 4) {
                    Text(String(localized: "Translated by \(provider)", table: "Translation"))
                        .foregroundStyle(footnoteMutedStyle)
                        .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).footnote" }))
                    Text(verbatim: "·")
                        .foregroundStyle(footnoteMutedStyle)
                        .accessibilityHidden(true)
                    Button {
                        toggleOriginal()
                    } label: {
                        Text("Show original", tableName: "Translation")
                            .foregroundStyle(footnoteAccentStyle)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).toggle" }))
                }

            case .showingOriginal(let sourceLanguage):
                let langName = TranslatedTextFormatting.localizedLanguageName(for: sourceLanguage)
                HStack(spacing: 4) {
                    Text(String(localized: "\(langName) original", table: "Translation"))
                        .foregroundStyle(footnoteMutedStyle)
                        .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).footnote" }))
                    Text(verbatim: "·")
                        .foregroundStyle(footnoteMutedStyle)
                        .accessibilityHidden(true)
                    Button {
                        toggleOriginal()
                    } label: {
                        Text("Show translation", tableName: "Translation")
                            .foregroundStyle(footnoteAccentStyle)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).toggle" }))
                }

            case .needsLanguagePack(let source, let target, let isDownloading):
                if isDownloading {
                    WaitingLine(text: String(localized: "Downloading language…", table: "Translation"))
                } else {
                    Button {
                        triggerLanguagePackDownload(from: source, to: target)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .inlineIcon()
                            Text("Tap to download language", tableName: "Translation")
                        }
                        .foregroundStyle(footnoteAccentStyle)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).download" }))
                }

            case .refiningWithAI:
                WaitingLine(text: String(localized: "Refining with AI…", table: "Translation"))
            }
        }
        .font(.caption)
        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: footnote)
    }

    @ViewBuilder
    private func noticeView(_ notice: TranslatedTextDisplayModel.InlineNotice) -> some View {
        switch notice {
        case .none:
            EmptyView()

        case .aiNotConfigured:
            let message = aiNotConfiguredMessage ?? String(
                localized: "Set up a cloud model in Settings to refine translations with AI.",
                table: "Translation"
            )
            let aiTabTitle = String(localized: "AI & Films")
            let actionTitle = aiNotConfiguredActionTitle ?? String(
                localized: "Open Settings › \(aiTabTitle)",
                table: "Translation"
            )
            VStack(alignment: .leading, spacing: 4) {
                PaperStatus(.info, message)
                    .font(.caption)
                if let openAISettingsAction {
                    Button {
                        openAISettingsAction()
                    } label: {
                        Text(actionTitle)
                            .font(.caption)
                            .foregroundStyle(Paper.accent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .modifier(OptionalAccessibilityID(id: accessibilityIDPrefix.map { "\($0).aiHint" }))

        case .aiRefinementFailed:
            PaperStatus(
                .problem,
                String(
                    localized: "Couldn’t refine this translation. Keeping the previous text.",
                    table: "Translation"
                )
            )
            .font(.caption)

        case .downloadFailed:
            PaperStatus(
                .problem,
                String(
                    localized: "Couldn’t download the language pack right now.",
                    table: "Translation"
                )
            )
            .font(.caption)
        }
    }

    @ViewBuilder
    private func contextMenuContent(model: TranslatedTextDisplayModel) -> some View {
        if model.canToggleOriginal {
            Button {
                toggleOriginal()
            } label: {
                if model.isShowingTranslation {
                    Label {
                        Text("Show original", tableName: "Translation")
                    } icon: {
                        Image(systemName: "globe")
                    }
                } else {
                    Label {
                        Text("Show translation", tableName: "Translation")
                    } icon: {
                        Image(systemName: "globe")
                    }
                }
            }
        }

        if model.showsRefineWithAIAction {
            Button {
                triggerRefineWithAI()
            } label: {
                Label {
                    Text("Refine with my AI", tableName: "Translation")
                } icon: {
                    Image(systemName: "sparkles")
                }
            }
            .disabled(isRefiningWithAI)
        }

        if let result = model.translationResult {
            Divider()
            Button {
                Self.copyToPasteboard(result.translatedText)
            } label: {
                Label {
                    Text("Copy translation", tableName: "Translation")
                } icon: {
                    Image(systemName: "doc.on.doc")
                }
            }
            Button {
                Self.copyToPasteboard(text)
            } label: {
                Label {
                    Text("Copy original", tableName: "Translation")
                } icon: {
                    Image(systemName: "doc.on.doc")
                }
            }
        }
    }

    // MARK: - Actions

    private func toggleOriginal() {
        withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
            showingOriginal.toggle()
        }
    }

    private func triggerLanguagePackDownload(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) {
        inlineNotice = .none
        actionTask?.cancel()
        actionTask = Task { @MainActor in
            if let onDownloadLanguagePack {
                isDownloadingCustom = true
                defer { isDownloadingCustom = false }
                do {
                    try await onDownloadLanguagePack(source, target)
                    if let coordinator {
                        coordinator.clearNeedsLanguagePack(from: source, to: target)
                        _ = await coordinator.translate(manualInput, forceRefresh: true)
                    }
                } catch TranslationEngineError.cancelled, is CancellationError {
                    return
                } catch {
                    inlineNotice = .downloadFailed
                }
            } else if let coordinator {
                do {
                    try await coordinator.requestLanguagePackDownload(
                        from: source,
                        to: target,
                        retryItems: [manualInput]
                    )
                } catch TranslationEngineError.cancelled, is CancellationError {
                    return
                } catch {
                    inlineNotice = .downloadFailed
                }
            }
        }
    }

    private func triggerRefineWithAI() {
        inlineNotice = .none
        isRefiningWithAI = true
        let input = manualInput
        let context = translationContext?()
        let existingSource = currentState.translatedResult?.sourceLanguage
        let requestText = text
        let requestItemID = itemID
        let requestTarget = coordinator?.targetLanguage
        let requestCacheGeneration = coordinator?.cacheGeneration
        actionTask?.cancel()
        actionTask = Task { @MainActor in
            defer { isRefiningWithAI = false }
            do {
                let refined: TranslationResult
                if let onRefineWithAI {
                    refined = try await onRefineWithAI(input, context)
                    coordinator?.storeOverride(
                        refined,
                        forSourceText: text,
                        glossary: glossary,
                        sourceKind: input.sourceKind,
                        expectedCacheGeneration: requestCacheGeneration
                    )
                } else if let coordinator {
                    refined = try await coordinator.refineWithCloudAI(
                        input,
                        context: context,
                        sourceLanguage: existingSource,
                        persistOverride: false
                    )
                } else {
                    inlineNotice = .aiNotConfigured
                    return
                }
                guard Self.acceptsRefinement(
                    requestItemID: requestItemID,
                    requestText: requestText,
                    requestTarget: requestTarget,
                    requestCacheGeneration: requestCacheGeneration,
                    currentItemID: itemID,
                    currentText: text,
                    currentTarget: coordinator?.targetLanguage,
                    currentCacheGeneration: coordinator?.cacheGeneration
                )
                else { return }
                if let coordinator, let requestCacheGeneration {
                    guard coordinator.storeOverride(
                        refined,
                        forSourceText: requestText,
                        glossary: glossary,
                        sourceKind: input.sourceKind,
                        expectedCacheGeneration: requestCacheGeneration
                    ) else { return }
                }
                manualRefinedResult = refined
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                    showingOriginal = false
                }
            } catch let failure as AIFailure where failure.kind == .notSetUp {
                inlineNotice = .aiNotConfigured
            } catch TranslationEngineError.cancelled, is CancellationError {
                return
            } catch {
                inlineNotice = .aiRefinementFailed
            }
        }
    }

    /// On macOS, `.textSelection(.enabled)` routes right-clicks to AppKit's
    /// default text-editing menu, swallowing SwiftUI's `.contextMenu` ("Refine
    /// with my AI", "Copy translation", "Copy original"). Keep `.contextMenu`
    /// unobstructed when translation actions are available on macOS.
    static func allowsTextSelection(
        requested: Bool,
        presentation: TranslatedTextPresentation,
        showsContextMenu: Bool
    ) -> Bool {
        guard requested, case .expanded = presentation else { return false }
        #if os(macOS)
        return !showsContextMenu
        #else
        return true
        #endif
    }

    private static func copyToPasteboard(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = string
        #endif
    }
}

// MARK: - Helper Modifiers

private struct OptionalContextMenuModifier<MenuContent: View>: ViewModifier {
    let isEnabled: Bool
    @ViewBuilder let menuContent: () -> MenuContent

    func body(content: Content) -> some View {
        if isEnabled {
            content.contextMenu { menuContent() }
        } else {
            content
        }
    }
}

private struct OptionalTextSelectionModifier: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}
