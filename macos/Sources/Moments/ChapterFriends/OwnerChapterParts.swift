import MomentsCore
import SwiftUI

/// The small views of the owner's pages on the Mac.
struct OwnerHeading: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Paper.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

/// What was not done and why; read out as it appears.
struct OwnerProblemLine: View {
    let steps: OwnerChapterSteps
    let hasFriends: Bool

    var body: some View {
        if let problem = steps.problem {
            let words: (what: String, why: String) = OwnerChapterText.problem(problem, hasFriends: hasFriends)
            VStack(alignment: .leading, spacing: 4) {
                PaperStatus(.problem, words.what)
                Text(words.why).font(.callout).foregroundStyle(Paper.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .paperWell()
            .padding(.bottom, 12)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("owner-chapter.problem")
            .onAppear { PaperAnnouncement.post(words.what + " " + words.why) }
        }
    }
}

/// What every page of the sheet has: what went wrong stays above the part that
/// scrolls, and nothing can be changed while something is being done.
struct OwnerPageBody<Content: View>: View {
    let steps: OwnerChapterSteps
    let hasFriends: Bool
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OwnerProblemLine(steps: steps, hasFriends: hasFriends)
            ScrollView {
                VStack(alignment: .leading, spacing: spacing) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(steps.isActing)
            }
        }
    }
}

/// Photos to tick, with the count above them.
struct OwnerPhotoChoice: View {
    let choice: ChapterShareChoice
    let toggle: (String) -> Void
    let toggleAll: () -> Void

    var body: some View {
        HStack {
            OwnerHeading(String(localized: "Photos · \(choice.photosToSend.count) of \(choice.photoIDs.count) chosen", table: "ChapterFriends"))
            Spacer()
            Button(choice.hasEveryPhoto ? String(localized: "Deselect All") : String(localized: "Select All"), action: toggleAll)
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
        }
        OwnerPhotoGrid {
            ForEach(Array(choice.photoIDs.enumerated()), id: \.element) { (index: Int, id: String) in
                OwnerPhotoTile(
                    libraryID: id, place: String(localized: "Photo \(index + 1) of \(choice.photoIDs.count)"),
                    isChosen: choice.chosenPhotos.contains(id)
                ) { toggle(id) }
            }
        }
    }
}

/// The words that go with the chosen photos, to read before sharing: one the
/// AI suggested and the owner kept is among them like any other.
struct OwnerWordsWithPhotos: View {
    let choice: ChapterShareChoice

    var body: some View {
        if !choice.wordsWithPhotos.isEmpty {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(choice.wordsWithPhotos) { (memory: ChapterShareChoice.PhotoWords) in
                        HStack(alignment: .top, spacing: 10) {
                            OwnerPhotoPicture(libraryID: memory.photoID).frame(width: 40).accessibilityHidden(true)
                            Text(memory.words.text).font(PaperType.memory).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            } label: {
                Text(String(localized: "\(choice.wordsWithPhotos.count) memories go along with these photos", table: "ChapterFriends"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .paperWell()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("owner-chapter.words-with-photos")
        }
    }
}

/// What stays out, named by kind and number.
struct OwnerLeftOut: View {
    let offer: ChapterOffer

    var body: some View {
        let lines: [String] = OwnerChapterText.leftOut(offer)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                OwnerHeading(String(localized: "Not shared", table: "ChapterFriends"))
                Text(lines.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("owner-chapter.left-out")
            }
        }
    }
}

struct OwnerPhotoGrid<Tiles: View>: View {
    @ViewBuilder var tiles: Tiles

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) { tiles }
    }
}

/// One photo that can be ticked.
struct OwnerPhotoTile: View {
    let libraryID: String?
    /// The photo in the shared chapter, for one the library no longer has.
    var shared: (photoID: String, chapterID: FriendChapter.ID)?
    /// "Photo 3 of 12", read out before what is known of the photo.
    let place: String
    let isChosen: Bool
    let toggle: () -> Void
    @Environment(LibraryStore.self) private var store: LibraryStore?

    private var spoken: String {
        let taken: Date? = libraryID.flatMap { (id: String) -> MediaItem? in store?.liveItem(id: id) }?.captureDate
        return taken.map { (date: Date) -> String in place + ", " + date.formatted(date: .long, time: .shortened) } ?? place
    }

    var body: some View {
        Button(action: toggle) {
            OwnerPhotoPicture(libraryID: libraryID, shared: shared)
                .opacity(isChosen ? 1 : 0.55)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isChosen ? Paper.accent : Paper.shadow.opacity(0.35))
                        .padding(5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: spoken))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("owner-chapter.photo.\(libraryID ?? shared?.photoID ?? "")")
    }
}

/// From the library where it has the photo, else from the shared chapter.
struct OwnerPhotoPicture: View {
    let libraryID: String?
    var shared: (photoID: String, chapterID: FriendChapter.ID)?
    @Environment(LibraryStore.self) private var store: LibraryStore?

    var body: some View {
        let item: MediaItem? = libraryID.flatMap { (id: String) -> MediaItem? in store?.liveItem(id: id) }
        Group {
            if let item {
                ThumbnailView(item: item, width: 200, height: 200)
            } else if let shared {
                SharedChapterPicture(photoID: shared.photoID, chapterID: shared.chapterID)
            } else {
                Paper.well
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.rect(cornerRadius: PaperRadius.photo, style: .continuous))
    }
}
