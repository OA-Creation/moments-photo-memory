import AppKit
import MomentsCore
import SwiftUI

/// Which film panel a chapter page has open.
enum FilmPanel: String, Identifiable {
    /// "Draw the characters first" (only once, before the first film).
    case cast
    /// The character card that came back.
    case characters
    /// Pick a style and start.
    case start
    /// Read and edit the script before it is drawn.
    case script
    /// Play the film, and save it as a video.
    case player
    /// "Change it": one sentence, and the shots it is about.
    case revise
    /// The same script in another style.
    case restyle
    /// A self-described style's sample, before the whole film.
    case sample

    var id: String { rawValue }
}

/// Visual and tooltip presentation state of the chapter toolbar's Film button.
struct FilmToolbarState: Equatable {
    let isConnected: Bool
    let isBusy: Bool

    /// Soft muted appearance while unlinked (remains active and clickable);
    /// full opacity once linked to a film relay.
    var contentOpacity: Double { isConnected ? 1.0 : 0.62 }

    var symbolName: String {
        isConnected && isBusy ? "hourglass" : "play.rectangle"
    }

    var helpText: String {
        if !isConnected {
            return String(localized: "Chapter Films not connected — click to set up")
        }
        return isBusy
            ? String(localized: "AI is working on it")
            : String(localized: "Make this chapter into a short animated film")
    }
}

/// Interactive state for the inline Chapter Film setup popover shown when the
/// user clicks the toolbar Film button before linking a relay.
@Observable
@MainActor
final class FilmSetupSession {
    var inviteText = ""
    var problem: String?
    var copiedPrompt = false
    var clipboardHasInvite = false
    let studio: FilmStudio
    private var copiedResetTask: Task<Void, Never>?

    init(studio: FilmStudio = .shared) {
        self.studio = studio
    }

    var canConnect: Bool {
        FilmSettingsPresentation.canConnectCode(inviteText, isBusy: studio.isBusy)
    }

    func refreshClipboard(text: String? = nil, now: Date = Date()) {
        let candidate = text ?? NSPasteboard.general.string(forType: .string)
        clipboardHasInvite = FilmSettingsPresentation.showsPasteClipboardPill(
            clipboardText: candidate,
            currentInput: inviteText,
            now: now
        )
    }

    @discardableResult
    func pasteInviteFromClipboard(text: String? = nil) -> Bool {
        guard let raw = text ?? NSPasteboard.general.string(forType: .string) else {
            clipboardHasInvite = false
            return false
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clipboardHasInvite = false
            return false
        }
        inviteText = trimmed
        problem = nil
        clipboardHasInvite = false
        return true
    }

    @discardableResult
    func copySetupPrompt(
        language: FilmSetupPrompt.Language? = nil,
        writeToPasteboard: ((String) -> Void)? = nil,
        resetAfter: Duration = .milliseconds(2_500)
    ) -> String {
        let prompt = FilmSetupPrompt.claudeSetupPrompt(language: language)
        if let writeToPasteboard {
            writeToPasteboard(prompt)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(prompt, forType: .string)
        }
        copiedResetTask?.cancel()
        copiedPrompt = true
        copiedResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: resetAfter)
            guard !Task.isCancelled else { return }
            self?.copiedPrompt = false
        }
        return prompt
    }

    func cancelCopiedFeedback() {
        copiedResetTask?.cancel()
        copiedResetTask = nil
    }

    @discardableResult
    func connectPastedInvite() async -> Bool {
        problem = nil
        if let error = await studio.join(inviteText: inviteText) {
            problem = error
            return false
        }
        inviteText = ""
        clipboardHasInvite = false
        problem = nil
        return true
    }

    @discardableResult
    func connectInviteFile(_ url: URL) async -> Bool {
        problem = nil
        if let error = await studio.join(inviteFile: url) {
            problem = error
            return false
        }
        inviteText = ""
        clipboardHasInvite = false
        problem = nil
        return true
    }

    func clearProblem() {
        problem = nil
    }
}

