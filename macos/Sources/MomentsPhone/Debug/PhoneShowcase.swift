#if DEBUG
import MomentsCore
import SwiftUI
import UIKit

/// Debug builds only: every piece of the iPhone's design on one page, in the
/// appearance and text size the phone is set to, to check the design base by
/// eye and to take its screenshots. It is asked for with
/// `-MomentsPhoneShowcase`, optionally followed by a section's name
/// (`colours`, `type`, `glass`, `controls`, `cards`, `plane`, `sheet`) to show
/// only that section; start-up (`MomentsPhoneApp`) shows it in place of
/// the tabs when `isRequested` says so. Nothing here is real data: the
/// photos and faces are drawn from the palette.
struct PhoneShowcase: View {
    enum Section: String, CaseIterable, Identifiable {
        case colours
        case type
        case glass
        case controls
        case cards
        case plane
        case quickSend = "quick-send"
        case autoPreselect = "auto-preselect"
        case recipientSheet = "recipient-sheet"
        case circleSheet = "circle-sheet"
        case sheet

        var id: String { rawValue }
    }

    /// Whether this launch asked for the showcase.
    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument)
    }

    private static let argument = "-MomentsPhoneShowcase"

    /// The one section this launch asked for, if it named one.
    private static var requestedSection: Section? {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count else { return nil }
        return Section(rawValue: arguments[index + 1])
    }

    private let sections: [Section] = PhoneShowcase.requestedSection.map { (section: Section) in [section] } ?? Section.allCases
    @State private var showsSheet = false
    @State private var showcaseRecipientState = DailyQuickSendState(
        hasPartnerShare: true,
        circles: [
            DailyRecipientOption(recipient: .circle(id: "friends"), name: "Close Friends", kind: .group, memberCount: 3, avatarInitials: ["J", "M"], lastSentAt: .now),
            DailyRecipientOption(recipient: .circle(id: "family"), name: "Family", kind: .group, memberCount: 3, avatarInitials: ["M", "D"])
        ],
        coupleOption: DailyRecipientOption(recipient: .couple, name: String(localized: "Us", table: "Recent"), kind: .couple, memberCount: 2, avatarInitials: ["M", "L"])
    )

    var body: some View {
        TabView {
            Tab("Recent", systemImage: "clock") {
                page
            }
            Tab("Chapters", systemImage: "book.closed") {
                Paper.canvas.ignoresSafeArea()
            }
            Tab("People", systemImage: "person.2") {
                Paper.canvas.ignoresSafeArea()
            }
        }
        .phoneTabBar()
        .sheet(isPresented: $showsSheet) {
            if sections == [.recipientSheet] {
                RecipientPickerSheet(
                    state: $showcaseRecipientState,
                    audience: .bothOfUs,
                    avatarsByRecipient: [.couple: [SyntheticFace.image(0), SyntheticFace.image(1)], .circle(id: "friends"): [SyntheticFace.image(2), SyntheticFace.image(1)]],
                    onCreateCircle: {}, onShareExternalCard: {}, onConfirm: { showsSheet = false }, onClose: { showsSheet = false }
                )
                .presentationDetents([.medium, .large])
            } else if sections == [.circleSheet] {
                CircleManageSheet(
                    mode: .create(sendAfterCreating: true), circles: [],
                    onCreate: { PhoneDailyCircleInfo(id: "new", name: $0, kind: .group, iconGlyph: "", isOwnedByMe: true, members: [], lastSentAt: nil) },
                    onInvite: { _ in }, onRemoveMember: { _, _ in }, onLeave: { _ in }, onDissolve: { _ in }, onClose: { showsSheet = false }
                )
                .presentationDetents([.medium, .large])
            } else {
                ShowcaseSheet(close: { showsSheet = false })
                    .presentationDetents([.medium, .large])
            }
        }
        .task {
            if sections == [.sheet] || sections == [.recipientSheet] || sections == [.circleSheet] { showsSheet = true }
        }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                ForEach(sections) { (section: Section) in
                    view(for: section)
                }
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
            .padding(.top, 16)
            .padding(.bottom, 48)
        }
        .background(Paper.canvas.ignoresSafeArea())
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
    }

    @ViewBuilder
    private func view(for section: Section) -> some View {
        switch section {
        case .colours: ShowcaseColours()
        case .type: ShowcaseType()
        case .glass: ShowcaseGlass()
        case .controls: ShowcaseControls()
        case .cards: ShowcaseCards()
        case .plane: ShowcasePlane()
        case .quickSend: ShowcaseQuickSend()
        case .autoPreselect: ShowcaseAutoPreselect()
        case .recipientSheet, .circleSheet: ShowcaseQuickSend()
        case .sheet: ShowcaseHeading(title: "Sheet", note: "PhoneNavigationSheet, PhoneSheetPage, phoneGroup") {
            PhoneActionButton("Settings", kind: .plain, size: .small) { showsSheet = true }
        }
        }
    }
}

