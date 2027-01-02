// high-risk: sharing: saves partner-shared media into Apple Photos and tracks cross-device bindings
import AVFoundation
import CoreGraphics
import CoreLocation
import Foundation
import ImageIO
import MomentsCore
import Network
import Observation
import os
import Photos
import SwiftData
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Binding Model & Shard Codec (.own encrypted envelope, zero schema drift)

/// How a partner-shared `MediaItem` was linked to an asset in the receiver's
/// Apple Photos library.
enum PartnerAssetBindingOrigin: String, Codable, Equatable, Sendable {
    /// Moments wrote this partner-shared photo/video into Apple Photos and
    /// added the newly created asset to the flat `Moments` album.
    case savedByMoments
    /// The 5-Lock Anti-Burst Dedup Gate matched a pre-existing original (such
    /// as an AirDrop photo) already in Apple Photos and bound it silently
    /// without touching the user's albums (`3A`).
    case matchedExisting
}

/// Cross-device binding between a partner's `MediaItem.id` and the receiver's
/// own Apple Photos `PHCloudIdentifier`, synced strictly inside `moments-own`
/// via encrypted sharded `OwnPeopleGroup` envelopes (zero CloudKit schema drift).
struct PartnerAssetBinding: Codable, Equatable, Sendable {
    var mediaID: String
    var cloudIdentifier: String
    var origin: PartnerAssetBindingOrigin
    var mediaKindRaw: String
    var assetRevision: Int
    var updatedAt: Date

    init(
        mediaID: String,
        cloudIdentifier: String,
        origin: PartnerAssetBindingOrigin,
        mediaKindRaw: String,
        assetRevision: Int = 1,
        updatedAt: Date = .now
    ) {
        self.mediaID = mediaID
        self.cloudIdentifier = cloudIdentifier
        self.origin = origin
        self.mediaKindRaw = mediaKindRaw
        self.assetRevision = assetRevision
        self.updatedAt = SyncRecord.normalizedDate(updatedAt)
    }

    /// Deterministic merge across concurrent devices (Mac ↔ iPhone):
    /// higher `assetRevision` wins; on ties, newer `updatedAt` wins; on equal
    /// timestamps, a non-empty `cloudIdentifier` wins deterministically.
    static func merged(local: PartnerAssetBinding, incoming: PartnerAssetBinding) -> PartnerAssetBinding {
        if incoming.assetRevision != local.assetRevision {
            return incoming.assetRevision > local.assetRevision ? incoming : local
        }
        let localDate = SyncRecord.normalizedDate(local.updatedAt)
        let incomingDate = SyncRecord.normalizedDate(incoming.updatedAt)
        if localDate < incomingDate { return incoming }
        if incomingDate < localDate { return local }
        if local.cloudIdentifier.isEmpty && !incoming.cloudIdentifier.isEmpty {
            return incoming
        }
        if incoming.cloudIdentifier.isEmpty && !local.cloudIdentifier.isEmpty {
            return local
        }
        return incoming.cloudIdentifier < local.cloudIdentifier ? incoming : local
    }
}

enum PartnerAssetBindingShardCodec {
    static func encode(_ map: [String: PartnerAssetBinding]) -> String? {
        guard !map.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(map) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ raw: String?) -> [String: PartnerAssetBinding] {
        guard let data = raw?.data(using: .utf8), !data.isEmpty else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        if let decoded = try? decoder.decode([String: PartnerAssetBinding].self, from: data) {
            return decoded
        }
        return [:]
    }

    static func merge(
        local: [String: PartnerAssetBinding],
        incoming: [String: PartnerAssetBinding]
    ) -> [String: PartnerAssetBinding] {
        var result = local
        for (mediaID, remote) in incoming {
            if let existing = result[mediaID] {
                result[mediaID] = PartnerAssetBinding.merged(local: existing, incoming: remote)
            } else {
                result[mediaID] = remote
            }
        }
        return result
    }
}

// MARK: - Thread-Safe Echo-Prevention Write Guard

/// Synchronous, thread-safe registry of Apple Photos `localIdentifier`s
/// written by Moments for partner-shared media.
///
/// Every placeholder `localIdentifier` is registered *inside*
/// `PHPhotoLibrary.shared().performChanges` before the block returns, so
/// `PHPhotoLibraryChangeObserver` callbacks firing 50 ms later in Mac
/// `PhotosImportController` / `PhotosImporter` and iPhone `RecentPhotosBridge`
/// never echo-reimport a partner's photo as the user's own photo.
final class PartnerPhotosWriteGuard: Sendable {
    static let shared = PartnerPhotosWriteGuard(storageURL: PartnerPhotosWriteGuard.defaultStorageURL)

    private struct State {
        var writtenLocalIdentifiers: Set<String> = []
        /// In memory, not on disk yet.
        var unsaved: Set<String> = []
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let file: GrowingListFile<[String], String>?

    nonisolated static var defaultStorageURL: URL? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-MomentsUITesting")
            || arguments.contains("-MomentsUITestStoreDirectory")
            || UnitTestHostDelegate.isUnitTestHost {
            return nil
        }
        #endif
        return MomentsPersistence.defaultStoreFolder()
            .appending(path: "PartnerPhotosWriteGuard.json", directoryHint: .notDirectory)
    }

    init(storageURL: URL? = nil) {
        file = storageURL.map { GrowingListFile(listURL: $0, prepare: { SharedPreviewFiles.excludeFromBackup($0) }) }
        var initial = Set<String>()
        if let loaded = file?.load() {
            initial = Set(((loaded.list ?? []) + loaded.changes).filter { !$0.isEmpty })
        }
        self.lock = OSAllocatedUnfairLock(initialState: State(writtenLocalIdentifiers: initial))
    }

    /// Records newly created `PHObjectPlaceholder.localIdentifier`s. They are
    /// on disk when this returns, so call it before `performChanges` completes.
    func register(_ localIdentifier: String) {
        register(CollectionOfOne(localIdentifier))
    }

    func register(_ localIdentifiers: some Sequence<String>) {
        let cleaned: [String] = localIdentifiers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        lock.withLock { state in
            for identifier in cleaned where state.writtenLocalIdentifiers.insert(identifier).inserted {
                state.unsaved.insert(identifier)
            }
        }
        saveChanges()
    }

    /// Writes what is not on disk yet. False when the disk refused; the next
    /// call tries again.
    @discardableResult
    func saveChanges() -> Bool {
        guard let file else { return true }
        do {
            try file.save(
                take: {
                    lock.withLock { state -> [String] in
                        defer { state.unsaved.removeAll() }
                        return state.unsaved.sorted()
                    }
                },
                putBack: { rows in lock.withLock { $0.unsaved.formUnion(rows) } },
                whole: { lock.withLock { $0.writtenLocalIdentifiers.sorted() } }
            )
            return true
        } catch {
            MomentsLog.error(.sharing, "partner-write-guard-save-failed", error: error)
            return false
        }
    }

    /// True when everything is on disk and the disk takes another batch.
    /// Asked before Photos gets a batch, since a change block can't be undone.
    func isReadyForABatch() -> Bool {
        guard saveChanges() else { return false }
        do {
            try file?.proveRoom()
            return true
        } catch {
            MomentsLog.error(.sharing, "partner-write-guard-no-room", error: error)
            return false
        }
    }

    /// Bytes written to disk by this instance, for tests that measure it.
    var bytesWritten: Int { file?.bytesWritten ?? 0 }

    func contains(_ localIdentifier: String) -> Bool {
        guard !localIdentifier.isEmpty else { return false }
        return lock.withLock { $0.writtenLocalIdentifiers.contains(localIdentifier) }
    }

    /// True when `localIdentifier` (or its `cloudIdentifier`) belongs to a
    /// partner photo saved into Apple Photos by Moments on this device or the
    /// user's other device, so import/Recent pipelines must never echo-import
    /// it as the user's own photo. Pre-existing `.matchedExisting` AirDrop
    /// originals return `false` so the user's own photos are never hidden.
    func shouldSkipImportEcho(
        localIdentifier: String,
        cloudIdentifier: String? = nil,
        bindingStore: PartnerAssetBindingStore = .shared
    ) -> Bool {
        if contains(localIdentifier) { return true }
        if bindingStore.isSavedByMoments(localIdentifier: localIdentifier) { return true }
        if let cloudIdentifier, !cloudIdentifier.isEmpty,
           bindingStore.isSavedByMoments(cloudIdentifier: cloudIdentifier) {
            return true
        }
        return false
    }

    /// Test-only helper to clear entries in isolated instances.
    func clearForTesting() {
        lock.withLock { $0 = State() }
        file?.removeFiles()
    }
}

// MARK: - O(1) Partner Asset Binding Store (Memory + Local Device Cache + .own Shards)

/// Maintains O(1) in-memory lookups from `mediaID -> localIdentifier` for
/// `ThumbnailSource` and `PhoneThumbnails`, device-local persistence of local
/// PhotoKit identifiers & pending cloud-ID promotions, and `.own` sharded
/// `LocalDecision` persistence so Mac and iPhone share `PHCloudIdentifier`
/// bindings with zero CloudKit schema drift.
final class PartnerAssetBindingStore: Sendable {
    static let shared = PartnerAssetBindingStore(localCacheURL: PartnerAssetBindingStore.defaultLocalCacheURL)

    /// Grace period during which a second device waits for Apple iCloud Photos
    /// to download a partner photo already written on the first device, rather
    /// than writing a duplicate copy.
    static let awaitingICloudGraceInterval: TimeInterval = 24 * 60 * 60

    private struct LocalDeviceCachePayload: Codable {
        var localIDByMediaID: [String: String] = [:]
        var pendingCloudIDPromotion: [String: String] = [:]
        var awaitingICloudPhotosSince: [String: Date] = [:]
        var albumLocalIdentifier: String?
    }

    /// Everything this device knows about one photo now, or, without a
    /// `mediaID`, the album. What is missing is no longer known.
    private struct LocalRow: Codable {
        var mediaID: String?
        var localID: String?
        var pendingLocalID: String?
        var awaitingSince: Date?
        var albumLocalIdentifier: String?
    }

    private struct State {
        var bindingsByMediaID: [String: PartnerAssetBinding] = [:]
        var cloudIDToMediaID: [String: String] = [:]
        var localIDByMediaID: [String: String] = [:]
        var mediaIDByLocalID: [String: String] = [:]
        var pendingCloudIDPromotion: [String: String] = [:]
        var awaitingICloudPhotosSince: [String: Date] = [:]
        var albumLocalIdentifier: String?
        var albumCloudIdentifier: String?
        /// Photos whose row changed and is not on disk yet.
        var unsavedMediaIDs: Set<String> = []
        var albumIsUnsaved = false
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let file: GrowingListFile<LocalDeviceCachePayload, LocalRow>?

    nonisolated static var defaultLocalCacheURL: URL? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-MomentsUITesting")
            || arguments.contains("-MomentsUITestStoreDirectory")
            || UnitTestHostDelegate.isUnitTestHost {
            return nil
        }
        #endif
        return MomentsPersistence.defaultStoreFolder()
            .appending(path: "PartnerAssetLocalBindings.json", directoryHint: .notDirectory)
    }

    init(localCacheURL: URL? = nil) {
        file = localCacheURL.map { GrowingListFile(listURL: $0, prepare: { SharedPreviewFiles.excludeFromBackup($0) }) }
        var state = State()
        if let loaded = file?.load() {
            var payload = loaded.list ?? LocalDeviceCachePayload()
            for row in loaded.changes {
                if let mediaID = row.mediaID {
                    payload.localIDByMediaID[mediaID] = row.localID
                    payload.pendingCloudIDPromotion[mediaID] = row.pendingLocalID
                    payload.awaitingICloudPhotosSince[mediaID] = row.awaitingSince
                } else {
                    payload.albumLocalIdentifier = row.albumLocalIdentifier
                }
            }
            state.localIDByMediaID = payload.localIDByMediaID
            for (mediaID, localID) in payload.localIDByMediaID where !localID.isEmpty {
                state.mediaIDByLocalID[localID] = mediaID
            }
            state.pendingCloudIDPromotion = payload.pendingCloudIDPromotion
            state.awaitingICloudPhotosSince = payload.awaitingICloudPhotosSince
            state.albumLocalIdentifier = payload.albumLocalIdentifier
        }
        self.lock = OSAllocatedUnfairLock(initialState: state)
    }

