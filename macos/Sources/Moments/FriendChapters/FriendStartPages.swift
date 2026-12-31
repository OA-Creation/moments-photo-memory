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
        PaperSheet(title) {
            VStack(alignment: .leading, spacing: 12) {
                if !flow.hasLanded { name }
                FriendStartFacts(facts: facts)
                if flow.left > 0 {
                    Text("\(flow.left) left.", tableName: "Friends")
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("friends.start.left")
                }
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.start.confirm")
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
                id: "what", symbol: round.photos.isEmpty ? "text.alignleft" : "photo", title: FriendStartWords.sentence(photos: round.photos.count, texts: round.words.count),
                detail: round.photos.isEmpty ? nil : String(
                    localized: "A copy is added with the date and time it was taken, but not the place.", table: "Friends"
                )
            ),
        ]
        if !flow.choice.failed.isEmpty {
            facts.append(.init(
                id: "failed", symbol: "exclamationmark.triangle", title: FriendStartWords.photos(flow.choice.failed.count),
                detail: String(localized: "This photo can’t be loaded now", table: "Friends")
            ))
        }
        if !round.photos.isEmpty {
            facts.append(.init(
                id: "size", symbol: "icloud", title: String(
                    localized: "About \(FriendStartWords.megabytes(round.bytes)) of your iCloud storage", table: "Friends"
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

/// What the person gets to know when it didn't work, or when nobody can tell.
/// Nothing here goes on by itself.
struct FriendStartTrouble: View {
    let flow: FriendStartFlow
    @AppStorage(AuthorNames.myNameKey) private var myName = ""

    var body: some View {
        PaperSheet(title) {
            VStack(alignment: .leading, spacing: 10) {
                if let reason {
                    PaperStatus(.info, reason.title)
                        .accessibilityIdentifier("friends.start.reason")
                    if let detail = reason.detail {
                        Text(verbatim: detail)
                            .font(.callout)
                            .foregroundStyle(Paper.muted)
                    }
                }
                // Not said while it isn't known, or when a round is in it.
                if flow.page != .notKnown, flow.isNothingThere {
                    Text("Nothing has been added yet.", tableName: "Friends")
                        .foregroundStyle(Paper.ink)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } footer: {
            if flow.mayRemove, !flow.isRemoving {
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
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.start.trouble")
    }

    private var title: String {
        switch flow.page {
        case .notKnown: String(localized: "Not known if it was added", table: "Friends")
        case .unfinished: String(localized: "Not settled yet", table: "Friends")
        default: String(localized: "Not added", table: "Friends")
        }
    }

    private var reason: (title: String, detail: String?)? {
        switch flow.trouble {
        case .storageFull?:
            let name: String = myName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return (String(localized: "\(name)’s iCloud is full", table: "Friends"), nil)
        case .wait?:
            return (String(localized: "No connection"), String(localized: "Check your connection and try again.", table: "Settings"))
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
        if photos > 0 || texts > 0 {
            let both: String = String(
                localized: "\(FriendStartWords.photos(photos)) and \(FriendStartWords.texts(texts)) from your partner", table: "Friends"
            )
            facts.append(.init(
                id: "partner", symbol: "person.2",
                title: photos > 0 && texts > 0 ? both : FriendStartWords.sentence(photos: photos, texts: texts),
                detail: String(localized: "Your partner can bring them after joining.", table: "Friends")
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
        // Named without a reason: there are no approved words for it yet.
        if omissions.otherPhotos > 0 {
            facts.append(.init(id: "photos", symbol: "photo", title: FriendStartWords.photos(omissions.otherPhotos)))
        }
        if omissions.otherTexts > 0 {
            facts.append(.init(id: "texts", symbol: "text.alignleft", title: FriendStartWords.texts(omissions.otherTexts)))
        }
        return facts
    }
}

/// The words the pages put together from numbers.
enum FriendStartWords {
    /// "12 photos · 4 texts". What there is none of isn't named.
    static func counts(photos: Int, texts: Int) -> String {
        photos > 0 && texts > 0 ? self.photos(photos) + " · " + self.texts(texts) : sentence(photos: photos, texts: texts)
    }

    /// "12 photos, 4 texts"
    static func sentence(photos: Int, texts: Int) -> String {
        guard texts > 0 else { return self.photos(photos) }
        let words: String = self.texts(texts)
        guard photos > 0 else { return words }
        let pictures: String = self.photos(photos)
        return String(localized: "\(pictures), \(words)", table: "Friends")
    }

    static func photos(_ count: Int) -> String { String(localized: "\(count) photos") }
    static func texts(_ count: Int) -> String { String(localized: "\(count) texts", table: "Friends") }

    /// Never less than the copies take: rounded up to a tenth, in Apple's MB.
    static func megabytes(_ bytes: Int) -> String {
        let tenths: Double = max(1, (Double(bytes) / 100_000).rounded(.up))
        return (tenths / 10).formatted(.number.precision(.fractionLength(0 ... 1))) + " MB"
    }
}
