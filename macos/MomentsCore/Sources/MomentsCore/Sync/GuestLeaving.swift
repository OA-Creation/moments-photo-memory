// high-risk: sharing: ends the zone of a guest who left, and joins two zones of one person
import Foundation

extension GuestInvitations {
    // MARK: Who left

    /// iCloud no longer has the guest in. What they wrote last may not be
    /// here yet, and goes with the zone: it is read once more to its end first.
    func guestLeft(_ id: String, in account: Account) async throws {
        // Each time, as the engine may be a new one.
        await account.holdSends(id, true)
        let wasRead: Bool = await account.wasReadWhileHeld(id)
        try check(account)
        var ledger = try open(id, in: account)
        guard wasRead else {
            let tries: Int = leaving[id] ?? 0
            leaving[id] = tries + 1
            account.readAgain(tries)
            throw PeopleSharingProblem.notReady
        }
        ledger.leave(at: now())
        try await end(id, ledger, in: account)
        leaving[id] = nil
    }

    /// A zone and link of their own for somebody who left, with the chapters
    /// they had. The old link never works again.
    public func newLink(id: String) async throws -> SharingLink {
        let account = try current()
        try await turn(id, in: account)
        defer { busy.remove(id) }
        guard case .some(.some(let ledger)) = try kept({ try account.ledgers.all() })[id],
              ledger.leftAt != nil || leaving[id] != nil, ledger.renewedAt == nil else { throw PeopleSharingProblem.changed }
        let link = try await makeLink(tripIDs: ledger.scope.sharedTripIDs)
        // Without this note they are only shown twice.
        if (try? check(account)) != nil, case .some(.some(var ledger)) = try? account.ledgers.all()[id] {
            ledger.renew(at: now())
            try? account.ledgers.save(ledger, id: id)
            account.ledgerChanged(id)
        }
        return link
    }

    // MARK: One person, one zone

    /// Somebody who opened two links keeps one zone with all the chapters:
    /// `moments-shared` if they are in it, or else the one made first, on
    /// whichever device and in whatever order they are found. Only where iCloud has them in both: a zone they left ends by
    /// itself. `here`: where they were just seen.
    func joinDoubles(here: Set<String>, in account: Account) async {
        do {
            let zones: [(id: String, ledger: GuestLedger)] = try Self.openZones(in: account)
                .compactMap { (id: String, row: GuestLedger?) -> (id: String, ledger: GuestLedger)? in row.map { (id, $0) } }
            let byGuest = Dictionary(grouping: zones.filter { $0.ledger.guestAccountID != nil }) { $0.ledger.guestAccountID ?? "" }
            for (guest, theirs) in byGuest {
                let mayBeFirst: Bool = account.first()?.accountID == guest
                guard theirs.count > 1 || mayBeFirst else { continue }
                let order: [String] = theirs.sorted { (a, b) -> Bool in
                    let (left, right) = (a.ledger.madeAt ?? .distantPast, b.ledger.madeAt ?? .distantPast)
                    return left == right ? a.id < b.id : left < right
                }.map(\.id)
                let free: [String] = order.filter { !busy.contains($0) }
                // The first must be free too, or another would be kept.
                guard free.count == order.count else { continue }
                busy.formUnion(order)
                defer { busy.subtract(order) }
                var keep: String?
                if mayBeFirst, try await wait(account, for: { try await account.isFirst(guest) }) { keep = GuestLedger.first }
                for id in order {
                    if !here.contains(id) {
                        let share = try await wait(account) { try await account.cloud.share(id: id) }
                        guard share?.joinedAccountIDs == [guest] else { continue }
                    }
                    guard let first = keep else {
                        keep = id
                        continue
                    }
                    try await move(id, try open(id, in: account), into: first, in: account)
                }
            }
        } catch {}
    }

    /// The chapters are on disk in the zone that stays before the other ends.
    /// Both are read now, as they may have been changed meanwhile. A chapter
    /// taken back later than it was shared stays out.
    func move(_ id: String, _ ending: GuestLedger, into other: String, in account: Account) async throws {
        try check(account)
        try join(ending.scope, into: other, in: account)
        var ending = ending
        ending.move(to: other)
        try await end(id, ending, in: account)
    }

    private func join(_ scope: OwnerSharingScopeLedger, into other: String, in account: Account) throws {
        if other == GuestLedger.first { return try account.addToFirst(scope) }
        var ledger = try open(other, in: account)
        let before = ledger
        ledger.scope.join(scope)
        guard ledger != before else { return }
        try kept { try account.ledgers.save(ledger, id: other) }
        account.ledgerChanged(other)
    }

    /// Another device may not have known yet that a zone was joined into
    /// another, and shared or took back a chapter there: that counts where the
    /// person is now. Only as long as it is the same share.
    func takeLateDecisions(in account: Account) {
        guard (try? check(account)) != nil, let rows = try? account.ledgers.all() else { return }
        for (id, row) in rows.sorted(by: { $0.key < $1.key }) {
            guard let ledger = row, let closed = ledger.closedAt, let guest = ledger.guestAccountID,
                  ledger.ownerAccountID ?? account.accountID == account.accountID, var zone = ledger.movedTo else { continue }
            var seen: Set<String> = [id]
            while seen.insert(zone).inserted, case .some(.some(let next)) = rows[zone], next.closedAt != nil, let later = next.movedTo {
                zone = later
            }
            if zone == GuestLedger.first {
                guard let first = account.first(), first.accountID == guest, !(closed < first.since) else { continue }
            } else {
                guard case .some(.some(let next)) = rows[zone], next.guestAccountID == guest else { continue }
            }
            try? join(ledger.scope, into: zone, in: account)
        }
    }
}