// MARK: - Sections

/// A section's name and the pieces it shows, in words nobody but the
/// developer reads.
private struct ShowcaseHeading<Content: View>: View {
    let title: String
    let note: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(PaperType.hero)
                Text(verbatim: note)
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
            }
            .padding(.horizontal, PhoneMetrics.textInset - PhoneMetrics.screenInset)
            content
        }
    }
}

private struct ShowcaseColours: View {
    private struct Swatch {
        let name: String
        let colour: Color
    }

    private let colours: [Swatch] = [
        Swatch(name: "canvas", colour: Paper.canvas), Swatch(name: "raised", colour: Paper.raised),
        Swatch(name: "well", colour: Paper.well), Swatch(name: "wellHover", colour: Paper.wellHover),
        Swatch(name: "ink", colour: Paper.ink), Swatch(name: "muted", colour: Paper.muted),
        Swatch(name: "accent", colour: Paper.accent), Swatch(name: "partner", colour: Paper.partner),
        Swatch(name: "positive", colour: Paper.positive), Swatch(name: "printPaper", colour: Paper.printPaper),
        Swatch(name: "line", colour: Paper.line), Swatch(name: "rule", colour: Paper.rule),
        Swatch(name: "shadow", colour: Paper.shadow), Swatch(name: "sidebar", colour: Paper.sidebar),
    ]

    var body: some View {
        ShowcaseHeading(title: "Colours", note: "Paper: one value by day, one at night") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(0..<(colours.count / 2), id: \.self) { (row: Int) in
                    GridRow {
                        swatch(colours[row * 2])
                        swatch(colours[row * 2 + 1])
                    }
                }
            }
            .phoneCard()
        }
    }

    private func swatch(_ entry: Swatch) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
                .fill(entry.colour)
                .frame(width: 44, height: 44)
                .shadow(color: Paper.shadow.opacity(0.18), radius: 2, y: 1)
            Text(verbatim: entry.name)
                .font(.subheadline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ShowcaseType: View {
    private struct Tier {
        let name: String
        let font: Font
        let sample: String
    }

    private let tiers: [Tier] = [
        Tier(name: "PaperType.hero", font: PaperType.hero, sample: "海边的那一天"),
        Tier(name: "PaperType.title", font: PaperType.title, sample: "Kyoto in autumn"),
        Tier(name: "PaperType.heading", font: PaperType.heading, sample: "这段日子的周围"),
        Tier(name: "PaperType.numeral", font: PaperType.numeral, sample: "12"),
        Tier(name: "PaperType.memory", font: PaperType.memory, sample: "我们在桥上等日落，风很大，你把围巾分了我一半。"),
        Tier(name: "PaperType.comment", font: PaperType.comment, sample: "那天的风我还记得。"),
        Tier(name: ".headline", font: Font.headline, sample: "Around this trip"),
        Tier(name: ".body", font: Font.body, sample: "Body text, rows"),
        Tier(name: ".callout", font: Font.callout, sample: "Callout, explanations"),
        Tier(name: ".subheadline", font: Font.subheadline, sample: "Subheadline, buttons"),
        Tier(name: ".footnote", font: Font.footnote, sample: "Footnote, group titles"),
        Tier(name: ".caption", font: Font.caption, sample: "Nov 3 – 7 · 86 photos"),
        Tier(name: ".caption2", font: Font.caption2, sample: "Small badges"),
    ]

    var body: some View {
        ShowcaseHeading(title: "Type", note: "PaperType and the system's text styles; all follow the text size setting") {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(tiers, id: \.name) { (tier: Tier) in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: tier.sample)
                            .font(tier.font)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: tier.name)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .phoneCard()
        }
    }
}

