// high-risk: sharing: ends sharing with one person: stops, or withdraws a link
import Foundation

/// How a guest zone ends, on its owner's devices. As ``ShareExit``: iCloud
/// first, and until it has deleted the zone nothing is given up here.
extension GuestInvitations {
    /// Ends sharing with one person, also in a zone that no ledger tells of
    /// or whose ledger can't be read. Nobody else's zone is touched.
    public func stop(id: String) async throws { try await stop(id, withdrawing: false) }

    /// Takes back a link nobody used. Whoever just joined stays, and is shown.
    public func withdraw(id: String) async throws { try await stop(id, withdrawing: true) }

    private func stop(_ id: String, withdrawing: Bool) async throws {
        let account = try current()
        try await turn(id, in: account)
        defer { busy.remove(id) }
        guard try isThere(id, in: account) else { throw PeopleSharingProblem.changed }
        // On disk first, so that a restart goes on. What an earlier try saw stays.
        try kept {
            try note(id, in: account) { (ending: inout GuestZoneIndex.Ending?) in
                ending = .init(accountIDs: ending?.accountIDs ?? [], isWithdrawal: withdrawing)
            }
        }
        await account.stopSyncing(id)
        // With another account now, this one's next start goes on.
        try check(account)
        do { try await finish(id, in: account) } catch {
            try check(account)
            // Still shared as before, for all that is known.
            try? await syncOn(id, in: account)
            throw Self.problem(error)
        }
    }

    /// Asks iCloud to delete a zone that is noted, and nobody syncs any more.
    /// Who is in it is read just before, as the link worked until now. Throws
    /// with the note as it has to stay.
    private func finish(_ id: String, in account: Account) async throws {
        let share: GuestShare? = try await wait(account) { try await account.cloud.share(id: id) }
        let joined: Set<String> = share?.joinedAccountIDs ?? []
        let isUsed: Bool = !joined.isEmpty || share?.participants.contains { !$0.isOwner && $0.hasAccepted } == true
        let isWithdrawal: Bool = try GuestZoneIndex.load(accountFolder: account.folder).endings[id]?.isWithdrawal == true
        if isWithdrawal, isUsed {
            showJoined(id, joined.first)
            throw PeopleSharingProblem.changed
        }
        try kept { try note(id, in: account) { $0?.accountIDs.formUnion(joined) } }
        try await wait(account) { try await account.cloud.deleteZone(id: id) }
        close(id, in: account)
    }

    /// It was not ended. Perhaps the zone is gone all the same and the answer
    /// was lost: that is looked up in ``finishStopping()``.
    private func syncOn(_ id: String, in account: Account) async throws {
        try note(id, in: account) { $0?.isUnanswered = true }
        guard try account.ledgers.all().keys.contains(id) else { return }
        await account.register(id)
        try check(account)
        try await readSeat(id, in: account)
    }

    /// After a start and after each sync: what was being stopped when the app
    /// ended, could not be noted then, or got no answer.
    public func finishStopping() async {
        guard let account = account(), let index = try? GuestZoneIndex.load(accountFolder: account.folder) else { return }
        for id in index.endings.keys.sorted() where busy.insert(id).inserted {
            defer { busy.remove(id) }
            do {
                // Another step may have finished it meanwhile.
                guard let ending = try GuestZoneIndex.load(accountFolder: account.folder).endings[id] else { continue }
                if ending.isUnanswered {
                    let share = try await wait(account) { try await account.cloud.share(id: id) }
                    if share == nil {
                        // Gone, so from now on it is over, whatever fails here.
                        try note(id, in: account) { $0?.isUnanswered = false }
                        await account.stopSyncing(id)
                        try check(account)
                        // Also when only the share is gone.
                        try await wait(account) { try await account.cloud.deleteZone(id: id) }
                        close(id, in: account)
                    } else if ending.accountIDs.isEmpty || isKnown(ending.accountIDs, id, in: account) {
                        try note(id, in: account) { $0 = nil }
                    }
                    continue
                }
                do { try await finish(id, in: account) } catch PeopleSharingProblem.changed {
                    // Somebody joined after all, and stays.
                    try check(account)
                    try await syncOn(id, in: account)
                }
            } catch {
                if (try? check(account)) == nil { return }
            }
        }
    }

