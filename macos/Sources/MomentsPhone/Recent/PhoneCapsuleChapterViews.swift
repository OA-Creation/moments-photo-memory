import MomentsCore
import SwiftUI

// "About a chapter" in a time capsule letter: the row on the writing page, the
// page to choose from, and the chapter under an opened letter.

extension CapsuleChapterPicker {
    @MainActor
    init(shelf: ChapterShelf?, status: PhoneStatus?) {
        self.init(
            chapters: (shelf?.cards ?? []).map { card in
                CapsuleChapterOption(
                    id: card.id, name: card.name, startDate: card.startDate, endDate: card.endDate,
                    coverPhotoID: card.coverPhotoIDs.first, isShared: card.isShared
                )
            },
            sharing: status.map(Self.sharing) ?? .checking
        )
    }

    @MainActor
    static func sharing(_ status: PhoneStatus) -> Sharing {
        if status.facts.sharing != .none || status.sharingRole != .none { return .on }
        switch status.facts.account {
        case .signedOut, .unavailableInThisBuild: return .off
        default: return status.canStartSharing ? .off : .checking
        }
    }
}

struct PhoneCapsuleChapterRow: View {
    @Binding var tripID: String?
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(PhoneStatus.self) private var status: PhoneStatus?

    var body: some View {
        let picker = CapsuleChapterPicker(shelf: shelf, status: status)
        let chosen = picker.chapter(tripID)
        if picker.showsRow(selectedID: tripID) {
            NavigationLink {
                PhoneCapsuleChapterPage(tripID: $tripID)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "book").font(.subheadline).foregroundStyle(Paper.accent).accessibilityHidden(true)
                    Text("About a chapter", tableName: "Recent").font(.body).foregroundStyle(Paper.ink).layoutPriority(1)
                    Spacer(minLength: 8)
                    if let chosen {
                        PhoneCapsuleChapterCover(photoID: chosen.coverPhotoID, side: 24)
                        Text(chosen.name).font(.body).foregroundStyle(Paper.ink).lineLimit(1)
                    } else {
                        Text("None", tableName: "Recent").font(.body).foregroundStyle(Paper.muted)
                    }
                    Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
                }
                .padding(14).frame(minHeight: PhoneMetrics.control)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("capsule.seal.chapter")
        }
    }
}

struct PhoneCapsuleChapterPage: View {
    @Binding var tripID: String?
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?
    @Environment(PhoneStatus.self) private var status: PhoneStatus?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let picker = CapsuleChapterPicker(shelf: shelf, status: status)
        let found = picker.options(matching: query)
        PhoneSheetPage {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.subheadline).foregroundStyle(Paper.muted).accessibilityHidden(true)
                    TextField(String(localized: "Search chapters", table: "Recent"), text: $query).textFieldStyle(.plain).font(.body).foregroundStyle(Paper.ink)
                        .autocorrectionDisabled().accessibilityIdentifier("capsule.chapter.search")
                }.padding(14).background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                choiceRow(selected: picker.chapter(tripID) == nil, id: "capsule.chapter.none", action: { choose(nil) }) {
                    Text("None", tableName: "Recent").font(.body)
                }
                .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.group, style: .continuous)).phoneGroup()
                VStack(alignment: .leading, spacing: 8) {
                    if picker.listsSharedOnly {
                        Text("Shared chapters").font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).accessibilityAddTraits(.isHeader)
                    }
                    if found.isEmpty {
                        Text("No matching chapters").font(.subheadline).foregroundStyle(Paper.muted).padding(16).phoneGroup()
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(found) { option in
                                if option.id != found.first?.id { Divider().overlay(Paper.line) }
                                choiceRow(selected: option.id == tripID, id: "capsule.chapter.option.\(option.id)", action: { choose(option.id) }) {
                                    PhoneCapsuleChapterCover(photoID: option.coverPhotoID, side: 40)
                                    PhoneCapsuleChapterNameAndDates(option: option)
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.group, style: .continuous)).phoneGroup()
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("On the day you open the letter, you can go straight to this chapter.", tableName: "Recent")
                    if picker.listsSharedOnly {
                        Text("Only shared chapters are listed, so your partner can open it too.", tableName: "Recent")
                    }
                }
                .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationTitle(Text("About a chapter", tableName: "Recent"))
        .accessibilityIdentifier("capsule.chapter.page")
    }

    private func choose(_ id: String?) { tripID = id; dismiss() }

    private func choiceRow(selected: Bool, id: String, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                label()
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent).accessibilityHidden(true) }
            }
            .foregroundStyle(selected ? Paper.accent : Paper.ink)
            .padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: PhoneMetrics.control)
            .background(selected ? Paper.accent.opacity(0.08) : Color.clear).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier(id)
    }
}

/// Under an opened letter. Absent when no chapter was chosen or it is not on this iPhone.
struct PhoneCapsuleChapterLink: View {
    let tripID: String?
    let onOpen: (String) -> Void
    @Environment(ChapterShelf.self) private var shelf: ChapterShelf?

    var body: some View {
        if let option = CapsuleChapterPicker(shelf: shelf, status: nil).chapter(tripID) {
            Button { onOpen(option.id) } label: {
                HStack(spacing: 12) {
                    PhoneCapsuleChapterCover(photoID: option.coverPhotoID, side: 40)
                    PhoneCapsuleChapterNameAndDates(option: option)
                    Spacer(minLength: 8)
                    Text("Open Chapter", tableName: "Recent").font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).layoutPriority(1)
                    Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
                }
                .padding(.horizontal, 16).padding(.vertical, 12).phoneGroup().contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("capsule.read.openChapter")
        }
    }
}

private struct PhoneCapsuleChapterNameAndDates: View {
    let option: CapsuleChapterOption
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(option.name).font(.body).lineLimit(1)
            if let start = option.startDate ?? option.endDate {
                Text(ChapterDateRange.text(from: start, to: option.endDate ?? start, locale: locale, calendar: calendar))
                    .font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
            }
        }
    }
}

private struct PhoneCapsuleChapterCover: View {
    let photoID: String?
    let side: CGFloat

    var body: some View {
        if let photoID {
            RecentThumbnailView(photoID: photoID, size: CGSize(width: side, height: side), cornerRadius: PaperRadius.photo)
        } else {
            Image(systemName: "book.closed").font(.caption).foregroundStyle(Paper.muted).frame(width: side, height: side)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)).accessibilityHidden(true)
        }
    }
}
