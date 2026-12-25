// high-risk: sharing: what the pages for each person say and which iCloud step they run
import Foundation
import MomentsCore
import Observation

/// What the pages for sharing with chosen people say, on the Mac and on the
/// iPhone: names, the grey line under them, and the questions before
/// something is taken back.
@MainActor
enum PeopleSharingText {
    /// Whether the pages with one row for each person take the place of
    /// today's page for one partner. Not while the feature is off and there
    /// is nobody but the person in today's share. An opened link shows its
    /// card whatever this says.
    static func showsPeople(_ sharing: (any PeopleSharing)?) -> Bool {
        guard let sharing else { return false }
        return sharing.canInvite || sharing.people.contains { (person: SharedPerson) -> Bool in person.id != .first }
    }

    /// Whether there is anybody a chapter can be shared with, or taken back
    /// from, on the page that asks whom.
    static func canChoosePeople(_ sharing: (any PeopleSharing)?) -> Bool {
        guard showsPeople(sharing), let sharing else { return false }
        return sharing.canInvite || sharing.people.contains { (person: SharedPerson) -> Bool in person.isMine && person.state == .joined }
    }

    /// Links for more people are off and nobody is in today's share: the
    /// partner is then invited on today's page, beside the list.
    static func invitesPartnerAsToday(_ sharing: any PeopleSharing) -> Bool {
        !sharing.canInvite && !sharing.people.contains { (person: SharedPerson) -> Bool in person.id == .first }
    }

    /// What a person is called. The names people chose for themselves and the
    /// matched people (PRs 7b and 8b) go here; until then only the partner has
    /// a name, the one typed in Settings, and only when it is certainly them.
    static func name(of person: SharedPerson, partnerName: String) -> String {
        AuthorNames.label(isOwn: false, myName: "", partnerName: PartnerShare.isPartner(person) ? partnerName : "")
    }

    /// Whether somebody in the photos is offered a link: not oneself, and not
    /// the partner once they joined.
    static func isOffered(_ relation: PersonRelation?, people: [SharedPerson]) -> Bool {
        switch relation?.role {
        case .me: return false
        case .partner: return !people.contains { (person: SharedPerson) -> Bool in
            person.isMine && (person.state == .joined || person.state == .closing) && PartnerShare.isPartner(person)
        }
        default: return true
        }
    }

    /// "Lea and Mum", each name once.
    static func joined(_ names: [String]) -> String {
        var said: Set<String> = []
        return names.filter { (name: String) -> Bool in said.insert(name).inserted }.formatted(.list(type: .and))
    }

    /// Why nothing syncs while who may see what is not known; nil otherwise.
    static func waitingForLedger(_ sharing: any PeopleSharing) -> String? {
        guard sharing.waitsForLedger else { return nil }
        return String(localized: "Sharing is paused until Moments can read who you share with. It continues by itself.", table: "Sharing")
    }

    /// The grey line under a person: how many chapters, and how syncing goes.
    /// Empty while their chapters are not known and nothing else is to say.
    static func line(for person: SharedPerson, showsSync: Bool = true) -> String {
        if person.state == .left { return String(localized: "Left the share", table: "Sharing") }
        guard person.knowsTrips else {
            guard showsSync, let sync = person.sync, !sync.isCurrent else { return "" }
            return syncLine(sync)
        }
        let count = String(localized: "\(person.tripIDs.count) shared chapters", table: "Sharing")
        guard showsSync, let sync = person.sync else { return count }
        return "\(count) · \(syncLine(sync))"
    }

    static func syncLine(_ sync: SharedPerson.Sync) -> String {
        if sync.needsUpdate { return String(localized: "Update Moments to keep syncing") }
        if sync.isStorageFull {
            #if os(macOS)
            return String(localized: "iCloud storage is full. Changes are kept on this Mac and upload by themselves once there is space.")
            #else
            return String(localized: "iCloud storage is full. Changes are kept on this iPhone and upload by themselves once there is space.")
            #endif
        }
        switch sync.trouble {
        case .offline: return String(localized: "No connection")
        case .busy: return String(localized: "iCloud is busy right now. Moments tries again later.")
        case .signedOut: return String(localized: "Sign in to iCloud first")
        case .notSavedHere, .other:
            return String(localized: "Something went wrong while syncing, and some changes may not have synced. Send diagnostics so the cause can be found.")
        case nil: break
        }
        if sync.isSyncing { return String(localized: "Syncing…") }
        if sync.pendingCount > 0 { return String(localized: "\(sync.pendingCount) changes waiting to be sent") }
        guard sync.hasSynced else { return String(localized: "Waiting for the first sync") }
        return String(localized: "Up to date", table: "Sharing")
    }

