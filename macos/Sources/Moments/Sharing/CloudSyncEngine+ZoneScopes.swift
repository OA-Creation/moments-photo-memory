// high-risk: sharing: works out which records belong in a zone other people read
import Foundation
import MomentsCore
import SwiftData

extension CloudSyncEngine {
    func circleKeys(for circleID: String, records: [SyncRecord]) throws -> Set<SyncRecordKey> {
        var descriptor = FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.circleID == circleID })
        descriptor.propertiesToFetch = [\.id]
        let momentIDs = Set(try store.context.fetch(descriptor).map(\.id))
        var keys = Set<SyncRecordKey>()
        for record in records where record.type.spaces.contains(.circle) {
            switch record.type {
            case .circleMeta where record.id == circleID:
                keys.insert(record.key)
            case .dailyMoment where momentIDs.contains(record.id):
                keys.insert(record.key)
            case .dailyReply, .dailyReaction:
                if let momentID = record.string("dailyMomentID"), momentIDs.contains(momentID) {
                    keys.insert(record.key)
                }
            default:
                break
            }
        }
        return keys
    }

    func sharedKeys(for slot: ZoneSlot, sharingScope: SharingScope?, records: [SyncRecord]) throws -> Set<SyncRecordKey> {
        // Scope additions queue saves directly. Never seed a retained
        // inbox post. Keep existing bases in scope while held, since a scope
        // removal would instead ask the server to delete them.
        let coupleDailyIDs = try sharedDailyMomentIDs().filter {
            !$0.hasPrefix("share-") || slot.state.hasBase(for: SyncRecordKey(.dailyMoment, $0))
        }
        let coupleRituals = isCoupleRitualsEnabled
        let voiceMemories = isVoiceMemoriesEnabled
        if let sharingScope {
            return SharingScopeResolver.includedKeys(
                scope: sharingScope,
                records: records,
                sharedDailyMomentIDs: coupleDailyIDs,
                coupleRitualsEnabled: coupleRituals,
                voiceMemoriesEnabled: voiceMemories
            )
        }
        let trips = Set(records.filter { $0.type == .trip && slot.coordinator.isInZone($0.key) }.map(\.id))
        return SharingScopeResolver.includedKeys(
            scope: .selectedTrips(trips),
            records: records,
            sharedDailyMomentIDs: coupleDailyIDs,
            coupleRitualsEnabled: coupleRituals,
            voiceMemoriesEnabled: voiceMemories
        )
    }
}
