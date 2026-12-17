import Foundation
import SwiftData

/// Rows by id, a few hundred ids to a query, so a large change stays under
/// the store's limit on values in one query and reads only the rows it
/// names, never the whole table. All or nothing: when one query fails the
/// non-throwing forms return no rows at all, as the whole-table read they
/// replace did, so an undo never puts back half a change.
enum ChunkedFetch {
    static let chunkSize = 400

    static func items<S: Sequence>(withIDs ids: S, context: ModelContext) -> [MediaItem] where S.Element == String {
        (try? itemsOrThrow(withIDs: ids, context: context)) ?? []
    }

    /// `items(withIDs:context:)` for a caller that must know a query failed.
    static func itemsOrThrow<S: Sequence>(
        withIDs ids: S,
        propertiesToFetch: [PartialKeyPath<MediaItem>] = [],
        context: ModelContext
    ) throws -> [MediaItem] where S.Element == String {
        var found: [MediaItem] = []
        for chunk in chunks(ids) {
            let predicate: Predicate<MediaItem> = #Predicate<MediaItem> { item in
                chunk.contains(item.id)
            }
            var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
            if !propertiesToFetch.isEmpty {
                descriptor.propertiesToFetch = propertiesToFetch
            }
            found += try context.fetch(descriptor)
        }
        return found
    }

    /// Apple Photos rows by their Photos local identifier, in chunks, so a
    /// change event reads only the matching rows instead of the whole table.
    /// Pass `onlyPhotosSource: false` to include rebound own-zone synced rows.
    static func photosItemsOrThrow<S: Sequence>(
        withLocalIdentifiers localIdentifiers: S,
        onlyPhotosSource: Bool = true,
        propertiesToFetch: [PartialKeyPath<MediaItem>] = [],
        context: ModelContext
    ) throws -> [MediaItem] where S.Element == String {
        let photos = MediaSource.photos.rawValue
        var found: [MediaItem] = []
        for rawChunk in chunks(localIdentifiers) {
            let chunk: [String?] = rawChunk.map(Optional.some)
            let predicate: Predicate<MediaItem> = onlyPhotosSource
                ? #Predicate<MediaItem> { item in item.sourceRaw == photos && chunk.contains(item.photosLocalIdentifier) }
                : #Predicate<MediaItem> { item in chunk.contains(item.photosLocalIdentifier) }
            var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
            if !propertiesToFetch.isEmpty {
                descriptor.propertiesToFetch = propertiesToFetch
            }
            found += try context.fetch(descriptor)
        }
        return found
    }

    static func memberships<S: Sequence>(withIDs ids: S, context: ModelContext) -> [UserGroupItem] where S.Element == String {
        do {
            var found: [UserGroupItem] = []
            for chunk in chunks(ids) {
                found += try context.fetch(FetchDescriptor<UserGroupItem>(predicate: #Predicate { chunk.contains($0.id) }))
            }
            return found
        } catch {
            return []
        }
    }

    static func memberships<S: Sequence>(inGroups groupIDs: S, context: ModelContext) -> [UserGroupItem] where S.Element == String {
        do {
            var found: [UserGroupItem] = []
            for chunk in chunks(groupIDs) {
                found += try context.fetch(FetchDescriptor<UserGroupItem>(predicate: #Predicate { chunk.contains($0.groupID) }))
            }
            return found
        } catch {
            return []
        }
    }

    /// Distinct ids in groups of `chunkSize`.
    static func chunks<S: Sequence>(_ ids: S) -> [[String]] where S.Element == String {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        return stride(from: 0, to: unique.count, by: chunkSize).map { start in
            Array(unique[start..<min(start + chunkSize, unique.count)])
        }
    }
}
