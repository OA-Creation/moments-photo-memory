import MomentsCore
import SwiftUI

/// "Share with": who sees one chapter (approved mock-ups 01, 02, 03, 09 and
/// 11). Nobody new is ticked when it opens, and nothing is shared before the
/// button is pressed or a link is made.
struct ShareWithSheet: View {
    let card: ChapterCard
    let sharing: any PeopleSharing
    @Environment(\.dismiss) private var dismiss
    @Environment(PhonePeople.self) private var library: PhonePeople?
    @Environment(ChapterShelf.self) private var shelf
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var chosen: Set<SharedPerson.ID> = []
    @State private var asked: SharePeopleAsked?
    @State private var steps = PeopleSharingSteps()

    private var joined: [SharedPerson] {
        sharing.people.filter { (person: SharedPerson) -> Bool in
            person.isMine && (person.state == .joined || person.state == .closing)
        }
    }
    private var isGone: Bool { shelf.isBuilt && !shelf.cards.contains { (other: ChapterCard) -> Bool in other.id == card.id } }
    /// Those chosen who can still be given the chapter.
    private var picked: [SharedPerson] {
        joined.filter { (person: SharedPerson) -> Bool in chosen.contains(person.id) && person.state == .joined && person.knowsTrips && !sees(person) }
    }

    /// The people in this chapter's photos who can be sent a link, most
    /// photos first. Read on this phone; a link carries only the chapter.
    private var inPhotos: [PhonePeople.Entry] {
        guard sharing.canInvite, let library, let chapter = shelf.chapter(id: card.id) else { return [] }
        var counts: [String: Int] = [:]
        for item in chapter.orderedItems {
            for id in library.personIDs(forPhoto: item.id) { counts[id, default: 0] += 1 }
        }
        let offered: [PhonePeople.Entry] = library.people.filter { (entry: PhonePeople.Entry) -> Bool in
            counts[entry.id] != nil && PeopleSharingText.isOffered(entry.relation, people: sharing.people)
        }
        let order: [String: Int] = Dictionary(uniqueKeysWithValues: offered.enumerated().map { ($0.element.id, $0.offset) })
        return offered.sorted { (a: PhonePeople.Entry, b: PhonePeople.Entry) -> Bool in
            let left: Int = counts[a.id] ?? 0, right: Int = counts[b.id] ?? 0
            return left == right ? (order[a.id] ?? 0) < (order[b.id] ?? 0) : left > right
        }
    }

    var body: some View {
        PhoneNavigationSheet {
            List {
                SharePeopleWaiting(sharing: sharing)
                if !joined.isEmpty {
                    Section {
                        ForEach(joined) { (person: SharedPerson) in personRow(person).sharePeopleRow() }
                    } header: { Text("People you already share with", tableName: "Sharing").sharePeopleHeader() }
                }
                if sharing.canInvite { inviteSections }
                SharePeopleProblem(steps: steps, sharing: sharing)
                if !picked.isEmpty {
                    PhoneActionButton(String(localized: "Share with \(PeopleSharingText.joined(picked.map(name)))", table: "Sharing"), action: share)
                        .disabled(steps.isBusy)
                        .accessibilityIdentifier("sharePeople.share")
                        .sharePeopleBareRow()
                }
            }
            .sharePeopleList()
            .navigationTitle(Text("Share with", tableName: "Sharing"))
            .navigationSubtitle(Text(verbatim: "\(card.name) · \(card.sharePeopleLine)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { close() }.accessibilityIdentifier("sharePeople.close")
                }
            }
            .accessibilityIdentifier("sharePeople.pick")
            .sharePeopleQuestion($asked) { (answered: SharePeopleAsked) in
                guard let tripID = answered.tripID else { return }
                chosen.remove(answered.personID)
                run(.chapters([tripID], shared: false, with: [answered.personID]))
            }
            .sharePeopleLinkSheet(steps)
            .sharePeoplePageShown(steps, sharing: sharing)
            // Deleted meanwhile, here or on another device: nothing to share.
            .onChange(of: isGone) { (_: Bool, gone: Bool) in if gone { close() } }
        }
        .phoneSheetFillsScreen()
    }