/// Compact warm-paper setup popover anchored to the chapter's Film toolbar
/// button when no film relay is connected yet.
struct FilmSetupPopoverContent: View {
    @Bindable var session: FilmSetupSession
    var onConnectText: () -> Void
    var onImportFile: () -> Void
    var onOpenSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Set Up Chapter Films"))
                    .font(.headline)
                    .foregroundStyle(Paper.ink)
                Text(String(localized: "Let Claude turn a chapter's photos and both of your memories into a 16:9 hand-drawn animated short film."))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField(
                        String(localized: "Paste connection code…"),
                        text: $session.inviteText
                    )
                    .lineLimit(1)
                    .textFieldStyle(.paper(invalid: session.problem != nil))
                    .font(.callout)
                    .disabled(session.studio.isBusy)
                    .onSubmit {
                        if session.canConnect { onConnectText() }
                    }
                    .onChange(of: session.inviteText) { _, _ in
                        if session.problem != nil { session.clearProblem() }
                    }
                    .accessibilityIdentifier("film.setup.code")

                    if session.clipboardHasInvite && session.inviteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(String(localized: "Paste")) {
                            session.pasteInviteFromClipboard()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(session.studio.isBusy)
                        .accessibilityIdentifier("film.setup.paste")
                    }

                    if session.studio.isBusy {
                        WaitingLine()
                    }

                    Button(String(localized: "Connect"), action: onConnectText)
                        .buttonStyle(.borderedProminent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(!session.canConnect)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("film.setup.connect")
                }

                if let problem = session.problem {
                    PaperStatus(.problem, problem)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("film.setup.problem")
                }

                Button {
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        _ = session.copySetupPrompt()
                    }
                } label: {
                    Label(
                        session.copiedPrompt
                            ? String(localized: "Copied — paste into Claude Code")
                            : String(localized: "Copy Setup Prompt for Claude"),
                        systemImage: session.copiedPrompt ? "checkmark" : "doc.on.doc"
                    )
                    .foregroundStyle(session.copiedPrompt ? Paper.positive : Paper.ink)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("film.setup.copy-claude-prompt")
            }

            Divider()

            HStack(spacing: 12) {
                Button(String(localized: "Import Invite File…"), action: onImportFile)
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.muted)
                    .font(.caption)
                    .lineLimit(1)
                    .fixedSize()
                    .disabled(session.studio.isBusy)
                    .accessibilityIdentifier("film.setup.import")
                Spacer(minLength: 8)
                Button(String(localized: "Open Settings…"), action: onOpenSettings)
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .font(.caption)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("film.setup.settings")
            }
        }
        .padding(16)
        .frame(width: 380, alignment: .leading)
        .onAppear { session.refreshClipboard() }
        .onDisappear { session.cancelCopiedFeedback() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("film.setup.popover")
    }
}

/// The chapter's "Film" button, left of "Filter": always shown on eligible
/// chapters. Before a relay is linked it stays softly muted and opens the
/// inline setup popover; once linked what it opens depends on where the film
/// stands.
struct FilmToolbarButton: View {
    let chapterID: String
    @Binding var panel: FilmPanel?
    let setupPopover: ClampedPopoverState
    var director: FilmDirector = .shared
    @Environment(ClampedPopoverState.self) private var filterPopover: ClampedPopoverState?

    var body: some View {
        let stage: FilmStage? = director.stage(for: chapterID)
        let state = FilmToolbarState(
            isConnected: director.studio.link != nil,
            isBusy: Self.isBusy(stage) || director.characterStage != nil
        )
        Button {
            if state.isConnected {
                setupPopover.dismiss()
                panel = Self.nextPanel(stage: stage, director: director)
            } else {
                filterPopover?.dismiss()
                setupPopover.toggle(triggerIdentifier: "film.button")
            }
        } label: {
            Label {
                Text(String(localized: "Film"))
            } icon: {
                Image(systemName: state.symbolName)
            }
            .opacity(state.contentOpacity)
        }
        .help(state.helpText)
        .accessibilityIdentifier("film.button")
        .accessibilityValue(state.isConnected ? String(localized: "Connected") : String(localized: "Not connected"))
    }

