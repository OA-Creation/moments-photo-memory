// high-risk: sharing: choosing who sees a chapter, and taking it back from one person
import MomentsCore
import SwiftData
import SwiftUI

/// A chapter's Share button once sharing goes person by person: it always asks
/// with whom, and nothing is shared before a name is chosen.
struct SharePeopleButton: View {
    let sharing: any PeopleSharing
    let tripID: String
    let tripName: String
    let photoIDs: Set<String>
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var isPicking = false
    @State private var losing: SharedPerson?
    @State private var steps = PeopleSharingSteps()
    /// Whether the last link asked for is for the partner's face, also when
    /// it is tried again: only then may they be called by the partner's name.
    @State private var isForPartner = false
    /// The system's sharing panel opens from the picker, or from the button
    /// when the picker was closed before the link was ready.
    @State private var pickerAnchor = SharingPickerAnchor.Holder()
    @State private var buttonAnchor = SharingPickerAnchor.Holder()

    var body: some View {
        let isShared: Bool = SharePeople.isShared(tripID, by: sharing)
        Button {
            steps.forgetProblem()
            isPicking.toggle()
        } label: {
            Label(
                isShared ? String(localized: "Shared") : String(localized: "Share"),
                systemImage: isShared ? "person.2.fill" : "paperplane"
            )
        }
        .help(String(localized: "Share with", table: "Sharing"))
        .accessibilityIdentifier("trips.share")
        .background(SharingPickerAnchor(holder: buttonAnchor))
        .popover(isPresented: $isPicking, arrowEdge: .bottom) {
            SharePeoplePicker(
                sharing: sharing, tripID: tripID, photoIDs: photoIDs, steps: steps,
                anchor: pickerAnchor, sendLink: sendLink, tryAgain: tryAgain, close: { isPicking = false },
                takeBack: { (person: SharedPerson) -> Void in
                    // The question belongs to the window: one asked inside the
                    // popover would go when the popover does.
                    isPicking = false
                    losing = person
                }
            )
        }
        .modifier(SharePeopleUnshareQuestion(sharing: sharing, tripID: tripID, tripName: tripName, person: $losing) { (question: PeopleSharingSteps.Step) -> Void in
            // The picker says why it was not done.
            Task { if await !steps.run(question, with: sharing) { isPicking = true } }
        })
    }

    /// `entry` is the 人物 whose row was pressed, nil for somebody else.
    private func sendLink(_ entry: PeopleStripEntry?) {
        isForPartner = entry?.relation?.role == .partner
        handOut(.link(tripIDs: [tripID], localPersonID: entry?.personID))
    }

    private func tryAgain() {
        guard let failed = steps.failed else { return }
        handOut(failed)
    }

    /// Runs a step, and opens the system's sharing panel with the link it got.
    private func handOut(_ step: PeopleSharingSteps.Step) {
        Task {
            let isDone: Bool = await steps.run(step, with: sharing, isForPartner: isForPartner)
            guard let link = steps.link else {
                if isDone { isPicking = false }
                return
            }
            if pickerAnchor.view?.window != nil {
                SharePeopleLinkPanel.show(from: pickerAnchor.view, steps: steps)
            } else if buttonAnchor.view?.window != nil {
                SharePeopleLinkPanel.show(from: buttonAnchor.view, steps: steps)
            } else {
                // The chapter was left meanwhile. A panel over another chapter
                // would look like that one's link. A link for a face is handed
                // out again when its row is pressed again, perhaps already;
                // one for somebody else would be lost, so it is taken back. If
                // iCloud refuses, it waits in Settings to be withdrawn there.
                steps.link = nil
                if case .link(tripIDs: _, localPersonID: nil) = step { try? await sharing.withdraw(link.person) }
            }
        }
    }
}