    /// Writes the rows that are not on disk yet. False when the disk refused;
    /// the next call tries again. The methods below that take `save: false`
    /// leave this to their caller, who changes many photos at once.
    @discardableResult
    func saveChanges() -> Bool {
        guard let file else { return true }
        do {
            try file.save(
                take: {
                    lock.withLock { state -> [LocalRow] in
                        var rows: [LocalRow] = state.unsavedMediaIDs.map { mediaID in
                            LocalRow(
                                mediaID: mediaID,
                                localID: state.localIDByMediaID[mediaID],
                                pendingLocalID: state.pendingCloudIDPromotion[mediaID],
                                awaitingSince: state.awaitingICloudPhotosSince[mediaID]
                            )
                        }
                        if state.albumIsUnsaved {
                            rows.append(LocalRow(albumLocalIdentifier: state.albumLocalIdentifier))
                        }
                        state.unsavedMediaIDs.removeAll()
                        state.albumIsUnsaved = false
                        return rows
                    }
                },
                putBack: { rows in
                    lock.withLock { state in
                        for row in rows {
                            if let mediaID = row.mediaID {
                                state.unsavedMediaIDs.insert(mediaID)
                            } else {
                                state.albumIsUnsaved = true
                            }
                        }
                    }
                },
                whole: {
                    lock.withLock { state in
                        LocalDeviceCachePayload(
                            localIDByMediaID: state.localIDByMediaID,
                            pendingCloudIDPromotion: state.pendingCloudIDPromotion,
                            awaitingICloudPhotosSince: state.awaitingICloudPhotosSince,
                            albumLocalIdentifier: state.albumLocalIdentifier
                        )
                    }
                }
            )
            return true
        } catch {
            MomentsLog.error(.sharing, "partner-binding-local-cache-save-failed", error: error)
            return false
        }
    }

    /// Bytes written to disk by this instance, for tests that measure it.
    var bytesWritten: Int { file?.bytesWritten ?? 0 }

    // MARK: O(1) Lookups

    func localIdentifier(for mediaID: String) -> String? {
        guard !mediaID.isEmpty else { return nil }
        return lock.withLock { $0.localIDByMediaID[mediaID] }
    }

    func binding(for mediaID: String) -> PartnerAssetBinding? {
        guard !mediaID.isEmpty else { return nil }
        return lock.withLock { $0.bindingsByMediaID[mediaID] }
    }

    func mediaID(forLocalIdentifier localID: String) -> String? {
        guard !localID.isEmpty else { return nil }
        return lock.withLock { $0.mediaIDByLocalID[localID] }
    }

    func isBoundLocalIdentifier(_ localID: String) -> Bool {
        mediaID(forLocalIdentifier: localID) != nil
    }

    func isSavedByMoments(localIdentifier localID: String) -> Bool {
        guard !localID.isEmpty else { return false }
        return lock.withLock { state in
            guard let mediaID = state.mediaIDByLocalID[localID],
                  let binding = state.bindingsByMediaID[mediaID] else {
                return false
            }
            return binding.origin == .savedByMoments
        }
    }

    func isSavedByMoments(cloudIdentifier cloudID: String) -> Bool {
        guard !cloudID.isEmpty else { return false }
        return lock.withLock { state in
            guard let mediaID = state.cloudIDToMediaID[cloudID],
                  let binding = state.bindingsByMediaID[mediaID] else {
                return false
            }
            return binding.origin == .savedByMoments
        }
    }

    func allBindings() -> [String: PartnerAssetBinding] {
        lock.withLock { $0.bindingsByMediaID }
    }

    func savedBindingCount() -> Int {
        lock.withLock { state in
            Set(state.bindingsByMediaID.keys).union(state.localIDByMediaID.keys).count
        }
    }

    // MARK: Album Identifiers

    func albumLocalIdentifier() -> String? {
        lock.withLock { $0.albumLocalIdentifier }
    }

    func setAlbumLocalIdentifier(_ localID: String?) {
        let cleaned = localID?.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { state in
            guard state.albumLocalIdentifier != cleaned else { return }
            state.albumLocalIdentifier = cleaned
            state.albumIsUnsaved = true
        }
        saveChanges()
    }

    func albumCloudIdentifier() -> String? {
        lock.withLock { $0.albumCloudIdentifier }
    }

    func setAlbumCloudIdentifier(_ cloudID: String?) {
        let cleaned = cloudID?.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { state in
            state.albumCloudIdentifier = (cleaned?.isEmpty == false) ? cleaned : nil
        }
    }

    // MARK: Awaiting iCloud Photos Grace Window & Pending CloudID Promotions

    func isAwaitingICloudPhotos(mediaID: String, now: Date = .now) -> Bool {
        lock.withLock { state in
            guard let since = state.awaitingICloudPhotosSince[mediaID] else { return false }
            return now.timeIntervalSince(since) < Self.awaitingICloudGraceInterval
        }
    }

    func markAwaitingICloudPhotos(mediaID: String, at date: Date = .now, save: Bool = true) {
        lock.withLock { state in
            guard state.awaitingICloudPhotosSince[mediaID] == nil else { return }
            state.awaitingICloudPhotosSince[mediaID] = date
            state.unsavedMediaIDs.insert(mediaID)
        }
        if save { saveChanges() }
    }

    func clearAwaitingICloudPhotos(mediaID: String) {
        lock.withLock { state in
            guard state.awaitingICloudPhotosSince.removeValue(forKey: mediaID) != nil else { return }
            state.unsavedMediaIDs.insert(mediaID)
        }
        saveChanges()
    }

    func awaitingICloudMediaIDs(now: Date = .now) -> [String] {
        lock.withLock { state in
            state.awaitingICloudPhotosSince.compactMap { mediaID, since in
                now.timeIntervalSince(since) < Self.awaitingICloudGraceInterval ? mediaID : nil
            }.sorted()
        }
    }

    func pendingCloudIDPromotions() -> [String: String] {
        lock.withLock { $0.pendingCloudIDPromotion }
    }

    func markPendingCloudIDPromotion(mediaID: String, localIdentifier: String, save: Bool = true) {
        lock.withLock { state in
            guard state.pendingCloudIDPromotion[mediaID] != localIdentifier else { return }
            state.pendingCloudIDPromotion[mediaID] = localIdentifier
            state.unsavedMediaIDs.insert(mediaID)
        }
        if save { saveChanges() }
    }

    func clearPendingCloudIDPromotion(mediaID: String, save: Bool = true) {
        lock.withLock { state in
            guard state.pendingCloudIDPromotion.removeValue(forKey: mediaID) != nil else { return }
            state.unsavedMediaIDs.insert(mediaID)
        }
        if save { saveChanges() }
    }

    // MARK: Local & Synced Binding Updates

    func setLocalIdentifier(_ localID: String?, forMediaID mediaID: String, save: Bool = true) {
        let cleaned = localID?.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { state in
            let old = state.localIDByMediaID[mediaID]
            let wasAwaiting = state.awaitingICloudPhotosSince[mediaID] != nil
            if let old { state.mediaIDByLocalID.removeValue(forKey: old) }
            if let cleaned, !cleaned.isEmpty {
                state.localIDByMediaID[mediaID] = cleaned
                state.mediaIDByLocalID[cleaned] = mediaID
                state.awaitingICloudPhotosSince.removeValue(forKey: mediaID)
            } else {
                state.localIDByMediaID.removeValue(forKey: mediaID)
            }
            guard state.localIDByMediaID[mediaID] != old
                || wasAwaiting != (state.awaitingICloudPhotosSince[mediaID] != nil) else { return }
            state.unsavedMediaIDs.insert(mediaID)
        }
        if save { saveChanges() }
    }

    /// Merges synced `.own` shard entries into the in-memory index.
    func ingestSyncedBindings(_ incoming: [String: PartnerAssetBinding]) {
        guard !incoming.isEmpty else { return }
        lock.withLock { state in
            for (mediaID, binding) in incoming {
                let merged: PartnerAssetBinding
                if let existing = state.bindingsByMediaID[mediaID] {
                    merged = PartnerAssetBinding.merged(local: existing, incoming: binding)
                } else {
                    merged = binding
                }
                state.bindingsByMediaID[mediaID] = merged
                if !merged.cloudIdentifier.isEmpty {
                    state.cloudIDToMediaID[merged.cloudIdentifier] = mediaID
                }
            }
        }
    }

    /// Hydrates in-memory bindings and synced `Moments` album cloud ID from
    /// SwiftData `LocalDecision` rows (called on startup / configure).
    func hydrate(from context: ModelContext) {
        let rows: [LocalDecision] = (try? context.fetch(FetchDescriptor<LocalDecision>())) ?? []
        var loaded: [String: PartnerAssetBinding] = [:]
        var albumCloudID: String?
        for row in rows {
            if row.key.hasPrefix(CrossDeviceSyncKeys.partnerAssetBindingShardPrefix),
               let raw = LibraryDecisions.decode(row.value) as? String {
                let shard = PartnerAssetBindingShardCodec.decode(raw)
                loaded = PartnerAssetBindingShardCodec.merge(local: loaded, incoming: shard)
            } else if row.key == CrossDeviceSyncKeys.partnerMomentsAlbumCloudIDKey,
                      let raw = LibraryDecisions.decode(row.value) as? String,
                      !raw.isEmpty {
                albumCloudID = raw
            }
        }
        ingestSyncedBindings(loaded)
        if let albumCloudID {
            setAlbumCloudIdentifier(albumCloudID)
        }
    }

    /// Records a local + synced binding in memory, device cache, write guard
    /// (for `.savedByMoments`), and the sharded `.own` `LocalDecision` row in
    /// `context` (or `LibraryDecisions.shared` when `context` is nil).
    ///
    /// With `save: false` nothing is written here and the photo counts as
    /// pending: the caller first saves `context`, then clears the mark and
    /// calls ``saveChanges()``. The other way round, a crash in between would
    /// lose the synced binding with nothing left to make it again.
    func recordBinding(
        _ binding: PartnerAssetBinding,
        localIdentifier: String?,
        writeGuard: PartnerPhotosWriteGuard = .shared,
        in context: ModelContext? = nil,
        save: Bool = true
    ) throws {
        defer { if save { saveChanges() } }
        if binding.origin == .savedByMoments, let localIdentifier, !localIdentifier.isEmpty {
            writeGuard.register(localIdentifier)
        }
        ingestSyncedBindings([binding.mediaID: binding])
        if let localIdentifier, !localIdentifier.isEmpty {
            setLocalIdentifier(localIdentifier, forMediaID: binding.mediaID, save: false)
            if !save || binding.cloudIdentifier.isEmpty {
                markPendingCloudIDPromotion(mediaID: binding.mediaID, localIdentifier: localIdentifier, save: false)
            }
        }
        if !binding.cloudIdentifier.isEmpty {
            if save { clearPendingCloudIDPromotion(mediaID: binding.mediaID, save: false) }
            if let context {
                try Self.upsertSyncedBinding(binding, in: context)
            } else {
                Self.upsertSyncedBindingInLibraryDecisions(binding)
            }
        }
    }

    func evictInMemory(mediaIDs: Set<String>) {
        guard !mediaIDs.isEmpty else { return }
        lock.withLock { state in
            for mediaID in mediaIDs {
                if let existing = state.bindingsByMediaID.removeValue(forKey: mediaID),
                   !existing.cloudIdentifier.isEmpty,
                   state.cloudIDToMediaID[existing.cloudIdentifier] == mediaID {
                    state.cloudIDToMediaID.removeValue(forKey: existing.cloudIdentifier)
                }
                let localID = state.localIDByMediaID.removeValue(forKey: mediaID)
                if let localID { state.mediaIDByLocalID.removeValue(forKey: localID) }
                let pending = state.pendingCloudIDPromotion.removeValue(forKey: mediaID)
                let awaiting = state.awaitingICloudPhotosSince.removeValue(forKey: mediaID)
                if localID != nil || pending != nil || awaiting != nil {
                    state.unsavedMediaIDs.insert(mediaID)
                }
            }
        }
        saveChanges()
    }

    func clearForTesting() {
        lock.withLock { state in
            state = State()
        }
        file?.removeFiles()
    }

    // MARK: SwiftData LocalDecision Shard Helpers

