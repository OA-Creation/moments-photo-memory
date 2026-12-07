import MomentsCore
import SwiftUI

// MARK: - Words

/// The judge's reasons and choices, in the person's words.
enum ChapterJudgeText {
    static func roleName(_ role: PlaceRole) -> String {
        switch role {
        case .home: String(localized: "home")
        case .homeTown: String(localized: "your home town")
        case .work, .formerWork: String(localized: "work")
        case .notTrip: String(localized: "a place you named")
        }
    }

    static func reason(_ reason: JudgeReason) -> String {
        switch reason {
        case .allWorkdays: String(localized: "Only workdays")
        case .weekend: String(localized: "Takes in a weekend")
        case let .workScenes(count, total): String(localized: "\(count) of \(total) photos show work")
        case let .leisureScenes(count, total): String(localized: "\(count) of \(total) photos show free time")
        case .workHours: String(localized: "Photos mostly taken in working hours")
        case .freeHours: String(localized: "Photos mostly taken outside working hours")
        case let .farFromBase(km, role): String(localized: "About \(km) km from \(roleName(role))")
        case let .nearBase(km, role): String(localized: "Only \(km) km from \(roleName(role))")
        case .nearHomeTown: String(localized: "Near your home town")
        case .abroad: String(localized: "Abroad")
        case let .longStay(days): String(localized: "A long stay of \(days) days")
        case let .shortVisit(days): String(localized: "Only \(days) days")
        case .fewPhotos: String(localized: "Few photos each day")
        case .manyPhotos: String(localized: "Many photos each day")
        case let .similar(title, kind, start, _):
            String(localized: "Much like “\(title)” (\(start.formatted(.dateTime.month(.abbreviated).year()))), which you called “\(kind.label)”")
        }
    }

    /// Every reason to show, the model's own first.
    static func reasons(_ verdict: ChapterVerdict) -> [String] {
        var lines: [String] = []
        if let line = verdict.modelReason, !line.isEmpty { lines.append(line) }
        lines += verdict.reasons.prefix(5).map(reason)
        return lines
    }

    /// The one reason in the check line.
    static func shortReason(_ verdict: ChapterVerdict) -> String? {
        if let line = verdict.modelReason, !line.isEmpty { return line }
        return verdict.reasons.first.map(reason)
    }

    static func confidence(_ verdict: ChapterVerdict, action: JudgeAction?) -> String {
        if verdict.source == .person { return String(localized: "You decided this.") }
        switch action {
        case .apply: return String(localized: "Sure enough to sort it without asking.")
        case .applyAndCheck: return String(localized: "Fairly sure, so I sorted it and asked once.")
        case .ask, nil: return String(localized: "Not sure, so I'm asking you.")
        }
    }

    static func askLevel(_ level: AskLevel) -> String {
        switch level {
        case .more: String(localized: "Ask more")
        case .balanced: String(localized: "Balanced")
        case .less: String(localized: "Ask less")
        }
    }

