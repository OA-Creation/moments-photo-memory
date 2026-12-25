import MomentsCore
import SwiftUI

/// Settings › Sharing with one row for each person (approved mock-ups 07 and
/// 12). "My name and picture" comes above the link row with PR 7b.
struct SharePeoplePage: View {
    let sharing: any PeopleSharing
    let onOpen: (SharedPerson.ID) -> Void
    let onInvitePartner: () -> Void
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var steps = PeopleSharingSteps()
    @State private var isChoosingChapters = false
    @State private var withdrawing: SharePeopleAsked?
    @State private var chaptersForLink: Set<String> = []

    var body: some View {
        List {
            SharePeopleWaiting(sharing: sharing)
            if !sharing.people.isEmpty {
                Section {
                    ForEach(sharing.people.map(shelf.shown)) { (person: SharedPerson) in
                        row(person).disabled(person.state == .closing || steps.isBusy).sharePeopleRow()
                    }
                } header: { Text("Recording together with").sharePeopleHeader() }
            }
            SharePeopleProblem(steps: steps, sharing: sharing)
            if sharing.canInvite {
                SharePeopleLinkRow(isBusy: steps.isBusy) { isChoosingChapters = true }
            } else if PeopleSharingText.invitesPartnerAsToday(sharing) {
                Button("Invite Partner…", action: onInvitePartner)
                    .font(.body.weight(.medium)).foregroundStyle(Paper.accent)
                    .accessibilityIdentifier("sharePeople.invitePartner")
                    .sharePeopleRow()
            }
        }
        .sharePeopleList()
        .navigationTitle("Sharing").navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("sharePeople.page")
        // The link is made once the list of chapters is gone, so that the
        // share sheet does not meet it on its way out.
        .sheet(isPresented: $isChoosingChapters, onDismiss: makeLink) {
            PhoneShareChaptersPickerView(ownChapters: ownChapters, sharedIDs: []) { (chosen: Set<String>, _: Set<String>) in
                chaptersForLink = chosen
            }
        }
        .sharePeopleLinkSheet(steps)
        .sharePeoplePageShown(steps, sharing: sharing)
        .sharePeopleQuestion($withdrawing) { (answered: SharePeopleAsked) in run(.withdraw(answered.personID)) }
    }

    private var ownChapters: [ChapterCard] {
        shelf.cards.filter { (card: ChapterCard) -> Bool in PhoneShareChapterOwnership.isOwnChapter(card, shelf: shelf, actions: actions) }
    }

    private func makeLink() {
        guard !chaptersForLink.isEmpty else { return }
        run(.link(tripIDs: chaptersForLink, localPersonID: nil))
        chaptersForLink = []
    }

    private func run(_ step: PeopleSharingSteps.Step) {
        Task { await steps.run(step, with: sharing) }
    }

