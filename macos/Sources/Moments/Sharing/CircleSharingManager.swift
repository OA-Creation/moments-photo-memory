// high-risk: sharing: daily circle creation, invitations, member removal, leaving and dissolution
import CloudKit
import Foundation
import MomentsCore
import SwiftData

enum CircleSharingError: Error, Equatable, Sendable {
    case featureDisabled, notReady, invalidCircleID, circleNotFound, circleAlreadyExists
    case notOwner, cannotLeaveOwnedCircle, cannotRemoveOwner, participantNotFound, invalidInvitationZone
}

struct CircleShareRecord { let zoneID: CKRecordZone.ID; let share: CKShare?; let participantAccountIDs: [String] }
struct CreatedCircleResult { let circleID: String; let zoneID: CKRecordZone.ID; let share: CKShare? }
struct CircleInvitation { let circleID: String; let zoneID: CKRecordZone.ID; let share: CKShare?; let itemProvider: NSItemProvider? }

@MainActor
protocol CircleSharingCloud {
    func createCircleZoneAndShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord
    func fetchOrCreateShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord
    func acceptInvitation(_ metadata: CKShare.Metadata?) async throws
    func removeParticipant(accountID: String, from zoneID: CKRecordZone.ID) async throws -> [String]
    func leaveSharedCircle(zoneID: CKRecordZone.ID) async throws
    func deleteOwnedCircleZone(zoneID: CKRecordZone.ID) async throws
    func invitationItemProvider(for share: CKShare) -> NSItemProvider?
}

@MainActor
struct LiveCircleSharingCloud: CircleSharingCloud {
    let container: CKContainer

    func createCircleZoneAndShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord {
        let zone = CKRecordZone(zoneID: zoneID)
        let savedZones = try await container.privateCloudDatabase.modifyRecordZones(saving: [zone], deleting: [])
        if case .failure(let error)? = savedZones.saveResults[zone.zoneID] { throw error }
        return try await fetchOrCreateShare(zoneID: zoneID, title: title)
    }

    func fetchOrCreateShare(zoneID: CKRecordZone.ID, title: String) async throws -> CircleShareRecord {
        let database = container.privateCloudDatabase
        let share: CKShare
        if let existing = try await existingShare(in: database, zoneID: zoneID) {
            share = existing
        } else {
            let created = CKShare(recordZoneID: zoneID)
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { created[CKShare.SystemFieldKey.title] = trimmed as NSString }
            created.publicPermission = .none
            share = try await saveShare(created, in: database)
        }
        return CircleShareRecord(zoneID: zoneID, share: share, participantAccountIDs: Self.nonOwnerAccountIDs(in: share))
    }

    func acceptInvitation(_ metadata: CKShare.Metadata?) async throws {
        guard let metadata else { throw CircleSharingError.notReady }
        _ = try await container.accept(metadata)
    }

    func removeParticipant(accountID: String, from zoneID: CKRecordZone.ID) async throws -> [String] {
        let database = container.privateCloudDatabase
        guard let share = try await existingShare(in: database, zoneID: zoneID),
              let participant = share.participants.first(where: { $0.role != .owner && $0.userIdentity.userRecordID?.recordName == accountID }) else {
            throw CircleSharingError.participantNotFound
        }
        share.removeParticipant(participant)
        return Self.nonOwnerAccountIDs(in: try await saveShare(share, in: database))
    }

    func leaveSharedCircle(zoneID: CKRecordZone.ID) async throws {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do { _ = try await container.sharedCloudDatabase.deleteRecord(withID: shareID) }
        catch where Self.isZoneOrShareGone(error) { return }
    }

    func deleteOwnedCircleZone(zoneID: CKRecordZone.ID) async throws {
        do { _ = try await container.privateCloudDatabase.deleteRecordZone(withID: zoneID) }
        catch where Self.isZoneOrShareGone(error) { return }
    }

