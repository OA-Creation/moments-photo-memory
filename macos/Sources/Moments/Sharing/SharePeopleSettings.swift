// high-risk: sharing: the people shared with in Settings, one person's page, stopping, and joining
import MomentsCore
import SwiftUI

/// 「结伴的人」 in Settings: one row for everybody, also while the feature is
/// off, so that whoever has access can be stopped.
struct SharePeopleRows: View {
    let sharing: any PeopleSharing
    /// The chapters that can be shared, and all of them for their names.
    let ownTrips: [Trip]
    let trips: [Trip]
    /// Today's page below shows the person in today's share itself.
    var showsFirst = true
    @State private var isChoosing = false
    @State private var steps = PeopleSharingSteps()
    @State private var anchor = SharingPickerAnchor.Holder()

    var body: some View {
        SharePeopleWaitingLine(sharing: sharing)
        ForEach(listed) { (person: SharedPerson) in
            SharePeopleSettingsRow(sharing: sharing, person: person, ownTrips: ownTrips, trips: trips)
        }
        // 「我的名字和头像」 has its row here with PR 7.
        if sharing.canInvite {
            Button(String(localized: "Send a link to someone else…", table: "Sharing")) {
                steps.forgetProblem()
                steps.link = nil
                isChoosing = true
            }
            .buttonStyle(.link)
            .foregroundStyle(Paper.accent)
            .background(SharingPickerAnchor(holder: anchor))
            .accessibilityIdentifier("sharing.people.link")
            .sheet(isPresented: $isChoosing, onDismiss: { SharePeopleLinkPanel.show(from: anchor.view, steps: steps) }) {
                SharePeopleChaptersSheet(trips: ownTrips, button: String(localized: "Send link…", table: "Sharing"), steps: steps) { (chosen: Set<String>) in
                    if await steps.run(.link(tripIDs: chosen, localPersonID: nil), with: sharing) { isChoosing = false }
                }
            }
        }
    }
}

private extension SharePeopleRows {
    var listed: [SharedPerson] {
        showsFirst ? sharing.people : sharing.people.filter { (person: SharedPerson) -> Bool in person.id != .first }
    }
}

private struct SharePeopleSettingsRow: View {
    let sharing: any PeopleSharing
    let person: SharedPerson
    let ownTrips: [Trip]
    let trips: [Trip]
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var isOpen = false
    @State private var isWithdrawing = false
    @State private var steps = PeopleSharingSteps()
    @State private var anchor = SharingPickerAnchor.Holder()