    @ViewBuilder
    private func row(_ person: SharedPerson) -> some View {
        let name: String = PeopleSharingText.name(of: person, partnerName: partnerName)
        switch person.state {
        case .waiting:
            let chapters: [String] = shelf.cards.filter { (card: ChapterCard) -> Bool in person.tripIDs.contains(card.id) }.map(\.name)
            let line: String = person.knowsTrips ? PeopleSharingText.waitingLine(chapterNames: chapters, count: person.tripIDs.count) : ""
            SharePeopleRow(title: String(localized: "Waiting for the link to be opened", table: "Sharing"), line: line) {
                SharePeopleFace(person: person)
            } trailing: {
                SharePeopleRowButton(
                    title: String(localized: "Withdraw", table: "Sharing"), label: line,
                    identifier: "sharePeople.withdraw.\(person.id.key)", isRunning: steps.running == .withdraw(person.id)
                ) {
                    withdrawing = SharePeopleAsked(question: PeopleSharingText.withdrawQuestion(line: line), personID: person.id, tripID: nil)
                }
                .disabled(steps.isBusy)
            }
        case .left:
            SharePeopleRow(title: name, line: PeopleSharingText.line(for: person)) {
                SharePeopleFace(person: person)
            } trailing: {
                if sharing.canInvite {
                    SharePeopleRowButton(
                        title: String(localized: "Send a new link…", table: "Sharing"), label: name,
                        identifier: "sharePeople.newLink.\(person.id.key)", isRunning: steps.running == .newLink(person.id)
                    ) { run(.newLink(person.id)) }
                }
            }
        case .joined, .closing:
            Button { onOpen(person.id) } label: {
                SharePeopleRow(title: name, line: PeopleSharingText.line(for: person), endsWithIcon: true) {
                    SharePeopleFace(person: person)
                } trailing: {
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("sharePeople.person.\(person.id.key)")
        }
    }
}

/// One person's page (approved mock-ups 08 and 10). "Person in your photos"
/// comes at the top with PR 8b. Somebody who shares with this person has
/// their chapters here and the way to leave, in the words the app has today.
struct SharePersonPage: View {
    let sharing: any PeopleSharing
    let personID: SharedPerson.ID
    @Environment(\.dismiss) private var dismiss
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var steps = PeopleSharingSteps()
    @State private var asked: SharePeopleAsked?
    @State private var isAddingChapters = false
    /// Nil: not known. Then nothing may say that everything was sent.
    @State private var unsent: Int? = 0
    @State private var isCountingUnsent = false
    @State private var confirmLeave = false

    private var person: SharedPerson? {
        sharing.people.first { (other: SharedPerson) -> Bool in
            other.id == personID && (other.state == .joined || other.state == .closing)
        }
    }

    var body: some View {
        List {
            if let person {
                let name: String = PeopleSharingText.name(of: person, partnerName: partnerName)
                SharePeopleWaiting(sharing: sharing)
                if person.knowsTrips { chapters(of: person, name: name) }
                SharePeopleProblem(steps: steps, sharing: sharing)
                Button(role: .destructive) { askToEnd(person, name: name) } label: {
                    (person.isMine ? Text("Stop sharing with \(name)…", tableName: "Sharing") : Text("Leave sharing", tableName: "Settings"))
                        .font(.body.weight(.medium)).foregroundStyle(Paper.accent).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                }
                .disabled(person.state == .closing || steps.isBusy || isCountingUnsent)
                .accessibilityIdentifier("sharePeople.end")
                .sharePeopleBareRow()
            }
        }
        .sharePeopleList()
        .navigationTitle(Text(verbatim: person.map { PeopleSharingText.name(of: $0, partnerName: partnerName) } ?? ""))
        .navigationSubtitle(Text(verbatim: since))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("sharePeople.personPage")
        .onChange(of: person == nil) { (_: Bool, isGone: Bool) in if isGone { dismiss() } }
        .sheet(isPresented: $isAddingChapters) {
            PhoneShareChaptersPickerView(ownChapters: chaptersToAdd, sharedIDs: []) { (chosen: Set<String>, _: Set<String>) in
                if !chosen.isEmpty { run(.chapters(chosen, shared: true, with: [personID])) }
            }
        }
        .sharePeopleQuestion($asked) { (answered: SharePeopleAsked) in
            if let tripID = answered.tripID {
                run(.chapters([tripID], shared: false, with: [answered.personID]))
            } else {
                run(.stop(answered.personID))
            }
        }
        .confirmationDialog(leaveTitle, isPresented: $confirmLeave, titleVisibility: .visible) {
            // Not offered while it isn't known: this iPhone can't send first then.
            if waiting > 0 {
                Button(String(localized: "Sync first, then leave")) { run(.leave(personID, sendingFirst: true)) }
            }
            Button(leaveConfirm, role: .destructive) { run(.leave(personID, sendingFirst: false)) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            if unsent == nil {
                Text(verbatim: PeopleSharingText.unsentIsNotKnown)
            } else if waiting > 0 {
                Text("Sync first, then leave, so your partner gets the last things you wrote. Without a connection, you need to get online before you can leave.")
            } else {
                Text("The shared chapters disappear from this iPhone. What you wrote has already been synced and stays with your partner. To join again, ask for a new invitation.", tableName: "Settings")
            }
        }
    }

    private var since: String {
        guard let since = person?.since else { return "" }
        return String(localized: "Joined \(since.formatted(.dateTime.year().month()))", table: "Settings")
    }

    private var chaptersToAdd: [ChapterCard] {
        let shared: Set<String> = person?.tripIDs ?? []
        return shelf.cards.filter { (card: ChapterCard) -> Bool in
            !shared.contains(card.id) && PhoneShareChapterOwnership.isOwnChapter(card, shelf: shelf, actions: actions)
        }
    }

    private func chapters(of person: SharedPerson, name: String) -> some View {
        let shared: [ChapterCard] = shelf.cards.filter { (card: ChapterCard) -> Bool in person.tripIDs.contains(card.id) }
        let title: String = person.isMine ? String(localized: "Shared chapters") : String(localized: "Chapters you received")
        return Section {
            ForEach(shared) { (card: ChapterCard) in
                SharePeopleRow(title: card.name, line: card.sharePeopleLine) {
                    PhoneShareChapterThumb(card: card)
                } trailing: {
                    if person.isMine {
                        SharePeopleRowButton(
                            title: String(localized: "Stop sharing…"), label: card.name, identifier: "sharePeople.unshare.\(card.id)"
                        ) { ask(card, person: person, name: name) }
                    }
                }
                .sharePeopleRow()
            }
            if person.isMine {
                Button { isAddingChapters = true } label: {
                    Text("Add chapters…").font(.body.weight(.medium)).foregroundStyle(Paper.accent)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("sharePeople.addChapters")
                .sharePeopleRow()
            }
        } header: { Text(verbatim: shelf.shown(person).knowsTrips ? "\(title) · \(shared.count)" : title).sharePeopleHeader() }
        .disabled(person.state == .closing || steps.isBusy)
    }

    private func ask(_ card: ChapterCard, person: SharedPerson, name: String) {
        let others: [String] = sharing.people(sharing: card.id)
            .filter { (other: SharedPerson) -> Bool in other.id != person.id && other.state == .joined }
            .map { (other: SharedPerson) -> String in PeopleSharingText.name(of: other, partnerName: partnerName) }
        asked = SharePeopleAsked(
            question: PeopleSharingText.unshareQuestion(name: name, chapter: card.name, others: others),
            personID: person.id, tripID: card.id
        )
    }

    private func askToEnd(_ person: SharedPerson, name: String) {
        guard !person.isMine else {
            asked = SharePeopleAsked(
                question: PeopleSharingText.stopQuestion(name: name, count: shelf.shown(person).knowsTrips ? person.tripIDs.count : 0), personID: person.id, tripID: nil
            )
            return
        }
        isCountingUnsent = true
        Task {
            unsent = await sharing.unsentChanges(for: person.id)
            isCountingUnsent = false
            confirmLeave = true
        }
    }

    private var waiting: Int { unsent ?? 0 }

    private var leaveTitle: String {
        waiting > 0 ? String(localized: "\(waiting) changes haven't been sent yet") : String(localized: "Leave the share?")
    }

    private var leaveConfirm: String {
        waiting > 0 ? String(localized: "Leave anyway (these \(waiting) won't be sent)") : String(localized: "Leave")
    }

    private func run(_ step: PeopleSharingSteps.Step) {
        Task { await steps.run(step, with: sharing) }
    }
}

/// An opened link before anything is joined (approved mock-up 04). One's own
/// name and picture, what they are for, and joining without the picture come
/// with PR 7b, which is what sends them: until then the card must not say so.
struct JoinShareCard: View {
    let invitation: OpenedInvitation
    let sharing: any PeopleSharing
    @State private var steps = PeopleSharingSteps()

    var body: some View {
        // Who invites is not known before 7b, so this is the word for anyone.
        let name: String = AuthorNames.label(isOwn: false, myName: "", partnerName: "")
        PhoneNavigationSheet {
            List {
                SharePeopleProblem(steps: steps, sharing: sharing)
                if steps.problem == nil {
                    PhoneActionButton(String(localized: "Join", table: "Sharing")) {
                        Task { await steps.run(.join(invitation), with: sharing) }
                    }
                    .disabled(steps.isBusy)
                    .accessibilityIdentifier("sharePeople.join")
                    .sharePeopleBareRow()
                }
            }
            .sharePeopleList()
            .navigationTitle(Text("Join \(name)’s share", tableName: "Sharing"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { sharing.dismissInvitation() }.disabled(steps.isBusy).accessibilityIdentifier("sharePeople.join.close")
                }
            }
            .accessibilityIdentifier("sharePeople.joinCard")
        }
        .phoneSheetFillsScreen()
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(steps.isBusy)
    }
}