    /// Under a link nobody opened yet: its chapters by name, or how many.
    static func waitingLine(chapterNames: [String], count: Int) -> String {
        guard !chapterNames.isEmpty, chapterNames.count == count, count <= 3 else {
            return String(localized: "\(count) shared chapters", table: "Sharing")
        }
        return joined(chapterNames)
    }

    /// One question before something is taken back.
    struct Question: Equatable {
        let title: String
        let message: String
        let confirm: String
    }

    /// Takes one chapter back from one person. `others` are the names of
    /// everybody else who sees it now.
    static func unshareQuestion(name: String, chapter: String, others: [String]) -> Question {
        var message = String(localized: "This chapter disappears from \(name)’s devices. What \(name) wrote stays with you.", table: "Sharing")
        var said: Set<String> = [name]
        // While two people are both called "Partner", a sentence about the
        // other one would contradict the first.
        for other in others where said.insert(other).inserted {
            let more = String(localized: "\(other) can still see it.", table: "Sharing")
            message = String(localized: "\(message) \(more)", table: "Sharing")
        }
        return Question(
            title: String(localized: "Stop sharing “\(chapter)” with \(name)?", table: "Sharing"),
            message: message,
            confirm: String(localized: "Stop sharing with \(name)", table: "Sharing")
        )
    }

    /// Before a link stops working. `line` says which chapters it is for.
    static func withdrawQuestion(line: String) -> Question {
        Question(
            title: String(localized: "Waiting for the link to be opened", table: "Sharing"),
            message: line, confirm: String(localized: "Withdraw invitation")
        )
    }

    static func stopQuestion(name: String, count: Int) -> Question {
        let message: String = count == 0
            ? String(localized: "What \(name) wrote stays with you, and your photos and memories are not deleted. To share again, send a new link.", table: "Sharing")
            : String(localized: "All \(count) chapters disappear from \(name)’s devices. What \(name) wrote stays with you, and your photos and memories are not deleted. To share again, send a new link.", table: "Sharing")
        return Question(
            title: String(localized: "Stop sharing with \(name)?", table: "Sharing"),
            message: message,
            confirm: String(localized: "Stop sharing everything with \(name)", table: "Sharing")
        )
    }

    /// Before leaving, when it can't be told what was sent.
    static var unsentIsNotKnown: String {
        String(localized: "It isn’t clear yet whether everything you wrote has been sent.", table: "Sharing")
    }

    /// Why a step was not done; nil when the list already shows how it is.
    static func problem(_ problem: PeopleSharingProblem, in step: PeopleSharingSteps.Step) -> String? {
        switch (problem, step) {
        case (.changed, _): return nil
        case (.unsent(let count), _): return String(localized: "\(count) changes haven't been sent yet")
        case (.offline, .link), (.offline, .newLink):
            return String(localized: "You’re offline, so there is no link yet. Try again once you’re online.", table: "Sharing")
        case (.offline, .withdraw), (.offline, .stop):
            return String(localized: "You need to be online to stop sharing")
        case (.offline, .leave):
            return String(localized: "You need to be online to leave the share")
        case (.offline, .join):
            return String(localized: "Couldn't join because there's no internet connection. Check your connection and try again.", table: "Settings")
        case (_, .join):
            return String(localized: "Couldn't join the shared chapters right now. Try again in a moment.", table: "Settings")
        case (.offline, .chapters), (.refused, _), (.notReady, _), (.unavailable, _):
            return String(localized: "That didn’t work. Nothing has changed. Try again in a moment.", table: "Sharing")
        }
    }
}

/// Whether the person in `moments-shared` (`.first`) is the partner. Since the
/// pages for each person exist, whoever takes the first link is `.first`, so
/// that alone says nothing: the partner's name and face need evidence.
enum PartnerShare {
    /// Before this day Moments could only invite the partner. No released
    /// version had the pages then; it may move to the day they are turned on.
    static let onlyPartnerBefore = Date(timeIntervalSince1970: 1_798_156_800) // 2026-12-25
    private static let key = "moments.sharing.partnerShareSince"