    static func upsertSyncedBinding(_ binding: PartnerAssetBinding, in context: ModelContext) throws {
        guard !binding.mediaID.isEmpty, !binding.cloudIdentifier.isEmpty else { return }
        let shardKey = CrossDeviceSyncKeys.partnerAssetBindingShardKey(forMediaID: binding.mediaID)
        let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == shardKey }, in: context)
        var map: [String: PartnerAssetBinding] = existing
            .flatMap { LibraryDecisions.decode($0.value) as? String }
            .map(PartnerAssetBindingShardCodec.decode) ?? [:]
        let merged: PartnerAssetBinding
        if let current = map[binding.mediaID] {
            merged = PartnerAssetBinding.merged(local: current, incoming: binding)
            guard merged != current else { return }
        } else {
            merged = binding
        }
        map[binding.mediaID] = merged
        guard let encoded = PartnerAssetBindingShardCodec.encode(map),
              let data = LibraryDecisions.encode(encoded) else { return }
        if let existing {
            existing.value = data
            existing.updatedAt = merged.updatedAt
        } else {
            context.insert(LocalDecision(key: shardKey, value: data, updatedAt: merged.updatedAt))
        }
    }

    static func upsertSyncedBindingInLibraryDecisions(_ binding: PartnerAssetBinding) {
        guard !binding.mediaID.isEmpty, !binding.cloudIdentifier.isEmpty else { return }
        let shardKey = CrossDeviceSyncKeys.partnerAssetBindingShardKey(forMediaID: binding.mediaID)
        var map = PartnerAssetBindingShardCodec.decode(LibraryDecisions.shared.string(forKey: shardKey))
        if let current = map[binding.mediaID] {
            let merged = PartnerAssetBinding.merged(local: current, incoming: binding)
            guard merged != current else { return }
            map[binding.mediaID] = merged
        } else {
            map[binding.mediaID] = binding
        }
        if let encoded = PartnerAssetBindingShardCodec.encode(map) {
            LibraryDecisions.shared.set(encoded, forKey: shardKey)
        }
    }

    /// Removes partner bindings from `.own` shards when a partner item is
    /// unshared or the user leaves the share. Never touches Apple Photos.
    static func removeBindings(forMediaIDs mediaIDs: Set<String>, in context: ModelContext) throws {
        guard !mediaIDs.isEmpty else { return }
        let grouped = Dictionary(grouping: mediaIDs) { CrossDeviceSyncKeys.partnerAssetBindingShardKey(forMediaID: $0) }
        for (shardKey, ids) in grouped {
            guard let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == shardKey }, in: context),
                  let raw = LibraryDecisions.decode(existing.value) as? String else { continue }
            var map = PartnerAssetBindingShardCodec.decode(raw)
            var changed = false
            for id in ids where map.removeValue(forKey: id) != nil {
                changed = true
            }
            guard changed else { continue }
            if map.isEmpty {
                context.delete(existing)
            } else if let encoded = PartnerAssetBindingShardCodec.encode(map),
                      let data = LibraryDecisions.encode(encoded) {
                existing.value = data
                existing.updatedAt = .now
            }
        }
    }

    static func saveAlbumCloudIdentifier(_ cloudID: String, in context: ModelContext?) throws {
        let cleaned = cloudID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let key = CrossDeviceSyncKeys.partnerMomentsAlbumCloudIDKey
        if let context {
            let existing = try SyncModelCoding.find(LocalDecision.self, #Predicate { $0.key == key }, in: context)
            guard let data = LibraryDecisions.encode(cleaned) else { return }
            if let existing {
                existing.value = data
                existing.updatedAt = .now
            } else {
                context.insert(LocalDecision(key: key, value: data, updatedAt: .now))
            }
        } else {
            LibraryDecisions.shared.set(cleaned, forKey: key)
        }
    }
}

// MARK: - Single-Flight Single Flat "Moments" Album Resolver

/// Abstraction over Apple Photos album lookup/creation for deterministic tests.
protocol PartnerPhotosAlbumClient: Sendable {
    func albumExists(localIdentifier: String) async -> Bool
    func resolveAlbumLocalIdentifier(cloudIdentifier: String) async -> String?
    func findAlbumLocalIdentifier(titled title: String) async -> String?
    func createAlbum(titled title: String) async throws -> String
    func cloudIdentifier(forAlbumLocalIdentifier localIdentifier: String) async -> String?
}

struct LivePartnerPhotosAlbumClient: PartnerPhotosAlbumClient {
    func albumExists(localIdentifier: String) async -> Bool {
        guard PhotoKitAccess.isEnabled, !localIdentifier.isEmpty else { return false }
        let fetched = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [localIdentifier], options: nil)
        return fetched.firstObject != nil
    }

    func resolveAlbumLocalIdentifier(cloudIdentifier: String) async -> String? {
        guard PhotoKitAccess.isEnabled, !cloudIdentifier.isEmpty else { return nil }
        let cloud = PHCloudIdentifier(stringValue: cloudIdentifier)
        let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: [cloud])
        guard case .success(let localID)? = mappings[cloud] else { return nil }
        return await albumExists(localIdentifier: localID) ? localID : nil
    }

    func findAlbumLocalIdentifier(titled title: String) async -> String? {
        guard PhotoKitAccess.isEnabled else { return nil }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localizedTitle == %@", title)
        let fetched = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
        return fetched.firstObject?.localIdentifier
    }

    func createAlbum(titled title: String) async throws -> String {
        guard PhotoKitAccess.isEnabled else { throw PhotosImportError.permissionDenied(.denied) }
        let createdID = OSAllocatedUnfairLock<String?>(initialState: nil)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            createdID.withLock { $0 = request.placeholderForCreatedAssetCollection.localIdentifier }
        }
        guard let localID = createdID.withLock({ $0 }), !localID.isEmpty else {
            throw NSError(domain: "Moments.PartnerPhotos", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create Moments album"])
        }
        return localID
    }

    func cloudIdentifier(forAlbumLocalIdentifier localIdentifier: String) async -> String? {
        guard PhotoKitAccess.isEnabled, !localIdentifier.isEmpty else { return nil }
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [localIdentifier])
        if case .success(let cloudID)? = mappings[localIdentifier] {
            return cloudID.stringValue
        }
        return nil
    }
}

/// Serializes creation and resolution of the single flat `"Moments"` album so
/// concurrent batches or Mac + iPhone syncing via iCloud never create two
/// `"Moments"` albums.
actor MomentsAlbumResolver {
    static let albumTitle = "Moments"

    private let client: any PartnerPhotosAlbumClient
    private let store: PartnerAssetBindingStore
    private let onSyncedAlbumCloudID: (@Sendable (String) -> Void)?

    init(
        client: any PartnerPhotosAlbumClient = LivePartnerPhotosAlbumClient(),
        store: PartnerAssetBindingStore = .shared,
        onSyncedAlbumCloudID: (@Sendable (String) -> Void)? = nil
    ) {
        self.client = client
        self.store = store
        self.onSyncedAlbumCloudID = onSyncedAlbumCloudID
    }

    /// Resolves the single flat `"Moments"` album in order:
    /// 1. Cached `albumLocalIdentifier`
    /// 2. Synced `albumCloudIdentifier` (`moments-own`)
    /// 3. Existing regular album named `"Moments"`
    /// 4. Single-flight creation of `"Moments"` (promoted to `albumCloudIdentifier`)
    func resolveOrCreateAlbumLocalIdentifier() async throws -> String {
        if let cached = store.albumLocalIdentifier(), await client.albumExists(localIdentifier: cached) {
            await promoteCloudIDIfMissing(for: cached)
            return cached
        }
        if let cloudID = store.albumCloudIdentifier(),
           let resolved = await client.resolveAlbumLocalIdentifier(cloudIdentifier: cloudID) {
            store.setAlbumLocalIdentifier(resolved)
            return resolved
        }
        if let existing = await client.findAlbumLocalIdentifier(titled: Self.albumTitle) {
            store.setAlbumLocalIdentifier(existing)
            await promoteCloudIDIfMissing(for: existing)
            return existing
        }
        let created = try await client.createAlbum(titled: Self.albumTitle)
        store.setAlbumLocalIdentifier(created)
        await promoteCloudIDIfMissing(for: created)
        return created
    }

    private func promoteCloudIDIfMissing(for localID: String) async {
        guard store.albumCloudIdentifier() == nil,
              let cloudID = await client.cloudIdentifier(forAlbumLocalIdentifier: localID),
              !cloudID.isEmpty else { return }
        store.setAlbumCloudIdentifier(cloudID)
        if let onSyncedAlbumCloudID {
            onSyncedAlbumCloudID(cloudID)
        } else {
            try? PartnerAssetBindingStore.saveAlbumCloudIdentifier(cloudID, in: nil)
        }
    }
}

// MARK: - 5-Lock Anti-Burst-False-Positive Dedup Gate ("When in doubt, save")

/// Metadata for one partner-shared item entering the 5-Lock Dedup Gate.
struct PartnerMediaDescriptor: Sendable {
    let mediaID: String
    let kind: MediaKind
    let captureDate: Date?
    let latitude: Double?
    let longitude: Double?
    let width: Int
    let height: Int
    let duration: Double?
    let perceptualHash: String?
    let localTimeZoneOffsetMinutes: Int?
    let timeZoneIdentifier: String?
    let isLivePhoto: Bool

    init(
        mediaID: String,
        kind: MediaKind = .photo,
        captureDate: Date?,
        latitude: Double? = nil,
        longitude: Double? = nil,
        width: Int,
        height: Int,
        duration: Double? = nil,
        perceptualHash: String? = nil,
        localTimeZoneOffsetMinutes: Int? = nil,
        timeZoneIdentifier: String? = nil,
        isLivePhoto: Bool = false
    ) {
        self.mediaID = mediaID
        self.kind = kind
        self.captureDate = captureDate
        self.latitude = latitude
        self.longitude = longitude
        self.width = width
        self.height = height
        self.duration = duration
        self.perceptualHash = perceptualHash
        self.localTimeZoneOffsetMinutes = localTimeZoneOffsetMinutes
        self.timeZoneIdentifier = timeZoneIdentifier
        self.isLivePhoto = isLivePhoto
    }

    init(item: MediaItem) {
        self.mediaID = item.id
        self.kind = item.kind
        self.captureDate = item.effectiveCaptureDate
        self.latitude = item.latitude
        self.longitude = item.longitude
        self.width = item.width
        self.height = item.height
        self.duration = item.duration
        self.perceptualHash = item.perceptualHash
        self.localTimeZoneOffsetMinutes = item.localTimeZoneOffsetMinutes
        self.timeZoneIdentifier = item.timeZoneIdentifier
        let hasLiveSubtype = item.photosMediaSubtypesRaw.map { PhotosMediaSubtypes(rawValue: $0).contains(.live) } ?? false
        self.isLivePhoto = item.kind == .photo && hasLiveSubtype
    }
}

/// Candidate local Apple Photos asset returned by Lock 1.
struct LocalPhotoCandidate: Equatable, Sendable {
    let localIdentifier: String
    let cloudIdentifier: String?
    let kind: MediaKind
    let creationDate: Date?
    let latitude: Double?
    let longitude: Double?
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: Double?
}

/// Result of Lock 5 (`256×256` sRGB illumination-aligned global L1/RMSE +
/// `16×16` grid max-tile L1).
struct PixelComparisonMetrics: Equatable, Sendable {
    let globalL1: Double
    let globalRMSE: Double
    let maxTileL1: Double

    func passes(strictPixelGate: Bool) -> Bool {
        let maxGlobalL1 = strictPixelGate ? 0.014 : 0.018
        let maxRMSE = 0.028
        let maxLocalTileL1 = strictPixelGate ? 0.035 : 0.045
        return globalL1 <= maxGlobalL1 && globalRMSE <= maxRMSE && maxTileL1 <= maxLocalTileL1
    }
}

enum PartnerDedupDecision: Equatable, Sendable {
    case matchedExisting(localIdentifier: String, cloudIdentifier: String?)
    case saveNew(reason: String)
}

/// Abstraction over local Apple Photos candidate queries & offline pixel
/// fetches for the 5-Lock Dedup Gate (enables deterministic unit tests).
protocol PartnerPhotosDedupBackend: Sendable {
    func fetchCandidates(kind: MediaKind, around date: Date, windowSeconds: TimeInterval) async -> [LocalPhotoCandidate]
    func offlineCGImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize) async -> CGImage?
    func offlineVideoFrames(forLocalIdentifier localIdentifier: String, fractions: [Double]) async -> [CGImage]?
}

