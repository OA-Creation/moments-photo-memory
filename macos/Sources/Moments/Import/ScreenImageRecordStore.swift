// high-risk: which photos the screen-image sweep hid and which the person brought back
import Foundation
import MomentsCore
import SwiftData

/// What the screen-image sweep hid, and what the person brought back with
/// "Not a Screenshot" in Recently Deleted. A library decision
/// (`LibraryDecisions`): kept in the local store, so it travels with backups
/// and is never synced.
enum ScreenImageRecordStore {
    static let key = "moments.screenImages.record"

    /// One change at a time: the sweep notes photos off the main thread while
    /// the person may bring others back.
    private static let lock = NSLock()

    static func record(defaults: any DecisionStore = TripAssignmentLocks.store) -> ScreenImageRecord {
        ScreenImageRecord.decode(defaults.string(forKey: key))
    }

    static func change(defaults: any DecisionStore = TripAssignmentLocks.store, _ edit: (inout ScreenImageRecord) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let before = record(defaults: defaults)
        var after = before
        edit(&after)
        guard after != before else { return }
        defaults.set(after.encoded(), forKey: key)
    }

    /// "Not a Screenshot": shows the photos again everywhere, in the chapters
    /// and groups they never left, and keeps the sweep from hiding them again.
    /// Only photos Moments hid on its own are touched.
    @MainActor
    static func bringBack(_ items: [MediaItem], context: ModelContext, defaults: any DecisionStore = TripAssignmentLocks.store) {
        let hidden = record(defaults: defaults).hidden
        let targets = items.filter { (item: MediaItem) -> Bool in hidden.contains(item.id) }
        guard !targets.isEmpty else { return }
        // The decision first, so a sweep running now never sees the photo
        // shown and not kept.
        change(defaults: defaults) { $0.keep(targets.map(\.id)) }
        let now = Date.now
        for item in targets where item.isScreenshot {
            item.isScreenshot = false
            item.updatedAt = .edited(after: item.updatedAt, now: now)
            item.updatedBy = MomentsAccount.localID
        }
        context.saveOrReport()
    }
}
