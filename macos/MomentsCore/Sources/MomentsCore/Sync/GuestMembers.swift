// high-risk: sharing: notes who joined a guest zone, and which zones this person is a guest in
import Foundation

/// Once a link was opened, on either side, and what another device did.
extension GuestInvitations {
    // MARK: The owner

    /// Reads who is in the zones whose link is out, and in those whose share
    /// `changed`. Who joined is on disk before anything is sent to the zone:
    /// it stays shut while its ledger names nobody. Returns those of `changed`
    /// to ask about again.
    @discardableResult
    public func readSeats(changed: Set<String> = []) async -> Set<String> {
        guard let account = account(), let zones = try? Self.openZones(in: account) else { return changed }
        var left = Set<String>()
        for (id, row) in zones.sorted(by: { $0.key < $1.key }) {
            guard let ledger = row, ledger.guestAccountID == nil || changed.contains(id) else { continue }
            guard busy.insert(id).inserted else {
                left.insert(id)
                continue
            }
            defer { busy.remove(id) }
            do { try await readSeat(id, in: account) } catch {
                // With another account these zones say nothing.
                if (try? check(account)) == nil { return [] }
                left.insert(id)
            }
        }
        return left.intersection(changed)
    }

    private func readSeat(_ id: String, in account: Account) async throws {
        // Gone is told by the engine, and settled in ``zoneEnded(id:)``.
        guard let share = try await wait(account, for: { try await account.cloud.share(id: id) }) else { return }
        var ledger = try open(id, in: account)
        let joined: Set<String> = share.joinedAccountIDs
        let places: Int = share.participants.filter { !$0.isOwner && $0.hasAccepted }.count
        switch GuestSeat(participants: share.participants, joinedAccountIDs: joined, ledger: ledger) {
        case .taken:
            // Without a name iCloud is asked again next time.
            guard ledger.guestAccountID == nil, let guest = joined.first else { return }
            if try await alreadyHas(guest, id, in: account) {
                ledger = try open(id, in: account)
                ledger.join(accountID: guest, at: now())
                try await end(id, ledger, in: account)
                return
            }
            // It may have been changed while iCloud was asked about the others.
            ledger = try open(id, in: account)
            ledger.join(accountID: guest, at: now())
            try kept { try account.ledgers.save(ledger, id: id) }
            account.ledgerChanged(id)
            await account.register(id)
        case .closed:
            let strangers: Set<String> = joined.subtracting([ledger.guestAccountID].compactMap { $0 })
            guard places > 1 || joined.count > 1 || (ledger.guestAccountID != nil && !strangers.isEmpty) else { return }
            // Somebody else got in: the zone is over for everyone, at once.
            for account in joined.sorted() { ledger.join(accountID: account, at: now()) }
            try await end(id, ledger, in: account)
        case .new, .waiting:
            return
        }
    }

    /// One person has one zone: whoever is shared with already gets the new
    /// chapters there, on disk before the new zone ends. Only where iCloud
    /// still has them in: someone who left starts anew. The chapters are read
    /// after each answer, as they may be changed meanwhile.
    private func alreadyHas(_ guest: String, _ id: String, in account: Account) async throws -> Bool {
        if try await wait(account, for: { try await account.isFirst(guest) }) {
            try account.addToFirst(try open(id, in: account).sharedTripIDs)
            return true
        }
        let others: [String] = try Self.openZones(in: account).filter { $0.key != id && $0.value?.guestAccountID == guest }.keys.sorted()
        for other in others where !busy.contains(other) {
            guard let share = try await wait(account, for: { try await account.cloud.share(id: other) }),
                  share.joinedAccountIDs == [guest], var ledger = try? open(other, in: account) else { continue }
            let added: Set<String> = try open(id, in: account).sharedTripIDs.subtracting(ledger.sharedTripIDs)
            if !added.isEmpty {
                ledger.scope.record(tripIDs: added, shared: true, at: now())
                try kept { try account.ledgers.save(ledger, id: other) }
                account.ledgerChanged(other)
            }
            return true
        }
        return false
    }

    /// Closes the ledger as it is now and deletes the zone, also after a
    /// restart (``finishBegun()``).
    private func end(_ id: String, _ ledger: GuestLedger, in account: Account) async throws {
        var ledger = ledger
        ledger.close(at: now())
        try kept {
            try note(begun: true, id, in: account)
            try account.ledgers.save(ledger, id: id)
        }
        account.ledgerChanged(id)
        await clear(id, in: account)
    }

