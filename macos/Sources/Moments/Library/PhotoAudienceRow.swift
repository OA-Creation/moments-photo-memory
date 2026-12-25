// high-risk: privacy: says whether the other person can see a photo and the words below it
import MomentsCore
import SwiftUI

/// Who can see the photo in the viewer, as the iPhone works it out
/// (``PhotoAudience``), from what this Mac knows.
@MainActor
enum MacPhotoAudience {
    /// What the line says, counting everybody shared with: ``resolve`` answers
    /// only while nobody but today's partner is concerned.
    static func resolve(
        photos: [MediaItem], sharing: SharingController?, sentPhotoIDs: Set<String>?, people: (any PeopleSharing)?
    ) -> PhotoAudience? {
        guard let people, let photo = photos.first else { return nil }
        switch PeopleAudience.resolve(people, chapterID: photo.trip?.id ?? photo.tripID) {
        case .partnerOnly: return resolve(photos: photos, sharing: sharing, sentPhotoIDs: sentPhotoIDs)
        case .notKnown: return nil
        case .morePeople: return .morePeople
        }
    }

    /// - Parameters:
    ///   - photos: the photo and its folded counterparts.
    ///   - sentPhotoIDs: what ``DailySentPhotos`` answered; nil while not known.
    static func resolve(
        photos: [MediaItem], sharing: SharingController?, sentPhotoIDs: Set<String>?,
        saysOnlyMe: Bool = PhotoAudience.saysOnlyMe
    ) -> PhotoAudience? {
        guard let sharing, let photo = photos.first, !sharing.mayJoinAnotherShare else { return nil }
        let state: SyncStatusFacts.Sharing
        switch sharing.phase {
        case .invited: state = .invited
        case .shared: state = .joined
        case .unavailable, .checking, .signedOut, .notShared: return nil
        }
        let ids = Set(photos.map(\.id))
        let chapterID: String? = photo.trip?.id ?? photo.tripID
        let sharedChapterIDs: Set<String> = switch sharing.phase {
        case .shared(isOwner: false): sharing.effectiveSharedTripIDs
        default: sharing.sharedTripIDs
        }
        let words = WordsAudience.resolve(
            account: .signedIn, sharing: state, isShareStateSettled: true,
            sharedChapterIDs: sharedChapterIDs, zoneChapterIDs: sharing.effectiveSharedTripIDs,
            chapterID: chapterID,
            isOnOtherPersonsPhoto: photos.contains { !SyncModelCoding.isOwnPhoto($0) },
            isChapterMissing: chapterID != nil && photo.trip == nil
        )
        return PhotoAudience.resolve(
            sharing: state, words: words,
            isPhotoInSharedZone: sharing.sharedZoneHolds(photoIDs: ids),
            isChapterShared: chapterID.map(sharedChapterIDs.contains) ?? false,
            areOwnWordsSealed: areOwnWordsWaiting(on: photos),
            mayBeInDaily: sentPhotoIDs.map { !$0.isDisjoint(with: ids) } ?? true,
            saysOnlyMe: saysOnlyMe
        )
    }

    /// Own words that open only once the other person has written too.
    private static func areOwnWordsWaiting(on photos: [MediaItem]) -> Bool {
        guard MacCoupleRitualPolicy.isEnabled else { return false }
        let written = photos.flatMap(\.memories).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return written.contains { $0.isOwn && $0.isSealedUntilBothWritten } && !written.contains { !$0.isOwn }
    }
}

/// One small line under the chapter in the viewer's info column: who can see
/// the photo and the words below. A click says why, and opens the chapter
/// that decides it.
struct PhotoAudienceRow: View {
    let audience: PhotoAudience
    let chapterName: String?
    let onOpenChapter: (() -> Void)?

    @Environment(LibraryStore.self) private var store
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var myFace: FaceObservation?
    @State private var partnerFace: FaceObservation?
    @State private var isShowingWhy = false

    private static let faceSize: CGFloat = 20
    private var partner: String { AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName) }

    var body: some View {
        Button { isShowingWhy = true } label: {
            HStack(spacing: 6) {
                HStack(spacing: -6) {
                    if audience == .morePeople {
                        // The mark on a shared chapter's card: two faces would say two people.
                        Image(systemName: "person.2.fill").font(.caption2).foregroundStyle(LibraryPalette.muted)
                    } else {
                        avatar(isOwn: true)
                        if audience != .onlyMe {
                            avatar(isOwn: false).opacity(audience == .afterJoining ? 0.42 : 1)
                        }
                    }
                }
                .accessibilityHidden(true)
                Text(verbatim: PhotoAudienceCopy.line(audience, partner: partner))
                    .font(.caption)
                    .foregroundStyle(LibraryPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: PhotoAudienceCopy.line(audience, partner: partner)))
        .accessibilityHint(Text("Shows why", tableName: "MainWindow"))
        .accessibilityIdentifier("viewer.audience")
        .popover(isPresented: $isShowingWhy, arrowEdge: .bottom) { why }
        .task {
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            myFace = await PartnerAvatarResolver.resolve(role: .me, store: store)
            partnerFace = await PartnerAvatarResolver.resolve(store: store)
        }
    }

    @ViewBuilder
    private func avatar(isOwn: Bool) -> some View {
        let tint: Color = isOwn ? Paper.accent : Paper.partner
        if let face = isOwn ? myFace : partnerFace {
            PersonFace(face: face, size: Self.faceSize)
        } else {
            Circle()
                .fill(Paper.canvas)
                .overlay { Circle().fill(tint.opacity(0.18)) }
                .overlay {
                    Text(verbatim: AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName).prefix(1).uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: Self.faceSize, height: Self.faceSize)
        }
    }

    /// Scrolls only when the text is too large for the screen.
    private var why: some View {
        ViewThatFits(in: .vertical) {
            whyContent
            ScrollView(.vertical) { whyContent }
        }
    }

    private var whyContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: PhotoAudienceCopy.line(audience, partner: partner))
                .font(.headline)
                .foregroundStyle(Paper.ink)
            if let why = PhotoAudienceCopy.explanation(audience, partner: partner, chapter: chapterName ?? "") {
                Text(verbatim: why)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let onOpenChapter, audience != .onlyMe {
                Button(String(localized: "Open chapter", table: "MainWindow")) {
                    isShowingWhy = false
                    onOpenChapter()
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .accessibilityIdentifier("viewer.audience.openChapter")
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewer.audience.why")
    }
}