    /// The zone is gone. Its ledger stays, closed, as it says who was in it.
    /// Until that is on disk the zone stays noted, and the person `closing`:
    /// one whose ledger can't be read still holds `moments-shared` back.
    private func close(_ id: String, in account: Account) {
        do {
            let joined: Set<String> = try GuestZoneIndex.load(accountFolder: account.folder).endings[id]?.accountIDs ?? []
            let row: GuestLedger?? = try account.ledgers.all()[id]
            // Nil inside: there is one, and it can't be read.
            guard var ledger = row ?? (row == nil ? GuestLedger(ownerAccountID: account.accountID) : nil) else { return }
            for guest in joined.sorted() { ledger.join(accountID: guest, at: now()) }
            ledger.close(at: now())
            try account.ledgers.save(ledger, id: id)
            leaving[id] = nil
            account.ledgerChanged(id)
            try note(id, in: account) { $0 = nil }
            let folder: URL = GuestZone.engineFolder(accountFolder: account.folder, id: id, owned: true)
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
        } catch {}
    }

    // MARK: The list

    /// This person's guests: everyone who may have access, whom a link waits
    /// for, and who left and has no new link yet.
    func guests(in account: Account) throws -> [SharedPerson] {
        let rows: [String: GuestLedger?] = try account.ledgers.all()
        let open: [String: GuestLedger?] = try Self.openZones(in: account)
        let stopping: Set<String> = (try? GuestZoneIndex.load(accountFolder: account.folder).stopping) ?? []
        let here: [String] = open.filter { leaving[$0.key] == nil }.compactMap { $0.value?.guestAccountID }
        return rows.compactMap { (id: String, ledger: GuestLedger?) -> SharedPerson? in
            guard ledger?.ownerAccountID ?? account.accountID == account.accountID else { return nil }
            let state: SharedPerson.State
            if stopping.contains(id) {
                state = .closing
            } else if let ledger, ledger.leftAt != nil || (leaving[id] != nil && open.keys.contains(id)) {
                // Not again once they are back, or were sent a new link.
                guard ledger.renewedAt == nil, !here.contains(ledger.guestAccountID ?? "") else { return nil }
                state = .left
            } else {
                guard open.keys.contains(id) else { return nil }
                state = ledger.map { $0.guestAccountID == nil } == true ? .waiting : .joined
            }
            return SharedPerson(
                id: .guest(id), state: state, accountID: ledger?.guestAccountID,
                tripIDs: ledger?.scope.sharedTripIDs ?? [], knowsTrips: ledger != nil, since: ledger?.joinedAt
            )
        }
    }

    // MARK: Helpers

    /// A sync may be asking iCloud about this zone: that takes a moment, and
    /// the person who pressed the button waits for it.
    func turn(_ id: String, in account: Account) async throws {
        for _ in 0..<200 {
            if busy.insert(id).inserted { return }
            try? await Task.sleep(for: .milliseconds(50))
            try check(account)
        }
        throw PeopleSharingProblem.notReady
    }

    /// Whether there is a zone to end: open here, or found in iCloud alone.
    private func isThere(_ id: String, in account: Account) throws -> Bool {
        let rows: [String: GuestLedger?] = try kept { try account.ledgers.all() }
        guard let row = rows[id] else {
            return unexplained?.accountID == account.accountID && unexplained?.people.contains { $0.id == .guest(id) } == true
        }
        return row?.closedAt == nil && row?.ownerAccountID ?? account.accountID == account.accountID
    }

    /// Whether the ledger names all of them, so that the note may go.
    private func isKnown(_ guests: Set<String>, _ id: String, in account: Account) -> Bool {
        guard case .some(.some(let ledger)) = try? account.ledgers.all()[id] else { return false }
        return guests.isSubset(of: ledger.everyoneEverIn)
    }

    /// A zone without a ledger is shown as it was found.
    private func showJoined(_ id: String, _ guest: String?) {
        guard let index = unexplained?.people.firstIndex(where: { $0.id == .guest(id) }) else { return }
        unexplained?.people[index].state = .joined
        unexplained?.people[index].accountID = guest
    }

    private func note(
        _ id: String, in account: Account, _ change: (inout GuestZoneIndex.Ending?) -> Void
    ) throws {
        var index = try GuestZoneIndex.load(accountFolder: account.folder)
        change(&index.endings[id])
        try index.save(accountFolder: account.folder)
    }
}
