import Foundation
@testable import MomentsCore

/// Me on two devices, the partner in `moments-shared`, two guests in zones of
/// their own, and a host whose guest I am. Everybody's app runs the package's
/// real coordinators against stand-in zones.
///
/// What may be where is worked out from ``Fact``s, noted when somebody does
/// something, and never from the code under test.
final class SharedPeopleWorld {
    typealias F = SyncFixtures
    static let me = SyncFixtures.ownerAccount, partner = SyncFixtures.partnerAccount
    static let guests = ["acct-xena", "acct-yuri"], host = "acct-host"
    static let others = [partner] + guests + [host]
    /// On some days one guest has a chapter of their own that I am a guest in.
    static let both = guests[0], bothAsHost = "acct-xena as host"
    /// The chapter of each host, by the name of their zone.
    static let hostTrips = [host: "h", bothAsHost: "hx"]
    static let alias = SyncAccountMap.localAlias

    /// What is known of a record for good, also once it is deleted.
    struct Fact {
        var maker: String
        /// Whose copy of a photo it was made on.
        var copyOf: String?
        var about: [SyncRecordKey] = []
    }

    private(set) var facts: [SyncRecordKey: Fact] = [:]
    /// Who has, or had, a copy of a file.
    private(set) var copies: [String: Set<String>] = [:]
    /// The chapters somebody imported it to.
    private var tripsOf: [String: Set<String>] = [:]
    private(set) var deleted = Set<SyncRecordKey>()
    private(set) var deletedByMe = Set<SyncRecordKey>()
    /// People who got a chapter back that they had before.
    var sharedAgain = Set<String>()
    private var photoOf: [SyncRecordKey: SyncRecordKey] = [:]
    private var everEnded = Set<String>()
    /// Deleted before a device of this person began from nothing: the device
    /// that sent it may not know any more that it was there.
    private var forgotten = Set<SyncRecordKey>()
    private(set) var chosenCovers = Set<String>()
    /// The chapters given to each person now.
    var scope: [String: Set<String>] = [partner: ["t0", "t1"], guests[0]: ["t0"], guests[1]: ["t0", "t1"]]
    /// The same days without guests and hosts.
    private(set) var isAlone = false, isBoth = false
    /// What was not counted as a fault, by reason.
    private(set) var excuses: [String: Int] = [:]
    private func excused(_ why: String) { excuses[why, default: 0] += 1 }
    /// Until maple says so, a place somebody named is theirs alone.
    var placesAreSecret = false
    private(set) var leaks: [String] = [], losses: [String] = [], sent = 0
    var clock = 0.0, log: [String] = []

    // MARK: The zones

    final class Zone {
        let owner: String, other: String?, server = InMemorySyncServer()
        var checked = 0, isEnded = false
        init(owner: String, other: String?) { (self.owner, self.other) = (owner, other) }
        /// The one other person than me; nil for the own zone.
        var person: String? { owner == SharedPeopleWorld.me ? other : owner }
    }

    let own = Zone(owner: me, other: nil)
    /// By the other person.
    private(set) var zones: [String: Zone] = [:]
    private var endedZones: [Zone] = []

    /// One device's end of one zone.
    final class End {
        let zone: Zone, account: String, coordinator: SyncCoordinator, driver: InMemorySyncDriver
        let guestView: GuestZoneView?, partnerView: PartnerZoneView?
        init(_ zone: Zone, _ account: String, _ coordinator: SyncCoordinator, token: Int, guestView: GuestZoneView? = nil, partnerView: PartnerZoneView? = nil) {
            (self.zone, self.account, self.coordinator, self.guestView, self.partnerView) = (zone, account, coordinator, guestView, partnerView)
            driver = InMemorySyncDriver(coordinator: coordinator, server: zone.server, token: token)
        }
    }

    final class Device {
        let account: String, folder = SyncFixtures.temporaryFolder(), id = UUID().uuidString
        var library = InMemorySyncLocalStore()
        var ends: [ObjectIdentifier: End] = [:], tokens: [ObjectIdentifier: Int] = [:]
        var list: BroughtByOthers
        var ownWasRead = false, ownReadInPass = false, isOnline = true
        /// Zones read to their end once on this device.
        var readOnce = Set<ObjectIdentifier>()
        /// All it ever had, and photos that were gone at some time.
        var had = Set<SyncRecordKey>(), gone = Set<String>()
        /// Whose copy of which file, as "file/person".
        var hadCopies = Set<String>()
        /// This person's words it had from the zone of whose copy they are on.
        var knowsCopyOf = Set<SyncRecordKey>()
        var backup: [SyncRecord]?
        /// Begun from nothing: all it knows it was told since.
        var wasReset = false
        /// Restored, and not all its zones were read again.
        var isCatchingUp = false
        /// It had these, and the backup it was put back to had not.
        var restoredAway = Set<SyncRecordKey>(), wasRestored = false
        /// Sharing with guests and hosts is switched off on this device.
        var isOff = false
        /// What the list of makers was before it became unreadable.
        var readableList: Data?
        var hadUnreadableList = false

        init(_ account: String) {
            self.account = account
            library.deletesAlongAsTheAppDoes = true
            list = BroughtByOthers(file: folder.appendingPathComponent(BroughtByOthers.fileName))
            beginList()
        }
        /// The first launch with an empty library. Nobody else's own zone is played.
        func beginList() {
            list.begin([], me: account, everHadGuests: false)
            if account != SharedPeopleWorld.me { list.ownZoneWasRead() }
        }
        /// What the app does as this person saves something.
        func save(_ row: SyncRecord) {
            library.write(row)
            list.wrote(row, me: account, isOthersTrip: { [self] in isOthersTrip($0) }) { [self] in library.record(for: $0) }
        }
        func isOthersTrip(_ trip: String) -> Bool { trip.hasPrefix("h") == (account == SharedPeopleWorld.me) }
        deinit { try? FileManager.default.removeItem(at: folder) }

        var rows: [SyncRecord] { library.records.values.sorted { $0.key < $1.key } }
        func all(_ type: SyncRecordType) -> [SyncRecord] { rows.filter { $0.type == type } }
        func person(of account: String?) -> String { account == nil || account == SharedPeopleWorld.alias ? self.account : account! }
        func look() {
            had.formUnion(library.records.keys)
            for photo in all(.mediaItem) { hadCopies.insert(photo.id + "/" + person(of: photo.string("ownerAccountID"))) }
            for key in had where key.type == .mediaItem && library.records[key] == nil { gone.insert(key.id) }
        }
    }

    let mine: [Device], theirs: [String: Device]
    var devices: [Device] { mine + Self.others.map { theirs[$0]! } }

    init(isAlone: Bool = false, isBoth: Bool = false) {
        (self.isAlone, self.isBoth) = (isAlone, isBoth)
        mine = [Device(Self.me), Device(Self.me)]
        theirs = Dictionary(uniqueKeysWithValues: Self.others.map { ($0, Device($0)) })
        for person in Self.others { zones[person] = person == Self.host ? Zone(owner: person, other: Self.me) : Zone(owner: Self.me, other: person) }
        if isAlone { for person in Self.guests + [Self.host] { zones[person]!.isEnded = true } }
        if isBoth {
            zones[Self.bothAsHost] = Zone(owner: Self.both, other: Self.me)
            write(F.trip("hx", name: "chapter of \(Self.both)"), on: theirs[Self.both]!)
            addPhoto("hx0", trip: "hx", on: theirs[Self.both]!)
        }
        for trip in ["t0", "t1", "private"] { write(F.trip(trip, name: "chapter of \(Self.me)"), on: mine[0]) }
        write(F.trip("h", name: "chapter of \(Self.host)"), on: theirs[Self.host]!)
        addPhoto("h0", trip: "h", on: theirs[Self.host]!)
        for index in 0..<4 { addPhoto("p\(index)", trip: "t\(index / 2)", place: "home", on: mine[0]) }
        write(place("home", by: Self.me), on: mine[0])
    }