    static func isPartner(_ person: SharedPerson, defaults: UserDefaults = .standard) -> Bool {
        guard person.id == .first, let since = person.since else { return false }
        if since < onlyPartnerBefore { return true }
        // The share made for the link sent beside the partner's face, here.
        guard let made = defaults.object(forKey: key) as? Double else { return false }
        return isSame(since, Date(timeIntervalSince1970: made))
    }

    /// A link into `moments-shared` was made: for the partner's face, or not.
    static func note(_ person: SharedPerson, isPartner: Bool, defaults: UserDefaults = .standard) {
        guard person.id == .first else { return }
        guard isPartner, let since = person.since else { return defaults.removeObject(forKey: key) }
        defaults.set(since.timeIntervalSince1970, forKey: key)
    }

    /// A share's date can come back from iCloud a little different.
    static func isSame(_ one: Date?, _ other: Date?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return abs(one.timeIntervalSince(other)) < 1
    }
}

/// Which link was made for whose face, until the app quits: a page opened again
/// hands out the link that still waits. Who is in the photos stays in memory
/// here; PR 8b keeps the matched person with the link.
@MainActor
final class LinksMade {
    struct Key: Hashable {
        let localPersonID: String
        let tripIDs: Set<String>
    }

    /// `since` tells one share from the next: `.first` is used again.
    struct Made {
        let person: SharedPerson.ID
        let since: Date?
    }

    static let shared = LinksMade()
    var made: [Key: Made] = [:]

    func forget(_ person: SharedPerson.ID) {
        made = made.filter { (_: Key, link: Made) -> Bool in link.person != person }
    }
    /// Links iCloud has not answered yet: a page closed and opened again waits for the same one.
    var making: [Key: Task<SharingLink, any Error>] = [:]
}

/// The steps on these pages that wait for iCloud: one at a time, and what
/// went wrong stays on the page until it is tried again.
@MainActor
@Observable
final class PeopleSharingSteps {
    enum Step: Equatable, Sendable {
        /// A new link. `localPersonID` is whose row was tapped: a second tap
        /// with the same chapters hands out the same link again, not another one.
        case link(tripIDs: Set<String>, localPersonID: String?)
        case newLink(SharedPerson.ID)
        /// Shares chapters with people who joined, or takes them back.
        case chapters(Set<String>, shared: Bool, with: Set<SharedPerson.ID>)
        case withdraw(SharedPerson.ID)
        case stop(SharedPerson.ID)
        case leave(SharedPerson.ID, sendingFirst: Bool)
        case join(OpenedInvitation)
    }

    private(set) var running: Step?
    private(set) var failed: Step?
    private(set) var problem: String?
    @ObservationIgnored private var failedIsForPartner = false
    /// Set by a page that can close while a link is being made. A link nobody
    /// was handed would then be lost, so it is taken back; one for a face is
    /// handed out again when that face is tapped.
    @ObservationIgnored var isPageShown = true
    /// Set once the system's share sheet has the link.
    @ObservationIgnored var isLinkHandedOut = false
    @ObservationIgnored private var linkIsForFace = false
    /// A link to hand to the system's share sheet.
    var link: SharingLink?
    @ObservationIgnored private let links: LinksMade

    init(links: LinksMade = .shared) { self.links = links }

    var isBusy: Bool { running != nil }

    func forgetProblem() {
        failed = nil
        problem = nil
    }

    func tryAgain(with sharing: any PeopleSharing) async {
        guard let failed else { return }
        await run(failed, with: sharing, isForPartner: failedIsForPartner)
    }

