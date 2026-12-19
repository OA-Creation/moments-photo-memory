import Foundation

/// "Other…" in the chapter question (owner, 2026-12-19, option A): before
/// the kinds, the person can say the chapter's place is one of their usual
/// places. The answer goes into their places (`KnownPlaceBook`) with a role
/// the book already has.
///
/// Never a new `PlaceRole` here: older versions decode the whole book with
/// `try?`, so one role they do not know reads as an empty book, which they
/// would then save over the person's places.
public enum UsualPlaceAnswer {
    /// The roles offered, in the order shown.
    public static let roles: [PlaceRole] = [.work, .home, .notTrip]

    /// Records the place with the role chosen and returns it as the book
    /// now has it. A work site or a home is named and given that role, also
    /// when the place was already there; "not a trip" leaves a place
    /// already named as it is, as "This is not a trip" does. Nil for a role
    /// not offered.
    @discardableResult
    public static func record(
        _ role: PlaceRole,
        name: String,
        centre: GeoPoint,
        in book: inout KnownPlaceBook,
        now: Date
    ) -> KnownPlace? {
        guard roles.contains(role) else { return nil }
        if role == .notTrip { return book.rememberNotTrip(name: name, centre: centre, now: now) }
        book.add(KnownPlace(name: name, role: role, centre: centre, addedAt: now))
        return book.place(near: centre)
    }

    /// The chapters with a photo within `radiusMeters` of the place: the
    /// ones the trip finder would read differently once the place is known.
    /// They are kept as they are ("earlier chapters stay as they are").
    public static func chapters(
        near centre: GeoPoint,
        among photoPoints: [String: [GeoPoint]],
        radiusMeters: Double = TripSegmenter().awayRadiusMeters
    ) -> Set<String> {
        Set(photoPoints.compactMap { id, points in
            points.contains { $0.distance(to: centre) <= radiusMeters } ? id : nil
        })
    }
}