    func device(of person: String) -> Device { theirs[person]! }

    // MARK: One device

    private func start(_ zone: Zone, on device: Device) throws -> End {
        let id = ObjectIdentifier(zone), isOwner = zone.owner == device.account, isOwn = zone.other == nil
        // Each zone's folder in an account folder of its own, with its settings.
        let root = device.folder.appendingPathComponent("zone-\(UInt(bitPattern: id.hashValue))")
        let account = SyncStateStore.accountFolder(root: root, accountID: device.account)
        let other = isOwn ? nil : isOwner ? zone.other : zone.owner
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try saveSettings(zone, device, account)
        let state = try SyncStateStore(folder: isOwn ? SyncStateStore.engineFolder(accountFolder: account, space: .own) : SyncStateStore.engineFolder(accountFolder: account, role: isOwner ? .owner : .participant))
        let accounts = SyncAccountMap(currentAccountID: device.account, partnerAccountID: other)
        var guestView: GuestZoneView?, partnerView: PartnerZoneView?, local: SyncLocalStore = device.library
        if isOwn {
        } else if zone.other == Self.partner {
            if device.account == Self.me {
                let view = try PartnerZoneView(library: device.library, currentAccountID: device.account, partnerAccountID: other, guests: known(device), isOthersTrip: { $0.hasPrefix("h") }, brought: device.list, everything: { device.rows })
                (partnerView, local) = (view, view)
            }
        } else {
            let view = try GuestZoneView(library: device.library, side: isOwner ? .owner : .guest, currentAccountID: device.account, otherAccountID: other, guests: device.account == Self.me ? known(device) : .none,
                                     isOthersTrip: { isOwner && $0.hasPrefix("h") == (device.account == Self.me) }, brought: device.list, everything: { device.rows })
            (guestView, local) = (view, view)
        }
        let coordinator = SyncCoordinator(accounts: accounts, state: state, database: isOwner ? .privateDatabase : .sharedDatabase, space: isOwn ? .own : .shared, local: local)
        coordinator.coupleRitualsEnabled = { true }
        if isOwn {
            coordinator.marks = device.list
            coordinator.formats = SyncDeviceRegistry(file: state.deviceListFile, deviceID: device.id, platform: "macOS", appVersion: "new", reads: SyncFormat.newest(in: .own), wants: SyncFormat.current)
        }
        return End(zone, device.account, coordinator, token: device.tokens[id] ?? 0, guestView: guestView, partnerView: partnerView)
    }

    private func saveSettings(_ zone: Zone, _ device: Device, _ account: URL) throws {
        let isOwner = zone.owner == device.account
        try SyncStateStore(folder: account).saveSettings(.init(scope: .selectedTrips(zone.other.flatMap { scope[$0] } ?? []), partnerAccountID: isOwner ? zone.other : zone.owner,
                                                               role: isOwner ? .owner : .participant, zoneOwnerName: nil))
    }

    /// Who else I share with, as this device knows it.
    func known(_ device: Device) -> KnownGuests {
        if isAlone { return .none }
        func isUnread(_ person: String) -> Bool { zones.values.contains { $0.person == person && !$0.isEnded && !device.readOnce.contains(ObjectIdentifier($0)) } }
        return knownGuests(ledgers: Self.guests.map { .joined($0) }, hosts: [Self.host], ownZone: device.ownWasRead ? .readToItsEnd : .notRead, isListRead: device.list.isReadable,
                           unread: Set((Self.guests + [Self.host]).filter(isUnread)), isPartnersZoneUnread: isUnread(Self.partner))
    }

    private func wire(_ device: Device) {
        guard let own = device.ends[ObjectIdentifier(own)]?.coordinator else { return }
        let shared = device.ends[ObjectIdentifier(zones[Self.partner]!)]?.coordinator
        for end in device.ends.values where end.coordinator !== own {
            // As the engine does: a guest zone never keeps a record alive.
            end.coordinator.otherZonesHold = { [weak own, weak shared, weak me = end.coordinator] key in
                own?.isInZone(key) == true || (shared !== me && shared?.isInZone(key) == true)
            }
            end.coordinator.ownZoneVersion = { [weak own] in own?.state.base(for: $0) }
            end.coordinator.ownZoneDropped = { [weak own] in own?.hasDropped($0) == true }
            end.partnerView?.ownZoneDropped = { [weak own] in own?.hasDropped($0) == true }
            end.coordinator.ownZoneUnreadInPass = { [weak device] in device?.ownReadInPass != true }
            if end.coordinator === shared { SyncCoordinator.join(shared: end.coordinator, own: own) } else { SyncCoordinator.joinGuest(end.coordinator, own: own) }
        }
        own.ownCopyArrives = { [weak device] in device.map { $0.list.lookAtLaunch($0.rows, me: $0.account) } }
        own.otherZonesHold = { [weak shared] in shared?.isInZone($0) == true }
        own.isSharedWithGuest = { [weak self] trip in trip.hasPrefix("h") || Self.guests.contains { self?.scope[$0]?.contains(trip) == true } }
    }

    /// The app is closed: what is on disk stays.
    func quit(_ device: Device) throws {
        for (id, end) in device.ends {
            device.tokens[id] = end.driver.token
            try end.coordinator.flush(force: true)
        }
        device.ends = [:]
        (device.ownWasRead, device.ownReadInPass) = (false, false)
        device.list = BroughtByOthers(file: device.folder.appendingPathComponent(BroughtByOthers.fileName))
    }

    /// Keeps the library as it is now, or puts it back to that: the progress
    /// of every zone is forgotten, as the app does, and the list stays.
    func backUpOrRestore(_ device: Device) throws -> Bool {
        guard let backup = device.backup else { device.backup = device.rows; return false }
        // It was launched to do that.
        device.list.lookAtLaunch(device.rows, me: device.account)
        try quit(device)
        let kept = Set(backup.map(\.key))
        // What only this device had goes, and what was gone may be back.
        let elsewhere = mine.first { $0 !== device }!, servers = ([own] + zones.values.filter { !$0.isEnded }).map { serverRows($0) }
        for row in device.rows where elsewhere.library.record(for: row.key)?.fields["text"] != row.fields["text"] && !servers.contains(where: { $0[row.key]?.fields["text"] == row.fields["text"] }) {
            restoredAway.insert(row.key)
            if let text = row.string("text") { dropped.insert(text) }
        }
        device.wasRestored = true
        device.restoredAway.formUnion(Set(device.library.records.keys).subtracting(kept))
        broughtBack.formUnion(kept.filter { device.library.record(for: $0) == nil || deletedByMe.contains($0) })
        // Deleted here, and not sent before the library was replaced.
        broughtBack.formUnion(deletedByMe.filter { key in servers.contains { $0[key] != nil } })
        (device.isCatchingUp, wasRestored) = (true, true)
        for key in device.library.records.keys { device.library.remove(key) }
        for row in backup { device.library.write(row) }
        device.list.libraryWasReplaced(backup, me: device.account)
        for folder in (try? FileManager.default.contentsOfDirectory(atPath: device.folder.path)) ?? [] where folder.hasPrefix("zone-") {
            try SyncStateStore.forgetProgressAfterRestore(root: device.folder.appendingPathComponent(folder), restoredAt: F.at(clock))
        }
        (device.tokens, device.readOnce, device.backup) = ([:], [], nil)
        return true
    }

    /// The list of makers can't be read from the next launch on, or can be again.
    func breakOrMendList(_ device: Device) throws -> Bool {
        // It was launched once since it last ended.
        if device.readableList == nil { device.list.lookAtLaunch(device.rows, me: device.account) }
        try quit(device)
        let file = device.folder.appendingPathComponent(BroughtByOthers.fileName)
        if let good = device.readableList {
            try good.write(to: file)
            device.readableList = nil
            device.list.lookAtLaunch(device.rows, me: device.account)
        } else if let good = try? Data(contentsOf: file) {
            (device.readableList, device.hadUnreadableList) = (good, true)
            try (good + Data("not a line\n".utf8)).write(to: file)
        }
        return device.readableList != nil
    }

