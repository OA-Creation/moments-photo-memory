import MomentsCore
import SwiftUI

extension EnvironmentValues {
    /// The people shared with; nil while nothing can say who they are, and
    /// then every page is today's.
    @Entry var peopleSharing: (any PeopleSharing)?
}

/// One row on the pages for sharing with chosen people: a face or a small
/// photo, a name, a grey line, and what can be done on the right. At the
/// largest text sizes words on the right go under the name; an icon stays.
struct SharePeopleRow<Leading: View, Trailing: View>: View {
    let title: String
    let line: String?
    var endsWithIcon = false
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let words = VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.body.weight(.medium)).foregroundStyle(Paper.ink)
            if let line, !line.isEmpty { Text(line).font(.footnote).foregroundStyle(Paper.muted).monospacedDigit() }
        }
        .fixedSize(horizontal: false, vertical: true)
        Group {
            if dynamicTypeSize.isAccessibilitySize && !endsWithIcon {
                VStack(alignment: .leading, spacing: 8) { HStack(spacing: 12) { leading; words }; trailing }
            } else {
                HStack(spacing: 12) { leading; words; Spacer(minLength: 8); trailing }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// A person's face. The picture they chose for themselves comes with PR 7b
/// and the matched person's with 8b; until then only the partner in today's
/// share has one.
struct SharePeopleFace: View {
    let person: SharedPerson
    @Environment(PhonePeople.self) private var people: PhonePeople?

    var body: some View {
        let face: Image? = PartnerShare.isPartner(person) && person.state != .waiting ? people?.partnerAvatarImage() : nil
        SharePeopleAvatar(face: face, symbol: person.state == .waiting ? "questionmark" : "person.fill")
    }
}

struct SharePeopleAvatar: View {
    let face: Image?
    var symbol = "person.fill"

    var body: some View {
        PhoneAvatar(face: face, size: .row).overlay {
            if face == nil {
                Image(systemName: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.partner).accessibilityHidden(true)
            }
        }
    }
}

/// "Send link…", "Withdraw", "Stop sharing…": accent words at the end of a row.
struct SharePeopleRowButton: View {
    let title: String
    let label: String
    let identifier: String
    var isRunning = false
    let action: () -> Void

    var body: some View {
        if isRunning {
            WaitingIndicator()
        } else {
            Button(action: action) {
                // German has a space before the dots: they must not wrap alone.
                Text(title.replacingOccurrences(of: " …", with: "\u{00A0}…")).font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: PhoneMetrics.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(verbatim: "\(title) \(label)"))
            .accessibilityIdentifier(identifier)
        }
    }
}

/// What went wrong, under what it is about, with the button to try again.
struct SharePeopleProblem: View {
    let steps: PeopleSharingSteps
    let sharing: any PeopleSharing

    var body: some View {
        if let problem = steps.problem {
            Section {
                PhoneActionButton(String(localized: "Try again", table: "Recent")) {
                    Task { await steps.tryAgain(with: sharing) }
                }
                .disabled(steps.isBusy)
                .accessibilityIdentifier("sharePeople.tryAgain")
                .sharePeopleBareRow()
            } header: {
                Label { Text(problem) } icon: { Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) }
                    .font(.footnote).foregroundStyle(Paper.muted).textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("sharePeople.problem")
            }
        }
    }
}

/// Says that nothing syncs until everybody's chapters are known.
struct SharePeopleWaiting: View {
    let sharing: any PeopleSharing

    var body: some View {
        if let words = PeopleSharingText.waitingForLedger(sharing) {
            Label { Text(words) } icon: { Image(systemName: "pause.circle").accessibilityHidden(true) }
                .font(.footnote).foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("sharePeople.waiting")
                .sharePeopleBareRow()
        }
    }
}

/// A question about one person that waits for its answer.
struct SharePeopleAsked: Equatable {
    let question: PeopleSharingText.Question
    let personID: SharedPerson.ID
    /// Nil: about everything shared with them.
    let tripID: String?
}

extension View {
    /// Tells `steps` whether there is a page to hand a finished link to.
    func sharePeoplePageShown(_ steps: PeopleSharingSteps, sharing: any PeopleSharing) -> some View {
        onAppear { steps.isPageShown = true }.onDisappear { Task { await steps.closePage(with: sharing) } }
    }

    func sharePeopleRow() -> some View { listRowBackground(Paper.well).listRowSeparatorTint(Paper.line) }

    func sharePeopleBareRow() -> some View {
        listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    func sharePeopleHeader() -> some View {
        font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).monospacedDigit().textCase(nil).accessibilityAddTraits(.isHeader)
    }

    func sharePeopleList() -> some View {
        listStyle(.insetGrouped).scrollContentBackground(.hidden).background(Paper.raised.ignoresSafeArea())
    }

    func sharePeopleQuestion(_ asked: Binding<SharePeopleAsked?>, confirm: @escaping (SharePeopleAsked) -> Void) -> some View {
        confirmationDialog(
            asked.wrappedValue?.question.title ?? "",
            isPresented: Binding(get: { asked.wrappedValue != nil }, set: { (shown: Bool) in if !shown { asked.wrappedValue = nil } }),
            titleVisibility: .visible, presenting: asked.wrappedValue
        ) { (answered: SharePeopleAsked) in
            Button(answered.question.confirm, role: .destructive) { confirm(answered) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { (answered: SharePeopleAsked) in
            Text(answered.question.message)
        }
    }

    /// The system's share sheet for a link that is ready.
    func sharePeopleLinkSheet(_ steps: PeopleSharingSteps) -> some View {
        sheet(isPresented: Binding(get: { steps.link != nil }, set: { (shown: Bool) in if !shown { steps.link = nil } })) {
            if let link = steps.link {
                PhoneCloudShareSheet(link: link.url) { (_: Bool) in steps.link = nil }
                    .onAppear { steps.isLinkHandedOut = true }
            }
        }
    }
}

extension ChapterShelf {
    /// The person for the lines that count or name their chapters. While one of
    /// them is not on this phone, deleted or not here yet, no number is right:
    /// they then count as not known. Whether a chapter is shared comes from the
    /// person as they are.
    func shown(_ person: SharedPerson) -> SharedPerson {
        var shown: SharedPerson = person
        if !isBuilt || !person.tripIDs.isSubset(of: cards.map(\.id)) { shown.knowsTrips = false }
        return shown
    }
}

extension SharedPerson {
    /// Somebody is in, also while they are being stopped. A link that is being
    /// withdrawn is `closing` too, and nobody ever came with it. With a ledger
    /// that can't be read somebody may be in, so ask before ``ChapterShelf/shown(_:)``.
    var hasJoined: Bool { state == .joined || (state == .closing && (accountID != nil || !isMine || !knowsTrips)) }
}

extension PhoneSettingsRule.Presentation {
    /// The row on the Settings page that opens the list of people, with what
    /// that list says: today's row knows only the person in today's share.
    /// Whoever joined counts first, then links that wait, then who left.
    /// `asShown` leaves out a number that is not right on this phone.
    @MainActor
    func counting(_ people: [SharedPerson], partnerName: String, asShown: (SharedPerson) -> SharedPerson = { $0 }) -> Self {
        var row: Self = self
        let joined: [SharedPerson] = people.filter(\.hasJoined)
        let waiting: [SharedPerson] = people.filter { (person: SharedPerson) -> Bool in !person.hasJoined && person.state != .left }
        let shown: [SharedPerson] = !joined.isEmpty ? joined : !waiting.isEmpty ? waiting : people
        if shown.isEmpty {
            row.partnerHeading = .noSharedChapters
        } else if joined.isEmpty && !waiting.isEmpty {
            row.partnerHeading = .invitationSent
        } else {
            let names: [String] = shown.map { (person: SharedPerson) -> String in PeopleSharingText.name(of: person, partnerName: partnerName) }
            row.partnerHeading = .partner(name: PeopleSharingText.joined(names))
        }
        let isCounted: Bool = !(joined + waiting).isEmpty && shown.map(asShown).allSatisfy(\.knowsTrips)
        let tripIDs: Set<String> = shown.reduce(into: Set<String>()) { (ids: inout Set<String>, person: SharedPerson) -> Void in ids.formUnion(person.tripIDs) }
        row.partnerSubtitle = isCounted ? .sharedChapters(tripIDs.count) : .none
        row.partnerBadge = !joined.isEmpty ? .joined : !waiting.isEmpty ? .waiting : .none
        return row
    }
}

extension ChapterCard {
    var sharePeopleLine: String { String(localized: "\(photoCount) photos") }
}

extension SharedPerson.ID {
    /// For accessibility identifiers only.
    var key: String {
        switch self {
        case .first: "first"
        case .guest(let id): "guest.\(id)"
        case .host(let id): "host.\(id)"
        }
    }
}
