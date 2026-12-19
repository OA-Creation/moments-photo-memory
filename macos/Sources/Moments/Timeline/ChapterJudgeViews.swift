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

    /// What the notice adds once "Other…" remembered the chapter's place.
    static func rememberedPlace(_ name: String, as role: PlaceRole) -> String {
        switch role {
        case .work: String(localized: "\(name) is now your work site.", table: "MainWindow")
        case .home: String(localized: "\(name) is now your home.", table: "MainWindow")
        default: String(localized: "Visits to \(name) are no trip from now on.")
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

    /// "November 6 – 9, 2026 · Fri to Mon · 460 km from work": the chapter's
    /// days as its card counts and writes them (see `ChapterDays` and
    /// `ChapterDateRange`).
    static func facts(days: ChapterDays?, verdict: ChapterVerdict) -> String {
        var parts: [String] = []
        if let days {
            parts.append(ChapterDateRange.text(days, locale: .autoupdatingCurrent))
            if days.count > 1 {
                let first = days.first.formatted(.dateTime.weekday(.abbreviated))
                let last = days.last.formatted(.dateTime.weekday(.abbreviated))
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
    /// Under "Other…": the usual place the chapter's place was said to be.
    var usualRole: PlaceRole?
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
    /// "Other…" › the place is one of the person's usual places, with the
    /// role chosen (owner, 2026-12-19, option A).
    let onUsualPlace: (ChapterQuestion, PlaceRole) -> Bool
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
        onUsualPlace: @escaping (ChapterQuestion, PlaceRole) -> Bool,
        onLater: @escaping (ChapterQuestion) -> Void,
        onOpenPhoto: @escaping (ChapterQuestion, String) -> Void,
        onProgress: @escaping (ChapterAskProgress) -> Void
    ) {
        self.questions = questions
        self.onAnswer = onAnswer
        self.onUsualPlace = onUsualPlace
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
                    if progress.isTyping { other(question) } else { choices(question) }
                    Button(String(localized: "Why ask")) { isShowingWhy = true }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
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
                    .rollingDigits(progress.index + 1)
                    .accessibilityIdentifier("chapters.ask.counter")
                if progress.isTyping {
                    Button(String(localized: "Back")) { progress.isTyping = false }
                        .accessibilityIdentifier("chapters.ask.back")
                    Button(String(localized: "Save")) { saveOther(question) }
                        .buttonStyle(.borderedProminent)
                        .disabled(progress.usualRole == nil && ChapterKind.cleanLabel(progress.typed) == nil)
                        .accessibilityIdentifier("chapters.ask.save")
                } else {
                    Button(String(localized: "Not now")) {
                        onLater(question)
                        next()
                    }
                    .accessibilityIdentifier("chapters.ask.later")
                }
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
        let kinds = shownKinds(question)
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(Array(kinds.enumerated()), id: \.element) { position, kind in
                choice(kind.label, isGuess: position == 0, id: kind.key) { answer(question, kind) }
            }
            choice(String(localized: "Other…"), isGuess: false, id: "other") {
                progress.typed = ""
                progress.typedFailed = false
                progress.usualRole = nil
                progress.isTyping = true
            }
        }
    }

    /// The guess, the next likeliest kinds and ordinary days.
    private func shownKinds(_ question: ChapterQuestion) -> [ChapterKind] {
        let guess = question.options.first ?? .trip
        let others = question.options.dropFirst().filter { $0 != .daily && $0 != guess }
        return guess == .daily ? [guess] + Array(others.prefix(2)) : [guess] + Array(others.prefix(1)) + [.daily]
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

    /// "Other…": first whether the place is one of the person's usual
    /// places, then every other kind and a field for one of their own.
    private func other(_ question: ChapterQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let place = question.place {
                Text(String(localized: "\(place) is one of your usual places", table: "MainWindow"))
                    .fontWeight(.semibold)
                ForEach(UsualPlaceAnswer.roles, id: \.self) { role in usualPlace(role) }
                Rectangle().fill(Paper.line).frame(height: 1).padding(.vertical, 8)
                Text(String(localized: "Or, these days were", table: "MainWindow"))
                    .fontWeight(.semibold)
            }
            let more = moreKinds(question)
            if !more.isEmpty {
                ChapterChipRow {
                    ForEach(more, id: \.self) { kind in
                        Button { answer(question, kind) } label: {
                            Label {
                                Text(kind.label)
                            } icon: {
                                if kind.customLabel != nil { Image(systemName: "tag") }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .foregroundStyle(Paper.ink)
                            .background(Paper.well, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chapters.ask.more.\(kind.key)")
                    }
                }
            }
            TextField(String(localized: "A kind, like Project visit"), text: $progress.typed)
                .textFieldStyle(.paper)
                .onSubmit { saveOther(question) }
                .onChange(of: progress.typed) { _, typed in
                    if !typed.isEmpty { progress.usualRole = nil }
                }
                .accessibilityIdentifier("chapters.ask.typed")
            if progress.typedFailed {
                Text(String(localized: "That can't be a kind. Try a few words."))
                    .font(.callout)
                    .foregroundStyle(Paper.accent)
            }
            if question.place != nil {
                Text(verbatim: String(localized: "Listed in Settings › Your places, where you can remove it.")
                    + " " + String(localized: "Earlier chapters stay as they are.", table: "MainWindow"))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// One role the place can have, as Settings › Your places says it.
    private func usualPlace(_ role: PlaceRole) -> some View {
        let isOn = progress.usualRole == role
        return Button {
            progress.usualRole = role
            progress.typed = ""
            progress.typedFailed = false
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: isOn ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isOn ? Paper.accent : Paper.muted)
                Image(systemName: role.symbol)
                    .foregroundStyle(Paper.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(role.label).foregroundStyle(Paper.ink)
                    Text(role.meaning).font(.callout).foregroundStyle(Paper.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                    .strokeBorder(isOn ? Paper.accent : Color.clear, lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("chapters.ask.usual.\(role.rawValue)")
    }

    /// The kinds the four choices left out: the built-in ones and the
    /// person's own, never ordinary days (a choice of its own).
    private func moreKinds(_ question: ChapterQuestion) -> [ChapterKind] {
        let shown = Set(shownKinds(question))
        var kinds: [ChapterKind] = []
        for kind in ChapterKind.builtIn + question.options where kind != .daily && !shown.contains(kind) && !kinds.contains(kind) {
            kinds.append(kind)
        }
        return kinds
    }

    private func saveOther(_ question: ChapterQuestion) {
        if let role = progress.usualRole {
            guard onUsualPlace(question, role) else { progress.typedFailed = true; return }
            return next()
        }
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
        progress.usualRole = nil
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
                .foregroundStyle(Paper.accent)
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

/// Presentation rules for the slimmed Mac `Chapter kinds` settings section:
/// no redundant read-only Model echo row, no confidence hyperparameter picker
/// (always `.balanced` by default), and learned examples collapsed behind a
/// compact `Manage…` sheet once present.
enum ChapterJudgeSettingsPresentation {
    static let defaultAskLevel: AskLevel = .balanced

    static func showsManageButton(exampleCount: Int) -> Bool {
        exampleCount > 0
    }
}

struct ChapterJudgeSettingsSection: View {
    @State private var book = ChapterJudgeStore.book()
    @State private var showingLearned = false

    var body: some View {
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
            HStack(spacing: 10) {
                Text(String(localized: "Learned (\(book.examples.count))"))
                    .foregroundStyle(Paper.ink)
                    .monospacedDigit()
                Spacer()
                if ChapterJudgeSettingsPresentation.showsManageButton(exampleCount: book.examples.count) {
                    Button(String(localized: "Manage…")) { showingLearned = true }
                        .accessibilityIdentifier("settings.judge.manage")
                } else {
                    Text(String(localized: "Nothing learned yet."))
                        .foregroundStyle(Paper.muted)
                }
            }
            .accessibilityIdentifier("settings.judge.learned")
            .sheet(isPresented: $showingLearned) {
                ChapterJudgeLearnedSheet(
                    examples: book.examples,
                    onForget: { id in change { $0.forgetExample(id) } }
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .libraryDecisionChanged)) { note in
                guard note.object as? String == ChapterJudgeStore.key else { return }
                book = ChapterJudgeStore.book()
            }
        } header: {
            Text(String(localized: "Chapter kinds"))
        }
    }

    private func change(_ edit: (inout ChapterJudgeBook) -> Void) {
        book = ChapterJudgeStore.change(edit)
    }
}

/// Bounded sheet for reviewing and removing learned chapter-kind examples so
/// dozens of learned entries never bloat the Settings window.
private struct ChapterJudgeLearnedSheet: View {
    let examples: [JudgeExample]
    let onForget: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PaperSheet(
            String(localized: "Learned (\(examples.count))"),
            subtitle: String(localized: "Deleting an entry leaves your chapters as they are; it is only no longer used.")
        ) {
            if examples.isEmpty {
                Text(String(localized: "Nothing learned yet."))
                    .foregroundStyle(Paper.muted)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(examples) { example in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: "\(example.title) → \(example.kind.label)")
                                        .foregroundStyle(Paper.ink)
                                    Text(verbatim: [
                                        ChapterDateRange.text(from: example.evidence.start, to: example.evidence.end, locale: .autoupdatingCurrent, calendar: .current),
                                        example.corrected ? String(localized: "You changed it") : String(localized: "You confirmed it"),
                                    ].joined(separator: " · "))
                                    .font(.callout)
                                    .foregroundStyle(Paper.muted)
                                    .monospacedDigit()
                                }
                                Spacer(minLength: 8)
                                Button(String(localized: "Delete")) { onForget(example.id) }
                                    .accessibilityIdentifier("settings.judge.forget")
                            }
                            if example.id != examples.last?.id {
                                Divider()
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 200, maxHeight: 360)
            }
        } footer: {
            Button(String(localized: "Done")) { dismiss() }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("settings.judge.learned.done")
        }
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.judge.learned.sheet")
    }
}
