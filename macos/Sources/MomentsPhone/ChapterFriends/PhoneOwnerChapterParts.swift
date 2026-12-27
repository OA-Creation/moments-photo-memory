import MomentsCore
import SwiftUI

struct PhoneOwnerHeading: View {
    let text: String

    var body: some View {
        Text(text).font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).monospacedDigit().accessibilityAddTraits(.isHeader)
    }
}

struct PhoneOwnerNote: View {
    let text: String

    var body: some View {
        Text(text).font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
    }
}

/// What was not done and why; read out as it appears.
struct PhoneOwnerProblem: View {
    let steps: OwnerChapterSteps
    let hasFriends: Bool

    var body: some View {
        if let problem = steps.problem {
            let words: (what: String, why: String) = OwnerChapterText.problem(problem, hasFriends: hasFriends)
            VStack(alignment: .leading, spacing: 4) {
                PaperStatus(.problem, words.what)
                PhoneOwnerNote(text: words.why)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .phoneGroup()
            .padding(.horizontal, PhoneMetrics.screenInset)
            .padding(.vertical, 8)
            .background { Paper.raised.ignoresSafeArea() }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("owner-chapter.problem")
            .onAppear { PaperAnnouncement.post(words.what + " " + words.why) }
        }
    }
}

/// What every page of the sheet has: what went wrong stays at the bottom edge
/// wherever the page is scrolled to, and nothing can be changed or left while
/// something is being done.
struct PhoneOwnerPageBody<Content: View>: View {
    let steps: OwnerChapterSteps
    let hasFriends: Bool
    @ViewBuilder let content: Content

    var body: some View {
        PhoneSheetPage {
            VStack(alignment: .leading, spacing: 16) { content }.disabled(steps.isActing)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { PhoneOwnerProblem(steps: steps, hasFriends: hasFriends) }
        .navigationBarBackButtonHidden(steps.isActing)
    }
}

/// What has not happened for the friends yet, and that it goes on by itself.
struct PhoneOwnerWaiting: View {
    let chapter: FriendChapter

    var body: some View {
        let lines: [String] = OwnerChapterText.waiting(in: chapter)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { (line: String) in PaperStatus(.waiting, line) }
                PhoneOwnerNote(text: OwnerChapterText.goesOn(isOffline: chapter.isOffline))
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .phoneGroup()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("owner-chapter.waiting")
        }
    }
}

struct PhoneOwnerPhotoChoice: View {
    let choice: ChapterShareChoice
    let toggle: (String) -> Void
    let toggleAll: () -> Void

    var body: some View {
        HStack {
            PhoneOwnerHeading(text: String(localized: "Photos · \(choice.photosToSend.count) of \(choice.photoIDs.count) chosen", table: "ChapterFriends"))
            Spacer(minLength: 8)
            Button(action: toggleAll) {
                Text(choice.hasEveryPhoto ? String(localized: "Deselect All") : String(localized: "Select All"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Paper.accent)
                    .frame(minHeight: PhoneMetrics.control)
            }
            .buttonStyle(.borderless)
        }
        PhoneOwnerPhotoGrid {
            ForEach(Array(choice.photoIDs.enumerated()), id: \.element) { (index: Int, id: String) in
                PhoneOwnerPhotoTile(
                    libraryID: id, place: String(localized: "Photo \(index + 1) of \(choice.photoIDs.count)"),
                    isChosen: choice.chosenPhotos.contains(id)
                ) { toggle(id) }
            }
        }
    }
}

/// The words that go with the chosen photos, to read before sharing: one the
/// AI suggested and the owner kept is among them like any other.
struct PhoneOwnerWordsWithPhotos: View {
    let choice: ChapterShareChoice

    var body: some View {
        if !choice.wordsWithPhotos.isEmpty {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(choice.wordsWithPhotos) { (memory: ChapterShareChoice.PhotoWords) in
                        HStack(alignment: .top, spacing: 12) {
                            PhoneOwnerPhotoPicture(libraryID: memory.photoID).frame(width: 44).accessibilityHidden(true)
                            Text(memory.words.text).font(PaperType.memory).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
            } label: {
                Text(String(localized: "\(choice.wordsWithPhotos.count) memories go along with these photos", table: "ChapterFriends"))
                    .foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.leading)
            }
            .padding(14)
            .phoneGroup()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("owner-chapter.words-with-photos")
        }
    }
}

/// What stays out, named by kind and number.
struct PhoneOwnerLeftOut: View {
    let offer: ChapterOffer

    var body: some View {
        let lines: [String] = OwnerChapterText.leftOut(offer)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                PhoneOwnerHeading(text: String(localized: "Not shared", table: "ChapterFriends"))
                PhoneOwnerNote(text: lines.joined(separator: " · ")).accessibilityIdentifier("owner-chapter.left-out")
            }
        }
    }
}

struct PhoneOwnerPhotoGrid<Tiles: View>: View {
    @ViewBuilder var tiles: Tiles

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) { tiles }
    }
}

struct PhoneOwnerPhotoTile: View {
    let libraryID: String?
    /// The photo in the shared chapter, for one the library no longer has.
    var shared: (photoID: String, chapterID: FriendChapter.ID)?
    /// "Photo 3 of 12", read out.
    let place: String
    let isChosen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            PhoneOwnerPhotoPicture(libraryID: libraryID, shared: shared)
                .opacity(isChosen ? 1 : 0.55)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .imageScale(.large)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isChosen ? Paper.accent : Paper.shadow.opacity(0.35))
                        .padding(5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: place))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("owner-chapter.photo.\(libraryID ?? shared?.photoID ?? "")")
    }
}

/// From the library where it has the photo, else from the shared chapter.
struct PhoneOwnerPhotoPicture: View {
    let libraryID: String?
    var shared: (photoID: String, chapterID: FriendChapter.ID)?
    @Environment(PhoneActions.self) private var actions: PhoneActions?

    var body: some View {
        let known: String? = libraryID.flatMap { (id: String) -> String? in actions?.mediaPlaybackInfo(for: id) == nil ? nil : id }
        Paper.well
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { (proxy: GeometryProxy) in
                    if let known, proxy.size.width > 0 {
                        RecentThumbnailView(photoID: known, size: proxy.size, cornerRadius: PaperRadius.photo)
                    } else if let shared {
                        SharedChapterPicture(photoID: shared.photoID, chapterID: shared.chapterID)
                    }
                }
            }
            .clipShape(.rect(cornerRadius: PaperRadius.photo, style: .continuous))
    }
}
