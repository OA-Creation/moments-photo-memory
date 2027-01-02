import CoreGraphics
import Foundation
import MomentsCore
import SwiftData

/// The edits the viewer's info column makes to one photo: its time, its
/// place name, its trip, and who is in it. Each keeps the original so it can
/// go back.
@MainActor
enum PhotoInfoEditing {
    /// Sets the time the photo was taken. The camera's time stays in
    /// `captureDate`, so `revertCaptureDate` can return to it.
    static func setCaptureDate(_ date: Date, on item: MediaItem, now: Date = .now) {
        if item.captureDate.map({ abs($0.timeIntervalSince(date)) < 1 }) == true {
            revertCaptureDate(on: item, now: now)
            return
        }
        item.userCorrectedCaptureDateUTC = date
        item.timeConfidenceRaw = ImportTimeConfidence.userCorrected.rawValue
        touch(item, now: now)
    }

    static func revertCaptureDate(on item: MediaItem, now: Date = .now) {
        guard item.userCorrectedCaptureDateUTC != nil else { return }
        item.userCorrectedCaptureDateUTC = nil
        if item.timeConfidenceRaw == ImportTimeConfidence.userCorrected.rawValue {
            item.timeConfidenceRaw = nil
        }
        touch(item, now: now)
    }

    /// Names the photo's place for this person. An empty name, or the name the
    /// place already has, removes the correction.
    static func setPlaceName(_ name: String, on item: MediaItem, context: ModelContext, now: Date = .now) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = item.place.flatMap(PlaceDisplayName.resolvedName(of:))
        let current = item.localPlaceOverride
        if value.isEmpty || value == original {
            guard let current, current.nameOverride != nil else { return }
            // A corrected map link or position stays; only the name goes.
            if current.mapLinkOverride == nil, current.latitude == nil, current.longitude == nil {
                context.delete(current)
            } else {
                current.nameOverride = nil
                current.updatedAt = .edited(after: current.updatedAt, now: now)
                current.updatedBy = MomentsAccount.localID
            }
            touch(item, now: now)
            return
        }
        guard value != current?.nameOverride else { return }
        if let current {
            current.nameOverride = value
            current.updatedAt = .edited(after: current.updatedAt, now: now)
            current.updatedBy = MomentsAccount.localID
        } else {
            context.insert(PlaceOverride(mediaID: item.id, nameOverride: value, updatedAt: now, updatedBy: MomentsAccount.localID, mediaItem: item))
        }
        touch(item, now: now)
    }

    /// Moves the photo into another trip, or out of every trip.
    static func setTrip(_ trip: Trip?, on item: MediaItem, now: Date = .now, defaults: any DecisionStore = TripAssignmentLocks.store, logsCorrection: Bool = true) {
        guard item.trip?.id != trip?.id || item.tripID != trip?.id else { return }
        let log: TripCorrectionSnapshotBuilder? = logsCorrection
            ? (item.modelContext ?? trip?.modelContext).map { (context: ModelContext) -> TripCorrectionSnapshotBuilder in
                TripCorrectionSnapshotBuilder(context: context)
            }
            : nil
        let oldTrip: Trip? = item.trip
        // Both ends of the move: the trip it leaves and the one it joins.
        let before: [TripCorrectionSnapshot] = (log.map { (builder: TripCorrectionSnapshotBuilder) -> [TripCorrectionSnapshot] in
            [oldTrip.map { builder.trip($0) }, trip.map { builder.trip($0) }].compactMap { $0 }
        }) ?? []
        // Placed by hand: changing a trip's dates never moves it again.
        TripAssignmentLocks.lock(item.id, defaults: defaults)
        item.trip = trip
        item.tripID = trip?.id
        touch(item, now: now)
        guard let log else { return }
        let after: [TripCorrectionSnapshot] = [oldTrip.map { log.trip($0) }, trip.map { log.trip($0) }].compactMap { $0 }
        TripCorrectionRecorder.record(
            trip == nil ? .removePhotos : .addPhotos,
            before: before,
            after: after,
            movedPhotoIDs: [item.id]
        )
    }

    /// Starts a trip with this photo in it, spanning the photo's day.
    @discardableResult
    static func moveToNewTrip(named name: String, item: MediaItem, context: ModelContext, now: Date = .now, defaults: any DecisionStore = TripAssignmentLocks.store) -> Trip? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let date = item.effectiveCaptureDate
        let trip = Trip(name: value, startDate: date, endDate: date, updatedAt: now, updatedBy: MomentsAccount.localID)
        context.insert(trip)
        // The new trip is one `create`, not a create and a move.
        setTrip(trip, on: item, now: now, defaults: defaults, logsCorrection: false)
        // Its day is the person's choice, as a trip made over dates is
        // (`TripEdits.create`): an import later asks it only about that day.
        SameTripImport.setDatesByHand(SameTripImport.datesByHand(defaults: defaults).union([trip.id]), defaults: defaults)
        let log = TripCorrectionSnapshotBuilder(context: context)
        TripCorrectionRecorder.record(.create, before: [], after: [log.trip(trip)], movedPhotoIDs: [item.id])
        return trip
    }

    /// Renames a trip; an empty name goes back to the name it was given.
    /// For a partner's received shared chapter, updates only her private name,
    /// or fails closed (returning `false`) if she cannot set a private name yet.
    @discardableResult
    static func renameTrip(_ trip: Trip, to name: String, now: Date = .now, sharing: SharingController? = nil) -> Bool {
        let activeSharing = sharing ?? SharingController.current
        if let activeSharing, activeSharing.canSetPrivateChapterName(for: trip.id) {
            _ = activeSharing.setPrivateChapterName(name, for: trip.id, realName: trip.effectiveName, now: now)
            return true
        }
        if TripRegrouping.isPartnerReceivedChapter(trip, sharing: activeSharing) {
            return false
        }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let override: String? = value.isEmpty || value == trip.name ? nil : value
        guard trip.overrideName != override else { return true }
        let log: TripCorrectionSnapshotBuilder? = trip.modelContext.map { (context: ModelContext) -> TripCorrectionSnapshotBuilder in
            TripCorrectionSnapshotBuilder(context: context)
        }
        let before: [TripCorrectionSnapshot] = log.map { (builder: TripCorrectionSnapshotBuilder) -> [TripCorrectionSnapshot] in [builder.trip(trip)] } ?? []
        trip.overrideName = override
        trip.updatedAt = .edited(after: trip.updatedAt, now: now)
        trip.updatedBy = MomentsAccount.localID
        let after: [TripCorrectionSnapshot] = log.map { (builder: TripCorrectionSnapshotBuilder) -> [TripCorrectionSnapshot] in [builder.trip(trip)] } ?? []
        guard !before.isEmpty else { return true }
        TripCorrectionRecorder.record(.rename, before: before, after: after)
        return true
    }

    private static func touch(_ item: MediaItem, now: Date) {
        item.updatedAt = .edited(after: item.updatedAt, now: now)
        item.updatedBy = MomentsAccount.localID
    }
}

enum SwipeAxis {
    case undecided, horizontal, vertical
}

/// Where a sideways swipe over the viewer's photo ends up.
enum ViewerSwipe {
    /// 1 for the next photo, -1 for the previous one, 0 to spring back.
    /// `offset` is how far the photo slid (negative: towards the next one);
    /// `lastStep` is the fingers' last movement, so a quick flick turns the
    /// page even when it travelled only a little.
    static func direction(offset: CGFloat, width: CGFloat, lastStep: CGFloat, hasPrevious: Bool, hasNext: Bool) -> Int {
        let threshold = max(width * 0.18, 40)
        let flick = abs(lastStep) > 6
        if hasNext, offset < 0, offset < -threshold || (flick && lastStep < 0) { return 1 }
        if hasPrevious, offset > 0, offset > threshold || (flick && lastStep > 0) { return -1 }
        return 0
    }
}