struct LivePartnerPhotosDedupBackend: PartnerPhotosDedupBackend {
    func fetchCandidates(kind: MediaKind, around date: Date, windowSeconds: TimeInterval) async -> [LocalPhotoCandidate] {
        guard PhotoKitAccess.isEnabled else { return [] }
        let expectedType: PHAssetMediaType = kind == .video ? .video : .image
        let start = date.addingTimeInterval(-windowSeconds) as NSDate
        let end = date.addingTimeInterval(windowSeconds) as NSDate
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "mediaType == %d AND creationDate >= %@ AND creationDate <= %@",
            expectedType.rawValue,
            start,
            end
        )
        let fetched = PHAsset.fetchAssets(with: options)
        var candidates: [LocalPhotoCandidate] = []
        candidates.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            candidates.append(LocalPhotoCandidate(
                localIdentifier: asset.localIdentifier,
                cloudIdentifier: nil,
                kind: asset.mediaType == .video ? .video : .photo,
                creationDate: asset.creationDate,
                latitude: asset.location?.coordinate.latitude,
                longitude: asset.location?.coordinate.longitude,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                duration: asset.mediaType == .video ? asset.duration : nil
            ))
        }
        return candidates
    }

    func offlineCGImage(forLocalIdentifier localIdentifier: String, targetSize: CGSize) async -> CGImage? {
        guard let asset = PhotoKitAccess.asset(for: localIdentifier) else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = false
        options.isSynchronous = false
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if degraded { return }
                let shouldResume = resumed.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                #if os(macOS)
                let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                #else
                let cg = image?.cgImage
                #endif
                continuation.resume(returning: cg)
            }
        }
    }

    func offlineVideoFrames(forLocalIdentifier localIdentifier: String, fractions: [Double]) async -> [CGImage]? {
        guard let asset = PhotoKitAccess.asset(for: localIdentifier), asset.mediaType == .video else { return nil }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        let avAsset: AVAsset? = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { av, _, _ in
                let shouldResume = resumed.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(returning: av)
            }
        }
        guard let avAsset else { return nil }
        return await PartnerPhotosDedupMatcher.extractVideoFrames(from: avAsset, fractions: fractions)
    }
}

/// Five-lock serial deduplication engine before writing a partner photo/video
/// into Apple Photos. Enforces "When in doubt, save — zero lost burst frames":
/// any missing metadata, unavailable offline pixels, or borderline residual
/// falls through to `.saveNew`.
enum PartnerPhotosDedupMatcher {
    static let lock1WindowSeconds: TimeInterval = 5.0
    static let subsecondTolerance: TimeInterval = 0.05
    static let wholeSecondTolerance: TimeInterval = 1.0
    static let maxGPSDistanceMeters: Double = 50.0
    static let maxAspectRatioDelta: Double = 0.005
    static let maxVideoDurationDelta: TimeInterval = 0.25
    static let maxDHashHammingDistance = 4
    static let comparisonSide = 256
    static let tileGridCount = 16
    static let videoSampleFractions: [Double] = [0.15, 0.50, 0.85]

    /// Evaluates Locks 1 through 5 for a photo/Live Photo.
    static func evaluatePhoto(
        item: PartnerMediaDescriptor,
        referenceImage: CGImage?,
        backend: any PartnerPhotosDedupBackend
    ) async -> PartnerDedupDecision {
        guard let captureDate = item.captureDate else {
            return .saveNew(reason: "missing-capture-date")
        }
        guard let referenceImage else {
            return .saveNew(reason: "missing-reference-image")
        }
        // Lock 1: indexed PhotoKit date/type pre-filter (±5s)
        let candidates = await backend.fetchCandidates(
            kind: .photo,
            around: captureDate,
            windowSeconds: lock1WindowSeconds
        )
        guard !candidates.isEmpty else {
            return .saveNew(reason: "no-lock1-candidates")
        }

        let itemHash: String? = {
            if let existing = item.perceptualHash, existing.count == 16 { return existing }
            return PerceptualHash.dHash(referenceImage)
        }()

        for candidate in candidates {
            // Lock 2: sub-second timestamp & GPS lock
            let lock2 = passesLock2(item: item, candidate: candidate)
            guard lock2.passed else { continue }
            // Lock 3: aspect ratio & resolution floor
            guard passesLock3(item: item, candidate: candidate) else { continue }
            // Fetch offline local candidate pixels (never triggers iCloud download)
            let requestSize = CGSize(width: comparisonSide * 2, height: comparisonSide * 2)
            guard let candidateImage = await backend.offlineCGImage(
                forLocalIdentifier: candidate.localIdentifier,
                targetSize: requestSize
            ) else {
                continue
            }
            let minAcceptableEdge = min(comparisonSide, max(item.width, item.height))
            if minAcceptableEdge > 0 && max(candidateImage.width, candidateImage.height) < minAcceptableEdge {
                continue
            }
            // Lock 4: 64-bit dHash pre-filter
            guard passesLock4(itemHash: itemHash, candidateImage: candidateImage) else { continue }
            // Lock 5: 256×256 illumination-aligned global L1/RMSE + 16×16 max-tile L1
            guard let metrics = comparePixels(reference: referenceImage, candidate: candidateImage) else {
                continue
            }
            if metrics.passes(strictPixelGate: lock2.strictPixelGate) {
                return .matchedExisting(
                    localIdentifier: candidate.localIdentifier,
                    cloudIdentifier: candidate.cloudIdentifier
                )
            }
        }
        return .saveNew(reason: "no-candidate-passed-5-locks")
    }

    /// Evaluates Locks 1 through 5 for a true 720p video (`15% / 50% / 85%` frames).
    static func evaluateVideo(
        item: PartnerMediaDescriptor,
        referenceVideoURL: URL,
        backend: any PartnerPhotosDedupBackend
    ) async -> PartnerDedupDecision {
        guard let captureDate = item.captureDate else {
            return .saveNew(reason: "missing-capture-date")
        }
        let candidates = await backend.fetchCandidates(
            kind: .video,
            around: captureDate,
            windowSeconds: lock1WindowSeconds
        )
        guard !candidates.isEmpty else {
            return .saveNew(reason: "no-lock1-candidates")
        }
        let referenceAsset = AVURLAsset(url: referenceVideoURL)
        guard let referenceFrames = await extractVideoFrames(from: referenceAsset, fractions: videoSampleFractions),
              referenceFrames.count == videoSampleFractions.count else {
            return .saveNew(reason: "reference-video-frames-unavailable")
        }

        for candidate in candidates {
            let lock2 = passesLock2(item: item, candidate: candidate)
            guard lock2.passed else { continue }
            guard passesLock3(item: item, candidate: candidate) else { continue }
            guard let candidateFrames = await backend.offlineVideoFrames(
                forLocalIdentifier: candidate.localIdentifier,
                fractions: videoSampleFractions
            ), candidateFrames.count == referenceFrames.count else {
                continue
            }
            var allFramesMatched = true
            for (refFrame, candFrame) in zip(referenceFrames, candidateFrames) {
                let refHash = PerceptualHash.dHash(refFrame)
                guard passesLock4(itemHash: refHash, candidateImage: candFrame),
                      let metrics = comparePixels(reference: refFrame, candidate: candFrame),
                      metrics.passes(strictPixelGate: lock2.strictPixelGate) else {
                    allFramesMatched = false
                    break
                }
            }
            if allFramesMatched {
                return .matchedExisting(
                    localIdentifier: candidate.localIdentifier,
                    cloudIdentifier: candidate.cloudIdentifier
                )
            }
        }
        return .saveNew(reason: "no-video-candidate-passed-5-locks")
    }

    // MARK: Individual Locks (exposed internally for unit testing)

    static func hasNonZeroSubsecond(_ date: Date) -> Bool {
        let t = date.timeIntervalSince1970
        return abs(t - t.rounded()) > 0.001
    }

    static func passesLock2(
        item: PartnerMediaDescriptor,
        candidate: LocalPhotoCandidate
    ) -> (passed: Bool, strictPixelGate: Bool) {
        guard let itemDate = item.captureDate, let candDate = candidate.creationDate else {
            return (false, true)
        }
        let delta = abs(itemDate.timeIntervalSince(candDate))
        let bothSubsecond = hasNonZeroSubsecond(itemDate) && hasNonZeroSubsecond(candDate)
        let strictPixelGate: Bool
        if bothSubsecond {
            guard delta <= subsecondTolerance else { return (false, false) }
            strictPixelGate = false
        } else {
            guard delta <= wholeSecondTolerance else { return (false, true) }
            strictPixelGate = true
        }

        if let itemLat = item.latitude, let itemLon = item.longitude,
           let itemCoord = ImportLocation.usable(latitude: itemLat, longitude: itemLon),
           let candLat = candidate.latitude, let candLon = candidate.longitude,
           let candCoord = ImportLocation.usable(latitude: candLat, longitude: candLon) {
            let distance = haversineDistanceMeters(
                lat1: itemCoord.latitude,
                lon1: itemCoord.longitude,
                lat2: candCoord.latitude,
                lon2: candCoord.longitude
            )
            if distance > maxGPSDistanceMeters {
                return (false, strictPixelGate)
            }
        }
        return (true, strictPixelGate)
    }

    static func passesLock3(
        item: PartnerMediaDescriptor,
        candidate: LocalPhotoCandidate
    ) -> Bool {
        guard item.kind == candidate.kind else { return false }
        guard item.width > 0, item.height > 0,
              candidate.pixelWidth > 0, candidate.pixelHeight > 0 else {
            return false
        }
        let itemLong = max(item.width, item.height)
        let itemShort = min(item.width, item.height)
        let candLong = max(candidate.pixelWidth, candidate.pixelHeight)
        let candShort = min(candidate.pixelWidth, candidate.pixelHeight)

        let itemAspect = Double(itemLong) / Double(itemShort)
        let candAspect = Double(candLong) / Double(candShort)
        let relativeAspectDelta = abs(itemAspect - candAspect) / max(itemAspect, candAspect)
        guard relativeAspectDelta <= maxAspectRatioDelta else { return false }

        // Resolution floor: prevent low-res forwarded thumbnails from blocking
        // 2048px partner previews.
        let requiredFloor = min(itemLong, SharedPreview.maxPixelSize)
        guard candLong >= requiredFloor else { return false }

        if item.kind == .video {
            guard let itemDuration = item.duration, let candDuration = candidate.duration,
                  itemDuration > 0, candDuration > 0 else {
                return false
            }
            guard abs(itemDuration - candDuration) <= maxVideoDurationDelta else { return false }
        }
        return true
    }

    static func passesLock4(itemHash: String?, candidateImage: CGImage) -> Bool {
        guard let itemHash, itemHash.count == 16 else { return true }
        guard let candHash = PerceptualHash.dHash(candidateImage),
              let distance = PerceptualHash.hammingDistance(itemHash, candHash) else {
            return false
        }
        return distance <= maxDHashHammingDistance
    }

    /// Lock 5: Renders both `reference` and `candidate` to `256×256` sRGB,
    /// aligns candidate illumination per channel (mean/std onto reference in
    /// `[0, 1]` sRGB units), and computes global L1, global RMSE, and the
    /// maximum L1 error across the `16×16` grid of `16×16 px` tiles.
    static func comparePixels(reference: CGImage, candidate: CGImage) -> PixelComparisonMetrics? {
        guard reference.width > 0, reference.height > 0,
              candidate.width > 0, candidate.height > 0 else {
            return nil
        }
        // Require matching upright orientation so rotated images are never falsely matched.
        let refAspect = Double(reference.width) / Double(reference.height)
        let candAspect = Double(candidate.width) / Double(candidate.height)
        guard abs(refAspect - candAspect) / max(refAspect, candAspect) <= maxAspectRatioDelta else {
            return nil
        }

        guard let refBytes = renderSRGB256(reference),
              let candBytes = renderSRGB256(candidate) else {
            return nil
        }

        let side = comparisonSide
        let pixelCount = side * side
        let inv255 = 1.0 / 255.0

        var refMean = (0.0, 0.0, 0.0)
        var candMean = (0.0, 0.0, 0.0)
        for i in 0..<pixelCount {
            let offset = i * 4
            refMean.0 += Double(refBytes[offset]) * inv255
            refMean.1 += Double(refBytes[offset + 1]) * inv255
            refMean.2 += Double(refBytes[offset + 2]) * inv255
            candMean.0 += Double(candBytes[offset]) * inv255
            candMean.1 += Double(candBytes[offset + 1]) * inv255
            candMean.2 += Double(candBytes[offset + 2]) * inv255
        }
        let invN = 1.0 / Double(pixelCount)
        refMean = (refMean.0 * invN, refMean.1 * invN, refMean.2 * invN)
        candMean = (candMean.0 * invN, candMean.1 * invN, candMean.2 * invN)

        var refVar = (0.0, 0.0, 0.0)
        var candVar = (0.0, 0.0, 0.0)
        for i in 0..<pixelCount {
            let offset = i * 4
            let dr0 = Double(refBytes[offset]) * inv255 - refMean.0
            let dr1 = Double(refBytes[offset + 1]) * inv255 - refMean.1
            let dr2 = Double(refBytes[offset + 2]) * inv255 - refMean.2
            refVar.0 += dr0 * dr0
            refVar.1 += dr1 * dr1
            refVar.2 += dr2 * dr2

            let dc0 = Double(candBytes[offset]) * inv255 - candMean.0
            let dc1 = Double(candBytes[offset + 1]) * inv255 - candMean.1
            let dc2 = Double(candBytes[offset + 2]) * inv255 - candMean.2
            candVar.0 += dc0 * dc0
            candVar.1 += dc1 * dc1
            candVar.2 += dc2 * dc2
        }
        let refStd = (sqrt(refVar.0 * invN), sqrt(refVar.1 * invN), sqrt(refVar.2 * invN))
        let candStd = (sqrt(candVar.0 * invN), sqrt(candVar.1 * invN), sqrt(candVar.2 * invN))

        // Affine per-channel illumination alignment of candidate onto reference,
        // clamped so flat/uniform channels never amplify noise.
        func gain(_ rStd: Double, _ cStd: Double) -> Double {
            guard cStd > 1e-4, rStd > 1e-4 else { return 1.0 }
            return min(2.0, max(0.5, rStd / cStd))
        }
        let g0 = gain(refStd.0, candStd.0)
        let g1 = gain(refStd.1, candStd.1)
        let g2 = gain(refStd.2, candStd.2)

        let tileSide = side / tileGridCount // 16
        let tileCount = tileGridCount * tileGridCount // 256
        var tileSums = [Double](repeating: 0.0, count: tileCount)
        var totalL1 = 0.0
        var totalSq = 0.0

        for y in 0..<side {
            let tileRow = (y / tileSide) * tileGridCount
            for x in 0..<side {
                let offset = (y * side + x) * 4
                let r0 = Double(refBytes[offset]) * inv255
                let r1 = Double(refBytes[offset + 1]) * inv255
                let r2 = Double(refBytes[offset + 2]) * inv255

                let c0 = min(1.0, max(0.0, (Double(candBytes[offset]) * inv255 - candMean.0) * g0 + refMean.0))
                let c1 = min(1.0, max(0.0, (Double(candBytes[offset + 1]) * inv255 - candMean.1) * g1 + refMean.1))
                let c2 = min(1.0, max(0.0, (Double(candBytes[offset + 2]) * inv255 - candMean.2) * g2 + refMean.2))

                let d0 = abs(r0 - c0)
                let d1 = abs(r1 - c1)
                let d2 = abs(r2 - c2)
                let pixelL1 = (d0 + d1 + d2) / 3.0
                totalL1 += pixelL1
                totalSq += (d0 * d0 + d1 * d1 + d2 * d2) / 3.0
                tileSums[tileRow + (x / tileSide)] += pixelL1
            }
        }

        let pixelsPerTile = Double(tileSide * tileSide)
        var maxTileL1 = 0.0
        for sum in tileSums {
            let tileL1 = sum / pixelsPerTile
            if tileL1 > maxTileL1 { maxTileL1 = tileL1 }
        }
        return PixelComparisonMetrics(
            globalL1: totalL1 * invN,
            globalRMSE: sqrt(totalSq * invN),
            maxTileL1: maxTileL1
        )
    }