    func invitationItemProvider(for share: CKShare) -> NSItemProvider? {
        let provider = NSItemProvider()
        let options = CKAllowedSharingOptions(allowedParticipantPermissionOptions: .readWrite, allowedParticipantAccessOptions: .specifiedRecipientsOnly)
        provider.registerCKShare(share, container: container, allowedSharingOptions: options)
        return provider
    }

    private func saveShare(_ share: CKShare, in database: CKDatabase) async throws -> CKShare {
        let saved = try await database.modifyRecords(saving: [share], deleting: [])
        switch saved.saveResults[share.recordID] {
        case .success(let record)?: return (record as? CKShare) ?? share
        case .failure(let error)?: throw error
        case nil: throw CircleSharingError.notReady
        }
    }

    private func existingShare(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> CKShare? {
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do { return try await database.record(for: shareID) as? CKShare }
        catch let error as CKError where error.code == .unknownItem { return nil }
    }

    private static func nonOwnerAccountIDs(in share: CKShare) -> [String] {
        share.participants.compactMap { $0.role == .owner ? nil : $0.userIdentity.userRecordID?.recordName }
    }

    static func isZoneOrShareGone(_ error: any Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        if SharingController.meansShareIsGone(ckError.code) { return true }
        if ckError.code == .partialFailure, let partials = ckError.partialErrorsByItemID {
            return !partials.isEmpty && partials.values.allSatisfy {
                ($0 as? CKError).map { SharingController.meansShareIsGone($0.code) } ?? false
            }
        }
        return false
    }
}

/// Per-account index stored in `Sync/account-<hash>/circles-index.json` so Mac
/// account switches never leak another account's circles or purge their rows.
struct CircleAccountIndex: Equatable, Codable {
    struct Entry: Equatable, Codable { var isSharedDatabase: Bool; var zoneOwnerName: String }
    var entries: [String: Entry] = [:]

    static func fileURL(accountFolder: URL) -> URL { accountFolder.appendingPathComponent("circles-index.json") }
    static func load(accountFolder: URL) -> CircleAccountIndex {
        guard let data = try? Data(contentsOf: fileURL(accountFolder: accountFolder)),
              let decoded = try? JSONDecoder().decode(CircleAccountIndex.self, from: data) else { return CircleAccountIndex() }
        return decoded
    }
    func save(accountFolder: URL) throws {
        try FileManager.default.createDirectory(at: accountFolder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: Self.fileURL(accountFolder: accountFolder), options: .atomic)
    }
    func matches(circleID: String, isSharedDatabase: Bool, zoneOwnerName: String) -> Bool {
        entries[circleID] == Entry(isSharedDatabase: isSharedDatabase, zoneOwnerName: zoneOwnerName)
    }
}

@MainActor
struct CircleSharingContext {
    let modelContainer: ModelContainer
    let accountFolder: URL
    let currentAccountID: String
    let phonePushOnly: Bool
    let cloud: any CircleSharingCloud
    let registerSlot: @MainActor (_ registration: CloudSyncEngine.ZoneRegistration, _ isSharedDatabase: Bool) async throws -> Int
    let unregisterSlot: @MainActor (_ zoneID: CKRecordZone.ID, _ isSharedDatabase: Bool, _ forgetState: Bool) async throws -> Bool
    let setZonePendingDeletion: @MainActor (_ pending: Bool, _ zoneID: CKRecordZone.ID) async throws -> Void
    var setCircleArrivalsSuppressed: (@MainActor (_ suppressed: Bool, _ zoneID: CKRecordZone.ID, _ isSharedDatabase: Bool) async -> Void)? = nil
    let scheduleSync: @MainActor (_ readZone: Bool) -> Void
    var notePhoneSave: @MainActor (_ saved: Set<SyncRecordKey>, _ deleted: Set<SyncRecordKey>) -> Void = { _, _ in }
    /// False once the device let go of the account this is for: iCloud may be
    /// another account's, where "no such group" says nothing about this one.
    var isCurrent: @MainActor () -> Bool = { true }