    /// One pass. With `limit`, it is closed in the middle of reading; with
    /// `closesBeforeLook`, after all was read and before anybody looks at it;
    /// with `closesAfterOwnZone`, when only the own zone was sent to.
    func pass(_ device: Device, limit: Int? = nil, closesBeforeLook: Bool = false, closesAfterOwnZone: Bool = false) throws {
        guard device.isOnline else { return }
        let isMine = device.account == Self.me
        // With an unreadable list there is no view, and so no zone but the own one.
        let isReadable = device.list.isReadable
        let open: [Zone] = !isReadable && !isAlone ? [] : (Self.others + [Self.bothAsHost]).compactMap { zones[$0] }.filter { !$0.isEnded && (isMine || $0.person == device.account) }
        func end(_ zone: Zone) throws -> End {
            let id = ObjectIdentifier(zone)
            if let end = device.ends[id] { return end }
            let end = try start(zone, on: device)
            device.ends[id] = end
            wire(device)
            return end
        }
        if isMine, !isAlone { device.list.guestsBegan() }
        // At launch, before anything can change.
        if isMine, device.ends.isEmpty { device.list.lookAtLaunch(device.rows, me: device.account) }
        // Zones that ended are not run any more; what they brought stays.
        let running = Set(open.map(ObjectIdentifier.init) + [ObjectIdentifier(own)])
        for (id, end) in device.ends where !running.contains(id) {
            device.tokens[id] = end.driver.token
            try end.coordinator.flush(force: true)
            device.ends[id] = nil
        }

        func fetch(_ end: End) {
            end.driver.fetch(limit: limit)
            device.look()
            if end.driver.token == end.zone.server.latestToken { device.readOnce.insert(ObjectIdentifier(end.zone)) }
            guard limit == nil, !closesBeforeLook else { return }
            end.coordinator.settleDroppedAfterFetch { _ in false }
        }
        if isMine {
            device.ownReadInPass = false
            fetch(try end(own))
            if limit == nil { (device.ownWasRead, device.ownReadInPass) = (true, true) }
        }
        // All open zones have a view, also the one that has to wait.
        // So has one that is switched off: its copies count, and it is not read.
        let all = try open.map(end).filter { !isMine || $0.zone.person != Self.partner && !device.isOff }
        for end in all where !isMine || device.ownWasRead { fetch(end) }
        if limit != nil { device.look(); return try quit(device) }

        var working = all
        if isMine, !zones[Self.partner]!.isEnded, !open.isEmpty {
            let known = known(device)
            if known.waitsFor == nil {
                let shared = try end(zones[Self.partner]!)
                shared.partnerView?.guests = known
                fetch(shared)
                working.append(shared)
            }
        }
        device.look()
        for end in device.ends.values { knows(end, device) }
        if closesBeforeLook { return try quit(device) }
        defer { if device.isCatchingUp, device.ends.count == open.count + 1, device.ends.values.allSatisfy({ !$0.coordinator.state.isCatchingUpAfterRestore }) { device.isCatchingUp = false } }
        for _ in 0..<2 {
            if isMine, let own = device.ends[ObjectIdentifier(own)] {
                func scoped() -> ([SyncRecord], Set<SyncRecordKey>) {
                    let rows = device.rows
                    return (rows, OwnZoneScope(accounts: own.coordinator.accounts, othersTrips: Set(rows.filter { $0.type == .trip && $0.id.hasPrefix("h") }.map(\.id)), wordsAboutHosts: device.list.wordsAboutHosts, coupleRitualsEnabled: true).includedKeys(records: rows))
                }
                var (rows, keys) = scoped()
                if own.coordinator.state.isCatchingUpAfterRestore, try own.coordinator.finishCatchingUpAfterRestore(localRecords: rows, sharedKeys: keys) { (rows, keys) = scoped() }
                own.coordinator.releaseHolds(outside: keys)
                own.coordinator.updateSharedKeys(keys)
                own.coordinator.reconcile(localRecords: rows.filter { keys.contains($0.key) })
                own.driver.send(now: F.at(clock))
                checkOwnZone(from: device)
                if closesAfterOwnZone { device.look(); return try quit(device) }
            }
            for end in working {
                if isMine { end.guestView?.guests = known(device) }
                func scoped() -> ([SyncRecord], Set<SyncRecordKey>) {
                    let rows = device.rows
                    let given = self.given(end.zone, device, rows)
                    let seen = self.seen(rows, by: end, on: device, given: given)
                    let trips = given
                    return (seen, SharingScopeResolver.includedKeys(scope: .selectedTrips(trips), records: seen, coupleRitualsEnabled: end.partnerView != nil || end.zone.other == Self.partner))
                }
                var (seen, keys) = scoped()
                if end.coordinator.state.isCatchingUpAfterRestore, try end.coordinator.finishCatchingUpAfterRestore(localRecords: seen, sharedKeys: keys) { (seen, keys) = scoped() }
                end.coordinator.releaseHolds(outside: keys)
                end.coordinator.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
                end.driver.send(now: F.at(clock))
                check(end.zone, from: device)
                follow()
            }
            device.look()
        }
    }

    /// The chapters of a zone: the owner's by the scope, else those of its owner here.
    private func given(_ zone: Zone, _ device: Device, _ rows: [SyncRecord]) -> Set<String> {
        if zone.owner != Self.me { return [zone === zones[Self.bothAsHost] ? "hx" : "h"] }
        return device.account == Self.me ? scope[zone.other!] ?? [] : Set(rows.filter { $0.type == .trip && !$0.id.hasPrefix("h") }.map(\.id))
    }

    /// Which words of mine came with, or went into, the zone of whose copy of
    /// the photo they are on.
    private func knows(_ end: End, _ device: Device) {
        guard device.account == Self.me, let person = end.zone.person else { return }
        for (key, fact) in facts where fact.copyOf == person && fact.maker == Self.me && end.coordinator.isInZone(key) { device.knowsCopyOf.insert(key) }
    }

    /// Follows one record ("Memory=s12") through a run, for the log.
    var followed: SyncRecordKey?
    private var seenAt: [String: String] = [:]

    private func follow() {
        guard let key = followed else { return }
        func note(_ place: String, _ row: SyncRecord?) {
            let now = row.map { "of \($0.maker ?? "nobody") in \($0.string("tripID") ?? "-"), \($0.string("text") ?? "")" } ?? "gone"
            if seenAt[place, default: "gone"] != now { seenAt[place] = now; log.append("      \(place): \(now)") }
        }
        for device in devices { note(name(device), device.library.record(for: key)) }
        for (who, zone) in zones.sorted(by: { $0.key < $1.key }) + [("me", own)] {
            note("zone of \(who)", zone.server.records(of: key.type).first { ($0.string(SyncSchema.idField) ?? $0.id) == key.id })
            for device in mine { if let end = device.ends[ObjectIdentifier(zone)] { note("\(name(device)) knows of the zone of \(who)", end.coordinator.state.base(for: key)) } }
        }
    }

    private func name(_ device: Device) -> String { device === mine[0] ? "me1" : device === mine[1] ? "me2" : device.account }

    private func seen(_ rows: [SyncRecord], by end: End, on device: Device, given: Set<String>) -> [SyncRecord] {
        if let view = end.guestView { return view.visible(rows, sharedTrips: end.zone.owner == device.account ? given : nil) }
        return end.partnerView?.visible(rows, sharedTrips: given) ?? rows
    }

    // MARK: Who may have what

    /// Everybody a record rests on, by the facts.
    /// A version kept by a merge has no fact: it rests on what its words rest on.
    func people(of row: SyncRecord) -> Set<String> {
        guard row.type == .memoryRevision, facts[row.key] == nil else { return people(row.key, text: row.string("text")) }
        return (row.string("text").flatMap { versions[$0] } ?? revised(row)).reduce(into: []) { $0.formUnion(people($1)) }
    }
    private func revised(_ version: SyncRecord) -> [SyncRecordKey] {
        [.memory, .photoNote, .placeNote, .collectionMemory, .comment].compactMap { type in version.string("memoryID").map { SyncRecordKey(type, $0) } }.filter { facts[$0] != nil }
    }