    private static func renderSRGB256(_ image: CGImage) -> [UInt8]? {
        let side = comparisonSide
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &bytes,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return bytes
    }

    static func extractVideoFrames(from asset: AVAsset, fractions: [Double]) async -> [CGImage]? {
        guard let duration = try? await asset.load(.duration),
              duration.isValid, !duration.isIndefinite else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0.05 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: comparisonSide * 2, height: comparisonSide * 2)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        var frames: [CGImage] = []
        frames.reserveCapacity(fractions.count)
        for fraction in fractions {
            let target = CMTime(seconds: max(0, min(seconds, seconds * fraction)), preferredTimescale: 600)
            guard let cgImage = try? await generator.image(at: target).image else { return nil }
            frames.append(cgImage)
        }
        return frames
    }

    static func haversineDistanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let radius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0)
            * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * atan2(sqrt(a), sqrt(max(0, 1 - a)))
    }
}

// MARK: - Clean EXIF Timestamp Injection (in-memory JPEG re-wrap)

enum PartnerPhotoEXIFWriter {
    /// Losslessly re-wraps a metadata-free `SharedPreview` JPEG with clean
    /// `EXIF DateTimeOriginal`, `SubsecTimeOriginal`, and `OffsetTimeOriginal`
    /// so Apple Photos sorts and displays the photo in its exact local capture
    /// time without re-compressing pixel data.
    static func injectCaptureDateEXIF(
        into jpegData: Data,
        captureDate: Date?,
        offsetMinutes: Int?,
        timeZoneIdentifier: String?
    ) -> Data {
        guard let captureDate,
              let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else { // design-allow: image-decode 仅重封装预览 JPEG 写入拍摄时间 EXIF 元数据
            return jpegData
        }
        let timeZone: TimeZone = {
            if let timeZoneIdentifier, let tz = TimeZone(identifier: timeZoneIdentifier) {
                return tz
            }
            if let offsetMinutes, let tz = TimeZone(secondsFromGMT: offsetMinutes * 60) {
                return tz
            }
            return .current
        }()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let dateString = formatter.string(from: captureDate)

        let offsetSeconds = timeZone.secondsFromGMT(for: captureDate)
        let sign = offsetSeconds < 0 ? "-" : "+"
        let absMinutes = abs(offsetSeconds) / 60
        let offsetString = String(format: "%@%02d:%02d", sign, absMinutes / 60, absMinutes % 60)

        var exif: [CFString: Any] = [
            kCGImagePropertyExifDateTimeOriginal: dateString,
            kCGImagePropertyExifDateTimeDigitized: dateString,
            kCGImagePropertyExifOffsetTimeOriginal: offsetString,
            kCGImagePropertyExifOffsetTimeDigitized: offsetString
        ]
        let frac = captureDate.timeIntervalSince1970 - floor(captureDate.timeIntervalSince1970)
        let millis = Int((frac * 1000.0).rounded())
        if millis > 0 && millis < 1000 {
            let subsec = String(format: "%03d", millis)
            exif[kCGImagePropertyExifSubsecTimeOriginal] = subsec
            exif[kCGImagePropertyExifSubsecTimeDigitized] = subsec
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return jpegData
        }
        CGImageDestinationAddImageFromSource(
            destination,
            source,
            0,
            [kCGImagePropertyExifDictionary: exif] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            return jpegData
        }
        return output as Data
    }
}

// MARK: - Apple Photos Batch Writer Protocol & Live Implementation

/// Payload prepared for writing one partner-shared item into Apple Photos.
struct PartnerPhotoWritePayload: Sendable {
    enum Content: Sendable {
        case photoJPEG(Data)
        case livePhoto(jpegData: Data, pairedVideoURL: URL)
        case videoFile(URL)
    }

    let mediaID: String
    let content: Content
    let captureDate: Date?
    let latitude: Double?
    let longitude: Double?
    let mediaKindRaw: String
    let assetRevision: Int
}

/// Pure Swift representation of Apple Photos permission state, usable from
/// iPhone `SettingsPage.swift` without importing `Photos`.
enum PartnerPhotosPermissionState: String, Equatable, Sendable {
    case authorized
    case limited
    case denied
    case restricted
    case notDetermined

    var canWrite: Bool {
        self == .authorized || self == .limited
    }

    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized: self = .authorized
        case .limited: self = .limited
        case .denied: self = .denied
        case .restricted: self = .restricted
        case .notDetermined: self = .notDetermined
        @unknown default: self = .denied
        }
    }
}

/// Abstraction over Apple Photos writes & cloud-identifier mapping for
/// deterministic headless unit tests.
protocol PartnerPhotosLibraryClient: Sendable {
    func permissionState() -> PartnerPhotosPermissionState
    func requestReadWritePermission() async -> PartnerPhotosPermissionState
    func localIdentifiers(forCloudIdentifiers cloudIdentifiers: [String]) async -> [String: String]
    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String]
    func assetExists(localIdentifier: String) async -> Bool
    /// Batch-checks which of `localIdentifiers` currently exist in Apple Photos
    /// (chunked in 2,000-ID fetches in live PhotoKit so 5,000 bindings cost 3
    /// fetches instead of 5,000 sequential XPC calls).
    func existingAssetLocalIdentifiers(among localIdentifiers: [String]) async -> Set<String>
    /// Writes `payloads` into Apple Photos, registers each newly created
    /// `placeholder.localIdentifier` synchronously in `writeGuard` BEFORE the
    /// transaction returns, and adds the newly created placeholders to
    /// `albumLocalIdentifier` in the same transaction. Returns
    /// `mediaID -> localIdentifier`.
    func writeBatch(
        _ payloads: [PartnerPhotoWritePayload],
        albumLocalIdentifier: String,
        writeGuard: PartnerPhotosWriteGuard
    ) async throws -> [String: String]
}

extension PartnerPhotosLibraryClient {
    func existingAssetLocalIdentifiers(among localIdentifiers: [String]) async -> Set<String> {
        var existing: Set<String> = []
        for localID in Set(localIdentifiers) where !localID.isEmpty {
            if await assetExists(localIdentifier: localID) {
                existing.insert(localID)
            }
        }
        return existing
    }
}

struct LivePartnerPhotosLibraryClient: PartnerPhotosLibraryClient {
    var access: PhotoKitAccess = .system

    func permissionState() -> PartnerPhotosPermissionState {
        PartnerPhotosPermissionState(access.authorizationStatus)
    }

    func requestReadWritePermission() async -> PartnerPhotosPermissionState {
        PartnerPhotosPermissionState(await access.requestAuthorization())
    }

    func localIdentifiers(forCloudIdentifiers cloudIdentifiers: [String]) async -> [String: String] {
        guard PhotoKitAccess.isEnabled, !cloudIdentifiers.isEmpty else { return [:] }
        var resolved: [String: String] = [:]
        for start in stride(from: 0, to: cloudIdentifiers.count, by: 2_000) {
            let chunk = Array(cloudIdentifiers[start..<min(start + 2_000, cloudIdentifiers.count)])
            let mappings = PHPhotoLibrary.shared().localIdentifierMappings(
                for: chunk.map { PHCloudIdentifier(stringValue: $0) }
            )
            for (cloudID, outcome) in mappings {
                if case .success(let localID) = outcome {
                    resolved[cloudID.stringValue] = localID
                }
            }
        }
        return resolved
    }

    func cloudIdentifiers(forLocalIdentifiers localIdentifiers: [String]) async -> [String: String] {
        guard PhotoKitAccess.isEnabled, !localIdentifiers.isEmpty else { return [:] }
        var resolved: [String: String] = [:]
        for start in stride(from: 0, to: localIdentifiers.count, by: 2_000) {
            let chunk = Array(localIdentifiers[start..<min(start + 2_000, localIdentifiers.count)])
            let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: chunk)
            for (localID, outcome) in mappings {
                if case .success(let cloudID) = outcome {
                    resolved[localID] = cloudID.stringValue
                }
            }
        }
        return resolved
    }

    func assetExists(localIdentifier: String) async -> Bool {
        guard !localIdentifier.isEmpty else { return false }
        return PhotoKitAccess.asset(for: localIdentifier) != nil
    }

    func existingAssetLocalIdentifiers(among localIdentifiers: [String]) async -> Set<String> {
        guard PhotoKitAccess.isEnabled else { return [] }
        let unique = Array(Set(localIdentifiers.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return [] }
        var existing: Set<String> = []
        existing.reserveCapacity(unique.count)
        for start in stride(from: 0, to: unique.count, by: 2_000) {
            let chunk = Array(unique[start..<min(start + 2_000, unique.count)])
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
            fetched.enumerateObjects { asset, _, _ in
                existing.insert(asset.localIdentifier)
            }
        }
        return existing
    }

    func writeBatch(
        _ payloads: [PartnerPhotoWritePayload],
        albumLocalIdentifier: String,
        writeGuard: PartnerPhotosWriteGuard
    ) async throws -> [String: String] {
        guard !payloads.isEmpty else { return [:] }
        guard PhotoKitAccess.isEnabled else { throw PhotosImportError.permissionDenied(.denied) }
        let written = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        try await PHPhotoLibrary.shared().performChanges {
            let album = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumLocalIdentifier],
                options: nil
            ).firstObject
            let albumRequest = album.flatMap { PHAssetCollectionChangeRequest(for: $0) }
            var placeholders: [PHObjectPlaceholder] = []
            placeholders.reserveCapacity(payloads.count)

            for payload in payloads {
                let request = PHAssetCreationRequest.forAsset()
                switch payload.content {
                case .photoJPEG(let data):
                    request.addResource(with: .photo, data: data, options: nil)
                case .livePhoto(let jpegData, let pairedVideoURL):
                    request.addResource(with: .photo, data: jpegData, options: nil)
                    request.addResource(with: .pairedVideo, fileURL: pairedVideoURL, options: nil)
                case .videoFile(let videoURL):
                    request.addResource(with: .video, fileURL: videoURL, options: nil)
                }
                if let captureDate = payload.captureDate {
                    request.creationDate = captureDate
                }
                if let lat = payload.latitude, let lon = payload.longitude,
                   let usable = ImportLocation.usable(latitude: lat, longitude: lon) {
                    request.location = CLLocation(latitude: usable.latitude, longitude: usable.longitude)
                }
                if let placeholder = request.placeholderForCreatedAsset {
                    let localID = placeholder.localIdentifier
                    written.withLock { $0[payload.mediaID] = localID }
                    placeholders.append(placeholder)
                }
            }
            if !placeholders.isEmpty {
                albumRequest?.addAssets(placeholders as NSArray)
                // On disk BEFORE the change block ends, and so before Photos
                // has the pictures: the observer never echo-reimports them,
                // not even after a crash.
                writeGuard.register(placeholders.map(\.localIdentifier))
            }
        }
        return written.withLock { $0 }
    }
}

