// high-risk: sharing: what this build reads of each synced record, and which fields a save leaves alone
import Foundation

extension SyncSchema {
    /// What a build reads from a zone: each record type it takes in, with its
    /// fields. Kept beside a zone's sync state (``SyncDeviceRegistry``), so a
    /// build that reads more than the one before knows what to read again.
    public static func understanding(dailyCircles: Bool, coupleRituals: Bool, voiceMemories: Bool) -> [String: String] {
        var types: [String: String] = [:]
        for type in SyncRecordType.allCases {
            if type.isCoupleRitualType && !coupleRituals || type.isVoiceMemoryType && !voiceMemories { continue }
            types[type.rawValue] = type.spec.fields.map { "\($0.name):\($0.kind.rawValue)" }.sorted().joined(separator: ",")
        }
        // Without Daily the picture of a post is left in the zone.
        if !dailyCircles { types[SyncRecordType.dailyMoment.rawValue] = nil }
        return types
    }
}

extension SyncCoordinator {
    /// The fields a save of `wire` must not touch: empty here, and not in the
    /// zone's copy as this device last read it. Such a field was not emptied
    /// here. The zone may hold a value this device never read (one another
    /// version wrote, or a file that did not arrive). A field emptied here is
    /// in that copy, so it still goes out as empty.
    public func fieldsNeverRead(in wire: SyncRecord, for key: SyncRecordKey) -> Set<String> {
        let known: SyncRecord? = state.base(for: key)
        return wire.type.spec.fieldNames.filter { wire.fields[$0] == nil && known?.fields[$0] == nil }
    }

    /// The zone holds more of this record than could be read again. Without a
    /// version to quote, the next listing asks for it once more, and a save
    /// made before that meets the server's copy and is merged with it.
    public func forgetVersion(of key: SyncRecordKey) {
        guard let entry = state.baseEntry(for: key) else { return }
        state.setBase(entry.record, recordName: entry.recordName, systemFields: nil)
    }
}
