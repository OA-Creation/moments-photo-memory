import MomentsCore
import SwiftUI

/// Icon, a line and what it means, one under the other on a quiet base.
private struct FriendStartFacts: View {
    struct Fact: Identifiable {
        let id: String
        let symbol: String
        let title: String
        var detail: String?
    }

    let facts: [Fact]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(facts) { (fact: Fact) in
                if fact.id != facts.first?.id {
                    Rectangle().fill(Paper.rule).frame(height: 1)
                }
                HStack(spacing: 14) {
                    Image(systemName: fact.symbol)
                        .font(.title3)
                        .foregroundStyle(Paper.ink)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: fact.title)
                            .foregroundStyle(Paper.ink)
                        if let detail = fact.detail {
                            Text(verbatim: detail)
                                .font(.callout)
                                .foregroundStyle(Paper.muted)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("friends.start.fact.\(fact.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
    }
}

/// "What friends will see" (m04): the name, what goes along, how much it
/// really takes and who sees it. Later rounds ask only about their photos.
struct FriendStartConfirmation: View {
    @Bindable var flow: FriendStartFlow

    var body: some View {
        PaperSheet(title, titleID: "friends.start.confirm") {
            VStack(alignment: .leading, spacing: 12) {
                if !flow.hasLanded { name }
                FriendStartFacts(facts: facts)
                Text("Your own chapter stays as it is. Later changes there don’t change this one.", tableName: "Friends")
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            if flow.page == .sending {
                Button(String(localized: "Cancel")) { flow.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("friends.start.cancel")
            } else {
                Button(String(localized: "Back", table: "Friends")) { flow.back() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("friends.start.back")
            }
            Button(flow.hasLanded
                ? String(localized: "Add to chapter", table: "Friends") : String(localized: "Create shared chapter", table: "Friends")
            ) { Task { await flow.create() } }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(!flow.mayCreate)
                .accessibilityIdentifier("friends.start.create")
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        flow.hasLanded
            ? String(localized: "Add \(flow.round?.photos.count ?? 0) photos", table: "Friends")
            : String(localized: "What friends will see", table: "Friends")
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The name friends see", tableName: "Friends")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Paper.muted)
            TextField("", text: $flow.name)
                .textFieldStyle(.paper)
                .disabled(flow.stands || flow.page == .sending)
                .accessibilityLabel(String(localized: "The name friends see", table: "Friends"))
                .accessibilityIdentifier("friends.start.name")
            Text("Only for this shared chapter. It can’t be changed later.", tableName: "Friends")
                .font(.callout)
                .foregroundStyle(Paper.muted)
        }
    }

    private var facts: [FriendStartFacts.Fact] {
        guard let round = flow.round else { return [] }
        var facts: [FriendStartFacts.Fact] = [
            .init(
                id: "what", symbol: round.photos.isEmpty ? "text.alignleft" : "photo", title: what(round),
                detail: round.photos.isEmpty ? nil : [
                    String(localized: "A copy is added with the date and time it was taken, but not the place.", table: "Friends"), rest,
                ].compactMap { $0 }.joined(separator: "\n")
            ),
        ]
        let failed: Int = flow.choice.failed.count
        if failed > 0 {
            facts.append(.init(
                id: "failed", symbol: "exclamationmark.triangle", title: FriendWords.notLoaded(failed),
                detail: failed == 1
                    ? String(localized: "It’s left out for now, with the words under it. You can add it later.", table: "Friends")
                    : String(localized: "They’re left out for now, with the words under them. You can add them later.", table: "Friends")
            ))
        }
        if !round.photos.isEmpty {
            facts.append(.init(
                id: "size", symbol: "icloud", title: String(
                    localized: "About \(FriendWords.megabytes(round.bytes)) of your iCloud storage", table: "Friends"
                ), detail: String(localized: "Photos your friends add count here too.", table: "Friends")
            ))
        }
        facts.append(.init(
            id: "who", symbol: "person.2", title: String(localized: "Everyone you approve can see it", table: "Friends"),
            detail: String(localized: "They can write, add and save photos. People who join later see what came before.", table: "Friends")
        ))
        return facts
    }
}

private extension FriendStartConfirmation {
    /// "60 photos and 4 texts first", while others wait (29-m2).
    func what(_ round: FriendStartChoice.Round) -> String {
        guard flow.waiting > 0, !round.photos.isEmpty else { return FriendCounts.sentence(photos: round.photos.count, texts: round.words.count) }
        let photos: String = FriendCounts.photos(round.photos.count)
        guard !round.words.isEmpty else { return String(localized: "\(photos) first", table: "Friends") }
        let texts: String = FriendCounts.texts(round.words.count)
        return String(localized: "\(photos) and \(texts) first", table: "Friends")
    }

    /// 60 is `FriendPostLimit.measured.photos`. Fewer go if they are large.
    var rest: String? {
        let waiting: Int = flow.waiting
        guard waiting > 0 else { return nil }
        return flow.hasLanded
            ? String(localized: "\(waiting) left.", table: "Friends")
            : String(localized: "Up to 60 at a time. Once it’s ready, add the other \(waiting) with one more click.", table: "Friends")
    }
}

/// What the person gets to know when it didn't work, or when nobody can tell.
/// Nothing here goes on by itself.
struct FriendStartTrouble: View {
    let flow: FriendStartFlow

    var body: some View {
        let mayRemove: Bool = flow.mayRemove && !flow.isRemoving
        PaperSheet(title, titleID: "friends.start.trouble") {
            VStack(alignment: .leading, spacing: 10) {
                if let reason { FriendStartFacts(facts: [reason]) }
                // Beside three buttons there is no room for it.
                if mayRemove { nothingAdded }
            }
            .fixedSize(horizontal: false, vertical: true)
        } footer: {
            if !mayRemove { nothingAdded.frame(maxWidth: .infinity, alignment: .leading) }
            if mayRemove {
                Button(String(localized: "Remove")) { Task { await flow.remove() } }
                    .disabled(flow.isWorking)
                    .accessibilityIdentifier("friends.start.removeEmpty")
            }
            Button(String(localized: "Not now", table: "Friends")) { flow.cancel() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("friends.start.notNow")
            Button(flow.page == .notAdded || flow.isRemoving
                ? String(localized: "Try again", table: "Friends") : String(localized: "Check", table: "Friends")
            ) {
                if flow.isRemoving { Task { await flow.remove() } } else if flow.page == .notAdded { flow.tryAgain() } else { Task { await flow.check() } }
            }
            .buttonStyle(.borderedProminent)
            .tint(Paper.accent)
            .keyboardShortcut(.defaultAction)
            .disabled(flow.isWorking)
            .accessibilityIdentifier("friends.start.again")
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Not said while it isn't known, or when a round is in it.
    @ViewBuilder
    private var nothingAdded: some View {
        if flow.page != .notKnown, flow.isNothingThere {
            Text("Nothing has been added yet.", tableName: "Friends")
                .foregroundStyle(Paper.muted)
                .accessibilityIdentifier("friends.start.nothingAdded")
        }
    }

    private var title: String {
        switch flow.page {
        case .notKnown: String(localized: "Not known if it was added", table: "Friends")
        case .unfinished: String(localized: "Not settled yet", table: "Friends")
        default:
            flow.isNotCreated
                ? String(localized: "It wasn’t created", table: "Friends") : String(localized: "Not added", table: "Friends")
        }
    }

    private var reason: FriendStartFacts.Fact? {
        switch flow.trouble {
        case .storageFull?:
            // Words alone take next to nothing.
            let bytes: Int = flow.round?.bytes ?? 0
            let size: String = FriendWords.megabytes(bytes)
            return .init(
                id: "reason", symbol: "icloud", title: String(localized: "Your iCloud storage is full", table: "Friends"),
                detail: bytes == 0
                    ? String(localized: "Free up some space in System Settings, then try again. Your choices are kept.", table: "Friends")
                    : String(localized: "This needs about \(size). Free up some space in System Settings, then try again. Your choices are kept.", table: "Friends")
            )
        case .wait?:
            return .init(
                id: "reason", symbol: "clock", title: String(localized: "No connection"),
                detail: String(localized: "Check your connection and try again.", table: "Settings")
            )
        default: return nil
        }
    }
}

/// "Not included" (m03): what stays out, and why.
struct FriendStartOmissionsSheet: View {
    let omissions: FriendStartOmissions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PaperSheet(String(localized: "Not included", table: "Friends")) {
            FriendStartFacts(facts: facts)
        } footer: {
            Button(String(localized: "OK")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("friends.start.omissions.close")
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.start.omissions.sheet")
    }

    private var facts: [FriendStartFacts.Fact] {
        let photos: Int = omissions.partnersPhotos, texts: Int = omissions.partnersTexts
        var facts: [FriendStartFacts.Fact] = []
        if photos > 0, texts > 0 {
            facts.append(.init(
                id: "partner", symbol: "person.2", title: String(
                    localized: "\(FriendCounts.photos(photos)) and \(FriendCounts.texts(texts)) from your partner", table: "Friends"
                ), detail: String(localized: "Your partner can bring them after joining.", table: "Friends")
            ))
        } else if photos > 0 {
            facts.append(.init(
                id: "partner", symbol: "person.2", title: String(localized: "\(photos) photos from your partner", table: "Friends"),
                detail: photos == 1
                    ? String(localized: "Your partner can bring it after joining. (photo)", table: "Friends")
                    : String(localized: "Your partner can bring them after joining.", table: "Friends")
            ))
        } else if texts > 0 {
            facts.append(.init(
                id: "partner", symbol: "person.2", title: String(localized: "\(texts) texts from your partner", table: "Friends"),
                detail: texts == 1
                    ? String(localized: "Your partner can bring it after joining. (text)", table: "Friends")
                    : String(localized: "Your partner can bring them after joining.", table: "Friends")
            ))
        }
        if omissions.sealedTexts > 0 {
            facts.append(.init(
                id: "sealed", symbol: "clock", title: String(localized: "\(omissions.sealedTexts) sealed texts", table: "Friends"),
                detail: String(localized: "It isn’t time to open it yet.", table: "Friends")
            ))
        }
        if omissions.videos > 0 {
            facts.append(.init(
                id: "videos", symbol: "video", title: String(localized: "\(omissions.videos) videos", table: "Friends"),
                detail: String(localized: "Only photos can be added for now.", table: "Friends")
            ))
        }
        if omissions.privateTexts > 0 {
            facts.append(.init(
                id: "private", symbol: "pencil", title: String(localized: "\(omissions.privateTexts) private texts", table: "Friends"),
                detail: String(localized: "Private words are never shown to friends.", table: "Friends")
            ))
        }
        if omissions.syncingTexts > 0 {
            facts.append(.init(
                id: "syncing", symbol: "clock", title: String(localized: "\(omissions.syncingTexts) texts still syncing", table: "Friends"),
                detail: omissions.syncingTexts == 1
                    ? String(localized: "Add it once it has synced.", table: "Friends")
                    : String(localized: "Add them once they have synced.", table: "Friends")
            ))
        }
        // Named without a reason: there are no approved words for it yet.
        if omissions.otherPhotos > 0 {
            facts.append(.init(id: "photos", symbol: "photo", title: FriendCounts.photos(omissions.otherPhotos)))
        }
        if omissions.otherTexts > 0 {
            facts.append(.init(id: "texts", symbol: "text.alignleft", title: FriendCounts.texts(omissions.otherTexts)))
        }
        return facts
    }
}