    @ViewBuilder
    private var inviteSections: some View {
        let offered: [PhonePeople.Entry] = inPhotos
        if !offered.isEmpty {
            Section {
                ForEach(offered) { (entry: PhonePeople.Entry) in
                    let step = PeopleSharingSteps.Step.link(tripIDs: [card.id], localPersonID: entry.id)
                    SharePeopleRow(title: entry.name, line: line(for: entry)) {
                        SharePeopleAvatar(face: library?.avatarSwiftUIImage(for: entry.id))
                    } trailing: {
                        SharePeopleRowButton(
                            title: String(localized: "Send link…", table: "Sharing"), label: entry.name,
                            identifier: "sharePeople.link.\(entry.id)", isRunning: steps.running == step
                        ) { run(step, isForPartner: entry.relation?.role == .partner) }
                        .disabled(steps.isBusy)
                    }
                    .sharePeopleRow()
                }
            } header: {
                (joined.isEmpty ? Text("In these photos", tableName: "Sharing") : Text("Also in these photos", tableName: "Sharing"))
                    .sharePeopleHeader()
            }
        }
        SharePeopleLinkRow(isBusy: steps.isBusy) { run(.link(tripIDs: [card.id], localPersonID: nil)) }
    }

    private func personRow(_ person: SharedPerson) -> some View {
        let seesIt: Bool = sees(person)
        let isOn: Bool = seesIt ? asked?.personID != person.id : chosen.contains(person.id)
        return Button { toggle(person) } label: {
            SharePeopleRow(
                title: name(person),
                line: seesIt ? String(localized: "Can see it", table: "Sharing") : PeopleSharingText.line(for: shelf.shown(person), showsSync: false),
                endsWithIcon: true
            ) {
                SharePeopleFace(person: person)
            } trailing: {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.headline).imageScale(.large)
                    .foregroundStyle(isOn ? Paper.accent : Paper.muted).accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .disabled(person.state == .closing || !person.knowsTrips || steps.isBusy)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("sharePeople.person.\(person.id.key)")
    }

    private func name(_ person: SharedPerson) -> String { PeopleSharingText.name(of: person, partnerName: partnerName) }
    private func sees(_ person: SharedPerson) -> Bool { person.tripIDs.contains(card.id) }

    /// With nobody joined yet the relation tells people apart (mock-up 02).
    private func line(for entry: PhonePeople.Entry) -> String {
        if joined.isEmpty, let relation = entry.relation { return PeopleRelationStore.label(relation) }
        return String(localized: "Not joined yet", table: "Sharing")
    }

    private func toggle(_ person: SharedPerson) {
        steps.forgetProblem()
        if sees(person) {
            let others: [SharedPerson] = joined.filter { (other: SharedPerson) -> Bool in other.id != person.id && sees(other) }
            asked = SharePeopleAsked(
                question: PeopleSharingText.unshareQuestion(name: name(person), chapter: card.name, others: others.map(name)),
                personID: person.id, tripID: card.id
            )
        } else if chosen.remove(person.id) == nil {
            chosen.insert(person.id)
        }
    }

    private func run(_ step: PeopleSharingSteps.Step, isForPartner: Bool = false) {
        Task { await steps.run(step, with: sharing, isForPartner: isForPartner) }
    }

    /// A link that is ready during the animation has no page any more either.
    private func close() {
        steps.isPageShown = false
        dismiss()
    }

    /// Closes once everybody chosen has the chapter. Who could not get it
    /// stays ticked; who left meanwhile is gone from the list.
    private func share() {
        let ids: Set<SharedPerson.ID> = Set(picked.map(\.id))
        Task {
            if await steps.run(.chapters([card.id], shared: true, with: ids), with: sharing) { close() }
        }
    }
}

/// "Send a link to someone else…" and who can use a link.
struct SharePeopleLinkRow: View {
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Section {
            Button(action: action) {
                Label { Text("Send a link to someone else…", tableName: "Sharing").fixedSize(horizontal: false, vertical: true) } icon: {
                    Image(systemName: "paperplane").accessibilityHidden(true)
                }
                .font(.body.weight(.medium)).foregroundStyle(Paper.accent)
                .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                .contentShape(Rectangle())
            }
            .disabled(isBusy)
            .accessibilityIdentifier("sharePeople.link.someone")
            .sharePeopleRow()
        } footer: {
            Text("Each link works for one person. They see only the chapters you choose.", tableName: "Sharing")
                .font(.footnote).foregroundStyle(Paper.muted).textCase(nil).fixedSize(horizontal: false, vertical: true)
        }
    }
}