    func people(_ key: SyncRecordKey, text: String? = nil) -> Set<String> {
        var found = Set<String>(), next = [key], seen = Set<SyncRecordKey>()
        let first = key
        while let key = next.popLast() {
            guard seen.insert(key).inserted, let fact = facts[key] else { continue }
            found.insert(fact.maker)
            if let copy = fact.copyOf { found.insert(copy) }
            next += about(key, key == first ? text : nil)
        }
        return found
    }

    private func isTextThatGrows(_ row: SyncRecord) -> Bool { Self.grows(row.type) || row.type == .memoryRevision && revised(row).contains { Self.grows($0.type) } }
    static func grows(_ type: SyncRecordType) -> Bool { type == .placeNote || type == .collectionMemory }
    /// The new text of a place or chapter rests on all that the one before it did.
    private func grew(_ key: SyncRecordKey, to text: String, from old: String?) {
        let about = Set((old.flatMap { versions[$0] } ?? []) + (facts[key]?.about ?? [])).sorted()
        versions[text] = about
        facts[key]?.about = about
    }

    /// Descriptions of places and chapters grow note by note: what each version rests on.
    private var versions: [String: [SyncRecordKey]] = [:]
    private func about(_ key: SyncRecordKey, _ text: String?) -> [SyncRecordKey] { text.flatMap { versions[$0] } ?? facts[key]?.about ?? [] }

    private var taggers: [SyncRecordKey: Set<String>] = [:]

    /// Why this device may have sent something a third person is behind. Only
    /// one that was set up anew and never saw them, or whose copy it was,
    /// anywhere along what the record rests on.
    private func excuse(_ key: SyncRecordKey, _ device: Device, not allowed: Set<String>) -> String? {
        if !allowed.subtracting([Self.me]).isDisjoint(with: taggers[key] ?? []) { return "the other person put the same tag on it" }
        // Texts that grow have none.
        guard device.wasReset, !Self.grows(key.type) else { return nil }
        var next = [key], seen = Set<SyncRecordKey>()
        while let key = next.popLast() {
            guard seen.insert(key).inserted, let fact = facts[key] else { continue }
            if !allowed.contains(fact.maker), device.had.contains(key) { return nil }
            if let copy = fact.copyOf, !allowed.contains(copy), let photo = photoOf[key], device.knowsCopyOf.contains(key) || device.hadCopies.contains(photo.id + "/" + copy) { return nil }
            next += about(key, nil)
        }
        return "sent by a device set up anew, \(key.type)"
    }

    /// Another device of mine, with version 1.2.x, is in use: it reads format 1
    /// alone, and hands today's partner whatever the own zone gives it.
    func oldDevice(isUpdated: Bool) {
        let reads = isUpdated ? SyncFormat.guests : SyncFormat.current
        let entry = SyncDeviceRegistration(deviceID: Self.oldID, platform: "iOS", appVersion: isUpdated ? "new" : "1.2.1", reads: reads, writes: 1, lastSeen: F.at(clock))
        _ = own.server.saveDevice(entry, systemFields: own.server.deviceEntries(since: 0)?.first { $0.recordName == entry.recordName }?.systemFields, now: F.at(clock))
        isOldAround = !isUpdated
    }
    private static let oldID = UUID().uuidString
    private(set) var isOldAround = false
    private var hasMovedOn: Bool { SyncRecordType.allCases.contains { own.server.records(of: $0).contains { SyncFormat.format(of: $0) > SyncFormat.current } } }

    private func checkOwnZone(from device: Device) {
        guard let (changes, token) = own.server.changes(since: own.checked) else { return }
        own.checked = token
        for case .saved(let wire, _, _) in changes {
            var row = wire
            if let id = wire.string(SyncSchema.idField) { row.id = id }
            row = SyncAccountMap(currentAccountID: Self.me).fromWire(row)
            let strangers = (row.type == .mediaItem ? [] : people(of: row)).subtracting([Self.me, Self.partner]), isNewer = SyncFormat.format(of: wire) > SyncFormat.current
            // What a version that knows no guests can read, it hands to the partner.
            if row.type != .place, row.type != .placeOverride, !isNewer, !strangers.isEmpty { leaks.append("version 1.2.x can read \(row.key), which rests on \(strangers.sorted()), by \(name(device))") }
            if row.type == .trip, !isNewer, let cover = row.string("splitOverrideDayKeys") {
                for (photo, people) in copies where cover.contains("\"\(photo)\"") && people.isDisjoint(with: [Self.me, Self.partner]) { leaks.append("version 1.2.x can read a cover that names \(photo)") }
            }
            if isNewer, isAlone || isOldAround { leaks.append("the own zone moved on though \(isAlone ? "there is no guest" : "an old device is in use")") }
        }
    }

    private func check(_ zone: Zone, from device: Device) {
        guard let (changes, token) = zone.server.changes(since: zone.checked) else { return }
        zone.checked = token
        guard let person = zone.person else { return }
        let allowed: Set<String> = [Self.me, person]
        var newPlaces = Set<String>()
        for case .saved(let wire, _, _) in changes {
            sent += 1
            var row = wire
            if let id = wire.string(SyncSchema.idField) { row.id = id }
            row = SyncAccountMap(currentAccountID: Self.me).fromWire(row)
            // Sent by the one device after the other deleted it.
            if deletedWords.contains(row.key) { broughtBack.insert(row.key) }
            func leak(_ why: String) {
                leaks.append("\(person == Self.partner ? "partner" : person) got \(row.key): \(why)")
                log.append("   LEAK \(leaks.last!), by \(name(device))")
            }
            if wire.fields[SyncSchema.restsOnField] != nil { leak("whom it rests on") }
            for (field, value) in wire.fields.sorted(by: { $0.key < $1.key }) {
                let isPlaceName = row.type == .place && field == "name" || row.type == .placeOverride && field == "nameOverride" || row.type == .placeNote && ["placeKey", "placeName"].contains(field)
                if field != SyncSchema.idField, row.type == .trip && ["name", "overrideName"].contains(field) || isPlaceName && !placesAreSecret { continue }
                for stranger in Self.others where !allowed.contains(stranger) && value.canonicalText.contains(stranger) { leak("\(field) names \(stranger)") }
            }
            guard device.account == Self.me else { continue }
            let strangers = people(of: row).subtracting(allowed)
            if person != Self.partner, isTextThatGrows(row) { leak("a text that grows") }
            switch row.type {
            case .place:
                newPlaces.insert(row.id)
                if placesAreSecret { if !strangers.isEmpty { leak("a place of \(strangers.sorted())") } }
            case .placeOverride, .trip: break
            case .mediaItem:
                let owner = row.string("ownerAccountID").map { $0 == Self.alias ? Self.me : $0 } ?? Self.me
                if !allowed.contains(owner) || copies[row.id]?.contains(owner) != true { leak("a copy of \(owner)") }
            default:
                if strangers.isEmpty { break }
                if let why = excuse(row.key, device, not: allowed) { excused(why) } else { leak("rests on \(strangers.sorted())") }
            }
            if row.type == .trip, let cover = row.string("splitOverrideDayKeys") {
                for (photo, people) in copies where cover.contains("\"\(photo)\"") && people.isDisjoint(with: allowed) { leak("the cover names \(photo)") }
            }
            // My own copy, and words on it, only with its chapter.
            let photo = row.type == .mediaItem ? row.id : facts[row.key]?.copyOf == Self.me ? row.string("mediaID") : nil
            if zone.owner == Self.me, let photo, row.type != .mediaItem || row.string("ownerAccountID") ?? Self.alias == Self.alias,
               let here = device.library.record(for: SyncRecordKey(.mediaItem, photo)), here.string("ownerAccountID") ?? Self.alias == Self.alias,
               !(scope[person] ?? []).contains(here.string("tripID") ?? "") { leak("my copy is in \(here.string("tripID") ?? "no chapter")") }
        }
        // A place is sent only while a photo there is at it. (One may stay
        // for a while after another device took the photo out, as it always did.)
        guard !placesAreSecret, device.account == Self.me, zone.owner == Self.me else { return }
        var used = Set(zone.server.records(of: .mediaItem).compactMap { $0.string("placeID") })
        // Or while one of the two people's photos in a chapter this person
        // has is at it on the device, which the zone may get later.
        let given = scope[person] ?? [], inZone = Set(zone.server.records(of: .mediaItem).map { $0.string(SyncSchema.idField) ?? $0.id })
        for photo in device.rows where photo.type == .mediaItem {
            let owner = photo.string("ownerAccountID").map { $0 == Self.alias ? Self.me : $0 } ?? Self.me
            guard allowed.contains(owner), given.contains(photo.string("tripID") ?? "") || inZone.contains(photo.id) else { continue }
            if let place = photo.string("placeID") { used.insert(place) }
        }
        for place in zone.server.records(of: .place) { if let parent = place.string("parentID") { used.insert(parent) } }
        for place in zone.server.records(of: .place) where newPlaces.contains(place.string(SyncSchema.idField) ?? place.id) && !used.contains(place.id) {
            if !people(place.key).isSubset(of: allowed) { leaks.append("\(person) has \(place.key), where no photo of theirs is") }
        }
    }

