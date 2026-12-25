// high-risk: sharing: ends the zone of a guest who left, and joins two zones of one person
import Foundation

extension GuestInvitations {
    // MARK: Who left

    /// iCloud no longer has the guest in. What they wrote last may not be
    /// here yet, and goes with the zone: it is read once more to its end first.
    func guestLeft(_ id: String, in account: Account) async throws {
        // Each time, as the engine may be a new one.
        await account.holdSends(id, true)
        let read: String? = await account.lastWholeRead(id)
        try check(account)
        var ledger = try open(id, in: account)
        guard let before = leaving[id] else {
            leaving.updateValue(read, forKey: id)
            account.readAgain()
            throw PeopleSharingProblem.notReady
        }
        guard let read, read != before else { throw PeopleSharingProblem.notReady }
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
        if case .some(.some(var ledger)) = try? account.ledgers.all()[id] {
            ledger.renew(at: now())
            try? account.ledgers.save(ledger, id: id)
            account.ledgerChanged(id)
        }
        return link
    }

    // MARK: One person, one zone

    /// Somebody who opened two links keeps one zone with all the chapters:
    /// the one made first, on whichever device and in whatever order they are
    /// found. Only where iCloud has them in both: a zone they left ends by
    /// itself. `here`: where they were just seen.
    func joinDoubles(here: Set<String>, in account: Account) async {
        do {
            let zones: [(id: String, ledger: GuestLedger)] = try Self.openZones(in: account)
                .compactMap { (id: String, row: GuestLedger?) -> (id: String, ledger: GuestLedger)? in row.map { (id, $0) } }
            let byGuest = Dictionary(grouping: zones.filter { $0.ledger.guestAccountID != nil }) { $0.ledger.guestAccountID ?? "" }
            for (guest, theirs) in byGuest where theirs.count > 1 {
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
                for id in order {
                    if !here.contains(id) {
                        let share = try await wait(account) { try await account.cloud.share(id: id) }
                        guard share?.joinedAccountIDs == [guest] else { continue }
                    }
                    guard let first = keep else {
                        keep = id
                        continue
                    }
                    try await move(id, into: first, in: account)
                }
            }
        } catch {}
    }

    /// The chapters are on disk in the zone that stays before the other ends.
    /// Both are read now, as they may have been changed meanwhile. A chapter
    /// taken back later than it was shared stays out.
    private func move(_ id: String, into other: String, in account: Account) async throws {
        let ending = try open(id, in: account)
        var ledger = try open(other, in: account)
        if !ledger.scope.changes(joining: ending.scope).isEmpty {
            ledger.scope = .merge(ledger.scope, ending.scope)
            try kept { try account.ledgers.save(ledger, id: other) }
            account.ledgerChanged(other)
        }
        try await end(id, ending, in: account)
    }
}
