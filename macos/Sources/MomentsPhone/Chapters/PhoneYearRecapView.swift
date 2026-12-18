import Foundation
import MomentsCore
import SwiftUI

/// Permanent `Chapters › Recap` page on iPhone: year recap hero card with
/// monthly 4:3 print highlights and the three automatic collections below,
/// adapting to both warm-paper light and paper-at-night dark appearances (R4).
struct PhoneYearRecapView: View {
    @Binding var selectedYear: Int?
    var modeBinding: Binding<PhoneChaptersMode>? = nil
    var partnerFavoritePhotoIDs: Set<String>? = nil

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var snapshot: PhoneRecapSnapshot = .empty
    @State private var hasLoaded = false
    @State private var openedCollection: SmartCollectionKind?

    private var dataTaskKey: Int {
        PhoneRecapBuilder.dataTaskKey(
            shelfRev: shelf.revision, decisionRev: shelf.decisionRevision,
            favRev: actions.syncedFavoritesRevision, commentsRev: actions.syncedCommentsRevision,
            peopleRev: people?.revision ?? 0
        )
    }

    var body: some View {
        Group {
            if let kind = openedCollection {
                PhoneSmartCollectionsView(
                    initialKind: kind, collections: snapshot.collections, momentByID: snapshot.momentByID,
                    onBack: { withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { openedCollection = nil } },
                    onOpenPhoto: openPhoto
                )
            } else if !hasLoaded {
                WaitingIndicator().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Paper.canvas.ignoresSafeArea()).accessibilityIdentifier("recap.loading")
            } else if let recap = snapshot.recap {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let modeBinding { PhoneChaptersModeRow(selection: modeBinding).padding(.horizontal, -PhoneMetrics.screenInset) }
                        heroCard(recap)
                        collectionsSection
                    }
                    .padding(.horizontal, PhoneMetrics.screenInset).padding(.top, 8).padding(.bottom, 32)
                }
                .phoneTabBarScrollTracking(for: .chapters).background(Paper.canvas.ignoresSafeArea())
                .accessibilityElement(children: .contain).accessibilityIdentifier("recap.page")
            } else {
                VStack(spacing: 0) {
                    if let modeBinding { PhoneChaptersModeRow(selection: modeBinding).padding(.top, 8) }
                    PaperEmptyState(
                        symbol: "sparkles",
                        title: String(localized: "No year recap yet", table: "Review"),
                        message: String(localized: "Once you have dated photos, your year recap will gather here on its own.", table: "Review")
                    ).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Paper.canvas.ignoresSafeArea())
                .accessibilityIdentifier("recap.empty")
            }
        }
        .task(id: dataTaskKey) {
            let raw = PhoneRecapBuilder.captureRawInput(
                shelf: shelf, actions: actions, people: people,
                partnerFavoritePhotoIDs: partnerFavoritePhotoIDs, calendar: calendar
            )
            guard let built = await PhoneRecapBuilder.buildRawAsync(raw: raw, requestedYear: selectedYear),
                  !Task.isCancelled else { return }
            snapshot = built; hasLoaded = true
            if selectedYear != built.selectedYear { selectedYear = built.selectedYear }
        }
        .task(id: selectedYear) {
            guard hasLoaded, let year = selectedYear, year != snapshot.selectedYear,
                  snapshot.availableYears.contains(year) else { return }
            guard let yearRecap = await PhoneRecapBuilder.buildYearAsync(year: year, from: snapshot.base),
                  !Task.isCancelled else { return }
            snapshot = PhoneRecapSnapshot(base: snapshot.base, selectedYear: year, recap: yearRecap)
        }
    }

    private func heroCard(_ recap: YearRecap) -> some View {
        let summary = recap.summary
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Year in Review · Generated on device", tableName: "Review")
                        .font(.caption.weight(.medium)).foregroundStyle(Paper.accent)
                    Text(PhoneYearRecapHintStore.localized(YearRecapHintPolicy.default.yearHeadingKey, year: summary.year))
                        .font(PaperType.title).foregroundStyle(Paper.ink)
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("recap.heading")
                }.frame(maxWidth: .infinity, alignment: .leading)
                if snapshot.availableYears.count > 1 { yearPickerMenu(activeYear: summary.year) }
            }
            Text(PhoneRecapBuilder.summarySentence(summary, locale: locale))
                .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            statsStrip(summary)
            if !recap.months.isEmpty { monthlyPrintsStrip(recap.months) }
        }
        .phoneCard().accessibilityElement(children: .contain).accessibilityIdentifier("recap.hero")
    }

    private func yearPickerMenu(activeYear: Int) -> some View {
        Menu {
            ForEach(snapshot.availableYears, id: \.self) { year in Button(String(year)) { selectedYear = year } }
        } label: {
            HStack(spacing: 4) {
                Text(String(activeYear)).font(.subheadline.weight(.semibold)).monospacedDigit()
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(Paper.ink).padding(.horizontal, 12).padding(.vertical, 6)
            .modifier(PhoneRecapPillSurface(fill: Paper.well))
        }
        .accessibilityLabel(String(localized: "Year", table: "Review")).accessibilityIdentifier("recap.yearPicker")
    }

    private func statsStrip(_ summary: YearRecapSummary) -> some View {
        let items: [(Int, String, Color)] = [
            (summary.countryCount, String(localized: "Countries visited", table: "Review"), Paper.accent),
            (summary.cityCount, String(localized: "Cities explored", table: "Review"), Paper.ink),
            (summary.memoryCount, String(localized: "Memories written", table: "Review"), Paper.partner),
        ]
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { ForEach(items, id: \.1) { statWell($0.0, $0.1, $0.2) } }.fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) { ForEach(items, id: \.1) { statWell($0.0, $0.1, $0.2) } }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("recap.stats")
    }

    private func statWell(_ value: Int, _ label: String, _ tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(verbatim: "\(value)").font(PaperType.title).monospacedDigit().foregroundStyle(tint)
            Text(label).font(.caption).foregroundStyle(Paper.muted)
                .multilineTextAlignment(.center).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.horizontal, 8).padding(.vertical, 10)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func monthlyPrintsStrip(_ months: [YearRecapMonthCard]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Moments through the year", tableName: "Review").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) { ForEach(months) { monthPrintTile($0) } }.padding(.vertical, 2)
            }.accessibilityElement(children: .contain).accessibilityIdentifier("recap.months")
        }
    }

    private func monthPrintTile(_ card: YearRecapMonthCard) -> some View {
        let night = colorScheme == .dark, w: CGFloat = dynamicTypeSize.isAccessibilitySize ? 148 : 112
        let meta = [PhoneRecapBuilder.monthLabel(card.month, locale: locale), card.placeName].compactMap { $0 }.joined(separator: " · ")
        return Button { openPhoto(card.representativePhotoID) } label: {
            VStack(alignment: .leading, spacing: 6) {
                PhoneRecapThumbnail(photoID: card.representativePhotoID, targetSize: CGSize(width: 220, height: 165))
                    .aspectRatio(4 / 3, contentMode: .fill).frame(width: w, height: w * 0.75)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                Text(meta).font(.caption2.weight(.medium)).foregroundStyle(night ? Paper.canvas : Paper.ink)
                    .lineLimit(1).frame(width: w, alignment: .leading)
            }
            .padding(6)
            .background(Paper.printPaper, in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
            .shadow(color: Paper.shadow.opacity(night ? 0.28 : 0.08), radius: 4, y: 2)
        }
        .buttonStyle(ChapterCardButtonStyle()).accessibilityIdentifier("recap.month.\(card.id)")
    }

    private var collectionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Three automatic collections", tableName: "Review")
                .font(.footnote.weight(.semibold)).foregroundStyle(Paper.muted).padding(.horizontal, 4).accessibilityAddTraits(.isHeader)
            VStack(spacing: 10) { ForEach(snapshot.collections) { collectionRow($0) } }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("recap.smartCollections")
    }

    private func collectionRow(_ result: SmartCollectionResult) -> some View {
        let title = PhoneYearRecapHintStore.localized(result.copy.titleKey, table: result.copy.stringTable)
        let subtitle = PhoneYearRecapHintStore.localized(result.copy.subtitleKey, table: result.copy.stringTable)
        let countText = PhoneRecapBuilder.momentCountText(result.count, locale: locale), night = colorScheme == .dark
        return Button {
            withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) { openedCollection = result.kind }
        } label: {
            HStack(spacing: 12) {
                Group {
                    if let coverID = result.coverPhotoID {
                        PhoneRecapThumbnail(photoID: coverID, targetSize: CGSize(width: 120, height: 120))
                    } else {
                        ZStack { Paper.well; Image(systemName: result.kind.symbol).font(.headline).foregroundStyle(result.kind.tint.opacity(0.75)).accessibilityHidden(true) }
                    }
                }.frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1)
                        Text(countText).font(.caption2.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(result.kind.tint).padding(.horizontal, 8).padding(.vertical, 2)
                            .background(result.kind.tint.opacity(night ? 0.22 : 0.12), in: Capsule()).fixedSize()
                    }
                    Text(subtitle).font(.footnote).foregroundStyle(Paper.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
            }.phoneCard(padding: 12)
        }
        .buttonStyle(ChapterCardButtonStyle()).accessibilityElement(children: .combine)
        .accessibilityIdentifier("recap.smart.\(result.kind.rawValue)")
    }

    private func openPhoto(_ photoID: String) { router?.chaptersPath.append(.photo(photoID, memoryID: nil)) }
}