// MARK: - Network & Power Conditions Gate (1A Historical Backfill Throttling)

struct PartnerAutoSaveConditions: Equatable, Sendable {
    let isExpensive: Bool
    let isConstrained: Bool
    let isLowPowerMode: Bool

    var allowsHistoricalBackfill: Bool {
        !isExpensive && !isConstrained && !isLowPowerMode
    }
}

final class PartnerAutoSaveConditionMonitor: Sendable {
    static let shared = PartnerAutoSaveConditionMonitor()

    private struct PathState {
        var isExpensive = false
        var isConstrained = false
    }

    private let state = OSAllocatedUnfairLock(initialState: PathState())
    private let monitor: NWPathMonitor?

    init(startMonitoring: Bool = !PartnerPhotosAutoSaver.isAutomatedTestHost) {
        if startMonitoring {
            let pathMonitor = NWPathMonitor()
            self.monitor = pathMonitor
            pathMonitor.pathUpdateHandler = { [weak self] path in
                self?.state.withLock {
                    $0.isExpensive = path.isExpensive
                    $0.isConstrained = path.isConstrained
                }
            }
            pathMonitor.start(queue: DispatchQueue(label: "com.momentsphotomemory.Moments.partner-autosave-net"))
        } else {
            self.monitor = nil
        }
    }