    /// "11.06 – 11.09 · Fri to Mon · 460 km from work"
    static func facts(start: Date?, end: Date?, verdict: ChapterVerdict) -> String {
        var parts: [String] = []
        if let start {
            let end = max(end ?? start, start)
            let formatter = DateIntervalFormatter()
            formatter.dateTemplate = "MMMd"
            parts.append(formatter.string(from: start, to: end))
            let first = start.formatted(.dateTime.weekday(.abbreviated))
            let last = end.formatted(.dateTime.weekday(.abbreviated))
            if !Calendar.autoupdatingCurrent.isDate(start, inSameDayAs: end) {
                parts.append(String(localized: "\(first) to \(last)"))
            }
        }
        for reason in verdict.reasons {
            switch reason {
            case let .farFromBase(km, role), let .nearBase(km, role):
                parts.append(String(localized: "\(km) km from \(roleName(role))"))
            default:
                continue
            }
            break
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Banners above the chapters

/// While the judge looks at the chapters. While the service makes every
/// question wait 10 seconds or more (`AIThrottleWatch`), a small line under
/// it says for how long (the 12-06 throttling plan).
struct ChapterJudgeProgressBanner: View {
    let done: Int
    let total: Int
    /// Every question waits until then: the service asked to slow down.
    var waitingUntil: Date?
    /// Down to one question at a time and still refused.
    var refusedAtOneLane = false

    var body: some View {
        if let waitingUntil {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                banner(detail: Self.waitWords(until: waitingUntil, refusedAtOneLane: refusedAtOneLane, now: timeline.date))
            }
        } else {
            banner(detail: nil)
        }
    }

    private func banner(detail: String?) -> some View {
        PaperBanner(symbol: "text.magnifyingglass", title: String(localized: "Looking at what each chapter was… \(done) of \(total)"), detail: detail) {
            ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                .frame(width: 120)
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("chapters.judge.progress")
    }

    /// The small line while the service makes every question wait: nil once
    /// the wait is over. Refused even one at a time, the words a failed
    /// request has for that (`AIFailure.Kind.rateLimited`).
    static func waitWords(until: Date, refusedAtOneLane: Bool, now: Date) -> String? {
        let seconds = Int(until.timeIntervalSince(now).rounded(.up))
        guard seconds > 0 else { return nil }
        if refusedAtOneLane {
            return String(localized: "Too many requests too quickly. Trying again in \(seconds) seconds.")
        }
        return String(localized: "The service asked to slow down. Continuing in \(seconds) seconds.")
    }
}

/// Chapters the judge is not sure about.
struct ChapterQuestionBanner: View {
    let count: Int
    let onLook: () -> Void
    let onLater: () -> Void

    var body: some View {
        PaperBanner(symbol: "questionmark.bubble", title: String(localized: "\(count) chapters I'm not sure about. Can I ask you?")) {
            Button(String(localized: "Take a look"), action: onLook)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("chapters.judge.banner.look")
            Button(String(localized: "Not now"), action: onLater)
                .accessibilityIdentifier("chapters.judge.banner.later")
        }
        .accessibilityIdentifier("chapters.judge.banner")
    }
}

/// Chapters whose kind the AI couldn't judge (12-05 review, item 7): they
/// show the rules' kind meanwhile, and are judged again once the trouble
/// passes. A clock when Moments carries on by itself, a triangle when the
/// person has to change something, as everywhere AI says why.
struct ChapterJudgeMissBanner: View {
    @Environment(\.openSettings) private var openSettings
    let count: Int
    let failure: AIFailure

    var body: some View {
        PaperBanner(symbol: failure.fixesItself ? "clock" : "exclamationmark.triangle", title: title) {
            Button(String(localized: "Go to Settings")) {
                SettingsJump.request(SettingsJump.ai)
                openSettings()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("chapters.judge.missed.settings")
        }
        .accessibilityIdentifier("chapters.judge.missed")
    }

    private var title: String {
        count == 1
            ? String(localized: "AI couldn't judge the kind of 1 chapter (\(failure.shortReason)), so it follows the rules for now. It will be judged again once that's fixed.")
            : String(localized: "AI couldn't judge the kind of \(count) chapters (\(failure.shortReason)), so they follow the rules for now. They will be judged again once that's fixed.")
    }
}

// MARK: - Asking

/// One chapter to ask about.
struct ChapterQuestion: Identifiable {
    let id: String
    /// The city the photos were taken in, if they say.
    let place: String?
    let photos: [MediaItem]
    /// Every photo of the chapter in order, for paging in the large view.
    let photoIDs: [String]
    let facts: String
    let verdict: ChapterVerdict
    /// The guess first, then the other kinds the judge weighed.
    let options: [ChapterKind]
}

/// Where the asking stands: handed back to the page as it changes, so it
/// survives the sheet stepping aside while a photo is open large.
struct ChapterAskProgress: Equatable {
    var index = 0
    var isTyping = false
    var typed = ""
    var typedFailed = false
}

/// The page's copy of the progress. A plain box, not observed: keeping it
/// up to date must not redraw the page on every key typed.
final class ChapterAskProgressBox {
    var value = ChapterAskProgress()
}

/// Asks about the unsure chapters one at a time: what were these days?
/// A click on a photo, or Space, opens it large among all of the chapter's
/// photos; closing it comes back here with nothing lost.
struct ChapterAskSheet: View {
    let questions: [ChapterQuestion]
    /// The answer; false when a typed kind could not be kept.
    let onAnswer: (ChapterQuestion, ChapterKind) -> Bool
    let onLater: (ChapterQuestion) -> Void
    /// Opens a photo of the question in the large view.
    let onOpenPhoto: (ChapterQuestion, String) -> Void
    /// Each change to the progress, for the page to keep.
    let onProgress: (ChapterAskProgress) -> Void
    @Environment(\.dismiss) private var dismiss
    /// The sheet's own state, so it redraws as it changes; it starts from
    /// where the page last saw it.
    @State private var progress: ChapterAskProgress
    @State private var isShowingWhy = false

    init(
        questions: [ChapterQuestion],
        progress: ChapterAskProgress,
        onAnswer: @escaping (ChapterQuestion, ChapterKind) -> Bool,
        onLater: @escaping (ChapterQuestion) -> Void,
        onOpenPhoto: @escaping (ChapterQuestion, String) -> Void,
        onProgress: @escaping (ChapterAskProgress) -> Void
    ) {
        self.questions = questions
        self.onAnswer = onAnswer
        self.onLater = onLater
        self.onOpenPhoto = onOpenPhoto
        self.onProgress = onProgress
        _progress = State(initialValue: progress)
    }

    private var question: ChapterQuestion? { questions.indices.contains(progress.index) ? questions[progress.index] : nil }

    private var title: String {
        guard let question else { return "" }
        return question.place.map { String(localized: "What were these days in \($0)?") } ?? String(localized: "What were these days?")
    }

    var body: some View {
        PaperSheet(title, subtitle: question?.facts) {
            if let question {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 5) {
                        ForEach(Array(question.photos.prefix(4).enumerated()), id: \.element.id) { position, item in
                            ChapterAskPhoto(item: item, position: position) { onOpenPhoto(question, item.id) }
                        }
                    }
                    if progress.isTyping { typing(question) } else { choices(question) }
                    Button(String(localized: "Why ask")) { isShowingWhy = true }
                        .buttonStyle(.link)
                        .font(.callout)
                        .popover(isPresented: $isShowingWhy, arrowEdge: .bottom) {
                            ChapterWhyView(kind: question.verdict.kind, verdict: question.verdict, action: .ask, choices: [], onChange: { _ in })
                        }
                        .accessibilityIdentifier("chapters.ask.why")
                }
            }
        } footer: {
            if let question {
                Text(verbatim: "\(progress.index + 1) / \(questions.count)")
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .accessibilityIdentifier("chapters.ask.counter")
                Button(String(localized: "Not now")) {
                    onLater(question)
                    next()
                }
                .accessibilityIdentifier("chapters.ask.later")
            }
        }
        .frame(width: 440)
        // Space opens the first photo large, as in Finder's Quick Look. A
        // shortcut, not a focusable sheet: that kept clicks from the buttons.
        // While a kind is being typed the space is the field's own.
        .background {
            if let question, let first = question.photos.first {
                Button("") { onOpenPhoto(question, first.id) }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(progress.isTyping)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: progress) { _, value in onProgress(value) }
        // A container: without it the sheet's name replaced its fields' own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapters.ask")
    }

    private func choices(_ question: ChapterQuestion) -> some View {
        // The guess, the next likeliest kinds and ordinary days: three
        // answers and "Other…" in a 2 × 2 grid.
        let guess = question.options.first ?? .trip
        let others = question.options.dropFirst().filter { $0 != .daily && $0 != guess }
        let kinds = guess == .daily ? [guess] + Array(others.prefix(2)) : [guess] + Array(others.prefix(1)) + [.daily]
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(Array(kinds.enumerated()), id: \.element) { position, kind in
                choice(kind.label, isGuess: position == 0, id: kind.key) { answer(question, kind) }
            }
            choice(String(localized: "Other…"), isGuess: false, id: "other") {
                progress.typed = ""
                progress.typedFailed = false
                progress.isTyping = true
            }
        }
    }

    private func choice(_ title: String, isGuess: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fontWeight(isGuess ? .semibold : .regular)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .foregroundStyle(isGuess ? Color.white : Paper.ink)
                .background(isGuess ? Paper.accent : Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chapters.ask.choice.\(id)")
    }

    private func typing(_ question: ChapterQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(String(localized: "A kind, like Project visit"), text: $progress.typed)
                    .textFieldStyle(.paper)
                    .onSubmit { saveTyped(question) }
                    .accessibilityIdentifier("chapters.ask.typed")
                Button(String(localized: "Save")) { saveTyped(question) }
                    .buttonStyle(.borderedProminent)
                    .disabled(ChapterKind.cleanLabel(progress.typed) == nil)
                Button(String(localized: "Back")) { progress.isTyping = false }
                    .accessibilityIdentifier("chapters.ask.back")
            }
            if progress.typedFailed {
                Text(String(localized: "That can't be a kind. Try a few words."))
                    .font(.callout)
                    .foregroundStyle(Paper.accent)
            }
        }
    }

    private func saveTyped(_ question: ChapterQuestion) {
        guard let label = ChapterKind.cleanLabel(progress.typed) else { progress.typedFailed = true; return }
        answer(question, .custom(label))
    }

    private func answer(_ question: ChapterQuestion, _ kind: ChapterKind) {
        guard onAnswer(question, kind) else { progress.typedFailed = true; return }
        next()
    }

    private func next() {
        progress.isTyping = false
        progress.typedFailed = false
        if progress.index + 1 < questions.count { progress.index += 1 } else { dismiss() }
    }
}

/// One of the question's photos: a click opens it large.
private struct ChapterAskPhoto: View {
    let item: MediaItem
    let position: Int
    let onOpen: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            ThumbnailView(item: item, width: 96, height: 76)
                .frame(maxWidth: .infinity)
                .frame(height: 76)
                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                        .fill(Paper.shadow.opacity(isHovering ? 0.08 : 0))
                }
                .contentShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .onHover { isHovering = $0 }
        .help(String(localized: "Open photo"))
        .accessibilityLabel(String(localized: "Open photo"))
        .accessibilityIdentifier("chapters.ask.photo.\(position)")
    }
}