    // MARK: What people do

    /// The app ends right after it saved the last thing I write now, before it is noted whose copy that is on.
    var crashes = false
    private var notNoted: SyncRecord?
    private func save(_ row: SyncRecord, on device: Device) {
        noteLast(on: device)
        if device.account == Self.me, device.readableList != nil { writtenUnread.insert(row.key) }
        guard crashes, device.account == Self.me else { return device.save(row) }
        device.library.write(row)
        notNoted = row
    }
    /// The app goes on after a save only once that is noted.
    private func noteLast(on device: Device) {
        guard let row = notNoted else { return }
        notNoted = nil
        device.save(row)
    }
    /// After ``crashes``.
    func crashed(_ device: Device) throws {
        guard crashes else { return }
        (crashes, notNoted) = (false, nil)
        if device.account == Self.me { try quit(device) }
    }
    /// Written while the list could not be read, or by a version that knows no marks: it is in doubt from then on, and so is what rests on it.
    private var writtenUnread = Set<SyncRecordKey>()
    private func isInDoubt(_ key: SyncRecordKey) -> Bool {
        var next = [key], seen = Set<SyncRecordKey>()
        while let key = next.popLast() {
            guard seen.insert(key).inserted else { continue }
            if writtenUnread.contains(key) { return true }
            next += about(key, nil)
        }
        return false
    }

    func write(_ row: SyncRecord, on device: Device) {
        let old = device.library.record(for: row.key)?.string("text")
        save(row, on: device)
        var fact = Fact(maker: device.account)
        if let media = row.string("mediaID"), row.type != .placeOverride || row.string("mediaID") != nil {
            let photo = SyncRecordKey(.mediaItem, media)
            fact.copyOf = device.person(of: device.library.record(for: photo)?.string("ownerAccountID"))
        }
        for (field, type) in [("memoryID", SyncRecordType.memory), ("parentCommentID", .comment), ("tagID", .tag), ("sourceNoteID", .photoNote), ("placeID", .place), ("groupID", .userGroup)] where row.type != .mediaItem && !(row.type == .timeCapsule && field == "groupID") && !(row.type == .memoryRevision && field == "memoryID") {
            if let id = row.string(field) { fact.about.append(SyncRecordKey(type, id)) }
        }
        if row.type == .collectionMemory, row.string("scopeRaw") == "trip", let trip = row.string("scopeKey") { fact.about.append(SyncRecordKey(.trip, trip)) }
        // A favourite's name ends with its person, spelled here as on my devices.
        var key = row.key
        if key.id.hasSuffix(":" + Self.alias), device.account != Self.me { key.id = key.id.replacingOccurrences(of: Self.alias, with: device.account) }
        // Two people put the same tag on one photo: each did.
        if row.type == .mediaTag { taggers[key, default: []].insert(device.account) }
        if device.account == Self.me, row.type == .mediaTag, facts[key]?.maker != Self.me { facts[key] = nil }
        // One heart, and one tag of a name, a person and file, put on both copies.
        if [.favorite, .mediaTag].contains(row.type), let first = facts[key], first.copyOf != fact.copyOf { facts[key]?.copyOf = nil }
        if row.type == .memoryRevision { fact.about = row.string("text").flatMap { versions[$0] } ?? revised(row) }
        if Self.grows(row.type), let text = row.string("text") {
            fact.about += facts[key]?.about ?? []
            facts[key] = fact
            grew(key, to: text, from: old)
        }
        if [.favorite, .mediaTag].contains(row.type), device.account == Self.me { putOn[key] = fact.copyOf }
        facts[key] = facts[key] ?? fact
        if let media = row.string("mediaID") { photoOf[key] = SyncRecordKey(.mediaItem, media) }
    }

    /// Whose copy a heart or a tag of mine was put on last.
    private var putOn: [SyncRecordKey: String] = [:]

    /// This person names a place anew, and their description of it follows, as
    /// `PlaceCorrections.movePlaceNotes` does it: other name, key and date, the same text.
    func rename(_ place: SyncRecord, to name: String, on device: Device) -> SyncRecordKey? {
        let old = SharingScopeResolver.placeNoteKey(place.string("name") ?? ""), new = SharingScopeResolver.placeNoteKey(name)
        device.library.write(self.place(place.id, by: device.account, name: name))
        let notes = device.all(.placeNote).filter { $0.string("authorAccountID") == Self.alias }
        guard var row = notes.first(where: { $0.string("placeKey") == old }), !notes.contains(where: { $0.string("placeKey") == new }) else { return nil }
        row["placeName"] = .string(name); row["placeKey"] = .string(new); row["updatedAt"] = .date(F.at(clock))
        save(row, on: device)
        return row.key
    }

    /// This person brings back an earlier version. What was there is kept as one too.
    func restore(_ version: SyncRecord, id: String, on device: Device) -> SyncRecordKey? {
        let words = [SyncRecordType.memory, .comment, .placeNote, .collectionMemory].lazy.compactMap { type in device.library.record(for: SyncRecordKey(type, version.string("memoryID")!)) }.first
        guard var words, let text = version.string("text"), words.string("text") != text else { return nil }
        write(SyncRecord(type: .memoryRevision, id: id, fields: ["memoryID": .reference(words.id), "text": words["text"]!, "editedBy": .string(Self.alias), "editedAt": words["updatedAt"]!,
                                                                 "baseRevision": .int(1), "reason": .string("restore:" + words.type.rawValue)]), on: device)
        words["text"] = .string(text); words["updatedAt"] = .date(F.at(clock))
        let about = versions[text]
        type(words, on: device)
        // The very words of before rest on what they did then.
        if let about { versions[text] = about }
        return words.key
    }

    func place(_ id: String, by person: String, name: String? = nil) -> SyncRecord {
        var place = F.place(id, name: name ?? "place of \(person) \(id)")
        place.set("updatedBy", Self.alias)
        place.set("updatedAt", F.at(clock))
        return place
    }

    func addPhoto(_ id: String, trip: String, place: String? = nil, on device: Device) {
        var photo = F.media(id, trip: trip, place: place)
        photo.set("updatedAt", F.at(clock))
        device.library.write(photo)
        copies[id, default: []].insert(device.account)
        tripsOf[id, default: []].insert(trip)
        facts[photo.key] = facts[photo.key] ?? Fact(maker: device.account)
    }

    func text(_ words: String, by device: Device) -> String { "\(words) of \(device.account) at \(Int(clock))" }

