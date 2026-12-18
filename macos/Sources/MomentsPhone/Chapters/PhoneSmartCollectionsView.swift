import Foundation
import MomentsCore
import SwiftUI

/// iPhone detail view for the three zero-maintenance automatic collections
/// ("The Two of Us", "Both Favorited", "Full of Stories"), grouped by year
/// in a 2-column warm-paper card grid for both light and dark appearances (R4).
struct PhoneSmartCollectionsView: View {
    let collections: [SmartCollectionResult]
    let momentByID: [String: RecapMomentInput]
    let onBack: () -> Void
    let onOpenPhoto: (String) -> Void

    @State private var selectedKind: SmartCollectionKind
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        initialKind: SmartCollectionKind, collections: [SmartCollectionResult],
        momentByID: [String: RecapMomentInput], onBack: @escaping () -> Void, onOpenPhoto: @escaping (String) -> Void
    ) {
        self.collections = collections; self.momentByID = momentByID
        self.onBack = onBack; self.onOpenPhoto = onOpenPhoto
        _selectedKind = State(initialValue: initialKind)
    }

    private var activeCollection: SmartCollectionResult? {
        collections.first { $0.kind == selectedKind } ?? collections.first
    }

    var body: some View {
        let current = activeCollection
        let copy = current?.copy ?? SmartCollectionsPolicy.default.copy(for: selectedKind)
        let title = PhoneYearRecapHintStore.localized(copy.titleKey, table: copy.stringTable)
        let subtitle = PhoneYearRecapHintStore.localized(copy.subtitleKey, table: copy.stringTable)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                topBar
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(PaperType.hero).foregroundStyle(Paper.ink)
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("recap.smart.heading")
                    HStack(spacing: 6) {
                        if let count = current?.count, count > 0 {
                            Text(PhoneRecapBuilder.momentCountText(count, locale: locale))
                                .font(.footnote.weight(.medium)).monospacedDigit().foregroundStyle(selectedKind.tint)
                            Text(verbatim: "·").font(.footnote).foregroundStyle(Paper.muted)
                        }
                        Text(subtitle).font(.footnote).foregroundStyle(Paper.muted)
                    }.fixedSize(horizontal: false, vertical: true)
                }

                if let current, !current.isEmpty {
                    ForEach(current.yearSections) { yearSection($0, columns: columns, kind: current.kind) }
                } else {
                    let messageKey = current?.emptyMessageKey ?? copy.emptyMessageKey
                    PaperEmptyState(
                        symbol: (current?.kind ?? selectedKind).symbol, title: title,
                        message: PhoneYearRecapHintStore.localized(messageKey, table: copy.stringTable)
                    )
                    .frame(maxWidth: .infinity, minHeight: 240).accessibilityIdentifier("recap.smart.empty")
                }
            }
            .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 8).padding(.bottom, 32)
        }
        .phoneTabBarScrollTracking(for: .chapters).background(Paper.canvas.ignoresSafeArea())
        .accessibilityElement(children: .contain).accessibilityIdentifier("recap.smart.page")
    }

    private var topBar: some View {
        let night = colorScheme == .dark
        return HStack(spacing: 10) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    Text("Recap", tableName: "Review").font(.subheadline.weight(.medium)).lineLimit(1)
                }
                .foregroundStyle(Paper.ink).padding(.horizontal, 12).padding(.vertical, 8)
                .background(Paper.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(Paper.ink.opacity(night ? 0.08 : 0.06), lineWidth: 0.5))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).accessibilityLabel(String(localized: "Back to Recap", table: "Review"))
            .accessibilityIdentifier("recap.smart.back")

            Spacer(minLength: 8)

            Menu {
                ForEach(SmartCollectionsPolicy.default.order) { kind in
                    let item = collections.first { $0.kind == kind }
                    let label = PhoneYearRecapHintStore.localized((item?.copy ?? SmartCollectionsPolicy.default.copy(for: kind)).titleKey, table: "Review")
                    Button { selectedKind = kind } label: { Text(verbatim: "\(label) (\(item?.count ?? 0))") }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Automatic collections", tableName: "Review").font(.footnote.weight(.medium)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }
                .foregroundStyle(Paper.ink).padding(.horizontal, 12).padding(.vertical, 8)
                .background(Paper.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(Paper.ink.opacity(night ? 0.08 : 0.06), lineWidth: 0.5))
            }
            .accessibilityIdentifier("recap.smart.switcher")
        }
    }

    private func yearSection(_ section: SmartCollectionYearSection, columns: [GridItem], kind: SmartCollectionKind) -> some View {
        let countText = PhoneRecapBuilder.momentCountText(section.photoIDs.count, locale: locale)
        return VStack(alignment: .leading, spacing: 10) {
            Text(Self.sectionHeading(year: section.year, countText: countText))
                .font(PaperType.heading).foregroundStyle(Paper.ink).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(section.photoIDs, id: \.self) { photoCard(photoID: $0, kind: kind) }
            }
        }
    }

    private func photoCard(photoID: String, kind: SmartCollectionKind) -> some View {
        let moment = momentByID[photoID], night = colorScheme == .dark
        let cardShape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        let dateText = moment?.captureDate.map { $0.formatted(.dateTime.year().month(.abbreviated).locale(locale)) }
        let titleText = moment?.featuredMemoryText ?? moment?.cityName
        let metaText = [dateText, moment?.featuredMemoryText != nil ? moment?.cityName : nil].compactMap { $0 }.joined(separator: " · ")

        return Button { onOpenPhoto(photoID) } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    PhoneRecapThumbnail(photoID: photoID, targetSize: CGSize(width: 360, height: 270))
                        .aspectRatio(4 / 3, contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
                    if kind == .bothFavorited {
                        HStack(spacing: 3) {
                            Image(systemName: "heart.fill").font(.caption2).foregroundStyle(Paper.accent)
                            Image(systemName: "heart.fill").font(.caption2).foregroundStyle(Paper.partner)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(Paper.shadow.opacity(0.62), in: Capsule()).padding(6).accessibilityHidden(true)
                    } else if kind == .fullOfStories, let writers = Self.writers(for: moment) {
                        PhoneWriterDot(writers: writers).padding(8)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let titleText, !titleText.isEmpty {
                        Text(titleText).font(moment?.featuredMemoryText != nil ? PaperType.comment : .subheadline.weight(.medium))
                            .foregroundStyle(Paper.ink).lineLimit(1)
                    }
                    if !metaText.isEmpty { Text(metaText).font(.caption).foregroundStyle(Paper.muted).lineLimit(1) }
                }
                .padding(.horizontal, 4)
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .topLeading)
            .background(Paper.raised, in: cardShape)
            .overlay(cardShape.strokeBorder(Paper.ink.opacity(night ? 0.06 : 0), lineWidth: 0.5))
            .shadow(color: Paper.shadow.opacity(night ? 0.24 : 0.06), radius: night ? 8 : 5, y: night ? 4 : 2)
        }
        .buttonStyle(ChapterCardButtonStyle()).accessibilityIdentifier("recap.smart.photo.\(photoID)")
    }

    static func writers(for moment: RecapMomentInput?) -> PhoneWriters? {
        guard let moment else { return nil }
        switch (moment.hasOwnMemory, moment.hasPartnerMemory) {
        case (true, true): return .both; case (true, false): return .me
        case (false, true): return .partner; case (false, false): return nil
        }
    }

    static func sectionHeading(year: Int?, countText: String, bundle: Bundle = .main) -> String {
        if let year {
            return String(format: PhoneYearRecapHintStore.localized("%lld · %@", bundle: bundle), Int64(year), countText)
        }
        return "\(PhoneYearRecapHintStore.localized("Undated", bundle: bundle)) · \(countText)"
    }
}