// MARK: - Why, and changing the kind

/// Why the chapter is the kind it is, and the other kinds to pick.
struct ChapterWhyView: View {
    let kind: ChapterKind
    let verdict: ChapterVerdict
    let action: JudgeAction?
    /// The kinds offered to change to; empty to only explain.
    let choices: [ChapterKind]
    let onChange: (ChapterKind) -> Void
    @State private var isTyping = false
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Why “\(kind.label)”"))
                .font(.headline)
                .foregroundStyle(Paper.ink)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(ChapterJudgeText.reasons(verdict), id: \.self) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: "•").foregroundStyle(Paper.muted)
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text(ChapterJudgeText.confidence(verdict, action: action))
                .font(.callout)
                .foregroundStyle(Paper.muted)
            if !choices.isEmpty {
                Text(String(localized: "Change to")).fontWeight(.semibold)
                if isTyping {
                    HStack(spacing: 6) {
                        TextField(String(localized: "A kind, like Project visit"), text: $typed)
                            .textFieldStyle(.paper)
                            .onSubmit(saveTyped)
                        Button(String(localized: "Save"), action: saveTyped)
                            .disabled(ChapterKind.cleanLabel(typed) == nil)
                    }
                } else {
                    ChapterChipRow {
                        ForEach(choices, id: \.self) { choice in
                            chip(choice == .daily ? String(localized: "Daily life, not a chapter") : choice.label) { onChange(choice) }
                        }
                        chip(String(localized: "Another kind…")) { isTyping = true }
                    }
                }
            }
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 20)
        .frame(width: 400, alignment: .leading)
        .background(Paper.raised)
        .accessibilityIdentifier("chapters.why")
    }

    private func chip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .foregroundStyle(Paper.ink)
                .background(Paper.well, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func saveTyped() {
        guard let label = ChapterKind.cleanLabel(typed) else { return }
        onChange(.custom(label))
    }
}