    func delete(_ key: SyncRecordKey, on device: Device, clearsPointers: Bool = false) {
        noteLast(on: device)
        // Words whose photo went stay where they are, as they always did.
        if let photo = facts[key]?.copyOf != nil ? photoOf[key] : nil, device.library.record(for: photo) == nil { broughtBack.insert(key) }
        // Deleted before this device read the words from every zone that has them: they come as new ones.
        if device.account == Self.me, ([own] + zones.values.filter { !$0.isEnded }).contains(where: { zone in device.ends[ObjectIdentifier(zone)]?.coordinator.isInZone(key) != true && serverRows(zone)[key] != nil }) { broughtBack.insert(key) }
        // Undoing what was made of a note takes the pointer off what was changed since.
        if key.type == .photoNote, clearsPointers { for var row in device.rows where row.string("sourceNoteID") == key.id { row.fields["sourceNoteID"] = nil; device.library.write(row) } }
        let left = device.library.applyDeletion(key)
        deleted.formUnion(left.union([key]))
        guard device.account == Self.me else { return }
        deletedByMe.formUnion(left.union([key]))
        if key.type != .mediaItem { deletedWords.insert(key) }
        // The restored library has it, and the zones don't say why they have not.
        if mine.contains(where: { $0.isCatchingUp }) { broughtBack.formUnion(left.union([key])) }
    }

    // What I typed on a photo, and what of it I saw when I replaced or deleted it.
    private var typed: [(text: String, words: SyncRecordKey)] = [], dropped = Set<String>()
    /// Typed on a device put back to a backup, before it had read its zones again.
    private var typedAfterRestore = Set<String>()
    private var deletedWords = Set<SyncRecordKey>()
    /// Gone with a restore: no other device and no zone had it.
    private var restoredAway = Set<SyncRecordKey>()
    private var wasRestored = false
    /// Photos I put in another chapter, and chapters taken out of a share or put in.
    var moved = Set<String>()
    /// Here again with a restore.
    private var broughtBack = Set<SyncRecordKey>()

    /// I write words, or write them anew.
    func type(_ row: SyncRecord, on device: Device) {
        if let old = device.library.record(for: row.key)?.string("text") { dropped.insert(old) }
        if let text = row.string("text") {
            typed.append((text, row.key))
            if device.isCatchingUp { typedAfterRestore.insert(text) }
            if Self.grows(row.type) { grew(row.key, to: text, from: device.library.record(for: row.key)?.string("text")) }
        }
        save(row, on: device)
    }
    func deleteWords(_ key: SyncRecordKey, on device: Device) {
        if device.account == Self.me, let old = device.library.record(for: key)?.string("text") {
            dropped.insert(old)
            // The earlier versions go with them.
            if let last = typed.lastIndex(where: { $0.text == old }) { for (text, words) in typed[..<last] where words == key { dropped.insert(text) } }
        }
        delete(key, on: device)
    }

    func note(id: String, on photo: String, by device: Device) -> SyncRecord {
        SyncRecord(type: .photoNote, id: id, fields: ["mediaID": .reference(photo), "text": .string(text("note", by: device)), "authorAccountID": .string(Self.alias),
                                                      "createdAt": .date(F.at(clock)), "updatedAt": .date(F.at(clock))])
    }

    func chapterText(id: String, scope: String, key: String, source: String?, by device: Device) -> SyncRecord {
        var row = SyncRecord(type: .collectionMemory, id: id, fields: ["scopeRaw": .string(scope), "scopeKey": .string(key), "text": .string(text("about the \(scope)", by: device)),
                                                                       "authorAccountID": .string(Self.alias), "createdAt": .date(F.at(clock)), "updatedAt": .date(F.at(clock))])
        if let source { row["sourceNoteID"] = .reference(source) }
        return row
    }

    /// The description of the place a photo is at, begun or added to from a note, as the app does.
    func placeNote(id: String, source: String, on photo: SyncRecord, by device: Device) -> SyncRecord? {
        guard let name = photo.string("placeID").flatMap({ device.library.record(for: SyncRecordKey(.place, $0)) })?.string("name") else { return nil }
        let key = SharingScopeResolver.placeNoteKey(name)
        var row = device.all(.placeNote).first { $0.string("placeKey") == key && $0.string("authorAccountID") == Self.alias }
            ?? SyncRecord(type: .placeNote, id: id, fields: ["placeKey": .string(key), "placeName": .string(name), "authorAccountID": .string(Self.alias)])
        row["text"] = .string((row.string("text").map { $0 + "; " } ?? "") + text("place words", by: device))
        row["sourceNoteID"] = .reference(source); row["updatedAt"] = .date(F.at(clock))
        return row
    }

    func oldestText() -> SyncRecordKey? {
        own.server.records(of: .collectionMemory).min { $0.id < $1.id }.map { SyncRecordKey(.collectionMemory, $0.string(SyncSchema.idField) ?? $0.id) }
    }

    /// Another device of mine, with version 1.2.x: it adds to a description of
    /// a place, or to a chapter's text, from a note on a photo of the partner's, and knows no marks.
    func oldVersionEdits(_ type: SyncRecordType = .placeNote) -> SyncRecordKey? {
        guard let row = own.server.records(of: type).min(by: { $0.id < $1.id }), let photo = zones[Self.partner]!.server.records(of: .mediaItem).filter({ $0.string("ownerAccountID") == Self.partner }).min(by: { $0.id < $1.id }) else { return nil }
        // It stops syncing once it met a newer format.
        guard !hasMovedOn else { return nil }
        let key = SyncRecordKey(type, row.string(SyncSchema.idField) ?? row.id), note = SyncRecordKey(.photoNote, "old-\(Int(clock))")
        facts[note] = Fact(maker: Self.me, copyOf: Self.partner)
        photoOf[note] = SyncRecordKey(.mediaItem, photo.string(SyncSchema.idField) ?? photo.id)
        var edited = row
        let text = (row.string("text") ?? "") + "; old version at \(Int(clock))"
        edited["text"] = .string(text)
        edited["sourceNoteID"] = .reference(note.id); edited["updatedAt"] = .date(F.at(clock))
        if !own.server.keepsUnnamedMarks { edited.fields[SyncSchema.restsOnField] = nil }
        facts[key]?.about.append(note)
        grew(key, to: text, from: row.string("text"))
        let name = SyncRecordName.make(type: type, id: row.id)
        _ = own.server.save(edited, recordName: name, systemFields: own.server.read(name)?.fields)
        return key
    }

    func album(id: String, photos: [String], by device: Device) -> [SyncRecord] {
        [SyncRecord(type: .userGroup, id: id, fields: ["name": .string("album"), "kindRaw": .string("album"), "ownerAccountID": .string(Self.alias), "createdAt": .date(F.at(clock)), "updatedAt": .date(F.at(clock))])]
            + photos.map { SyncRecord(type: .userGroupItem, id: id + ":" + $0, fields: ["groupID": .reference(id), "mediaID": .reference($0), "addedBy": .string(Self.alias), "excluded": .bool(false), "addedAt": .date(F.at(clock))]) }
    }

    func letter(id: String, on photo: String?, trip: String?, by device: Device) -> SyncRecord {
        var row = SyncRecord(type: .timeCapsule, id: id, fields: ["authorAccountID": .string(Self.alias), "title": .string("letter"), "text": .string(text("letter", by: device)), "unlockDayKey": .string("2030-01-01"),
                                                                  "createdAt": .date(F.at(clock)), "updatedAt": .date(F.at(clock))])
        if let photo { row["mediaID"] = .reference(photo) }
        if let trip { row["tripID"] = .reference(trip) }
        return row
    }

    func chooseCover(_ photo: String, trip: String, on device: Device) {
        guard var row = device.library.record(for: SyncRecordKey(.trip, trip)) else { return }
        let choice = "#moments.cover={\"coverID\":\"\(photo)\"}"
        guard row.string("splitOverrideDayKeys") != choice else { return }
        row.set("splitOverrideDayKeys", choice)
        row.set("updatedAt", F.at(clock)); row.set("updatedBy", Self.alias)
        device.library.write(row)
        if trip == "t0" { chosenCovers.insert(choice) }
    }