    func current() -> PartnerAutoSaveConditions {
        let snapshot = state.withLock { $0 }
        return PartnerAutoSaveConditions(
            isExpensive: snapshot.isExpensive,
            isConstrained: snapshot.isConstrained,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }
}

// MARK: - Partner Photos Auto-Saver Actor (Option 2 Default-ON + 1A + 3A)

struct PartnerAutoSaveBatchSummary: Equatable, Sendable {
    var claimedFromCloudID = 0
    var awaitingICloudPhotos = 0
    var matchedExisting = 0
    var savedNew = 0
    var skippedUnsupported = 0
    var deferredForConditions = 0
    var permissionDenied = false
    var hadWriteFailure = false
    var wasCancelled = false
}

actor PartnerPhotosAutoSaver {
    static let shared = PartnerPhotosAutoSaver()

    /// Items above this threshold use `1A` polite historical backfill (batches
    /// of 10 with 300ms yield on Wi-Fi + non-Low-Power-Mode).
    static let historicalBackfillThreshold = 20
    static let historicalBatchSize = 10
    static let historicalBatchYieldMilliseconds: UInt64 = 300

    nonisolated static var isAutomatedTestHost: Bool {
        !PhotoKitAccess.isEnabled
    }

    private let libraryClient: any PartnerPhotosLibraryClient
    private let dedupBackend: any PartnerPhotosDedupBackend
    private let albumResolver: MomentsAlbumResolver
    private let bindingStore: PartnerAssetBindingStore
    private let writeGuard: PartnerPhotosWriteGuard
    private let conditionProvider: @Sendable () -> PartnerAutoSaveConditions
    private let previewURLProvider: @Sendable (String) -> URL?
    private let motionClipURLProvider: @Sendable (String) -> URL?
    private let batchYieldNanoseconds: UInt64
    private let now: @Sendable () -> Date

    private var container: ModelContainer?
    private var scanTask: Task<Int, Never>?
    private var scanTaskToken: UInt64 = 0
    private var isProcessing = false
    private var activeRunWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingFreshMediaIDs: Set<String> = []
    private var hasHydratedBindings = false
    private var needsBindingHydrate = false
    private var needsFullReconciliation = true
    private var fullReconciliationVersion: UInt64 = 0
    private var pendingForceImmediate = false

    init(
        libraryClient: any PartnerPhotosLibraryClient = LivePartnerPhotosLibraryClient(),
        dedupBackend: any PartnerPhotosDedupBackend = LivePartnerPhotosDedupBackend(),
        albumClient: any PartnerPhotosAlbumClient = LivePartnerPhotosAlbumClient(),
        bindingStore: PartnerAssetBindingStore = .shared,
        writeGuard: PartnerPhotosWriteGuard = .shared,
        conditionProvider: @escaping @Sendable () -> PartnerAutoSaveConditions = { PartnerAutoSaveConditionMonitor.shared.current() },
        previewURLProvider: @escaping @Sendable (String) -> URL? = { mediaID in
            SharedPreviewFiles.presence.validatedURL(mediaID: mediaID, in: SharedPreviewFiles.standard)
        },
        motionClipURLProvider: @escaping @Sendable (String) -> URL? = { mediaID in
            let key = OnDemandCloudMediaKey.motionKey(mediaID: mediaID)
            let url = OnDemandCloudMediaStore.cachedFileURL(forKey: key, in: OnDemandCloudMediaStore.defaultCacheFolder)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        },
        batchYieldNanoseconds: UInt64 = PartnerPhotosAutoSaver.historicalBatchYieldMilliseconds * 1_000_000,
        now: @escaping @Sendable () -> Date = { .now },
        onSyncedAlbumCloudID: (@Sendable (String) -> Void)? = nil
    ) {
        self.libraryClient = libraryClient
        self.dedupBackend = dedupBackend
        self.bindingStore = bindingStore
        self.writeGuard = writeGuard
        self.albumResolver = MomentsAlbumResolver(
            client: albumClient,
            store: bindingStore,
            onSyncedAlbumCloudID: onSyncedAlbumCloudID
        )
        self.conditionProvider = conditionProvider
        self.previewURLProvider = previewURLProvider
        self.motionClipURLProvider = motionClipURLProvider
        self.batchYieldNanoseconds = batchYieldNanoseconds
        self.now = now
    }

    private func markFullReconciliationRequested(rehydrateBindings: Bool = false) {
        if rehydrateBindings {
            needsBindingHydrate = true
        }
        needsFullReconciliation = true
        fullReconciliationVersion &+= 1
    }

    func configure(container: ModelContainer) {
        self.container = container
        let context = ModelContext(container)
        bindingStore.hydrate(from: context)
        hasHydratedBindings = true
        needsBindingHydrate = false
        markFullReconciliationRequested()
        Task { @MainActor in
            PartnerPhotosAutoSaveController.shared.refreshFromStore()
        }
    }

    /// Lightweight trigger when a partner preview or motion clip lands on disk.
    func noteMediaAvailable(mediaID: String) {
        guard !mediaID.isEmpty else { return }
        noteMediaAvailable(mediaIDs: [mediaID])
    }

    /// Batched trigger called after `CloudSyncEngine.saveLocal()` commits new
    /// partner photo rows, previews, or motion clips.
    func noteMediaAvailable(mediaIDs: Set<String>) {
        guard !Self.isAutomatedTestHost, !mediaIDs.isEmpty else { return }
        for mediaID in mediaIDs where !mediaID.isEmpty {
            pendingFreshMediaIDs.insert(mediaID)
        }
        scheduleScanIfNeeded()
    }

    /// Trigger when `.own` synced bindings arrive from the user's other device.
    func noteSyncedBindingsUpdated() {
        guard !Self.isAutomatedTestHost else { return }
        markFullReconciliationRequested(rehydrateBindings: true)
        scheduleScanIfNeeded()
    }

    /// Called when `PHPhotoLibraryChangeObserver` sees newly inserted assets so
    /// any cross-device `awaitingICloudPhotos` bindings resolve immediately.
    func notifyPhotosLibraryInserted(_ localIdentifiers: [String]) {
        guard !Self.isAutomatedTestHost, !localIdentifiers.isEmpty else { return }
        let awaiting = bindingStore.awaitingICloudMediaIDs(now: now())
        guard !awaiting.isEmpty else { return }
        markFullReconciliationRequested()
        scheduleScanIfNeeded()
    }

    func scheduleScanIfNeeded(forceImmediate: Bool = false, requireFullReconciliation: Bool = false) {
        guard !Self.isAutomatedTestHost else { return }
        _ = enqueueScanTask(
            forceImmediate: forceImmediate,
            requireFullReconciliation: requireFullReconciliation,
            bypassEnabledCheck: false
        )
    }

    /// Schedules or chains a single-flight background scan task owned by a
    /// monotonic `scanTaskToken` so an older cancelled task's `defer` can never
    /// wipe a newer chained task's `scanTask` reference.
    @discardableResult
    private func enqueueScanTask(
        forceImmediate: Bool,
        requireFullReconciliation: Bool = false,
        bypassEnabledCheck: Bool = false
    ) -> Task<Int, Never> {
        if requireFullReconciliation || forceImmediate {
            markFullReconciliationRequested()
        }
        if forceImmediate {
            pendingForceImmediate = true
        }
        if let existingTask = scanTask {
            guard forceImmediate else { return existingTask }
            existingTask.cancel()
            scanTaskToken &+= 1
            let token = scanTaskToken
            let chained = Task<Int, Never>(priority: .background) { [weak self] in
                _ = await existingTask.value
                guard let self else { return 0 }
                return await self.runPendingScan(
                    forceImmediate: true,
                    bypassEnabledCheck: bypassEnabledCheck,
                    taskToken: token
                )
            }
            scanTask = chained
            return chained
        }
        scanTaskToken &+= 1
        let token = scanTaskToken
        let task = Task<Int, Never>(priority: .background) { [weak self] in
            guard let self else { return 0 }
            if await self.isScanRunning() {
                await self.waitForCurrentRunToFinish()
            }
            return await self.runPendingScan(
                forceImmediate: forceImmediate,
                bypassEnabledCheck: bypassEnabledCheck,
                taskToken: token
            )
        }
        scanTask = task
        return task
    }

    private func isScanRunning() -> Bool {
        isProcessing
    }

    private func waitForCurrentRunToFinish() async {
        guard isProcessing else { return }
        await withCheckedContinuation { continuation in
            activeRunWaiters.append(continuation)
        }
    }

    /// Explicit user tap on "Save All Now": requests permission once if
    /// `.notDetermined`, then bypasses Wi-Fi/Low-Power throttling to save all
    /// remaining partner items (cancelling/chaining behind any in-flight scan
    /// so an explicit tap is never silently dropped).
    func saveAllNow() async {
        var permission = libraryClient.permissionState()
        if permission == .notDetermined {
            permission = await libraryClient.requestReadWritePermission()
            await MainActor.run {
                PartnerPhotosAutoSaveController.shared.updatePermission(permission)
            }
        }
        guard permission.canWrite else { return }
        let task = enqueueScanTask(
            forceImmediate: true,
            requireFullReconciliation: true,
            bypassEnabledCheck: false
        )
        _ = await task.value
    }

    /// Processes a concrete list of partner items (used by both live background
    /// scans and deterministic headless unit tests).
    @discardableResult
    func processItems(
        _ items: [PartnerMediaDescriptor],
        forceImmediate: Bool = false,
        in context: ModelContext? = nil
    ) async -> PartnerAutoSaveBatchSummary {
        var summary = PartnerAutoSaveBatchSummary()
        let permission = libraryClient.permissionState()
        guard permission.canWrite else {
            summary.permissionDenied = true
            return summary
        }
        guard !items.isEmpty else { return summary }

        // First retry any offline pending PHCloudIdentifier promotions.
        if await !retryPendingCloudIDPromotions(in: context) { summary.hadWriteFailure = true }

        // Separate items that already have a cross-device cloudIdentifier vs
        // candidates that need local dedup / write. Batch-verify existing local
        // asset IDs in 2,000-item chunks instead of issuing N sequential XPCs.
        var localIDByMediaID: [String: String] = [:]
        for item in items {
            if let existingLocal = bindingStore.localIdentifier(for: item.mediaID), !existingLocal.isEmpty {
                localIDByMediaID[item.mediaID] = existingLocal
            }
        }
        let existingLocalIDs: Set<String>
        if localIDByMediaID.isEmpty {
            existingLocalIDs = []
        } else {
            existingLocalIDs = await libraryClient.existingAssetLocalIdentifiers(among: Array(localIDByMediaID.values))
        }

        var cloudIDLookup: [String: String] = [:] // mediaID -> cloudID
        var needsEvaluation: [PartnerMediaDescriptor] = []

        for item in items {
            if let existingLocal = localIDByMediaID[item.mediaID],
               existingLocalIDs.contains(existingLocal) {
                continue
            }
            if let synced = bindingStore.binding(for: item.mediaID), !synced.cloudIdentifier.isEmpty {
                cloudIDLookup[item.mediaID] = synced.cloudIdentifier
            } else {
                needsEvaluation.append(item)
            }
        }

        // Batch-resolve cross-device PHCloudIdentifiers (2,000 chunked).
        var newlyBoundMediaIDs: Set<String> = []
        if !cloudIDLookup.isEmpty {
            let resolvedMap = await libraryClient.localIdentifiers(forCloudIdentifiers: Array(cloudIDLookup.values))
            writeGuard.register(cloudIDLookup.compactMap { mediaID, cloudID -> String? in
                bindingStore.binding(for: mediaID)?.origin == .savedByMoments ? resolvedMap[cloudID] : nil
            })
            for (mediaID, cloudID) in cloudIDLookup {
                if let localID = resolvedMap[cloudID], !localID.isEmpty {
                    bindingStore.setLocalIdentifier(localID, forMediaID: mediaID, save: false)
                    newlyBoundMediaIDs.insert(mediaID)
                    summary.claimedFromCloudID += 1
                } else {
                    // Enter / maintain awaitingICloudPhotos grace window —
                    // never duplicate-write while iCloud Photos catches up!
                    bindingStore.markAwaitingICloudPhotos(mediaID: mediaID, at: now(), save: false)
                    summary.awaitingICloudPhotos += 1
                }
            }
            if !bindingStore.saveChanges() { summary.hadWriteFailure = true }
        }

        // Filter out items that have no saveable payload yet (e.g. a video with
        // only a static poster JPEG and no true C-05 720p motion clip).
        var actionable: [(descriptor: PartnerMediaDescriptor, previewURL: URL?, motionURL: URL?)] = []
        for item in needsEvaluation {
            if bindingStore.isAwaitingICloudPhotos(mediaID: item.mediaID, now: now()) {
                summary.awaitingICloudPhotos += 1
                continue
            }
            let previewURL = previewURLProvider(item.mediaID)
            let motionURL = motionClipURLProvider(item.mediaID)
            if item.kind == .video {
                // NEVER save a video's static poster JPEG as a fake photo!
                guard let motionURL else {
                    summary.skippedUnsupported += 1
                    continue
                }
                actionable.append((item, previewURL, motionURL))
            } else {
                guard let previewURL else {
                    summary.skippedUnsupported += 1
                    continue
                }
                actionable.append((item, previewURL, motionURL))
            }
        }

        let updatesSharedUI = (bindingStore === PartnerAssetBindingStore.shared)
        // 1A Backfill & Throttling: > 20 unsaved items require Wi-Fi & non-Low-Power-Mode
        // unless user explicitly tapped "Save All Now" (`forceImmediate`).
        let isHistoricalBackfill = actionable.count > Self.historicalBackfillThreshold
        if isHistoricalBackfill && !forceImmediate {
            let conditions = conditionProvider()
            if !conditions.allowsHistoricalBackfill {
                summary.deferredForConditions = actionable.count
                if updatesSharedUI {
                    await MainActor.run {
                        PartnerPhotosAutoSaveController.shared.updateProgress(
                            isRunning: false,
                            pausedForConditions: true,
                            unsavedCount: actionable.count
                        )
                    }
                }
                return summary
            }
        }

        if actionable.isEmpty {
            if updatesSharedUI, !newlyBoundMediaIDs.isEmpty {
                await MainActor.run {
                    ThumbnailCache.shared.editions.bump(newlyBoundMediaIDs)
                }
            }
            return summary
        }

        if updatesSharedUI {
            await MainActor.run {
                PartnerPhotosAutoSaveController.shared.updateProgress(
                    isRunning: true,
                    pausedForConditions: false,
                    unsavedCount: actionable.count
                )
            }
        }

        var remainingCount = actionable.count
        for batchStart in stride(from: 0, to: actionable.count, by: Self.historicalBatchSize) {
            if Task.isCancelled {
                summary.wasCancelled = true
                break
            }
            // While the disk refuses the lists, a crash would forget which
            // photos are in Apple Photos already: save no more until it works.
            guard writeGuard.isReadyForABatch(), bindingStore.saveChanges() else {
                summary.hadWriteFailure = true
                break
            }
            if isHistoricalBackfill && !forceImmediate && batchStart > 0 {
                let conditions = conditionProvider()
                if !conditions.allowsHistoricalBackfill {
                    summary.deferredForConditions += actionable.count - batchStart
                    if updatesSharedUI {
                        await MainActor.run {
                            PartnerPhotosAutoSaveController.shared.updateProgress(
                                isRunning: false,
                                pausedForConditions: true,
                                unsavedCount: actionable.count - batchStart
                            )
                        }
                    }
                    break
                }
            }

            let batchEnd = min(batchStart + Self.historicalBatchSize, actionable.count)
            let slice = actionable[batchStart..<batchEnd]
            var toWrite: [PartnerPhotoWritePayload] = []
            var bound: [String] = []

            for entry in slice {
                if Task.isCancelled {
                    summary.wasCancelled = true
                    break
                }
                let item = entry.descriptor

                // Run 5-Lock Anti-Burst Dedup Gate (read preview JPEG once and
                // reuse the bytes if `.saveNew` writes it to Apple Photos).
                var cachedPreviewData: Data?
                let decision: PartnerDedupDecision
                if item.kind == .video, let motionURL = entry.motionURL {
                    decision = await PartnerPhotosDedupMatcher.evaluateVideo(
                        item: item,
                        referenceVideoURL: motionURL,
                        backend: dedupBackend
                    )
                } else if let previewURL = entry.previewURL,
                          let rawData = try? Data(contentsOf: previewURL) {
                    cachedPreviewData = rawData
                    if let refImage = Self.decodeCGImage(from: rawData) {
                        decision = await PartnerPhotosDedupMatcher.evaluatePhoto(
                            item: item,
                            referenceImage: refImage,
                            backend: dedupBackend
                        )
                    } else {
                        decision = .saveNew(reason: "preview-unreadable")
                    }
                } else {
                    decision = .saveNew(reason: "preview-unreadable")
                }

                switch decision {
                case .matchedExisting(let existingLocalID, let existingCloudID):
                    // 3A: Bind silently — NEVER write a duplicate and NEVER add
                    // a pre-existing AirDrop photo to the `Moments` album!
                    let promotedCloudID: String
                    if let existingCloudID, !existingCloudID.isEmpty {
                        promotedCloudID = existingCloudID
                    } else {
                        promotedCloudID = (await libraryClient.cloudIdentifiers(forLocalIdentifiers: [existingLocalID]))[existingLocalID] ?? ""
                    }
                    let binding = PartnerAssetBinding(
                        mediaID: item.mediaID,
                        cloudIdentifier: promotedCloudID,
                        origin: .matchedExisting,
                        mediaKindRaw: item.kind.rawValue,
                        assetRevision: entry.motionURL != nil ? 2 : 1,
                        updatedAt: now()
                    )
                    if !record(binding, localIdentifier: existingLocalID, in: context, bound: &bound) { summary.hadWriteFailure = true }
                    newlyBoundMediaIDs.insert(item.mediaID)
                    summary.matchedExisting += 1

                case .saveNew:
                    if item.kind == .video, let motionURL = entry.motionURL {
                        toWrite.append(PartnerPhotoWritePayload(
                            mediaID: item.mediaID,
                            content: .videoFile(motionURL),
                            captureDate: item.captureDate,
                            latitude: item.latitude,
                            longitude: item.longitude,
                            mediaKindRaw: MediaKind.video.rawValue,
                            assetRevision: 2
                        ))
                    } else if let jpegData = cachedPreviewData ?? entry.previewURL.flatMap({ try? Data(contentsOf: $0) }),
                              !jpegData.isEmpty {
                        let withEXIF = PartnerPhotoEXIFWriter.injectCaptureDateEXIF(
                            into: jpegData,
                            captureDate: item.captureDate,
                            offsetMinutes: item.localTimeZoneOffsetMinutes,
                            timeZoneIdentifier: item.timeZoneIdentifier
                        )
                        let content: PartnerPhotoWritePayload.Content
                        let revision: Int
                        let isLive = item.isLivePhoto || entry.motionURL != nil
                        if isLive, let motionURL = entry.motionURL {
                            content = .livePhoto(jpegData: withEXIF, pairedVideoURL: motionURL)
                            revision = 2
                        } else {
                            content = .photoJPEG(withEXIF)
                            revision = 1
                        }
                        toWrite.append(PartnerPhotoWritePayload(
                            mediaID: item.mediaID,
                            content: content,
                            captureDate: item.captureDate,
                            latitude: item.latitude,
                            longitude: item.longitude,
                            mediaKindRaw: isLive ? "live" : MediaKind.photo.rawValue,
                            assetRevision: revision
                        ))
                    }
                }
            }

            if !bound.isEmpty, !finish(&bound, in: context) { summary.hadWriteFailure = true }
            if !toWrite.isEmpty {
                do {
                    let albumID = try await albumResolver.resolveOrCreateAlbumLocalIdentifier()
                    let writtenMap = try await libraryClient.writeBatch(
                        toWrite,
                        albumLocalIdentifier: albumID,
                        writeGuard: writeGuard
                    )
                    // Before anything else is asked of Photos: after a crash
                    // from here on, these photos are known to be saved.
                    for (mediaID, localID) in writtenMap where !localID.isEmpty {
                        bindingStore.setLocalIdentifier(localID, forMediaID: mediaID, save: false)
                        bindingStore.markPendingCloudIDPromotion(mediaID: mediaID, localIdentifier: localID, save: false)
                    }
                    bindingStore.saveChanges()
                    let localIDs = Array(writtenMap.values)
                    let cloudIDs = await libraryClient.cloudIdentifiers(forLocalIdentifiers: localIDs)
                    for payload in toWrite {
                        guard let localID = writtenMap[payload.mediaID], !localID.isEmpty else { continue }
                        let cloudID = cloudIDs[localID] ?? ""
                        let binding = PartnerAssetBinding(
                            mediaID: payload.mediaID,
                            cloudIdentifier: cloudID,
                            origin: .savedByMoments,
                            mediaKindRaw: payload.mediaKindRaw,
                            assetRevision: payload.assetRevision,
                            updatedAt: now()
                        )
                        if !record(binding, localIdentifier: localID, in: context, bound: &bound) { summary.hadWriteFailure = true }
                        newlyBoundMediaIDs.insert(payload.mediaID)
                        summary.savedNew += 1
                    }
                } catch {
                    summary.hadWriteFailure = true
                    MomentsLog.error(.sharing, "partner-photos-write-batch-failed", error: error)
                }
            }

            // The guard again too: what the disk refused inside the change block.
            if !finish(&bound, in: context) || !writeGuard.saveChanges() { summary.hadWriteFailure = true }

            remainingCount = max(0, actionable.count - batchEnd)
            if updatesSharedUI {
                await MainActor.run {
                    PartnerPhotosAutoSaveController.shared.updateProgress(
                        isRunning: remainingCount > 0,
                        pausedForConditions: false,
                        unsavedCount: remainingCount
                    )
                }
            }

            if batchEnd < actionable.count && batchYieldNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: batchYieldNanoseconds)
            }
        }