/// Chips that wrap onto the next line.
struct ChapterChipRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ChipFlow(spacing: 6) { content }
    }

    private struct ChipFlow: Layout {
        let spacing: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            arrange(width: proposal.width ?? .infinity, subviews: subviews).size
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let placed = arrange(width: bounds.width, subviews: subviews)
            for (subview, point) in zip(subviews, placed.points) {
                subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
            }
        }

        private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
            var points: [CGPoint] = []
            var x: CGFloat = 0
            var y: CGFloat = 0
            var line: CGFloat = 0
            var widest: CGFloat = 0
            for subview in subviews {
                let size = subview.sizeThatFits(.unspecified)
                if x > 0, x + size.width > width {
                    x = 0
                    y += line + spacing
                    line = 0
                }
                points.append(CGPoint(x: x, y: y))
                x += size.width + spacing
                line = max(line, size.height)
                widest = max(widest, x - spacing)
            }
            return (CGSize(width: widest, height: y + line), points)
        }
    }
}

/// The kind a judged chapter shows on its page; opens why and lets it change.
struct ChapterKindTag: View {
    let kind: ChapterKind
    let verdict: ChapterVerdict
    let action: JudgeAction?
    let choices: [ChapterKind]
    let onChange: (ChapterKind) -> Void
    @State private var isShowingWhy = false