    /// The engine heard that one of this person's zones is gone, perhaps ended
    /// on another device. True once that is settled, false while it is not
    /// known; nil when the zone is there after all.
    public func zoneEnded(id: String) async -> Bool? {
        guard let account = account(), busy.insert(id).inserted else { return false }
        defer { busy.remove(id) }
        do {
            guard try await wait(account, for: { try await account.cloud.share(id: id) }) == nil else { return nil }
            guard case .some(.some(var ledger)) = try account.ledgers.all()[id], ledger.closedAt == nil else { return true }
            ledger.close(at: now())
            try account.ledgers.save(ledger, id: id)
            account.ledgerChanged(id)
            return true
        } catch { return false }
    }

    // MARK: The guest

    /// iCloud first, then this device. If that fails, or the app ends in
    /// between, ``findZones()`` finds the zone.
    public func join(id: String, host: GuestZoneIndex.Host, accept: @MainActor () async throws -> Void) async throws {
        let account = try current()
        guard busy.insert("from-" + id).inserted else { throw PeopleSharingProblem.notReady }
        defer { busy.remove("from-" + id) }
        let index = try kept { try GuestZoneIndex.load(accountFolder: account.folder) }
        // An ID is used once. The same one from somebody else is made up.
        if let known = index.hosts[id], known.zoneOwnerName != host.zoneOwnerName { throw PeopleSharingProblem.refused }
        do { try await wait(account, for: accept) } catch { throw Self.problem(error) }
        var joined = host
        joined.endedAt = nil
        joined.tripIDs = (try? GuestZoneIndex.load(accountFolder: account.folder))?.hosts[id]?.tripIDs
        try kept { try note(host: joined, id, in: account) }
    }

    /// The engine heard that somebody's zone is gone. As ``zoneEnded(id:)``.
    public func hostEnded(id: String) async -> Bool? {
        guard let account = account(), busy.insert("from-" + id).inserted else { return false }
        defer { busy.remove("from-" + id) }
        do {
            guard let host = try GuestZoneIndex.load(accountFolder: account.folder).hosts[id], host.endedAt == nil else { return true }
            guard try await wait(account, for: { try await account.cloud.isGone(id: id, host: host) }) else { return nil }
            // Read anew: its chapters may have been kept meanwhile.
            guard var ended = try GuestZoneIndex.load(accountFolder: account.folder).hosts[id] else { return false }
            ended.endedAt = now()
            try note(host: ended, id, in: account)
            return true
        } catch { return false }
    }

    private func note(host: GuestZoneIndex.Host, _ id: String, in account: Account) throws {
        var index = try GuestZoneIndex.load(accountFolder: account.folder)
        index.hosts[id] = host
        try index.save(accountFolder: account.folder)
    }

    // MARK: Both

    /// Zones another device joined or made. `ownZoneWasRead`: every ledger
    /// that reached iCloud is here, so a zone without one has none.
    public func findZones(ownZoneWasRead: Bool) async throws {
        let account = try current()
        let joined = try await wait(account) { try await account.cloud.joinedZones() }
        var index = try kept { try GuestZoneIndex.load(accountFolder: account.folder) }
        let before = index
        for (id, host) in joined where !busy.contains("from-" + id) {
            guard GuestZone.id(fromZoneName: GuestZone.zoneName(for: id)) != nil else { continue }
            if let known = index.hosts[id], known.zoneOwnerName != host.zoneOwnerName || known.endedAt == nil { continue }
            let tripIDs: Set<String>? = index.hosts[id]?.tripIDs
            index.hosts[id] = host
            index.hosts[id]?.tripIDs = tripIDs
        }
        if index != before { try kept { try index.save(accountFolder: account.folder) } }

        guard ownZoneWasRead else { return }
        let zones = try await wait(account) { try await account.cloud.ownZones() }
        var people: [SharedPerson] = []
        for id in zones.sorted() {
            guard try kept({ try account.ledgers.all() })[id] == nil,
                  try !kept({ try GuestZoneIndex.load(accountFolder: account.folder) }).begun.contains(id),
                  let share = try await wait(account, for: { try await account.cloud.share(id: id) }) else { continue }
            let guests: [InvitationLinkPlan.Participant] = share.participants.filter { !$0.isOwner }
            // Without a place nobody can be in it.
            guard !guests.isEmpty else { continue }
            let isJoined: Bool = guests.contains(where: \.hasAccepted)
            let tripIDs = try await wait(account) { try await account.cloud.tripIDs(id: id) }
            people.append(SharedPerson(
                id: .guest(id), state: isJoined ? .joined : .waiting, accountID: share.joinedAccountIDs.first, tripIDs: tripIDs
            ))
        }
        unexplained = (account.accountID, people)
    }
}
