@testable import MomentsCore

/// A look of its own for one view, where a test has only one.
extension PartnerZoneView {
    convenience init(library: SyncLocalStore, currentAccountID: String, partnerAccountID: String?, guests: KnownGuests,
                     isOthersTrip: @escaping (String) -> Bool = { _ in false }, brought: BroughtByOthers = BroughtByOthers()) {
        try! self.init(library: library, currentAccountID: currentAccountID, partnerAccountID: partnerAccountID, guests: guests, isOthersTrip: isOthersTrip, brought: brought,
                  everything: { (library as? InMemorySyncLocalStore).map { Array($0.records.values) } ?? [] })
    }

    func visible(_ records: [SyncRecord], sharedTrips: Set<String>? = nil) -> [SyncRecord] {
        visible(brought.look(records, me: currentAccountID, isOthersTrip: isOthersTrip), sharedTrips: sharedTrips)
    }
}

extension GuestZoneView {
    convenience init(library: SyncLocalStore, side: Side, currentAccountID: String, otherAccountID: String?, guests: KnownGuests = .none,
                     isOthersTrip: @escaping (String) -> Bool = { _ in false }, brought: BroughtByOthers = BroughtByOthers()) {
        try! self.init(library: library, side: side, currentAccountID: currentAccountID, otherAccountID: otherAccountID, guests: guests, isOthersTrip: isOthersTrip, brought: brought,
                  everything: { (library as? InMemorySyncLocalStore).map { Array($0.records.values) } ?? [] })
    }

    func visible(_ records: [SyncRecord], sharedTrips: Set<String>? = nil) -> [SyncRecord] {
        visible(brought.look(records, me: currentAccountID, isOthersTrip: isOthersTrip), sharedTrips: sharedTrips)
    }
}

extension BroughtByOthers {
    func lookAtLaunch(_ records: [SyncRecord], me: String) { _ = look(records, me: me) }
}

extension KnownGuests {
    init(ledgers: [GuestLedger?], hosts: Set<String> = [], ownZone: OwnZone, isFlagOn: Bool, isListRead: Bool = true, unread: Set<String> = []) {
        self.init(ledgers: ledgers, hosts: hosts, ownZone: ownZone, isFlagOn: isFlagOn, isListRead: isListRead, unread: unread, isPartnersZoneUnread: false)
    }
}

func knownGuests(ledgers: [GuestLedger?], hosts: Set<String>, ownZone: KnownGuests.OwnZone, isListRead: Bool, unread: Set<String>, isPartnersZoneUnread: Bool) -> KnownGuests {
    KnownGuests(ledgers: ledgers, hosts: hosts, ownZone: ownZone, isFlagOn: true, isListRead: isListRead, unread: unread, isPartnersZoneUnread: isPartnersZoneUnread)
}
