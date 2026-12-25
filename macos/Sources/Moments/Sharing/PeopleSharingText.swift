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

    /// What a person is called. The names people chose for themselves and the
    /// matched people (PRs 7b and 8b) go here; until then only the person in
    /// today's share has a name, the one typed in Settings.
    static func name(of person: SharedPerson, partnerName: String) -> String {
        AuthorNames.label(isOwn: false, myName: "", partnerName: person.id == .first ? partnerName : "")
    }

    /// Whether somebody in the photos is offered a link: not oneself, and not
    /// the partner while today's share is with them.
    static func isOffered(_ relation: PersonRelation?, people: [SharedPerson]) -> Bool {
        switch relation?.role {
        case .me: return false
        case .partner: return !people.contains { (person: SharedPerson) -> Bool in person.id == .first && person.isMine && person.state != .left }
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

/// Which link was made for whose face, until the app quits: a page opened again
/// hands out the link that still waits. Who is in the photos stays in memory
/// here; PR 8b keeps the matched person with the link.
@MainActor
final class LinksMade {
    struct Key: Hashable {
        let localPersonID: String
        let tripIDs: Set<String>
    }

    static let shared = LinksMade()
    var made: [Key: SharedPerson.ID] = [:]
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
        await run(failed, with: sharing)
    }

    /// Whether it was done.
    @discardableResult
    func run(_ step: Step, with sharing: any PeopleSharing) async -> Bool {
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
            case .link(let tripIDs, let localPersonID): link = try await makeLink(tripIDs, localPersonID, sharing)
            case .newLink(let id): link = try await sharing.newLink(for: id)
            case .chapters: break
            case .withdraw(let id): try await sharing.withdraw(id)
            case .stop(let id): try await sharing.stop(with: id)
            case .leave(let id, let sendingFirst): try await sharing.leave(id, sendingFirst: sendingFirst)
            case .join(let invitation): try await sharing.join(invitation)
            }
            return true
        } catch { return note(error, in: step) }
    }

    private func note(_ error: any Error, in step: Step) -> Bool {
        let reason: PeopleSharingProblem = (error as? PeopleSharingProblem) ?? .refused
        problem = PeopleSharingText.problem(reason, in: step)
        failed = problem == nil ? nil : step
        return false
    }

    /// Everybody is tried; what went wrong for one does not stop the others.
    private func setChapters(_ tripIDs: Set<String>, shared: Bool, with ids: Set<SharedPerson.ID>, _ sharing: any PeopleSharing) throws {
        var trouble: PeopleSharingProblem?
        for id in ids {
            for tripID in tripIDs {
                do { try sharing.setTrip(tripID, shared: shared, with: id) } catch {
                    let reason: PeopleSharingProblem = (error as? PeopleSharingProblem) ?? .refused
                    // "It changed meanwhile" says nothing, so it must not hide another reason.
                    if trouble == nil || trouble == .changed { trouble = reason }
                }
            }
        }
        if let trouble { throw trouble }
    }

    private func makeLink(_ tripIDs: Set<String>, _ localPersonID: String?, _ sharing: any PeopleSharing) async throws -> SharingLink {
        let key: LinksMade.Key? = localPersonID.map { (id: String) -> LinksMade.Key in LinksMade.Key(localPersonID: id, tripIDs: tripIDs) }
        if let key, let earlier = links.made[key],
           sharing.people.contains(where: { (person: SharedPerson) -> Bool in person.id == earlier && person.state == .waiting }) {
            return try await sharing.linkAgain(for: earlier)
        }
        if let key, let making = links.making[key] { return try await making.value }
        let making: Task<SharingLink, any Error> = Task { try await sharing.makeLink(tripIDs: tripIDs) }
        if let key { links.making[key] = making }
        defer { if let key { links.making[key] = nil } }
        let link: SharingLink = try await making.value
        // `.first` is used again after a withdrawn link: it is for this face now.
        links.made = links.made.filter { (_: LinksMade.Key, person: SharedPerson.ID) -> Bool in person != link.person }
        if let key { links.made[key] = link.person }
        return link
    }
}