    static func isBusy(_ stage: FilmStage?) -> Bool {
        switch stage {
        case .preparing, .writing, .drawing, .encoding, .sampling: return true
        default: return false
        }
    }

    /// The panel the button opens once this Mac is linked to a relay.
    static func nextPanel(stage: FilmStage?, director: FilmDirector) -> FilmPanel? {
        if director.characters.waitingForYes { return .characters }
        if director.characterStage != nil { return nil }
        if !director.characters.approved { return .cast }
        if stage == .review { return .script }
        if stage == .sampleReady { return .sample }
        if isBusy(stage) { return nil }
        return .start
    }
}

/// Formatting helpers for `FilmProgressBanner` stage details so packaging
/// progress and paused explanations stay consistent and unit-testable.
enum FilmBannerCopy {
    static func preparingDetail(progress: FilmPackager.PackProgress?, styleName: String) -> String {
        if let progress, progress.total > 0 {
            return String(format: String(localized: "Preparing photos (%lld/%lld)…"), progress.completed, progress.total)
        }
        return String(format: String(localized: "Style: %@ · You'll both be told when it's done; you can close the window"), styleName)
    }

    static func characterPreparingDetail(progress: FilmPackager.PackProgress?) -> String {
        if let progress, progress.total > 0 {
            return String(format: String(localized: "Preparing photos (%lld/%lld)…"), progress.completed, progress.total)
        }
        return String(localized: "About 15 to 25 minutes. You'll both be told when they're ready.")
    }
}

/// The line across the top of the chapter page while a film is on its way:
/// preparing → writing the script → reading it → drawing → putting it
/// together. Also the characters' run, and a run that failed.
struct FilmProgressBanner: View {
    let chapterID: String
    let title: String
    @Binding var panel: FilmPanel?
    var onRetry: () -> Void
    private let director = FilmDirector.shared