    var body: some View {
        Button { isShowingWhy = true } label: {
            HStack(spacing: 3) {
                Text(kind.label)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
            .foregroundStyle(Paper.ink)
            .background(Paper.well, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Why this kind"))
        .accessibilityLabel(String(localized: "Chapter kind: \(kind.label)"))
        .accessibilityIdentifier("chapters.kind.tag")
        .popover(isPresented: $isShowingWhy, arrowEdge: .bottom) {
            ChapterWhyView(kind: kind, verdict: verdict, action: action, choices: choices) { choice in
                isShowingWhy = false
                onChange(choice)
            }
        }
    }
}

/// The one-line check on a chapter the judge was fairly sure about.
struct ChapterCheckBar: View {
    let kind: ChapterKind
    let verdict: ChapterVerdict
    let choices: [ChapterKind]
    let onRight: () -> Void
    let onChange: (ChapterKind) -> Void
    @State private var isShowingWhy = false
    @State private var isChanging = false

    private var line: String {
        if let reason = ChapterJudgeText.shortReason(verdict) {
            return String(localized: "I sorted this as “\(kind.label)”: \(reason). Right?")
        }
        return String(localized: "I sorted this as “\(kind.label)”. Right?")
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(line)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(String(localized: "Right"), action: onRight)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("chapters.check.right")
            Button(String(localized: "Change to…")) { isChanging = true }
                .accessibilityIdentifier("chapters.check.change")
                .popover(isPresented: $isChanging, arrowEdge: .bottom) {
                    ChapterWhyView(kind: kind, verdict: verdict, action: .applyAndCheck, choices: choices) { choice in
                        isChanging = false
                        onChange(choice)
                    }
                }
            Button(String(localized: "Why")) { isShowingWhy = true }
                .buttonStyle(.link)
                .accessibilityIdentifier("chapters.check.why")
                .popover(isPresented: $isShowingWhy, arrowEdge: .bottom) {
                    ChapterWhyView(kind: kind, verdict: verdict, action: .applyAndCheck, choices: [], onChange: { _ in })
                }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .paperCard(padding: 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapters.check")
    }
}

// MARK: - Settings

struct ChapterJudgeSettingsSection: View {
    @State private var book = ChapterJudgeStore.book()
    /// Read when Settings shows, and again when the AI choice changes.
    @State private var engine = ChapterJudgeEngine.current()
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var aiEngine = AISettings.defaultEngine.rawValue
    @AppStorage(AISettings.modelKey, store: AISettings.store) private var aiModel = ""
    @AppStorage(AISettings.providerKey, store: AISettings.store) private var aiProvider = ""
    @AppStorage(AISettings.baseURLKey, store: AISettings.store) private var aiBaseURL = ""

    private var modelStatus: String {
        switch engine {
        case .onDevice: String(localized: "On this Mac · ready")
        case .cloud: String(localized: "Your cloud model")
        case .rules: String(localized: "No model · rules only")
        }
    }

    var body: some View {
        Group {
            Section {
                Toggle(isOn: Binding(get: { book.enabled }, set: { value in change { $0.enabled = value } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Sort chapters by kind on their own"))
                        Text(String(localized: "Chooses from the built-in kinds and the ones you typed."))
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                    }
                }
                .accessibilityIdentifier("settings.judge.enabled")
                LabeledContent(String(localized: "Model")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(modelStatus)
                        Text(String(localized: "Uses the same model as AI above."))
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                    }
                }
                Picker(String(localized: "When unsure"), selection: Binding(get: { book.askLevel }, set: { value in change { $0.askLevel = value } })) {
                    ForEach(AskLevel.allCases, id: \.self) { level in
                        Text(ChapterJudgeText.askLevel(level)).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!book.enabled)
                .accessibilityIdentifier("settings.judge.ask")
            } header: {
                Text(String(localized: "Chapter kinds"))
            }
            Section {
                if book.examples.isEmpty {
                    Text(String(localized: "Nothing learned yet."))
                        .foregroundStyle(Paper.muted)
                }
                ForEach(book.examples) { example in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(example.title) → \(example.kind.label)")
                            Text(verbatim: [
                                DateIntervalFormatter.chapterDays.string(from: example.evidence.start, to: max(example.evidence.end, example.evidence.start)),
                                example.corrected ? String(localized: "You changed it") : String(localized: "You confirmed it"),
                            ].joined(separator: " · "))
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                            .monospacedDigit()
                        }
                        Spacer()
                        Button(String(localized: "Delete")) { change { $0.forgetExample(example.id) } }
                            .accessibilityIdentifier("settings.judge.forget")
                    }
                }
            } header: {
                Text(String(localized: "Learned (\(book.examples.count))"))
            } footer: {
                Text(String(localized: "For each chapter only a short text is kept: its dates, weekdays and times, how many photos it has, how far it was from home, work or home town and whether it was abroad, roughly what the photos show, the city and the chapter's title. No photos. With the on-device model nothing leaves this Mac. With a cloud model only that text is sent, together with a few of your earlier answers written the same way and the kinds you named yourself, without photos or coordinates, and without the names of your home, work or home town. Deleting an entry leaves your chapters as they are; it is only no longer used."))
                    .foregroundStyle(Paper.muted)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
            guard note.object as? String == ChapterJudgeStore.key else { return }
            book = ChapterJudgeStore.book()
        }
        .task(id: "\(aiEnabled)|\(aiEngine)|\(aiModel)|\(aiProvider)|\(aiBaseURL)") {
            // Read a moment later, once the AI settings above have saved.
            try? await Task.sleep(for: .milliseconds(300))
            engine = ChapterJudgeEngine.current()
        }
        // The key lives in the keychain, outside the settings above: read
        // again once it is saved, and when the setup is found working.
        .onReceive(NotificationCenter.default.publisher(for: .aiKeySaved)) { _ in
            engine = ChapterJudgeEngine.current()
        }
        .onReceive(NotificationCenter.default.publisher(for: .aiSetupWorks)) { _ in
            engine = ChapterJudgeEngine.current()
        }
    }

    private func change(_ edit: (inout ChapterJudgeBook) -> Void) {
        book = ChapterJudgeStore.change(edit)
    }
}

extension DateIntervalFormatter {
    /// "Jun 3 – 4, 2026"
    static let chapterDays: DateIntervalFormatter = {
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}