    /// Whether it was done. `isForPartner`: the link is for the face that is
    /// matched with the partner.
    @discardableResult
    func run(_ step: Step, with sharing: any PeopleSharing, isForPartner: Bool = false) async -> Bool {
        failedIsForPartner = isForPartner
        // Needs no iCloud, so a link that is being made must not swallow it.
        if case .chapters(let tripIDs, let shared, let ids) = step {
            forgetProblem()
            do { try setChapters(tripIDs, shared: shared, with: ids, sharing) } catch { return note(error, in: step) }
            return true
        }
        guard running == nil else { return false }
        running = step
        forgetProblem()
        defer { running = nil }
        do {
            switch step {
            case .link(let tripIDs, let localPersonID):
                let made: SharingLink = try await makeLink(tripIDs, localPersonID, isForPartner, sharing)
                await offer(made, isForFace: localPersonID != nil, with: sharing)
            case .newLink(let id):
                links.forget(id)
                await offer(try await sharing.newLink(for: id), isForFace: false, with: sharing)
            case .chapters: break
            case .withdraw(let id): try await sharing.withdraw(id)
            case .stop(let id): try await sharing.stop(with: id)
            case .leave(let id, let sendingFirst): try await sharing.leave(id, sendingFirst: sendingFirst)
            case .join(let invitation): try await sharing.join(invitation)
            }
            return true
        } catch { return note(error, in: step) }
    }

    /// Before a page closes, or once it is gone.
    func closePage(with sharing: any PeopleSharing) async {
        isPageShown = false
        guard let made = link, !isLinkHandedOut else { return }
        await offer(made, isForFace: linkIsForFace, with: sharing)
    }

    private func offer(_ made: SharingLink, isForFace: Bool, with sharing: any PeopleSharing) async {
        isLinkHandedOut = false
        linkIsForFace = isForFace
        link = isPageShown ? made : nil
        // Refused: it waits in Settings and is withdrawn there.
        if !isPageShown, !isForFace { try? await sharing.withdraw(made.person) }
    }

    private func note(_ error: any Error, in step: Step) -> Bool {
        let reason: PeopleSharingProblem = (error as? PeopleSharingProblem) ?? .refused
        problem = PeopleSharingText.problem(reason, in: step)
        failed = problem == nil ? nil : step
        return false
    }

    /// All or nothing, so that "Nothing has changed" is true: when one choice
    /// is not kept, those made before it are undone. Somebody who left
    /// meanwhile does not stop the others.
    private func setChapters(_ tripIDs: Set<String>, shared: Bool, with ids: Set<SharedPerson.ID>, _ sharing: any PeopleSharing) throws {
        var done: [(tripID: String, person: SharedPerson.ID)] = []
        var somebodyLeft = false
        for id in ids {
            let had: Set<String> = sharing.people.first { (person: SharedPerson) -> Bool in person.id == id }?.tripIDs ?? []
            for tripID in tripIDs {
                do {
                    try sharing.setTrip(tripID, shared: shared, with: id)
                    if had.contains(tripID) != shared { done.append((tripID, id)) }
                } catch PeopleSharingProblem.changed {
                    somebodyLeft = true
                } catch {
                    for step in done.reversed() { try? sharing.setTrip(step.tripID, shared: !shared, with: step.person) }
                    throw error
                }
            }
        }
        if somebodyLeft { throw PeopleSharingProblem.changed }
    }

    private func makeLink(
        _ tripIDs: Set<String>, _ localPersonID: String?, _ isForPartner: Bool, _ sharing: any PeopleSharing
    ) async throws -> SharingLink {
        let key: LinksMade.Key? = localPersonID.map { (id: String) -> LinksMade.Key in LinksMade.Key(localPersonID: id, tripIDs: tripIDs) }
        if let key, let earlier = links.made[key] {
            // Only while it is still that link, with just these chapters.
            let stillWaits: Bool = sharing.people.contains { (person: SharedPerson) -> Bool in
                person.id == earlier.person && person.state == .waiting && person.knowsTrips
                    && person.tripIDs == tripIDs && PartnerShare.isSame(person.since, earlier.since)
            }
            if stillWaits { return try await sharing.linkAgain(for: earlier.person) }
        }
        if let key, let making = links.making[key] { return try await making.value }
        let making: Task<SharingLink, any Error> = Task { try await sharing.makeLink(tripIDs: tripIDs) }
        if let key { links.making[key] = making }
        defer { if let key { links.making[key] = nil } }
        let link: SharingLink = try await making.value
        let person: SharedPerson? = sharing.people.first { (person: SharedPerson) -> Bool in person.id == link.person }
        if let person { PartnerShare.note(person, isPartner: isForPartner) }
        links.forget(link.person)
        if let key { links.made[key] = LinksMade.Made(person: link.person, since: person?.since) }
        return link
    }
}