    var body: some View {
        let name: String = PeopleSharingText.name(of: person, partnerName: partnerName)
        VStack(alignment: .leading, spacing: 6) {
            switch person.state {
            case .waiting:
                SharePeopleRow(name: String(localized: "Waiting for the link to be opened", table: "Sharing"), detail: chapterNames) {
                    SharePeopleFace(name: "?")
                } trailing: {
                    link(String(localized: "Withdraw", table: "Sharing"), "withdraw") { isWithdrawing = true }
                }
            case .left:
                SharePeopleRow(name: name, detail: PeopleSharingText.line(for: counted)) {
                    SharePeopleFace(name: name)
                } trailing: {
                    if sharing.canInvite {
                        link(String(localized: "Send a new link…", table: "Sharing"), "again") { await sendAgain() }
                    }
                }
            case .joined, .closing:
                Button { isOpen = true } label: {
                    SharePeopleRow(name: name, detail: PeopleSharingText.line(for: counted)) {
                        SharePeopleFace(name: name)
                    } trailing: {
                        Image(systemName: "chevron.right").foregroundStyle(Paper.muted).accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .disabled(person.state == .closing)
                .accessibilityIdentifier("sharing.people.\(person.id.identifier)")
            }
            SharePeopleProblemLine(steps: steps)
        }
        .background(SharingPickerAnchor(holder: anchor))
        .confirmationDialog(withdrawal.title, isPresented: $isWithdrawing, titleVisibility: .visible) {
            Button(withdrawal.confirm, role: .destructive) {
                Task { await steps.run(.withdraw(person.id), with: sharing) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(withdrawal.message)
        }
        // Their page would go on saying that they see something.
        .onChange(of: hasPage) { (_: Bool, has: Bool) -> Void in if !has { isOpen = false } }
        .sheet(isPresented: $isOpen) {
            SharePeoplePersonSheet(sharing: sharing, person: person, ownTrips: ownTrips, trips: trips)
        }
    }

    private var counted: SharedPerson { SharePeople.counted(person, existing: Set(trips.map(\.id)), in: sharing) }

    private var hasPage: Bool { person.state == .joined || person.state == .closing }

    private func sendAgain() async {
        // This row goes once the new link is there, so the panel opens from
        // the page behind it.
        let page: NSView? = anchor.view?.window?.contentView
        await steps.run(.newLink(person.id), with: sharing)
        guard let link = steps.link else { return }
        if page?.window?.isVisible == true {
            SharePeopleLinkPanel.show(from: anchor.view?.window == nil ? page : anchor.view, steps: steps)
        } else {
            // Settings was closed. Over a chapter the panel would look like
            // that chapter's link, and nobody has this one: it is taken back.
            steps.link = nil
            try? await sharing.withdraw(link.person)
        }
    }

    private var withdrawal: PeopleSharingText.Question { PeopleSharingText.withdrawQuestion(line: chapterNames) }

    private var chapterNames: String {
        let counted: SharedPerson = self.counted
        guard counted.knowsTrips else { return "" }
        let names: [String] = trips.filter { (trip: Trip) -> Bool in person.tripIDs.contains(trip.id) }.map(\.effectiveName)
        return PeopleSharingText.waitingLine(chapterNames: names, count: counted.tripIDs.count)
    }

    private func link(_ title: String, _ action: String, _ step: @escaping () async -> Void) -> some View {
        Button(title) { Task { await step() } }
            .buttonStyle(.link)
            .foregroundStyle(Paper.accent)
            .disabled(steps.isBusy)
            .accessibilityIdentifier("sharing.people.\(person.id.identifier).\(action)")
    }
}

/// One person: since when, their chapters, and ending it with them alone.
struct SharePeoplePersonSheet: View {
    let sharing: any PeopleSharing
    let person: SharedPerson
    let ownTrips: [Trip]
    let trips: [Trip]
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var losing: Trip?
    @State private var isAdding = false
    @State private var isAskingToStop = false
    @State private var isAskingToLeave = false
    /// Nil: not known. Then nothing may say that everything was sent.
    @State private var unsent: Int? = 0
    @State private var steps = PeopleSharingSteps()

    var body: some View {
        let name: String = PeopleSharingText.name(of: person, partnerName: partnerName)
        let counted: SharedPerson = SharePeople.counted(person, existing: Set(trips.map(\.id)), in: sharing)
        let stop: PeopleSharingText.Question = PeopleSharingText.stopQuestion(name: name, count: counted.knowsTrips ? counted.tripIDs.count : 0)
        PaperSheet(name, subtitle: since) {
            VStack(alignment: .leading, spacing: 12) {
                // 「对应的人物」 has its row here with PR 8.
                SharePeopleWaitingLine(sharing: sharing)
                if person.knowsTrips {
                    (Text(String(localized: "Shared chapters")) + Text(verbatim: counted.knowsTrips ? " · \(counted.tripIDs.count)" : ""))
                        .font(.callout)
                        .foregroundStyle(Paper.muted)
                    chapterList
                }
                if person.isMine && person.knowsTrips {
                    Button(String(localized: "Add chapters…")) {
                        // The next page says nothing about a stop that failed.
                        steps.forgetProblem()
                        isAdding = true
                    }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .disabled(steps.isBusy)
                        .accessibilityIdentifier("sharing.person.add")
                }
                SharePeopleProblemLine(steps: steps)
                Button(person.isMine ? String(localized: "Stop sharing with \(name)…", table: "Sharing") : String(localized: "Leave"), role: .destructive) {
                    if person.isMine { isAskingToStop = true } else { askToLeave() }
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .disabled(steps.isBusy || person.state != .joined)
                .accessibilityIdentifier("sharing.person.stop")
            }
        } footer: {
            if steps.isBusy { WaitingLine() }
            Button(String(localized: "Done")) { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(steps.isBusy)
        }
        .frame(width: 460)
        // Open until iCloud answers: whether they still see it is said here.
        .interactiveDismissDisabled(steps.isBusy)
        .sheet(isPresented: $isAdding) {
            SharePeopleChaptersSheet(trips: ownTrips.filter { !person.tripIDs.contains($0.id) }, button: String(localized: "Share"), steps: steps) { (chosen: Set<String>) in
                if await steps.run(.chapters(chosen, shared: true, with: [person.id]), with: sharing) { isAdding = false }
            }
        }
        .modifier(SharePeopleUnshareQuestion(sharing: sharing, tripID: losing?.id ?? "", tripName: losing?.effectiveName ?? "", person: losingPerson) { (step: PeopleSharingSteps.Step) -> Void in
            Task { await steps.run(step, with: sharing) }
        })
        .confirmationDialog(stop.title, isPresented: $isAskingToStop, titleVisibility: .visible) {
            Button(stop.confirm, role: .destructive) {
                finish(.stop(person.id))
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(stop.message)
        }
        .confirmationDialog(leaveTitle, isPresented: $isAskingToLeave, titleVisibility: .visible) {
            if unsent == nil || waiting > 0 {
                Button(String(localized: "Sync first, then leave")) { finish(.leave(person.id, sendingFirst: true)) }
                    .keyboardShortcut(.defaultAction)
            }
            Button(waiting > 0 ? String(localized: "Leave anyway (these \(waiting) won't be sent)") : String(localized: "Leave"), role: .destructive) {
                finish(.leave(person.id, sendingFirst: false))
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            if unsent == nil {
                Text(verbatim: PeopleSharingText.unsentIsNotKnown)
            } else if waiting > 0 {
                Text(String(localized: "Sync first, then leave, so your partner gets the last things you wrote. Without a connection, you need to get online before you can leave."))
            } else {
                Text(String(localized: "The shared chapters disappear from this Mac. What you wrote has already been synced and stays with your partner. To join again, ask for a new invitation."))
            }
        }
    }

    private var since: String? {
        guard let date = person.since else { return nil }
        let month: String = date.formatted(.dateTime.year().month(.wide))
        return String(localized: "Joined \(month)", table: "Settings")
    }

    private var chapters: [Trip] {
        trips.filter { (trip: Trip) -> Bool in person.tripIDs.contains(trip.id) }
    }

    @ViewBuilder
    private var chapterList: some View {
        if chapters.count > SharingChaptersCollapsePolicy.inlineLimit {
            ScrollView { chapterRows }.frame(height: 220)
        } else {
            chapterRows
        }
    }

    private var chapterRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(chapters) { (trip: Trip) in
                if trip.id != chapters.first?.id { Divider() }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(trip.effectiveName)
                        Text(TripText.counts(trip.shownMedia)).font(.caption).foregroundStyle(Paper.muted)
                    }
                    Spacer(minLength: 8)
                    if person.isMine {
                        Button(String(localized: "Stop sharing…")) { losing = trip }
                            .buttonStyle(.link)
                            .foregroundStyle(Paper.accent)
                            .accessibilityLabel(String(localized: "Stop sharing…") + " " + trip.effectiveName)
                            .accessibilityIdentifier("sharing.person.unshare.\(trip.id)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Asked while a chapter is chosen; answering clears it.
    private var losingPerson: Binding<SharedPerson?> {
        Binding<SharedPerson?>(
            get: { losing == nil ? nil : person },
            set: { (asked: SharedPerson?) -> Void in if asked == nil { losing = nil } }
        )
    }

    private var waiting: Int { unsent ?? 0 }

    private var leaveTitle: String {
        waiting > 0 ? String(localized: "\(waiting) changes haven't been sent yet") : String(localized: "Leave the share?")
    }

    private func askToLeave() {
        Task {
            unsent = await sharing.unsentChanges(for: person.id)
            isAskingToLeave = true
        }
    }

    private func finish(_ step: PeopleSharingSteps.Step) {
        Task {
            if await steps.run(step, with: sharing) { dismiss() }
        }
    }
}

/// Which chapters: for a new link, or for one person more.
struct SharePeopleChaptersSheet: View {
    let trips: [Trip]
    let button: String
    let steps: PeopleSharingSteps
    let share: (Set<String>) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []

    var body: some View {
        PaperSheet(String(localized: "Chapters to share")) {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(trips) { (trip: Trip) in
                            Toggle(isOn: isChosen(trip.id)) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(trip.effectiveName)
                                    Text(TripText.counts(trip.shownMedia)).font(.caption).foregroundStyle(Paper.muted)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("sharing.people.trip.\(trip.id)")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 200, maxHeight: 320)
                SharePeopleProblemLine(steps: steps)
            }
        } footer: {
            if steps.isBusy { WaitingLine() }
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(steps.isBusy)
            Button(steps.problem == nil ? button : String(localized: "Try Again")) {
                Task { await share(chosenNow) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(chosenNow.isEmpty || steps.isBusy)
            .accessibilityIdentifier("sharing.people.chapters.done")
        }
        .frame(width: 460)
        // The request can't be called back, so its link must find this page.
        .interactiveDismissDisabled(steps.isBusy)
    }

    /// Without chapters that went away while the page was open.
    private var chosenNow: Set<String> {
        SharingChapterSelectionPresentation.chosenOwnIDs(ownTripIDs: trips.map(\.id), chosen: chosen)
    }

    private func isChosen(_ id: String) -> Binding<Bool> {
        Binding<Bool>(
            get: { chosen.contains(id) },
            set: { (on: Bool) -> Void in if on { chosen.insert(id) } else { chosen.remove(id) } }
        )
    }
}

/// A link was opened: nothing is joined before 「加入」 is pressed.
struct SharePeopleJoinCard: ViewModifier {
    let sharing: (any PeopleSharing)?

    func body(content: Content) -> some View {
        let opened = Binding<OpenedInvitation?>(
            get: { sharing?.invitation },
            set: { (shown: OpenedInvitation?) -> Void in
                if shown == nil, sharing?.invitation != nil { sharing?.dismissInvitation() }
            }
        )
        content.sheet(item: opened) { (invitation: OpenedInvitation) in
            if let sharing { SharePeopleJoinSheet(sharing: sharing, invitation: invitation) }
        }
    }
}

private struct SharePeopleJoinSheet: View {
    let sharing: any PeopleSharing
    let invitation: OpenedInvitation
    @State private var steps = PeopleSharingSteps()

    var body: some View {
        // PR 7: whose share it is, one's own name and picture as they will be
        // sent, the line saying so, and 「不放头像，直接加入」. Until then nothing
        // of the kind is sent, so the card must not say it is.
        PaperSheet(String(localized: "Join \(String(localized: "Partner"))’s share", table: "Sharing")) {
            SharePeopleProblemLine(steps: steps)
        } footer: {
            if steps.isBusy { WaitingLine() }
            Button(String(localized: "Cancel")) { sharing.dismissInvitation() }
                .keyboardShortcut(.cancelAction)
                .disabled(steps.isBusy)
            Button(String(localized: "Join", table: "Sharing")) {
                Task { await steps.run(.join(invitation), with: sharing) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(steps.isBusy)
            .accessibilityIdentifier("sharing.join")
        }
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(steps.isBusy)
    }
}
