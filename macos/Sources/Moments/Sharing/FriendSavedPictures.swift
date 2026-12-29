// high-risk: privacy: the person's list of friends' pictures they saved to Apple Photos, synced between their own devices
import Foundation
import MomentsCore
import SwiftData

/// The marks behind ``FriendSavedPicture``: which pictures in this person's
/// Apple Photos came from a chapter shared with friends. Kept apart from the
/// partner's binding list, which an app that meets a value it doesn't know
/// reads as empty.
///
/// Each picture is one entry with a key of its own that holds only its synced
/// ID in Apple Photos, no chapter and no person. Entries travel in the
/// person's own zone like their other choices. They are only ever added, so
/// two devices can't overwrite each other's.
enum FriendSavedPictures {
    static let keyPrefix = "moments.friends.savedPicture."

    /// What this device itself wrote into Apple Photos, known before Photos
    /// reports the new picture. A file of its own beside the partner's.
    static let writtenHere = PartnerPhotosWriteGuard(
        storageURL: PartnerPhotosWriteGuard.defaultStorageURL?
            .deletingLastPathComponent()
            .appending(path: "FriendPicturesWriteGuard.json", directoryHint: .notDirectory)
    )

    static func entryKey(cloudIdentifier: String) -> String? {
        let trimmed = cloudIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : keyPrefix + trimmed
    }

    static func isKey(_ key: String) -> Bool {
        key.hasPrefix(keyPrefix) && key.count > keyPrefix.count
    }

    /// The entry says everything with its key; its value never changes.
    static let entryValue = "1"

    /// Adds one picture to the list. The caller saves `context`.
    static func remember(cloudIdentifier: String, in context: ModelContext, at date: Date = .now) throws {
        guard let key = entryKey(cloudIdentifier: cloudIdentifier),
              let value = LibraryDecisions.encode(entryValue) else { return }
        let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
        guard existing == nil else { return }
        context.insert(LocalDecision(key: key, value: value, updatedAt: date))
    }

    /// The whole list, read once for a batch of pictures. It throws when the
    /// library can't be read: that is not an empty list.
    static func cloudIdentifiers(in context: ModelContext) throws -> Set<String> {
        let rows: [LocalDecision] = try context.fetch(FetchDescriptor<LocalDecision>())
        return Set(rows.map(\.key).filter(isKey).map { String($0.dropFirst(keyPrefix.count)) })
    }

    /// ``FriendSavedPicture/answer(savedOnThisDevice:fileNames:cloudIdentifier:markedCloudIdentifiers:)``
    /// with what this device wrote itself.
    static func answer(
        localIdentifier: String,
        fileNames: FriendSavedPicture.Known<[String]>,
        cloudIdentifier: FriendSavedPicture.Known<String>,
        markedCloudIdentifiers: Set<String>?,
        writtenHere: PartnerPhotosWriteGuard = FriendSavedPictures.writtenHere
    ) -> FriendSavedPicture.Answer {
        FriendSavedPicture.answer(
            savedOnThisDevice: writtenHere.contains(localIdentifier),
            fileNames: fileNames,
            cloudIdentifier: cloudIdentifier,
            markedCloudIdentifiers: markedCloudIdentifiers
        )
    }
}
