import Foundation
import MomentsCore
import Observation
import SwiftData
import SwiftUI

/// View model for the Mac warm-paper "+ Keep in Chapter" sheet (S4-2c).
/// Builds `DailyPromotionPickerModel` options with chapter cover photo IDs
/// resolved from `LibraryStore` and delegates promotion writes to
/// `DailyPromotionService`.
@MainActor
@Observable
final class MacDailyPromoteViewModel {
    let momentID: String
    let displayDate: Date
    let remarkSummary: String
    var picker: DailyPromotionPickerModel
    private(set) var errorMessage: String?

    init(
        momentID: String,
        displayDate: Date,
        remarkSummary: String,
        options: [DailyPromotionChapterOption]
    ) {
        self.momentID = momentID
        self.displayDate = displayDate
        self.remarkSummary = remarkSummary
        self.picker = DailyPromotionPickerModel(options: options)
    }

    static func load(
        for card: MacDailyCardItem,
        sharingScope: SharingScope,
        items: [MediaItem],
        in context: ModelContext,
        calendar: Calendar = .current,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> MacDailyPromoteViewModel {
        let statsByTripID = Self.tripStats(from: items)
        let targetMomentID = card.id
        var options: [DailyPromotionChapterOption] = []
        if let moment = try? SyncModelCoding.find(DailyMoment.self, #Predicate { $0.id == targetMomentID }, in: context),
           let recs = try? DailyPromotionService.recommendedChapters(
               for: moment, sharingScope: sharingScope, in: context, calendar: calendar, dailyCirclesEnabled: dailyCirclesEnabled
           ) {
            let anchorDay = calendar.startOfDay(for: moment.captureDate ?? moment.createdAt)
            options = recs.map { rec in
                let stats = statsByTripID[rec.tripID]
                let start = rec.startDate ?? stats?.minDate
                let end = rec.endDate ?? stats?.maxDate
                let matchesDate = rec.matchesCaptureDate || ((rec.startDate == nil || rec.endDate == nil) && Self.rangeCovers(day: anchorDay, start: start, end: end, calendar: calendar))
                return DailyPromotionChapterOption(
                    id: rec.tripID,
                    name: rec.name,
                    startDate: start,
                    endDate: end,
                    isSharedWithPartner: rec.isSharedWithPartner,
                    matchesCaptureDate: matchesDate,
                    coverPhotoID: stats?.coverPhotoID
                )
            }
        }
        return MacDailyPromoteViewModel(
            momentID: card.id,
            displayDate: card.displayDate,
            remarkSummary: card.remarkText.trimmingCharacters(in: .whitespacesAndNewlines),
            options: options
        )
    }

    struct TripMediaStats: Equatable {
        var coverPhotoID: String
        var hasFavoriteCover: Bool
        var minDate: Date?
        var maxDate: Date?
    }

    static func tripStats(from items: [MediaItem]) -> [String: TripMediaStats] {
        var result: [String: TripMediaStats] = [:]
        for item in items where item.deletedAt == nil {
            guard let tripID = item.tripID, !tripID.isEmpty, tripID != TimelineBuilder.unassignedTripID else { continue }
            let capture = item.effectiveCaptureDate
            if var existing = result[tripID] {
                if item.isFavorite && !existing.hasFavoriteCover {
                    existing.coverPhotoID = item.id
                    existing.hasFavoriteCover = true
                }
                if let capture {
                    if let curMin = existing.minDate { if capture < curMin { existing.minDate = capture } } else { existing.minDate = capture }
                    if let curMax = existing.maxDate { if curMax < capture { existing.maxDate = capture } } else { existing.maxDate = capture }
                }
                result[tripID] = existing
            } else {
                result[tripID] = TripMediaStats(coverPhotoID: item.id, hasFavoriteCover: item.isFavorite, minDate: capture, maxDate: capture)
            }
        }
        return result
    }

    private static func rangeCovers(day: Date, start: Date?, end: Date?, calendar: Calendar) -> Bool {
        guard let a = start ?? end, let b = end ?? start else { return false }
        let lower = calendar.startOfDay(for: a < b ? a : b)
        let upper = calendar.startOfDay(for: a < b ? b : a)
        return day.isOnOrAfter(lower) && day.isOnOrBefore(upper)
    }

    /// Handles edits from the inline "New Chapter…" text field while ignoring
    /// AppKit focus-resign / teardown commits after the user has switched back
    /// to an existing chapter.
    func updateNewChapterNameIfExpanded(_ name: String) {
        guard picker.isNewChapterExpanded, name != picker.newChapterName else { return }
        picker.updateNewChapterName(name)
    }

    var primaryButtonTitle: String {
        switch picker.cta {
        case .keepInChapter(let name):
            return String(localized: "Keep in “\(name)”", table: "Recent")
        case .keepInGeneric:
            return String(localized: "Keep in Chapter", table: "Recent")
        }
    }

    /// The dates, and that the chapter is shared if this device knows it is.
    /// A chapter not known to be shared gets no word about who sees it: another
    /// device can have shared it a moment ago, and the photo then reaches the
    /// other person.
    func subtitle(for option: DailyPromotionChapterOption, locale: Locale, calendar: Calendar = .current) -> String? {
        let dates = ChapterDays(start: option.startDate, end: option.endDate, photoDays: [], calendar: calendar)
            .map { ChapterDateRange.text($0, locale: locale) }
        guard option.isSharedWithPartner else { return dates }
        let shared = String(localized: "Shared chapter", table: "Recent")
        return dates.map { "\($0) · \(shared)" } ?? shared
    }

    @discardableResult
    func submit(
        in context: ModelContext,
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        calendar: Calendar = .current,
        now: Date = .now,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> DailyPromotionResult? {
        guard let submission = picker.resolvedSubmission, !picker.isSubmitting else { return nil }
        picker.isSubmitting = true
        errorMessage = nil
        defer { picker.isSubmitting = false }
        let target: DailyPromotionTarget = switch submission {
        case .existingChapter(let tripID): .existingChapter(tripID: tripID)
        case .newChapter(let name): .newChapter(name: name)
        }
        do {
            return try DailyPromotionService.promote(
                momentID: momentID,
                to: target,
                in: context,
                previews: previews,
                calendar: calendar,
                now: now,
                dailyCirclesEnabled: dailyCirclesEnabled
            )
        } catch {
            errorMessage = String(localized: "Couldn’t keep this photo in the chapter right now.", table: "Recent")
            return nil
        }
    }
}

/// Mac warm-paper `PaperSheet` for choosing a chapter (date-suggested, recent,
/// or inline new chapter) when keeping an own daily moment in a chapter (S4-2c).
struct MacDailyPromoteSheet: View {
    let card: MacDailyCardItem
    let sharingScope: SharingScope
    let onPromoted: (DailyPromotionResult) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LibraryStore.self) private var store

    @State private var viewModel: MacDailyPromoteViewModel?
    @State private var previewImage: CGImage?
    @FocusState private var isNewChapterFieldFocused: Bool

    var body: some View {
        PaperSheet(String(localized: "Keep in Chapter", table: "Recent")) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    momentSummaryCard

                    if let error = viewModel?.errorMessage {
                        PaperStatus(.problem, error)
                            .font(.callout)
                            .accessibilityIdentifier("daily.promote.error")
                    }

                    if let vm = viewModel {
                        if !vm.picker.suggestedByDate.isEmpty {
                            chapterSection(
                                title: String(localized: "Suggested by date", table: "Recent"),
                                options: vm.picker.suggestedByDate,
                                includeNewChapterRow: false,
                                viewModel: vm
                            )
                            .accessibilityIdentifier("daily.promote.suggestedSection")
                        }

                        chapterSection(
                            title: String(localized: "Recent chapters", table: "Recent"),
                            options: vm.picker.recentChapters,
                            includeNewChapterRow: true,
                            viewModel: vm
                        )
                        .accessibilityIdentifier("daily.promote.recentSection")
                    }
                }
            }
        } footer: {
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("daily.promote.cancel")

            Button(viewModel?.primaryButtonTitle ?? String(localized: "Keep in Chapter", table: "Recent")) {
                confirmPromotion()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!(viewModel?.picker.canSubmit ?? false))
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("daily.promote.confirm")
        }
        .frame(width: 440, height: 470)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("daily.promote.sheet")
        .onAppear {
            if viewModel == nil {
                viewModel = MacDailyPromoteViewModel.load(
                    for: card, sharingScope: sharingScope, items: store.regularItems, in: modelContext
                )
            }
        }
        .task(id: card.id) {
            previewImage = await MacDailyPreviewLoader.loadThumbnail(momentID: card.id, maxPixelSize: 160)
        }
    }

    private var momentSummaryCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Paper.well
                if let previewImage {
                    Image(decorative: previewImage, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").font(.caption).foregroundStyle(Paper.muted.opacity(0.6))
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(card.displayDate.formatted(.dateTime.month(.abbreviated).day().year().locale(locale)))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Paper.ink)
                let summary = card.remarkText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
        }
        .paperWell(padding: 10)
        .accessibilityIdentifier("daily.promote.summary")
    }

    private func chapterSection(
        title: String,
        options: [DailyPromotionChapterOption],
        includeNewChapterRow: Bool,
        viewModel vm: MacDailyPromoteViewModel
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Paper.muted)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    if index > 0 {
                        Divider().overlay(Paper.line)
                    }
                    chapterRow(option, viewModel: vm)
                }

                if includeNewChapterRow {
                    if !options.isEmpty {
                        Divider().overlay(Paper.line)
                    }
                    newChapterRow(viewModel: vm)
                }
            }
            .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.05), radius: 2, y: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private func chapterRow(_ option: DailyPromotionChapterOption, viewModel vm: MacDailyPromoteViewModel) -> some View {
        let isSelected = vm.picker.selection == .existingChapter(tripID: option.id)
        return Button {
            isNewChapterFieldFocused = false
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                vm.picker.selectChapter(id: option.id)
            }
        } label: {
            HStack(spacing: 12) {
                chapterCoverThumbnail(photoID: option.coverPhotoID)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)
                    if let subtitle = vm.subtitle(for: option, locale: locale) {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? Paper.accent : Paper.rule)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(isSelected ? Paper.accent.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("daily.promote.chapter.\(option.id)")
    }

    private func newChapterRow(viewModel vm: MacDailyPromoteViewModel) -> some View {
        let isExpanded = vm.picker.isNewChapterExpanded
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    vm.picker.selectNewChapter()
                }
                isNewChapterFieldFocused = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                            .fill(Paper.well)
                        Image(systemName: "plus")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Paper.accent)
                    }
                    .frame(width: 40, height: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("New Chapter…", tableName: "Recent")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Paper.accent)
                        Text("Create a chapter and keep this photo in it", tableName: "Recent")
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: isExpanded ? "checkmark.circle.fill" : "chevron.right")
                        .font(isExpanded ? .body : .caption)
                        .foregroundStyle(isExpanded ? Paper.accent : Paper.muted)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isExpanded ? .isSelected : [])
            .accessibilityIdentifier("daily.promote.newChapter")

            if isExpanded {
                TextField(
                    String(localized: "Chapter name", table: "Recent"),
                    text: Binding(
                        get: { vm.picker.newChapterName },
                        set: { vm.updateNewChapterNameIfExpanded($0) }
                    )
                )
                .textFieldStyle(.paper)
                .focused($isNewChapterFieldFocused)
                .onSubmit(confirmPromotion)
                .accessibilityIdentifier("daily.promote.newChapterField")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isExpanded ? Paper.accent.opacity(0.08) : Color.clear)
    }

    @ViewBuilder
    private func chapterCoverThumbnail(photoID: String?) -> some View {
        ZStack {
            Paper.well
            if let photoID, let media = store.liveItem(id: photoID) {
                ThumbnailView(item: media, width: 120, height: 120)
            } else {
                Image(systemName: "photo")
                    .font(.caption)
                    .foregroundStyle(Paper.muted.opacity(0.6))
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
    }

    private func confirmPromotion() {
        guard let vm = viewModel, let result = vm.submit(in: modelContext) else { return }
        dismiss()
        onPromoted(result)
    }
}