enum SharePeopleLinkPanel {
    @MainActor
    static func show(from view: NSView?, steps: PeopleSharingSteps) {
        guard let link = steps.link, let view, view.window != nil else { return }
        steps.link = nil
        NSSharingServicePicker(items: [link.url]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}

/// Asks before one person loses one chapter: who, which, and who keeps it.
struct SharePeopleUnshareQuestion: ViewModifier {
    let sharing: any PeopleSharing
    let tripID: String
    let tripName: String
    @Binding var person: SharedPerson?
    let takeBack: (PeopleSharingSteps.Step) -> Void
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    func body(content: Content) -> some View {
        let isAsking = Binding<Bool>(get: { person != nil }, set: { (shown: Bool) -> Void in if !shown { person = nil } })
        let question: PeopleSharingText.Question? = person.map { (person: SharedPerson) -> PeopleSharingText.Question in
            PeopleSharingText.unshareQuestion(
                name: PeopleSharingText.name(of: person, partnerName: partnerName), chapter: tripName,
                others: SharePeople.others(seeing: tripID, besides: person.id, in: sharing, partnerName: partnerName)
            )
        }
        content.confirmationDialog(
            question?.title ?? "", isPresented: isAsking, titleVisibility: .visible, presenting: person
        ) { (person: SharedPerson) in
            Button(question?.confirm ?? "", role: .destructive) {
                takeBack(.chapters([tripID], shared: false, with: [person.id]))
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { (_: SharedPerson) in
            Text(question?.message ?? "")
        }
    }
}

/// 「共享给谁」. Every opening starts without a tick; who sees the chapter
/// already has one, and taking it off asks first.
struct SharePeoplePicker: View {
    let sharing: any PeopleSharing
    let tripID: String
    let photoIDs: Set<String>
    let steps: PeopleSharingSteps
    let anchor: SharingPickerAnchor.Holder
    let sendLink: (PeopleStripEntry?) -> Void
    let tryAgain: () -> Void
    let close: () -> Void
    let takeBack: (SharedPerson) -> Void
    /// More rows than this scroll, so the popover fits a small window.
    private static let rowsWithoutScrolling = 5
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @Environment(LibraryStore.self) private var store: LibraryStore?
    @Environment(\.modelContext) private var modelContext
    @State private var ticked: Set<SharedPerson.ID> = []
    @State private var inPhotos: [PeopleStripEntry] = []
    @State private var relations = PersonRelations()
    /// Nil until read: nobody's chapters are counted before.
    @State private var existing: Set<String>?

    var body: some View {
        let joined: [SharedPerson] = SharePeople.joined(sharing)
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Share with", table: "Sharing"))
                .font(PaperType.heading)
                .accessibilityAddTraits(.isHeader)
            SharePeopleWaitingLine(sharing: sharing)
            if joined.count + shownInPhotos.count > Self.rowsWithoutScrolling {
                ScrollView { rows(joined) }.frame(height: 320)
            } else {
                rows(joined)
            }
            if joined.isEmpty && sharing.canInvite {
                Text(String(localized: "Each link works for one person. They see only the chapters you choose.", table: "Sharing"))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SharePeopleProblemLine(steps: steps)
            footer(joined)
        }
        .padding(16)
        .frame(width: 320)
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .background(SharingPickerAnchor(holder: anchor))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("share.people")
        .task(id: photoIDs) { await findPeople() }
    }

    private func rows(_ joined: [SharedPerson]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !joined.isEmpty {
                group(String(localized: "People you already share with", table: "Sharing")) {
                    ForEach(joined) { (person: SharedPerson) in
                        if person.id != joined.first?.id { Divider() }
                        personRow(person)
                    }
                }
            }
            if !shownInPhotos.isEmpty {
                group(joined.isEmpty ? String(localized: "In these photos", table: "Sharing") : String(localized: "Also in these photos", table: "Sharing")) {
                    ForEach(shownInPhotos) { (entry: PeopleStripEntry) in
                        if entry.id != shownInPhotos.first?.id { Divider() }
                        photoRow(entry, hasJoined: !joined.isEmpty)
                    }
                }
            }
        }
    }

    private func group<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout).foregroundStyle(Paper.muted)
            VStack(alignment: .leading, spacing: 8) { rows() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .paperWell()
        }
    }

    private func personRow(_ person: SharedPerson) -> some View {
        let sees: Bool = person.knowsTrips && person.tripIDs.contains(tripID)
        let isOn: Bool = sees || ticked.contains(person.id)
        let name: String = PeopleSharingText.name(of: person, partnerName: partnerName)
        return Button {
            if sees {
                takeBack(person)
                return
            }
            // "Try Again" would still mean those who were ticked before.
            steps.forgetProblem()
            if ticked.remove(person.id) == nil { ticked.insert(person.id) }
        } label: {
            SharePeopleRow(name: name, detail: sees ? String(localized: "Can see it", table: "Sharing") : countLine(person)) {
                SharePeopleFace(name: name)
            } trailing: {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isOn ? Paper.accent : Paper.muted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        // Unknown chapters: neither a tick nor its absence would be true.
        .disabled(person.state == .closing || !person.knowsTrips)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("share.people.person.\(person.id.identifier)")
    }

    private func countLine(_ person: SharedPerson) -> String {
        guard let existing else { return "" }
        return PeopleSharingText.line(for: SharePeople.counted(person, existing: existing, in: sharing), showsSync: false)
    }

    private func photoRow(_ entry: PeopleStripEntry, hasJoined: Bool) -> some View {
        let relation: String = entry.relation.map { (relation: PersonRelation) -> String in PeopleRelationStore.label(relation) } ?? ""
        return SharePeopleRow(name: entry.name ?? "", detail: hasJoined || relation.isEmpty ? String(localized: "Not joined yet", table: "Sharing") : relation) {
            PersonFace(face: entry.cover, size: SharePeopleFace.size)
        } trailing: {
            Button(String(localized: "Send link…", table: "Sharing"), action: { sendLink(entry) })
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .disabled(steps.isBusy)
                .accessibilityLabel(String(localized: "Send link…", table: "Sharing") + " " + (entry.name ?? ""))
        }
    }

    private func footer(_ joined: [SharedPerson]) -> some View {
        let chosen: [SharedPerson] = joined.filter { (person: SharedPerson) -> Bool in
            person.state == .joined && person.knowsTrips && ticked.contains(person.id) && !person.tripIDs.contains(tripID)
        }
        let names: [String] = chosen.map { (person: SharedPerson) -> String in PeopleSharingText.name(of: person, partnerName: partnerName) }
        let title: String = names.isEmpty
            ? String(localized: "Share")
            : String(localized: "Share with \(PeopleSharingText.joined(names))", table: "Sharing")
        return HStack(spacing: 10) {
            if sharing.canInvite {
                Button(String(localized: "Send a link to someone else…", table: "Sharing"), action: { sendLink(nil) })
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .disabled(steps.isBusy)
                    .accessibilityIdentifier("share.people.link")
            }
            Spacer(minLength: 0)
            if steps.isBusy {
                WaitingLine()
            } else if steps.problem != nil {
                Button(String(localized: "Try Again"), action: tryAgain)
                    .accessibilityIdentifier("share.people.retry")
            }
            if !joined.isEmpty {
                Button(title) {
                    share(with: chosen)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
                .accessibilityIdentifier("share.people.share")
            }
        }
    }

    private func share(with chosen: [SharedPerson]) {
        let ids: Set<SharedPerson.ID> = Set(chosen.map { (person: SharedPerson) -> SharedPerson.ID in person.id })
        Task {
            // Not done for everybody: the picker stays, with the rest done.
            if await steps.run(.chapters([tripID], shared: true, with: ids), with: sharing) { close() }
        }
    }

    /// The named people in the chapter's photos who can be sent a link.
    private var shownInPhotos: [PeopleStripEntry] {
        SharePeople.offered(inPhotos, relations: relations, by: sharing)
    }

    private func findPeople() async {
        let trips: [Trip] = (try? modelContext.fetch(FetchDescriptor<Trip>())) ?? []
        existing = Set(trips.map(\.id))
        guard let store else { return }
        let people: [Person] = (try? modelContext.fetch(FetchDescriptor<Person>(sortBy: [SortDescriptor(\Person.name)]))) ?? []
        let found: [String: [PeopleStripEntry]] = await PeopleStrip.companions(in: ["chapter": photoIDs], store: store, people: people, limit: 12)
        guard !Task.isCancelled else { return }
        relations = PeopleRelationStore.relations(LibraryDecisions.shared)
        inPhotos = found["chapter"] ?? []
    }
}

/// Says that nothing syncs until everybody's chapters are known.
struct SharePeopleWaitingLine: View {
    let sharing: any PeopleSharing

    var body: some View {
        if let words = PeopleSharingText.waitingForLedger(sharing) {
            Label { Text(words) } icon: { Image(systemName: "pause.circle").accessibilityHidden(true) }
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("share.people.waiting")
        }
    }
}

/// Why the last step was not done; read out as it appears.
struct SharePeopleProblemLine: View {
    let steps: PeopleSharingSteps

    var body: some View {
        if let problem = steps.problem {
            PaperStatus(.problem, problem)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("share.people.problem")
                .onAppear { PaperAnnouncement.post(problem) }
        }
    }
}

/// A face, a name with a line under it, and what can be done.
struct SharePeopleRow<Face: View, Trailing: View>: View {
    let name: String
    let detail: String
    @ViewBuilder var face: Face
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            face.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(Paper.ink).lineLimit(1)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .contentShape(Rectangle())
    }
}

/// The first letter in a circle, as the Sharing page has it today. The picture
/// they chose for themselves takes its place with PR 7.
struct SharePeopleFace: View {
    static let size: CGFloat = 32
    let name: String

    var body: some View {
        Text(name.prefix(1))
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: Self.size, height: Self.size)
            .background(Circle().fill(Paper.partner))
    }
}

extension SharedPerson.ID {
    /// For UI tests.
    var identifier: String {
        switch self {
        case .first: return "first"
        case .guest(let id): return "guest." + id
        case .host(let id): return "host." + id
        }
    }
}