    /// Stops sharing with one guest; they get a new zone when it starts again.
    func end(_ person: String) { zones[person]!.isEnded = true; everEnded.insert(person) }
    func startAgain(_ person: String) {
        // Kept: a new zone must not get the address, and so the tokens, of an old one.
        endedZones.append(zones[person]!)
        zones[person] = person == Self.host ? Zone(owner: person, other: Self.me) : Zone(owner: Self.me, other: person)
        // They put what came with the old zone away.
        guard person != Self.host else { return }
        let device = theirs[person]!
        for row in device.rows where !(row.type == .mediaItem && row.string("ownerAccountID") == nil) && !(row.type == .memory && row.string("authorAccountID") == Self.alias) { device.library.remove(row.key) }
    }

    /// A device begins from nothing.
    func reset(_ index: Int) throws {
        let device = mine[index]
        forgotten.formUnion(deletedByMe)
        (device.isOnline, device.isOff, device.wasReset) = (true, false, true)
        if device.readableList != nil { _ = try breakOrMendList(device) }
        for _ in 0..<2 { try pass(device) }
        // An earlier version of words that are gone is on one device alone, and so is what I
        // wrote on a photo once its share ended.
        let servers = ([own] + zones.values.filter { !$0.isEnded }).map { serverRows($0) }
        for row in device.rows where mine.first(where: { $0 !== device })!.library.record(for: row.key)?.fields["text"] != row.fields["text"] && !servers.contains(where: { $0[row.key]?.fields["text"] == row.fields["text"] }) { row.string("text").map { _ = dropped.insert($0) } }
        try quit(device)
        try? FileManager.default.removeItem(at: device.folder)
        (device.tokens, device.readOnce, device.had, device.gone, device.hadCopies) = ([:], [], [], [], [])
        (device.knowsCopyOf, device.readableList) = ([], nil)
        for key in device.library.records.keys { device.library.remove(key) }
        device.list = BroughtByOthers(file: device.folder.appendingPathComponent(BroughtByOthers.fileName))
        device.beginList()
    }

    // MARK: The end

    func settle() throws {
        for device in devices { (device.isOnline, device.isOff) = (true, false) }
        for device in mine where device.readableList != nil { _ = try breakOrMendList(device) }
        for zone in zones.values { zone.server.isReachable = true }
        if isOldAround { oldDevice(isUpdated: true) }
        // Twice nothing new: what a pass learned at its end goes in the next.
        var last = -1, quiet = 0
        for round in 0..<16 {
            clock += 50
            let before = ([own] + zones.values).map { ($0, $0.server.latestToken) }
            for device in devices { try pass(device) }
            if round > 13 { for (zone, token) in before { for change in zone.server.changes(since: token)?.changes ?? [] { log.append("STILL \(zone.person ?? "own"): \("\(change)".prefix(400))") } } }
            let tokens = zones.values.reduce(own.server.latestToken) { $0 + $1.server.latestToken }
            quiet = tokens == last ? quiet + 1 : 0
            if quiet == 2 { break }
            last = tokens
            // A deleted photo that nobody can take out any more (``forgotten``)
            // may keep the place it is at coming and going.
            if round == 15 { excused("still sending at the end") }
            if round == 15, !zones.values.contains(where: { $0.server.records(of: .mediaItem).contains { forgotten.contains(SyncRecordKey(.mediaItem, $0.string(SyncSchema.idField) ?? $0.id)) } }) { losses.append("the devices keep sending") }
        }
        findLosses()
    }

    private static func isMine(_ photo: SyncRecord) -> Bool { [nil, me, alias].contains(photo.string("ownerAccountID")) }

    private func serverRows(_ zone: Zone) -> [SyncRecordKey: SyncRecord] {
        let mineMap = SyncAccountMap(currentAccountID: Self.me)
        var found: [SyncRecordKey: SyncRecord] = [:]
        for type in SyncRecordType.allCases { for var row in zone.server.records(of: type) {
            if let id = row.string(SyncSchema.idField) { row.id = id }
            row = mineMap.fromWire(row)
            found[row.key] = row
        } }
        return found
    }

