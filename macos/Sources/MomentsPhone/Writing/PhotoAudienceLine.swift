import MomentsCore
import SwiftUI

/// The words of the "who can see this" line. The page says nothing for the
/// states ``PhotoAudience`` leaves out.
enum PhotoAudienceCopy {
    static func line(_ audience: PhotoAudience, partner: String) -> String {
        switch audience {
        case .bothOfUs: String(localized: "You can both see this", table: "MainWindow")
        case .onlyMe: String(localized: "Only you can see this", table: "MainWindow")
        case .afterJoining: String(localized: "\(partner) can see this after joining", table: "MainWindow")
        case .wordsSealed: String(localized: "\(partner) sees the photo, your words stay sealed", table: "MainWindow")
        }
    }

    static func whileWriting(_ audience: PhotoAudience, partner: String) -> String {
        switch audience {
        case .bothOfUs: String(localized: "Written here, you can both see it", table: "MainWindow")
        case .onlyMe: String(localized: "Written here, only you can see it", table: "MainWindow")
        case .afterJoining, .wordsSealed: line(audience, partner: partner)
        }
    }

    static func explanation(_ audience: PhotoAudience, partner: String, chapter: String) -> String {
        switch audience {
        case .bothOfUs:
            String(localized: "This is in your shared chapter “\(chapter)”. \(partner) can see the photo, your words (earlier versions too) and the replies.", table: "MainWindow")
        case .onlyMe:
            String(localized: "This isn’t in a shared chapter. It syncs only between your own devices. If you move it to one later, \(partner) can see the photo and what you wrote.", table: "MainWindow")
        case .afterJoining:
            String(localized: "This is in your shared chapter “\(chapter)”. Once \(partner) accepts your invitation, they can see the photo and what you wrote.", table: "MainWindow")
        case .wordsSealed:
            String(localized: "\(partner) can see the photo and that you wrote something. The words open once \(partner) has written too.", table: "MainWindow")
        }
    }
}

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
                avatar(isOwn: true)
                if audience != .onlyMe {
                    avatar(isOwn: false).opacity(audience == .afterJoining ? 0.42 : 1)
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

    private var why: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: PhotoAudienceCopy.line(audience, partner: partner))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Paper.ink)
            Text(verbatim: PhotoAudienceCopy.explanation(audience, partner: partner, chapter: chapterName ?? ""))
                .font(.subheadline)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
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