    @MainActor
    func requireCurrent() throws {
        guard isCurrent() else { throw CircleSharingError.notReady }
    }
}

/// Manages daily circle (`moments-circle-*`) lifecycle behind ``DailyCirclesFlag``,
/// strictly isolated from `moments-shared`, `moments-own`, sibling circles, and
/// other accounts. Logs record only fixed event names and counts.
@MainActor
final class CircleSharingManager {
    private let contextProvider: @MainActor () -> CircleSharingContext?
    private let isDailyCirclesEnabled: @MainActor () -> Bool

    init(
        contextProvider: @escaping @MainActor () -> CircleSharingContext?,
        isDailyCirclesEnabled: @escaping @MainActor () -> Bool = { DailyCirclesFlag.isEnabled }
    ) {
        self.contextProvider = contextProvider
        self.isDailyCirclesEnabled = isDailyCirclesEnabled
    }

    @discardableResult
    func createCircle(id: String = UUID().uuidString, name: String, kind: DailyCircle.Kind = .group, iconGlyph: String = "", ownerDisplayName: String = "", dailyCirclesEnabled: Bool? = nil) async throws -> CreatedCircleResult {
        try requireEnabled(dailyCirclesEnabled, refusedEvent: "circle-create-refused-flag-off")
        let validID = try Self.validateCircleID(id)
        let context = try requireContext()
        let precheck = ModelContext(context.modelContainer)
        if let existing = try Self.fetchCircle(id: validID, in: precheck) {
            let ownedHere = !existing.isSharedDatabase && CircleAccountIndex.load(accountFolder: context.accountFolder)
                .matches(circleID: validID, isSharedDatabase: false, zoneOwnerName: CKCurrentUserDefaultName)
            guard ownedHere else { throw CircleSharingError.circleAlreadyExists }
        }
        let zoneName = SyncStateStore.circleZoneName(for: validID)
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let shareRecord = try await context.cloud.createCircleZoneAndShare(zoneID: zoneID, title: trimmedName)
        try context.requireCurrent()
        let modelContext = ModelContext(context.modelContainer), now = Date.now
        let trimmedOwner = ownerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = try Self.fetchCircle(id: validID, in: modelContext) {
            existing.zoneName = zoneName; existing.zoneOwnerName = CKCurrentUserDefaultName; existing.isSharedDatabase = false
            existing.name = trimmedName; existing.kind = kind; existing.iconGlyph = iconGlyph
            existing.ownerAccountID = SyncAccountMap.localAlias; existing.updatedAt = .edited(after: existing.updatedAt, now: now)
            if !trimmedOwner.isEmpty {
                var names = CircleMemberMap.decodeMemberNames(existing.memberNamesJSON)
                names[context.currentAccountID] = trimmedOwner
                existing.memberNamesJSON = CircleMemberMap.encodeMemberNames(names)
            }
        } else {
            let namesJSON = trimmedOwner.isEmpty ? "{}" : CircleMemberMap.encodeMemberNames([context.currentAccountID: trimmedOwner])
            modelContext.insert(DailyCircle(
                id: validID, zoneName: zoneName, zoneOwnerName: CKCurrentUserDefaultName, isSharedDatabase: false,
                name: trimmedName, kind: kind, iconGlyph: iconGlyph, ownerAccountID: SyncAccountMap.localAlias,
                memberNamesJSON: namesJSON, createdAt: now, updatedAt: now
            ))
        }
        try modelContext.save()
        try Self.recordAccountIndex(circleID: validID, isSharedDatabase: false, zoneOwnerName: CKCurrentUserDefaultName, accountFolder: context.accountFolder)
        let registration = Self.registration(circleID: validID, zoneID: zoneID, context: context)
        try? SyncStateStore(folder: registration.stateFolder).setZonePendingDeletion(false)
        let count = try await context.registerSlot(registration, false)
        context.scheduleSync(false)
        MomentsLog.notice(.sharing, "circle-created", count: count)
        return CreatedCircleResult(circleID: validID, zoneID: zoneID, share: shareRecord.share)
    }

