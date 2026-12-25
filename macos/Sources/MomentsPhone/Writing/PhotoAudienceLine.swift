import MomentsCore
import SwiftUI

/// One small line under the place of an open photo: who can see it and the
/// words below. A tap says why, and opens the chapter that decides it.
struct PhotoAudienceLine: View {
    let audience: PhotoAudience
    var isWriting: Bool = false
    let myName: String
    let partnerName: String
    let chapterName: String?
    var onOpenChapter: (() -> Void)?

    @Environment(PhonePeople.self) private var people: PhonePeople?
    @State private var isShowingWhy = false

    private var partner: String { AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName) }
    private var text: String {
        isWriting ? PhotoAudienceCopy.whileWriting(audience, partner: partner) : PhotoAudienceCopy.line(audience, partner: partner)
    }

    var body: some View {
        CompactInlineHitArea(visualMinHeight: 22) {
            label
        } control: {
            Button { isShowingWhy = true } label: {
                label
                    .frame(minHeight: PhoneMetrics.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: text))
            .accessibilityHint(Text("Shows why", tableName: "MainWindow"))
            .accessibilityIdentifier("writing.audience")
            .popover(isPresented: $isShowingWhy) {
                why.presentationCompactAdaptation(.popover)
            }
        }
    }

    private var label: some View {
        HStack(spacing: 6) {
            HStack(spacing: -6) {
                if audience == .morePeople {
                    // The mark on a shared chapter's card: two faces would say two people.
                    Image(systemName: "person.2").font(.caption2).foregroundStyle(Paper.muted)
                } else {
                    avatar(isOwn: true)
                    if audience != .onlyMe {
                        avatar(isOwn: false).opacity(audience == .afterJoining ? 0.42 : 1)
                    }
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func avatar(isOwn: Bool) -> some View {
        PhoneAuthorInlineAvatar(
            face: PhoneAuthorInlineAvatar.faceImage(isOwn: isOwn, people: people),
            name: AuthorNames.label(isOwn: isOwn, myName: myName, partnerName: partnerName),
            isOwn: isOwn
        )
    }

    /// Scrolls only when the text is too large for the screen.
    private var why: some View {
        ViewThatFits(in: .vertical) {
            whyContent
            ScrollView(.vertical) { whyContent }
        }
    }

    private var whyContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: PhotoAudienceCopy.line(audience, partner: partner))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Paper.ink)
            if let why = PhotoAudienceCopy.explanation(audience, partner: partner, chapter: chapterName ?? "") {
                Text(verbatim: why)
                    .font(.subheadline)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let onOpenChapter, audience != .onlyMe {
                Button {
                    isShowingWhy = false
                    onOpenChapter()
                } label: {
                    Text("Open chapter", tableName: "MainWindow").frame(minHeight: PhoneMetrics.control)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Paper.accent)
                .accessibilityIdentifier("writing.audience.openChapter")
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.audience.why")
    }
}