private struct ShowcaseGlass: View {
    var body: some View {
        ShowcaseHeading(title: "Glass on a photo", note: "PhoneGlassButton, PhoneGlassChip, phoneGlassPanel") {
            ZStack {
                SyntheticPhoto(bright: true)
                VStack(spacing: 12) {
                    GlassEffectContainer(spacing: 12) {
                        HStack(spacing: 10) {
                            PhoneGlassButton("Back", symbol: "chevron.left", glass: .onPhoto, iconOnly: true) { }
                            Spacer(minLength: 0)
                            PhoneGlassButton("Favorite", symbol: "heart", glass: .onPhoto, iconOnly: true) { }
                            PhoneGlassButton("Share", symbol: "square.and.arrow.up", glass: .onPhoto, iconOnly: true) { }
                        }
                    }
                    HStack(spacing: 6) {
                        PhoneGlassChip("Shared", glass: .onPhoto) {
                            ShowcaseFaces(size: .inline)
                        }
                        PhoneGlassChip("Places", symbol: "mappin", glass: .onPhoto)
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "我们在桥上等日落，风很大。")
                            .font(PaperType.memory)
                        Text(verbatim: "phoneGlassPanel()")
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                    .phoneGlassPanel()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "读长一点的字时，底更实一些。")
                            .font(PaperType.memory)
                        Text(verbatim: "phoneGlassPanel(solid: true)")
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                    .phoneGlassPanel(solid: true)
                }
                .padding(12)
            }
            .frame(height: 560)
            .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
        }
    }
}

private struct ShowcaseControls: View {
    var body: some View {
        ShowcaseHeading(title: "Controls on paper", note: "PhoneGlassButton, PhoneGlassChip, PhoneActionButton, PhoneNotice, PaperStatus, PaperEmptyState") {
            VStack(alignment: .leading, spacing: 16) {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) { }
                        PhoneGlassButton("Filter", symbol: "line.3.horizontal.decrease") { }
                        Spacer(minLength: 0)
                        PhoneGlassButton("Done", glass: .prominent) { }
                    }
                }
                HStack(spacing: 6) {
                    PhoneGlassChip("Not written yet", symbol: "pencil")
                    PhoneGlassChip("Shared", size: .small)
                }
                PhoneNotice("No connection", symbol: "wifi.slash", message: Text("Waiting for the first sync")) {
                    PhoneActionButton("Try again", size: .small) { }
                    PhoneActionButton("No thanks", kind: .plain, size: .small) { }
                }
                PhoneActionButton("Save") { }
                VStack(alignment: .leading, spacing: 8) {
                    PaperStatus(.problem, String(localized: "No connection"))
                    PaperStatus(.done, String(localized: "Saved"))
                    PaperStatus(.waiting, String(localized: "Waiting for the first sync"))
                }
                .font(.subheadline)
                PaperEmptyState(symbol: "book.closed", title: String(localized: "No chapters yet"))
                    .frame(height: 200)
            }
        }
    }
}

private struct ShowcaseCards: View {
    var body: some View {
        ShowcaseHeading(title: "Cards and people", note: "phoneCard, PhoneAvatar, writerDot, WaitingIndicator") {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    SyntheticPhoto(bright: true)
                        .frame(height: 170)
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            PhoneGlassChip("Shared", size: .small) {
                                ShowcaseFaces(size: .inline)
                            }
                            .padding(12)
                        }
                    Text(verbatim: "京都 · 秋天")
                        .font(PaperType.title)
                    Text(verbatim: "11 月 3 日 – 7 日 · 86 张")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
                .phoneCard(padding: 12)

                HStack(alignment: .bottom, spacing: 12) {
                    ForEach([PhoneAvatar.Size.inline, .chip, .row, .strip], id: \.self) { (size: PhoneAvatar.Size) in
                        PhoneAvatar(face: SyntheticFace.image(1), size: size)
                    }
                    PhoneAvatar(face: nil, size: .strip)
                    PhoneAvatar(face: SyntheticFace.image(0), size: .strip, selected: true)
                }
                HStack(alignment: .bottom, spacing: 12) {
                    PhoneAvatar(face: SyntheticFace.image(2), size: .grid)
                    PhoneAvatar(face: SyntheticFace.image(0), size: .header)
                }

                HStack(spacing: 6) {
                    ForEach([PhoneWriters.me, .partner, .both], id: \.self) { (writers: PhoneWriters) in
                        SyntheticPhoto(bright: writers != .partner)
                            .frame(height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                            .writerDot(writers)
                    }
                }

                HStack(spacing: 12) {
                    WaitingIndicator()
                    WaitingIndicator(explanation: String(localized: "Loading"))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
            }
        }
    }
}

