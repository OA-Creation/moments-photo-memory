import MomentsCore
import SwiftUI
import WidgetKit

/// Warm-paper palette matching `Paper.swift` (light / night pairs) for widget extensions.
private enum WidgetPalette {
    static func canvas(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.165, green: 0.137, blue: 0.125) : Color(red: 0.984, green: 0.945, blue: 0.918) }
    static func printPaper(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.902, green: 0.859, blue: 0.812) : Color(red: 0.998, green: 0.996, blue: 0.992) }
    static func well(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.220, green: 0.184, blue: 0.165) : Color(red: 0.953, green: 0.906, blue: 0.871) }
    static func ink(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.941, green: 0.898, blue: 0.855) : Color(red: 0.227, green: 0.165, blue: 0.141) }
    static func muted(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.690, green: 0.604, blue: 0.549) : Color(red: 0.478, green: 0.365, blue: 0.314) }
    static func accent(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.886, green: 0.502, blue: 0.373) : Color(red: 0.690, green: 0.290, blue: 0.184) }
    static func partner(_ s: ColorScheme) -> Color { s == .dark ? Color(red: 0.780, green: 0.608, blue: 0.788) : Color(red: 0.541, green: 0.353, blue: 0.549) }
}

/// Signature 4:3 print-paper card with warm border resting on warm paper.
private struct PrintPhotoCard: View {
    let image: Image?; let scheme: ColorScheme; var borderPadding: CGFloat = 4
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(WidgetPalette.printPaper(scheme))
                .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.08), radius: 3, y: 1)
            Group {
                if let image { image.resizable().scaledToFill() }
                else {
                    LinearGradient(colors: [WidgetPalette.well(scheme), WidgetPalette.accent(scheme).opacity(0.22)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(Image(systemName: "photo").foregroundStyle(WidgetPalette.muted(scheme).opacity(0.6)))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .padding(borderPadding)
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
    }
}

private struct AuthorBadge: View {
    let initial: String; let isOwn: Bool; let scheme: ColorScheme
    var body: some View {
        Text(verbatim: initial.isEmpty ? "·" : initial).font(.caption2.weight(.semibold)).foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(isOwn ? WidgetPalette.accent(scheme) : WidgetPalette.partner(scheme), in: Circle())
    }
}

// MARK: - On This Day Widget

struct OnThisDayWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.redactionReasons) private var redactionReasons
    @Environment(\.showsWidgetContainerBackground) private var showsWidgetContainerBackground
    let entry: MomentsWidgetEntry

    private var item: WidgetOnThisDayItem? { entry.snapshot?.onThisDay.first }
    private var shouldRedactSmall: Bool {
        family == .systemSmall && WidgetTimelineLogic.shouldRedactSmallWidget(
            isSystemRedacted: redactionReasons.contains(.privacy),
            showsContainerBackground: showsWidgetContainerBackground,
            alwaysHideLockScreen: entry.alwaysHideLockScreen
        )
    }
    private var deepLinkURL: URL? {
        (item?.deepLinkPath ?? entry.redacted?.onThisDay?.deepLinkPath).flatMap(PageLink.init(path:)).flatMap(WidgetDeepLink.url(for:))
    }

    private var isLockAccessory: Bool {
        #if os(iOS)
        family == .accessoryCircular || family == .accessoryRectangular
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS)
            if family == .accessoryCircular { circularLockView }
            else if family == .accessoryRectangular { rectangularLockView }
            else { homeView }
            #else
            homeView
            #endif
        }
        .widgetURL(deepLinkURL)
        .containerBackground(for: .widget) {
            #if os(iOS)
            if isLockAccessory { AccessoryWidgetBackground() }
            else { WidgetPalette.canvas(scheme) }
            #else
            WidgetPalette.canvas(scheme)
            #endif
        }
    }

    private var homeView: some View {
        Group {
            if shouldRedactSmall {
                VStack(alignment: .leading, spacing: 6) {
                    Text("On This Day").font(.caption.weight(.semibold)).foregroundStyle(WidgetPalette.accent(scheme))
                    if let otd = entry.redacted?.onThisDay {
                        Text(agoLabel(otd.yearsAgo)).font(.footnote.weight(.semibold).monospacedDigit()).foregroundStyle(WidgetPalette.ink(scheme)).lineLimit(2)
                        if let city = otd.coarseCity, !city.isEmpty {
                            Text(verbatim: city).font(.caption).foregroundStyle(WidgetPalette.muted(scheme)).lineLimit(1)
                        }
                    } else {
                        Text("Open Moments to see memories from this day").font(.system(.footnote, design: .serif)).foregroundStyle(WidgetPalette.muted(scheme))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else if let item {
                switch family {
                case .systemSmall:
                    VStack(alignment: .leading, spacing: 6) {
                        PrintPhotoCard(image: entry.thumbnailImage(filename: item.thumbnailFilename), scheme: scheme, borderPadding: 3)
                        Text(yearsAgoLabel(item.yearsAgo)).font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(WidgetPalette.accent(scheme)).lineLimit(1)
                        Text(verbatim: item.placeTitle).font(.system(.caption, design: .serif, weight: .medium)).foregroundStyle(WidgetPalette.ink(scheme)).lineLimit(1).privacySensitive()
                    }
                case .systemMedium:
                    HStack(spacing: 12) {
                        PrintPhotoCard(image: entry.thumbnailImage(filename: item.thumbnailFilename), scheme: scheme)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(yearsAgoLabel(item.yearsAgo)).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(WidgetPalette.accent(scheme))
                            if let line = [item.ownMemory, item.partnerMemory].compactMap({ $0 }).first(where: { !$0.isBlindBoxMasked }) {
                                Text(verbatim: line.snippet).font(.system(.subheadline, design: .serif)).foregroundStyle(WidgetPalette.ink(scheme)).lineLimit(3).privacySensitive()
                            }
                            Spacer(minLength: 0)
                            Text(verbatim: [item.placeTitle, item.dateDisplay].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(WidgetPalette.muted(scheme)).lineLimit(1).privacySensitive()
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                default:
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(yearsAgoLabel(item.yearsAgo)).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(WidgetPalette.accent(scheme))
                            Spacer()
                            Text(verbatim: item.placeTitle).font(.caption).foregroundStyle(WidgetPalette.muted(scheme)).lineLimit(1).privacySensitive()
                        }
                        PrintPhotoCard(image: entry.thumbnailImage(filename: item.thumbnailFilename), scheme: scheme, borderPadding: 5).frame(maxWidth: .infinity)
                        ForEach([item.partnerMemory, item.ownMemory].compactMap { $0 }.filter { !$0.isBlindBoxMasked }, id: \.isOwn) { line in
                            HStack(alignment: .top, spacing: 7) {
                                AuthorBadge(initial: line.authorInitial, isOwn: line.isOwn, scheme: scheme).privacySensitive()
                                Text(verbatim: line.snippet).font(.system(.footnote, design: .serif)).foregroundStyle(WidgetPalette.ink(scheme)).lineLimit(2).privacySensitive()
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("On This Day").font(.caption.weight(.semibold)).foregroundStyle(WidgetPalette.accent(scheme))
                    Text("Open Moments to see memories from this day").font(.system(.footnote, design: .serif)).foregroundStyle(WidgetPalette.muted(scheme))
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }.padding(12)
    }

    #if os(iOS)
    private var circularLockView: some View {
        // Strictly redacted: only years ago + coarse city, zero memory text.
        let s = entry.redacted?.onThisDay
        return VStack(spacing: 1) {
            Text("On This Day").font(.system(size: 8, weight: .medium)).lineLimit(1)
            if let y = s?.yearsAgo { Text(String(localized: "\(y) yr")).font(.caption.weight(.bold).monospacedDigit()) }
            if let city = s?.coarseCity, !city.isEmpty { Text(verbatim: city).font(.system(size: 9)).lineLimit(1) }
        }
    }

    @ViewBuilder
    private var rectangularLockView: some View {
        switch entry.lockScreenDisplay(isSystemRedacted: redactionReasons.contains(.privacy)) {
        case .redacted(let r):
            VStack(alignment: .leading, spacing: 2) {
                Text("On This Day").font(.caption2.weight(.semibold))
                if let otd = r.onThisDay {
                    Text(verbatim: WidgetTimelineLogic.lockScreenOnThisDaySubtitle(agoLabel: agoLabel(otd.yearsAgo), coarseCity: otd.coarseCity))
                        .font(.caption.monospacedDigit()).lineLimit(2)
                } else { Text("Open Moments to see memories from this day").font(.caption2).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        case .unlocked(let otd, _):
            VStack(alignment: .leading, spacing: 2) {
                Text(otd.map { yearsAgoLabel($0.yearsAgo) } ?? String(localized: "On This Day")).font(.caption2.weight(.semibold))
                if let otd {
                    if let snippet = [otd.ownMemory, otd.partnerMemory].compactMap({ $0 }).first(where: { !$0.isBlindBoxMasked })?.snippet {
                        Text(verbatim: snippet).font(.caption).lineLimit(2).privacySensitive()
                    } else if let city = otd.coarseCity, !city.isEmpty {
                        Text(verbatim: city).font(.caption).lineLimit(1)
                    }
                } else {
                    Text("Open Moments to see memories from this day").font(.caption2).lineLimit(2)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #endif

    private func agoLabel(_ years: Int) -> String {
        years == 1 ? String(localized: "1 year ago") : String(localized: "\(years) years ago")
    }

    private func yearsAgoLabel(_ years: Int) -> String {
        "\(String(localized: "On This Day")) · \(agoLabel(years))"
    }
}

// MARK: - Partner Latest Widget

struct PartnerLatestWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.redactionReasons) private var redactionReasons
    @Environment(\.showsWidgetContainerBackground) private var showsWidgetContainerBackground
    let entry: MomentsWidgetEntry

    private var partner: WidgetPartnerMomentItem? { entry.snapshot?.latestFromPartner }
    private var shouldRedactSmall: Bool {
        family == .systemSmall && WidgetTimelineLogic.shouldRedactSmallWidget(
            isSystemRedacted: redactionReasons.contains(.privacy),
            showsContainerBackground: showsWidgetContainerBackground,
            alwaysHideLockScreen: entry.alwaysHideLockScreen
        )
    }
    private var deepLinkURL: URL? {
        (partner?.deepLinkPath ?? entry.redacted?.latestFromPartner?.deepLinkPath).flatMap(PageLink.init(path:)).flatMap(WidgetDeepLink.url(for:))
    }

    private var isLockAccessory: Bool {
        #if os(iOS)
        family == .accessoryCircular || family == .accessoryRectangular
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS)
            if family == .accessoryCircular { circularLockView }
            else if family == .accessoryRectangular { lockScreenView }
            else { homeView }
            #else
            homeView
            #endif
        }
        .widgetURL(deepLinkURL)
        .containerBackground(for: .widget) {
            #if os(iOS)
            if isLockAccessory { AccessoryWidgetBackground() }
            else { WidgetPalette.canvas(scheme) }
            #else
            WidgetPalette.canvas(scheme)
            #endif
        }
    }

    private func partnerName(_ raw: String) -> String {
        WidgetTimelineLogic.resolvedPartnerDisplayName(raw, fallback: String(localized: "Your partner"))
    }

    private var homeView: some View {
        Group {
            if shouldRedactSmall {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Moments · New").font(.caption.weight(.semibold)).foregroundStyle(WidgetPalette.partner(scheme))
                    if entry.redacted?.latestFromPartner?.hasNewMemory == true {
                        Text("A new memory").font(.system(.footnote, design: .serif, weight: .medium)).foregroundStyle(WidgetPalette.ink(scheme))
                        Text("Unlock to read").font(.caption2).foregroundStyle(WidgetPalette.muted(scheme))
                    } else {
                        Text("No new memory from your partner yet").font(.system(.footnote, design: .serif)).foregroundStyle(WidgetPalette.muted(scheme))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else if let p = partner {
                let header = String(localized: "\(partnerName(p.partnerDisplayName)) wrote a line")
                if family == .systemSmall {
                    VStack(alignment: .leading, spacing: 6) {
                        PrintPhotoCard(image: entry.thumbnailImage(filename: p.thumbnailFilename), scheme: scheme, borderPadding: 3)
                        HStack(spacing: 5) {
                            AuthorBadge(initial: p.authorInitial, isOwn: false, scheme: scheme).privacySensitive()
                            Text(verbatim: header).font(.caption2.weight(.semibold)).foregroundStyle(WidgetPalette.partner(scheme)).lineLimit(1).privacySensitive()
                        }
                        if let place = p.placeTitle { Text(verbatim: place).font(.caption2).foregroundStyle(WidgetPalette.muted(scheme)).lineLimit(1).privacySensitive() }
                    }
                } else {
                    HStack(spacing: 12) {
                        PrintPhotoCard(image: entry.thumbnailImage(filename: p.thumbnailFilename), scheme: scheme)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                AuthorBadge(initial: p.authorInitial, isOwn: false, scheme: scheme).privacySensitive()
                                Text(verbatim: header).font(.caption.weight(.semibold)).foregroundStyle(WidgetPalette.partner(scheme)).lineLimit(1).privacySensitive()
                            }
                            if p.isBlindBoxMasked {
                                Text("Already written — yours and theirs open together").font(.system(.subheadline, design: .serif)).foregroundStyle(WidgetPalette.muted(scheme)).lineLimit(3)
                            } else if let snippet = p.memorySnippet {
                                Text(verbatim: snippet).font(.system(.subheadline, design: .serif)).foregroundStyle(WidgetPalette.ink(scheme)).lineLimit(family == .systemLarge ? 5 : 3).privacySensitive()
                            }
                            Spacer(minLength: 0)
                            if let place = p.placeTitle { Text(verbatim: place).font(.caption2).foregroundStyle(WidgetPalette.muted(scheme)).lineLimit(1).privacySensitive() }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Latest from Your Partner").font(.caption.weight(.semibold)).foregroundStyle(WidgetPalette.partner(scheme))
                    Text("No new memory from your partner yet").font(.system(.footnote, design: .serif)).foregroundStyle(WidgetPalette.muted(scheme))
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }.padding(12)
    }

    #if os(iOS)
    private var circularLockView: some View {
        // Strictly redacted: indicator only, zero partner names, places or memory text.
        let hasNew = entry.redacted?.latestFromPartner?.hasNewMemory == true
        return VStack(spacing: 2) {
            Image(systemName: hasNew ? "sparkles" : "book.closed")
                .font(.body.weight(.semibold))
            if hasNew { Circle().fill(.primary).frame(width: 5, height: 5) }
        }
        .accessibilityLabel(hasNew ? Text("A new memory") : Text("No new memory from your partner yet"))
    }

    @ViewBuilder
    private var lockScreenView: some View {
        // Privacy redline: when locked or alwaysHideLockScreen is on, NEVER show partner name or memory prose.
        switch entry.lockScreenDisplay(isSystemRedacted: redactionReasons.contains(.privacy)) {
        case .redacted(let r):
            VStack(alignment: .leading, spacing: 2) {
                Text("Moments · New").font(.caption2.weight(.semibold)).lineLimit(1)
                if r.latestFromPartner?.hasNewMemory == true {
                    Text("A new memory").font(.caption.weight(.medium)).lineLimit(1)
                    Text("Unlock to read").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                } else { Text("No new memory from your partner yet").font(.caption2).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        case .unlocked(_, let p):
            VStack(alignment: .leading, spacing: 2) {
                if let p {
                    let title = [partnerName(p.partnerDisplayName), p.placeTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(verbatim: title).font(.caption2.weight(.semibold)).lineLimit(1).privacySensitive()
                    if p.isBlindBoxMasked { Text("Already written — yours and theirs open together").font(.caption).lineLimit(2) }
                    else if let snippet = p.memorySnippet { Text(verbatim: snippet).font(.caption).lineLimit(2).privacySensitive() }
                } else {
                    Text("Moments · New").font(.caption2.weight(.semibold))
                    Text("No new memory from your partner yet").font(.caption2).lineLimit(2)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #endif
}