    /// Small groups that are in iCloud and not on this device, as on a new
    /// iPhone or this person's other Mac: their zones are read from the start,
    /// which brings each group and its posts. A group known here, one that
    /// clashes with a group of another account, and everything else stays as
    /// it is.
    func takeUpCircles(_ found: [CircleZoneDiscovery.DiscoveredCircle]) async {
        guard isDailyCirclesEnabled(), let folder = contextProvider()?.accountFolder else { return }
        var taken = 0
        for circle in found {
            // The account may have changed while the last group was registered.
            guard let context = contextProvider(), context.accountFolder == folder else { return }
            let isShared: Bool = circle.role == .participant
            let owner: String = isShared ? circle.zoneOwnerName : CKCurrentUserDefaultName
            do {
                let id = try Self.validateCircleID(circle.circleID)
                guard CircleAccountIndex.load(accountFolder: folder).entries[id] == nil else { continue }
                if let local = try Self.fetchCircle(id: id, in: ModelContext(context.modelContainer)) {
                    let localOwner: String = local.zoneOwnerName.isEmpty ? CKCurrentUserDefaultName : local.zoneOwnerName
                    guard local.isSharedDatabase == isShared, localOwner == owner else { continue }
                }
                // The mark first: whatever stops this partway, nothing is sent
                // before the zone was read, and the next launch goes on.
                let zoneID = CKRecordZone.ID(zoneName: circle.zoneName, ownerName: owner)
                let registration = Self.registration(circleID: id, zoneID: zoneID, context: context)
                try SyncStateStore.readWholeZoneFirst(in: registration.stateFolder)
                try Self.recordAccountIndex(circleID: id, isSharedDatabase: isShared, zoneOwnerName: owner, accountFolder: folder)
                taken += 1
                _ = try await context.registerSlot(registration, isShared)
                context.scheduleSync(true)
            } catch {
                MomentsLog.error(.sharing, "circle-not-taken-up", error: error)
            }
        }
        if taken > 0 { MomentsLog.notice(.sharing, "circles-taken-up", count: taken) }
    }