        if updatesSharedUI {
            if !newlyBoundMediaIDs.isEmpty {
                await MainActor.run {
                    ThumbnailCache.shared.editions.bump(newlyBoundMediaIDs)
                }
            }
            await MainActor.run {
                PartnerPhotosAutoSaveController.shared.updateProgress(
                    isRunning: false,
                    pausedForConditions: summary.deferredForConditions > 0,
                    unsavedCount: summary.deferredForConditions
                )
            }
        }
        return summary
    }

    /// Puts one binding into `context`, unsaved: ``finish(_:in:)`` is next, and
    /// gets the photo in `bound` when it has its synced half. False when the
    /// library refused; the photo then stays pending.
    private func record(
        _ binding: PartnerAssetBinding, localIdentifier: String, in context: ModelContext?, bound: inout [String]
    ) -> Bool {
        do {
            try bindingStore.recordBinding(
                binding, localIdentifier: localIdentifier, writeGuard: writeGuard, in: context, save: false
            )
            if !binding.cloudIdentifier.isEmpty { bound.append(binding.mediaID) }
            return true
        } catch {
            MomentsLog.error(.sharing, "partner-photos-binding-failed", error: error)
            return false
        }
    }

    /// Saves the synced bindings, and only then forgets on disk that those
    /// photos still needed one. False when the library or the disk refused.
    private func finish(_ bound: inout [String], in context: ModelContext?) -> Bool {
        if let context, context.hasChanges {
            do {
                try context.save()
            } catch {
                MomentsLog.error(.sharing, "partner-photos-binding-save-failed", error: error)
                bound = []
                bindingStore.saveChanges()
                return false
            }
        }
        for mediaID in bound { bindingStore.clearPendingCloudIDPromotion(mediaID: mediaID, save: false) }
        bound = []
        return bindingStore.saveChanges()
    }

    /// Retries `localIdentifier -> PHCloudIdentifier` promotions that were
    /// deferred while offline or before iCloud Photos assigned a cloud ID.
    /// False when one could not be saved; it then stays pending.
    @discardableResult
    func retryPendingCloudIDPromotions(in context: ModelContext? = nil) async -> Bool {
        let pending = bindingStore.pendingCloudIDPromotions()
        guard !pending.isEmpty else { return true }
        let cloudIDs = await libraryClient.cloudIdentifiers(forLocalIdentifiers: Array(pending.values))
        guard !cloudIDs.isEmpty else { return true }
        var bound: [String] = []
        var recordedAll = true
        for (mediaID, localID) in pending {
            guard let cloudID = cloudIDs[localID], !cloudID.isEmpty else { continue }
            let existing = bindingStore.binding(for: mediaID)
            let promoted = PartnerAssetBinding(
                mediaID: mediaID,
                cloudIdentifier: cloudID,
                // After a restart only the guard knows which photos Moments
                // wrote; any other is the person's own and must not be hidden.
                origin: existing?.origin ?? (writeGuard.contains(localID) ? .savedByMoments : .matchedExisting),
                mediaKindRaw: existing?.mediaKindRaw ?? MediaKind.photo.rawValue,
                assetRevision: existing?.assetRevision ?? 1,
                updatedAt: now()
            )
            if !record(promoted, localIdentifier: localID, in: context, bound: &bound) { recordedAll = false }
        }
        return finish(&bound, in: context) && recordedAll
    }

    /// Processes either only `pendingFreshMediaIDs` (incremental fast path) or
    /// the full partner library (startup, explicit "Save All Now", or synced
    /// binding updates), draining any arrivals queued while a pass is in flight.
    /// Returns the total number of partner items inspected.
    @discardableResult
    func runPendingScan(
        forceImmediate: Bool,
        bypassEnabledCheck: Bool = false,
        taskToken: UInt64? = nil
    ) async -> Int {
        if forceImmediate {
            pendingForceImmediate = true
            markFullReconciliationRequested()
        }
        guard !isProcessing else { return 0 }
        isProcessing = true
        defer {
            isProcessing = false
            if let taskToken, scanTaskToken == taskToken {
                scanTask = nil
            }
            let waiters = activeRunWaiters
            activeRunWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        var totalInspected = 0
        let sharedRaw = SyncModelCoding.sharedSourceRaw

        while !Task.isCancelled {
            let passForceImmediate = pendingForceImmediate
            pendingForceImmediate = false

            if !bypassEnabledCheck {
                let enabled = await MainActor.run { PartnerPhotosAutoSaveController.shared.isEnabled }
                guard enabled || passForceImmediate else {
                    pendingFreshMediaIDs.removeAll()
                    break
                }
            }
            guard let container else { break }

            let passFullVersion = fullReconciliationVersion
            let doFullScan = passForceImmediate || needsFullReconciliation
            let freshSet = pendingFreshMediaIDs
            pendingFreshMediaIDs.removeAll()

            // Skip work cleanly when full reconciliation is already complete and
            // no fresh partner photo arrived (e.g. text-only shared updates).
            if !doFullScan && freshSet.isEmpty {
                break
            }

            let context = ModelContext(container)
            if !hasHydratedBindings || needsBindingHydrate || passForceImmediate {
                bindingStore.hydrate(from: context)
                hasHydratedBindings = true
                needsBindingHydrate = false
            }

            let partnerItems: [MediaItem]
            if doFullScan {
                let descriptor = FetchDescriptor<MediaItem>(
                    predicate: #Predicate<MediaItem> { $0.sourceRaw == sharedRaw && $0.deletedAt == nil }
                )
                let allShared: [MediaItem] = (try? context.fetch(descriptor)) ?? []
                partnerItems = allShared.filter { !SyncModelCoding.isOwnPhoto($0) }
            } else {
                let freshItems = ChunkedFetch.items(withIDs: freshSet, context: context)
                partnerItems = freshItems.filter {
                    $0.sourceRaw == sharedRaw && $0.deletedAt == nil && !SyncModelCoding.isOwnPhoto($0)
                }
            }

            // Prioritize freshly arrived items at the front of the queue.
            let ordered = partnerItems.sorted { lhs, rhs in
                let leftFresh = freshSet.contains(lhs.id)
                let rightFresh = freshSet.contains(rhs.id)
                if leftFresh != rightFresh { return leftFresh && !rightFresh }
                return (rhs.effectiveCaptureDate ?? .distantPast) < (lhs.effectiveCaptureDate ?? .distantPast)
            }
            let descriptors = ordered.map(PartnerMediaDescriptor.init(item:))
            totalInspected += descriptors.count
            let summary = await processItems(descriptors, forceImmediate: passForceImmediate, in: context)
            let completedCleanly = !summary.permissionDenied
                && !summary.hadWriteFailure
                && !summary.wasCancelled
                && !Task.isCancelled
                && summary.deferredForConditions == 0
                && summary.awaitingICloudPhotos == 0
            if !completedCleanly {
                // Flip back to full reconciliation for BOTH full and incremental
                // paths without bumping `fullReconciliationVersion` (prevents hot
                // spinning while denied/offline/deferred, while ensuring retry on
                // the next eligible trigger).
                needsFullReconciliation = true
            } else if doFullScan && fullReconciliationVersion == passFullVersion {
                // Only clear full reconciliation when no newer full request
                // arrived while this pass was suspended.
                needsFullReconciliation = false
            }
            if bindingStore === PartnerAssetBindingStore.shared {
                await MainActor.run {
                    PartnerPhotosAutoSaveController.shared.refreshFromStore()
                }
            }

            // Continue draining if fresh items, a forced run, or a newer full
            // reconciliation request arrived while this pass was suspended.
            let hasNewFullRequest = fullReconciliationVersion != passFullVersion
            if pendingFreshMediaIDs.isEmpty && !pendingForceImmediate && !hasNewFullRequest {
                break
            }
        }
        return totalInspected
    }

    /// Exposes `needsFullReconciliation` for deterministic regression tests.
    var needsFullReconciliationForTesting: Bool {
        needsFullReconciliation
    }

    /// Exposes whether a tracked `scanTask` is active for concurrency tests.
    var hasActiveScanTaskForTesting: Bool {
        scanTask != nil
    }

    /// Test-only helper to seed fresh media IDs directly without triggering
    /// the production `isAutomatedTestHost` guard.
    func enqueueFreshMediaIDsForTesting(_ ids: [String]) {
        for id in ids where !id.isEmpty {
            pendingFreshMediaIDs.insert(id)
        }
    }

    /// Test-only helper simulating `noteSyncedBindingsUpdated()` /
    /// `notifyPhotosLibraryInserted(_:)` without tripping `isAutomatedTestHost`.
    func requestFullReconciliationForTesting(rehydrateBindings: Bool = false) {
        markFullReconciliationRequested(rehydrateBindings: rehydrateBindings)
    }

    /// Test-only helper exercising `enqueueScanTask` (including `forceImmediate`
    /// cancellation/chaining and `scanTaskToken` ownership) without tripping
    /// `isAutomatedTestHost`.
    @discardableResult
    func scheduleScanForTesting(
        forceImmediate: Bool,
        requireFullReconciliation: Bool = false,
        bypassEnabledCheck: Bool = true
    ) -> Task<Int, Never> {
        enqueueScanTask(
            forceImmediate: forceImmediate,
            requireFullReconciliation: requireFullReconciliation,
            bypassEnabledCheck: bypassEnabledCheck
        )
    }

    private static func decodeCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil } // design-allow: image-decode 后台 5 锁防重解码伴侣共享预览图
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: PartnerPhotosDedupMatcher.comparisonSide * 2
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

// MARK: - Observable Settings Controller (Shared Mac + iPhone, Zero Photos Leak to iPhone Pages)

@MainActor
@Observable
final class PartnerPhotosAutoSaveController {
    static let shared = PartnerPhotosAutoSaveController()

    static let toggleAccessibilityIdentifier = "sharing.partner-photos-autosave"
    static let saveAllAccessibilityIdentifier = "sharing.partner-photos-save-all"
    static let permissionNoteAccessibilityIdentifier = "sharing.partner-photos-permission-note"
    static let cacheBudgetPickerAccessibilityIdentifier = "sharing.cache-budget-picker"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var decisionObserver: NSObjectProtocol?

    /// Default ON (`true`) per owner-approved Option 2!
    var isEnabled: Bool
    private(set) var permissionState: PartnerPhotosPermissionState = .notDetermined
    private(set) var unsavedCount: Int = 0
    private(set) var savedCount: Int = 0
    private(set) var isRunningBackfill: Bool = false
    private(set) var backfillPausedForConditions: Bool = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = Self.readEnabled(from: defaults)
        if !PartnerPhotosAutoSaver.isAutomatedTestHost {
            self.permissionState = PartnerPhotosPermissionState(PhotoKitAccess.system.authorizationStatus)
        }
        self.decisionObserver = NotificationCenter.default.addObserver(
            forName: .libraryDecisionChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let key = note.object as? String,
                  key == CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey else { return }
            Task { @MainActor [weak self] in
                self?.reloadEnabledFromDecisions()
            }
        }
    }

    static func readEnabled(from defaults: UserDefaults = .standard) -> Bool {
        if let synced = LibraryDecisions.shared.object(forKey: CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey) {
            if let parsed = parseBool(synced) { return parsed }
        }
        if let stored = defaults.object(forKey: CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey) {
            if let parsed = parseBool(stored) { return parsed }
        }
        return true
    }

    static func parseBool(_ raw: Any?) -> Bool? {
        if let boolValue = raw as? Bool { return boolValue }
        if let number = raw as? NSNumber { return number.boolValue }
        if let text = raw as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey)
        LibraryDecisions.shared.set(enabled ? "true" : "false", forKey: CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey)
        if enabled {
            Task {
                await PartnerPhotosAutoSaver.shared.scheduleScanIfNeeded(
                    forceImmediate: false,
                    requireFullReconciliation: true
                )
            }
        }
    }

    func reloadEnabledFromDecisions() {
        let next = Self.readEnabled(from: defaults)
        if isEnabled != next {
            isEnabled = next
            defaults.set(next, forKey: CrossDeviceSyncKeys.partnerAutoSaveToPhotosKey)
        }
    }

    func refreshFromStore() {
        if !PartnerPhotosAutoSaver.isAutomatedTestHost {
            permissionState = PartnerPhotosPermissionState(PhotoKitAccess.system.authorizationStatus)
        }
        savedCount = PartnerAssetBindingStore.shared.savedBindingCount()
        reloadEnabledFromDecisions()
    }

    func updatePermission(_ state: PartnerPhotosPermissionState) {
        permissionState = state
    }

    func updateProgress(isRunning: Bool, pausedForConditions: Bool, unsavedCount: Int) {
        self.isRunningBackfill = isRunning
        self.backfillPausedForConditions = pausedForConditions
        self.unsavedCount = max(0, unsavedCount)
        self.savedCount = PartnerAssetBindingStore.shared.savedBindingCount()
    }

    func saveAllNow() {
        Task {
            await PartnerPhotosAutoSaver.shared.saveAllNow()
        }
    }

    func openSystemPhotosSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
        #elseif os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    /// Localized display label for each `MediaCacheBudget` tier (`C-05` / `C-19`).
    static func cacheBudgetLabel(for budget: MediaCacheBudget) -> String {
        switch budget {
        case .mb500: return String(localized: "500 MB")
        case .gb1: return String(localized: "1 GB")
        case .gb5: return String(localized: "5 GB")
        case .unlimited: return String(localized: "Keep opened")
        }
    }

    /// Persists the chosen `MediaCacheBudget` and immediately enforces it on
    /// `OnDemandCloudMediaStore.shared`.
    static func applyCacheBudget(
        _ budget: MediaCacheBudget,
        defaults: UserDefaults = .standard,
        store: OnDemandCloudMediaStore = .shared
    ) {
        MediaCacheBudget.save(budget, to: defaults)
        Task(priority: .utility) {
            _ = await store.enforceCacheBudget(budget: budget)
        }
    }
}
