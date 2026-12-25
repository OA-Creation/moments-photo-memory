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
        var here = Set<String>()
        for (id, row) in zones.sorted(by: { $0.key < $1.key }) {
            guard let ledger = row, ledger.guestAccountID == nil || leaving[id] != nil || changed.contains(id) else { continue }
            guard busy.insert(id).inserted else {
                left.insert(id)
                continue
            }
            defer { busy.remove(id) }
            do { if try await readSeat(id, in: account) { here.insert(id) } } catch {
                // With another account these zones say nothing.
                if (try? check(account)) == nil { return [] }
                left.insert(id)
            }
        }
        await joinDoubles(here: here, in: account)
        takeLateDecisions(in: account)
        return left.intersection(changed)
    }

    /// Whether the guest the ledger names is in the zone now.
    @discardableResult
    func readSeat(_ id: String, in account: Account) async throws -> Bool {
        // Gone is told by the engine, and settled in ``zoneEnded(id:)``.
        guard let share = try await wait(account, for: { try await account.cloud.share(id: id) }) else { return false }
        var ledger = try open(id, in: account)
        let joined: Set<String> = share.joinedAccountIDs
        let places: Int = share.participants.filter { !$0.isOwner && $0.hasAccepted }.count
        switch GuestSeat(participants: share.participants, joinedAccountIDs: joined, ledger: ledger) {
        case .taken:
            if leaving.removeValue(forKey: id) != nil { await account.holdSends(id, false) }
            // Without a name iCloud is asked again next time.
            guard let guest = joined.first else { return false }
            guard ledger.guestAccountID == nil else { return true }
            // One person has one zone, and `moments-shared` comes first.
            if try await wait(account, for: { try await account.isFirst(guest) }) {
                ledger = try open(id, in: account)
                ledger.join(accountID: guest, at: now())
                try await move(id, ledger, into: GuestLedger.first, in: account)
                return false
            }
            // It may have been changed while iCloud was asked about the others.
            ledger = try open(id, in: account)
            ledger.join(accountID: guest, at: now())
            try kept { try account.ledgers.save(ledger, id: id) }
            account.ledgerChanged(id)
            await account.register(id)
            return true
        case .closed:
            if ledger.guestAccountID != nil, places == 0, joined.isEmpty {
                try await guestLeft(id, in: account)
                return false
            }
            let strangers: Set<String> = joined.subtracting([ledger.guestAccountID].compactMap { $0 })
            guard places > 1 || joined.count > 1 || (ledger.guestAccountID != nil && !strangers.isEmpty) else { return false }
            // Somebody else got in: the zone is over for everyone, at once.
            for account in joined.sorted() { ledger.join(accountID: account, at: now()) }
            try await end(id, ledger, in: account)
        case .new, .waiting:
            break
        }
        return false
    }

    /// Closes the ledger as it is now and deletes the zone, also after a
    /// restart (``finishBegun()``).
    func end(_ id: String, _ ledger: GuestLedger, in account: Account) async throws {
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
        try kept { try startAnew(id, in: account) }
        var joined = host
        joined.endedAt = nil
        joined.tripIDs = (try? GuestZoneIndex.load(accountFolder: account.folder))?.hosts[id]?.tripIDs
        try kept { try note(host: joined, id, in: account) }
    }

    /// Leaves somebody's zone: iCloud first, then this device. What the zone
    /// brought goes once the engines are made anew (``clearEnded(remove:)``).
    ///
    /// `sendFirst` sends what waits and says how much is left; nil when that
    /// can't be told. With anything left the person stays.
    ///
    /// If iCloud's answer is lost, or the app ends before it is on disk, the
    /// engine finds the zone gone, and ``hostEnded(id:)`` does the rest.
    public func leave(id: String, sendFirst: (@MainActor () async -> Int?)? = nil) async throws {
        let account = try current()
        try await turn("from-" + id, in: account)
        defer { busy.remove("from-" + id) }
        guard let host = try kept({ try GuestZoneIndex.load(accountFolder: account.folder) }).hosts[id], host.endedAt == nil else {
            throw PeopleSharingProblem.changed
        }
        if let sendFirst {
            let unsent: Int? = try await wait(account) { await sendFirst() }
            if unsent != 0 {
                // Why: no connection, the zone is over, or iCloud is full or busy.
                let isGone: Bool
                do { isGone = try await wait(account) { try await account.cloud.isGone(id: id, host: host) } } catch { throw Self.problem(error) }
                if isGone { throw PeopleSharingProblem.changed }
                throw unsent.map { PeopleSharingProblem.unsent($0) } ?? .notReady
            }
        }
        await account.stopSyncingHost(id, host)
        // With another account now, nothing was asked: this one is still a guest.
        try check(account)
        do { try await wait(account) { try await account.cloud.leaveZone(id: id, host: host) } } catch {
            try check(account)
            await account.syncHost(id)
            throw Self.problem(error)
        }
        do {
            // Read anew: its chapters may have been kept meanwhile.
            var left = try GuestZoneIndex.load(accountFolder: account.folder).hosts[id] ?? host
            left.endedAt = now()
            try note(host: left, id, in: account)
        } catch {
            // They are out all the same, and the engine will say so.
            await account.syncHost(id)
        }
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
        let asked: GuestZoneIndex = try kept { try GuestZoneIndex.load(accountFolder: account.folder) }
        let joined = try await wait(account) { try await account.cloud.joinedZones() }
        var index = try kept { try GuestZoneIndex.load(accountFolder: account.folder) }
        let before = index
        for (id, host) in joined where !busy.contains("from-" + id) {
            // Left or ended since iCloud was asked: its answer is the older one.
            guard index.hosts[id]?.endedAt == asked.hosts[id]?.endedAt else { continue }
            guard GuestZone.id(fromZoneName: GuestZone.zoneName(for: id)) != nil else { continue }
            if let known = index.hosts[id], known.zoneOwnerName != host.zoneOwnerName || known.endedAt == nil { continue }
            // Until its folder is gone it stays ended.
            guard (try? startAnew(id, in: account)) != nil else { continue }
            let tripIDs: Set<String>? = try kept { try GuestZoneIndex.load(accountFolder: account.folder) }.hosts[id]?.tripIDs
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