private struct ShowcasePlane: View {
    @State private var plays = 0

    var body: some View {
        ShowcaseHeading(title: "Paper plane", note: "PaperPlaneMark; PhonePaperPlaneSent on a bright and a dark photo, held at its landing; a light tap when it plays") {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Spacer(minLength: 0)
                    PaperPlaneMark(side: 96)
                    Spacer(minLength: 0)
                }
                ForEach([true, false], id: \.self) { (bright: Bool) in
                    SyntheticPhoto(bright: bright)
                        .frame(height: 220)
                        .overlay {
                            if plays == 0 {
                                PhonePaperPlaneFrame(time: PaperPlaneIntro.duration, brightness: bright ? 0.8 : 0.2)
                            }
                            PhonePaperPlaneSent(trigger: plays, brightness: bright ? 0.8 : 0.2)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
                }
                PhoneActionButton("Try again", size: .small) { plays += 1 }
                    .phoneFeedback(.memorySent, trigger: plays)
            }
        }
    }
}

/// The sheet the showcase opens: the native navigation shell, toolbar buttons,
/// and a group of rows.
private struct ShowcaseSheet: View {
    let close: () -> Void
    @State private var favoritesOnly = true

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 0) {
                        Toggle("Favorites only", isOn: $favoritesOnly)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        Divider()
                            .padding(.leading, 16)
                        Text("Sharing")
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        Divider()
                            .padding(.leading, 16)
                        Text("Backups")
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                    .phoneGroup()
                    PhoneActionButton("Done") { close() }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { close() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { close() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Made-up pictures

/// Two faces side by side in a chip.
private struct ShowcaseFaces: View {
    let size: PhoneAvatar.Size

    var body: some View {
        HStack(spacing: -6) {
            PhoneAvatar(face: SyntheticFace.image(0), size: size)
            PhoneAvatar(face: SyntheticFace.image(1), size: size)
        }
    }
}

/// A made-up photo drawn from the palette, so no real photo goes into the
/// app's code: a sunny paper-toned scene, or the same scene at night.
private struct SyntheticPhoto: View {
    let bright: Bool

    var body: some View {
        GeometryReader { (proxy: GeometryProxy) in
            let width: CGFloat = proxy.size.width
            let height: CGFloat = proxy.size.height
            ZStack {
                // Opaque underneath, so a photo looks the same on a day and a night page.
                Paper.canvas
                LinearGradient(
                    colors: [Paper.canvas, Paper.accent.opacity(0.45), Paper.partner.opacity(0.6)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Circle()
                    .fill(Paper.printPaper)
                    .frame(width: width * 0.2, height: width * 0.2)
                    .position(x: width * 0.74, y: height * 0.22)
                Ellipse()
                    .fill(Paper.positive.opacity(0.85))
                    .frame(width: width * 1.4, height: height * 0.5)
                    .position(x: width * 0.3, y: height * 0.96)
                Ellipse()
                    .fill(Paper.shadow.opacity(0.5))
                    .frame(width: width * 1.2, height: height * 0.42)
                    .position(x: width * 0.92, y: height * 1.04)
            }
        }
        .environment(\.colorScheme, bright ? .light : .dark)
        .clipped()
    }
}

/// A made-up face: a head and shoulders in paper on a palette colour.
private enum SyntheticFace {
    static func image(_ index: Int) -> Image {
        let backgrounds: [Color] = [Paper.accent, Paper.partner, Paper.positive]
        let side: CGFloat = 96
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let picture: UIImage = renderer.image { (context: UIGraphicsImageRendererContext) in
            UIColor(backgrounds[index % backgrounds.count]).setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            UIColor(Paper.printPaper).withAlphaComponent(0.85).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: side * 0.31, y: side * 0.18, width: side * 0.38, height: side * 0.42))
            context.cgContext.fillEllipse(in: CGRect(x: side * 0.14, y: side * 0.64, width: side * 0.72, height: side * 0.62))
        }
        return Image(uiImage: picture)
    }
}

private struct ShowcaseQuickSend: View {
    private var couple: DailyRecipientOption {
        DailyRecipientOption(recipient: .couple, name: String(localized: "Us", table: "Recent"), kind: .couple, memberCount: 2, avatarInitials: ["M", "L"])
    }
    private var friends: DailyRecipientOption {
        DailyRecipientOption(recipient: .circle(id: "friends"), name: "Close Friends", kind: .group, memberCount: 3, avatarInitials: ["J", "A"])
    }
    private var avatars: [DailyRecipient: [Image]] {
        [
            .couple: [SyntheticFace.image(0), SyntheticFace.image(1)],
            .circle(id: "friends"): [SyntheticFace.image(2), SyntheticFace.image(1)]
        ]
    }

    var body: some View {
        ShowcaseHeading(title: "Quick send", note: "RecipientSendControl, UndoSendBanner, FailedSendNotice") {
            VStack(spacing: 16) {
                photoStrip {
                    RecipientSendControl(mode: .single(couple), audience: .onlyMe, avatarsByRecipient: avatars, onOpenPicker: {}, onSend: {})
                }
                photoStrip {
                    RecipientSendControl(mode: .multiple([couple, friends]), audience: .onlyMe, avatarsByRecipient: avatars, onOpenPicker: {}, onSend: {})
                }
                photoStrip {
                    RecipientSendControl(mode: .autoPreselectChips([couple, friends]), audience: .onlyMe, avatarsByRecipient: avatars, onOpenPicker: {}, onSend: {})
                }
                photoStrip {
                    RecipientSendControl(mode: .onlyMe, audience: .onlyMe, avatarsByRecipient: avatars, onOpenPicker: {}, onSend: {})
                }
                photoStrip {
                    RecipientSendControl(mode: .onlyMe, audience: .bothOfUs, avatarsByRecipient: avatars, onOpenPicker: {}, onSend: {})
                }
                UndoSendBanner(
                    state: UndoSendBannerState(
                        draftID: "demo",
                        recipientNames: [couple.name],
                        avatarInitials: ["M", "L"],
                        remainingSeconds: 3.4,
                        progress: 0.68
                    ),
                    avatars: [SyntheticFace.image(0), SyntheticFace.image(1)],
                    onUndo: {}
                )
                FailedSendNotice(words: "Fresh coffee downstairs", onSendAgain: {}, onClose: {})
            }
        }
    }

    private func photoStrip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .trailing) {
            SyntheticPhoto(bright: false)
                .frame(height: 68)
                .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
            content()
                .padding(.trailing, 12)
        }
    }
}

private struct ShowcaseAutoPreselect: View {
    private var couple: DailyRecipientOption {
        DailyRecipientOption(recipient: .couple, name: String(localized: "Us", table: "Recent"), kind: .couple, memberCount: 2, avatarInitials: ["M", "S"])
    }
    private var friends: DailyRecipientOption {
        DailyRecipientOption(recipient: .circle(id: "friends"), name: "Close Friends", kind: .group, memberCount: 3, avatarInitials: ["J", "A"])
    }
    private var avatars: [DailyRecipient: [Image]] {
        [
            .couple: [SyntheticFace.image(0), SyntheticFace.image(1)],
            .circle(id: "friends"): [SyntheticFace.image(2), SyntheticFace.image(1)]
        ]
    }
    private var degradedState: DailyQuickSendState {
        var state = DailyQuickSendState(hasPartnerShare: true, circles: [friends], coupleOption: couple)
        _ = state.applyAutomaticMatch(
            resolution: PersonBindingResolution(
                matchedPersonIDs: ["p-partner", "p-friend"],
                targets: [.partner, .circle("friends")],
                deliveryMode: .preselectConfirm,
                degradedFromAutoSend: true,
                partnerAutoSendEligibleAlone: true
            ),
            matchedNames: ["Lina", "Jie"]
        )
        return state
    }

    var body: some View {
        let state = degradedState
        ShowcaseHeading(title: "Person auto-preselect", note: "On-device face binding chips + group-photo degrade badge") {
            VStack(spacing: 14) {
                ZStack(alignment: .topTrailing) {
                    SyntheticPhoto(bright: false)
                        .frame(height: 260)
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous))
                    RecipientSendControl(
                        mode: state.controlMode,
                        audience: .onlyMe,
                        avatarsByRecipient: avatars,
                        onOpenPicker: {},
                        onRemoveAutoChip: { _ in },
                        onSend: {}
                    )
                    .padding(12)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(verbatim: "Old Town · Mar 10 at 09:00")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Paper.muted)
                        Spacer()
                    }
                    Text(verbatim: "Afternoon coffee with Lina and Jie.")
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                    WritingQuickSendHintBar(state: state)
                }
                .padding(14)
                .background(Paper.raised, in: RoundedRectangle(cornerRadius: PhoneRadius.card, style: .continuous))
            }
        }
    }
}
#endif