    var body: some View {
        let currentStage = director.stage(for: chapterID)
        VStack(alignment: .leading, spacing: 8) {
            if director.characters.waitingForYes {
                banner(symbol: "person.2", title: String(localized: "AI drew your characters"),
                       detail: String(localized: "Have a look before the first film is made."), step: nil) {
                    Button(String(localized: "Look")) { panel = .characters }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("film.banner.characters")
                }
            } else if director.characterStage != nil {
                let packingCharacters = director.packing.contains(FilmDirector.charactersID)
                let pause: FilmRelayStatus.Pause? = (!packingCharacters && director.studio.link?.isOwner == true)
                    ? director.studio.status?.pause
                    : nil
                let charDetail: String = if let pause {
                    FilmStudio.pauseLine(pause)
                } else {
                    FilmBannerCopy.characterPreparingDetail(progress: director.packProgress[FilmDirector.charactersID])
                }
                banner(symbol: "person.2", title: String(localized: "AI is drawing your characters"),
                       detail: charDetail,
                       step: nil) {
                    if packingCharacters {
                        Button(String(localized: "Cancel")) {
                            director.cancelPacking(for: FilmDirector.charactersID)
                        }
                        .accessibilityIdentifier("film.banner.characters.cancel")
                    } else {
                        if let pause, pause.reason != "admin" {
                            Button(String(localized: "Resume")) {
                                Task {
                                    await director.studio.resume()
                                    await director.check()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("film.banner.characters.resume")
                        }
                        Button(String(localized: "Stop Waiting")) {
                            Task { await director.stopWaitingForCharacters() }
                        }
                        .accessibilityIdentifier("film.banner.characters.stop-waiting")
                    }
                }
            }
            if let characterAsk = director.asks[FilmDirector.charactersID] {
                let askTitle: String = String(
                    format: String(localized: "%1$@ wants to make “%2$@” into a film"),
                    FilmDirector.partnerName,
                    characterAsk.title ?? title
                )
                let askDetail: String = String(localized: "Draw the Characters")
                banner(symbol: "person.2", title: askTitle, detail: askDetail, step: nil) {
                    Button(String(localized: "Cancel")) { Task { await director.decline(job: characterAsk.id) } }
                        .accessibilityIdentifier("film.banner.characters.decline")
                    Button(String(localized: "Confirm")) { Task { await director.confirm(job: characterAsk.id) } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("film.banner.characters.confirm")
                }
            }
            if let ask = director.asks[chapterID] {
                let askStyle = FilmStyle.name(ask.style ?? FilmStyle.defaultID)
                let askDetail: String = if director.studio.hasMultipleModels, let model = director.studio.modelLabel(for: ask.model) {
                    String(format: String(localized: "Style: %1$@ · %2$@ · Uses your relay's AI allowance"), askStyle, model)
                } else {
                    String(format: String(localized: "Style: %@ · Uses your relay's AI allowance"), askStyle)
                }
                banner(symbol: "play.rectangle",
                       title: String(format: String(localized: "%1$@ wants to make “%2$@” into a film"), FilmDirector.partnerName, title),
                       detail: askDetail,
                       step: nil) {
                    Button(String(localized: "Cancel")) { Task { await director.decline(job: ask.id) } }
                        .accessibilityIdentifier("film.banner.decline")
                    Button(String(localized: "Confirm")) { Task { await director.confirm(job: ask.id) } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("film.banner.confirm")
                }
            }
            if let stage = currentStage {
                row(stage)
            }
            if let problemEntry = activeProblem {
                let isFailedStage: Bool = if case .failed = currentStage { true } else { false }
                HStack(spacing: 10) {
                    PaperStatus(.problem, problemEntry.message)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("film.problem")
                    Spacer(minLength: 8)
                    Button(String(localized: "Not Now")) {
                        director.clearProblem(for: problemEntry.key)
                    }
                    .accessibilityIdentifier("film.problem.dismiss")
                    if !isFailedStage && problemEntry.key == chapterID {
                        Button(String(localized: "Try Again")) {
                            director.clearProblem(for: chapterID)
                            onRetry()
                        }
                        .accessibilityIdentifier("film.problem.retry")
                    }
                }
            }
        }
    }

    private var activeProblem: (key: String, message: String)? {
        if let message = director.problems[chapterID] {
            return (chapterID, message)
        }
        if let message = director.problems[FilmDirector.charactersID] {
            return (FilmDirector.charactersID, message)
        }
        return nil
    }

    @ViewBuilder
    private func row(_ stage: FilmStage) -> some View {
        let record: FilmChapterRecord? = director.records[chapterID]
        let style: String = FilmStyle.name(record?.style ?? FilmStyle.defaultID)
        let isPacking: Bool = director.packing.contains(chapterID)
        let pause: FilmRelayStatus.Pause? = director.pauseForBanner(chapterID: chapterID)
        switch stage {
        case .preparing:
            let detail: String = if isPacking {
                FilmBannerCopy.preparingDetail(progress: director.packProgress[chapterID], styleName: style)
            } else if let pause {
                FilmStudio.pauseLine(pause)
            } else {
                String(format: String(localized: "Style: %@ · You'll both be told when it's done; you can close the window"), style)
            }
            banner(symbol: "play.rectangle", title: String(format: String(localized: "Making “%@” into a film"), title),
                   detail: detail,
                   step: .preparing) {
                activeRunActions(isPacking: isPacking, pause: pause)
            }
        case .writing:
            let modelName: String? = record?.modelLabel ?? director.studio.effectiveModelLabel
            let writingTitle: String = if let modelName, !modelName.isEmpty {
                String(format: String(localized: "%1$@ is writing the script for “%2$@”"), modelName, title)
            } else {
                String(format: String(localized: "Writing the script for “%@”"), title)
            }
            let detail: String = if let pause {
                FilmStudio.pauseLine(pause)
            } else {
                String(format: String(localized: "Style: %@ · You'll both be told when it's written; you can close the window"), style)
            }
            banner(symbol: "play.rectangle", title: writingTitle,
                   detail: detail,
                   step: .writing) {
                activeRunActions(isPacking: isPacking, pause: pause)
            }
        case .review:
            let script: FilmScript? = director.folder.script(chapterID)
            let seconds: Int = Int((script?.shots.reduce(0) { $0 + $1.seconds } ?? 0).rounded())
            banner(symbol: "text.alignleft", title: String(format: String(localized: "The script for “%@” is ready"), title),
                   detail: String(format: String(localized: "%lld seconds · %lld shots · Read it and change anything before it is drawn"), seconds, script?.shots.count ?? 0),
                   step: .review) {
                Button(String(localized: "Read the Script")) { panel = .script }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("film.banner.script")
            }
        case .drawing(let line):
            let detail: String = if isPacking {
                FilmBannerCopy.preparingDetail(progress: director.packProgress[chapterID], styleName: style)
            } else if let pause {
                FilmStudio.pauseLine(pause)
            } else {
                (line.map { $0 + " · " } ?? "") + String(localized: "You'll both be told when it's done")
            }
            banner(symbol: "play.rectangle", title: String(format: String(localized: "Making “%@” into a film"), title),
                   detail: detail,
                   step: .drawing) {
                activeRunActions(isPacking: isPacking, pause: pause)
            }
        case .encoding:
            let detail: String = if let pause {
                FilmStudio.pauseLine(pause)
            } else {
                String(localized: "Putting it together · You'll both be told when it's done")
            }
            banner(symbol: "play.rectangle", title: String(format: String(localized: "Making “%@” into a film"), title),
                   detail: detail,
                   step: .encoding) {
                activeRunActions(isPacking: isPacking, pause: pause)
            }
        case .failed(let kind):
            let drawing: Bool = kind == .draw || kind == .revise
            banner(symbol: "exclamationmark.triangle", title: String(localized: "This time it didn't work"),
                   detail: drawing && director.folder.script(chapterID) != nil
                       ? String(localized: "The script is kept; try again and it goes on from drawing.") : String(localized: "Try again in a moment."),
                   step: nil) {
                Button(String(localized: "Not Now")) { director.dismiss(chapterID) }
                    .accessibilityIdentifier("film.banner.dismiss")
                Button(String(localized: "Try Again"), action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("film.banner.retry")
            }
        case .sampling:
            let modelName: String? = record?.modelLabel ?? director.studio.effectiveModelLabel
            let samplingTitle: String = if let modelName, !modelName.isEmpty {
                String(format: String(localized: "%1$@ is drawing a sample for “%2$@”"), modelName, title)
            } else {
                String(format: String(localized: "Drawing a sample for “%@”"), title)
            }
            let detail: String = if isPacking {
                FilmBannerCopy.preparingDetail(progress: director.packProgress[chapterID], styleName: style)
            } else if let pause {
                FilmStudio.pauseLine(pause)
            } else {
                String(localized: "A style in your own words · About 5 to 10 minutes; you'll both be told")
            }
            banner(symbol: "paintpalette", title: samplingTitle,
                   detail: detail,
                   step: nil) {
                activeRunActions(isPacking: isPacking, pause: pause)
            }
        case .sampleReady:
            banner(symbol: "paintpalette", title: String(format: String(localized: "The sample for “%@” is ready"), title),
                   detail: String(localized: "See whether it looks the way you wanted before the whole film is made"),
                   step: nil) {
                Button(String(localized: "Look")) { panel = .sample }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("film.banner.sample")
            }
        case .finished, .waitingForYes:
            EmptyView()
        }
    }

    @ViewBuilder
    private func activeRunActions(isPacking: Bool, pause: FilmRelayStatus.Pause?) -> some View {
        if isPacking {
            Button(String(localized: "Cancel")) {
                director.cancelPacking(for: chapterID)
            }
            .accessibilityIdentifier("film.banner.cancel-packing")
        } else {
            if let pause, pause.reason != "admin" {
                Button(String(localized: "Resume")) {
                    Task {
                        await director.studio.resume()
                        await director.check()
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("film.banner.resume")
            }
            Button(String(localized: "Stop Waiting")) {
                Task { await director.stopWaiting(for: chapterID) }
            }
            .accessibilityIdentifier("film.banner.stop-waiting")
        }
    }

    private func banner<Actions: View>(symbol: String, title: String, detail: String, step: FilmStage.Step?,
                                       @ViewBuilder actions: () -> Actions) -> some View {
        PaperBanner(symbol: symbol, title: title, detail: detail) {
            if let step { FilmSteps(current: step) }
            actions()
        }
        .accessibilityIdentifier("film.banner")
    }
}

/// The five steps, the current one lit; in a narrow window only "Step 2 of 5".
struct FilmSteps: View {
    let current: FilmStage.Step

    static func name(_ step: FilmStage.Step) -> String {
        switch step {
        case .preparing: return String(localized: "Preparing")
        case .writing: return String(localized: "Writing the script")
        case .review: return String(localized: "Reading the script")
        case .drawing: return String(localized: "Drawing")
        case .encoding: return String(localized: "Putting it together")
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                ForEach(FilmStage.Step.allCases, id: \.self) { step in
                    if step != .preparing {
                        Rectangle().fill(Paper.rule).frame(width: 14, height: 1)
                    }
                    HStack(spacing: 5) {
                        Circle()
                            .fill(step.rawValue <= current.rawValue ? Paper.accent.opacity(step == current ? 1 : 0.25) : Color.clear)
                            .overlay(Circle().strokeBorder(step.rawValue <= current.rawValue ? Paper.accent : Paper.rule, lineWidth: 1.5))
                            .frame(width: 8, height: 8)
                        Text(Self.name(step))
                            .foregroundStyle(step == current ? Paper.ink : Paper.muted)
                            .fontWeight(step == current ? .medium : .regular)
                    }
                    .fixedSize()
                }
            }
            Text(String(format: String(localized: "Step %lld of %lld"), current.rawValue + 1, FilmStage.Step.allCases.count))
                .foregroundStyle(Paper.muted)
                .fixedSize()
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: String(localized: "Step %lld of %lld"), current.rawValue + 1, FilmStage.Step.allCases.count) + ", " + Self.name(current))
        .accessibilityIdentifier("film.steps")
    }
}

/// Under the chapter's heading once its film is made: the poster (a click
/// plays it), its title, length and style.
struct FilmPosterRow: View {
    let chapterID: String
    let title: String
    @Binding var panel: FilmPanel?
    private let director = FilmDirector.shared

    var body: some View {
        if let film = director.latestFilm(chapterID) {
            let _ = director.revision
            HStack(alignment: .top, spacing: 16) {
                Button {
                    panel = .player
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        poster(film.poster)
                            .frame(width: 256, height: 144)
                            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                        Image(systemName: "play.fill")
                            .font(.title2)
                            .foregroundStyle(Paper.ink)
                            .frame(width: 46, height: 46)
                            .background(.regularMaterial, in: Circle())
                            .frame(width: 256, height: 144)
                    }
                }
                .buttonStyle(.plain)
                .help(String(localized: "Play"))
                .accessibilityLabel(String(localized: "Play"))
                .accessibilityIdentifier("film.poster")
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Film"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                    Text(title)
                        .font(PaperType.heading)
                    Text(details(film.version))
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                }
                .padding(.vertical, 4)
            }
            .paperCard(padding: 10)
        }
    }

    private func details(_ version: FilmChapterRecord.Version) -> String {
        var parts: [String] = []
        if let seconds = version.seconds { parts.append(String(format: String(localized: "%lld seconds"), Int(seconds.rounded()))) }
        parts.append(FilmStyle.name(version.style))
        if let model = version.modelLabel, !model.isEmpty { parts.append(model) }
        parts.append(String(format: String(localized: "Made %@"), version.madeAt.formatted(.dateTime.month().day())))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func poster(_ url: URL) -> some View {
        if let image = ImageDecoding.image(at: url) {
            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
        } else {
            Paper.well
        }
    }
}