    func prepareInvitation(forCircleID circleID: String, dailyCirclesEnabled: Bool? = nil) async throws -> CircleInvitation {
        try requireEnabled(dailyCirclesEnabled, refusedEvent: "circle-invite-refused-flag-off")
        let validID = try Self.validateCircleID(circleID), context = try requireContext()
        let (_, circle) = try Self.fetchOwnedCircle(id: validID, in: context)
        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: validID), ownerName: CKCurrentUserDefaultName)
        let shareRecord = try await context.cloud.fetchOrCreateShare(zoneID: zoneID, title: circle.name)
        let provider = shareRecord.share.flatMap { context.cloud.invitationItemProvider(for: $0) }
        _ = try await context.registerSlot(Self.registration(circleID: validID, zoneID: zoneID, context: context), false)
        MomentsLog.notice(.sharing, "circle-invitation-prepared", count: shareRecord.participantAccountIDs.count)
        return CircleInvitation(circleID: validID, zoneID: zoneID, share: shareRecord.share, itemProvider: provider)
    }

    @discardableResult
    func acceptCircleInvitation(_ invitation: SharingController.IncomingInvitation, metadata: CKShare.Metadata? = nil, dailyCirclesEnabled: Bool? = nil) async throws -> String {
        try requireEnabled(dailyCirclesEnabled, refusedEvent: "circle-accept-refused-flag-off")
        guard case .circle(let circleID, let zoneName) = CircleZoneDiscovery.routeInvitation(zoneName: invitation.zoneName),
              circleID != SyncModelCoding.coupleCircleID else { throw CircleSharingError.invalidInvitationZone }
        let ownerName = invitation.zoneOwnerName.trimmingCharacters(in: .whitespacesAndNewlines), context = try requireContext()
        guard !ownerName.isEmpty, ownerName != CKCurrentUserDefaultName, ownerName != context.currentAccountID else {
            throw CircleSharingError.invalidInvitationZone
        }
        if let existing = try Self.fetchCircle(id: circleID, in: ModelContext(context.modelContainer)) {
            let sameShared = existing.isSharedDatabase && existing.zoneOwnerName == ownerName
                && CircleAccountIndex.load(accountFolder: context.accountFolder)
                    .matches(circleID: circleID, isSharedDatabase: true, zoneOwnerName: ownerName)
            guard sameShared else { throw CircleSharingError.circleAlreadyExists }
        }
        try await context.cloud.acceptInvitation(metadata)
        try context.requireCurrent()
        let modelContext = ModelContext(context.modelContainer), now = Date.now
        let ownerAccount = invitation.ownerAccountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOwner = (ownerAccount?.isEmpty == false ? ownerAccount! : ownerName)
        let trimmedTitle = invitation.shareTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let existing = try Self.fetchCircle(id: circleID, in: modelContext) {
            existing.zoneName = zoneName; existing.zoneOwnerName = ownerName; existing.isSharedDatabase = true
            if !trimmedTitle.isEmpty, existing.name.isEmpty { existing.name = trimmedTitle }
            existing.ownerAccountID = resolvedOwner; existing.updatedAt = .edited(after: existing.updatedAt, now: now)
        } else {
            modelContext.insert(DailyCircle(
                id: circleID, zoneName: zoneName, zoneOwnerName: ownerName, isSharedDatabase: true,
                name: trimmedTitle, kind: .group, ownerAccountID: resolvedOwner,
                createdAt: invitation.sharingSince ?? now, updatedAt: now
            ))
        }
        try modelContext.save()
        try Self.recordAccountIndex(circleID: circleID, isSharedDatabase: true, zoneOwnerName: ownerName, accountFolder: context.accountFolder)
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
        let count = try await context.registerSlot(Self.registration(circleID: circleID, zoneID: zoneID, context: context), true)
        context.scheduleSync(false)
        MomentsLog.notice(.sharing, "circle-invitation-accepted", count: count)
        return circleID
    }

    func removeMember(accountID: String, fromCircleID circleID: String, dailyCirclesEnabled: Bool? = nil) async throws {
        try requireEnabled(dailyCirclesEnabled, refusedEvent: "circle-remove-member-refused-flag-off")
        let validID = try Self.validateCircleID(circleID)
        let context = try requireContext()
        let target = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, target != SyncAccountMap.localAlias, target != context.currentAccountID else {
            throw CircleSharingError.cannotRemoveOwner
        }
        let (modelContext, circle) = try Self.fetchOwnedCircle(id: validID, in: context)
        guard target != circle.ownerAccountID else { throw CircleSharingError.cannotRemoveOwner }

        let zoneID = CKRecordZone.ID(zoneName: SyncStateStore.circleZoneName(for: validID), ownerName: CKCurrentUserDefaultName)
        let remaining = try await context.cloud.removeParticipant(accountID: target, from: zoneID)
        try context.requireCurrent()
        var names = CircleMemberMap.decodeMemberNames(circle.memberNamesJSON)
        names.removeValue(forKey: target)
        circle.memberNamesJSON = CircleMemberMap.encodeMemberNames(names)
        circle.updatedAt = .edited(after: circle.updatedAt)
        try modelContext.save()
        context.scheduleSync(false)
        MomentsLog.notice(.sharing, "circle-member-removed", count: remaining.count)
    }

    func leaveCircle(circleID: String, dailyCirclesEnabled: Bool? = nil) async throws {
        try requireEnabled(dailyCirclesEnabled, refusedEvent: "circle-leave-refused-flag-off")
        let validID = try Self.validateCircleID(circleID)
        let context = try requireContext()
        let modelContext = ModelContext(context.modelContainer)
        guard let circle = try Self.fetchCircle(id: validID, in: modelContext) else { throw CircleSharingError.circleNotFound }
        guard circle.isSharedDatabase else { throw CircleSharingError.cannotLeaveOwnedCircle }
        guard CircleAccountIndex.load(accountFolder: context.accountFolder)
            .matches(circleID: validID, isSharedDatabase: true, zoneOwnerName: circle.zoneOwnerName) else {
            throw CircleSharingError.circleNotFound
        }
        try Self.requireWholeCircle(validID, context: context)
        let zoneID = CKRecordZone.ID(zoneName: circle.zoneName.isEmpty ? SyncStateStore.circleZoneName(for: validID) : circle.zoneName, ownerName: circle.zoneOwnerName)
        await context.setCircleArrivalsSuppressed?(true, zoneID, true)
        do {
            try context.requireCurrent()
            try await context.cloud.leaveSharedCircle(zoneID: zoneID)
            try context.requireCurrent()
        } catch {
            await context.setCircleArrivalsSuppressed?(false, zoneID, true)
            throw error
        }
        let purged = try await cleanupCircleLocalState(circleID: validID, zoneID: zoneID, isSharedDatabase: true, context: context)
        MomentsLog.notice(.sharing, "circle-left", count: purged)
    }

    func dissolveCircle(circleID: String, dailyCirclesEnabled: Bool? = nil) async throws {
        try requireEnabled(dailyCirclesEnabled, refusedEvent: "circle-dissolve-refused-flag-off")
        let validID = try Self.validateCircleID(circleID)
        let context = try requireContext()
        let (_, circle) = try Self.fetchOwnedCircle(id: validID, in: context)
        try Self.requireWholeCircle(validID, context: context)
        let zoneID = CKRecordZone.ID(zoneName: circle.zoneName.isEmpty ? SyncStateStore.circleZoneName(for: validID) : circle.zoneName, ownerName: CKCurrentUserDefaultName)

        try? await context.setZonePendingDeletion(true, zoneID)
        await context.setCircleArrivalsSuppressed?(true, zoneID, false)
        do {
            try context.requireCurrent()
            try await context.cloud.deleteOwnedCircleZone(zoneID: zoneID)
        }
        catch {
            try? await context.setZonePendingDeletion(false, zoneID)
            await context.setCircleArrivalsSuppressed?(false, zoneID, false)
            throw error
        }
        // The zone may be gone: it stays marked, so that it is not made again.
        try context.requireCurrent()
        let purged = try await cleanupCircleLocalState(circleID: validID, zoneID: zoneID, isSharedDatabase: false, context: context)
        MomentsLog.notice(.sharing, "circle-dissolved", count: purged)
    }

    @discardableResult
    func handleRemoteCircleDissolved(circleID: String, zoneID: CKRecordZone.ID, isSharedDatabase: Bool? = nil, dailyCirclesEnabled: Bool? = nil) async -> Int {
        guard dailyCirclesEnabled ?? isDailyCirclesEnabled(),
              let validID = try? Self.validateCircleID(circleID),
              let context = contextProvider() else { return 0 }
        let sharedDB = isSharedDatabase ?? (zoneID.ownerName != CKCurrentUserDefaultName)
        guard CircleAccountIndex.load(accountFolder: context.accountFolder)
            .matches(circleID: validID, isSharedDatabase: sharedDB, zoneOwnerName: zoneID.ownerName) else { return 0 }
        do {
            if let local = try Self.fetchCircle(id: validID, in: ModelContext(context.modelContainer)) {
                let ownerMatches = sharedDB ? (local.zoneOwnerName == zoneID.ownerName) : (local.zoneOwnerName.isEmpty || local.zoneOwnerName == CKCurrentUserDefaultName)
                guard local.isSharedDatabase == sharedDB && ownerMatches else {
                    _ = try? await context.unregisterSlot(zoneID, sharedDB, true)
                    return 0
                }
            }
            let purged = try await cleanupCircleLocalState(circleID: validID, zoneID: zoneID, isSharedDatabase: sharedDB, context: context)
            MomentsLog.notice(.sharing, "circle-remotely-dissolved", count: purged)
            return purged
        } catch {
            MomentsLog.error(.sharing, "circle-remote-cleanup-failed", error: error)
            return 0
        }
    }

    private func requireEnabled(_ override: Bool?, refusedEvent: StaticString) throws {
        guard override ?? isDailyCirclesEnabled() else { MomentsLog.notice(.sharing, refusedEvent); throw CircleSharingError.featureDisabled }
    }
    private func requireContext() throws -> CircleSharingContext {
        guard let context = contextProvider() else { throw CircleSharingError.notReady }
        return context
    }
    /// Words of this person that are still on their way from iCloud can't be
    /// saved in the file. So a group is left or dissolved only once all of it
    /// is here; until then the action fails, and the rest is fetched.
    private static func requireWholeCircle(_ circleID: String, context: CircleSharingContext) throws {
        let folder: URL = SyncStateStore.circleEngineFolder(accountFolder: context.accountFolder, circleID: circleID)
        guard try SyncStateStore(folder: folder).isRebuildingEmptyLibrary else { return }
        context.scheduleSync(true)
        throw CircleSharingError.notReady
    }
    private static func registration(circleID: String, zoneID: CKRecordZone.ID, context: CircleSharingContext) -> CloudSyncEngine.ZoneRegistration {
        CloudSyncEngine.ZoneRegistration(kind: .circle(id: circleID), zoneID: zoneID, stateFolder: SyncStateStore.circleEngineFolder(accountFolder: context.accountFolder, circleID: circleID), phonePushOnly: context.phonePushOnly)
    }
    private func cleanupCircleLocalState(circleID: String, zoneID: CKRecordZone.ID, isSharedDatabase: Bool, context: CircleSharingContext) async throws -> Int {
        // The group stays known until its rows are gone. If its words could
        // not be saved, it is read again, found ended, and cleared then. What
        // the engine kept goes only once the mark is on the disk: without
        // either, the next launch would take the zone for one still to create.
        _ = try? await context.unregisterSlot(zoneID, isSharedDatabase, false)
        try context.requireCurrent()
        let stateFolder: URL = SyncStateStore.circleEngineFolder(accountFolder: context.accountFolder, circleID: circleID)
        try? SyncStateStore.readWholeZoneFirst(in: stateFolder)
        let hadCircleBindings = PersonBindingStore.bindings(in: ModelContext(context.modelContainer))
            .values.values.contains { $0.target == .circle(circleID) }
        let purged = try Self.purgeLocalCircleData(circleID: circleID, in: context.modelContainer)
        try? SyncStateStore(folder: stateFolder).reset()
        Self.removeAccountIndex(circleID: circleID, accountFolder: context.accountFolder)
        if hadCircleBindings {
            if context.phonePushOnly {
                let updatedBindings = PersonBindingStore.bindings(in: ModelContext(context.modelContainer))
                let syncKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)
                context.notePhoneSave(
                    updatedBindings.isEmpty ? [] : [syncKey],
                    updatedBindings.isEmpty ? [syncKey] : []
                )
            } else {
                context.scheduleSync(false)
            }
        }
        return purged
    }
    /// This person's own words in the group are saved in a file first, sent
    /// or not (``WordsKeptOnLeaving``); if that fails, nothing is removed.
    @discardableResult
    static func purgeLocalCircleData(
        circleID: String, in container: ModelContainer,
        previews: SharedPreviewFiles? = SharedPreviewFiles.standard,
        keptWordsFolder: URL? = nil
    ) throws -> Int {
        let validID = try validateCircleID(circleID)
        // Words typed a moment ago may not be in the store yet.
        if container.mainContext.hasChanges { try container.mainContext.save() }
        let context = ModelContext(container)
        let moments = try context.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.circleID == validID }))
        let momentIDs = Set(moments.map(\.id))
        let deletedCircles = try context.fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == validID }))
        var keptWords = WordsKeptOnLeaving(photos: [], trips: [], names: PrivateChapterNameLedger())
        if !momentIDs.isEmpty {
            let replies = try context.fetch(FetchDescriptor<DailyReply>()).filter { momentIDs.contains($0.dailyMomentID) }
            let repliesByMoment: [String: [DailyReply]] = Dictionary(grouping: replies, by: \.dailyMomentID)
            let decisions = try context.fetch(FetchDescriptor<LocalDecision>())
            let drafts: [String: LocalDecision] = Dictionary(decisions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            for moment in moments {
                let draft: LocalDecision? = drafts[DailyReplyDraftKeeper.key(momentID: moment.id)]
                keptWords.add(
                    moment, replies: repliesByMoment[moment.id] ?? [],
                    draft: draft.flatMap { LibraryDecisions.decode($0.value) as? String },
                    circleID: validID, circleName: deletedCircles.first?.name ?? ""
                )
            }
            for reply in replies { context.delete(reply) }
            for reaction in try context.fetch(FetchDescriptor<DailyReaction>()) where momentIDs.contains(reaction.dailyMomentID) { context.delete(reaction) }
            for moment in moments { context.delete(moment) }
        }
        for circle in deletedCircles { context.delete(circle) }
        let (updatedBindings, bindingsChanged) = PersonBindingStore.removeCircleBindings(circleID: validID, in: context)
        let keptFile: URL? = try keptWords.save(in: keptWordsFolder ?? WordsKeptOnLeaving.folder(for: container))
        do {
            try context.save()
        } catch {
            // The words are all still in the library; the next try writes them anew.
            if let keptFile { try? FileManager.default.removeItem(at: keptFile) }
            throw error
        }
        removePreviews(ofPurged: momentIDs, in: container, from: previews)
        if bindingsChanged {
            PersonBindingStore.notifyBindingsChangedInStore(updatedBindings, container: container)
        } else if !deletedCircles.isEmpty {
            NotificationCenter.default.post(name: .libraryDecisionChanged, object: PeopleDecisionKeys.recipientBindings)
        }
        return moments.count
    }
    /// Only after the rows are gone for good, and in the same main-actor step,
    /// so joining the circle again can't bring a picture that this removes.
    /// A daily picture's name comes from its moment's id: a picture whose id
    /// still has a row stays, and so do all when the library can't be read.
    static func removePreviews(ofPurged momentIDs: Set<String>, in container: ModelContainer, from previews: SharedPreviewFiles?) {
        guard let previews, !momentIDs.isEmpty else { return }
        do {
            let kept = Set(try ModelContext(container).fetch(FetchDescriptor<DailyMoment>()).map(\.id))
            previews.removeFiles(for: Set(momentIDs.subtracting(kept).map(SharedPreview.dailyMomentPreviewKey(momentID:))))
        } catch {
            MomentsLog.error(.sharing, "circle-previews-cleanup-failed", error: error)
        }
    }
    static func validateCircleID(_ rawID: String) throws -> String {
        guard rawID != SyncModelCoding.coupleCircleID else { throw CircleSharingError.invalidCircleID }
        let zoneName = SyncStateStore.circleZoneName(for: rawID)
        guard let parsed = CircleZoneDiscovery.circleID(fromZoneName: zoneName), parsed == rawID else { throw CircleSharingError.invalidCircleID }
        return parsed
    }
    private static func fetchCircle(id: String, in context: ModelContext) throws -> DailyCircle? {
        try context.fetch(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id == id })).first
    }
    private static func recordAccountIndex(circleID: String, isSharedDatabase: Bool, zoneOwnerName: String, accountFolder: URL) throws {
        var index = CircleAccountIndex.load(accountFolder: accountFolder)
        index.entries[circleID] = .init(isSharedDatabase: isSharedDatabase, zoneOwnerName: zoneOwnerName)
        try index.save(accountFolder: accountFolder)
    }
    private static func removeAccountIndex(circleID: String, accountFolder: URL) {
        var index = CircleAccountIndex.load(accountFolder: accountFolder)
        guard index.entries.removeValue(forKey: circleID) != nil else { return }
        try? index.save(accountFolder: accountFolder)
    }
    private static func fetchOwnedCircle(id: String, in context: CircleSharingContext) throws -> (ModelContext, DailyCircle) {
        let modelContext = ModelContext(context.modelContainer)
        guard let circle = try fetchCircle(id: id, in: modelContext) else { throw CircleSharingError.circleNotFound }
        guard !circle.isSharedDatabase else { throw CircleSharingError.notOwner }
        guard CircleAccountIndex.load(accountFolder: context.accountFolder).matches(circleID: id, isSharedDatabase: false, zoneOwnerName: CKCurrentUserDefaultName) else {
            throw CircleSharingError.circleNotFound
        }
        return (modelContext, circle)
    }
}
