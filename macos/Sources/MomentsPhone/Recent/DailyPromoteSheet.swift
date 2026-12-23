import MomentsCore
import SwiftUI

/// Native iOS sheet for S4-2b "+ Keep in Chapter" on an own daily moment
/// (mock-up S4-promote Screen 1, zero warning banners): 48×48 preview header,
/// date-suggested chapters, recent chapters with inline "New Chapter…" field,
/// and dynamic terracotta primary CTA backed by `DailyPromotionPickerModel`.
struct DailyPromoteSheet: View {
    let moment: PhoneDailyMoment

    @Environment(PhoneDailyStore.self) private var daily
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var picker = DailyPromotionPickerModel(options: [])
    @State private var errorMessage: String?

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 20) {
                    momentSummaryCard

                    if !picker.suggestedByDate.isEmpty {
                        chapterSection(
                            title: String(localized: "Suggested by date", table: "Recent"),
                            options: picker.suggestedByDate,
                            includesNewChapterRow: false
                        )
                    }

                    if picker.recentChapters.isEmpty {
                        newChapterRow
                            .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.group, style: .continuous))
                            .phoneGroup()
                    } else {
                        chapterSection(
                            title: String(localized: "Recent chapters", table: "Recent"),
                            options: picker.recentChapters,
                            includesNewChapterRow: true
                        )
                    }

                    if let errorMessage {
                        PaperStatus(.problem, errorMessage)
                            .font(.footnote)
                            .accessibilityIdentifier("daily.promote.error")
                    }
                }
                .padding(.bottom, 24)
            }
            .navigationTitle(String(localized: "Keep in Chapter", table: "Recent"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("daily.promote.close")
                }
            }
            .safeAreaInset(edge: .bottom) {
                PhoneActionButton(ctaTitle, kind: .prominent, size: .large) {
                    submit()
                }
                .disabled(!picker.canSubmit)
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .background(Paper.raised.opacity(0.92))
                .accessibilityIdentifier("daily.promote.submit")
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("daily.promote.sheet")
        .task(id: moment.id) {
            do {
                let options = try daily.chapterOptions(for: moment.id)
                picker = DailyPromotionPickerModel(options: options)
                errorMessage = nil
            } catch {
                picker = DailyPromotionPickerModel(options: [])
                errorMessage = String(localized: "Could not keep this photo in the chapter. Try again.", table: "Recent")
            }
        }
    }

    private var ctaTitle: String {
        switch picker.cta {
        case .keepInChapter(let name):
            String(localized: "Keep in “\(name)”", table: "Recent")
        case .keepInGeneric:
            String(localized: "Keep in Chapter", table: "Recent")
        }
    }

    private var momentSummaryCard: some View {
        let dateText = moment.displayDate.formatted(.dateTime.month(.abbreviated).day())
        let remark = moment.remarkText.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(alignment: .center, spacing: 12) {
            DailyMomentPreviewImage(momentID: moment.id, maxPixelSize: 180, cornerRadius: PhoneRadius.thumbnail)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(dateText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                if !remark.isEmpty {
                    Text(remark)
                        .font(PaperType.comment)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .phoneGroup()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("daily.promote.preview")
    }

    private func chapterSection(
        title: String,
        options: [DailyPromotionChapterOption],
        includesNewChapterRow: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    if index > 0 {
                        rowDivider
                    }
                    chapterRow(option)
                }
                if includesNewChapterRow {
                    if !options.isEmpty {
                        rowDivider
                    }
                    newChapterRow
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.group, style: .continuous))
            .phoneGroup()
        }
    }

    private func chapterRow(_ option: DailyPromotionChapterOption) -> some View {
        let isSelected = picker.selection == .existingChapter(tripID: option.id)
        let subtitle = Self.subtitle(for: option)

        return Button {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                picker.selectChapter(id: option.id)
                errorMessage = nil
            }
        } label: {
            HStack(alignment: .center, spacing: 12) {
                chapterCoverThumbnail(photoID: option.coverPhotoID)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Paper.ink)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                selectionIndicator(selected: isSelected)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(isSelected ? Paper.accent.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("daily.promote.chapter.\(option.id)")
    }

    private var newChapterRow: some View {
        let isExpanded = picker.isNewChapterExpanded
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    picker.selectNewChapter()
                    errorMessage = nil
                }
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                        .frame(width: 40, height: 40)
                        .background(
                            Paper.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
                        )
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("New Chapter…", tableName: "Recent")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Paper.accent)
                        Text("Create a chapter and keep this photo in it", tableName: "Recent")
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    if isExpanded {
                        selectionIndicator(selected: true)
                    } else {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Paper.muted)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isExpanded ? .isSelected : [])
            .accessibilityIdentifier("daily.promote.newChapter")

            if isExpanded {
                TextField(
                    String(localized: "Chapter name", table: "Recent"),
                    text: Binding(
                        get: { picker.newChapterName },
                        set: { picker.updateNewChapterName($0) }
                    )
                )
                .textFieldStyle(.paper)
                .submitLabel(.done)
                .onSubmit { if picker.canSubmit { submit() } }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .accessibilityIdentifier("daily.promote.newChapter.field")
            }
        }
    }

    @ViewBuilder
    private func chapterCoverThumbnail(photoID: String?) -> some View {
        if let photoID {
            RecentThumbnailView(
                photoID: photoID,
                size: CGSize(width: 40, height: 40),
                cornerRadius: PhoneRadius.thumbnail
            )
        } else {
            Image(systemName: "book.closed")
                .font(.subheadline)
                .foregroundStyle(Paper.muted)
                .frame(width: 40, height: 40)
                .background(
                    Paper.well,
                    in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
                )
                .accessibilityHidden(true)
        }
    }

    private func selectionIndicator(selected: Bool) -> some View {
        Group {
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body)
                    .imageScale(.large)
                    .foregroundStyle(Paper.accent)
            } else {
                Circle()
                    .strokeBorder(Paper.ink.opacity(0.22), lineWidth: 1.5)
                    .frame(width: 22, height: 22)
            }
        }
        .accessibilityHidden(true)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Paper.line)
            .frame(height: 0.5)
            .padding(.horizontal, 14)
            .accessibilityHidden(true)
    }

    private func submit() {
        guard let submission = picker.resolvedSubmission, !picker.isSubmitting else { return }
        picker.isSubmitting = true
        errorMessage = nil
        do {
            _ = try daily.promoteOwn(momentID: moment.id, to: submission)
            dismiss()
        } catch {
            picker.isSubmitting = false
            errorMessage = String(localized: "Could not keep this photo in the chapter. Try again.", table: "Recent")
        }
    }

    /// The dates, and that the chapter is shared if this device knows it is.
    /// A chapter not known to be shared gets no word about who sees it: another
    /// device can have shared it a moment ago, and the photo then reaches the
    /// other person.
    static func subtitle(for option: DailyPromotionChapterOption) -> String? {
        let dates = dateRangeString(start: option.startDate, end: option.endDate)
        guard option.isSharedWithPartner else { return dates }
        let shared = String(localized: "Shared chapter", table: "Recent")
        return dates.map { "\($0) · \(shared)" } ?? shared
    }

    private static func dateRangeString(start: Date?, end: Date?) -> String? {
        guard let a = start ?? end else { return nil }
        guard let b = end ?? start, !Calendar.current.isDate(a, inSameDayAs: b) else {
            return a.formatted(.dateTime.month(.abbreviated).day())
        }
        let first = min(a, b), last = max(a, b)
        return "\(first.formatted(.dateTime.month(.abbreviated).day())) – \(last.formatted(.dateTime.month(.abbreviated).day()))"
    }
}