    private func findLosses() {
        /// Two faults 1.2.1 has with two people as well: a chapter taken out
        /// and shared once more, and a file both of them have.
        func rootPhoto(_ key: SyncRecordKey) -> SyncRecordKey {
            var photo = key, seen = Set<SyncRecordKey>()
            while photo.type != .mediaItem, seen.insert(photo).inserted, let next = facts[photo]?.about.first ?? facts[photo]?.copyOf.map({ _ in photoOf[photo]! }) { photo = next }
            return photo
        }
        func old(_ key: SyncRecordKey, _ person: String) -> String {
            let photo = rootPhoto(key)
            return (copies[photo.id]?.contains(Self.me) == true && (copies[photo.id]?.count ?? 0) > 1 ? " [two copies]" : "") + (sharedAgain.contains(person) ? " [shared again]" : "")
        }
        func lost(_ what: String) { losses.append(what) }
        func name(_ index: Int) -> String { "device \(index + 1)" }
        func text(_ row: SyncRecord?) -> String { row.map { $0.string("text") ?? $0.string("reason") ?? "no text" } ?? "nothing" }
        let authored: Set<SyncRecordType> = [.memory, .comment, .photoNote, .collectionMemory, .placeNote, .wishlistPlace]
        /// Gone, or resting on something gone.
        func hangsLoose(_ row: SyncRecord, in rows: [SyncRecordKey: SyncRecord]) -> Bool {
            GuestZoneView.restsOn(row).contains { key in key.type != .photoNote && (deleted.contains(key) || rows[key].map { hangsLoose($0, in: rows) } ?? true) }
        }
        for zone in zones.values where !zone.isEnded {
            let person = zone.person!, there = serverRows(zone)
            // In a host's zone: a photo that is here and in no chapter of theirs has left it, and my words with it.
            if zone.owner != Self.me {
                for (key, row) in there where key.type == .mediaItem && Self.isMine(row) {
                    let here = mine.compactMap { $0.library.record(for: key) }
                    guard here.count == mine.count, here.allSatisfy({ Self.isMine($0) && $0.string("tripID")?.hasPrefix("h") != true }) else { continue }
                    leaks.append("\(person)'s zone still has my \(key), which is \(here[0].string("tripID") ?? "in no chapter")")
                }
            }
            // A host who is my guest as well may share a photo in either zone.
            let shared = zones.values.filter { $0.person == person && !$0.isEnded }.map { serverRows($0) }
            // A photo that is here as theirs is one they still share. (What an
            // ended share brought, the app clears in a step of its own.)
            if !everEnded.contains(person) { for (index, device) in mine.enumerated() {
                for photo in device.all(.mediaItem) where photo.string("ownerAccountID") == person && !shared.contains(where: { $0[photo.key]?.string("ownerAccountID") == person }) {
                    // After a restore the app lets go only of what is in a chapter that is shared.
                    if broughtBack.contains(photo.key) || device.wasRestored, device.wasReset || sharedAgain.contains(person) || scope[person]?.contains(photo.string("tripID") ?? "") != true { excused("their photo stays after a restore"); continue }
                    lost("\(name(index)) has \(photo.key) as the one of \(person), who took it back")
                }
            } }
            for (key, row) in there where authored.contains(key.type) && !hangsLoose(row, in: there) && !forgotten.contains(key)
                // Sent by a device that could not know: nothing more of it goes.
                && people(key).isSubset(of: [Self.me, person]) {
                for (index, device) in mine.enumerated() where text(device.library.record(for: key)) != text(row) {
                    if isInDoubt(key) { excused("an edit never sent: written while the list was unreadable"); continue }
                    // What a guest is under stays as they have it.
                    if Self.grows(key.type), !people(key, text: device.library.record(for: key)?.string("text")).isSubset(of: [Self.me, person]) { excused("an edit never sent: a guest is under it"); continue }
                    if Self.grows(key.type), mine.contains(where: { $0.wasRestored || $0.hadUnreadableList }) { excused("an edit of a text not sent after a restore or an unreadable list"); continue }
                    // Deleted before this zone was read: only a device that knew them there can take them out.
                    if broughtBack.contains(key), device.library.record(for: key) == nil { excused("deleted before the zone was read"); continue }
                    lost("\(name(index)) has \(text(device.library.record(for: key))) for \(key), the zone with \(person) \(text(row))\(old(key, person))")
                }
                if zone.owner == Self.me, text(theirs[person]!.library.record(for: person == Self.me ? key : key)) != text(row) {
                    lost("\(person) has \(text(theirs[person]!.library.record(for: key))) for \(key), the zone \(text(row))\(moved.contains(rootPhoto(key).id) ? " [moved]" : "")")
                }
            }
            for key in there.keys where key.type == .mediaItem && !deletedByMe.contains(key) {
                for (index, device) in mine.enumerated() where device.library.record(for: key) == nil { lost("\(name(index)) lacks \(key) of the zone with \(person)\(old(key, person))") }
            }
            // What I made for them, or for nobody in particular, is there.
            for (index, device) in mine.enumerated() {
                for row in device.rows where authored.contains(row.type) && facts[row.key]?.maker == Self.me && people(row.key).isSubset(of: [Self.me, person]) && there[row.key] == nil {
                    guard !hangsLoose(row, in: device.library.records) else { continue }
                    var root = row
                    while let next = (root.anchorKeys(includingTrip: false).lazy.compactMap { device.library.record(for: $0) }.first) { root = next }
                    let belongs: Bool
                    switch root.type {
                    case .mediaItem:
                        belongs = facts[row.key].map { fact in there[root.key] != nil && (fact.copyOf ?? Self.me) == Self.me } == true && zone.owner == Self.me
                            && root.string("ownerAccountID") ?? Self.alias == Self.alias && scope[person]!.contains(root.string("tripID") ?? "")
                    case .collectionMemory: belongs = person == Self.partner && root.string("scopeRaw") == "trip" && given(zone, device, device.rows).contains(root.string("scopeKey") ?? "")
                    default: belongs = false
                    }
                    // Back with a restore on a file somebody else has too: nobody knows any more whose copy it is on.
                    if broughtBack.contains(row.key), copies[root.id]?.count ?? 0 > 1 { excused("back with a restore on a file of two people"); continue }
                    if belongs, isInDoubt(row.key) { excused("never sent: written while the list was unreadable"); continue }
                    if belongs, Self.grows(row.type), mine.contains(where: { $0.wasRestored || $0.hadUnreadableList }) { excused("a text not sent after a restore or an unreadable list"); continue }
                    if belongs { lost("\(name(index)): \(person) never got \(row.key), \(text(row))\(old(row.key, person))") }
                }
            }
        }
        // A heart or a tag I last put on my own copy goes where that copy is.
        for (key, copy) in putOn where copy == Self.me && !deletedByMe.contains(key) {
            for (person, zone) in zones where !zone.isEnded && zone.owner == Self.me {
                let there = serverRows(zone)
                for (index, device) in mine.enumerated() {
                    guard let row = device.library.record(for: key), let photo = row.string("mediaID").flatMap({ device.library.record(for: SyncRecordKey(.mediaItem, $0)) }), Self.isMine(photo),
                          scope[person]!.contains(photo.string("tripID") ?? ""), there[photo.key].map(Self.isMine) == true, there[key] == nil,
                          row.string("tagID").map({ people(SyncRecordKey(.tag, $0)).isSubset(of: [Self.me, person]) }) != false else { continue }
                    if isInDoubt(key) || device.wasRestored || device.wasReset { excused("a heart or tag not sent: in doubt"); continue }
                    lost("\(name(index)): \(person) never got \(key), put on my own copy\(old(key, person))")
                }
            }
        }
        // My words stay on my photos and on every copy that is here without a break.
        for (key, fact) in facts where fact.maker == Self.me && authored.contains(key.type) && !deletedByMe.contains(key) && !people(key).isEmpty {
            for (index, device) in mine.enumerated() where device.had.contains(key) && device.library.record(for: key) == nil && !restoredAway.contains(key) {
                guard let photo = photo(of: key), !device.gone.contains(photo) else { continue }
                // They went with that photo on the other device, and it was in the zone again before this one read.
                if let copy = fact.copyOf, copy != Self.me, mine.contains(where: { $0.gone.contains(photo) }) { excused("words gone with their photo on the other device"); continue }
                // Nothing can bring them again.
                if device.restoredAway.contains(key), !zones.values.contains(where: { !$0.isEnded && serverRows($0)[key] != nil }) { excused("words gone with a restore"); continue }
                lost("\(name(index)) lost my \(key)\(old(key, ""))")
            }
        }
        // What I typed is in the words or in an earlier version of them, unless I saw it and took it away.
        for (text, key) in typed where !dropped.contains(text) && !people(key).contains(where: everEnded.contains) {
            guard let photo = photo(of: key), !deletedByMe.contains(SyncRecordKey(.mediaItem, photo)), !mine.contains(where: { $0.gone.contains(photo) }), !mine.contains(where: { device in device.rows.contains { $0.string("text") == text } }) else { continue }
            // Version 1.2.1 has this fault too, with the partner alone.
            if typedAfterRestore.contains(text) { excused("an edit after a restore met a later one"); continue }
            lost("nobody has \"\(text)\" for \(key)\(people(key) == [Self.me] ? " [only mine]" : "")")
        }
        // What I deleted stays deleted, unless I wrote it anew elsewhere.
        // Words on the photo of somebody whose share ended reach the other device no more.
        for key in deletedWords where !broughtBack.contains(key) && !people(key).contains(where: everEnded.contains) && !forgotten.contains(key) && !typed.contains(where: { $0.words == key && !dropped.contains($0.text) }) {
            for (index, device) in mine.enumerated() where device.library.record(for: key) != nil {
                // Two devices do that in 1.2.1 as well when the words left a zone with their chapter meanwhile.
                let photo = rootPhoto(key)
                let isOld = moved.contains(photo.id) || !moved.isDisjoint(with: tripsOf[photo.id] ?? []) || mine.contains { $0.library.record(for: photo)?.string("tripID").map(moved.contains) == true }
                lost("\(name(index)) has \(key) again, which I deleted\(isOld ? " [moved]" : "")")
            }
        }
        // My two devices have the same.
        let ownRows = serverRows(own)
        for (key, row) in ownRows where !hangsLoose(row, in: ownRows) {
            for (index, device) in mine.enumerated() {
                guard let here = device.library.record(for: key) else { lost("\(name(index)) lacks \(key) of the own zone"); continue }
                for field in ["text", "splitOverrideDayKeys", "tripID", "placeID", "overrideName"] where here.string(field) != row.string(field) {
                    lost("\(name(index)) has \(here.string(field) ?? "no") \(field) for \(key), the own zone \(row.string(field) ?? "none")")
                }
            }
        }
// Which of two choices made at the same time wins is not this test's business.
        // (A restore takes the choice back to the one in the backup.)
        if !wasRestored, chosenCovers.contains(where: { choice in mine.allSatisfy { device in device.rows.contains { $0.type == .mediaItem && choice.contains("\"\($0.id)\"") } } }) {
            for (index, device) in mine.enumerated() {
                let cover = device.library.record(for: SyncRecordKey(.trip, "t0"))?.string("splitOverrideDayKeys")
                if cover.map(chosenCovers.contains) != true { lost("\(name(index)) lost the cover choice, has \(cover ?? "none")") }
            }
        }
    }

    private var photoOfWords: [SyncRecordKey: String] = [:]
    private func photo(of key: SyncRecordKey) -> String? { photoOfWords[key] }
    func remember(_ key: SyncRecordKey, on photo: String?) { photoOfWords[key] = photo }
}
